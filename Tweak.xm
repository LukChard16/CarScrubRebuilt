// CarScrubRebuilt 1.0-rebuild
// 以 CarScrub 1.0-tap4 为蓝本的源码重建（非二进制 patch）。
// 蓝本依据：tap4 与官方原版 157 个函数中仅 2 个不同
//   - FUN_00004608 @0x4688: b.gt -> nop（时长强制走 durationSnapshot，不依赖异步 block 缓存）
//   - FUN_000051a0 @0x51dc: CGRectInset dy -28 -> -8（命中区收紧）
// 相对蓝本的明确改动（用户拍板）：
//   1. Pan 手势 -> Tap 一步跳转（点击瞬间直接发命令，无本地预览动画）
//   2. 不画白点（原版 FUN_000047e8 白色圆点整个不移植）
//   3. 不移植异步崩溃源 FUN_000044f8/FUN_00005650（MRMediaRemoteGetNowPlayingInfo
//      回调里对 UIApplication 调 objc_setAssociatedObject 的 SIGSEGV）
//   4. 时长改为纯本地同步取（durationSnapshot ivar），全程无异步回调
// 全程无日志。单 arm64e 切片，roothide 布局。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach/mach.h>

// ---------- 私有符号 / 常量（与 tap4 字符串表逐字一致）----------
static NSString *const kScrubCapKey   = @"kMRMediaRemoteCommandInfoCanBeControlledByScrubbingKey";
static NSString *const kPositionKey   = @"kMRMediaRemoteOptionPlaybackPosition";
static NSString *const kDurationKey   = @"kMRMediaRemoteNowPlayingInfoDuration";

// 关联对象 key（用静态地址，避免撞系统 key）
static char kCSRTargetKey;      // progressView -> PRIScrubTarget
static char kCSRInstalledKey;   // progressView 已安装手势标记

// MediaRemote 函数指针（dlsym 动态取，避免硬链接私有框架）
typedef void (*CSRSendCommandFn)(NSUInteger command, NSDictionary *options);
typedef void (*CSRSetElapsedFn)(double elapsed);
static CSRSendCommandFn  gSendCommand = NULL;
static CSRSetElapsedFn   gSetElapsed  = NULL;
static void  *gMRHandle   = NULL;
static dispatch_once_t gMROnce;

// 一次性解析 MediaRemote 私有函数（dlopen + dlsym，替代 tap4 的 dlsym 缓存）
static void CSRInitMediaRemote(void) {
    dispatch_once(&gMROnce, ^{
        gMRHandle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        void *h = gMRHandle ?: RTLD_DEFAULT;
        gSendCommand = (CSRSendCommandFn)dlsym(h, "MRMediaRemoteSendCommand");
        if (!gSendCommand) gSendCommand = (CSRSendCommandFn)dlsym(RTLD_DEFAULT, "MRMediaRemoteSendCommand");
        gSetElapsed  = (CSRSetElapsedFn)dlsym(h, "MRMediaRemoteSetElapsedTime");
        if (!gSetElapsed) gSetElapsed = (CSRSetElapsedFn)dlsym(RTLD_DEFAULT, "MRMediaRemoteSetElapsedTime");
    });
}

// ---------- 时长获取：复刻 tap4 的 FUN_00004608（本地同步，无异步 block）----------
// 原逻辑：先读关联缓存 doubleValue；tap4 用 nop 强制忽略缓存，总是从
// durationSnapshot NSValue 解析。这里直接只读本地 durationSnapshot，彻底不碰关联缓存。
static double CSRDurationFromProgressView(UIView *pv) {
    id snap = nil;
    if ([pv respondsToSelector:@selector(valueForKey:)]) {
        snap = [pv valueForKey:@"durationSnapshot"];
    }
    if ([snap isKindOfClass:[NSValue class]]) {
        const char *t = [(NSValue *)snap objCType];
        NSUInteger size = 0;
        NSGetSizeAndAlignment(t, &size, NULL);
        if (size > 0x0f) {                       // 至少 2 个 double（16 字节）
            double buf[8] = {0};
            [(NSValue *)snap getValue:buf];
            // 复刻原版：从第 2 个 double 起找 1.0 < d < 86400.0 的第一个值
            for (NSUInteger i = 1; i < size / sizeof(double); i++) {
                double d = buf[i];
                if (d > 1.0 && d < 86400.0) return d;
            }
        }
    }
    return 0.0;
}

// ---------- 找进度条本体：复刻 FUN_00005440（遍历 subviews 找类名含 ProgressBar）----------
static UIView *CSRFindProgressBar(UIView *root) {
    if (!root) return nil;
    for (UIView *v in [root subviews]) {
        NSString *cn = NSStringFromClass([v class]);
        if ([cn containsString:@"ProgressBar"]) return v;
    }
    return nil;
}

// ---------- 轨道矩形：复刻 FUN_0000537c ----------
static CGRect CSRTrackRect(UIView *pv) {
    UIView *bar = CSRFindProgressBar(pv);
    if (bar) return [bar frame];
    return [pv bounds];
}

// ---------- 能力开关：复刻 FUN_000057d0（options 字典 scrub 键设 YES）----------
static NSDictionary *CSRPatchedOptions(NSDictionary *orig) {
    NSMutableDictionary *d = orig ? [orig mutableCopy] : [NSMutableDictionary dictionary];
    d[kScrubCapKey] = @YES;
    for (id k in [orig allKeys]) {
        if ([[k description] localizedCaseInsensitiveContainsString:@"scrub"]) {
            d[k] = @YES;
        }
    }
    return d;
}

// ================= PRIScrubTarget（对应原版 PRIScrubPanTarget）=================
@interface PRIScrubTarget : NSObject
@property (nonatomic, weak) UIView *progressView;
@end

@implementation PRIScrubTarget

// 点击跳转：一步到位，点击瞬间算比例 -> 发命令，无预览动画、无白点
- (void)handleTap:(UITapGestureRecognizer *)g {
    UIView *pv = self.progressView;
    if (![pv isKindOfClass:[UIView class]]) return;   // 崩溃防护：原版缺此校验

    CGPoint loc = [g locationInView:pv];
    CGRect track = CSRTrackRect(pv);
    CGFloat w = CGRectGetWidth(track);
    CGFloat minX = CGRectGetMinX(track);
    if (w < 1.0) return;

    CGFloat ratio = (loc.x - minX) / w;
    if (ratio < 0.0) ratio = 0.0;
    if (ratio > 1.0) ratio = 1.0;

    double duration = CSRDurationFromProgressView(pv);
    if (duration <= 0.5) return;                      // 时长无效则不跳（对齐原版阈值）

    double pos = ratio * duration;
    CSRInitMediaRemote();

    NSDictionary *opts = @{ kPositionKey : @(pos) };
    if (gSendCommand) {
        gSendCommand(0x18, opts);                     // 0x18 = 24 = seek/跳转命令
    } else if (gSetElapsed) {
        gSetElapsed(pos);                             // fallback
    }
}
@end

// ================= 安装手势（对应 FUN_00005a34 注入，去掉白点/异步 block）=================
static void CSRInstall(id pv) {
    if (![pv isKindOfClass:[UIView class]]) return;

    // 已装过 UIPan/UITap 则跳过（对齐原版：检查 gestureRecognizers）
    for (UIGestureRecognizer *g in [pv gestureRecognizers]) {
        if ([g isKindOfClass:[UIPanGestureRecognizer class]] ||
            [g isKindOfClass:[UITapGestureRecognizer class]]) {
            return;
        }
    }
    if (objc_getAssociatedObject(pv, &kCSRInstalledKey)) return;

    PRIScrubTarget *target = [[PRIScrubTarget alloc] init];
    target.progressView = pv;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:target
                                                                          action:@selector(handleTap:)];
    // 对齐蓝本 tap4 FUN_00005a34: setCancelsTouchesInView_(gesture, 1)。
    // 必须为 YES：首页 widget 进度条与"点击进入全屏"手势同属一个父容器，
    // NO 会让 Tap 识别成功后仍把触摸传给父级，导致点进度条同时进全屏页。
    tap.cancelsTouchesInView = YES;
    [pv addGestureRecognizer:tap];
    [pv setUserInteractionEnabled:YES];

    // 对齐原版：打开进度标签显示
    SEL showLabels = NSSelectorFromString(@"setShowsProgressLabels:");
    if ([pv respondsToSelector:showLabels]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(pv, showLabels, YES);
    }

    objc_setAssociatedObject(pv, &kCSRInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(pv, &kCSRTargetKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// 从 viewDidAppear 的 self 里取 nowPlayingView.progressView 并注入（对齐 FUN_0000524c）
static void CSRInstallFromController(id vc) {
    id npv = nil;
    if ([vc respondsToSelector:@selector(valueForKey:)]) {
        npv = [vc valueForKey:@"nowPlayingView"];
    }
    id pview = nil;
    if ([npv respondsToSelector:@selector(valueForKey:)]) {
        pview = [npv valueForKey:@"progressView"];
    }
    if ([pview isKindOfClass:[UIView class]]) CSRInstall(pview);
}

// ================= 能力开关 hook =================
// MRCommandInfo.options：command==0x18 时改写 options
static NSUInteger CSRCommand(id obj) {
    if ([obj respondsToSelector:@selector(command)]) {
        return ((NSUInteger (*)(id, SEL))objc_msgSend)(obj, @selector(command));
    }
    return NSNotFound;
}

%hook MRCommandInfo
- (NSDictionary *)options {
    NSDictionary *orig = %orig;
    if ((CSRCommand(self) & 0xff) == 0x18) {
        return CSRPatchedOptions(orig);
    }
    return orig;
}
- (void)setOptions:(NSDictionary *)opts {
    if ((CSRCommand(self) & 0xff) == 0x18) {
        %orig(CSRPatchedOptions(opts));
    } else {
        %orig;
    }
}
%end

%hook MPChangePlaybackPositionCommand
- (BOOL)canBeControlledByScrubbing { return YES; }
- (void)setCanBeControlledByScrubbing:(BOOL)v { %orig(YES); }
%end

// 原样透传（tap4 的 FUN_00004ff8 就是 braaz 原实现，不改返回值）；保留占位以对齐蓝本
%hook MPCPlayerResponseItem
- (BOOL)_determineSeekSupport { return %orig; }
%end

// ================= 挂载 hook =================
%hook CPUIProgressView
- (void)didMoveToWindow { %orig; CSRInstall(self); }
- (void)didMoveToSuperview { %orig; CSRInstall(self); }

// 命中区：CGRectInset(bounds, -12, -8)（tap4 的 -8）
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)((id)self, @selector(bounds));
    CGRect inset = CGRectInset(bounds, -12.0, -8.0);
    if (CGRectContainsPoint(inset, point)) return YES;
    return %orig;
}
%end

%hook CPUINowPlayingViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    CSRInstallFromController(self);
    if ([(id)self respondsToSelector:@selector(reloadData)]) {
        ((void (*)(id, SEL))objc_msgSend)((id)self, @selector(reloadData));
    }
}
%end

// ------------------------------------------------------------------
// 说明：原版 layoutSubviews / _displayLinkTick: 的 hook 用途是"拖动时刷新白点
// 位置、暂停/恢复 displayLink"。本重建版：
//   - 不画白点 -> 无需位置刷新
//   - 一步点击跳转 -> 无拖动过程 -> 无需暂停 displayLink
// 故这两个 hook 不移植（属于明确改动，非遗漏）。跳转命令在 handleTap 内一步完成。
// ------------------------------------------------------------------

# CarScrubRebuilt

CarPlay 进度条点击跳转插件，以 CarScrub 1.0-tap4 为蓝本**源码重建**：点进度条任意位置跳到对应时间。

相比原版：去掉异步回调 `objc_setAssociatedObject` 崩溃源，时长从本地 `durationSnapshot` 取，无白点，单 arm64e 切片，无日志。

## 当前版本：1.1-rebuild

相对 `1.0-rebuild` 的改动：

- `Tweak.xm` `CSRInstall`：`tap.cancelsTouchesInView = NO -> YES`，对齐蓝本 tap4 行为。此前首页 widget 进度条与「点击进入全屏正在播放页」手势同属一个父容器，`NO` 会让 Tap 识别成功后仍把触摸传给父级，导致点进度条既跳进度又进全屏页；改 `YES` 后只跳进度、不进页。
- `control` 版本升至 `1.1-rebuild`。

其余未动：能力 hook、挂载 hook、一步点击跳转、无白点、不移植异步崩溃 block、时长本地取、命中区 `-12/-8`、arm64e 单架构。

## ⚠️ 安装提示

**须先卸载原版 CarScrub / tap4，不可共存**（bundle id 不同）。

## 环境与依赖

- Theos（roothide 方案）
- `mobilesubstrate`
- 架构：arm64e 单架构，deb `Architecture: iphoneos-arm64e`

## 源码结构

| 文件 | 说明 |
|---|---|
| `Tweak.xm` | 插件主体实现 |
| `Makefile` | Theos 构建配置（roothide、arm64e、`-Wl,-fixup_chains -lsubstrate`） |
| `control` | Debian 包元信息 |
| `CarScrubRebuilt.plist` | 注入目标过滤配置 |

## 构建

在配置好 Theos 与 roothide 工具链的环境下执行：

```bash
make FINALPACKAGE=1
```

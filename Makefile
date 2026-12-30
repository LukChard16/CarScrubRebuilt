TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME := roothide
ARCHS = arm64e
DEBUG = 0
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = CarScrubRebuilt
CarScrubRebuilt_FILES = Tweak.xm
CarScrubRebuilt_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-parameter
CarScrubRebuilt_LDFLAGS = -Wl,-undefined,dynamic_lookup -Wl,-fixup_chains -lsubstrate

include $(THEOS_MAKE_PATH)/tweak.mk

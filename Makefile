TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ParallelLaunchAnimation
ParallelLaunchAnimation_FILES = Tweak.x
ParallelLaunchAnimation_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
ParallelLaunchAnimation_LDFLAGS += -Wl,-rpath,/var/jb/usr/lib -Wl,-rpath,/var/jb/Library/Frameworks

include $(THEOS_MAKE_PATH)/tweak.mk

# 设置面板子工程
SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk

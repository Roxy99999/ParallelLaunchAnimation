# 子工程被 aggregate.mk 用 make -C 调用时，必须自行初始化 Theos 环境。
include $(THEOS)/makefiles/common.mk

# A14（arm64e）设备的「设置」进程是 arm64e 二进制，纯 arm64 bundle 会报损坏，
# 必须编成 arm64 + arm64e 的 fat bundle。
ARCHS = arm64 arm64e

BUNDLE_NAME = ParallelLaunchAnimationPrefs
ParallelLaunchAnimationPrefs_FILES = PLARootListController.m
ParallelLaunchAnimationPrefs_ROOT_PATH = /Library/PreferenceBundles
ParallelLaunchAnimationPrefs_IS_PREFERENCE_BUNDLE = YES
ParallelLaunchAnimationPrefs_FRAMEWORKS = UIKit
# 云端 SDK 没有 Preferences 私有框架，PSListController 在头文件里最小声明，
# 符号交给 dyld 在运行时从「设置」App 解析。
ParallelLaunchAnimationPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
ParallelLaunchAnimationPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk

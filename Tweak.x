// ParallelLaunchAnimation — v3.1 修复版（保留功能 + 修 v3.0 的 bug）
//
// v3.0 的四个 bug 及修复：
//  1. 抓错视图：v3.0 抓到 60x60 的桌面图标快照（animations=0）。
//     → v3.1 按 bounds>=90 筛选，只抓正在播动画的大卡片（124x124 那种）。
//  2. 崩溃：v3.0 把系统可复用视图 SBReusableSnapshotItemContainer 摘走 1.2s，
//     系统回收时找不到 → SpringBoard 崩溃循环。
//     → v3.1 不摘走任何视图。改为在冻结窗口内 hook 该类的 removeFromSuperview，
//       阻止系统移除这张卡，让原动画留在【原视图、原位置】上继续播完。
//  3. 误判：点 B 会连带触发 InterruptingGesture，v3.0 当成"再次上滑"立刻清理。
//     → v3.1 点 B 后 0.25s 内忽略该手势。
//  4. 日志：printf 用了 %@ 导致乱码。
//     → v3.1 只用 %s / %d / %lu。
//
// 用户规则不变：点 A→上滑回桌面→点 B，A 原生动画放完；仅再次上滑可截断。
// 开关 enabled=NO 或 .pla_disabled 存在则完全不干预。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志（只用 C 格式符）

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v31.log",
    "/var/jb/var/mobile/Documents/PLA_v31.log",
    "/var/jb/tmp/PLA_v31.log",
};
static const char *gLogPath = NULL;

static void PLALog(const char *fmt, ...) {
    const char *path = gLogPath ? gLogPath : kLogCandidates[0];
    FILE *f = fopen(path, "a");
    if (!f) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

static void PLAInitLog(void) {
    for (unsigned i = 0; i < sizeof(kLogCandidates) / sizeof(kLogCandidates[0]); i++) {
        FILE *f = fopen(kLogCandidates[i], "a");
        if (f) { fclose(f); gLogPath = kLogCandidates[i]; return; }
    }
}

#pragma mark - 状态

static BOOL gEnabled = YES;
static BOOL gFreeze = NO;                 // 冻结窗口：阻止系统移除 A 的动画卡片
static NSMutableArray *gFrozenCards = nil; // 被保护的卡片（强引用，仅冻结期间）
static double gLastPointB = 0;
static int gFreezeSeq = 0;
static int gBlockSeq = 0;
static int gSwipeIgnored = 0;

static IMP gOrigRemove = NULL;
static IMP gOrigWillInterrupt = NULL;
static IMP gOrigDidInterrupt = NULL;

static double PLANow(void) { return [[NSDate date] timeIntervalSince1970]; }

static BOOL PLAReadEnabled(void) {
    BOOL on = YES;
    CFStringRef dom = CFSTR("com.roxy.parallellaunchanimation");
    CFTypeRef v = CFPreferencesCopyAppValue(CFSTR("enabled"), dom);
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) on = CFBooleanGetValue((CFBooleanRef)v);
        CFRelease(v);
    }
    return on;
}

static void PLAReleaseFreeze(const char *why);

// 设置开关改动后实时生效，无需注销 SpringBoard（Root.plist 的 PostNotification）
static void PLAPrefsChanged(CFNotificationCenterRef center, void *observer,
                            CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    BOOL on = PLAReadEnabled();
    gEnabled = on;
    if (!on) {
        PLAReleaseFreeze("switch turned OFF");
    }
    PLALog("prefs changed -> enabled=%d", on);
}

#pragma mark - 视图工具

static id PLAReqValue(id req, NSString *key) {
    if (!req) return nil;
    id v = nil;
    @try { v = [req valueForKey:key]; } @catch (NSException *e) { v = nil; }
    return v;
}

static NSString *PLAEventLabel(id req) {
    id v = PLAReqValue(req, @"_eventLabel");
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

static BOOL PLAIsSnapshotContainer(id obj) {
    const char *cn = object_getClassName(obj);
    return cn && strcmp(cn, "SBReusableSnapshotItemContainer") == 0;
}

static UIWindow *PLAFindSwitcherWindow(void) {
    @try {
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
            const char *cn = object_getClassName(w);
            if (cn && strcmp(cn, "SBMainSwitcherWindow") == 0) return w;
        }
    } @catch (NSException *e) {
        PLALog("find window exception: %s", [[e reason] UTF8String]);
    }
    return nil;
}

// 收集真正的大动画卡片：按 bounds（不受 transform 缩放影响）筛选，排除 60x60 桌面图标
static void PLACollectBigCards(UIView *v, NSMutableArray *out, int depth) {
    if (depth > 12) return;
    @try {
        for (UIView *sub in [v subviews]) {
            if (PLAIsSnapshotContainer(sub)) {
                CGRect b = [sub bounds];
                if (![sub isHidden] && [sub alpha] > 0.05 && b.size.width >= 90 && b.size.height >= 90) {
                    [out addObject:sub];
                }
            }
            PLACollectBigCards(sub, out, depth + 1);
        }
    } @catch (NSException *e) {
        PLALog("collect exception: %s", [[e reason] UTF8String]);
    }
}

#pragma mark - 冻结：阻止系统移除 A 的动画卡片（不摘走视图）

static void pla_snapshot_remove(id self, SEL _cmd) {
    if (gFreeze && gFrozenCards && [gFrozenCards containsObject:self]) {
        gBlockSeq++;
        PLALog("FREEZE #%d: blocked system removing animated card", gBlockSeq);
        return; // 留原地，原动画继续在原视图上播
    }
    if (gOrigRemove) ((void (*)(id, SEL))gOrigRemove)(self, _cmd);
}

static void PLAInstallRemoveHook(void) {
    Class cls = objc_getClass("SBReusableSnapshotItemContainer");
    if (!cls) { PLALog("skip remove hook: class missing"); return; }
    SEL sel = sel_registerName("removeFromSuperview");
    Method base = class_getInstanceMethod([UIView class], sel);
    if (!base) { PLALog("skip remove hook: UIView method missing"); return; }
    gOrigRemove = method_getImplementation(base);
    // 只给这个类加自己的实现，不影响其他 UIView
    if (class_addMethod(cls, sel, (IMP)pla_snapshot_remove, "v16@0:8")) {
        PLALog("hooked SBReusableSnapshotItemContainer removeFromSuperview OK");
    } else {
        PLALog("remove hook already installed");
    }
}

static void PLAFreezeAnimatedCards(void) {
    if (!gEnabled) return;
    @try {
        UIWindow *switcher = PLAFindSwitcherWindow();
        if (!switcher) { PLALog("FREEZE skip: no switcher window"); return; }

        NSMutableArray *cards = [NSMutableArray array];
        PLACollectBigCards(switcher, cards, 0);
        if (cards.count == 0) { PLALog("FREEZE skip: no big animated card"); return; }

        gFrozenCards = [cards mutableCopy];
        gFreeze = YES;
        gFreezeSeq++;
        gLastPointB = PLANow();

        PLALog("FREEZE #%d ON: protecting %lu card(s)", gFreezeSeq, (unsigned long)cards.count);
        for (UIView *card in cards) {
            CGRect b = [card bounds];
            PLALog("  card cls=%s bounds=(%.0f,%.0f,%.0f,%.0f) anims=%lu",
                   object_getClassName(card), b.origin.x, b.origin.y, b.size.width, b.size.height,
                   (unsigned long)[[[card layer] animationKeys] count]);
        }

        // 看门狗：0.9s 后必定解冻，绝不永久冻结
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gFreeze) {
                PLALog("FREEZE #%d timeout -> release", gFreezeSeq);
                gFreeze = NO;
                gFrozenCards = nil;
            }
        });
    } @catch (NSException *e) {
        PLALog("freeze exception: %s", [[e reason] UTF8String]);
    }
}

static void PLAReleaseFreeze(const char *why) {
    if (gFreeze) {
        PLALog("FREEZE #%d RELEASE (%s)", gFreezeSeq, why);
        gFreeze = NO;
        gFrozenCards = nil;
    }
}

#pragma mark - Hook

static IMP PLAInstallVoid1(const char *clsName, const char *selName, IMP repl) {
    Class cls = objc_getClass(clsName);
    if (!cls) { PLALog("skip class %s", clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip method %s %s", clsName, selName); return NULL; }
    if (method_getNumberOfArguments(m) != 3) { PLALog("skip nargs %s", selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { PLALog("skip return %s %s", clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    PLALog("hooked %s %s %s", clsName, selName, orig ? "OK" : "NIL");
    return orig;
}

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    @try {
        NSString *label = PLAEventLabel(req);
        const char *cls = object_getClassName(self) ?: "";

        if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"] &&
            strcmp(cls, "SBDeckSwitcherPanGestureWorkspaceTransaction") == 0) {
            PLALog(">>> point B interrupts A (cls=%s)", cls);
            PLAFreezeAnimatedCards();
        } else if ([label isEqualToString:@"InterruptingGesture"] ||
                   [label isEqualToString:@"SBFluidSwitcherGesture"]) {
            if (PLANow() - gLastPointB > 0.25) {
                PLAReleaseFreeze("second swipe");
            } else {
                gSwipeIgnored++;
                PLALog(">>> swipe #%d ignored (linked to point B)", gSwipeIgnored);
            }
        }
    } @catch (NSException *e) {
        PLALog("willInterrupt exception: %s", [[e reason] UTF8String]);
    }
    if (gOrigWillInterrupt) ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
}

static void pla_didInterrupt(id self, SEL _cmd, id reason) {
    @try {
        NSString *r = [reason isKindOfClass:[NSString class]] ? (NSString *)reason : [reason description];
        if ([r rangeOfString:@"InterruptingGesture"].location != NSNotFound ||
            [r rangeOfString:@"SBFluidSwitcherGesture"].location != NSNotFound) {
            if (PLANow() - gLastPointB > 0.25) PLAReleaseFreeze("didInterrupt gesture");
        }
    } @catch (NSException *e) {
        PLALog("didInterrupt exception: %s", [[e reason] UTF8String]);
    }
    if (gOrigDidInterrupt) ((void (*)(id, SEL, id))gOrigDidInterrupt)(self, _cmd, reason);
}

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        PLAInitLog();
        gEnabled = PLAReadEnabled() &&
            ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v3.1 loaded enabled=%d ===", gEnabled);
        PLAInstallRemoveHook();
        gOrigWillInterrupt = PLAInstallVoid1("SBWorkspaceTransaction",
            "_willInterruptForTransitionRequest:", (IMP)pla_willInterrupt);
        gOrigDidInterrupt = PLAInstallVoid1("SBUIAnimationController",
            "_didInterruptWithReason:", (IMP)pla_didInterrupt);
        // 开关实时生效：监听设置页 PostNotification
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, PLAPrefsChanged,
            CFSTR("com.roxy.parallellaunchanimation/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        PLALog("=== init done ===");
    }
}

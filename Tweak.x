// ParallelLaunchAnimation — v5.0 精准版：延迟「MatchMoveToIconViewAnimation」的移除
//
// v4.1 日志给出的因果链（决定性证据，点 B → 动画被摘）：
//   #3  _willInterrupt self=SBDeckSwitcherPanGestureWorkspaceTransaction
//       label=SBUIApplicationIconLaunchEventLabel              ← 点 B 的精确信号
//   >>> POINT B: MatchMove 动画 0x281c590c0 仍挂在 SBFTouchPassThroughView.layer
//   #4  _willInterrupt self=SBSceneLayoutWorkspaceTransaction label=IconLaunch
//   _cleanupAnimation #3/#4
//   REMOVE #2 key=MatchMoveToIconViewAnimation cls=CAMatchMoveAnimation
//       desc=0x281c590c0                                       ← 同一个对象被 removeAnimationForKey: 摘掉
//
// 结论：截断动作 = 系统对「仍在播放的 CAMatchMoveAnimation」调用
//       CALayer removeAnimationForKey:@"MatchMoveToIconViewAnimation"。
// 方案：点 B 打开冻结窗口，窗口内拦这一次移除（不调 orig）；0.9s 后补调 orig
//       让系统状态机照常收尾（不是永久跳过，避免残留/卡死）。再次上滑或关开关
//       立即补调（允许截断）。全程不碰视图树（v3.0 崩溃教训），不改动画参数。
// 日志 PLA_v50.log（FREEZE ON / HOLD REMOVE / REPLAY / FLUSH）。
// 开关 enabled=NO 或 .pla_disabled 则完全透传；开关实时生效无需注销。

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v50.log",
    "/var/jb/var/mobile/Documents/PLA_v50.log",
    "/var/jb/tmp/PLA_v50.log",
};
static const char *gLogPath = NULL;

static void PLALog(const char *fmt, ...) {
    const char *path = gLogPath ? gLogPath : kLogCandidates[0];
    FILE *f = fopen(path, "a");
    if (!f) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

static void PLAInitLog(void) {
    for (unsigned i = 0; i < sizeof(kLogCandidates)/sizeof(kLogCandidates[0]); i++) {
        FILE *f = fopen(kLogCandidates[i], "a");
        if (f) { fclose(f); gLogPath = kLogCandidates[i]; return; }
    }
}

#pragma mark - 开关

static BOOL gEnabled = YES;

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

#pragma mark - 冻结窗口 + 延迟移除

static double gFreezeUntil = 0.0;      // CFAbsoluteTime
static int gFreezeCount = 0;
static int gHoldCount = 0;
static int gReplayCount = 0;
static Class gMatchMoveClass = Nil;

// 延迟移除记录：保存 layer + key + 原 IMP，看门狗到点后补调 orig
@interface PLADeferredRemoval : NSObject
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, copy)   NSString *key;
@property (nonatomic, assign) BOOL fired;
@end
@implementation PLADeferredRemoval
@end

static NSMutableArray *gDeferred = nil;

static IMP gOrigRemoveKey = NULL;

static void PLAFlushOne(PLADeferredRemoval *item, const char *why) {
    if (!item || item.fired) return;
    item.fired = YES;
    CALayer *layer = item.layer;
    NSString *key = item.key;
    [gDeferred removeObjectIdenticalTo:item];
    if (!layer || !key) return;
    @try {
        // 补调原始实现：系统状态机照常收到 removeAnimationForKey: 的结果
        if (gOrigRemoveKey) {
            ((void (*)(id, SEL, id))gOrigRemoveKey)(layer, @selector(removeAnimationForKey:), key);
            gReplayCount++;
            PLALog("REPLAY (%s) #%d key=%s", why, gReplayCount, [key UTF8String] ?: "?");
        }
    } @catch (NSException *e) {
        PLALog("REPLAY exception: %s", [[e reason] UTF8String] ?: "?");
    }
}

static void PLAFlushAll(const char *why) {
    NSArray *items = [gDeferred copy];
    [gDeferred removeAllObjects];
    for (PLADeferredRemoval *item in items) PLAFlushOne(item, why);
}

static void PLAClearFreeze(const char *why) {
    if (gFreezeUntil > 0) {
        PLALog("FREEZE OFF (%s)", why);
        gFreezeUntil = 0.0;
    }
}

static void PLAPrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef ui) {
    gEnabled = PLAReadEnabled();
    PLALog("prefs changed -> enabled=%d", gEnabled);
    if (!gEnabled) {
        PLAClearFreeze("prefs-off");
        PLAFlushAll("prefs-off");   // 关开关立即恢复原生行为（不残留动画）
    }
}

// 延迟 0.9s 后补调 orig：原生弹簧动画约 0.4~0.6s，足够放完；
// 补调保证 CoreAnimation 的 removedOnCompletion / delegate 回调照常走到。
static void PLADeferRemoval(CALayer *layer, NSString *key, CAAnimation *anim) {
    if (!gDeferred) gDeferred = [NSMutableArray array];
    PLADeferredRemoval *item = [PLADeferredRemoval new];
    item.layer = layer;
    item.key = key;
    [gDeferred addObject:item];
    gHoldCount++;
    PLALog("HOLD REMOVE #%d key=%s anim=%s desc=%s -> replay in 0.9s",
           gHoldCount, [key UTF8String] ?: "?",
           anim ? object_getClassName(anim) : "?",
           anim ? [[anim description] UTF8String] : "?");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PLAFlushOne(item, "watchdog");
    });
}

#pragma mark - hook 安装器

static IMP PLAInstallVoid(const char *clsName, const char *selName, IMP repl) {
    Class cls = objc_getClass(clsName);
    if (!cls) { PLALog("skip class %s", clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip method %s %s", clsName, selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { PLALog("skip return %s %s", clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    PLALog("hooked %s %s nargs=%d %s", clsName, selName, method_getNumberOfArguments(m), orig ? "OK" : "NIL");
    return orig;
}

#pragma mark - hooks

static IMP gOrigWillInt = NULL;

// SBWorkspaceTransaction _willInterruptForTransitionRequest:
static void pla_willInterrupt(id self, SEL _cmd, id req) {
    if (gEnabled) {
        @try {
            const char *cls = object_getClassName(self) ?: "?";
            id lbl = nil;
            @try { lbl = [req valueForKey:@"_eventLabel"]; } @catch (NSException *e) {}
            NSString *label = [lbl isKindOfClass:[NSString class]] ? (NSString *)lbl : nil;
            const char *ls = label ? [label UTF8String] : "?";

            // 点 B 精确信号（v4.1 日志验证）：回桌面手势事务 + IconLaunch 事件标签
            if (label && [label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"] &&
                strstr(cls, "SBDeckSwitcherPanGestureWorkspaceTransaction") != NULL) {
                gFreezeUntil = CFAbsoluteTimeGetCurrent() + 1.0;
                gFreezeCount++;
                PLALog(">>> FREEZE ON #%d self=%s label=%s (point B)", gFreezeCount, cls, ls);
            }
            // 唯一允许截断：再次上滑（v4.1 日志里 label=InterruptingGesture）
            if (label && [label isEqualToString:@"InterruptingGesture"]) {
                PLAClearFreeze("InterruptingGesture");
                PLAFlushAll("InterruptingGesture");
            }
        } @catch (NSException *e) {
            PLALog("willInterrupt exception: %s", [[e reason] UTF8String] ?: "?");
        }
    }
    if (gOrigWillInt) ((void (*)(id, SEL, id))gOrigWillInt)(self, _cmd, req);
}

// CALayer removeAnimationForKey: —— 真正的截断点
static void pla_removeKey(id self, SEL _cmd, id key) {
    BOOL held = NO;
    if (gEnabled && key && [key isKindOfClass:[NSString class]]) {
        NSString *ks = (NSString *)key;
        if ([ks rangeOfString:@"MatchMoveToIconViewAnimation"].location != NSNotFound &&
            CFAbsoluteTimeGetCurrent() < gFreezeUntil) {
            @try {
                CAAnimation *a = [(CALayer *)self animationForKey:ks];
                // 只拦「确实还活着、且是 CAMatchMoveAnimation」的那次移除；
                // 日志里 anim=? (nil) 的空移除不拦，避免影响系统正常清理。
                if (a && gMatchMoveClass && [a isKindOfClass:gMatchMoveClass]) {
                    PLADeferRemoval((CALayer *)self, ks, a);
                    held = YES;      // 这次不调 orig —— 让原生动画继续播
                }
            } @catch (NSException *e) {
                PLALog("removeKey inspect exception: %s", [[e reason] UTF8String] ?: "?");
            }
        }
    }
    if (!held && gOrigRemoveKey) ((void (*)(id, SEL, id))gOrigRemoveKey)(self, _cmd, key);
}

#pragma mark - init

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        PLAInitLog();
        gEnabled = PLAReadEnabled() &&
            ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        gMatchMoveClass = objc_getClass("CAMatchMoveAnimation");
        PLALog("=== PLA v5.0 loaded enabled=%d matchMoveClass=%d ===", gEnabled, gMatchMoveClass != Nil);

        // 即使当前关闭也装 hook（保持开关实时开/关能力）；关闭时各 hook 直接透传 orig。
        gOrigWillInt   = PLAInstallVoid("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:", (IMP)pla_willInterrupt);
        gOrigRemoveKey = PLAInstallVoid("CALayer", "removeAnimationForKey:", (IMP)pla_removeKey);

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, PLAPrefsChanged, CFSTR("com.roxy.parallellaunchanimation/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        PLALog("=== init done ===");
    }
}

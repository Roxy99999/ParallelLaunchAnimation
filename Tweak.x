// ParallelLaunchAnimation — v2.2「延迟打断本身」
//
// ===== 唯一目标 =====
// 打开第二个 App 时，不让第一个 App 的动画被截断（让它强行放完）。
//
// ===== v2.1 实测结论（PLA_v21.log）=====
// 所有 hook 都命中（FREEZE ON x13、cleanup/didInterrupt 延迟都执行），但动画仍被截断。
// 原因：v2.1 延迟的是 _cleanupAnimation / _didInterruptWithReason: —— 那是打断【之后】的
//       收尾清理。真正把 A 卡片瞬间推到终点的，是更早的 _willInterruptForTransitionRequest:
//       的 orig 被立即执行，事务层面当场判打断、动画进度直接到终点。延迟事后清理没用。
//
// ===== v2.2 策略（把干预点前移到打断源头）=====
// - 精确信号（回桌面事务 SBDeckSwitcherPanGestureWorkspaceTransaction
//   收到 IconLaunch 请求）命中时，把 _willInterruptForTransitionRequest: 的 orig
//   【延迟 kFreezeDuration 秒】再调用：
//     · 这段时间内 A 的事务没被判打断，系统原生动画继续播放 → A 动画放完
//     · 0.8s 后 orig 补调，事务正常收尾、B 的启动继续（不永久卡状态机）
// - 同时延迟 _cleanupAnimation / _didInterruptWithReason: 作保险。
// - 唯一立即放行截断：用户"再次上滑"（label=InterruptingGesture）→ 清冻结 + 不延迟 orig。
//
// ===== 安全 =====
// - 只压住 org 固定 0.8s，看门狗式必定补调，不会永久冻结事务。
// - 所有逻辑 @try/@catch；/var/jb/var/mobile/.pla_disabled 存在则完全停用。
// - 日志：/var/jb/var/mobile/PLA_v22.log（关键字 FREEZE / DELAY / RELEASE）

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <stdlib.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v22.log",
    "/var/jb/var/mobile/Documents/PLA_v22.log",
    "/var/jb/tmp/PLA_v22.log",
};
static const char *gLogPath = NULL;

static const char *PLAPickLogPath(void) {
    for (unsigned i = 0; i < sizeof(kLogCandidates) / sizeof(kLogCandidates[0]); i++) {
        FILE *f = fopen(kLogCandidates[i], "a");
        if (f) { fclose(f); return kLogCandidates[i]; }
    }
    return NULL;
}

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

#pragma mark - 状态

static BOOL gEnabled = YES;

// 冻结截止时刻：在此之前，打断 orig 与动画清理都被延迟
static NSDate *gFreezeUntil = nil;
static NSTimeInterval const kFreezeDuration = 0.8;

static int gFreezeTotal = 0;
static int gReleaseTotal = 0;
static int gDelayOrigTotal = 0;
static int gDelayCleanupTotal = 0;
static int gDelayInterruptTotal = 0;

static BOOL PLAIsFreezing(void) {
    return gFreezeUntil && [gFreezeUntil timeIntervalSinceNow] > 0;
}

static NSTimeInterval PLARemainingFreeze(void) {
    return gFreezeUntil ? [gFreezeUntil timeIntervalSinceNow] : 0;
}

#pragma mark - 工具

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

static BOOL PLAIsSwitcherAnim(id obj) {
    const char *cn = object_getClassName(obj);
    if (!cn) return NO;
    return strcmp(cn, "SBUISwitcherAnimationController") == 0 ||
           strcmp(cn, "SBFluidSwitcherAnimationController") == 0;
}

#pragma mark - Hook 1: 打断请求（核心：延迟打断本身）

static IMP gOrigWillInterrupt = NULL;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    BOOL delayOrig = NO;
    NSTimeInterval remain = 0;

    @try {
        NSString *label = PLAEventLabel(req);
        const char *cls = object_getClassName(self) ?: "";

        // 信号 A：点 B 打断 A 的"回桌面"事务 → 开冻结 + 延迟打断 orig
        if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"] &&
            strcmp(cls, "SBDeckSwitcherPanGestureWorkspaceTransaction") == 0) {
            gFreezeUntil = [NSDate dateWithTimeIntervalSinceNow:kFreezeDuration];
            gFreezeTotal++;
            remain = kFreezeDuration;
            delayOrig = YES;
            PLALog(">>> FREEZE ON #%d cls=%s label=%@ -> DELAY interrupt orig %.2fs (let A finish)",
                   gFreezeTotal, cls, label, remain);
        }
        // 信号 B：再次上滑 → 唯一允许截断 → 立即放行，不延迟
        else if ([label isEqualToString:@"InterruptingGesture"]) {
            if (gFreezeUntil) {
                gFreezeUntil = nil;
                gReleaseTotal++;
                PLALog(">>> RELEASE #%d (second swipe) -> interrupt orig immediately", gReleaseTotal);
            }
        }
    } @catch (NSException *e) {
        PLALog("willInterrupt exception: %s", [[e reason] UTF8String]);
    }

    if (delayOrig && gOrigWillInterrupt) {
        gDelayOrigTotal++;
        PLALog("interrupt orig DELAYED #%d %.2fs", gDelayOrigTotal, remain);
        IMP orig = gOrigWillInterrupt;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remain * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, req);
                PLALog("interrupt orig finally fired");
            } @catch (NSException *e) {
                PLALog("delayed interrupt orig exception: %s", [[e reason] UTF8String]);
            }
        });
        return;
    }

    if (gOrigWillInterrupt) {
        ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
    }
}

#pragma mark - Hook 2: 动画清理（保险：冻结窗口内延迟）

static IMP gOrigCleanup = NULL;

static void pla_cleanup(id self, SEL _cmd) {
    BOOL delay = NO;
    NSTimeInterval remain = 0;
    @try {
        if (gEnabled && PLAIsFreezing() && PLAIsSwitcherAnim(self)) {
            remain = PLARemainingFreeze();
            if (remain > 0.05) delay = YES;
        }
    } @catch (NSException *e) {
        PLALog("cleanup probe exception: %s", [[e reason] UTF8String]);
    }

    if (delay && gOrigCleanup) {
        gDelayCleanupTotal++;
        PLALog("cleanup DELAYED #%d %.2fs cls=%s", gDelayCleanupTotal, remain, object_getClassName(self));
        IMP orig = gOrigCleanup;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remain * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
                PLALog("cleanup finally fired");
            } @catch (NSException *e) {
                PLALog("delayed cleanup exception: %s", [[e reason] UTF8String]);
            }
        });
        return;
    }

    if (gOrigCleanup) {
        ((void (*)(id, SEL))gOrigCleanup)(self, _cmd);
    }
}

#pragma mark - Hook 3: 动画中断通知（保险：冻结窗口内延迟）

static IMP gOrigDidInterrupt = NULL;

static void pla_didInterrupt(id self, SEL _cmd, id reason) {
    BOOL delay = NO;
    NSTimeInterval remain = 0;
    @try {
        if (gEnabled && PLAIsFreezing() && PLAIsSwitcherAnim(self)) {
            remain = PLARemainingFreeze();
            if (remain > 0.05) delay = YES;
        }
    } @catch (NSException *e) {
        PLALog("didInterrupt probe exception: %s", [[e reason] UTF8String]);
    }

    if (delay && gOrigDidInterrupt) {
        gDelayInterruptTotal++;
        PLALog("didInterrupt DELAYED #%d %.2fs cls=%s", gDelayInterruptTotal, remain, object_getClassName(self));
        IMP orig = gOrigDidInterrupt;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remain * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, reason);
                PLALog("didInterrupt finally fired");
            } @catch (NSException *e) {
                PLALog("delayed didInterrupt exception: %s", [[e reason] UTF8String]);
            }
        });
        return;
    }

    if (gOrigDidInterrupt) {
        ((void (*)(id, SEL, id))gOrigDidInterrupt)(self, _cmd, reason);
    }
}

#pragma mark - 安装

static IMP PLAInstallVoid0(const char *clsName, const char *selName, IMP repl) {
    Class cls = objc_getClass(clsName);
    if (!cls) { PLALog("skip class %s", clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip method %s %s", clsName, selName); return NULL; }
    if (method_getNumberOfArguments(m) != 2) { PLALog("skip nargs %s", selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { PLALog("skip return %s %s", clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    PLALog("hooked %s %s %s", clsName, selName, orig ? "OK" : "NIL");
    return orig;
}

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

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        gLogPath = PLAPickLogPath();
        gEnabled = ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v2.2 (delay interrupt itself) loaded enabled=%d ===", gEnabled);

        gOrigWillInterrupt = PLAInstallVoid1("SBWorkspaceTransaction",
                                             "_willInterruptForTransitionRequest:",
                                             (IMP)pla_willInterrupt);
        gOrigCleanup = PLAInstallVoid0("SBUIAnimationController",
                                       "_cleanupAnimation",
                                       (IMP)pla_cleanup);
        gOrigDidInterrupt = PLAInstallVoid1("SBUIAnimationController",
                                            "_didInterruptWithReason:",
                                            (IMP)pla_didInterrupt);
        PLALog("=== init done: willInterrupt=%s cleanup=%s didInterrupt=%s ===",
               gOrigWillInterrupt ? "OK" : "NIL",
               gOrigCleanup ? "OK" : "NIL",
               gOrigDidInterrupt ? "OK" : "NIL");
    }
}

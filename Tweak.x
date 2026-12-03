// ParallelLaunchAnimation — v2.1「精准阻止点B截断A动画」
//
// ===== 唯一目标 =====
// 打开第二个 App 时，不让第一个 App 的动画被系统截断（让它强行放完）。
//
// ===== 依据：v0.3 真机探测日志（PLA_debug_v03.log）=====
// 点 B 打断 A 动画时的真实调用顺序：
//   [1] SBWorkspaceTransaction _willInterruptForTransitionRequest:
//         self  = SBDeckSwitcherPanGestureWorkspaceTransaction   ← A 的"回桌面"事务
//         req._eventLabel = SBUIApplicationIconLaunchEventLabel   ← 点 B 的精确信号
//   [2] SBUIAnimationController _cleanupAnimation  self=SBUISwitcherAnimationController
//   [3] SBUIAnimationController _cleanupAnimation  self=SBFluidSwitcherAnimationController
//         ↑ [2][3] 就是把 A 的动画容器清掉、造成"截断"的直接动作
//   [4] SBUIAnimationController _didInterruptWithReason: ...
//   [5] SBWorkspaceTransaction _didInterruptForTransitionRequest: ...
//
// ===== 为什么 v2.0 无效 =====
// - v2.0 hook 的 isReasonableMomentToInterrupt 在整份日志里【从未被调用】，等于没 hook。
// - v2.0 的 _cleanupAnimation 延迟依赖 phase 状态机，点 B 时 suppress 窗口实际没建立。
//
// ===== v2.1 策略（精准、单一）=====
// - 用 [1] 的精确组合信号（回桌面事务 + IconLaunch label）识别"点 B 打断 A 动画"
//   → 开启一个短暂的"冻结窗口"。
// - 冻结窗口内，[2][3] 的 _cleanupAnimation 和 [4] 的 _didInterruptWithReason:
//   都延迟到动画自然播完后再执行 → A 动画放完，且最终仍会清理（不残留视图）。
// - 唯一解除：用户"再次上滑"（label=InterruptingGesture）→ 立即清空冻结窗口，
//   让清理立刻执行（此时才允许截断），符合用户"只有再次上滑能截断"的约定。
// - 全程不阻塞任何 workspace 事务的 orig（不改状态机，避免卡死/安全模式）。
//
// ===== 安全 =====
// - 冻结窗口 0.8s 自动过期；所有逻辑 @try/@catch。
// - /var/jb/var/mobile/.pla_disabled 存在则完全停用。
// - 日志：/var/jb/var/mobile/PLA_v21.log（关键字 FREEZE / DELAYED / RELEASE）

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <stdlib.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v21.log",
    "/var/jb/var/mobile/Documents/PLA_v21.log",
    "/var/jb/tmp/PLA_v21.log",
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

// 冻结截止时刻：在此之前，动画的清理/中断处理都被延迟，让 A 动画放完
static NSDate *gFreezeUntil = nil;
static NSTimeInterval const kFreezeDuration = 0.8;  // 弹簧动画约 0.5s，留 0.8s 余量

static int gFreezeTotal = 0;
static int gReleaseTotal = 0;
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

// 当前对象是否是需要照顾的切换器动画控制器
static BOOL PLAIsSwitcherAnim(id obj) {
    const char *cn = object_getClassName(obj);
    if (!cn) return NO;
    return strcmp(cn, "SBUISwitcherAnimationController") == 0 ||
           strcmp(cn, "SBFluidSwitcherAnimationController") == 0;
}

#pragma mark - Hook 1: 打断请求（识别精确信号 / 解除信号）

static IMP gOrigWillInterrupt = NULL;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    @try {
        NSString *label = PLAEventLabel(req);
        const char *cls = object_getClassName(self) ?: "";

        // 信号 A：点 B 打断 A 的"回桌面"事务 → 开启冻结，让 A 动画放完
        if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"] &&
            strcmp(cls, "SBDeckSwitcherPanGestureWorkspaceTransaction") == 0) {
            gFreezeUntil = [NSDate dateWithTimeIntervalSinceNow:kFreezeDuration];
            gFreezeTotal++;
            PLALog(">>> FREEZE ON #%d (point B interrupts A return animation) cls=%s label=%@",
                   gFreezeTotal, cls, label);
        }
        // 信号 B：再次上滑 → 唯一允许截断的时机 → 立即解除冻结
        else if ([label isEqualToString:@"InterruptingGesture"]) {
            if (gFreezeUntil) {
                gFreezeUntil = nil;
                gReleaseTotal++;
                PLALog(">>> FREEZE OFF #%d (second swipe) -> allow truncate", gReleaseTotal);
            }
        }
    } @catch (NSException *e) {
        PLALog("willInterrupt exception: %s", [[e reason] UTF8String]);
    }

    // 不阻塞状态机：原样调用 orig
    if (gOrigWillInterrupt) {
        ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
    }
}

#pragma mark - Hook 2: 动画清理（延迟到动画放完）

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
        PLALog("cleanup DELAYED #%d %.2fs cls=%s (let A animation finish)",
               gDelayCleanupTotal, remain, object_getClassName(self));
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

#pragma mark - Hook 3: 动画被打断通知（延迟到动画放完）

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
        PLALog("didInterrupt DELAYED #%d %.2fs cls=%s",
               gDelayInterruptTotal, remain, object_getClassName(self));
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

#pragma mark - 安装（运行时动态 hook，避免链接私有符号）

// void, 无参数 (nargs=2)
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

// void, 一个 id 参数 (nargs=3)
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
        PLALog("=== PLA v2.1 (precise point-B anti-truncate) loaded enabled=%d ===", gEnabled);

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

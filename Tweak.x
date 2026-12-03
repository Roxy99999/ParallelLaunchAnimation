// ParallelLaunchAnimation — v2.0「衔接原动画」版
//
// ===== 与 v1.x 的根本区别 =====
// v1.x：自己用 snapshotViewAfterScreenUpdates + CASpringAnimation 画一个假动画叠加。
//       这条路已证实无效且观感怪异，全部删除。
// v2.0：不改系统动画本身，让【系统原本的启动/返回动画自己放完】。
//       只拦"打断"这件事——这正是用户要的"衔接在原动画之上、强行放完"。
//
// ===== 用户定义的规则 =====
//   - 点 A 启动 → 上滑回桌面（A 的返回动画开始）→ 这个动画要【放完】
//   - 期间点 B（IconLaunch 打断）→ 不算截断，A 的动画继续播完（与 B 并行）
//   - 唯一能截断的时机：打开 A 后上滑回桌面，紧接着【再次上滑】
//     （无论是否进入后台管理）→ 此时才放行系统截断动画
//
// ===== 抓手（来自 v0.1/v0.2 探测日志）=====
//   - SBUIAnimationController isReasonableMomentToInterrupt (返回 BOOL)
//       系统的"现在是否可以打断动画"询问点；返回 NO 让系统认为动画未到可打断时机。
//   - SBUIAnimationController _cleanupAnimation (void)
//       真正清理动画的地方；条件满足时延迟调用 orig，让动画多播 0.35s 再收尾。
//   - SBWorkspaceTransaction _willInterruptForTransitionRequest: (void)
//       打断请求入口，用 req._eventLabel 区分 IconLaunch(点B) / Gesture(上滑)。
//   - SBFluidSwitcherAnimationController initWithWorkspaceTransitionRequest:...
//       动画创建点，辅助确认事件来源（不做视觉处理）。
//
// ===== 安全 =====
//   - 不阻止任何 workspace 事务的 orig 调用（不改状态机，避免卡死/安全模式）
//   - 延迟清理有 0.6s 看门狗，超时后 suppress 自动失效
//   - 所有逻辑 @try/@catch；/var/jb/var/mobile/.pla_disabled 存在则完全停用

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>

#pragma mark - 轻量日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v20.log",
    "/var/jb/var/mobile/Documents/PLA_v20.log",
    "/var/jb/tmp/PLA_v20.log",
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

#pragma mark - 全局状态

static BOOL gEnabled = YES;

// 阶段：0=空闲 1=启动动画(点图标) 2=返回桌面动画(上滑后)
static int gPhase = 0;
// 是否已经"再次上滑"允许截断
static BOOL gTruncated = NO;
// 最近一次上滑回桌面的时间（用于限定"点B"的时间窗）
static NSDate *gReturnDate = nil;
// suppress 截止时间：在此时间前的打断都视为"点B打断，让动画放完"
static NSDate *gSuppressUntil = nil;
// 打断去重（同一次上滑会回调多个事务）
static NSString *gLastUID = nil;
static NSDate *gLastUIDDate = nil;

static int gInterruptTotal = 0;
static int gSuppressTotal = 0;
static int gDelayCleanupTotal = 0;
static int gReasonableNoTotal = 0;
static int gTruncateTotal = 0;

static NSTimeInterval const kSuppressWindow = 0.6;   // suppress 持续时长
static NSTimeInterval const kCleanupDelay = 0.35;    // 延迟清理时长（让动画播完）
static NSTimeInterval const kReturnWindow = 1.5;     // 上滑后多久内的点B算"打断返回动画"
static NSTimeInterval const kDedupeWindow = 0.15;    // 同一 uniqueID 去重窗口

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

static NSString *PLAUID(id req) {
    id v = PLAReqValue(req, @"_uniqueID");
    if (!v) return nil;
    NSString *s = nil;
    @try { s = [v description]; } @catch (NSException *e) { s = nil; }
    return s;
}

// 当前是否处于"点B打断，让动画放完"的抑制状态
static BOOL PLASuppressed(void) {
    if (!gSuppressUntil) return NO;
    NSTimeInterval left = [gSuppressUntil timeIntervalSinceNow];
    return left > 0;
}

// 是否是需要照顾的切换器动画控制器
static BOOL PLAIsSwitcherAnim(id obj) {
    const char *cn = object_getClassName(obj);
    if (!cn) return NO;
    return strcmp(cn, "SBUISwitcherAnimationController") == 0 ||
           strcmp(cn, "SBFluidSwitcherAnimationController") == 0;
}

#pragma mark - Hook: 动画创建（辅助确认事件来源）

static IMP gOrigFluidInit = NULL;

static id pla_fluidInit(id self, SEL _cmd, id req, id settings, id block) {
    id result = nil;
    if (gOrigFluidInit) {
        result = ((id (*)(id, SEL, id, id, id))gOrigFluidInit)(self, _cmd, req, settings, block);
    }
    @try {
        NSString *label = PLAEventLabel(req);
        if ([label isEqualToString:@"SBFluidSwitcherGesture"]) {
            // 手势驱动的动画创建：可能是回桌面，也可能是再次上滑
            PLALog("fluidInit label=Gesture phase=%d truncated=%d", gPhase, gTruncated);
        } else if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"]) {
            PLALog("fluidInit label=IconLaunch phase=%d truncated=%d", gPhase, gTruncated);
        }
    } @catch (NSException *e) {
        PLALog("fluidInit extra exception: %s", [[e reason] UTF8String]);
    }
    return result;
}

#pragma mark - Hook: 打断请求（核心判定）

static IMP gOrigWillInterrupt = NULL;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    @try {
        NSString *label = PLAEventLabel(req);
        NSString *uid = PLAUID(req);
        NSDate *now = [NSDate date];

        // 同一次手势会回调多个事务，按 uniqueID 去重
        BOOL dupe = NO;
        if (uid) {
            if (gLastUID && [uid isEqualToString:gLastUID] && gLastUIDDate &&
                [now timeIntervalSinceDate:gLastUIDDate] < kDedupeWindow) {
                dupe = YES;
            } else {
                gLastUID = uid;
                gLastUIDDate = now;
            }
        }

        gInterruptTotal++;
        if (gInterruptTotal <= 24) {
            PLALog("interrupt #%d self=%s label=%@ dup=%d phase=%d trunc=%d",
                   gInterruptTotal, object_getClassName(self), label, dupe, gPhase, gTruncated);
        }

        if (!gEnabled || dupe) {
            // 仍要调用 orig（下面统一调用）
        } else if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"]) {
            // 点 B：若正处于"返回桌面动画"且未再次上滑，则视为打断——抑制它，让 A 动画放完
            NSTimeInterval sinceReturn = gReturnDate ? [now timeIntervalSinceDate:gReturnDate] : 999;
            if (gPhase == 2 && !gTruncated && sinceReturn >= 0 && sinceReturn < kReturnWindow) {
                gSuppressUntil = [now dateByAddingTimeInterval:kSuppressWindow];
                gSuppressTotal++;
                PLALog(">>> SUPPRESS icon-launch interrupt (let return animation finish) since=%.2f", sinceReturn);
            }
            gPhase = 1; // B 进入启动阶段
        } else if ([label isEqualToString:@"SBFluidSwitcherGesture"]) {
            if (gPhase == 2) {
                // 已经处于返回桌面动画中，又来一个上滑 = 用户说的"再次上滑" → 允许截断
                gTruncated = YES;
                gSuppressUntil = nil;
                gTruncateTotal++;
                PLALog(">>> SECOND SWIPE → allow truncate");
            } else {
                // 第一次上滑回桌面 → 进入返回动画阶段
                gPhase = 2;
                gTruncated = NO;
                gReturnDate = now;
                gSuppressUntil = nil;
                PLALog(">>> FIRST SWIPE → return animation phase");
            }
        }
    } @catch (NSException *e) {
        PLALog("interrupt exception: %s", [[e reason] UTF8String]);
    }

    // 原样调用原实现，绝不阻塞 workspace 事务状态机
    if (gOrigWillInterrupt) {
        ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
    }
}

#pragma mark - Hook: 能否打断（核心开关）

static IMP gOrigReasonable = NULL;

static BOOL pla_isReasonable(id self, SEL _cmd) {
    BOOL orig = NO;
    if (gOrigReasonable) {
        orig = ((BOOL (*)(id, SEL))gOrigReasonable)(self, _cmd);
    }
    @try {
        if (gEnabled && PLASuppressed() && PLAIsSwitcherAnim(self)) {
            gReasonableNoTotal++;
            if (gReasonableNoTotal <= 24) {
                PLALog("isReasonable self=%s orig=%d → NO (suppressed)", object_getClassName(self), orig);
            }
            return NO;
        }
    } @catch (NSException *e) {
        PLALog("isReasonable exception: %s", [[e reason] UTF8String]);
    }
    return orig;
}

#pragma mark - Hook: 动画清理（延迟让动画播完）

static IMP gOrigCleanup = NULL;

static void pla_cleanup(id self, SEL _cmd) {
    BOOL delay = NO;
    @try {
        if (gEnabled && PLASuppressed() && PLAIsSwitcherAnim(self) && !gTruncated) {
            delay = YES;
        }
    } @catch (NSException *e) {
        PLALog("cleanup probe exception: %s", [[e reason] UTF8String]);
    }

    if (delay && gOrigCleanup) {
        gDelayCleanupTotal++;
        if (gDelayCleanupTotal <= 24) {
            PLALog("cleanup DELAYED self=%s (let original animation finish)", object_getClassName(self));
        }
        IMP orig = gOrigCleanup;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCleanupDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
                PLALog("cleanup finally fired");
            } @catch (NSException *e) {
                PLALog("cleanup delayed exception: %s", [[e reason] UTF8String]);
            }
        });
        return;
    }

    if (gOrigCleanup) {
        ((void (*)(id, SEL))gOrigCleanup)(self, _cmd);
    }
}

#pragma mark - 安装（运行时动态 hook，避免链接私有符号）

// void, nargs=2, 无参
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

// BOOL, nargs=2
static IMP PLAInstallBool0(const char *clsName, const char *selName, IMP repl) {
    Class cls = objc_getClass(clsName);
    if (!cls) { PLALog("skip class %s", clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip method %s %s", clsName, selName); return NULL; }
    if (method_getNumberOfArguments(m) != 2) { PLALog("skip nargs %s", selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isBool = ret && ret[0] == 'B';
    if (ret) free(ret);
    if (!isBool) { PLALog("skip return %s %s", clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    PLALog("hooked %s %s %s", clsName, selName, orig ? "OK" : "NIL");
    return orig;
}

// void, nargs=3, 一个对象参数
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

static void PLAInstallFluidInit(void) {
    Class cls = objc_getClass("SBFluidSwitcherAnimationController");
    if (!cls) { PLALog("skip fluid class"); return; }
    SEL sel = sel_registerName("initWithWorkspaceTransitionRequest:animationSettings:animationBlock:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip fluidInit method"); return; }
    if (method_getNumberOfArguments(m) != 5) { PLALog("skip fluidInit nargs"); return; }
    char *ret = method_copyReturnType(m);
    BOOL isObj = ret && ret[0] == '@';
    if (ret) free(ret);
    if (!isObj) { PLALog("skip fluidInit return"); return; }
    gOrigFluidInit = method_setImplementation(m, (IMP)pla_fluidInit);
    PLALog("hooked fluidInit %s", gOrigFluidInit ? "OK" : "NIL");
}

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        gLogPath = PLAPickLogPath();
        gEnabled = ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v2.0 (follow original animation) loaded enabled=%d ===", gEnabled);

        PLAInstallFluidInit();
        gOrigWillInterrupt = PLAInstallVoid1("SBWorkspaceTransaction",
                                             "_willInterruptForTransitionRequest:",
                                             (IMP)pla_willInterrupt);
        // 基类 hook；子类若未重写会继承，若重写则由 _cleanupAnimation 兜底
        gOrigReasonable = PLAInstallBool0("SBUIAnimationController",
                                          "isReasonableMomentToInterrupt",
                                          (IMP)pla_isReasonable);
        gOrigCleanup = PLAInstallVoid0("SBUIAnimationController",
                                       "_cleanupAnimation",
                                       (IMP)pla_cleanup);
        PLALog("=== init done ===");
    }
}

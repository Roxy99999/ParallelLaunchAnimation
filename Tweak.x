// ParallelLaunchAnimation — 针对性探测版 v0.3
// 只读观察，不改变任何系统行为。所有 hook 原样调用原 IMP。
// 本版目标：
//   1) 动画创建时 dump BSAnimationSettings 的时长/曲线参数
//   2) 动画早期抓全量 UIWindow 视图树，定位动画视图的真实身份
//   3) 验证 snapshotViewAfterScreenUpdates 能否拿到非空快照
// 日志换新文件 PLA_debug_v03.log，避免旧内容干扰。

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

static const char * const kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_debug_v03.log",
    "/var/jb/var/mobile/Documents/PLA_debug_v03.log",
    "/var/jb/tmp/PLA_debug_v03.log",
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
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char ts[24];
    strftime(ts, sizeof(ts), "%H:%M:%S", &tmv);
    fprintf(f, "[%s] ", ts);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

#pragma mark - HUD（只在启动显示一次）

static void PLABootHud(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = [UIApplication sharedApplication].keyWindow;
        if (!w) return;
        CGFloat width = [UIScreen mainScreen].bounds.size.width - 16;
        UIView *hud = [[UIView alloc] initWithFrame:CGRectMake(8, 50, width, 36)];
        hud.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
        hud.layer.cornerRadius = 6;
        hud.clipsToBounds = YES;
        hud.userInteractionEnabled = NO;
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectInset(hud.bounds, 6, 2)];
        l.font = [UIFont systemFontOfSize:10];
        l.textColor = [UIColor yellowColor];
        l.numberOfLines = 2;
        l.adjustsFontSizeToFitWidth = YES;
        l.text = text;
        [hud addSubview:l];
        [w addSubview:hud];
        [w bringSubviewToFront:hud];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [hud removeFromSuperview];
        });
    });
}

#pragma mark - 反射工具

static void PLAAppendType(NSMutableString *out, const char *ty) {
    if (!ty) { [out appendString:@"?"]; return; }
    size_t len = strlen(ty);
    if (len > 90) {
        char buf[91];
        memcpy(buf, ty, 90);
        buf[90] = '\0';
        [out appendFormat:@"%s...(%zu)", buf, len];
    } else {
        [out appendFormat:@"%s", ty];
    }
}

static void PLADumpMethods(Class cls, const char *label) {
    if (!cls) return;
    NSMutableString *out = [NSMutableString string];
    int lines = 0;
    Class cur = cls;
    while (cur && cur != [NSObject class] && lines < 70) {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cur, &n);
        [out appendFormat:@"--- %s methods (%u) ---\n", class_getName(cur), n];
        for (unsigned i = 0; i < n && lines < 70; i++) {
            const char *nm = sel_getName(method_getName(ms[i]));
            if (!nm) continue;
            [out appendFormat:@"  %s ", nm];
            PLAAppendType(out, method_getTypeEncoding(ms[i]));
            [out appendString:@"\n"];
            lines++;
        }
        free(ms);
        cur = class_getSuperclass(cur);
    }
    PLALog("=== METHODS %s ===\n%s", label, [out UTF8String]);
}

static void PLADumpIvarsFull(Class cls, const char *label) {
    if (!cls) return;
    NSMutableString *out = [NSMutableString string];
    int lines = 0;
    Class cur = cls;
    while (cur && cur != [NSObject class] && lines < 70) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cur, &n);
        [out appendFormat:@"--- %s ivars (%u) ---\n", class_getName(cur), n];
        for (unsigned i = 0; i < n && lines < 70; i++) {
            [out appendFormat:@"  %s : ", ivar_getName(ivs[i])];
            PLAAppendType(out, ivar_getTypeEncoding(ivs[i]));
            [out appendString:@"\n"];
            lines++;
        }
        free(ivs);
        cur = class_getSuperclass(cur);
    }
    PLALog("=== IVARS %s ===\n%s", label, [out UTF8String]);
}

// 读对象所有 ivar 的当前值（KVC，带异常保护）——主要拿时长/曲线
static void PLALogAllIvarValues(id obj, const char *label) {
    if (!obj) return;
    NSMutableString *out = [NSMutableString string];
    Class cur = object_getClass(obj);
    while (cur && cur != [NSObject class]) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cur, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *nm = ivar_getName(ivs[i]);
            if (!nm) continue;
            id val = nil;
            @try { val = [obj valueForKey:[NSString stringWithUTF8String:nm]]; }
            @catch (NSException *e) { val = nil; }
            if (!val && nm[0] == '_') {
                @try { val = [obj valueForKey:[NSString stringWithUTF8String:nm + 1]]; }
                @catch (NSException *e) { val = nil; }
            }
            NSString *desc = val ? [val description] : @"(nil)";
            if (desc.length > 160) desc = [[desc substringToIndex:160] stringByAppendingString:@"..."];
            [out appendFormat:@"  %s = %s\n", nm, [desc UTF8String]];
        }
        free(ivs);
        cur = class_getSuperclass(cur);
    }
    PLALog("=== VALUES %s (%s) ===\n%s", label, object_getClassName(obj), [out UTF8String]);
}

#pragma mark - 视图树 / 快照验证

static void PLAWalkAll(UIView *v, int depth, NSMutableString *out, int *lines, int maxLines) {
    if (!v || depth > 10 || *lines >= maxLines) return;
    CGRect f = v.frame;
    CGAffineTransform t = v.transform;
    char indent[32];
    int di = depth * 2;
    if (di > 30) di = 30;
    memset(indent, ' ', di);
    indent[di] = '\0';
    [out appendFormat:@"%s%@ f=(%.0f,%.0f,%.0f,%.0f) a=%.2f h=%d z=%.0f sc=%.2f sub=%lu\n",
     indent, NSStringFromClass([v class]),
     f.origin.x, f.origin.y, f.size.width, f.size.height,
     v.alpha, v.hidden, v.layer.zPosition, t.a, (unsigned long)v.subviews.count];
    (*lines)++;
    for (UIView *sub in v.subviews) PLAWalkAll(sub, depth + 1, out, lines, maxLines);
}

static int gWindowSnapCount = 0;
static void PLASnapshotAllWindows(const char *tag) {
    if (gWindowSnapCount >= 3) return;
    gWindowSnapCount++;
    NSMutableString *out = [NSMutableString string];
    int lines = 0;
    NSArray *wins = [UIApplication sharedApplication].windows;
    [out appendFormat:@"windows=%lu\n", (unsigned long)wins.count];
    for (UIWindow *w in wins) {
        if (lines >= 140) break;
        CGRect f = w.frame;
        [out appendFormat:@"WINDOW %@ f=(%.0f,%.0f,%.0f,%.0f) level=%.0f\n",
         NSStringFromClass([w class]), f.origin.x, f.origin.y, f.size.width, f.size.height, w.windowLevel];
        PLAWalkAll(w, 1, out, &lines, 140);
    }
    PLALog("=== WINDOW TREE #%d @ %s ===\n%s", gWindowSnapCount, tag, [out UTF8String]);
}

static int gSnapTestCount = 0;
static void PLATestSnapshot(void) {
    if (gSnapTestCount >= 2) return;
    gSnapTestCount++;
    UIWindow *w = [UIApplication sharedApplication].keyWindow;
    if (!w) { PLALog("SNAPSHOT TEST: no keyWindow"); return; }
    UIView *snap = [w snapshotViewAfterScreenUpdates:NO];
    if (!snap) { PLALog("SNAPSHOT TEST #%d: NIL", gSnapTestCount); return; }
    CGRect f = snap.frame;
    PLALog("SNAPSHOT TEST #%d: OK class=%s frame=(%.0f,%.0f,%.0f,%.0f) sub=%lu",
           gSnapTestCount, object_getClassName(snap),
           f.origin.x, f.origin.y, f.size.width, f.size.height,
           (unsigned long)snap.subviews.count);
}

#pragma mark - 观察 hook（原样调用原实现）

typedef struct {
    const char *cls;
    const char *sel;
    NSUInteger nargs;
    IMP orig;
    IMP replacement;
    BOOL ok;
} PLATarget;

static PLATarget *PLAFind(const char *cls, const char *sel);

#define PLA_HOOK0(FN, CLS, SELNAME) \
static void FN(id self, SEL _cmd) { \
    PLATarget *t = PLAFind(CLS, SELNAME); \
    PLALog("HIT %s %s self=%s", CLS, SELNAME, object_getClassName(self)); \
    if (t && t->ok && t->orig) ((void (*)(id, SEL))t->orig)(self, _cmd); \
}

#define PLA_HOOK1(FN, CLS, SELNAME) \
static void FN(id self, SEL _cmd, id arg) { \
    PLATarget *t = PLAFind(CLS, SELNAME); \
    const char *desc = arg ? [[arg description] UTF8String] : "(nil)"; \
    char buf[400]; \
    snprintf(buf, sizeof(buf), " arg=%.300s", desc ? desc : "(?)"); \
    PLALog("HIT %s %s self=%s%s", CLS, SELNAME, object_getClassName(self), buf); \
    if (t && t->ok && t->orig) ((void (*)(id, SEL, id))t->orig)(self, _cmd, arg); \
}

PLA_HOOK0(pla_uiAbort,        "SBUIAnimationController",              "_abortAnimation")
PLA_HOOK0(pla_uiCancel,       "SBUIAnimationController",              "cancelTransition")
PLA_HOOK1(pla_uiInterrupt,    "SBUIAnimationController",              "_didInterruptWithReason:")
PLA_HOOK0(pla_uiCleanup,      "SBUIAnimationController",              "_cleanupAnimation")
PLA_HOOK1(pla_txWillInterrupt,"SBToAppsWorkspaceTransaction",         "_willInterruptWithReason:")
PLA_HOOK1(pla_txDidInterrupt, "SBToAppsWorkspaceTransaction",         "_didInterruptWithReason:")
PLA_HOOK0(pla_txAnimFinish,   "SBToAppsWorkspaceTransaction",         "_animationDidFinish")
PLA_HOOK1(pla_wsWillInterrupt,"SBWorkspaceTransaction",               "_willInterruptForTransitionRequest:")
PLA_HOOK1(pla_wsDidInterrupt, "SBWorkspaceTransaction",               "_didInterruptForTransitionRequest:")
PLA_HOOK0(pla_hsCancel,       "SBHomeScreenIconTransitionAnimator",   "cancel")
PLA_HOOK0(pla_zoomCleanup,    "SBIconZoomAnimator",                   "_cleanupZoom")

static PLATarget gTargets[] = {
    {"SBUIAnimationController",            "_abortAnimation",                    2, NULL, (IMP)pla_uiAbort,         NO},
    {"SBUIAnimationController",            "cancelTransition",                   2, NULL, (IMP)pla_uiCancel,        NO},
    {"SBUIAnimationController",            "_didInterruptWithReason:",           3, NULL, (IMP)pla_uiInterrupt,     NO},
    {"SBUIAnimationController",            "_cleanupAnimation",                  2, NULL, (IMP)pla_uiCleanup,       NO},
    {"SBToAppsWorkspaceTransaction",       "_willInterruptWithReason:",          3, NULL, (IMP)pla_txWillInterrupt, NO},
    {"SBToAppsWorkspaceTransaction",       "_didInterruptWithReason:",           3, NULL, (IMP)pla_txDidInterrupt,  NO},
    {"SBToAppsWorkspaceTransaction",       "_animationDidFinish",                2, NULL, (IMP)pla_txAnimFinish,    NO},
    {"SBWorkspaceTransaction",             "_willInterruptForTransitionRequest:",3, NULL, (IMP)pla_wsWillInterrupt, NO},
    {"SBWorkspaceTransaction",             "_didInterruptForTransitionRequest:", 3, NULL, (IMP)pla_wsDidInterrupt,  NO},
    {"SBHomeScreenIconTransitionAnimator", "cancel",                             2, NULL, (IMP)pla_hsCancel,        NO},
    {"SBIconZoomAnimator",                 "_cleanupZoom",                       2, NULL, (IMP)pla_zoomCleanup,     NO},
};

static PLATarget *PLAFind(const char *cls, const char *sel) {
    for (unsigned i = 0; i < sizeof(gTargets) / sizeof(gTargets[0]); i++) {
        if (!strcmp(gTargets[i].cls, cls) && !strcmp(gTargets[i].sel, sel)) return &gTargets[i];
    }
    return NULL;
}

// 动画创建 hook：返回 id，必须原样返回 orig 的结果
static IMP gFluidInitOrig = NULL;
static int gInitProbeCount = 0;

static id pla_fluidInit(id self, SEL _cmd, id req, id settings, id block) {
    id result = nil;
    if (gFluidInitOrig) {
        result = ((id (*)(id, SEL, id, id, id))gFluidInitOrig)(self, _cmd, req, settings, block);
    }
    int n = ++gInitProbeCount;
    PLALog("HIT fluidInit #%d self=%s settings=%s block=%s result=%s", n,
           object_getClassName(self),
           settings ? object_getClassName(settings) : "(nil)",
           block ? object_getClassName(block) : "(nil)",
           result ? object_getClassName(result) : "(nil)");
    if (n <= 2) {
        PLALogAllIvarValues(settings, "BSAnimationSettings");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            PLASnapshotAllWindows("fluidInit+80ms");
            PLATestSnapshot();
        });
    }
    return result;
}

#pragma mark - 安装

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        gLogPath = PLAPickLogPath();
        PLALog("=== PLA targeted probe v0.3 loaded ===");
        PLALog("log path: %s", gLogPath ? gLogPath : "NONE");
        PLALog("iOS %s", [[[UIDevice currentDevice] systemVersion] UTF8String]);

        Class setC = objc_getClass("BSAnimationSettings");
        PLALog("BSAnimationSettings class exists=%d", setC != Nil);
        PLADumpMethods(setC, "BSAnimationSettings");
        PLADumpIvarsFull(setC, "BSAnimationSettings");

        Class swC = objc_getClass("SBUISwitcherAnimationController");
        Class flC = objc_getClass("SBFluidSwitcherAnimationController");
        PLALog("classes: fluid=%d switcher=%d", flC != Nil, swC != Nil);

        for (unsigned i = 0; i < sizeof(gTargets) / sizeof(gTargets[0]); i++) {
            PLATarget *t = &gTargets[i];
            Class cls = objc_getClass(t->cls);
            if (!cls) { PLALog("SKIP class missing: %s", t->cls); continue; }
            SEL sel = sel_registerName(t->sel);
            Method m = class_getInstanceMethod(cls, sel);
            if (!m) { PLALog("SKIP method missing: %s %s", t->cls, t->sel); continue; }
            if (method_getNumberOfArguments(m) != t->nargs) {
                PLALog("SKIP nargs: %s %s got=%lu want=%lu", t->cls, t->sel,
                       (unsigned long)method_getNumberOfArguments(m), (unsigned long)t->nargs);
                continue;
            }
            char *ret = method_copyReturnType(m);
            if (!ret || strcmp(ret, "v") != 0) {
                PLALog("SKIP return: %s %s (%s)", t->cls, t->sel, ret ? ret : "?");
                if (ret) free(ret);
                continue;
            }
            free(ret);
            if (t->nargs == 3) {
                char *argType = method_copyArgumentType(m, 2);
                if (!argType || argType[0] != '@') {
                    PLALog("SKIP arg type: %s %s (%s)", t->cls, t->sel, argType ? argType : "?");
                    if (argType) free(argType);
                    continue;
                }
                free(argType);
            }
            IMP old = method_setImplementation(m, t->replacement);
            if (!old) { PLALog("FAIL setImplementation: %s %s", t->cls, t->sel); continue; }
            t->orig = old;
            t->ok = YES;
            PLALog("HOOKED %s %s", t->cls, t->sel);
        }

        // 单独安装动画创建 hook（返回 id，不走 void 框架）
        if (flC) {
            SEL initSel = sel_registerName("initWithWorkspaceTransitionRequest:animationSettings:animationBlock:");
            Method initM = class_getInstanceMethod(flC, initSel);
            if (initM) {
                gFluidInitOrig = method_setImplementation(initM, (IMP)pla_fluidInit);
                PLALog("HOOKED fluidInit (id return, orig=%s)", gFluidInitOrig ? "OK" : "NIL");
            } else {
                PLALog("SKIP fluidInit: method missing");
            }
        }

        PLALog("=== PLA init done ===");
        NSString *boot = [NSString stringWithFormat:@"PLA v0.3 探测版\nlog: %s", gLogPath ? gLogPath : "none"];
        PLABootHud(boot);
    }
}

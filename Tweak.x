// ParallelLaunchAnimation — 验证版
// 原则：只观察，不改变任何系统行为。
// 所有替换函数都原样调用原 IMP，不改参数、不阻断、不提前返回。
// 只有方法存在 + 参数个数匹配 + 返回值为 void 时才替换，否则跳过并记录。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>

static const char * const kLogCandidates[] = {
    "/var/jb/var/mobile/Documents/PLA_debug.log",
    "/var/jb/var/mobile/PLA_debug.log",
    "/var/mobile/Documents/PLA_debug.log",
    "/var/jb/tmp/PLA_debug.log",
};
static const char *gLogPath = NULL;

static const char *PLAPickLogPath(void) {
    for (unsigned i = 0; i < sizeof(kLogCandidates) / sizeof(kLogCandidates[0]); i++) {
        FILE *f = fopen(kLogCandidates[i], "a");
        if (f) {
            fclose(f);
            return kLogCandidates[i];
        }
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

#pragma mark - 屏幕提示（辅助，不影响手势）

static UIView *gHud = nil;
static int gHudToken = 0;

static void PLAHud(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = [UIApplication sharedApplication].keyWindow;
        if (!w) return;
        CGFloat width = [UIScreen mainScreen].bounds.size.width - 16;
        if (!gHud || gHud.superview != w) {
            if (gHud) [gHud removeFromSuperview];
            gHud = [[UIView alloc] initWithFrame:CGRectMake(8, 50, width, 38)];
            gHud.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
            gHud.layer.cornerRadius = 6;
            gHud.clipsToBounds = YES;
            gHud.userInteractionEnabled = NO;
            UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(6, 2, width - 12, 15)];
            l.tag = 7;
            l.font = [UIFont systemFontOfSize:11];
            l.textColor = [UIColor yellowColor];
            l.adjustsFontSizeToFitWidth = YES;
            [gHud addSubview:l];
            UILabel *lp = [[UILabel alloc] initWithFrame:CGRectMake(6, 20, width - 12, 14)];
            lp.tag = 8;
            lp.font = [UIFont systemFontOfSize:9];
            lp.textColor = [UIColor whiteColor];
            lp.adjustsFontSizeToFitWidth = YES;
            lp.text = [NSString stringWithFormat:@"log: %s", gLogPath ? gLogPath : "none"];
            [gHud addSubview:lp];
            [w addSubview:gHud];
        }
        gHud.frame = CGRectMake(8, 50, width, 38);
        ((UILabel *)[gHud viewWithTag:7]).text = text;
        ((UILabel *)[gHud viewWithTag:8]).text = [NSString stringWithFormat:@"log: %s", gLogPath ? gLogPath : "none"];
        [w bringSubviewToFront:gHud];
        int token = ++gHudToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (token == gHudToken) [gHud removeFromSuperview];
        });
    });
}

#pragma mark - 观察用的只读工具

static void PLAWalkView(UIView *v, int depth, NSMutableString *out, int *lines) {
    if (!v || depth > 9 || *lines > 40) return;
    NSString *cn = NSStringFromClass([v class]);
    if ([cn rangeOfString:@"Zoom"].location != NSNotFound ||
        [cn rangeOfString:@"Animator"].location != NSNotFound ||
        [cn rangeOfString:@"IconView"].location != NSNotFound) {
        CGRect f = v.frame;
        [out appendFormat:@"%*s%@ frame=(%.0f,%.0f,%.0f,%.0f) alpha=%.2f hidden=%d anchor=%.2f,%.2f\n",
         depth * 2, "", cn, f.origin.x, f.origin.y, f.size.width, f.size.height,
         v.alpha, v.hidden, v.layer.anchorPoint.x, v.layer.anchorPoint.y];
        (*lines)++;
    }
    for (UIView *sub in v.subviews) {
        PLAWalkView(sub, depth + 1, out, lines);
    }
}

static void PLALogViewState(void) {
    NSMutableString *out = [NSMutableString string];
    int lines = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        PLAWalkView(w, 0, out, &lines);
    }
    if (lines == 0) [out appendString:@"(no Zoom/Animator/IconView in window tree)"];
    PLALog("views: %s", [out UTF8String]);
}

static void PLADumpIvars(Class cls, const char *label) {
    if (!cls) return;
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(cls, &n);
    if (!ivs) return;
    PLALog("=== ivars %s (%u total) ===", label, n);
    for (unsigned int i = 0; i < n; i++) {
        const char *nm = ivar_getName(ivs[i]);
        const char *ty = ivar_getTypeEncoding(ivs[i]);
        if (strstr(nm, "anim") || strstr(nm, "zoom") || strstr(nm, "view") ||
            strstr(nm, "transition") || strstr(nm, "container")) {
            PLALog("  %s : %s", nm, ty ? ty : "?");
        }
    }
    free(ivs);
}

static void PLAProbe(Class cls, const char *selName) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName(selName));
    if (!m) {
        PLALog("probe %s %s: MISSING", class_getName(cls), selName);
        return;
    }
    PLALog("probe %s %s: nargs=%u type=%s", class_getName(cls), selName,
           (unsigned)method_getNumberOfArguments(m),
           method_getTypeEncoding(m) ? method_getTypeEncoding(m) : "?");
}

#pragma mark - 目标表

typedef struct {
    const char *cls;
    const char *sel;
    NSUInteger nargs;      // 含 self 与 _cmd
    BOOL hud;
    IMP orig;
    IMP replacement;
    BOOL ok;
} PLATarget;

static PLATarget *PLAFind(const char *cls, const char *sel);

#define PLA_HOOK0(FN, CLS, SELNAME) \
static void FN(id self, SEL _cmd) { \
    PLATarget *t = PLAFind(CLS, SELNAME); \
    PLALog("HIT %s %s self=%s", CLS, SELNAME, object_getClassName(self)); \
    PLALogViewState(); \
    if (t && t->hud) PLAHud([NSString stringWithFormat:@"PLA %s", SELNAME]); \
    if (t && t->ok && t->orig) ((void (*)(id, SEL))t->orig)(self, _cmd); \
}

#define PLA_HOOK1(FN, CLS, SELNAME) \
static void FN(id self, SEL _cmd, id arg) { \
    PLATarget *t = PLAFind(CLS, SELNAME); \
    const char *desc = arg ? [[arg description] UTF8String] : "(nil)"; \
    PLALog("HIT %s %s self=%s arg=%s", CLS, SELNAME, object_getClassName(self), desc ? desc : "(?)"); \
    PLALogViewState(); \
    if (t && t->hud) PLAHud([NSString stringWithFormat:@"PLA %s", SELNAME]); \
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
    {"SBUIAnimationController",            "_abortAnimation",                    2, YES, NULL, (IMP)pla_uiAbort,         NO},
    {"SBUIAnimationController",            "cancelTransition",                   2, YES, NULL, (IMP)pla_uiCancel,        NO},
    {"SBUIAnimationController",            "_didInterruptWithReason:",           3, YES, NULL, (IMP)pla_uiInterrupt,     NO},
    {"SBUIAnimationController",            "_cleanupAnimation",                  2, NO,  NULL, (IMP)pla_uiCleanup,       NO},
    {"SBToAppsWorkspaceTransaction",       "_willInterruptWithReason:",          3, YES, NULL, (IMP)pla_txWillInterrupt,NO},
    {"SBToAppsWorkspaceTransaction",       "_didInterruptWithReason:",           3, YES, NULL, (IMP)pla_txDidInterrupt, NO},
    {"SBToAppsWorkspaceTransaction",       "_animationDidFinish",                2, NO,  NULL, (IMP)pla_txAnimFinish,   NO},
    {"SBWorkspaceTransaction",             "_willInterruptForTransitionRequest:",3, YES, NULL, (IMP)pla_wsWillInterrupt,NO},
    {"SBWorkspaceTransaction",             "_didInterruptForTransitionRequest:", 3, YES, NULL, (IMP)pla_wsDidInterrupt, NO},
    {"SBHomeScreenIconTransitionAnimator", "cancel",                             2, YES, NULL, (IMP)pla_hsCancel,        NO},
    {"SBIconZoomAnimator",                 "_cleanupZoom",                       2, YES, NULL, (IMP)pla_zoomCleanup,     NO},
};

static PLATarget *PLAFind(const char *cls, const char *sel) {
    for (unsigned i = 0; i < sizeof(gTargets) / sizeof(gTargets[0]); i++) {
        if (!strcmp(gTargets[i].cls, cls) && !strcmp(gTargets[i].sel, sel)) {
            return &gTargets[i];
        }
    }
    return NULL;
}

#pragma mark - 安装

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        gLogPath = PLAPickLogPath();
        PLALog("=== PLA verification build loaded ===");
        PLALog("log path: %s", gLogPath ? gLogPath : "NONE (no writable candidate)");
        PLALog("iOS %s", [[[UIDevice currentDevice] systemVersion] UTF8String]);

        Class uiC  = objc_getClass("SBUIAnimationController");
        Class txC  = objc_getClass("SBToAppsWorkspaceTransaction");
        Class wsC  = objc_getClass("SBWorkspaceTransaction");
        Class hsC  = objc_getClass("SBHomeScreenIconTransitionAnimator");
        Class zoomC= objc_getClass("SBIconZoomAnimator");

        PLALog("classes: ui=%d tx=%d ws=%d hs=%d zoom=%d",
               uiC != Nil, txC != Nil, wsC != Nil, hsC != Nil, zoomC != Nil);

        // 只读探测：拿到不确定 ABI 的方法的真实类型编码，供后续版本使用。
        PLAProbe(hsC,  "cancelTransition:withCompletionSpeed:completionCurve:");
        PLAProbe(hsC,  "animationEnded:");
        PLAProbe(hsC,  "iconAnimatorWasInvalidated:");
        PLAProbe(uiC,  "isReasonableMomentToInterrupt");
        PLAProbe(uiC,  "_transitionAnimator");
        PLAProbe(zoomC,"_setAnimationFraction:");
        PLAProbe(zoomC,"_invalidateAnimationForSignificantIconModelChangesForReason:");
        PLAProbe(zoomC,"isPastPointOfNoReturn");

        PLADumpIvars(uiC,   "SBUIAnimationController");
        PLADumpIvars(txC,   "SBToAppsWorkspaceTransaction");
        PLADumpIvars(hsC,   "SBHomeScreenIconTransitionAnimator");
        PLADumpIvars(zoomC, "SBIconZoomAnimator");

        for (unsigned i = 0; i < sizeof(gTargets) / sizeof(gTargets[0]); i++) {
            PLATarget *t = &gTargets[i];
            Class cls = objc_getClass(t->cls);
            if (!cls) {
                PLALog("SKIP class missing: %s", t->cls);
                continue;
            }
            SEL sel = sel_registerName(t->sel);
            Method m = class_getInstanceMethod(cls, sel);
            if (!m) {
                PLALog("SKIP method missing: %s %s", t->cls, t->sel);
                continue;
            }
            NSUInteger n = method_getNumberOfArguments(m);
            if (n != t->nargs) {
                PLALog("SKIP nargs mismatch: %s %s got=%lu want=%lu type=%s",
                       t->cls, t->sel, (unsigned long)n, (unsigned long)t->nargs,
                       method_getTypeEncoding(m) ? method_getTypeEncoding(m) : "?");
                continue;
            }
            char *ret = method_copyReturnType(m);
            if (!ret || strcmp(ret, "v") != 0) {
                PLALog("SKIP return type: %s %s (%s)", t->cls, t->sel, ret ? ret : "?");
                if (ret) free(ret);
                continue;
            }
            free(ret);

            // 单参数 hook 只接受对象参数，避免把 scalar/struct 当 id 读日志导致崩溃。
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
            if (!old) {
                PLALog("FAIL setImplementation: %s %s", t->cls, t->sel);
                continue;
            }
            t->orig = old;
            t->ok = YES;
            PLALog("HOOKED %s %s (nargs=%lu)", t->cls, t->sel, (unsigned long)n);
        }
        PLALog("=== PLA init done ===");
    }
}

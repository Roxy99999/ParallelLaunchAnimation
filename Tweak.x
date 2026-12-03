// ParallelLaunchAnimation — 增强探测版 v0.2
// 原则：只读观察，不改变任何系统行为。
// 所有替换函数都原样调用原 IMP，不改参数、不阻断、不提前返回。
// 本版新增：展开 _transitionContainer 完整视图树、dump Fluid Switcher 相关类的方法与 ivar、
//          读取动画进度数值 ivar。日志量受控：视图树快照最多 4 次。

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

#pragma mark - 屏幕提示（只在初始化显示一次，减少打扰）

static UIView *gHud = nil;

static void PLABootHud(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = [UIApplication sharedApplication].keyWindow;
        if (!w) return;
        CGFloat width = [UIScreen mainScreen].bounds.size.width - 16;
        gHud = [[UIView alloc] initWithFrame:CGRectMake(8, 50, width, 36)];
        gHud.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
        gHud.layer.cornerRadius = 6;
        gHud.clipsToBounds = YES;
        gHud.userInteractionEnabled = NO;
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectInset(gHud.bounds, 6, 2)];
        l.font = [UIFont systemFontOfSize:10];
        l.textColor = [UIColor yellowColor];
        l.numberOfLines = 2;
        l.adjustsFontSizeToFitWidth = YES;
        l.text = text;
        [gHud addSubview:l];
        [w addSubview:gHud];
        [w bringSubviewToFront:gHud];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [gHud removeFromSuperview];
            gHud = nil;
        });
    });
}

#pragma mark - 反射工具

static Ivar PLAFindIvar(Class cls, const char *name) {
    while (cls) {
        Ivar iv = class_getInstanceVariable(cls, name);
        if (iv) return iv;
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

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

// dump 类方法签名（含继承链），只保留动画相关关键词，限量
static void PLADumpMethods(Class cls, const char *label) {
    if (!cls) return;
    NSMutableString *out = [NSMutableString string];
    int lines = 0;
    Class cur = cls;
    while (cur && cur != [NSObject class] && lines < 80) {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cur, &n);
        [out appendFormat:@"--- %s methods ---\n", class_getName(cur)];
        for (unsigned i = 0; i < n && lines < 80; i++) {
            const char *nm = sel_getName(method_getName(ms[i]));
            if (!nm) continue;
            if (strstr(nm, "anim") || strstr(nm, "fraction") || strstr(nm, "zoom") ||
                strstr(nm, "scale") || strstr(nm, "transform") || strstr(nm, "cancel") ||
                strstr(nm, "interrupt") || strstr(nm, "cleanup") || strstr(nm, "progress") ||
                strstr(nm, "snapshot") || strstr(nm, "finish") || strstr(nm, "complete") ||
                strstr(nm, "invalid") || strstr(nm, "active") || strstr(nm, "state") ||
                strstr(nm, "percent")) {
                [out appendFormat:@"  %s ", nm];
                PLAAppendType(out, method_getTypeEncoding(ms[i]));
                [out appendString:@"\n"];
                lines++;
            }
        }
        free(ms);
        cur = class_getSuperclass(cur);
    }
    PLALog("=== METHODS %s ===\n%s", label, [out UTF8String]);
}

// dump 全部 ivar（含继承链），限量
static void PLADumpIvarsFull(Class cls, const char *label) {
    if (!cls) return;
    NSMutableString *out = [NSMutableString string];
    int lines = 0;
    Class cur = cls;
    while (cur && cur != [NSObject class] && lines < 100) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cur, &n);
        [out appendFormat:@"--- %s ivars (%u) ---\n", class_getName(cur), n];
        for (unsigned i = 0; i < n && lines < 100; i++) {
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

// 读取动画进度相关的数值 ivar（KVC，带异常保护）
static void PLALogNumericIvars(id obj) {
    if (!obj) return;
    NSMutableString *out = [NSMutableString string];
    Class cur = object_getClass(obj);
    while (cur && cur != [NSObject class]) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cur, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *nm = ivar_getName(ivs[i]);
            const char *ty = ivar_getTypeEncoding(ivs[i]);
            if (!nm || !ty) continue;
            char k = ty[0];
            BOOL numeric = (k == 'f' || k == 'd' || k == 'i' || k == 'l' || k == 'q' ||
                            k == 'I' || k == 'L' || k == 'Q' || k == 's' || k == 'S' ||
                            k == 'B' || k == 'c' || k == 'C');
            BOOL interesting = (strstr(nm, "fraction") || strstr(nm, "progress") ||
                                strstr(nm, "duration") || strstr(nm, "scale") ||
                                strstr(nm, "percent") || strstr(nm, "state") ||
                                strstr(nm, "time"));
            if (numeric && interesting) {
                id val = nil;
                @try { val = [obj valueForKey:[NSString stringWithUTF8String:nm]]; }
                @catch (NSException *e) { val = nil; }
                if (!val && nm[0] == '_') {
                    @try { val = [obj valueForKey:[NSString stringWithUTF8String:nm + 1]]; }
                    @catch (NSException *e) { val = nil; }
                }
                [out appendFormat:@"  %s : %c = %s\n", nm, k,
                 val ? [[val description] UTF8String] : "(unreadable)"];
            }
        }
        free(ivs);
        cur = class_getSuperclass(cur);
    }
    if (out.length) PLALog("numeric ivars of %s:\n%s", object_getClassName(obj), [out UTF8String]);
}

#pragma mark - 完整视图树（不受类名过滤）

static void PLAWalkAll(UIView *v, int depth, NSMutableString *out, int *lines, int maxLines) {
    if (!v || depth > 12 || *lines >= maxLines) return;
    CGRect f = v.frame;
    CGAffineTransform t = v.transform;
    char indent[32];
    int di = depth * 2;
    if (di > 30) di = 30;
    memset(indent, ' ', di);
    indent[di] = '\0';
    [out appendFormat:@"%s%@ f=(%.0f,%.0f,%.0f,%.0f) b=(%.0f,%.0f) a=%.2f h=%d z=%.0f pos=%.2f,%.2f sc=%.2f,%.2f sub=%lu\n",
     indent, NSStringFromClass([v class]),
     f.origin.x, f.origin.y, f.size.width, f.size.height,
     v.bounds.size.width, v.bounds.size.height,
     v.alpha, v.hidden, v.layer.zPosition, t.tx, t.ty, t.a, t.d,
     (unsigned long)v.subviews.count];
    (*lines)++;
    for (UIView *sub in v.subviews) PLAWalkAll(sub, depth + 1, out, lines, maxLines);
}

// 抓一次快照：controller 的视图树 + 进度 ivar
static int gSnapshotCount = 0;
static void PLASnapshot(id controller, const char *tag) {
    if (gSnapshotCount >= 4) return;
    gSnapshotCount++;
    NSMutableString *out = [NSMutableString string];
    int lines = 0;
    [out appendFormat:@"controller=%s\n", object_getClassName(controller)];

    Ivar cv = PLAFindIvar(object_getClass(controller), "_transitionContainer");
    UIView *container = cv ? object_getIvar(controller, cv) : nil;
    [out appendFormat:@"_transitionContainer=%s\n",
     container ? [NSStringFromClass([container class]) UTF8String] : "(nil)"];
    if (container) PLAWalkAll(container, 0, out, &lines, 160);

    Ivar wv = PLAFindIvar(object_getClass(controller), "_transitionWindow");
    UIView *win = wv ? object_getIvar(controller, wv) : nil;
    if (win && lines < 200) {
        [out appendFormat:@"_transitionWindow=%s\n", [NSStringFromClass([win class]) UTF8String]];
        PLAWalkAll(win, 0, out, &lines, 200);
    }

    PLALog("=== SNAPSHOT #%d @ %s ===\n%s", gSnapshotCount, tag, [out UTF8String]);
    PLALogNumericIvars(controller);

    // 只读 getter：系统是否认为此刻可打断
    SEL rs = sel_registerName("isReasonableMomentToInterrupt");
    if ([controller respondsToSelector:rs]) {
        BOOL reasonable = ((BOOL (*)(id, SEL))objc_msgSend)(controller, rs);
        PLALog("SNAP isReasonableMomentToInterrupt=%d", reasonable);
    }
}

#pragma mark - 观察用 hook（原样调用原实现）

typedef struct {
    const char *cls;
    const char *sel;
    NSUInteger nargs;
    IMP orig;
    IMP replacement;
    BOOL ok;
} PLATarget;

static PLATarget *PLAFind(const char *cls, const char *sel);

#define PLA_LOG_HIT(CLS, SELNAME, SELF, ARG) \
    PLALog("HIT %s %s self=%s%s", CLS, SELNAME, object_getClassName(SELF), ARG);

#define PLA_HOOK0(FN, CLS, SELNAME) \
static void FN(id self, SEL _cmd) { \
    PLATarget *t = PLAFind(CLS, SELNAME); \
    PLA_LOG_HIT(CLS, SELNAME, self, "") \
    if (t && t->ok && t->orig) ((void (*)(id, SEL))t->orig)(self, _cmd); \
}

#define PLA_HOOK1(FN, CLS, SELNAME) \
static void FN(id self, SEL _cmd, id arg) { \
    PLATarget *t = PLAFind(CLS, SELNAME); \
    const char *desc = arg ? [[arg description] UTF8String] : "(nil)"; \
    char buf[512]; \
    snprintf(buf, sizeof(buf), " arg=%s", desc ? desc : "(?)"); \
    PLA_LOG_HIT(CLS, SELNAME, self, buf) \
    if (t && t->ok && t->orig) ((void (*)(id, SEL, id))t->orig)(self, _cmd, arg); \
}

// 打断瞬间抓快照（抓完再原样调用 orig）
#define PLA_HOOK_SNAP(FN, CLS, SELNAME) \
static void FN(id self, SEL _cmd) { \
    PLATarget *t = PLAFind(CLS, SELNAME); \
    PLA_LOG_HIT(CLS, SELNAME, self, "") \
    PLASnapshot(self, SELNAME); \
    if (t && t->ok && t->orig) ((void (*)(id, SEL))t->orig)(self, _cmd); \
}

PLA_HOOK0(pla_uiAbort,        "SBUIAnimationController",              "_abortAnimation")
PLA_HOOK0(pla_uiCancel,       "SBUIAnimationController",              "cancelTransition")
PLA_HOOK1(pla_uiInterrupt,    "SBUIAnimationController",              "_didInterruptWithReason:")
PLA_HOOK_SNAP(pla_uiCleanup,  "SBUIAnimationController",              "_cleanupAnimation")
PLA_HOOK1(pla_txDidInterrupt, "SBToAppsWorkspaceTransaction",         "_didInterruptWithReason:")
PLA_HOOK0(pla_txAnimFinish,   "SBToAppsWorkspaceTransaction",         "_animationDidFinish")
PLA_HOOK1(pla_wsWillInterrupt,"SBWorkspaceTransaction",               "_willInterruptForTransitionRequest:")
PLA_HOOK1(pla_wsDidInterrupt, "SBWorkspaceTransaction",               "_didInterruptForTransitionRequest:")
PLA_HOOK0(pla_hsCancel,       "SBHomeScreenIconTransitionAnimator",   "cancel")
PLA_HOOK_SNAP(pla_zoomCleanup,"SBIconZoomAnimator",                   "_cleanupZoom")

// 当 transaction 被标记打断时，从它里面取 animationController 抓一次快照
static void pla_txWillInterruptSnap(id self, SEL _cmd, id arg) {
    PLATarget *t = PLAFind("SBToAppsWorkspaceTransaction", "_willInterruptWithReason:");
    const char *desc = arg ? [[arg description] UTF8String] : "(nil)";
    char buf[512];
    snprintf(buf, sizeof(buf), " arg=%s", desc ? desc : "(?)");
    PLA_LOG_HIT("SBToAppsWorkspaceTransaction", "_willInterruptWithReason:", self, buf)
    Ivar av = PLAFindIvar(object_getClass(self), "_animationController");
    id controller = av ? object_getIvar(self, av) : nil;
    if (controller) PLASnapshot(controller, "txWillInterrupt->_animationController");
    if (t && t->ok && t->orig) ((void (*)(id, SEL, id))t->orig)(self, _cmd, arg);
}

static PLATarget gTargets[] = {
    {"SBUIAnimationController",            "_abortAnimation",                    2, NULL, (IMP)pla_uiAbort,         NO},
    {"SBUIAnimationController",            "cancelTransition",                   2, NULL, (IMP)pla_uiCancel,        NO},
    {"SBUIAnimationController",            "_didInterruptWithReason:",           3, NULL, (IMP)pla_uiInterrupt,     NO},
    {"SBUIAnimationController",            "_cleanupAnimation",                  2, NULL, (IMP)pla_uiCleanup,       NO},
    {"SBToAppsWorkspaceTransaction",       "_willInterruptWithReason:",          3, NULL, (IMP)pla_txWillInterruptSnap, NO},
    {"SBToAppsWorkspaceTransaction",       "_didInterruptWithReason:",           3, NULL, (IMP)pla_txDidInterrupt, NO},
    {"SBToAppsWorkspaceTransaction",       "_animationDidFinish",                2, NULL, (IMP)pla_txAnimFinish,   NO},
    {"SBWorkspaceTransaction",             "_willInterruptForTransitionRequest:",3, NULL, (IMP)pla_wsWillInterrupt,NO},
    {"SBWorkspaceTransaction",             "_didInterruptForTransitionRequest:", 3, NULL, (IMP)pla_wsDidInterrupt, NO},
    {"SBHomeScreenIconTransitionAnimator", "cancel",                             2, NULL, (IMP)pla_hsCancel,        NO},
    {"SBIconZoomAnimator",                 "_cleanupZoom",                       2, NULL, (IMP)pla_zoomCleanup,     NO},
};

static PLATarget *PLAFind(const char *cls, const char *sel) {
    for (unsigned i = 0; i < sizeof(gTargets) / sizeof(gTargets[0]); i++) {
        if (!strcmp(gTargets[i].cls, cls) && !strcmp(gTargets[i].sel, sel)) return &gTargets[i];
    }
    return NULL;
}

static void PLAProbe(Class cls, const char *selName) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName(selName));
    if (!m) { PLALog("probe %s %s: MISSING", class_getName(cls), selName); return; }
    PLALog("probe %s %s: nargs=%u type=%s", class_getName(cls), selName,
           (unsigned)method_getNumberOfArguments(m),
           method_getTypeEncoding(m) ? method_getTypeEncoding(m) : "?");
}

#pragma mark - 安装

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        gLogPath = PLAPickLogPath();
        PLALog("=== PLA enhanced probe v0.2 loaded ===");
        PLALog("log path: %s", gLogPath ? gLogPath : "NONE");
        PLALog("iOS %s", [[[UIDevice currentDevice] systemVersion] UTF8String]);

        Class uiC   = objc_getClass("SBUIAnimationController");
        Class swC   = objc_getClass("SBUISwitcherAnimationController");
        Class flC   = objc_getClass("SBFluidSwitcherAnimationController");
        Class txC   = objc_getClass("SBToAppsWorkspaceTransaction");
        Class wsC   = objc_getClass("SBWorkspaceTransaction");
        Class hsC   = objc_getClass("SBHomeScreenIconTransitionAnimator");
        Class zoomC = objc_getClass("SBIconZoomAnimator");
        PLALog("classes: ui=%d switcher=%d fluid=%d tx=%d ws=%d hs=%d zoom=%d",
               uiC != Nil, swC != Nil, flC != Nil, txC != Nil, wsC != Nil, hsC != Nil, zoomC != Nil);

        // 关键：dump Fluid Switcher 动画类的方法与 ivar，供正式版锁定目标
        PLADumpMethods(flC, "SBFluidSwitcherAnimationController");
        PLADumpMethods(swC, "SBUISwitcherAnimationController");
        PLADumpMethods(zoomC, "SBIconZoomAnimator");
        PLADumpIvarsFull(flC, "SBFluidSwitcherAnimationController");
        PLADumpIvarsFull(zoomC, "SBIconZoomAnimator");

        PLAProbe(flC,  "isReasonableMomentToInterrupt");
        PLAProbe(flC,  "_transitionAnimator");
        PLAProbe(zoomC,"_setAnimationFraction:");
        PLAProbe(zoomC,"isPastPointOfNoReturn");
        PLAProbe(uiC,  "_cleanupAnimation");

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
        PLALog("=== PLA init done ===");

        NSString *boot = [NSString stringWithFormat:@"PLA v0.2 探测版\nlog: %s", gLogPath ? gLogPath : "none"];
        PLABootHud(boot);
    }
}

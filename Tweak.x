// ParallelLaunchAnimation — v4.0 纯探测版（不改任何行为）
//
// 目的：前 6 版全失败，根因是我们抓的视图 layer 上 anims=0——
// iOS 15 Fluid Switcher 动画不是 layer CAAnimation，而是 animator 逐帧驱动。
// 本版【只 hook 记录，orig 立刻透传；不摘视图、不延迟、不返回假值、不改状态】。
// 目标：抓出真正驱动动画的 animator 对象、它的类/ivar/状态、以及点 B 打断瞬间
//       动画控制器 _cleanupAnimation 前内部到底有什么。
//
// 安全：
//  - 所有 hook 先记录再原样调 orig，不等不拦截。
//  - 开关 enabled=NO 或 .pla_disabled 存在则完全不做任何事（只透传）。
//  - 所有 dump 用 @try/@catch 包住，限制深度和数量，不刷屏。
//  - 日志：/var/jb/var/mobile/PLA_v40.log

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v40.log",
    "/var/jb/var/mobile/Documents/PLA_v40.log",
    "/var/jb/tmp/PLA_v40.log",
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

#pragma mark - 开关（实时生效）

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

static void PLAPrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef ui) {
    gEnabled = PLAReadEnabled();
    PLALog("prefs changed -> enabled=%d", gEnabled);
}

#pragma mark - 安全 dump 工具

// 打印一个对象的类名 + description（截断，避免刷屏）
static void PLADesc(id obj, const char *tag) {
    if (!obj) { PLALog("%s: (nil)", tag); return; }
    @try {
        const char *cn = object_getClassName(obj) ?: "?";
        NSString *d = [obj description];
        const char *ds = d ? [d UTF8String] : "";
        if (strlen(ds) > 180) {
            char buf[181]; memcpy(buf, ds, 180); buf[180] = 0;
            PLALog("%s: cls=%s desc=%.180s...", tag, cn, buf);
        } else {
            PLALog("%s: cls=%s desc=%s", tag, cn, ds);
        }
    } @catch (NSException *e) {
        PLALog("%s: cls=%s desc=<exception %s>", tag, object_getClassName(obj) ?: "?", [[e reason] UTF8String]);
    }
}

// dump 一个类的方法列表（只列名字含动画相关关键字的，避免刷屏）
static void PLADumpMethods(Class cls) {
    if (!cls) return;
    @try {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cls, &n);
        PLALog("--- methods %s (%u) ---", class_getName(cls), n);
        for (unsigned i = 0; i < n; i++) {
            const char *name = sel_getName(method_getName(ms[i]));
            const char *ty = method_getTypeEncoding(ms[i]);
            PLALog("  m %s %s", name, ty ?: "");
        }
        free(ms);
    } @catch (NSException *e) {
        PLALog("dumpMethods exception: %s", [[e reason] UTF8String]);
    }
}

// dump 一个对象的 ivar 值（重点找 animator）
static void PLADumpIvars(id obj, const char *tag) {
    if (!obj) { PLALog("%s ivars: (nil)", tag); return; }
    @try {
        Class cls = object_getClass(obj);
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cls, &n);
        PLALog("--- %s ivars cls=%s (%u) ---", tag, class_getName(cls), n);
        for (unsigned i = 0; i < n; i++) {
            const char *iname = ivar_getName(ivs[i]);
            const char *itype = ivar_getTypeEncoding(ivs[i]);
            @try {
                if (itype && itype[0] == '@') {
                    id val = object_getIvar(obj, ivs[i]);
                    if (val) {
                        const char *vcn = object_getClassName(val) ?: "?";
                        // 重点标注 animator / property animator / 动画相关对象
                        BOOL hot = (strstr(vcn, "Animator") || strstr(vcn, "Animation") ||
                                    strstr(vcn, "Property") || strstr(vcn, "Spring") ||
                                    strstr(iname, "anim") || strstr(iname, "Anim"));
                        PLALog("  %s iv %s : %s = <%s>%s", hot ? "★" : " ", iname, itype, vcn, hot ? "  <<< HOT" : "");
                    } else {
                        PLALog("    iv %s : %s = nil", iname, itype);
                    }
                } else {
                    PLALog("    iv %s : %s", iname, itype);
                }
            } @catch (NSException *e) {
                PLALog("    iv %s : %s <read exception>", iname, itype);
            }
        }
        free(ivs);
    } @catch (NSException *e) {
        PLALog("dumpIvars exception: %s", [[e reason] UTF8String]);
    }
}

// dump 一个 view 及其 layer 的动画（递归，限深）
static void PLADumpViewAnim(UIView *v, int depth, int *count) {
    if (!v || depth > 6 || *count > 40) return;
    @try {
        CALayer *layer = [v layer];
        NSArray *keys = [layer animationKeys];
        if (keys.count > 0 || depth <= 2) {
            const char *cn = object_getClassName(v) ?: "?";
            CGRect f = [v frame];
            PLALog("  [d%d] %s f=(%.0f,%.0f,%.0f,%.0f) hidden=%d alpha=%.2f layerAnims=%lu",
                   depth, cn, f.origin.x, f.origin.y, f.size.width, f.size.height,
                   [v isHidden], [v alpha], (unsigned long)keys.count);
            if (keys.count > 0) {
                for (NSString *k in keys) {
                    @try {
                        CAAnimation *a = [layer animationForKey:k];
                        PLALog("      anim key=%s cls=%s", [k UTF8String] ?: "?", a ? object_getClassName(a) : "?");
                        (*count)++;
                    } @catch (NSException *e) {}
                }
            }
        }
        for (UIView *sub in [v subviews]) PLADumpViewAnim(sub, depth + 1, count);
    } @catch (NSException *e) {
        PLALog("dumpViewAnim exception: %s", [[e reason] UTF8String]);
    }
}

// 找切换器窗口
static UIWindow *PLAFindSwitcherWindow(void) {
    @try {
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
            const char *cn = object_getClassName(w);
            if (cn && strcmp(cn, "SBMainSwitcherWindow") == 0) return w;
        }
    } @catch (NSException *e) {}
    return nil;
}

#pragma mark - hook 安装器（通用：记录 orig 后原样透传，不改行为）

static IMP PLAInstallVoid1(const char *clsName, const char *selName, IMP repl) {
    Class cls = objc_getClass(clsName);
    if (!cls) { PLALog("skip class %s", clsName); return NULL; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip method %s %s", clsName, selName); return NULL; }
    if (method_getNumberOfArguments(m) != 3) { PLALog("skip nargs %s %s", clsName, selName); return NULL; }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { PLALog("skip return %s %s", clsName, selName); return NULL; }
    IMP orig = method_setImplementation(m, repl);
    PLALog("hooked %s %s %s", clsName, selName, orig ? "OK" : "NIL");
    return orig;
}

#pragma mark - 各 hook（全部先记录，再原样调 orig）

static IMP gOrigWillInt = NULL;
static int gInterruptCount = 0;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    if (gEnabled) {
        @try {
            gInterruptCount++;
            const char *cls = object_getClassName(self) ?: "?";
            id lbl = nil;
            @try { lbl = [req valueForKey:@"_eventLabel"]; } @catch (NSException *e) {}
            NSString *label = [lbl isKindOfClass:[NSString class]] ? (NSString *)lbl : nil;
            const char *ls = label ? [label UTF8String] : "?";
            PLALog("### #%d _willInterrupt self=%s label=%s", gInterruptCount, cls, ls);

            // 点 B 打断 A：label 是 IconLaunch
            if (label && [label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"]) {
                PLALog(">>> POINT B: dump animator-related state (read-only)");
                // dump 当前所有窗口的类
                @try {
                    int idx = 0;
                    for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
                        PLALog("  window[%d] %s level=%.0f hidden=%d", idx++,
                               object_getClassName(w) ?: "?", [w windowLevel], [w isHidden]);
                    }
                } @catch (NSException *e) {}
                // dump 切换器窗口的 view/layer 动画树
                UIWindow *sw = PLAFindSwitcherWindow();
                if (sw) {
                    int cnt = 0;
                    PLADumpViewAnim(sw, 0, &cnt);
                } else {
                    PLALog("  no switcher window");
                }
            }
        } @catch (NSException *e) {
            PLALog("willInterrupt dump exception: %s", [[e reason] UTF8String]);
        }
    }
    // 原样透传，不改任何行为
    if (gOrigWillInt) ((void (*)(id, SEL, id))gOrigWillInt)(self, _cmd, req);
}

static IMP gOrigCleanup = NULL;
static int gCleanupCount = 0;

static void pla_cleanup(id self, SEL _cmd) {
    if (gEnabled) {
        @try {
            gCleanupCount++;
            const char *cls = object_getClassName(self) ?: "?";
            // 只在动画控制器上 dump，且限前 3 次，避免刷屏
            BOOL isAnim = (strstr(cls, "AnimationController") || strstr(cls, "Animator"));
            if (isAnim && gCleanupCount <= 12) {
                PLALog("### _cleanupAnimation #%d self=%s", gCleanupCount, cls);
                PLADumpIvars(self, "ANIMCTRL");
                // 尝试读 _transitionAnimator（如果存在）
                @try {
                    SEL ta = sel_registerName("_transitionAnimator");
                    if ([self respondsToSelector:ta]) {
                        id animator = ((id (*)(id, SEL))objc_msgSend)(self, ta);
                        PLADesc(animator, "  _transitionAnimator");
                        if (animator) PLADumpIvars(animator, "ANIMATOR");
                    }
                } @catch (NSException *e) {
                    PLALog("  _transitionAnimator read exception: %s", [[e reason] UTF8String]);
                }
            }
        } @catch (NSException *e) {
            PLALog("cleanup dump exception: %s", [[e reason] UTF8String]);
        }
    }
    if (gOrigCleanup) ((void (*)(id, SEL))gOrigCleanup)(self, _cmd);
}

static IMP gOrigCancel = NULL;

static void pla_iconCancel(id self, SEL _cmd) {
    if (gEnabled) {
        PLALog("### SBHomeScreenIconTransitionAnimator cancel HIT");
        PLADumpIvars(self, "ICONCANCEL");
    }
    if (gOrigCancel) ((void (*)(id, SEL))gOrigCancel)(self, _cmd);
}

static IMP gOrigAbort = NULL;

static void pla_abort(id self, SEL _cmd) {
    if (gEnabled) {
        const char *cls = object_getClassName(self) ?: "?";
        PLALog("### _abortAnimation HIT self=%s", cls);
        PLADumpIvars(self, "ABORT");
    }
    if (gOrigAbort) ((void (*)(id, SEL))gOrigAbort)(self, _cmd);
}

#pragma mark - init

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        PLAInitLog();
        gEnabled = PLAReadEnabled() &&
            ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v4.0 PROBE loaded enabled=%d (READ-ONLY, orig always passed) ===", gEnabled);
        if (!gEnabled) {
            PLALog("disabled: no hooks installed");
            return;
        }

        // 一次性 dump 关键动画类的方法/ivar 结构
        Class fluid = objc_getClass("SBFluidSwitcherAnimationController");
        Class sw = objc_getClass("SBUISwitcherAnimationController");
        Class base = objc_getClass("SBUIAnimationController");
        PLALog("classes fluid=%d switcher=%d base=%d", fluid!=nil, sw!=nil, base!=nil);
        if (fluid) PLADumpMethods(fluid);
        if (sw) PLADumpMethods(sw);

        // 检查 animator 类是否存在
        const char *animClasses[] = {
            "UIViewPropertyAnimator", "_UIViewPropertyAnimator",
            "SBIconZoomAnimator", "SBHomeScreenIconTransitionAnimator",
            "BSSpringAnimationSettings", "BSAnimationSettings"
        };
        for (unsigned i = 0; i < sizeof(animClasses)/sizeof(animClasses[0]); i++) {
            PLALog("class %s exists=%d", animClasses[i], objc_getClass(animClasses[i]) != nil);
        }

        gOrigWillInt = PLAInstallVoid1("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:", (IMP)pla_willInterrupt);
        gOrigCleanup = PLAInstallVoid1("SBUIAnimationController", "_cleanupAnimation", (IMP)pla_cleanup);
        gOrigAbort   = PLAInstallVoid1("SBUIAnimationController", "_abortAnimation", (IMP)pla_abort);
        gOrigCancel  = PLAInstallVoid1("SBHomeScreenIconTransitionAnimator", "cancel", (IMP)pla_iconCancel);

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, PLAPrefsChanged, CFSTR("com.roxy.parallellaunchanimation/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        PLALog("=== init done ===");
    }
}

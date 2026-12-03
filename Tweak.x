// ParallelLaunchAnimation — v4.1 精准探测（只读，不改行为）
//
// v4.0 发现：点 B 时 SBFTouchPassThroughView.layer 上挂着
//   anim key=MatchMoveToIconViewAnimation cls=CAMatchMoveAnimation
// 这就是 iOS「把 App 缩回图标」的原生动画。且 v4.0 安装器要求 nargs==3，
// 导致 _cleanupAnimation/_abortAnimation/cancel 这些无参方法 hook 失败（skip nargs）。
//
// v4.1 目标：
//  1. 修复安装器：支持无参方法。
//  2. hook CALayer removeAnimationForKey: / removeAllAnimations，记录
//     MatchMoveToIconViewAnimation 到底在什么时候被摘掉。
//  3. 点 B 时 dump CAMatchMoveAnimation 的 ivars（sourceLayer/destinationLayer 等）。
//  4. dump 动画控制器内部对象（_cleanupAnimation 处）。
//
// 全程只读：所有 hook 先记录、orig 立刻透传；不摘视图、不改动画、不延迟。
// 开关 enabled=NO 或 .pla_disabled 则完全透传。日志 PLA_v41.log。

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>
#include <string.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v41.log",
    "/var/jb/var/mobile/Documents/PLA_v41.log",
    "/var/jb/tmp/PLA_v41.log",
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

static void PLAPrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef ui) {
    gEnabled = PLAReadEnabled();
    PLALog("prefs changed -> enabled=%d", gEnabled);
}

#pragma mark - dump 工具

static void PLADesc(id obj, const char *tag) {
    if (!obj) { PLALog("%s: (nil)", tag); return; }
    @try {
        const char *cn = object_getClassName(obj) ?: "?";
        NSString *d = [obj description];
        const char *ds = d ? [d UTF8String] : "";
        if (strlen(ds) > 200) PLALog("%s: cls=%s desc=%.200s...", tag, cn, ds);
        else PLALog("%s: cls=%s desc=%s", tag, cn, ds);
    } @catch (NSException *e) {
        PLALog("%s: cls=%s desc=<exception>", tag, object_getClassName(obj) ?: "?");
    }
}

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
                    if (val) PLALog("  iv %s = <%s>", iname, object_getClassName(val) ?: "?");
                    else PLALog("  iv %s = nil", iname);
                } else if (itype && itype[0] == 'd') {
                    void *base = (__bridge void *)obj;
                    PLALog("  iv %s = %.4f", iname, *(double *)((char *)base + ivar_getOffset(ivs[i])));
                } else if (itype && itype[0] == 'f') {
                    void *base = (__bridge void *)obj;
                    PLALog("  iv %s = %.4f", iname, *(float *)((char *)base + ivar_getOffset(ivs[i])));
                } else {
                    PLALog("  iv %s : %s", iname, itype);
                }
            } @catch (NSException *e) {
                PLALog("  iv %s <read exception>", iname);
            }
        }
        if (ivs) free(ivs);
    } @catch (NSException *e) {
        PLALog("dumpIvars exception: %s", [[e reason] UTF8String]);
    }
}

// 找 layer 上是否挂着 MatchMove / Icon 相关动画
static CAAnimation *PLAFindMatchMove(CALayer *layer, NSString **outKey) {
    @try {
        NSArray *keys = [layer animationKeys];
        for (NSString *k in keys) {
            if ([k rangeOfString:@"MatchMove"].location != NSNotFound ||
                [k rangeOfString:@"Icon"].location != NSNotFound) {
                if (outKey) *outKey = k;
                return [layer animationForKey:k];
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// 递归 dump，重点 MatchMove（限次）
static int gMatchDumpCount = 0;
static void PLADumpViewAnim(UIView *v, int depth) {
    if (!v || depth > 10) return;
    @try {
        CALayer *layer = [v layer];
        NSString *mk = nil;
        CAAnimation *ma = PLAFindMatchMove(layer, &mk);
        if (ma && gMatchDumpCount < 3) {
            gMatchDumpCount++;
            PLALog("### MATCHMOVE on %s depth=%d key=%s", object_getClassName(v) ?: "?", depth, [mk UTF8String] ?: "?");
            PLADesc(ma, "  MATCHMOVE anim");
            PLADumpIvars(ma, "MATCHMOVE");
        }
        NSArray *keys = [layer animationKeys];
        if (keys.count > 0) {
            PLALog("  [d%d] %s layerAnims=%lu", depth, object_getClassName(v) ?: "?", (unsigned long)keys.count);
            for (NSString *k in keys) {
                @try {
                    id a = [layer animationForKey:k];
                    PLALog("      key=%s cls=%s", [k UTF8String] ?: "?", a ? object_getClassName(a) : "?");
                } @catch (NSException *e) {}
            }
        }
        for (UIView *sub in [v subviews]) PLADumpViewAnim(sub, depth + 1);
    } @catch (NSException *e) {}
}

static UIWindow *PLAFindSwitcherWindow(void) {
    @try {
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
            const char *cn = object_getClassName(w);
            if (cn && strcmp(cn, "SBMainSwitcherWindow") == 0) return w;
        }
    } @catch (NSException *e) {}
    return nil;
}

#pragma mark - 通用 hook 安装器（支持任意参数个数）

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

#pragma mark - hooks（全部只读，orig 透传）

static IMP gOrigWillInt = NULL;
static int gIntCount = 0;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    if (gEnabled) {
        @try {
            gIntCount++;
            const char *cls = object_getClassName(self) ?: "?";
            id lbl = nil;
            @try { lbl = [req valueForKey:@"_eventLabel"]; } @catch (NSException *e) {}
            NSString *label = [lbl isKindOfClass:[NSString class]] ? (NSString *)lbl : nil;
            PLALog("### #%d _willInterrupt self=%s label=%s", gIntCount, cls,
                   label ? [label UTF8String] : "?");
            if (label && [label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"] &&
                gMatchDumpCount < 3) {
                PLALog(">>> POINT B: dump MatchMove animation");
                UIWindow *sw = PLAFindSwitcherWindow();
                if (sw) PLADumpViewAnim(sw, 0);
                else PLALog("  no switcher window");
            }
        } @catch (NSException *e) {
            PLALog("willInterrupt dump exception: %s", [[e reason] UTF8String]);
        }
    }
    if (gOrigWillInt) ((void (*)(id, SEL, id))gOrigWillInt)(self, _cmd, req);
}

static IMP gOrigRemoveKey = NULL;
static int gRemoveMatchCount = 0;

// CALayer removeAnimationForKey: (nargs=3)
static void pla_removeKey(id self, SEL _cmd, id key) {
    if (gEnabled && key && [key isKindOfClass:[NSString class]]) {
        @try {
            NSString *ks = (NSString *)key;
            if ([ks rangeOfString:@"MatchMove"].location != NSNotFound ||
                [ks rangeOfString:@"Icon"].location != NSNotFound) {
                gRemoveMatchCount++;
                CAAnimation *a = nil;
                @try { a = [(CALayer *)self animationForKey:ks]; } @catch (NSException *e) {}
                PLALog("### REMOVE #%d key=%s layer=%s anim=%s", gRemoveMatchCount,
                       [ks UTF8String] ?: "?", object_getClassName(self) ?: "?",
                       a ? object_getClassName(a) : "?");
                if (a && gRemoveMatchCount <= 2) {
                    PLADesc(a, "  REMOVED anim");
                    PLADumpIvars(a, "REMOVED");
                }
            }
        } @catch (NSException *e) {}
    }
    if (gOrigRemoveKey) ((void (*)(id, SEL, id))gOrigRemoveKey)(self, _cmd, key);
}

static IMP gOrigRemoveAll = NULL;
static int gRemoveAllCount = 0;

// CALayer removeAllAnimations (nargs=2)
static void pla_removeAll(id self, SEL _cmd) {
    if (gEnabled) {
        @try {
            NSString *mk = nil;
            CAAnimation *ma = PLAFindMatchMove((CALayer *)self, &mk);
            if (ma) {
                gRemoveAllCount++;
                PLALog("### removeAllAnimations #%d on %s (had MatchMove key=%s)",
                       gRemoveAllCount, object_getClassName(self) ?: "?", [mk UTF8String] ?: "?");
            }
        } @catch (NSException *e) {}
    }
    if (gOrigRemoveAll) ((void (*)(id, SEL))gOrigRemoveAll)(self, _cmd);
}

static IMP gOrigCleanup = NULL;
static int gCleanupCount = 0;

// SBUIAnimationController _cleanupAnimation (nargs=2, 无参)
static void pla_cleanup(id self, SEL _cmd) {
    if (gEnabled) {
        @try {
            gCleanupCount++;
            const char *cls = object_getClassName(self) ?: "?";
            BOOL isAnim = (strstr(cls, "AnimationController") != NULL || strstr(cls, "Animator") != NULL);
            if (isAnim && gCleanupCount <= 15) {
                PLALog("### _cleanupAnimation #%d self=%s", gCleanupCount, cls);
                PLADumpIvars(self, "ANIMCTRL");
                @try {
                    SEL ta = sel_registerName("_transitionAnimator");
                    if ([self respondsToSelector:ta]) {
                        id animator = ((id (*)(id, SEL))objc_msgSend)(self, ta);
                        PLADesc(animator, "  _transitionAnimator");
                        if (animator) PLADumpIvars(animator, "ANIMATOR");
                    }
                } @catch (NSException *e) {}
            }
        } @catch (NSException *e) {}
    }
    if (gOrigCleanup) ((void (*)(id, SEL))gOrigCleanup)(self, _cmd);
}

static IMP gOrigCancel = NULL;
static int gCancelCount = 0;

// SBHomeScreenIconTransitionAnimator cancel (nargs=2)
static void pla_cancel(id self, SEL _cmd) {
    if (gEnabled && gCancelCount < 5) {
        gCancelCount++;
        PLALog("### iconAnimator cancel #%d", gCancelCount);
        PLADumpIvars(self, "ICONCANCEL");
    }
    if (gOrigCancel) ((void (*)(id, SEL))gOrigCancel)(self, _cmd);
}

#pragma mark - init

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        PLAInitLog();
        gEnabled = PLAReadEnabled() &&
            ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v4.1 PROBE loaded enabled=%d (READ-ONLY) ===", gEnabled);
        if (!gEnabled) { PLALog("disabled: no hooks"); return; }

        // dump CAMatchMoveAnimation 类结构（一次）
        Class mma = objc_getClass("CAMatchMoveAnimation");
        PLALog("CAMatchMoveAnimation exists=%d", mma != nil);
        if (mma) {
            unsigned int n = 0;
            Ivar *ivs = class_copyIvarList(mma, &n);
            PLALog("--- CAMatchMoveAnimation ivars (%u) ---", n);
            for (unsigned i = 0; i < n; i++) PLALog("  iv %s : %s", ivar_getName(ivs[i]), ivar_getTypeEncoding(ivs[i]));
            if (ivs) free(ivs);
        }

        gOrigWillInt   = PLAInstallVoid("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:", (IMP)pla_willInterrupt);
        gOrigRemoveKey = PLAInstallVoid("CALayer", "removeAnimationForKey:", (IMP)pla_removeKey);
        gOrigRemoveAll = PLAInstallVoid("CALayer", "removeAllAnimations", (IMP)pla_removeAll);
        gOrigCleanup   = PLAInstallVoid("SBUIAnimationController", "_cleanupAnimation", (IMP)pla_cleanup);
        gOrigCancel    = PLAInstallVoid("SBHomeScreenIconTransitionAnimator", "cancel", (IMP)pla_cancel);

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL, PLAPrefsChanged, CFSTR("com.roxy.parallellaunchanimation/prefschanged"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        PLALog("=== init done ===");
    }
}

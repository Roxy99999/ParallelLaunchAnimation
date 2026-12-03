// ParallelLaunchAnimation — 聚焦探测版 v0.4
//
// 目标（为"真·图标放大续播"拿三项数据）：
//   1) 打断瞬间 transition request 的全部 ivar —— 找图标 / bundleID / 来源，区分事件类型
//   2) 打断瞬间正在动画的视图：model layer 与 presentationLayer 的 frame/transform/anchorPoint
//      （CoreAnimation 动画中 layer.transform 是目标值，presentationLayer 才是当前视觉值）
//   3) 每次打断的 eventLabel / source / self 类名 —— 精确区分"回桌面打断启动""点另一个 App""重复点同一个"
//
// 纯只读：所有 hook 原样调用原实现，不改系统行为、不叠加任何视图。
// 日志 PLA_debug_v04.log，只抓前 3 次打断事件，量大可控。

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
#include <math.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_debug_v04.log",
    "/var/jb/var/mobile/Documents/PLA_debug_v04.log",
    "/var/jb/tmp/PLA_debug_v04.log",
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

#pragma mark - 反射工具

static void PLAAppendType(NSMutableString *out, const char *ty) {
    if (!ty) { [out appendString:@"?"]; return; }
    size_t len = strlen(ty);
    if (len > 70) {
        char buf[71];
        memcpy(buf, ty, 70);
        buf[70] = '\0';
        [out appendFormat:@"%s...", buf];
    } else {
        [out appendFormat:@"%s", ty];
    }
}

static NSString *PLASafeDesc(id obj, NSUInteger maxLen) {
    if (!obj) return @"(nil)";
    NSString *d = nil;
    @try { d = [obj description]; } @catch (NSException *e) { return @"(desc exception)"; }
    if (!d) return @"(nil)";
    if (d.length > maxLen) d = [[d substringToIndex:maxLen] stringByAppendingString:@"..."];
    return d;
}

// dump request 的所有 ivar 值
static void PLADumpRequestIvars(id req) {
    if (!req) { PLALog("REQ ivars: nil"); return; }
    NSMutableString *out = [NSMutableString string];
    Class cur = object_getClass(req);
    int lines = 0;
    while (cur && cur != [NSObject class] && lines < 45) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(cur, &n);
        [out appendFormat:@"-- %s (%u)\n", class_getName(cur), n];
        for (unsigned i = 0; i < n && lines < 45; i++) {
            const char *nm = ivar_getName(ivs[i]);
            const char *ty = ivar_getTypeEncoding(ivs[i]);
            id val = nil;
            @try { val = [req valueForKey:[NSString stringWithUTF8String:nm]]; } @catch (NSException *e) { val = nil; }
            if (!val && nm[0] == '_') {
                @try { val = [req valueForKey:[NSString stringWithUTF8String:nm + 1]]; } @catch (NSException *e) { val = nil; }
            }
            NSString *desc = PLASafeDesc(val, 90);
            [out appendFormat:@"  %s [", nm];
            PLAAppendType(out, ty);
            [out appendFormat:@"] = %@\n", desc];
            lines++;
        }
        free(ivs);
        cur = class_getSuperclass(cur);
    }
    PLALog("=== REQ IVARS (%s) ===\n%s", object_getClassName(req), [out UTF8String]);
}

#pragma mark - 动画视图探测

static BOOL PLALayerInteresting(CALayer *layer) {
    if (!layer) return NO;
    CGAffineTransform t = layer.affineTransform;
    BOOL scaled = fabs(t.a - 1.0) > 0.01 || fabs(t.d - 1.0) > 0.01;
    BOOL rotated = fabs(t.b) > 0.005 || fabs(t.c) > 0.005;
    CGFloat cx = layer.bounds.size.width / 2.0;
    CGFloat cy = layer.bounds.size.height / 2.0;
    BOOL moved = fabs(layer.position.x - cx) > 2.0 || fabs(layer.position.y - cy) > 2.0;
    return scaled || rotated || moved;
}

static void PLALogLayer(const char *tag, CALayer *layer) {
    if (!layer) { PLALog("  %s: nil", tag); return; }
    CGRect b = layer.bounds;
    CGPoint p = layer.position;
    CGPoint ap = layer.anchorPoint;
    CGAffineTransform t = layer.affineTransform;
    float a = layer.opacity;
    PLALog("  %s: b=(%.0f,%.0f,%.0f,%.0f) pos=(%.1f,%.1f) ap=(%.2f,%.2f) t=(%.3f,%.3f,%.3f,%.3f) op=%.2f",
           tag, b.origin.x, b.origin.y, b.size.width, b.size.height,
           p.x, p.y, ap.x, ap.y, t.a, t.b, t.c, t.d, a);
}

// 递归找正在动画的视图（model 或 presentation 有 transform/位移），记录有限条
static void PLAWalkAnimating(UIView *v, int depth, int *count, const char *winTag) {
    if (!v || depth > 9 || *count >= 14) return;
    CALayer *layer = v.layer;
    CALayer *pres = nil;
    @try { pres = [layer presentationLayer]; } @catch (NSException *e) { pres = nil; }

    BOOL modelHot = PLALayerInteresting(layer);
    BOOL presHot = pres ? PLALayerInteresting(pres) : NO;
    BOOL alphaHot = layer.opacity < 0.98;

    if (modelHot || presHot || alphaHot) {
        (*count)++;
        PLALog("ANIM #%d win=%s depth=%d cls=%s", *count, winTag, depth, object_getClassName(v));
        PLALogLayer("  model", layer);
        if (pres) PLALogLayer("  pres ", pres);
    }
    for (UIView *sub in v.subviews) PLAWalkAnimating(sub, depth + 1, count, winTag);
}

static void PLASnapshotAnimatingViews(void) {
    int count = 0;
    NSArray *wins = [UIApplication sharedApplication].windows;
    PLALog("=== ANIMATING VIEWS @ interrupt (windows=%lu) ===", (unsigned long)wins.count);
    for (UIWindow *w in wins) {
        if (count >= 14) break;
        const char *tag = object_getClassName(w);
        PLAWalkAnimating(w, 0, &count, tag);
    }
    PLALog("=== ANIMATING VIEWS done, total=%d ===", count);
}

// 抓所有 window 的 level / frame / 顶层子类，帮助定位动画容器
static void PLASnapshotWindows(void) {
    NSMutableString *out = [NSMutableString string];
    NSArray *wins = [UIApplication sharedApplication].windows;
    for (UIWindow *w in wins) {
        CGRect f = w.frame;
        [out appendFormat:@"WINDOW %@ lv=%.0f f=(%.0f,%.0f,%.0f,%.0f) sub=%lu\n",
         NSStringFromClass([w class]), w.windowLevel,
         f.origin.x, f.origin.y, f.size.width, f.size.height,
         (unsigned long)w.subviews.count];
    }
    PLALog("=== WINDOWS @ interrupt ===\n%s", [out UTF8String]);
}

#pragma mark - Hook: 动画创建（记录 launch 时的 request）

static IMP gOrigFluidInit = NULL;
static int gLaunchCount = 0;

static id pla_fluidInit(id self, SEL _cmd, id req, id settings, id block) {
    id result = nil;
    if (gOrigFluidInit) {
        result = ((id (*)(id, SEL, id, id, id))gOrigFluidInit)(self, _cmd, req, settings, block);
    }
    gLaunchCount++;
    if (gLaunchCount <= 2) {
        @try {
            PLALog("=== fluidInit #%d self=%s ===", gLaunchCount, object_getClassName(self));
            PLALog("REQ desc: %@", PLASafeDesc(req, 400));
            PLADumpRequestIvars(req);
        } @catch (NSException *e) {
            PLALog("fluidInit probe exception: %s", [[e reason] UTF8String]);
        }
    }
    return result;
}

#pragma mark - Hook: 打断（orig 之前抓，之后才是系统清理）

static IMP gOrigWillInterrupt = NULL;
static int gInterruptCount = 0;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    gInterruptCount++;
    if (gInterruptCount <= 3) {
        @try {
            PLALog("");
            PLALog("########## INTERRUPT #%d ##########", gInterruptCount);
            PLALog("self=%s", object_getClassName(self));
            PLALog("REQ desc: %@", PLASafeDesc(req, 500));
            PLADumpRequestIvars(req);
            PLASnapshotWindows();
            PLASnapshotAnimatingViews();
            PLALog("########## END INTERRUPT #%d ##########", gInterruptCount);
        } @catch (NSException *e) {
            PLALog("interrupt probe exception: %s", [[e reason] UTF8String]);
        }
    }
    // 原样调用原实现
    if (gOrigWillInterrupt) {
        ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
    }
}

#pragma mark - 安装

static BOOL PLAInstallVoid1(const char *clsName, const char *selName,
                            NSUInteger wantArgs, IMP repl, IMP *outOrig) {
    Class cls = objc_getClass(clsName);
    if (!cls) { PLALog("skip class %s", clsName); return NO; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip method %s %s", clsName, selName); return NO; }
    if (method_getNumberOfArguments(m) != wantArgs) { PLALog("skip nargs %s", selName); return NO; }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { PLALog("skip return %s", selName); return NO; }
    IMP orig = method_setImplementation(m, repl);
    if (!orig) { PLALog("fail setImplementation %s", selName); return NO; }
    *outOrig = orig;
    PLALog("hooked %s %s", clsName, selName);
    return YES;
}

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        gLogPath = PLAPickLogPath();
        PLALog("=== PLA focused probe v0.4 loaded ===");
        PLALog("log: %s", gLogPath ? gLogPath : "none");
        PLALog("iOS %s", [[[UIDevice currentDevice] systemVersion] UTF8String]);

        Class cls = objc_getClass("SBFluidSwitcherAnimationController");
        if (cls) {
            SEL sel = sel_registerName("initWithWorkspaceTransitionRequest:animationSettings:animationBlock:");
            Method m = class_getInstanceMethod(cls, sel);
            if (m && method_getNumberOfArguments(m) == 5) {
                char *ret = method_copyReturnType(m);
                if (ret && ret[0] == '@') {
                    gOrigFluidInit = method_setImplementation(m, (IMP)pla_fluidInit);
                    PLALog("hooked fluidInit %s", gOrigFluidInit ? "OK" : "NIL");
                }
                if (ret) free(ret);
            }
        }

        PLAInstallVoid1("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:",
                        3, (IMP)pla_willInterrupt, &gOrigWillInterrupt);
        PLALog("=== init done ===");
    }
}

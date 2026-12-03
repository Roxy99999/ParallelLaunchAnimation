// ParallelLaunchAnimation — 正式版 v1.0
//
// 原理：App 启动动画被打断时，抓一帧屏幕快照叠加到界面上，用系统同款弹簧参数
//       做短暂放大 + 淡出，制造"动画没有被粗暴掐断"的视觉延续（并行动画）。
//
// 安全原则（贯穿全文件）：
//   1. 所有 hook 先原样调用原实现，绝不改变系统行为、绝不吞掉返回值；
//   2. 附加逻辑全部在主线程、@try/@catch 异常保护下执行；
//   3. 不 hook 任何清理/取消方法，不阻止系统正常收尾；
//   4. 叠加的快照 userInteractionEnabled = NO，不拦截触摸；
//   5. 可用 /var/jb/var/mobile/.pla_disabled 文件一键关闭。
//
// 弹簧参数来自 v0.3 实测：BSSpringAnimationSettings stiffness=349.69
// damping=37.4 mass=1 speed=1，运行时从 settings ivar 动态读取，此处为兜底值。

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
    "/var/jb/var/mobile/PLA_v10.log",
    "/var/jb/var/mobile/Documents/PLA_v10.log",
    "/var/jb/tmp/PLA_v10.log",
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
static NSDate *gLastLaunchDate = nil;
static double gSpringStiffness = 349.69;
static double gSpringDamping = 37.4;
static double gSpringMass = 1.0;
static int gActiveGhosts = 0;
static int gGhostTotal = 0;
static int gLaunchTotal = 0;

static NSTimeInterval const kLaunchWindow = 1.5;   // 打断距启动多久内视为"启动被打断"
static NSTimeInterval const kGhostLifetime = 0.55; // 视觉续播存续时长
static int const kMaxConcurrentGhosts = 2;

#pragma mark - 视觉续播

static void PLAPlayContinuation(void) {
    if (!gEnabled) return;
    if (gActiveGhosts >= kMaxConcurrentGhosts) return;

    UIWindow *key = [UIApplication sharedApplication].keyWindow;
    if (!key) return;

    UIView *snap = nil;
    @try {
        snap = [key snapshotViewAfterScreenUpdates:NO];
    } @catch (NSException *e) {
        PLALog("snapshot exception: %s", [[e reason] UTF8String]);
        return;
    }
    if (!snap) { PLALog("snapshot nil"); return; }

    snap.frame = key.bounds;
    snap.userInteractionEnabled = NO;
    snap.alpha = 1.0;

    @try {
        [key addSubview:snap];
        [key bringSubviewToFront:snap];
    } @catch (NSException *e) {
        PLALog("addSubview exception: %s", [[e reason] UTF8String]);
        return;
    }

    gActiveGhosts++;
    gGhostTotal++;
    PLALog("ghost #%d start active=%d spring=%.1f/%.1f/%.2f",
           gGhostTotal, gActiveGhosts, gSpringStiffness, gSpringDamping, gSpringMass);

    @try {
        // 轻微放大的弹簧动画 —— 曲线与系统启动动画一致
        CASpringAnimation *scale = [CASpringAnimation animationWithKeyPath:@"transform.scale"];
        scale.mass = gSpringMass;
        scale.stiffness = gSpringStiffness;
        scale.damping = gSpringDamping;
        scale.fromValue = @1.0;
        scale.toValue = @1.05;
        scale.duration = MIN(scale.settlingDuration, 0.6);

        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @1.0;
        fade.toValue = @0.0;
        fade.duration = kGhostLifetime - 0.10;
        fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        fade.removedOnCompletion = NO;
        fade.fillMode = kCAFillModeForwards;

        [snap.layer addAnimation:scale forKey:@"pla_scale"];
        [snap.layer addAnimation:fade forKey:@"pla_fade"];
    } @catch (NSException *e) {
        PLALog("animation exception: %s", [[e reason] UTF8String]);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kGhostLifetime * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try { [snap removeFromSuperview]; } @catch (NSException *e) {}
        if (gActiveGhosts > 0) gActiveGhosts--;
        PLALog("ghost end active=%d", gActiveGhosts);
    });
}

#pragma mark - Hook: 动画创建（记录启动时间与弹簧参数）

static IMP gOrigFluidInit = NULL;

static id pla_fluidInit(id self, SEL _cmd, id req, id settings, id block) {
    id result = nil;
    // 先原样调用原实现并原样返回
    if (gOrigFluidInit) {
        result = ((id (*)(id, SEL, id, id, id))gOrigFluidInit)(self, _cmd, req, settings, block);
    }

    @try {
        gLastLaunchDate = [NSDate date];
        gLaunchTotal++;
        if (settings) {
            double s = [[settings valueForKey:@"_lock_stiffness"] doubleValue];
            double d = [[settings valueForKey:@"_lock_damping"] doubleValue];
            double m = [[settings valueForKey:@"_lock_mass"] doubleValue];
            if (s > 0) gSpringStiffness = s;
            if (d > 0) gSpringDamping = d;
            if (m > 0) gSpringMass = m;
        }
        if (gLaunchTotal <= 2) {
            PLALog("launch #%d spring=%.1f/%.1f/%.2f",
                   gLaunchTotal, gSpringStiffness, gSpringDamping, gSpringMass);
        }
    } @catch (NSException *e) {
        PLALog("fluidInit extra exception: %s", [[e reason] UTF8String]);
    }

    return result;
}

#pragma mark - Hook: 打断发生（触发视觉续播）

static IMP gOrigWillInterrupt = NULL;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    // 先原样调用原实现 —— 绝不阻止系统打断
    if (gOrigWillInterrupt) {
        ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
    }

    @try {
        NSTimeInterval since = gLastLaunchDate
            ? [[NSDate date] timeIntervalSinceDate:gLastLaunchDate] : 999;
        if (since >= 0 && since < kLaunchWindow) {
            dispatch_async(dispatch_get_main_queue(), ^{
                PLAPlayContinuation();
            });
        }
    } @catch (NSException *e) {
        PLALog("interrupt extra exception: %s", [[e reason] UTF8String]);
    }
}

#pragma mark - 安装

// 安装返回 void、带 1 个对象参数的方法 hook
static BOOL PLAInstallVoid1(const char *clsName, const char *selName,
                            NSUInteger wantArgs, IMP repl, IMP *outOrig) {
    Class cls = objc_getClass(clsName);
    if (!cls) { PLALog("skip class %s", clsName); return NO; }
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PLALog("skip method %s %s", clsName, selName); return NO; }
    if (method_getNumberOfArguments(m) != wantArgs) {
        PLALog("skip nargs %s %s", clsName, selName);
        return NO;
    }
    char *ret = method_copyReturnType(m);
    BOOL isVoid = ret && ret[0] == 'v';
    if (ret) free(ret);
    if (!isVoid) { PLALog("skip return %s %s", clsName, selName); return NO; }
    IMP orig = method_setImplementation(m, repl);
    if (!orig) { PLALog("fail setImplementation %s", selName); return NO; }
    *outOrig = orig;
    PLALog("hooked %s %s", clsName, selName);
    return YES;
}

// 安装返回 id、带 3 个对象参数的初始化方法 hook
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

        // 开关：存在 .pla_disabled 文件则完全停用（附加逻辑不执行，hook 仍原样透传）
        gEnabled = ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v1.0 loaded enabled=%d ===", gEnabled);

        PLAInstallFluidInit();
        PLAInstallVoid1("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:",
                        3, (IMP)pla_willInterrupt, &gOrigWillInterrupt);
        PLALog("=== init done ===");
    }
}

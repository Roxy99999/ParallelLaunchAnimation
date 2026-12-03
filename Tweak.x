// ParallelLaunchAnimation — v3.0「托管系统原动画卡片」
//
// ===== 与 v2.x 的根本区别 =====
// v2.x：拦截/延迟 SpringBoard 的事务回调（_willInterrupt / _cleanup / _didInterrupt）。
//       日志证明全部无效——因为系统是把动画视图【直接从屏幕摘掉】，
//       这个动作不经过那些回调，拦回调根本够不到。
// v3.0：不拦任何回调。在点 B 打断的瞬间，找到 A 那张【正在播系统原生缩小动画的
//       真实视图】（SBReusableSnapshotItemContainer，位于 SBMainSwitcherWindow 的
//       SBFluidSwitcherContentView 里），把它连同 layer 上正在运行的 CAAnimation
//       一起搬到一个自建的托管窗口上，让系统原动画在托管窗口里继续播完，
//       播完自动移除。全程不重画、不快照——就是系统那张真卡、那段真动画。
//
// ===== 依据（PLA_debug_v03.log 窗口树）=====
//   SBMainSwitcherWindow (level=5)
//     SBFluidSwitcherContentView
//       SBReusableSnapshotItemContainer f=(39,473,124,124) sc=0.33  ← A 缩小中的卡片
//         _SBFActualClippingView
//           SBFluidSwitcherTouchPassThroughScrollView
//             SBAppSwitcherPageView
//   点 B 前它还在；点 B 后系统把它摘走 → 动画被截断。
//
// ===== 用户规则 =====
//   - 点 A → 上滑回桌面（A 缩小动画）→ 立刻点 B：托管 A 的卡片，动画放完。
//   - 唯一截断：再次上滑（InterruptingGesture）→ 立刻放弃托管，允许截断。
//
// ===== 安全 =====
//   - 只在精确信号（回桌面事务 + IconLaunch）时托管；找不到卡片就什么都不做。
//   - 托管窗口 userInteractionEnabled=NO，不挡触摸；1.2s 后必定清理。
//   - 设置开关 enabled=NO 或 .pla_disabled 存在则完全停用。
//   - 所有逻辑 @try/@catch。
//   - 日志：/var/jb/var/mobile/PLA_v30.log（关键字 HOST / DROP / DISCARD）

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <stdlib.h>

#pragma mark - 日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v30.log",
    "/var/jb/var/mobile/Documents/PLA_v30.log",
    "/var/jb/tmp/PLA_v30.log",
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

#pragma mark - 设置开关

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

#pragma mark - 托管状态

static UIWindow *gHostWindow = nil;
static UIView *gHostRoot = nil;
static NSMutableArray *gHostedCards = nil;   // 强引用被托管的卡片视图
static BOOL gCleaning = NO;
static int gHostTotal = 0;
static int gCleanTotal = 0;
static int gDropTotal = 0;

static NSTimeInterval const kHostDuration = 1.2;  // 弹簧动画 ~0.5s，留足余量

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

static BOOL PLAIsSnapshotContainer(id obj) {
    const char *cn = object_getClassName(obj);
    if (!cn) return NO;
    return strcmp(cn, "SBReusableSnapshotItemContainer") == 0;
}

// 找到 SpringBoard 那个切换器窗口
static UIWindow *PLAFindSwitcherWindow(void) {
    @try {
        for (UIWindow *w in [[UIApplication sharedApplication] windows]) {
            const char *cn = object_getClassName(w);
            if (cn && strcmp(cn, "SBMainSwitcherWindow") == 0) return w;
        }
    } @catch (NSException *e) {
        PLALog("find window exception: %s", [[e reason] UTF8String]);
    }
    return nil;
}

// 递归收集所有 SBReusableSnapshotItemContainer
static void PLACollectCards(UIView *v, NSMutableArray *out, int depth) {
    if (depth > 12) return;
    @try {
        for (UIView *sub in [v subviews]) {
            if (PLAIsSnapshotContainer(sub)) [out addObject:sub];
            PLACollectCards(sub, out, depth + 1);
        }
    } @catch (NSException *e) {
        PLALog("collect exception: %s", [[e reason] UTF8String]);
    }
}

#pragma mark - 托管窗口

static void PLAEnsureHostWindow(void) {
    if (gHostWindow) return;
    @try {
        CGRect sb = [[UIScreen mainScreen] bounds];
        gHostWindow = [[UIWindow alloc] initWithFrame:sb];
        // 略高于切换器窗口(5)，保证 A 卡片盖在上面继续播
        [gHostWindow setWindowLevel:6];
        [gHostWindow setBackgroundColor:[UIColor clearColor]];
        [gHostWindow setUserInteractionEnabled:NO];
        [gHostWindow setHidden:YES];   // 有卡片时才显示

        UIView *root = [[UIView alloc] initWithFrame:sb];
        [root setBackgroundColor:[UIColor clearColor]];
        [root setUserInteractionEnabled:NO];
        [gHostWindow addSubview:root];
        gHostRoot = root;

        gHostedCards = [NSMutableArray array];
        PLALog("host window created level=6");
    } @catch (NSException *e) {
        PLALog("ensure host exception: %s", [[e reason] UTF8String]);
    }
}

// 清理托管：把卡片从托管视图移除、隐藏窗口，绝不留在屏幕上
static void PLACleanupHosted(void) {
    @try {
        gCleaning = YES;
        for (UIView *card in gHostedCards) {
            @try { [card removeFromSuperview]; } @catch (NSException *e) {}
        }
        [gHostedCards removeAllObjects];
        [gHostWindow setHidden:YES];
        gCleanTotal++;
        PLALog("DISCARD #%d hosted cards removed, host hidden", gCleanTotal);
    } @catch (NSException *e) {
        PLALog("cleanup exception: %s", [[e reason] UTF8String]);
    } @finally {
        gCleaning = NO;
    }
}

// 核心：把正在播动画的 A 卡片搬到托管窗口
static void PLAHostAnimatingCards(void) {
    if (!gEnabled) return;
    @try {
        UIWindow *switcher = PLAFindSwitcherWindow();
        if (!switcher) { PLALog("HOST skip: no switcher window"); return; }

        NSMutableArray *cards = [NSMutableArray array];
        PLACollectCards(switcher, cards, 0);
        if (cards.count == 0) { PLALog("HOST skip: no snapshot container"); return; }

        PLAEnsureHostWindow();
        if (!gHostWindow || !gHostRoot) { PLALog("HOST skip: host window failed"); return; }

        CGRect sb = [[UIScreen mainScreen] bounds];
        NSUInteger hosted = 0;
        for (UIView *card in cards) {
            @try {
                if ([card isHidden] || [card alpha] < 0.05) continue;
                CGRect f = [card frame];
                // 只托管屏幕内、有实际尺寸的卡片（排除 -399 那种离屏隐藏卡）
                if (f.origin.x < -1 || f.origin.x > sb.size.width) continue;
                if (f.size.width < 30 || f.size.height < 30) continue;

                // 关键：记录卡片中心在 switcher 窗口坐标系里的位置。
                // 不碰 bounds / transform——layer 上正在跑的缩放动画必须原样保留，
                // 否则 setFrame 会把 transform 重复应用导致卡片乱跳。
                UIView *oldSuper = [card superview];
                CGPoint centerInWindow = oldSuper ? [oldSuper convertPoint:[card center] toView:switcher] : [card center];

                // 从原父视图摘下（但立刻加到托管窗口，layer 上的 CAAnimation 不中断）
                [card removeFromSuperview];
                [card setCenter:centerInWindow];
                [gHostRoot addSubview:card];
                [gHostedCards addObject:card];
                hosted++;
                gHostTotal++;
                PLALog("HOST #%d cls=%s from=(%.0f,%.0f,%.0f,%.0f) center=(%.0f,%.0f) alpha=%.2f animations=%lu",
                       gHostTotal, object_getClassName(card),
                       f.origin.x, f.origin.y, f.size.width, f.size.height,
                       centerInWindow.x, centerInWindow.y, [card alpha],
                       (unsigned long)[[[card layer] animationKeys] count]);
            } @catch (NSException *e) {
                PLALog("host one card exception: %s", [[e reason] UTF8String]);
            }
        }

        if (hosted > 0) {
            [gHostWindow setHidden:NO];
            PLALog("HOST window shown with %lu card(s)", (unsigned long)hosted);
            // 看门狗：到时必定清理，绝不残留
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHostDuration * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (gHostedCards.count > 0) PLACleanupHosted();
            });
        }
    } @catch (NSException *e) {
        PLALog("host cards exception: %s", [[e reason] UTF8String]);
    }
}

#pragma mark - Hook: 打断请求（触发托管 / 再次上滑放弃）

static IMP gOrigWillInterrupt = NULL;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    @try {
        NSString *label = PLAEventLabel(req);
        const char *cls = object_getClassName(self) ?: "";

        // 点 B 打断 A 的回桌面动画 → 托管 A 的卡片
        if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"] &&
            strcmp(cls, "SBDeckSwitcherPanGestureWorkspaceTransaction") == 0) {
            PLALog(">>> point B interrupts A: label=%@ cls=%s enabled=%d", label, cls, gEnabled);
            PLAHostAnimatingCards();
        }
        // 再次上滑 → 唯一允许截断 → 立刻放弃托管
        else if ([label isEqualToString:@"InterruptingGesture"] ||
                 [label isEqualToString:@"SBFluidSwitcherGesture"]) {
            if (gHostedCards.count > 0) {
                gDropTotal++;
                PLALog(">>> SECOND SWIPE (label=%@) -> DROP #%d hosted animation", label, gDropTotal);
                PLACleanupHosted();
            }
        }
    } @catch (NSException *e) {
        PLALog("willInterrupt exception: %s", [[e reason] UTF8String]);
    }

    if (gOrigWillInterrupt) {
        ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
    }
}

#pragma mark - Hook: _didInterruptWithReason 也兜底检测"再次上滑"

static IMP gOrigDidInterrupt = NULL;

static void pla_didInterrupt(id self, SEL _cmd, id reason) {
    @try {
        NSString *r = [reason isKindOfClass:[NSString class]] ? (NSString *)reason : [reason description];
        if ([r rangeOfString:@"InterruptingGesture"].location != NSNotFound ||
            [r rangeOfString:@"SBFluidSwitcherGesture"].location != NSNotFound) {
            if (gHostedCards.count > 0) {
                gDropTotal++;
                PLALog(">>> didInterrupt reason -> DROP #%d hosted animation", gDropTotal);
                PLACleanupHosted();
            }
        }
    } @catch (NSException *e) {
        PLALog("didInterrupt exception: %s", [[e reason] UTF8String]);
    }

    if (gOrigDidInterrupt) {
        ((void (*)(id, SEL, id))gOrigDidInterrupt)(self, _cmd, reason);
    }
}

#pragma mark - 安装 hook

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
        gEnabled = PLAReadEnabled() && ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v3.0 (host original animation view) loaded enabled=%d ===", gEnabled);

        gOrigWillInterrupt = PLAInstallVoid1("SBWorkspaceTransaction",
                                             "_willInterruptForTransitionRequest:",
                                             (IMP)pla_willInterrupt);
        gOrigDidInterrupt = PLAInstallVoid1("SBUIAnimationController",
                                            "_didInterruptWithReason:",
                                            (IMP)pla_didInterrupt);
        PLALog("=== init done ===");
    }
}

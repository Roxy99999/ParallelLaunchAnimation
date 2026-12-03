// ParallelLaunchAnimation — 修正正式版 v1.1
//
// 目标："点 A → 立刻回桌面 → 点 B"时，A 的启动动画不消失、继续放大到全屏。
//
// 依据 v0.3 / v0.4 实测日志修正 v1.0 的三处错误：
//   1) 去重：同一次打断会回调多个 workspace transaction（uniqueID 相同），
//      v1.0 没去重 → 2 次真启动触发 72 次续播。本版按 uniqueID 去重。
//   2) 判定：v1.0 把任何 fluidInit 都当"启动"，重复点同一个也触发。
//      本版只在打断 req 的 eventLabel=SBFluidSwitcherGesture（回桌面手势）
//      且此前 1.8s 内出现过 IconLaunch（真·图标启动）时触发。
//   3) 快照对象：v1.0 抓整屏快照放大（连桌面一起放大，观感怪）。
//      本版只抓 SBReusableSnapshotItemContainer（App 界面卡片），
//      从它 presentationLayer 的当前 frame 用系统弹簧曲线放大到全屏再淡出。
//
// 抓取时机双保险：动画创建后 80ms 先缓存一份卡片快照，打断瞬间再抓一次；
// 当期抓得到用当期（最连贯），抓不到用缓存（保证有货），两者都无则放弃。
//
// 安全原则：
//   - 所有 hook 先原样调用原实现、原样返回，不改系统行为、不阻止系统收尾；
//   - 缓存/抓快照/动画全在主线程 + @try/@catch，叠加视图不拦触摸，最多 1 个并发；
//   - /var/jb/var/mobile/.pla_disabled 存在则完全停用。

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
    "/var/jb/var/mobile/PLA_v11.log",
    "/var/jb/var/mobile/Documents/PLA_v11.log",
    "/var/jb/tmp/PLA_v11.log",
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
static NSDate *gLastIconLaunchDate = nil;
static NSMutableSet *gHandledUIDs = nil;
static double gSpringStiffness = 349.69;
static double gSpringDamping = 37.4;
static double gSpringMass = 1.0;
static int gActiveGhosts = 0;
static int gGhostTotal = 0;
static int gLaunchTotal = 0;
static int gInterruptTotal = 0;

// 动画早期缓存的 App 卡片快照（打断瞬间卡片可能已被清理）
static UIView *gCachedCardSnap = nil;
static CGRect gCachedCardFrame = {{0, 0}, {0, 0}};
static NSDate *gCachedCardDate = nil;

static NSTimeInterval const kLaunchWindow = 1.8;   // 打断距真·图标启动多久内视为"启动被打断"
static NSTimeInterval const kCacheValid = 1.8;     // 缓存快照有效期
static NSTimeInterval const kGhostLifetime = 0.62; // 视觉续播存续时长

#pragma mark - 反射 / 抓取工具

static id PLAReqValue(id req, NSString *key) {
    if (!req) return nil;
    id v = nil;
    @try { v = [req valueForKey:key]; } @catch (NSException *e) { v = nil; }
    return v;
}

// 在视图树里找正在动画的 App 界面卡片，返回卡片视图与它 presentationLayer 的当前屏幕 frame
static UIView *PLAFindAppCard(UIView *v, CGRect *outFrame, int depth) {
    if (!v || depth > 12) return nil;
    const char *cn = object_getClassName(v);
    if (cn && strcmp(cn, "SBReusableSnapshotItemContainer") == 0) {
        CALayer *pres = nil;
        @try { pres = [v.layer presentationLayer]; } @catch (NSException *e) { pres = nil; }
        CGRect f = pres ? [pres frame] : v.frame;
        CGFloat op = pres ? pres.opacity : v.alpha;
        // 排除屏幕外（x < -300）与已透明（alpha <= 0.4）的复用容器
        if (f.size.width > 40 && f.origin.x > -300 && op > 0.4) {
            *outFrame = f;
            return v;
        }
    }
    for (UIView *sub in v.subviews) {
        UIView *r = PLAFindAppCard(sub, outFrame, depth + 1);
        if (r) return r;
    }
    return nil;
}

// 从所有 window 里抓一张 App 卡片快照（调用方需在主线程）
static UIView *PLACaptureAppCard(CGRect *outFrame) {
    NSArray *wins = [UIApplication sharedApplication].windows;
    for (UIWindow *w in wins) {
        UIView *card = PLAFindAppCard(w, outFrame, 0);
        if (card) {
            UIView *snap = nil;
            @try { snap = [card snapshotViewAfterScreenUpdates:NO]; }
            @catch (NSException *e) { PLALog("card snapshot exception: %s", [[e reason] UTF8String]); }
            return snap;
        }
    }
    return nil;
}

#pragma mark - 视觉续播

static void PLAPlayCardContinuation(UIView *snap, CGRect startFrame) {
    if (!gEnabled) return;
    if (gActiveGhosts >= 1) return;   // 最多 1 个并发，杜绝叠加

    UIWindow *host = [UIApplication sharedApplication].keyWindow;
    if (!host) return;
    CGRect target = host.bounds;

    snap.frame = startFrame;
    snap.contentMode = UIViewContentModeScaleAspectFill;
    snap.clipsToBounds = YES;
    snap.userInteractionEnabled = NO;
    snap.alpha = 1.0;

    @try {
        [host addSubview:snap];
        [host bringSubviewToFront:snap];
    } @catch (NSException *e) {
        PLALog("addSubview exception: %s", [[e reason] UTF8String]);
        return;
    }

    gActiveGhosts++;
    gGhostTotal++;
    PLALog("ghost #%d start f=(%.0f,%.0f,%.0f,%.0f) spring=%.1f/%.1f/%.2f",
           gGhostTotal, startFrame.origin.x, startFrame.origin.y, startFrame.size.width, startFrame.size.height,
           gSpringStiffness, gSpringDamping, gSpringMass);

    @try {
        // 位置：弹簧从卡片中心到全屏中心
        CASpringAnimation *pos = [CASpringAnimation animationWithKeyPath:@"position"];
        pos.mass = gSpringMass;
        pos.stiffness = gSpringStiffness;
        pos.damping = gSpringDamping;
        pos.fromValue = [NSValue valueWithCGPoint:snap.center];
        pos.toValue = [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(target), CGRectGetMidY(target))];
        pos.duration = MIN(pos.settlingDuration, 0.6);
        pos.removedOnCompletion = NO;
        pos.fillMode = kCAFillModeForwards;

        // 尺寸：弹簧从卡片尺寸到全屏
        CASpringAnimation *bnds = [CASpringAnimation animationWithKeyPath:@"bounds"];
        bnds.mass = gSpringMass;
        bnds.stiffness = gSpringStiffness;
        bnds.damping = gSpringDamping;
        bnds.fromValue = [NSValue valueWithCGRect:CGRectMake(0, 0, startFrame.size.width, startFrame.size.height)];
        bnds.toValue = [NSValue valueWithCGRect:CGRectMake(0, 0, target.size.width, target.size.height)];
        bnds.duration = MIN(bnds.settlingDuration, 0.6);
        bnds.removedOnCompletion = NO;
        bnds.fillMode = kCAFillModeForwards;

        // 末尾淡出
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @1.0;
        fade.toValue = @0.0;
        fade.duration = 0.22;
        fade.beginTime = CACurrentMediaTime() + 0.34;
        fade.removedOnCompletion = NO;
        fade.fillMode = kCAFillModeForwards;

        [snap.layer addAnimation:pos forKey:@"pla_pos"];
        [snap.layer addAnimation:bnds forKey:@"pla_bounds"];
        [snap.layer addAnimation:fade forKey:@"pla_fade"];
    } @catch (NSException *e) {
        PLALog("animation exception: %s", [[e reason] UTF8String]);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kGhostLifetime * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try { [snap removeFromSuperview]; } @catch (NSException *e) {}
        if (gActiveGhosts > 0) gActiveGhosts--;
        PLALog("ghost #%d end active=%d", gGhostTotal, gActiveGhosts);
    });
}

#pragma mark - Hook: 动画创建（识别真·图标启动 + 读弹簧参数 + 缓存卡片）

static IMP gOrigFluidInit = NULL;

static id pla_fluidInit(id self, SEL _cmd, id req, id settings, id block) {
    id result = nil;
    if (gOrigFluidInit) {
        result = ((id (*)(id, SEL, id, id, id))gOrigFluidInit)(self, _cmd, req, settings, block);
    }

    @try {
        NSString *label = (NSString *)PLAReqValue(req, @"_eventLabel");
        if (settings) {
            double s = [[settings valueForKey:@"_lock_stiffness"] doubleValue];
            double d = [[settings valueForKey:@"_lock_damping"] doubleValue];
            double m = [[settings valueForKey:@"_lock_mass"] doubleValue];
            if (s > 0) gSpringStiffness = s;
            if (d > 0) gSpringDamping = d;
            if (m > 0) gSpringMass = m;
        }
        if ([label isEqualToString:@"SBUIApplicationIconLaunchEventLabel"]) {
            gLastIconLaunchDate = [NSDate date];
            gLaunchTotal++;
            PLALog("icon launch #%d spring=%.1f/%.1f/%.2f",
                   gLaunchTotal, gSpringStiffness, gSpringDamping, gSpringMass);
            // 80ms 后动画卡片已布局，缓存一份快照备用
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (!gEnabled) return;
                @try {
                    CGRect f = CGRectZero;
                    UIView *s = PLACaptureAppCard(&f);
                    if (s) {
                        gCachedCardSnap = s;
                        gCachedCardFrame = f;
                        gCachedCardDate = [NSDate date];
                        PLALog("cache card f=(%.0f,%.0f,%.0f,%.0f)",
                               f.origin.x, f.origin.y, f.size.width, f.size.height);
                    }
                } @catch (NSException *e) {
                    PLALog("cache exception: %s", [[e reason] UTF8String]);
                }
            });
        }
    } @catch (NSException *e) {
        PLALog("fluidInit extra exception: %s", [[e reason] UTF8String]);
    }

    return result;
}

#pragma mark - Hook: 打断（orig 之前抓卡片，orig 之后叠加续播）

static IMP gOrigWillInterrupt = NULL;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    BOOL shouldPlay = NO;
    UIView *snap = nil;
    CGRect startFrame = CGRectZero;

    @try {
        NSString *label = (NSString *)PLAReqValue(req, @"_eventLabel");
        NSString *uid = (NSString *)[(id)PLAReqValue(req, @"_uniqueID") description];

        BOOL isGestureInterrupt = [label isEqualToString:@"SBFluidSwitcherGesture"];
        NSTimeInterval since = gLastIconLaunchDate
            ? [[NSDate date] timeIntervalSinceDate:gLastIconLaunchDate] : 999;
        BOOL duplicate = NO;
        if (uid) {
            duplicate = [gHandledUIDs containsObject:uid];
            if (!duplicate) {
                [gHandledUIDs addObject:uid];
                if (gHandledUIDs.count > 32) [gHandledUIDs removeAllObjects];
            }
        }

        shouldPlay = gEnabled && isGestureInterrupt && !duplicate && since >= 0 && since < kLaunchWindow;

        gInterruptTotal++;
        if (gInterruptTotal <= 12) {
            PLALog("interrupt #%d self=%s label=%@ uid=%@ since=%.2f dup=%d play=%d",
                   gInterruptTotal, object_getClassName(self), label, uid, since, duplicate, shouldPlay);
        }

        // 在 orig 之前抓 App 卡片快照 —— 此刻系统还没清理动画容器
        if (shouldPlay) {
            CGRect f = CGRectZero;
            UIView *s = PLACaptureAppCard(&f);
            if (s) {
                snap = s;
                startFrame = f;
                PLALog("card live f=(%.0f,%.0f,%.0f,%.0f)", f.origin.x, f.origin.y, f.size.width, f.size.height);
            } else {
                // 当期没抓到 → 用 80ms 前缓存的快照（且仍在有效期内）
                NSTimeInterval cacheAge = gCachedCardDate
                    ? [[NSDate date] timeIntervalSinceDate:gCachedCardDate] : 999;
                if (gCachedCardSnap && cacheAge >= 0 && cacheAge < kCacheValid) {
                    snap = gCachedCardSnap;
                    startFrame = gCachedCardFrame;
                    PLALog("card cached age=%.2f f=(%.0f,%.0f,%.0f,%.0f)",
                           cacheAge, startFrame.origin.x, startFrame.origin.y, startFrame.size.width, startFrame.size.height);
                    gCachedCardSnap = nil;   // 用掉，避免重复
                    gCachedCardDate = nil;
                }
            }
            if (!snap) {
                PLALog("no app card, skip (no ghost)");
                shouldPlay = NO;
            }
        }
    } @catch (NSException *e) {
        PLALog("interrupt probe exception: %s", [[e reason] UTF8String]);
        shouldPlay = NO;
    }

    // 原样调用原实现 —— 绝不阻止系统打断
    if (gOrigWillInterrupt) {
        ((void (*)(id, SEL, id))gOrigWillInterrupt)(self, _cmd, req);
    }

    if (shouldPlay && snap) {
        dispatch_async(dispatch_get_main_queue(), ^{
            PLAPlayCardContinuation(snap, startFrame);
        });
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
        gHandledUIDs = [NSMutableSet set];

        gEnabled = ![[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/.pla_disabled"];
        PLALog("=== PLA v1.1 loaded enabled=%d ===", gEnabled);

        PLAInstallFluidInit();
        PLAInstallVoid1("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:",
                        3, (IMP)pla_willInterrupt, &gOrigWillInterrupt);
        PLALog("=== init done ===");
    }
}

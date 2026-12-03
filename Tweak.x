// ParallelLaunchAnimation — 正式版 v1.3
//
// 目标（按用户 v1.1 反馈修正方向）：
//   点 A → 立刻上滑回桌面 → A 的界面【缩小回它自己的图标位置】并淡出，
//   模拟安卓"打断启动动画时窗口缩回图标"的观感，而不是 v1.1 的放大到全屏。
//
// v1.1 已修好并保留的逻辑：
//   1) 按 uniqueID 去重：同一次打断会回调多个 workspace transaction，只处理一次。
//   2) 精确判定：只在 eventLabel=SBFluidSwitcherGesture（回桌面手势）
//      且此前 kLaunchWindow 内出现过 IconLaunch（真·图标启动）时触发。
//   3) 快照对象是 SBReusableSnapshotItemContainer（App 界面卡片），非整屏。
//
// v1.2 关键改动：
//   - 动画终点从 host.bounds（全屏）改为【启动源图标 frame】；
//   - position/bounds 弹簧动画方向反转：卡片当前 → 图标位置/图标尺寸；
//   - 图标位置三重保险：
//       (a) 启动时从 request applicationContext 取 bundleID，匹配桌面 SBIconView；
//       (b) 启动动画早期抓卡片 frame 的中心（≈图标中心，v0.3 日志已验证）；
//       (c) 打断时按快照中心找最近的桌面图标。
//       三者都失败则退回快照当前中心 + 默认图标尺寸（至少方向是缩小）。
//
// 安全原则（不变）：
//   - 所有 hook 先原样调用原实现、原样返回，不改系统行为、不阻止系统收尾；
//   - 抓快照/动画全在主线程 + @try/@catch，叠加视图不拦触摸，最多 1 个并发；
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
#include <float.h>

#pragma mark - 轻量日志

static const char *kLogCandidates[] = {
    "/var/jb/var/mobile/PLA_v13.log",
    "/var/jb/var/mobile/Documents/PLA_v13.log",
    "/var/jb/tmp/PLA_v13.log",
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

// 启动源图标 frame（启动动画的起点，v1.2 的缩小终点）
static CGRect gLaunchIconFrame = {{0, 0}, {0, 0}};
static BOOL gHaveLaunchIconFrame = NO;

// 动画早期缓存的 App 卡片快照（打断瞬间卡片可能已被清理）
static UIView *gCachedCardSnap = nil;
static CGRect gCachedCardFrame = {{0, 0}, {0, 0}};
static NSDate *gCachedCardDate = nil;

static NSTimeInterval const kLaunchWindow = 1.8;   // 打断距真·图标启动多久内视为"启动被打断"
static NSTimeInterval const kCacheValid = 1.8;     // 缓存快照有效期
static NSTimeInterval const kGhostLifetime = 0.9;  // 缩小续播存续时长（覆盖"点 B 的时刻"）
static CGSize const kFallbackIconSize = {60, 60};  // 兜底图标尺寸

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

// 从 request 的 applicationContext 里取 bundleID（尝试多个常见 key）
static NSString *PLABundleIDFromReq(id req) {
    id ctx = PLAReqValue(req, @"_applicationContext");
    NSArray *keys = @[@"bundleID", @"applicationBundleID", @"appBundleID", @"sceneID"];
    for (NSString *k in keys) {
        id v = PLAReqValue(ctx, k);
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) {
            return (NSString *)v;
        }
    }
    return nil;
}

// 在桌面视图树里按 bundleID 找 SBIconView 的屏幕 frame
static CGRect PLAFindIconFrameForBundleID(UIView *v, NSString *bid, UIWindow *key, int depth) {
    if (!v || depth > 14) return CGRectMake(0, 0, 0, 0);
    const char *cn = object_getClassName(v);
    if (cn && strcmp(cn, "SBIconView") == 0) {
        id icon = PLAReqValue(v, @"icon");
        NSString *ib = PLAReqValue(icon, @"applicationBundleID");
        if (ib && bid && [ib isEqualToString:bid]) {
            CGRect f = CGRectZero;
            @try { f = [v convertRect:v.bounds toView:key]; } @catch (NSException *e) { f = CGRectZero; }
            if (f.size.width > 20 && f.size.width < 220) return f;
        }
    }
    for (UIView *sub in v.subviews) {
        CGRect r = PLAFindIconFrameForBundleID(sub, bid, key, depth + 1);
        if (r.size.width > 20) return r;
    }
    return CGRectMake(0, 0, 0, 0);
}

// 找离某点最近的桌面图标 frame（备用）
static CGRect PLANearestIconFrame(UIView *v, CGPoint p, UIWindow *key, int depth, CGRect best, double *bestD) {
    if (!v || depth > 14) return best;
    const char *cn = object_getClassName(v);
    if (cn && strcmp(cn, "SBIconView") == 0) {
        CGRect f = CGRectZero;
        @try { f = [v convertRect:v.bounds toView:key]; } @catch (NSException *e) { f = CGRectZero; }
        if (f.size.width >= 40 && f.size.width <= 180) {
            CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
            double dx = c.x - p.x, dy = c.y - p.y;
            double d = dx * dx + dy * dy;
            if (d < *bestD) { *bestD = d; best = f; }
        }
    }
    for (UIView *sub in v.subviews) {
        best = PLANearestIconFrame(sub, p, key, depth + 1, best, bestD);
    }
    return best;
}

// 在所有 window 里按 bundleID 找图标 frame（图标在 SBHomeScreenWindow，未必是 keyWindow）
static CGRect PLAFindIconAllWindows(NSString *bid) {
    UIWindow *key = [UIApplication sharedApplication].keyWindow;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        CGRect f = PLAFindIconFrameForBundleID(w, bid, key ? key : w, 0);
        if (f.size.width > 20) return f;
    }
    return CGRectMake(0, 0, 0, 0);
}

// 在所有 window 里找离某点最近的图标 frame
static CGRect PLANearestIconAllWindows(CGPoint p) {
    UIWindow *key = [UIApplication sharedApplication].keyWindow;
    CGRect best = CGRectMake(0, 0, 0, 0);
    double bestD = DBL_MAX;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        best = PLANearestIconFrame(w, p, key ? key : w, 0, best, &bestD);
    }
    return best;
}

#pragma mark - 视觉续播（v1.2：缩小回图标）

static void PLAPlayCardContinuation(UIView *snap, CGRect startFrame, CGRect iconFrame) {
    if (!gEnabled) return;
    if (gActiveGhosts >= 1) return;   // 最多 1 个并发，杜绝叠加

    UIWindow *host = [UIApplication sharedApplication].keyWindow;
    if (!host) return;

    // 目标 frame：优先用记录/匹配到的图标；否则退回快照中心 + 默认图标尺寸
    CGRect target;
    if (iconFrame.size.width > 20 && iconFrame.origin.x > -300) {
        target = iconFrame;
        PLALog("target icon f=(%.0f,%.0f,%.0f,%.0f)",
               target.origin.x, target.origin.y, target.size.width, target.size.height);
    } else {
        target = CGRectMake(CGRectGetMidX(startFrame) - kFallbackIconSize.width / 2,
                            CGRectGetMidY(startFrame) - kFallbackIconSize.height / 2,
                            kFallbackIconSize.width, kFallbackIconSize.height);
        PLALog("target fallback (center) f=(%.0f,%.0f,%.0f,%.0f)",
               target.origin.x, target.origin.y, target.size.width, target.size.height);
    }

    snap.frame = startFrame;
    snap.contentMode = UIViewContentModeScaleAspectFill;
    snap.clipsToBounds = YES;
    // 圆角卡片（对齐视频里 App 窗口的圆角矩形样式）
    snap.layer.masksToBounds = YES;
    CGFloat startRadius = MIN(startFrame.size.width, startFrame.size.height) * 0.12;
    CGFloat endRadius = MIN(target.size.width, target.size.height) * 0.12;
    snap.layer.cornerRadius = startRadius;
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
    PLALog("ghost #%d start from=(%.0f,%.0f,%.0f,%.0f) spring=%.1f/%.1f/%.2f",
           gGhostTotal, startFrame.origin.x, startFrame.origin.y, startFrame.size.width, startFrame.size.height,
           gSpringStiffness, gSpringDamping, gSpringMass);

    @try {
        // 位置：弹簧从卡片中心 → 图标中心（缩小回图标）
        CASpringAnimation *pos = [CASpringAnimation animationWithKeyPath:@"position"];
        pos.mass = gSpringMass;
        pos.stiffness = gSpringStiffness;
        pos.damping = gSpringDamping;
        pos.fromValue = [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(startFrame), CGRectGetMidY(startFrame))];
        pos.toValue = [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(target), CGRectGetMidY(target))];
        pos.duration = MIN(pos.settlingDuration, 0.5);
        pos.removedOnCompletion = NO;
        pos.fillMode = kCAFillModeForwards;

        // 尺寸：弹簧从卡片尺寸 → 图标尺寸（核心反转点）
        CASpringAnimation *bnds = [CASpringAnimation animationWithKeyPath:@"bounds"];
        bnds.mass = gSpringMass;
        bnds.stiffness = gSpringStiffness;
        bnds.damping = gSpringDamping;
        bnds.fromValue = [NSValue valueWithCGRect:CGRectMake(0, 0, startFrame.size.width, startFrame.size.height)];
        bnds.toValue = [NSValue valueWithCGRect:CGRectMake(0, 0, target.size.width, target.size.height)];
        bnds.duration = MIN(bnds.settlingDuration, 0.5);
        bnds.removedOnCompletion = NO;
        bnds.fillMode = kCAFillModeForwards;

        // 圆角随尺寸一起收缩，保持圆角比例恒定
        CABasicAnimation *radius = [CABasicAnimation animationWithKeyPath:@"cornerRadius"];
        radius.fromValue = @(startRadius);
        radius.toValue = @(endRadius);
        radius.duration = 0.5;
        radius.removedOnCompletion = NO;
        radius.fillMode = kCAFillModeForwards;

        // 末尾淡出，露出真实图标（延后到缩小基本完成后，确保点 B 时仍可见）
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @1.0;
        fade.toValue = @0.0;
        fade.duration = 0.25;
        fade.beginTime = CACurrentMediaTime() + 0.60;
        fade.removedOnCompletion = NO;
        fade.fillMode = kCAFillModeForwards;

        [snap.layer addAnimation:pos forKey:@"pla_pos"];
        [snap.layer addAnimation:bnds forKey:@"pla_bounds"];
        [snap.layer addAnimation:radius forKey:@"pla_radius"];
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

#pragma mark - Hook: 动画创建（识别真·图标启动 + 读弹簧参数 + 记录图标位置 + 缓存卡片）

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
            gHaveLaunchIconFrame = NO;

            // (a) 立即用 bundleID 匹配桌面图标（此刻图标视图都在原位）
            NSString *bid = PLABundleIDFromReq(req);
            if (bid) {
                CGRect iconF = PLAFindIconAllWindows(bid);
                if (iconF.size.width > 20) {
                    gLaunchIconFrame = iconF;
                    gHaveLaunchIconFrame = YES;
                    PLALog("icon #%d bundle=%@ iconFrame f=(%.0f,%.0f,%.0f,%.0f)",
                           gLaunchTotal, bid, iconF.origin.x, iconF.origin.y, iconF.size.width, iconF.size.height);
                } else {
                    PLALog("icon #%d bundle=%@ no matching SBIconView", gLaunchTotal, bid);
                }
            } else {
                PLALog("icon #%d bundle=(nil)", gLaunchTotal);
            }
            PLALog("icon launch #%d spring=%.1f/%.1f/%.2f",
                   gLaunchTotal, gSpringStiffness, gSpringDamping, gSpringMass);

            // (b) 80ms 后动画卡片已布局，缓存快照；若 (a) 失败则用卡片中心当图标中心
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
                    if (!gHaveLaunchIconFrame && f.size.width > 20) {
                        // 卡片中心 ≈ 图标中心（v0.3 日志验证），尺寸用默认图标尺寸
                        CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
                        gLaunchIconFrame = CGRectMake(c.x - kFallbackIconSize.width / 2,
                                                      c.y - kFallbackIconSize.height / 2,
                                                      kFallbackIconSize.width, kFallbackIconSize.height);
                        gHaveLaunchIconFrame = YES;
                        PLALog("icon #%d from card center f=(%.0f,%.0f,%.0f,%.0f)",
                               gLaunchTotal, gLaunchIconFrame.origin.x, gLaunchIconFrame.origin.y,
                               gLaunchIconFrame.size.width, gLaunchIconFrame.size.height);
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

#pragma mark - Hook: 打断（orig 之前抓卡片，orig 之后叠加缩小续播）

static IMP gOrigWillInterrupt = NULL;

static void pla_willInterrupt(id self, SEL _cmd, id req) {
    BOOL shouldPlay = NO;
    UIView *snap = nil;
    CGRect startFrame = CGRectZero;
    CGRect iconFrame = gLaunchIconFrame;   // 用启动时记录的图标位置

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
            PLALog("interrupt #%d self=%s label=%@ uid=%@ since=%.2f dup=%d play=%d iconHave=%d",
                   gInterruptTotal, object_getClassName(self), label, uid, since, duplicate, shouldPlay, gHaveLaunchIconFrame);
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
                NSTimeInterval cacheAge = gCachedCardDate
                    ? [[NSDate date] timeIntervalSinceDate:gCachedCardDate] : 999;
                if (gCachedCardSnap && cacheAge >= 0 && cacheAge < kCacheValid) {
                    snap = gCachedCardSnap;
                    startFrame = gCachedCardFrame;
                    PLALog("card cached age=%.2f f=(%.0f,%.0f,%.0f,%.0f)",
                           cacheAge, startFrame.origin.x, startFrame.origin.y, startFrame.size.width, startFrame.size.height);
                    gCachedCardSnap = nil;
                    gCachedCardDate = nil;
                }
            }
            // (c) 若启动时没记录到图标位置，打断时用快照中心找最近桌面图标
            if (snap && !gHaveLaunchIconFrame) {
                CGPoint c = CGPointMake(CGRectGetMidX(startFrame), CGRectGetMidY(startFrame));
                CGRect nearest = PLANearestIconAllWindows(c);
                if (nearest.size.width > 20) {
                    iconFrame = nearest;
                    PLALog("icon from nearest f=(%.0f,%.0f,%.0f,%.0f)",
                           nearest.origin.x, nearest.origin.y, nearest.size.width, nearest.size.height);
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
        UIView *s = snap;
        CGRect sf = startFrame;
        CGRect ic = iconFrame;
        dispatch_async(dispatch_get_main_queue(), ^{
            PLAPlayCardContinuation(s, sf, ic);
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
        PLALog("=== PLA v1.3 loaded enabled=%d ===", gEnabled);

        PLAInstallFluidInit();
        PLAInstallVoid1("SBWorkspaceTransaction", "_willInterruptForTransitionRequest:",
                        3, (IMP)pla_willInterrupt, &gOrigWillInterrupt);
        PLALog("=== init done ===");
    }
}

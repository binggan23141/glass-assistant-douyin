// DyLiquidGlass.m — 抖音原生液态玻璃最小注入 dylib（arm64 / arm64e）。
//
// 只做两件事，不碰登录、网络、支付、沙盒文件：
//   1. hook -[AWEABTestManager setAbTestData:]，把四个液态玻璃 ABTest 键强写为 YES；
//   2. 兜底直调 AWELGNormalModeTabBarFullAbilityView 的 enableFakeLiquidGlass /
//      enableLiquidGlass / layoutLiquidGlass / layoutLiquidUI（在 layoutSubviews、
//      didMoveToWindow 以及启动后 3s/10s、回前台时触发）。
//
// 关闭注入效果：在抖音沙盒的 NSUserDefaults 里写 DouyinLiquidGlassEnabled = false
// 后重启抖音（默认开启）。
//
// 风险提示：任何对抖音的注入/重签名都可能被其风控检测，请只在小号上使用。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static IMP sOriginalSetAbTestData = NULL;
static IMP sOriginalFullAbilityLayout = NULL;
static IMP sOriginalTabBarDidMoveToWindow = NULL;
static BOOL sInNativeCall = NO;

static void DLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[DyLiquidGlass] %@", message);
}

static BOOL IsEnabled(void) {
    NSNumber *value = [[NSUserDefaults standardUserDefaults] objectForKey:@"DouyinLiquidGlassEnabled"];
    return value == nil || [value boolValue];
}

static void ForceFlags(NSMutableDictionary *dict) {
    if (!dict) return;
    dict[@"aiDouyinEnableLiquidGlass"] = @YES;
    dict[@"aiDouyinEnableFakeLiquidGlass"] = @YES;
    dict[@"aiDouyinEnableLiquidGlassHighDynamic"] = @YES;
    dict[@"aiDouyinEnableHighDynamicAnimationOnLiquidGlass"] = @YES;
}

#pragma mark - 路径 1：ABTest 注入

static void HookSetAbTestData(id self, SEL _cmd, NSDictionary *data) {
    if (!sOriginalSetAbTestData) return;
    if (!IsEnabled()) {
        ((void (*)(id, SEL, id))sOriginalSetAbTestData)(self, _cmd, data);
        return;
    }
    NSMutableDictionary *patched = [data isKindOfClass:[NSDictionary class]]
        ? [data mutableCopy]
        : [NSMutableDictionary dictionary];
    ForceFlags(patched);
    ((void (*)(id, SEL, id))sOriginalSetAbTestData)(self, _cmd, [patched copy]);
}

static void InstallAbTestHook(void) {
    Class cls = NSClassFromString(@"AWEABTestManager");
    if (!cls) { DLog(@"AWEABTestManager 不存在，跳过 ABTest 注入"); return; }
    SEL sel = NSSelectorFromString(@"setAbTestData:");
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) { DLog(@"setAbTestData: 不存在"); return; }
    sOriginalSetAbTestData = method_getImplementation(method);
    class_replaceMethod(cls, sel, (IMP)HookSetAbTestData, method_getTypeEncoding(method));
    DLog(@"已 hook -[AWEABTestManager setAbTestData:]");
}

static void ForceFlagsNow(void) {
    Class cls = NSClassFromString(@"AWEABTestManager");
    if (!cls) return;
    id manager = nil;
    SEL shared = NSSelectorFromString(@"sharedManager");
    if ([cls respondsToSelector:shared]) {
        manager = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
    }
    if (!manager) return;
    SEL getter = NSSelectorFromString(@"abTestData");
    NSDictionary *data = nil;
    if ([manager respondsToSelector:getter]) {
        data = ((id (*)(id, SEL))objc_msgSend)(manager, getter);
    }
    NSMutableDictionary *patched = [data isKindOfClass:[NSDictionary class]]
        ? [data mutableCopy]
        : [NSMutableDictionary dictionary];
    ForceFlags(patched);
    SEL setter = NSSelectorFromString(@"setAbTestData:");
    if ([manager respondsToSelector:setter]) {
        ((void (*)(id, SEL, id))objc_msgSend)(manager, setter, [patched copy]);
    }
    DLog(@"已立即强写四个液态玻璃 ABTest 开关");
}

#pragma mark - 路径 2：直调兜底

static void SendSelector(id object, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    @try {
        ((void (*)(id, SEL))objc_msgSend)(object, sel);
    } @catch (NSException *exception) {
        DLog(@"调用 %@ 异常: %@", selectorName, exception.reason);
    }
}

static void TryForceOnView(id view) {
    if (!view || sInNativeCall) return;
    sInNativeCall = YES;
    if ([view respondsToSelector:NSSelectorFromString(@"enableFakeLiquidGlass")]) {
        SendSelector(view, @"enableFakeLiquidGlass");
    } else if ([view respondsToSelector:NSSelectorFromString(@"enableLiquidGlass")]) {
        SendSelector(view, @"enableLiquidGlass");
    }
    SendSelector(view, @"layoutLiquidGlass");
    SendSelector(view, @"layoutLiquidUI");
    sInNativeCall = NO;
}

static void SweepSubviews(UIView *view, NSArray<NSString *> *classNames, int depth) {
    if (!view || depth > 32) return;
    NSString *className = NSStringFromClass([view class]);
    for (NSString *wanted in classNames) {
        if ([className containsString:wanted]) { TryForceOnView(view); break; }
    }
    for (UIView *subview in view.subviews) SweepSubviews(subview, classNames, depth + 1);
}

static void FullAbilityLayoutHook(id self, SEL _cmd) {
    if (sOriginalFullAbilityLayout) ((void (*)(id, SEL))sOriginalFullAbilityLayout)(self, _cmd);
    if (!IsEnabled()) return;
    TryForceOnView(self);
}

static void TabBarDidMoveToWindowHook(id self, SEL _cmd) {
    if (sOriginalTabBarDidMoveToWindow) ((void (*)(id, SEL))sOriginalTabBarDidMoveToWindow)(self, _cmd);
    if (!IsEnabled()) return;
    NSArray *names = @[@"AWELGNormalModeTabBarFullAbilityView",
                       @"AWENormalModeTabBarBlurView",
                       @"AWELGNormalModeTabBarGradientView"];
    SweepSubviews((UIView *)self, names, 0);
}

static void InstallDirectHooks(void) {
    Class full = NSClassFromString(@"AWELGNormalModeTabBarFullAbilityView");
    if (full) {
        SEL sel = NSSelectorFromString(@"layoutSubviews");
        Method method = class_getInstanceMethod(full, sel);
        if (method) {
            sOriginalFullAbilityLayout = method_getImplementation(method);
            class_replaceMethod(full, sel, (IMP)FullAbilityLayoutHook, method_getTypeEncoding(method));
            DLog(@"已 hook AWELGNormalModeTabBarFullAbilityView layoutSubviews");
        }
    }
    Class bar = NSClassFromString(@"AWENormalModeTabBar");
    if (bar) {
        SEL sel = NSSelectorFromString(@"didMoveToWindow");
        Method method = class_getInstanceMethod(bar, sel);
        if (method) {
            sOriginalTabBarDidMoveToWindow = method_getImplementation(method);
            class_replaceMethod(bar, sel, (IMP)TabBarDidMoveToWindowHook, method_getTypeEncoding(method));
            DLog(@"已 hook AWENormalModeTabBar didMoveToWindow");
        }
    }
}

static void SweepNow(void) {
    NSArray *names = @[@"AWELGNormalModeTabBarFullAbilityView",
                       @"AWENormalModeTabBarBlurView",
                       @"AWELGNormalModeTabBarGradientView"];
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window.hidden || window.alpha < 0.01) continue;
        SweepSubviews(window, names, 0);
    }
}

__attribute__((constructor))
static void DyLiquidGlassInit(void) {
    @autoreleasepool {
        DLog(@"loaded");
        InstallAbTestHook();
        ForceFlagsNow();
        InstallDirectHooks();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (IsEnabled()) SweepNow();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (IsEnabled()) SweepNow();
        });
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            if (IsEnabled()) SweepNow();
        }];
    }
}

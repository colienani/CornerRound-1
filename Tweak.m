//
//  CornerRound - 屏幕圆角 (iOS 15.6 / iPhone SE 3 / Dopamine rootless)
//
//  原理：
//  在 SpringBoard 里创建一个全屏、透明、不接收触摸的高层级 UIWindow，
//  窗口里放一个 CAShapeLayer（even-odd 填充）。路径 = 全屏矩形 + 圆角矩形，
//  even-odd 规则下只有四个角被填成黑色，从而在视觉上把方形 LCD 变成圆角屏。
//  因为窗口位于 SpringBoard 最上层，所以主屏幕、App 内、App 切换器、
//  锁屏、控制中心、设置界面都会生效。
//

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <notify.h>
#import <math.h>
#import <stdlib.h>

#define CR_DOMAIN_C        "com.xos.cornerround"
#define CR_PREFS_DOMAIN_C  "com.xos.cornerround.prefs"
#define CR_NOTIFY_CHANGED  "com.xos.cornerround/changed"
#define CR_NOTIFY_RESPRING "com.xos.cornerround/respring"
#define CR_PLIST_PATH      @"/var/mobile/Library/Preferences/com.xos.cornerround.plist"
#define CR_DEFAULT_RADIUS  30.0
#define CR_MAX_RADIUS      80.0

#pragma mark - 圆角遮罩视图

@interface CRCornerMaskView : UIView
@property (nonatomic, assign) CGFloat radius;
@property (nonatomic, strong, readonly) CAShapeLayer *shapeLayer;
- (void)cr_rebuildPath;
@end

@implementation CRCornerMaskView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        self.backgroundColor = [UIColor clearColor];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        _shapeLayer = [CAShapeLayer layer];
        _shapeLayer.fillColor = [UIColor blackColor].CGColor;
        _shapeLayer.fillRule = kCAFillRuleEvenOdd;
        [self.layer addSublayer:_shapeLayer];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self cr_rebuildPath];
}

- (void)setRadius:(CGFloat)radius {
    _radius = radius;
    [self cr_rebuildPath];
}

- (void)cr_rebuildPath {
    CGRect bounds = self.bounds;
    _shapeLayer.frame = bounds;

    if (CGRectIsEmpty(bounds)) {
        _shapeLayer.path = nil;
        return;
    }

    CGFloat maxRadius = MIN(bounds.size.width, bounds.size.height) / 2.0;
    CGFloat radius = MAX(0.0, MIN(_radius, maxRadius));

    if (radius <= 0.01) {
        // 半径为 0：不做任何遮挡，等于关闭
        _shapeLayer.path = nil;
        return;
    }

    UIBezierPath *path = [UIBezierPath bezierPathWithRect:bounds];
    [path appendPath:[UIBezierPath bezierPathWithRoundedRect:bounds cornerRadius:radius]];
    _shapeLayer.path = path.CGPath;
}

@end

#pragma mark - 不拦截触摸的窗口

// SpringBoard 的顶层窗口如果参与 hit-test，会把本该给前台 App 的触摸吃掉。
// 这几个私有方法让系统在窗口服务器层面跳过命中测试，实现真正的“点击穿透”。
@interface CRPassthroughWindow : UIWindow
@end

@implementation CRPassthroughWindow

- (BOOL)_ignoresHitTest {
    return YES;
}

- (BOOL)_usesWindowServerHitTesting {
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return NO;
}

@end

#pragma mark - 全局状态

static UIWindow *gOverlayWindow = nil;
static CRCornerMaskView *gMaskView = nil;
static CGFloat gStatusBarInset = 0.0;
static int gChangedToken = 0;
static int gRespringToken = 0;

static void CRStart(void);
static void CREnsureWindow(void);

#pragma mark - 读取设置

static BOOL CRReadNumberFromDomain(CFStringRef domain, CGFloat *outValue) {
    CFPreferencesAppSynchronize(domain);
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("radius"), domain);
    if (!value) {
        return NO;
    }

    BOOL ok = NO;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        double number = 0;
        if (CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &number)) {
            *outValue = (CGFloat)number;
            ok = YES;
        }
    }
    CFRelease(value);
    return ok;
}

static CGFloat CRReadRadius(void) {
    CGFloat result = CR_DEFAULT_RADIUS;
    BOOL found = CRReadNumberFromDomain(CFSTR(CR_DOMAIN_C), &result);

    // 兜底：某些 Preferences 版本会把值写到 bundle 自己的 domain
    if (!found) {
        found = CRReadNumberFromDomain(CFSTR(CR_PREFS_DOMAIN_C), &result);
    }

    // cfprefsd 偶尔会有缓存延迟，直接读一次 plist 作为兜底
    if (!found) {
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:CR_PLIST_PATH];
        id number = plist[@"radius"];
        if ([number respondsToSelector:@selector(doubleValue)]) {
            result = (CGFloat)[number doubleValue];
            found = YES;
        }
    }
    if (!found) {
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/Preferences/com.xos.cornerround.prefs.plist"];
        id number = plist[@"radius"];
        if ([number respondsToSelector:@selector(doubleValue)]) {
            result = (CGFloat)[number doubleValue];
            found = YES;
        }
    }

    if (!isfinite(result)) {
        result = CR_DEFAULT_RADIUS;
    }
    return MAX(0.0, MIN(result, CR_MAX_RADIUS));
}

#pragma mark - 状态栏内缩

// 圆角遮罩会盖住状态栏最左/最右的一小段。这里把时间/运营商往右推，
// 把电池/信号/Wi-Fi 往左推，让它们躲开黑色圆角。

static void (*gOriginalStatusBarLayout)(id, SEL) = NULL;
static BOOL gStatusBarHookInstalled = NO;

static CGFloat CRStatusBarInsetForRadius(CGFloat radius) {
    if (radius <= 0.1) {
        return 0.0;
    }
    return MIN(30.0, MAX(6.0, radius * 0.4));
}

static NSString *CRStatusBarItemIdentifier(id item) {
    if (!item) {
        return nil;
    }
    @try {
        id value = [item valueForKey:@"identifier"];
        if ([value isKindOfClass:[NSString class]]) {
            return value;
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return nil;
}

static NSInteger CRStatusBarItemType(id item) {
    if (!item) {
        return -1;
    }
    @try {
        id value = [item valueForKey:@"type"];
        if ([value respondsToSelector:@selector(integerValue)]) {
            return [value integerValue];
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return -1;
}

static void CRAdjustStatusBarView(UIView *view, CGFloat screenWidth) {
    if (!view) {
        return;
    }
    if (screenWidth <= 0.0) {
        screenWidth = [UIScreen mainScreen].bounds.size.width;
    }

    for (UIView *subview in view.subviews) {
        id item = nil;
        @try {
            item = [subview valueForKey:@"item"];
        } @catch (NSException *exception) {
            (void)exception;
        }

        NSString *identifier = [CRStatusBarItemIdentifier(item) lowercaseString];
        NSInteger type = CRStatusBarItemType(item);
        NSString *className = NSStringFromClass(subview.class);
        BOOL hasIdentifier = identifier.length > 0;

        BOOL isTimeItem = [identifier isEqualToString:@"time"] ||
                          (!hasIdentifier && type == 0) ||
                          [className containsString:@"Time"];

        BOOL isCarrierItem = [identifier containsString:@"carrier"] ||
                             [identifier containsString:@"operator"] ||
                             (!hasIdentifier && type == 4);

        BOOL isRightItem = [identifier containsString:@"battery"] ||
                           [identifier containsString:@"wifi"] ||
                           [identifier containsString:@"signal"] ||
                           [identifier containsString:@"cellular"] ||
                           [identifier containsString:@"bluetooth"] ||
                           (!hasIdentifier && (type == 6 || type == 8 || type == 9 || type == 12)) ||
                           [className containsString:@"Battery"] ||
                           [className containsString:@"Wifi"] ||
                           [className containsString:@"Signal"];

        if (isTimeItem) {
            // 时间居中时不要动；只有贴着左边时才往右让。
            CGRect frameInWindow = [subview convertRect:subview.bounds toView:nil];
            CGFloat centerX = CGRectGetMidX(frameInWindow);
            if (centerX <= screenWidth * 0.30) {
                subview.transform = CGAffineTransformMakeTranslation(gStatusBarInset, 0);
            } else {
                subview.transform = CGAffineTransformIdentity;
            }
        } else if (isCarrierItem) {
            subview.transform = CGAffineTransformMakeTranslation(gStatusBarInset, 0);
        } else if (isRightItem) {
            subview.transform = CGAffineTransformMakeTranslation(-gStatusBarInset, 0);
        } else {
            CRAdjustStatusBarView(subview, screenWidth);
        }
    }
}

static void CRStatusBarLayoutSubviews(id self, SEL _cmd) {
    if (gOriginalStatusBarLayout) {
        gOriginalStatusBarLayout(self, _cmd);
    }
    UIView *statusBarView = (UIView *)self;
    CRAdjustStatusBarView(statusBarView, statusBarView.bounds.size.width);
}

static void CRInstallStatusBarHook(void) {
    if (gStatusBarHookInstalled) {
        return;
    }

    Class statusBarClass = NSClassFromString(@"_UIStatusBar");
    if (!statusBarClass) {
        statusBarClass = NSClassFromString(@"UIStatusBar_Modern");
    }
    if (!statusBarClass) {
        return;
    }

    SEL selector = @selector(layoutSubviews);
    Method method = class_getInstanceMethod(statusBarClass, selector);
    if (!method) {
        return;
    }

    IMP original = method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    gOriginalStatusBarLayout = (void (*)(id, SEL))original;

    if (!class_addMethod(statusBarClass, selector, (IMP)CRStatusBarLayoutSubviews, types)) {
        method_setImplementation(method, (IMP)CRStatusBarLayoutSubviews);
    }
    gStatusBarHookInstalled = YES;
}

static void CRRefreshStatusBar(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            CRRefreshStatusBar();
        });
        return;
    }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (fabs(window.windowLevel - UIWindowLevelStatusBar) < 0.5 ||
            [NSStringFromClass(window.class) containsString:@"StatusBar"]) {
            CRAdjustStatusBarView(window, window.bounds.size.width);
            [window setNeedsLayout];
        }
    }
#pragma clang diagnostic pop
}

#pragma mark - 窗口管理

static UIWindowScene *CRFindWindowScene(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) {
        return nil;
    }

    UIWindowScene *fallback = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.activationState == UISceneActivationStateForegroundActive) {
            return windowScene;
        }
        if (!fallback) {
            fallback = windowScene;
        }
    }
    return fallback;
}

static void CREnsureWindow(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            CREnsureWindow();
        });
        return;
    }

    UIWindowScene *scene = CRFindWindowScene();
    if (!scene) {
        return;
    }

    if (gOverlayWindow && gOverlayWindow.windowScene == scene) {
        if (gOverlayWindow.hidden) {
            gOverlayWindow.hidden = NO;
        }
        return;
    }

    // 场景变了（例如系统重启了 SpringBoard 的窗口场景），重建窗口
    if (gOverlayWindow) {
        gOverlayWindow.hidden = YES;
        gOverlayWindow = nil;
        gMaskView = nil;
    }

    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    root.view.userInteractionEnabled = NO;
    root.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIWindow *window = [[CRPassthroughWindow alloc] initWithWindowScene:scene];
    CGRect bounds = scene.coordinateSpace.bounds;
    if (CGRectIsEmpty(bounds)) {
        bounds = [UIScreen mainScreen].bounds;
    }
    window.frame = bounds;
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    window.userInteractionEnabled = NO;
    // 高于状态栏、弹窗、音量 HUD，保证 App 内也盖得住
    window.windowLevel = UIWindowLevelStatusBar + 100000.0;
    window.rootViewController = root;
    window.hidden = NO;

    CRCornerMaskView *mask = [[CRCornerMaskView alloc] initWithFrame:root.view.bounds];
    [root.view addSubview:mask];

    gOverlayWindow = window;
    gMaskView = mask;

    CGFloat radius = CRReadRadius();
    mask.radius = radius;
    gStatusBarInset = CRStatusBarInsetForRadius(radius);
    CRRefreshStatusBar();

    NSLog(@"[CornerRound] overlay window created, radius = %.1f", mask.radius);
}

#pragma mark - 应用半径

static void CRApplyRadius(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            CRApplyRadius();
        });
        return;
    }
    if (!gMaskView) {
        return;
    }
    CGFloat radius = CRReadRadius();
    gMaskView.radius = radius;
    gStatusBarInset = CRStatusBarInsetForRadius(radius);
    CRRefreshStatusBar();
}

static void CRScheduleApply(void) {
    static NSUInteger generation = 0;
    NSUInteger current = ++generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (current != generation) {
            return;
        }
        CRApplyRadius();
    });
}

#pragma mark - 启动

static void CRStart(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        notify_register_dispatch(CR_NOTIFY_CHANGED, &gChangedToken,
                                 dispatch_get_main_queue(), ^(int token) {
            CRScheduleApply();
        });

        notify_register_dispatch(CR_NOTIFY_RESPRING, &gRespringToken,
                                 dispatch_get_main_queue(), ^(int token) {
            NSLog(@"[CornerRound] respring requested");
            exit(0);
        });

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserverForName:UIApplicationDidFinishLaunchingNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            CRStart();
        }];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            CREnsureWindow();
            CRApplyRadius();
        }];
        [center addObserverForName:UISceneDidActivateNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            CREnsureWindow();
            CRApplyRadius();
        }];
    });

    CRInstallStatusBarHook();
    CREnsureWindow();
    CRApplyRadius();

    // 刚注入时 UIApplication / windowScene 可能还没准备好，稍后重试
    static int retries = 0;
    if (!gOverlayWindow && retries < 30) {
        retries++;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            CRStart();
        });
    }
}

__attribute__((constructor)) static void CRInitialize(void) {
    @autoreleasepool {
        CRStart();
    }
}

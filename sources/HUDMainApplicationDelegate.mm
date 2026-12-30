#import <objc/runtime.h>
#import <unistd.h>

#import "HUDMainApplicationDelegate.h"
#import "HUDMainWindow.h"
#import "HUDRootViewController.h"
#import "HUDHelper.h"

#import "SBSAccessibilityWindowHostingController.h"
#import "UIWindow+Private.h"

static HUDMainWindow *gEmbeddedWindow = nil;

static void HostWindowOnSpringBoard(UIWindow *window)
{
    if (!window) return;
    id hosting = [[objc_getClass("SBSAccessibilityWindowHostingController") alloc] init];
    if (!hosting) {
        log_debug(OS_LOG_DEFAULT, "SpringBoard hosting controller missing");
        return;
    }
    unsigned int contextId = [window _contextId];
    double windowLevel = [window windowLevel];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:"v@:Id"];
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    [invocation setTarget:hosting];
    [invocation setSelector:NSSelectorFromString(@"registerWindowWithContextID:atLevel:")];
    [invocation setArgument:&contextId atIndex:2];
    [invocation setArgument:&windowLevel atIndex:3];
    [invocation invoke];
#pragma clang diagnostic pop
    log_debug(OS_LOG_DEFAULT, "SpringBoard hosted context %u level %.0f", contextId, windowLevel);
}

static UIWindow *MakeHUDWindow(BOOL forSpringBoard)
{
    UIWindowScene *scene = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
            if (![candidate isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)candidate;
            if (windowScene.activationState == UISceneActivationStateForegroundActive ||
                windowScene.activationState == UISceneActivationStateForegroundInactive) {
                scene = windowScene;
                break;
            }
            if (!scene) scene = windowScene;
        }
    }

    HUDMainWindow *window = nil;
    if (scene) {
        window = [[HUDMainWindow alloc] initWithWindowScene:scene];
    } else {
        window = [[HUDMainWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    }
    window.rootViewController = [[HUDRootViewController alloc] init];
    window.backgroundColor = [UIColor clearColor];
    window.userInteractionEnabled = NO;
    if (forSpringBoard) {
        window.windowLevel = 10000010.0;
        window.hidden = NO;
        [window makeKeyAndVisible];
        HostWindowOnSpringBoard(window);
    } else {
        window.windowLevel = UIWindowLevelStatusBar + 1.0;
        window.hidden = NO;
    }
    return window;
}

@implementation HUDMainApplicationDelegate {
    HUDRootViewController *_rootViewController;
    SBSAccessibilityWindowHostingController *_windowHostingController;
}

+ (void)presentEmbeddedHUD
{
    if (gEmbeddedWindow) {
        gEmbeddedWindow.hidden = NO;
    } else {
        gEmbeddedWindow = (HUDMainWindow *)MakeHUDWindow(NO);
    }
    [@"1" writeToFile:[HUDPidPath() stringByAppendingString:@".embedded"]
           atomically:YES
             encoding:NSUTF8StringEncoding
                error:nil];
    log_debug(OS_LOG_DEFAULT, "embedded HUD presented without TrollStore");
}

+ (void)dismissEmbeddedHUD
{
    gEmbeddedWindow.hidden = YES;
    unlink([[HUDPidPath() stringByAppendingString:@".embedded"] UTF8String]);
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary <UIApplicationLaunchOptionsKey, id> *)launchOptions
{
    log_debug(OS_LOG_DEFAULT, "- [HUDMainApplicationDelegate application:%{public}@ didFinishLaunchingWithOptions:%{public}@]", application, launchOptions);

    _rootViewController = [[HUDRootViewController alloc] init];
    self.window = MakeHUDWindow(YES);
    self.window.rootViewController = _rootViewController;
    _windowHostingController = [[objc_getClass("SBSAccessibilityWindowHostingController") alloc] init];
    return YES;
}

@end
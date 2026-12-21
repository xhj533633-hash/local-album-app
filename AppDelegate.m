#import "AppDelegate.h"
#import "RootViewController.h"
#import "LAAppSettings.h"
#import "LADiagnostics.h"

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    self.window.rootViewController = [[RootViewController alloc] init];
    self.window.backgroundColor = [UIColor secondarySystemBackgroundColor];
    // Settings 一般·外观 (follow system by default).
    [[LAAppSettings sharedSettings] applyAppearanceToWindow:self.window];
    [self.window makeKeyAndVisible];
    // v4.05: crash popup back on. Editor ratio/crop flash-exit
    // survived @try/@catch and no log ever surfaced because
    // presentPendingCrashIfAnyFrom was never called. Editor
    // entry clears the stale file, so a popup means a fresh
    // crash from the previous session.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [LADiagnostics presentPendingCrashIfAnyFrom:
            self.window.rootViewController];
    });
    return YES;
}
@end

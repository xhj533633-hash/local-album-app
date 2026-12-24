#import "AppDelegate.h"
#import "RootViewController.h"
#import "LAAppSettings.h"

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    self.window.rootViewController = [[RootViewController alloc] init];
    self.window.backgroundColor = [UIColor secondarySystemBackgroundColor];
    // Settings 一般·黑暗模式 (follow system by default).
    [[LAAppSettings sharedSettings] applyAppearanceToWindow:self.window];
    [self.window makeKeyAndVisible];
    // v4.21: crash log no longer auto-pops on launch; it is
    // still archived and viewable in 设置·指南.
    return YES;
}
@end

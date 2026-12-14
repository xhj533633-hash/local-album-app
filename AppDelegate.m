#import "AppDelegate.h"
#import "RootViewController.h"
#import "LAAppSettings.h"

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    self.window.rootViewController = [[RootViewController alloc] init];
    self.window.backgroundColor = [UIColor secondarySystemBackgroundColor];
    // Settings 一般·外观 (follow system by default).
    [[LAAppSettings sharedSettings] applyAppearanceToWindow:self.window];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

#import <UIKit/UIKit.h>
#import "AppDelegate.h"
#import "LADiagnostics.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        [LADiagnostics install]; // v3.36 crash capture
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}

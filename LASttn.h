#import <UIKit/UIKit.h>

// ObjC view of LASttnFactory.swift (@objc(LASttnFactory)).
// STTN video watermark removal, ported from QuZimu v1.10.
// onItemDone(index, outputURL, saveCopy, completion): host
// saves the finished item (local overwrite revertable /
// system PhotoKit overwrite / external copy), then calls
// completion(ok, errorMessage).
// onFinish(successCount, failures, cancelled): host
// dismisses the presented navigation controller.
NS_ASSUME_NONNULL_BEGIN
@interface LASttnFactory : NSObject
+ (UIViewController *)makeViewControllerWithURLs:
        (NSArray<NSURL *> *)urls
    names:(NSArray<NSString *> *)names
    onItemDone:(void (^)(NSInteger index, NSURL *outputURL,
                         BOOL saveCopy,
                         void (^completion)(BOOL ok,
                             NSString *_Nullable error)))onItemDone
    onFinish:(void (^)(NSInteger successCount,
                       NSArray<NSString *> *failures,
                       BOOL cancelled))onFinish;
@end
NS_ASSUME_NONNULL_END

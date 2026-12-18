#import <UIKit/UIKit.h>

// ObjC view of LAFolderPicker.swift (@objc(LAFolderPickerFactory)).
// Declared by hand so the ObjC compile does not depend on a
// build-generated -Swift.h header; the runtime class name is
// pinned by the @objc attribute on the Swift side.
NS_ASSUME_NONNULL_BEGIN
@interface LAFolderPickerFactory : NSObject
+ (UIViewController *)makeViewControllerWithCompletion:
    (void (^)(NSArray<NSURL *> * _Nullable urls))completion;
@end
NS_ASSUME_NONNULL_END

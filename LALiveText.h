#import <UIKit/UIKit.h>

// ObjC view of LALiveText.swift (@objc(LALiveTextController)).
// Declared by hand so the ObjC compile does not depend on a
// build-generated -Swift.h header; the runtime class name is
// pinned by the @objc attribute on the Swift side.
// v3.32: native Live Text (VisionKit, iOS 16+; no-op below).
NS_ASSUME_NONNULL_BEGIN
@interface LALiveTextController : NSObject
- (instancetype)initWithImageView:(UIImageView *)imageView;
// Analyse the displayed still and show the system Live Text
// button / selection; nil clears.
- (void)setImage:(UIImage * _Nullable)image;
- (void)clear;
// Keep the system overlay above the Live photo view.
- (void)bringOverlayToFront;
@property (nonatomic, readonly) BOOL hasActiveSelection;
@end
NS_ASSUME_NONNULL_END

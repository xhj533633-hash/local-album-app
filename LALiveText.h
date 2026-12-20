#import <UIKit/UIKit.h>

// ObjC view of LALiveText.swift (@objc(LALiveTextController)).
// Declared by hand so the ObjC compile does not depend on a
// build-generated -Swift.h header; the runtime class name is
// pinned by the @objc attribute on the Swift side.
// v3.37: the interaction sits on a transparent plain-UIView
// host covering the displayed image rect, NOT on the zooming
// imageView itself -- on the imageView, forming a selection
// blanked the photo (app alive, no crash).
NS_ASSUME_NONNULL_BEGIN
@interface LALiveTextController : NSObject
- (instancetype)initWithHostView:(UIView *)hostView;
// Analyse the displayed still for text presence; nil clears.
- (void)setImage:(UIImage * _Nullable)image;
- (void)clear;
@property (nonatomic, readonly) BOOL hasActiveSelection;
@property (nonatomic, readonly) BOOL hasText;
@property (nonatomic, copy, nullable) void (^onHasTextChanged)(BOOL hasText);
@end
NS_ASSUME_NONNULL_END

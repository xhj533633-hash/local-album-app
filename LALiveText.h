#import <UIKit/UIKit.h>

// ObjC view of LALiveText.swift (@objc(LALiveTextController)).
// Declared by hand so the ObjC compile does not depend on a
// build-generated -Swift.h header; the runtime class name is
// pinned by the @objc attribute on the Swift side.
// v3.40: interaction on a transparent host owned by the
// cell in its contentView -- sibling above the scrollView,
// frame = picture display rect, contentsRect unit (literal
// copy of minimal-test variant 5; anything inside the
// album's zoom scrollView blanked on device). Host eats
// touches only when hasText. layoutFrozen turns on in
// shouldSelectTextAt; cell freezes layout meanwhile.
NS_ASSUME_NONNULL_BEGIN
@interface LALiveTextController : NSObject
- (instancetype)initWithHostView:(UIView *)hostView;
// Analyse the displayed still for text presence; nil clears.
- (void)setImage:(UIImage * _Nullable)image;
- (void)clear;
@property (nonatomic, readonly) BOOL hasActiveSelection;
@property (nonatomic, readonly) BOOL layoutFrozen; // v3.38
@property (nonatomic, readonly) BOOL hasText;
@property (nonatomic, copy, nullable) void (^onHasTextChanged)(BOOL hasText);
@end
NS_ASSUME_NONNULL_END

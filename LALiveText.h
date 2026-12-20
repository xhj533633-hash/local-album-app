#import <UIKit/UIKit.h>

// ObjC view of LALiveText.swift (@objc(LALiveTextController)).
// Declared by hand so the ObjC compile does not depend on a
// build-generated -Swift.h header; the runtime class name is
// pinned by the @objc attribute on the Swift side.
// v3.39: interaction on a transparent bounds-filling
// subview of the cell's imageView (minimal test: only the
// zooming-view geometry blanked); layoutFrozen turns on in
// shouldSelectTextAt, cell freezes layout + pins offset.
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
@property (nonatomic, copy, nullable) void (^onLayoutFrozenChanged)(BOOL frozen); // v3.39
@end
NS_ASSUME_NONNULL_END

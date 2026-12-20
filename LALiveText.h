#import <UIKit/UIKit.h>

// ObjC view of LALiveText.swift (@objc(LALiveTextController)).
// Declared by hand so the ObjC compile does not depend on a
// build-generated -Swift.h header; the runtime class name is
// pinned by the @objc attribute on the Swift side.
// v3.36 diagnostic: v3.35 selection layer scrapped; the
// v3.34 chain is restored (interaction on the viewer cell's
// imageView, long-press selects in place) under LADiagnostics
// crash capture so the white-screen crash leaves a log.
NS_ASSUME_NONNULL_BEGIN
@interface LALiveTextController : NSObject
- (instancetype)initWithImageView:(UIImageView *)imageView;
// Analyse the displayed still for text presence; nil clears.
- (void)setImage:(UIImage * _Nullable)image;
- (void)clear;
- (void)bringOverlayToFront;
@property (nonatomic, readonly) BOOL hasActiveSelection;
@property (nonatomic, readonly) BOOL hasText;
@end
NS_ASSUME_NONNULL_END

#import <UIKit/UIKit.h>

// ObjC view of LALiveText.swift (@objc(LALiveTextController)).
// Declared by hand so the ObjC compile does not depend on a
// build-generated -Swift.h header; the runtime class name is
// pinned by the @objc attribute on the Swift side.
// v3.35: the viewer only analyses for text presence; the
// system ImageAnalysisInteraction lives in a dedicated
// full-screen selection layer presented on long-press /
// Live Text button tap (hosting it in the zooming, reused
// viewer cell crashed on long-press selection, v3.32-3.34).
NS_ASSUME_NONNULL_BEGIN
@interface LALiveTextController : NSObject
- (instancetype)initWithImageView:(UIImageView *)imageView;
// Analyse the displayed still for text presence; nil clears.
- (void)setImage:(UIImage * _Nullable)image;
- (void)clear;
- (void)bringOverlayToFront;
@property (nonatomic, readonly) BOOL hasActiveSelection;
@property (nonatomic, readonly) BOOL hasText;
@property (nonatomic, copy, nullable) void (^onAnalysisChanged)(void);
// Present the full-screen native selection layer.
- (void)presentSelectionLayerFrom:(UIViewController *)presenter;
@end
NS_ASSUME_NONNULL_END

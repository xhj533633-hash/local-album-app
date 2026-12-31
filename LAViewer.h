#import <UIKit/UIKit.h>
#import "LAStore.h"

NS_ASSUME_NONNULL_BEGIN

// Full-screen viewer: paging, pinch zoom, double-tap zoom-to-point,
// single-tap HUD toggle, swipe-down to dismiss, video playback,
// Album Bar (tap an album chip to move the current item), info
// panel, favorite, delete, share, save back to system Photos.
@interface LAViewerViewController : UIViewController
- (instancetype)initWithItems:(NSArray<NSDictionary *> *)items
                   startIndex:(NSInteger)startIndex
                   unlockMode:(LAUnlockMode)unlockMode;
@property (nonatomic, copy, nullable) void (^onChange)(void);
// v5.26: fired once when the viewer is being dismissed, so
// the grid can resume thumbnail playback / preview work it
// suspended on open (OverFullScreen skips its disappear).
@property (nonatomic, copy, nullable) void (^onDismiss)(void);
// v2.24 system/external libraries: read-only browsing. Delete,
// favorite, move, save-back, album bar and swipe-up delete are
// hidden/disabled; share and info stay.
@property (nonatomic, assign) BOOL readOnly;
// v2.26 system library: editable via PhotoKit (favorite, add to
// / remove from system album, delete with system confirmation).
// readOnly now means external sources only.
@property (nonatomic, assign) BOOL systemLibrary;
@property (nonatomic, copy, nullable) NSString *systemCollectionID;
// Transition support (handoff doc 4.5.1/4.5.2).
@property (nonatomic, readonly) NSInteger currentIndex;
@property (nonatomic, readonly, nullable) NSString *currentItemID;
@property (nonatomic, readonly, nullable) UIImage *currentImage;
// Set by the swipe-down gesture before dismissing so the fly-back
// animation starts from the dragged frame / faded backdrop.
@property (nonatomic, assign) CGRect dismissStartRect;   // window coords, zero = aspect-fit
@property (nonatomic, assign) CGFloat dismissBackdropAlpha; // 0 = opaque
@property (nonatomic, assign) CGFloat dismissCornerRadius; // dragged corner, fly-back start
@property (nonatomic, readonly) BOOL immersive;
- (UIColor *)backdropColor;
// On-screen rect of the current media (chrome-avoid shrink applied).
- (CGRect)currentMediaDisplayRect;
- (NSArray<UIView *> *)chromeViews;
- (void)setContentHiddenForTransition:(BOOL)hidden;
// v4.36: render the ambient mask synchronously from the grid
// thumbnail before the fly-in first frame.
- (void)prepareAmbientMaskWithImage:(nullable UIImage *)image;
- (void)fadeChromeForDismiss:(void (^)(void))completion;
@end

// Shared-element fly-in/fly-out between the grid and the viewer
// (4.5.1). The grid supplies the cell rect (scrolling to the item
// first on dismiss) and the thumbnail to fly; Reduce Motion falls
// back to a crossfade.
@interface LAViewerTransition : NSObject <UIViewControllerTransitioningDelegate>
@property (nonatomic, copy, nullable) CGRect (^rectForItemID)(NSString *itemID);
@property (nonatomic, copy, nullable) UIImage * _Nullable (^imageForItemID)(NSString *itemID);
@property (nonatomic, copy, nullable) void (^willFlyForItemID)(NSString *itemID);
@property (nonatomic, copy, nullable) void (^didFinishForItemID)(NSString *itemID);
@end

NS_ASSUME_NONNULL_END

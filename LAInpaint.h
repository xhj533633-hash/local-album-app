#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// v5.04 image watermark removal with on-device LaMa
// (advimman/lama, Apache-2.0; Core ML conversion
// mlboydaisuke/LaMa-CoreML, 800x800 image+mask -> image).
// The FP32 weights are 215MB -- far too large to bundle in
// the IPA or push through the repo -- so the model package
// downloads once on first use (sha256-verified), compiles
// on device and is cached in Application Support. After
// that first download everything runs fully offline.

// Stroke/rect mask overlay. Coordinates are normalized to
// the overlay bounds (= displayed media rect), so the same
// mask renders at any resolution.
@interface LAInpaintOverlay : UIView
@property (nonatomic, assign) BOOL boxMode; // NO brush, YES rect
// Each stroke: @{@"pts": [NSValue CGPoint normalized],
//                @"w":   @(normalized width vs overlay width)}
@property (nonatomic, strong, readonly) NSMutableArray *strokes;
// NSValue CGRect normalized.
@property (nonatomic, strong, readonly) NSMutableArray *rects;
- (BOOL)hasMask;
- (void)clearMask;
// v5.13: add a centred box (drag to move, corner to resize);
// any number of boxes accumulate into the one mask.
- (void)addBox;
@end

@interface LAInpaint : NSObject
// Downloads/compiles the model if needed, then inpaints.
// progress: 0..1 overall (download dominates first run),
// called on the main queue. completion on main queue;
// image nil + error text on failure/cancel.
+ (void)inpaintImage:(UIImage *)image
             overlay:(LAInpaintOverlay *)overlay
            progress:(void (^)(double fraction, NSString *detail))progress
          completion:(void (^)(UIImage *_Nullable result,
                               NSString *_Nullable error))completion;
+ (void)cancelCurrent;
+ (BOOL)modelReady;
// v5.14: shared model cache for the per-frame LaMa video
// engine -- same download/compile/cache as image inpaint.
+ (NSString *)compiledModelPath;
+ (void)ensureModelWithProgress:(void (^)(double fraction, NSString *detail))progress
                     completion:(void (^)(NSString *_Nullable error))completion;
@end

NS_ASSUME_NONNULL_END

// retrigger build
// retrigger 2
// retrigger 3
// retrigger 4

// retrigger v5.16 build

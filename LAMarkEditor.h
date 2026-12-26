#import <UIKit/UIKit.h>

// v4.89: TextMark (standalone app) editing module embedded
// verbatim into the image editor's mark mode. Tool logic,
// OCR straight-line highlight, last-tool/parameter memory,
// tap-to-edit text and text colour/outline/background are
// the standalone app's own code, not a reimplementation.
@interface LAMarkViewController : UIViewController
@property (nonatomic, assign) BOOL embedded; // v4.90 inline toolbar in editor, no standalone home
@property (nonatomic, copy) void (^onClose)(void);
@property (nonatomic, copy) void (^onChanged)(void);
- (void)loadImage:(UIImage *)image;
- (BOOL)hasMarks;
- (CGSize)markPixelSize;
- (void)drawMarksInContext:(CGContextRef)ctx;
@end

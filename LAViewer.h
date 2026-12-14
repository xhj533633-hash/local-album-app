#import <UIKit/UIKit.h>
#import "LAStore.h"

NS_ASSUME_NONNULL_BEGIN

// Full-screen viewer: paging, pinch zoom, double-tap reset, video
// playback, Album Bar (tap an album chip to move the current item),
// info panel, favorite, delete, share, save back to system Photos.
@interface LAViewerViewController : UIViewController
- (instancetype)initWithItems:(NSArray<NSDictionary *> *)items
                   startIndex:(NSInteger)startIndex
                   unlockMode:(LAUnlockMode)unlockMode;
@property (nonatomic, copy, nullable) void (^onChange)(void);
@end

NS_ASSUME_NONNULL_END

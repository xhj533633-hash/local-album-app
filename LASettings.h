#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LASpacingCornerViewController : UIViewController
@property (nonatomic, copy, nullable) NSString *scopeKey; // v3.83 per-album
@end

@interface LASettingsViewController : UIViewController
@property (nonatomic, copy, nullable) void (^onLockNow)(void);
@property (nonatomic, copy, nullable) void (^onChangePassword)(void);
@property (nonatomic, copy, nullable) void (^onSetDecoyPassword)(void);
@end

NS_ASSUME_NONNULL_END

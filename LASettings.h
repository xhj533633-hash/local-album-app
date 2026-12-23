#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LASpacingCornerViewController : UIViewController
@property (nonatomic, copy, nullable) NSString *scopeKey; // v3.83 per-album
@property (nonatomic, copy, nullable) void (^onPreview)(CGFloat horizontal, CGFloat vertical, NSNumber * _Nullable sideMargin, CGFloat corner); // v4.50 sideMargin nil = derived
@property (nonatomic, copy, nullable) void (^onCancel)(void);
@property (nonatomic, copy, nullable) void (^onDone)(void); // v3.85 clear preview
@end

@interface LASettingsViewController : UIViewController
@property (nonatomic, copy, nullable) void (^onLockNow)(void);
@property (nonatomic, copy, nullable) void (^onChangePassword)(void);
@property (nonatomic, copy, nullable) void (^onSetDecoyPassword)(void);
@end

NS_ASSUME_NONNULL_END

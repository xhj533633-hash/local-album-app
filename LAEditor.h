#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
@interface LAEditorViewController : UIViewController
- (instancetype)initWithSourceURL:(NSURL *)url isVideo:(BOOL)isVideo;
@property (nonatomic, copy, nullable) void (^onSave)(NSURL *editedURL);
@end
NS_ASSUME_NONNULL_END

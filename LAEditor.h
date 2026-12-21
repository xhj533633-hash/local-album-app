#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
@interface LAEditorViewController : UIViewController
- (instancetype)initWithSourceURL:(NSURL *)url isVideo:(BOOL)isVideo;
@property (nonatomic, copy, nullable) void (^onSave)(NSURL *editedURL);
// v4.14 分段导出: several files at once (falls back to onSave per file)
@property (nonatomic, copy, nullable) void (^onSaveMultiple)(NSArray<NSURL *> *editedURLs);
@end
NS_ASSUME_NONNULL_END

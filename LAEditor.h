#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
@interface LAEditorViewController : UIViewController
- (instancetype)initWithSourceURL:(NSURL *)url isVideo:(BOOL)isVideo;
@property (nonatomic, copy, nullable) void (^onSave)(NSURL *editedURL);
// v4.33: 完成 menu 保存 (overwrite original) vs 保存为拷贝
// (onSave, new item). overwriteEnabled=NO greys 保存 out
// (external read-only / system Live), note is its subtitle.
@property (nonatomic, copy, nullable) void (^onSaveOverwrite)(NSURL *editedURL);
@property (nonatomic, assign) BOOL overwriteEnabled;
@property (nonatomic, copy, nullable) NSString *overwriteNote;
// v4.34: media edited before (system adjustment data / local
// original backup) shows a red 复原 button in place of 完成
// until a new edit is made; tapping it confirms, then onRevert.
@property (nonatomic, assign) BOOL revertAvailable;
@property (nonatomic, copy, nullable) void (^onRevert)(void);
// v4.14 分段导出: several files at once (falls back to onSave per file)
@property (nonatomic, copy, nullable) void (^onSaveMultiple)(NSArray<NSURL *> *editedURLs);
@end
NS_ASSUME_NONNULL_END

#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
@interface LAEditorViewController : UIViewController
- (instancetype)initWithSourceURL:(NSURL *)url isVideo:(BOOL)isVideo;
@property (nonatomic, copy, nullable) void (^onSave)(NSURL *editedURL);
// v4.65: tap 完成 overwrites the original (onSaveOverwrite),
// long-press 完成 saves a copy (onSave, new item).
// overwriteEnabled=NO (external read-only / system Live):
// tap shows overwriteNote and offers the copy path.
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

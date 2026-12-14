#import <UIKit/UIKit.h>
#import "LAStore.h"

NS_ASSUME_NONNULL_BEGIN

// HashPhotos-style album picker: search on top, 最近使用 / 固定 sections
// first, then all albums with cover + count, 新建相册 at the top.
// Used by the main app (switch album / move items) and by the share
// extension (choose where shared media goes).
@interface LAPickerViewController : UIViewController

@property (nonatomic, copy) NSString *pickerTitle;
// Show 全部照片 / 收藏 / 最近删除 rows (album switching in main app).
@property (nonatomic, assign) BOOL showSmartScopes;
// Show private albums (locked ones ask for the password on tap).
@property (nonatomic, assign) BOOL includePrivate;
// Current unlock state; LAUnlockLocked means private rows prompt.
@property (nonatomic, assign) LAUnlockMode unlockMode;
// Allow creating a new (normal) album from the picker.
@property (nonatomic, assign) BOOL allowCreate;
@property (nonatomic, assign) BOOL showCancel;

// Exactly one of these fires, then the picker dismisses itself when
// presented modally (in the extension the host handles closing).
@property (nonatomic, copy, nullable) void (^onPickAlbum)(NSString *albumID);
@property (nonatomic, copy, nullable) void (^onPickScope)(NSDictionary *scope);
@property (nonatomic, copy, nullable) void (^onCancel)(void);

@end

NS_ASSUME_NONNULL_END

#import <UIKit/UIKit.h>

// v3.36 diagnostic build: crash capture for the Live Text
// long-press white-screen crash (v3.32-3.34 chain restored
// after v3.35 selection layer was scrapped by the user).
// Uncaught exceptions and fatal signals write reason + stack
// to Documents/last-crash.txt; Live Text breadcrumbs append
// to Documents/live-text-diag.log. Next launch shows an alert
// with copy/share so the log can be sent back for diagnosis.
NS_ASSUME_NONNULL_BEGIN
@interface LADiagnostics : NSObject
// Install handlers; call as early as possible (main).
+ (void)install;
// Timestamped breadcrumb: appended to the diag log on disk
// (fsynced) and kept in memory for the signal handler.
+ (void)log:(NSString *)message;
// v5.51: batched diagnostic lines (thumbnail-start summaries).
// Appended on a serial background queue without fsync, so
// logging itself never stalls the main thread / scrolling.
+ (void)logBatched:(NSString *)message;
// v4.21: no auto-popup on launch; the snapshot is archived
// and viewable on demand via 设置·指南.
// Present the latest archived log on demand (设置·指南 entry),
// or a 暂无崩溃日志 notice when there is none.
+ (void)presentLatestLogFrom:(UIViewController *)presenter;
@end
NS_ASSUME_NONNULL_END

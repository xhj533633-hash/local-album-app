#import "LADiagnostics.h"
#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

// Precomputed C paths / breadcrumb so the signal handler only
// touches async-signal-safe calls (open/write/backtrace fd).
static char gCrashPath[1024];
static char gBreadcrumb[512];
static NSUncaughtExceptionHandler *gPrevHandler;

static NSString *LADocPath(NSString *name) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:name];
}

static void LAWriteCrashFile(NSString *text) {
    [text writeToFile:LADocPath(@"last-crash.txt") atomically:NO
             encoding:NSUTF8StringEncoding error:nil];
}

static void LASignalHandler(int sig) {
    int fd = open(gCrashPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        const char *head = "SIGNAL crash\nsignal=";
        write(fd, head, strlen(head));
        char num[16];
        int n = 0, v = sig;
        if (v == 0) num[n++] = '0';
        char rev[16]; int r = 0;
        while (v > 0) { rev[r++] = (char)('0' + v % 10); v /= 10; }
        while (r > 0) num[n++] = rev[--r];
        num[n++] = '\n';
        write(fd, num, (size_t)n);
        const char *bc = "last breadcrumb: ";
        write(fd, bc, strlen(bc));
        write(fd, gBreadcrumb, strlen(gBreadcrumb));
        write(fd, "\nbacktrace:\n", 12);
        void *frames[64];
        int count = backtrace(frames, 64);
        backtrace_symbols_fd(frames, count, fd);
        fsync(fd);
        close(fd);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void LAExceptionHandler(NSException *exception) {
    NSString *text = [NSString stringWithFormat:
        @"EXCEPTION crash\nname=%@\nreason=%@\n"
         "last breadcrumb: %s\ncallStack:\n%@\n",
        exception.name, exception.reason, gBreadcrumb,
        [exception.callStackSymbols componentsJoinedByString:@"\n"]];
    LAWriteCrashFile(text);
    if (gPrevHandler) gPrevHandler(exception);
}

static NSString *LAReadDoc(NSString *name) {
    return [NSString stringWithContentsOfFile:LADocPath(name)
        encoding:NSUTF8StringEncoding error:nil] ?: @"";
}

static void LAWriteDoc(NSString *name, NSString *text) {
    [text writeToFile:LADocPath(name) atomically:YES
             encoding:NSUTF8StringEncoding error:nil];
}

@implementation LADiagnostics

// v4.06: why the v4.05 popup fired only once. Two holes:
// (1) install logged "app launch" BEFORE the pending check ran
//     (1.2s later), so the diag log's last line was never the
//     DANGER tail -- kill-type deaths (jetsam/watchdog, no crash
//     file) never surfaced. Only the first popup, backed by a
//     real crash file, showed.
// (2) Editor entry deleted last-crash.txt, destroying evidence
//     the user had dismissed with 稍后 before copying.
// Fix: snapshot the previous session at install, before logging
// this launch; a foreground-session flag (written on become
// active, removed on background/terminate) marks abnormal death
// even with no crash file and a "done" tail; the snapshot is
// kept in pending-crash.txt + crash-archive.txt. v4.21: no
// longer auto-presented on launch; 设置·指南 keeps a permanent
// 上次崩溃日志 entry to view/copy/share/clear it on demand.
+ (void)install {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = LADocPath(@"last-crash.txt");
        strlcpy(gCrashPath, path.UTF8String, sizeof(gCrashPath));
        strlcpy(gBreadcrumb, "(none)", sizeof(gBreadcrumb));
        gPrevHandler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(&LAExceptionHandler);
        int sigs[] = {SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP};
        for (int i = 0; i < 6; i++) signal(sigs[i], &LASignalHandler);

        // Snapshot previous session BEFORE logging this launch.
        NSString *crash = LAReadDoc(@"last-crash.txt");
        NSString *diag = LAReadDoc(@"live-text-diag.log");
        BOOL flagLeft = [[NSFileManager defaultManager]
            fileExistsAtPath:LADocPath(@"session-active.flag")];
        BOOL dangerTail = NO;
        if (diag.length) {
            NSArray<NSString *> *lines =
                [diag componentsSeparatedByString:@"\n"];
            for (NSInteger i = (NSInteger)lines.count - 1; i >= 0; i--) {
                NSString *l = lines[i];
                if (!l.length) continue;
                if ([l containsString:@"app launch"]) continue;
                dangerTail = [l containsString:@"DANGER"];
                break;
            }
        }
        if (crash.length || flagLeft || dangerTail) {
            NSString *tail = diag.length > 8000
                ? [diag substringFromIndex:diag.length - 8000] : diag;
            NSString *full = [NSString stringWithFormat:
                @"%@\n--- diag log (tail) ---\n%@",
                crash.length ? crash
                    : @"(no crash file; previous foreground session "
                       "ended abnormally: kill/watchdog/jetsam)",
                tail];
            LAWriteDoc(@"pending-crash.txt", full);
            LAWriteDoc(@"crash-archive.txt", full);
        }

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
                LAWriteDoc(@"session-active.flag",
                    [[NSDate date] description]);
            }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
            object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
                [[NSFileManager defaultManager] removeItemAtPath:
                    LADocPath(@"session-active.flag") error:nil];
                [LADiagnostics log:@"session background (clean)"];
            }];
        [nc addObserverForName:UIApplicationWillTerminateNotification
            object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
                [[NSFileManager defaultManager] removeItemAtPath:
                    LADocPath(@"session-active.flag") error:nil];
                [LADiagnostics log:@"session terminate (clean)"];
            }];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
            object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
                [LADiagnostics log:@"DANGER memory warning"];
            }];
        [self log:@"app launch, diagnostics installed"];
    });
}

+ (void)appendLine:(NSString *)line sync:(BOOL)sync {
    NSString *path = LADocPath(@"live-text-diag.log");
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:path
            contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (!fh) return;
    // Keep the log bounded: restart past 256 KB. v4.06: seek
    // back to 0 after truncating -- the old code left the offset
    // past the bound, leaving a sparse NUL-filled file.
    if ([fh seekToEndOfFile] > 256 * 1024) {
        [fh truncateFileAtOffset:0];
        [fh seekToFileOffset:0];
    }
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    if (sync) [fh synchronizeFile];
    [fh closeFile];
}

+ (NSString *)timestampedLine:(NSString *)message {
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss.SSS";
    });
    // NSDateFormatter is not thread-safe for concurrent use.
    @synchronized (fmt) {
        return [NSString stringWithFormat:@"%@ %@\n",
            [fmt stringFromDate:[NSDate date]], message];
    }
}

+ (void)log:(NSString *)message {
    NSString *line = [self timestampedLine:message];
    strlcpy(gBreadcrumb, line.UTF8String, sizeof(gBreadcrumb));
    [self appendLine:line sync:YES];
}

// v5.51: summary lines only (one per 20 thumbnail first
// frames, plus scope markers). Serial background queue, no
// fsync: the diagnostic must not become part of the lag it
// measures. Breadcrumb still updated for crash context.
+ (void)logBatched:(NSString *)message {
    NSString *line = [self timestampedLine:message];
    strlcpy(gBreadcrumb, line.UTF8String, sizeof(gBreadcrumb));
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("la.diag.batched",
                                      DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, ^{ [self appendLine:line sync:NO]; });
}

+ (void)presentText:(NSString *)full
               from:(UIViewController *)presenter {
    NSString *summary = full.length > 1200
        ? [full substringToIndex:1200] : full;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"诊断：上次崩溃日志"
        message:summary
        preferredStyle:UIAlertControllerStyleAlert];
    __weak UIViewController *weakPresenter = presenter;
    // Copy/share/关闭 keep the log viewable in 设置·指南.
    // Only 清除 deletes it.
    [alert addAction:[UIAlertAction actionWithTitle:@"复制日志"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = full;
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"分享日志"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            UIActivityViewController *share =
                [[UIActivityViewController alloc]
                    initWithActivityItems:@[full] applicationActivities:nil];
            UIViewController *top = weakPresenter;
            while (top.presentedViewController)
                top = top.presentedViewController;
            share.popoverPresentationController.sourceView = top.view;
            [top presentViewController:share animated:YES completion:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清除并关闭"
        style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSString *name in @[@"last-crash.txt",
                    @"live-text-diag.log", @"pending-crash.txt",
                    @"crash-archive.txt"])
                [fm removeItemAtPath:LADocPath(name) error:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭"
        style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

+ (void)presentLatestLogFrom:(UIViewController *)presenter {
    if (!presenter) return;
    NSString *full = LAReadDoc(@"pending-crash.txt");
    if (!full.length) full = LAReadDoc(@"crash-archive.txt");
    // Always append the CURRENT diag log tail so this
    // session's lines are visible
    // even when an old crash snapshot exists.
    if (full.length) {
        NSString *diag = LAReadDoc(@"live-text-diag.log");
        if (diag.length > 40000)
            diag = [diag substringFromIndex:diag.length - 40000];
        if (diag.length)
            full = [NSString stringWithFormat:
                @"%@\n--- diag log (current tail) ---\n%@",
                full, diag];
    }
    if (!full.length) {
        NSString *crash = LAReadDoc(@"last-crash.txt");
        NSString *diag = LAReadDoc(@"live-text-diag.log");
        if (crash.length || diag.length)
            full = [NSString stringWithFormat:@"%@\n--- diag log ---\n%@",
                crash.length ? crash : @"(no crash file)", diag];
    }
    if (!full.length) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"诊断：上次崩溃日志"
            message:@"暂无崩溃日志。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
            style:UIAlertActionStyleCancel handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self presentText:full from:presenter];
}

@end

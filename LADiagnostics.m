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

@implementation LADiagnostics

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
        [self log:@"app launch, diagnostics installed"];
    });
}

+ (void)log:(NSString *)message {
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss.SSS";
    });
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
        [fmt stringFromDate:[NSDate date]], message];
    strlcpy(gBreadcrumb, line.UTF8String, sizeof(gBreadcrumb));
    NSString *path = LADocPath(@"live-text-diag.log");
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:path
            contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (!fh) return;
    // Keep the log bounded: restart past 128 KB.
    if ([fh seekToEndOfFile] > 128 * 1024) {
        [fh truncateFileAtOffset:0];
    }
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh synchronizeFile];
    [fh closeFile];
}

+ (void)presentPendingCrashIfAnyFrom:(UIViewController *)presenter {
    static BOOL shown;
    if (shown || !presenter) return;
    NSString *crash = [NSString stringWithContentsOfFile:
        LADocPath(@"last-crash.txt") encoding:NSUTF8StringEncoding
        error:nil];
    NSString *diag = [NSString stringWithContentsOfFile:
        LADocPath(@"live-text-diag.log") encoding:NSUTF8StringEncoding
        error:nil];
    // No crash file but the previous session died right at a
    // Live Text danger point (kill/watchdog/jetsam leave no
    // handler trace): still surface the breadcrumb log.
    BOOL dangerTail = NO;
    if (!crash.length && diag.length) {
        NSArray<NSString *> *lines = [diag componentsSeparatedByString:@"\n"];
        for (NSInteger i = (NSInteger)lines.count - 1; i >= 0; i--) {
            NSString *l = lines[i];
            if (!l.length) continue;
            dangerTail = [l containsString:@"DANGER"];
            break;
        }
    }
    if (!crash.length && !dangerTail) return;
    shown = YES;
    NSString *full = [NSString stringWithFormat:@"%@\n--- diag log ---\n%@",
        crash.length ? crash : @"(no crash file; died at danger point)",
        diag ?: @""];
    NSString *summary = full.length > 1200
        ? [full substringToIndex:1200] : full;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"诊断：上次崩溃日志"
        message:summary
        preferredStyle:UIAlertControllerStyleAlert];
    __weak UIViewController *weakPresenter = presenter;
    [alert addAction:[UIAlertAction actionWithTitle:@"复制日志"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = full;
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"分享日志"
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            UIActivityViewController *share =
                [[UIActivityViewController alloc]
                    initWithActivityItems:@[full] applicationActivities:nil];
            [weakPresenter presentViewController:share animated:YES
                                      completion:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清除并关闭"
        style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            NSFileManager *fm = [NSFileManager defaultManager];
            [fm removeItemAtPath:LADocPath(@"last-crash.txt") error:nil];
            [fm removeItemAtPath:LADocPath(@"live-text-diag.log") error:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后"
        style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

@end

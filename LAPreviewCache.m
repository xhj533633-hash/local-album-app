#import "LAPreviewCache.h"
#import "LAStore.h"
#import "LAAppSettings.h"
#import "LADiagnostics.h"
#import <unistd.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>

// v5.27: selectable specs (设置·缩略图·缩略视频格式).
// 720P is the v4.53 spec and stays the default: long edge
// 1280, min(30, source) fps, ~0.105 bit/px/frame capped
// 3.0Mbps. 540P trades a little sharpness for much faster
// generation and lighter decode: long edge 960, min(30,
// source) fps, same bit/px capped 1.75Mbps. 360P (v5.33)
// goes further: long edge 640, min(30, source) fps, capped
// 0.8Mbps. (v5.42: 540P/360P were capped at 24fps in
// v5.27/v5.33; uneven frame dropping from 30/60fps sources
// made motion judder -- back to min(30, source) like 720P.) Never upscaled any way; low-resolution sources
// keep their size. 原画直通 (v5.35, format 3) skips the
// transcode entirely: ranges are keyframe-aligned, spliced
// into a video-only composition and remuxed with the
// passthrough preset -- original resolution/bitrate/fps,
// generation is a sample copy (seconds). Codecs that refuse
// MP4 remux fall back to the 720P transcode.
static const double kLAPreviewClipSeconds = 20;

@interface LAPreviewCache ()
// v5.42: back to the early 2-wide transcode queue (v5.40
// serialised it to 1, which halved generation throughput
// and, with the v5.41 cache purge, left a screenful of
// previews generating one by one). Priority (customised)
// ops carry VeryHigh queue priority so they run ahead of
// queued normal ops; total concurrency is 2.
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, strong) NSMutableSet<NSString *> *priorityKeys;
// Priority requests made or queued while suspended (viewer /
// sheet / fullscreen page open) are kept here
// (key -> {item, spec, epoch, generation}) with their
// callbacks still in `pending`, and re-issued on resume; the
// plain path drops them and relies on the grid re-asking,
// which a one-off custom save never does.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *deferredPriority;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray *> *pending;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *failedAt;
@property (nonatomic, assign) NSUInteger epoch;
// v4.48: per-key generation, bumped on removal so an in-flight
// transcode for a deleted/overwritten item discards its output
// instead of resurrecting the cache file.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *keyGenerations;
// v5.26: viewer-open suspension. operations maps key -> queued/
// running op so suspension can cancel the not-yet-started ones
// and finish their callbacks (no retry penalty); executing
// transcodes poll `suspended` and abort. activeRequestIDs are
// in-flight PhotoKit requests, cancelled on suspension.
@property (nonatomic, assign) BOOL suspended;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSOperation *> *operations;
// key -> item / {spec, epoch, generation} captured at enqueue,
// so a queued priority op cancelled by suspension can be
// re-issued verbatim on resume.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *operationItems;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *operationContexts;
// Keys whose executing transcode was interrupted by a
// suspension. Their finish must never record a today-failure,
// even when the abort tail only lands after resume (v5.39's
// no-retry-today would otherwise leave those thumbnails as
// posters all day after a quick viewer open-close).
@property (nonatomic, strong) NSMutableSet<NSString *> *suspendedAbortKeys;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *activeRequestIDs;
// In-flight PHAssetResourceManager paired-video copies
// (system Live), cancelled on suspension like PhotoKit
// video requests instead of waiting out the 30s semaphore.
@property (nonatomic, strong) NSMutableSet<NSNumber *> *activeResourceRequestIDs;
// v5.41: in-memory index of preview file names (no .mp4) +
// preview-key memo. Entering an album used to recompute
// spec merge + SHA-256 + up to 4 file stats per cell on the
// main thread before the first thumbnail could start.
@property (nonatomic, strong) NSMutableSet<NSString *> *fileIndex;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *keyMemo;
@end

@implementation LAPreviewCache

+ (instancetype)sharedCache {
    static LAPreviewCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[LAPreviewCache alloc] init]; });
    return cache;
}

// Caller holds @synchronized(self). Persists today's failure
// timestamps so the no-retry window survives relaunch.
- (void)persistFailedAtLocked {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSCalendar *cal = [NSCalendar currentCalendar];
    for (NSString *k in self.failedAt.allKeys) {
        NSDate *d = self.failedAt[k];
        if ([cal isDateInToday:d])
            out[k] = @([d timeIntervalSince1970]);
        else
            [self.failedAt removeObjectForKey:k];
    }
    [[NSUserDefaults standardUserDefaults]
        setObject:out forKey:@"la_preview_failed_at"];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // v4.53 spec bump (540 -> 1280): every file already in
        // ThumbPreviews is an old-spec preview whose hash key no
        // longer matches, so it would orphan and inflate the
        // Settings cache size forever. Purge once on first use;
        // new-spec previews regenerate on demand.
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if (![defaults boolForKey:@"la_preview_spec_1280_purged"]) {
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSURL *url in [fm contentsOfDirectoryAtURL:[self cacheDirectory]
                                 includingPropertiesForKeys:nil
                                                    options:0 error:nil])
                [fm removeItemAtURL:url error:nil];
            [defaults setBool:YES forKey:@"la_preview_spec_1280_purged"];
        }
        _queue = [[NSOperationQueue alloc] init];
        _queue.maxConcurrentOperationCount = 2; // v5.42 early 2-wide, see above
        _queue.qualityOfService = NSQualityOfServiceUserInitiated; // v3.71 visible previews first
        _priorityKeys = [NSMutableSet set];
        _deferredPriority = [NSMutableDictionary dictionary];
        _pending = [NSMutableDictionary dictionary];
        // v5.39: failures persist for the calendar day --
        // a failed transcode (unreadable / undownloaded /
        // interrupted) used to retry every 120s on every
        // grid pass, keeping 2 transcode slots + decoders
        // busy and the phone hot. Reload today's failures;
        // yesterday's are pruned so a later visit retries.
        _failedAt = [NSMutableDictionary dictionary];
        NSDictionary *savedFailures = [defaults
            dictionaryForKey:@"la_preview_failed_at"];
        NSCalendar *cal = [NSCalendar currentCalendar];
        for (NSString *k in savedFailures) {
            NSDate *d = [NSDate dateWithTimeIntervalSince1970:
                [savedFailures[k] doubleValue]];
            if ([cal isDateInToday:d]) _failedAt[k] = d;
        }
        _keyGenerations = [NSMutableDictionary dictionary];
        _operations = [NSMutableDictionary dictionary];
        _operationItems = [NSMutableDictionary dictionary];
        _operationContexts = [NSMutableDictionary dictionary];
        _suspendedAbortKeys = [NSMutableSet set];
        _activeRequestIDs = [NSMutableSet set];
        _activeResourceRequestIDs = [NSMutableSet set];
        // v5.41 migration: settings already forced the global
        // spec to 540P and dropped per-library/per-item specs;
        // clear every old preview file once here (first use,
        // before any lookup can play an old-spec file), then
        // build the in-memory index from what remains.
        if ([[LAAppSettings sharedSettings]
                thumbVideoMigrationCacheClearPending]) {
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSURL *url in [fm contentsOfDirectoryAtURL:
                     [self cacheDirectory]
                     includingPropertiesForKeys:nil
                                        options:0 error:nil])
                [fm removeItemAtURL:url error:nil];
            [[LAAppSettings sharedSettings]
                markThumbVideoMigrationCacheCleared];
        }
        _fileIndex = [NSMutableSet set];
        for (NSString *name in [[NSFileManager defaultManager]
                 contentsOfDirectoryAtPath:[self cacheDirectory].path
                                     error:nil])
            if ([name hasSuffix:@".mp4"])
                [_fileIndex addObject:
                    [name stringByDeletingPathExtension]];
        _keyMemo = [NSMutableDictionary dictionary];
        // Any settings write may change the effective spec;
        // drop memoised keys (recomputed lazily per cell).
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(settingsChangedForKeyMemo)
                name:LAAppSettingsDidChangeNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(settingsChangedForKeyMemo)
                name:UIApplicationDidReceiveMemoryWarningNotification
              object:nil];
    }
    return self;
}
- (void)settingsChangedForKeyMemo {
    @synchronized (self) { [self.keyMemo removeAllObjects]; }
}

- (NSURL *)cacheDirectory {
    // v5.38: resolved once. This ran createDirectoryAtURL on
    // every preview lookup -- with the v5.37 legacy-name
    // fallback that is up to four directory creations plus
    // stats per cell per 80ms scroll pass, on the main thread.
    static NSURL *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL *caches = [[NSFileManager defaultManager]
            URLsForDirectory:NSCachesDirectory
                   inDomains:NSUserDomainMask].firstObject;
        dir = [caches URLByAppendingPathComponent:@"ThumbPreviews"
                                      isDirectory:YES];
        [[NSFileManager defaultManager] createDirectoryAtURL:dir
                                 withIntermediateDirectories:YES
                                                  attributes:nil error:nil];
    });
    return dir;
}

// Identity = item id + size + timestamp, so a replaced external
// file (same path, new content) regenerates instead of replaying
// the stale preview.
// v5.28: the effective spec (global merged with any per-item
// override) drives both the cache key and the transcode.
- (NSDictionary *)specForItem:(NSDictionary *)item {
    return [[LAAppSettings sharedSettings]
        thumbVideoSpecForItem:item ?: @{}];
}
- (NSString *)keyForItem:(NSDictionary *)item {
    // v5.41 memo: identity fields only -- every spec-affecting
    // change posts LAAppSettingsDidChange and clears the memo.
    NSString *memoKey = [NSString stringWithFormat:@"%@|%@|%@|%@|%.0f|%d",
        item[@"id"] ?: @"", item[@"phAssetID"] ?: @"",
        item[@"externalPath"] ?: @"", item[@"fileSize"] ?: @0,
        [item[@"createdAt"] doubleValue],
        [LAStore isLiveItem:item] ||
            ([item[@"kind"] isEqualToString:@"image"] &&
             [item[@"externalPath"] length])];
    @synchronized (self) {
        NSString *hit = self.keyMemo[memoKey];
        if (hit) return hit;
    }
    NSString *key = [self computeKeyForItem:item];
    @synchronized (self) {
        if (self.keyMemo.count > 4096)
            [self.keyMemo removeAllObjects];
        self.keyMemo[memoKey] = key;
    }
    return key;
}
- (NSString *)computeKeyForItem:(NSDictionary *)item {
    // The v5.27 default spec (20s front clip, auto bitrate)
    // keeps its exact old seed per format, so existing caches
    // still hit after upgrading; any other combination gets a
    // seed carrying every parameter, so switching settings
    // misses every old file and regenerates (LASettings also
    // clears the cache on a global switch to drop orphans).
    // Fields that do not affect the output (duration in
    // storyboard mode, segment counts in front mode) are
    // normalised out so they never invalidate needlessly.
    NSDictionary *sp = [self specForItem:item];
    NSInteger format = MAX(0, MIN(3, [sp[@"format"] integerValue]));
    NSInteger mode = [sp[@"mode"] integerValue];
    NSInteger duration = mode == 1 ? 0 : [sp[@"duration"] integerValue];
    double bitrate = format == 3 ? 0 : [sp[@"bitrate"] doubleValue];
    NSInteger segments = mode == 1 ? [sp[@"segments"] integerValue] : 0;
    double segSecs = mode == 1 ? [sp[@"segmentSeconds"] doubleValue] : 0;
    NSString *spec;
    if (mode == 0 && duration == 20 && bitrate <= 0) {
        spec = format == 3
            ? @"v535-original-passthrough-20s-nobar"
            : format == 2
            ? @"v542-360p-640-30fps-800k-20s-sdr-h264hi-nobar"
            : format == 1
            ? @"v542-540p-960-30fps-1750k-20s-sdr-h264hi-nobar"
            : @"v5-1280-20s-sdr-h264hi-nobar";
    } else {
        spec = [NSString stringWithFormat:
            @"v542-f%ld-d%ld-b%.2f-m%ld-s%ldx%.0f-30fps-sdr-h264hi-nobar",
            (long)format, (long)duration, bitrate,
            (long)mode, (long)segments, segSecs];
    }
    NSString *seed = [NSString stringWithFormat:@"%@|%@|%@|%.0f", spec,
        item[@"id"] ?: @"", item[@"fileSize"] ?: @0,
        [item[@"createdAt"] doubleValue]];
    const char *utf8 = seed.UTF8String;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(utf8, (CC_LONG)strlen(utf8), digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    // v3.16: tag the file by kind so Settings can size/clear
    // video and Live previews separately.
    // v5.37: also tag by library so the … menu can clear one
    // library's previews without touching the others.
    BOOL live = [LAStore isLiveItem:item] ||
        ([item[@"kind"] isEqualToString:@"image"] &&
         [item[@"externalPath"] length]);
    NSString *library = [item[@"phAssetID"] length] ? @"system"
        : [item[@"externalPath"] length] ? @"external" : @"local";
    return [NSString stringWithFormat:@"%@-%@-%@",
        live ? @"l" : @"v", library, hex];
}
- (NSString *)hashFromKey:(NSString *)key {
    return [key componentsSeparatedByString:@"-"].lastObject ?: key;
}
// Every on-disk name this key may have: current tagged name,
// pre-v5.37 kind-only name, pre-v3.16 bare hash. Both kind
// prefixes: kind can flip (Live overwritten as a still) while
// the hash stays the same.
- (NSArray<NSString *> *)namesForKey:(NSString *)key {
    NSString *hash = [self hashFromKey:key];
    return @[key, [@"v-" stringByAppendingString:hash],
             [@"l-" stringByAppendingString:hash], hash];
}

- (NSString *)previewKeyForItem:(NSDictionary *)item {
    return [self keyForItem:item];
}
- (NSURL *)previewURLForKey:(NSString *)key {
    return [[self cacheDirectory]
        URLByAppendingPathComponent:[key stringByAppendingPathExtension:@"mp4"]];
}

- (NSUInteger)generationForKey:(NSString *)key {
    @synchronized (self) {
        return self.keyGenerations[key].unsignedIntegerValue;
    }
}
- (BOOL)isCurrentKey:(NSString *)key
          generation:(NSUInteger)generation
               epoch:(NSUInteger)epoch {
    return epoch == self.epoch &&
        generation == [self generationForKey:key];
}
- (void)removePreviewsForItems:(NSArray<NSDictionary *> *)items {
    if (!items.count) return;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *item in items) {
        if (![item[@"id"] isKindOfClass:[NSString class]] ||
            ![item[@"id"] length]) continue;
        NSString *key = [self keyForItem:item];
        NSString *hash = [self hashFromKey:key];
        if ([seen containsObject:hash]) continue;
        [seen addObject:hash];
        @synchronized (self) {
            self.keyGenerations[key] =
                @([self generationForKey:key] + 1);
            [self.failedAt removeObjectForKey:key];
            [self persistFailedAtLocked];
        }
        for (NSString *name in [self namesForKey:key]) {
            [urls addObject:[self previewURLForKey:name]];
            @synchronized (self) {
                [self.fileIndex removeObject:name];
            }
        }
    }
    if (!urls.count) return;
    // Unlink off the caller's thread: removing a large external
    // folder can mean thousands of files. The generation bump
    // above already stops in-flight writes synchronously.
    dispatch_async(dispatch_get_global_queue(
                       QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSURL *url in urls) [fm removeItemAtURL:url error:nil];
    });
}
- (void)removePreviewForItem:(NSDictionary *)item {
    if (item) [self removePreviewsForItems:@[item]];
}
- (void)invalidatePreviewForItem:(NSDictionary *)item {
    if (![item[@"id"] isKindOfClass:[NSString class]] ||
        ![item[@"id"] length]) return;
    NSString *key = [self keyForItem:item];
    @synchronized (self) {
        self.keyGenerations[key] =
            @([self generationForKey:key] + 1);
        [self.failedAt removeObjectForKey:key];
        [self persistFailedAtLocked];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [self namesForKey:key]) {
        [fm removeItemAtURL:[self previewURLForKey:name] error:nil];
        @synchronized (self) { [self.fileIndex removeObject:name]; }
    }
}

- (NSURL *)cachedPreviewURLForItem:(NSDictionary *)item {
    if (![item[@"id"] isKindOfClass:[NSString class]] || ![item[@"id"] length]) return nil;
    return [self cachedPreviewURLForKey:[self keyForItem:item]];
}
- (NSURL *)cachedPreviewURLForKey:(NSString *)key {
    if (!key.length) return nil;
    // v5.41: memory index only -- no per-cell file stats on
    // album entry. Current tagged name first, then pre-v5.37
    // / pre-v3.16 legacy names, so existing caches keep
    // hitting. A file the system purged behind our back
    // fails playback once; notePreviewPlaybackFailedForKey:
    // then drops it and the grid regenerates.
    @synchronized (self) {
        for (NSString *name in [self namesForKey:key])
            if ([self.fileIndex containsObject:name])
                return [self previewURLForKey:name];
    }
    return nil;
}
- (void)notePreviewPlaybackFailedForKey:(NSString *)key {
    if (!key.length) return;
    @synchronized (self) {
        for (NSString *name in [self namesForKey:key])
            [self.fileIndex removeObject:name];
        if ([self.failedAt objectForKey:key]) {
            [self.failedAt removeObjectForKey:key];
            [self persistFailedAtLocked];
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [self namesForKey:key])
        [fm removeItemAtURL:[self previewURLForKey:name] error:nil];
}

- (void)setSuspended:(BOOL)suspended {
    NSMutableArray<NSString *> *cancelledKeys = [NSMutableArray array];
    NSArray<NSNumber *> *requestIDs = nil;
    NSArray<NSNumber *> *resourceIDs = nil;
    NSDictionary<NSString *, NSDictionary *> *deferred = nil;
    @synchronized (self) {
        if (_suspended == suspended) return;
        _suspended = suspended;
        if (suspended) {
            for (NSString *key in self.operations.allKeys.copy) {
                NSOperation *op = self.operations[key];
                if (op.isExecuting) {
                    // v5.40: mark the abort so its finish never
                    // records a today-failure, whenever the
                    // tail lands (before or after resume).
                    [self.suspendedAbortKeys addObject:key];
                    continue;
                }
                [op cancel];
                [self.operations removeObjectForKey:key];
                if ([self.priorityKeys containsObject:key]) {
                    // v5.40: a queued priority (custom) task is
                    // not dropped by suspension -- park it with
                    // its callbacks still in `pending` and
                    // re-issue it verbatim on resume.
                    NSDictionary *ctx = self.operationContexts[key];
                    self.deferredPriority[key] = @{
                        @"item": self.operationItems[key] ?: @{},
                        @"spec": ctx[@"spec"] ?: @{},
                        @"epoch": ctx[@"epoch"] ?: @(self.epoch),
                        @"generation": ctx[@"generation"] ?: @0,
                    };
                } else {
                    [cancelledKeys addObject:key];
                }
                [self.operationItems removeObjectForKey:key];
                [self.operationContexts removeObjectForKey:key];
            }
            requestIDs = self.activeRequestIDs.allObjects;
            [self.activeRequestIDs removeAllObjects];
            resourceIDs = self.activeResourceRequestIDs.allObjects;
            [self.activeResourceRequestIDs removeAllObjects];
        } else {
            deferred = self.deferredPriority.copy;
            [self.deferredPriority removeAllObjects];
        }
    }
    self.queue.suspended = suspended;
    for (NSNumber *rid in requestIDs)
        [[PHImageManager defaultManager]
            cancelImageRequest:(PHImageRequestID)rid.intValue];
    for (NSNumber *rid in resourceIDs)
        [[PHAssetResourceManager defaultManager]
            cancelDataRequest:(PHAssetResourceDataRequestID)rid.intValue];
    // Cancelled-queued normal callbacks finish with nil and no
    // failure record: the grid re-asks after the viewer closes.
    for (NSString *key in cancelledKeys)
        [self finishKey:key url:nil
             generation:[self generationForKey:key]
          recordFailure:NO];
    // v5.40: re-issue parked priority tasks; their original
    // callbacks are still in `pending` and fire on real finish.
    for (NSString *key in deferred) {
        NSDictionary *d = deferred[key];
        [self enqueueKey:key item:d[@"item"] spec:d[@"spec"]
                   epoch:[d[@"epoch"] unsignedIntegerValue]
              generation:[d[@"generation"] unsignedIntegerValue]
                priority:YES];
    }
}
- (BOOL)isSuspended {
    @synchronized (self) { return self.suspended; }
}
// v5.42: queued normal transcodes whose item left the
// visible set are demoted to Low, not cancelled (v5.40
// cancelled them, so scrolling back / onward re-asked from
// zero and generation never prefetched the next screenful --
// the early behaviour kept them queued). Visible items'
// queued ops go back to High. Priority tasks are untouched.
- (void)demoteQueuedPreviewsExceptItems:(NSArray<NSDictionary *> *)items {
    @synchronized (self) {
        BOOL anyQueuedNormal = NO;
        for (NSString *key in self.operations) {
            NSOperation *op = self.operations[key];
            if (!op.isExecuting &&
                ![self.priorityKeys containsObject:key]) {
                anyQueuedNormal = YES;
                break;
            }
        }
        if (!anyQueuedNormal) return;
        NSMutableSet<NSString *> *keep = [NSMutableSet set];
        for (NSDictionary *item in items)
            if ([item[@"id"] isKindOfClass:[NSString class]] &&
                [item[@"id"] length])
                [keep addObject:[self keyForItem:item]];
        for (NSString *key in self.operations) {
            NSOperation *op = self.operations[key];
            if (op.isExecuting ||
                [self.priorityKeys containsObject:key])
                continue;
            op.queuePriority = [keep containsObject:key]
                ? NSOperationQueuePriorityHigh
                : NSOperationQueuePriorityLow;
        }
    }
}
- (void)enqueueKey:(NSString *)key
              item:(NSDictionary *)item
              spec:(NSDictionary *)spec
             epoch:(NSUInteger)epoch
        generation:(NSUInteger)generation
          priority:(BOOL)priority {
    __weak typeof(self) weakSelf = self;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        [weakSelf generatePreviewForItem:item key:key epoch:epoch
                             generation:generation spec:spec];
    }];
    // v5.42: 2-wide queue; priority jumps queued normal ops,
    // normal ops run newest-visible first (older queued ones
    // are demoted by the next normal request, not cancelled,
    // so they still prefetch the next screenful).
    op.queuePriority = priority ? NSOperationQueuePriorityVeryHigh
                                : NSOperationQueuePriorityHigh;
    @synchronized (self) {
        self.operations[key] = op;
        self.operationItems[key] = item ?: @{};
        self.operationContexts[key] = @{
            @"spec": spec ?: @{},
            @"epoch": @(epoch),
            @"generation": @(generation),
        };
    }
    [self.queue addOperation:op];
}
- (void)ensurePreviewForItem:(NSDictionary *)item
                  completion:(void (^)(NSURL * _Nullable))completion {
    // v5.30: a customised item always generates first, however
    // the request arrives (grid pass or explicit save).
    // v5.32: but a grid pass must not bypass the failure
    // penalty -- after a failed custom generation the failure
    // toast reschedules the grid pass, which re-asked at once,
    // failed again, rescheduled... an endless retry loop.
    // Only the explicit save (ensurePriorityPreviewForItem)
    // retries immediately.
    BOOL custom = [[self specForItem:item][@"overridden"] boolValue];
    [self ensurePreviewForItem:item priority:custom
                 bypassFailure:NO completion:completion];
}
- (void)ensurePriorityPreviewForItem:(NSDictionary *)item
                          completion:(void (^)(NSURL * _Nullable))completion {
    [self ensurePreviewForItem:item priority:YES
                 bypassFailure:YES completion:completion];
}
- (void)ensurePreviewForItem:(NSDictionary *)item
                    priority:(BOOL)priority
               bypassFailure:(BOOL)bypassFailure
                  completion:(void (^)(NSURL * _Nullable))completion {
    NSURL *cached = [self cachedPreviewURLForItem:item];
    if (cached) {
        if (completion) completion(cached);
        return;
    }
    NSString *key = [self keyForItem:item];
    // Capture the spec the key was computed from: a settings
    // change while queued must not transcode new-spec content
    // into the old-spec cache file.
    NSDictionary *spec = [self specForItem:item];
    NSOperation *upgradeFrom = nil;
    @synchronized (self) {
        if (self.suspended) {
            if (priority) {
                // v5.40: park it with its callback retained --
                // the old code completed with nil here, which
                // the custom-save path counted as a generation
                // failure toast while the task later ran with
                // nobody listening.
                if ([self.failedAt objectForKey:key]) {
                    [self.failedAt removeObjectForKey:key];
                    [self persistFailedAtLocked];
                }
                NSMutableArray *callbacks = self.pending[key];
                if (!callbacks) {
                    callbacks = [NSMutableArray array];
                    self.pending[key] = callbacks;
                }
                if (completion) [callbacks addObject:[completion copy]];
                if (!self.deferredPriority[key])
                    self.deferredPriority[key] = @{
                        @"item": item ?: @{},
                        @"spec": spec ?: @{},
                        @"epoch": @(self.epoch),
                        @"generation": @([self generationForKey:key]),
                    };
                [self.priorityKeys addObject:key];
            } else if (completion) {
                // Plain requests drop while suspended; the grid
                // re-asks after the viewer closes.
                // v5.44: common modes, runs mid-scroll.
                CFRunLoopPerformBlock(CFRunLoopGetMain(),
                                      kCFRunLoopCommonModes,
                                      ^{ completion(nil); });
                CFRunLoopWakeUp(CFRunLoopGetMain());
            }
            return;
        }
        NSDate *failed = self.failedAt[key];
        // v5.39: a failure is not auto-retried again today
        // (was: every 120s, which kept failed external/system
        // items transcoding in a loop and heated the phone).
        // Tomorrow's visit retries; an explicit custom save
        // (bypassFailure) still retries at once, as does any
        // manual clear (which empties failedAt).
        if (!bypassFailure && failed &&
            [[NSCalendar currentCalendar] isDateInToday:failed]) {
            if (completion)
                // v5.44: common modes, runs mid-scroll.
                CFRunLoopPerformBlock(CFRunLoopGetMain(),
                                      kCFRunLoopCommonModes,
                                      ^{ completion(nil); });
                CFRunLoopWakeUp(CFRunLoopGetMain());
            return;
        }
        if (bypassFailure &&
            [self.failedAt objectForKey:key]) {
            [self.failedAt removeObjectForKey:key];
            [self persistFailedAtLocked];
        }
        NSMutableArray *callbacks = self.pending[key];
        if (callbacks) {
            if (completion) [callbacks addObject:[completion copy]];
            // Already queued normally: upgrade it into the
            // priority position instead of leaving the custom
            // item behind the backlog it was meant to jump.
            NSOperation *existing = self.operations[key];
            if (priority && existing && !existing.isExecuting &&
                ![self.priorityKeys containsObject:key]) {
                upgradeFrom = existing;
                [self.operations removeObjectForKey:key];
            } else {
                return;
            }
        } else {
            self.pending[key] = [NSMutableArray array];
            if (completion)
                [self.pending[key] addObject:[completion copy]];
        }
        if (priority) [self.priorityKeys addObject:key];
    }
    [upgradeFrom cancel];
    if (!priority) {
        // Newest visible request first; older queued (likely
        // scrolled past) normal work drops to Low but stays
        // queued as prefetch (v5.42). Priority ops never demote.
        @synchronized (self) {
            for (NSString *k in self.operations) {
                NSOperation *op = self.operations[k];
                if (!op.isExecuting &&
                    ![self.priorityKeys containsObject:k])
                    op.queuePriority = NSOperationQueuePriorityLow;
            }
        }
    }
    [self enqueueKey:key item:item spec:spec epoch:self.epoch
          generation:[self generationForKey:key] priority:priority];
}

- (void)finishKey:(NSString *)key url:(NSURL *)url {
    [self finishKey:key url:url
         generation:[self generationForKey:key]];
}
- (void)finishKey:(NSString *)key url:(NSURL *)url
       generation:(NSUInteger)generation {
    [self finishKey:key url:url generation:generation
      recordFailure:YES];
}
- (void)finishKey:(NSString *)key url:(NSURL *)url
       generation:(NSUInteger)generation
    recordFailure:(BOOL)recordFailure {
    NSArray *callbacks;
    @synchronized (self) {
        if (url) [self.fileIndex addObject:key]; // v5.41 index
        callbacks = self.pending[key];
        [self.pending removeObjectForKey:key];
        [self.operations removeObjectForKey:key];
        [self.operationItems removeObjectForKey:key];
        [self.operationContexts removeObjectForKey:key];
        [self.priorityKeys removeObject:key];
        [self.deferredPriority removeObjectForKey:key];
        // v5.40: a suspension abort is not a failure, even if
        // it only finishes after resume.
        BOOL suspensionAbort =
            [self.suspendedAbortKeys containsObject:key];
        [self.suspendedAbortKeys removeObject:key];
        if (url && [self.failedAt objectForKey:key]) {
            [self.failedAt removeObjectForKey:key];
            [self persistFailedAtLocked];
        }
        // v4.48: a removal-invalidated generation is not a
        // failure -- no retry penalty, the next ensure
        // (overwrite / re-added folder) regenerates at once.
        else if (recordFailure && !suspensionAbort &&
                 generation == [self generationForKey:key]) {
            self.failedAt[key] = [NSDate date];
            [self persistFailedAtLocked];
        }
    }
    if (!callbacks.count) return;
    // v5.44: common modes so a preview finishing mid-scroll
    // starts playing at once instead of at settle.
    CFRunLoopPerformBlock(CFRunLoopGetMain(),
                          kCFRunLoopCommonModes, ^{
        for (void (^cb)(NSURL *) in callbacks) cb(url);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

- (void)generatePreviewForItem:(NSDictionary *)item
                           key:(NSString *)key
                         epoch:(NSUInteger)epoch
                    generation:(NSUInteger)generation
                          spec:(NSDictionary *)spec {
    // v3.12: preview generation must never take the app down --
    // any AVFoundation exception degrades to a static poster.
    @try {
        [self generatePreviewInner:item key:key epoch:epoch
                        generation:generation spec:spec];
    } @catch (NSException *e) {
        [self finishKey:key url:nil generation:generation];
    }
}

- (void)generatePreviewInner:(NSDictionary *)item
                         key:(NSString *)key
                       epoch:(NSUInteger)epoch
                  generation:(NSUInteger)generation
                        spec:(NSDictionary *)spec {
    if (![self isCurrentKey:key generation:generation epoch:epoch] ||
        [self isSuspended]) {
        [self finishKey:key url:nil generation:generation
          recordFailure:NO];
        return;
    }
    AVAsset *asset = nil;
    NSURL *tempURL = nil;
    BOOL isLive = [LAStore isLiveItem:item];
    if ([item[@"phAssetID"] isKindOfClass:[NSString class]] && [item[@"phAssetID"] length]) {
        PHFetchResult *fr = [PHAsset
            fetchAssetsWithLocalIdentifiers:@[item[@"phAssetID"]]
                                    options:nil];
        PHAsset *phAsset = fr.firstObject;
        if (phAsset && isLive) {
            // v3.14: Live thumbnail autoplay -- extract the paired
            // video resource (no network, v3.12 behaviour) to a
            // temp file and preview-transcode that.
            PHAssetResource *paired = nil;
            for (PHAssetResource *r in
                     [PHAssetResource assetResourcesForAsset:phAsset])
                if (r.type == PHAssetResourceTypePairedVideo) {
                    paired = r; break;
                }
            if (paired) {
                tempURL = [[self cacheDirectory]
                    URLByAppendingPathComponent:
                        [NSString stringWithFormat:@"live-%@.mov",
                         NSUUID.UUID.UUIDString]];
                PHAssetResourceRequestOptions *ro =
                    [[PHAssetResourceRequestOptions alloc] init];
                ro.networkAccessAllowed = NO;
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block BOOL ok = NO;
                // v5.40: stream through requestData (the
                // writeData variant returns no request id and
                // cannot be cancelled) so suspension can cancel
                // the copy instead of this thread waiting out
                // the full 30s semaphore under the viewer
                // (serial queue: everything behind it waited
                // too). Handlers run on an arbitrary serial
                // queue, so the file handle needs no lock.
                [[NSFileManager defaultManager]
                    createFileAtPath:tempURL.path contents:nil
                          attributes:nil];
                NSFileHandle *handle = [NSFileHandle
                    fileHandleForWritingAtPath:tempURL.path];
                __block BOOL writeFailed = handle == nil;
                PHAssetResourceDataRequestID rrid =
                    [[PHAssetResourceManager defaultManager]
                        requestDataForAssetResource:paired
                                            options:ro
                                dataReceivedHandler:^(NSData *data) {
                                    @try {
                                        [handle writeData:data];
                                    } @catch (NSException *e) {
                                        writeFailed = YES;
                                    }
                                }
                                  completionHandler:^(NSError *error) {
                                      @try { [handle closeFile]; }
                                      @catch (NSException *e) {}
                                      ok = !error && !writeFailed;
                                      dispatch_semaphore_signal(sem);
                                  }];
                @synchronized (self) {
                    [self.activeResourceRequestIDs addObject:@(rrid)];
                }
                NSDate *copyDeadline =
                    [NSDate dateWithTimeIntervalSinceNow:30];
                while (dispatch_semaphore_wait(sem,
                           dispatch_time(DISPATCH_TIME_NOW,
                                         50 * NSEC_PER_MSEC)) != 0) {
                    if ([self isSuspended]) {
                        [[PHAssetResourceManager defaultManager]
                            cancelDataRequest:rrid];
                        ok = NO;
                        break;
                    }
                    if ([copyDeadline timeIntervalSinceNow] < 0)
                        break;
                }
                @synchronized (self) {
                    [self.activeResourceRequestIDs removeObject:@(rrid)];
                }
                if ([self isSuspended]) ok = NO;
                if (ok)
                    asset = [AVURLAsset URLAssetWithURL:tempURL
                                                options:nil];
            }
        } else if (phAsset) {
            PHVideoRequestOptions *vo = [[PHVideoRequestOptions alloc] init];
            vo.networkAccessAllowed = NO; // v3.14: v3.13 iCloud download scrapped, back to v3.12
            vo.deliveryMode = PHVideoRequestOptionsDeliveryModeHighQualityFormat;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block AVAsset *result = nil;
            PHImageRequestID rid = [[PHImageManager defaultManager]
                requestAVAssetForVideo:phAsset options:vo
                         resultHandler:^(AVAsset *a, AVAudioMix *mix,
                                         NSDictionary *info) {
                             result = a;
                             dispatch_semaphore_signal(sem);
                         }];
            @synchronized (self) {
                [self.activeRequestIDs addObject:@(rid)];
            }
            if ([self isSuspended])
                [[PHImageManager defaultManager] cancelImageRequest:rid];
            // v5.40: poll instead of one 30s wait -- if the
            // cancelled PhotoKit request never calls back, the
            // serial queue must not sit idle under the viewer.
            NSDate *reqDeadline =
                [NSDate dateWithTimeIntervalSinceNow:30];
            while (dispatch_semaphore_wait(sem,
                       dispatch_time(DISPATCH_TIME_NOW,
                                     50 * NSEC_PER_MSEC)) != 0) {
                if ([self isSuspended]) {
                    [[PHImageManager defaultManager]
                        cancelImageRequest:rid];
                    break;
                }
                if ([reqDeadline timeIntervalSinceNow] < 0) break;
            }
            @synchronized (self) {
                [self.activeRequestIDs removeObject:@(rid)];
            }
            asset = [self isSuspended] ? nil : result;
        }
    } else if (isLive) {
        // Local Live: paired .mov stored beside the still.
        NSURL *url = [[LAStore sharedStore] pairedVideoURLForItem:item];
        if (url)
            asset = [AVURLAsset URLAssetWithURL:url options:nil];
    } else if ([item[@"externalPath"] length] &&
               ![item[@"kind"] isEqualToString:@"video"]) {
        // External Live: still + same-basename .mov sibling.
        NSString *base = [item[@"externalPath"]
            stringByDeletingPathExtension];
        for (NSString *ext in @[@"mov", @"MOV", @"mp4", @"MP4"]) {
            NSString *cand = [base stringByAppendingPathExtension:ext];
            if ([[NSFileManager defaultManager]
                    fileExistsAtPath:cand]) {
                asset = [AVURLAsset URLAssetWithURL:
                    [NSURL fileURLWithPath:cand] options:nil];
                break;
            }
        }
    } else {
        NSURL *url = [[LAStore sharedStore] fileURLForItem:item];
        if (url && [[NSFileManager defaultManager]
                fileExistsAtPath:url.path])
            asset = [AVURLAsset URLAssetWithURL:url options:nil];
    }
    NSURL *out = asset ? [self transcodeAsset:asset key:key epoch:epoch
                                   generation:generation spec:spec]
                       : nil;
    BOOL suspensionAbort;
    @synchronized (self) {
        suspensionAbort =
            [self.suspendedAbortKeys containsObject:key];
    }
    if (!out && !suspensionAbort && ![self isSuspended] &&
        [self isCurrentKey:key generation:generation epoch:epoch])
        [LADiagnostics log:[NSString stringWithFormat:
            @"thumb preview failed stage=%@ spec=%@",
            asset ? @"transcode" : @"asset", spec]];
    if (tempURL)
        [[NSFileManager defaultManager] removeItemAtURL:tempURL
                                                  error:nil];
    // v5.40: finishKey itself suppresses the failure record
    // for suspension aborts (the isSuspended check here raced
    // with resume and recorded aborts as today-failures).
    [self finishKey:key url:out generation:generation
      recordFailure:YES];
}

// v5.35 原画直通: align each range start back to the
// previous full-sync (key) sample so every spliced segment
// starts decodable without re-encoding; the range end is
// kept, so a segment may gain up to one GOP of head. Ranges
// that overlap after alignment merge into one continuous
// range. Without sample cursors (iOS < 16 / unsupported
// track) ranges pass through unchanged and the passthrough
// export aligns internally.
- (NSArray<NSValue *> *)keyframeAlignedRanges:(NSArray<NSValue *> *)ranges
                                        track:(AVAssetTrack *)track {
    NSMutableArray<NSValue *> *aligned = [NSMutableArray array];
    for (NSValue *v in ranges) {
        CMTimeRange range = v.CMTimeRangeValue;
        double start = CMTimeGetSeconds(range.start);
        double end = start + CMTimeGetSeconds(range.duration);
        if (start > 0.001) {
            if (@available(iOS 16.0, *)) {
                if (track.canProvideSampleCursors) {
                    AVSampleCursor *cursor = [track
                        makeSampleCursorWithPresentationTimeStamp:range.start];
                    NSInteger steps = 0;
                    while (cursor &&
                           !cursor.currentSampleSyncInfo.sampleIsFullSync &&
                           steps < 900 &&
                           CMTimeGetSeconds(cursor.presentationTimeStamp) > 0) {
                        if ([cursor stepInDecodeOrderByCount:-1] == 0)
                            break;
                        steps++;
                    }
                    if (cursor &&
                        cursor.currentSampleSyncInfo.sampleIsFullSync) {
                        double sync = CMTimeGetSeconds(
                            cursor.presentationTimeStamp);
                        if (sync >= 0 && sync < start &&
                            start - sync <= 15)
                            start = sync;
                    }
                }
            }
        }
        if (aligned.count) {
            CMTimeRange last = aligned.lastObject.CMTimeRangeValue;
            double lastStart = CMTimeGetSeconds(last.start);
            double lastEnd = lastStart +
                CMTimeGetSeconds(last.duration);
            if (start <= lastEnd + 0.001) {
                double mergedEnd = MAX(lastEnd, end);
                aligned[aligned.count - 1] =
                    [NSValue valueWithCMTimeRange:CMTimeRangeMake(
                        CMTimeMakeWithSeconds(lastStart, 600),
                        CMTimeMakeWithSeconds(mergedEnd - lastStart,
                                              600))];
                continue;
            }
        }
        [aligned addObject:[NSValue valueWithCMTimeRange:
            CMTimeRangeMake(CMTimeMakeWithSeconds(start, 600),
                CMTimeMakeWithSeconds(MAX(0.1, end - start), 600))]];
    }
    return aligned;
}

// v5.35: remux the (keyframe-aligned) ranges sample-exact:
// video-only composition + passthrough preset, no decode or
// encode, original resolution/bitrate/fps/HDR and track
// orientation preserved, still silent like every preview.
// Returns nil when the codec/container refuses MP4 remux;
// the caller then falls back to the 720P transcode.
- (NSURL *)passthroughAsset:(AVAsset *)asset
                      track:(AVAssetTrack *)track
                     ranges:(NSArray<NSValue *> *)ranges
                        key:(NSString *)key
                      epoch:(NSUInteger)epoch
                 generation:(NSUInteger)generation {
    NSArray<NSValue *> *aligned =
        [self keyframeAlignedRanges:ranges track:track];
    AVMutableComposition *comp = [AVMutableComposition composition];
    AVMutableCompositionTrack *vt = [comp
        addMutableTrackWithMediaType:AVMediaTypeVideo
        preferredTrackID:kCMPersistentTrackID_Invalid];
    if (!vt) return nil;
    CMTime cursor = kCMTimeZero;
    for (NSValue *v in aligned) {
        CMTimeRange range = CMTimeRangeGetIntersection(
            v.CMTimeRangeValue, track.timeRange);
        if (CMTimeCompare(range.duration, kCMTimeZero) <= 0)
            continue;
        NSError *err = nil;
        if (![vt insertTimeRange:range ofTrack:track
                          atTime:cursor error:&err]) {
            [LADiagnostics log:[NSString stringWithFormat:
                @"thumb passthrough insert failed %@", err]];
            return nil;
        }
        cursor = CMTimeAdd(cursor, range.duration);
    }
    if (CMTimeCompare(cursor, kCMTimeZero) <= 0) return nil;
    vt.preferredTransform = track.preferredTransform;
    comp.naturalSize = track.naturalSize;
    AVAssetExportSession *ex = [[AVAssetExportSession alloc]
        initWithAsset:comp presetName:AVAssetExportPresetPassthrough];
    if (!ex ||
        ![ex.supportedFileTypes containsObject:AVFileTypeMPEG4])
        return nil;
    NSURL *finalURL = [self previewURLForKey:key];
    NSURL *tmpURL = [[self cacheDirectory] URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.tmp.mp4", key,
         NSUUID.UUID.UUIDString]];
    ex.outputURL = tmpURL;
    ex.outputFileType = AVFileTypeMPEG4;
    // Network optimisation rewrites the whole file again;
    // pointless for a local cache and doubles the wait.
    ex.shouldOptimizeForNetworkUse = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [ex exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(done);
    }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:120];
    BOOL aborted = NO;
    while (dispatch_semaphore_wait(done,
               dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC)) != 0) {
        if ([self isSuspended] ||
            ![self isCurrentKey:key generation:generation
                           epoch:epoch] ||
            [deadline timeIntervalSinceNow] < 0) {
            aborted = YES;
            [ex cancelExport];
            dispatch_semaphore_wait(done,
                dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            break;
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:tmpURL.path
                                               error:nil];
    if (aborted ||
        ex.status != AVAssetExportSessionStatusCompleted ||
        [attrs[NSFileSize] longLongValue] <= 0) {
        if (!aborted && ex.error)
            [LADiagnostics log:[NSString stringWithFormat:
                @"thumb passthrough export failed %@", ex.error]];
        [fm removeItemAtURL:tmpURL error:nil];
        return nil;
    }
    [fm removeItemAtURL:finalURL error:nil];
    if (![fm moveItemAtURL:tmpURL toURL:finalURL error:nil]) {
        [fm removeItemAtURL:tmpURL error:nil];
        return nil;
    }
    return finalURL;
}

// Reader -> writer transcode: first 20s (whole clip if shorter),
// scaled to the selected format's max dimension (1280/960,
// even dimensions, never upscaled), frames dropped to
// min(30, source fps), H.264 High Profile at
// ~0.105 bit/pixel/frame capped at 3.0/1.75/0.8Mbps (720x1280@30 ~2.8Mbps,
// 540x960@30 ~1.63Mbps;
// v4.53, was 540px Baseline ~750kbps and visibly soft at large
// grid sizes). H.264 over HEVC: many previews decode at once with
// no concurrency cap, and H.264 High hardware-decodes on every
// supported device including older ones that cannot encode HEVC.
// No audio.
// v3.14: goes through an AVMutableVideoComposition pinned to
// BT.709 SDR so HDR sources are tone-mapped instead of carrying
// PQ/HLG attachments into the preview (over-bright thumbnails);
// rotation is baked into the composition layer transform.
- (NSURL *)transcodeAsset:(AVAsset *)asset
                      key:(NSString *)key
                    epoch:(NSUInteger)epoch
               generation:(NSUInteger)generation
                     spec:(NSDictionary *)spec {
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo]
        .firstObject;
    double duration = CMTimeGetSeconds(asset.duration);
    if (!track || !(duration > 0) || !isfinite(duration)) return nil;
    CGSize natural = track.naturalSize;
    if (natural.width < 2 || natural.height < 2) return nil;
    NSInteger format = MAX(0, MIN(3, [spec[@"format"] integerValue]));
    double maxFPS = 30; // v5.42 all formats, see header
    CGFloat maxDimension = format == 2 ? 640
        : format == 1 ? 960 : 1280;
    double fps = track.nominalFrameRate;
    if (!(fps > 0) || !isfinite(fps)) fps = maxFPS;
    fps = MIN(maxFPS, fps);
    CGAffineTransform t = track.preferredTransform;
    CGRect displayRect = CGRectApplyAffineTransform(
        CGRectMake(0, 0, natural.width, natural.height), t);
    CGFloat dispW = fabs(displayRect.size.width);
    CGFloat dispH = fabs(displayRect.size.height);
    if (dispW < 2 || dispH < 2) { dispW = natural.width; dispH = natural.height; t = CGAffineTransformIdentity; }
    CGFloat scale = MIN(1.0, maxDimension / MAX(dispW, dispH));
    NSInteger outW = MAX(2, (NSInteger)(dispW * scale) & ~1);
    NSInteger outH = MAX(2, (NSInteger)(dispH * scale) & ~1);
    // v5.28 content modes. Front: first N seconds (the v5.27
    // behaviour at N=20). Storyboard: S segments of T seconds
    // centred evenly across the whole clip (front/middle/back
    // for S=3), spliced through a composition; a clip no
    // longer than the storyboard total just plays whole.
    // Total transcoded seconds stay comparable, so generation
    // time barely grows (only the extra seeks).
    NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
    if ([spec[@"mode"] integerValue] == 1) {
        NSInteger segCount = MAX(2, MIN(10,
            [spec[@"segments"] integerValue]));
        double segSecs = [spec[@"segmentSeconds"] doubleValue];
        if (segSecs != 1 && segSecs != 2 && segSecs != 3 && segSecs != 5)
            segSecs = 2;
        if (duration <= segCount * segSecs) {
            [ranges addObject:[NSValue valueWithCMTimeRange:
                CMTimeRangeMake(kCMTimeZero,
                    CMTimeMakeWithSeconds(duration, 600))]];
        } else {
            for (NSInteger i = 0; i < segCount; i++) {
                double centre = duration * (i + 0.5) / segCount;
                double start = MAX(0, MIN(duration - segSecs,
                                          centre - segSecs / 2));
                [ranges addObject:[NSValue valueWithCMTimeRange:
                    CMTimeRangeMake(
                        CMTimeMakeWithSeconds(start, 600),
                        CMTimeMakeWithSeconds(segSecs, 600))]];
            }
        }
    } else {
        double want = [spec[@"duration"] doubleValue];
        if (want != 2 && want != 5 && want != 10 && want != 15 && want != 20)
            want = kLAPreviewClipSeconds;
        [ranges addObject:[NSValue valueWithCMTimeRange:
            CMTimeRangeMake(kCMTimeZero,
                CMTimeMakeWithSeconds(MIN(duration, want), 600))]];
    }
    double clip = 0;
    for (NSValue *v in ranges)
        clip += CMTimeGetSeconds(v.CMTimeRangeValue.duration);
    if (!(clip > 0)) return nil;
    if (format == 3) {
        NSURL *out = [self passthroughAsset:asset track:track
                                     ranges:ranges key:key
                                      epoch:epoch
                                 generation:generation];
        if (out) return out;
        if ([self isSuspended] ||
            ![self isCurrentKey:key generation:generation
                           epoch:epoch])
            return nil;
        // Codec/container refused remux: fall back to the
        // 720P transcode below instead of failing outright.
        [LADiagnostics log:@"thumb passthrough unavailable, "
                           @"falling back to 720P transcode"];
        format = 0;
        maxFPS = 30;
        fps = track.nominalFrameRate;
        if (!(fps > 0) || !isfinite(fps)) fps = maxFPS;
        fps = MIN(maxFPS, fps);
        CGFloat fbScale = MIN(1.0, 1280 / MAX(dispW, dispH));
        outW = MAX(2, (NSInteger)(dispW * fbScale) & ~1);
        outH = MAX(2, (NSInteger)(dispH * fbScale) & ~1);
    }

    // v5.32: storyboard ranges are transcoded sequentially,
    // one reader per range into the same writer (see the
    // storyboard branch after startSession). The v5.28 route
    // spliced ranges into an AVMutableComposition and read
    // that back; a composition track does not inherit the
    // source track's size/orientation, and generation failed
    // on device whenever the storyboard spec was not already
    // cached (global 前段 + per-item 分镜 always missed the
    // cache; global 分镜 masked it with cache hits).
    BOOL storyboard = ranges.count > 1;
    AVAssetTrack *readTrack = track;
    NSError *error = nil;
    AVAssetReader *reader = nil;
    AVAssetReaderVideoCompositionOutput *output = nil;
    if (!storyboard) {
        reader = [[AVAssetReader alloc]
            initWithAsset:asset error:&error];
        if (!reader) return nil;
        if (ranges.count == 1)
            reader.timeRange = ranges.firstObject.CMTimeRangeValue;
        AVMutableVideoComposition *composition =
            [AVMutableVideoComposition videoComposition];
        composition.renderSize = CGSizeMake(outW, outH);
        composition.frameDuration = CMTimeMake(1, (int32_t)MAX(1, (NSInteger)llround(fps)));
        // SDR pin: system color conversion tone-maps HDR -> BT.709.
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2;
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
        AVMutableVideoCompositionInstruction *instruction =
            [AVMutableVideoCompositionInstruction videoCompositionInstruction];
        instruction.timeRange = CMTimeRangeMake(kCMTimeZero,
            CMTimeMakeWithSeconds(clip, 600));
        AVMutableVideoCompositionLayerInstruction *layer =
            [AVMutableVideoCompositionLayerInstruction
                videoCompositionLayerInstructionWithAssetTrack:readTrack];
        // v3.15: Live paired-video preferredTransform carries a
        // translation, so displayRect.origin is not (0,0) (~10% of
        // the dimension). Without subtracting it the picture was
        // pushed right (portrait) / down (landscape) leaving a
        // one-sided black bar. Normalize origin to zero, then scale
        // to fill renderSize on both axes (even-dimension rounding).
        CGAffineTransform norm = CGAffineTransformConcat(t,
            CGAffineTransformMakeTranslation(-displayRect.origin.x,
                                             -displayRect.origin.y));
        // Exact per-axis scale: displayRect maps precisely onto
        // renderSize, so no edge can fall short (rounding <1px).
        [layer setTransform:CGAffineTransformConcat(norm,
            CGAffineTransformMakeScale((CGFloat)outW / dispW,
                                       (CGFloat)outH / dispH))
                  atTime:kCMTimeZero];
        instruction.layerInstructions = @[layer];
        composition.instructions = @[instruction];
        output =
            [[AVAssetReaderVideoCompositionOutput alloc]
                initWithVideoTracks:@[readTrack]
                    videoSettings:@{
                        (NSString *)kCVPixelBufferPixelFormatTypeKey:
                            @(kCVPixelFormatType_32BGRA),
                    }];
        output.videoComposition = composition;
        output.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:output]) return nil;
        [reader addOutput:output];

    }
    NSURL *finalURL = [self previewURLForKey:key];
    NSURL *tmpURL = [[self cacheDirectory] URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.tmp.mp4", key,
         NSUUID.UUID.UUIDString]];
    AVAssetWriter *writer = [[AVAssetWriter alloc]
        initWithURL:tmpURL fileType:AVFileTypeMPEG4 error:&error];
    if (!writer) return nil;
    // Auto bitrate follows pixel area so small sources stay
    // lean and full 720x1280 / 1280x720 previews get ~2.8Mbps
    // at 30fps. v5.28: an explicit slider value (0.5..3.0Mbps)
    // replaces the formula but never exceeds the source's own
    // bitrate -- a low-bitrate original stays at its rate.
    double specMbps = [spec[@"bitrate"] doubleValue];
    NSInteger bitRate;
    if (specMbps > 0) {
        double want = MAX(0.5, MIN(3.0, specMbps)) * 1000000.0;
        double sourceRate = track.estimatedDataRate;
        if (sourceRate > 0) want = MIN(want, sourceRate);
        bitRate = (NSInteger)MAX(50000.0, want);
    } else {
        bitRate = (NSInteger)MIN(format == 2 ? 800000.0
            : format == 1 ? 1750000.0 : 3000000.0,
            MAX(500000.0, (double)outW * outH * fps * 0.105));
    }
    NSDictionary *settings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(outW),
        AVVideoHeightKey: @(outH),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(bitRate),
            AVVideoMaxKeyFrameIntervalKey: @((NSInteger)MAX(1, fps)),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        },
        AVVideoColorPropertiesKey: @{
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        },
    };
    AVAssetWriterInput *input = [[AVAssetWriterInput alloc]
        initWithMediaType:AVMediaTypeVideo outputSettings:settings];
    input.expectsMediaDataInRealTime = NO;
    // Rotation already baked into the composition; no writer
    // transform (display size is the stored size now).
    if (![writer canAddInput:input]) return nil;
    [writer addInput:input];
    if ((!storyboard && ![reader startReading]) ||
        ![writer startWriting]) {
        [reader cancelReading];
        [LADiagnostics log:[NSString stringWithFormat:
            @"thumb preview start failed reader=%@ writer=%@",
            reader.error, writer.error]];
        return nil;
    }
    [writer startSessionAtSourceTime:kCMTimeZero];

    if (storyboard) {
        // Sequential per-range transcode: each range gets its
        // own reader + video composition (the proven single-
        // range setup), samples are retimed onto one output
        // timeline and appended to the shared writer.
        CGAffineTransform norm = CGAffineTransformConcat(t,
            CGAffineTransformMakeTranslation(-displayRect.origin.x,
                                             -displayRect.origin.y));
        CGAffineTransform xform = CGAffineTransformConcat(norm,
            CGAffineTransformMakeScale((CGFloat)outW / dispW,
                                       (CGFloat)outH / dispH));
        BOOL failed = NO;
        double cursor = 0, nextDue = 0;
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:120];
        for (NSValue *v in ranges) {
            if (failed) break;
            CMTimeRange range = v.CMTimeRangeValue;
            double rangeStart = CMTimeGetSeconds(range.start);
            NSError *rErr = nil;
            AVAssetReader *r = [[AVAssetReader alloc]
                initWithAsset:asset error:&rErr];
            if (!r) { failed = YES; break; }
            r.timeRange = range;
            AVMutableVideoComposition *comp =
                [AVMutableVideoComposition videoComposition];
            comp.renderSize = CGSizeMake(outW, outH);
            comp.frameDuration = CMTimeMake(1,
                (int32_t)MAX(1, (NSInteger)llround(fps)));
            comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
            comp.colorTransferFunction =
                AVVideoTransferFunction_ITU_R_709_2;
            comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
            AVMutableVideoCompositionInstruction *ins =
                [AVMutableVideoCompositionInstruction
                    videoCompositionInstruction];
            ins.timeRange = range;
            AVMutableVideoCompositionLayerInstruction *lay =
                [AVMutableVideoCompositionLayerInstruction
                    videoCompositionLayerInstructionWithAssetTrack:track];
            [lay setTransform:xform atTime:range.start];
            ins.layerInstructions = @[lay];
            comp.instructions = @[ins];
            AVAssetReaderVideoCompositionOutput *out =
                [[AVAssetReaderVideoCompositionOutput alloc]
                    initWithVideoTracks:@[track]
                        videoSettings:@{
                            (NSString *)kCVPixelBufferPixelFormatTypeKey:
                                @(kCVPixelFormatType_32BGRA),
                        }];
            out.videoComposition = comp;
            out.alwaysCopiesSampleData = NO;
            if (![r canAddOutput:out]) { failed = YES; break; }
            [r addOutput:out];
            if (![r startReading]) {
                [LADiagnostics log:[NSString stringWithFormat:
                    @"thumb storyboard reader start failed %@",
                    r.error]];
                failed = YES; break;
            }
            while (!failed) {
                if (![self isCurrentKey:key generation:generation
                                   epoch:epoch] ||
                    [self isSuspended] ||
                    [deadline timeIntervalSinceNow] < 0) {
                    failed = YES; [r cancelReading]; break;
                }
                if (!input.readyForMoreMediaData) {
                    usleep(2000); continue;
                }
                CMSampleBufferRef sample = [out copyNextSampleBuffer];
                if (!sample) {
                    if (r.status == AVAssetReaderStatusFailed) {
                        [LADiagnostics log:[NSString stringWithFormat:
                            @"thumb storyboard reader failed %@",
                            r.error]];
                        failed = YES;
                    }
                    break;
                }
                double pts = CMTimeGetSeconds(
                    CMSampleBufferGetPresentationTimeStamp(sample));
                double outPTS = cursor + (pts - rangeStart);
                if (outPTS + 0.001 >= nextDue) {
                    nextDue = outPTS + 1.0 / fps;
                    CMSampleTimingInfo timing = {
                        .duration = CMSampleBufferGetDuration(sample),
                        .presentationTimeStamp =
                            CMTimeMakeWithSeconds(outPTS, 600),
                        .decodeTimeStamp = kCMTimeInvalid,
                    };
                    CMSampleBufferRef retimed = NULL;
                    if (CMSampleBufferCreateCopyWithNewTiming(
                            kCFAllocatorDefault, sample, 1,
                            &timing, &retimed) == noErr && retimed) {
                        if (![input appendSampleBuffer:retimed])
                            failed = YES;
                        CFRelease(retimed);
                    } else {
                        failed = YES;
                    }
                }
                CFRelease(sample);
            }
            cursor += CMTimeGetSeconds(range.duration);
        }
        [input markAsFinished];
        __block BOOL finished = NO;
        dispatch_semaphore_t finishSem = dispatch_semaphore_create(0);
        [writer finishWritingWithCompletionHandler:^{
            finished = writer.status == AVAssetWriterStatusCompleted;
            dispatch_semaphore_signal(finishSem);
        }];
        dispatch_semaphore_wait(finishSem,
            dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
        NSFileManager *fm = [NSFileManager defaultManager];
        if (failed || !finished || [self isSuspended] ||
            ![self isCurrentKey:key generation:generation
                           epoch:epoch]) {
            if (writer.error)
                [LADiagnostics log:[NSString stringWithFormat:
                    @"thumb storyboard writer failed %@", writer.error]];
            [fm removeItemAtURL:tmpURL error:nil];
            return nil;
        }
        [fm removeItemAtURL:finalURL error:nil];
        if (![fm moveItemAtURL:tmpURL toURL:finalURL error:nil]) {
            [fm removeItemAtURL:tmpURL error:nil];
            return nil;
        }
        return finalURL;
    }

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_queue_t feedQueue = dispatch_queue_create(
        "la.preview.feed", DISPATCH_QUEUE_SERIAL);
    __block double nextDue = 0;
    __block BOOL failed = NO;
    [input requestMediaDataWhenReadyOnQueue:feedQueue usingBlock:^{
        while (input.readyForMoreMediaData) {
            if (![self isCurrentKey:key generation:generation
                               epoch:epoch] ||
                [self isSuspended]) {
                failed = YES;
                [reader cancelReading];
                [input markAsFinished];
                dispatch_semaphore_signal(done);
                return;
            }
            CMSampleBufferRef sample = [output copyNextSampleBuffer];
            if (!sample) {
                if (reader.status == AVAssetReaderStatusFailed)
                    failed = YES;
                [input markAsFinished];
                dispatch_semaphore_signal(done);
                return;
            }
            double pts = CMTimeGetSeconds(
                CMSampleBufferGetPresentationTimeStamp(sample));
            if (pts + 0.001 >= nextDue) {
                nextDue = pts + 1.0 / fps;
                if (![input appendSampleBuffer:sample]) failed = YES;
            }
            CFRelease(sample);
            if (failed) {
                [reader cancelReading];
                [input markAsFinished];
                dispatch_semaphore_signal(done);
                return;
            }
        }
    }];
    dispatch_semaphore_wait(done,
        dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC));
    __block BOOL finished = NO;
    dispatch_semaphore_t finishSem = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        finished = writer.status == AVAssetWriterStatusCompleted;
        dispatch_semaphore_signal(finishSem);
    }];
    dispatch_semaphore_wait(finishSem,
        dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));

    NSFileManager *fm = [NSFileManager defaultManager];
    if (failed || !finished || [self isSuspended] ||
        ![self isCurrentKey:key generation:generation epoch:epoch]) {
        [fm removeItemAtURL:tmpURL error:nil];
        return nil;
    }
    [fm removeItemAtURL:finalURL error:nil];
    if (![fm moveItemAtURL:tmpURL toURL:finalURL error:nil]) {
        [fm removeItemAtURL:tmpURL error:nil];
        return nil;
    }
    return finalURL;
}

- (long long)cacheBytesForLive:(BOOL)live {
    long long total = 0;
    NSDirectoryEnumerator<NSURL *> *en = [[NSFileManager defaultManager]
        enumeratorAtURL:[self cacheDirectory]
        includingPropertiesForKeys:@[NSURLFileSizeKey,
                                     NSURLIsRegularFileKey]
                        options:0 errorHandler:nil];
    for (NSURL *url in en) {
        NSNumber *isFile = nil, *size = nil;
        [url getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (!isFile.boolValue) continue;
        BOOL isLiveFile = [url.lastPathComponent hasPrefix:@"l-"];
        if (isLiveFile != live) continue;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        total += size.longLongValue;
    }
    return total;
}

- (long long)totalCacheBytes {
    return [self cacheBytesForLive:NO] + [self cacheBytesForLive:YES];
}
- (void)clearCacheForLive:(BOOL)live {
    NSMutableArray<NSString *> *droppedDeferred = [NSMutableArray array];
    @synchronized (self) {
        self.epoch++;
        [self.failedAt removeAllObjects];
        [self persistFailedAtLocked];
        // v5.40: parked priority tasks for the cleared kind
        // must not resurrect a cleared preview on resume;
        // finish their callbacks with nil, no failure record
        // (manual clear retries at once via the grid).
        NSString *tag = live ? @"l-" : @"v-";
        for (NSString *key in self.deferredPriority.allKeys.copy)
            if ([key hasPrefix:tag]) {
                [self.deferredPriority removeObjectForKey:key];
                [droppedDeferred addObject:key];
            }
    }
    for (NSString *key in droppedDeferred)
        [self finishKey:key url:nil
             generation:[self generationForKey:key]
          recordFailure:NO];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dir = [self cacheDirectory];
    for (NSURL *url in [fm contentsOfDirectoryAtURL:dir
                         includingPropertiesForKeys:nil
                                            options:0 error:nil]) {
        BOOL isLiveFile = [url.lastPathComponent hasPrefix:@"l-"];
        if (isLiveFile == live) {
            [fm removeItemAtURL:url error:nil];
            @synchronized (self) {
                [self.fileIndex removeObject:
                    [url.lastPathComponent
                        stringByDeletingPathExtension]];
            }
        }
    }
}
- (void)clearCache {
    [self clearCacheForLive:NO];
    [self clearCacheForLive:YES];
}
@end

// v5.35 retrigger 2 (cloud queue > 5 min).

// v5.39 retrigger (cloud queue > 5 min).
// v5.39 retrigger 2.
// v5.39 retrigger 3.
// v5.39 retrigger 4.
// v5.39 retrigger 5.
// v5.39 retrigger 6.
// v5.39 retrigger 7.

// v5.40 retrigger (cloud queue > 5 min).

#import "LAPreviewCache.h"
#import "LAStore.h"
#import "LAAppSettings.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <CommonCrypto/CommonDigest.h>

static const double kLAPreviewMaxFPS = 30;

@interface LAPreviewCache ()
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray *> *pending;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *failedAt;
@property (nonatomic, assign) NSUInteger epoch;
// v4.48: per-key generation, bumped on removal so an in-flight
// transcode for a deleted/overwritten item discards its output
// instead of resurrecting the cache file.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *keyGenerations;
// v5.26: viewer-open suspension (kept in the v5.49 rollback;
// the user verified opening videos stopped spinning once
// thumbnail work stopped under the viewer). Queued ops are
// cancelled, in-flight transcodes poll `suspended` and abort
// with no failure penalty, PhotoKit requests are cancelled.
@property (nonatomic, assign) BOOL suspended;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSOperation *> *operations;
// v5.50: enqueue order + newest key, for queue trimming
// (cap 12, drop oldest Low) without scanning the whole queue
// on every enqueue.
@property (nonatomic, strong) NSMutableArray<NSString *> *operationOrder;
@property (nonatomic, copy) NSString *lastQueuedKey;
@property (nonatomic, strong) NSMutableSet<NSString *> *suspendedAbortKeys;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *activeRequestIDs;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *activeResourceRequestIDs;
// In-memory index of preview file names + key memo, so a
// grid pass does no per-cell file stats / re-hashing.
@property (nonatomic, strong) NSMutableSet<NSString *> *fileIndex;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *keyMemo;
// v5.51 diagnostic counters (cumulative; Root logs deltas).
@property (nonatomic, assign) NSUInteger diagFailCount;
@property (nonatomic, assign) NSUInteger diagRetryBlockedCount;
@property (nonatomic, assign) NSUInteger diagOKCount;
@property (nonatomic, assign) NSUInteger diagTrimmedCount;
@end

@implementation LAPreviewCache

+ (instancetype)sharedCache {
    static LAPreviewCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[LAPreviewCache alloc] init]; });
    return cache;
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
        _queue.maxConcurrentOperationCount = 2;
        _queue.qualityOfService = NSQualityOfServiceUserInitiated; // v3.71 visible previews first
        _pending = [NSMutableDictionary dictionary];
        _failedAt = [NSMutableDictionary dictionary];
        _keyGenerations = [NSMutableDictionary dictionary];
        _operations = [NSMutableDictionary dictionary];
        _operationOrder = [NSMutableArray array];
        _suspendedAbortKeys = [NSMutableSet set];
        _activeRequestIDs = [NSMutableSet set];
        _activeResourceRequestIDs = [NSMutableSet set];
        _fileIndex = [NSMutableSet set];
        for (NSString *name in [[NSFileManager defaultManager]
                 contentsOfDirectoryAtPath:[self cacheDirectory].path
                                     error:nil])
            if ([name hasSuffix:@".mp4"])
                [_fileIndex addObject:
                    [name stringByDeletingPathExtension]];
        _keyMemo = [NSMutableDictionary dictionary];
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
// Unified Settings spec (v5.49 keeps it; only the core
// mechanisms rolled back). Front clip only.
- (NSDictionary *)currentSpec {
    LAAppSettings *st = [LAAppSettings sharedSettings];
    NSInteger format = st.thumbVideoFormat;
    if (format < 0 || format > 2) format = 0; // legacy value
    return @{@"format": @(format),
             @"duration": @(st.thumbVideoDuration),
             @"bitrate": @(st.thumbVideoBitrateMbps)};
}

// Identity = item id + size + timestamp, so a replaced
// external file regenerates instead of replaying stale.
// Spec seeds unchanged from v5.42, so existing caches hit.
- (NSString *)keyForItem:(NSDictionary *)item {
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
    NSDictionary *sp = [self currentSpec];
    NSInteger format = [sp[@"format"] integerValue];
    NSInteger duration = [sp[@"duration"] integerValue];
    double bitrate = [sp[@"bitrate"] doubleValue];
    NSString *spec;
    if (duration == 20 && bitrate <= 0) {
        spec = format == 2
            ? @"v542-360p-640-30fps-800k-20s-sdr-h264hi-nobar"
            : format == 1
            ? @"v542-540p-960-30fps-1750k-20s-sdr-h264hi-nobar"
            : @"v5-1280-20s-sdr-h264hi-nobar";
    } else {
        spec = [NSString stringWithFormat:
            @"v542-f%ld-d%ld-b%.2f-m0-s0x0-30fps-sdr-h264hi-nobar",
            (long)format, (long)duration, bitrate];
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

- (NSURL *)cachedPreviewURLForItem:(NSDictionary *)item {
    if (![item[@"id"] isKindOfClass:[NSString class]] || ![item[@"id"] length]) return nil;
    return [self cachedPreviewURLForKey:[self keyForItem:item]];
}
- (NSURL *)cachedPreviewURLForKey:(NSString *)key {
    if (!key.length) return nil;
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
        [self.failedAt removeObjectForKey:key];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [self namesForKey:key])
        [fm removeItemAtURL:[self previewURLForKey:name] error:nil];
}
- (void)setSuspended:(BOOL)suspended {
    NSMutableArray<NSString *> *cancelledKeys = [NSMutableArray array];
    NSArray<NSNumber *> *requestIDs = nil;
    NSArray<NSNumber *> *resourceIDs = nil;
    @synchronized (self) {
        if (_suspended == suspended) return;
        _suspended = suspended;
        if (suspended) {
            for (NSString *key in self.operations.allKeys.copy) {
                NSOperation *op = self.operations[key];
                if (op.isExecuting) {
                    [self.suspendedAbortKeys addObject:key];
                    continue;
                }
                [op cancel];
                [self.operations removeObjectForKey:key];
                [self.operationOrder removeObject:key];
                [cancelledKeys addObject:key];
            }
            requestIDs = self.activeRequestIDs.allObjects;
            [self.activeRequestIDs removeAllObjects];
            resourceIDs = self.activeResourceRequestIDs.allObjects;
            [self.activeResourceRequestIDs removeAllObjects];
        }
    }
    self.queue.suspended = suspended;
    for (NSNumber *rid in requestIDs)
        [[PHImageManager defaultManager]
            cancelImageRequest:(PHImageRequestID)rid.intValue];
    for (NSNumber *rid in resourceIDs)
        [[PHAssetResourceManager defaultManager]
            cancelDataRequest:(PHAssetResourceDataRequestID)rid.intValue];
    for (NSString *key in cancelledKeys)
        [self finishKey:key url:nil
             generation:[self generationForKey:key]];
}
- (BOOL)isSuspended {
    @synchronized (self) { return self.suspended; }
}

- (void)ensurePreviewForItem:(NSDictionary *)item
                  completion:(void (^)(NSURL * _Nullable))completion {
    NSURL *cached = [self cachedPreviewURLForItem:item];
    if (cached) {
        if (completion) completion(cached);
        return;
    }
    NSString *key = [self keyForItem:item];
    if ([self isSuspended]) {
        if (completion)
            dispatch_async(dispatch_get_main_queue(),
                           ^{ completion(nil); });
        return;
    }
    @synchronized (self) {
        NSDate *failed = self.failedAt[key];
        // A failure (download failed, unreadable) is not retried on
        // every scroll pass, but a later visit after the file
        // downloads does retry.
        if (failed && [failed timeIntervalSinceNow] > -120) {
            self.diagRetryBlockedCount++;
            if (completion)
                dispatch_async(dispatch_get_main_queue(),
                               ^{ completion(nil); });
            return;
        }
        NSMutableArray *callbacks = self.pending[key];
        if (callbacks) {
            if (completion) [callbacks addObject:[completion copy]];
            return;
        }
        self.pending[key] = [NSMutableArray array];
        if (completion) [self.pending[key] addObject:[completion copy]];
    }
    NSUInteger epoch = self.epoch;
    NSUInteger generation = [self generationForKey:key];
    __weak typeof(self) weakSelf = self;
    // v3.71: newest visible request jumps the queue; older
    // queued (likely scrolled past) work drops to low.
    // v5.50: only the previous newest can still be VeryHigh
    // (every older op was demoted by the enqueue after it),
    // so demote just that one instead of scanning the queue
    // on the main thread per enqueue.
    @synchronized (self) {
        NSOperation *prev = self.lastQueuedKey
            ? self.operations[self.lastQueuedKey] : nil;
        if (prev && !prev.isExecuting)
            prev.queuePriority = NSOperationQueuePriorityLow;
        self.lastQueuedKey = key;
    }
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        [weakSelf generatePreviewForItem:item key:key epoch:epoch generation:generation];
    }];
    op.queuePriority = NSOperationQueuePriorityVeryHigh;
    @synchronized (self) {
        self.operations[key] = op;
        [self.operationOrder addObject:key];
    }
    [self.queue addOperation:op];
    [self trimQueue];
}
// v5.50: cap queued+executing generation at 12. Fast
// scrolling used to pile up hundreds of stale transcodes
// (2 lanes drain ~1/s) that kept stealing the hardware
// decoder from the visible screen for minutes after the
// scroll stopped. Over the cap, drop the oldest Low op:
// cancelled before it starts, completed through the
// no-penalty abort path (suspendedAbortKeys, same as the
// v5.26 viewer suspension), so its callback fires exactly
// once with nil and no 120s failedAt penalty -- the cell
// simply re-asks if it is still (or again) visible.
// Trade-off: scrolled-past cells no longer pre-generate.
- (void)trimQueue {
    NSMutableArray<NSString *> *victims = [NSMutableArray array];
    @synchronized (self) {
        while (self.operations.count > 12) {
            NSString *victim = nil;
            for (NSString *k in self.operationOrder) {
                NSOperation *op = self.operations[k];
                if (op && !op.isExecuting &&
                    op.queuePriority == NSOperationQueuePriorityLow) {
                    victim = k;
                    break;
                }
            }
            if (!victim) break;
            NSOperation *op = self.operations[victim];
            [op cancel];
            [self.operations removeObjectForKey:victim];
            [self.operationOrder removeObject:victim];
            [self.suspendedAbortKeys addObject:victim];
            [victims addObject:victim];
        }
    }
    @synchronized (self) { self.diagTrimmedCount += victims.count; }
    for (NSString *key in victims)
        [self finishKey:key url:nil
             generation:[self generationForKey:key]];
}

- (void)finishKey:(NSString *)key url:(NSURL *)url {
    [self finishKey:key url:url
         generation:[self generationForKey:key]];
}
- (void)finishKey:(NSString *)key url:(NSURL *)url
       generation:(NSUInteger)generation {
    NSArray *callbacks;
    @synchronized (self) {
        callbacks = self.pending[key];
        [self.pending removeObjectForKey:key];
        [self.operations removeObjectForKey:key];
        [self.operationOrder removeObject:key];
        BOOL aborted = [self.suspendedAbortKeys containsObject:key];
        [self.suspendedAbortKeys removeObject:key];
        if (url) {
            self.diagOKCount++;
            [self.failedAt removeObjectForKey:key];
            [self.fileIndex addObject:
                url.lastPathComponent.stringByDeletingPathExtension];
        }
        // v4.48: a removal-invalidated generation is not a
        // failure -- no 120s retry penalty. Same for a
        // suspension abort (v5.26): the grid re-asks at once
        // after the viewer closes.
        else if (!aborted &&
                 generation == [self generationForKey:key]) {
            self.failedAt[key] = [NSDate date];
            self.diagFailCount++;
        }
    }
    if (!callbacks.count) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (void (^cb)(NSURL *) in callbacks) cb(url);
    });
}

// v5.51: read-only diagnostic snapshot; called once per
// 20-first-frame summary, never on the per-cell path.
- (NSDictionary<NSString *, NSNumber *> *)diagSnapshot {
    NSUInteger exec = 0;
    @synchronized (self) {
        for (NSOperation *op in self.operations.allValues)
            if (op.isExecuting) exec++;
        return @{@"genQ": @(self.operations.count),
                 @"genExec": @(exec),
                 @"genFail": @(self.diagFailCount),
                 @"genRetry": @(self.diagRetryBlockedCount),
                 @"genOK": @(self.diagOKCount),
                 @"genTrim": @(self.diagTrimmedCount),
                 @"suspended": @(_suspended)};
    }
}

- (void)generatePreviewForItem:(NSDictionary *)item
                           key:(NSString *)key
                         epoch:(NSUInteger)epoch
                    generation:(NSUInteger)generation {
    // v3.12: preview generation must never take the app down --
    // any AVFoundation exception degrades to a static poster.
    @try {
        [self generatePreviewInner:item key:key epoch:epoch
                        generation:generation];
    } @catch (NSException *e) {
        [self finishKey:key url:nil generation:generation];
    }
}

- (void)generatePreviewInner:(NSDictionary *)item
                         key:(NSString *)key
                       epoch:(NSUInteger)epoch
                  generation:(NSUInteger)generation {
    if (![self isCurrentKey:key generation:generation epoch:epoch]) {
        [self finishKey:key url:nil generation:generation];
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
                [[PHAssetResourceManager defaultManager]
                    writeDataForAssetResource:paired toFile:tempURL
                                      options:ro
                            completionHandler:^(NSError *error) {
                                ok = !error;
                                dispatch_semaphore_signal(sem);
                            }];
                dispatch_semaphore_wait(sem,
                    dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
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
            PHImageRequestID rid =
            [[PHImageManager defaultManager]
                requestAVAssetForVideo:phAsset options:vo
                         resultHandler:^(AVAsset *a, AVAudioMix *mix,
                                         NSDictionary *info) {
                             result = a;
                             dispatch_semaphore_signal(sem);
                         }];
            @synchronized (self) {
                [self.activeRequestIDs addObject:@(rid)];
            }
            dispatch_semaphore_wait(sem,
                dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
            asset = result;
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
    if ([self isSuspended]) asset = nil; // v5.26 abort, no penalty
    NSURL *out = asset ? [self transcodeAsset:asset key:key epoch:epoch
                                   generation:generation]
                       : nil;
    if (tempURL)
        [[NSFileManager defaultManager] removeItemAtURL:tempURL
                                                  error:nil];
    [self finishKey:key url:out generation:generation];
}

// Reader -> writer transcode: first 20s (whole clip if shorter),
// scaled to max dimension 1280 (even dimensions, never upscaled),
// frames dropped to min(30, source fps), H.264 High Profile at
// ~0.105 bit/pixel/frame capped at 3.0Mbps (720x1280@30 ~2.8Mbps;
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
               generation:(NSUInteger)generation {
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo]
        .firstObject;
    double duration = CMTimeGetSeconds(asset.duration);
    if (!track || !(duration > 0) || !isfinite(duration)) return nil;
    CGSize natural = track.naturalSize;
    if (natural.width < 2 || natural.height < 2) return nil;
    double fps = track.nominalFrameRate;
    if (!(fps > 0) || !isfinite(fps)) fps = 30;
    fps = MIN(kLAPreviewMaxFPS, fps);
    CGAffineTransform t = track.preferredTransform;
    CGRect displayRect = CGRectApplyAffineTransform(
        CGRectMake(0, 0, natural.width, natural.height), t);
    CGFloat dispW = fabs(displayRect.size.width);
    CGFloat dispH = fabs(displayRect.size.height);
    if (dispW < 2 || dispH < 2) { dispW = natural.width; dispH = natural.height; t = CGAffineTransformIdentity; }
    NSDictionary *spec = [self currentSpec];
    NSInteger format = [spec[@"format"] integerValue];
    CGFloat maxDimension = format == 2 ? 640
        : format == 1 ? 960 : 1280;
    CGFloat scale = MIN(1.0, maxDimension / MAX(dispW, dispH));
    NSInteger outW = MAX(2, (NSInteger)(dispW * scale) & ~1);
    NSInteger outH = MAX(2, (NSInteger)(dispH * scale) & ~1);
    double want = [spec[@"duration"] doubleValue];
    if (want != 2 && want != 5 && want != 10 && want != 15 && want != 20)
        want = 20;
    double clip = MIN(duration, want);

    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset
                                                           error:&error];
    if (!reader) return nil;
    reader.timeRange = CMTimeRangeMake(kCMTimeZero,
                                       CMTimeMakeWithSeconds(clip, 600));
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
            videoCompositionLayerInstructionWithAssetTrack:track];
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
    AVAssetReaderVideoCompositionOutput *output =
        [[AVAssetReaderVideoCompositionOutput alloc]
            initWithVideoTracks:@[track]
                videoSettings:@{
                    (NSString *)kCVPixelBufferPixelFormatTypeKey:
                        @(kCVPixelFormatType_32BGRA),
                }];
    output.videoComposition = composition;
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) return nil;
    [reader addOutput:output];

    NSURL *finalURL = [self previewURLForKey:key];
    NSURL *tmpURL = [[self cacheDirectory] URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.tmp.mp4", key,
         NSUUID.UUID.UUIDString]];
    AVAssetWriter *writer = [[AVAssetWriter alloc]
        initWithURL:tmpURL fileType:AVFileTypeMPEG4 error:&error];
    if (!writer) return nil;
    // Bitrate follows pixel area so small sources stay lean and
    // full 720x1280 / 1280x720 previews get ~2.8Mbps at 30fps.
    double specMbps = [spec[@"bitrate"] doubleValue];
    NSInteger bitRate;
    if (specMbps > 0) {
        double wantRate = MAX(0.5, MIN(3.0, specMbps)) * 1000000.0;
        double sourceRate = track.estimatedDataRate;
        if (sourceRate > 0) wantRate = MIN(wantRate, sourceRate);
        bitRate = (NSInteger)MAX(50000.0, wantRate);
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
    if (![reader startReading] || ![writer startWriting]) {
        [reader cancelReading];
        return nil;
    }
    [writer startSessionAtSourceTime:kCMTimeZero];

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_queue_t feedQueue = dispatch_queue_create(
        "la.preview.feed", DISPATCH_QUEUE_SERIAL);
    __block double nextDue = 0;
    __block BOOL failed = NO;
    [input requestMediaDataWhenReadyOnQueue:feedQueue usingBlock:^{
        while (input.readyForMoreMediaData) {
            if ([self isSuspended] ||
                ![self isCurrentKey:key generation:generation
                               epoch:epoch]) {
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
    if (failed || !finished ||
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
    @synchronized (self) {
        self.epoch++;
        [self.failedAt removeAllObjects];
    }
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
                    url.lastPathComponent
                        .stringByDeletingPathExtension];
            }
        }
    }
}
- (void)clearCache {
    [self clearCacheForLive:NO];
    [self clearCacheForLive:YES];
}

@end

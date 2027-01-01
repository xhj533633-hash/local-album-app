#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// v3.11: pre-generated preview files for thumbnail autoplay.
// Playing the originals capped concurrency at 12 and still
// stuttered on high-bitrate sources; a cached preview plays
// every visible thumbnail with no cap. v5.49: generation and
// playback cores rolled back to v4.54 (2-wide queue, visible
// first, failure retry after ~120s, single player per cell);
// the unified Settings spec stays (720P/540P/360P/原画直通,
// front clip or storyboard, per-item custom overrides;
// frame rate min(30, source),
// SDR BT.709, H.264 High, no audio, never upscaled). Cache
// keys keep the v5.42 seeds, so existing previews still hit.
// Cache lives in Library/Caches/ThumbPreviews (not backed up,
// system may purge it; Settings shows the size and can clear
// it, previews regenerate on demand).
@interface LAPreviewCache : NSObject
+ (instancetype)sharedCache;
// Existing preview file for the item, nil if not generated yet.
- (nullable NSURL *)cachedPreviewURLForItem:(NSDictionary *)item;
// Same lookup by an already-computed preview key.
- (nullable NSURL *)cachedPreviewURLForKey:(NSString *)key;
// Identity+spec key; grid playback compares this so a spec
// change replaces the old preview instead of playing it.
- (NSString *)previewKeyForItem:(NSDictionary *)item;
// A cached file that fails to play (purged/corrupt) leaves
// the index and disk so the next pass regenerates.
- (void)notePreviewPlaybackFailedForKey:(NSString *)key;
// Generate in the background (deduped, max 2 at once) if
// needed; completion on the main queue with the preview URL
// or nil (e.g. iCloud-only system video: network access is
// never allowed, the poster stays static and a later visit
// retries).
- (void)ensurePreviewForItem:(NSDictionary *)item
                  completion:(void (^)(NSURL * _Nullable url))completion;
// v5.52 restored: priority generation for a per-item custom
// thumb video -- jumps queued normal work in the same
// 2-wide queue, bypasses the 120s failure back-off, parks
// across suspension. Customised items also get priority
// automatically from ensurePreviewForItem:.
- (void)ensurePriorityPreviewForItem:(NSDictionary *)item
                          completion:(void (^)(NSURL * _Nullable url))completion;
// Synchronous invalidation for the custom-spec save: the
// old-spec file is gone before the grid re-asks.
- (void)invalidatePreviewForItem:(NSDictionary *)item;
// v5.26: while suspended (viewer open) no new transcodes
// start, queued ones are cancelled and in-flight ones abort,
// so generation never competes with viewer playback.
- (void)setSuspended:(BOOL)suspended;
// v5.51 diagnostic snapshot (cumulative counters + live queue
// depth): genQ/genExec/genFail/genRetry/genOK/genTrim/suspended.
- (NSDictionary<NSString *, NSNumber *> *)diagSnapshot;
// v4.48: drop the preview file(s) for one / many items (media
// deleted, external folder removed, overwrite-save). An
// in-flight generation for the same key is invalidated so it
// cannot write the file back after removal.
- (void)removePreviewForItem:(NSDictionary *)item;
- (void)removePreviewsForItems:(NSArray<NSDictionary *> *)items;
- (long long)totalCacheBytes;
- (void)clearCache;
// v3.16: video / Live split for Settings size/clear.
- (long long)cacheBytesForLive:(BOOL)live;
- (void)clearCacheForLive:(BOOL)live;
@end

NS_ASSUME_NONNULL_END

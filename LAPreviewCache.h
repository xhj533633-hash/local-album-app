#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// v3.11: pre-generated preview files for thumbnail autoplay.
// Playing the originals capped concurrency at 12 and still
// stuttered on high-bitrate sources; a cached preview (max
// dimension 1280 since v4.53 (v5.27: 设置可选 540P 长边960/
// 24帧/1.5Mbps封顶，v5.33: 360P 长边640/24帧/0.8Mbps封顶，
// 默认仍 720P), frame rate min(30, source fps) --
// 60->30, 30->30, 24->24, first 20 seconds looped (whole clip if
// shorter), SDR (HDR tone-mapped to BT.709), H.264 High Profile
// ~2.8Mbps at 720x1280@30, no audio) plays every visible
// thumbnail with no cap and stays clear at large grid sizes.
// Cache lives in Library/Caches/ThumbPreviews (not backed up,
// system may purge it; Settings shows the size and can clear it,
// previews regenerate on demand).
@interface LAPreviewCache : NSObject
+ (instancetype)sharedCache;
// Existing preview file for the item, nil if not generated yet.
- (nullable NSURL *)cachedPreviewURLForItem:(NSDictionary *)item;
// v5.40: same lookup by an already-computed preview key, so
// the grid settle pass does not compute spec+hash twice per
// cell in the same frame it builds dozens of players.
- (nullable NSURL *)cachedPreviewURLForKey:(NSString *)key;
// v5.31: identity+effective-spec key. Grid playback compares
// this (not just item id) so a spec change replaces the old
// preview instead of continuing to play it.
- (NSString *)previewKeyForItem:(NSDictionary *)item;
// Generate in the background (deduped; v5.40: one serial
// transcode at a time across normal + priority) if needed;
// completion on the main queue with the preview URL or nil
// (e.g. iCloud-only system video: network access is never
// allowed, the poster stays static and a later visit retries).
- (void)ensurePreviewForItem:(NSDictionary *)item
                  completion:(void (^)(NSURL * _Nullable url))completion;
// v5.30: priority generation for a per-item customised thumb
// video. v5.40: shares the one serial queue but jumps ahead
// of every queued normal task (never demoted by later
// visible requests), bypasses the failure-retry penalty,
// and is remembered across suspension (viewer / sheet /
// fullscreen page) with its callback retained instead of
// being dropped. Items whose effective spec carries an
// override get this treatment automatically from
// ensurePreviewForItem: too.
- (void)ensurePriorityPreviewForItem:(NSDictionary *)item
                          completion:(void (^)(NSURL * _Nullable url))completion;
// v4.48: drop the preview file(s) for one / many items (media
// deleted, external folder removed, overwrite-save). Both kind
// prefixes and the pre-v3.16 unprefixed file go; an in-flight
// generation for the same key is invalidated so it cannot
// write the file back after removal. Regeneration on a later
// ensure is unaffected.
// v5.26: while suspended (viewer open) no new transcodes
// start, queued normal ones are cancelled and in-flight
// ones abort at the next checkpoint, so preview generation
// never competes with viewer playback for decoder/PhotoKit.
// v5.40: queued priority tasks park and re-issue on resume;
// suspension aborts never record a today-failure.
- (void)setSuspended:(BOOL)suspended;
// v5.40: cancel queued normal transcodes whose item left
// the visible candidate set (scrolled past / album switch)
// instead of only demoting them. Priority tasks are kept.
- (void)cancelQueuedPreviewsExceptItems:(NSArray<NSDictionary *> *)items;
- (void)removePreviewForItem:(NSDictionary *)item;
// v5.28: synchronous variant for the per-item thumb-video
// settings save -- the old-spec file must be gone before the
// grid re-asks, or it would keep playing the stale preview.
- (void)invalidatePreviewForItem:(NSDictionary *)item;
- (void)removePreviewsForItems:(NSArray<NSDictionary *> *)items;
- (long long)totalCacheBytes;
- (void)clearCache;
// v3.16: video / Live split. New files are prefixed v- / l-;
// pre-split files (no prefix) count as video.
- (long long)cacheBytesForLive:(BOOL)live;
- (void)clearCacheForLive:(BOOL)live;
// v5.37: clear one library's previews (@"local" / @"system" /
// @"external"). New files carry the library in their name
// (v-<library>-<hash>.mp4); pre-v5.37 files are untagged and
// cannot be attributed, so they are dropped too (they
// regenerate on demand under the tagged name). Returns the
// number of files removed.
- (NSUInteger)clearCacheForLibrary:(NSString *)library;
@end

NS_ASSUME_NONNULL_END

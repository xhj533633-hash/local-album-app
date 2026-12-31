#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
@class PHLivePhoto;

NS_ASSUME_NONNULL_BEGIN

// Unlock space for private albums. Real password -> LAUnlockReal,
// decoy password -> LAUnlockDecoy (only decoy private albums visible).
typedef NS_ENUM(NSInteger, LAUnlockMode) {
    LAUnlockLocked = 0,
    LAUnlockReal = 1,
    LAUnlockDecoy = 2,
};

extern NSString * const LAStoreDidChangeNotification;
extern NSString * const LAAppGroupID;
extern NSString * const LAUncategorizedAlbumID; // legacy v1 pseudo-id, migration only

// Shared store used by both the main app and the share extension.
// Metadata lives in one JSON file inside the App Group container;
// media files and thumbnail cache live in separate subfolders.
// If the App Group container is unavailable the main app falls back to
// Documents (groupAvailable == NO, surfaced in Settings); the share
// extension must check groupAvailable and fail loudly instead of
// pretending the save succeeded.
@interface LAStore : NSObject

+ (instancetype)sharedStore;

@property (nonatomic, readonly) BOOL groupAvailable;
// The App Group id actually resolved at runtime (ALTAppGroups from the
// signing tool, else the provisioning profile, else LAAppGroupID).
// nil when no shared container could be opened.
@property (nonatomic, readonly, nullable) NSString *resolvedGroupID;
// Diagnostics for Settings, so a screenshot shows whether the
// signing tool stripped the entitlement or the profile never
// granted it: ALTAppGroups as written by the tool, whether an
// embedded.mobileprovision exists, and the application-groups it
// grants (empty when the profile grants none).
@property (nonatomic, readonly) NSArray<NSString *> *altAppGroups;
@property (nonatomic, readonly) BOOL provisionPresent;
@property (nonatomic, readonly) NSArray<NSString *> *provisionGroupIDs;
@property (nonatomic, readonly) NSURL *baseURL;      // container root (metadata)
@property (nonatomic, readonly) BOOL mediaInDocuments; // v4.88 effective media location
// v4.88: move Media+Thumbs between App Group container and the
// Files-visible Documents folder. Completion on main queue;
// on failure everything is rolled back and the switch stays.
- (void)migrateMediaToDocuments:(BOOL)toDocuments
                     completion:(void (^)(BOOL ok, NSString * _Nullable error))completion;
@property (nonatomic, readonly) NSURL *mediaURL;     // original files
@property (nonatomic, readonly) NSURL *thumbURL;     // thumbnail cache

- (void)reload;
- (void)save;

// Raw records (dictionaries). Albums: id,name,private,space,folderId,
// pinned,createdAt,lastUsedAt. Folders: id,name,private,space.
// Items: id,albumId,fileName,thumbName,kind,originalName,note,favorite,
// createdAt,importedAt,deletedAt,width,height,duration,fileSize.
// v1.9 additions (all optional, old records stay valid): kind may be
// @"gif"; Live Photos keep kind @"image" plus pairedVideoName /
// pairedVideoSize (the .mov in Media/); EXIF capture adds
// latitude/longitude and the reverse-geocoded placeName cache.
@property (nonatomic, readonly) NSArray<NSDictionary *> *albums;
@property (nonatomic, readonly) NSArray<NSDictionary *> *folders;
@property (nonatomic, readonly) NSArray<NSDictionary *> *items;

- (nullable NSDictionary *)albumWithID:(NSString *)albumID;
- (nullable NSDictionary *)itemWithID:(NSString *)itemID;
- (NSArray<NSDictionary *> *)albumsPrivate:(BOOL)isPrivate space:(NSString *)space;
- (NSArray<NSDictionary *> *)foldersPrivate:(BOOL)isPrivate space:(NSString *)space;
- (NSUInteger)countForAlbumID:(NSString *)albumID;
- (NSUInteger)countForScopeType:(NSString *)type; // fast, no sort
- (nullable NSDictionary *)coverItemForAlbumID:(NSString *)albumID;
// v3.79 chosen cover (nil itemID = back to newest).
- (void)setCoverItemID:(nullable NSString *)itemID forAlbumID:(NSString *)albumID;
- (void)touchAlbumID:(NSString *)albumID;

// scope: @{@"type": @"all"|@"favorites"|@"trash"|@"album", @"albumId": ...}
// Private items never appear in all/favorites; they only show inside
// their own private album while unlocked.
- (NSArray<NSDictionary *> *)itemsForScope:(NSDictionary *)scope
                                    search:(nullable NSString *)search
                                      sort:(NSString *)sortKey;

- (NSString *)createAlbumWithName:(NSString *)name
                          private:(BOOL)isPrivate
                            space:(NSString *)space
                         folderID:(nullable NSString *)folderID;
- (void)renameAlbumID:(NSString *)albumID name:(NSString *)name;
- (void)setAlbumID:(NSString *)albumID pinned:(BOOL)pinned;
- (void)setAlbumID:(NSString *)albumID folderID:(nullable NSString *)folderID;
// Normal album: items move to 未分类. Private album: items go to 最近删除
// (never leak into a visible album).
- (void)deleteAlbumID:(NSString *)albumID;

- (NSString *)createFolderWithName:(NSString *)name
                           private:(BOOL)isPrivate
                             space:(NSString *)space;
- (void)renameFolderID:(NSString *)folderID name:(NSString *)name;
- (void)deleteFolderID:(NSString *)folderID; // albums inside become ungrouped

// Import. Copies the file into the media folder, builds a thumbnail,
// records metadata. Returns the new item id or nil.
- (nullable NSString *)importFileAtURL:(NSURL *)srcURL
                               albumID:(NSString *)albumID
                          originalName:(nullable NSString *)originalName;
- (nullable NSString *)importImageData:(NSData *)data
                               albumID:(NSString *)albumID
                          originalName:(nullable NSString *)originalName;
// Live Photo: still image + paired .mov stored as one item.
- (nullable NSString *)importFileAtURL:(NSURL *)srcURL
                      pairedVideoURL:(nullable NSURL *)pairedURL
                               albumID:(NSString *)albumID
                          originalName:(nullable NSString *)originalName;
- (nullable NSURL *)pairedVideoURLForItem:(NSDictionary *)item;
// Export a PHLivePhoto's still + paired video resources and import
// as one item (PHPicker / share extension). Async; completion on
// an unspecified queue with the new item id or nil.
- (void)importLivePhoto:(PHLivePhoto *)livePhoto
                albumID:(NSString *)albumID
           originalName:(nullable NSString *)originalName
             completion:(void (^)(NSString * _Nullable itemID))completion;
+ (BOOL)isLiveItem:(NSDictionary *)item;
+ (BOOL)isGIFItem:(NSDictionary *)item;
// Cache the reverse-geocoded place name (viewer title) on the record.
- (void)setItemID:(NSString *)itemID placeName:(nullable NSString *)placeName;

// v4.33 editor 保存: replace the item's file in place (same
// id/album/favorite/date), refresh dimensions/thumb, drop the
// paired Live video (edited still is no longer Live).
- (BOOL)replaceItemID:(NSString *)itemID withFileAtURL:(NSURL *)srcURL;
// v4.34: first overwrite keeps the original file as a backup
// (origFileName); revert restores it and drops the backup.
- (BOOL)hasOriginalBackupForItemID:(NSString *)itemID;
- (BOOL)revertItemID:(NSString *)itemID;
// v5.02 batch-crop undo: restore pre-crop file + Live pair.
- (BOOL)restoreItemID:(NSString *)itemID
      withFileAtURL:(NSURL *)srcURL
     pairedVideoURL:(nullable NSURL *)pairedURL;
// Drop id-keyed thumb/viewer caches after an overwrite so the
// grid and viewer stop showing the pre-edit image.
+ (void)evictCachesForItemID:(NSString *)itemID;
// v4.48: delete the ExternalThumbs static-thumbnail files for
// these external items (folder removed). Originals untouched.
+ (void)removeExternalThumbCacheForItems:(NSArray<NSDictionary *> *)items;
- (NSURL *)fileURLForItem:(NSDictionary *)item;
- (NSURL *)thumbURLForItem:(NSDictionary *)item;
- (nullable UIImage *)thumbnailForItem:(NSDictionary *)item;
// v1.3 performance floor (handoff doc 4.5.5): grid cells must not
// decode on the main thread or fall back to the original file.
// cachedThumbnailForItem: is memory-only; loadThumbnailForItem:
// decodes the pre-generated thumbnail (or downsamples the original
// off-thread if the thumb file is missing) and returns a token the
// caller cancels on cell reuse. Completion runs on the main queue.
- (nullable UIImage *)cachedThumbnailForItem:(NSDictionary *)item;
- (NSUUID *)loadThumbnailForItem:(NSDictionary *)item
                      completion:(void (^)(UIImage * _Nullable image))completion;
// v5.41: poster long-edge tiers (512/768/1024) by display
// size; targetLongEdge <= 0 picks by column count. Requests
// for the same item+tier dedupe into one decode.
- (NSUUID *)loadThumbnailForItem:(NSDictionary *)item
                 targetLongEdge:(CGFloat)targetLongEdge
                      completion:(void (^)(UIImage * _Nullable image))completion;
// v5.50: background=YES for prefetch -- Utility QoS on the
// capped decode queue; a visible cell asking for the same
// poster boosts the in-flight op back to UserInitiated.
- (NSUUID *)loadThumbnailForItem:(NSDictionary *)item
                 targetLongEdge:(CGFloat)targetLongEdge
                     background:(BOOL)background
                      completion:(void (^)(UIImage * _Nullable image))completion;
- (void)cancelThumbnailLoad:(NSUUID *)token;
// v5.51 diagnostic snapshot: posterInFlight/posterQ/posterExec.
+ (NSDictionary<NSString *, NSNumber *> *)thumbDiagSnapshot;
// v2.90: viewer-size (native panel pixels) image cache. The grid
// preloads visible stills so opening flies in already sharp,
// like the benchmark, instead of 512px thumb -> blur -> final.
- (nullable UIImage *)cachedViewerImageForItem:(NSDictionary *)item;
- (void)preloadViewerImagesForItems:(NSArray<NSDictionary *> *)items;

// v1.7 natural-aspect grid: fill width/height for records that
// lack them (derived from the thumbnail file header, else the
// original / video track) and persist once.
- (void)backfillMissingDimensions;
// SHA-256 of the original file, streamed (duplicate detection).
- (nullable NSString *)contentHashForItem:(NSDictionary *)item;

- (void)moveItemIDs:(NSArray<NSString *> *)itemIDs toAlbumID:(NSString *)albumID;
- (void)setItemIDs:(NSArray<NSString *> *)itemIDs favorite:(BOOL)favorite;
// v3.91 selection menu: hide (hidden scope recovers), duplicate
// into the same album preserving favorite/hidden/note/date.
- (void)setItemIDs:(NSArray<NSString *> *)itemIDs hidden:(BOOL)hidden;
- (NSUInteger)duplicateItemIDs:(NSArray<NSString *> *)itemIDs;
- (NSUInteger)countForHiddenUnlockMode:(LAUnlockMode)mode;
- (void)trashItemIDs:(NSArray<NSString *> *)itemIDs;    // -> 最近删除
- (void)restoreItemIDs:(NSArray<NSString *> *)itemIDs;  // 最近删除 -> 原相册
- (void)purgeItemIDs:(NSArray<NSString *> *)itemIDs;    // permanent, deletes files
- (void)setItemID:(NSString *)itemID note:(NSString *)note;
- (void)setItemID:(NSString *)itemID originalName:(NSString *)name;
// v4.55 batch rename: id -> new originalName, one save.
// Physical fileName/id/album/date/favorite untouched.
- (NSInteger)renameItemsWithNames:(NSDictionary<NSString *, NSString *> *)names;
- (void)setItemID:(NSString *)itemID createdAt:(NSTimeInterval)createdAt;

- (unsigned long long)totalMediaBytes;
// Storage breakdown for Settings 数据： photoBytes/videoBytes are the
// recorded original sizes by kind, thumbBytes is the on-disk
// thumbnail cache, counts by kind.
- (NSDictionary *)storageBreakdown;

// Backup / restore (Settings 数据）. Export writes a zip holding a
// sanitised library.json (albums/folders/items, NO security section
// — password hashes never leave the device), Media/ originals and
// Thumbs/. Restore merges: records whose id already exists are
// skipped, existing data is never overwritten or deleted.
- (BOOL)exportBackupToURL:(NSURL *)url error:(NSError **)error;
- (BOOL)exportBackupToURL:(NSURL *)url
                 progress:(nullable void (^)(double))progress
                    error:(NSError **)error; // v5.03
// Returns @{albums, folders, items, skipped} counts, or nil on error.
- (nullable NSDictionary *)restoreBackupAtURL:(NSURL *)url
                                        error:(NSError **)error;

// Security. Passwords are stored as salted SHA-256, never in plain text.
@property (nonatomic, readonly) BOOL hasPassword;
@property (nonatomic, readonly) BOOL hasDecoyPassword;
@property (nonatomic) BOOL faceIDEnabled;
- (void)setPassword:(NSString *)password;
- (void)setDecoyPassword:(NSString *)password;
- (LAUnlockMode)verifyPassword:(NSString *)password;

@end

NS_ASSUME_NONNULL_END

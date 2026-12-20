#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const LALibrariesSystemDidChangeNotification;

// v2.24 three libraries (benchmark sidebar): local (LAStore),
// system Photos (PhotoKit, editable) and external folders
// (security-scoped bookmarks, read-only). System/external items
// are plain dictionaries shaped like LAStore items so the grid
// and viewer reuse their layout logic:
//   system:   id=PHAsset.localIdentifier, phAssetID, kind,
//             width/height/duration, originalName, createdAt,
//             favorite, source=@"system"
//   external: id=path, externalPath, kind, width/height,
//             duration, fileSize, originalName, createdAt,
//             source=@"external"
@interface LALibraries : NSObject

// Sidebar sections for the system library. Each section:
// @{title,key,rows:[@{kind:@"systemScope",name,symbol,count,
//   scope:@{type:@"system",title,symbol,collectionID?/smart?}}]}
// Empty when photo access is not granted (caller shows the
// authorization row instead).
+ (NSArray<NSDictionary *> *)systemSections;
// v2.25: cached + background refresh (main thread never fetches).
+ (NSArray<NSDictionary *> *)cachedSystemSections;
+ (void)refreshSystemSections:(void (^ _Nullable)(NSArray<NSDictionary *> *))completion;
+ (NSArray<NSDictionary *> *)cachedItemsForScope:(NSDictionary *)scope;
+ (void)refreshItemsForScope:(NSDictionary *)scope
                  completion:(void (^ _Nullable)(NSArray<NSDictionary *> *))completion;
+ (void)ensureExternalAccessForPath:(NSString *)path;
// v2.26 system-library editing. Completion on main queue.
+ (void)setSystemAssetIDs:(NSArray<NSString *> *)ids favorite:(BOOL)favorite
               completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
// v3.91 selection menu (fig2): hide / duplicate in place.
+ (void)setSystemAssetIDs:(NSArray<NSString *> *)ids hidden:(BOOL)hidden
               completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
// v3.94 move-to-local: export each asset's primary (+paired
// Live) resources; groups carry id/url/pairedURL?/kind/
// createdAt/favorite/hidden. Completion on main queue.
+ (void)exportSystemAssetGroupsForIDs:(NSArray<NSString *> *)ids
    completion:(void (^)(NSArray<NSDictionary *> *groups))completion;
+ (void)duplicateSystemAssetIDs:(NSArray<NSString *> *)ids
                 inCollectionID:(NSString * _Nullable)collectionID
                     completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
// Save file groups (@{url, pairedURL?, kind, createdAt?}) into
// Photos, optionally adding the new assets to an album. Used
// by external 添加到系统相册.
+ (void)saveMediaGroups:(NSArray<NSDictionary *> *)groups
         toCollectionID:(NSString * _Nullable)collectionID
             completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)setSystemAssetID:(NSString *)assetID creationDate:(NSDate *)date
              completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)addSystemAssetIDs:(NSArray<NSString *> *)ids toCollectionID:(NSString *)collectionID
               completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)removeSystemAssetIDs:(NSArray<NSString *> *)ids fromCollectionID:(NSString *)collectionID
                  completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)deleteSystemAssetIDs:(NSArray<NSString *> *)ids
                  completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)renameSystemCollectionID:(NSString *)collectionID name:(NSString *)name
                      completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)deleteSystemCollectionID:(NSString *)collectionID
                      completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (NSArray<NSDictionary *> *)cachedSystemFolders;
+ (void)moveSystemAlbumID:(NSString *)albumID
               toFolderID:(NSString * _Nullable)folderID
             fromFolderID:(NSString * _Nullable)fromFolderID
               completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)renameSystemFolderID:(NSString *)folderID name:(NSString *)name
                  completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)createSystemFolderNamed:(NSString *)name
                    completion:(void (^ _Nullable)(NSString * _Nullable collectionID, NSString * _Nullable message))completion;
+ (void)createSystemAlbumNamed:(NSString *)name
                    completion:(void (^ _Nullable)(NSString * _Nullable collectionID, NSString * _Nullable message))completion;
// v3.79 folder long-press menu (fig1).
+ (void)deleteSystemFolderID:(NSString *)folderID
                  completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
+ (void)createSystemAlbumNamed:(NSString *)name inFolderID:(NSString * _Nullable)folderID
                    completion:(void (^)(NSString * _Nullable collectionID, NSString * _Nullable message))completion;
+ (void)createSystemFolderNamed:(NSString *)name inFolderID:(NSString * _Nullable)folderID
                     completion:(void (^)(NSString * _Nullable collectionID, NSString * _Nullable message))completion;
+ (void)moveSystemFolderID:(NSString *)folderID
                toFolderID:(NSString * _Nullable)toFolderID
              fromFolderID:(NSString * _Nullable)fromFolderID
                completion:(void (^ _Nullable)(BOOL ok, NSString * _Nullable message))completion;
// Editable user albums from cache: @{id,name,count}; refreshes async if empty.
+ (NSArray<NSDictionary *> *)cachedSystemAlbums;
// v3.92 shared albums from cache: @{id,name,count}.
+ (NSArray<NSDictionary *> *)cachedSystemSharedAlbums;
// v3.75 export one system asset (incl. iCloud-shared / not-downloaded)
// to a temp file for sharing; network download + PHImageManager fallback.
+ (void)exportSystemAssetID:(NSString *)assetID
                 completion:(void (^)(NSURL * _Nullable url, NSString * _Nullable message))completion;
+ (void)invalidateSystemCaches;
// v2.28 PhotoKit change coordinator: one observer, throttled
// (0.5s coalesce). Posts LALibrariesSystemDidChangeNotification
// on the main queue; the caller refreshes only if the system
// library is current, otherwise marks it dirty until switched to.
+ (void)startSystemChangeMonitoring;
+ (BOOL)systemAuthorized;
+ (void)requestSystemAuthorization:(void (^)(BOOL granted))completion;
// Items for a system scope dict (collectionID or smart key).
+ (NSArray<NSDictionary *> *)systemItemsForScope:(NSDictionary *)scope;
// v2.39 lazy filename/fileSize for grid badges (cached, background,
// main-queue completion). Works for system/external/local items.
+ (void)resolveInfoForItem:(NSDictionary *)item
                completion:(void (^)(NSString * _Nullable name, long long size))completion;

// External sources persisted as security-scoped bookmarks.
+ (NSArray<NSDictionary *> *)externalSources; // @{id,name}
// v3.04: register folders queued by the share extension
// (Files app share -> App Group queue). Returns count added.
+ (NSString *)sharedFolderReport;
+ (NSInteger)consumePendingExternalFolders;
// v3.06: re-register Documents/ExternalFiles subfolders whose
// source record was lost, so previously imported files show again.
+ (NSInteger)recoverImportedExternalFiles;
+ (nullable NSString *)addExternalSourceAtURL:(NSURL *)url;
+ (nullable NSString *)addExternalSourceAtURL:(NSURL *)url
                                        error:(NSError * _Nullable * _Nullable)error;
// v2.97 fallback route: copy picked media files into the app
// container and register that folder as an external source, so
// external viewing works even when a provider root folder cannot
// be granted. Returns source id, nil if nothing copied.
+ (nullable NSString *)addExternalFilesSourceWithURLs:(NSArray<NSURL *> *)urls
                                                 name:(NSString *)name;
+ (BOOL)reauthorizeExternalSourceID:(NSString *)sourceID
                              atURL:(NSURL *)url;
+ (void)renameExternalSourceID:(NSString *)sourceID name:(NSString *)name;
+ (void)invalidateExternalSourceID:(NSString *)sourceID;
+ (NSString *)externalRootPathForSourceID:(NSString *)sourceID;
// v3.98: canonical form for external path comparison (symlinks
// resolved, /private prefix stripped) so /var and /private/var
// spellings of the same folder match.
+ (NSString *)canonicalExternalPath:(NSString *)path;
+ (void)removeExternalSourceID:(NSString *)sourceID;
+ (NSArray<NSDictionary *> *)externalItemsForSourceID:(NSString *)sourceID;
+ (NSUInteger)externalCountForSourceID:(NSString *)sourceID;
// v3.91 external favorite/hidden overlay (originals stay
// read-only; state persists by path in defaults).
+ (void)setExternalPaths:(NSArray<NSString *> *)paths favorite:(BOOL)favorite;
+ (void)setExternalPaths:(NSArray<NSString *> *)paths hidden:(BOOL)hidden;
+ (NSUInteger)externalHiddenCountForSourceID:(NSString *)sourceID;
// v3.96 last scan diagnostic, shown in external empty state.
+ (NSString *)externalScanDiagnosticForSourceID:(NSString *)sourceID;
// v4.00: probe dimensions/duration for visible external items
// only; main-queue completion gets path -> @{width,height,
// duration} for changed items. Cached all-items + disk index
// are updated in place.
+ (void)probeExternalVisibleItems:(NSArray<NSDictionary *> *)visible
                         sourceID:(NSString *)sourceID
                       completion:(void (^)(NSDictionary *updates))completion;

@end

NS_ASSUME_NONNULL_END

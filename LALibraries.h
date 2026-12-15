#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// v2.24 three libraries (benchmark sidebar): local (LAStore),
// system Photos (PhotoKit, read-only) and external folders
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
+ (BOOL)systemAuthorized;
+ (void)requestSystemAuthorization:(void (^)(BOOL granted))completion;
// Items for a system scope dict (collectionID or smart key).
+ (NSArray<NSDictionary *> *)systemItemsForScope:(NSDictionary *)scope;

// External sources persisted as security-scoped bookmarks.
+ (NSArray<NSDictionary *> *)externalSources; // @{id,name}
+ (nullable NSString *)addExternalSourceAtURL:(NSURL *)url;
+ (void)removeExternalSourceID:(NSString *)sourceID;
+ (NSArray<NSDictionary *> *)externalItemsForSourceID:(NSString *)sourceID;
+ (NSUInteger)externalCountForSourceID:(NSString *)sourceID;

@end

NS_ASSUME_NONNULL_END

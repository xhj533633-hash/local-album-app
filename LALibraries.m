#import "LASharedFolder.h"
#import "LALibraries.h"
#import "LAStore.h"
#import "LAPreviewCache.h"
#import "LAAppSettings.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>

static NSString * const LAExternalSourcesKey = @"la_external_sources_v1";
// v3.96: last external scan diagnostic per source, shown in the
// external empty state so a zero count is self-explaining on
// device (bookmark resolve / scope / enumeration / filtering).
static NSMutableDictionary *LAExtDiag(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static void LASetExtDiag(NSString *sid, NSString *text) {
    if (!sid.length || !text.length) return;
    @synchronized (LAExtDiag()) { LAExtDiag()[sid] = text; }
    [[NSUserDefaults standardUserDefaults]
        setObject:text forKey:[@"la_ext_scan_diag_" stringByAppendingString:sid]];
}
NSNotificationName const LALibrariesSystemDidChangeNotification =
    @"LALibrariesSystemDidChangeNotification";

// v2.28: single PHPhotoLibraryChangeObserver for the whole app.
// Changes are coalesced for 0.5s (a burst import fires dozens);
// caches are NOT dropped here -- stale sections/items keep the
// switch instant, the background refresh replaces them.
@interface LASystemChangeCoordinator : NSObject <PHPhotoLibraryChangeObserver>
@property (nonatomic, assign) BOOL pending;
@end
@implementation LASystemChangeCoordinator
- (void)photoLibraryDidChange:(PHChange *)changeInstance {
    (void)changeInstance;
    @synchronized (self) { if (self.pending) return; self.pending = YES; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                     (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @synchronized (self) { self.pending = NO; }
        [[NSNotificationCenter defaultCenter]
            postNotificationName:LALibrariesSystemDidChangeNotification
                          object:nil];
    });
}
@end

// v2.25 caches: sidebar/grid switch reads these instantly; the
// expensive PhotoKit fetch + counting and external folder scan
// run on a background queue and refresh the cache.
static NSMutableDictionary *LACache(void) {
    static NSMutableDictionary *c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [NSMutableDictionary dictionary]; });
    return c;
}
static dispatch_queue_t LAWorkQueue(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("la.libraries", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}
static NSString *LAScopeKey(NSDictionary *scope) {
    if ([scope[@"type"] isEqualToString:@"external"]) {
        NSString *base = [@"ext:" stringByAppendingString:scope[@"sourceId"] ?: @""];
        NSString *sub = scope[@"subpath"];
        NSString *key = sub.length
            ? [base stringByAppendingFormat:@"/%@", sub] : base;
        if ([scope[@"hiddenOnly"] boolValue])
            key = [key stringByAppendingString:@"#hidden"];
        return key;
    }
    if (scope[@"collectionID"])
        return [@"col:" stringByAppendingString:scope[@"collectionID"]];
    return [@"smart:" stringByAppendingString:scope[@"smart"] ?: @"all"];
}

static NSMutableSet *LARefreshInFlight(void) {
    static NSMutableSet *set; static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}
static NSMutableDictionary *LARefreshWaiters(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

// v3.99 external performance. A large source (device: 5188
// entries / 4377 media, many nested folders) used to sit at
// 尚未扫描 for a long time and stutter afterwards:
//  - the scan probed every file's dimensions/duration
//    (ImageIO / AVURLAsset per file, serially) BEFORE anything
//    was shown, and the probe cache was memory-only, so every
//    relaunch paid it again;
//  - every sidebar rebuild / grid reload queued another full
//    rescan (coalescing only covered in-flight scans);
//  - directory listing was a serial depth-first walk;
//  - sidebar section building resolved symlinks for every
//    item on the main thread.
// Now: enumeration alone produces displayable items (shown
// immediately), dimensions seed from a persistent per-source
// index and missing ones probe in parallel afterwards, the
// index makes relaunch/re-entry instant (stale-while-
// revalidate), directory listing is parallel, and a short
// scan TTL stops rebuild-triggered rescans. Manual 刷新
// invalidates first, so it always rescans.
static NSMutableDictionary *LAExtLastScan(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSMutableDictionary *LAExtResolvedURLs(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSString *LAExtHashKey(NSString *text) {
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
static NSString *LAExtNormPath(NSString *path) {
    if (!path.length) return @"";
    NSString *r = path;
    if ([r hasPrefix:@"/private/"]) r = [r substringFromIndex:8];
    while (r.length > 1 && [r hasSuffix:@"/"])
        r = [r substringToIndex:r.length - 1];
    return r;
}
static NSURL *LAExtIndexDirURL(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return [NSURL fileURLWithPath:
        [caches stringByAppendingPathComponent:@"ExternalIndex"]];
}
// v4.00: index keyed by canonical root path, not source id --
// removing and re-adding the same folder hits the same index
// (benchmark re-add is instant for this reason). The legacy
// per-source file is still read once as a seed.
static NSURL *LAExtIndexURLForRoot(NSString *rootPath) {
    if (!rootPath.length) return nil;
    NSString *name = [@"root-" stringByAppendingString:
        LAExtHashKey(LAExtNormPath(rootPath))];
    return [[LAExtIndexDirURL() URLByAppendingPathComponent:name]
        URLByAppendingPathExtension:@"plist"];
}
static NSURL *LAExtIndexURL(NSString *sid) {
    if (!sid.length) return nil;
    NSMutableString *safe = [NSMutableString string];
    for (NSUInteger i = 0; i < sid.length; i++) {
        unichar c = [sid characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '-' || c == '_';
        unichar out = ok ? c : (unichar)'_';
        [safe appendString:[NSString stringWithCharacters:&out length:1]];
    }
    return [[LAExtIndexDirURL() URLByAppendingPathComponent:safe]
        URLByAppendingPathExtension:@"plist"];
}
static dispatch_queue_t LAExtIndexQueue(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("la.ext.index", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}
// Parsed-index memory cache: the plist (thousands of dicts)
// used to be re-parsed on the main thread by sidebar counts,
// grid cache misses and scan seeding, several times per entry.
static NSMutableDictionary *LAExtIndexMemCache(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
// Index payload v2: @{v, root, scannedAt, dirs:{path:mtime},
// items:[item...]} (all items, hidden included; overlay flags
// re-applied on load). dirs enables incremental validation:
// a directory whose mtime is unchanged reuses its indexed
// items without per-file resource reads.
static void LAExtSaveIndex(NSString *rootPath,
                           NSArray<NSDictionary *> *items,
                           NSDictionary<NSString *, NSNumber *> *dirs) {
    NSURL *url = LAExtIndexURLForRoot(rootPath);
    if (!url || !items) return;
    NSDictionary *payload = @{@"v": @2, @"root": rootPath ?: @"",
        @"scannedAt": @([[NSDate date] timeIntervalSince1970]),
        @"dirs": dirs ?: @{}, @"items": items};
    @synchronized (LAExtIndexMemCache()) {
        LAExtIndexMemCache()[url.path] = payload;
    }
    dispatch_async(LAExtIndexQueue(), ^{
        NSData *data = [NSPropertyListSerialization
            dataWithPropertyList:payload
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0 error:nil];
        if (!data.length) return;
        [[NSFileManager defaultManager]
            createDirectoryAtURL:[url URLByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:nil];
        [data writeToURL:url options:NSDataWritingAtomic error:nil];
    });
}
static NSDictionary *LAExtLoadIndexAtURL(NSURL *url) {
    if (!url) return nil;
    @synchronized (LAExtIndexMemCache()) {
        NSDictionary *hit = LAExtIndexMemCache()[url.path];
        if (hit) return hit;
    }
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (!data.length) return nil;
    id obj = [NSPropertyListSerialization
        propertyListWithData:data options:0 format:nil error:nil];
    if (![obj isKindOfClass:[NSDictionary class]] ||
        ![obj[@"items"] isKindOfClass:[NSArray class]])
        return nil;
    @synchronized (LAExtIndexMemCache()) {
        LAExtIndexMemCache()[url.path] = obj;
    }
    return obj;
}
static NSDictionary *LAExtLoadIndex(NSString *sid, NSString *rootPath) {
    NSDictionary *byRoot = LAExtLoadIndexAtURL(
        LAExtIndexURLForRoot(rootPath));
    if (byRoot) return byRoot;
    return LAExtLoadIndexAtURL(LAExtIndexURL(sid)); // legacy seed
}

@implementation LALibraries

#pragma mark System library

+ (BOOL)systemAuthorized {
    PHAuthorizationStatus st =
        [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    return st == PHAuthorizationStatusAuthorized ||
           st == PHAuthorizationStatusLimited;
}
+ (void)requestSystemAuthorization:(void (^)(BOOL))completion {
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite
                                               handler:^(PHAuthorizationStatus st) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(st == PHAuthorizationStatusAuthorized ||
                                       st == PHAuthorizationStatusLimited);
        });
    }];
}

+ (PHFetchOptions *)fetchOptions {
    PHFetchOptions *o = [[PHFetchOptions alloc] init];
    o.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate"
                                                         ascending:YES]];
    return o;
}
// v3.21: 最近项目 sorts by when the asset was added to the library,
// not by the media's own creation date. PHAsset has no public
// added-date property; the fetch sort key @"addedDate" is what the
// Recently Added smart album itself orders by. Newest at the bottom,
// same direction as everywhere else. Callers fall back to
// creationDate if the key ever stops working.
+ (PHFetchOptions *)recentFetchOptions {
    PHFetchOptions *o = [[PHFetchOptions alloc] init];
    o.sortDescriptors = @[
        [NSSortDescriptor sortDescriptorWithKey:@"addedDate" ascending:YES],
        [NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:YES],
    ];
    return o;
}
+ (NSUInteger)countForSmart:(PHAssetCollectionSubtype)subtype {
    PHFetchResult<PHAssetCollection *> *cols =
        [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum
                                                 subtype:subtype options:nil];
    if (!cols.count) return 0;
    return [PHAsset fetchAssetsInAssetCollection:cols.firstObject
                                          options:nil].count;
}
+ (NSDictionary *)systemRow:(NSString *)name symbol:(NSString *)symbol
                      count:(NSUInteger)count scope:(NSDictionary *)scope {
    NSMutableDictionary *s = [scope mutableCopy];
    s[@"type"] = @"system"; s[@"title"] = name; s[@"symbol"] = symbol;
    return @{@"kind": @"systemScope", @"name": name, @"symbol": symbol,
             @"count": @(count), @"scope": s};
}

+ (NSArray<NSDictionary *> *)systemSections {
    if (![self systemAuthorized]) return @[];
    NSMutableArray *sections = [NSMutableArray array];
    // 系统图库：所有照片/个人收藏/最近项目/已隐藏 (benchmark order).
    NSUInteger all = [PHAsset fetchAssetsWithOptions:nil].count;
    NSMutableArray *lib = [NSMutableArray array];
    [lib addObject:[self systemRow:@"所有照片" symbol:@"photo.on.rectangle"
                             count:all scope:@{@"smart": @"all"}]];
    [lib addObject:[self systemRow:@"个人收藏" symbol:@"heart"
        count:[self countForSmart:PHAssetCollectionSubtypeSmartAlbumFavorites]
        scope:@{@"smart": @"favorites"}]];
    // v3.67: 最近项目 = all system media by addedDate (smart
    // RecentlyAdded caps at ~100+, hiding the rest of library).
    [lib addObject:[self systemRow:@"最近项目" symbol:@"clock"
        count:all scope:@{@"smart": @"recent"}]];
    [lib addObject:[self systemRow:@"已隐藏" symbol:@"eye.slash"
        count:0 scope:@{@"smart": @"hidden"}]];
    [sections addObject:@{@"title": @"系统图库", @"key": @"syslib",
                          @"rows": lib}];
    // v3.63 置顶 rows are assembled after every group exists from
    // la_system_pinned (smart:<key> / col:<id>) only. 截屏/由我拍摄
    // are seeded into that list once (migration below), so they show
    // as before but long-press 取消置顶 removes them for good; both
    // also live in 媒体类型, where they can be pinned again.
    NSMutableArray *pinned = [NSMutableArray array];
    // 相册： user albums (regular + synced), real counts.
    // v3.77: system folders (PHCollectionList). Creation worked
    // since v3.67 but sections never fetched them, so a new
    // folder never appeared. v3.79: folders nest (移至 another
    // folder), so walk the tree recursively; album rows carry
    // coverAssetID (chosen cover la_album_covers, else the
    // newest asset) for the sidebar cover thumbnail (fig2).
    NSDictionary *chosenCovers = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:@"la_album_covers"] ?: @{};
    NSMutableDictionary *folderOfAlbum = [NSMutableDictionary dictionary];
    NSMutableArray *folderTree = [NSMutableArray array]; // top level
    __block void (^walkFolder)(PHCollectionList *, NSMutableArray *, NSString *);
    walkFolder = ^(PHCollectionList *list, NSMutableArray *into,
                   NSString *parentID) {
        NSMutableDictionary *def = [@{@"id": list.localIdentifier,
            @"name": list.localizedTitle ?: @"文件夹",
            @"childIDs": [NSMutableArray array],
            @"subfolders": [NSMutableArray array]} mutableCopy];
        if (parentID) def[@"parentID"] = parentID;
        [into addObject:def];
        PHFetchResult<PHCollection *> *kids =
            [PHCollection fetchCollectionsInCollectionList:list options:nil];
        [kids enumerateObjectsUsingBlock:^(PHCollection *k, NSUInteger j, BOOL *s2) {
            (void)j; (void)s2;
            if ([k isKindOfClass:[PHCollectionList class]]) {
                walkFolder((PHCollectionList *)k, def[@"subfolders"],
                           list.localIdentifier);
            } else if ([k isKindOfClass:[PHAssetCollection class]]) {
                [def[@"childIDs"] addObject:k.localIdentifier];
                folderOfAlbum[k.localIdentifier] = list.localIdentifier;
            }
        }];
    };
    PHFetchResult<PHCollection *> *top =
        [PHCollectionList fetchTopLevelUserCollectionsWithOptions:nil];
    [top enumerateObjectsUsingBlock:^(PHCollection *c, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop;
        if ([c isKindOfClass:[PHCollectionList class]])
            walkFolder((PHCollectionList *)c, folderTree, nil);
    }];
    NSMutableArray *albumRows = [NSMutableArray array];
    NSMutableDictionary *albumRowByID = [NSMutableDictionary dictionary];
    {
        PHFetchResult<PHAssetCollection *> *cols =
            [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                     subtype:PHAssetCollectionSubtypeAny
                                                     options:nil];
        [cols enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) {
            (void)i; (void)stop;
            if (c.assetCollectionSubtype ==
                    PHAssetCollectionSubtypeAlbumCloudShared) return;
            PHFetchResult<PHAsset *> *assets =
                [PHAsset fetchAssetsInAssetCollection:c options:nil];
            NSUInteger n = assets.count;
            NSMutableDictionary *row = [[self systemRow:c.localizedTitle ?: @"相册"
                symbol:@"rectangle.stack" count:n
                scope:@{@"collectionID": c.localIdentifier}] mutableCopy];
            NSString *coverID = chosenCovers[c.localIdentifier];
            if (coverID.length) {
                PHFetchOptions *co = [[PHFetchOptions alloc] init];
                co.predicate = [NSPredicate predicateWithFormat:
                    @"localIdentifier == %@", coverID];
                co.fetchLimit = 1;
                if (![PHAsset fetchAssetsInAssetCollection:c
                                                   options:co].count)
                    coverID = nil; // chosen cover left the album
            }
            if (!coverID.length && n) {
                PHFetchOptions *o = [[PHFetchOptions alloc] init];
                o.sortDescriptors = @[[NSSortDescriptor
                    sortDescriptorWithKey:@"creationDate" ascending:NO]];
                o.fetchLimit = 1;
                coverID = [PHAsset fetchAssetsInAssetCollection:c
                    options:o].firstObject.localIdentifier;
            }
            if (coverID.length) row[@"coverAssetID"] = coverID;
            NSDate *created = c.startDate;
            if (!created && assets.count) {
                // User albums have no startDate; earliest asset
                // creation stands in for album creation date.
                PHFetchOptions *o = [[PHFetchOptions alloc] init];
                o.sortDescriptors = @[[NSSortDescriptor
                    sortDescriptorWithKey:@"creationDate" ascending:YES]];
                o.fetchLimit = 1;
                created = [PHAsset fetchAssetsInAssetCollection:c
                    options:o].firstObject.creationDate;
            }
            row[@"createdAt"] = @(created.timeIntervalSince1970);
            if (folderOfAlbum[c.localIdentifier])
                row[@"folderID"] = folderOfAlbum[c.localIdentifier];
            albumRowByID[c.localIdentifier] = row;
            if (!folderOfAlbum[c.localIdentifier])
                [albumRows addObject:row];
        }];
    }
    // v3.67 album sort: la_sysalbum_sort name/date, asc flag;
    // first select = new-to-old (descending), re-tap toggles.
    {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSString *sort = [d stringForKey:@"la_sysalbum_sort"];
        BOOL asc = [d boolForKey:@"la_sysalbum_sort_asc"];
        if ([sort isEqualToString:@"name"] || [sort isEqualToString:@"date"]) {
            [albumRows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                NSComparisonResult r = [sort isEqualToString:@"name"]
                    ? [a[@"name"] localizedStandardCompare:b[@"name"]]
                    : [a[@"createdAt"] compare:b[@"createdAt"]];
                if (r == NSOrderedSame)
                    r = [a[@"name"] localizedStandardCompare:b[@"name"]];
                return asc ? r : (NSComparisonResult)(-r);
            }];
        }
    }
    // Folder rows first, expanded children flattened after
    // (recursively, so nested expanded folders show too).
    NSSet *expanded = [NSSet setWithArray:
        [[NSUserDefaults standardUserDefaults]
            arrayForKey:@"la_sysfolder_expanded"] ?: @[]];
    NSMutableArray *sysAlbumRows = [NSMutableArray array];
    __block NSDictionary * (^folderRowForDef)(NSDictionary *);
    folderRowForDef = ^NSDictionary *(NSDictionary *f) {
        // v3.78: children ride on the folder row so the sidebar
        // can insert/delete them with the group row animation
        // instead of a full reload; no count shown on the row.
        NSMutableArray *children = [NSMutableArray array];
        for (NSString *cid in f[@"childIDs"]) {
            NSDictionary *r = albumRowByID[cid];
            if (!r) continue;
            NSMutableDictionary *child = [r mutableCopy];
            child[@"indent"] = @YES;
            [children addObject:child];
        }
        for (NSDictionary *sub in f[@"subfolders"]) {
            NSMutableDictionary *subRow =
                [folderRowForDef(sub) mutableCopy];
            subRow[@"indent"] = @YES;
            [children addObject:subRow];
        }
        NSMutableDictionary *row = [@{@"kind": @"systemFolder",
            @"id": f[@"id"], @"name": f[@"name"],
            @"symbol": @"folder", @"children": children} mutableCopy];
        if (f[@"parentID"]) row[@"parentID"] = f[@"parentID"];
        return row;
    };
    __block void (^appendFolderRow)(NSDictionary *, NSMutableArray *);
    appendFolderRow = ^(NSDictionary *row, NSMutableArray *into) {
        [into addObject:row];
        if (![expanded containsObject:row[@"id"]]) return;
        for (NSDictionary *child in row[@"children"]) {
            if ([child[@"kind"] isEqualToString:@"systemFolder"])
                appendFolderRow(child, into);
            else
                [into addObject:child];
        }
    };
    for (NSDictionary *f in folderTree)
        appendFolderRow(folderRowForDef(f), sysAlbumRows);
    [sysAlbumRows addObjectsFromArray:albumRows];
    if (sysAlbumRows.count)
        [sections addObject:@{@"title": @"相册", @"key": @"sysalbums",
                              @"rows": sysAlbumRows}];
    // 共享相册.
    NSMutableArray *sharedRows = [NSMutableArray array];
    PHFetchResult<PHAssetCollection *> *shared =
        [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                 subtype:PHAssetCollectionSubtypeAlbumCloudShared
                                                 options:nil];
    [shared enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop;
        NSUInteger n = [PHAsset fetchAssetsInAssetCollection:c options:nil].count;
        NSMutableDictionary *row = [[self systemRow:c.localizedTitle ?: @"共享相册"
            symbol:@"person.2" count:n
            scope:@{@"collectionID": c.localIdentifier}] mutableCopy];
        NSString *coverID = chosenCovers[c.localIdentifier];
        if (!coverID.length && n) {
            PHFetchOptions *o = [[PHFetchOptions alloc] init];
            o.sortDescriptors = @[[NSSortDescriptor
                sortDescriptorWithKey:@"creationDate" ascending:NO]];
            o.fetchLimit = 1;
            coverID = [PHAsset fetchAssetsInAssetCollection:c
                options:o].firstObject.localIdentifier;
        }
        if (coverID.length) row[@"coverAssetID"] = coverID;
        [sharedRows addObject:row];
    }];
    if (sharedRows.count)
        [sections addObject:@{@"title": @"共享相册", @"key": @"sysshared",
                              @"rows": sharedRows}];
    // 媒体类型.
    NSArray *typeDefs = @[
        @[@"视频", @"video", @(PHAssetCollectionSubtypeSmartAlbumVideos), @"videos"],
        @[@"自拍", @"person.crop.square",
          @(PHAssetCollectionSubtypeSmartAlbumSelfPortraits), @"selfies"],
        @[@"实况照片", @"livephoto",
          @(PHAssetCollectionSubtypeSmartAlbumLivePhotos), @"live"],
        @[@"人像", @"person.crop.circle",
          @(PHAssetCollectionSubtypeSmartAlbumDepthEffect), @"portrait"],
        @[@"全景照片", @"pano",
          @(PHAssetCollectionSubtypeSmartAlbumPanoramas), @"pano"],
        @[@"延时摄影", @"timer",
          @(PHAssetCollectionSubtypeSmartAlbumTimelapses), @"timelapse"],
        @[@"电影效果", @"film",
          @(PHAssetCollectionSubtypeSmartAlbumCinematic), @"cinematic"],
        @[@"截屏", @"camera.viewfinder",
          @(PHAssetCollectionSubtypeSmartAlbumScreenshots), @"screenshots"],
        @[@"由我拍摄", @"person.crop.square",
          @(PHAssetCollectionSubtypeSmartAlbumUserLibrary), @"userLibrary"],
    ];
    NSMutableArray *typeRows = [NSMutableArray array];
    for (NSArray *d in typeDefs) {
        NSUInteger n = [self countForSmart:[d[2] integerValue]];
        if (n) [typeRows addObject:[self systemRow:d[0] symbol:d[1]
                                             count:n scope:@{@"smart": d[3]}]];
    }
    if (typeRows.count)
        [sections addObject:@{@"title": @"媒体类型", @"key": @"systypes",
                              @"rows": typeRows}];
    // v3.63: pinned rows duplicate into 置顶. One-time seed of the
    // former hardcoded defaults at the front, preserving the old
    // order (defaults first, then user pins); the seeded flag keeps
    // a later 取消置顶 from being undone on the next launch.
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *pinList = [[defaults arrayForKey:@"la_system_pinned"]
        mutableCopy] ?: [NSMutableArray array];
    if (![defaults boolForKey:@"la_system_pin_defaults_seeded"]) {
        NSArray *seed = @[@"smart:screenshots", @"smart:userLibrary"];
        NSMutableArray *merged = [NSMutableArray array];
        for (NSString *k in seed)
            if (![pinList containsObject:k]) [merged addObject:k];
        [merged addObjectsFromArray:pinList];
        pinList = merged;
        [defaults setObject:pinList forKey:@"la_system_pinned"];
        [defaults setBool:YES forKey:@"la_system_pin_defaults_seeded"];
    }
    NSArray *pinKeys = pinList;
    if (pinKeys.count) {
        NSMutableDictionary *byKey = [NSMutableDictionary dictionary];
        for (NSDictionary *sec in sections)
            for (NSDictionary *row in sec[@"rows"]) {
                NSDictionary *sc = row[@"scope"];
                NSString *k = sc[@"collectionID"]
                    ? [@"col:" stringByAppendingString:sc[@"collectionID"]]
                    : [@"smart:" stringByAppendingString:sc[@"smart"] ?: @""];
                if (!byKey[k]) byKey[k] = row;
            }
        for (NSString *k in pinKeys) {
            NSDictionary *row = byKey[k];
            if (row && ![pinned containsObject:row])
                [pinned addObject:row];
        }
    }
    if (pinned.count)
        [sections insertObject:@{@"title": @"置顶", @"key": @"syspin",
                                 @"rows": pinned} atIndex:1];
    // Annotate secKey/pinKey/pinned for the sidebar menus.
    NSSet *pinSet = [NSSet setWithArray:pinKeys];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *sec in sections) {
        NSMutableArray *rows = [NSMutableArray array];
        for (NSDictionary *row in sec[@"rows"]) {
            NSMutableDictionary *r = [row mutableCopy];
            NSDictionary *sc = row[@"scope"];
            NSString *k = sc[@"collectionID"]
                ? [@"col:" stringByAppendingString:sc[@"collectionID"]]
                : ([row[@"kind"] isEqualToString:@"systemFolder"]
                    ? [@"folder:" stringByAppendingString:row[@"id"] ?: @""]
                    : [@"smart:" stringByAppendingString:sc[@"smart"] ?: @""]);
            r[@"secKey"] = sec[@"key"];
            r[@"pinKey"] = k;
            r[@"pinned"] = @([pinSet containsObject:k]);
            if ([row[@"children"] isKindOfClass:[NSArray class]]) {
                // v3.79 recursive: nested folder children too.
                __block NSArray * (^annotateKids)(NSArray *);
                annotateKids = ^NSArray *(NSArray *kidsIn) {
                    NSMutableArray *kids = [NSMutableArray array];
                    for (NSDictionary *ch in kidsIn) {
                        NSMutableDictionary *c = [ch mutableCopy];
                        NSDictionary *csc = ch[@"scope"];
                        NSString *ck = csc[@"collectionID"]
                            ? [@"col:" stringByAppendingString:csc[@"collectionID"]]
                            : ([ch[@"kind"] isEqualToString:@"systemFolder"]
                                ? [@"folder:" stringByAppendingString:ch[@"id"] ?: @""]
                                : [@"smart:" stringByAppendingString:csc[@"smart"] ?: @""]);
                        c[@"secKey"] = sec[@"key"];
                        c[@"pinKey"] = ck;
                        c[@"pinned"] = @([pinSet containsObject:ck]);
                        if ([ch[@"children"] isKindOfClass:[NSArray class]])
                            c[@"children"] = annotateKids(ch[@"children"]);
                        [kids addObject:c];
                    }
                    return kids;
                };
                r[@"children"] = annotateKids(row[@"children"]);
            }
            [rows addObject:r];
        }
        NSMutableDictionary *s = [sec mutableCopy];
        s[@"rows"] = rows;
        [out addObject:s];
    }
    return out;
}

+ (PHAssetCollectionSubtype)subtypeForSmart:(NSString *)smart {
    NSDictionary *map = @{
        @"favorites": @(PHAssetCollectionSubtypeSmartAlbumFavorites),
        @"recent": @(PHAssetCollectionSubtypeSmartAlbumRecentlyAdded),
        @"hidden": @(PHAssetCollectionSubtypeSmartAlbumAllHidden),
        @"screenshots": @(PHAssetCollectionSubtypeSmartAlbumScreenshots),
        @"userLibrary": @(PHAssetCollectionSubtypeSmartAlbumUserLibrary),
        @"videos": @(PHAssetCollectionSubtypeSmartAlbumVideos),
        @"selfies": @(PHAssetCollectionSubtypeSmartAlbumSelfPortraits),
        @"live": @(PHAssetCollectionSubtypeSmartAlbumLivePhotos),
        @"portrait": @(PHAssetCollectionSubtypeSmartAlbumDepthEffect),
        @"pano": @(PHAssetCollectionSubtypeSmartAlbumPanoramas),
        @"timelapse": @(PHAssetCollectionSubtypeSmartAlbumTimelapses),
        @"cinematic": @(PHAssetCollectionSubtypeSmartAlbumCinematic),
    };
    NSNumber *n = map[smart];
    return n ? [n integerValue] : PHAssetCollectionSubtypeAny;
}

+ (NSDictionary *)itemForAsset:(PHAsset *)a {
    NSString *kind = a.mediaType == PHAssetMediaTypeVideo ? @"video" : @"image";
    // v2.25: PHAssetResource per asset was the 所有照片 stall
    // (thousands of resource queries). Filename resolves lazily
    // for the single opened item in the viewer instead.
    // v2.39: keep the filename for every asset (cheap KVC, no
    // PHAssetResource query); only fileSize stays lazy (below).
    NSString *name = @"";
    @try {
        NSString *fn = [a valueForKey:@"filename"];
        if (fn.length) {
            name = fn;
            if ([fn.pathExtension.lowercaseString isEqualToString:@"gif"])
                kind = @"gif";
        }
    } @catch (__unused NSException *e) {}
    BOOL live = (a.mediaSubtypes & PHAssetMediaSubtypePhotoLive) != 0;
    return @{
        @"id": a.localIdentifier, @"phAssetID": a.localIdentifier,
        @"source": @"system", @"kind": kind,
        @"width": @(a.pixelWidth), @"height": @(a.pixelHeight),
        @"duration": @(a.duration), @"fileSize": @0,
        @"originalName": name, @"favorite": @(a.isFavorite),
        @"hidden": @(a.isHidden),
        @"createdAt": @(a.creationDate.timeIntervalSince1970),
        @"pairedVideoName": live ? @"live.mov" : @"",
    };
}

+ (NSArray<NSDictionary *> *)systemItemsForScope:(NSDictionary *)scope {
    if (![self systemAuthorized]) return @[];
    PHFetchResult<PHAsset *> *result = nil;
    NSString *cid = scope[@"collectionID"];
    if (cid.length) {
        PHFetchResult<PHAssetCollection *> *cols =
            [PHAssetCollection fetchAssetCollectionsWithLocalIdentifiers:@[cid]
                                                                 options:nil];
        if (!cols.count) return @[];
        result = [PHAsset fetchAssetsInAssetCollection:cols.firstObject
                                                options:[self fetchOptions]];
    } else if ([scope[@"smart"] isEqualToString:@"all"]) {
        result = [PHAsset fetchAssetsWithOptions:[self fetchOptions]];
    } else if ([scope[@"smart"] isEqualToString:@"recent"]) {
        // v3.67 full library by addedDate, not capped smart album.
        @try {
            result = [PHAsset fetchAssetsWithOptions:[self recentFetchOptions]];
        } @catch (__unused NSException *e) { result = nil; }
        if (!result)
            result = [PHAsset fetchAssetsWithOptions:[self fetchOptions]];
    } else {
        PHAssetCollectionSubtype sub = [self subtypeForSmart:scope[@"smart"]];
        PHFetchResult<PHAssetCollection *> *cols =
            [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum
                                                     subtype:sub options:nil];
        if (!cols.count) return @[];
        if ([scope[@"smart"] isEqualToString:@"recent"]) {
            @try {
                result = [PHAsset fetchAssetsInAssetCollection:cols.firstObject
                                                        options:[self recentFetchOptions]];
            } @catch (__unused NSException *e) { result = nil; }
            if (!result)
                result = [PHAsset fetchAssetsInAssetCollection:cols.firstObject
                                                        options:[self fetchOptions]];
        } else {
            result = [PHAsset fetchAssetsInAssetCollection:cols.firstObject
                                                    options:[self fetchOptions]];
        }
    }
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:result.count];
    [result enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop;
        [items addObject:[self itemForAsset:a]];
    }];
    return items;
}

#pragma mark External sources

+ (NSArray<NSDictionary *> *)rawSources {
    NSArray *raw = [[NSUserDefaults standardUserDefaults]
        arrayForKey:LAExternalSourcesKey];
    return [raw isKindOfClass:[NSArray class]] ? raw : @[];
}
+ (void)saveRawSources:(NSArray *)raw {
    [[NSUserDefaults standardUserDefaults] setObject:raw
                                              forKey:LAExternalSourcesKey];
}
+ (NSArray<NSDictionary *> *)externalSources {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *s in [self rawSources])
        [out addObject:@{@"id": s[@"id"], @"name": s[@"name"] ?: @"文件夹",
                         @"path": s[@"path"] ?: @""}];
    return out;
}
+ (NSMutableDictionary *)sharedFolderSessions {
    static NSMutableDictionary *sessions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sessions = [NSMutableDictionary dictionary]; });
    return sessions;
}

+ (NSURL *)openSharedBookmark:(NSData *)bookmark problem:(NSString **)problem {
    NSError *error = nil;
    BOOL stale = NO;
    NSURL *url = bookmark.length ? [NSURL URLByResolvingBookmarkData:bookmark
        options:NSURLBookmarkResolutionWithoutUI relativeToURL:nil
        bookmarkDataIsStale:&stale error:&error] : nil;
    if (!url || stale) {
        if (problem) *problem = LAFolderError(stale ? @"书签过期，请重新分享" : @"书签解析失败", error);
        return nil;
    }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    if (!LAListSharedFolder(url, &error)) {
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (problem) *problem = LAFolderError(@"主 App 无法列出目录", error);
        return nil;
    }
    NSMutableDictionary *sessions = [self sharedFolderSessions];
    @synchronized (sessions) {
        NSDictionary *existing = sessions[bookmark];
        if (existing) {
            if (scoped) [url stopAccessingSecurityScopedResource];
            return existing[@"url"];
        }
        sessions[bookmark] = @{@"url": url, @"scoped": @(scoped)};
    }
    return url;
}

+ (void)closeSharedBookmark:(NSData *)bookmark {
    if (!bookmark) return;
    NSMutableDictionary *sessions = [self sharedFolderSessions];
    @synchronized (sessions) {
        NSDictionary *entry = sessions[bookmark];
        if ([entry[@"scoped"] boolValue]) [entry[@"url"] stopAccessingSecurityScopedResource];
        [sessions removeObjectForKey:bookmark];
    }
}

+ (NSString *)acceptSharedFolder:(NSDictionary *)entry {
    if (![entry isKindOfClass:NSDictionary.class] || ![@YES isEqual:entry[@"inPlace"]])
        return @"未确认原位目录，请重新分享";
    NSString *encoded = entry[@"bookmark"];
    if (![encoded isKindOfClass:NSString.class]) return @"缺少书签";
    NSData *bookmark = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
    NSString *problem = nil;
    NSURL *url = [self openSharedBookmark:bookmark problem:&problem];
    if (!url) return problem;
    NSMutableArray *raw = [[self rawSources] mutableCopy];
    NSUInteger index = [raw indexOfObjectPassingTest:^BOOL(id source, NSUInteger i, BOOL *stop) {
        return [source[@"path"] isEqual:url.path] || [source[@"bookmark"] isEqual:bookmark];
    }];
    NSDictionary *old = index == NSNotFound ? nil : raw[index];
    NSString *sid = old[@"id"] ?: NSUUID.UUID.UUIDString;
    NSDictionary *source = @{@"id": sid, @"name": old[@"name"] ?: url.lastPathComponent,
        @"path": url.path, @"bookmark": bookmark, @"sharedFolder": @YES};
    if (old) raw[index] = source;
    else [raw addObject:source];
    [self saveRawSources:raw];
    if (![old[@"bookmark"] isEqual:bookmark]) [self closeSharedBookmark:old[@"bookmark"]];
    @synchronized (LAExtResolvedURLs()) {
        [LAExtResolvedURLs() removeObjectForKey:sid ?: @""];
    }
    [self invalidateExternalSourceID:sid];
    return nil;
}

+ (NSInteger)consumePendingExternalFolders {
    LAStore *store = [LAStore sharedStore];
    if (!store.groupAvailable) return 0;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSInteger added = 0;
    NSMutableArray *failures = [NSMutableArray array];
    NSError *listingError = nil;
    NSArray *files = [fm contentsOfDirectoryAtURL:store.baseURL
        includingPropertiesForKeys:@[] options:0 error:&listingError];
    if (!files) [failures addObject:LAFolderError(@"共享队列不可读", listingError)];
    for (NSURL *file in files) {
        NSString *name = file.lastPathComponent;
        if (![name isEqual:@"pending-external-folders.json"] &&
            !([name hasPrefix:@"pending-folder-"] && [name hasSuffix:@".json"])) continue;
        NSError *error = nil;
        NSData *data = [NSData dataWithContentsOfURL:file options:0 error:&error];
        id batch = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
        if (![batch isKindOfClass:NSArray.class] || ![batch count]) {
            [failures addObject:LAFolderError(@"队列格式错误", error)];
            continue;
        }
        NSMutableArray *remaining = [NSMutableArray array];
        for (id item in batch) {
            NSString *failure = [self acceptSharedFolder:item];
            if (failure) {
                [failures addObject:failure];
                [remaining addObject:item];
            } else added++;
        }
        if (!remaining.count) {
            if (![fm removeItemAtURL:file error:&error])
                [failures addObject:LAFolderError(@"队列清理失败", error)];
        } else if (remaining.count < [batch count]) {
            NSData *rest = [NSJSONSerialization dataWithJSONObject:remaining options:0 error:&error];
            if (![rest writeToURL:file options:NSDataWritingAtomic error:&error])
                [failures addObject:LAFolderError(@"队列更新失败", error)];
        }
    }
    if (added || failures.count) {
        NSString *message = [NSString stringWithFormat:@"已验证 %ld，异常 %lu %@",
            (long)added, (unsigned long)failures.count, failures.firstObject ?: @""];
        [NSUserDefaults.standardUserDefaults setObject:message forKey:@"la_ext_diag"];
        [NSUserDefaults.standardUserDefaults setObject:message forKey:@"la_share_result"];
    }
    return added;
}

+ (NSInteger)recoverImportedExternalFiles {
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *root = [docs stringByAppendingPathComponent:@"ExternalFiles"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:root error:nil];
    if (!entries.count) return 0;
    NSMutableArray *raw = [[self rawSources] mutableCopy];
    NSMutableSet *knownIDs = [NSMutableSet set];
    NSMutableSet *knownPaths = [NSMutableSet set];
    for (NSDictionary *s in raw) {
        if ([s[@"id"] isKindOfClass:NSString.class]) [knownIDs addObject:s[@"id"]];
        if ([s[@"path"] isKindOfClass:NSString.class])
            [knownPaths addObject:[s[@"path"] stringByStandardizingPath]];
    }
    NSInteger added = 0;
    BOOL looseMedia = NO;
    for (NSString *name in entries) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [root stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDir]) continue;
        if (!isDir) {
            if ([self isMediaPath:path]) looseMedia = YES;
            continue;
        }
        if ([knownIDs containsObject:name] ||
            [knownPaths containsObject:[path stringByStandardizingPath]]) continue;
        // Skip empty shells; only recover folders holding media.
        NSArray *inner = [fm contentsOfDirectoryAtPath:path error:nil];
        BOOL hasMedia = NO;
        for (NSString *f in inner)
            if ([self isMediaPath:f]) { hasMedia = YES; break; }
        if (!hasMedia && !inner.count) continue;
        BOOL uuidLike = name.length == 36 &&
            [name characterAtIndex:8] == '-';
        [raw addObject:@{@"id": name,
                         @"name": uuidLike ? @"已导入文件" : name,
                         @"path": path}];
        [knownIDs addObject:name];
        added++;
    }
    // Media copied loose into ExternalFiles root (no subfolder).
    if (looseMedia &&
        ![knownPaths containsObject:[root stringByStandardizingPath]]) {
        [raw addObject:@{@"id": @"externalfiles-root",
                         @"name": @"已导入文件",
                         @"path": root}];
        added++;
    }
    if (added) {
        [self saveRawSources:raw];
        [[NSUserDefaults standardUserDefaults]
            setObject:[NSString stringWithFormat:@"已恢复 %ld 个导入文件夹",
                       (long)added] forKey:@"la_ext_diag"];
    }
    return added;
}

+ (NSString *)sharedFolderReport {
    if (![LAStore sharedStore].groupAvailable) return @"共享容器不可用，请检查主 App 和扩展的 App Group 签名。";
    NSMutableArray *lines = [NSMutableArray array];
    NSString *result = [NSUserDefaults.standardUserDefaults stringForKey:@"la_share_result"];
    if (result) [lines addObject:[@"上次接收：" stringByAppendingString:result]];
    for (NSDictionary *source in [self rawSources]) {
        if (![source[@"sharedFolder"] boolValue]) continue;
        NSString *problem = nil;
        NSURL *url = [self openSharedBookmark:source[@"bookmark"] problem:&problem];
        [lines addObject:[NSString stringWithFormat:@"%@ · %@", source[@"name"],
            url ? @"书签可解析，目录可读" : problem]];
    }
    return [lines componentsJoinedByString:@"\n"];
}


// v3.96: bookmark creation chain. Security-scope bit first
// (raw value; the named constant is macOS-only in headers),
// then plain, then minimal -- first success wins, so a scoped
// grant is preserved whichever form this OS accepts.
static NSData *LAMakeBookmark(NSURL *url) {
    for (NSNumber *opt in @[@(1 << 11), @0,
                            @(NSURLBookmarkCreationMinimalBookmark)]) {
        NSData *bm = [url bookmarkDataWithOptions:opt.unsignedIntegerValue
                      includingResourceValuesForKeys:nil
                                       relativeToURL:nil error:nil];
        if (bm.length) return bm;
    }
    return nil;
}
+ (NSString *)addExternalSourceAtURL:(NSURL *)url {
    return [self addExternalSourceAtURL:url error:nil];
}
+ (NSString *)addExternalSourceAtURL:(NSURL *)url error:(NSError **)error {
    if (!url) {
        if (error) *error = [NSError errorWithDomain:@"LocalAlbum" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"没有选中文件夹"}];
        return nil;
    }
    // v2.26: Files provider folders (another app's container)
    // only become readable inside the security scope, and the
    // scope must stay open for the session. Bookmark creation
    // can fail for provider roots; that must not make the tap
    // a no-op -- persist the path as fallback and still add.
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSNumber *isDir = nil;
    [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
    // v3.95: full bookmark first -- a minimal bookmark can
    // resolve after relaunch without carrying the security
    // scope grant, leaving the folder listed but unreadable
    // (count zero). Minimal stays as the fallback.
    NSData *bm = LAMakeBookmark(url);
    NSMutableArray *raw = [[self rawSources] mutableCopy];
    // v3.95: re-adding an already-listed folder must refresh its
    // bookmark and drop the cached scan. The old early return
    // kept a stale bookmark / cached 0-count forever, so the
    // folder showed in the sidebar with count zero and
    // re-adding it (the natural fix attempt) changed nothing.
    // Compare symlink-normalized paths too (/var vs
    // /private/var spellings of the same folder).
    NSString *normPicked = [url.path stringByResolvingSymlinksInPath];
    for (NSUInteger i = 0; i < raw.count; i++) {
        NSDictionary *existing = raw[i];
        NSString *ep = existing[@"path"];
        if (![ep isEqualToString:url.path] &&
            ![[ep stringByResolvingSymlinksInPath]
                isEqualToString:normPicked]) continue;
        NSMutableDictionary *e = [existing mutableCopy];
        if (bm) e[@"bookmark"] = bm;
        e[@"path"] = url.path ?: ep;
        raw[i] = e;
        [self saveRawSources:raw];
        @synchronized (LAExtResolvedURLs()) {
            [LAExtResolvedURLs() removeObjectForKey:existing[@"id"] ?: @""];
        }
        [self invalidateExternalSourceID:existing[@"id"]];
        [self resolveSourceID:existing[@"id"]]; // reopen scope
        (void)scoped; // keep picker scope open for the session
        return existing[@"id"];
    }
    NSString *sid = [NSUUID UUID].UUIDString;
    NSMutableDictionary *entry = [@{
        @"id": sid,
        @"name": url.lastPathComponent.length ? url.lastPathComponent : @"文件夹",
        @"path": url.path ?: @"",
    } mutableCopy];
    if (bm) entry[@"bookmark"] = bm;
    [raw addObject:entry];
    [self saveRawSources:raw];
    // Keep scope open (resolveSourceID caches the accessed URL);
    // do not stopAccessing here or provider files vanish.
    (void)scoped;
    [self resolveSourceID:sid];
    @synchronized (LACache()) {
        [LACache() removeObjectForKey:[@"ext:" stringByAppendingString:sid]];
        [LACache() removeObjectForKey:[@"extcount:" stringByAppendingString:sid]];
    }
    return sid;
}
+ (NSString *)addExternalFilesSourceWithURLs:(NSArray<NSURL *> *)urls
                                        name:(NSString *)name {
    if (!urls.count) return nil;
    NSString *sid = [NSUUID UUID].UUIDString;
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [[docs stringByAppendingPathComponent:@"ExternalFiles"]
        stringByAppendingPathComponent:sid];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                        attributes:nil error:nil]) return nil;
    NSInteger copied = 0;
    for (NSURL *url in urls) {
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSString *base = url.lastPathComponent.length
            ? url.lastPathComponent : @"文件";
        NSString *dest = [dir stringByAppendingPathComponent:base];
        NSInteger n = 2;
        while ([fm fileExistsAtPath:dest]) {
            NSString *stem = base.stringByDeletingPathExtension;
            NSString *ext = base.pathExtension;
            NSString *renamed = ext.length
                ? [NSString stringWithFormat:@"%@ %ld.%@", stem, (long)n, ext]
                : [NSString stringWithFormat:@"%@ %ld", stem, (long)n];
            dest = [dir stringByAppendingPathComponent:renamed];
            n++;
        }
        if ([fm copyItemAtPath:url.path toPath:dest error:nil]) copied++;
        if (scoped) [url stopAccessingSecurityScopedResource];
    }
    if (!copied) {
        [fm removeItemAtPath:dir error:nil];
        return nil;
    }
    NSMutableArray *raw = [[self rawSources] mutableCopy];
    [raw addObject:@{@"id": sid,
                     @"name": name.length ? name : @"外部文件",
                     @"path": dir}];
    [self saveRawSources:raw];
    @synchronized (LACache()) {
        [LACache() removeObjectForKey:[@"ext:" stringByAppendingString:sid]];
        [LACache() removeObjectForKey:[@"extcount:" stringByAppendingString:sid]];
    }
    return sid;
}
+ (BOOL)reauthorizeExternalSourceID:(NSString *)sourceID
                              atURL:(NSURL *)url {
    if (!url) return NO;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *bm = LAMakeBookmark(url);
    NSMutableArray *raw = [[self rawSources] mutableCopy];
    BOOL found = NO;
    for (NSUInteger i = 0; i < raw.count; i++) {
        if ([raw[i][@"id"] isEqualToString:sourceID]) {
            NSMutableDictionary *e = [raw[i] mutableCopy];
            if (bm) e[@"bookmark"] = bm;
            e[@"path"] = url.path ?: e[@"path"];
            raw[i] = e; found = YES; break;
        }
    }
    if (found) {
        [self saveRawSources:raw];
        @synchronized (LAExtResolvedURLs()) {
            [LAExtResolvedURLs() removeObjectForKey:sourceID ?: @""];
        }
        [self invalidateExternalSourceID:sourceID];
        [self resolveSourceID:sourceID]; // keep scope open
    } else if (scoped) [url stopAccessingSecurityScopedResource];
    return found;
}
+ (void)renameExternalSourceID:(NSString *)sourceID name:(NSString *)name {
    if (!name.length) return;
    NSMutableArray *raw = [NSMutableArray array];
    for (NSDictionary *s in [self rawSources]) {
        if ([s[@"id"] isEqualToString:sourceID]) {
            NSMutableDictionary *e = [s mutableCopy];
            e[@"name"] = name;
            [raw addObject:e];
        } else [raw addObject:s];
    }
    [self saveRawSources:raw];
}
+ (void)invalidateExternalSourceID:(NSString *)sourceID {
    NSString *prefix = [@"ext:" stringByAppendingString:sourceID ?: @""];
    @synchronized (LACache()) {
        for (NSString *k in [LACache().allKeys copy])
            if ([k hasPrefix:prefix]) [LACache() removeObjectForKey:k];
        [LACache() removeObjectForKey:
            [@"extcount:" stringByAppendingString:sourceID ?: @""]];
        [LACache() removeObjectForKey:
            [@"extall:" stringByAppendingString:sourceID ?: @""]];
    }
    // v3.99: clearing the scan stamp forces the next refresh
    // to really rescan (manual 刷新 / add / reauthorize /
    // mutation paths all come through here). The disk index
    // stays: it seeds dimensions and instant display while
    // the rescan runs, and a root mismatch ignores it.
    @synchronized (LAExtLastScan()) {
        [LAExtLastScan() removeObjectForKey:sourceID ?: @""];
    }
}
+ (NSString *)externalRootPathForSourceID:(NSString *)sourceID {
    return [self resolveSourceID:sourceID].path ?: @"";
}
+ (void)removeExternalSourceID:(NSString *)sourceID {
    // v4.48: removing the folder （取消访问） also clears its
    // generated caches -- autoplay previews and static
    // ExternalThumbs -- gathered before invalidation drops the
    // in-memory items. Sources: cached grid items (root +
    // subpaths + all) and the on-disk index, which between
    // them cover everything a preview/thumb was generated
    // from. The index itself stays: metadata only, and it is
    // what makes re-adding the same folder instant. Original
    // files are never touched.
    {
        NSMutableDictionary<NSString *, NSDictionary *> *byPath =
            [NSMutableDictionary dictionary];
        NSString *prefix = [@"ext:" stringByAppendingString:
            sourceID ?: @""];
        @synchronized (LACache()) {
            for (NSString *k in LACache().allKeys) {
                if (![k hasPrefix:prefix]) continue;
                id v = LACache()[k];
                if (![v isKindOfClass:[NSArray class]]) continue;
                for (NSDictionary *item in v)
                    if ([item[@"externalPath"] length])
                        byPath[item[@"externalPath"]] = item;
            }
        }
        NSString *rootPath = nil;
        for (NSDictionary *s in [self rawSources])
            if ([s[@"id"] isEqualToString:sourceID]) {
                rootPath = s[@"path"];
                break;
            }
        if (!rootPath.length)
            rootPath = [self externalRootPathForSourceID:sourceID];
        NSDictionary *index = LAExtLoadIndex(sourceID, rootPath);
        for (NSDictionary *item in index[@"items"] ?: @[])
            if ([item[@"externalPath"] length] &&
                !byPath[item[@"externalPath"]])
                byPath[item[@"externalPath"]] = item;
        NSArray<NSDictionary *> *items = byPath.allValues;
        [[LAPreviewCache sharedCache] removePreviewsForItems:items];
        [LAStore removeExternalThumbCacheForItems:items];
    }
    [self invalidateExternalSourceID:sourceID];
    @synchronized (LAExtResolvedURLs()) {
        [LAExtResolvedURLs() removeObjectForKey:sourceID ?: @""];
    }
    // v4.00: the root-keyed index stays on disk (like the
    // benchmark cache) so re-adding the same folder is
    // instant; it lives in Caches and the system may purge it.
    NSMutableArray *raw = [NSMutableArray array];
    for (NSDictionary *s in [self rawSources])
        if (![s[@"id"] isEqualToString:sourceID]) [raw addObject:s];
        else if ([s[@"sharedFolder"] boolValue]) [self closeSharedBookmark:s[@"bookmark"]];
    [self saveRawSources:raw];
}
// Resolves the bookmark; caller must stopAccessing when done.
// Returns nil when the folder is gone/inaccessible.
+ (NSURL *)resolveSourceID:(NSString *)sourceID {
    // v3.99: bookmark resolution + raw-source parsing ran on
    // every call, including main-thread sidebar rebuilds.
    // Session cache (non-shared sources only; dropped when
    // the bookmark is replaced or the source removed).
    if (sourceID.length) {
        NSURL *hit = nil;
        @synchronized (LAExtResolvedURLs()) {
            hit = LAExtResolvedURLs()[sourceID];
        }
        if (hit) {
            if ([[NSFileManager defaultManager]
                    fileExistsAtPath:hit.path]) {
                [hit startAccessingSecurityScopedResource];
                return hit;
            }
            @synchronized (LAExtResolvedURLs()) {
                [LAExtResolvedURLs() removeObjectForKey:sourceID];
            }
        }
    }
    for (NSDictionary *s in [self rawSources]) {
        if (![s[@"id"] isEqualToString:sourceID]) continue;
        if ([s[@"sharedFolder"] boolValue]) {
            NSData *bookmark = s[@"bookmark"];
            if (!bookmark.length) return nil;
            NSMutableDictionary *sessions = [self sharedFolderSessions];
            @synchronized (sessions) {
                NSURL *cached = sessions[bookmark][@"url"];
                if (cached) return cached;
            }
            return [self openSharedBookmark:bookmark problem:nil];
        }
        BOOL stale = NO;
        NSError *err = nil;
        NSURL *url = nil;
        if (s[@"bookmark"]) {
            // v3.96: security-scope resolution bit first (raw
            // value), plain as fallback.
            url = [NSURL URLByResolvingBookmarkData:s[@"bookmark"]
                options:(1 << 10)
                relativeToURL:nil bookmarkDataIsStale:&stale error:&err];
            if (!url) {
                err = nil;
                url = [NSURL URLByResolvingBookmarkData:s[@"bookmark"]
                    options:0
                    relativeToURL:nil bookmarkDataIsStale:&stale error:&err];
            }
            if (!url)
                LASetExtDiag(sourceID, [NSString stringWithFormat:
                    @"书签解析失败 %@/%ld %@",
                    err.domain ?: @"?", (long)err.code,
                    err.localizedDescription ?: @""]);
        }
        if (url && stale) {
            [url startAccessingSecurityScopedResource];
            NSData *fresh = LAMakeBookmark(url);
            if (fresh) {
                NSMutableArray *raw = [[self rawSources] mutableCopy];
                for (NSUInteger i = 0; i < raw.count; i++) {
                    if ([raw[i][@"id"] isEqualToString:sourceID]) {
                        NSMutableDictionary *e = [raw[i] mutableCopy];
                        e[@"bookmark"] = fresh;
                        e[@"path"] = url.path ?: e[@"path"];
                        raw[i] = e;
                        [self saveRawSources:raw];
                        break;
                    }
                }
            }
        }
        if (!url && [s[@"path"] length])
            url = [NSURL fileURLWithPath:s[@"path"] isDirectory:YES];
        // v2.97: copied-files sources live in the container; if the
        // stored absolute path went stale, rebuild from source id.
        if (url && ![[NSFileManager defaultManager]
                        fileExistsAtPath:url.path]) {
            NSString *docs = NSSearchPathForDirectoriesInDomains(
                NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            NSString *rebuilt = [[docs
                stringByAppendingPathComponent:@"ExternalFiles"]
                stringByAppendingPathComponent:sourceID];
            if ([[NSFileManager defaultManager] fileExistsAtPath:rebuilt])
                url = [NSURL fileURLWithPath:rebuilt isDirectory:YES];
        }
        if (!url) return nil;
        // v3.07: /var vs /private/var mismatch made sidebar treat
        // "private" as a subfolder. ExternalFiles sources rebuild
        // from the current container (own sandbox, plain URL fine).
        // v3.95: for real external folders do NOT swap the
        // bookmark-resolved URL for a symlink-normalized plain
        // file URL -- the security scope lives on the bookmark
        // URL object, startAccessing on the plain copy returns
        // NO, and the scan enumerates nothing (folder adds fine,
        // count stays zero). Path comparisons elsewhere already
        // normalize both sides as strings.
        {
            NSString *docs = NSSearchPathForDirectoriesInDomains(
                NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            NSString *efRoot = [[docs stringByAppendingPathComponent:@"ExternalFiles"]
                stringByResolvingSymlinksInPath];
            NSString *norm = [url.path stringByResolvingSymlinksInPath];
            NSRange r = [norm rangeOfString:@"/Documents/ExternalFiles/"];
            if (r.location != NSNotFound) {
                NSString *suffix = [norm substringFromIndex:r.location + r.length];
                NSString *rebuilt = suffix.length
                    ? [efRoot stringByAppendingPathComponent:suffix] : efRoot;
                if ([[NSFileManager defaultManager] fileExistsAtPath:rebuilt])
                    url = [NSURL fileURLWithPath:rebuilt isDirectory:YES];
                else if ([norm hasSuffix:@"/Documents/ExternalFiles"])
                    url = [NSURL fileURLWithPath:efRoot isDirectory:YES];
            }
        }
        // Keep the security scope open for the app session so grid
        // thumbnails / viewer can read files by path afterwards.
        static NSMutableDictionary *accessed;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ accessed = [NSMutableDictionary dictionary]; });
        if (accessed[sourceID] &&
            ![[(NSURL *)accessed[sourceID] path] isEqualToString:url.path])
            [accessed removeObjectForKey:sourceID];
        if (!accessed[sourceID]) accessed[sourceID] = url;
        // v3.96: re-assert the scope on every resolve. The old
        // start-once cache could hand back a URL whose grant
        // had been balanced away by a scan's stopAccessing,
        // after which enumeration silently yields nothing.
        // Session-long grant is the design intent (thumbnails
        // and viewer read by path), so never stop here.
        [accessed[sourceID] startAccessingSecurityScopedResource];
        @synchronized (LAExtResolvedURLs()) {
            LAExtResolvedURLs()[sourceID] = accessed[sourceID];
        }
        return accessed[sourceID];
    }
    return nil;
}

+ (BOOL)isMediaPath:(NSString *)path {
    static NSSet *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"heic",
            @"heif", @"heics", @"gif", @"webp", @"bmp", @"tiff", @"tif",
            @"dng", @"avif", @"jfif", @"mov", @"mp4", @"m4v", @"avi",
            @"mkv", @"webm", @"mts", @"m2ts", @"ts", @"3gp"]];
    });
    return [exts containsObject:path.pathExtension.lowercaseString];
}
+ (BOOL)isVideoPath:(NSString *)path {
    static NSSet *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"avi",
            @"mkv", @"webm", @"mts", @"m2ts", @"ts", @"3gp"]];
    });
    return [exts containsObject:path.pathExtension.lowercaseString];
}
// v3.69: external items carried width/height 0, so every tile
// laid out 1:1 -- waterfall looked identical to grid (and grid
// itself was square). Probe real dimensions during the
// background scan (header-only ImageIO for stills, track size
// for video), cached by path+size+mtime so rescans are free.
+ (void)probeExternalURL:(NSURL *)url video:(BOOL)video
                    size:(NSNumber *)size date:(NSDate *)date
                   width:(CGFloat *)outW height:(CGFloat *)outH
                duration:(double *)outDur {
    *outW = 0; *outH = 0; *outDur = 0;
    static NSCache<NSString *, NSArray<NSNumber *> *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init]; cache.countLimit = 8000;
    });
    NSString *key = [NSString stringWithFormat:@"%@|%lld|%.0f",
        url.path, size.longLongValue, date.timeIntervalSince1970];
    NSArray<NSNumber *> *hit = [cache objectForKey:key];
    if (hit) {
        *outW = hit[0].doubleValue; *outH = hit[1].doubleValue;
        *outDur = hit[2].doubleValue;
        return;
    }
    @try {
        if (video) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url
                                                    options:nil];
            AVAssetTrack *track =
                [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
            if (track) {
                CGSize s = CGSizeApplyAffineTransform(
                    track.naturalSize, track.preferredTransform);
                *outW = fabs(s.width); *outH = fabs(s.height);
            }
            double d = CMTimeGetSeconds(asset.duration);
            if (isfinite(d) && d > 0) *outDur = d;
        } else {
            CGImageSourceRef src = CGImageSourceCreateWithURL(
                (__bridge CFURLRef)url, NULL);
            if (src) {
                NSDictionary *props = (__bridge_transfer NSDictionary *)
                    CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
                double w = [props[(id)kCGImagePropertyPixelWidth]
                               doubleValue];
                double h = [props[(id)kCGImagePropertyPixelHeight]
                               doubleValue];
                NSInteger ori = [props[(id)kCGImagePropertyOrientation]
                                    integerValue];
                if (ori >= 5 && ori <= 8) { double t = w; w = h; h = t; }
                *outW = w; *outH = h;
                CFRelease(src);
            }
        }
    } @catch (__unused NSException *e) {}
    if (*outW > 0 && *outH > 0)
        [cache setObject:@[@(*outW), @(*outH), @(*outDur)] forKey:key];
}


+ (void)resolveInfoForItem:(NSDictionary *)item
                completion:(void (^)(NSString *, long long))completion {
    static NSCache<NSString *, NSDictionary *> *cache;
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init]; cache.countLimit = 4000;
        queue = dispatch_queue_create("la.info.resolve",
                                      DISPATCH_QUEUE_SERIAL);
    });
    NSString *key = item[@"id"] ?: @"";
    NSDictionary *hit = [cache objectForKey:key];
    if (hit) { completion(hit[@"name"], [hit[@"size"] longLongValue]); return; }
    NSString *knownName = item[@"originalName"];
    long long knownSize = [item[@"fileSize"] longLongValue];
    if (knownName.length && knownSize > 0) {
        [cache setObject:@{@"name": knownName, @"size": @(knownSize)}
                  forKey:key];
        completion(knownName, knownSize); return;
    }
    dispatch_async(queue, ^{
        NSString *name = knownName.length ? knownName : nil;
        long long size = knownSize;
        NSString *source = item[@"source"];
        if ([source isEqualToString:@"system"]) {
            PHFetchResult<PHAsset *> *r =
                [PHAsset fetchAssetsWithLocalIdentifiers:@[key] options:nil];
            PHAsset *a = r.firstObject;
            if (a) {
                NSArray<PHAssetResource *> *res =
                    [PHAssetResource assetResourcesForAsset:a];
                PHAssetResource *primary = res.firstObject;
                for (PHAssetResource *x in res)
                    if (x.type == PHAssetResourceTypePhoto ||
                        x.type == PHAssetResourceTypeVideo ||
                        x.type == PHAssetResourceTypeFullSizePhoto ||
                        x.type == PHAssetResourceTypeFullSizeVideo) {
                        primary = x; break;
                    }
                if (primary.originalFilename.length)
                    name = primary.originalFilename;
                @try {
                    NSNumber *n = [primary valueForKey:@"fileSize"];
                    if (n) size = n.longLongValue;
                } @catch (__unused NSException *e) {}
            }
        } else {
            NSString *path = item[@"externalPath"];
            if (!path.length && [source isEqualToString:@"external"])
                path = key;
            if (path.length) {
                [self ensureExternalAccessForPath:path];
                NSDictionary *attrs = [[NSFileManager defaultManager]
                    attributesOfItemAtPath:path error:nil];
                if (attrs) size = [attrs[NSFileSize] longLongValue];
                if (!name.length) name = path.lastPathComponent;
            }
        }
        if (name.length || size > 0)
            [cache setObject:@{@"name": name ?: @"", @"size": @(size)}
                      forKey:key];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(name, size);
        });
    });
}

+ (NSSet<NSString *> *)externalPathSetForKey:(NSString *)key {
    NSArray *raw = [[NSUserDefaults standardUserDefaults]
        arrayForKey:key];
    return [raw isKindOfClass:[NSArray class]]
        ? [NSSet setWithArray:raw] : [NSSet set];
}
+ (void)setExternalPaths:(NSArray<NSString *> *)paths
                     key:(NSString *)key on:(BOOL)on {
    NSMutableSet *set = [[self externalPathSetForKey:key] mutableCopy];
    for (NSString *p in paths) {
        if (!p.length) continue;
        if (on) [set addObject:p]; else [set removeObject:p];
    }
    [[NSUserDefaults standardUserDefaults]
        setObject:set.allObjects forKey:key];
}
+ (void)setExternalPaths:(NSArray<NSString *> *)paths favorite:(BOOL)favorite {
    [self setExternalPaths:paths key:@"la_external_favorites" on:favorite];
}
+ (void)setExternalPaths:(NSArray<NSString *> *)paths hidden:(BOOL)hidden {
    [self setExternalPaths:paths key:@"la_external_hidden" on:hidden];
}
+ (NSUInteger)externalHiddenCountForSourceID:(NSString *)sourceID {
    // v3.99: sidebar rebuild calls this per source on the
    // main thread; with nothing hidden (the common case) it
    // must not resolve bookmarks or stat anything.
    NSSet *hidden = [self externalPathSetForKey:@"la_external_hidden"];
    if (!hidden.count) return 0;
    NSString *root = [[self resolveSourceID:sourceID].path
        stringByResolvingSymlinksInPath];
    if (!root.length) return 0;
    NSUInteger n = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in hidden) {
        NSString *norm = [p stringByResolvingSymlinksInPath];
        if ([norm hasPrefix:root] && [fm fileExistsAtPath:p]) n++;
    }
    return n;
}

// v3.97: manual recursive walk. A source whose root holds only
// subfolders showed count zero / empty grid on device while a
// flat folder worked: NSDirectoryEnumerator descent into
// file-provider subdirectories can silently yield nothing past
// the top level (error handler continues, subtree skipped).
// Listing each directory explicitly and descending ourselves
// does not depend on enumerator descent; per-directory errors
// are counted, not fatal, and visited resolved paths stop
// symlink loops.
+ (NSArray<NSURL *> *)collectExternalFileURLsAtRoot:(NSURL *)root
    total:(NSUInteger *)outTotal dirs:(NSUInteger *)outDirs
    errors:(NSUInteger *)outErrors firstError:(NSString **)outFirst
    onBatch:(void (^)(NSArray<NSURL *> *files, NSString *dirPath,
                      double dirMtime))onBatch {
    // v4.00 streaming + minimal enumeration. v3.99 still gated
    // first display on the WHOLE tree being listed, prefetched
    // the iCloud downloading status per entry (a daemon query
    // per file through the provider) and resolved symlinks per
    // directory. Now: each finished directory is handed to
    // onBatch immediately (root first), keys are only
    // isDirectory / mtime / size, and the visited set uses
    // normalized path strings. Listing stays parallel (4-way;
    // 8-way made single-threaded provider extensions queue
    // against themselves).
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    NSLock *lock = [[NSLock alloc] init];
    __block NSUInteger total = 0, dirs = 0, errors = 0;
    __block NSString *first = nil;
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 4;
    queue.qualityOfService = NSQualityOfServiceUserInitiated;
    NSArray *keys = @[NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey,
                      NSURLContentModificationDateKey, NSURLFileSizeKey];
    NSCondition *done = [[NSCondition alloc] init];
    __block NSInteger pending = 0;
    __block void (^enqueueDir)(NSURL *);
    void (^listDir)(NSURL *) = ^(NSURL *dir) {
        NSString *norm = LAExtNormPath(dir.path);
        [lock lock];
        BOOL fresh = ![visited containsObject:norm];
        if (fresh) [visited addObject:norm];
        [lock unlock];
        if (!fresh) return;
        NSError *err = nil;
        NSArray<NSURL *> *entries =
            [[NSFileManager defaultManager]
                contentsOfDirectoryAtURL:dir
              includingPropertiesForKeys:keys
                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                   error:&err];
        if (!entries) {
            [lock lock];
            errors++;
            if (!first && err)
                first = [NSString stringWithFormat:@"%@/%ld %@",
                    err.domain ?: @"?", (long)err.code,
                    err.localizedDescription ?: @""];
            [lock unlock];
            return;
        }
        NSMutableArray<NSURL *> *foundFiles = [NSMutableArray array];
        NSMutableArray<NSURL *> *foundDirs = [NSMutableArray array];
        for (NSURL *url in entries) {
            NSNumber *isDir = nil;
            [url getResourceValue:&isDir
                forKey:NSURLIsDirectoryKey error:nil];
            BOOL dirEntry = isDir.boolValue;
            if (!dirEntry) {
                NSNumber *isLink = nil;
                [url getResourceValue:&isLink
                    forKey:NSURLIsSymbolicLinkKey error:nil];
                if (isLink.boolValue) {
                    BOOL d = NO;
                    if ([[NSFileManager defaultManager]
                            fileExistsAtPath:url.path isDirectory:&d])
                        dirEntry = d;
                }
            }
            if (dirEntry) [foundDirs addObject:url];
            else [foundFiles addObject:url];
        }
        [lock lock];
        total += entries.count;
        dirs += foundDirs.count;
        [files addObjectsFromArray:foundFiles];
        [lock unlock];
        if (onBatch && foundFiles.count) {
            NSDate *dm = nil;
            [dir getResourceValue:&dm
                forKey:NSURLContentModificationDateKey error:nil];
            onBatch(foundFiles, dir.path,
                    dm ? dm.timeIntervalSince1970 : 0);
        } else if (onBatch) {
            NSDate *dm = nil;
            [dir getResourceValue:&dm
                forKey:NSURLContentModificationDateKey error:nil];
            onBatch(@[], dir.path, dm ? dm.timeIntervalSince1970 : 0);
        }
        for (NSURL *sub in foundDirs) enqueueDir(sub);
    };
    enqueueDir = ^(NSURL *dir) {
        [done lock]; pending++; [done unlock];
        [queue addOperationWithBlock:^{
            listDir(dir);
            [done lock];
            if (--pending == 0) [done signal];
            [done unlock];
        }];
    };
    // Root listed synchronously on the caller's (background)
    // thread so its media is the first batch on screen; the
    // subtree streams in behind it.
    __block BOOL rootListed = NO;
    {
        // enqueueDir is used inside listDir for subdirs; list
        // root directly, subdirs go to the parallel queue.
        listDir(root);
        rootListed = YES;
    }
    (void)rootListed;
    [done lock];
    while (pending > 0) [done wait];
    [done unlock];
    if (outTotal) *outTotal = total;
    if (outDirs) *outDirs = dirs;
    if (outErrors) *outErrors = errors;
    if (outFirst) *outFirst = first;
    return files;
}
+ (NSArray<NSURL *> *)collectExternalFileURLsAtRoot:(NSURL *)root
    total:(NSUInteger *)outTotal dirs:(NSUInteger *)outDirs
    errors:(NSUInteger *)outErrors firstError:(NSString **)outFirst {
    return [self collectExternalFileURLsAtRoot:root total:outTotal
        dirs:outDirs errors:outErrors firstError:outFirst onBatch:nil];
}

+ (NSString *)canonicalExternalPath:(NSString *)path {
    if (!path.length) return @"";
    NSString *r = [path stringByResolvingSymlinksInPath];
    if ([r hasPrefix:@"/private/"]) r = [r substringFromIndex:8];
    while (r.length > 1 && [r hasSuffix:@"/"])
        r = [r substringToIndex:r.length - 1];
    return r;
}
// v3.98: a subfolder scope is a filter over the root scan, not
// a second scan of a reconstructed child path. The root scan
// already enumerated every nested file (device diag: 枚举5188
// 媒体4377 显示4377), yet tapping a subfolder row showed an
// empty grid: the child-path rescan queued behind full root
// scans and its path spelling could diverge from the scanned
// paths. Filtering by relative path components is instant,
// consistent with the root count, and works at any nesting
// depth (subpath may itself be "A/B/C").
+ (NSArray<NSDictionary *> *)filterExternalItems:(NSArray<NSDictionary *> *)items
                                        rootPath:(NSString *)rootPath
                                         subpath:(NSString *)subpath {
    if (!subpath.length) return items;
    // v3.99: item paths come from enumerating under rootPath,
    // so a plain prefix strip matches nearly always. The old
    // per-item stringByResolvingSymlinksInPath (a filesystem
    // walk per item, on the main thread via cachedItems) was
    // a visible stall at thousands of items. Canonical
    // comparison stays as the rare fallback for /var vs
    // /private/var spellings.
    NSString *root = rootPath ?: @"";
    while (root.length > 1 && [root hasSuffix:@"/"])
        root = [root substringToIndex:root.length - 1];
    NSMutableArray<NSString *> *prefixes = [NSMutableArray array];
    if (root.length) {
        [prefixes addObject:[root stringByAppendingString:@"/"]];
        if ([root hasPrefix:@"/private/"])
            [prefixes addObject:[[root substringFromIndex:8]
                stringByAppendingString:@"/"]];
        else
            [prefixes addObject:[@"/private" stringByAppendingString:
                [root stringByAppendingString:@"/"]]];
    }
    NSString *canonRoot = nil;
    NSArray<NSString *> *subComps = subpath.pathComponents;
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *item in items) {
        NSString *path = item[@"externalPath"] ?: @"";
        NSString *rel = nil;
        for (NSString *prefix in prefixes)
            if ([path hasPrefix:prefix]) {
                rel = [path substringFromIndex:prefix.length];
                break;
            }
        if (!rel) {
            if (!canonRoot)
                canonRoot = [self canonicalExternalPath:rootPath];
            NSString *canon = [self canonicalExternalPath:path];
            NSString *prefix = [canonRoot stringByAppendingString:@"/"];
            if (!canonRoot.length || ![canon hasPrefix:prefix])
                continue;
            rel = [canon substringFromIndex:prefix.length];
        }
        NSArray<NSString *> *relComps = rel.pathComponents;
        if (relComps.count <= subComps.count) continue;
        BOOL match = YES;
        for (NSUInteger i = 0; i < subComps.count; i++)
            if (![relComps[i] isEqualToString:subComps[i]]) {
                match = NO; break;
            }
        if (match) [out addObject:item];
    }
    return out;
}
// v3.99: all items for a source from the persistent index,
// overlay flags re-applied. nil when no usable index (absent,
// or written for a different root after reauthorize).
+ (NSArray<NSDictionary *> *)externalAllItemsFromIndexForSourceID:(NSString *)sourceID
                                                         rootPath:(NSString *)rootPath {
    NSDictionary *index = LAExtLoadIndex(sourceID, rootPath);
    if (!index) return nil;
    NSString *indexRoot = index[@"root"];
    if (rootPath.length && indexRoot.length &&
        ![[self canonicalExternalPath:indexRoot]
            isEqualToString:[self canonicalExternalPath:rootPath]])
        return nil;
    NSSet *favPaths = [self externalPathSetForKey:@"la_external_favorites"];
    NSSet *hiddenPaths = [self externalPathSetForKey:@"la_external_hidden"];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:
        [index[@"items"] count]];
    for (NSDictionary *item in index[@"items"]) {
        if (![item isKindOfClass:[NSDictionary class]] ||
            ![item[@"externalPath"] length]) continue;
        BOOL fav = [favPaths containsObject:item[@"externalPath"]];
        BOOL hid = [hiddenPaths containsObject:item[@"externalPath"]];
        if (fav == [item[@"favorite"] boolValue] &&
            hid == [item[@"hidden"] boolValue]) {
            [out addObject:item];
        } else {
            NSMutableDictionary *m = [item mutableCopy];
            m[@"favorite"] = @(fav);
            m[@"hidden"] = @(hid);
            [out addObject:m];
        }
    }
    return out;
}
+ (NSArray<NSDictionary *> *)externalVisibleItems:(NSArray<NSDictionary *> *)all {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:all.count];
    for (NSDictionary *item in all)
        if (![item[@"hidden"] boolValue]) [out addObject:item];
    return out;
}
+ (void)cacheExternalAllItems:(NSArray<NSDictionary *> *)all
                    sourceID:(NSString *)sourceID {
    NSArray *visible = [self externalVisibleItems:all];
    @synchronized (LACache()) {
        LACache()[[@"extall:" stringByAppendingString:sourceID ?: @""]] = all;
        LACache()[[@"ext:" stringByAppendingString:sourceID ?: @""]] = visible;
        LACache()[[@"extcount:" stringByAppendingString:sourceID ?: @""]] =
            @(visible.count);
    }
}

// v3.99 two-phase scan. Phase 1 is enumeration only (parallel
// directory listing, dimensions seeded from the index) and
// is handed to `early` for immediate display; phase 2 probes
// missing dimensions/durations in parallel and the returned
// array carries them. When nothing needs probing the early
// array IS the returned array (same object), so callers can
// skip a duplicate delivery. Returns ALL items (hidden
// included); filtering is the caller's job.
+ (NSArray<NSDictionary *> *)scanExternalSourceID:(NSString *)sourceID
    early:(void (^)(NSArray<NSDictionary *> *allItems))early {
    // v4.00 best-route external read (benchmark = lazy +
    // disk cache; we were full-tree + full-probe):
    //  - streaming: each listed directory's media goes on
    //    screen as a batch (root first, then throttled);
    //  - minimal enumeration: no per-file iCloud status, no
    //    startDownloading, no symlink resolving;
    //  - NO full probe: dimensions/durations seed from the
    //    index and only the visible window probes afterwards
    //    (probeExternalVisibleItems:), yielding IO to thumbs;
    //  - incremental: directories whose mtime matches the
    //    index reuse their indexed items wholesale;
    //  - timing in the diagnostic line (首显/枚举/总 ms).
    double t0 = [NSDate date].timeIntervalSince1970;
    NSURL *root = [self resolveSourceID:sourceID];
    if (!root) {
        LASetExtDiag(sourceID, @"书签无法解析（来源不存在或授权失效）");
        return @[];
    }
    NSURL *scopedRoot = root;
    BOOL scoped = [scopedRoot startAccessingSecurityScopedResource];
    NSSet *favPaths = [self externalPathSetForKey:@"la_external_favorites"];
    NSSet *hiddenPaths = [self externalPathSetForKey:@"la_external_hidden"];
    NSDictionary *index = LAExtLoadIndex(sourceID, scopedRoot.path);
    NSDictionary *indexDirs = [index[@"dirs"] isKindOfClass:
        [NSDictionary class]] ? index[@"dirs"] : @{};
    NSMutableDictionary<NSString *, NSDictionary *> *seed =
        [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray *> *seedByDir =
        [NSMutableDictionary dictionary];
    for (NSDictionary *item in
         [self externalAllItemsFromIndexForSourceID:sourceID
                                         rootPath:scopedRoot.path] ?: @[]) {
        NSString *path = item[@"externalPath"];
        if (!path.length) continue;
        seed[path] = item;
        NSString *parent = [path stringByDeletingLastPathComponent];
        NSMutableArray *bucket = seedByDir[parent];
        if (!bucket) { bucket = [NSMutableArray array];
                       seedByDir[parent] = bucket; }
        [bucket addObject:item];
    }
    __block NSUInteger diagTotal = 0, diagDirs = 0, diagMedia = 0,
        diagHidden = 0, diagErrors = 0, diagReused = 0;
    __block NSString *diagFirstError = nil;
    NSMutableDictionary<NSString *, NSNumber *> *diagExts =
        [NSMutableDictionary dictionary];
    NSMutableArray *items = [NSMutableArray array];
    NSMutableSet<NSString *> *lowerPaths = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSNumber *> *dirMtimes =
        [NSMutableDictionary dictionary];
    NSLock *lock = [[NSLock alloc] init];
    __block double firstMs = -1, lastEarlyAt = 0;
    __block NSArray *lastEarly = nil;
    void (^deliverEarly)(BOOL) = ^(BOOL force) {
        if (!early) return;
        double now = [NSDate date].timeIntervalSince1970;
        NSArray *snapshot = nil;
        [lock lock];
        // v4.98: first batch immediately, then at most one
        // intermediate delivery per second. Every delivery
        // reloads the grid/sidebar on the main thread, so
        // 0.4s snapshots made counts creep and scroll stutter
        // while enumeration itself was already parallel.
        BOOL due = force || firstMs < 0 || now - lastEarlyAt >= 1.0;
        if (due && items.count) {
            snapshot = [items copy];
            lastEarlyAt = now;
            if (firstMs < 0) firstMs = (now - t0) * 1000;
        }
        [lock unlock];
        if (!snapshot) return;
        NSArray *sorted = [snapshot sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                double ta = [a[@"createdAt"] doubleValue];
                double tb = [b[@"createdAt"] doubleValue];
                if (ta != tb)
                    return ta < tb ? NSOrderedAscending
                                   : NSOrderedDescending;
                return [a[@"externalPath"]
                    compare:b[@"externalPath"]];
            }];
        [lock lock]; lastEarly = sorted; [lock unlock];
        early(sorted);
    };
    [self collectExternalFileURLsAtRoot:root total:&diagTotal
        dirs:&diagDirs errors:&diagErrors firstError:&diagFirstError
        onBatch:^(NSArray<NSURL *> *files, NSString *dirPath,
                  double dirMtime) {
        [lock lock];
        if (dirPath.length) dirMtimes[dirPath] = @(dirMtime);
        [lock unlock];
        // Incremental: unchanged directory -> indexed items
        // as-is (overlay flags refreshed), no per-file reads.
        NSNumber *knownMtime = indexDirs[dirPath];
        NSArray *reused = nil;
        if (knownMtime && dirMtime > 0 &&
            fabs(knownMtime.doubleValue - dirMtime) < 1.0)
            reused = seedByDir[dirPath];
        if (reused.count) {
            NSMutableArray *batch = [NSMutableArray array];
            for (NSDictionary *item in reused) {
                NSString *path = item[@"externalPath"];
                BOOL fav = [favPaths containsObject:path];
                BOOL hid = [hiddenPaths containsObject:path];
                if (fav == [item[@"favorite"] boolValue] &&
                    hid == [item[@"hidden"] boolValue]) {
                    [batch addObject:item];
                } else {
                    NSMutableDictionary *m = [item mutableCopy];
                    m[@"favorite"] = @(fav); m[@"hidden"] = @(hid);
                    [batch addObject:m];
                }
            }
            [lock lock];
            diagMedia += batch.count;
            diagReused += batch.count;
            for (NSDictionary *item in batch) {
                if ([item[@"hidden"] boolValue]) diagHidden++;
                [lowerPaths addObject:
                    [item[@"externalPath"] lowercaseString]];
            }
            [items addObjectsFromArray:batch];
            [lock unlock];
            deliverEarly(NO);
            return;
        }
        NSMutableArray *batch = [NSMutableArray array];
        for (NSURL *url in files) {
            [lock lock];
            [lowerPaths addObject:url.path.lowercaseString];
            [lock unlock];
            if (![self isMediaPath:url.path]) {
                NSString *ext = url.pathExtension.lowercaseString;
                if (ext.length) {
                    [lock lock];
                    if (diagExts.count < 8 || diagExts[ext])
                        diagExts[ext] =
                            @(diagExts[ext].unsignedIntegerValue + 1);
                    [lock unlock];
                }
                continue;
            }
            BOOL isHidden = [hiddenPaths containsObject:url.path];
            NSNumber *size = nil;
            NSDate *date = nil;
            [url getResourceValue:&size forKey:NSURLFileSizeKey
                            error:nil];
            [url getResourceValue:&date
                forKey:NSURLContentModificationDateKey error:nil];
            BOOL video = [self isVideoPath:url.path];
            NSString *kind = video ? @"video"
                : ([url.pathExtension.lowercaseString
                       isEqualToString:@"gif"] ? @"gif" : @"image");
            CGFloat w = 0, h = 0;
            double duration = 0;
            NSDictionary *seeded = seed[url.path];
            if (seeded &&
                fabs([seeded[@"createdAt"] doubleValue] -
                     date.timeIntervalSince1970) < 1.0) {
                w = [seeded[@"width"] doubleValue];
                h = [seeded[@"height"] doubleValue];
                duration = [seeded[@"duration"] doubleValue];
                if (!size.longLongValue)
                    size = seeded[@"fileSize"];
            }
            NSMutableDictionary *item = [@{
                @"id": url.path, @"externalPath": url.path,
                @"source": @"external", @"kind": kind,
                @"width": @(w), @"height": @(h),
                @"duration": @(isfinite(duration) ? duration : 0),
                @"fileSize": size ?: @0,
                @"originalName": url.lastPathComponent,
                @"favorite": @([favPaths containsObject:url.path]),
                @"hidden": @(isHidden),
                @"createdAt": @(date.timeIntervalSince1970),
            } mutableCopy];
            if ([kind isEqualToString:@"image"] && seeded)
                item[@"liveSibling"] = seeded[@"liveSibling"] ?: @NO;
            [batch addObject:item];
            [lock lock];
            diagMedia++;
            if (isHidden) diagHidden++;
            [lock unlock];
        }
        if (batch.count) {
            [lock lock];
            [items addObjectsFromArray:batch];
            [lock unlock];
            deliverEarly(NO);
        }
    }];
    double enumMs = ([NSDate date].timeIntervalSince1970 - t0) * 1000;
    // Final pass: Live sibling from the full enumerated set.
    NSMutableArray *finalMut = [NSMutableArray arrayWithCapacity:items.count];
    for (NSDictionary *item in items) {
        if ([item[@"kind"] isEqualToString:@"image"]) {
            NSString *base = [item[@"externalPath"]
                stringByDeletingPathExtension].lowercaseString;
            BOOL live = [lowerPaths containsObject:
                [base stringByAppendingPathExtension:@"mov"]];
            if (live != [item[@"liveSibling"] boolValue]) {
                NSMutableDictionary *m = [item mutableCopy];
                m[@"liveSibling"] = @(live);
                [finalMut addObject:m];
                continue;
            }
        }
        [finalMut addObject:item];
    }
    NSArray *final = [finalMut sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double ta = [a[@"createdAt"] doubleValue];
            double tb = [b[@"createdAt"] doubleValue];
            if (ta != tb)
                return ta < tb ? NSOrderedAscending : NSOrderedDescending;
            return [a[@"externalPath"] compare:b[@"externalPath"]];
        }];
    if (firstMs < 0)
        firstMs = ([NSDate date].timeIntervalSince1970 - t0) * 1000;
    NSUInteger visibleCount = diagMedia - diagHidden;
    {
        BOOL exists = NO, isDir = NO;
        exists = [[NSFileManager defaultManager]
            fileExistsAtPath:scopedRoot.path isDirectory:&isDir];
        NSMutableArray *extParts = [NSMutableArray array];
        for (NSString *ext in diagExts)
            [extParts addObject:[NSString stringWithFormat:@"%@×%@",
                ext, diagExts[ext]]];
        double totalMs =
            ([NSDate date].timeIntervalSince1970 - t0) * 1000;
        LASetExtDiag(sourceID, [NSString stringWithFormat:
            @"作用域%@ 存在%@ 目录%@ 枚举%lu 文件夹%lu 媒体%lu 隐藏%lu 显示%lu 复用%lu 错误%lu 首显%.0fms 枚举%.0fms 总%.0fms%@%@",
            scoped ? @"开" : @"关", exists ? @"是" : @"否",
            isDir ? @"是" : @"否",
            (unsigned long)diagTotal, (unsigned long)diagDirs,
            (unsigned long)diagMedia, (unsigned long)diagHidden,
            (unsigned long)visibleCount, (unsigned long)diagReused,
            (unsigned long)diagErrors, firstMs, enumMs, totalMs,
            diagFirstError ? [@" 首错:" stringByAppendingString:diagFirstError] : @"",
            extParts.count ? [@" 非媒体:" stringByAppendingString:
                [extParts componentsJoinedByString:@","]] : @""]);
    }
    @synchronized (LAExtLastScan()) {
        LAExtLastScan()[sourceID ?: @""] = [NSDate date];
    }
    LAExtSaveIndex(scopedRoot.path, final, dirMtimes);
    if (scoped) [scopedRoot stopAccessingSecurityScopedResource];
    // Deliver final through early too and return the same
    // object, so refresh does not reload twice for one scan.
    if (early && final != lastEarly) early(final);
    return final;
}
// v4.00: probe dimensions/duration for the VISIBLE window
// only (plus neighbours), never the whole tree. Updates the
// cached all-items and the disk index; completion (main
// queue) receives path -> @{width,height,duration} for the
// items that changed. Low concurrency so thumbnails win IO.
+ (void)probeExternalVisibleItems:(NSArray<NSDictionary *> *)visible
                         sourceID:(NSString *)sourceID
                       completion:(void (^)(NSDictionary *updates))completion {
    NSMutableArray<NSDictionary *> *jobs = [NSMutableArray array];
    static NSMutableSet<NSString *> *inFlight;
    static NSMutableDictionary<NSString *, NSDate *> *failedAt;
    static BOOL batchRunning;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inFlight = [NSMutableSet set];
        failedAt = [NSMutableDictionary dictionary];
    });
    @synchronized (inFlight) {
        // v5.41: ONE probe batch globally. Overlapping batches
        // (every settle pass) competed with thumbnail decode
        // and generation; the next settle re-asks.
        if (batchRunning) {
            if (completion)
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(@{});
                });
            return;
        }
        for (NSDictionary *item in visible) {
            NSString *path = item[@"externalPath"];
            if (!path.length || [inFlight containsObject:path]) continue;
            // v5.41 failure negative cache (10 min): unreadable
            // files are not re-probed on every settle pass.
            NSDate *failed = failedAt[path];
            if (failed &&
                [failed timeIntervalSinceNow] > -600) continue;
            BOOL missingDims = [item[@"width"] doubleValue] <= 0 ||
                               [item[@"height"] doubleValue] <= 0;
            BOOL missingDur = [item[@"kind"] isEqualToString:@"video"] &&
                              [item[@"duration"] doubleValue] <= 0;
            if (!missingDims && !missingDur) continue;
            [inFlight addObject:path];
            [jobs addObject:item];
            if (jobs.count >= 80) break;
        }
    }
    if (!jobs.count) {
        if (completion)
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(@{});
            });
        return;
    }
    @synchronized (inFlight) { batchRunning = YES; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *root = [self resolveSourceID:sourceID];
        BOOL scoped = root &&
            [root startAccessingSecurityScopedResource];
        NSMutableDictionary *updates = [NSMutableDictionary dictionary];
        NSOperationQueue *queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = 2; // v5.41 was 4
        queue.qualityOfService = NSQualityOfServiceUtility;
        NSLock *lock = [[NSLock alloc] init];
        for (NSDictionary *item in jobs) {
            [queue addOperationWithBlock:^{
                NSString *path = item[@"externalPath"];
                CGFloat w = 0, h = 0;
                double duration = 0;
                [self probeExternalURL:[NSURL fileURLWithPath:path]
                    video:[item[@"kind"] isEqualToString:@"video"]
                    size:item[@"fileSize"] ?: @0
                    date:[NSDate dateWithTimeIntervalSince1970:
                        [item[@"createdAt"] doubleValue]]
                    width:&w height:&h duration:&duration];
                if (w > 0 && h > 0) {
                    [lock lock];
                    updates[path] = @{@"width": @(w), @"height": @(h),
                        @"duration": @(isfinite(duration) ? duration : 0)};
                    [lock unlock];
                }
            }];
        }
        [queue waitUntilAllOperationsAreFinished];
        if (scoped) [root stopAccessingSecurityScopedResource];
        @synchronized (inFlight) {
            batchRunning = NO;
            for (NSDictionary *item in jobs) {
                NSString *path = item[@"externalPath"];
                [inFlight removeObject:path];
                if (updates[path])
                    [failedAt removeObjectForKey:path];
                else
                    failedAt[path] = [NSDate date];
            }
            if (failedAt.count > 4096) [failedAt removeAllObjects];
        }
        if (updates.count) {
            // Fold into cached all-items + index so the next
            // entry/relaunch already has these dimensions.
            NSArray *all = nil;
            @synchronized (LACache()) {
                all = LACache()[[@"extall:" stringByAppendingString:
                    sourceID ?: @""]];
            }
            if (all) {
                NSMutableArray *merged =
                    [NSMutableArray arrayWithCapacity:all.count];
                for (NSDictionary *item in all) {
                    NSDictionary *u = updates[item[@"externalPath"]];
                    if (!u) { [merged addObject:item]; continue; }
                    NSMutableDictionary *m = [item mutableCopy];
                    m[@"width"] = u[@"width"];
                    m[@"height"] = u[@"height"];
                    if ([u[@"duration"] doubleValue] > 0)
                        m[@"duration"] = u[@"duration"];
                    [merged addObject:m];
                }
                [self cacheExternalAllItems:merged sourceID:sourceID];
                // v5.41: do not rewrite the whole disk index
                // for every probe batch (thousands of items
                // serialised per settle pass). Memory cache
                // above serves this session; the index save
                // is debounced to once per 2 minutes, and a
                // full scan persists everything anyway.
                static NSDate *lastProbeIndexSave;
                @synchronized (inFlight) {
                    if (!lastProbeIndexSave ||
                        [lastProbeIndexSave timeIntervalSinceNow] < -120) {
                        lastProbeIndexSave = [NSDate date];
                        NSString *rootPath = root.path ?:
                            [self externalRootPathForSourceID:sourceID];
                        NSDictionary *index =
                            LAExtLoadIndex(sourceID, rootPath);
                        LAExtSaveIndex(rootPath, merged,
                            [index[@"dirs"] isKindOfClass:
                                [NSDictionary class]]
                                ? index[@"dirs"] : @{});
                    }
                }
            }
        }
        if (completion)
            dispatch_async(dispatch_get_main_queue(), ^{
                completion([updates copy]);
            });
    });
}
+ (NSArray<NSDictionary *> *)externalItemsForSourceID:(NSString *)sourceID {
    return [self externalItemsForSourceID:sourceID subpath:nil];
}
+ (NSArray<NSDictionary *> *)externalItemsForSourceID:(NSString *)sourceID
                                              subpath:(NSString *)subpath {
    return [self externalItemsForSourceID:sourceID subpath:subpath
                               hiddenOnly:NO];
}
+ (NSArray<NSDictionary *> *)externalItemsForSourceID:(NSString *)sourceID
                                              subpath:(NSString *)subpath
                                           hiddenOnly:(BOOL)hiddenOnly {
    NSArray *all = [self scanExternalSourceID:sourceID early:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *item in all)
        if ([item[@"hidden"] boolValue] == hiddenOnly)
            [out addObject:item];
    if (subpath.length)
        return [self filterExternalItems:out
            rootPath:[self externalRootPathForSourceID:sourceID]
             subpath:subpath];
    return out;
}
+ (NSString *)externalScanDiagnosticForSourceID:(NSString *)sourceID {
    @synchronized (LAExtDiag()) {
        NSString *d = LAExtDiag()[sourceID];
        if (d) return d;
    }
    return [[NSUserDefaults standardUserDefaults]
        stringForKey:[@"la_ext_scan_diag_" stringByAppendingString:
            sourceID ?: @""]] ?: @"尚未扫描";
}
+ (NSUInteger)externalCountForSourceID:(NSString *)sourceID {
    @synchronized (LACache()) {
        NSNumber *n = LACache()[[@"extcount:" stringByAppendingString:
                                 sourceID ?: @""]];
        if (n) return n.unsignedIntegerValue;
    }
    // v3.99: index count before any enumeration.
    NSArray *indexed = [self externalAllItemsFromIndexForSourceID:sourceID
        rootPath:[self externalRootPathForSourceID:sourceID]];
    if (indexed) {
        [self cacheExternalAllItems:indexed sourceID:sourceID];
        return [self externalVisibleItems:indexed].count;
    }
    NSURL *root = [self resolveSourceID:sourceID];
    if (!root) return 0;
    BOOL scoped = [root startAccessingSecurityScopedResource];
    NSUInteger n = 0;
    for (NSURL *url in [self collectExternalFileURLsAtRoot:root
            total:nil dirs:nil errors:nil firstError:nil])
        if ([self isMediaPath:url.path]) n++;
    if (scoped) [root stopAccessingSecurityScopedResource];
    return n;
}

#pragma mark Cached async API (v2.25, coalesced v2.26)

+ (NSArray<NSDictionary *> *)cachedSystemSections {
    @synchronized (LACache()) { return LACache()[@"sections"] ?: @[]; }
}
+ (void)refreshSystemSections:(void (^)(NSArray<NSDictionary *> *))completion {
    // Coalesce: repeated sidebar rebuilds used to queue a full
    // PhotoKit fetch+count per call on the serial queue and then
    // reload the table on main for every one (switch stall).
    @synchronized (LARefreshInFlight()) {
        if ([LARefreshInFlight() containsObject:@"sections"]) {
            if (completion) {
                NSMutableArray *w = LARefreshWaiters()[@"sections"];
                if (!w) { w = [NSMutableArray array];
                          LARefreshWaiters()[@"sections"] = w; }
                [w addObject:[completion copy]];
            }
            return;
        }
        [LARefreshInFlight() addObject:@"sections"];
    }
    dispatch_async(LAWorkQueue(), ^{
        NSArray *sections = [self systemSections];
        @synchronized (LACache()) { LACache()[@"sections"] = sections; }
        NSArray *waiters;
        @synchronized (LARefreshInFlight()) {
            [LARefreshInFlight() removeObject:@"sections"];
            waiters = [LARefreshWaiters()[@"sections"] copy];
            [LARefreshWaiters() removeObjectForKey:@"sections"];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(sections);
            for (void (^w)(NSArray *) in waiters) w(sections);
        });
    });
}
// v3.99: derive any external scope (root / subpath / hidden)
// from one all-items array -- one scan serves every scope.
+ (NSArray<NSDictionary *> *)itemsForExternalScope:(NSDictionary *)scope
                                          allItems:(NSArray *)all {
    if ([scope[@"hiddenOnly"] boolValue]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSDictionary *item in all)
            if ([item[@"hidden"] boolValue]) [out addObject:item];
        return out;
    }
    NSArray *visible = [self externalVisibleItems:all];
    if ([scope[@"subpath"] length])
        return [self filterExternalItems:visible
            rootPath:[self externalRootPathForSourceID:scope[@"sourceId"]]
             subpath:scope[@"subpath"]];
    return visible;
}
+ (NSArray<NSDictionary *> *)cachedExternalAllItemsForSourceID:(NSString *)sourceID {
    @synchronized (LACache()) {
        NSArray *hit = LACache()[[@"extall:" stringByAppendingString:
            sourceID ?: @""]];
        if (hit) return hit;
    }
    // Persistent index: relaunch / re-entry shows everything
    // immediately while the background scan revalidates.
    NSString *rootPath = [self externalRootPathForSourceID:sourceID];
    NSArray *indexed = [self externalAllItemsFromIndexForSourceID:sourceID
        rootPath:rootPath];
    if (indexed) {
        [self cacheExternalAllItems:indexed sourceID:sourceID];
        // v4.00: index age drives revalidation -- a fresh index
        // (10 min) is served as-is with no enumeration at all;
        // manual 刷新 invalidates the stamp and forces a scan.
        NSDictionary *index = LAExtLoadIndex(sourceID, rootPath);
        double scannedAt = [index[@"scannedAt"] doubleValue];
        if (scannedAt > 0) {
            @synchronized (LAExtLastScan()) {
                if (!LAExtLastScan()[sourceID ?: @""])
                    LAExtLastScan()[sourceID ?: @""] =
                        [NSDate dateWithTimeIntervalSince1970:scannedAt];
            }
        }
    }
    return indexed;
}
+ (NSArray<NSDictionary *> *)cachedItemsForScope:(NSDictionary *)scope {
    @synchronized (LACache()) {
        NSArray *hit = LACache()[LAScopeKey(scope)];
        if (hit) return hit;
    }
    if ([scope[@"type"] isEqualToString:@"external"]) {
        NSArray *all = [self cachedExternalAllItemsForSourceID:
            scope[@"sourceId"]];
        if (all) return [self itemsForExternalScope:scope allItems:all];
    }
    return @[];
}
+ (void)refreshItemsForScope:(NSDictionary *)scope
                  completion:(void (^)(NSArray<NSDictionary *> *))completion {
    NSDictionary *scopeCopy = [scope copy];
    if ([scopeCopy[@"type"] isEqualToString:@"external"]) {
        NSString *sid = scopeCopy[@"sourceId"] ?: @"";
        NSString *rootKey = [@"ext:" stringByAppendingString:sid];
        NSArray *cachedAll = nil;
        @synchronized (LACache()) {
            cachedAll = LACache()[[@"extall:" stringByAppendingString:sid]];
        }
        NSDate *lastScan = nil;
        @synchronized (LAExtLastScan()) { lastScan = LAExtLastScan()[sid]; }
        BOOL fresh = lastScan &&
            [[NSDate date] timeIntervalSinceDate:lastScan] < 600;
        BOOL inFlight = NO;
        @synchronized (LARefreshInFlight()) {
            inFlight = [LARefreshInFlight() containsObject:rootKey];
        }
        // v3.99: sidebar rebuilds and grid reloads used to
        // queue a full rescan every time. Within the TTL (or
        // while a scan is already running) the cache answers;
        // manual 刷新 invalidates first and always rescans.
        if (cachedAll && (fresh || inFlight) && completion) {
            NSArray *derived = [self itemsForExternalScope:scopeCopy
                                                  allItems:cachedAll];
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(derived);
            });
            if (!inFlight) return;
            // Still queue for the phase-2 (dimensions) delivery.
            @synchronized (LARefreshInFlight()) {
                NSMutableArray *w = LARefreshWaiters()[rootKey];
                if (!w) { w = [NSMutableArray array];
                          LARefreshWaiters()[rootKey] = w; }
                [w addObject:@{@"scope": scopeCopy,
                               @"completion": [completion copy]}];
            }
            return;
        }
        if (inFlight) {
            if (completion) {
                @synchronized (LARefreshInFlight()) {
                    NSMutableArray *w = LARefreshWaiters()[rootKey];
                    if (!w) { w = [NSMutableArray array];
                              LARefreshWaiters()[rootKey] = w; }
                    [w addObject:@{@"scope": scopeCopy,
                                   @"completion": [completion copy]}];
                }
            }
            return;
        }
        @synchronized (LARefreshInFlight()) {
            [LARefreshInFlight() addObject:rootKey];
        }
        dispatch_async(dispatch_get_global_queue(
                           QOS_CLASS_USER_INITIATED, 0), ^{
            __block NSArray *earlyAll = nil;
            void (^deliver)(NSArray *, NSArray *) =
                ^(NSArray *all, NSArray *waiters) {
                NSMutableArray *calls = [NSMutableArray array];
                if (completion)
                    [calls addObject:@{@"scope": scopeCopy,
                                       @"completion": completion}];
                [calls addObjectsFromArray:waiters ?: @[]];
                // Derive off-main; completions run on main.
                NSMutableArray *derived = [NSMutableArray array];
                for (NSDictionary *call in calls)
                    [derived addObject:
                        [self itemsForExternalScope:call[@"scope"]
                                           allItems:all]];
                dispatch_async(dispatch_get_main_queue(), ^{
                    for (NSUInteger i = 0; i < calls.count; i++) {
                        void (^cb)(NSArray *) = calls[i][@"completion"];
                        if (cb) cb(derived[i]);
                    }
                });
            };
            NSArray *all = [self scanExternalSourceID:sid
                early:^(NSArray<NSDictionary *> *phase1) {
                    earlyAll = phase1;
                    [self cacheExternalAllItems:phase1 sourceID:sid];
                    NSArray *waiters;
                    @synchronized (LARefreshInFlight()) {
                        waiters = [LARefreshWaiters()[rootKey] copy];
                    }
                    deliver(phase1, waiters); // 先显示
                }];
            [self cacheExternalAllItems:all sourceID:sid];
            NSArray *waiters;
            @synchronized (LARefreshInFlight()) {
                [LARefreshInFlight() removeObject:rootKey];
                waiters = [LARefreshWaiters()[rootKey] copy];
                [LARefreshWaiters() removeObjectForKey:rootKey];
            }
            // 后补: only when probing changed something (or
            // the scan failed before any early delivery).
            if (all != earlyAll) deliver(all, waiters);
        });
        return;
    }
    NSString *key = LAScopeKey(scopeCopy);
    @synchronized (LARefreshInFlight()) {
        if ([LARefreshInFlight() containsObject:key]) {
            if (completion) {
                NSMutableArray *w = LARefreshWaiters()[key];
                if (!w) { w = [NSMutableArray array];
                          LARefreshWaiters()[key] = w; }
                [w addObject:[completion copy]];
            }
            return;
        }
        [LARefreshInFlight() addObject:key];
    }
    dispatch_async(LAWorkQueue(), ^{
        NSArray *items = [self systemItemsForScope:scopeCopy];
        @synchronized (LACache()) { LACache()[key] = items; }
        NSArray *waiters;
        @synchronized (LARefreshInFlight()) {
            [LARefreshInFlight() removeObject:key];
            waiters = [LARefreshWaiters()[key] copy];
            [LARefreshWaiters() removeObjectForKey:key];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(items);
            for (void (^w)(NSArray *) in waiters) w(items);
        });
    });
}
+ (void)ensureExternalAccessForPath:(NSString *)path {
    if (!path.length) return;
    for (NSDictionary *s in [self externalSources]) {
        NSURL *root = [self resolveSourceID:s[@"id"]];
        if (root && [path hasPrefix:root.path]) return;
    }
    for (NSDictionary *s in [self externalSources])
        [self resolveSourceID:s[@"id"]];
}
+ (void)startSystemChangeMonitoring {
    static LASystemChangeCoordinator *coord;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        coord = [[LASystemChangeCoordinator alloc] init];
        [[PHPhotoLibrary sharedPhotoLibrary] registerChangeObserver:coord];
    });
}
+ (void)invalidateSystemCaches {
    @synchronized (LACache()) {
        NSMutableArray *drop = [NSMutableArray array];
        for (NSString *k in LACache())
            if (![k hasPrefix:@"ext"]) [drop addObject:k];
        [LACache() removeObjectsForKeys:drop];
    }
}

// v3.75: shared-album / iCloud-not-downloaded assets: the old share
// path wrote the first PHAssetResource with no progress UI, so a
// cloud download looked like "no reaction" and a failed resource
// write (common for cloud-shared assets) ended silently. Export
// here: best resource first (network allowed), then PHImageManager
// fallback (requestAVAsset export for video, image data for photo),
// always calling back exactly once on the main queue.
+ (void)exportSystemAssetID:(NSString *)assetID
                 completion:(void (^)(NSURL *, NSString *))completion {
    void (^done)(NSURL *, NSString *) = ^(NSURL *u, NSString *msg) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(u, msg);
        });
    };
    PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:@[assetID]
                                                      options:nil].firstObject;
    if (!asset) { done(nil, @"找不到这个媒体"); return; }
    NSArray<PHAssetResource *> *resources =
        [PHAssetResource assetResourcesForAsset:asset];
    PHAssetResource *best = nil;
    NSArray<NSNumber *> *order = asset.mediaType == PHAssetMediaTypeVideo
        ? @[@(PHAssetResourceTypeFullSizeVideo), @(PHAssetResourceTypeVideo)]
        : @[@(PHAssetResourceTypeFullSizePhoto), @(PHAssetResourceTypePhoto)];
    for (NSNumber *t in order) {
        for (PHAssetResource *r in resources)
            if (r.type == t.integerValue) { best = r; break; }
        if (best) break;
    }
    if (!best) best = resources.firstObject;
    NSString *dir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *name = best.originalFilename.length ? best.originalFilename
        : (asset.mediaType == PHAssetMediaTypeVideo ? @"video.mov" : @"photo.jpg");
    NSURL *tmp = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
    void (^fallback)(void) = ^{
        if (asset.mediaType == PHAssetMediaTypeVideo) {
            PHVideoRequestOptions *o = [[PHVideoRequestOptions alloc] init];
            o.networkAccessAllowed = YES;
            o.deliveryMode = PHVideoRequestOptionsDeliveryModeHighQualityFormat;
            o.version = PHVideoRequestOptionsVersionCurrent;
            [[PHImageManager defaultManager] requestAVAssetForVideo:asset
                options:o resultHandler:^(AVAsset *av, AVAudioMix *mix, NSDictionary *info) {
                (void)mix; (void)info;
                if (!av) { done(nil, @"视频下载失败，请检查网络后重试"); return; }
                if ([av isKindOfClass:[AVURLAsset class]]) {
                    NSURL *src = ((AVURLAsset *)av).URL;
                    [[NSFileManager defaultManager] removeItemAtURL:tmp error:nil];
                    NSError *e = nil;
                    if ([[NSFileManager defaultManager] copyItemAtURL:src
                        toURL:tmp error:&e]) { done(tmp, nil); return; }
                }
                AVAssetExportSession *ex = [[AVAssetExportSession alloc]
                    initWithAsset:av presetName:AVAssetExportPresetPassthrough];
                if (!ex) { done(nil, @"视频导出失败"); return; }
                NSURL *out = [tmp URLByDeletingPathExtension];
                out = [out URLByAppendingPathExtension:@"mov"];
                [[NSFileManager defaultManager] removeItemAtURL:out error:nil];
                ex.outputURL = out;
                ex.outputFileType = AVFileTypeQuickTimeMovie;
                ex.shouldOptimizeForNetworkUse = YES;
                [ex exportAsynchronouslyWithCompletionHandler:^{
                    if (ex.status == AVAssetExportSessionStatusCompleted)
                        done(out, nil);
                    else done(nil, @"视频导出失败，请重试");
                }];
            }];
        } else {
            PHImageRequestOptions *o = [[PHImageRequestOptions alloc] init];
            o.networkAccessAllowed = YES;
            o.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
            o.version = PHImageRequestOptionsVersionCurrent;
            [[PHImageManager defaultManager]
                requestImageDataAndOrientationForAsset:asset options:o
                resultHandler:^(NSData *data, NSString *uti,
                                CGImagePropertyOrientation orient, NSDictionary *info) {
                (void)uti; (void)orient; (void)info;
                if (!data.length) { done(nil, @"图片下载失败，请检查网络后重试"); return; }
                NSError *e = nil;
                if ([data writeToURL:tmp options:NSDataWritingAtomic error:&e])
                    done(tmp, nil);
                else done(nil, @"图片保存失败");
            }];
        }
    };
    if (!best) { fallback(); return; }
    PHAssetResourceRequestOptions *o =
        [[PHAssetResourceRequestOptions alloc] init];
    o.networkAccessAllowed = YES;
    [[PHAssetResourceManager defaultManager]
        writeDataForAssetResource:best toFile:tmp options:o
        completionHandler:^(NSError *err) {
            unsigned long long size = [[[NSFileManager defaultManager]
                attributesOfItemAtPath:tmp.path error:nil]
                [NSFileSize] unsignedLongLongValue];
            if (!err && size > 0) done(tmp, nil);
            else fallback();
        }];
}

+ (NSArray<NSDictionary *> *)cachedSystemAlbums {
    // v3.79: albums inside folders ride on folder children,
    // so collect recursively (移至 targets missed them before).
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    __block void (^collect)(NSArray *);
    collect = ^(NSArray *rows) {
        for (NSDictionary *row in rows) {
            NSString *cid = row[@"scope"][@"collectionID"];
            if (cid && ![seen containsObject:cid]) {
                [seen addObject:cid];
                [out addObject:@{@"id": cid,
                    @"name": row[@"name"] ?: @"相册",
                    @"count": row[@"count"] ?: @0}];
            }
            if ([row[@"children"] isKindOfClass:[NSArray class]])
                collect(row[@"children"]);
        }
    };
    for (NSDictionary *sec in [self cachedSystemSections]) {
        if (![sec[@"key"] isEqualToString:@"sysalbums"]) continue;
        collect(sec[@"rows"]);
    }
    return out;
}

+ (NSArray<NSDictionary *> *)cachedSystemSharedAlbums {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *sec in [self cachedSystemSections]) {
        if (![sec[@"key"] isEqualToString:@"sysshared"]) continue;
        for (NSDictionary *row in sec[@"rows"]) {
            NSString *cid = row[@"scope"][@"collectionID"];
            if (cid) [out addObject:@{@"id": cid,
                @"name": row[@"name"] ?: @"共享相册",
                @"count": row[@"count"] ?: @0}];
        }
    }
    return out;
}

#pragma mark System editing (v2.26)

+ (NSArray<PHAsset *> *)assetsForIDs:(NSArray<NSString *> *)ids {
    if (!ids.count) return @[];
    PHFetchResult<PHAsset *> *r =
        [PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:r.count];
    [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop; [out addObject:a];
    }];
    return out;
}
+ (void)performSystemChange:(void (^)(void))change
                 completion:(void (^)(BOOL, NSString *))completion {
    if (![self systemAuthorized]) {
        if (completion) completion(NO, @"没有系统相册权限");
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:change
        completionHandler:^(BOOL ok, NSError *error) {
        if (ok) [self invalidateSystemCaches];
        // v2.68: user tapping 取消 in the system delete
        // confirmation comes back as PHPhotosErrorDomain
        // 3072 (user cancelled) -- that is not a failure,
        // pass nil so no 「未能完成操作」 toast appears.
        BOOL cancelled = !ok &&
            [error.domain isEqualToString:@"PHPhotosErrorDomain"] &&
            error.code == 3072;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, (ok || cancelled) ? nil :
                (error.localizedDescription ?: @"操作失败"));
        });
    }];
}
+ (void)setSystemAssetIDs:(NSArray<NSString *> *)ids favorite:(BOOL)favorite
               completion:(void (^)(BOOL, NSString *))completion {
    NSArray<PHAsset *> *assets = [self assetsForIDs:ids];
    if (!assets.count) { if (completion) completion(NO, @"找不到这项"); return; }
    [self performSystemChange:^{
        for (PHAsset *a in assets)
            [PHAssetChangeRequest changeRequestForAsset:a].favorite = favorite;
    } completion:completion];
}
+ (void)setSystemAssetIDs:(NSArray<NSString *> *)ids hidden:(BOOL)hidden
               completion:(void (^)(BOOL, NSString *))completion {
    NSArray<PHAsset *> *assets = [self assetsForIDs:ids];
    if (!assets.count) { if (completion) completion(NO, @"找不到这项"); return; }
    [self performSystemChange:^{
        for (PHAsset *a in assets)
            [PHAssetChangeRequest changeRequestForAsset:a].hidden = hidden;
    } completion:completion];
}
// Write one asset's primary (+paired Live) resources to temp
// files; completion on an unspecified queue, exactly once.
+ (void)exportAssetGroup:(PHAsset *)asset
              completion:(void (^)(NSDictionary * _Nullable))completion {
    NSArray<PHAssetResource *> *resources =
        [PHAssetResource assetResourcesForAsset:asset];
    PHAssetResource *primary = nil, *paired = nil;
    NSArray<NSNumber *> *order = asset.mediaType == PHAssetMediaTypeVideo
        ? @[@(PHAssetResourceTypeFullSizeVideo), @(PHAssetResourceTypeVideo)]
        : @[@(PHAssetResourceTypeFullSizePhoto), @(PHAssetResourceTypePhoto)];
    for (NSNumber *t in order) {
        for (PHAssetResource *r in resources)
            if (r.type == t.integerValue) { primary = r; break; }
        if (primary) break;
    }
    if (!primary) primary = resources.firstObject;
    for (PHAssetResource *r in resources)
        if (r.type == PHAssetResourceTypePairedVideo) paired = r;
    if (!primary) { completion(nil); return; }
    NSString *dir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:
        primary.originalFilename.length ? primary.originalFilename
            : (asset.mediaType == PHAssetMediaTypeVideo
                   ? @"video.mov" : @"photo.jpg")]];
    NSURL *pairedURL = paired ? [NSURL fileURLWithPath:
        [dir stringByAppendingPathComponent:
            paired.originalFilename.length ? paired.originalFilename
                                           : @"live.mov"]] : nil;
    PHAssetResourceRequestOptions *o =
        [[PHAssetResourceRequestOptions alloc] init];
    o.networkAccessAllowed = YES;
    dispatch_group_t group = dispatch_group_create();
    __block BOOL okPrimary = NO, okPaired = NO;
    dispatch_group_enter(group);
    [[PHAssetResourceManager defaultManager]
        writeDataForAssetResource:primary toFile:url options:o
        completionHandler:^(NSError *err) {
            okPrimary = !err &&
                [[NSFileManager defaultManager] fileExistsAtPath:url.path];
            dispatch_group_leave(group);
        }];
    if (paired) {
        dispatch_group_enter(group);
        [[PHAssetResourceManager defaultManager]
            writeDataForAssetResource:paired toFile:pairedURL options:o
            completionHandler:^(NSError *err) {
                okPaired = !err && [[NSFileManager defaultManager]
                    fileExistsAtPath:pairedURL.path];
                dispatch_group_leave(group);
            }];
    }
    dispatch_group_notify(group,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!okPrimary) { completion(nil); return; }
        NSMutableDictionary *g = [@{@"url": url,
            @"kind": asset.mediaType == PHAssetMediaTypeVideo
                ? @"video" : @"image",
            @"createdAt": @(asset.creationDate.timeIntervalSince1970),
            @"favorite": @(asset.isFavorite),
            @"hidden": @(asset.isHidden)} mutableCopy];
        if (okPaired) g[@"pairedURL"] = pairedURL;
        if (asset.location) g[@"location"] = asset.location;
        completion(g);
    });
}
+ (void)saveMediaGroups:(NSArray<NSDictionary *> *)groups
         toCollectionID:(NSString *)collectionID
             completion:(void (^)(BOOL, NSString *))completion {
    if (!groups.count) {
        if (completion) completion(NO, @"没有可保存的媒体"); return;
    }
    PHAssetCollection *col = collectionID.length
        ? [self collectionForID:collectionID] : nil;
    if (collectionID.length && !col) {
        if (completion) completion(NO, @"找不到相册"); return;
    }
    [self performSystemChange:^{
        NSMutableArray *placeholders = [NSMutableArray array];
        for (NSDictionary *g in groups) {
            NSURL *url = g[@"url"];
            if (!url) continue;
            PHAssetCreationRequest *req =
                [PHAssetCreationRequest creationRequestForAsset];
            BOOL video = [g[@"kind"] isEqualToString:@"video"];
            PHAssetResourceCreationOptions *o =
                [[PHAssetResourceCreationOptions alloc] init];
            o.originalFilename = url.lastPathComponent;
            [req addResourceWithType:video ? PHAssetResourceTypeVideo
                                           : PHAssetResourceTypePhoto
                             fileURL:url options:o];
            NSURL *paired = g[@"pairedURL"];
            if (paired && !video) {
                PHAssetResourceCreationOptions *po =
                    [[PHAssetResourceCreationOptions alloc] init];
                po.originalFilename = paired.lastPathComponent;
                [req addResourceWithType:PHAssetResourceTypePairedVideo
                                 fileURL:paired options:po];
            }
            double created = [g[@"createdAt"] doubleValue];
            if (created > 0)
                req.creationDate = [NSDate dateWithTimeIntervalSince1970:created];
            if (g[@"location"]) req.location = g[@"location"];
            req.favorite = [g[@"favorite"] boolValue];
            req.hidden = [g[@"hidden"] boolValue];
            if (req.placeholderForCreatedAsset)
                [placeholders addObject:req.placeholderForCreatedAsset];
        }
        if (col && placeholders.count)
            [[PHAssetCollectionChangeRequest
                changeRequestForAssetCollection:col]
                addAssets:placeholders];
    } completion:completion];
}
+ (void)exportSystemAssetGroupsForIDs:(NSArray<NSString *> *)ids
    completion:(void (^)(NSArray<NSDictionary *> *))completion {
    NSMutableArray *groups = [NSMutableArray array];
    dispatch_group_t group = dispatch_group_create();
    for (NSString *aid in ids) {
        PHAsset *asset = [PHAsset
            fetchAssetsWithLocalIdentifiers:@[aid] options:nil]
            .firstObject;
        if (!asset) continue;
        dispatch_group_enter(group);
        [self exportAssetGroup:asset
            completion:^(NSDictionary *g) {
            if (g) {
                NSMutableDictionary *m = [g mutableCopy];
                m[@"id"] = aid;
                @synchronized (groups) { [groups addObject:m]; }
            }
            dispatch_group_leave(group);
        }];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (completion) completion(groups);
    });
}
+ (void)duplicateSystemAssetIDs:(NSArray<NSString *> *)ids
                 inCollectionID:(NSString *)collectionID
                     completion:(void (^)(BOOL, NSString *))completion {
    NSArray<PHAsset *> *assets = [self assetsForIDs:ids];
    if (!assets.count) {
        if (completion) completion(NO, @"找不到这项"); return;
    }
    NSMutableArray *groups = [NSMutableArray array];
    dispatch_group_t group = dispatch_group_create();
    for (PHAsset *a in assets) {
        dispatch_group_enter(group);
        [self exportAssetGroup:a completion:^(NSDictionary *g) {
            if (g) @synchronized (groups) { [groups addObject:g]; }
            dispatch_group_leave(group);
        }];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (!groups.count) {
            if (completion)
                completion(NO, @"复制失败，请检查网络后重试");
            return;
        }
        [self saveMediaGroups:groups toCollectionID:collectionID
                   completion:completion];
    });
}
+ (void)setSystemAssetID:(NSString *)assetID creationDate:(NSDate *)date
              completion:(void (^)(BOOL, NSString *))completion {
    NSArray<PHAsset *> *assets = [self assetsForIDs:@[assetID ?: @""]];
    if (!assets.count) { if (completion) completion(NO, @"找不到这项"); return; }
    if (![assets.firstObject canPerformEditOperation:PHAssetEditOperationProperties]) {
        if (completion) completion(NO, @"这项不允许修改日期"); return;
    }
    [self performSystemChange:^{
        [PHAssetChangeRequest changeRequestForAsset:assets.firstObject].creationDate = date;
    } completion:completion];
}
+ (PHAssetCollection *)collectionForID:(NSString *)cid {
    if (!cid.length) return nil;
    return [PHAssetCollection fetchAssetCollectionsWithLocalIdentifiers:@[cid]
                                                                 options:nil].firstObject;
}
+ (void)addSystemAssetIDs:(NSArray<NSString *> *)ids toCollectionID:(NSString *)cid
               completion:(void (^)(BOOL, NSString *))completion {
    NSArray<PHAsset *> *assets = [self assetsForIDs:ids];
    PHAssetCollection *col = [self collectionForID:cid];
    if (!assets.count || !col) {
        if (completion) completion(NO, @"找不到相册或媒体"); return;
    }
    if (![col canPerformEditOperation:PHCollectionEditOperationAddContent]) {
        if (completion) completion(NO, @"这个相册不能添加内容"); return;
    }
    [self performSystemChange:^{
        [[PHAssetCollectionChangeRequest changeRequestForAssetCollection:col]
            addAssets:assets];
    } completion:completion];
}
+ (void)removeSystemAssetIDs:(NSArray<NSString *> *)ids fromCollectionID:(NSString *)cid
                  completion:(void (^)(BOOL, NSString *))completion {
    NSArray<PHAsset *> *assets = [self assetsForIDs:ids];
    PHAssetCollection *col = [self collectionForID:cid];
    if (!assets.count || !col) {
        if (completion) completion(NO, @"找不到相册或媒体"); return;
    }
    if (![col canPerformEditOperation:PHCollectionEditOperationRemoveContent]) {
        if (completion) completion(NO, @"这个相册不能移除内容"); return;
    }
    [self performSystemChange:^{
        [[PHAssetCollectionChangeRequest changeRequestForAssetCollection:col]
            removeAssets:assets];
    } completion:completion];
}
+ (void)deleteSystemAssetIDs:(NSArray<NSString *> *)ids
                  completion:(void (^)(BOOL, NSString *))completion {
    NSArray<PHAsset *> *assets = [self assetsForIDs:ids];
    if (!assets.count) { if (completion) completion(NO, @"找不到这项"); return; }
    // v4.48: snapshot item dicts before deletion -- the preview
    // cache key needs id+fileSize+createdAt, unrecoverable once
    // the assets are gone. Every system-delete path funnels
    // here (grid batch, viewer single, move-to-local originals),
    // and only a confirmed delete clears the cache: cancelling
    // the system dialog keeps media and preview alike.
    NSMutableArray<NSDictionary *> *items =
        [NSMutableArray arrayWithCapacity:assets.count];
    for (PHAsset *a in assets) [items addObject:[self itemForAsset:a]];
    // No pre-confirmation of our own: PhotoKit shows the system
    // delete confirmation inside performChanges.
    [self performSystemChange:^{
        [PHAssetChangeRequest deleteAssets:assets];
    } completion:^(BOOL ok, NSString *err) {
        if (ok) {
            [[LAPreviewCache sharedCache]
                removePreviewsForItems:items];
            [[LAAppSettings sharedSettings]
                clearPendingDeleteSource:@"system" itemIDs:ids];
        }
        if (completion) completion(ok, err);
    }];
}
+ (void)renameSystemCollectionID:(NSString *)cid name:(NSString *)name
                      completion:(void (^)(BOOL, NSString *))completion {
    PHAssetCollection *col = [self collectionForID:cid];
    if (!col || !name.length) {
        if (completion) completion(NO, @"找不到相册"); return;
    }
    if (![col canPerformEditOperation:PHCollectionEditOperationRename]) {
        if (completion) completion(NO, @"这个相册不能重命名"); return;
    }
    [self performSystemChange:^{
        [PHAssetCollectionChangeRequest
            changeRequestForAssetCollection:col].title = name;
    } completion:completion];
}
+ (void)deleteSystemCollectionID:(NSString *)cid
                      completion:(void (^)(BOOL, NSString *))completion {
    PHAssetCollection *col = [self collectionForID:cid];
    if (!col) { if (completion) completion(NO, @"找不到相册"); return; }
    if (![col canPerformEditOperation:PHCollectionEditOperationDelete]) {
        if (completion) completion(NO, @"这个相册不能删除"); return;
    }
    [self performSystemChange:^{
        [PHAssetCollectionChangeRequest deleteAssetCollections:@[col]];
    } completion:completion];
}
+ (void)createSystemAlbumNamed:(NSString *)name
                    completion:(void (^)(NSString *, NSString *))completion {
    [self createSystemAlbumNamed:name inFolderID:nil completion:completion];
}
+ (void)createSystemAlbumNamed:(NSString *)name inFolderID:(NSString *)folderID
                    completion:(void (^)(NSString *, NSString *))completion {
    if (![self systemAuthorized]) {
        if (completion) completion(nil, @"没有系统相册权限"); return;
    }
    __block NSString *cid = nil;
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        PHAssetCollectionChangeRequest *req =
            [PHAssetCollectionChangeRequest
                creationRequestForAssetCollectionWithTitle:
                    name.length ? name : @"未命名相册"];
        cid = req.placeholderForCreatedAssetCollection.localIdentifier;
        if (folderID.length) {
            PHCollectionList *parent = [PHCollectionList
                fetchCollectionListsWithLocalIdentifiers:@[folderID]
                options:nil].firstObject;
            if (parent && req.placeholderForCreatedAssetCollection)
                [[PHCollectionListChangeRequest
                    changeRequestForCollectionList:parent]
                    addChildCollections:
                        @[req.placeholderForCreatedAssetCollection]];
        }
    } completionHandler:^(BOOL ok, NSError *error) {
        if (ok) [self invalidateSystemCaches];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok ? cid : nil, ok ? nil :
                (error.localizedDescription ?: @"新建相册失败"));
        });
    }];
}

+ (NSArray<NSDictionary *> *)cachedSystemFolders {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    __block void (^collect)(NSArray *);
    collect = ^(NSArray *rows) {
        for (NSDictionary *row in rows) {
            if ([row[@"kind"] isEqualToString:@"systemFolder"] &&
                row[@"id"] && ![seen containsObject:row[@"id"]]) {
                [seen addObject:row[@"id"]];
                NSMutableDictionary *f = [@{@"id": row[@"id"],
                    @"name": row[@"name"] ?: @"文件夹"} mutableCopy];
                if (row[@"parentID"]) f[@"parentID"] = row[@"parentID"];
                [out addObject:f];
            }
            if ([row[@"children"] isKindOfClass:[NSArray class]])
                collect(row[@"children"]);
        }
    };
    for (NSDictionary *sec in [self cachedSystemSections]) {
        if (![sec[@"key"] isEqualToString:@"sysalbums"]) continue;
        collect(sec[@"rows"]);
    }
    return out;
}
+ (void)moveSystemAlbumID:(NSString *)albumID
               toFolderID:(NSString *)folderID
             fromFolderID:(NSString *)fromFolderID
               completion:(void (^)(BOOL, NSString *))completion {
    PHAssetCollection *album = [self collectionForID:albumID];
    if (!album) { if (completion) completion(NO, @"找不到相册"); return; }
    if (folderID && [folderID isEqualToString:fromFolderID]) {
        if (completion) completion(YES, nil); return;
    }
    [self performSystemChange:^{
        if (fromFolderID) {
            PHCollectionList *from = [PHCollectionList
                fetchCollectionListsWithLocalIdentifiers:@[fromFolderID]
                options:nil].firstObject;
            if (from) [[PHCollectionListChangeRequest
                changeRequestForCollectionList:from]
                removeChildCollections:@[album]];
        }
        if (folderID) {
            PHCollectionList *to = [PHCollectionList
                fetchCollectionListsWithLocalIdentifiers:@[folderID]
                options:nil].firstObject;
            if (to) [[PHCollectionListChangeRequest
                changeRequestForCollectionList:to]
                addChildCollections:@[album]];
        }
    } completion:completion];
}
+ (void)renameSystemFolderID:(NSString *)folderID name:(NSString *)name
                  completion:(void (^)(BOOL, NSString *))completion {
    PHCollectionList *list = [PHCollectionList
        fetchCollectionListsWithLocalIdentifiers:@[folderID]
        options:nil].firstObject;
    if (!list || !name.length) {
        if (completion) completion(NO, @"找不到文件夹"); return;
    }
    [self performSystemChange:^{
        [PHCollectionListChangeRequest
            changeRequestForCollectionList:list].title = name;
    } completion:completion];
}
+ (void)createSystemFolderNamed:(NSString *)name
                     completion:(void (^)(NSString *, NSString *))completion {
    [self createSystemFolderNamed:name inFolderID:nil completion:completion];
}
+ (void)createSystemFolderNamed:(NSString *)name inFolderID:(NSString *)folderID
                     completion:(void (^)(NSString *, NSString *))completion {
    if (![self systemAuthorized]) {
        if (completion) completion(nil, @"没有系统相册权限"); return;
    }
    __block NSString *cid = nil;
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        PHCollectionListChangeRequest *req =
            [PHCollectionListChangeRequest
                creationRequestForCollectionListWithTitle:
                    name.length ? name : @"未命名文件夹"];
        cid = req.placeholderForCreatedCollectionList.localIdentifier;
        if (folderID.length) {
            PHCollectionList *parent = [PHCollectionList
                fetchCollectionListsWithLocalIdentifiers:@[folderID]
                options:nil].firstObject;
            if (parent && req.placeholderForCreatedCollectionList)
                [[PHCollectionListChangeRequest
                    changeRequestForCollectionList:parent]
                    addChildCollections:
                        @[req.placeholderForCreatedCollectionList]];
        }
    } completionHandler:^(BOOL ok, NSError *error) {
        if (ok) [self invalidateSystemCaches];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok ? cid : nil, ok ? nil :
                (error.localizedDescription ?: @"新建文件夹失败"));
        });
    }];
}

+ (PHCollectionList *)folderForID:(NSString *)fid {
    if (!fid.length) return nil;
    return [PHCollectionList fetchCollectionListsWithLocalIdentifiers:@[fid]
        options:nil].firstObject;
}
+ (void)deleteSystemFolderID:(NSString *)folderID
                  completion:(void (^)(BOOL, NSString *))completion {
    PHCollectionList *list = [self folderForID:folderID];
    if (!list) { if (completion) completion(NO, @"找不到文件夹"); return; }
    if (![list canPerformEditOperation:PHCollectionEditOperationDelete]) {
        if (completion) completion(NO, @"这个文件夹不能删除"); return;
    }
    [self performSystemChange:^{
        [PHCollectionListChangeRequest deleteCollectionLists:@[list]];
    } completion:completion];
}
+ (void)moveSystemFolderID:(NSString *)folderID
                toFolderID:(NSString *)toFolderID
              fromFolderID:(NSString *)fromFolderID
                completion:(void (^)(BOOL, NSString *))completion {
    PHCollectionList *list = [self folderForID:folderID];
    if (!list) { if (completion) completion(NO, @"找不到文件夹"); return; }
    if ([toFolderID isEqualToString:folderID]) {
        if (completion) completion(NO, @"不能移到自己里面"); return;
    }
    [self performSystemChange:^{
        if (fromFolderID.length) {
            PHCollectionList *from = [self folderForID:fromFolderID];
            if (from) [[PHCollectionListChangeRequest
                changeRequestForCollectionList:from]
                removeChildCollections:@[list]];
        }
        if (toFolderID.length) {
            PHCollectionList *to = [self folderForID:toFolderID];
            if (to) [[PHCollectionListChangeRequest
                changeRequestForCollectionList:to]
                addChildCollections:@[list]];
        }
    } completion:completion];
}

@end

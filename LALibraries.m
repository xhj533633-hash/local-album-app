#import "LALibraries.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>

static NSString * const LAExternalSourcesKey = @"la_external_sources_v1";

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
    if ([scope[@"type"] isEqualToString:@"external"])
        return [@"ext:" stringByAppendingString:scope[@"sourceId"] ?: @""];
    if (scope[@"collectionID"])
        return [@"col:" stringByAppendingString:scope[@"collectionID"]];
    return [@"smart:" stringByAppendingString:scope[@"smart"] ?: @"all"];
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
    [lib addObject:[self systemRow:@"最近项目" symbol:@"clock"
        count:[self countForSmart:PHAssetCollectionSubtypeSmartAlbumRecentlyAdded]
        scope:@{@"smart": @"recent"}]];
    [lib addObject:[self systemRow:@"已隐藏" symbol:@"eye.slash"
        count:0 scope:@{@"smart": @"hidden"}]];
    [sections addObject:@{@"title": @"系统图库", @"key": @"syslib",
                          @"rows": lib}];
    // 置顶：截屏/由我拍摄 (only rows that exist on this device).
    NSMutableArray *pinned = [NSMutableArray array];
    NSArray *pinDefs = @[
        @[@"截屏", @"camera.viewfinder",
          @(PHAssetCollectionSubtypeSmartAlbumScreenshots), @"screenshots"],
        @[@"由我拍摄", @"person.crop.square",
          @(PHAssetCollectionSubtypeSmartAlbumUserLibrary), @"userLibrary"],
    ];
    for (NSArray *d in pinDefs) {
        NSUInteger n = [self countForSmart:[d[2] integerValue]];
        if (n) [pinned addObject:[self systemRow:d[0] symbol:d[1]
                                           count:n scope:@{@"smart": d[3]}]];
    }
    if (pinned.count)
        [sections addObject:@{@"title": @"置顶", @"key": @"syspin",
                              @"rows": pinned}];
    // 相册： user albums (regular + synced), real counts.
    NSMutableArray *albumRows = [NSMutableArray array];
    for (NSNumber *typeNum in @[@(PHAssetCollectionTypeAlbum),
                                @(PHAssetCollectionTypeMoment)]) {
        PHFetchResult<PHAssetCollection *> *cols =
            [PHAssetCollection fetchAssetCollectionsWithType:[typeNum integerValue]
                                                     subtype:PHAssetCollectionSubtypeAny
                                                     options:nil];
        [cols enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) {
            (void)i; (void)stop;
            if (c.assetCollectionType == PHAssetCollectionTypeMoment) return;
            NSUInteger n = [PHAsset fetchAssetsInAssetCollection:c
                                                          options:nil].count;
            [albumRows addObject:[self systemRow:c.localizedTitle ?: @"相册"
                symbol:@"rectangle.stack" count:n
                scope:@{@"collectionID": c.localIdentifier}]];
        }];
        break; // albums only; moments are not user albums
    }
    if (albumRows.count)
        [sections addObject:@{@"title": @"相册", @"key": @"sysalbums",
                              @"rows": albumRows}];
    // 共享相册.
    NSMutableArray *sharedRows = [NSMutableArray array];
    PHFetchResult<PHAssetCollection *> *shared =
        [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                 subtype:PHAssetCollectionSubtypeAlbumCloudShared
                                                 options:nil];
    [shared enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop;
        NSUInteger n = [PHAsset fetchAssetsInAssetCollection:c options:nil].count;
        [sharedRows addObject:[self systemRow:c.localizedTitle ?: @"共享相册"
            symbol:@"person.2" count:n
            scope:@{@"collectionID": c.localIdentifier}]];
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
    return sections;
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
    NSString *name = @"";
    @try {
        NSString *fn = [a valueForKey:@"filename"];
        if ([fn.pathExtension.lowercaseString isEqualToString:@"gif"]) {
            kind = @"gif"; name = fn;
        }
    } @catch (__unused NSException *e) {}
    BOOL live = (a.mediaSubtypes & PHAssetMediaSubtypePhotoLive) != 0;
    return @{
        @"id": a.localIdentifier, @"phAssetID": a.localIdentifier,
        @"source": @"system", @"kind": kind,
        @"width": @(a.pixelWidth), @"height": @(a.pixelHeight),
        @"duration": @(a.duration), @"fileSize": @0,
        @"originalName": name, @"favorite": @(a.isFavorite),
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
    } else {
        PHAssetCollectionSubtype sub = [self subtypeForSmart:scope[@"smart"]];
        PHFetchResult<PHAssetCollection *> *cols =
            [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum
                                                     subtype:sub options:nil];
        if (!cols.count) return @[];
        result = [PHAsset fetchAssetsInAssetCollection:cols.firstObject
                                                options:[self fetchOptions]];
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
        [out addObject:@{@"id": s[@"id"], @"name": s[@"name"] ?: @"文件夹"}];
    return out;
}
+ (NSString *)addExternalSourceAtURL:(NSURL *)url {
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *err = nil;
    NSData *bm = [url bookmarkDataWithOptions:
                      0
                  includingResourceValuesForKeys:nil
                                   relativeToURL:nil error:&err];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!bm) return nil;
    NSString *sid = [NSUUID UUID].UUIDString;
    NSMutableArray *raw = [[self rawSources] mutableCopy];
    [raw addObject:@{@"id": sid,
                     @"name": url.lastPathComponent ?: @"文件夹",
                     @"bookmark": bm}];
    [self saveRawSources:raw];
    return sid;
}
+ (void)removeExternalSourceID:(NSString *)sourceID {
    NSMutableArray *raw = [NSMutableArray array];
    for (NSDictionary *s in [self rawSources])
        if (![s[@"id"] isEqualToString:sourceID]) [raw addObject:s];
    [self saveRawSources:raw];
}
// Resolves the bookmark; caller must stopAccessing when done.
// Returns nil when the folder is gone/inaccessible.
+ (NSURL *)resolveSourceID:(NSString *)sourceID {
    for (NSDictionary *s in [self rawSources]) {
        if (![s[@"id"] isEqualToString:sourceID]) continue;
        BOOL stale = NO;
        NSError *err = nil;
        NSURL *url = [NSURL URLByResolvingBookmarkData:s[@"bookmark"]
            options:0
            relativeToURL:nil bookmarkDataIsStale:&stale error:&err];
        if (!url) return nil;
        // Keep the security scope open for the app session so grid
        // thumbnails / viewer can read files by path afterwards.
        static NSMutableDictionary *accessed;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ accessed = [NSMutableDictionary dictionary]; });
        if (!accessed[sourceID]) {
            // v2.25: NO here does not mean inaccessible (plain
            // bookmarks / already-accessed URLs); failing made
            // external folders read as empty and unplayable.
            [url startAccessingSecurityScopedResource];
            accessed[sourceID] = url;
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
            @"heif", @"gif", @"webp", @"bmp", @"tiff", @"mov", @"mp4",
            @"m4v", @"avi", @"mkv"]];
    });
    return [exts containsObject:path.pathExtension.lowercaseString];
}
+ (BOOL)isVideoPath:(NSString *)path {
    static NSSet *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"avi", @"mkv"]];
    });
    return [exts containsObject:path.pathExtension.lowercaseString];
}

+ (NSArray<NSDictionary *> *)externalItemsForSourceID:(NSString *)sourceID {
    NSURL *root = [self resolveSourceID:sourceID];
    if (!root) return @[];
    NSMutableArray *items = [NSMutableArray array];
    NSDirectoryEnumerator<NSURL *> *en =
        [[NSFileManager defaultManager]
            enumeratorAtURL:root
            includingPropertiesForKeys:@[NSURLFileSizeKey,
                                         NSURLContentModificationDateKey,
                                         NSURLIsDirectoryKey]
            options:NSDirectoryEnumerationSkipsHiddenFiles
            errorHandler:nil];
    for (NSURL *url in en) {
        NSNumber *isDir = nil;
        [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        if (isDir.boolValue) continue;
        if (![self isMediaPath:url.path]) continue;
        NSNumber *size = nil;
        NSDate *date = nil;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        [url getResourceValue:&date
                       forKey:NSURLContentModificationDateKey error:nil];
        BOOL video = [self isVideoPath:url.path];
        NSString *kind = video ? @"video"
            : ([url.pathExtension.lowercaseString isEqualToString:@"gif"]
                   ? @"gif" : @"image");
        // v2.25: no AVURLAsset/ImageIO probe per file during scan
        // (that was the external switch stall). width/height/
        // duration stay 0; grid aspect + viewer probe lazily.
        CGFloat w = 0, h = 0;
        double duration = 0;
        [items addObject:@{
            @"id": url.path, @"externalPath": url.path,
            @"source": @"external", @"kind": kind,
            @"width": @(w), @"height": @(h),
            @"duration": @(isfinite(duration) ? duration : 0),
            @"fileSize": size ?: @0,
            @"originalName": url.lastPathComponent,
            @"favorite": @NO,
            @"createdAt": @(date.timeIntervalSince1970),
        }];
    }
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                   NSDictionary *b) {
        double ta = [a[@"createdAt"] doubleValue];
        double tb = [b[@"createdAt"] doubleValue];
        return ta < tb ? NSOrderedAscending
             : ta > tb ? NSOrderedDescending : NSOrderedSame;
    }];
    return items;
}
+ (NSUInteger)externalCountForSourceID:(NSString *)sourceID {
    @synchronized (LACache()) {
        NSNumber *n = LACache()[[@"extcount:" stringByAppendingString:
                                 sourceID ?: @""]];
        if (n) return n.unsignedIntegerValue;
    }
    NSURL *root = [self resolveSourceID:sourceID];
    if (!root) return 0;
    NSUInteger n = 0;
    NSDirectoryEnumerator<NSURL *> *en =
        [[NSFileManager defaultManager]
            enumeratorAtURL:root
            includingPropertiesForKeys:@[NSURLIsDirectoryKey]
            options:NSDirectoryEnumerationSkipsHiddenFiles
            errorHandler:nil];
    for (NSURL *url in en) {
        NSNumber *isDir = nil;
        [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        if (!isDir.boolValue && [self isMediaPath:url.path]) n++;
    }
    return n;
}


#pragma mark Cached async API (v2.25)

+ (NSArray<NSDictionary *> *)cachedSystemSections {
    @synchronized (LACache()) { return LACache()[@"sections"] ?: @[]; }
}
+ (void)refreshSystemSections:(void (^)(NSArray<NSDictionary *> *))completion {
    dispatch_async(LAWorkQueue(), ^{
        NSArray *sections = [self systemSections];
        @synchronized (LACache()) { LACache()[@"sections"] = sections; }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{
            completion(sections);
        });
    });
}
+ (NSArray<NSDictionary *> *)cachedItemsForScope:(NSDictionary *)scope {
    @synchronized (LACache()) {
        return LACache()[LAScopeKey(scope)] ?: @[];
    }
}
+ (void)refreshItemsForScope:(NSDictionary *)scope
                  completion:(void (^)(NSArray<NSDictionary *> *))completion {
    NSDictionary *scopeCopy = [scope copy];
    dispatch_async(LAWorkQueue(), ^{
        NSArray *items = [scopeCopy[@"type"] isEqualToString:@"external"]
            ? [self externalItemsForSourceID:scopeCopy[@"sourceId"]]
            : [self systemItemsForScope:scopeCopy];
        @synchronized (LACache()) {
            LACache()[LAScopeKey(scopeCopy)] = items;
            if ([scopeCopy[@"type"] isEqualToString:@"external"])
                LACache()[[@"extcount:" stringByAppendingString:
                    scopeCopy[@"sourceId"] ?: @""]] = @(items.count);
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{
            completion(items);
        });
    });
}
+ (void)ensureExternalAccessForPath:(NSString *)path {
    if (!path.length) return;
    for (NSDictionary *s in [self externalSources]) {
        NSURL *root = [self resolveSourceID:s[@"id"]];
        if (root && [path hasPrefix:root.path]) return;
    }
    // Path may belong to a source whose root resolved differently;
    // resolving every source keeps all scopes open for playback.
    for (NSDictionary *s in [self externalSources])
        [self resolveSourceID:s[@"id"]];
}

@end

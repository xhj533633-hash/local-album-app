#import "LAStore.h"
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>

NSString * const LAStoreDidChangeNotification = @"LAStoreDidChange";
NSString * const LAAppGroupID = @"group.com.jack.localalbum";
NSString * const LAUncategorizedAlbumID = @"uncategorized";

// Thumbnail sharpness (v1.5): grid cells are ~135pt at 3 columns and
// ~205pt at 2 columns on a 440pt-wide @3x phone, i.e. 405-615 device
// pixels. The old pipeline generated 400px thumbs and then decoded
// them at 200x200, so 2-3 column grids upscaled ~2-3x and looked
// soft. Thumbs are now generated/decoded at 800px max side.
static const CGFloat LAThumbMaxPixel = 800;

// ImageIO downsample: decodes straight to <=maxPixel without ever
// materialising the full original. Returned image has scale 1, so
// size == pixels; display code uses aspect-fill so this is fine.
static UIImage *LADownsampledImage(NSURL *url, CGFloat maxPixel) {
    if (!url) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return nil;
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel),
        (id)kCGImageSourceShouldCacheImmediately: @YES,
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0,
                                                        (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}
static CGFloat LAImageMaxPixel(NSURL *url) {
    if (!url) return 0;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return 0;
    NSDictionary *props = (__bridge_transfer NSDictionary *)
        CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    CFRelease(src);
    CGFloat w = [props[(id)kCGImagePropertyPixelWidth] doubleValue];
    CGFloat h = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
    return MAX(w, h);
}

@interface LAStore ()
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *mutableAlbums;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *mutableFolders;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *mutableItems;
@property (nonatomic, strong) NSMutableDictionary *security;
@property (nonatomic, strong) NSURL *baseURL;
@property (nonatomic, assign) BOOL groupAvailable;
@property (nonatomic, copy, nullable) NSString *resolvedGroupID;
@property (nonatomic, copy) NSArray<NSString *> *altAppGroups;
@property (nonatomic, assign) BOOL provisionPresent;
@property (nonatomic, copy) NSArray<NSString *> *provisionGroupIDs;
@end

// App Group resolution + diagnostics. Sideloading tools such as
// AltStore/SideStore rewrite the group id to
// group.com.jack.localalbum.<TEAMID> when re-signing and record the
// result in the ALTAppGroups Info.plist key of the app AND of every
// appex, so that key must win over the id baked into the source.
// Certificate-based tools instead rely on the provisioning profile
// granting the group. This file is compiled into both the app and
// the share extension, so both sides resolve the same container,
// and Settings can show where the id came from (or that neither
// source granted one).
static NSDictionary *LAAppGroupDiagnostics(void) {
    NSMutableArray<NSString *> *altGroups = [NSMutableArray array];
    NSMutableArray<NSString *> *provisionGroups = [NSMutableArray array];
    BOOL provisionPresent = NO;
    void (^addTo)(NSMutableArray *, id) = ^(NSMutableArray *list, id value) {
        if ([value isKindOfClass:[NSString class]] && [value length] &&
            ![list containsObject:value]) {
            [list addObject:value];
        }
    };
    // 1. ALTAppGroups written by the signing tool.
    id alt = [NSBundle mainBundle].infoDictionary[@"ALTAppGroups"];
    if ([alt isKindOfClass:[NSArray class]]) {
        for (id gid in alt) addTo(altGroups, gid);
    } else {
        addTo(altGroups, alt);
    }
    // 2. Entitlements in embedded.mobileprovision (the appex bundle
    //    usually has none, so also look in the enclosing .app).
    NSString *bundlePath = [NSBundle mainBundle].bundlePath;
    NSArray<NSString *> *provisionPaths = @[
        [bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"],
        [[bundlePath stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@"../embedded.mobileprovision"],
    ];
    for (NSString *path in provisionPaths) {
        NSData *data = [NSData dataWithContentsOfFile:[path stringByStandardizingPath]];
        if (!data) continue;
        provisionPresent = YES;
        // The profile is a CMS blob wrapping an XML plist; cut the
        // plist out and parse it.
        NSString *text = [[NSString alloc] initWithData:data
                                               encoding:NSISOLatin1StringEncoding];
        NSRange start = [text rangeOfString:@"<?xml"];
        NSRange end = [text rangeOfString:@"</plist>"];
        if (start.location == NSNotFound || end.location == NSNotFound) continue;
        NSString *xml = [text substringWithRange:
            NSMakeRange(start.location, NSMaxRange(end) - start.location)];
        NSData *xmlData = [xml dataUsingEncoding:NSUTF8StringEncoding];
        id plist = [NSPropertyListSerialization propertyListWithData:xmlData
                                                               options:0
                                                                format:nil
                                                                 error:nil];
        id groups = nil;
        if ([plist isKindOfClass:[NSDictionary class]]) {
            groups = plist[@"Entitlements"][@"com.apple.security.application-groups"];
        }
        if ([groups isKindOfClass:[NSArray class]]) {
            for (id gid in groups) addTo(provisionGroups, gid);
        } else {
            addTo(provisionGroups, groups);
        }
        break;
    }
    // Candidates in priority order, then the baked-in id.
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSString *gid in altGroups) addTo(candidates, gid);
    for (NSString *gid in provisionGroups) addTo(candidates, gid);
    addTo(candidates, LAAppGroupID);
    return @{
        @"candidates": candidates,
        @"alt": altGroups,
        @"provisionPresent": @(provisionPresent),
        @"provisionGroups": provisionGroups,
    };
}

@implementation LAStore

+ (instancetype)sharedStore {
    static LAStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [[LAStore alloc] init]; });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *diag = LAAppGroupDiagnostics();
        _altAppGroups = [diag[@"alt"] copy];
        _provisionPresent = [diag[@"provisionPresent"] boolValue];
        _provisionGroupIDs = [diag[@"provisionGroups"] copy];
        NSURL *groupURL = nil;
        for (NSString *gid in diag[@"candidates"]) {
            NSURL *url = [fm containerURLForSecurityApplicationGroupIdentifier:gid];
            if (!url) continue;
            NSURL *base = [url URLByAppendingPathComponent:@"LocalAlbum" isDirectory:YES];
            [fm createDirectoryAtURL:base withIntermediateDirectories:YES
                          attributes:nil error:nil];
            // The container must actually be writable, not just exist.
            NSURL *probe = [base URLByAppendingPathComponent:@".la-write-probe"];
            if ([@"ok" writeToURL:probe atomically:YES
                          encoding:NSUTF8StringEncoding error:nil]) {
                [fm removeItemAtURL:probe error:nil];
                groupURL = url;
                _resolvedGroupID = [gid copy];
                break;
            }
        }
        if (groupURL) {
            _groupAvailable = YES;
            _baseURL = [groupURL URLByAppendingPathComponent:@"LocalAlbum" isDirectory:YES];
        } else {
            // Main-app fallback only. The extension checks groupAvailable
            // and refuses to save, so imports never vanish silently.
            _groupAvailable = NO;
            NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                                       inDomains:NSUserDomainMask] firstObject];
            _baseURL = [docs URLByAppendingPathComponent:@"LocalAlbum" isDirectory:YES];
        }
        [fm createDirectoryAtURL:self.mediaURL withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtURL:self.thumbURL withIntermediateDirectories:YES attributes:nil error:nil];
        [self reload];
    }
    return self;
}

- (NSURL *)mediaURL { return [self.baseURL URLByAppendingPathComponent:@"Media" isDirectory:YES]; }
- (NSURL *)thumbURL { return [self.baseURL URLByAppendingPathComponent:@"Thumbs" isDirectory:YES]; }
- (NSURL *)metaURL { return [self.baseURL URLByAppendingPathComponent:@"library.json"]; }

- (void)reload {
    NSData *data = [NSData dataWithContentsOfURL:[self metaURL]];
    NSDictionary *root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![root isKindOfClass:[NSDictionary class]]) root = @{};
    self.mutableAlbums = [self mutableCopies:root[@"albums"]];
    self.mutableFolders = [self mutableCopies:root[@"folders"]];
    self.mutableItems = [self mutableCopies:root[@"items"]];
    id sec = root[@"security"];
    self.security = [sec isKindOfClass:[NSDictionary class]] ? [sec mutableCopy] : [NSMutableDictionary dictionary];
    // 未分类 is not an album record: uncategorized items carry an
    // empty albumId. Migrate v1 data that used a pseudo-album id.
    BOOL migrated = NO;
    NSMutableArray *keptAlbums = [NSMutableArray array];
    for (NSMutableDictionary *a in self.mutableAlbums) {
        if ([a[@"id"] isEqualToString:LAUncategorizedAlbumID]) { migrated = YES; continue; }
        [keptAlbums addObject:a];
    }
    self.mutableAlbums = keptAlbums;
    for (NSMutableDictionary *i in self.mutableItems) {
        NSString *aid = i[@"albumId"];
        if (!aid || [aid isEqualToString:LAUncategorizedAlbumID]) {
            i[@"albumId"] = @"";
            migrated = YES;
        }
    }
    if (migrated) [self save];
}

- (NSMutableArray<NSMutableDictionary *> *)mutableCopies:(id)array {
    NSMutableArray *out = [NSMutableArray array];
    if ([array isKindOfClass:[NSArray class]]) {
        for (id entry in array) {
            if ([entry isKindOfClass:[NSDictionary class]]) [out addObject:[entry mutableCopy]];
        }
    }
    return out;
}

- (void)save {
    NSDictionary *root = @{
        @"version": @1,
        @"albums": self.mutableAlbums ?: @[],
        @"folders": self.mutableFolders ?: @[],
        @"items": self.mutableItems ?: @[],
        @"security": self.security ?: @{},
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:root
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (data) [data writeToURL:[self metaURL] atomically:YES];
    [[NSNotificationCenter defaultCenter] postNotificationName:LAStoreDidChangeNotification object:self];
}

- (NSArray<NSDictionary *> *)albums { return [self.mutableAlbums copy]; }
- (NSArray<NSDictionary *> *)folders { return [self.mutableFolders copy]; }
- (NSArray<NSDictionary *> *)items { return [self.mutableItems copy]; }

- (NSDictionary *)albumWithID:(NSString *)albumID {
    for (NSDictionary *a in self.mutableAlbums) if ([a[@"id"] isEqualToString:albumID]) return a;
    return nil;
}
- (NSDictionary *)itemWithID:(NSString *)itemID {
    for (NSDictionary *i in self.mutableItems) if ([i[@"id"] isEqualToString:itemID]) return i;
    return nil;
}
- (NSMutableDictionary *)mutableAlbumWithID:(NSString *)albumID {
    for (NSMutableDictionary *a in self.mutableAlbums) if ([a[@"id"] isEqualToString:albumID]) return a;
    return nil;
}
- (NSMutableDictionary *)mutableItemWithID:(NSString *)itemID {
    for (NSMutableDictionary *i in self.mutableItems) if ([i[@"id"] isEqualToString:itemID]) return i;
    return nil;
}

- (NSArray<NSDictionary *> *)albumsPrivate:(BOOL)isPrivate space:(NSString *)space {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *a in self.mutableAlbums) {
        if ([a[@"private"] boolValue] != isPrivate) continue;
        if (isPrivate && ![a[@"space"] isEqualToString:space]) continue;
        [out addObject:a];
    }
    return out;
}
- (NSArray<NSDictionary *> *)foldersPrivate:(BOOL)isPrivate space:(NSString *)space {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *f in self.mutableFolders) {
        if ([f[@"private"] boolValue] != isPrivate) continue;
        if (isPrivate && ![f[@"space"] isEqualToString:space]) continue;
        [out addObject:f];
    }
    return out;
}

- (BOOL)isPrivateAlbumID:(NSString *)albumID {
    return [[self albumWithID:albumID][@"private"] boolValue];
}

- (NSUInteger)countForAlbumID:(NSString *)albumID {
    albumID = albumID ?: @"";
    NSUInteger n = 0;
    for (NSDictionary *i in self.mutableItems) {
        if ([i[@"albumId"] isEqualToString:albumID] && ![i[@"deletedAt"] doubleValue]) n++;
    }
    return n;
}
- (NSDictionary *)coverItemForAlbumID:(NSString *)albumID {
    albumID = albumID ?: @"";
    NSDictionary *best = nil;
    for (NSDictionary *i in self.mutableItems) {
        if (![i[@"albumId"] isEqualToString:albumID] || [i[@"deletedAt"] doubleValue]) continue;
        if (!best || [i[@"importedAt"] doubleValue] > [best[@"importedAt"] doubleValue]) best = i;
    }
    return best;
}
- (void)touchAlbumID:(NSString *)albumID {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (a) { a[@"lastUsedAt"] = @([[NSDate date] timeIntervalSince1970]); [self save]; }
}

- (NSArray<NSDictionary *> *)itemsForScope:(NSDictionary *)scope
                                    search:(NSString *)search
                                      sort:(NSString *)sortKey {
    NSString *type = scope[@"type"] ?: @"all";
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *i in self.mutableItems) {
        BOOL trashed = [i[@"deletedAt"] doubleValue] > 0;
        BOOL priv = [self isPrivateAlbumID:i[@"albumId"]];
        if ([type isEqualToString:@"trash"]) {
            if (!trashed) continue;
        } else {
            if (trashed) continue;
            if ([type isEqualToString:@"album"]) {
                if (![i[@"albumId"] isEqualToString:scope[@"albumId"]]) continue;
            } else if ([type isEqualToString:@"uncategorized"]) {
                if ([i[@"albumId"] length]) continue; // empty albumId only
            } else {
                if (priv) continue; // all / favorites never leak private items
                if ([type isEqualToString:@"favorites"] && ![i[@"favorite"] boolValue]) continue;
            }
        }
        if (search.length) {
            NSString *hay = [NSString stringWithFormat:@"%@ %@",
                             i[@"originalName"] ?: @"", i[@"note"] ?: @""];
            if ([hay rangeOfString:search options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
        }
        [out addObject:i];
    }
    NSComparator cmp;
    if ([sortKey isEqualToString:@"dateAsc"]) {
        cmp = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [@([a[@"createdAt"] doubleValue]) compare:@([b[@"createdAt"] doubleValue])];
        };
    } else if ([sortKey isEqualToString:@"name"]) {
        cmp = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [(a[@"originalName"] ?: @"") localizedStandardCompare:(b[@"originalName"] ?: @"")];
        };
    } else if ([sortKey isEqualToString:@"size"]) {
        cmp = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [@([b[@"fileSize"] longLongValue]) compare:@([a[@"fileSize"] longLongValue])];
        };
    } else { // dateDesc default
        cmp = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [@([b[@"createdAt"] doubleValue]) compare:@([a[@"createdAt"] doubleValue])];
        };
    }
    [out sortUsingComparator:cmp];
    return out;
}

#pragma mark - Albums & folders

- (NSString *)createAlbumWithName:(NSString *)name
                          private:(BOOL)isPrivate
                            space:(NSString *)space
                         folderID:(NSString *)folderID {
    NSString *albumID = [[NSUUID UUID] UUIDString];
    NSMutableDictionary *a = [@{
        @"id": albumID, @"name": name.length ? name : @"未命名相册",
        @"private": @(isPrivate), @"space": space ?: @"real",
        @"pinned": @NO,
        @"createdAt": @([[NSDate date] timeIntervalSince1970]),
        @"lastUsedAt": @([[NSDate date] timeIntervalSince1970]),
    } mutableCopy];
    if (folderID) a[@"folderId"] = folderID;
    [self.mutableAlbums addObject:a];
    [self save];
    return albumID;
}
- (void)renameAlbumID:(NSString *)albumID name:(NSString *)name {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (a && name.length) { a[@"name"] = name; [self save]; }
}
- (void)setAlbumID:(NSString *)albumID pinned:(BOOL)pinned {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (a) { a[@"pinned"] = @(pinned); [self save]; }
}
- (void)setAlbumID:(NSString *)albumID folderID:(NSString *)folderID {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (!a) return;
    if (folderID) a[@"folderId"] = folderID; else [a removeObjectForKey:@"folderId"];
    [self save];
}
- (void)deleteAlbumID:(NSString *)albumID {
    if ([albumID isEqualToString:LAUncategorizedAlbumID]) return;
    NSDictionary *album = [self albumWithID:albumID];
    if (!album) return;
    BOOL priv = [album[@"private"] boolValue];
    double now = [[NSDate date] timeIntervalSince1970];
    for (NSMutableDictionary *i in self.mutableItems) {
        if (![i[@"albumId"] isEqualToString:albumID]) continue;
        if (priv) { i[@"deletedAt"] = @(now); }
        else { i[@"albumId"] = @""; }
    }
    [self.mutableAlbums removeObject:(id)album];
    [self save];
}

- (NSString *)createFolderWithName:(NSString *)name
                           private:(BOOL)isPrivate
                             space:(NSString *)space {
    NSString *folderID = [[NSUUID UUID] UUIDString];
    [self.mutableFolders addObject:[@{
        @"id": folderID, @"name": name.length ? name : @"未命名文件夹",
        @"private": @(isPrivate), @"space": space ?: @"real",
        @"createdAt": @([[NSDate date] timeIntervalSince1970]),
    } mutableCopy]];
    [self save];
    return folderID;
}
- (void)renameFolderID:(NSString *)folderID name:(NSString *)name {
    for (NSMutableDictionary *f in self.mutableFolders) {
        if ([f[@"id"] isEqualToString:folderID] && name.length) { f[@"name"] = name; [self save]; return; }
    }
}
- (void)deleteFolderID:(NSString *)folderID {
    for (NSMutableDictionary *a in self.mutableAlbums) {
        if ([a[@"folderId"] isEqualToString:folderID]) [a removeObjectForKey:@"folderId"];
    }
    NSMutableArray *keep = [NSMutableArray array];
    for (NSDictionary *f in self.mutableFolders) if (![f[@"id"] isEqualToString:folderID]) [keep addObject:f];
    self.mutableFolders = keep;
    [self save];
}

#pragma mark - Import

- (BOOL)isVideoExtension:(NSString *)ext {
    return [@[@"mov", @"mp4", @"m4v", @"avi", @"mkv", @"webm"] containsObject:ext.lowercaseString];
}

- (NSString *)importFileAtURL:(NSURL *)srcURL
                      albumID:(NSString *)albumID
                 originalName:(NSString *)originalName {
    albumID = albumID ?: @"";
    if (!srcURL || (albumID.length && ![self albumWithID:albumID])) return nil;
    NSString *ext = srcURL.pathExtension.lowercaseString;
    if (!ext.length) ext = @"jpg";
    NSString *itemID = [[NSUUID UUID] UUIDString];
    NSString *fileName = [NSString stringWithFormat:@"%@.%@", itemID, ext];
    NSURL *dest = [self.mediaURL URLByAppendingPathComponent:fileName];
    NSError *err = nil;
    BOOL scoped = [srcURL startAccessingSecurityScopedResource];
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:srcURL toURL:dest error:&err];
    if (scoped) [srcURL stopAccessingSecurityScopedResource];
    if (!ok) return nil;
    return [self registerItemID:itemID fileName:fileName albumID:albumID
                   originalName:originalName ?: srcURL.lastPathComponent];
}

- (NSString *)importImageData:(NSData *)data
                      albumID:(NSString *)albumID
                 originalName:(NSString *)originalName {
    albumID = albumID ?: @"";
    if (!data.length || (albumID.length && ![self albumWithID:albumID])) return nil;
    NSString *itemID = [[NSUUID UUID] UUIDString];
    NSString *fileName = [itemID stringByAppendingPathExtension:@"jpg"];
    NSURL *dest = [self.mediaURL URLByAppendingPathComponent:fileName];
    if (![data writeToURL:dest atomically:YES]) return nil;
    return [self registerItemID:itemID fileName:fileName albumID:albumID
                   originalName:originalName ?: @"粘贴的图片.jpg"];
}

- (NSString *)registerItemID:(NSString *)itemID
                    fileName:(NSString *)fileName
                     albumID:(NSString *)albumID
                originalName:(NSString *)originalName {
    NSURL *fileURL = [self.mediaURL URLByAppendingPathComponent:fileName];
    BOOL isVideo = [self isVideoExtension:fileName.pathExtension];
    double now = [[NSDate date] timeIntervalSince1970];
    double createdAt = now;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil];
    if (attrs[NSFileCreationDate]) createdAt = [attrs[NSFileCreationDate] timeIntervalSince1970];
    long long size = [attrs[NSFileSize] longLongValue];

    CGFloat w = 0, h = 0;
    double duration = 0;
    UIImage *thumbSource = nil;
    if (isVideo) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:nil];
        duration = CMTimeGetSeconds(asset.duration);
        if (!isfinite(duration)) duration = 0;
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (track) {
            CGSize s = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
            w = fabs(s.width); h = fabs(s.height);
        }
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(800, 800);
        CGImageRef cg = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(MIN(0.5, duration / 2), 600)
                                    actualTime:nil error:nil];
        if (cg) { thumbSource = [UIImage imageWithCGImage:cg]; CGImageRelease(cg); }
    } else {
        UIImage *img = [UIImage imageWithContentsOfFile:fileURL.path];
        if (img) {
            w = img.size.width * img.scale;
            h = img.size.height * img.scale;
            thumbSource = img;
        }
    }

    NSString *thumbName = @"";
    if (thumbSource) {
        UIImage *thumb = [self scaledImage:thumbSource maxSide:LAThumbMaxPixel];
        NSData *jpeg = UIImageJPEGRepresentation(thumb, 0.85);
        if (jpeg) {
            thumbName = [itemID stringByAppendingPathExtension:@"jpg"];
            [jpeg writeToURL:[self.thumbURL URLByAppendingPathComponent:thumbName] atomically:YES];
        }
    }

    [self.mutableItems addObject:[@{
        @"id": itemID, @"albumId": albumID, @"fileName": fileName,
        @"thumbName": thumbName, @"kind": isVideo ? @"video" : @"image",
        @"originalName": originalName ?: fileName, @"note": @"",
        @"favorite": @NO, @"createdAt": @(createdAt), @"importedAt": @(now),
        @"deletedAt": @0, @"width": @(w), @"height": @(h),
        @"duration": @(duration), @"fileSize": @(size),
    } mutableCopy]];
    NSMutableDictionary *album = [self mutableAlbumWithID:albumID];
    if (album) album[@"lastUsedAt"] = @(now);
    [self save];
    return itemID;
}

- (UIImage *)scaledImage:(UIImage *)image maxSide:(CGFloat)maxSide {
    // maxSide is in PIXELS: render at scale 1 so an 800px thumb is
    // really 800px on disk (the default renderer would multiply by
    // the screen scale).
    CGSize s = CGSizeMake(image.size.width * image.scale,
                          image.size.height * image.scale);
    CGFloat scale = MIN(1.0, maxSide / MAX(s.width, s.height));
    CGSize target = CGSizeMake(MAX(1, round(s.width * scale)),
                               MAX(1, round(s.height * scale)));
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1.0;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }];
}

- (NSURL *)fileURLForItem:(NSDictionary *)item {
    return [self.mediaURL URLByAppendingPathComponent:item[@"fileName"] ?: @""];
}
- (NSURL *)thumbURLForItem:(NSDictionary *)item {
    NSString *name = item[@"thumbName"];
    if (!name.length) return nil;
    return [self.thumbURL URLByAppendingPathComponent:name];
}
+ (NSCache *)thumbCache {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 240;
        // 800px thumbs decode to ~1-2.6 MB each; 96 MB keeps a few
        // screens of 2-3 column grid resident without pressuring
        // the viewer (NSCache still evicts under memory pressure).
        cache.totalCostLimit = 96 * 1024 * 1024;
    });
    return cache;
}
+ (NSUInteger)thumbCost:(UIImage *)image {
    CGFloat scale = image.scale;
    return (NSUInteger)(image.size.width * scale * image.size.height * scale * 4);
}
- (UIImage *)cachedThumbnailForItem:(NSDictionary *)item {
    NSString *key = item[@"id"];
    return key ? [[LAStore thumbCache] objectForKey:key] : nil;
}
- (UIImage *)thumbnailForItem:(NSDictionary *)item {
    UIImage *cached = [self cachedThumbnailForItem:item];
    if (cached) return cached;
    // Synchronous path (covers/posters only): read the pre-generated
    // thumbnail file. Never decode the original here (4.5.5).
    NSURL *url = [self thumbURLForItem:item];
    UIImage *img = url ? [UIImage imageWithContentsOfFile:url.path] : nil;
    if (img && item[@"id"]) {
        [[LAStore thumbCache] setObject:img forKey:item[@"id"]
                                   cost:[LAStore thumbCost:img]];
    }
    return img;
}
+ (NSMutableSet<NSUUID *> *)cancelledThumbLoads {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}
- (void)cancelThumbnailLoad:(NSUUID *)token {
    if (!token) return;
    @synchronized ([LAStore cancelledThumbLoads]) {
        [[LAStore cancelledThumbLoads] addObject:token];
    }
}
- (NSUUID *)loadThumbnailForItem:(NSDictionary *)item
                      completion:(void (^)(UIImage * _Nullable))completion {
    NSUUID *token = [NSUUID UUID];
    UIImage *cached = [self cachedThumbnailForItem:item];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); });
        return token;
    }
    NSURL *thumbURL = [self thumbURLForItem:item];
    NSURL *fileURL = [self fileURLForItem:item];
    NSString *key = item[@"id"];
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL thumbExists = thumbURL &&
            [[NSFileManager defaultManager] fileExistsAtPath:thumbURL.path];
        // Old thumbs (400px, or 200px healed files) are regenerated
        // from the original once, in the background, the first time
        // the item scrolls into view; scrolling never blocks on it.
        BOOL stale = thumbExists &&
            LAImageMaxPixel(thumbURL) < LAThumbMaxPixel - 1 &&
            (isVideo || LAImageMaxPixel(fileURL) > LAImageMaxPixel(thumbURL) + 1);
        UIImage *thumb = nil;
        if (thumbExists && !stale) {
            thumb = LADownsampledImage(thumbURL, LAThumbMaxPixel);
        }
        if (!thumb && !isVideo) {
            thumb = LADownsampledImage(fileURL, LAThumbMaxPixel);
            if (thumb && thumbURL && (!thumbExists || stale)) {
                NSData *jpeg = UIImageJPEGRepresentation(thumb, 0.85);
                [jpeg writeToURL:thumbURL atomically:YES];
            }
        }
        if (!thumb && thumbExists) { // video poster fallback
            thumb = LADownsampledImage(thumbURL, LAThumbMaxPixel);
        }
        BOOL cancelled;
        @synchronized ([LAStore cancelledThumbLoads]) {
            cancelled = [[LAStore cancelledThumbLoads] containsObject:token];
            [[LAStore cancelledThumbLoads] removeObject:token];
        }
        if (thumb && key) {
            [[LAStore thumbCache] setObject:thumb forKey:key
                                       cost:[LAStore thumbCost:thumb]];
        }
        if (cancelled) return;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(thumb); });
    });
    return token;
}

#pragma mark - Item operations

- (void)moveItemIDs:(NSArray<NSString *> *)itemIDs toAlbumID:(NSString *)albumID {
    albumID = albumID ?: @"";
    if (albumID.length && ![self albumWithID:albumID]) return;
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (i) { i[@"albumId"] = albumID; i[@"deletedAt"] = @0; }
    }
    NSMutableDictionary *album = [self mutableAlbumWithID:albumID];
    if (album) album[@"lastUsedAt"] = @([[NSDate date] timeIntervalSince1970]);
    [self save];
}
- (void)setItemIDs:(NSArray<NSString *> *)itemIDs favorite:(BOOL)favorite {
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (i) i[@"favorite"] = @(favorite);
    }
    [self save];
}
- (void)trashItemIDs:(NSArray<NSString *> *)itemIDs {
    double now = [[NSDate date] timeIntervalSince1970];
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (i) i[@"deletedAt"] = @(now);
    }
    [self save];
}
- (void)restoreItemIDs:(NSArray<NSString *> *)itemIDs {
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (!i) continue;
        i[@"deletedAt"] = @0;
        if ([i[@"albumId"] length] && ![self albumWithID:i[@"albumId"]]) i[@"albumId"] = @"";
    }
    [self save];
}
- (void)purgeItemIDs:(NSArray<NSString *> *)itemIDs {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (!i) continue;
        [fm removeItemAtURL:[self fileURLForItem:i] error:nil];
        NSURL *thumb = [self thumbURLForItem:i];
        if (thumb) [fm removeItemAtURL:thumb error:nil];
        [self.mutableItems removeObject:i];
    }
    [self save];
}
- (void)setItemID:(NSString *)itemID note:(NSString *)note {
    NSMutableDictionary *i = [self mutableItemWithID:itemID];
    if (i) { i[@"note"] = note ?: @""; [self save]; }
}
- (unsigned long long)totalMediaBytes {
    unsigned long long total = 0;
    for (NSDictionary *i in self.mutableItems) total += [i[@"fileSize"] unsignedLongLongValue];
    return total;
}

#pragma mark - Security

- (NSString *)hashPassword:(NSString *)password salt:(NSString *)salt {
    NSString *input = [NSString stringWithFormat:@"%@:%@", salt, password ?: @""];
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
- (BOOL)hasPassword { return [self.security[@"passwordHash"] length] > 0; }
- (BOOL)hasDecoyPassword { return [self.security[@"decoyHash"] length] > 0; }
- (BOOL)faceIDEnabled {
    id v = self.security[@"faceIDEnabled"];
    return v ? [v boolValue] : YES;
}
- (void)setFaceIDEnabled:(BOOL)enabled {
    self.security[@"faceIDEnabled"] = @(enabled);
    [self save];
}
- (void)setPassword:(NSString *)password {
    NSString *salt = [[NSUUID UUID] UUIDString];
    self.security[@"passwordSalt"] = salt;
    self.security[@"passwordHash"] = [self hashPassword:password salt:salt];
    [self save];
}
- (void)setDecoyPassword:(NSString *)password {
    NSString *salt = [[NSUUID UUID] UUIDString];
    self.security[@"decoySalt"] = salt;
    self.security[@"decoyHash"] = [self hashPassword:password salt:salt];
    [self save];
}
- (LAUnlockMode)verifyPassword:(NSString *)password {
    if (self.hasPassword) {
        NSString *hash = [self hashPassword:password salt:self.security[@"passwordSalt"] ?: @""];
        if ([hash isEqualToString:self.security[@"passwordHash"]]) return LAUnlockReal;
    }
    if (self.hasDecoyPassword) {
        NSString *hash = [self hashPassword:password salt:self.security[@"decoySalt"] ?: @""];
        if ([hash isEqualToString:self.security[@"decoyHash"]]) return LAUnlockDecoy;
    }
    return LAUnlockLocked;
}

@end

#import "LAStore.h"
#import "LAAppSettings.h"
#import <zlib.h>
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <libkern/OSAtomic.h>
#import <ImageIO/ImageIO.h>
#import <Photos/Photos.h>
#import <objc/message.h>

NSString * const LAStoreDidChangeNotification = @"LAStoreDidChange";
NSString * const LAAppGroupID = @"group.2a364fe17b46ec35.1";
NSString * const LAUncategorizedAlbumID = @"uncategorized";

// Thumbnail sharpness (v1.5): grid cells are ~135pt at 3 columns and
// ~205pt at 2 columns on a 440pt-wide @3x phone, i.e. 405-615 device
// pixels. The old pipeline generated 400px thumbs and then decoded
// them at 200x200, so 2-3 column grids upscaled ~2-3x and looked
// soft. Thumbs are now generated/decoded at 800px max side.
static const CGFloat LAThumbMaxPixel = 1600; // v4.40 sharper grid previews (was 1200)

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


// v4.00 external thumbnail disk cache (benchmark route).
// External thumbs used to decode the 1200px original through
// the file provider on every grid entry -- no disk cache at
// all. Now: 1200px JPEG in Caches/ExternalThumbs keyed by
// path+size+mtime, capped ~384MB with oldest-first pruning.
// v4.40: 600px upscaled in 2-4 column / span-2 cells and
// looked soft; key bumped so old 600px cache files regenerate.
static const CGFloat LAExtThumbMaxPixel = 1200;
static NSURL *LAExtThumbCacheURL(NSDictionary *item) {
    NSString *path = item[@"externalPath"];
    if (!path.length) return nil;
    NSString *key = [NSString stringWithFormat:@"v2-1200|%@|%lld|%.0f", path,
        [item[@"fileSize"] longLongValue],
        [item[@"createdAt"] doubleValue]];
    NSData *d = [key dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    NSString *caches = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [caches stringByAppendingPathComponent:
        @"ExternalThumbs"];
    return [NSURL fileURLWithPath:
        [[dir stringByAppendingPathComponent:hex]
            stringByAppendingPathExtension:@"jpg"]];
}
static void LAExtThumbCacheWrite(NSURL *url, UIImage *img) {
    if (!url || !img) return;
    NSData *jpeg = UIImageJPEGRepresentation(img, 0.85);
    if (!jpeg.length) return;
    [[NSFileManager defaultManager]
        createDirectoryAtURL:[url URLByDeletingLastPathComponent]
        withIntermediateDirectories:YES attributes:nil error:nil];
    [jpeg writeToURL:url options:NSDataWritingAtomic error:nil];
    // Occasional prune to ~384MB, oldest first.
    static volatile int32_t writes;
    if (OSAtomicIncrement32(&writes) % 64 != 0) return;
    dispatch_async(dispatch_get_global_queue(
                       QOS_CLASS_BACKGROUND, 0), ^{
        NSURL *dir = [url URLByDeletingLastPathComponent];
        NSArray<NSURL *> *files = [[NSFileManager defaultManager]
            contentsOfDirectoryAtURL:dir
          includingPropertiesForKeys:@[NSURLFileSizeKey,
                                       NSURLContentModificationDateKey]
                             options:0 error:nil];
        long long total = 0;
        NSMutableArray *rows = [NSMutableArray array];
        for (NSURL *f in files) {
            NSNumber *size = nil; NSDate *date = nil;
            [f getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
            [f getResourceValue:&date
                forKey:NSURLContentModificationDateKey error:nil];
            total += size.longLongValue;
            [rows addObject:@{@"url": f, @"size": size ?: @0,
                              @"date": date ?: [NSDate distantPast]}];
        }
        if (total <= 384LL * 1024 * 1024) return;
        [rows sortUsingComparator:^NSComparisonResult(
                NSDictionary *a, NSDictionary *b) {
            return [a[@"date"] compare:b[@"date"]];
        }];
        for (NSDictionary *row in rows) {
            if (total <= 320LL * 1024 * 1024) break;
            if ([[NSFileManager defaultManager]
                    removeItemAtURL:row[@"url"] error:nil])
                total -= [row[@"size"] longLongValue];
        }
    });
}

// v4.48: LAPreviewCache lives in the main app only, while this
// file is shared with the share extension -- reach it by name
// at runtime so the extension links without it (no-op there,
// where purge/overwrite never run).
static void LARemovePreviewCacheForItem(NSDictionary *item) {
    if (!item) return;
    Class cls = NSClassFromString(@"LAPreviewCache");
    SEL shared = NSSelectorFromString(@"sharedCache");
    SEL remove = NSSelectorFromString(@"removePreviewForItem:");
    if (!cls || ![cls respondsToSelector:shared]) return;
    id cache = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
    if ([cache respondsToSelector:remove])
        ((void (*)(id, SEL, id))objc_msgSend)(cache, remove, item);
}

@interface LAStore ()
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *mutableAlbums;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *mutableFolders;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *mutableItems;
@property (nonatomic, strong) NSMutableDictionary *security;
@property (nonatomic, strong, nullable) NSDictionary *statsCache; // v2.26 counts/covers
@property (nonatomic, strong) NSURL *baseURL;
@property (nonatomic, strong) NSURL *docsBaseURL;   // Documents/LocalAlbum (main app)
@property (nonatomic, assign) BOOL mediaInDocs;     // effective: media/thumbs in Documents
@property (nonatomic, assign) BOOL isExtension;
@property (nonatomic, assign) BOOL migrating;
@property (nonatomic, assign) BOOL syncingDocs;
@property (nonatomic, assign) BOOL deferSave; // v4.92 batch index writes during scan import
@property (nonatomic, assign) BOOL scanScheduled; // v4.93 deferred scan
@property (nonatomic, assign) BOOL lightweightRegister; // v4.93 scan import: no video thumb gen
@property (nonatomic, assign) BOOL thumbBackfillRunning; // v4.95
@property (nonatomic, assign) BOOL dimensionBackfillRunning; // v5.41
@property (nonatomic, strong) NSMutableSet<NSString *> *thumbBackfillFailed; // v5.41 negative cache
@property (nonatomic, strong) NSMutableSet<NSString *> *dimensionBackfillFailed; // v5.41
@property (nonatomic, assign) BOOL groupAvailable;
@property (nonatomic, copy, nullable) NSString *resolvedGroupID;
@property (nonatomic, copy) NSArray<NSString *> *altAppGroups;
@property (nonatomic, assign) BOOL provisionPresent;
@property (nonatomic, copy) NSArray<NSString *> *provisionGroupIDs;
- (NSURL *)urlForStoredName:(NSString *)name;
- (NSString *)storedNameForAlbumID:(NSString *)albumID fileName:(NSString *)fileName;
- (NSURL *)urlForStoredName:(NSString *)name;
- (NSString *)storedNameForAlbumID:(NSString *)albumID fileName:(NSString *)fileName;
- (NSString *)docsDirNameForAlbumID:(NSString *)albumID;
- (void)syncDocumentsLayout;
- (void)scheduleDocumentsSync;
- (NSDictionary *)folderWithID:(NSString *)folderID;
- (NSString *)createFolderWithName:(NSString *)name
                          parentID:(NSString *)parentID
                           private:(BOOL)isPrivate
                             space:(NSString *)space;
@end

// App Group resolution + diagnostics. Sideloading tools such as
// AltStore/SideStore rewrite the group id to
// group.2a364fe17b46ec35.1.<TEAMID> when re-signing and record the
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
        // v4.88 storage switch: metadata (library.json) always
        // stays in the shared container so the share extension
        // sees the same albums; Media/Thumbs move to the
        // Files-visible Documents folder when the switch is on.
        // The extension cannot reach the main app's Documents, so
        // it keeps writing to the container (inbox) and the main
        // app drains it on launch/foreground (reload).
        _isExtension = [[NSBundle mainBundle].bundlePath
            hasSuffix:@".appex"];
        NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                                   inDomains:NSUserDomainMask] firstObject];
        _docsBaseURL = [docs URLByAppendingPathComponent:@"LocalAlbum"
                                             isDirectory:YES];
        BOOL wantDocs = NO;
        if (_resolvedGroupID.length) {
            NSUserDefaults *suite = [[NSUserDefaults alloc]
                initWithSuiteName:_resolvedGroupID];
            wantDocs = [suite boolForKey:@"la_media_in_documents"];
        }
        _mediaInDocs = wantDocs && !_isExtension && _groupAvailable;
        // v4.96: in Documents mode media lives in album folders;
        // creating a flat Media/ here left an empty internal
        // directory that the scan mistook for a user folder.
        if (!_mediaInDocs)
            [fm createDirectoryAtURL:self.mediaURL withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtURL:self.thumbURL withIntermediateDirectories:YES attributes:nil error:nil];
        [self reload];
    }
    return self;
}

- (NSURL *)mediaBaseURL { return self.mediaInDocs ? self.docsBaseURL : self.baseURL; }
- (NSURL *)mediaURL { return [self.mediaBaseURL URLByAppendingPathComponent:@"Media" isDirectory:YES]; }
- (NSURL *)thumbURL { return [self.mediaBaseURL URLByAppendingPathComponent:@"Thumbs" isDirectory:YES]; }
- (BOOL)mediaInDocuments { return self.mediaInDocs; }

// v4.90: Files-visible layout. Switch on: media lives in
// Documents/LocalAlbum/<album name>/ (未分类 for uncategorized),
// fileName stored relative to docsBaseURL ("<album>/<file>").
// Switch off: flat Media/ in the container, fileName is bare.
- (NSString *)sanitizedDirName:(NSString *)name {
    NSMutableCharacterSet *bad = [[NSCharacterSet
        characterSetWithCharactersInString:@"/\\:*?\"<>|"] mutableCopy];
    [bad formUnionWithCharacterSet:
        [NSCharacterSet controlCharacterSet]];
    NSString *out = [[name componentsSeparatedByCharactersInSet:bad]
        componentsJoinedByString:@"-"];
    out = [out stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([out hasPrefix:@"."]) out = [out substringFromIndex:1];
    if (!out.length) out = @"未命名相册";
    if ([out isEqualToString:@"Media"] || [out isEqualToString:@"Thumbs"])
        out = [out stringByAppendingString:@"相册"];
    return out;
}
- (NSDictionary *)folderWithID:(NSString *)folderID {
    if (![folderID isKindOfClass:[NSString class]] || !folderID.length)
        return nil;
    for (NSDictionary *f in self.mutableFolders)
        if ([f[@"id"] isEqualToString:folderID]) return f;
    return nil;
}
// v4.93 nested folders: an album's Files directory is the folder
// chain + album name, e.g. "旅行/2026/海边". Sibling names are
// de-duplicated deterministically at each level.
- (NSString *)siblingDirName:(NSString *)name
                    parentID:(NSString *)parentID
                   excludeID:(NSString *)excludeID
                    isFolder:(BOOL)isFolder {
    NSString *base = [self sanitizedDirName:
        [name isKindOfClass:[NSString class]] ? name : @""];
    NSMutableSet<NSString *> *used = [NSMutableSet set];
    if (!parentID.length) {
        // Internal root directories are reserved (v4.96).
        [used addObject:@"未分类"];
        [used addObject:@"Media"];
        [used addObject:@"Thumbs"];
    }
    for (NSDictionary *f in self.mutableFolders) {
        NSString *pid = [f[@"parentId"] isKindOfClass:[NSString class]]
            ? f[@"parentId"] : @"";
        if (![pid isEqualToString:parentID ?: @""]) continue;
        if (isFolder && [f[@"id"] isEqualToString:excludeID]) continue;
        [used addObject:[self sanitizedDirName:f[@"name"] ?: @""]];
    }
    for (NSDictionary *a in self.mutableAlbums) {
        NSString *fid = [a[@"folderId"] isKindOfClass:[NSString class]]
            ? a[@"folderId"] : @"";
        if (![fid isEqualToString:parentID ?: @""]) continue;
        if (!isFolder && [a[@"id"] isEqualToString:excludeID]) continue;
        [used addObject:[self sanitizedDirName:a[@"name"] ?: @""]];
    }
    NSString *dir = base;
    int n = 2;
    while ([used containsObject:dir])
        dir = [NSString stringWithFormat:@"%@ (%d)", base, n++];
    return dir;
}
- (NSString *)docsDirNameForAlbumID:(NSString *)albumID {
    if (!albumID.length) return @"未分类";
    NSDictionary *album = nil;
    for (NSDictionary *a in self.mutableAlbums)
        if ([a[@"id"] isEqualToString:albumID]) { album = a; break; }
    if (!album) return @"未分类";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *fid = [album[@"folderId"] isKindOfClass:[NSString class]]
        ? album[@"folderId"] : @"";
    while (fid.length && ![seen containsObject:fid]) {
        [seen addObject:fid];
        NSDictionary *f = [self folderWithID:fid];
        if (!f) break;
        NSString *pid = [f[@"parentId"] isKindOfClass:[NSString class]]
            ? f[@"parentId"] : @"";
        [parts insertObject:[self siblingDirName:f[@"name"]
                                        parentID:pid
                                       excludeID:fid
                                        isFolder:YES]
                    atIndex:0];
        fid = pid;
    }
    NSString *parentID = [album[@"folderId"]
        isKindOfClass:[NSString class]] ? album[@"folderId"] : @"";
    [parts addObject:[self siblingDirName:album[@"name"]
                                 parentID:parentID
                                excludeID:albumID
                                 isFolder:NO]];
    return [parts componentsJoinedByString:@"/"];
}
- (NSURL *)urlForStoredName:(NSString *)name {
    if (!name.length) name = @"";
    NSURL *base = self.mediaInDocs ? self.docsBaseURL : self.mediaURL;
    return [base URLByAppendingPathComponent:name];
}
- (NSString *)storedNameForAlbumID:(NSString *)albumID
                          fileName:(NSString *)fileName {
    NSString *base = [fileName lastPathComponent];
    if (!self.mediaInDocs) return base;
    return [NSString stringWithFormat:@"%@/%@",
        [self docsDirNameForAlbumID:albumID], base];
}
- (NSURL *)docsDirURLForAlbumID:(NSString *)albumID {
    NSURL *dir = [self.docsBaseURL URLByAppendingPathComponent:
        [self docsDirNameForAlbumID:albumID] isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
// Files path for a folder record (chain of folder names).
- (NSString *)docsDirNameForFolderID:(NSString *)folderID {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *fid = folderID ?: @"";
    while (fid.length && ![seen containsObject:fid]) {
        [seen addObject:fid];
        NSDictionary *f = [self folderWithID:fid];
        if (!f) break;
        NSString *pid = [f[@"parentId"] isKindOfClass:[NSString class]]
            ? f[@"parentId"] : @"";
        [parts insertObject:[self siblingDirName:f[@"name"]
                                        parentID:pid
                                       excludeID:fid
                                        isFolder:YES]
                    atIndex:0];
        fid = pid;
    }
    return [parts componentsJoinedByString:@"/"];
}
- (NSURL *)docsDirURLForFolderID:(NSString *)folderID {
    NSString *rel = [self docsDirNameForFolderID:folderID];
    if (!rel.length) return self.docsBaseURL;
    NSURL *dir = [self.docsBaseURL URLByAppendingPathComponent:rel
                                                   isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
// v4.96: internal root directories (未分类 for uncategorized
// media, legacy flat Media/, Thumbs/) are app plumbing, never
// user folders/albums. The scan used to turn the empty ones
// into folder records (未分类 / Media), whose own directory
// names then spawned 未分类 (2) / Media相册, and deleting the
// record left the directory behind so the next scan recreated
// it. Reserved names never become records, junk records the
// scan already made are cleaned up (media preserved), and
// deleting/renaming a record retires its Files directory.
- (BOOL)isReservedRootDirName:(NSString *)name {
    return [@[@"未分类", @"Media", @"Thumbs"] containsObject:name];
}
// Directory names derived from reserved ones by sanitising /
// de-duplication: Media相册, Thumbs相册, 未分类 (2), ...
- (BOOL)isInternalDerivedRootDirName:(NSString *)name {
    if ([name isEqualToString:@"Media相册"] ||
        [name isEqualToString:@"Thumbs相册"]) return YES;
    if ([name hasPrefix:@"未分类 ("] && [name hasSuffix:@")"]) {
        NSString *mid = [name substringWithRange:
            NSMakeRange(5, name.length - 6)];
        return mid.length &&
            [mid rangeOfCharacterFromSet:
                [[NSCharacterSet decimalDigitCharacterSet]
                    invertedSet]].location == NSNotFound;
    }
    return NO;
}
- (BOOL)isJunkReservedName:(NSString *)name scan:(BOOL)scan {
    // A record literally named 未分类 duplicates the pseudo
    // uncategorized album whatever its origin; the derived
    // names are only junk when the scan created them (a user
    // album named Media is legitimate, its directory is
    // Media相册 and exact-dir matching reuses it).
    if ([name isEqualToString:@"未分类"]) return YES;
    if (!scan) return NO;
    return [self isReservedRootDirName:name] ||
        [self isInternalDerivedRootDirName:name];
}
- (BOOL)cleanupReservedRecords {
    BOOL changed = NO;
    for (int round = 0; round < 8; round++) {
        BOOL roundChanged = NO;
        for (NSMutableDictionary *f in [self.mutableFolders copy]) {
            if ([f[@"private"] boolValue]) continue;
            NSString *pid = [f[@"parentId"]
                isKindOfClass:[NSString class]] ? f[@"parentId"] : @"";
            if (pid.length) continue;
            if (![self isJunkReservedName:f[@"name"] ?: @""
                                     scan:[f[@"scan"] boolValue]])
                continue;
            for (NSMutableDictionary *o in self.mutableFolders)
                if ([o[@"parentId"] isEqualToString:f[@"id"]])
                    [o removeObjectForKey:@"parentId"];
            for (NSMutableDictionary *a in self.mutableAlbums)
                if ([a[@"folderId"] isEqualToString:f[@"id"]])
                    [a removeObjectForKey:@"folderId"];
            [self.mutableFolders removeObject:f];
            roundChanged = YES;
        }
        for (NSMutableDictionary *a in [self.mutableAlbums copy]) {
            if ([a[@"private"] boolValue]) continue;
            NSString *fid = [a[@"folderId"]
                isKindOfClass:[NSString class]] ? a[@"folderId"] : @"";
            if (fid.length) continue;
            if (![self isJunkReservedName:a[@"name"] ?: @""
                                     scan:[a[@"scan"] boolValue]])
                continue;
            // Media is never lost: it falls back to 未分类 and
            // placeItemFiles moves the files there.
            for (NSMutableDictionary *item in self.mutableItems)
                if ([item[@"albumId"] isEqualToString:a[@"id"]])
                    item[@"albumId"] = @"";
            [self.mutableAlbums removeObject:a];
            roundChanged = YES;
        }
        if (!roundChanged) break;
        changed = YES;
    }
    return changed;
}
// Directories vacated by delete/rename/move that still hold
// files we do not own: remember them so the scan does not
// resurrect a record from the leftover shell. Cleared when
// the directory gains media (media wins) or disappears.
- (NSMutableSet<NSString *> *)tombstonedDirs {
    return [NSMutableSet setWithArray:
        [[NSUserDefaults standardUserDefaults]
            arrayForKey:@"la_deleted_dirs"] ?: @[]];
}
- (void)saveTombstonedDirs:(NSSet<NSString *> *)dirs {
    [[NSUserDefaults standardUserDefaults]
        setObject:dirs.allObjects forKey:@"la_deleted_dirs"];
}
- (void)tombstoneDocsDirRel:(NSString *)rel {
    if (!rel.length) return;
    if (![rel containsString:@"/"] &&
        [self isReservedRootDirName:rel]) return;
    NSMutableSet *dirs = [self tombstonedDirs];
    [dirs addObject:rel];
    [self saveTombstonedDirs:dirs];
}
- (void)clearTombstoneDocsDirRel:(NSString *)rel {
    if (!rel.length) return;
    NSMutableSet *dirs = [self tombstonedDirs];
    if ([dirs containsObject:rel]) {
        [dirs removeObject:rel];
        [self saveTombstonedDirs:dirs];
    }
}
- (BOOL)removeDocsDirIfNoFiles:(NSURL *)dir {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *en = [fm enumeratorAtURL:dir
        includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                           options:0 errorHandler:nil];
    for (NSURL *url in en) {
        NSNumber *isDir = nil;
        [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey
                        error:nil];
        if (!isDir.boolValue &&
            ![url.lastPathComponent hasPrefix:@"."])
            return NO;
    }
    return [fm removeItemAtURL:dir error:nil];
}
- (void)retireDocsDirRel:(NSString *)rel {
    if (!rel.length || self.isExtension) return;
    if (![rel containsString:@"/"] &&
        [self isReservedRootDirName:rel]) return;
    NSURL *dir = [self.docsBaseURL URLByAppendingPathComponent:rel
                                                   isDirectory:YES];
    if (![[NSFileManager defaultManager] fileExistsAtPath:dir.path])
        return;
    if (![self removeDocsDirIfNoFiles:dir])
        [self tombstoneDocsDirRel:rel];
}
- (void)moveDocsDirFromRel:(NSString *)oldRel toRel:(NSString *)newRel {
    if (!oldRel.length || !newRel.length ||
        [oldRel isEqualToString:newRel] || self.isExtension) return;
    if (![oldRel containsString:@"/"] &&
        [self isReservedRootDirName:oldRel]) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *oldDir = [self.docsBaseURL
        URLByAppendingPathComponent:oldRel isDirectory:YES];
    NSURL *newDir = [self.docsBaseURL
        URLByAppendingPathComponent:newRel isDirectory:YES];
    if (![fm fileExistsAtPath:oldDir.path]) return;
    if ([fm fileExistsAtPath:newDir.path]) {
        // Destination already there: items merge via
        // placeItemFiles, the old shell must not come back.
        [self tombstoneDocsDirRel:oldRel];
        return;
    }
    [fm createDirectoryAtURL:[newDir URLByDeletingLastPathComponent]
        withIntermediateDirectories:YES attributes:nil error:nil];
    if (![fm moveItemAtURL:oldDir toURL:newDir error:nil])
        [self tombstoneDocsDirRel:oldRel];
}
// Exact directory -> record reuse. An album/folder whose
// directory name differs from its record name (sanitised or
// de-duplicated, e.g. album Media -> Media相册/, album
// 未分类 -> 未分类 (2)/) must be recognised as itself, not
// duplicated under the directory's name.
- (NSString *)albumIDForDocsDirPath:(NSString *)path {
    for (NSDictionary *a in self.mutableAlbums) {
        if ([a[@"private"] boolValue]) continue;
        NSString *p = [[self.docsBaseURL
            URLByAppendingPathComponent:
                [self docsDirNameForAlbumID:a[@"id"]]
                           isDirectory:YES].path
            stringByStandardizingPath];
        if ([p isEqualToString:path]) return a[@"id"];
    }
    return nil;
}
- (NSString *)folderIDForDocsDirPath:(NSString *)path {
    for (NSDictionary *f in self.mutableFolders) {
        if ([f[@"private"] boolValue]) continue;
        NSString *rel = [self docsDirNameForFolderID:f[@"id"]];
        if (!rel.length) continue;
        NSString *p = [[self.docsBaseURL
            URLByAppendingPathComponent:rel isDirectory:YES].path
            stringByStandardizingPath];
        if ([p isEqualToString:path]) return f[@"id"];
    }
    return nil;
}

// v4.98: never delete a source file on a name collision.
// "IMG_0001.jpg" -> "IMG_0001 (2).jpg" until free.
- (NSURL *)uniqueURLForURL:(NSURL *)url {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:url.path]) return url;
    NSString *ext = url.pathExtension;
    NSString *stem = [url.lastPathComponent
        stringByDeletingPathExtension];
    NSURL *dir = [url URLByDeletingLastPathComponent];
    for (int n = 2; ; n++) {
        NSString *name = ext.length
            ? [NSString stringWithFormat:@"%@ (%d).%@", stem, n, ext]
            : [NSString stringWithFormat:@"%@ (%d)", stem, n];
        NSURL *cand = [dir URLByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:cand.path]) return cand;
    }
}
- (BOOL)filesIdentical:(NSURL *)a other:(NSURL *)b {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *aa = [fm attributesOfItemAtPath:a.path error:nil];
    NSDictionary *bb = [fm attributesOfItemAtPath:b.path error:nil];
    if (!aa || !bb) return NO;
    if (![aa[NSFileSize] isEqual:bb[NSFileSize]]) return NO;
    return [fm contentsEqualAtPath:a.path andPath:b.path];
}

// Move one item's files (main/paired/orig) to its album folder,
// rewriting stored names. Returns YES if anything changed.
- (BOOL)placeItemFiles:(NSMutableDictionary *)item {
    if (!self.mediaInDocs) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL changed = NO;
    [self docsDirURLForAlbumID:item[@"albumId"] ?: @""];
    for (NSString *key in @[@"fileName", @"pairedVideoName",
                            @"origFileName", @"origPairedVideoName"]) {
        NSString *name = item[key];
        if (!name.length) continue;
        NSString *want = [self storedNameForAlbumID:item[@"albumId"] ?: @""
                                           fileName:name];
        if ([want isEqualToString:name]) continue;
        NSURL *src = [self urlForStoredName:name];
        NSURL *dst = [self urlForStoredName:want];
        [fm createDirectoryAtURL:[dst URLByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:nil];
        if ([fm fileExistsAtPath:dst.path] &&
            [fm fileExistsAtPath:src.path] &&
            ![src.path isEqualToString:dst.path]) {
            // v4.98: both exist. Identical bytes = same file
            // re-placed, dropping the copy is safe. Different
            // content (two albums each with IMG_0001.jpg, delete
            // album landing in 未分类 on a same name) must NOT
            // delete the source: rename-avoid instead.
            if ([self filesIdentical:src other:dst]) {
                [fm removeItemAtURL:src error:nil];
                item[key] = want; changed = YES;
            } else {
                NSURL *uniq = [self uniqueURLForURL:dst];
                if ([fm moveItemAtURL:src toURL:uniq error:nil]) {
                    NSString *base = [self.docsBaseURL.path
                        stringByStandardizingPath];
                    NSString *p = [uniq.path
                        stringByStandardizingPath];
                    item[key] = [p hasPrefix:[base
                        stringByAppendingString:@"/"]]
                        ? [p substringFromIndex:base.length + 1]
                        : uniq.lastPathComponent;
                    changed = YES;
                }
            }
        } else if ([fm fileExistsAtPath:dst.path]) {
            // Source gone, file already at destination (user
            // moved it in Files): adopt it.
            item[key] = want; changed = YES;
        } else if ([fm fileExistsAtPath:src.path]) {
            if ([fm moveItemAtURL:src toURL:dst error:nil]) {
                item[key] = want; changed = YES;
            }
        } else {
            // File missing at the old spot; maybe it sits flat in
            // Media/ (pre-v4.90 layout / extension inbox).
            NSURL *flat = [[self.docsBaseURL
                URLByAppendingPathComponent:@"Media" isDirectory:YES]
                URLByAppendingPathComponent:[name lastPathComponent]];
            NSURL *inbox = [[self.baseURL
                URLByAppendingPathComponent:@"Media" isDirectory:YES]
                URLByAppendingPathComponent:[name lastPathComponent]];
            NSURL *found = [fm fileExistsAtPath:flat.path] ? flat :
                ([fm fileExistsAtPath:inbox.path] ? inbox : nil);
            if (found && [fm moveItemAtURL:found toURL:dst error:nil]) {
                item[key] = want; changed = YES;
            }
        }
    }
    return changed;
}
- (BOOL)isScannableMediaName:(NSString *)name {
    NSString *ext = name.pathExtension.lowercaseString;
    return [@[@"jpg", @"jpeg", @"png", @"heic", @"heif", @"gif",
              @"webp", @"tiff", @"tif", @"bmp", @"avif", @"dng",
              @"raw", @"cr2", @"cr3", @"nef", @"arw", @"orf",
              @"rw2", @"mov", @"mp4", @"m4v", @"avi", @"mkv",
              @"webm", @"ts", @"mts", @"m2ts", @"flv", @"wmv",
              @"3gp", @"mpg", @"mpeg", @"vob", @"asf"]
              containsObject:ext];
}
// v4.93: scan import is deferred off the launch path and fully
// isolated. v4.91/v4.92 ran it synchronously inside reload during
// launch; a dropped folder could kill the app before first frame
// (heavy per-file work / a poisonous file / damaged index), and
// every relaunch repeated it. Now: reload only loads+santizes the
// index, the scan runs after launch in small chunks, each file is
// @try-isolated, and a file that was in progress when the process
// died is quarantined on next launch instead of crashing forever.
//
// Structure (user spec): folders and subfolders in Files are
// folders in the app; only the innermost media-bearing layer is
// an album. A folder with both direct media and media-bearing
// subfolders gets a child album of its own name for the direct
// media. Files layout mirrors the record tree.

// v4.94: deterministic folder/album classification + self-heal.
// Rule: a directory directly containing media is an album; only
// subfolders (no direct media) is a folder; both is a folder
// with a same-name child album for the direct media. v4.93
// judged each scan pass from the files still present, so a tree
// copied in gradually, chunked import moving files out, or
// records left by older flat imports could leave the same shape
// classified two ways (album beside same-name folder, folder
// whose only child is a same-name album, duplicates). Reconcile
// the record tree to the rule before mapping directories;
// items are always preserved, only records merge/move.
- (BOOL)reconcileScanStructure {
    BOOL changed = NO;
    for (int round = 0; round < 8; round++) {
        BOOL roundChanged = NO;
        // Duplicate folders (same parent + name): merge children.
        for (NSUInteger i = 0; i < self.mutableFolders.count; i++) {
            NSMutableDictionary *keep = self.mutableFolders[i];
            if ([keep[@"private"] boolValue]) continue;
            NSString *kpid = [keep[@"parentId"]
                isKindOfClass:[NSString class]] ? keep[@"parentId"] : @"";
            for (NSUInteger j = self.mutableFolders.count; j-- > i + 1;) {
                NSMutableDictionary *dup = self.mutableFolders[j];
                if ([dup[@"private"] boolValue]) continue;
                NSString *dpid = [dup[@"parentId"]
                    isKindOfClass:[NSString class]]
                    ? dup[@"parentId"] : @"";
                if (![dpid isEqualToString:kpid] ||
                    ![dup[@"name"] isEqualToString:keep[@"name"]])
                    continue;
                for (NSMutableDictionary *f in self.mutableFolders)
                    if ([f[@"parentId"] isEqualToString:dup[@"id"]])
                        f[@"parentId"] = keep[@"id"];
                for (NSMutableDictionary *a in self.mutableAlbums)
                    if ([a[@"folderId"] isEqualToString:dup[@"id"]])
                        a[@"folderId"] = keep[@"id"];
                [self.mutableFolders removeObjectAtIndex:j];
                roundChanged = YES;
            }
        }
        // Duplicate albums (same folder + name): merge items.
        for (NSUInteger i = 0; i < self.mutableAlbums.count; i++) {
            NSMutableDictionary *keep = self.mutableAlbums[i];
            if ([keep[@"private"] boolValue]) continue;
            NSString *kfid = [keep[@"folderId"]
                isKindOfClass:[NSString class]] ? keep[@"folderId"] : @"";
            for (NSUInteger j = self.mutableAlbums.count; j-- > i + 1;) {
                NSMutableDictionary *dup = self.mutableAlbums[j];
                if ([dup[@"private"] boolValue]) continue;
                NSString *dfid = [dup[@"folderId"]
                    isKindOfClass:[NSString class]]
                    ? dup[@"folderId"] : @"";
                if (![dfid isEqualToString:kfid] ||
                    ![dup[@"name"] isEqualToString:keep[@"name"]])
                    continue;
                for (NSMutableDictionary *item in self.mutableItems)
                    if ([item[@"albumId"] isEqualToString:dup[@"id"]])
                        item[@"albumId"] = keep[@"id"];
                [self.mutableAlbums removeObjectAtIndex:j];
                roundChanged = YES;
            }
        }
        // Album beside a same-name folder (same parent): the
        // both-media-and-subfolders shape; the album belongs
        // inside the folder as its same-name child album.
        for (NSMutableDictionary *a in
             [self.mutableAlbums copy]) {
            if ([a[@"private"] boolValue]) continue;
            NSString *fid = [a[@"folderId"]
                isKindOfClass:[NSString class]] ? a[@"folderId"] : @"";
            NSMutableDictionary *folder = nil;
            for (NSMutableDictionary *f in self.mutableFolders) {
                if ([f[@"private"] boolValue]) continue;
                NSString *pid = [f[@"parentId"]
                    isKindOfClass:[NSString class]]
                    ? f[@"parentId"] : @"";
                if ([pid isEqualToString:fid] &&
                    [f[@"name"] isEqualToString:a[@"name"]]) {
                    folder = f; break;
                }
            }
            if (!folder) continue;
            NSMutableDictionary *child = nil;
            for (NSMutableDictionary *o in self.mutableAlbums) {
                if (o == a || [o[@"private"] boolValue]) continue;
                if ([o[@"folderId"] isEqualToString:folder[@"id"]] &&
                    [o[@"name"] isEqualToString:a[@"name"]]) {
                    child = o; break;
                }
            }
            if (child) {
                for (NSMutableDictionary *item in self.mutableItems)
                    if ([item[@"albumId"] isEqualToString:a[@"id"]])
                        item[@"albumId"] = child[@"id"];
                [self.mutableAlbums removeObject:a];
            } else {
                a[@"folderId"] = folder[@"id"];
            }
            roundChanged = YES;
        }
        // Folder whose only child is a same-name album and no
        // subfolders: a leaf album misclassified as a folder.
        // Promote the album to the folder's parent, drop folder.
        // Scan-created folders left with no children go too;
        // user-created empty folders are kept.
        for (NSMutableDictionary *f in
             [self.mutableFolders copy]) {
            if ([f[@"private"] boolValue]) continue;
            NSMutableArray *childAlbums = [NSMutableArray array];
            NSUInteger childFolders = 0;
            for (NSDictionary *o in self.mutableFolders)
                if ([o[@"parentId"] isEqualToString:f[@"id"]])
                    childFolders++;
            for (NSMutableDictionary *a in self.mutableAlbums)
                if ([a[@"folderId"] isEqualToString:f[@"id"]])
                    [childAlbums addObject:a];
            NSString *pid = [f[@"parentId"]
                isKindOfClass:[NSString class]] ? f[@"parentId"] : @"";
            if (!childFolders && childAlbums.count == 1 &&
                [childAlbums[0][@"name"] isEqualToString:f[@"name"]]) {
                if (pid.length) childAlbums[0][@"folderId"] = pid;
                else [childAlbums[0] removeObjectForKey:@"folderId"];
                [self.mutableFolders removeObject:f];
                roundChanged = YES;
            } else if (!childFolders && !childAlbums.count &&
                       [f[@"scan"] boolValue]) {
                [self.mutableFolders removeObject:f];
                roundChanged = YES;
            }
        }
        if (!roundChanged) break;
        changed = YES;
    }
    return changed;
}

// v4.94: media moved out of the Files-visible directory (user
// dragged it away in the Files app) must not leave ghosts: the
// item record, its thumbnail/preview cache, and albums/folders
// emptied by the move are removed on the next scan. A cached
// thumbnail must never stand in for a missing original (images
// looked openable from cache while videos failed). Only runs
// when media lives in Documents; container media cannot be
// moved externally, so a missing file there is not pruned.
- (BOOL)pruneMovedOutItems {
    if (!self.mediaInDocs) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL changed = NO;
    NSMutableSet<NSString *> *emptiedAlbums = [NSMutableSet set];
    // Candidates for a Files-side move/rename: media files in
    // the tree that no record points at. A ghost matching one
    // by basename+size is kept; scan import reassigns it,
    // preserving identity/metadata instead of delete+reimport.
    NSMutableSet<NSString *> *knownPaths = [NSMutableSet set];
    for (NSDictionary *item in self.mutableItems)
        for (NSString *key in @[@"fileName", @"pairedVideoName",
                                @"origFileName",
                                @"origPairedVideoName"])
            if ([item[key] isKindOfClass:[NSString class]] &&
                [item[key] length])
                [knownPaths addObject:[[self
                    urlForStoredName:item[key]].path
                    stringByStandardizingPath]];
    NSMutableSet<NSString *> *candidates = [NSMutableSet set];
    NSURL *docsRoot = [self.docsBaseURL
        URLByDeletingLastPathComponent];
    NSDirectoryEnumerator *en = [fm enumeratorAtURL:docsRoot
        includingPropertiesForKeys:@[NSURLIsDirectoryKey,
                                     NSURLFileSizeKey]
                           options:NSDirectoryEnumerationSkipsHiddenFiles
                      errorHandler:nil];
    for (NSURL *url in en) {
        // Only the internal root Thumbs/ is skipped (v4.96).
        if ([url.lastPathComponent isEqualToString:@"Thumbs"] &&
            [[url.path stringByStandardizingPath] isEqualToString:
                [[self.docsBaseURL URLByAppendingPathComponent:
                    @"Thumbs" isDirectory:YES].path
                    stringByStandardizingPath]]) {
            [en skipDescendants]; continue;
        }
        NSNumber *isDir = nil;
        [url getResourceValue:&isDir forKey:NSURLIsDirectoryKey
                        error:nil];
        if (isDir.boolValue) continue;
        if (![self isScannableMediaName:url.lastPathComponent])
            continue;
        if ([knownPaths containsObject:
                [url.path stringByStandardizingPath]]) continue;
        NSNumber *size = nil;
        [url getResourceValue:&size forKey:NSURLFileSizeKey
                        error:nil];
        [candidates addObject:[NSString stringWithFormat:@"%@|%@",
            url.lastPathComponent, size ?: @0]];
    }
    for (NSMutableDictionary *item in [self.mutableItems copy]) {
        NSString *name = item[@"fileName"];
        if (![name isKindOfClass:[NSString class]] || !name.length)
            continue;
        if ([fm fileExistsAtPath:[self urlForStoredName:name].path])
            continue;
        NSString *candKey = [NSString stringWithFormat:@"%@|%@",
            name.lastPathComponent, item[@"fileSize"] ?: @0];
        if ([item[@"fileSize"] longLongValue] > 0 &&
            [candidates containsObject:candKey])
            continue; // moved/renamed in Files; import reassigns
        NSURL *thumb = [self thumbURLForItem:item];
        if (thumb) [fm removeItemAtURL:thumb error:nil];
        LARemovePreviewCacheForItem(item);
        if ([item[@"albumId"] length])
            [emptiedAlbums addObject:item[@"albumId"]];
        [self.mutableItems removeObject:item];
        changed = YES;
    }
    if (!changed) return NO;
    // Albums emptied by the move (or scan-created and empty)
    // go too; user-created empty albums stay.
    NSMutableSet<NSString *> *touchedFolders = [NSMutableSet set];
    for (NSMutableDictionary *a in [self.mutableAlbums copy]) {
        if ([a[@"private"] boolValue]) continue;
        NSUInteger count = 0;
        for (NSDictionary *item in self.mutableItems)
            if ([item[@"albumId"] isEqualToString:a[@"id"]]) count++;
        if (count) continue;
        if (![a[@"scan"] boolValue] &&
            ![emptiedAlbums containsObject:a[@"id"]]) continue;
        NSString *fid = [a[@"folderId"]
            isKindOfClass:[NSString class]] ? a[@"folderId"] : @"";
        while (fid.length) {
            [touchedFolders addObject:fid];
            NSDictionary *f = [self folderWithID:fid];
            fid = [f[@"parentId"] isKindOfClass:[NSString class]]
                ? f[@"parentId"] : @"";
        }
        [self.mutableAlbums removeObject:a];
    }
    // Folders left childless by the pruning collapse upward.
    BOOL again = YES;
    while (again) {
        again = NO;
        for (NSMutableDictionary *f in [self.mutableFolders copy]) {
            if ([f[@"private"] boolValue]) continue;
            BOOL hasChild = NO;
            for (NSDictionary *o in self.mutableFolders)
                if ([o[@"parentId"] isEqualToString:f[@"id"]])
                    hasChild = YES;
            for (NSDictionary *a in self.mutableAlbums)
                if ([a[@"folderId"] isEqualToString:f[@"id"]])
                    hasChild = YES;
            if (hasChild) continue;
            if (![f[@"scan"] boolValue] &&
                ![touchedFolders containsObject:f[@"id"]]) continue;
            [self.mutableFolders removeObject:f];
            again = YES;
        }
    }
    return YES;
}
- (void)scheduleDocumentsSync {
    // v4.98: switch off = no Files sync at all. Scanning while
    // off hauled Documents media into the container, built
    // album records and deleted the emptied folders.
    if (!self.mediaInDocs) return;
    if (self.isExtension || self.migrating || self.scanScheduled)
        return;
    self.scanScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.scanScheduled = NO;
        [self syncDocumentsLayout];
    });
}
- (void)syncDocumentsLayout {
    if (!self.mediaInDocs) return; // v4.98 gate, see above
    if (self.isExtension || self.migrating || self.syncingDocs)
        return;
    self.syncingDocs = YES;
    self.deferSave = YES;
    self.lightweightRegister = YES;
    BOOL changed = NO;
    BOOL moreWork = NO;
    NSUInteger importedThisPass = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    @try {
        // Quarantine a file that killed the previous process.
        NSMutableSet<NSString *> *quarantine = [NSMutableSet setWithArray:
            [d arrayForKey:@"la_scan_quarantine"] ?: @[]];
        NSString *inProgress = [d stringForKey:@"la_scan_inprogress"];
        if (inProgress.length) {
            [quarantine addObject:inProgress];
            [d setObject:quarantine.allObjects
                  forKey:@"la_scan_quarantine"];
            [d removeObjectForKey:@"la_scan_inprogress"];
        }

        if ([self cleanupReservedRecords]) changed = YES;
        // Prune tombstones whose directory is gone.
        {
            NSMutableSet *dirs = [self tombstonedDirs];
            NSMutableSet *gone = [NSMutableSet set];
            for (NSString *rel in dirs) {
                NSURL *dir = [self.docsBaseURL
                    URLByAppendingPathComponent:rel isDirectory:YES];
                if (![fm fileExistsAtPath:dir.path])
                    [gone addObject:rel];
            }
            if (gone.count) {
                [dirs minusSet:gone];
                [self saveTombstonedDirs:dirs];
            }
        }
        if ([self reconcileScanStructure]) changed = YES;

        if (self.mediaInDocs) {
            // Files is the source of truth: an empty album or
            // childless folder whose directory was deleted in
            // Files loses its record instead of the directory
            // being recreated below.
            NSFileManager *fm0 = [NSFileManager defaultManager];
            for (NSMutableDictionary *a in
                 [self.mutableAlbums copy]) {
                if ([a[@"private"] boolValue]) continue;
                NSUInteger count = 0;
                for (NSDictionary *item in self.mutableItems)
                    if ([item[@"albumId"] isEqualToString:a[@"id"]])
                        count++;
                if (count) continue;
                NSURL *dir = [self.docsBaseURL
                    URLByAppendingPathComponent:
                        [self docsDirNameForAlbumID:a[@"id"]]
                                   isDirectory:YES];
                if (![fm0 fileExistsAtPath:dir.path]) {
                    [self.mutableAlbums removeObject:a];
                    changed = YES;
                }
            }
            for (NSMutableDictionary *f in
                 [self.mutableFolders copy]) {
                if ([f[@"private"] boolValue]) continue;
                BOOL hasChild = NO;
                for (NSDictionary *o in self.mutableFolders)
                    if ([o[@"parentId"] isEqualToString:f[@"id"]])
                        hasChild = YES;
                for (NSDictionary *a in self.mutableAlbums)
                    if ([a[@"folderId"] isEqualToString:f[@"id"]])
                        hasChild = YES;
                if (hasChild) continue;
                NSString *rel = [self docsDirNameForFolderID:f[@"id"]];
                if (!rel.length) continue;
                NSURL *dir = [self.docsBaseURL
                    URLByAppendingPathComponent:rel isDirectory:YES];
                if (![fm0 fileExistsAtPath:dir.path]) {
                    [self.mutableFolders removeObject:f];
                    changed = YES;
                }
            }
            [self docsDirURLForAlbumID:@""];
            for (NSDictionary *a in self.mutableAlbums)
                [self docsDirURLForAlbumID:a[@"id"]];
            for (NSMutableDictionary *item in self.mutableItems)
                @try {
                    if ([self placeItemFiles:item]) changed = YES;
                } @catch (NSException *e) { (void)e; }
            [self moveContentsOf:[self.baseURL
                    URLByAppendingPathComponent:@"Thumbs"
                                    isDirectory:YES]
                to:[self.docsBaseURL
                    URLByAppendingPathComponent:@"Thumbs"
                                    isDirectory:YES]
                error:nil];
        }

        if ([self pruneMovedOutItems]) changed = YES;
        if ([self reconcileScanStructure]) changed = YES;

        NSMutableSet<NSString *> *known = [NSMutableSet set];
        for (NSDictionary *item in self.mutableItems)
            for (NSString *key in @[@"fileName", @"pairedVideoName",
                                    @"origFileName",
                                    @"origPairedVideoName"])
                if ([item[key] isKindOfClass:[NSString class]] &&
                    [item[key] length])
                    [known addObject:[[self urlForStoredName:item[key]]
                        .path stringByStandardizingPath]];

        NSURL *docs = [self.docsBaseURL URLByDeletingLastPathComponent];
        NSString *docsPath = [docs.path stringByStandardizingPath];
        NSString *basePath = [self.docsBaseURL.path
            stringByStandardizingPath];

        // Collect directories (arbitrary depth), direct media and
        // subdirectories for each. Thumbs/hidden never scanned.
        NSMutableDictionary<NSString *, NSMutableArray<NSString *> *>
            *mediaByDir = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSMutableArray<NSString *> *>
            *subsByDir = [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *dirPaths =
            [NSMutableArray arrayWithObject:docsPath];
        NSMutableSet<NSString *> *visited =
            [NSMutableSet setWithObject:docsPath];
        NSMutableArray<NSString *> *stack =
            [NSMutableArray arrayWithObject:docsPath];
        while (stack.count) {
            NSString *dir = stack.lastObject;
            [stack removeLastObject];
            NSMutableArray<NSString *> *media = [NSMutableArray array];
            NSMutableArray<NSString *> *subs = [NSMutableArray array];
            for (NSString *name in
                 [fm contentsOfDirectoryAtPath:dir error:nil]) {
                if ([name hasPrefix:@"."]) continue;
                // Only the root Thumbs/ is internal (v4.96); a
                // nested user folder named Thumbs is theirs.
                if ([name isEqualToString:@"Thumbs"] &&
                    [dir isEqualToString:basePath]) continue;
                NSString *path = [dir stringByAppendingPathComponent:name];
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:path isDirectory:&isDir])
                    continue;
                if (isDir) {
                    NSString *canon = [[[NSURL fileURLWithPath:path]
                        URLByResolvingSymlinksInPath].path
                        stringByStandardizingPath];
                    if ([visited containsObject:canon]) continue;
                    [visited addObject:canon];
                    [subs addObject:path];
                    [dirPaths addObject:path];
                    [stack addObject:path];
                } else if ([self isScannableMediaName:name]) {
                    [media addObject:name];
                }
            }
            [media sortUsingSelector:
                @selector(localizedStandardCompare:)];
            mediaByDir[dir] = media;
            subsByDir[dir] = subs;
        }
        // Deepest first: media-descendant flags, then shallow
        // first for structure creation.
        NSArray<NSString *> *deepFirst = [dirPaths
            sortedArrayUsingComparator:^NSComparisonResult(
                NSString *a, NSString *b) {
                NSUInteger da = a.pathComponents.count;
                NSUInteger db = b.pathComponents.count;
                return da > db ? NSOrderedAscending
                               : NSOrderedDescending;
            }];
        NSMutableSet<NSString *> *hasMediaBelow = [NSMutableSet set];
        for (NSString *dir in deepFirst) {
            if (mediaByDir[dir].count) {
                [hasMediaBelow addObject:dir];
                continue;
            }
            for (NSString *sub in subsByDir[dir])
                if ([hasMediaBelow containsObject:sub]) {
                    [hasMediaBelow addObject:dir];
                    break;
                }
        }
        NSArray<NSString *> *shallowFirst = [dirPaths
            sortedArrayUsingComparator:^NSComparisonResult(
                NSString *a, NSString *b) {
                NSUInteger da = a.pathComponents.count;
                NSUInteger db = b.pathComponents.count;
                if (da != db)
                    return da < db ? NSOrderedAscending
                                   : NSOrderedDescending;
                return [a localizedStandardCompare:b];
            }];

        // Map each directory to a folder record and/or album.
        // Relative components from the container root: the first
        // component "LocalAlbum" is the container itself.
        NSMutableDictionary<NSString *, NSString *> *folderIDByDir =
            [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSString *> *albumIDByDir =
            [NSMutableDictionary dictionary];
        NSSet<NSString *> *tombstones = [self tombstonedDirs];
        for (NSString *dir in shallowFirst) {
            if ([dir isEqualToString:docsPath] ||
                [dir isEqualToString:basePath]) {
                if (mediaByDir[dir].count) albumIDByDir[dir] = @"";
                continue;
            }
            NSString *parentDir = [dir stringByDeletingLastPathComponent];
            NSString *leaf = dir.lastPathComponent;
            BOOL atRoot = [parentDir isEqualToString:basePath];
            // v4.96: internal root directories never become
            // records, empty or not; their media is 未分类.
            if (atRoot && [self isReservedRootDirName:leaf]) {
                if (mediaByDir[dir].count) albumIDByDir[dir] = @"";
                continue;
            }
            NSString *rel = [dir hasPrefix:
                [basePath stringByAppendingString:@"/"]]
                ? [dir substringFromIndex:basePath.length + 1] : nil;
            BOOL tombstoned = rel &&
                [tombstones containsObject:rel];
            if (![hasMediaBelow containsObject:dir]) {
                // Empty folder created in Files inside the
                // container shows as a folder in the app too,
                // unless it is an existing album's directory,
                // an internal-derived shell, a directory the
                // user deleted in the app, or a leftover shell
                // whose parent no longer maps to a folder.
                if (rel && !tombstoned &&
                    !(atRoot &&
                      [self isInternalDerivedRootDirName:leaf] &&
                      ![self folderIDForDocsDirPath:dir] &&
                      ![self albumIDForDocsDirPath:dir])) {
                    BOOL isAlbumDir = NO;
                    for (NSDictionary *a in self.mutableAlbums) {
                        NSString *p = [[self.docsBaseURL
                            URLByAppendingPathComponent:
                                [self docsDirNameForAlbumID:a[@"id"]]
                                           isDirectory:YES].path
                            stringByStandardizingPath];
                        if ([p isEqualToString:dir]) isAlbumDir = YES;
                    }
                    BOOL parentMapped = atRoot ||
                        folderIDByDir[parentDir] != nil;
                    if (!isAlbumDir && parentMapped &&
                        !albumIDByDir[parentDir]) {
                        NSString *parentFolderID0 =
                            folderIDByDir[parentDir] ?: @"";
                        NSString *fid0 =
                            [self folderIDForDocsDirPath:dir];
                        if (!fid0)
                            for (NSDictionary *f in
                                 self.mutableFolders) {
                                NSString *pid = [f[@"parentId"]
                                    isKindOfClass:[NSString class]]
                                    ? f[@"parentId"] : @"";
                                if (![f[@"private"] boolValue] &&
                                    [pid isEqualToString:
                                        parentFolderID0] &&
                                    [f[@"name"] isEqualToString:leaf]) {
                                    fid0 = f[@"id"]; break;
                                }
                            }
                        if (!fid0) {
                            fid0 = [self createFolderWithName:leaf
                                                     parentID:
                                                         parentFolderID0
                                                      private:NO
                                                        space:@"real"];
                            for (NSMutableDictionary *f in
                                 self.mutableFolders)
                                if ([f[@"id"] isEqualToString:fid0])
                                    f[@"scan"] = @YES;
                            changed = YES;
                        }
                        folderIDByDir[dir] = fid0;
                    }
                }
                continue;
            }
            // Media present: any tombstone for this directory
            // is void, the media wins.
            if (tombstoned) [self clearTombstoneDocsDirRel:rel];
            BOOL subHasMedia = NO;
            for (NSString *sub in subsByDir[dir])
                if ([hasMediaBelow containsObject:sub])
                    subHasMedia = YES;
            NSString *parentFolderID = folderIDByDir[parentDir] ?: @"";
            // Rule (v4.94): direct media only -> album;
            // media-bearing subfolders only -> folder; both ->
            // folder + same-name child album (below).
            if (subHasMedia) {
                // Folder layer; exact-dir match first so a
                // sanitised/de-duplicated directory name does
                // not duplicate its folder (v4.96).
                NSString *fid = [self folderIDForDocsDirPath:dir];
                if (!fid)
                    for (NSDictionary *f in self.mutableFolders) {
                        NSString *pid = [f[@"parentId"]
                            isKindOfClass:[NSString class]]
                            ? f[@"parentId"] : @"";
                        if (![f[@"private"] boolValue] &&
                            [pid isEqualToString:parentFolderID] &&
                            [f[@"name"] isEqualToString:leaf]) {
                            fid = f[@"id"]; break;
                        }
                    }
                if (!fid) {
                    fid = [self createFolderWithName:leaf
                                            parentID:parentFolderID
                                             private:NO
                                               space:@"real"];
                    for (NSMutableDictionary *f in
                         self.mutableFolders)
                        if ([f[@"id"] isEqualToString:fid])
                            f[@"scan"] = @YES;
                    changed = YES;
                }
                folderIDByDir[dir] = fid;
                if (mediaByDir[dir].count) {
                    // Direct media: child album of the same name.
                    NSDictionary *folder = [self folderWithID:fid];
                    NSString *aid = [self albumIDForScanName:
                        folder[@"name"] ?: leaf folderID:fid];
                    if (aid) albumIDByDir[dir] = aid;
                    changed = YES;
                }
            } else if (mediaByDir[dir].count) {
                // Innermost layer: album. Exact-dir match first
                // (album Media lives in Media相册/ etc.).
                NSString *aid = [self albumIDForDocsDirPath:dir];
                if (!aid)
                    aid = [self albumIDForScanName:leaf
                                          folderID:parentFolderID];
                if (aid) albumIDByDir[dir] = aid;
                changed = YES;
            }
        }
        // v4.98: ghost lookup index (basename|size -> records
        // whose file is gone). The old per-file linear scan of
        // every record made import O(n*m).
        NSMutableDictionary<NSString *, NSMutableArray *> *ghostByKey =
            [NSMutableDictionary dictionary];
        for (NSMutableDictionary *item in self.mutableItems) {
            NSString *fn = item[@"fileName"];
            if (![fn isKindOfClass:[NSString class]] || !fn.length)
                continue;
            if ([fm fileExistsAtPath:
                    [self urlForStoredName:fn].path]) continue;
            NSString *gk = [NSString stringWithFormat:@"%@|%lld",
                fn.lastPathComponent,
                [item[@"fileSize"] longLongValue]];
            NSMutableArray *bucket = ghostByKey[gk];
            if (!bucket) { bucket = [NSMutableArray array];
                           ghostByKey[gk] = bucket; }
            [bucket addObject:item];
        }
        // Import files, isolated per file, whole tree one pass.
        for (NSString *dir in shallowFirst) {
            if (moreWork) break;
            NSString *albumID = albumIDByDir[dir];
            if (!albumID) continue;
            NSArray<NSString *> *media = mediaByDir[dir];
            if (!media.count) continue;
            NSURL *targetDir = self.mediaInDocs
                ? [self docsDirURLForAlbumID:albumID] : self.mediaURL;
            [fm createDirectoryAtURL:targetDir
                withIntermediateDirectories:YES attributes:nil
                                      error:nil];
            for (NSString *name in media) {
                // v4.98: whole tree in ONE pass. The old
                // 10-per-pass chunk re-walked the tree, re-ran
                // reconcile/prune/place and saved+notified
                // (full UI reload) every 0.15s, so counts
                // crept up and the app stuttered. Registration
                // is now truly lightweight (below) and thumbs/
                // posters/dimensions backfill in background,
                // so one pass is seconds even for thousands.
                NSString *filePath =
                    [dir stringByAppendingPathComponent:name];
                if ([known containsObject:
                        [filePath stringByStandardizingPath]])
                    continue;
                NSString *relKey = [filePath hasPrefix:docsPath]
                    ? [filePath substringFromIndex:docsPath.length]
                    : filePath;
                if ([quarantine containsObject:relKey]) continue;
                NSDictionary *attrs =
                    [fm attributesOfItemAtPath:filePath error:nil];
                if (![attrs[NSFileSize] longLongValue]) continue;
                NSString *ext = name.pathExtension.lowercaseString;
                if ([ext isEqualToString:@"mov"]) {
                    BOOL pairedStill = NO;
                    for (NSString *other in media)
                        if (![other isEqualToString:name] &&
                            [[other stringByDeletingPathExtension]
                                isEqualToString:
                                    [name stringByDeletingPathExtension]] &&
                            ![self isVideoExtension:
                                other.pathExtension])
                            pairedStill = YES;
                    if (pairedStill) continue;
                }
                [d setObject:relKey forKey:@"la_scan_inprogress"];
                // v4.98: synchronize per file was a disk flush
                // per item; batch it (quarantine still works,
                // worst case re-imports a few after a crash).
                if (importedThisPass % 256 == 0) [d synchronize];
                @try {
                    NSURL *file = [NSURL fileURLWithPath:filePath];
                    NSURL *dest = [targetDir
                        URLByAppendingPathComponent:name];
                    if (![file.path isEqualToString:dest.path]) {
                        if ([fm fileExistsAtPath:dest.path]) {
                            NSString *stem =
                                [name stringByDeletingPathExtension];
                            int n = 2;
                            do {
                                dest = [targetDir
                                    URLByAppendingPathComponent:
                                    [NSString stringWithFormat:
                                        @"%@ (%d).%@", stem, n++,
                                        name.pathExtension]];
                            } while ([fm fileExistsAtPath:dest.path]);
                        }
                        if (![fm moveItemAtURL:file toURL:dest
                                         error:nil]) {
                            importedThisPass++;
                            [d removeObjectForKey:
                                @"la_scan_inprogress"];
                            continue;
                        }
                    }
                    NSString *pairedName = nil;
                    if (![self isVideoExtension:ext]) {
                        NSString *mov = [[name
                            stringByDeletingPathExtension]
                            stringByAppendingPathExtension:@"mov"];
                        NSString *movPath = [dir
                            stringByAppendingPathComponent:mov];
                        if (![mov isEqualToString:name] &&
                            [fm fileExistsAtPath:movPath] &&
                            ![known containsObject:
                                [movPath stringByStandardizingPath]]) {
                            NSURL *movDest = [targetDir
                                URLByAppendingPathComponent:mov];
                            if ([fm fileExistsAtPath:movDest.path] &&
                                ![movPath isEqualToString:
                                    movDest.path]) {
                                NSString *stem = [mov
                                    stringByDeletingPathExtension];
                                int n = 2;
                                do {
                                    movDest = [targetDir
                                        URLByAppendingPathComponent:
                                        [NSString stringWithFormat:
                                            @"%@ (%d).mov", stem, n++]];
                                } while ([fm fileExistsAtPath:
                                    movDest.path]);
                            }
                            if ([movPath isEqualToString:
                                    movDest.path] ||
                                [fm moveItemAtURL:
                                    [NSURL fileURLWithPath:movPath]
                                            toURL:movDest error:nil]) {
                                pairedName = self.mediaInDocs
                                    ? [self storedNameForAlbumID:albumID
                                        fileName:movDest.lastPathComponent]
                                    : movDest.lastPathComponent;
                                [known addObject:[movDest.path
                                    stringByStandardizingPath]];
                            }
                        }
                    }
                    NSString *stored = self.mediaInDocs
                        ? [self storedNameForAlbumID:albumID
                            fileName:dest.lastPathComponent]
                        : dest.lastPathComponent;
                    // Files-side move/rename: reassign the ghost
                    // record (same basename+size, old file gone)
                    // instead of importing a fresh item.
                    NSMutableDictionary *ghost = nil;
                    long long destSize = [attrs[NSFileSize]
                        longLongValue];
                    if (destSize > 0) {
                        NSString *gk = [NSString
                            stringWithFormat:@"%@|%lld", name,
                            destSize];
                        NSMutableArray *bucket = ghostByKey[gk];
                        if (bucket.count) {
                            ghost = bucket.firstObject;
                            [bucket removeObjectAtIndex:0];
                        }
                    }
                    if (ghost) {
                        ghost[@"albumId"] = albumID ?: @"";
                        ghost[@"fileName"] = stored;
                        if (pairedName)
                            ghost[@"pairedVideoName"] = pairedName;
                        changed = YES;
                        [known addObject:[dest.path
                            stringByStandardizingPath]];
                    } else {
                        NSString *itemID = [[NSUUID UUID] UUIDString];
                        if ([self registerItemID:itemID
                                        fileName:stored
                                         albumID:albumID
                                    originalName:name
                                      pairedName:pairedName]) {
                            changed = YES;
                            [known addObject:[dest.path
                                stringByStandardizingPath]];
                        }
                    }
                } @catch (NSException *e) {
                    (void)e;
                    [quarantine addObject:relKey];
                    [d setObject:quarantine.allObjects
                          forKey:@"la_scan_quarantine"];
                }
                [d removeObjectForKey:@"la_scan_inprogress"];
                importedThisPass++;
            }
        }

        // Remove empty shells (dropped tree outside the container,
        // stale album dirs), never roots/Thumbs/live structure.
        NSMutableSet<NSString *> *keep = [NSMutableSet setWithObjects:
            docsPath, basePath,
            [[self.docsBaseURL URLByAppendingPathComponent:@"Thumbs"
                                               isDirectory:YES].path
                stringByStandardizingPath], nil];
        if (self.mediaInDocs) {
            [keep addObject:[[self docsDirURLForAlbumID:@""].path
                stringByStandardizingPath]];
            for (NSDictionary *f in self.mutableFolders) {
                NSString *rel = [self docsDirNameForFolderID:f[@"id"]];
                if (rel.length)
                    [keep addObject:[[self.docsBaseURL
                        URLByAppendingPathComponent:rel
                                       isDirectory:YES].path
                        stringByStandardizingPath]];
            }
            for (NSDictionary *a in self.mutableAlbums) {
                NSString *p = [[self.docsBaseURL
                    URLByAppendingPathComponent:
                        [self docsDirNameForAlbumID:a[@"id"]]
                                   isDirectory:YES].path
                    stringByStandardizingPath];
                // Keep the album dir and its folder ancestors.
                while (p.length >= basePath.length) {
                    [keep addObject:p];
                    if ([p isEqualToString:basePath]) break;
                    p = [p stringByDeletingLastPathComponent];
                }
            }
        }
        for (NSString *dir in deepFirst) {
            if ([keep containsObject:dir]) continue;
            if (![dir hasPrefix:docsPath]) continue;
            if ([fm contentsOfDirectoryAtPath:dir error:nil].count)
                continue;
            [fm removeItemAtPath:dir error:nil];
        }
        if (self.mediaInDocs) {
            NSURL *mediaDir = [self.docsBaseURL
                URLByAppendingPathComponent:@"Media" isDirectory:YES];
            if (![fm contentsOfDirectoryAtPath:mediaDir.path
                                         error:nil].count)
                [fm removeItemAtURL:mediaDir error:nil];
        }
    } @catch (NSException *e) {
        (void)e; // scan must never take the app down
    }
    self.syncingDocs = NO;
    self.deferSave = NO;
    self.lightweightRegister = NO;
    if (changed) {
        @try { [self save]; } @catch (NSException *e) { (void)e; }
    }
    if (moreWork)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self syncDocumentsLayout];
        });
    else {
        [self backfillMissingThumbs]; // v4.95 covers for scan imports
        [self backfillMissingDimensions]; // v4.98 async, see below
    }
}
// Reuse or create the album for a scanned innermost folder;
// adopts a same-named top-level album (v4.91 flat import) into
// the folder instead of duplicating it.
- (NSString *)albumIDForScanName:(NSString *)name
                        folderID:(NSString *)folderID {
    // v4.96: a reserved root name is internal plumbing; its
    // media belongs to 未分类, never to a record of that name.
    if (!folderID.length && [self isReservedRootDirName:name])
        return @"";
    NSMutableDictionary *adopt = nil;
    for (NSMutableDictionary *a in self.mutableAlbums) {
        if ([a[@"private"] boolValue]) continue;
        if (![a[@"name"] isEqualToString:name]) continue;
        NSString *fid = [a[@"folderId"] isKindOfClass:[NSString class]]
            ? a[@"folderId"] : @"";
        if ([fid isEqualToString:folderID ?: @""]) return a[@"id"];
        if (!fid.length && !adopt) adopt = a;
    }
    if (adopt) {
        if (folderID.length) adopt[@"folderId"] = folderID;
        adopt[@"scan"] = @YES;
        return adopt[@"id"];
    }
    NSString *aid = [self createAlbumWithName:name private:NO
                                        space:@"real"
                                     folderID:folderID.length
                                                  ? folderID : nil];
    for (NSMutableDictionary *a in self.mutableAlbums)
        if ([a[@"id"] isEqualToString:aid]) a[@"scan"] = @YES;
    return aid;
}


// Move every file in srcDir to dstDir (rename; same volume).
// Returns moved names for rollback, or nil + error. A name that
// already exists at the destination keeps the destination copy
// and drops the source (same item re-imported via extension).
- (NSArray<NSString *> *)moveContentsOf:(NSURL *)srcDir
                                     to:(NSURL *)dstDir
                                  error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtURL:dstDir withIntermediateDirectories:YES
                  attributes:nil error:nil];
    NSMutableArray<NSString *> *moved = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:srcDir.path
                                                    error:nil]) {
        NSURL *src = [srcDir URLByAppendingPathComponent:name];
        NSURL *dst = [dstDir URLByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:src.path isDirectory:&isDir] && isDir)
            continue;
        if ([fm fileExistsAtPath:dst.path]) {
            // v4.98: identical = drop copy; different content
            // rename-avoids, never deletes the source.
            if ([self filesIdentical:src other:dst]) {
                [fm removeItemAtURL:src error:nil];
                continue;
            }
            dst = [self uniqueURLForURL:dst];
        }
        NSError *e = nil;
        if (![fm moveItemAtURL:src toURL:dst error:&e]) {
            if (error) *error = e;
            return nil;
        }
        [moved addObject:dst.lastPathComponent];
    }
    return moved;
}

- (void)rollbackMoved:(NSArray<NSString *> *)names
                 from:(NSURL *)dstDir to:(NSURL *)srcDir {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in names)
        [fm moveItemAtURL:[dstDir URLByAppendingPathComponent:name]
                    toURL:[srcDir URLByAppendingPathComponent:name]
                    error:nil];
}

// Extension inbox drain: when media lives in Documents, files
// the share extension wrote into the container move over.
- (void)drainExtensionInbox {
    // Media placement needs the loaded records (album folders),
    // so syncDocumentsLayout drains it after reload; thumbs are
    // flat and can move any time.
    if (!self.mediaInDocs || self.isExtension || self.migrating) return;
    [self moveContentsOf:[self.baseURL URLByAppendingPathComponent:@"Thumbs" isDirectory:YES]
                      to:[self.docsBaseURL URLByAppendingPathComponent:@"Thumbs" isDirectory:YES]
                   error:nil];
}

- (void)migrateMediaToDocuments:(BOOL)toDocuments
                     completion:(void (^)(BOOL, NSString *))completion {
    if (self.isExtension || !self.groupAvailable) {
        if (completion) completion(NO, @"共享容器不可用，无法切换存储位置");
        return;
    }
    if (toDocuments == self.mediaInDocs) {
        if (completion) completion(YES, nil);
        return;
    }
    self.migrating = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        __block NSError *error = nil;
        // Snapshot stored names so a failure restores records
        // exactly; moved files are moved back below.
        NSMutableArray<NSDictionary *> *snapshot = [NSMutableArray array];
        for (NSDictionary *item in self.mutableItems)
            [snapshot addObject:@{@"id": item[@"id"] ?: @"",
                @"fileName": item[@"fileName"] ?: @"",
                @"pairedVideoName": item[@"pairedVideoName"] ?: @"",
                @"origFileName": item[@"origFileName"] ?: @"",
                @"origPairedVideoName":
                    item[@"origPairedVideoName"] ?: @""}];
        NSMutableArray<NSArray<NSURL *> *> *movedPairs =
            [NSMutableArray array]; // @[src, dst]
        // v4.98: returns the actual destination (rename-avoided
        // on a same-name collision), nil on failure. Turning
        // the switch off flattens album folders into Media/, so
        // same basenames from different albums collided and the
        // old code deleted the source.
        NSURL *(^moveFile)(NSURL *, NSURL *) =
            ^NSURL *(NSURL *src, NSURL *dst) {
            if ([src.path isEqualToString:dst.path]) return dst;
            [fm createDirectoryAtURL:[dst URLByDeletingLastPathComponent]
                withIntermediateDirectories:YES attributes:nil error:nil];
            if (![fm fileExistsAtPath:src.path]) return dst;
            if ([fm fileExistsAtPath:dst.path]) {
                if ([self filesIdentical:src other:dst]) {
                    [fm removeItemAtURL:src error:nil];
                    return dst;
                }
                dst = [self uniqueURLForURL:dst];
            }
            NSError *e = nil;
            if (![fm moveItemAtURL:src toURL:dst error:&e]) {
                error = e; return nil;
            }
            [movedPairs addObject:@[src, dst]];
            return dst;
        };
        // Thumbs stay flat on both sides.
        NSURL *srcThumbs = [(toDocuments ? self.baseURL : self.docsBaseURL)
            URLByAppendingPathComponent:@"Thumbs" isDirectory:YES];
        NSURL *dstThumbs = [(toDocuments ? self.docsBaseURL : self.baseURL)
            URLByAppendingPathComponent:@"Thumbs" isDirectory:YES];
        NSArray *movedThumbs = [self moveContentsOf:srcThumbs
                                                 to:dstThumbs
                                              error:&error];
        if (movedThumbs) {
            for (NSMutableDictionary *item in self.mutableItems) {
                for (NSString *key in @[@"fileName", @"pairedVideoName",
                        @"origFileName", @"origPairedVideoName"]) {
                    NSString *name = item[key];
                    if (!name.length) continue;
                    NSString *base = [name lastPathComponent];
                    NSURL *src, *dst; NSString *newName;
                    if (toDocuments) {
                        src = [[self.baseURL
                            URLByAppendingPathComponent:@"Media"
                                            isDirectory:YES]
                            URLByAppendingPathComponent:base];
                        NSString *dir = [self
                            docsDirNameForAlbumID:item[@"albumId"] ?: @""];
                        newName = [NSString stringWithFormat:@"%@/%@",
                            dir, base];
                        dst = [self.docsBaseURL
                            URLByAppendingPathComponent:newName];
                    } else {
                        src = [self.docsBaseURL
                            URLByAppendingPathComponent:name];
                        newName = base;
                        dst = [[self.baseURL
                            URLByAppendingPathComponent:@"Media"
                                            isDirectory:YES]
                            URLByAppendingPathComponent:base];
                    }
                    NSURL *actual = moveFile(src, dst);
                    if (!actual) break;
                    if (toDocuments) {
                        NSString *base = [self.docsBaseURL.path
                            stringByStandardizingPath];
                        NSString *p = [actual.path
                            stringByStandardizingPath];
                        newName = [p hasPrefix:[base
                            stringByAppendingString:@"/"]]
                            ? [p substringFromIndex:base.length + 1]
                            : actual.lastPathComponent;
                    } else {
                        newName = actual.lastPathComponent;
                    }
                    item[key] = newName;
                }
                if (error) break;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.migrating = NO;
            if (error) {
                for (NSArray<NSURL *> *pair in
                        [movedPairs reverseObjectEnumerator])
                    [fm moveItemAtURL:pair[1] toURL:pair[0] error:nil];
                if (movedThumbs)
                    [self rollbackMoved:movedThumbs
                                   from:dstThumbs to:srcThumbs];
                for (NSDictionary *snap in snapshot) {
                    NSMutableDictionary *item =
                        [self mutableItemWithID:snap[@"id"]];
                    if (!item) continue;
                    for (NSString *key in @[@"fileName",
                            @"pairedVideoName", @"origFileName",
                            @"origPairedVideoName"])
                        if ([snap[key] length]) item[key] = snap[key];
                        else [item removeObjectForKey:key];
                }
                if (completion)
                    completion(NO, error.localizedDescription ?: @"迁移失败");
                return;
            }
            self.mediaInDocs = toDocuments;
            NSUserDefaults *suite = [[NSUserDefaults alloc]
                initWithSuiteName:self.resolvedGroupID];
            [suite setBool:toDocuments forKey:@"la_media_in_documents"];
            if (!toDocuments) {
                [fm removeItemAtURL:[self.docsBaseURL
                    URLByAppendingPathComponent:@"library.json"]
                    error:nil];
                // Album folders should be empty now; remove them
                // so Files stops showing stale album names. Any
                // unregistered user files inside stay put.
                for (NSString *name in [fm
                        contentsOfDirectoryAtPath:self.docsBaseURL.path
                                            error:nil]) {
                    NSURL *dir = [self.docsBaseURL
                        URLByAppendingPathComponent:name isDirectory:YES];
                    BOOL isDir = NO;
                    if ([fm fileExistsAtPath:dir.path
                                 isDirectory:&isDir] && isDir &&
                        ![fm contentsOfDirectoryAtPath:dir.path
                                                 error:nil].count)
                        [fm removeItemAtURL:dir error:nil];
                }
            }
            [self save]; // refresh sanitised index copy / notify
            if (toDocuments) [self syncDocumentsLayout];
            if (completion) completion(YES, nil);
        });
    });
}
- (NSURL *)metaURL { return [self.baseURL URLByAppendingPathComponent:@"library.json"]; }

// v4.93 index self-heal: a damaged/partially-written library.json
// (or records from a crashed import) must not crash launch.
// Wrong-typed fields, missing ids/names, duplicate ids, dangling
// album/folder references and folder-parent cycles are repaired
// or dropped here, before anything renders.
- (BOOL)sanitizeRecords {
    BOOL changed = NO;
    NSMutableSet<NSString *> *folderIDs = [NSMutableSet set];
    NSMutableArray *folders = [NSMutableArray array];
    for (NSMutableDictionary *f in self.mutableFolders) {
        if (![f[@"id"] isKindOfClass:[NSString class]] ||
            ![f[@"id"] length] ||
            [folderIDs containsObject:f[@"id"]]) {
            changed = YES; continue;
        }
        if (![f[@"name"] isKindOfClass:[NSString class]] ||
            ![f[@"name"] length]) {
            f[@"name"] = @"未命名文件夹"; changed = YES;
        }
        if (![f[@"parentId"] isKindOfClass:[NSString class]])
            [f removeObjectForKey:@"parentId"];
        [folderIDs addObject:f[@"id"]];
        [folders addObject:f];
    }
    for (NSMutableDictionary *f in folders) {
        NSString *pid = f[@"parentId"];
        if (pid.length && ![folderIDs containsObject:pid]) {
            [f removeObjectForKey:@"parentId"]; changed = YES;
        }
        // Break parent cycles.
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        NSString *cur = f[@"id"];
        while (cur.length) {
            if ([seen containsObject:cur]) {
                [f removeObjectForKey:@"parentId"];
                changed = YES; break;
            }
            [seen addObject:cur];
            NSDictionary *cf = nil;
            for (NSDictionary *x in folders)
                if ([x[@"id"] isEqualToString:cur]) { cf = x; break; }
            cur = [cf[@"parentId"] isKindOfClass:[NSString class]]
                ? cf[@"parentId"] : @"";
        }
    }
    if (folders.count != self.mutableFolders.count) changed = YES;
    self.mutableFolders = folders;

    NSMutableSet<NSString *> *albumIDs = [NSMutableSet set];
    NSMutableArray *albums = [NSMutableArray array];
    for (NSMutableDictionary *a in self.mutableAlbums) {
        if (![a[@"id"] isKindOfClass:[NSString class]] ||
            ![a[@"id"] length] ||
            [albumIDs containsObject:a[@"id"]]) {
            changed = YES; continue;
        }
        if (![a[@"name"] isKindOfClass:[NSString class]] ||
            ![a[@"name"] length]) {
            a[@"name"] = @"未命名相册"; changed = YES;
        }
        if (![a[@"folderId"] isKindOfClass:[NSString class]] ||
            ([a[@"folderId"] length] &&
             ![folderIDs containsObject:a[@"folderId"]])) {
            [a removeObjectForKey:@"folderId"]; changed = YES;
        }
        [albumIDs addObject:a[@"id"]];
        [albums addObject:a];
    }
    if (albums.count != self.mutableAlbums.count) changed = YES;
    self.mutableAlbums = albums;

    NSMutableSet<NSString *> *itemIDs = [NSMutableSet set];
    NSMutableArray *items = [NSMutableArray array];
    for (NSMutableDictionary *i in self.mutableItems) {
        if (![i[@"id"] isKindOfClass:[NSString class]] ||
            ![i[@"id"] length] ||
            [itemIDs containsObject:i[@"id"]] ||
            ![i[@"fileName"] isKindOfClass:[NSString class]] ||
            ![i[@"fileName"] length]) {
            changed = YES; continue;
        }
        if (![i[@"albumId"] isKindOfClass:[NSString class]] ||
            ([i[@"albumId"] length] &&
             ![albumIDs containsObject:i[@"albumId"]])) {
            i[@"albumId"] = @""; changed = YES;
        }
        for (NSString *key in @[@"pairedVideoName", @"origFileName",
                                @"origPairedVideoName", @"thumbName",
                                @"originalName", @"kind"])
            if (i[key] && ![i[key] isKindOfClass:[NSString class]]) {
                [i removeObjectForKey:key]; changed = YES;
            }
        [itemIDs addObject:i[@"id"]];
        [items addObject:i];
    }
    if (items.count != self.mutableItems.count) changed = YES;
    self.mutableItems = items;
    return changed;
}

- (void)reload {
    self.statsCache = nil;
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
    if ([self sanitizeRecords]) migrated = YES;
    // v4.96: drop junk records the scan made from internal
    // directories (未分类 / 未分类 (2) / Media相册 ...).
    if ([self cleanupReservedRecords]) migrated = YES;
    if (migrated) [self save];
    // v4.93: never scan synchronously on the launch path.
    [self scheduleDocumentsSync];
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
    if (self.deferSave) { self.statsCache = nil; return; }
    self.statsCache = nil;
    NSDictionary *root = @{
        @"version": @1,
        @"albums": self.mutableAlbums ?: @[],
        @"folders": self.mutableFolders ?: @[],
        @"items": self.mutableItems ?: @[],
        @"security": self.security ?: @{},
    };
    NSData *data = nil;
    @try {
        data = [NSJSONSerialization dataWithJSONObject:root
                                               options:NSJSONWritingPrettyPrinted
                                                 error:nil];
    } @catch (NSException *e) { (void)e; data = nil; }
    if (data) [data writeToURL:[self metaURL] atomically:YES];
    if (self.mediaInDocs && !self.isExtension) {
        // Sanitised index copy beside the media (no password
        // hashes) so a Files rescue keeps album structure.
        NSDictionary *pub = @{@"version": @1,
            @"albums": self.mutableAlbums ?: @[],
            @"folders": self.mutableFolders ?: @[],
            @"items": self.mutableItems ?: @[]};
        NSData *pubData = [NSJSONSerialization
            dataWithJSONObject:pub
                       options:NSJSONWritingPrettyPrinted error:nil];
        if (pubData) {
            [[NSFileManager defaultManager]
                createDirectoryAtURL:self.docsBaseURL
                withIntermediateDirectories:YES attributes:nil error:nil];
            [pubData writeToURL:[self.docsBaseURL
                URLByAppendingPathComponent:@"library.json"] atomically:YES];
        }
    }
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

- (NSDictionary *)stats {
    if (self.statsCache) return self.statsCache;
    // One pass for every album count/cover + scope counts.
    // Before v2.26 each sidebar row rescanned all items (and
    // cover lookup rescanned again), so rebuilding the sidebar
    // was O(albums x items) on the main thread.
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    NSMutableDictionary *covers = [NSMutableDictionary dictionary];
    NSMutableSet *privateIDs = [NSMutableSet set];
    for (NSDictionary *a in self.mutableAlbums)
        if ([a[@"private"] boolValue] && a[@"id"])
            [privateIDs addObject:a[@"id"]];
    NSUInteger all = 0, favs = 0, trash = 0;
    NSUInteger hidden = 0, hiddenReal = 0, hiddenDecoy = 0;
    NSMutableDictionary *albumByID = [NSMutableDictionary dictionary];
    for (NSDictionary *a in self.mutableAlbums)
        if (a[@"id"]) albumByID[a[@"id"]] = a;
    for (NSDictionary *i in self.mutableItems) {
        if ([i[@"deletedAt"] doubleValue] > 0) { trash++; continue; }
        NSString *aid = i[@"albumId"] ?: @"";
        if ([i[@"hidden"] boolValue]) {
            // v3.91: hidden items leave every normal count/cover;
            // the 已隐藏 scope is the recovery path. Private
            // hidden counts split by space so the sidebar row
            // never leaks them while locked.
            NSDictionary *album = albumByID[aid];
            if ([album[@"private"] boolValue]) {
                if ([album[@"space"] isEqualToString:@"decoy"])
                    hiddenDecoy++;
                else hiddenReal++;
            } else hidden++;
            continue;
        }
        counts[aid] = @([counts[aid] unsignedIntegerValue] + 1);
        NSDictionary *best = covers[aid];
        if (!best || [i[@"importedAt"] doubleValue] >
                     [best[@"importedAt"] doubleValue])
            covers[aid] = i;
        if (![privateIDs containsObject:aid]) {
            all++;
            if ([i[@"favorite"] boolValue]) favs++;
        }
    }
    // v3.79: chosen cover wins over newest when still in album.
    for (NSDictionary *a in self.mutableAlbums) {
        NSString *chosen = a[@"coverItemId"];
        if (!chosen.length) continue;
        for (NSDictionary *i in self.mutableItems) {
            if ([i[@"id"] isEqualToString:chosen] &&
                [i[@"albumId"] isEqualToString:a[@"id"]] &&
                ![i[@"deletedAt"] doubleValue] &&
                ![i[@"hidden"] boolValue]) {
                covers[a[@"id"]] = i;
                break;
            }
        }
    }
    self.statsCache = @{@"counts": counts, @"covers": covers,
                        @"all": @(all), @"favorites": @(favs),
                        @"trash": @(trash), @"hidden": @(hidden),
                        @"hiddenReal": @(hiddenReal),
                        @"hiddenDecoy": @(hiddenDecoy),
                        @"privateIDs": privateIDs};
    return self.statsCache;
}
- (NSUInteger)countForAlbumID:(NSString *)albumID {
    return [[self stats][@"counts"][albumID ?: @""] unsignedIntegerValue];
}
- (NSUInteger)countForScopeType:(NSString *)type {
    NSDictionary *st = [self stats];
    if ([type isEqualToString:@"trash"]) return [st[@"trash"] unsignedIntegerValue];
    if ([type isEqualToString:@"hidden"]) return [st[@"hidden"] unsignedIntegerValue];
    if ([type isEqualToString:@"favorites"]) return [st[@"favorites"] unsignedIntegerValue];
    // v4.42: sidebar 未分类 row count = empty-albumId items
    // (stats counts already exclude trashed/hidden).
    if ([type isEqualToString:@"uncategorized"])
        return [[st[@"counts"] objectForKey:@""] unsignedIntegerValue];
    return [st[@"all"] unsignedIntegerValue];
}
- (NSUInteger)countForHiddenUnlockMode:(LAUnlockMode)mode {
    NSDictionary *st = [self stats];
    NSUInteger n = [st[@"hidden"] unsignedIntegerValue];
    if (mode == LAUnlockReal)
        n += [st[@"hiddenReal"] unsignedIntegerValue];
    else if (mode == LAUnlockDecoy)
        n += [st[@"hiddenDecoy"] unsignedIntegerValue];
    return n;
}
- (NSDictionary *)coverItemForAlbumID:(NSString *)albumID {
    return [self stats][@"covers"][albumID ?: @""];
}
- (void)setCoverItemID:(NSString *)itemID forAlbumID:(NSString *)albumID {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (!a) return;
    if (itemID.length) a[@"coverItemId"] = itemID;
    else [a removeObjectForKey:@"coverItemId"];
    [self save];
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
    NSSet *privateIDs = [self stats][@"privateIDs"];
    NSMutableDictionary *albumByID = [NSMutableDictionary dictionary];
    for (NSDictionary *a in self.mutableAlbums)
        if (a[@"id"]) albumByID[a[@"id"]] = a;
    for (NSDictionary *i in self.mutableItems) {
        BOOL trashed = [i[@"deletedAt"] doubleValue] > 0;
        BOOL priv = [privateIDs containsObject:i[@"albumId"] ?: @""];
        if ([type isEqualToString:@"trash"]) {
            if (!trashed) continue;
        } else if ([type isEqualToString:@"hidden"]) {
            // v3.91 recovery scope: hidden only; private hidden
            // items appear only in their unlocked space.
            if (trashed || ![i[@"hidden"] boolValue]) continue;
            if (priv) {
                LAUnlockMode mode =
                    (LAUnlockMode)[scope[@"unlockMode"] integerValue];
                NSString *space = mode == LAUnlockDecoy ? @"decoy"
                    : (mode == LAUnlockReal ? @"real" : nil);
                NSDictionary *album = albumByID[i[@"albumId"] ?: @""];
                if (!space || ![album[@"space"] isEqualToString:space])
                    continue;
            }
        } else {
            if (trashed || [i[@"hidden"] boolValue]) continue;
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
    // Settings 一般·新建相册位置： top inserts at the head of the
    // list (sidebar shows albums in stored order), default appends.
    if ([LAAppSettings sharedSettings].newAlbumPosition == 1) {
        [self.mutableAlbums insertObject:a atIndex:0];
    } else {
        [self.mutableAlbums addObject:a];
    }
    [self save];
    if (self.mediaInDocs && !self.isExtension) {
        [self docsDirURLForAlbumID:albumID];
        [self clearTombstoneDocsDirRel:
            [self docsDirNameForAlbumID:albumID]];
    }
    return albumID;
}
- (void)renameAlbumID:(NSString *)albumID name:(NSString *)name {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (!a || !name.length) return;
    NSString *oldRel = self.mediaInDocs && !self.isExtension
        ? [self docsDirNameForAlbumID:albumID] : nil;
    a[@"name"] = name;
    [self save];
    // Move the Files directory with the rename (v4.96);
    // leaving the old shell behind let the scan resurrect it
    // as a folder with the old name.
    if (oldRel)
        [self moveDocsDirFromRel:oldRel
                           toRel:[self docsDirNameForAlbumID:albumID]];
    [self scheduleDocumentsSync];
}
- (void)setAlbumID:(NSString *)albumID pinned:(BOOL)pinned {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (a) { a[@"pinned"] = @(pinned); [self save]; }
}
- (void)setAlbumID:(NSString *)albumID folderID:(NSString *)folderID {
    NSMutableDictionary *a = [self mutableAlbumWithID:albumID];
    if (!a) return;
    NSString *oldRel = self.mediaInDocs && !self.isExtension
        ? [self docsDirNameForAlbumID:albumID] : nil;
    if (folderID) a[@"folderId"] = folderID; else [a removeObjectForKey:@"folderId"];
    [self save];
    if (oldRel)
        [self moveDocsDirFromRel:oldRel
                           toRel:[self docsDirNameForAlbumID:albumID]];
    [self scheduleDocumentsSync];
}
- (void)deleteAlbumID:(NSString *)albumID {
    if ([albumID isEqualToString:LAUncategorizedAlbumID]) return;
    NSDictionary *album = [self albumWithID:albumID];
    if (!album) return;
    BOOL priv = [album[@"private"] boolValue];
    double now = [[NSDate date] timeIntervalSince1970];
    NSString *dirName = self.mediaInDocs && !self.isExtension
        ? [self docsDirNameForAlbumID:albumID] : nil;
    for (NSMutableDictionary *i in self.mutableItems) {
        if (![i[@"albumId"] isEqualToString:albumID]) continue;
        if (priv) { i[@"deletedAt"] = @(now); }
        i[@"albumId"] = @"";
        // Files follow into 未分类 so the album folder can go;
        // private items keep their trash state, just relocated.
        [self placeItemFiles:i];
    }
    [self.mutableAlbums removeObject:(id)album];
    // v4.96: retire the Files directory too, or the scan
    // resurrects the deleted album from the leftover shell.
    if (dirName) [self retireDocsDirRel:dirName];
    [self save];
}

- (NSString *)createFolderWithName:(NSString *)name
                           private:(BOOL)isPrivate
                             space:(NSString *)space {
    return [self createFolderWithName:name parentID:nil
                              private:isPrivate space:space];
}
- (NSString *)createFolderWithName:(NSString *)name
                          parentID:(NSString *)parentID
                           private:(BOOL)isPrivate
                             space:(NSString *)space {
    NSString *folderID = [[NSUUID UUID] UUIDString];
    NSMutableDictionary *f = [@{
        @"id": folderID, @"name": name.length ? name : @"未命名文件夹",
        @"private": @(isPrivate), @"space": space ?: @"real",
        @"createdAt": @([[NSDate date] timeIntervalSince1970]),
    } mutableCopy];
    if (parentID.length) f[@"parentId"] = parentID;
    [self.mutableFolders addObject:f];
    [self save];
    // Bidirectional sync: a folder made in the app appears in
    // Files immediately, even while still empty.
    if (self.mediaInDocs && !self.isExtension && !isPrivate) {
        [self docsDirURLForFolderID:folderID];
        [self clearTombstoneDocsDirRel:
            [self docsDirNameForFolderID:folderID]];
    }
    return folderID;
}
- (void)renameFolderID:(NSString *)folderID name:(NSString *)name {
    for (NSMutableDictionary *f in self.mutableFolders) {
        if ([f[@"id"] isEqualToString:folderID] && name.length) {
            // Move the Files directory with the rename so an
            // empty folder renames in Files too, not just albums
            // under it via placeItemFiles. On a name conflict
            // the old shell is tombstoned (v4.96) instead of
            // being resurrected by the scan.
            NSString *oldRel = self.mediaInDocs && !self.isExtension
                ? [self docsDirNameForFolderID:folderID] : nil;
            f[@"name"] = name; [self save];
            if (oldRel.length)
                [self moveDocsDirFromRel:oldRel
                                   toRel:[self
                                       docsDirNameForFolderID:folderID]];
            [self scheduleDocumentsSync];
            return;
        }
    }
}
- (void)deleteFolderID:(NSString *)folderID {
    // Children move up to the deleted folder's parent.
    NSDictionary *folder = [self folderWithID:folderID];
    NSString *dirRel = self.mediaInDocs && !self.isExtension &&
        ![folder[@"private"] boolValue]
        ? [self docsDirNameForFolderID:folderID] : nil;
    NSString *parentID = folder[@"parentId"];
    if (![parentID isKindOfClass:[NSString class]]) parentID = nil;
    for (NSMutableDictionary *f in self.mutableFolders) {
        if ([f[@"parentId"] isEqualToString:folderID]) {
            if (parentID.length) f[@"parentId"] = parentID;
            else [f removeObjectForKey:@"parentId"];
        }
    }
    for (NSMutableDictionary *a in self.mutableAlbums) {
        if ([a[@"folderId"] isEqualToString:folderID]) {
            if (parentID.length) a[@"folderId"] = parentID;
            else [a removeObjectForKey:@"folderId"];
        }
    }
    NSMutableArray *keep = [NSMutableArray array];
    for (NSDictionary *f in self.mutableFolders)
        if (![f[@"id"] isEqualToString:folderID]) [keep addObject:f];
    self.mutableFolders = keep;
    [self save];
    // v4.96: retire the Files directory too, or the scan
    // resurrects the deleted folder from the leftover shell.
    if (dirRel.length) [self retireDocsDirRel:dirRel];
    [self scheduleDocumentsSync];
}

#pragma mark - Import

- (BOOL)isVideoExtension:(NSString *)ext {
    return [@[@"mov", @"mp4", @"m4v", @"avi", @"mkv", @"webm",
              @"ts", @"mts", @"m2ts", @"flv", @"wmv", @"3gp",
              @"mpg", @"mpeg", @"vob", @"asf"]
              containsObject:ext.lowercaseString];
}

- (NSString *)importFileAtURL:(NSURL *)srcURL
                      albumID:(NSString *)albumID
                 originalName:(NSString *)originalName {
    return [self importFileAtURL:srcURL pairedVideoURL:nil
                         albumID:albumID originalName:originalName];
}

- (NSString *)importFileAtURL:(NSURL *)srcURL
             pairedVideoURL:(NSURL *)pairedURL
                      albumID:(NSString *)albumID
                 originalName:(NSString *)originalName {
    albumID = albumID ?: @"";
    if (!srcURL || (albumID.length && ![self albumWithID:albumID])) return nil;
    NSString *ext = srcURL.pathExtension.lowercaseString;
    if (!ext.length) ext = @"jpg";
    NSString *itemID = [[NSUUID UUID] UUIDString];
    NSString *fileName = [self storedNameForAlbumID:albumID
        fileName:[NSString stringWithFormat:@"%@.%@", itemID, ext]];
    if (self.mediaInDocs) [self docsDirURLForAlbumID:albumID];
    NSURL *dest = [self urlForStoredName:fileName];
    NSError *err = nil;
    BOOL scoped = [srcURL startAccessingSecurityScopedResource];
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:srcURL toURL:dest error:&err];
    if (scoped) [srcURL stopAccessingSecurityScopedResource];
    if (!ok) return nil;
    NSString *pairedName = nil;
    if (pairedURL && ![self isVideoExtension:ext]) {
        NSString *pext = pairedURL.pathExtension.lowercaseString;
        if (!pext.length) pext = @"mov";
        pairedName = [self storedNameForAlbumID:albumID
            fileName:[NSString stringWithFormat:@"%@-live.%@", itemID, pext]];
        NSURL *pdest = [self urlForStoredName:pairedName];
        BOOL pscoped = [pairedURL startAccessingSecurityScopedResource];
        BOOL pok = [[NSFileManager defaultManager] copyItemAtURL:pairedURL
                                                           toURL:pdest error:nil];
        if (pscoped) [pairedURL stopAccessingSecurityScopedResource];
        if (!pok) pairedName = nil; // still import the still image
    }
    return [self registerItemID:itemID fileName:fileName albumID:albumID
                   originalName:originalName ?: srcURL.lastPathComponent
                    pairedName:pairedName];
}

- (NSString *)importImageData:(NSData *)data
                      albumID:(NSString *)albumID
                 originalName:(NSString *)originalName {
    albumID = albumID ?: @"";
    if (!data.length || (albumID.length && ![self albumWithID:albumID])) return nil;
    // Preserve GIF bytes as .gif (clipboard/paste path); anything
    // else keeps the historical .jpg naming.
    BOOL isGIF = data.length >= 6 &&
        (memcmp(data.bytes, "GIF87a", 6) == 0 ||
         memcmp(data.bytes, "GIF89a", 6) == 0);
    NSString *itemID = [[NSUUID UUID] UUIDString];
    NSString *fileName = [self storedNameForAlbumID:albumID
        fileName:[itemID stringByAppendingPathExtension:
                          isGIF ? @"gif" : @"jpg"]];
    if (self.mediaInDocs) [self docsDirURLForAlbumID:albumID];
    NSURL *dest = [self urlForStoredName:fileName];
    if (![data writeToURL:dest atomically:YES]) return nil;
    return [self registerItemID:itemID fileName:fileName albumID:albumID
                   originalName:originalName ?:
                       (isGIF ? @"粘贴的图片.gif" : @"粘贴的图片.jpg")
                    pairedName:nil];
}

- (void)importLivePhoto:(PHLivePhoto *)livePhoto
                albumID:(NSString *)albumID
           originalName:(NSString *)originalName
             completion:(void (^)(NSString *))completion {
    NSArray<PHAssetResource *> *resources =
        [PHAssetResource assetResourcesForLivePhoto:livePhoto];
    PHAssetResource *photo = nil, *paired = nil;
    for (PHAssetResource *r in resources) {
        if (r.type == PHAssetResourceTypePhoto) photo = r;
        else if (r.type == PHAssetResourceTypePairedVideo) paired = r;
    }
    if (!photo) { if (completion) completion(nil); return; }
    NSString *dir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *stillURL = [NSURL fileURLWithPath:
        [dir stringByAppendingPathComponent:
            photo.originalFilename.length ? photo.originalFilename : @"live.heic"]];
    NSURL *pairedURL = paired ? [NSURL fileURLWithPath:
        [dir stringByAppendingPathComponent:
            paired.originalFilename.length ? paired.originalFilename : @"live.mov"]]
                              : nil;
    dispatch_group_t group = dispatch_group_create();
    __block BOOL okPhoto = NO, okPaired = NO;
    dispatch_group_enter(group);
    [[PHAssetResourceManager defaultManager]
        writeDataForAssetResource:photo toFile:stillURL options:nil
        completionHandler:^(NSError *err) {
            okPhoto = err == nil;
            dispatch_group_leave(group);
        }];
    if (paired) {
        dispatch_group_enter(group);
        [[PHAssetResourceManager defaultManager]
            writeDataForAssetResource:paired toFile:pairedURL options:nil
            completionHandler:^(NSError *err) {
                okPaired = err == nil;
                dispatch_group_leave(group);
            }];
    }
    dispatch_group_notify(group, dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *itemID = nil;
        if (okPhoto) {
            itemID = [self importFileAtURL:stillURL
                          pairedVideoURL:okPaired ? pairedURL : nil
                                   albumID:albumID
                              originalName:originalName ?:
                                  stillURL.lastPathComponent];
        }
        [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
        if (completion) completion(itemID);
    });
}

- (NSString *)registerItemID:(NSString *)itemID
                    fileName:(NSString *)fileName
                     albumID:(NSString *)albumID
                originalName:(NSString *)originalName
                 pairedName:(NSString *)pairedName {
    NSURL *fileURL = [self urlForStoredName:fileName];
    BOOL isVideo = [self isVideoExtension:fileName.pathExtension];
    double now = [[NSDate date] timeIntervalSince1970];
    double createdAt = now;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil];
    if (attrs[NSFileCreationDate]) createdAt = [attrs[NSFileCreationDate] timeIntervalSince1970];
    long long size = [attrs[NSFileSize] longLongValue];

    CGFloat w = 0, h = 0;
    double duration = 0;
    UIImage *thumbSource = nil;
    BOOL isGIF = [fileName.pathExtension.lowercaseString isEqualToString:@"gif"];
    NSNumber *latitude = nil, *longitude = nil;
    if (!isVideo && !self.lightweightRegister) {
        // EXIF: capture date + GPS for the viewer title (v1.9).
        // v4.98: scan import skips EXIF (file date stands in);
        // per-file EXIF+thumb decode was the import cost.
        // Missing EXIF simply leaves createdAt as the file date and
        // no coordinates — a place name is never invented.
        CGImageSourceRef src = CGImageSourceCreateWithURL(
            (__bridge CFURLRef)fileURL, NULL);
        if (src) {
            NSDictionary *props = (__bridge_transfer NSDictionary *)
                CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
            CFRelease(src);
            NSDictionary *exif = props[(id)kCGImagePropertyExifDictionary];
            NSString *dto = exif[(id)kCGImagePropertyExifDateTimeOriginal];
            if ([dto isKindOfClass:[NSString class]] && dto.length >= 19) {
                NSDateFormatter *f = [[NSDateFormatter alloc] init];
                f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
                f.dateFormat = @"yyyy:MM:dd HH:mm:ss";
                NSDate *d = [f dateFromString:[dto substringToIndex:19]];
                if (d) createdAt = [d timeIntervalSince1970];
            }
            NSDictionary *gps = props[(id)kCGImagePropertyGPSDictionary];
            double lat = [gps[(id)kCGImagePropertyGPSLatitude] doubleValue];
            double lon = [gps[(id)kCGImagePropertyGPSLongitude] doubleValue];
            if ([gps[(id)kCGImagePropertyGPSLatitudeRef] isEqualToString:@"S"]) lat = -lat;
            if ([gps[(id)kCGImagePropertyGPSLongitudeRef] isEqualToString:@"W"]) lon = -lon;
            if ((lat != 0 || lon != 0) && fabs(lat) <= 90 && fabs(lon) <= 180) {
                latitude = @(lat);
                longitude = @(lon);
            }
        }
    }
    if (isVideo && self.lightweightRegister) {
        // v4.98: no AVURLAsset per file on scan import;
        // duration/dimensions/poster backfill in background.
    } else if (isVideo) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:nil];
        duration = CMTimeGetSeconds(asset.duration);
        if (!isfinite(duration)) duration = 0;
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (track) {
            CGSize s = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
            w = fabs(s.width); h = fabs(s.height);
        }
        if (self.lightweightRegister) {
            // Scan import: no synchronous frame extraction.
        } else {
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(LAThumbMaxPixel, LAThumbMaxPixel);
        CGImageRef cg = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(MIN(0.5, duration / 2), 600)
                                    actualTime:nil error:nil];
        if (cg) { thumbSource = [UIImage imageWithCGImage:cg]; CGImageRelease(cg); }
        }
    } else {
        // v4.92: downsampled thumbnail + header dimensions only.
        // Decoding the full image here (a dropped folder imports
        // on the launch path) could OOM on large photos.
        CGImageSourceRef src = CGImageSourceCreateWithURL(
            (__bridge CFURLRef)fileURL, NULL);
        if (src) {
            NSDictionary *props = (__bridge_transfer NSDictionary *)
                CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
            w = [props[(id)kCGImagePropertyPixelWidth] doubleValue];
            h = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
            NSInteger orient =
                [props[(id)kCGImagePropertyOrientation] integerValue];
            if (orient >= 5 && orient <= 8) {
                CGFloat t = w; w = h; h = t;
            }
            if (!self.lightweightRegister) {
                // v4.98: scan import reads header dimensions
                // only; thumbnail decode backfills async.
                NSDictionary *opts = @{
                    (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (id)kCGImageSourceThumbnailMaxPixelSize:
                        @(LAThumbMaxPixel),
                    (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                };
                CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(
                    src, 0, (__bridge CFDictionaryRef)opts);
                if (cg) {
                    thumbSource = [UIImage imageWithCGImage:cg];
                    CGImageRelease(cg);
                }
            }
            CFRelease(src);
        }
    }

    NSString *thumbName = @"";
    if (thumbSource) {
        UIImage *thumb = [self scaledImage:thumbSource maxSide:LAThumbMaxPixel];
        NSData *jpeg = UIImageJPEGRepresentation(thumb, 0.9);
        if (jpeg) {
            thumbName = [itemID stringByAppendingPathExtension:@"jpg"];
            [jpeg writeToURL:[self.thumbURL URLByAppendingPathComponent:thumbName] atomically:YES];
        }
    }

    NSMutableDictionary *record = [@{
        @"id": itemID, @"albumId": albumID, @"fileName": fileName,
        @"thumbName": thumbName,
        @"kind": isVideo ? @"video" : (isGIF ? @"gif" : @"image"),
        @"originalName": originalName ?: fileName, @"note": @"",
        @"favorite": @NO, @"createdAt": @(createdAt), @"importedAt": @(now),
        @"deletedAt": @0, @"width": @(w), @"height": @(h),
        @"duration": @(duration), @"fileSize": @(size),
    } mutableCopy];
    if (pairedName.length) {
        record[@"pairedVideoName"] = pairedName;
        NSDictionary *pa = [[NSFileManager defaultManager]
            attributesOfItemAtPath:[self urlForStoredName:pairedName]
                .path error:nil];
        record[@"pairedVideoSize"] = @([pa[NSFileSize] longLongValue]);
    }
    if (latitude && longitude) {
        record[@"latitude"] = latitude;
        record[@"longitude"] = longitude;
    }
    [self.mutableItems addObject:record];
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


+ (void)evictCachesForItemID:(NSString *)itemID {
    if (!itemID.length) return;
    for (NSNumber *tier in @[@512, @768, @1024])
        [[LAStore thumbCache] removeObjectForKey:
            [NSString stringWithFormat:@"%@|%@", itemID, tier]];
    [[LAStore thumbCache] removeObjectForKey:itemID];
    [[LAStore viewerImageCache] removeObjectForKey:itemID];
}

+ (void)removeExternalThumbCacheForItems:(NSArray<NSDictionary *> *)items {
    if (!items.count) return;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *item in items) {
        NSURL *url = LAExtThumbCacheURL(item);
        if (!url || [seen containsObject:url.path]) continue;
        [seen addObject:url.path];
        [urls addObject:url];
        [[LAStore thumbCache] removeObjectForKey:item[@"id"] ?: @""];
    }
    if (!urls.count) return;
    dispatch_async(dispatch_get_global_queue(
                       QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSURL *url in urls) [fm removeItemAtURL:url error:nil];
    });
}

- (BOOL)replaceItemID:(NSString *)itemID withFileAtURL:(NSURL *)srcURL {
    NSMutableDictionary *item = [self mutableItemWithID:itemID];
    if (!item || !srcURL) return NO;
    // v4.48: pre-edit snapshot for preview-cache removal below
    // (fileSize/kind change with the overwrite, so the old
    // preview key differs from the new one).
    NSDictionary *oldItem = [item copy];
    NSString *ext = srcURL.pathExtension.lowercaseString;
    if (!ext.length) ext = @"jpg";
    BOOL isVideo = [self isVideoExtension:ext];
    NSString *newName = [self storedNameForAlbumID:
        item[@"albumId"] ?: @""
        fileName:[NSString stringWithFormat:@"%@.%@", itemID, ext]];
    if (self.mediaInDocs) [self docsDirURLForAlbumID:item[@"albumId"] ?: @""];
    NSURL *dest = [self urlForStoredName:newName];
    NSFileManager *fm = [NSFileManager defaultManager];
    // Stage beside the destination, then swap: a failed copy
    // must never leave the original half-overwritten.
    NSURL *stage = [[dest URLByDeletingLastPathComponent]
        URLByAppendingPathComponent:
        [NSString stringWithFormat:@".replace-%@.%@",
            NSUUID.UUID.UUIDString, ext]];
    NSError *err = nil;
    if (![fm copyItemAtURL:srcURL toURL:stage error:&err]) return NO;
    // v4.34: keep the pre-edit original for 复原. Only the
    // first overwrite backs up, so revert always returns to
    // the true original, not the previous edit.
    if (![item[@"origFileName"] length] && [item[@"fileName"] length]) {
        NSString *oext = [item[@"fileName"] pathExtension].lowercaseString;
        if (!oext.length) oext = @"jpg";
        NSString *origName = [self storedNameForAlbumID:
            item[@"albumId"] ?: @""
            fileName:[NSString stringWithFormat:
            @"%@.orig.%@", itemID, oext]];
        if ([fm copyItemAtURL:[self urlForStoredName:item[@"fileName"]]
                        toURL:[self urlForStoredName:origName] error:nil]) {
            item[@"origFileName"] = origName;
            NSString *paired = item[@"pairedVideoName"];
            if (paired.length) {
                NSString *pext = paired.pathExtension.lowercaseString;
                if (!pext.length) pext = @"mov";
                NSString *origPaired = [self storedNameForAlbumID:
                    item[@"albumId"] ?: @""
                    fileName:[NSString stringWithFormat:
                    @"%@.orig-live.%@", itemID, pext]];
                if ([fm copyItemAtURL:[self urlForStoredName:paired]
                                toURL:[self urlForStoredName:origPaired]
                                error:nil])
                    item[@"origPairedVideoName"] = origPaired;
            }
        }
    }
    NSString *oldName = item[@"fileName"];
    if ([oldName isEqualToString:newName]) {
        [fm removeItemAtURL:dest error:nil];
        if (![fm moveItemAtURL:stage toURL:dest error:&err]) return NO;
    } else {
        if (![fm moveItemAtURL:stage toURL:dest error:&err]) {
            [fm removeItemAtURL:stage error:nil];
            return NO;
        }
        if (oldName.length)
            [fm removeItemAtURL:[self urlForStoredName:oldName]
                          error:nil];
    }
    // Edited still replaces a Live item as a plain still.
    NSString *paired = item[@"pairedVideoName"];
    if (paired.length) {
        [fm removeItemAtURL:[self urlForStoredName:paired] error:nil];
        [item removeObjectForKey:@"pairedVideoName"];
        [item removeObjectForKey:@"pairedVideoSize"];
    }
    item[@"fileName"] = newName;
    item[@"kind"] = isVideo ? @"video" : @"image";
    NSDictionary *attrs = [fm attributesOfItemAtPath:dest.path error:nil];
    item[@"fileSize"] = @([attrs[NSFileSize] longLongValue]);
    CGFloat w = 0, h = 0; double duration = 0;
    UIImage *thumbSource = nil;
    if (isVideo) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:dest options:nil];
        duration = CMTimeGetSeconds(asset.duration);
        if (!isfinite(duration)) duration = 0;
        AVAssetTrack *track =
            [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (track) {
            CGSize s = CGSizeApplyAffineTransform(track.naturalSize,
                                                  track.preferredTransform);
            w = fabs(s.width); h = fabs(s.height);
        }
        AVAssetImageGenerator *gen =
            [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(LAThumbMaxPixel, LAThumbMaxPixel);
        CGImageRef cg = [gen copyCGImageAtTime:
            CMTimeMakeWithSeconds(MIN(0.5, duration / 2), 600)
            actualTime:nil error:nil];
        if (cg) { thumbSource = [UIImage imageWithCGImage:cg]; CGImageRelease(cg); }
    } else {
        UIImage *img = [UIImage imageWithContentsOfFile:dest.path];
        if (img) {
            w = img.size.width * img.scale;
            h = img.size.height * img.scale;
            thumbSource = img;
        }
    }
    item[@"width"] = @(w); item[@"height"] = @(h);
    item[@"duration"] = @(duration);
    if (thumbSource) {
        UIImage *thumb = [self scaledImage:thumbSource maxSide:LAThumbMaxPixel];
        NSData *jpeg = UIImageJPEGRepresentation(thumb, 0.9);
        if (jpeg) {
            NSString *thumbName = [itemID stringByAppendingPathExtension:@"jpg"];
            [jpeg writeToURL:[self.thumbURL
                URLByAppendingPathComponent:thumbName] atomically:YES];
            item[@"thumbName"] = thumbName;
        }
    }
    [LAStore evictCachesForItemID:itemID];
    // v4.48: the cached autoplay preview shows the pre-edit
    // media; drop old- and new-key files so the grid
    // regenerates from the edited file. Covers revert too
    // (revertItemID reuses this path).
    LARemovePreviewCacheForItem(oldItem);
    LARemovePreviewCacheForItem([item copy]);
    [self save];
    return YES;
}

- (BOOL)hasOriginalBackupForItemID:(NSString *)itemID {
    NSDictionary *item = [self itemWithID:itemID];
    NSString *name = item[@"origFileName"];
    return name.length && [[NSFileManager defaultManager]
        fileExistsAtPath:[self urlForStoredName:name].path];
}
- (BOOL)revertItemID:(NSString *)itemID {
    NSMutableDictionary *item = [self mutableItemWithID:itemID];
    NSString *origName = item[@"origFileName"];
    if (!item || !origName.length) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *origURL = [self urlForStoredName:origName];
    if (![fm fileExistsAtPath:origURL.path]) return NO;
    // Reuse the overwrite path (metadata/thumb refresh); the
    // existing backup means it will not back up the edit.
    if (![self replaceItemID:itemID withFileAtURL:origURL]) return NO;
    item = [self mutableItemWithID:itemID];
    NSString *origPaired = item[@"origPairedVideoName"];
    if (origPaired.length) {
        NSString *pext = origPaired.pathExtension.lowercaseString;
        if (!pext.length) pext = @"mov";
        NSString *pairedName = [self storedNameForAlbumID:
            item[@"albumId"] ?: @""
            fileName:[NSString stringWithFormat:
            @"%@-live.%@", itemID, pext]];
        NSURL *pairedDest = [self urlForStoredName:pairedName];
        [fm removeItemAtURL:pairedDest error:nil];
        if ([fm copyItemAtURL:[self urlForStoredName:origPaired]
                        toURL:pairedDest error:nil]) {
            item[@"pairedVideoName"] = pairedName;
            NSDictionary *attrs = [fm attributesOfItemAtPath:
                pairedDest.path error:nil];
            item[@"pairedVideoSize"] = @([attrs[NSFileSize] longLongValue]);
        }
        [fm removeItemAtURL:[self urlForStoredName:origPaired]
                      error:nil];
        [item removeObjectForKey:@"origPairedVideoName"];
    }
    [fm removeItemAtURL:origURL error:nil];
    [item removeObjectForKey:@"origFileName"];
    [LAStore evictCachesForItemID:itemID];
    [self save];
    return YES;
}
- (BOOL)restoreItemID:(NSString *)itemID
      withFileAtURL:(NSURL *)srcURL
     pairedVideoURL:(NSURL *)pairedURL {
    if (![self replaceItemID:itemID withFileAtURL:srcURL]) return NO;
    if (!pairedURL) return YES;
    NSMutableDictionary *item = [self mutableItemWithID:itemID];
    if (!item) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *pext = pairedURL.pathExtension.lowercaseString;
    if (!pext.length) pext = @"mov";
    NSString *pairedName = [self storedNameForAlbumID:
        item[@"albumId"] ?: @""
        fileName:[NSString stringWithFormat:@"%@-live.%@",
            itemID, pext]];
    NSURL *dest = [self urlForStoredName:pairedName];
    [fm removeItemAtURL:dest error:nil];
    if (![fm copyItemAtURL:pairedURL toURL:dest error:nil]) return NO;
    item[@"pairedVideoName"] = pairedName;
    NSDictionary *attrs = [fm attributesOfItemAtPath:dest.path error:nil];
    item[@"pairedVideoSize"] = @([attrs[NSFileSize] longLongValue]);
    [LAStore evictCachesForItemID:itemID];
    [self save];
    return YES;
}
- (NSURL *)fileURLForItem:(NSDictionary *)item {
    // v2.24 external library: item points at the original file in
    // the user-picked folder (security scope kept open by
    // LALibraries); system-library items have no file URL.
    if ([item[@"externalPath"] length])
        return [NSURL fileURLWithPath:item[@"externalPath"]];
    return [self urlForStoredName:item[@"fileName"] ?: @""];
}
- (NSURL *)pairedVideoURLForItem:(NSDictionary *)item {
    NSString *name = item[@"pairedVideoName"];
    if (!name.length) return nil;
    NSURL *url = [self urlForStoredName:name];
    return [[NSFileManager defaultManager] fileExistsAtPath:url.path] ? url : nil;
}
+ (BOOL)isLiveItem:(NSDictionary *)item {
    return [item[@"pairedVideoName"] length] > 0 &&
           ![item[@"kind"] isEqualToString:@"video"];
}
+ (BOOL)isGIFItem:(NSDictionary *)item {
    return [item[@"kind"] isEqualToString:@"gif"] ||
           [[item[@"fileName"] pathExtension].lowercaseString
               isEqualToString:@"gif"];
}
- (void)setItemID:(NSString *)itemID placeName:(NSString *)placeName {
    NSMutableDictionary *i = [self mutableItemWithID:itemID];
    if (!i) return;
    if (placeName.length) i[@"placeName"] = placeName;
    else [i removeObjectForKey:@"placeName"];
    [self save];
}
- (NSURL *)thumbURLForItem:(NSDictionary *)item {
    NSString *name = item[@"thumbName"];
    // v4.95: scan-imported videos registered lightweight with an
    // empty thumbName; their poster lives (once generated) at the
    // conventional <id>.jpg, so covers/grid can find it.
    if (!name.length && [item[@"id"] length])
        name = [item[@"id"] stringByAppendingPathExtension:@"jpg"];
    if (!name.length) return nil;
    return [self.thumbURL URLByAppendingPathComponent:name];
}
+ (NSCache *)thumbCache {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 500; // v2.38: pinch across column counts keeps more thumbs resident, fewer blank reconfigures
        // 800px thumbs decode to ~1-2.6 MB each; 96 MB keeps a few
        // screens of 2-3 column grid resident without pressuring
        // the viewer (NSCache still evicts under memory pressure).
        cache.totalCostLimit = 256 * 1024 * 1024; // v4.40 bigger thumbs
    });
    return cache;
}
+ (NSUInteger)thumbCost:(UIImage *)image {
    CGFloat scale = image.scale;
    return (NSUInteger)(image.size.width * scale * image.size.height * scale * 4);
}

+ (NSCache *)viewerImageCache {
    static NSCache *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 24;
        cache.totalCostLimit = 384 * 1024 * 1024;
    });
    return cache;
}
+ (NSMutableDictionary<NSString *, NSOperation *> *)viewerPreloadOps {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
+ (NSMutableSet<NSString *> *)viewerPreloadPriorityKeys {
    static NSMutableSet *set; static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}
+ (NSOperationQueue *)viewerPreloadQueue {
    static NSOperationQueue *q; static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = [[NSOperationQueue alloc] init];
        q.maxConcurrentOperationCount = 1; // v5.41 was 3
        q.qualityOfService = NSQualityOfServiceUtility;
    });
    return q;
}
- (UIImage *)cachedViewerImageForItem:(NSDictionary *)item {
    NSString *key = item[@"id"];
    return key ? [[LAStore viewerImageCache] objectForKey:key] : nil;
}
- (void)preloadViewerImagesForItems:(NSArray<NSDictionary *> *)items {
    NSMutableSet<NSString *> *want = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *todo = [NSMutableArray array];
    for (NSDictionary *item in items) {
        if ([item[@"kind"] isEqualToString:@"video"] ||
            [LAStore isGIFItem:item]) continue;
        // v5.41: background neighbour preload never reads an
        // external provider file (may trigger a download);
        // finger-down single-item load still may.
        if (items.count > 1 && [item[@"externalPath"] length])
            continue;
        NSString *key = item[@"id"];
        if (!key || [want containsObject:key]) continue;
        [want addObject:key];
        if (![self cachedViewerImageForItem:item]) [todo addObject:item];
    }
    NSMutableDictionary *ops = [LAStore viewerPreloadOps];
    @synchronized (ops) {
        // Single-item call = finger-down priority load; it must
        // not cancel the visible-window preloads.
        for (NSString *key in items.count > 1 ? [ops.allKeys copy] : @[])
            if (![want containsObject:key] &&
                ![[LAStore viewerPreloadPriorityKeys]
                    containsObject:key]) {
                [ops[key] cancel]; // stale visible window
                [ops removeObjectForKey:key];
            }
    }
    CGSize screen = [UIScreen mainScreen].bounds.size;
    CGFloat native = [UIScreen mainScreen].nativeScale;
    CGSize target = CGSizeMake(screen.width * native,
                               screen.height * native);
    for (NSDictionary *item in todo) {
        NSString *key = item[@"id"];
        @synchronized (ops) { if (ops[key]) continue; }
        __weak typeof(self) weakSelf = self;
        __block UIImage *loaded = nil;
        __weak NSBlockOperation *weakOp = nil;
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
            if (weakOp.isCancelled) {
                @synchronized (ops) {
                    [ops removeObjectForKey:key];
                    [[LAStore viewerPreloadPriorityKeys]
                        removeObject:key];
                }
                return;
            }
            if ([item[@"phAssetID"] length]) {
                PHAsset *asset = [PHAsset
                    fetchAssetsWithLocalIdentifiers:@[item[@"phAssetID"]]
                                            options:nil].firstObject;
                if (asset) {
                    PHImageRequestOptions *o =
                        [[PHImageRequestOptions alloc] init];
                    // v5.41: preload never triggers an iCloud
                    // download; undownloaded neighbours simply
                    // stay unpreloaded.
                    o.networkAccessAllowed = NO;
                    o.deliveryMode =
                        PHImageRequestOptionsDeliveryModeHighQualityFormat;
                    dispatch_semaphore_t sem =
                        dispatch_semaphore_create(0);
                    [[PHImageManager defaultManager]
                        requestImageForAsset:asset targetSize:target
                                 contentMode:PHImageContentModeAspectFit
                                     options:o
                               resultHandler:^(UIImage *r,
                                               NSDictionary *info) {
                        if ([info[PHImageResultIsDegradedKey] boolValue])
                            return; // never cache degraded
                        loaded = r;
                        dispatch_semaphore_signal(sem);
                    }];
                    NSDate *deadline =
                        [NSDate dateWithTimeIntervalSinceNow:15];
                    while (dispatch_semaphore_wait(sem,
                               dispatch_time(DISPATCH_TIME_NOW,
                                             500 * NSEC_PER_MSEC)) != 0) {
                        if (weakOp.isCancelled ||
                            [deadline timeIntervalSinceNow] < 0)
                            break;
                    }
                }
            } else {
                loaded = LADownsampledImage([weakSelf fileURLForItem:item],
                                         MAX(target.width, target.height));
            }
            // v2.93: force decode here (preload queue), so the
            // fly-in first frame does not pay decode/upload on
            // the main thread (open hitch).
            if (loaded)
                loaded = [loaded imageByPreparingForDisplay] ?: loaded;
            if (loaded)
                [[LAStore viewerImageCache] setObject:loaded forKey:key
                    cost:[LAStore thumbCost:loaded]];
            @synchronized (ops) {
                [ops removeObjectForKey:key];
                [[LAStore viewerPreloadPriorityKeys]
                    removeObject:key];
            }
        }];
        weakOp = op;
        if (items.count == 1) {
            // Finger-down: jump the serial queue.
            op.queuePriority = NSOperationQueuePriorityVeryHigh;
            op.qualityOfService = NSQualityOfServiceUserInitiated;
            @synchronized (ops) {
                [[LAStore viewerPreloadPriorityKeys] addObject:key];
            }
        } else {
            op.queuePriority = NSOperationQueuePriorityLow;
        }
        @synchronized (ops) { ops[key] = op; }
        [[LAStore viewerPreloadQueue] addOperation:op];
    }
}
// v5.41 poster tiers: long edge 512 (many columns) / 768 /
// 1024 (few columns, large cells stay clear). The old single
// 1600px local / 960-1800px system / 1200px external posters
// cost ~7.7MB each decoded, so a screenful of video posters
// alone pressured memory and compositing under the players.
// Cache keys carry the tier; a larger tier already resident
// always wins, a smaller one upgrades on the next load.
+ (NSInteger)thumbTierForTargetLongEdge:(CGFloat)target {
    if (target > 0)
        return target <= 512 ? 512 : target <= 768 ? 768 : 1024;
    NSInteger cols = MAX(1, [LAAppSettings sharedSettings].columns);
    return cols >= 6 ? 512 : cols >= 4 ? 768 : 1024;
}
+ (NSString *)thumbCacheKeyForItemID:(NSString *)itemID
                                tier:(NSInteger)tier {
    return [NSString stringWithFormat:@"%@|%ld", itemID, (long)tier];
}
- (UIImage *)cachedThumbnailForItem:(NSDictionary *)item
                       atLeastTier:(NSInteger)tier {
    NSString *key = item[@"id"];
    if (!key) return nil;
    for (NSNumber *t in @[@1024, @768, @512]) {
        if (t.integerValue < tier) continue;
        UIImage *img = [[LAStore thumbCache] objectForKey:
            [LAStore thumbCacheKeyForItemID:key tier:t.integerValue]];
        if (img) return img;
    }
    return nil;
}
- (void)storeThumbnail:(UIImage *)image
               forItem:(NSDictionary *)item tier:(NSInteger)tier {
    if (!image || !item[@"id"]) return;
    // v5.41 background pre-decode: first display must not pay
    // decode/upload on the main thread.
    UIImage *prepared = [image imageByPreparingForDisplay] ?: image;
    [[LAStore thumbCache] setObject:prepared
        forKey:[LAStore thumbCacheKeyForItemID:item[@"id"] tier:tier]
          cost:[LAStore thumbCost:prepared]];
}
- (UIImage *)cachedThumbnailForItem:(NSDictionary *)item {
    return [self cachedThumbnailForItem:item atLeastTier:512];
}
- (UIImage *)thumbnailForItem:(NSDictionary *)item {
    UIImage *cached = [self cachedThumbnailForItem:item];
    if (cached) return cached;
    // Synchronous path (covers/posters only): read the pre-generated
    // thumbnail file. Never decode the original here (4.5.5).
    if ([item[@"phAssetID"] length]) return nil; // async only
    if ([item[@"externalPath"] length] &&
        ![item[@"kind"] isEqualToString:@"video"]) {
        NSURL *cacheURL = LAExtThumbCacheURL(item);
        UIImage *img = cacheURL
            ? LADownsampledImage(cacheURL, 1024) : nil;
        if (!img) {
            img = LADownsampledImage([self fileURLForItem:item],
                                     LAExtThumbMaxPixel);
            LAExtThumbCacheWrite(cacheURL, img);
            if (img) img = [self scaledImage:img maxSide:1024];
        }
        [self storeThumbnail:img forItem:item tier:1024];
        return img;
    }
    NSURL *url = [self thumbURLForItem:item];
    UIImage *img = url ? LADownsampledImage(url, 1024) : nil;
    [self storeThumbnail:img forItem:item tier:1024];
    return img;
}
+ (NSMutableOrderedSet<NSUUID *> *)cancelledThumbLoads {
    static NSMutableOrderedSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableOrderedSet orderedSet]; });
    return set;
}
// v5.50: poster decode runs on a capped queue (4 lanes)
// instead of unbounded global UserInitiated dispatch, so a
// screenful of new cells + prefetch cannot flood every core
// and starve thumbnail-player startup. Prefetch ops run at
// Utility QoS / Low priority on the same queue.
+ (NSOperationQueue *)thumbDecodeQueue {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = 4;
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
        queue.name = @"la.thumbDecode";
    });
    return queue;
}
// v5.41 dedupe: itemID|tier -> {callbacks: [{token, block}],
// reqID: NSNumber}. Prefetch + cell + cover asking for the
// same poster share one decode/PhotoKit request.
+ (NSMutableDictionary<NSString *, NSMutableDictionary *> *)thumbInFlight {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
// v5.51: read-only diagnostic snapshot (summary-time only).
+ (NSDictionary<NSString *, NSNumber *> *)thumbDiagSnapshot {
    NSUInteger inFlight = 0;
    @synchronized ([LAStore thumbInFlight]) {
        inFlight = [LAStore thumbInFlight].count;
    }
    NSOperationQueue *q = [LAStore thumbDecodeQueue];
    NSUInteger exec = 0;
    for (NSOperation *op in q.operations)
        if (op.isExecuting) exec++;
    return @{@"posterInFlight": @(inFlight),
             @"posterQ": @(q.operationCount),
             @"posterExec": @(exec)};
}

- (void)cancelThumbnailLoad:(NSUUID *)token {
    if (!token) return;
    NSNumber *reqID = nil;
    @synchronized ([LAStore thumbInFlight]) {
        // v5.50: the set only covers the finish-snapshot race
        // (cancel already filters the callback list), and a
        // token whose callback was filtered never comes back
        // through finish to be removed -- it leaked forever.
        // Bound it FIFO; evicting a very old token can at
        // worst deliver one stale poster, which cells reject
        // by itemID.
        NSMutableOrderedSet<NSUUID *> *cancelled =
            [LAStore cancelledThumbLoads];
        [cancelled addObject:token];
        while (cancelled.count > 256)
            [cancelled removeObjectAtIndex:0];
        NSMutableDictionary *inFlight = [LAStore thumbInFlight];
        for (NSString *key in inFlight.allKeys.copy) {
            NSMutableDictionary *entry = inFlight[key];
            NSMutableArray *callbacks = entry[@"callbacks"];
            NSUInteger before = callbacks.count;
            [callbacks filterUsingPredicate:
                [NSPredicate predicateWithBlock:
                    ^BOOL(NSDictionary *cb, NSDictionary *bindings) {
                        return ![cb[@"token"] isEqual:token];
                    }]];
            if (callbacks.count == before) continue;
            if (!callbacks.count) {
                reqID = entry[@"reqID"];
                [inFlight removeObjectForKey:key];
            }
            break;
        }
    }
    // v2.28: actually cancel the PhotoKit request, not just
    // drop the completion -- invisible cells must stop costing
    // decode/network while scrolling or switching libraries.
    // (Only when no other caller still wants this poster.)
    if (reqID)
        [[PHImageManager defaultManager]
            cancelImageRequest:(PHImageRequestID)reqID.intValue];
}
- (NSUUID *)loadThumbnailForItem:(NSDictionary *)item
                      completion:(void (^)(UIImage * _Nullable))completion {
    return [self loadThumbnailForItem:item targetLongEdge:0
                           completion:completion];
}
- (NSUUID *)loadThumbnailForItem:(NSDictionary *)item
                 targetLongEdge:(CGFloat)targetLongEdge
                      completion:(void (^)(UIImage * _Nullable))completion {
    return [self loadThumbnailForItem:item
                     targetLongEdge:targetLongEdge
                         background:NO completion:completion];
}
- (NSUUID *)loadThumbnailForItem:(NSDictionary *)item
                 targetLongEdge:(CGFloat)targetLongEdge
                     background:(BOOL)background
                      completion:(void (^)(UIImage * _Nullable))completion {
    NSUUID *token = [NSUUID UUID];
    NSInteger tier = [LAStore thumbTierForTargetLongEdge:targetLongEdge];
    UIImage *cached = [self cachedThumbnailForItem:item atLeastTier:tier];
    if (cached) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); });
        return token;
    }
    NSString *flightKey = item[@"id"]
        ? [LAStore thumbCacheKeyForItemID:item[@"id"] tier:tier]
        : token.UUIDString;
    void (^callback)(UIImage *) = completion
        ?: ^(UIImage *image) {};
    NSMutableDictionary *entry = nil;
    @synchronized ([LAStore thumbInFlight]) {
        entry = [LAStore thumbInFlight][flightKey];
        if (entry) {
            [entry[@"callbacks"] addObject:
                @{@"token": token, @"block": [callback copy]}];
            // v5.50: a visible caller joining a prefetch load
            // boosts it out of Utility so the cell is not
            // stuck behind background work.
            NSOperation *op = entry[@"op"];
            if (!background && op && !op.isExecuting) {
                op.qualityOfService =
                    NSQualityOfServiceUserInitiated;
                op.queuePriority = NSOperationQueuePriorityHigh;
            }
            return token; // deduped into the in-flight load
        }
        entry = [@{@"callbacks": [NSMutableArray arrayWithObject:
            @{@"token": token, @"block": [callback copy]}]}
            mutableCopy];
        [LAStore thumbInFlight][flightKey] = entry;
    }
    // Fan-out; final=NO for a degraded system delivery that a
    // final delivery will follow.
    void (^finish)(UIImage *, BOOL) = ^(UIImage *image, BOOL final) {
        NSArray *callbacks;
        @synchronized ([LAStore thumbInFlight]) {
            callbacks = [entry[@"callbacks"] copy];
            if (final &&
                [LAStore thumbInFlight][flightKey] == entry)
                [[LAStore thumbInFlight] removeObjectForKey:flightKey];
        }
        if (!callbacks.count) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableArray *deliver = [NSMutableArray array];
            @synchronized ([LAStore thumbInFlight]) {
                for (NSDictionary *cb in callbacks) {
                    if ([[LAStore cancelledThumbLoads]
                            containsObject:cb[@"token"]]) {
                        if (final)
                            [[LAStore cancelledThumbLoads]
                                removeObject:cb[@"token"]];
                        continue;
                    }
                    [deliver addObject:cb[@"block"]];
                }
            }
            for (void (^block)(UIImage *) in deliver)
                if (block) block(image);
        });
    };
    BOOL (^entryWanted)(void) = ^BOOL {
        @synchronized ([LAStore thumbInFlight]) {
            return [entry[@"callbacks"] count] > 0;
        }
    };
    // v5.50: local/external poster work goes on the capped
    // decode queue, and cancellation is checked when the op
    // actually starts -- previously a cancelled load still
    // decoded, scaled and wrote cache at UserInitiated.
    void (^enqueueDecode)(void (^)(void)) = ^(void (^work)(void)) {
        NSBlockOperation *op =
            [NSBlockOperation blockOperationWithBlock:^{
                if (!entryWanted()) {
                    finish(nil, YES);
                    return;
                }
                work();
            }];
        op.qualityOfService = background
            ? NSQualityOfServiceUtility
            : NSQualityOfServiceUserInitiated;
        op.queuePriority = background
            ? NSOperationQueuePriorityLow
            : NSOperationQueuePriorityHigh;
        @synchronized ([LAStore thumbInFlight]) {
            entry[@"op"] = op;
        }
        [[LAStore thumbDecodeQueue] addOperation:op];
    };
    NSURL *thumbURL = [self thumbURLForItem:item];
    NSURL *fileURL = [self fileURLForItem:item];
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    if ([item[@"phAssetID"] length]) {
        // System library thumbnail via PhotoKit (async, cached).
        PHFetchResult<PHAsset *> *found =
            [PHAsset fetchAssetsWithLocalIdentifiers:@[item[@"phAssetID"]]
                                             options:nil];
        PHAsset *asset = found.firstObject;
        if (!asset) {
            finish(nil, YES);
            return token;
        }
        PHImageRequestOptions *opts = [[PHImageRequestOptions alloc] init];
        opts.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
        opts.resizeMode = PHImageRequestOptionsResizeModeExact;
        opts.networkAccessAllowed = YES;
        // v5.41: tier long edge (512/768/1024) at the original
        // aspect (v2.92: square AspectFill crop jumped geometry
        // on fly-in/out). v2.83: degraded must never overwrite
        // the final; track the best delivery per request.
        CGFloat thumbPx = tier;
        CGFloat assetW = asset.pixelWidth, assetH = asset.pixelHeight;
        CGSize thumbTarget = CGSizeMake(thumbPx, thumbPx);
        if (assetW > 0 && assetH > 0) {
            CGFloat sc = thumbPx / MAX(assetW, assetH);
            thumbTarget = CGSizeMake(MAX(1, round(assetW * sc)),
                                     MAX(1, round(assetH * sc)));
        }
        __block CGFloat bestThumbArea = 0;
        __block BOOL thumbFinalDelivered = NO;
        PHImageRequestID reqID = [[PHImageManager defaultManager]
            requestImageForAsset:asset
                      targetSize:thumbTarget
                     contentMode:PHImageContentModeAspectFit
                         options:opts
                   resultHandler:^(UIImage *img, NSDictionary *info) {
            BOOL degraded =
                [info[PHImageResultIsDegradedKey] boolValue];
            CGFloat area = img ? img.size.width * img.scale *
                                 img.size.height * img.scale : 0;
            BOOL accept = NO;
            @synchronized ([LAStore thumbInFlight]) {
                if ([entry[@"callbacks"] count] && img &&
                    area >= bestThumbArea * 0.99 &&
                    !(degraded && thumbFinalDelivered)) {
                    accept = YES;
                    bestThumbArea = MAX(bestThumbArea, area);
                    if (!degraded) thumbFinalDelivered = YES;
                }
            }
            if (!entryWanted()) return;
            if (accept && img && !degraded)
                [self storeThumbnail:img forItem:item tier:tier];
            if (accept || !img)
                finish(img, !degraded);
            else if (!degraded)
                finish(nil, YES);
        }];
        BOOL cancelNow = NO;
        @synchronized ([LAStore thumbInFlight]) {
            entry[@"reqID"] = @(reqID);
            cancelNow = ![entry[@"callbacks"] count];
        }
        if (cancelNow)
            [[PHImageManager defaultManager] cancelImageRequest:reqID];
        return token;
    }
    if ([item[@"externalPath"] length] && isVideo) {
        enqueueDecode(^{
            NSURL *cacheURL = LAExtThumbCacheURL(item);
            UIImage *thumb = cacheURL
                ? LADownsampledImage(cacheURL, tier) : nil;
            if (!thumb) {
                if (!entryWanted()) { finish(nil, YES); return; }
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:nil];
                AVAssetImageGenerator *gen =
                    [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
                gen.appliesPreferredTrackTransform = YES;
                gen.maximumSize = CGSizeMake(LAExtThumbMaxPixel,
                                             LAExtThumbMaxPixel);
                CGImageRef cg = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(0.1, 600)
                                            actualTime:nil error:nil];
                UIImage *full = nil;
                if (cg) { full = [UIImage imageWithCGImage:cg]; CGImageRelease(cg); }
                LAExtThumbCacheWrite(cacheURL, full);
                thumb = full ? [self scaledImage:full maxSide:tier] : nil;
            }
            [self storeThumbnail:thumb forItem:item tier:tier];
            finish(thumb, YES);
        });
        return token;
    }
    if ([item[@"externalPath"] length]) {
        // External stills via the disk thumb cache (1200px on
        // disk, tier decode in memory).
        enqueueDecode(^{
            NSURL *cacheURL = LAExtThumbCacheURL(item);
            UIImage *thumb = cacheURL
                ? LADownsampledImage(cacheURL, tier) : nil;
            if (!thumb) {
                UIImage *full = LADownsampledImage(fileURL,
                                                   LAExtThumbMaxPixel);
                LAExtThumbCacheWrite(cacheURL, full);
                thumb = full ? [self scaledImage:full maxSide:tier] : nil;
            }
            [self storeThumbnail:thumb forItem:item tier:tier];
            finish(thumb, YES);
        });
        return token;
    }
    enqueueDecode(^{
        BOOL thumbExists = thumbURL &&
            [[NSFileManager defaultManager] fileExistsAtPath:thumbURL.path];
        // Old/small thumbs regenerate from the original once,
        // in the background, when this tier needs more than
        // the thumb file holds; scrolling never blocks on it.
        CGFloat thumbMax = thumbExists ? LAImageMaxPixel(thumbURL) : 0;
        BOOL stale = thumbExists && thumbMax < tier - 1 &&
            (isVideo || LAImageMaxPixel(fileURL) > thumbMax + 1);
        UIImage *thumb = nil;
        if (thumbExists && !stale) {
            thumb = LADownsampledImage(thumbURL, tier);
        }
        if (!thumb && !isVideo) {
            UIImage *full = LADownsampledImage(fileURL, LAThumbMaxPixel);
            if (full && thumbURL && (!thumbExists || stale)) {
                NSData *jpeg = UIImageJPEGRepresentation(full, 0.9);
                [jpeg writeToURL:thumbURL atomically:YES];
            }
            thumb = full ? [self scaledImage:full maxSide:tier] : nil;
        }
        if (!thumb && thumbExists) { // video poster fallback
            thumb = LADownsampledImage(thumbURL, tier);
        }
        if (!thumb && isVideo) {
            // v4.95: lightweight scan import skipped poster
            // generation; extract one frame here (background) and
            // persist it so covers and later loads have a poster.
            if (!entryWanted()) { finish(nil, YES); return; }
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL
                                                    options:nil];
            double dur = CMTimeGetSeconds(asset.duration);
            if (!isfinite(dur)) dur = 0;
            AVAssetImageGenerator *gen =
                [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
            gen.appliesPreferredTrackTransform = YES;
            gen.maximumSize = CGSizeMake(LAThumbMaxPixel,
                                         LAThumbMaxPixel);
            CGImageRef cg = [gen copyCGImageAtTime:
                CMTimeMakeWithSeconds(MIN(0.5, dur / 2), 600)
                actualTime:nil error:nil];
            UIImage *full = nil;
            if (cg) { full = [UIImage imageWithCGImage:cg];
                      CGImageRelease(cg); }
            if (full && thumbURL) {
                NSData *jpeg = UIImageJPEGRepresentation(full, 0.9);
                [jpeg writeToURL:thumbURL atomically:YES];
            }
            thumb = full ? [self scaledImage:full maxSide:tier] : nil;
        }
        [self storeThumbnail:thumb forItem:item tier:tier];
        finish(thumb, YES);
    });
    return token;
}


// v4.95: albums whose newest item is a scan-imported video had
// no cover (lightweight register, empty thumbName, no poster
// file). Generate missing posters in the background, chunked,
// then notify so sidebar covers/grid refresh.
- (void)backfillMissingThumbs {
    if (self.isExtension || self.thumbBackfillRunning) return;
    if (!self.thumbBackfillFailed)
        self.thumbBackfillFailed = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *missing = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSDictionary *item in self.mutableItems) {
        if ([item[@"deletedAt"] doubleValue] > 0) continue;
        if ([item[@"phAssetID"] length] ||
            [item[@"externalPath"] length]) continue;
        // v5.41 negative cache: unreadable items are not
        // re-probed every pass (see dimensions below).
        if (item[@"id"] &&
            [self.thumbBackfillFailed containsObject:item[@"id"]])
            continue;
        NSURL *t = [self thumbURLForItem:item];
        if (t && ![fm fileExistsAtPath:t.path])
            [missing addObject:[item copy]];
        if (missing.count >= 200) break;
    }
    if (!missing.count) return;
    self.thumbBackfillRunning = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSUInteger done = 0;
        NSMutableSet<NSString *> *doneIDs = [NSMutableSet set];
        for (NSDictionary *item in missing) {
            NSURL *t = [self thumbURLForItem:item];
            NSURL *fileURL = [self fileURLForItem:item];
            if (!t || !fileURL) continue;
            [fm createDirectoryAtURL:self.thumbURL
                withIntermediateDirectories:YES attributes:nil
                                      error:nil];
            UIImage *thumb = nil;
            if ([item[@"kind"] isEqualToString:@"video"]) {
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL
                                                        options:nil];
                double dur = CMTimeGetSeconds(asset.duration);
                if (!isfinite(dur)) dur = 0;
                AVAssetImageGenerator *gen = [AVAssetImageGenerator
                    assetImageGeneratorWithAsset:asset];
                gen.appliesPreferredTrackTransform = YES;
                gen.maximumSize = CGSizeMake(LAThumbMaxPixel,
                                             LAThumbMaxPixel);
                CGImageRef cg = [gen copyCGImageAtTime:
                    CMTimeMakeWithSeconds(MIN(0.5, dur / 2), 600)
                    actualTime:nil error:nil];
                if (cg) { thumb = [UIImage imageWithCGImage:cg];
                          CGImageRelease(cg); }
            } else {
                thumb = LADownsampledImage(fileURL, LAThumbMaxPixel);
            }
            if (thumb) {
                NSData *jpeg = UIImageJPEGRepresentation(
                    [self scaledImage:thumb maxSide:LAThumbMaxPixel],
                    0.9);
                if ([jpeg writeToURL:t atomically:YES]) {
                    done++;
                    if (item[@"id"]) [doneIDs addObject:item[@"id"]];
                    [self storeThumbnail:
                        [self scaledImage:thumb maxSide:1024]
                                 forItem:item tier:1024];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.thumbBackfillRunning = NO;
            for (NSDictionary *item in missing)
                if (item[@"id"] &&
                    ![doneIDs containsObject:item[@"id"]])
                    [self.thumbBackfillFailed addObject:item[@"id"]];
            if (done) {
                self.statsCache = nil;
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:LAStoreDidChangeNotification
                                  object:self];
            }
            // v5.41: keep draining only while chunks succeed;
            // an all-failure chunk used to recurse forever.
            if (done && missing.count >= 200)
                [self backfillMissingThumbs];
        });
    });
}

- (void)backfillMissingDimensions {
    // v4.98: background. Scan-imported videos carry no
    // duration/dimensions; probing thousands on the main
    // thread (old code, also at launch) froze the UI.
    // v5.41: re-entry guard + failure negative cache. The old
    // code recursed whenever a full 500 chunk was queued --
    // with >=500 unreadable items it probed, rewrote the
    // index and reloaded the grid forever.
    if (self.dimensionBackfillRunning) return;
    if (!self.dimensionBackfillFailed)
        self.dimensionBackfillFailed = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *jobs = [NSMutableArray array];
    for (NSDictionary *item in self.mutableItems) {
        if (item[@"id"] &&
            [self.dimensionBackfillFailed containsObject:item[@"id"]])
            continue;
        BOOL noDims = [item[@"width"] doubleValue] <= 0 ||
                      [item[@"height"] doubleValue] <= 0;
        BOOL noDur = [item[@"kind"] isEqualToString:@"video"] &&
                     [item[@"duration"] doubleValue] <= 0;
        if (!noDims && !noDur) continue;
        NSURL *url = [self fileURLForItem:item];
        if (url && item[@"id"])
            [jobs addObject:@{@"id": item[@"id"], @"url": url,
                              @"kind": item[@"kind"] ?: @""}];
        if (jobs.count >= 500) break;
    }
    if (!jobs.count) return;
    self.dimensionBackfillRunning = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableDictionary *updates = [NSMutableDictionary dictionary];
        for (NSDictionary *job in jobs) {
            @autoreleasepool {
                NSURL *url = job[@"url"];
                CGFloat w = 0, h = 0; double dur = 0;
                if ([job[@"kind"] isEqualToString:@"video"]) {
                    AVURLAsset *asset =
                        [AVURLAsset URLAssetWithURL:url options:nil];
                    dur = CMTimeGetSeconds(asset.duration);
                    if (!isfinite(dur)) dur = 0;
                    AVAssetTrack *track = [asset
                        tracksWithMediaType:AVMediaTypeVideo].firstObject;
                    if (track) {
                        CGSize sz = CGSizeApplyAffineTransform(
                            track.naturalSize, track.preferredTransform);
                        w = fabs(sz.width); h = fabs(sz.height);
                    }
                } else {
                    CGImageSourceRef src = CGImageSourceCreateWithURL(
                        (__bridge CFURLRef)url, NULL);
                    if (src) {
                        NSDictionary *props =
                            (__bridge_transfer NSDictionary *)
                            CGImageSourceCopyPropertiesAtIndex(
                                src, 0, NULL);
                        CFRelease(src);
                        w = [props[(id)kCGImagePropertyPixelWidth]
                                doubleValue];
                        h = [props[(id)kCGImagePropertyPixelHeight]
                                doubleValue];
                        NSInteger o = [props[
                            (id)kCGImagePropertyOrientation]
                            integerValue];
                        if (o >= 5 && o <= 8) {
                            CGFloat t = w; w = h; h = t;
                        }
                    }
                }
                if (w > 0 && h > 0)
                    updates[job[@"id"]] = @{@"w": @(w), @"h": @(h),
                                            @"d": @(dur)};
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.dimensionBackfillRunning = NO;
            for (NSDictionary *job in jobs)
                if (!updates[job[@"id"]])
                    [self.dimensionBackfillFailed addObject:job[@"id"]];
            BOOL changed = NO;
            for (NSString *iid in updates) {
                NSMutableDictionary *item =
                    [self mutableItemWithID:iid];
                if (!item) continue;
                item[@"width"] = updates[iid][@"w"];
                item[@"height"] = updates[iid][@"h"];
                if ([updates[iid][@"d"] doubleValue] > 0)
                    item[@"duration"] = updates[iid][@"d"];
                changed = YES;
            }
            if (changed) [self save];
            // Recurse only on progress (see above).
            if (updates.count && jobs.count >= 500)
                [self backfillMissingDimensions];
        });
    });
}

- (NSString *)contentHashForItem:(NSDictionary *)item {
    NSURL *url = [self fileURLForItem:item];
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    if (!handle) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    while (YES) {
        @autoreleasepool {
            NSData *chunk = [handle readDataOfLength:1024 * 1024];
            if (!chunk.length) break;
            CC_SHA256_Update(&ctx, chunk.bytes, (CC_LONG)chunk.length);
        }
    }
    [handle closeFile];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

#pragma mark - Item operations

- (void)moveItemIDs:(NSArray<NSString *> *)itemIDs toAlbumID:(NSString *)albumID {
    albumID = albumID ?: @"";
    if (albumID.length && ![self albumWithID:albumID]) return;
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (i) {
            i[@"albumId"] = albumID; i[@"deletedAt"] = @0;
            [self placeItemFiles:i];
        }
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
- (void)setItemIDs:(NSArray<NSString *> *)itemIDs hidden:(BOOL)hidden {
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (i) i[@"hidden"] = @(hidden);
    }
    [self save];
}
- (NSUInteger)duplicateItemIDs:(NSArray<NSString *> *)itemIDs {
    NSUInteger done = 0;
    // Snapshot records first: import appends to mutableItems.
    NSMutableArray<NSDictionary *> *srcs = [NSMutableArray array];
    for (NSString *itemID in itemIDs) {
        NSDictionary *i = [self itemWithID:itemID];
        if (i) [srcs addObject:[i copy]];
    }
    for (NSDictionary *src in srcs) {
        NSString *newID = [self importFileAtURL:[self fileURLForItem:src]
            pairedVideoURL:[self pairedVideoURLForItem:src]
                   albumID:src[@"albumId"] ?: @""
              originalName:src[@"originalName"]];
        if (!newID) continue;
        NSMutableDictionary *n = [self mutableItemWithID:newID];
        if (n) {
            n[@"favorite"] = src[@"favorite"] ?: @NO;
            n[@"hidden"] = src[@"hidden"] ?: @NO;
            n[@"note"] = src[@"note"] ?: @"";
            if ([src[@"createdAt"] doubleValue] > 0)
                n[@"createdAt"] = src[@"createdAt"];
        }
        done++;
    }
    if (done) [self save];
    return done;
}
- (void)trashItemIDs:(NSArray<NSString *> *)itemIDs {
    [[LAAppSettings sharedSettings] clearPendingDeleteSource:@"local"
                                                     itemIDs:itemIDs];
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
        [self placeItemFiles:i];
    }
    [self save];
}
- (void)purgeItemIDs:(NSArray<NSString *> *)itemIDs {
    [[LAAppSettings sharedSettings] clearPendingDeleteSource:@"local"
                                                     itemIDs:itemIDs];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *itemID in itemIDs) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        if (!i) continue;
        // v4.48: permanent delete also drops the autoplay
        // preview cache. trashItemIDs deliberately does not:
        // 最近删除 is recoverable and its grid still plays it.
        LARemovePreviewCacheForItem([i copy]);
        [LAStore evictCachesForItemID:itemID];
        [fm removeItemAtURL:[self fileURLForItem:i] error:nil];
        NSURL *paired = [self pairedVideoURLForItem:i];
        if (paired) [fm removeItemAtURL:paired error:nil];
        NSURL *thumb = [self thumbURLForItem:i];
        if (thumb) [fm removeItemAtURL:thumb error:nil];
        for (NSString *key in @[@"origFileName",
                                @"origPairedVideoName"])
            if ([i[key] length])
                [fm removeItemAtURL:[self urlForStoredName:i[key]]
                              error:nil];
        [self.mutableItems removeObject:i];
    }
    [self save];
}
- (void)setItemID:(NSString *)itemID note:(NSString *)note {
    NSMutableDictionary *i = [self mutableItemWithID:itemID];
    if (i) { i[@"note"] = note ?: @""; [self save]; }
}
// v4.98: rename syncs the actual file on disk (Files is the
// source of truth; batch rename used to change only the
// record, so Files kept the old names). Two-phase: every
// file first moves to a temp name in its own folder, then to
// its final name, so swaps/chains inside one batch cannot
// collide; final names rename-avoid, never overwrite.
// Paired/orig files follow the same stem.
- (NSInteger)renameItemsWithNames:(NSDictionary<NSString *, NSString *> *)names {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *jobs = [NSMutableArray array];
    for (NSString *itemID in names) {
        NSMutableDictionary *i = [self mutableItemWithID:itemID];
        NSString *name = names[itemID];
        if (!i || !name.length) continue;
        [jobs addObject:[@{@"item": i, @"name": name} mutableCopy]];
    }
    // Phase 1: park every file at a temp name.
    for (NSMutableDictionary *job in jobs) {
        NSMutableDictionary *i = job[@"item"];
        NSMutableDictionary *parked = [NSMutableDictionary dictionary];
        for (NSString *key in @[@"fileName", @"pairedVideoName",
                                @"origFileName",
                                @"origPairedVideoName"]) {
            NSString *stored = i[key];
            if (![stored isKindOfClass:[NSString class]] ||
                !stored.length) continue;
            NSURL *src = [self urlForStoredName:stored];
            if (![fm fileExistsAtPath:src.path]) continue;
            NSString *tmpName = [NSString stringWithFormat:
                @".la-rename-%@.%@", NSUUID.UUID.UUIDString,
                stored.pathExtension];
            NSURL *tmp = [[src URLByDeletingLastPathComponent]
                URLByAppendingPathComponent:tmpName];
            if ([fm moveItemAtURL:src toURL:tmp error:nil])
                parked[key] = tmp;
        }
        job[@"parked"] = parked;
    }
    // Phase 2: final names.
    NSInteger n = 0;
    for (NSDictionary *job in jobs) {
        NSMutableDictionary *i = job[@"item"];
        NSString *name = job[@"name"];
        NSDictionary *parked = job[@"parked"];
        NSString *stem = [name stringByDeletingPathExtension];
        NSString *finalMain = nil;
        for (NSString *key in @[@"fileName", @"pairedVideoName",
                                @"origFileName",
                                @"origPairedVideoName"]) {
            NSURL *tmp = parked[key];
            NSString *stored = i[key];
            if (!tmp || ![stored isKindOfClass:[NSString class]])
                continue;
            NSString *ext = stored.pathExtension;
            NSString *want = ext.length
                ? [stem stringByAppendingPathExtension:ext] : stem;
            NSURL *dst = [[tmp URLByDeletingLastPathComponent]
                URLByAppendingPathComponent:want];
            dst = [self uniqueURLForURL:dst];
            if (![fm moveItemAtURL:tmp toURL:dst error:nil]) {
                // Roll back to the original stored name.
                NSURL *back = [self urlForStoredName:stored];
                dst = [self uniqueURLForURL:back];
                [fm moveItemAtURL:tmp toURL:dst error:nil];
            }
            // Stored name keeps its directory prefix.
            NSString *dir = [stored stringByDeletingLastPathComponent];
            i[key] = dir.length && ![dir isEqualToString:@"."]
                ? [dir stringByAppendingPathComponent:
                      dst.lastPathComponent]
                : dst.lastPathComponent;
            if ([key isEqualToString:@"fileName"])
                finalMain = dst.lastPathComponent;
        }
        i[@"originalName"] = finalMain ?: name;
        n++;
    }
    if (n) [self save];
    return n;
}
- (void)setItemID:(NSString *)itemID originalName:(NSString *)name {
    if (itemID && name.length)
        [self renameItemsWithNames:@{itemID: name}];
}
- (void)setItemID:(NSString *)itemID createdAt:(NSTimeInterval)createdAt {
    NSMutableDictionary *i = [self mutableItemWithID:itemID];
    if (i) { i[@"createdAt"] = @(createdAt); [self save]; }
}
- (unsigned long long)totalMediaBytes {
    unsigned long long total = 0;
    for (NSDictionary *i in self.mutableItems)
        total += [i[@"fileSize"] unsignedLongLongValue] +
                 [i[@"pairedVideoSize"] unsignedLongLongValue];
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


#pragma mark - Storage breakdown & backup (Settings 数据）

- (NSDictionary *)storageBreakdown {
    unsigned long long photoBytes = 0, videoBytes = 0;
    NSUInteger photos = 0, videos = 0;
    for (NSDictionary *i in self.mutableItems) {
        if ([i[@"kind"] isEqualToString:@"video"]) {
            videos++;
            videoBytes += [i[@"fileSize"] unsignedLongLongValue];
        } else {
            photos++;
            photoBytes += [i[@"fileSize"] unsignedLongLongValue] +
                          [i[@"pairedVideoSize"] unsignedLongLongValue];
        }
    }
    unsigned long long thumbBytes = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [fm contentsOfDirectoryAtPath:self.thumbURL.path
                                                   error:nil]) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:
            [self.thumbURL.path stringByAppendingPathComponent:name] error:nil];
        thumbBytes += [attrs[NSFileSize] unsignedLongLongValue];
    }
    return @{@"photoBytes": @(photoBytes), @"videoBytes": @(videoBytes),
             @"thumbBytes": @(thumbBytes),
             @"photos": @(photos), @"videos": @(videos)};
}

// Minimal ZIP writer/reader (stored entries on write; stored +
// raw-deflate on read via zlib). No third-party
// dependency, and backup files stay plain zips the user can inspect.
static uint32_t LACRC32(NSData *data) {
    static uint32_t table[256];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t n = 0; n < 256; n++) {
            uint32_t c = n;
            for (int k = 0; k < 8; k++)
                c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            table[n] = c;
        }
    });
    uint32_t crc = 0xFFFFFFFFu;
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++)
        crc = table[(crc ^ bytes[i]) & 0xFF] ^ (crc >> 8);
    return crc ^ 0xFFFFFFFFu;
}
static void LAAppend16(NSMutableData *d, uint16_t v) {
    uint8_t b[2] = {v & 0xFF, (v >> 8) & 0xFF};
    [d appendBytes:b length:2];
}
static void LAAppend32(NSMutableData *d, uint32_t v) {
    uint8_t b[4] = {v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF};
    [d appendBytes:b length:4];
}
static uint16_t LARead16(const uint8_t *p) { return p[0] | (p[1] << 8); }
static uint32_t LARead32(const uint8_t *p) {
    return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24);
}

- (BOOL)exportBackupToURL:(NSURL *)url error:(NSError **)error {
    return [self exportBackupToURL:url progress:nil error:error];
}
- (BOOL)exportBackupToURL:(NSURL *)url
                 progress:(void (^)(double))progress
                    error:(NSError **)error {
    // Sanitised metadata: albums/folders/items only. The security
    // section (password hashes) is never exported.
    NSDictionary *root = @{
        @"version": @1,
        @"albums": self.mutableAlbums ?: @[],
        @"folders": self.mutableFolders ?: @[],
        @"items": self.mutableItems ?: @[],
    };
    NSData *meta = [NSJSONSerialization dataWithJSONObject:root
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:error];
    if (!meta) return NO;
    NSMutableArray<NSArray *> *entries = [NSMutableArray array]; // name, data
    [entries addObject:@[@"library.json", meta]];
    NSFileManager *fm = [NSFileManager defaultManager];
    // Media entries keyed by basename (zip layout unchanged
    // whether files sit flat or in album folders).
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *item in self.mutableItems)
        for (NSString *key in @[@"fileName", @"pairedVideoName",
                @"origFileName", @"origPairedVideoName"]) {
            NSString *name = item[key];
            if (!name.length || [seen containsObject:name]) continue;
            [seen addObject:name];
            NSData *data = [NSData dataWithContentsOfURL:
                [self urlForStoredName:name]];
            if (data) [entries addObject:@[[NSString
                stringWithFormat:@"Media/%@", [name lastPathComponent]],
                data]];
        }
    for (NSString *name in [fm contentsOfDirectoryAtPath:
            self.thumbURL.path error:nil]) {
        NSData *data = [NSData dataWithContentsOfURL:
            [self.thumbURL URLByAppendingPathComponent:name]];
        if (data) [entries addObject:@[[NSString
            stringWithFormat:@"Thumbs/%@", name], data]];
    }
    NSMutableData *zip = [NSMutableData data];
    NSMutableData *central = [NSMutableData data];
    unsigned long long totalBytes = 0, doneBytes = 0;
    for (NSArray *entry in entries)
        totalBytes += ((NSData *)entry[1]).length;
    for (NSArray *entry in entries) {
        if (progress && totalBytes)
            progress((double)doneBytes / totalBytes);
        doneBytes += ((NSData *)entry[1]).length;
        NSData *nameData = [entry[0] dataUsingEncoding:NSUTF8StringEncoding];
        NSData *data = entry[1];
        uint32_t crc = LACRC32(data);
        uint32_t offset = (uint32_t)zip.length;
        LAAppend32(zip, 0x04034b50); LAAppend16(zip, 20); LAAppend16(zip, 0x0800);
        LAAppend16(zip, 0); // stored
        LAAppend16(zip, 0); LAAppend16(zip, 0x21); // time/date (1980-01-01)
        LAAppend32(zip, crc);
        LAAppend32(zip, (uint32_t)data.length);
        LAAppend32(zip, (uint32_t)data.length);
        LAAppend16(zip, (uint16_t)nameData.length); LAAppend16(zip, 0);
        [zip appendData:nameData];
        [zip appendData:data];

        LAAppend32(central, 0x02014b50); LAAppend16(central, 20);
        LAAppend16(central, 20); LAAppend16(central, 0x0800);
        LAAppend16(central, 0); LAAppend16(central, 0); LAAppend16(central, 0x21);
        LAAppend32(central, crc);
        LAAppend32(central, (uint32_t)data.length);
        LAAppend32(central, (uint32_t)data.length);
        LAAppend16(central, (uint16_t)nameData.length);
        LAAppend16(central, 0); LAAppend16(central, 0); LAAppend16(central, 0);
        LAAppend16(central, 0); LAAppend32(central, 0);
        LAAppend32(central, offset);
        [central appendData:nameData];
    }
    uint32_t centralOffset = (uint32_t)zip.length;
    [zip appendData:central];
    LAAppend32(zip, 0x06054b50); LAAppend16(zip, 0); LAAppend16(zip, 0);
    LAAppend16(zip, (uint16_t)entries.count);
    LAAppend16(zip, (uint16_t)entries.count);
    LAAppend32(zip, (uint32_t)central.length);
    LAAppend32(zip, centralOffset);
    LAAppend16(zip, 0);
    if (progress) progress(1);
    return [zip writeToURL:url options:NSDataWritingAtomic error:error];
}

// Parse a zip into name -> data. Only stored/deflate entries;
// anything else (or a malformed archive) returns nil.
static NSDictionary<NSString *, NSData *> *LAUnzip(NSData *zip) {
    if (zip.length < 22) return nil;
    const uint8_t *bytes = zip.bytes;
    NSInteger eocd = -1;
    for (NSInteger i = (NSInteger)zip.length - 22; i >= 0; i--) {
        if (LARead32(bytes + i) == 0x06054b50) { eocd = i; break; }
    }
    if (eocd < 0) return nil;
    uint16_t count = LARead16(bytes + eocd + 10);
    uint32_t pos = LARead32(bytes + eocd + 16);
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (uint16_t n = 0; n < count; n++) {
        if (pos + 46 > zip.length || LARead32(bytes + pos) != 0x02014b50)
            return nil;
        uint16_t method = LARead16(bytes + pos + 10);
        uint32_t compSize = LARead32(bytes + pos + 20);
        uint32_t rawSize = LARead32(bytes + pos + 24);
        uint16_t nameLen = LARead16(bytes + pos + 28);
        uint16_t extraLen = LARead16(bytes + pos + 30);
        uint16_t commentLen = LARead16(bytes + pos + 32);
        uint32_t localOffset = LARead32(bytes + pos + 42);
        if (pos + 46 + nameLen > zip.length) return nil;
        NSString *name = [[NSString alloc]
            initWithBytes:bytes + pos + 46 length:nameLen
                 encoding:NSUTF8StringEncoding];
        pos += 46 + nameLen + extraLen + commentLen;
        if (!name.length || [name hasSuffix:@"/"]) continue;
        // Local header: skip its own name/extra to reach the data.
        if (localOffset + 30 > zip.length ||
            LARead32(bytes + localOffset) != 0x04034b50) return nil;
        uint16_t lName = LARead16(bytes + localOffset + 26);
        uint16_t lExtra = LARead16(bytes + localOffset + 28);
        uint32_t dataPos = localOffset + 30 + lName + lExtra;
        if (dataPos + compSize > zip.length) return nil;
        NSData *raw = nil;
        if (method == 0) {
            raw = [NSData dataWithBytes:bytes + dataPos length:compSize];
        } else if (method == 8) {
            // Raw deflate via zlib (zip entries carry no zlib header).
            NSMutableData *buf = [NSMutableData dataWithLength:rawSize];
            z_stream stream = {0};
            stream.next_in = (Bytef *)(bytes + dataPos);
            stream.avail_in = compSize;
            stream.next_out = buf.mutableBytes;
            stream.avail_out = rawSize;
            if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return nil;
            int rc = inflate(&stream, Z_FINISH);
            inflateEnd(&stream);
            if (rc != Z_STREAM_END || stream.total_out != rawSize) return nil;
            raw = buf;
        } else {
            return nil;
        }
        out[name] = raw;
    }
    return out;
}

- (NSDictionary *)restoreBackupAtURL:(NSURL *)url error:(NSError **)error {
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *zipData = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    NSDictionary<NSString *, NSData *> *files = zipData ? LAUnzip(zipData) : nil;
    NSData *metaData = files[@"library.json"];
    NSDictionary *root = metaData
        ? [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil]
        : nil;
    if (![root isKindOfClass:[NSDictionary class]]) {
        if (error) *error = [NSError errorWithDomain:@"LAStore" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"不是有效的本地相册备份文件"}];
        return nil;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger addedAlbums = 0, addedFolders = 0, addedItems = 0, skipped = 0;

    NSMutableSet *folderIDs = [NSMutableSet set];
    for (NSDictionary *f in self.mutableFolders) [folderIDs addObject:f[@"id"]];
    for (NSDictionary *f in [self mutableCopies:root[@"folders"]]) {
        if (![f[@"id"] length] || [folderIDs containsObject:f[@"id"]]) { skipped++; continue; }
        [self.mutableFolders addObject:[f mutableCopy]];
        [folderIDs addObject:f[@"id"]];
        addedFolders++;
    }
    NSMutableSet *albumIDs = [NSMutableSet set];
    for (NSDictionary *a in self.mutableAlbums) [albumIDs addObject:a[@"id"]];
    for (NSDictionary *a in [self mutableCopies:root[@"albums"]]) {
        if (![a[@"id"] length] || [albumIDs containsObject:a[@"id"]]) { skipped++; continue; }
        NSMutableDictionary *album = [a mutableCopy];
        if ([album[@"folderId"] length] &&
            ![folderIDs containsObject:album[@"folderId"]]) {
            [album removeObjectForKey:@"folderId"];
        }
        [self.mutableAlbums addObject:album];
        [albumIDs addObject:album[@"id"]];
        addedAlbums++;
    }
    NSMutableSet *itemIDs = [NSMutableSet set];
    for (NSDictionary *i in self.mutableItems) [itemIDs addObject:i[@"id"]];
    for (NSDictionary *i in [self mutableCopies:root[@"items"]]) {
        NSString *itemID = i[@"id"];
        NSString *fileName = [i[@"fileName"] lastPathComponent];
        if (!itemID.length || !fileName.length ||
            [itemIDs containsObject:itemID]) { skipped++; continue; }
        NSData *media = files[[NSString stringWithFormat:@"Media/%@", fileName]];
        if (!media) { skipped++; continue; } // record without its file
        NSMutableDictionary *item = [i mutableCopy];
        NSString *albumID = item[@"albumId"] ?: @"";
        if (albumID.length && ![albumIDs containsObject:albumID]) {
            // Album record missing from both sides: park in 未分类
            // rather than dropping the photo.
            item[@"albumId"] = @"";
            albumID = @"";
        }
        item[@"fileName"] = [self storedNameForAlbumID:albumID
                                              fileName:fileName];
        if (self.mediaInDocs) [self docsDirURLForAlbumID:albumID];
        NSURL *dest = [self urlForStoredName:item[@"fileName"]];
        if (![fm fileExistsAtPath:dest.path] &&
            ![media writeToURL:dest atomically:YES]) { skipped++; continue; }
        NSString *pairedName = [i[@"pairedVideoName"] lastPathComponent];
        NSData *paired = pairedName.length
            ? files[[NSString stringWithFormat:@"Media/%@", pairedName]] : nil;
        if (paired) {
            item[@"pairedVideoName"] = [self
                storedNameForAlbumID:albumID fileName:pairedName];
            NSURL *pdest = [self urlForStoredName:item[@"pairedVideoName"]];
            if (![fm fileExistsAtPath:pdest.path])
                [paired writeToURL:pdest atomically:YES];
        } else if (pairedName.length) {
            // Backup lacks the paired video: drop the dangling
            // reference, keep the still image.
            [item removeObjectForKey:@"pairedVideoName"];
            [item removeObjectForKey:@"pairedVideoSize"];
        }
        NSString *thumbName = [i[@"thumbName"] lastPathComponent];
        NSData *thumb = thumbName.length
            ? files[[NSString stringWithFormat:@"Thumbs/%@", thumbName]] : nil;
        if (thumb) {
            item[@"thumbName"] = thumbName;
            NSURL *tdest = [self.thumbURL URLByAppendingPathComponent:thumbName];
            if (![fm fileExistsAtPath:tdest.path])
                [thumb writeToURL:tdest atomically:YES];
        } else {
            item[@"thumbName"] = [itemID stringByAppendingPathExtension:@"jpg"];
        }
        [self.mutableItems addObject:item];
        [itemIDs addObject:itemID];
        addedItems++;
    }
    [self save];
    return @{@"albums": @(addedAlbums), @"folders": @(addedFolders),
             @"items": @(addedItems), @"skipped": @(skipped)};
}

@end

// v4.93 retrigger
// v4.93 retrigger 2
// v4.93 retrigger 3
// v4.93 retrigger 4

#import "../LASharedFolder.h"
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Photos/Photos.h>
#import "../LAStore.h"
#import "../LAAppSettings.h"
#import "../LAPicker.h"
#import "../LAUI.h"

// Share extension: the whole UI is the album picker (HashPhotos-style).
// Pick an album -> shared images/videos are copied into the Local
// Library (App Group container) -> extension closes.
// If the App Group container is unavailable (signing tool may not
// support App Groups), we say so plainly instead of pretending success.
@interface ShareViewController : UIViewController
@property (nonatomic, strong) NSArray<NSItemProvider *> *providers;
@property (nonatomic, strong) NSArray<NSItemProvider *> *folderProviders;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, assign) BOOL saving;
@end

@implementation ShareViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    // 黑暗模式: same App Group defaults the main app writes
    // (LAAppSettings is in the extension's shared sources), so
    // a forced 浅色/深色 applies here too; 跟随系统 leaves the
    // trait unspecified and the extension follows the system.
    [[LAAppSettings sharedSettings] applyAppearanceToViewController:self];
    self.view.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.preferredContentSize = [UIScreen mainScreen].bounds.size;

    NSMutableArray *providers = [NSMutableArray array];
    for (NSExtensionItem *item in self.extensionContext.inputItems) {
        for (NSItemProvider *provider in item.attachments) {
            if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier] ||
                [provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
                [providers addObject:provider];
            }
        }
    }
    self.providers = providers;
    // v3.04: folder share (Files app -> share folder) registers an
    // external source instead of importing media. The system
    // folder picker never calls back in this self-signed build,
    // so sharing is the route that hands us the folder URL.
    NSMutableArray *folderProviders = [NSMutableArray array];
    for (NSExtensionItem *item in self.extensionContext.inputItems) {
        for (NSItemProvider *provider in item.attachments) {
            if ([provider hasItemConformingToTypeIdentifier:UTTypeFolder.identifier])
                [folderProviders addObject:provider];
        }
    }
    self.folderProviders = folderProviders;

    LAStore *store = [LAStore sharedStore];
    if (!store.groupAvailable) {
        [self showFatalMessage:
            @"无法存入本地相册\n\n共享容器（App Group）不可用，扩展和主 App 无法共用本地图库。\n请换支持 App Group 的签名方式（如 SideStore/AltStore 并保留扩展）重新签名安装。"];
        return;
    }
    if (folderProviders.count) {
        [self registerFolderProviders:folderProviders];
        return;
    }
    if (!providers.count) {
        NSMutableArray *types = [NSMutableArray array];
        for (NSExtensionItem *item in self.extensionContext.inputItems)
            for (NSItemProvider *provider in item.attachments)
                [types addObjectsFromArray:provider.registeredTypeIdentifiers];
        [self showFatalMessage:[NSString stringWithFormat:@"未收到可用的文件夹或媒体。提供类型：%@",
            [types componentsJoinedByString:@", "]]];
        return;
    }

    LAPickerViewController *picker = [[LAPickerViewController alloc] init];
    picker.pickerTitle = [NSString stringWithFormat:@"存入本地相册（%lu 项）",
                          (unsigned long)providers.count];
    picker.includePrivate = YES;
    picker.unlockMode = LAUnlockLocked; // private albums ask for password
    picker.allowCreate = YES;
    picker.showCancel = YES;
    __weak typeof(self) weakSelf = self;
    picker.onCancel = ^{
        [weakSelf.extensionContext cancelRequestWithError:
            [NSError errorWithDomain:@"LocalAlbum" code:1 userInfo:nil]];
    };
    picker.onPickAlbum = ^(NSString *albumID) {
        [weakSelf saveProvidersToAlbumID:albumID];
    };
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:picker];
    [self addChildViewController:nav];
    nav.view.frame = self.view.bounds;
    nav.view.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:nav.view];
    [nav didMoveToParentViewController:self];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.font = LAFontWeighted(UIFontTextStyleSubheadline, UIFontWeightMedium);
    self.statusLabel.adjustsFontForContentSizeCategory = YES;
    self.statusLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.65];
    self.statusLabel.textColor = [UIColor whiteColor];
    self.statusLabel.layer.cornerRadius = 14;
    self.statusLabel.clipsToBounds = YES;
    self.statusLabel.hidden = YES;
    [self.view addSubview:self.statusLabel];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    self.statusLabel.frame = CGRectMake(48, b.size.height / 2 - 28, b.size.width - 96, 56);
}

- (void)showFatalMessage:(NSString *)message {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectInset(self.view.bounds, 32, 120)];
    label.text = message;
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    LALabelDynamic(label, UIFontTextStyleBody);
    label.textColor = [UIColor labelColor];
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                             UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:label];
    UIButton *close = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = LAFontWeighted(UIFontTextStyleHeadline, UIFontWeightSemibold);
    close.titleLabel.adjustsFontForContentSizeCategory = YES;
    close.frame = CGRectMake((self.view.bounds.size.width - 120) / 2,
                             self.view.bounds.size.height - 140, 120, 48);
    close.autoresizingMask = UIViewAutoresizingFlexibleTopMargin |
                             UIViewAutoresizingFlexibleLeftMargin |
                             UIViewAutoresizingFlexibleRightMargin;
    [close addTarget:self action:@selector(closeTapped)
    forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];
}
- (void)closeTapped {
    [self.extensionContext cancelRequestWithError:
        [NSError errorWithDomain:@"LocalAlbum" code:2 userInfo:nil]];
}

- (void)saveProvidersToAlbumID:(NSString *)albumID {
    if (self.saving) return;
    self.saving = YES;
    self.statusLabel.hidden = NO;
    self.statusLabel.text = @"正在存入…";
    self.view.userInteractionEnabled = NO;

    __block NSInteger saved = 0;
    // Non-live attachments are first copied to a temp folder so an
    // image + .mov pair (same basename, as Photos shares a Live
    // Photo in some flows) can be matched before importing.
    NSMutableArray<NSURL *> *tempFiles = [NSMutableArray array];
    NSString *dir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    dispatch_group_t group = dispatch_group_create();
    for (NSItemProvider *provider in self.providers) {
        NSString *suggested = provider.suggestedName;
        if ([provider canLoadObjectOfClass:[PHLivePhoto class]]) {
            dispatch_group_enter(group);
            [provider loadObjectOfClass:[PHLivePhoto class]
                      completionHandler:^(id<NSItemProviderReading> obj, NSError *err) {
                if ([obj isKindOfClass:[PHLivePhoto class]]) {
                    [[LAStore sharedStore] importLivePhoto:(PHLivePhoto *)obj
                        albumID:albumID originalName:suggested
                        completion:^(NSString *itemID) {
                            if (itemID) @synchronized (self) { saved++; }
                            dispatch_group_leave(group);
                        }];
                } else {
                    dispatch_group_leave(group);
                }
            }];
            continue;
        }
        NSString *typeID = nil;
        if ([provider hasItemConformingToTypeIdentifier:UTTypeGIF.identifier]) {
            typeID = UTTypeGIF.identifier;
        } else if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
            typeID = UTTypeMovie.identifier;
        } else if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
            typeID = UTTypeImage.identifier;
        }
        if (!typeID) continue;
        dispatch_group_enter(group);
        [provider loadFileRepresentationForTypeIdentifier:typeID
                                        completionHandler:^(NSURL *url, NSError *error) {
            if (url) {
                NSString *name = url.lastPathComponent;
                if (suggested.length) {
                    name = [suggested.pathExtension.lowercaseString
                                isEqualToString:url.pathExtension.lowercaseString]
                        ? suggested
                        : [suggested stringByAppendingPathExtension:url.pathExtension];
                }
                NSURL *dest = [NSURL fileURLWithPath:
                    [dir stringByAppendingPathComponent:name]];
                // Avoid clobbering same-named attachments.
                NSInteger n = 1;
                while ([[NSFileManager defaultManager] fileExistsAtPath:dest.path]) {
                    dest = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"%@-%ld.%@",
                            name.stringByDeletingPathExtension, (long)n++,
                            name.pathExtension]]];
                }
                if ([[NSFileManager defaultManager] copyItemAtURL:url
                                                            toURL:dest error:nil]) {
                    @synchronized (tempFiles) { [tempFiles addObject:dest]; }
                }
            }
            dispatch_group_leave(group);
        }];
    }
    __weak typeof(self) weakSelf = self;
    dispatch_group_notify(group, dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary<NSString *, NSURL *> *movies =
            [NSMutableDictionary dictionary];
        for (NSURL *url in tempFiles) {
            if ([@[@"mov", @"mp4"] containsObject:url.pathExtension.lowercaseString])
                movies[url.lastPathComponent.stringByDeletingPathExtension.lowercaseString] = url;
        }
        NSMutableSet<NSURL *> *consumed = [NSMutableSet set];
        for (NSURL *url in tempFiles) {
            if ([consumed containsObject:url]) continue;
            NSURL *paired = nil;
            if (![@[@"mov", @"mp4", @"gif"]
                    containsObject:url.pathExtension.lowercaseString]) {
                paired = movies[url.lastPathComponent
                    .stringByDeletingPathExtension.lowercaseString];
                if (paired) [consumed addObject:paired];
            }
            if ([[LAStore sharedStore] importFileAtURL:url
                                      pairedVideoURL:paired
                                               albumID:albumID
                                          originalName:url.lastPathComponent]) {
                saved++;
            }
        }
        [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (saved > 0) {
                weakSelf.statusLabel.text =
                    [NSString stringWithFormat:@"已存入 %ld 项", (long)saved];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [weakSelf.extensionContext
                        completeRequestReturningItems:weakSelf.extensionContext.inputItems
                                    completionHandler:nil];
                });
            } else {
                weakSelf.view.userInteractionEnabled = YES;
                weakSelf.saving = NO;
                weakSelf.statusLabel.text = @"存入失败，请重试";
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    weakSelf.statusLabel.hidden = YES;
                });
            }
        });
    });
}

// One atomic file per grant. No shared read-modify-write across processes.
- (NSString *)queueFolder:(NSURL *)url inPlace:(BOOL)inPlace error:(NSError *)error {
    if (!url) return LAFolderError(@"未收到目录 URL", error);
    if (!inPlace) return @"提供方只返回副本，无法关联原文件夹";
    BOOL scoped = [url startAccessingSecurityScopedResource];
    @try {
        NSError *failure = nil;
        if (!LAListSharedFolder(url, &failure))
            return LAFolderError(@"无法读取原目录", failure);
        NSData *bookmark = [url bookmarkDataWithOptions:NSURLBookmarkCreationMinimalBookmark
            includingResourceValuesForKeys:nil relativeToURL:nil error:&failure];
        if (!bookmark.length) return LAFolderError(@"创建书签失败", failure);
        NSDictionary *item = @{@"inPlace": @YES, @"scope": @(scoped),
            @"bookmark": [bookmark base64EncodedStringWithOptions:0]};
        NSData *data = [NSJSONSerialization dataWithJSONObject:@[item] options:0 error:&failure];
        NSString *file = [NSString stringWithFormat:@"pending-folder-%@.json", NSUUID.UUID.UUIDString];
        NSURL *target = [[LAStore sharedStore].baseURL URLByAppendingPathComponent:file];
        if (![data writeToURL:target options:NSDataWritingAtomic error:&failure])
            return LAFolderError(@"共享队列写入失败", failure);
        return nil;
    } @finally {
        if (scoped) [url stopAccessingSecurityScopedResource];
    }
}

- (void)registerFolderProviders:(NSArray<NSItemProvider *> *)providers {
    UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.textColor = [UIColor labelColor];
    label.text = @"正在验证原文件夹…";
    [self.view addSubview:label];
    dispatch_group_t group = dispatch_group_create();
    NSMutableArray *errors = [NSMutableArray array];
    for (NSItemProvider *provider in providers) {
        dispatch_group_enter(group);
        NSString *type = UTTypeFolder.identifier;
        for (NSString *identifier in provider.registeredTypeIdentifiers) {
            if ([[UTType typeWithIdentifier:identifier] conformsToType:UTTypeFolder]) {
                type = identifier;
                break;
            }
        }
        [provider loadInPlaceFileRepresentationForTypeIdentifier:type
            completionHandler:^(NSURL *url, BOOL inPlace, NSError *error) {
                // The provider URL is only guaranteed during this callback.
                NSString *problem = [self queueFolder:url inPlace:inPlace error:error];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (problem) [errors addObject:[NSString stringWithFormat:@"%@ · %@", type, problem]];
                    dispatch_group_leave(group);
                });
            }];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        [label removeFromSuperview];
        NSUInteger queued = providers.count - errors.count;
        NSString *summary = [NSString stringWithFormat:
            @"%lu 个原目录已生成书签，等待主 App 验证", (unsigned long)queued];
        if (errors.count) {
            [self showFatalMessage:[NSString stringWithFormat:@"%@\n%lu 个失败\n%@",
                summary, (unsigned long)errors.count, errors.firstObject]];
            return;
        }
        label.text = summary;
        [self.view addSubview:label];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC),
            dispatch_get_main_queue(), ^{
                [self.extensionContext completeRequestReturningItems:@[] completionHandler:nil];
            });
    });
}
@end

#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "../LAStore.h"
#import "../LAPicker.h"
#import "../LAUI.h"

// Share extension: the whole UI is the album picker (HashPhotos-style).
// Pick an album -> shared images/videos are copied into the Local
// Library (App Group container) -> extension closes.
// If the App Group container is unavailable (signing tool may not
// support App Groups), we say so plainly instead of pretending success.
@interface ShareViewController : UIViewController
@property (nonatomic, strong) NSArray<NSItemProvider *> *providers;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, assign) BOOL saving;
@end

@implementation ShareViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = LADrawerColor();
    self.view.tintColor = LAAccentColor();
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

    LAStore *store = [LAStore sharedStore];
    if (!store.groupAvailable) {
        [self showFatalMessage:
            @"无法存入本地相册\n\n共享容器（App Group）不可用，扩展和主 App 无法共用本地图库。\n请换支持 App Group 的签名方式（如 SideStore/AltStore 并保留扩展）重新签名安装。"];
        return;
    }
    if (!providers.count) {
        [self showFatalMessage:@"没有可存入的图片或视频"];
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
    self.statusLabel.backgroundColor = [LAAccentColor() colorWithAlphaComponent:0.92];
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
    label.textColor = [UIColor whiteColor];
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                             UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:label];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close setTitleColor:LAAccentColor() forState:UIControlStateNormal];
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
    dispatch_group_t group = dispatch_group_create();
    for (NSItemProvider *provider in self.providers) {
        NSString *typeID = nil;
        if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
            typeID = UTTypeMovie.identifier;
        } else if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
            typeID = UTTypeImage.identifier;
        }
        if (!typeID) continue;
        dispatch_group_enter(group);
        NSString *suggested = provider.suggestedName;
        [provider loadFileRepresentationForTypeIdentifier:typeID
                                        completionHandler:^(NSURL *url, NSError *error) {
            // Temp URL only valid in this handler; store copies now.
            if (url) {
                NSString *name = url.lastPathComponent;
                if (suggested.length) {
                    name = [suggested.pathExtension.lowercaseString
                                isEqualToString:url.pathExtension.lowercaseString]
                        ? suggested
                        : [suggested stringByAppendingPathExtension:url.pathExtension];
                }
                if ([[LAStore sharedStore] importFileAtURL:url
                                                   albumID:albumID
                                              originalName:name]) {
                    @synchronized (self) { saved++; }
                }
            }
            dispatch_group_leave(group);
        }];
    }
    __weak typeof(self) weakSelf = self;
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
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
}

@end

#import "RootViewController.h"
#import "LAStore.h"
#import "LAUI.h"
#import "LAPicker.h"
#import "LAViewer.h"
#import "LASettings.h"
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <LocalAuthentication/LocalAuthentication.h>

#pragma mark - Grid cell

@interface LAGridCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *sizeLabel;
@property (nonatomic, strong) UILabel *durationLabel;
@property (nonatomic, strong) UIImageView *favBadge;
@property (nonatomic, strong) UIImageView *checkBadge;
@property (nonatomic, strong) UIImageView *playBadge;
@property (nonatomic, strong) UIView *veilView;
@property (nonatomic, strong, nullable) NSUUID *thumbToken;
@property (nonatomic, copy, nullable) NSString *itemID;
- (void)configureWithItem:(NSDictionary *)item selecting:(BOOL)selecting selected:(BOOL)selected;
@end

@implementation LAGridCell
- (UILabel *)badgeLabel {
    UILabel *l = [[UILabel alloc] init];
    l.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
    l.textColor = [UIColor whiteColor];
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    l.layer.cornerRadius = 6;
    l.layer.cornerCurve = kCACornerCurveContinuous;
    l.clipsToBounds = YES;
    l.textAlignment = NSTextAlignmentCenter;
    return l;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        // v1.2: tight square tiles, no radius (handoff doc grid).
        self.contentView.layer.cornerRadius = 0;
        self.contentView.clipsToBounds = YES;
        self.contentView.backgroundColor = [UIColor tertiarySystemBackgroundColor];
        self.imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        self.imageView.contentMode = UIViewContentModeScaleAspectFill;
        self.imageView.clipsToBounds = YES;
        self.imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                          UIViewAutoresizingFlexibleHeight;
        [self.contentView addSubview:self.imageView];
        // File-size badge bottom-left, duration bottom-right
        // (HashPhotos grid style from the reference screenshot).
        self.sizeLabel = [self badgeLabel];
        [self.contentView addSubview:self.sizeLabel];
        self.durationLabel = [self badgeLabel];
        [self.contentView addSubview:self.durationLabel];

        self.favBadge = [[UIImageView alloc] initWithImage:LASymbolImage(@"heart.fill", 14)];
        self.favBadge.tintColor = [UIColor systemRedColor];
        self.favBadge.layer.shadowColor = [UIColor blackColor].CGColor;
        self.favBadge.layer.shadowOpacity = 0.35;
        self.favBadge.layer.shadowRadius = 2;
        self.favBadge.layer.shadowOffset = CGSizeZero;
        [self.contentView addSubview:self.favBadge];

        self.playBadge = [[UIImageView alloc] initWithImage:LASymbolImage(@"play.circle.fill", 16)];
        self.playBadge.tintColor = [UIColor colorWithWhite:1 alpha:0.92];
        self.playBadge.layer.shadowColor = [UIColor blackColor].CGColor;
        self.playBadge.layer.shadowOpacity = 0.35;
        self.playBadge.layer.shadowRadius = 2;
        self.playBadge.layer.shadowOffset = CGSizeZero;
        [self.contentView addSubview:self.playBadge];

        self.veilView = [[UIView alloc] init];
        self.veilView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.38];
        self.veilView.hidden = YES;
        self.veilView.userInteractionEnabled = NO;
        [self.contentView addSubview:self.veilView];
        self.checkBadge = [[UIImageView alloc] init];
        self.checkBadge.layer.shadowColor = [UIColor blackColor].CGColor;
        self.checkBadge.layer.shadowOpacity = 0.35;
        self.checkBadge.layer.shadowRadius = 2;
        self.checkBadge.layer.shadowOffset = CGSizeZero;
        [self.contentView addSubview:self.checkBadge];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    self.imageView.frame = b;
    CGSize sizeFit = [self.sizeLabel sizeThatFits:CGSizeMake(120, 18)];
    self.sizeLabel.frame = CGRectMake(6, b.size.height - 24, sizeFit.width + 12, 18);
    CGSize durFit = [self.durationLabel sizeThatFits:CGSizeMake(90, 18)];
    // Duration capsule top-right (preview 02); size stays bottom-left.
    self.durationLabel.frame = CGRectMake(b.size.width - durFit.width - 18,
                                          6, durFit.width + 12, 18);
    self.veilView.frame = b;
    self.favBadge.frame = CGRectMake(b.size.width - 24, 6, 18, 18);
    self.checkBadge.frame = CGRectMake(b.size.width - 30, 6, 24, 24);
    self.playBadge.frame = CGRectMake(6, 6, 18, 18);
}
- (void)configureWithItem:(NSDictionary *)item selecting:(BOOL)selecting selected:(BOOL)selected {
    LAStore *store = [LAStore sharedStore];
    // 4.5.5: memory cache synchronously, disk decode off-thread,
    // cancelled on reuse so fast scrolling never decodes stale cells.
    if (self.thumbToken) [store cancelThumbnailLoad:self.thumbToken];
    self.itemID = item[@"id"];
    self.imageView.image = [store cachedThumbnailForItem:item];
    if (!self.imageView.image) {
        NSString *itemID = self.itemID;
        __weak typeof(self) weakSelf = self;
        self.thumbToken = [store loadThumbnailForItem:item
                                           completion:^(UIImage *image) {
            if ([weakSelf.itemID isEqualToString:itemID]) {
                weakSelf.imageView.image = image;
            }
        }];
    }
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    self.sizeLabel.text = LAFormatBytes([item[@"fileSize"] longLongValue]);
    self.durationLabel.hidden = !isVideo;
    self.playBadge.hidden = !isVideo;
    if (isVideo) self.durationLabel.text = LAFormatDuration([item[@"duration"] doubleValue]);
    self.favBadge.hidden = ![item[@"favorite"] boolValue] || selecting || isVideo;
    self.checkBadge.hidden = !selecting;
    self.veilView.hidden = !(selecting && !selected);
    if (selecting) {
        // Preview 03: selected = blue border + blue check;
        // unselected = white veil + hollow circle.
        self.checkBadge.image = LASymbolImage(
            selected ? @"checkmark.circle.fill" : @"circle", 22);
        self.checkBadge.tintColor = selected ? [UIColor systemBlueColor]
                                             : [UIColor colorWithWhite:1 alpha:0.95];
        self.contentView.layer.borderWidth = selected ? 3 : 0;
        self.contentView.layer.borderColor = [UIColor systemBlueColor].CGColor;
    } else {
        self.contentView.layer.borderWidth = 0;
    }
    self.imageView.alpha = 1.0;
    [self setNeedsLayout];
}
- (void)prepareForReuse {
    [super prepareForReuse];
    if (self.thumbToken) {
        [[LAStore sharedStore] cancelThumbnailLoad:self.thumbToken];
        self.thumbToken = nil;
    }
    self.itemID = nil;
    self.imageView.image = nil;
    self.imageView.alpha = 1.0;
    self.veilView.hidden = YES;
    self.contentView.layer.borderWidth = 0;
}
@end

#pragma mark - Sidebar cell

// Screenshot row style: blue SF Symbol or small rounded cover on the
// left, 17pt name, gray count on the right, folder chevron.
@interface LASidebarCell : UITableViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) UIImageView *chevView;
@property (nonatomic, assign) BOOL indentRow;
@property (nonatomic, assign) BOOL rowSelected;
@property (nonatomic, assign) BOOL folderRow;
@end

@implementation LASidebarCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.iconView = [[UIImageView alloc] init];
        self.iconView.contentMode = UIViewContentModeScaleAspectFill;
        self.iconView.layer.cornerRadius = 8;
        self.iconView.layer.cornerCurve = kCACornerCurveContinuous;
        self.iconView.clipsToBounds = YES;
        [self.contentView addSubview:self.iconView];
        self.nameLabel = [[UILabel alloc] init];
        LALabelDynamic(self.nameLabel, UIFontTextStyleBody);
        self.nameLabel.textColor = [UIColor whiteColor];
        self.nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self.contentView addSubview:self.nameLabel];
        self.countLabel = [[UILabel alloc] init];
        LALabelDynamic(self.countLabel, UIFontTextStyleCallout);
        self.countLabel.textColor = [UIColor colorWithWhite:1 alpha:0.5];
        self.countLabel.textAlignment = NSTextAlignmentRight;
        [self.contentView addSubview:self.countLabel];
        self.chevView = [[UIImageView alloc] initWithImage:LASymbolImage(@"chevron.right", 13)];
        self.chevView.tintColor = [UIColor colorWithWhite:1 alpha:0.45];
        self.chevView.contentMode = UIViewContentModeCenter;
        [self.contentView addSubview:self.chevView];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    CGFloat x = 16 + (self.indentRow ? 24 : 0);
    self.iconView.frame = CGRectMake(x, (b.size.height - 38) / 2, 38, 38);
    self.countLabel.frame = CGRectMake(b.size.width - 126, 0, 110, b.size.height);
    self.chevView.frame = CGRectMake(self.folderRow ? b.size.width - 152
                                                    : b.size.width - 34,
                                     (b.size.height - 24) / 2, 24, 24);
    self.nameLabel.frame = CGRectMake(x + 54, 0,
                                      b.size.width - 132 - (x + 54), b.size.height);
    if (self.rowSelected) {
        // Orange wash + orange icon (preview 01 selected row).
        self.contentView.backgroundColor =
            [LAAccentColor() colorWithAlphaComponent:0.22];
        self.contentView.layer.cornerRadius = 12;
        self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    } else {
        self.contentView.backgroundColor = [UIColor clearColor];
    }
}
@end

#pragma mark - Root

@interface RootViewController () <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
                                  UITableViewDataSource, UITableViewDelegate,
                                  UISearchBarDelegate, PHPickerViewControllerDelegate,
                                  UIDocumentPickerDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) NSDictionary *scope; // all/favorites/trash/album
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedIDs;
@property (nonatomic, assign) BOOL selecting;
@property (nonatomic, assign) NSInteger columns;
@property (nonatomic, copy) NSString *sortKey;
@property (nonatomic, assign) LAUnlockMode unlockMode;
@property (nonatomic, strong) NSMutableSet<NSString *> *expandedFolders;
@property (nonatomic, strong) NSMutableSet<NSString *> *collapsedSections;

@property (nonatomic, strong) UIView *navBar;
@property (nonatomic, strong) UIButton *menuButton;
@property (nonatomic, strong) UIButton *titleButton;
@property (nonatomic, strong) UILabel *navCountLabel;
@property (nonatomic, strong) UIButton *selectButton;
@property (nonatomic, strong) UIVisualEffectView *searchBarGlass;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UIButton *sortButton;
@property (nonatomic, strong) UIButton *selectMoreButton;
@property (nonatomic, assign) BOOL searchVisible;
@property (nonatomic, strong) UICollectionView *collection;
@property (nonatomic, strong) UIVisualEffectView *bottomBar;
@property (nonatomic, strong) UILabel *emptyLabel;

@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UIView *sidebar;
@property (nonatomic, strong) UIView *segmentCapsule;
@property (nonatomic, strong) UIButton *drawerPlusButton;
@property (nonatomic, strong) UITableView *sidebarTable;
@property (nonatomic, strong) UIView *drawerSeparator;
@property (nonatomic, strong) UIButton *drawerSettingsButton;
@property (nonatomic, strong) UILabel *drawerUsageLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *sidebarSections;
@property (nonatomic, assign) BOOL sidebarOpen;
@property (nonatomic, assign) CGFloat sidebarProgress; // 0 closed, 1 open
@property (nonatomic, assign) CGFloat panStartProgress;
@property (nonatomic, strong) LAViewerTransition *viewerTransition;
@property (nonatomic, weak, nullable) LAGridCell *hiddenFlyCell;
// Drag-to-select state (4.5.4)
@property (nonatomic, strong) UIPanGestureRecognizer *dragSelectPan;
@property (nonatomic, assign) NSInteger dragAnchor;    // -1 = inactive
@property (nonatomic, assign) NSInteger dragLastIndex;
@property (nonatomic, assign) BOOL dragTargetSelected;
@property (nonatomic, assign) CGPoint dragTouchInView;
@property (nonatomic, strong, nullable) CADisplayLink *autoScrollLink;
@property (nonatomic, strong) UISelectionFeedbackGenerator *selectionFeedback;
@end

@implementation RootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.view.tintColor = LAAccentColor();
    self.scope = @{@"type": @"all"};
    self.selectedIDs = [NSMutableSet set];
    self.dragAnchor = -1;
    self.dragLastIndex = -1;
    self.selectionFeedback = [[UISelectionFeedbackGenerator alloc] init];
    self.expandedFolders = [NSMutableSet set];
    self.collapsedSections = [NSMutableSet set];
    self.unlockMode = LAUnlockLocked;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    self.columns = [defaults integerForKey:@"la_columns"] ?: 3;
    self.columns = MAX(2, MIN(6, self.columns));
    self.sortKey = [defaults stringForKey:@"la_sort"] ?: @"dateDesc";

    [self buildNavBar];
    [self buildGrid];
    [self buildBottomBar];
    [self buildSidebar];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(storeChanged)
                                                 name:LAStoreDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidEnterBackground)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];
    [self reloadAll];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[LAStore sharedStore] reload];
    [self reloadAll];
}

- (void)storeChanged {
    // Coalesce bursts (bulk import saves once per item).
    static BOOL pending = NO;
    if (pending) return;
    pending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        pending = NO;
        [self reloadAll];
    });
}

- (void)appDidEnterBackground {
    // Auto-lock private albums whenever the app leaves the foreground.
    if (self.unlockMode != LAUnlockLocked) {
        [self lockNow];
    }
}

#pragma mark Layout

- (CGFloat)bottomBarHeight { return 64; }

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;

    // Standard nav bar on top; grid extends under the floating
    // glass bottom bar, inset so the last row rests clear of it.
    CGFloat navH = safe.top + 52;
    self.navBar.frame = CGRectMake(0, 0, b.size.width, navH);
    [self layoutNavBar];
    self.collection.frame = b;
    CGFloat searchH = self.searchVisible ? 64 : 0;
    self.collection.contentInset = UIEdgeInsetsMake(navH, 0,
        safe.bottom + 12 + [self bottomBarHeight] + 16 + searchH, 0);
    self.collection.verticalScrollIndicatorInsets = self.collection.contentInset;
    self.emptyLabel.frame = CGRectInset(b, 32, 220);

    CGFloat bottomY = b.size.height - safe.bottom - 12 - [self bottomBarHeight];
    self.bottomBar.frame = CGRectMake(16, bottomY, b.size.width - 32, [self bottomBarHeight]);
    [self layoutBottomBar];
    self.searchBarGlass.frame = CGRectMake(16, bottomY - 64, b.size.width - 32, 52);
    self.searchBarGlass.hidden = !self.searchVisible;
    self.searchBar.frame = self.searchBarGlass.bounds;

    // Full-height dark drawer, 78% of screen width (handoff doc),
    // main view dimmed 45% behind it.
    CGFloat sideW = b.size.width * 0.78;
    self.sidebar.frame = CGRectMake(-sideW + sideW * self.sidebarProgress,
                                    0, sideW, b.size.height);
    self.dimView.frame = b;
    self.dimView.alpha = MAX(0, MIN(1, self.sidebarProgress));
    [self layoutSidebar];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.sidebarProgress > 0.5 ? UIStatusBarStyleLightContent
                                      : UIStatusBarStyleDefault;
}

#pragma mark Nav bar

- (UIMenu *)importMenu {
    __weak typeof(self) weakSelf = self;
    return [UIMenu menuWithTitle:@"导入到本地图库" children:@[
        [UIAction actionWithTitle:@"从系统相册导入" image:LASymbolImage(@"photo.on.rectangle", 18)
                       identifier:nil handler:^(UIAction *a) { [weakSelf importFromPhotos]; }],
        [UIAction actionWithTitle:@"从文件导入" image:LASymbolImage(@"folder", 18)
                       identifier:nil handler:^(UIAction *a) { [weakSelf importFromFiles]; }],
        [UIAction actionWithTitle:@"粘贴剪贴板图片" image:LASymbolImage(@"doc.on.clipboard", 18)
                       identifier:nil handler:^(UIAction *a) { [weakSelf importFromClipboard]; }],
    ]];
}

- (void)buildNavBar {
    // Standard navigation bar (preview 02): hamburger left,
    // centered title + item count, 选择/取消 right. White surface,
    // hairline below; orange accent.
    self.navBar = [[UIView alloc] init];
    self.navBar.backgroundColor = [UIColor systemBackgroundColor];
    [self.view addSubview:self.navBar];
    UIView *hairline = [[UIView alloc] init];
    hairline.tag = 60;
    hairline.backgroundColor = [UIColor separatorColor];
    [self.navBar addSubview:hairline];

    self.menuButton = LAIconButton(@"line.3.horizontal", [UIColor labelColor]);
    LAIconButtonSetLabel(self.menuButton, @"打开侧边栏");
    [self.menuButton addTarget:self action:@selector(openSidebar)
              forControlEvents:UIControlEventTouchUpInside];
    [self.navBar addSubview:self.menuButton];

    self.titleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.titleButton.titleLabel.font = LAFontWeighted(UIFontTextStyleHeadline, UIFontWeightSemibold);
    self.titleButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    self.titleButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.titleButton setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [self.titleButton setImage:LASymbolImage(@"chevron.down", 11)
                      forState:UIControlStateNormal];
    self.titleButton.tintColor = [UIColor secondaryLabelColor];
    self.titleButton.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    self.titleButton.accessibilityLabel = @"切换相册";
    [self.titleButton addTarget:self action:@selector(titleTapped)
               forControlEvents:UIControlEventTouchUpInside];
    [self.navBar addSubview:self.titleButton];

    self.navCountLabel = [[UILabel alloc] init];
    self.navCountLabel.font = [UIFont systemFontOfSize:11];
    self.navCountLabel.textColor = [UIColor secondaryLabelColor];
    self.navCountLabel.textAlignment = NSTextAlignmentCenter;
    [self.navBar addSubview:self.navCountLabel];

    self.selectButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.selectButton setTitle:@"选择" forState:UIControlStateNormal];
    self.selectButton.titleLabel.font = LAFont(UIFontTextStyleBody);
    self.selectButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    [self.selectButton setTitleColor:LAAccentColor() forState:UIControlStateNormal];
    [self.selectButton addTarget:self action:@selector(selectTapped)
                forControlEvents:UIControlEventTouchUpInside];
    [self.navBar addSubview:self.selectButton];

    self.searchBarGlass = LAGlassView(26, NO);
    self.searchBarGlass.hidden = YES;
    [self.view addSubview:self.searchBarGlass];
    self.searchBar = [[UISearchBar alloc] init];
    self.searchBar.placeholder = @"搜索文件名或备注";
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.backgroundImage = [[UIImage alloc] init];
    self.searchBar.delegate = self;
    [self.searchBarGlass.contentView addSubview:self.searchBar];
}

- (void)layoutNavBar {
    CGRect b = self.navBar.bounds;
    CGFloat safeTop = self.view.safeAreaInsets.top;
    [self.navBar viewWithTag:60].frame = CGRectMake(0, b.size.height - 0.5, b.size.width, 0.5);
    self.menuButton.frame = CGRectMake(8, safeTop + 4, 44, 44);
    self.selectButton.frame = CGRectMake(b.size.width - 72, safeTop + 4, 64, 44);
    self.titleButton.frame = CGRectMake(60, safeTop, b.size.width - 140, 34);
    self.navCountLabel.frame = CGRectMake(60, safeTop + 34, b.size.width - 140, 16);
}

- (NSString *)scopeTitle {
    NSString *type = self.scope[@"type"];
    if ([type isEqualToString:@"uncategorized"]) return @"未分类";
    if ([type isEqualToString:@"favorites"]) return @"收藏夹";
    if ([type isEqualToString:@"trash"]) return @"最近删除";
    if ([type isEqualToString:@"album"]) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        return album[@"name"] ?: @"相册";
    }
    return @"所有照片";
}

- (void)refreshTopBar {
    if (self.selecting) {
        [self.titleButton setTitle:[NSString stringWithFormat:@"已选 %lu 项",
                                    (unsigned long)self.selectedIDs.count]
                          forState:UIControlStateNormal];
    } else {
        [self.titleButton setTitle:[self scopeTitle]
                          forState:UIControlStateNormal];
    }
    // Rebuild sort menu so checkmarks reflect current state.
    UIButton *sort = self.sortButton;
    __weak typeof(self) weakSelf = self;
    NSArray *sortOptions = @[
        @[@"dateDesc", @"日期（新到旧）"], @[@"dateAsc", @"日期（旧到新）"],
        @[@"name", @"名称"], @[@"size", @"大小"],
    ];
    NSMutableArray *children = [NSMutableArray array];
    for (NSArray *opt in sortOptions) {
        NSString *key = opt[0];
        UIAction *action = [UIAction actionWithTitle:opt[1] image:nil identifier:nil
                                             handler:^(UIAction *a) {
            weakSelf.sortKey = key;
            [[NSUserDefaults standardUserDefaults] setObject:key forKey:@"la_sort"];
            [weakSelf reloadGrid];
            [weakSelf refreshTopBar];
        }];
        if ([self.sortKey isEqualToString:key]) action.state = UIMenuElementStateOn;
        [children addObject:action];
    }
    NSMutableArray *colChildren = [NSMutableArray array];
    for (NSInteger c = 2; c <= 6; c++) {
        UIAction *action = [UIAction actionWithTitle:[NSString stringWithFormat:@"%ld 列", (long)c]
                                               image:nil identifier:nil
                                             handler:^(UIAction *a) {
            weakSelf.columns = c;
            [[NSUserDefaults standardUserDefaults] setInteger:c forKey:@"la_columns"];
            [weakSelf.collection.collectionViewLayout invalidateLayout];
            [weakSelf refreshTopBar];
        }];
        if (self.columns == c) action.state = UIMenuElementStateOn;
        [colChildren addObject:action];
    }
    [children addObject:[UIMenu menuWithTitle:@"列数" children:colChildren]];
    UIMenu *sortMenu = [UIMenu menuWithTitle:@"排序与视图" children:children];
    sort.menu = sortMenu;
    self.selectMoreButton.menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:@"取消选择" image:LASymbolImage(@"xmark.circle", 18)
                       identifier:nil handler:^(UIAction *a) { [weakSelf setSelecting:NO]; }],
        sortMenu,
    ]];
    [self.selectButton setTitle:self.selecting ? @"取消" : @"选择"
                       forState:UIControlStateNormal];
}

- (void)titleTapped {
    if (self.selecting) return;
    LAPickerViewController *picker = [[LAPickerViewController alloc] init];
    picker.pickerTitle = @"切换相册";
    picker.showSmartScopes = YES;
    picker.includePrivate = YES;
    picker.unlockMode = self.unlockMode;
    picker.allowCreate = YES;
    picker.showCancel = YES;
    __weak typeof(self) weakSelf = self;
    picker.onPickAlbum = ^(NSString *albumID) {
        if (!albumID.length) {
            [weakSelf switchToScope:@{@"type": @"uncategorized"}];
            return;
        }
        NSDictionary *album = [[LAStore sharedStore] albumWithID:albumID];
        if ([album[@"private"] boolValue] && weakSelf.unlockMode == LAUnlockLocked) {
            // Picker verified the password; adopt that space.
            weakSelf.unlockMode = [album[@"space"] isEqualToString:@"decoy"]
                ? LAUnlockDecoy : LAUnlockReal;
        }
        [weakSelf switchToScope:@{@"type": @"album", @"albumId": albumID}];
    };
    picker.onPickScope = ^(NSDictionary *scope) { [weakSelf switchToScope:scope]; };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)toggleSearch {
    self.searchVisible = !self.searchVisible;
    if (!self.searchVisible) {
        self.searchBar.text = nil;
        [self.searchBar resignFirstResponder];
        [self reloadGrid];
    }
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.25 animations:^{ [self.view layoutIfNeeded]; }];
    if (self.searchVisible) [self.searchBar becomeFirstResponder];
}
- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self reloadGrid];
}

#pragma mark Grid

- (void)buildGrid {
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    // Tight edge-to-edge tiles (handoff doc: 1.5pt spacing).
    layout.minimumLineSpacing = 1.5;
    layout.minimumInteritemSpacing = 1.5;
    layout.sectionInset = UIEdgeInsetsZero;
    self.collection = [[UICollectionView alloc] initWithFrame:CGRectZero
                                         collectionViewLayout:layout];
    self.collection.dataSource = self;
    self.collection.delegate = self;
    self.collection.backgroundColor = [UIColor systemBackgroundColor];
    self.collection.alwaysBounceVertical = YES;
    [self.collection registerClass:[LAGridCell class] forCellWithReuseIdentifier:@"cell"];
    [self.view addSubview:self.collection];

    UIPinchGestureRecognizer *pinch =
        [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinched:)];
    [self.collection addGestureRecognizer:pinch];

    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressed:)];
    longPress.minimumPressDuration = 0.45;
    [self.collection addGestureRecognizer:longPress];

    // Drag-to-select (4.5.4): in select mode a horizontal-dominant
    // drag sweeps a range; vertical drags still scroll the grid.
    // Long-press then drag works too (enters select mode first).
    self.dragSelectPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(dragSelectPanned:)];
    self.dragSelectPan.delegate = self;
    self.dragSelectPan.maximumNumberOfTouches = 1;
    [self.collection addGestureRecognizer:self.dragSelectPan];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textColor = [UIColor secondaryLabelColor];
    LALabelDynamic(self.emptyLabel, UIFontTextStyleCallout);
    [self.view addSubview:self.emptyLabel];
}

- (void)pinched:(UIPinchGestureRecognizer *)pinch {
    if (pinch.state != UIGestureRecognizerStateChanged) return;
    if (pinch.scale > 1.25 && self.columns > 2) {
        self.columns--;
        pinch.scale = 1.0;
    } else if (pinch.scale < 0.8 && self.columns < 6) {
        self.columns++;
        pinch.scale = 1.0;
    } else {
        return;
    }
    [[NSUserDefaults standardUserDefaults] setInteger:self.columns forKey:@"la_columns"];
    [UIView animateWithDuration:0.25 animations:^{
        [self.collection.collectionViewLayout invalidateLayout];
        [self.collection layoutIfNeeded];
    }];
}

- (void)longPressed:(UILongPressGestureRecognizer *)press {
    CGPoint point = [press locationInView:self.collection];
    self.dragTouchInView = [press locationInView:self.view];
    if (press.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *path = [self.collection indexPathForItemAtPoint:point];
        if (!path) return;
        if (!self.selecting) [self setSelecting:YES];
        [self beginDragSelectAtIndex:path.item];
    } else if (press.state == UIGestureRecognizerStateChanged) {
        [self updateDragSelectAtPoint:point];
    } else if (press.state == UIGestureRecognizerStateEnded ||
               press.state == UIGestureRecognizerStateCancelled) {
        [self endDragSelect];
    }
}

- (void)dragSelectPanned:(UIPanGestureRecognizer *)pan {
    CGPoint point = [pan locationInView:self.collection];
    self.dragTouchInView = [pan locationInView:self.view];
    if (pan.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *path = [self.collection indexPathForItemAtPoint:point];
        if (!path) return;
        [self beginDragSelectAtIndex:path.item];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        [self updateDragSelectAtPoint:point];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        [self endDragSelect];
    }
}

- (void)beginDragSelectAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.items.count) return;
    self.dragAnchor = index;
    self.dragLastIndex = index;
    // Sweeping applies the opposite of the anchor's current state
    // to the whole range (select run or deselect run).
    self.dragTargetSelected =
        ![self.selectedIDs containsObject:self.items[index][@"id"]];
    [self.selectionFeedback prepare];
    self.collection.scrollEnabled = NO; // range sweep owns the drag
    [self applyDragRangeToIndex:index];
    [self startAutoScrollIfNeeded];
}
- (void)updateDragSelectAtPoint:(CGPoint)point {
    if (self.dragAnchor < 0) return;
    NSIndexPath *path = [self.collection indexPathForItemAtPoint:point];
    if (!path) return;
    if (path.item != self.dragLastIndex) {
        self.dragLastIndex = path.item;
        [self.selectionFeedback selectionChanged];
        [self applyDragRangeToIndex:path.item];
    }
}
- (void)applyDragRangeToIndex:(NSInteger)index {
    NSInteger lo = MIN(self.dragAnchor, index);
    NSInteger hi = MAX(self.dragAnchor, index);
    NSMutableArray<NSIndexPath *> *changed = [NSMutableArray array];
    for (NSInteger i = lo; i <= hi && i < (NSInteger)self.items.count; i++) {
        NSString *itemID = self.items[i][@"id"];
        BOOL isSelected = [self.selectedIDs containsObject:itemID];
        if (isSelected == self.dragTargetSelected) continue;
        if (self.dragTargetSelected) [self.selectedIDs addObject:itemID];
        else [self.selectedIDs removeObject:itemID];
        [changed addObject:[NSIndexPath indexPathForItem:i inSection:0]];
    }
    if (changed.count) {
        [self.collection reloadItemsAtIndexPaths:changed];
        [self refreshTopBar];
        [self refreshBottomBar];
    }
}
- (void)endDragSelect {
    self.collection.scrollEnabled = YES;
    self.dragAnchor = -1;
    self.dragLastIndex = -1;
    [self.autoScrollLink invalidate];
    self.autoScrollLink = nil;
}
// Edge auto-scroll while drag-selecting past the visible rows.
- (void)startAutoScrollIfNeeded {
    if (self.autoScrollLink) return;
    self.autoScrollLink = [CADisplayLink displayLinkWithTarget:self
                                                       selector:@selector(autoScrollTick)];
    [self.autoScrollLink addToRunLoop:[NSRunLoop mainRunLoop]
                              forMode:NSRunLoopCommonModes];
}
- (void)autoScrollTick {
    if (self.dragAnchor < 0) { [self endDragSelect]; return; }
    CGRect frame = self.collection.frame;
    CGFloat y = self.dragTouchInView.y;
    CGFloat delta = 0;
    if (y < CGRectGetMinY(frame) + 70) delta = -8;
    else if (y > CGRectGetMaxY(frame) - 70) delta = 8;
    if (delta == 0) return;
    CGFloat maxOffset = MAX(0, self.collection.contentSize.height +
                            self.collection.contentInset.bottom -
                            self.collection.bounds.size.height);
    CGFloat offset = MIN(MAX(0, self.collection.contentOffset.y + delta), maxOffset);
    if (offset == self.collection.contentOffset.y) return;
    self.collection.contentOffset = CGPointMake(0, offset);
    CGPoint point = [self.view convertPoint:self.dragTouchInView
                                     toView:self.collection];
    [self updateDragSelectAtPoint:point];
}

- (NSInteger)collectionView:(UICollectionView *)collectionView
     numberOfItemsInSection:(NSInteger)section {
    return self.items.count;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    LAGridCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"cell"
                                                                 forIndexPath:indexPath];
    NSDictionary *item = self.items[indexPath.item];
    [cell configureWithItem:item
                  selecting:self.selecting
                   selected:[self.selectedIDs containsObject:item[@"id"]]];
    return cell;
}
- (CGSize)collectionView:(UICollectionView *)collectionView
                  layout:(UICollectionViewLayout *)layout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat side = (collectionView.bounds.size.width - 1.5 * (self.columns - 1))
                   / self.columns;
    return CGSizeMake(side, side);
}
- (void)collectionView:(UICollectionView *)collectionView
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selecting) {
        [self toggleSelectionAtIndexPath:indexPath];
        return;
    }
    LAViewerViewController *viewer =
        [[LAViewerViewController alloc] initWithItems:self.items
                                           startIndex:indexPath.item
                                           unlockMode:self.unlockMode];
    __weak typeof(self) weakSelf = self;
    viewer.onChange = ^{ [weakSelf reloadAll]; };
    // Shared-element fly-in/fly-out (4.5.1). On dismiss the grid
    // first scrolls to wherever the viewer ended up.
    LAViewerTransition *transition = [[LAViewerTransition alloc] init];
    transition.rectForItemID = ^CGRect(NSString *itemID) {
        return [weakSelf gridRectForItemID:itemID];
    };
    transition.imageForItemID = ^UIImage *(NSString *itemID) {
        for (NSDictionary *item in weakSelf.items) {
            if ([item[@"id"] isEqualToString:itemID]) {
                return [[LAStore sharedStore] thumbnailForItem:item];
            }
        }
        return nil;
    };
    transition.willFlyForItemID = ^(NSString *itemID) {
        [weakSelf hideGridCellForItemID:itemID];
    };
    transition.didFinishForItemID = ^(NSString *itemID) {
        weakSelf.hiddenFlyCell.alpha = 1.0;
        weakSelf.hiddenFlyCell = nil;
    };
    self.viewerTransition = transition;
    viewer.transitioningDelegate = transition;
    [self presentViewController:viewer animated:YES completion:nil];
}

- (NSInteger)gridIndexForItemID:(NSString *)itemID {
    for (NSInteger i = 0; i < (NSInteger)self.items.count; i++) {
        if ([self.items[i][@"id"] isEqualToString:itemID]) return i;
    }
    return -1;
}
- (CGRect)gridRectForItemID:(NSString *)itemID {
    NSInteger index = [self gridIndexForItemID:itemID];
    if (index < 0) return CGRectZero;
    NSIndexPath *path = [NSIndexPath indexPathForItem:index inSection:0];
    // Scroll only when the target cell is off-screen (viewer paged
    // away); scrolling a visible cell would make the grid jump
    // under the fly-in animation.
    UICollectionViewCell *visible = [self.collection cellForItemAtIndexPath:path];
    CGRect visibleRect = CGRectMake(0, self.collection.contentOffset.y,
                                    self.collection.bounds.size.width,
                                    self.collection.bounds.size.height);
    if (!visible || !CGRectContainsRect(visibleRect, visible.frame)) {
        [self.collection scrollToItemAtIndexPath:path
                                atScrollPosition:UICollectionViewScrollPositionCenteredVertically
                                        animated:NO];
        [self.collection layoutIfNeeded];
    }
    UICollectionViewCell *cell = [self.collection cellForItemAtIndexPath:path];
    if (!cell) return CGRectZero;
    return [cell convertRect:cell.bounds toView:nil]; // window coords
}
- (void)hideGridCellForItemID:(NSString *)itemID {
    NSInteger index = [self gridIndexForItemID:itemID];
    if (index < 0) return;
    NSIndexPath *path = [NSIndexPath indexPathForItem:index inSection:0];
    UICollectionViewCell *cell = [self.collection cellForItemAtIndexPath:path];
    if ([cell isKindOfClass:[LAGridCell class]]) {
        self.hiddenFlyCell = (LAGridCell *)cell;
        self.hiddenFlyCell.alpha = 0; // whole tile incl. badges
    }
}

- (void)toggleSelectionAtIndexPath:(NSIndexPath *)indexPath {
    NSString *itemID = self.items[indexPath.item][@"id"];
    if ([self.selectedIDs containsObject:itemID]) [self.selectedIDs removeObject:itemID];
    else [self.selectedIDs addObject:itemID];
    [self.collection reloadItemsAtIndexPaths:@[indexPath]];
    [self refreshTopBar];
    [self refreshBottomBar];
}

- (void)setSelecting:(BOOL)selecting {
    _selecting = selecting;
    if (!selecting) [self.selectedIDs removeAllObjects];
    [self.collection reloadData];
    [self refreshTopBar];
    [self refreshBottomBar];
}

- (void)switchToScope:(NSDictionary *)scope {
    _scope = scope;
    if (self.selecting) [self setSelecting:NO];
    [self reloadGrid];
    [self refreshTopBar];
    [self rebuildSidebar];
    [self.sidebarTable reloadData];
}

- (void)reloadGrid {
    NSString *search = self.searchVisible ? self.searchBar.text : nil;
    self.items = [[LAStore sharedStore] itemsForScope:self.scope
                                                search:search
                                                  sort:self.sortKey];
    // Drop selections that no longer exist in this scope.
    NSMutableSet *valid = [NSMutableSet set];
    for (NSDictionary *i in self.items) [valid addObject:i[@"id"]];
    [self.selectedIDs intersectSet:valid];
    [self.collection reloadData];
    BOOL empty = self.items.count == 0;
    self.emptyLabel.hidden = !empty;
    if (empty) {
        NSString *type = self.scope[@"type"];
        if ([type isEqualToString:@"trash"]) {
            self.emptyLabel.text = @"最近删除是空的";
        } else if (search.length) {
            self.emptyLabel.text = @"没有找到匹配的照片或视频";
        } else {
            self.emptyLabel.text = @"这里还没有内容\n点下方导入按钮，或从其他 App 分享到「本地相册」";
        }
    }
    [self refreshBottomBar];
}

- (void)reloadAll {
    // If the current private album got locked/deleted, fall back to all.
    if ([self.scope[@"type"] isEqualToString:@"album"]) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        if (!album || ([album[@"private"] boolValue] && self.unlockMode == LAUnlockLocked)) {
            self.scope = @{@"type": @"all"};
        }
    }
    [self reloadGrid];
    [self refreshTopBar];
    [self rebuildSidebar];
    [self.sidebarTable reloadData];
}

#pragma mark Bottom bar

- (UIButton *)barActionButton:(NSString *)symbol title:(NSString *)title tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = tag;
    [self styleBarButton:b symbol:symbol title:title color:[UIColor labelColor]
               prominent:NO];
    [self.bottomBar.contentView addSubview:b];
    return b;
}

- (void)styleBarButton:(UIButton *)b symbol:(NSString *)symbol title:(NSString *)title
                 color:(UIColor *)color prominent:(BOOL)prominent {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.image = LASymbolImage(symbol, 20);
    cfg.imagePlacement = NSDirectionalRectEdgeTop;
    cfg.imagePadding = 3;
    cfg.baseForegroundColor = prominent ? [UIColor whiteColor] : color;
    cfg.attributedTitle = [[NSAttributedString alloc] initWithString:title
        attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11]}];
    if (prominent) {
        cfg.background.backgroundColor = LAAccentColor();
        cfg.background.cornerRadius = 22;
    }
    b.configuration = cfg;
    b.accessibilityLabel = title;
}

- (void)buildBottomBar {
    self.bottomBar = LAGlassView(26, NO);
    [self.view addSubview:self.bottomBar];
    __weak typeof(self) weakSelf = self;

    // Browse state (preview 02).
    UIButton *importBtn = [self barActionButton:@"tray.and.arrow.down" title:@"导入" tag:21];
    importBtn.showsMenuAsPrimaryAction = YES;
    importBtn.menu = [self importMenu];
    UIButton *searchBtn = [self barActionButton:@"magnifyingglass" title:@"搜索" tag:22];
    [searchBtn addTarget:self action:@selector(toggleSearch)
        forControlEvents:UIControlEventTouchUpInside];
    self.sortButton = [self barActionButton:@"arrow.up.arrow.down" title:@"排序" tag:23];
    self.sortButton.showsMenuAsPrimaryAction = YES;
    UIButton *moreBtn = [self barActionButton:@"ellipsis" title:@"更多" tag:24];
    moreBtn.showsMenuAsPrimaryAction = YES;
    moreBtn.menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:@"新建相册" image:LASymbolImage(@"folder.badge.plus", 18)
                       identifier:nil handler:^(UIAction *a) { [weakSelf sidebarPlusTapped]; }],
        [UIAction actionWithTitle:@"锁定/解锁私密相册" image:LASymbolImage(@"lock.fill", 18)
                       identifier:nil handler:^(UIAction *a) { [weakSelf lockButtonTapped]; }],
        [UIAction actionWithTitle:@"设置" image:LASymbolImage(@"gearshape", 18)
                       identifier:nil handler:^(UIAction *a) { [weakSelf settingsTapped]; }],
    ]];

    // Selecting state (preview 03): 移动 is the orange prominent pill.
    UIButton *moveBtn = [self barActionButton:@"folder" title:@"移动" tag:31];
    [moveBtn addTarget:self action:@selector(moveTapped)
      forControlEvents:UIControlEventTouchUpInside];
    UIButton *shareBtn = [self barActionButton:@"square.and.arrow.up" title:@"分享" tag:32];
    [shareBtn addTarget:self action:@selector(shareTapped)
       forControlEvents:UIControlEventTouchUpInside];
    UIButton *delBtn = [self barActionButton:@"trash" title:@"删除" tag:33];
    [delBtn addTarget:self action:@selector(deleteTapped)
     forControlEvents:UIControlEventTouchUpInside];
    self.selectMoreButton = [self barActionButton:@"ellipsis" title:@"更多" tag:34];
    self.selectMoreButton.showsMenuAsPrimaryAction = YES;
}

- (void)layoutBottomBar {
    UIView *c = self.bottomBar.contentView;
    CGFloat w = self.bottomBar.bounds.size.width;
    CGFloat slot = w / 4;
    for (NSInteger tag = 21; tag <= 24; tag++) {
        [c viewWithTag:tag].frame =
            CGRectMake((tag - 21) * slot + 6, 8, slot - 12, 48);
    }
    for (NSInteger tag = 31; tag <= 34; tag++) {
        [c viewWithTag:tag].frame =
            CGRectMake((tag - 31) * slot + 6, 8, slot - 12, 48);
    }
}

- (void)refreshBottomBar {
    BOOL trash = [self.scope[@"type"] isEqualToString:@"trash"];
    BOOL hasSelection = self.selecting && self.selectedIDs.count > 0;
    UIView *c = self.bottomBar.contentView;
    for (NSInteger tag = 21; tag <= 24; tag++) [c viewWithTag:tag].hidden = self.selecting;
    for (NSInteger tag = 31; tag <= 34; tag++) [c viewWithTag:tag].hidden = !self.selecting;
    UIButton *move = [c viewWithTag:31];
    UIButton *share = [c viewWithTag:32];
    UIButton *del = [c viewWithTag:33];
    [self styleBarButton:move symbol:trash ? @"arrow.uturn.backward" : @"folder"
                   title:trash ? @"恢复" : @"移动"
                   color:[UIColor labelColor] prominent:YES];
    [self styleBarButton:del symbol:@"trash" title:trash ? @"永久删除" : @"删除"
                   color:trash ? [UIColor systemRedColor] : [UIColor labelColor]
               prominent:NO];
    share.enabled = hasSelection && !trash;
    move.enabled = hasSelection;
    del.enabled = hasSelection;
    share.alpha = share.enabled ? 1 : 0.3;
    move.alpha = move.enabled ? 1 : 0.45;
    del.alpha = del.enabled ? 1 : 0.3;
    self.navCountLabel.text = self.selecting
        ? [NSString stringWithFormat:@"%@ / %@",
           LAFormatCount(self.selectedIDs.count), LAFormatCount(self.items.count)]
        : [NSString stringWithFormat:@"%@ 项", LAFormatCount(self.items.count)];
}

- (void)selectTapped {
    [self setSelecting:!self.selecting];
}
- (NSArray<NSString *> *)selectedArray {
    return [self.selectedIDs allObjects];
}
- (void)shareTapped {
    LAStore *store = [LAStore sharedStore];
    NSMutableArray *urls = [NSMutableArray array];
    for (NSString *itemID in self.selectedIDs) {
        NSDictionary *item = [store itemWithID:itemID];
        if (item) [urls addObject:[store fileURLForItem:item]];
    }
    if (!urls.count) return;
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:urls applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.bottomBar;
    [self presentViewController:share animated:YES completion:nil];
}
- (void)moveTapped {
    if ([self.scope[@"type"] isEqualToString:@"trash"]) {
        [[LAStore sharedStore] restoreItemIDs:[self selectedArray]];
        [self setSelecting:NO];
        LAShowToast(self.view, @"已恢复到原相册");
        return;
    }
    LAPickerViewController *picker = [[LAPickerViewController alloc] init];
    picker.pickerTitle = @"移动到";
    picker.includePrivate = YES;
    picker.unlockMode = self.unlockMode;
    picker.allowCreate = YES;
    picker.showCancel = YES;
    NSArray<NSString *> *ids = [self selectedArray];
    __weak typeof(self) weakSelf = self;
    picker.onPickAlbum = ^(NSString *albumID) {
        [[LAStore sharedStore] moveItemIDs:ids toAlbumID:albumID];
        NSDictionary *album = [[LAStore sharedStore] albumWithID:albumID];
        [weakSelf setSelecting:NO];
        LAShowToast(weakSelf.view,
                    [NSString stringWithFormat:@"已移动到「%@」",
                     album[@"name"] ?: @"未分类"]);
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)deleteTapped {
    BOOL trash = [self.scope[@"type"] isEqualToString:@"trash"];
    NSUInteger n = self.selectedIDs.count;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:trash ? [NSString stringWithFormat:@"永久删除 %lu 项？", (unsigned long)n]
                                       : [NSString stringWithFormat:@"删除 %lu 项？", (unsigned long)n]
                         message:trash ? @"文件将被永久删除，无法恢复。"
                                       : @"将移到「最近删除」，可在侧边栏恢复。"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:trash ? @"永久删除" : @"删除"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        if (trash) [[LAStore sharedStore] purgeItemIDs:[weakSelf selectedArray]];
        else [[LAStore sharedStore] trashItemIDs:[weakSelf selectedArray]];
        [weakSelf setSelecting:NO];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    alert.popoverPresentationController.sourceView = self.bottomBar;
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Sidebar

- (void)buildSidebar {
    self.dimView = [[UIView alloc] init];
    self.dimView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    self.dimView.alpha = 0;
    self.dimView.hidden = YES;
    [self.dimView addGestureRecognizer:
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closeSidebar)]];
    [self.view addSubview:self.dimView];

    // Full-height dark drawer (white 0.11) marking the local
    // library, per the handoff doc; content layer, not glass.
    self.sidebar = [[UIView alloc] init];
    self.sidebar.backgroundColor = LADrawerColor();
    self.sidebar.layer.shadowColor = [UIColor blackColor].CGColor;
    self.sidebar.layer.shadowOpacity = 0.35;
    self.sidebar.layer.shadowRadius = 16;
    self.sidebar.layer.shadowOffset = CGSizeMake(4, 0);
    [self.view addSubview:self.sidebar];
    UIView *panel = self.sidebar;

    // Top capsule: only the local library exists, so a single
    // selected pill (no fake system-library segment). Orange
    // new-folder button on the right (doc skeleton).
    self.segmentCapsule = LADarkFillView(24);
    [panel addSubview:self.segmentCapsule];
    UIView *pill = [[UIView alloc] init];
    pill.tag = 40;
    pill.backgroundColor = [UIColor whiteColor];
    pill.layer.cornerRadius = 18;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    [self.segmentCapsule addSubview:pill];
    UIImageView *segIcon = [[UIImageView alloc]
        initWithImage:LASymbolImage(@"lock.shield.fill", 19)];
    segIcon.tag = 41;
    segIcon.tintColor = [UIColor blackColor];
    segIcon.contentMode = UIViewContentModeCenter;
    [pill addSubview:segIcon];
    UILabel *segLabel = [[UILabel alloc] init];
    segLabel.tag = 42;
    segLabel.text = @"本地图库";
    segLabel.font = LAFontWeighted(UIFontTextStyleHeadline, UIFontWeightSemibold);
    segLabel.adjustsFontForContentSizeCategory = YES;
    segLabel.textColor = [UIColor blackColor];
    [pill addSubview:segLabel];

    self.drawerPlusButton = LAIconButtonSized(@"folder.badge.plus", LAAccentColor(), 22);
    LAIconButtonSetLabel(self.drawerPlusButton, @"新建");
    [self.drawerPlusButton addTarget:self action:@selector(sidebarPlusTapped)
                    forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:self.drawerPlusButton];

    self.sidebarTable = [[UITableView alloc] initWithFrame:CGRectZero
                                                     style:UITableViewStylePlain];
    self.sidebarTable.dataSource = self;
    self.sidebarTable.delegate = self;
    self.sidebarTable.rowHeight = 56;
    self.sidebarTable.backgroundColor = [UIColor clearColor];
    self.sidebarTable.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.sidebarTable.showsVerticalScrollIndicator = NO;
    [self.sidebarTable registerClass:[LASidebarCell class]
              forCellReuseIdentifier:@"side"];
    [panel addSubview:self.sidebarTable];

    // Bottom: settings row + local library usage (preview 01).
    self.drawerSeparator = [[UIView alloc] init];
    self.drawerSeparator.backgroundColor = [UIColor colorWithWhite:1 alpha:0.15];
    [panel addSubview:self.drawerSeparator];
    self.drawerSettingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.image = LASymbolImage(@"gearshape", 20);
    cfg.imagePadding = 12;
    cfg.baseForegroundColor = [UIColor whiteColor];
    cfg.attributedTitle = [[NSAttributedString alloc] initWithString:@"设置"
        attributes:@{NSFontAttributeName: LAFont(UIFontTextStyleBody)}];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(0, 16, 0, 0);
    self.drawerSettingsButton.configuration = cfg;
    self.drawerSettingsButton.contentHorizontalAlignment =
        UIControlContentHorizontalAlignmentLeft;
    [self.drawerSettingsButton addTarget:self action:@selector(settingsTapped)
                        forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:self.drawerSettingsButton];
    self.drawerUsageLabel = [[UILabel alloc] init];
    self.drawerUsageLabel.font = LAFont(UIFontTextStyleFootnote);
    self.drawerUsageLabel.adjustsFontForContentSizeCategory = YES;
    self.drawerUsageLabel.textColor = [UIColor colorWithWhite:1 alpha:0.5];
    self.drawerUsageLabel.textAlignment = NSTextAlignmentRight;
    [panel addSubview:self.drawerUsageLabel];

    // Edge + global horizontal swipe drives the drawer with the
    // finger (damped overshoot), per the handoff doc.
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drawerPanned:)];
    pan.delegate = self;
    [self.view addGestureRecognizer:pan];
    UIScreenEdgePanGestureRecognizer *edge =
        [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self
                                                          action:@selector(drawerPanned:)];
    edge.edges = UIRectEdgeLeft;
    edge.delegate = self;
    [self.view addGestureRecognizer:edge];
}

- (void)layoutSidebar {
    CGRect b = self.sidebar.bounds;
    CGFloat safeTop = self.view.safeAreaInsets.top;
    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    self.segmentCapsule.frame = CGRectMake(16, safeTop + 10, b.size.width - 32 - 56, 48);
    UIView *pill = [self.segmentCapsule viewWithTag:40];
    CGFloat pillW = 176;
    pill.frame = CGRectMake((self.segmentCapsule.bounds.size.width - pillW) / 2, 6, pillW, 36);
    [pill viewWithTag:41].frame = CGRectMake(18, 4, 32, 28);
    [pill viewWithTag:42].frame = CGRectMake(54, 0, pillW - 60, 36);
    self.drawerPlusButton.frame = CGRectMake(b.size.width - 60, safeTop + 12, 44, 44);

    CGFloat bottomH = safeBottom + 72;
    self.sidebarTable.frame = CGRectMake(8, safeTop + 70, b.size.width - 16,
                                         b.size.height - safeTop - 70 - bottomH);
    self.drawerSeparator.frame = CGRectMake(16, b.size.height - bottomH, b.size.width - 32, 0.5);
    self.drawerSettingsButton.frame = CGRectMake(0, b.size.height - bottomH + 6, 180, 52);
    self.drawerUsageLabel.frame = CGRectMake(b.size.width - 196,
                                             b.size.height - bottomH + 6, 180, 52);
    self.drawerUsageLabel.text = [NSString stringWithFormat:@"本地库 %@",
        LAFormatBytes([[LAStore sharedStore] totalMediaBytes])];
}

- (void)setSidebarProgress:(CGFloat)progress animated:(BOOL)animated {
    _sidebarProgress = progress;
    self.dimView.hidden = progress <= 0;
    if (!animated) {
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
        return;
    }
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    if (reduceMotion) {
        // Fade instead of slide (HIG motion / accessibility).
        self.sidebar.alpha = progress > 0 ? 0 : 1;
        [self.view layoutIfNeeded];
        [UIView animateWithDuration:0.2 animations:^{
            self.dimView.alpha = progress;
            self.sidebar.alpha = 1;
        } completion:^(BOOL done) {
            self.dimView.hidden = progress <= 0;
            [self setNeedsStatusBarAppearanceUpdate];
        }];
        return;
    }
    [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction
        animations:^{ [self.view layoutIfNeeded]; }
        completion:^(BOOL done) {
            self.dimView.hidden = self.sidebarProgress <= 0;
            [self setNeedsStatusBarAppearanceUpdate];
        }];
}

- (void)openSidebar {
    self.sidebarOpen = YES;
    [self rebuildSidebar];
    [self.sidebarTable reloadData];
    [self setSidebarProgress:1 animated:YES];
    [self setNeedsStatusBarAppearanceUpdate];
}
- (void)closeSidebar {
    self.sidebarOpen = NO;
    [self setSidebarProgress:0 animated:YES];
    [self setNeedsStatusBarAppearanceUpdate];
}

#pragma mark Drawer pan

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (![gesture isKindOfClass:[UIPanGestureRecognizer class]]) return YES;
    if (gesture == self.dragSelectPan) {
        if (!self.selecting || self.sidebarProgress > 0) return NO;
        CGPoint v = [self.dragSelectPan velocityInView:self.view];
        return fabs(v.x) > fabs(v.y) * 1.3; // vertical = grid scroll
    }
    if (self.selecting) return NO; // horizontal drag = drag-select
    if (self.presentedViewController) return NO;
    CGPoint v = [(UIPanGestureRecognizer *)gesture velocityInView:self.view];
    if (fabs(v.x) < fabs(v.y) * 1.4) return NO; // vertical scroll wins
    if (self.sidebarProgress <= 0 && v.x <= 0) return NO;
    if (self.sidebarProgress >= 1 && v.x >= 0) return NO;
    return YES;
}

- (void)drawerPanned:(UIPanGestureRecognizer *)pan {
    CGFloat drawerW = self.view.bounds.size.width * 0.78;
    if (drawerW <= 0) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.panStartProgress = self.sidebarProgress;
        if (self.sidebarProgress <= 0) {
            [self rebuildSidebar];
            [self.sidebarTable reloadData];
        }
        self.dimView.hidden = NO;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat raw = self.panStartProgress +
                      [pan translationInView:self.view].x / drawerW;
        // Damped overshoot past either end.
        CGFloat progress = raw;
        if (raw > 1) progress = 1 + (raw - 1) * 0.25;
        if (raw < 0) progress = raw * 0.25;
        _sidebarProgress = progress;
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat vx = [pan velocityInView:self.view].x;
        BOOL open = vx > 500 || (vx >= -500 && self.sidebarProgress > 0.5);
        self.sidebarOpen = open;
        [self setSidebarProgress:open ? 1 : 0 animated:YES];
        [self setNeedsStatusBarAppearanceUpdate];
    }
}

- (NSDictionary *)rowForAlbum:(NSDictionary *)album indent:(BOOL)indent {
    return @{@"kind": @"album", @"id": album[@"id"], @"name": album[@"name"],
             @"private": album[@"private"] ?: @NO, @"indent": @(indent)};
}

- (NSArray<NSDictionary *> *)rowsForAlbums:(NSArray<NSDictionary *> *)albums
                                   folders:(NSArray<NSDictionary *> *)folders {
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *folder in folders) {
        NSUInteger sub = 0;
        for (NSDictionary *album in albums)
            if ([album[@"folderId"] isEqualToString:folder[@"id"]]) sub++;
        [rows addObject:@{@"kind": @"folder", @"id": folder[@"id"],
                          @"name": folder[@"name"], @"subCount": @(sub),
                          @"private": folder[@"private"] ?: @NO}];
        if ([self.expandedFolders containsObject:folder[@"id"]]) {
            for (NSDictionary *album in albums) {
                if ([album[@"folderId"] isEqualToString:folder[@"id"]]) {
                    [rows addObject:[self rowForAlbum:album indent:YES]];
                }
            }
        }
    }
    for (NSDictionary *album in albums) {
        if (!album[@"folderId"]) [rows addObject:[self rowForAlbum:album indent:NO]];
    }
    return rows;
}

- (void)rebuildSidebar {
    LAStore *store = [LAStore sharedStore];
    NSMutableArray *sections = [NSMutableArray array];
    [sections addObject:@{@"title": @"本地图库", @"key": @"library", @"rows": @[
        @{@"kind": @"scope", @"scopeType": @"all", @"name": @"所有照片",
          @"symbol": @"photo.on.rectangle"},
        @{@"kind": @"scope", @"scopeType": @"uncategorized", @"name": @"未分类",
          @"symbol": @"rectangle.stack.badge.minus"},
        @{@"kind": @"scope", @"scopeType": @"favorites", @"name": @"收藏夹",
          @"symbol": @"heart"},
        @{@"kind": @"scope", @"scopeType": @"trash", @"name": @"最近删除",
          @"symbol": @"trash"},
    ]}];

    NSArray *normalAlbums = [store albumsPrivate:NO space:@"real"];
    NSArray *normalFolders = [store foldersPrivate:NO space:@"real"];

    NSMutableArray *pinned = [NSMutableArray array];
    for (NSDictionary *a in normalAlbums) {
        if ([a[@"pinned"] boolValue]) [pinned addObject:[self rowForAlbum:a indent:NO]];
    }
    if (self.unlockMode != LAUnlockLocked) {
        NSString *space = self.unlockMode == LAUnlockDecoy ? @"decoy" : @"real";
        for (NSDictionary *a in [store albumsPrivate:YES space:space]) {
            if ([a[@"pinned"] boolValue]) [pinned addObject:[self rowForAlbum:a indent:NO]];
        }
    }
    if (pinned.count) [sections addObject:@{@"title": @"固定", @"key": @"pinned",
                                            @"rows": pinned}];

    [sections addObject:@{@"title": @"本地相册", @"key": @"local",
                          @"rows": [self rowsForAlbums:normalAlbums folders:normalFolders]}];

    if (self.unlockMode == LAUnlockLocked) {
        [sections addObject:@{@"title": @"私密相册", @"key": @"private", @"rows": @[
            @{@"kind": @"lockedPrivate", @"name": @"私密相册（已锁定）"},
        ]}];
    } else {
        NSString *space = self.unlockMode == LAUnlockDecoy ? @"decoy" : @"real";
        NSArray *privAlbums = [store albumsPrivate:YES space:space];
        NSArray *privFolders = [store foldersPrivate:YES space:space];
        [sections addObject:@{@"title": @"私密相册", @"key": @"private",
                              @"rows": [self rowsForAlbums:privAlbums folders:privFolders]}];
    }
    self.sidebarSections = sections;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sidebarSections.count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSDictionary *sec = self.sidebarSections[section];
    if ([self.collapsedSections containsObject:sec[@"key"]]) return 0;
    return [sec[@"rows"] count];
}
- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 48;
}
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    NSDictionary *sec = self.sidebarSections[section];
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [UIColor clearColor];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 8, 160, 32)];
    title.text = sec[@"title"];
    title.font = LAFontWeighted(UIFontTextStyleFootnote, UIFontWeightSemibold);
    title.adjustsFontForContentSizeCategory = YES;
    title.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    [header addSubview:title];

    CGFloat w = tableView.bounds.size.width;
    BOOL collapsed = [self.collapsedSections containsObject:sec[@"key"]];
    UIButton *chev = LAIconButton(collapsed ? @"chevron.right" : @"chevron.down",
                                  [UIColor colorWithWhite:1 alpha:0.55]);
    LAIconButtonSetLabel(chev, collapsed ? @"展开" : @"折叠");
    chev.tag = section;
    chev.frame = CGRectMake(w - 48, 2, 44, 44);
    [chev addTarget:self action:@selector(sectionCollapseTapped:)
   forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:chev];

    // Circular … button (fill on glass, not another glass layer).
    UIView *dotFill = LADarkFillView(16);
    dotFill.frame = CGRectMake(w - 92, 8, 32, 32);
    [header addSubview:dotFill];
    UIButton *dots = LAIconButtonSized(@"ellipsis", [UIColor whiteColor], 15);
    LAIconButtonSetLabel(dots, @"分区菜单");
    dots.frame = CGRectMake(-6, -6, 44, 44);
    dots.showsMenuAsPrimaryAction = YES;
    dots.menu = [self menuForSectionKey:sec[@"key"]];
    [dotFill addSubview:dots];

    if ([sec[@"key"] isEqualToString:@"private"]) {
        BOOL locked = self.unlockMode == LAUnlockLocked;
        UIButton *lock = LAIconButton(locked ? @"lock.fill" : @"lock.open.fill",
                                      [UIColor systemRedColor]);
        LAIconButtonSetLabel(lock, locked ? @"解锁私密相册" : @"锁定私密相册");
        lock.frame = CGRectMake(w - 140, 2, 44, 44);
        [lock addTarget:self action:@selector(lockButtonTapped)
       forControlEvents:UIControlEventTouchUpInside];
        [header addSubview:lock];
    }
    return header;
}
- (void)sectionCollapseTapped:(UIButton *)sender {
    NSDictionary *sec = self.sidebarSections[sender.tag];
    if ([self.collapsedSections containsObject:sec[@"key"]])
        [self.collapsedSections removeObject:sec[@"key"]];
    else
        [self.collapsedSections addObject:sec[@"key"]];
    [self.sidebarTable reloadSections:[NSIndexSet indexSetWithIndex:sender.tag]
                      withRowAnimation:UITableViewRowAnimationFade];
}
- (UIMenu *)menuForSectionKey:(NSString *)key {
    __weak typeof(self) weakSelf = self;
    NSMutableArray *actions = [NSMutableArray array];
    if ([key isEqualToString:@"private"]) {
        BOOL locked = self.unlockMode == LAUnlockLocked;
        [actions addObject:[UIAction actionWithTitle:locked ? @"解锁私密相册" : @"锁定私密相册"
            image:LASymbolImage(locked ? @"lock.open.fill" : @"lock.fill", 18)
            identifier:nil handler:^(UIAction *a) { [weakSelf lockButtonTapped]; }]];
        [actions addObject:[UIAction actionWithTitle:@"新建私密相册"
            image:LASymbolImage(@"lock.rectangle.stack", 18)
            identifier:nil handler:^(UIAction *a) { [weakSelf createPrivateAlbumFlow]; }]];
    } else {
        [actions addObject:[UIAction actionWithTitle:@"新建相册"
            image:LASymbolImage(@"folder.badge.plus", 18)
            identifier:nil handler:^(UIAction *a) { [weakSelf sidebarPlusTapped]; }]];
        [actions addObject:[UIAction actionWithTitle:@"新建文件夹"
            image:LASymbolImage(@"folder", 18)
            identifier:nil handler:^(UIAction *a) { [weakSelf sidebarPlusTapped]; }]];
    }
    return [UIMenu menuWithChildren:actions];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    LASidebarCell *cell = [tableView dequeueReusableCellWithIdentifier:@"side"
                                                          forIndexPath:indexPath];
    NSDictionary *row = self.sidebarSections[indexPath.section][@"rows"][indexPath.row];
    LAStore *store = [LAStore sharedStore];
    NSString *kind = row[@"kind"];
    cell.indentRow = [row[@"indent"] boolValue];
    cell.folderRow = [kind isEqualToString:@"folder"];
    cell.rowSelected = NO;
    cell.chevView.hidden = YES;
    cell.countLabel.hidden = NO;
    cell.iconView.backgroundColor = [UIColor clearColor];
    cell.nameLabel.text = row[@"name"];

    if ([kind isEqualToString:@"scope"]) {
        cell.iconView.image = LASymbolImage(row[@"symbol"], 21);
        cell.iconView.contentMode = UIViewContentModeCenter;
        NSUInteger n = [[store itemsForScope:@{@"type": row[@"scopeType"]}
                                      search:nil sort:@"dateDesc"] count];
        cell.countLabel.text = LAFormatCount(n);
        cell.rowSelected = [self.scope[@"type"] isEqualToString:row[@"scopeType"]];
        cell.iconView.tintColor = cell.rowSelected
            ? LAAccentColor() : [UIColor colorWithWhite:1 alpha:0.85];
    } else if ([kind isEqualToString:@"lockedPrivate"]) {
        cell.iconView.image = LASymbolImage(@"lock.fill", 20);
        cell.iconView.tintColor = [UIColor systemRedColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        cell.countLabel.hidden = YES;
    } else if ([kind isEqualToString:@"folder"]) {
        BOOL expanded = [self.expandedFolders containsObject:row[@"id"]];
        cell.iconView.image = LASymbolImage(expanded ? @"folder.fill" : @"folder", 21);
        cell.iconView.tintColor = [UIColor colorWithWhite:1 alpha:0.85];
        cell.iconView.contentMode = UIViewContentModeCenter;
        cell.countLabel.text = [NSString stringWithFormat:@"%lu 个子相册",
                                (unsigned long)[row[@"subCount"] unsignedIntegerValue]];
        cell.chevView.hidden = NO;
        cell.chevView.image = LASymbolImage(expanded ? @"chevron.down" : @"chevron.right", 13);
    } else { // album
        BOOL priv = [row[@"private"] boolValue];
        cell.countLabel.text = LAFormatCount([store countForAlbumID:row[@"id"]]);
        NSDictionary *cover = [store coverItemForAlbumID:row[@"id"]];
        UIImage *thumb = cover ? [store thumbnailForItem:cover] : nil;
        if (thumb) {
            cell.iconView.image = LAResizedImage(thumb, CGSizeMake(76, 76));
            cell.iconView.contentMode = UIViewContentModeScaleAspectFill;
        } else {
            cell.iconView.image = LASymbolImage(priv ? @"lock" : @"folder", 20);
            cell.iconView.tintColor = priv ? [UIColor systemRedColor]
                                           : [UIColor colorWithWhite:1 alpha:0.85];
            cell.iconView.contentMode = UIViewContentModeCenter;
        }
        cell.rowSelected = [self.scope[@"type"] isEqualToString:@"album"] &&
            [self.scope[@"albumId"] isEqualToString:row[@"id"]];
        if (cell.rowSelected && !priv && !cover)
            cell.iconView.tintColor = LAAccentColor();
    }
    [cell setNeedsLayout];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.sidebarSections[indexPath.section][@"rows"][indexPath.row];
    NSString *kind = row[@"kind"];
    if ([kind isEqualToString:@"scope"]) {
        [self switchToScope:@{@"type": row[@"scopeType"]}];
        [self closeSidebar];
    } else if ([kind isEqualToString:@"album"]) {
        [[LAStore sharedStore] touchAlbumID:row[@"id"]];
        [self switchToScope:@{@"type": @"album", @"albumId": row[@"id"]}];
        [self closeSidebar];
    } else if ([kind isEqualToString:@"folder"]) {
        if ([self.expandedFolders containsObject:row[@"id"]]) {
            [self.expandedFolders removeObject:row[@"id"]];
        } else {
            [self.expandedFolders addObject:row[@"id"]];
        }
        [self rebuildSidebar];
        [self.sidebarTable reloadData];
    } else if ([kind isEqualToString:@"lockedPrivate"]) {
        __weak typeof(self) weakSelf = self;
        [self unlockWithCompletion:^(LAUnlockMode mode) {
            if (mode != LAUnlockLocked) {
                [weakSelf rebuildSidebar];
                [weakSelf.sidebarTable reloadData];
                [weakSelf.view setNeedsLayout];
            }
        }];
    }
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    NSDictionary *row = self.sidebarSections[indexPath.section][@"rows"][indexPath.row];
    NSString *kind = row[@"kind"];
    if (![kind isEqualToString:@"album"] && ![kind isEqualToString:@"folder"]) return nil;
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
        previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
            NSMutableArray *actions = [NSMutableArray array];
            [actions addObject:[UIAction actionWithTitle:@"重命名"
                image:[UIImage systemImageNamed:@"pencil"] identifier:nil
                handler:^(UIAction *a) { [weakSelf renameRow:row]; }]];
            if ([kind isEqualToString:@"album"]) {
                NSDictionary *album = [[LAStore sharedStore] albumWithID:row[@"id"]];
                BOOL pinned = [album[@"pinned"] boolValue];
                [actions addObject:[UIAction actionWithTitle:pinned ? @"取消固定" : @"固定"
                    image:[UIImage systemImageNamed:pinned ? @"pin.slash" : @"pin"]
                    identifier:nil
                    handler:^(UIAction *a) {
                        [[LAStore sharedStore] setAlbumID:row[@"id"] pinned:!pinned];
                    }]];
                [actions addObject:[UIAction actionWithTitle:@"移到文件夹"
                    image:[UIImage systemImageNamed:@"folder"] identifier:nil
                    handler:^(UIAction *a) { [weakSelf moveAlbumToFolder:row]; }]];
                {
                    UIAction *del = [UIAction actionWithTitle:@"删除相册"
                        image:[UIImage systemImageNamed:@"trash"] identifier:nil
                        handler:^(UIAction *a) { [weakSelf deleteAlbumRow:row]; }];
                    del.attributes = UIMenuElementAttributesDestructive;
                    [actions addObject:del];
                }
            } else {
                UIAction *del = [UIAction actionWithTitle:@"删除文件夹"
                    image:[UIImage systemImageNamed:@"trash"] identifier:nil
                    handler:^(UIAction *a) { [weakSelf deleteFolderRow:row]; }];
                del.attributes = UIMenuElementAttributesDestructive;
                [actions addObject:del];
            }
            return [UIMenu menuWithTitle:row[@"name"] children:actions];
        }];
}

#pragma mark Album management

- (void)promptNameWithTitle:(NSString *)title
                placeholder:(NSString *)placeholder
                    initial:(NSString *)initial
                 completion:(void (^)(NSString *name))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = placeholder;
        tf.text = initial;
        tf.returnKeyType = UIReturnKeyDone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        NSString *name = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (name.length && completion) completion(name);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)sidebarPlusTapped {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"新建"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"新建相册" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [weakSelf promptNameWithTitle:@"新建相册" placeholder:@"相册名称" initial:nil
                           completion:^(NSString *name) {
            NSString *albumID = [[LAStore sharedStore] createAlbumWithName:name
                                                                   private:NO space:@"real"
                                                                  folderID:nil];
            [weakSelf switchToScope:@{@"type": @"album", @"albumId": albumID}];
            [weakSelf closeSidebar];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"新建文件夹" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [weakSelf promptNameWithTitle:@"新建文件夹" placeholder:@"文件夹名称" initial:nil
                           completion:^(NSString *name) {
            [[LAStore sharedStore] createFolderWithName:name private:NO space:@"real"];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"新建私密相册" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [weakSelf createPrivateAlbumFlow];
    }]];
    if (self.unlockMode != LAUnlockLocked) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"新建私密文件夹"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            NSString *space = weakSelf.unlockMode == LAUnlockDecoy ? @"decoy" : @"real";
            [weakSelf promptNameWithTitle:@"新建私密文件夹" placeholder:@"文件夹名称" initial:nil
                               completion:^(NSString *name) {
                [[LAStore sharedStore] createFolderWithName:name private:YES space:space];
            }];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.sidebar;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)createPrivateAlbumFlow {
    LAStore *store = [LAStore sharedStore];
    __weak typeof(self) weakSelf = self;
    void (^askName)(void) = ^{
        NSString *space = weakSelf.unlockMode == LAUnlockDecoy ? @"decoy" : @"real";
        [weakSelf promptNameWithTitle:@"新建私密相册" placeholder:@"相册名称" initial:nil
                           completion:^(NSString *name) {
            NSString *albumID = [store createAlbumWithName:name private:YES
                                                     space:space folderID:nil];
            [weakSelf switchToScope:@{@"type": @"album", @"albumId": albumID}];
            [weakSelf closeSidebar];
        }];
    };
    if (!store.hasPassword) {
        [self setPasswordFlowWithTitle:@"先设置私密相册密码" decoy:NO completion:^(BOOL ok) {
            if (!ok) return;
            weakSelf.unlockMode = LAUnlockReal;
            askName();
        }];
    } else if (self.unlockMode == LAUnlockLocked) {
        [self unlockWithCompletion:^(LAUnlockMode mode) {
            if (mode != LAUnlockLocked) askName();
        }];
    } else {
        askName();
    }
}

- (void)renameRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    [self promptNameWithTitle:@"重命名" placeholder:@"名称" initial:row[@"name"]
                   completion:^(NSString *name) {
        if ([row[@"kind"] isEqualToString:@"folder"]) {
            [[LAStore sharedStore] renameFolderID:row[@"id"] name:name];
        } else {
            [[LAStore sharedStore] renameAlbumID:row[@"id"] name:name];
        }
        [weakSelf reloadAll];
    }];
}

- (void)moveAlbumToFolder:(NSDictionary *)row {
    LAStore *store = [LAStore sharedStore];
    NSDictionary *album = [store albumWithID:row[@"id"]];
    BOOL priv = [album[@"private"] boolValue];
    NSString *space = album[@"space"] ?: @"real";
    NSArray *folders = [store foldersPrivate:priv space:space];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"移到文件夹"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"无文件夹（顶层）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [store setAlbumID:row[@"id"] folderID:nil];
    }]];
    for (NSDictionary *folder in folders) {
        [sheet addAction:[UIAlertAction actionWithTitle:folder[@"name"]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            [store setAlbumID:row[@"id"] folderID:folder[@"id"]];
        }]];
    }
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"新建文件夹…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [weakSelf promptNameWithTitle:@"新建文件夹" placeholder:@"文件夹名称" initial:nil
                           completion:^(NSString *name) {
            NSString *folderID = [store createFolderWithName:name private:priv space:space];
            [store setAlbumID:row[@"id"] folderID:folderID];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.sidebar;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)deleteAlbumRow:(NSDictionary *)row {
    BOOL priv = [row[@"private"] boolValue];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"删除相册「%@」？", row[@"name"]]
                         message:priv ? @"相册里的照片和视频将移到「最近删除」。"
                                      : @"相册里的照片和视频将移到「未分类」，不会被删除。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        [[LAStore sharedStore] deleteAlbumID:row[@"id"]];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)deleteFolderRow:(NSDictionary *)row {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"删除文件夹「%@」？", row[@"name"]]
                         message:@"里面的相册会回到顶层，不会被删除。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        [[LAStore sharedStore] deleteFolderID:row[@"id"]];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Lock / password

- (void)lockButtonTapped {
    if (self.unlockMode != LAUnlockLocked) {
        [self lockNow];
        LAShowToast(self.view, @"私密相册已锁定");
    } else {
        __weak typeof(self) weakSelf = self;
        [self unlockWithCompletion:^(LAUnlockMode mode) {
            if (mode != LAUnlockLocked) {
                [weakSelf rebuildSidebar];
                [weakSelf.sidebarTable reloadData];
                [weakSelf.view setNeedsLayout];
            }
        }];
    }
}

- (void)lockNow {
    BOOL wasUnlocked = self.unlockMode != LAUnlockLocked;
    self.unlockMode = LAUnlockLocked;
    if (wasUnlocked && self.presentedViewController) {
        // Don't leave a private album/viewer/picker on screen (or in
        // the app-switcher snapshot) after locking.
        [self.presentedViewController dismissViewControllerAnimated:NO completion:nil];
    }
    if ([self.scope[@"type"] isEqualToString:@"album"]) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        if ([album[@"private"] boolValue]) self.scope = @{@"type": @"all"};
    }
    [self reloadAll];
    [self.view setNeedsLayout];
}

- (UIViewController *)topPresenter {
    UIViewController *vc = self;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

- (void)setPasswordFlowWithTitle:(NSString *)title
                           decoy:(BOOL)decoy
                      completion:(void (^)(BOOL ok))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:decoy ? @"输入伪密码后，只会看到伪密码空间里的私密相册。"
                      : @"忘记密码将无法打开私密相册，请牢记。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"密码（至少 4 位）";
        tf.secureTextEntry = YES;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"再输入一次";
        tf.secureTextEntry = YES;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *a) {
        if (completion) completion(NO);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"设置" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        NSString *pw1 = alert.textFields[0].text ?: @"";
        NSString *pw2 = alert.textFields[1].text ?: @"";
        if (pw1.length < 4 || ![pw1 isEqualToString:pw2]) {
            UIAlertController *err = [UIAlertController
                alertControllerWithTitle:@"两次输入不一致或太短" message:nil
                          preferredStyle:UIAlertControllerStyleAlert];
            [err addAction:[UIAlertAction actionWithTitle:@"好"
                                                    style:UIAlertActionStyleDefault handler:nil]];
            [[weakSelf topPresenter] presentViewController:err animated:YES completion:nil];
            if (completion) completion(NO);
            return;
        }
        if (decoy) [[LAStore sharedStore] setDecoyPassword:pw1];
        else [[LAStore sharedStore] setPassword:pw1];
        if (completion) completion(YES);
    }]];
    [[self topPresenter] presentViewController:alert animated:YES completion:nil];
}

- (void)unlockWithCompletion:(void (^)(LAUnlockMode mode))completion {
    LAStore *store = [LAStore sharedStore];
    if (!store.hasPassword) {
        __weak typeof(self) weakSelf = self;
        [self setPasswordFlowWithTitle:@"设置私密相册密码" decoy:NO completion:^(BOOL ok) {
            if (ok) weakSelf.unlockMode = LAUnlockReal;
            if (completion) completion(ok ? LAUnlockReal : LAUnlockLocked);
        }];
        return;
    }
    if (store.faceIDEnabled) {
        LAContext *context = [[LAContext alloc] init];
        NSError *error = nil;
        if ([context canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
                                 error:&error]) {
            __weak typeof(self) weakSelf = self;
            [context evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
                    localizedReason:@"解锁私密相册"
                              reply:^(BOOL success, NSError *authError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (success) {
                        weakSelf.unlockMode = LAUnlockReal;
                        if (completion) completion(LAUnlockReal);
                    } else {
                        [weakSelf promptPasswordWithCompletion:completion];
                    }
                });
            }];
            return;
        }
    }
    [self promptPasswordWithCompletion:completion];
}

- (void)promptPasswordWithCompletion:(void (^)(LAUnlockMode mode))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"解锁私密相册"
                                                                   message:@"输入密码"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"密码";
        tf.secureTextEntry = YES;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *a) {
        if (completion) completion(LAUnlockLocked);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"解锁" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        LAUnlockMode mode = [[LAStore sharedStore]
            verifyPassword:alert.textFields.firstObject.text ?: @""];
        if (mode == LAUnlockLocked) {
            UIAlertController *err = [UIAlertController alertControllerWithTitle:@"密码不正确"
                                                                           message:nil
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [err addAction:[UIAlertAction actionWithTitle:@"好"
                                                    style:UIAlertActionStyleDefault handler:nil]];
            [[weakSelf topPresenter] presentViewController:err animated:YES completion:nil];
        } else {
            weakSelf.unlockMode = mode;
        }
        if (completion) completion(mode);
    }]];
    [[self topPresenter] presentViewController:alert animated:YES completion:nil];
}

#pragma mark Import

- (NSString *)importTargetAlbumID {
    // Import into the album being viewed; smart scopes go to 未分类.
    if ([self.scope[@"type"] isEqualToString:@"album"]) return self.scope[@"albumId"];
    return @""; // 未分类: empty albumId
}

- (void)afterImport {
    // Imports land in the viewed album, or 未分类 from smart scopes;
    // from 收藏/最近删除 jump there so the new items are visible.
    NSString *type = self.scope[@"type"];
    if ([type isEqualToString:@"favorites"] || [type isEqualToString:@"trash"]) {
        [self switchToScope:@{@"type": @"uncategorized"}];
    } else {
        [self reloadAll];
    }
}

- (void)importFromPhotos {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 0; // unlimited multi-select
    config.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[
        [PHPickerFilter imagesFilter], [PHPickerFilter videosFilter],
    ]];
    PHPickerViewController *picker =
        [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!results.count) return;
    NSString *albumID = [self importTargetAlbumID];
    __weak typeof(self) weakSelf = self;
    __block NSInteger imported = 0;
    dispatch_group_t group = dispatch_group_create();
    for (PHPickerResult *result in results) {
        NSItemProvider *provider = result.itemProvider;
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
            // The temporary URL is only valid inside this handler,
            // and the store copies synchronously, so import here.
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
                    @synchronized (weakSelf) { imported++; }
                }
            }
            dispatch_group_leave(group);
        }];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        LAShowToast(weakSelf.view,
                    [NSString stringWithFormat:@"已导入 %ld 项到本地图库", (long)imported]);
        [weakSelf afterImport];
    });
}

- (void)importFromFiles {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeImage, UTTypeMovie] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSString *albumID = [self importTargetAlbumID];
    NSInteger imported = 0;
    for (NSURL *url in urls) {
        if ([[LAStore sharedStore] importFileAtURL:url albumID:albumID
                                      originalName:url.lastPathComponent]) {
            imported++;
        }
    }
    LAShowToast(self.view,
                [NSString stringWithFormat:@"已导入 %ld 项到本地图库", (long)imported]);
    [self afterImport];
}

- (void)importFromClipboard {
    UIImage *image = [UIPasteboard generalPasteboard].image;
    if (!image) {
        LAShowToast(self.view, @"剪贴板里没有图片");
        return;
    }
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.95);
    NSString *itemID = [[LAStore sharedStore] importImageData:jpeg
                                                      albumID:[self importTargetAlbumID]
                                                 originalName:@"粘贴的图片.jpg"];
    LAShowToast(self.view, itemID ? @"已粘贴到本地图库" : @"粘贴失败");
    if (itemID) [self afterImport];
}

#pragma mark Settings

- (void)requireRealUnlockThen:(void (^)(void))block {
    // Changing passwords requires the real space unlocked; a decoy
    // session (or a locked one) must not be able to take over.
    if (![LAStore sharedStore].hasPassword || self.unlockMode == LAUnlockReal) {
        block();
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self unlockWithCompletion:^(LAUnlockMode mode) {
        if (mode == LAUnlockReal) block();
        else if (mode == LAUnlockDecoy) {
            UIAlertController *err = [UIAlertController
                alertControllerWithTitle:@"需要先解锁私密相册" message:nil
                          preferredStyle:UIAlertControllerStyleAlert];
            [err addAction:[UIAlertAction actionWithTitle:@"好"
                                                    style:UIAlertActionStyleDefault handler:nil]];
            [[weakSelf topPresenter] presentViewController:err animated:YES completion:nil];
        }
    }];
}

- (void)settingsTapped {
    LASettingsViewController *settings = [[LASettingsViewController alloc] init];
    __weak typeof(self) weakSelf = self;
    settings.onLockNow = ^{
        [weakSelf lockNow];
        [weakSelf closeSidebar];
    };
    // Password flows present from the settings sheet itself, so hand
    // them a presenter: temporarily present via the settings nav stack.
    settings.onChangePassword = ^{
        [weakSelf requireRealUnlockThen:^{
            [weakSelf setPasswordFlowWithTitle:@"修改私密相册密码" decoy:NO completion:nil];
        }];
    };
    settings.onSetDecoyPassword = ^{
        [weakSelf requireRealUnlockThen:^{
            [weakSelf setPasswordFlowWithTitle:@"设置伪密码" decoy:YES completion:nil];
        }];
    };
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:settings];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

@end

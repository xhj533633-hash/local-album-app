#import "LAViewer.h"
#import "LAUI.h"
#import "LAPicker.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

#pragma mark - Viewer cell

@interface LAViewerCell : UICollectionViewCell <UIScrollViewDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, copy) void (^onTap)(void);
@property (nonatomic, strong, nullable) NSDictionary *item;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, strong, nullable) NSUUID *loadToken;
- (void)configureWithItem:(NSDictionary *)item;
- (void)setActive:(BOOL)active; // video: create/release AVPlayer (4.5.5)
- (void)play;
- (void)pause;
- (BOOL)isVideo;
- (void)togglePlayback;
- (CGFloat)zoomScale;
@end

@implementation LAViewerCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor blackColor];
        self.scrollView = [[UIScrollView alloc] initWithFrame:self.bounds];
        self.scrollView.delegate = self;
        self.scrollView.minimumZoomScale = 1.0;
        self.scrollView.maximumZoomScale = 5.0;
        self.scrollView.showsHorizontalScrollIndicator = NO;
        self.scrollView.showsVerticalScrollIndicator = NO;
        [self.contentView addSubview:self.scrollView];

        self.imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        self.imageView.contentMode = UIViewContentModeScaleAspectFit;
        [self.scrollView addSubview:self.imageView];

        self.playButton = LAIconButtonSized(@"play.circle.fill",
                                            [UIColor colorWithWhite:1 alpha:0.9], 56);
        [self.playButton addTarget:self action:@selector(playTapped)
                  forControlEvents:UIControlEventTouchUpInside];
        self.playButton.hidden = YES;
        [self.contentView addSubview:self.playButton];

        UITapGestureRecognizer *doubleTap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(doubleTapped:)];
        doubleTap.numberOfTapsRequired = 2;
        [self.scrollView addGestureRecognizer:doubleTap];
        UITapGestureRecognizer *singleTap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(singleTapped)];
        [singleTap requireGestureRecognizerToFail:doubleTap];
        [self.scrollView addGestureRecognizer:singleTap];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.scrollView.frame = self.bounds;
    if (self.scrollView.zoomScale == 1.0) {
        self.imageView.frame = self.bounds;
        self.scrollView.contentSize = self.bounds.size;
    }
    self.playerLayer.frame = self.bounds;
    self.playButton.frame = CGRectMake((self.bounds.size.width - 72) / 2,
                                       (self.bounds.size.height - 72) / 2, 72, 72);
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return self.imageView;
}
- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    CGFloat w = MAX(scrollView.bounds.size.width, scrollView.contentSize.width);
    CGFloat h = MAX(scrollView.bounds.size.height, scrollView.contentSize.height);
    self.imageView.center = CGPointMake(w / 2, h / 2);
}

- (void)singleTapped { if (self.onTap) self.onTap(); }
- (void)doubleTapped:(UITapGestureRecognizer *)tap {
    if (self.scrollView.zoomScale > 1.01) {
        [self.scrollView setZoomScale:1.0 animated:YES];
    } else {
        CGPoint p = [tap locationInView:self.imageView];
        CGFloat scale = 2.5;
        CGSize size = CGSizeMake(self.bounds.size.width / scale,
                                 self.bounds.size.height / scale);
        [self.scrollView zoomToRect:CGRectMake(p.x - size.width / 2,
                                               p.y - size.height / 2,
                                               size.width, size.height)
                           animated:YES];
    }
}

- (CGFloat)zoomScale { return self.scrollView.zoomScale; }
- (BOOL)isVideo { return [self.item[@"kind"] isEqualToString:@"video"]; }

- (void)releasePlayer {
    [self.player pause];
    [self.playerLayer removeFromSuperlayer];
    self.player = nil;
    self.playerLayer = nil;
    if ([self isVideo]) {
        self.playButton.hidden = NO;
        [self setPlayIcon:@"play.circle.fill"];
    }
}
- (void)setActive:(BOOL)active {
    _active = active;
    if (![self isVideo]) return;
    if (active && !self.player) {
        // Only the current page owns an AVPlayer (4.5.5); neighbours
        // show the poster thumbnail until they become current.
        LAStore *store = [LAStore sharedStore];
        self.player = [AVPlayer playerWithURL:[store fileURLForItem:self.item]];
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        self.playerLayer.frame = self.bounds;
        [self.contentView.layer insertSublayer:self.playerLayer
                                         below:self.playButton.layer];
        self.playButton.hidden = NO;
        [self setPlayIcon:@"play.circle.fill"];
    } else if (!active && self.player) {
        [self releasePlayer];
    }
}

- (void)configureWithItem:(NSDictionary *)item {
    [self releasePlayer];
    _active = NO;
    self.item = item;
    self.loadToken = [NSUUID UUID];
    [self.scrollView setZoomScale:1.0 animated:NO];
    LAStore *store = [LAStore sharedStore];
    BOOL isVideo = [self isVideo];
    self.scrollView.scrollEnabled = !isVideo;
    // Poster/placeholder from the thumbnail first; the full image
    // decodes asynchronously, downsampled to ~2x screen size for
    // zoom headroom, so paging never blocks on a huge original.
    self.imageView.image = [store thumbnailForItem:item];
    self.playButton.hidden = !isVideo;
    if (isVideo) {
        [self setPlayIcon:@"play.circle.fill"];
    } else {
        NSUUID *token = self.loadToken;
        UIImage *full = [UIImage imageWithContentsOfFile:
                         [store fileURLForItem:item].path];
        CGSize screen = [UIScreen mainScreen].bounds.size;
        CGSize target = CGSizeMake(MIN(screen.width * 2, 2048),
                                   MIN(screen.height * 2, 2048));
        __weak typeof(self) weakSelf = self;
        [full prepareThumbnailOfSize:target
                   completionHandler:^(UIImage *decoded) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!decoded) return;
                if (![weakSelf.loadToken isEqual:token]) return; // reused
                weakSelf.imageView.image = decoded;
            });
        }];
    }
    [self setNeedsLayout];
}

- (void)setPlayIcon:(NSString *)symbol {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:56
                                                        weight:UIImageSymbolWeightMedium];
    [self.playButton setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg]
                     forState:UIControlStateNormal];
}
- (void)togglePlayback {
    if (!self.player) [self setActive:YES];
    if (self.player.rate > 0) [self pause]; else [self play];
}
- (void)playTapped {
    [self togglePlayback];
}
- (void)play {
    if (!self.player) return;
    [self.player play];
    [self setPlayIcon:@"pause.circle.fill"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.player.rate > 0) self.playButton.hidden = YES;
    });
}
- (void)pause {
    [self.player pause];
    if (self.player) {
        self.playButton.hidden = NO;
        [self setPlayIcon:@"play.circle.fill"];
    }
}
- (void)prepareForReuse {
    [super prepareForReuse];
    self.loadToken = nil; // cancels the pending async decode
    [self releasePlayer];
    _active = NO;
    self.item = nil;
    self.imageView.image = nil;
    [self.scrollView setZoomScale:1.0 animated:NO];
}

@end

#pragma mark - Info panel

@interface LAInfoViewController : UIViewController <UITableViewDataSource>
@property (nonatomic, strong) NSDictionary *item;
@property (nonatomic, copy) void (^onNoteSaved)(void);
@end

@implementation LAInfoViewController {
    NSArray *_rows;
    UITextField *_noteField;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.title = @"信息";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone
                                        target:self action:@selector(doneTapped)];
    LAStore *store = [LAStore sharedStore];
    NSDictionary *album = [store albumWithID:self.item[@"albumId"]];
    BOOL isVideo = [self.item[@"kind"] isEqualToString:@"video"];
    NSMutableArray *rows = [NSMutableArray arrayWithArray:@[
        @[@"文件名", self.item[@"originalName"] ?: @"—"],
        @[@"所在相册", album[@"name"] ?: @"未分类"],
        @[@"类型", isVideo ? @"视频" : @"照片"],
        @[@"尺寸", [NSString stringWithFormat:@"%.0f × %.0f",
                     [self.item[@"width"] doubleValue], [self.item[@"height"] doubleValue]]],
        @[@"大小", LAFormatBytes([self.item[@"fileSize"] longLongValue])],
        @[@"拍摄/创建", LAFormatDate([self.item[@"createdAt"] doubleValue])],
        @[@"导入", LAFormatDate([self.item[@"importedAt"] doubleValue])],
    ]];
    if (isVideo) {
        [rows insertObject:@[@"时长", LAFormatDuration([self.item[@"duration"] doubleValue])]
                   atIndex:4];
    }
    _rows = rows;

    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero
                                                      style:UITableViewStyleInsetGrouped];
    table.dataSource = self;
    table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:table];
    [NSLayoutConstraint activateConstraints:@[
        [table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? (NSInteger)_rows.count : 1;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 1 ? @"备注（可搜索）" : nil;
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"info"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                              reuseIdentifier:@"info"];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.section == 1) {
        cell.textLabel.text = nil;
        cell.detailTextLabel.text = nil;
        if (!_noteField) {
            _noteField = [[UITextField alloc] init];
            _noteField.placeholder = @"添加备注…";
            _noteField.text = self.item[@"note"];
            _noteField.returnKeyType = UIReturnKeyDone;
            _noteField.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:_noteField];
            [NSLayoutConstraint activateConstraints:@[
                [_noteField.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
                [_noteField.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
                [_noteField.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],
                [_noteField.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8],
            ]];
        }
        return cell;
    }
    cell.textLabel.text = _rows[indexPath.row][0];
    cell.detailTextLabel.text = _rows[indexPath.row][1];
    return cell;
}
- (void)doneTapped {
    [[LAStore sharedStore] setItemID:self.item[@"id"] note:_noteField.text ?: @""];
    if (self.onNoteSaved) self.onNoteSaved();
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

#pragma mark - Viewer

@interface LAViewerViewController () <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
                                      UIGestureRecognizerDelegate>
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *items;
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, assign) LAUnlockMode unlockMode;
@property (nonatomic, strong) UICollectionView *collection;
@property (nonatomic, strong) UIVisualEffectView *topBar;
@property (nonatomic, strong) UIVisualEffectView *bottomBar;
@property (nonatomic, strong) UIVisualEffectView *albumBar;
@property (nonatomic, strong) UIScrollView *albumScroll;
@property (nonatomic, strong) UIButton *albumButton;
@property (nonatomic, strong) UIButton *favButton;
@property (nonatomic, assign) BOOL chromeHidden;
@property (nonatomic, assign) BOOL albumBarVisible;
@property (nonatomic, strong) UIPanGestureRecognizer *dismissPan;
@end

@implementation LAViewerViewController

- (instancetype)initWithItems:(NSArray<NSDictionary *> *)items
                   startIndex:(NSInteger)startIndex
                   unlockMode:(LAUnlockMode)unlockMode {
    self = [super init];
    if (self) {
        _items = [items mutableCopy];
        _index = MAX(0, MIN(startIndex, (NSInteger)items.count - 1));
        _unlockMode = unlockMode;
        // OverFullScreen so the grid shows through while the
        // swipe-down dismiss fades the black backdrop (4.5.2).
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    }
    return self;
}

- (NSDictionary *)currentItem {
    if (!self.items.count) return nil;
    return self.items[MAX(0, MIN(self.index, (NSInteger)self.items.count - 1))];
}

- (NSInteger)currentIndex { return self.index; }
- (NSString *)currentItemID { return self.currentItem[@"id"]; }
- (LAViewerCell *)currentCell {
    if (!self.items.count) return nil;
    NSIndexPath *path = [NSIndexPath indexPathForItem:self.index inSection:0];
    UICollectionViewCell *cell = [self.collection cellForItemAtIndexPath:path];
    return [cell isKindOfClass:[LAViewerCell class]] ? (LAViewerCell *)cell : nil;
}
- (UIImage *)currentImage {
    UIImage *img = [self currentCell].imageView.image;
    if (img) return img;
    NSDictionary *item = self.currentItem;
    return item ? [[LAStore sharedStore] thumbnailForItem:item] : nil;
}
- (void)setContentHiddenForTransition:(BOOL)hidden {
    self.collection.alpha = hidden ? 0 : 1;
    if (hidden) {
        self.topBar.alpha = 0;
        self.bottomBar.alpha = 0;
        self.albumBar.alpha = 0;
    } else if (!self.chromeHidden) {
        self.topBar.alpha = 1;
        self.bottomBar.alpha = 1;
        if (self.albumBarVisible) self.albumBar.alpha = 1;
    }
}
- (void)fadeChromeForDismiss:(void (^)(void))completion {
    [UIView animateWithDuration:0.12 animations:^{
        self.topBar.alpha = 0;
        self.bottomBar.alpha = 0;
        self.albumBar.alpha = 0;
    } completion:^(BOOL done) { if (completion) completion(); }];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    layout.minimumLineSpacing = 0;
    layout.minimumInteritemSpacing = 0;
    self.collection = [[UICollectionView alloc] initWithFrame:self.view.bounds
                                         collectionViewLayout:layout];
    self.collection.dataSource = self;
    self.collection.delegate = self;
    self.collection.pagingEnabled = YES;
    self.collection.showsHorizontalScrollIndicator = NO;
    self.collection.backgroundColor = [UIColor blackColor];
    self.collection.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.collection registerClass:[LAViewerCell class] forCellWithReuseIdentifier:@"page"];
    [self.view addSubview:self.collection];

    [self buildTopBar];
    [self buildAlbumBar];
    [self buildBottomBar];
    [self refreshChrome];

    // Swipe-down to dismiss (4.5.2). Delegate gates it to 1x zoom
    // and downward-dominant movement; paging/zoom win otherwise.
    self.dismissPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissPanned:)];
    self.dismissPan.delegate = self;
    self.dismissPan.maximumNumberOfTouches = 1;
    [self.view addGestureRecognizer:self.dismissPan];
}

#pragma mark Swipe-down dismiss (4.5.2)

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != self.dismissPan) return YES;
    LAViewerCell *cell = [self currentCell];
    if (cell && cell.zoomScale > 1.01) return NO; // zoomed: pan the image
    CGPoint v = [self.dismissPan velocityInView:self.view];
    return v.y > 0 && fabs(v.y) > fabs(v.x) * 1.3;
}

- (void)dismissPanned:(UIPanGestureRecognizer *)pan {
    CGPoint t = [pan translationInView:self.view];
    CGFloat dy = MAX(0, t.y);
    CGFloat progress = MIN(dy / 140.0, 1.0);
    if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat scale = 1.0 - 0.25 * progress; // floor 0.75
        CGAffineTransform transform =
            CGAffineTransformScale(CGAffineTransformMakeTranslation(t.x * 0.4, dy),
                                   scale, scale);
        self.collection.transform = transform;
        self.view.backgroundColor =
            [UIColor colorWithWhite:0 alpha:1.0 - 0.75 * progress];
        CGFloat chrome = (self.chromeHidden ? 0 : 1.0) * (1.0 - progress);
        self.topBar.alpha = chrome;
        self.bottomBar.alpha = chrome;
        self.albumBar.alpha = self.albumBarVisible ? chrome : 0;
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat vy = [pan velocityInView:self.view].y;
        BOOL finish = pan.state == UIGestureRecognizerStateEnded &&
                      (dy > 110 || vy > 650);
        if (finish) {
            // Hand the dragged frame to the fly-back animation.
            self.dismissStartRect = [self draggedImageRectWithTranslation:t
                                                                 progress:progress];
            self.dismissBackdropAlpha = 1.0 - 0.75 * progress;
            [self pauseAllCells];
            [self dismissViewControllerAnimated:YES completion:nil];
        } else {
            [UIView animateWithDuration:0.32 delay:0
                 usingSpringWithDamping:0.86 initialSpringVelocity:0
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                self.collection.transform = CGAffineTransformIdentity;
                self.view.backgroundColor = [UIColor blackColor];
                CGFloat chrome = self.chromeHidden ? 0 : 1.0;
                self.topBar.alpha = chrome;
                self.bottomBar.alpha = chrome;
                self.albumBar.alpha = self.albumBarVisible ? chrome : 0;
            } completion:nil];
        }
    }
}

// Aspect-fit image rect after the drag transform, in window coords.
- (CGRect)draggedImageRectWithTranslation:(CGPoint)t progress:(CGFloat)progress {
    UIImage *img = [self currentImage];
    CGRect bounds = self.view.bounds;
    if (!img || img.size.width <= 0 || img.size.height <= 0) return CGRectZero;
    CGFloat scale = MIN(bounds.size.width / img.size.width,
                        bounds.size.height / img.size.height);
    CGSize size = CGSizeMake(img.size.width * scale, img.size.height * scale);
    CGRect fit = CGRectMake((bounds.size.width - size.width) / 2,
                            (bounds.size.height - size.height) / 2,
                            size.width, size.height);
    CGFloat dragScale = 1.0 - 0.25 * progress;
    CGPoint collCenter = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    CGPoint center = CGPointMake(
        collCenter.x + (CGRectGetMidX(fit) - collCenter.x) * dragScale + t.x * 0.4,
        collCenter.y + (CGRectGetMidY(fit) - collCenter.y) * dragScale + MAX(0, t.y));
    CGRect rect = CGRectMake(center.x - size.width * dragScale / 2,
                             center.y - size.height * dragScale / 2,
                             size.width * dragScale, size.height * dragScale);
    return [self.view convertRect:rect toView:nil];
}


- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    self.collection.frame = b;
    UICollectionViewFlowLayout *layout =
        (UICollectionViewFlowLayout *)self.collection.collectionViewLayout;
    if (!CGSizeEqualToSize(layout.itemSize, b.size)) {
        layout.itemSize = b.size;
        [layout invalidateLayout];
        [self.collection setContentOffset:CGPointMake(self.index * b.size.width, 0)
                                 animated:NO];
    }
    self.topBar.frame = CGRectMake(12, safe.top + 6, b.size.width - 24, 52);
    CGFloat bottomY = b.size.height - safe.bottom - 64;
    self.bottomBar.frame = CGRectMake(12, bottomY, b.size.width - 24, 52);
    self.albumBar.frame = CGRectMake(12, bottomY - 76, b.size.width - 24, 68);
    self.albumScroll.frame = self.albumBar.bounds;
    [self layoutBarButtons];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.collection.transform = CGAffineTransformIdentity;
    self.view.backgroundColor = [UIColor blackColor];
    self.dismissStartRect = CGRectZero;
    self.dismissBackdropAlpha = 0;
    [self.collection reloadData];
    [self.collection layoutIfNeeded];
    [self.collection setContentOffset:
        CGPointMake(self.index * self.view.bounds.size.width, 0) animated:NO];
    [self refreshChrome];
    [self activateCurrentCell];
}

#pragma mark Chrome

- (UIButton *)barButton:(NSString *)symbol action:(SEL)action in:(UIView *)parent {
    UIButton *b = LAIconButton(symbol, [UIColor labelColor]);
    NSDictionary *labels = @{@"chevron.left": @"返回", @"heart": @"收藏",
        @"info.circle": @"信息", @"square.and.arrow.up": @"分享",
        @"folder": @"移动到相册", @"trash": @"删除", @"ellipsis.circle": @"更多"};
    if (labels[symbol]) LAIconButtonSetLabel(b, labels[symbol]);
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:b];
    return b;
}

- (void)buildTopBar {
    self.topBar = LAGlassView(26, NO);
    [self.view addSubview:self.topBar];
    UIView *c = self.topBar.contentView;
    [self barButton:@"chevron.left" action:@selector(closeTapped) in:c].tag = 1;

    self.albumButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.albumButton.titleLabel.font = LAFontWeighted(UIFontTextStyleSubheadline, UIFontWeightSemibold);
    self.albumButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    [self.albumButton setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [self.albumButton addTarget:self action:@selector(toggleAlbumBar)
               forControlEvents:UIControlEventTouchUpInside];
    self.albumButton.tag = 2;
    [c addSubview:self.albumButton];

    self.favButton = [self barButton:@"heart" action:@selector(favTapped) in:c];
    self.favButton.tag = 3;
    [self barButton:@"info.circle" action:@selector(infoTapped) in:c].tag = 4;
}

- (void)buildBottomBar {
    self.bottomBar = LAGlassView(26, NO);
    [self.view addSubview:self.bottomBar];
    UIView *c = self.bottomBar.contentView;
    [self barButton:@"square.and.arrow.up" action:@selector(shareTapped) in:c].tag = 11;
    [self barButton:@"folder" action:@selector(moveTapped) in:c].tag = 12;
    [self barButton:@"trash" action:@selector(deleteTapped) in:c].tag = 13;
    UIButton *more = [self barButton:@"ellipsis.circle" action:nil in:c];
    more.tag = 14;
    more.showsMenuAsPrimaryAction = YES;
    __weak typeof(self) weakSelf = self;
    more.menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:@"存回系统相册" image:[UIImage systemImageNamed:@"photo.badge.plus"]
                       identifier:nil handler:^(UIAction *a) { [weakSelf saveToPhotos]; }],
        [UIAction actionWithTitle:@"编辑备注" image:[UIImage systemImageNamed:@"note.text"]
                       identifier:nil handler:^(UIAction *a) { [weakSelf infoTapped]; }],
    ]];
}

- (void)buildAlbumBar {
    self.albumBar = LAGlassView(20, NO);
    self.albumBar.alpha = 0;
    self.albumBar.hidden = YES;
    [self.view addSubview:self.albumBar];
    self.albumScroll = [[UIScrollView alloc] init];
    self.albumScroll.showsHorizontalScrollIndicator = NO;
    [self.albumBar.contentView addSubview:self.albumScroll];
}

- (void)layoutBarButtons {
    UIView *top = self.topBar.contentView;
    CGFloat w = self.topBar.bounds.size.width;
    [top viewWithTag:1].frame = CGRectMake(4, 4, 44, 44);
    self.albumButton.frame = CGRectMake(52, 4, w - 52 - 96, 44);
    self.favButton.frame = CGRectMake(w - 92, 4, 44, 44);
    [top viewWithTag:4].frame = CGRectMake(w - 48, 4, 44, 44);

    UIView *bottom = self.bottomBar.contentView;
    CGFloat bw = self.bottomBar.bounds.size.width;
    CGFloat slot = bw / 4;
    for (NSInteger tag = 11; tag <= 14; tag++) {
        [bottom viewWithTag:tag].frame =
            CGRectMake((tag - 11) * slot + (slot - 44) / 2, 4, 44, 44);
    }
}

- (void)refreshChrome {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    LAStore *store = [LAStore sharedStore];
    NSDictionary *album = [store albumWithID:item[@"albumId"]];
    NSString *title = [NSString stringWithFormat:@"%@  ·  Add To",
                       album[@"name"] ?: @"未分类"];
    [self.albumButton setTitle:title forState:UIControlStateNormal];
    BOOL fav = [item[@"favorite"] boolValue];
    [self.favButton setImage:LASymbolImage(fav ? @"heart.fill" : @"heart", 20)
                    forState:UIControlStateNormal];
    self.favButton.tintColor = fav ? [UIColor systemRedColor] : [UIColor labelColor];
    if (self.albumBarVisible) [self rebuildAlbumBar];
}

- (void)setChromeHidden:(BOOL)hidden {
    _chromeHidden = hidden;
    [UIView animateWithDuration:0.25 animations:^{
        self.topBar.alpha = hidden ? 0 : 1;
        self.bottomBar.alpha = hidden ? 0 : 1;
        if (hidden) self.albumBar.alpha = 0;
        else if (self.albumBarVisible) self.albumBar.alpha = 1;
    }];
}

#pragma mark Album Bar

- (void)toggleAlbumBar {
    self.albumBarVisible = !self.albumBarVisible;
    if (self.albumBarVisible) {
        self.albumBar.hidden = NO;
        [self rebuildAlbumBar];
    }
    [UIView animateWithDuration:0.25 animations:^{
        self.albumBar.alpha = self.albumBarVisible ? 1 : 0;
    } completion:^(BOOL done) {
        if (!self.albumBarVisible) self.albumBar.hidden = YES;
    }];
}

- (void)rebuildAlbumBar {
    for (UIView *v in [self.albumScroll.subviews copy]) [v removeFromSuperview];
    LAStore *store = [LAStore sharedStore];
    NSMutableArray *albums = [NSMutableArray array];
    [albums addObject:@{@"id": @"", @"name": @"未分类", @"private": @NO,
                        @"pinned": @YES, @"lastUsedAt": @0}];
    [albums addObjectsFromArray:[store albumsPrivate:NO space:@"real"]];
    if (self.unlockMode == LAUnlockReal) {
        [albums addObjectsFromArray:[store albumsPrivate:YES space:@"real"]];
    } else if (self.unlockMode == LAUnlockDecoy) {
        [albums addObjectsFromArray:[store albumsPrivate:YES space:@"decoy"]];
    }
    // Pinned first, then recently used, then the rest by name.
    [albums sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL pa = [a[@"pinned"] boolValue], pb = [b[@"pinned"] boolValue];
        if (pa != pb) return pa ? NSOrderedAscending : NSOrderedDescending;
        double ra = [a[@"lastUsedAt"] doubleValue], rb = [b[@"lastUsedAt"] doubleValue];
        if (ra != rb) return ra > rb ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];

    NSString *currentAlbumID = self.currentItem[@"albumId"];
    CGFloat x = 8;
    for (NSDictionary *album in albums) {
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeCustom];
        BOOL current = [album[@"id"] isEqualToString:currentAlbumID];
        chip.backgroundColor = current ? [UIColor systemBlueColor]
                                       : [UIColor tertiarySystemFillColor];
        chip.layer.cornerRadius = 14;
        chip.layer.cornerCurve = kCACornerCurveContinuous;
        chip.clipsToBounds = YES;

        UIImageView *cover = [[UIImageView alloc] initWithFrame:CGRectMake(6, 8, 36, 36)];
        cover.contentMode = UIViewContentModeScaleAspectFill;
        cover.layer.cornerRadius = 8;
        cover.clipsToBounds = YES;
        NSDictionary *coverItem = [store coverItemForAlbumID:album[@"id"]];
        cover.image = coverItem ? [store thumbnailForItem:coverItem]
                                : LASymbolImage([album[@"id"] length] ? @"folder" : @"rectangle.stack.badge.minus", 18);
        cover.tintColor = current ? [UIColor whiteColor] : [UIColor systemBlueColor];
        [chip addSubview:cover];

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(48, 8, 92, 36)];
        label.text = album[@"name"];
        label.font = LAFontWeighted(UIFontTextStyleFootnote, UIFontWeightMedium);
        label.adjustsFontForContentSizeCategory = YES;
        label.textColor = current ? [UIColor whiteColor] : [UIColor labelColor];
        label.numberOfLines = 2;
        [chip addSubview:label];

        chip.frame = CGRectMake(x, 8, 146, 52);
        chip.accessibilityIdentifier = album[@"id"];
        [chip addTarget:self action:@selector(albumChipTapped:)
       forControlEvents:UIControlEventTouchUpInside];
        [self.albumScroll addSubview:chip];
        x += 146 + 8;
    }
    self.albumScroll.contentSize = CGSizeMake(x, 68);
}

- (void)albumChipTapped:(UIButton *)chip {
    NSDictionary *item = self.currentItem;
    NSString *albumID = chip.accessibilityIdentifier;
    if (!item || [item[@"albumId"] isEqualToString:albumID]) return;
    LAStore *store = [LAStore sharedStore];
    [store moveItemIDs:@[item[@"id"]] toAlbumID:albumID];
    // Refresh local copy so title/chip state is right.
    NSDictionary *updated = [store itemWithID:item[@"id"]];
    if (updated) self.items[self.index] = updated;
    NSDictionary *album = [store albumWithID:albumID];
    LAShowToast(self.view, [NSString stringWithFormat:@"已移动到「%@」", album[@"name"] ?: @"未分类"]);
    [self refreshChrome];
    if (self.onChange) self.onChange();
}

#pragma mark Actions

- (void)closeTapped {
    [self pauseAllCells];
    self.dismissStartRect = CGRectZero;
    self.dismissBackdropAlpha = 0;
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)favTapped {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    BOOL fav = ![item[@"favorite"] boolValue];
    [[LAStore sharedStore] setItemIDs:@[item[@"id"]] favorite:fav];
    NSDictionary *updated = [[LAStore sharedStore] itemWithID:item[@"id"]];
    if (updated) self.items[self.index] = updated;
    [self refreshChrome];
    if (self.onChange) self.onChange();
}
- (void)infoTapped {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    LAInfoViewController *info = [[LAInfoViewController alloc] init];
    info.item = item;
    __weak typeof(self) weakSelf = self;
    info.onNoteSaved = ^{ if (weakSelf.onChange) weakSelf.onChange(); };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:info];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)shareTapped {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    NSURL *url = [[LAStore sharedStore] fileURLForItem:item];
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                              applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.bottomBar;
    [self presentViewController:share animated:YES completion:nil];
}
- (void)moveTapped {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    LAPickerViewController *picker = [[LAPickerViewController alloc] init];
    picker.pickerTitle = @"移动到";
    picker.includePrivate = YES;
    picker.unlockMode = self.unlockMode;
    picker.allowCreate = YES;
    picker.showCancel = YES;
    __weak typeof(self) weakSelf = self;
    picker.onPickAlbum = ^(NSString *albumID) {
        LAStore *store = [LAStore sharedStore];
        [store moveItemIDs:@[item[@"id"]] toAlbumID:albumID];
        NSDictionary *updated = [store itemWithID:item[@"id"]];
        if (updated && weakSelf.index < (NSInteger)weakSelf.items.count) {
            weakSelf.items[weakSelf.index] = updated;
        }
        NSDictionary *album = [store albumWithID:albumID];
        LAShowToast(weakSelf.view,
                    [NSString stringWithFormat:@"已移动到「%@」",
                     album[@"name"] ?: @"未分类"]);
        [weakSelf refreshChrome];
        if (weakSelf.onChange) weakSelf.onChange();
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)deleteTapped {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    BOOL trashed = [item[@"deletedAt"] doubleValue] > 0;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:trashed ? @"永久删除这项？" : @"移到最近删除？"
                         message:trashed ? @"文件将被永久删除，无法恢复。"
                                         : @"可在侧边栏「最近删除」里恢复。"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:trashed ? @"永久删除" : @"删除"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        LAStore *store = [LAStore sharedStore];
        if (trashed) [store purgeItemIDs:@[item[@"id"]]];
        else [store trashItemIDs:@[item[@"id"]]];
        [weakSelf.items removeObjectAtIndex:weakSelf.index];
        if (weakSelf.onChange) weakSelf.onChange();
        if (!weakSelf.items.count) {
            [weakSelf closeTapped];
            return;
        }
        weakSelf.index = MIN(weakSelf.index, (NSInteger)weakSelf.items.count - 1);
        [weakSelf.collection reloadData];
        [weakSelf.collection layoutIfNeeded];
        [weakSelf.collection setContentOffset:
            CGPointMake(weakSelf.index * weakSelf.view.bounds.size.width, 0)
                                     animated:NO];
        [weakSelf refreshChrome];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    alert.popoverPresentationController.sourceView = self.bottomBar;
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)saveToPhotos {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    NSURL *url = [[LAStore sharedStore] fileURLForItem:item];
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    __weak typeof(self) weakSelf = self;
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        if (isVideo) {
            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
        } else {
            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:url];
        }
    } completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LAShowToast(weakSelf.view, success ? @"已存回系统相册" : @"存回失败，请检查相册权限");
        });
    }];
}

#pragma mark Collection

- (NSInteger)collectionView:(UICollectionView *)collectionView
     numberOfItemsInSection:(NSInteger)section {
    return self.items.count;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    LAViewerCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"page"
                                                                   forIndexPath:indexPath];
    [cell configureWithItem:self.items[indexPath.item]];
    __weak typeof(self) weakSelf = self;
    __weak LAViewerCell *weakCell = cell;
    // Video tap = play/pause and keep HUD up; photo tap toggles
    // HUD (4.5.3). Single tap already waits for double-tap to fail,
    // so the HUD never flickers on a zoom double-tap.
    cell.onTap = ^{
        if ([weakCell isVideo]) {
            [weakCell togglePlayback];
            [weakSelf setChromeHidden:NO];
        } else {
            [weakSelf setChromeHidden:!weakSelf.chromeHidden];
        }
    };
    if (indexPath.item == self.index) [cell setActive:YES];
    return cell;
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self settlePage];
}
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self settlePage];
}
- (void)settlePage {
    CGFloat w = self.view.bounds.size.width;
    if (w <= 0) return;
    NSInteger page = (NSInteger)llround(self.collection.contentOffset.x / w);
    page = MAX(0, MIN(page, (NSInteger)self.items.count - 1));
    if (page != self.index) {
        self.index = page;
        [self refreshChrome];
    }
    [self activateCurrentCell];
}
- (void)activateCurrentCell {
    for (UICollectionViewCell *cell in self.collection.visibleCells) {
        if (![cell isKindOfClass:[LAViewerCell class]]) continue;
        NSIndexPath *path = [self.collection indexPathForCell:cell];
        [(LAViewerCell *)cell setActive:(path && path.item == self.index)];
    }
}
- (void)pauseAllCells {
    for (UICollectionViewCell *cell in self.collection.visibleCells) {
        if ([cell isKindOfClass:[LAViewerCell class]]) {
            [(LAViewerCell *)cell pause];
            [(LAViewerCell *)cell setActive:NO]; // release AVPlayer
        }
    }
}

@end

#pragma mark - Shared-element transition (4.5.1)

static CGRect LAAspectFitRect(CGSize imageSize, CGRect bounds) {
    if (imageSize.width <= 0 || imageSize.height <= 0) return bounds;
    CGFloat scale = MIN(bounds.size.width / imageSize.width,
                        bounds.size.height / imageSize.height);
    CGSize size = CGSizeMake(imageSize.width * scale, imageSize.height * scale);
    return CGRectMake(CGRectGetMidX(bounds) - size.width / 2,
                      CGRectGetMidY(bounds) - size.height / 2,
                      size.width, size.height);
}

@interface LAViewerAnimator : NSObject <UIViewControllerAnimatedTransitioning>
@property (nonatomic, assign) BOOL presenting;
@property (nonatomic, weak) LAViewerTransition *owner;
@end

@implementation LAViewerAnimator

- (NSTimeInterval)transitionDuration:(id<UIViewControllerContextTransitioning>)ctx {
    if (UIAccessibilityIsReduceMotionEnabled()) return 0.25;
    if (self.presenting) return 0.28;
    LAViewerViewController *viewer =
        (LAViewerViewController *)[ctx viewControllerForKey:UITransitionContextFromViewControllerKey];
    // Button close fades the HUD first (0.12s); swipe-down already did.
    return CGRectIsEmpty(viewer.dismissStartRect) ? 0.40 : 0.25;
}

- (void)animateTransition:(id<UIViewControllerContextTransitioning>)ctx {
    UIView *container = [ctx containerView];
    UIViewController *fromVC = [ctx viewControllerForKey:UITransitionContextFromViewControllerKey];
    UIViewController *toVC = [ctx viewControllerForKey:UITransitionContextToViewControllerKey];
    LAViewerViewController *viewer = (LAViewerViewController *)
        (self.presenting ? toVC : fromVC);
    NSString *itemID = viewer.currentItemID;
    CGRect cellRect = (itemID && self.owner.rectForItemID)
        ? self.owner.rectForItemID(itemID) : CGRectZero;
    UIImage *image = viewer.currentImage;
    if (!image && itemID && self.owner.imageForItemID) {
        image = self.owner.imageForItemID(itemID);
    }
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    if (reduceMotion || CGRectIsEmpty(cellRect) || !image) {
        [self crossfade:ctx container:container from:fromVC to:toVC];
        return;
    }
    // Cell rect arrives in window coords; container is full-window.
    CGRect cellInContainer = [container convertRect:cellRect fromView:nil];
    CGRect fitRect = LAAspectFitRect(image.size, container.bounds);

    UIView *backdrop = [[UIView alloc] initWithFrame:container.bounds];
    backdrop.backgroundColor = [UIColor blackColor];
    UIImageView *flyer = [[UIImageView alloc] initWithImage:image];
    flyer.contentMode = UIViewContentModeScaleAspectFill;
    flyer.clipsToBounds = YES;

    if (self.presenting) {
        toVC.view.frame = [ctx finalFrameForViewController:toVC];
        [container addSubview:toVC.view];
        [viewer setContentHiddenForTransition:YES];
        backdrop.alpha = 0;
        [container addSubview:backdrop];
        flyer.frame = cellInContainer;
        [container addSubview:flyer];
        if (itemID && self.owner.willFlyForItemID) self.owner.willFlyForItemID(itemID);
        [UIView animateWithDuration:0.28 delay:0
             usingSpringWithDamping:0.88 initialSpringVelocity:0.3
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            flyer.frame = fitRect;
            backdrop.alpha = 1;
        } completion:^(BOOL done) {
            [flyer removeFromSuperview];
            [backdrop removeFromSuperview];
            [viewer setContentHiddenForTransition:NO];
            if (itemID && self.owner.didFinishForItemID) {
                self.owner.didFinishForItemID(itemID);
            }
            [ctx completeTransition:![ctx transitionWasCancelled]];
        }];
    } else {
        BOOL fromPan = !CGRectIsEmpty(viewer.dismissStartRect);
        CGRect startRect = fromPan
            ? [container convertRect:viewer.dismissStartRect fromView:nil]
            : fitRect;
        // ROOT CAUSE of the v1.3 blank-screen bug: the viewer is
        // presented OverFullScreen, so the presenting (grid) view
        // was never removed from the window. Inserting toVC.view
        // into the transition container REPARENTS it out of the
        // window; when UIKit tears the container down after
        // completeTransition, the grid view goes with it and the
        // window is left blank and untouchable. Only add toVC.view
        // when it is not already in a hierarchy (full-screen style).
        if (!toVC.view.superview) {
            [container insertSubview:toVC.view belowSubview:fromVC.view];
        }
        toVC.view.frame = [ctx finalFrameForViewController:toVC];
        toVC.view.alpha = 1;
        toVC.view.userInteractionEnabled = YES;
        backdrop.alpha = viewer.dismissBackdropAlpha > 0
            ? viewer.dismissBackdropAlpha : 1;
        [container addSubview:backdrop];
        flyer.frame = startRect;
        [container addSubview:flyer];
        if (itemID && self.owner.willFlyForItemID) self.owner.willFlyForItemID(itemID);
        void (^flyBack)(void) = ^{
            fromVC.view.alpha = 0;
            [UIView animateWithDuration:fromPan ? 0.25 : 0.28 delay:0
                 usingSpringWithDamping:0.88 initialSpringVelocity:0.3
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                flyer.frame = cellInContainer;
                backdrop.alpha = 0;
            } completion:^(BOOL done) {
                // Safety teardown on every path: no snapshot or
                // backdrop left in the container, alphas and
                // interaction restored, hidden grid cell shown.
                [flyer removeFromSuperview];
                [backdrop removeFromSuperview];
                fromVC.view.alpha = 1;
                fromVC.view.userInteractionEnabled = YES;
                toVC.view.alpha = 1;
                toVC.view.userInteractionEnabled = YES;
                [viewer setContentHiddenForTransition:NO];
                if (itemID && self.owner.didFinishForItemID) {
                    self.owner.didFinishForItemID(itemID);
                }
                [ctx completeTransition:![ctx transitionWasCancelled]];
            }];
        };
        if (fromPan) flyBack();
        else [viewer fadeChromeForDismiss:flyBack];
    }
}

- (void)crossfade:(id<UIViewControllerContextTransitioning>)ctx
        container:(UIView *)container
             from:(UIViewController *)fromVC
               to:(UIViewController *)toVC {
    if (self.presenting) {
        toVC.view.frame = [ctx finalFrameForViewController:toVC];
        toVC.view.alpha = 0;
        [container addSubview:toVC.view];
        [UIView animateWithDuration:0.25 animations:^{
            toVC.view.alpha = 1;
        } completion:^(BOOL done) {
            [ctx completeTransition:![ctx transitionWasCancelled]];
        }];
    } else {
        // Same OverFullScreen reparenting trap as the fly-back
        // path: never move toVC.view if it is already on screen.
        if (!toVC.view.superview) {
            [container insertSubview:toVC.view belowSubview:fromVC.view];
        }
        toVC.view.frame = [ctx finalFrameForViewController:toVC];
        toVC.view.alpha = 1;
        toVC.view.userInteractionEnabled = YES;
        [UIView animateWithDuration:0.25 animations:^{
            fromVC.view.alpha = 0;
        } completion:^(BOOL done) {
            fromVC.view.alpha = 1;
            fromVC.view.userInteractionEnabled = YES;
            toVC.view.alpha = 1;
            toVC.view.userInteractionEnabled = YES;
            LAViewerViewController *viewer =
                (LAViewerViewController *)fromVC;
            [viewer setContentHiddenForTransition:NO];
            NSString *itemID = viewer.currentItemID;
            if (itemID && self.owner.didFinishForItemID) {
                self.owner.didFinishForItemID(itemID);
            }
            [ctx completeTransition:![ctx transitionWasCancelled]];
        }];
    }
}
@end

@implementation LAViewerTransition
- (id<UIViewControllerAnimatedTransitioning>)
    animationControllerForPresentedController:(UIViewController *)presented
                         presentingController:(UIViewController *)presenting
                             sourceController:(UIViewController *)source {
    LAViewerAnimator *animator = [[LAViewerAnimator alloc] init];
    animator.presenting = YES;
    animator.owner = self;
    return animator;
}
- (id<UIViewControllerAnimatedTransitioning>)
    animationControllerForDismissedController:(UIViewController *)dismissed {
    LAViewerAnimator *animator = [[LAViewerAnimator alloc] init];
    animator.presenting = NO;
    animator.owner = self;
    return animator;
}
@end

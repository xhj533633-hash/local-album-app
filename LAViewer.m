#import "LAViewer.h"
#import "LAUI.h"
#import "LAPicker.h"
#import "LAAppSettings.h"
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
        self.backgroundColor = [UIColor clearColor];
        self.scrollView = [[UIScrollView alloc] initWithFrame:self.bounds];
        self.scrollView.delegate = self;
        self.scrollView.minimumZoomScale = 1.0;
        self.scrollView.maximumZoomScale = 5.0;
        self.scrollView.showsHorizontalScrollIndicator = NO;
        self.scrollView.showsVerticalScrollIndicator = NO;
        self.scrollView.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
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
    if (![LAAppSettings sharedSettings].doubleTapZoom) return;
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

#pragma mark - Filmstrip cell (5.5 scrubber)

@interface LAFilmCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
- (void)configureWithItem:(NSDictionary *)item current:(BOOL)current;
@end
@implementation LAFilmCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        self.imageView.contentMode = UIViewContentModeScaleAspectFill;
        self.imageView.clipsToBounds = YES;
        self.imageView.layer.cornerRadius = 6;
        self.imageView.layer.cornerCurve = kCACornerCurveContinuous;
        self.imageView.backgroundColor = [UIColor tertiarySystemFillColor];
        [self.contentView addSubview:self.imageView];
    }
    return self;
}
- (void)layoutSubviews { [super layoutSubviews]; self.imageView.frame = self.bounds; }
- (void)configureWithItem:(NSDictionary *)item current:(BOOL)current {
    // Small display size; reuses the shared thumbnail cache (no
    // separate full-size decode for the strip).
    self.imageView.image = [[LAStore sharedStore] thumbnailForItem:item];
    self.imageView.layer.borderWidth = current ? 2 : 0;
    self.imageView.layer.borderColor = [UIColor whiteColor].CGColor;
    self.transform = current ? CGAffineTransformMakeScale(1.18, 1.18)
                             : CGAffineTransformIdentity;
    self.alpha = current ? 1 : 0.75;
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
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UICollectionView *filmStrip;
@property (nonatomic, strong) UIVisualEffectView *videoBadge;
@property (nonatomic, strong) UIVisualEffectView *albumBadge;
@property (nonatomic, strong) UILabel *videoBadgeLabel;
@property (nonatomic, strong) UIButton *albumBadgeButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, assign) NSInteger filmCount;
@property (nonatomic, strong) UIVisualEffectView *albumBar;
@property (nonatomic, strong) UIScrollView *albumScroll;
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
- (BOOL)immersive { return self.chromeHidden; }
- (UIColor *)backdropColor {
    return self.chromeHidden ? [UIColor blackColor]
                             : [UIColor systemBackgroundColor];
}
- (NSArray<UIView *> *)chromeViews {
    return @[self.topBar, self.bottomBar, self.filmStrip,
             self.videoBadge, self.albumBadge];
}
- (void)setContentHiddenForTransition:(BOOL)hidden {
    self.collection.alpha = hidden ? 0 : 1;
    for (UIView *v in [self chromeViews]) v.alpha = hidden ? 0 : (self.chromeHidden ? 0 : 1);
    self.albumBar.alpha = (!hidden && !self.chromeHidden && self.albumBarVisible) ? 1 : 0;
}
- (void)fadeChromeForDismiss:(void (^)(void))completion {
    [UIView animateWithDuration:0.12 animations:^{
        for (UIView *v in [self chromeViews]) v.alpha = 0;
        self.albumBar.alpha = 0;
    } completion:^(BOOL done) { if (completion) completion(); }];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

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
    self.collection.backgroundColor = [UIColor clearColor];
    self.collection.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.collection registerClass:[LAViewerCell class] forCellWithReuseIdentifier:@"page"];
    [self.view addSubview:self.collection];

    [self buildTopBar];
    [self buildBadges];
    [self buildAlbumBar];
    [self buildFilmStrip];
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
    if (![LAAppSettings sharedSettings].swipeDownDismiss) return NO;
    LAViewerCell *cell = [self currentCell];
    if (cell && cell.zoomScale > 1.01) return NO; // zoomed: pan the image
    CGPoint v = [self.dismissPan velocityInView:self.view];
    return v.y > 0 && fabs(v.y) > fabs(v.x) * 1.3;
}

- (void)dismissPanned:(UIPanGestureRecognizer *)pan {
    CGPoint t = [pan translationInView:self.view];
    CGFloat dy = MAX(0, t.y);
    CGFloat progress = MIN(dy / 150.0, 1.0);
    if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat scale = 1.0 - 0.22 * progress; // floor 0.78
        CGAffineTransform transform =
            CGAffineTransformScale(CGAffineTransformMakeTranslation(t.x * 0.4, dy),
                                   scale, scale);
        self.collection.transform = transform;
        self.collection.layer.cornerRadius = 20 * progress;
        self.collection.layer.cornerCurve = kCACornerCurveContinuous;
        self.collection.clipsToBounds = YES;
        CGFloat baseWhite = self.chromeHidden ? 0
            : (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? 0 : 1);
        self.view.backgroundColor =
            [UIColor colorWithWhite:baseWhite alpha:1.0 - 0.75 * progress];
        CGFloat chrome = (self.chromeHidden ? 0 : 1.0) * MAX(0, 1.0 - progress * 2.8);
        for (UIView *v in [self chromeViews]) v.alpha = chrome;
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
            self.dismissCornerRadius = 20 * progress;
            [self pauseAllCells];
            [self dismissViewControllerAnimated:YES completion:nil];
        } else {
            [UIView animateWithDuration:0.28 delay:0
                 usingSpringWithDamping:0.85 initialSpringVelocity:0.35
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                self.collection.transform = CGAffineTransformIdentity;
                self.collection.layer.cornerRadius = 0;
                self.view.backgroundColor = [self backdropColor];
                CGFloat chrome = self.chromeHidden ? 0 : 1.0;
                for (UIView *v in [self chromeViews]) v.alpha = chrome;
                self.albumBar.alpha = (self.albumBarVisible && !self.chromeHidden) ? chrome : 0;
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
    CGFloat dragScale = 1.0 - 0.22 * progress;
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
    self.videoBadge.frame = CGRectMake(12, safe.top + 66, 76, 28);
    self.albumBadge.frame = CGRectMake(b.size.width - 12 - 132, safe.top + 66, 132, 28);
    self.albumBadgeButton.frame = self.albumBadge.bounds;
    CGFloat bottomY = b.size.height - safe.bottom - 56;
    self.bottomBar.frame = CGRectMake(12, bottomY, b.size.width - 24, 52);
    // Settings 查看器·胶片条尺寸： 44/56/72 item side.
    CGFloat filmSide = [LAAppSettings sharedSettings].filmstripItemSide;
    UICollectionViewFlowLayout *filmLayout =
        (UICollectionViewFlowLayout *)self.filmStrip.collectionViewLayout;
    if (filmLayout.itemSize.width != filmSide) {
        filmLayout.itemSize = CGSizeMake(filmSide, filmSide);
        [filmLayout invalidateLayout];
    }
    CGFloat filmH = filmSide + 12;
    self.filmStrip.frame = CGRectMake(0, bottomY - filmH - 8, b.size.width, filmH);
    CGFloat filmInset = MAX(0, (b.size.width - filmSide) / 2);
    self.filmStrip.contentInset = UIEdgeInsetsMake(0, filmInset, 0, filmInset);
    self.albumBar.frame = CGRectMake(12, bottomY - filmH - 84, b.size.width - 24, 68);
    self.albumScroll.frame = self.albumBar.bounds;
    [self layoutBarButtons];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.collection.transform = CGAffineTransformIdentity;
    self.collection.layer.cornerRadius = 0;
    self.dismissCornerRadius = 0;
    // Settings 查看器·打开默认沉浸： straight to black, HUD hidden.
    _chromeHidden = [LAAppSettings sharedSettings].defaultImmersive;
    self.view.backgroundColor = [self backdropColor];
    for (UIView *v in [self chromeViews]) v.alpha = _chromeHidden ? 0 : 1;
    self.albumBadge.hidden = ![LAAppSettings sharedSettings].showAlbumBadge;
    [self setNeedsStatusBarAppearanceUpdate];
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
        @"folder": @"移动到相册", @"trash": @"删除", @"ellipsis": @"更多",
        @"photo.badge.plus": @"存回系统相册"};
    if (labels[symbol]) LAIconButtonSetLabel(b, labels[symbol]);
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:b];
    return b;
}


// 5.5 GlassControlFactory, adapted: native liquid glass (LAGlassView,
// iOS 27 refraction) instead of the doc's flat secondarySystemBackground
// 88% fill; 44pt circles/capsules, label-coloured symbols so controls
// stay readable on the white default background.
- (UIVisualEffectView *)glassCircle:(NSString *)symbol action:(SEL)action {
    UIVisualEffectView *g = LAGlassView(22, YES);
    UIButton *b = [self barButton:symbol action:action in:g.contentView];
    b.frame = CGRectMake(0, 0, 44, 44);
    return g;
}

- (void)buildTopBar {
    self.topBar = [[UIView alloc] init];
    [self.view addSubview:self.topBar];
    [self.topBar addSubview:[self glassCircle:@"chevron.left"
                                       action:@selector(closeTapped)]];
    // Centre capsule: date + count (no location metadata is stored,
    // so no place name is invented).
    UIVisualEffectView *capsule = LAGlassView(22, NO);
    capsule.tag = 20;
    [self.topBar addSubview:capsule];
    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.font = LAFontWeighted(UIFontTextStyleSubheadline, UIFontWeightSemibold);
    self.titleLabel.adjustsFontForContentSizeCategory = YES;
    self.titleLabel.textColor = [UIColor labelColor];
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    [capsule.contentView addSubview:self.titleLabel];
    self.subtitleLabel = [[UILabel alloc] init];
    self.subtitleLabel.font = LAFont(UIFontTextStyleCaption1);
    self.subtitleLabel.adjustsFontForContentSizeCategory = YES;
    self.subtitleLabel.textColor = [UIColor secondaryLabelColor];
    self.subtitleLabel.textAlignment = NSTextAlignmentCenter;
    [capsule.contentView addSubview:self.subtitleLabel];

    UIVisualEffectView *moreGlass = LAGlassView(22, YES);
    moreGlass.tag = 21;
    UIButton *more = [self barButton:@"ellipsis" action:nil in:moreGlass.contentView];
    more.frame = CGRectMake(0, 0, 44, 44);
    LAIconButtonSetLabel(more, @"更多");
    more.showsMenuAsPrimaryAction = YES;
    __weak typeof(self) weakSelf = self;
    more.menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:@"移动到相册" image:[UIImage systemImageNamed:@"folder"]
                       identifier:nil handler:^(UIAction *a) { [weakSelf moveTapped]; }],
        [UIAction actionWithTitle:@"存回系统相册" image:[UIImage systemImageNamed:@"photo.badge.plus"]
                       identifier:nil handler:^(UIAction *a) { [weakSelf saveToPhotos]; }],
        [UIAction actionWithTitle:@"编辑备注" image:[UIImage systemImageNamed:@"note.text"]
                       identifier:nil handler:^(UIAction *a) { [weakSelf infoTapped]; }],
    ]];
    [self.topBar addSubview:moreGlass];
}

- (void)buildBadges {
    // Second row (5.5): left live/video badge, right album badge.
    self.videoBadge = LAGlassView(14, NO);
    self.videoBadgeLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 76, 28)];
    self.videoBadgeLabel.font = LAFontWeighted(UIFontTextStyleCaption1, UIFontWeightSemibold);
    self.videoBadgeLabel.adjustsFontForContentSizeCategory = YES;
    self.videoBadgeLabel.textColor = [UIColor labelColor];
    self.videoBadgeLabel.textAlignment = NSTextAlignmentCenter;
    [self.videoBadge.contentView addSubview:self.videoBadgeLabel];
    [self.view addSubview:self.videoBadge];

    self.albumBadge = LAGlassView(14, YES);
    self.albumBadgeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.albumBadgeButton.titleLabel.font =
        LAFontWeighted(UIFontTextStyleCaption1, UIFontWeightSemibold);
    self.albumBadgeButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    self.albumBadgeButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.albumBadgeButton setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [self.albumBadgeButton addTarget:self action:@selector(toggleAlbumBar)
                    forControlEvents:UIControlEventTouchUpInside];
    LAIconButtonSetLabel(self.albumBadgeButton, @"所属相册，点按移动");
    [self.albumBadge.contentView addSubview:self.albumBadgeButton];
    [self.view addSubview:self.albumBadge];
}

- (void)buildFilmStrip {
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    layout.itemSize = CGSizeMake(44, 44);
    layout.minimumLineSpacing = 6;
    layout.minimumInteritemSpacing = 6;
    self.filmStrip = [[UICollectionView alloc] initWithFrame:CGRectZero
                                        collectionViewLayout:layout];
    self.filmStrip.dataSource = self;
    self.filmStrip.delegate = self;
    self.filmStrip.showsHorizontalScrollIndicator = NO;
    self.filmStrip.backgroundColor = [UIColor clearColor];
    self.filmStrip.contentInsetAdjustmentBehavior =
        UIScrollViewContentInsetAdjustmentNever;
    [self.filmStrip registerClass:[LAFilmCell class]
       forCellWithReuseIdentifier:@"film"];
    [self.view addSubview:self.filmStrip];
    self.filmCount = -1;
}

- (void)buildBottomBar {
    self.bottomBar = [[UIView alloc] init];
    [self.view addSubview:self.bottomBar];
    [self.bottomBar addSubview:[self glassCircle:@"square.and.arrow.up"
                                          action:@selector(shareTapped)]];
    // Centre three-in-one capsule: favourite / info / save back to
    // Photos (no image-adjustment feature exists, so the third slot
    // is the existing save action, not a fake adjust button).
    UIVisualEffectView *capsule = LAGlassView(22, NO);
    capsule.tag = 30;
    [self.bottomBar addSubview:capsule];
    self.favButton = [self barButton:@"heart" action:@selector(favTapped)
                                  in:capsule.contentView];
    [self barButton:@"info.circle" action:@selector(infoTapped)
                 in:capsule.contentView].tag = 31;
    [self barButton:@"photo.badge.plus" action:@selector(saveToPhotos)
                 in:capsule.contentView].tag = 32;
    UIVisualEffectView *del = [self glassCircle:@"trash"
                                         action:@selector(deleteTapped)];
    del.tag = 33;
    [self.bottomBar addSubview:del];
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
    CGFloat w = self.topBar.bounds.size.width;
    self.topBar.subviews[0].frame = CGRectMake(0, 4, 44, 44);
    UIView *capsule = [self.topBar viewWithTag:20];
    CGFloat capW = MIN(220, w - 44 * 2 - 24);
    capsule.frame = CGRectMake((w - capW) / 2, 4, capW, 44);
    self.titleLabel.frame = CGRectMake(8, 3, capW - 16, 20);
    self.subtitleLabel.frame = CGRectMake(8, 23, capW - 16, 16);
    [self.topBar viewWithTag:21].frame = CGRectMake(w - 44, 4, 44, 44);

    CGFloat bw = self.bottomBar.bounds.size.width;
    self.bottomBar.subviews[0].frame = CGRectMake(0, 4, 44, 44);
    UIView *mid = [self.bottomBar viewWithTag:30];
    CGFloat midW = 44 * 3 + 16;
    mid.frame = CGRectMake((bw - midW) / 2, 4, midW, 44);
    self.favButton.frame = CGRectMake(8, 0, 44, 44);
    [mid viewWithTag:31].frame = CGRectMake(52, 0, 44, 44);
    [mid viewWithTag:32].frame = CGRectMake(96, 0, 44, 44);
    [self.bottomBar viewWithTag:33].frame = CGRectMake(bw - 44, 4, 44, 44);
}

- (void)refreshChrome {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    LAStore *store = [LAStore sharedStore];
    NSDictionary *album = [store albumWithID:item[@"albumId"]];
    self.titleLabel.text = LAFormatDate([item[@"createdAt"] doubleValue]);
    self.subtitleLabel.text = [NSString stringWithFormat:@"%ld / %lu",
        (long)(self.index + 1), (unsigned long)self.items.count];
    self.albumBadge.hidden = ![LAAppSettings sharedSettings].showAlbumBadge;
    [self.albumBadgeButton setTitle:
        [NSString stringWithFormat:@"▸ %@", album[@"name"] ?: @"未分类"]
                           forState:UIControlStateNormal];
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    self.videoBadge.hidden = !isVideo || self.chromeHidden;
    if (isVideo) {
        self.videoBadgeLabel.text = [NSString stringWithFormat:@"▶ %@",
            LAFormatDuration([item[@"duration"] doubleValue])];
    }
    BOOL fav = [item[@"favorite"] boolValue];
    [self.favButton setImage:LASymbolImage(fav ? @"heart.fill" : @"heart", 20)
                    forState:UIControlStateNormal];
    self.favButton.tintColor = fav ? [UIColor systemRedColor] : [UIColor labelColor];
    if (self.albumBarVisible) [self rebuildAlbumBar];
    [self syncFilmStrip];
}

- (void)syncFilmStrip {
    if (self.filmCount != (NSInteger)self.items.count) {
        self.filmCount = (NSInteger)self.items.count;
        [self.filmStrip reloadData];
        [self.filmStrip layoutIfNeeded];
    } else {
        // Animate the current-item emphasis (scale/alpha) instead
        // of hard-cutting it; scroll-to-centre below is animated.
        [UIView animateWithDuration:0.25 delay:0
             usingSpringWithDamping:0.86 initialSpringVelocity:0.2
                            options:UIViewAnimationOptionAllowUserInteraction |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            for (UICollectionViewCell *cell in self.filmStrip.visibleCells) {
                NSIndexPath *path = [self.filmStrip indexPathForCell:cell];
                if (path && [cell isKindOfClass:[LAFilmCell class]]) {
                    [(LAFilmCell *)cell configureWithItem:self.items[path.item]
                                                  current:path.item == self.index];
                }
            }
        } completion:nil];
    }
    if (self.items.count && self.filmStrip.bounds.size.width > 0) {
        [self.filmStrip scrollToItemAtIndexPath:
            [NSIndexPath indexPathForItem:self.index inSection:0]
            atScrollPosition:UICollectionViewScrollPositionCenteredHorizontally
            animated:YES];
    }
}

// Single tap = immersive toggle (5.5): white + HUD <-> black, no HUD.
- (void)setChromeHidden:(BOOL)hidden {
    _chromeHidden = hidden;
    [self setNeedsStatusBarAppearanceUpdate];
    // Alpha + 6pt drift (top up, bottom down), never a hard cut.
    NSArray<UIView *> *topViews = @[self.topBar, self.videoBadge, self.albumBadge];
    NSArray<UIView *> *bottomViews = @[self.bottomBar, self.filmStrip, self.albumBar];
    [UIView animateWithDuration:0.2 delay:0
                        options:UIViewAnimationOptionCurveEaseInOut |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.view.backgroundColor = [self backdropColor];
        for (UIView *v in topViews) {
            v.alpha = hidden ? 0 : 1;
            v.transform = hidden ? CGAffineTransformMakeTranslation(0, -6)
                                 : CGAffineTransformIdentity;
        }
        for (UIView *v in bottomViews) {
            v.transform = hidden ? CGAffineTransformMakeTranslation(0, 6)
                                 : CGAffineTransformIdentity;
        }
        self.bottomBar.alpha = hidden ? 0 : 1;
        self.filmStrip.alpha = hidden ? 0 : 1;
        self.albumBar.alpha = (!hidden && self.albumBarVisible) ? 1 : 0;
    } completion:^(BOOL done) {
        self.videoBadge.hidden = hidden ||
            ![self.currentItem[@"kind"] isEqualToString:@"video"];
    }];
}
- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.chromeHidden ? UIStatusBarStyleLightContent
                             : UIStatusBarStyleDefault;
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
    if (!trashed && ![LAAppSettings sharedSettings].confirmDelete) {
        // Settings 一般·删除前确认 off: straight to 最近删除.
        // Permanent delete below always confirms.
        [[LAStore sharedStore] trashItemIDs:@[item[@"id"]]];
        [self.items removeObjectAtIndex:self.index];
        if (self.onChange) self.onChange();
        if (!self.items.count) { [self closeTapped]; return; }
        self.index = MIN(self.index, (NSInteger)self.items.count - 1);
        [self.collection reloadData];
        [self.collection layoutIfNeeded];
        [self.collection setContentOffset:
            CGPointMake(self.index * self.view.bounds.size.width, 0)
                                 animated:NO];
        [self refreshChrome];
        LAShowToast(self.view, @"已移到最近删除");
        return;
    }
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
- (void)collectionView:(UICollectionView *)collectionView
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView != self.filmStrip) return;
    [self goToIndex:indexPath.item];
}
- (void)goToIndex:(NSInteger)index {
    if (!self.items.count) return;
    index = MAX(0, MIN(index, (NSInteger)self.items.count - 1));
    self.index = index;
    [self.collection setContentOffset:
        CGPointMake(index * self.view.bounds.size.width, 0) animated:YES];
    [self refreshChrome];
    [self activateCurrentCell];
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == self.filmStrip) {
        LAFilmCell *film = [collectionView dequeueReusableCellWithReuseIdentifier:@"film"
                                                                     forIndexPath:indexPath];
        [film configureWithItem:self.items[indexPath.item]
                        current:indexPath.item == self.index];
        return film;
    }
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
            // Video tap stays play/pause; if immersive was entered on
            // a photo first, the tap exits immersive instead so the
            // controls are reachable again.
            if (weakSelf.chromeHidden) [weakSelf setChromeHidden:NO];
            else [weakCell togglePlayback];
        } else {
            [weakSelf setChromeHidden:!weakSelf.chromeHidden];
        }
    };
    if (indexPath.item == self.index) [cell setActive:YES];
    return cell;
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView == self.filmStrip) [self settleFilmStrip];
    else [self settlePage];
}
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (decelerate) return;
    if (scrollView == self.filmStrip) [self settleFilmStrip];
    else [self settlePage];
}
// Scrubbing the filmstrip: the item nearest the centre becomes current.
- (void)settleFilmStrip {
    CGPoint centre = CGPointMake(self.filmStrip.contentOffset.x +
                                 self.filmStrip.bounds.size.width / 2,
                                 self.filmStrip.bounds.size.height / 2);
    NSIndexPath *path = [self.filmStrip indexPathForItemAtPoint:centre];
    if (!path) {
        // Centre fell in a gap: take the nearest visible cell.
        CGFloat best = CGFLOAT_MAX;
        for (UICollectionViewCell *cell in self.filmStrip.visibleCells) {
            CGFloat d = fabs(cell.center.x - centre.x);
            if (d < best) { best = d; path = [self.filmStrip indexPathForCell:cell]; }
        }
    }
    if (path && path.item != self.index) [self goToIndex:path.item];
    else [self syncFilmStrip];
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
    if (self.presenting) return 0.30;
    LAViewerViewController *viewer =
        (LAViewerViewController *)[ctx viewControllerForKey:UITransitionContextFromViewControllerKey];
    // Button close fades the HUD first (0.12s); swipe-down already did.
    return CGRectIsEmpty(viewer.dismissStartRect) ? 0.36 : 0.24;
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
    backdrop.backgroundColor = self.presenting ? [UIColor systemBackgroundColor]
                                               : [viewer backdropColor];
    UIImageView *flyer = [[UIImageView alloc] initWithImage:image];
    flyer.contentMode = UIViewContentModeScaleAspectFill;
    flyer.clipsToBounds = YES;
    flyer.layer.cornerCurve = kCACornerCurveContinuous;

    if (self.presenting) {
        toVC.view.frame = [ctx finalFrameForViewController:toVC];
        [container addSubview:toVC.view];
        [viewer setContentHiddenForTransition:YES];
        backdrop.alpha = 0;
        [container addSubview:backdrop];
        flyer.frame = cellInContainer;
        flyer.layer.cornerRadius = 8; // grid cell radius -> 0
        [container addSubview:flyer];
        if (itemID && self.owner.willFlyForItemID) self.owner.willFlyForItemID(itemID);
        [UIView animateWithDuration:0.30 delay:0
             usingSpringWithDamping:0.88 initialSpringVelocity:0.25
                            options:UIViewAnimationOptionAllowUserInteraction |
                                    UIViewAnimationOptionCurveEaseOut
                         animations:^{
            flyer.frame = fitRect;
            flyer.layer.cornerRadius = 0;
            backdrop.alpha = 1;
        } completion:^(BOOL done) {
            [flyer removeFromSuperview];
            [backdrop removeFromSuperview];
            [viewer setContentHiddenForTransition:NO];
            // HUD floats in instead of popping.
            if (!viewer.immersive) {
                for (UIView *v in [viewer chromeViews]) v.alpha = 0;
                [UIView animateWithDuration:0.2 delay:0
                                    options:UIViewAnimationOptionCurveEaseOut |
                                            UIViewAnimationOptionAllowUserInteraction
                                 animations:^{
                    for (UIView *v in [viewer chromeViews]) v.alpha = 1;
                } completion:nil];
            }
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
        flyer.layer.cornerRadius = fromPan ? viewer.dismissCornerRadius : 0;
        [container addSubview:flyer];
        if (itemID && self.owner.willFlyForItemID) self.owner.willFlyForItemID(itemID);
        void (^flyBack)(void) = ^{
            fromVC.view.alpha = 0;
            [UIView animateWithDuration:0.24 delay:0
                 usingSpringWithDamping:0.90 initialSpringVelocity:0.2
                                options:UIViewAnimationOptionAllowUserInteraction |
                                        UIViewAnimationOptionCurveEaseInOut
                             animations:^{
                flyer.frame = cellInContainer;
                flyer.layer.cornerRadius = 8; // back to grid radius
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

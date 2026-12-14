#import "RootViewController.h"
#import "LAStore.h"
#import "LAUI.h"
#import "LAPicker.h"
#import "LAViewer.h"
#import "LASettings.h"
#import "LAAppSettings.h"
#import <PhotosUI/PhotosUI.h>
#import <Photos/Photos.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

#pragma mark - Grid cell

@interface LAGridCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *sizeLabel;
@property (nonatomic, strong) UILabel *durationLabel;
@property (nonatomic, strong) UIImageView *favBadge;
@property (nonatomic, strong) UIImageView *checkBadge;
@property (nonatomic, strong, nullable) NSUUID *thumbToken;
@property (nonatomic, copy, nullable) NSString *itemID;
@property (nonatomic, assign) CGFloat aspect; // height / width
- (void)configureWithItem:(NSDictionary *)item selecting:(BOOL)selecting selected:(BOOL)selected;
- (CGRect)imageRect;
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
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    return l;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.aspect = 1;
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
        self.imageView = [[UIImageView alloc] init];
        self.imageView.contentMode = UIViewContentModeScaleAspectFill;
        self.imageView.clipsToBounds = YES;
        self.imageView.layer.cornerRadius = 8;
        self.imageView.layer.cornerCurve = kCACornerCurveContinuous;
        self.imageView.backgroundColor = [UIColor tertiarySystemBackgroundColor];
        [self.contentView addSubview:self.imageView];
        // Info badge bottom-left (file size / date / filename);
        // video badge top-left white capsule "▶ 0:04" (reference).
        self.sizeLabel = [self badgeLabel];
        [self.contentView addSubview:self.sizeLabel];
        self.durationLabel = [self badgeLabel];
        self.durationLabel.backgroundColor = [UIColor colorWithWhite:1 alpha:0.92];
        self.durationLabel.textColor = [UIColor blackColor];
        [self.contentView addSubview:self.durationLabel];

        self.favBadge = [[UIImageView alloc] initWithImage:LASymbolImage(@"heart.fill", 14)];
        self.favBadge.tintColor = [UIColor systemRedColor];
        self.favBadge.layer.shadowColor = [UIColor blackColor].CGColor;
        self.favBadge.layer.shadowOpacity = 0.35;
        self.favBadge.layer.shadowRadius = 2;
        self.favBadge.layer.shadowOffset = CGSizeZero;
        [self.contentView addSubview:self.favBadge];

        self.checkBadge = [[UIImageView alloc] init];
        [self.contentView addSubview:self.checkBadge];
    }
    return self;
}
// The actual photo rect inside the cell box. Natural layouts fit
// the whole photo in (centered, never cropped); square view and
// mosaic fill the box and crop.
- (CGRect)imageRect {
    CGRect b = self.bounds;
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    if (settings.squareView || settings.layoutStyle == 1) return b;
    CGFloat aspect = self.aspect > 0 ? self.aspect : 1;
    CGFloat h = MIN(b.size.height, b.size.width * aspect);
    CGFloat w = h / aspect;
    if (w > b.size.width) { w = b.size.width; h = w * aspect; }
    return CGRectMake((b.size.width - w) / 2, (b.size.height - h) / 2, w, h);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect r = [self imageRect];
    self.imageView.frame = r;
    CGSize sizeFit = [self.sizeLabel sizeThatFits:CGSizeMake(r.size.width - 12, 18)];
    CGFloat sizeW = MIN(sizeFit.width + 12, MAX(24, r.size.width - 12));
    self.sizeLabel.frame = CGRectMake(r.origin.x + 6,
                                      CGRectGetMaxY(r) - 24, sizeW, 18);
    CGSize durFit = [self.durationLabel sizeThatFits:CGSizeMake(90, 18)];
    self.durationLabel.frame = CGRectMake(r.origin.x + 6, r.origin.y + 6,
                                          durFit.width + 12, 18);
    self.favBadge.frame = CGRectMake(CGRectGetMaxX(r) - 24, r.origin.y + 6, 18, 18);
    self.checkBadge.frame = CGRectMake(CGRectGetMaxX(r) - 30, r.origin.y + 6, 24, 24);
}
- (void)configureWithItem:(NSDictionary *)item selecting:(BOOL)selecting selected:(BOOL)selected {
    NSInteger corner = [LAAppSettings sharedSettings].thumbCorner;
    self.imageView.layer.cornerRadius = corner == 0 ? 0 : (corner == 2 ? 16 : 8);
    LAStore *store = [LAStore sharedStore];
    if (self.thumbToken) [store cancelThumbnailLoad:self.thumbToken];
    self.itemID = item[@"id"];
    double w = [item[@"width"] doubleValue];
    double h = [item[@"height"] doubleValue];
    self.aspect = (w > 0 && h > 0) ? (CGFloat)(h / w) : 1;
    self.imageView.image = [store cachedThumbnailForItem:item];
    if (!self.imageView.image) {
        NSString *itemID = self.itemID;
        __weak typeof(self) weakSelf = self;
        self.thumbToken = [store loadThumbnailForItem:item
                                           completion:^(UIImage *image) {
            if ([weakSelf.itemID isEqualToString:itemID]) {
                weakSelf.imageView.image = image;
                if ((weakSelf.aspect == 1) && image.size.width > 0) {
                    weakSelf.aspect = image.size.height / image.size.width;
                    [weakSelf setNeedsLayout];
                }
            }
        }];
    } else if (self.aspect == 1 && self.imageView.image.size.width > 0) {
        self.aspect = self.imageView.image.size.height / self.imageView.image.size.width;
    }
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    // 缩略图信息： 文件大小 / 无 / 日期 / 文件名.
    switch (settings.thumbInfo) {
        case 1: self.sizeLabel.hidden = YES; break;
        case 2: {
            self.sizeLabel.hidden = NO;
            double ts = [item[@"createdAt"] doubleValue];
            NSDateFormatter *f = [[NSDateFormatter alloc] init];
            f.dateFormat = @"yyyy-MM-dd";
            self.sizeLabel.text = ts > 0
                ? [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]] : @"—";
            break;
        }
        case 3:
            self.sizeLabel.hidden = NO;
            self.sizeLabel.text = item[@"originalName"] ?: @"";
            break;
        default:
            self.sizeLabel.hidden = !settings.badgeFileSize;
            self.sizeLabel.text = LAFormatBytes([item[@"fileSize"] longLongValue]);
            break;
    }
    BOOL isLive = [LAStore isLiveItem:item];
    BOOL isGIF = [LAStore isGIFItem:item];
    self.durationLabel.hidden = !(isVideo || isLive || isGIF) ||
                                !settings.badgeDuration;
    if (isLive) self.durationLabel.text = @"◉ LIVE";
    else if (isGIF) self.durationLabel.text = @"GIF";
    else if (isVideo) {
        self.durationLabel.text =
            [NSString stringWithFormat:@"▶ %@", LAFormatDuration([item[@"duration"] doubleValue])];
    }
    self.favBadge.hidden = ![item[@"favorite"] boolValue] || selecting ||
        !settings.badgeFavorite;
    self.checkBadge.hidden = !selecting;
    if (selecting) {
        self.checkBadge.image = LASymbolImage(
            selected ? @"checkmark.circle.fill" : @"circle", 22);
        self.checkBadge.tintColor = selected ? [UIColor systemBlueColor]
                                             : [UIColor colorWithWhite:1 alpha:0.9];
        self.imageView.alpha = selected ? 0.75 : 1.0;
    } else {
        self.imageView.alpha = 1.0;
    }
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
}
@end

#pragma mark - Natural grid layout + count footer

@interface LAGridFooterView : UICollectionReusableView
@property (nonatomic, strong) UILabel *label;
@end
@implementation LAGridFooterView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.label = [[UILabel alloc] init];
        self.label.textAlignment = NSTextAlignmentCenter;
        self.label.textColor = [UIColor secondaryLabelColor];
        self.label.font = [UIFont systemFontOfSize:15];
        [self addSubview:self.label];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.label.frame = self.bounds;
}
@end

// Four layout styles (查看选项·布局样式）:
//  0 网格   row-wise, fixed column width, height = width x aspect,
//           row height = tallest item, top-aligned (reference fig).
//  1 马赛克 mosaic tiles on a unit grid (2x2 / 1x2 / 2x1 / 1x1),
//           photos aspect-fill their tile.
//  2 自然   fixed-height box per column, photo aspect-fits centered
//           inside it with large whitespace (素材待用 fig).
//  3 瀑布流 waterfall: shortest column first, tight stacking.
// Square view forces aspect 1 (crop) in every style.
@interface LANaturalGridLayout : UICollectionViewLayout
@property (nonatomic, assign) NSInteger columns;
@property (nonatomic, assign) NSInteger style;
@property (nonatomic, assign) BOOL square;
@property (nonatomic, assign) CGFloat spacing;
@property (nonatomic, assign) CGFloat inset;
@property (nonatomic, assign) CGFloat columnWidthOverride; // pinch preview, 0=auto
@property (nonatomic, strong) NSArray<NSNumber *> *aspects; // h/w
@property (nonatomic, strong) NSMutableArray<UICollectionViewLayoutAttributes *> *attrs;
@property (nonatomic, assign) CGSize contentSize;
@property (nonatomic, assign) CGRect footerFrame;
@end

@implementation LANaturalGridLayout
- (instancetype)init {
    self = [super init];
    if (self) { _columns = 4; _spacing = 8; _inset = 12; _aspects = @[]; }
    return self;
}
- (CGFloat)aspectAt:(NSInteger)i {
    if (self.square) return 1;
    CGFloat a = i < (NSInteger)self.aspects.count
        ? [self.aspects[i] doubleValue] : 1;
    if (!(a > 0) || !isfinite(a)) a = 1;
    return MAX(0.3, MIN(2.6, a));
}
- (void)prepareLayout {
    [super prepareLayout];
    self.attrs = [NSMutableArray array];
    CGFloat width = self.collectionView.bounds.size.width;
    NSInteger cols = MAX(1, self.columns);
    NSInteger count = [self.collectionView numberOfItemsInSection:0];
    CGFloat colW = floor((width - self.inset * 2 - self.spacing * (cols - 1)) / cols);
    if (self.columnWidthOverride > 0) {
        colW = self.columnWidthOverride;
        // Column count follows the previewed width continuously.
        cols = MAX(1, MIN(8, (NSInteger)llround(
            (width - self.inset * 2 + self.spacing) / (colW + self.spacing))));
    }
    if (colW < 10) colW = 10;
    CGFloat y = 4;
    if (self.style == 3) { // 瀑布流
        NSMutableArray<NSNumber *> *colY = [NSMutableArray array];
        for (NSInteger c = 0; c < cols; c++) [colY addObject:@(y)];
        for (NSInteger i = 0; i < count; i++) {
            NSInteger col = 0;
            for (NSInteger c = 1; c < cols; c++)
                if ([colY[c] doubleValue] < [colY[col] doubleValue]) col = c;
            CGFloat h = floor(colW * [self aspectAt:i]);
            UICollectionViewLayoutAttributes *a =
                [UICollectionViewLayoutAttributes layoutAttributesForCellWithIndexPath:
                    [NSIndexPath indexPathForItem:i inSection:0]];
            a.frame = CGRectMake(self.inset + col * (colW + self.spacing),
                                 [colY[col] doubleValue], colW, h);
            [self.attrs addObject:a];
            colY[col] = @([colY[col] doubleValue] + h + self.spacing);
        }
        y = 4;
        for (NSNumber *v in colY) y = MAX(y, [v doubleValue]);
    } else if (self.style == 1) { // 马赛克
        NSInteger unitCols = MAX(3, cols);
        CGFloat unit = floor((width - self.inset * 2 -
                              self.spacing * (unitCols - 1)) / unitCols);
        if (self.columnWidthOverride > 0) unit = self.columnWidthOverride;
        // Occupancy rows of unit cells; pattern gives big tiles to
        // every few items so the collage reads as mosaic, not grid.
        NSMutableArray<NSMutableArray<NSNumber *> *> *grid = [NSMutableArray array];
        NSArray *pattern = @[@[@2,@2], @[@1,@1], @[@1,@1], @[@1,@2],
                             @[@1,@1], @[@2,@1], @[@1,@1], @[@1,@1],
                             @[@1,@1], @[@2,@2], @[@1,@1], @[@1,@1]];
        for (NSInteger i = 0; i < count; i++) {
            NSArray *span = pattern[i % pattern.count];
            NSInteger sw = MIN([span[0] integerValue], unitCols);
            NSInteger sh = [span[1] integerValue];
            if (self.square) { sw = 1; sh = 1; }
            NSInteger placedRow = -1, placedCol = 0;
            for (NSInteger r = 0; placedRow < 0; r++) {
                while ((NSInteger)grid.count < r + sh) {
                    NSMutableArray *row = [NSMutableArray array];
                    for (NSInteger c = 0; c < unitCols; c++) [row addObject:@NO];
                    [grid addObject:row];
                }
                for (NSInteger c = 0; c + sw <= unitCols && placedRow < 0; c++) {
                    BOOL free = YES;
                    for (NSInteger dr = 0; dr < sh && free; dr++)
                        for (NSInteger dc = 0; dc < sw && free; dc++)
                            if ([grid[r + dr][c + dc] boolValue]) free = NO;
                    if (free) { placedRow = r; placedCol = c; }
                }
            }
            for (NSInteger dr = 0; dr < sh; dr++)
                for (NSInteger dc = 0; dc < sw; dc++)
                    grid[placedRow + dr][placedCol + dc] = @YES;
            UICollectionViewLayoutAttributes *a =
                [UICollectionViewLayoutAttributes layoutAttributesForCellWithIndexPath:
                    [NSIndexPath indexPathForItem:i inSection:0]];
            a.frame = CGRectMake(self.inset + placedCol * (unit + self.spacing),
                                 4 + placedRow * (unit + self.spacing),
                                 sw * unit + (sw - 1) * self.spacing,
                                 sh * unit + (sh - 1) * self.spacing);
            [self.attrs addObject:a];
        }
        y = 4 + grid.count * (unit + self.spacing);
    } else { // 网格 (0) / 自然 (2): row-wise
        CGFloat rowY = y;
        for (NSInteger start = 0; start < count; start += cols) {
            NSInteger n = MIN(cols, count - start);
            CGFloat rowH = 0;
            NSMutableArray<NSNumber *> *heights = [NSMutableArray array];
            for (NSInteger j = 0; j < n; j++) {
                CGFloat h;
                if (self.style == 2) {
                    h = floor(colW * 1.08); // fixed box, photo fits inside
                } else {
                    h = floor(colW * [self aspectAt:start + j]);
                }
                [heights addObject:@(h)];
                rowH = MAX(rowH, h);
            }
            for (NSInteger j = 0; j < n; j++) {
                UICollectionViewLayoutAttributes *a =
                    [UICollectionViewLayoutAttributes layoutAttributesForCellWithIndexPath:
                        [NSIndexPath indexPathForItem:start + j inSection:0]];
                a.frame = CGRectMake(self.inset + j * (colW + self.spacing),
                                     rowY, colW, [heights[j] doubleValue]);
                [self.attrs addObject:a];
            }
            rowY += rowH + MAX(self.spacing, 14);
        }
        y = rowY;
    }
    CGFloat footerH = count ? 64 : 0;
    self.footerFrame = CGRectMake(0, y + 8, width, footerH);
    self.contentSize = CGSizeMake(width, y + 8 + footerH + 12);
}
- (CGSize)collectionViewContentSize { return self.contentSize; }
- (NSArray<UICollectionViewLayoutAttributes *> *)layoutAttributesForElementsInRect:(CGRect)rect {
    NSMutableArray *result = [NSMutableArray array];
    for (UICollectionViewLayoutAttributes *a in self.attrs)
        if (CGRectIntersectsRect(a.frame, rect)) [result addObject:a];
    if (CGRectIntersectsRect(self.footerFrame, rect) && self.footerFrame.size.height > 0) {
        UICollectionViewLayoutAttributes *f =
            [UICollectionViewLayoutAttributes layoutAttributesForSupplementaryViewOfKind:
                UICollectionElementKindSectionFooter
                withIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        f.frame = self.footerFrame;
        [result addObject:f];
    }
    return result;
}
- (UICollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item < (NSInteger)self.attrs.count) return self.attrs[indexPath.item];
    return nil;
}
- (UICollectionViewLayoutAttributes *)layoutAttributesForSupplementaryViewOfKind:(NSString *)kind
                                                                      atIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewLayoutAttributes *f =
        [UICollectionViewLayoutAttributes layoutAttributesForSupplementaryViewOfKind:kind
                                                                      withIndexPath:indexPath];
    f.frame = self.footerFrame;
    return f;
}
- (BOOL)shouldInvalidateLayoutForBoundsChange:(CGRect)newBounds {
    return newBounds.size.width != self.collectionView.bounds.size.width;
}
@end

#pragma mark - Slideshow

static UIImage *LADownsampleFile(NSURL *url, CGFloat maxPixel) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return nil;
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel),
        (id)kCGImageSourceShouldCacheImmediately: @YES,
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(
        src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

@interface LASlideshowViewController : UIViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong, nullable) AVPlayer *player;
@property (nonatomic, strong, nullable) AVPlayerLayer *playerLayer;
@property (nonatomic, strong, nullable) NSTimer *timer;
@property (nonatomic, assign) BOOL paused;
@property (nonatomic, strong) UILabel *pauseLabel;
- (instancetype)initWithItems:(NSArray<NSDictionary *> *)items;
@end

@implementation LASlideshowViewController
- (instancetype)initWithItems:(NSArray<NSDictionary *> *)items {
    self = [super init];
    if (self) {
        _items = items;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.imageView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.imageView.contentMode = UIViewContentModeScaleAspectFit;
    self.imageView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.imageView];

    UIVisualEffectView *closeGlass = LAGlassView(22, YES);
    closeGlass.frame = CGRectMake(self.view.bounds.size.width - 64,
                                  self.view.safeAreaInsets.top + 12, 44, 44);
    closeGlass.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    closeGlass.tag = 55;
    UIButton *close = LAIconButton(@"xmark", [UIColor whiteColor]);
    LAIconButtonSetLabel(close, @"退出幻灯片");
    close.frame = closeGlass.bounds;
    [close addTarget:self action:@selector(closeTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [closeGlass.contentView addSubview:close];
    [self.view addSubview:closeGlass];

    self.pauseLabel = [[UILabel alloc] init];
    self.pauseLabel.text = @"已暂停";
    self.pauseLabel.textColor = [UIColor whiteColor];
    self.pauseLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.pauseLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    self.pauseLabel.layer.cornerRadius = 14;
    self.pauseLabel.clipsToBounds = YES;
    self.pauseLabel.textAlignment = NSTextAlignmentCenter;
    self.pauseLabel.hidden = YES;
    [self.view addSubview:self.pauseLabel];

    [self.view addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(tapped)]];
    UISwipeGestureRecognizer *left = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(swipedLeft)];
    left.direction = UISwipeGestureRecognizerDirectionLeft;
    [self.view addGestureRecognizer:left];
    UISwipeGestureRecognizer *right = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(swipedRight)];
    right.direction = UISwipeGestureRecognizerDirectionRight;
    [self.view addGestureRecognizer:right];
    UISwipeGestureRecognizer *down = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(closeTapped)];
    down.direction = UISwipeGestureRecognizerDirectionDown;
    [self.view addGestureRecognizer:down];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(videoEnded:)
        name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [self showIndex:0 animated:NO];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.playerLayer.frame = self.view.bounds;
    UIView *closeGlass = [self.view viewWithTag:55];
    closeGlass.frame = CGRectMake(self.view.bounds.size.width - 64,
                                  self.view.safeAreaInsets.top + 12, 44, 44);
    self.pauseLabel.frame = CGRectMake((self.view.bounds.size.width - 88) / 2,
        self.view.bounds.size.height - self.view.safeAreaInsets.bottom - 64, 88, 28);
}
- (void)closeTapped {
    [self.timer invalidate];
    [self.player pause];
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)tapped {
    self.paused = !self.paused;
    if (self.paused) {
        self.pauseLabel.hidden = NO;
        self.pauseLabel.alpha = 0;
        self.pauseLabel.transform = CGAffineTransformMakeScale(0.9, 0.9);
        LAAnimateSpring(0.34, 0.86, 0.3, ^{
            self.pauseLabel.alpha = 1;
            self.pauseLabel.transform = CGAffineTransformIdentity;
        }, nil);
    } else {
        LAAnimateSpring(0.26, 0.92, 0, ^{
            self.pauseLabel.alpha = 0;
            self.pauseLabel.transform = CGAffineTransformMakeScale(0.94, 0.94);
        }, ^(BOOL done) { (void)done; self.pauseLabel.hidden = YES; });
    }
    if (self.paused) {
        [self.timer invalidate]; self.timer = nil;
        [self.player pause];
    } else {
        [self.player play];
        [self scheduleNext];
    }
}
- (void)swipedLeft { [self showIndex:self.index + 1 animated:YES]; }
- (void)swipedRight { [self showIndex:self.index - 1 animated:YES]; }
- (void)videoEnded:(NSNotification *)note {
    if (note.object == self.player.currentItem && !self.paused)
        [self showIndex:self.index + 1 animated:YES];
}
- (void)scheduleNext {
    [self.timer invalidate];
    if (self.paused) return;
    NSDictionary *item = self.items[self.index];
    if ([item[@"kind"] isEqualToString:@"video"]) return; // ends -> next
    __weak typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:NO
        block:^(NSTimer *t) { [weakSelf showIndex:weakSelf.index + 1 animated:YES]; }];
}
- (void)showIndex:(NSInteger)index animated:(BOOL)animated {
    if (!self.items.count) return;
    self.index = (index + (NSInteger)self.items.count) % (NSInteger)self.items.count;
    NSDictionary *item = self.items[self.index];
    LAStore *store = [LAStore sharedStore];
    [self.player pause];
    [self.playerLayer removeFromSuperlayer];
    self.player = nil; self.playerLayer = nil;
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    UIImage *poster = [store thumbnailForItem:item];
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        CATransition *fade = [CATransition animation];
        fade.type = kCATransitionFade;
        fade.duration = 0.45;
        fade.timingFunction = [CAMediaTimingFunction
            functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.imageView.layer addAnimation:fade forKey:@"slideshowFade"];
    }
    self.imageView.image = poster;
    if (isVideo) {
        self.player = [AVPlayer playerWithURL:[store fileURLForItem:item]];
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        self.playerLayer.frame = self.view.bounds;
    UIView *closeGlass = [self.view viewWithTag:55];
    closeGlass.frame = CGRectMake(self.view.bounds.size.width - 64,
                                  self.view.safeAreaInsets.top + 12, 44, 44);
        [self.view.layer insertSublayer:self.playerLayer
                                  above:self.imageView.layer];
        if (!self.paused) [self.player play];
    } else {
        NSURL *url = [store fileURLForItem:item];
        NSInteger shown = self.index;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            UIImage *full = LADownsampleFile(url, 1800);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (full && weakSelf.index == shown)
                    weakSelf.imageView.image = full;
            });
        });
    }
    [self scheduleNext];
}
- (void)dealloc {
    [_timer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
@end

#pragma mark - Duplicate finder results

@interface LADuplicatesViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSArray<NSDictionary *> *> *groups;
@property (nonatomic, strong) NSMutableSet<NSString *> *keepIDs;
@property (nonatomic, copy) void (^onDelete)(NSArray<NSString *> *ids);
@end

@implementation LADuplicatesViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"重复照片";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.keepIDs = [NSMutableSet set];
    for (NSArray *group in self.groups) {
        // Default keep: a favorite if any, else the earliest import.
        NSDictionary *keep = group.firstObject;
        for (NSDictionary *item in group)
            if ([item[@"favorite"] boolValue]) { keep = item; break; }
        [self.keepIDs addObject:keep[@"id"]];
    }
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭" style:UIBarButtonItemStyleDone
                                        target:self action:@selector(closeTapped)];
    UIButton *del = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
    [del setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    del.backgroundColor = [UIColor systemRedColor];
    del.layer.cornerRadius = 14;
    del.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [del addTarget:self action:@selector(deleteTapped)
        forControlEvents:UIControlEventTouchUpInside];
    del.tag = 77;
    UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 76)];
    del.frame = CGRectMake(20, 12, self.view.bounds.size.width - 40, 50);
    del.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [footer addSubview:del];
    self.tableView.tableFooterView = footer;
    [self refreshDeleteTitle];
}
- (void)refreshDeleteTitle {
    NSInteger extra = 0;
    for (NSArray *g in self.groups) extra += (NSInteger)g.count - 1;
    UIButton *del = [self.tableView.tableFooterView viewWithTag:77];
    [del setTitle:[NSString stringWithFormat:@"保留每组一张，其余 %ld 项移入最近删除",
                   (long)extra] forState:UIControlStateNormal];
}
- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)deleteTapped {
    NSMutableArray *ids = [NSMutableArray array];
    for (NSArray *group in self.groups)
        for (NSDictionary *item in group)
            if (![self.keepIDs containsObject:item[@"id"]]) [ids addObject:item[@"id"]];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"删除 %lu 项重复内容？",
                                  (unsigned long)ids.count]
                         message:@"将移到「最近删除」，可在侧边栏恢复。每组保留打勾的一张。"
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"移到最近删除"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        if (weakSelf.onDelete) weakSelf.onDelete(ids);
        [weakSelf dismissViewControllerAnimated:YES completion:nil];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.groups.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSArray *group = self.groups[section];
    return [NSString stringWithFormat:@"重复组 %ld · %lu 项 · 每张 %@",
            (long)section + 1, (unsigned long)group.count,
            LAFormatBytes([group.firstObject[@"fileSize"] longLongValue])];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.groups[section].count;
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"dup"];
    if (!cell) cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"dup"];
    NSDictionary *item = self.groups[indexPath.section][indexPath.row];
    LAStore *store = [LAStore sharedStore];
    UIImage *thumb = [store thumbnailForItem:item];
    cell.imageView.image = thumb ? LAResizedImage(thumb, CGSizeMake(96, 96)) : nil;
    cell.imageView.layer.cornerRadius = 6;
    cell.imageView.clipsToBounds = YES;
    cell.textLabel.text = item[@"originalName"] ?: @"未命名";
    NSDictionary *album = [item[@"albumId"] length]
        ? [store albumWithID:item[@"albumId"]] : nil;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@%@",
        album[@"name"] ?: @"未分类",
        LAFormatDate([item[@"importedAt"] doubleValue]),
        [item[@"favorite"] boolValue] ? @" · 收藏" : @""];
    BOOL keep = [self.keepIDs containsObject:item[@"id"]];
    cell.accessoryType = keep ? UITableViewCellAccessoryCheckmark
                              : UITableViewCellAccessoryNone;
    cell.textLabel.textColor = keep ? [UIColor labelColor]
                                    : [UIColor secondaryLabelColor];
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray *group = self.groups[indexPath.section];
    for (NSDictionary *item in group) [self.keepIDs removeObject:item[@"id"]];
    [self.keepIDs addObject:group[indexPath.row][@"id"]];
    [tableView reloadSections:[NSIndexSet indexSetWithIndex:indexPath.section]
             withRowAnimation:UITableViewRowAnimationNone];
}
@end

#pragma mark - Sidebar cell

@interface LASidebarCell : UITableViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) UIImageView *chevView;
@property (nonatomic, assign) BOOL indentRow;
@property (nonatomic, assign) BOOL rowSelected;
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
        self.nameLabel.font = [UIFont systemFontOfSize:14.5];
        self.nameLabel.adjustsFontForContentSizeCategory = YES;
        self.nameLabel.textColor = [UIColor labelColor];
        self.nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.nameLabel.numberOfLines =
            [LAAppSettings sharedSettings].sidebarNameLines;
        [self.contentView addSubview:self.nameLabel];
        self.countLabel = [[UILabel alloc] init];
        self.countLabel.font = [UIFont systemFontOfSize:13];
        self.countLabel.adjustsFontForContentSizeCategory = YES;
        self.countLabel.textColor = [UIColor secondaryLabelColor];
        self.countLabel.textAlignment = NSTextAlignmentRight;
        [self.contentView addSubview:self.countLabel];
        self.chevView = [[UIImageView alloc] initWithImage:LASymbolImage(@"chevron.right", 11)];
        self.chevView.tintColor = [UIColor tertiaryLabelColor];
        self.chevView.contentMode = UIViewContentModeCenter;
        [self.contentView addSubview:self.chevView];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    CGFloat x = 16 + (self.indentRow ? 20 : 0);
    self.iconView.frame = CGRectMake(x, (b.size.height - 28) / 2, 28, 28);
    self.chevView.frame = CGRectMake(b.size.width - 34, (b.size.height - 24) / 2, 24, 24);
    self.countLabel.frame = CGRectMake(b.size.width - 110, 0, 76, b.size.height);
    self.nameLabel.frame = CGRectMake(x + 40, 0,
                                      b.size.width - (x + 40) - 118, b.size.height);
    if (self.rowSelected) {
        self.contentView.backgroundColor =
            [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
                return tc.userInterfaceStyle == UIUserInterfaceStyleDark
                    ? [UIColor colorWithWhite:1 alpha:0.12]
                    : [UIColor colorWithWhite:0 alpha:0.07];
            }];
        self.contentView.layer.cornerRadius = 14;
        self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    } else {
        self.contentView.backgroundColor = [UIColor clearColor];
    }
}
@end

#pragma mark - Root

@interface RootViewController () <UICollectionViewDataSource, UICollectionViewDelegate,
                                  UITableViewDataSource, UITableViewDelegate,
                                  UISearchBarDelegate, PHPickerViewControllerDelegate,
                                  UIDocumentPickerDelegate, UIGestureRecognizerDelegate,
                                  UIImagePickerControllerDelegate,
                                  UINavigationControllerDelegate>
@property (nonatomic, strong) NSDictionary *scope;
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedIDs;
@property (nonatomic, assign) BOOL selecting;
@property (nonatomic, assign) NSInteger columns;
@property (nonatomic, copy) NSString *sortKey;
@property (nonatomic, assign) LAUnlockMode unlockMode;
@property (nonatomic, strong) NSMutableSet<NSString *> *expandedFolders;
@property (nonatomic, strong) NSMutableSet<NSString *> *collapsedSections;
@property (nonatomic, assign) NSTimeInterval lastCollapseToggle;

@property (nonatomic, strong) UIVisualEffectView *sidebarButtonGlass;
@property (nonatomic, strong) UIImageView *titleIcon;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *titleButton;
@property (nonatomic, strong) UIVisualEffectView *favGlass;
@property (nonatomic, strong) UIButton *favButton;
@property (nonatomic, assign) BOOL favFilter;
@property (nonatomic, strong) UIVisualEffectView *importGlass;
@property (nonatomic, strong) UIVisualEffectView *selectGlass;
@property (nonatomic, strong) UIButton *selectButton;
@property (nonatomic, strong) UIVisualEffectView *searchGlass;
@property (nonatomic, strong) UIVisualEffectView *moreGlass;
@property (nonatomic, strong) UIVisualEffectView *searchBarGlass;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, assign) BOOL searchVisible;
@property (nonatomic, strong) UICollectionView *collection;
@property (nonatomic, strong) LANaturalGridLayout *gridLayout;
@property (nonatomic, strong) UIVisualEffectView *selectBar;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, weak, nullable) LAGridFooterView *countFooter;
@property (nonatomic, strong, nullable) UIView *menuDim;
@property (nonatomic, strong, nullable) UIVisualEffectView *menuPanel;
@property (nonatomic, strong, nullable) UIViewPropertyAnimator *menuAnimator;
@property (nonatomic, assign) NSInteger menuMode;
@property (nonatomic, assign) CGRect menuAnchorRect; // … button frame the card morphs from/to // 0 grow 1 fwd 2 back 3 refresh
@property (nonatomic, assign) BOOL menuApplyPending;
@property (nonatomic, assign) NSUInteger menuApplyGen;
@property (nonatomic, strong, nullable) UIViewPropertyAnimator *sidebarAnimator;
@property (nonatomic, assign) NSInteger pinchStartColumns;
@property (nonatomic, assign) CGFloat pinchStartColW;
@property (nonatomic, weak, nullable) UICollectionViewCell *pressCell;
@property (nonatomic, assign) CGPoint pressStartPoint;
@property (nonatomic, assign) BOOL pressProgressActive;

@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UIVisualEffectView *sidebar;
@property (nonatomic, strong) UIView *segmentCapsule;
@property (nonatomic, strong) UITableView *sidebarTable;
@property (nonatomic, strong) NSArray<NSDictionary *> *sidebarSections;
@property (nonatomic, assign) BOOL sidebarOpen;
@property (nonatomic, assign) CGFloat sidebarProgress;
@property (nonatomic, assign) CGFloat panStartProgress;
@property (nonatomic, strong) LAViewerTransition *viewerTransition;
@property (nonatomic, weak, nullable) LAGridCell *hiddenFlyCell;
@property (nonatomic, strong) UIPanGestureRecognizer *dragSelectPan;
@property (nonatomic, assign) NSInteger dragAnchor;
@property (nonatomic, assign) NSInteger dragLastIndex;
@property (nonatomic, assign) BOOL dragTargetSelected;
@property (nonatomic, assign) CGPoint dragTouchInView;
@property (nonatomic, strong, nullable) CADisplayLink *autoScrollLink;
@property (nonatomic, strong) UISelectionFeedbackGenerator *selectionFeedback;
@property (nonatomic, assign) NSTimeInterval backgroundedAt;
@property (nonatomic, assign) BOOL applyingLocalChange;
@end

@implementation RootViewController

// 隐藏状态栏 setting: grid/sidebar follow it; layout already
// keys off safeAreaInsets.top, which keeps the island clearance
// on Dynamic Island devices when the bar is hidden.
- (BOOL)prefersStatusBarHidden {
    return [LAAppSettings sharedSettings].hideStatusBar;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.scope = @{@"type": @"all"};
    self.selectedIDs = [NSMutableSet set];
    self.dragAnchor = -1;
    self.dragLastIndex = -1;
    self.selectionFeedback = [[UISelectionFeedbackGenerator alloc] init];
    self.expandedFolders = [NSMutableSet set];
    self.collapsedSections = [NSMutableSet set];
    self.unlockMode = LAUnlockLocked;
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    self.columns = settings.columns;
    self.sortKey = settings.sortKey;
    if (settings.launchDestination == 1 && settings.lastAlbumID.length) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:settings.lastAlbumID];
        if (album && ![album[@"private"] boolValue]) {
            self.scope = @{@"type": @"album", @"albumId": settings.lastAlbumID};
        }
    }

    [[LAStore sharedStore] backfillMissingDimensions];
    [self buildTopBar];
    [self buildGrid];
    [self buildBottomControls];
    [self buildSidebar];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(storeChanged)
                                                 name:LAStoreDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidEnterBackground)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appWillEnterForeground)
                                                 name:UIApplicationWillEnterForegroundNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(settingsChanged)
                                                 name:LAAppSettingsDidChangeNotification
                                               object:nil];
    [self reloadAll];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[LAStore sharedStore] reload];
    [self reloadAll];
}

- (void)storeChanged {
    static BOOL pending = NO;
    if (pending) return;
    pending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        pending = NO;
        [self reloadAll];
    });
}

- (void)appDidEnterBackground {
    self.backgroundedAt = [[NSDate date] timeIntervalSince1970];
    if ([LAAppSettings sharedSettings].autoLockInterval == 0 &&
        self.unlockMode != LAUnlockLocked) {
        [self lockNow];
    }
}
- (void)appWillEnterForeground {
    NSTimeInterval interval = [LAAppSettings sharedSettings].autoLockInterval;
    if (interval > 0 && self.unlockMode != LAUnlockLocked &&
        self.backgroundedAt > 0 &&
        [[NSDate date] timeIntervalSince1970] - self.backgroundedAt >= interval) {
        [self lockNow];
    }
    self.backgroundedAt = 0;
}
- (void)settingsChanged {
    if (self.applyingLocalChange) return;
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    self.columns = settings.columns;
    self.sortKey = settings.sortKey;
    [settings applyAppearanceToWindow:self.view.window];
    [self setNeedsStatusBarAppearanceUpdate];
    [self applyGridSpacing];
    [self.collection.collectionViewLayout invalidateLayout];
    [self reloadAll];
}

#pragma mark Layout

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;

    // Grid extends under the floating glass controls; insets keep
    // the first/last rows clear of the glass at rest.
    self.collection.frame = b;
    CGFloat searchH = self.searchVisible ? 64 : 0;
    self.collection.contentInset = UIEdgeInsetsMake(safe.top + 66, 0,
                                                    safe.bottom + 84 + searchH, 0);
    self.collection.verticalScrollIndicatorInsets = self.collection.contentInset;
    self.emptyLabel.frame = CGRectInset(b, 32, 220);

    CGFloat topY = safe.top + 8;
    self.sidebarButtonGlass.frame = CGRectMake(16, topY, 48, 48);
    CGFloat titleX = 76;
    BOOL favVisible = [self.scope[@"type"] isEqualToString:@"all"];
    CGFloat titleMaxX = b.size.width - (favVisible ? 184 : 128);
    self.titleIcon.frame = CGRectMake(titleX, topY + 11, 26, 26);
    self.titleLabel.frame = CGRectMake(titleX + 34, topY,
                                       MAX(40, titleMaxX - titleX - 34), 48);
    self.titleButton.frame = CGRectMake(titleX, topY,
                                        MAX(74, titleMaxX - titleX), 48);
    self.favGlass.frame = CGRectMake(b.size.width - 176, topY, 48, 48);
    self.importGlass.frame = CGRectMake(b.size.width - 120, topY, 48, 48);
    self.selectGlass.frame = CGRectMake(b.size.width - 64, topY, 48, 48);

    CGFloat bottomY = b.size.height - safe.bottom - 12 - 56;
    self.moreGlass.frame = CGRectMake(16, bottomY + 8, 48, 48);
    CGFloat barW = MIN(340.0, b.size.width - 32);
    self.selectBar.frame = CGRectMake((b.size.width - barW) / 2, bottomY, barW, 56);
    [self layoutSelectBar];
    self.searchBarGlass.frame = CGRectMake(16, bottomY - 64, b.size.width - 32, 52);
    self.searchBarGlass.hidden = !self.searchVisible;
    self.searchBar.frame = self.searchBarGlass.bounds;
    if (self.menuDim) self.menuDim.frame = b;

    // Floating glass sidebar panel: margins on every side, grid
    // visible (lightly dimmed) around it.
    CGFloat sideW = b.size.width * 0.65;
    CGFloat panelY = safe.top + 6;
    CGFloat panelH = b.size.height - panelY - safe.bottom - 12;
    CGFloat sideX = 8 - (sideW + 8) * (1.0 - self.sidebarProgress);
    self.sidebar.frame = CGRectMake(sideX, panelY, sideW, panelH);
    self.dimView.frame = b;
    self.dimView.alpha = MAX(0, MIN(1, self.sidebarProgress));
    // Background grid micro-scales to 0.985 as the drawer opens
    // (spatial depth; the grid is never pushed off-screen).
    CGFloat bgP = MAX(0, MIN(1, self.sidebarProgress));
    CGFloat bgScale = 1.0 - 0.015 * bgP;
    self.collection.transform = CGAffineTransformMakeScale(bgScale, bgScale);
    [self layoutSidebar];
}

#pragma mark Top bar

- (UIVisualEffectView *)glassCircleButton:(NSString *)symbol
                                   action:(SEL)action
                                    label:(NSString *)label {
    UIVisualEffectView *glass = LAGlassView(24, YES);
    UIButton *b = LAIconButton(symbol, [UIColor labelColor]);
    LAIconButtonSetLabel(b, label);
    b.frame = CGRectMake(0, 0, 48, 48); // == glass circle: menu morph source
    b.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if (action) [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [glass.contentView addSubview:b];
    [self.view addSubview:glass];
    return glass;
}

- (void)buildTopBar {
    // Reference top bar: sidebar circle + album icon & big title
    // (plain on white, no capsule), tray import + select circles.
    self.sidebarButtonGlass = [self glassCircleButton:@"sidebar.left"
                                               action:@selector(openSidebar)
                                                label:@"打开侧边栏"];
    self.titleIcon = [[UIImageView alloc] init];
    self.titleIcon.contentMode = UIViewContentModeScaleAspectFill;
    self.titleIcon.layer.cornerRadius = 7;
    self.titleIcon.layer.cornerCurve = kCACornerCurveContinuous;
    self.titleIcon.clipsToBounds = YES;
    [self.view addSubview:self.titleIcon];
    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    self.titleLabel.adjustsFontForContentSizeCategory = YES;
    self.titleLabel.textColor = [UIColor labelColor];
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.view addSubview:self.titleLabel];
    self.titleButton = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
    self.titleButton.accessibilityLabel = @"切换相册";
    [self.titleButton addTarget:self action:@selector(titleTapped)
               forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.titleButton];

    // Favorites filter (v2.0): sidebar 收藏夹 row is gone, so the
    // all-photos top bar carries a heart glass circle instead.
    self.favGlass = [self glassCircleButton:@"heart"
                                     action:@selector(favFilterTapped)
                                      label:@"只看收藏"];
    self.favButton = self.favGlass.contentView.subviews.firstObject;
    self.importGlass = [self glassCircleButton:@"tray"
                                        action:nil label:@"导入"];
    UIButton *add = self.importGlass.contentView.subviews.firstObject;
    [add addTarget:self action:@selector(importTapped:)
  forControlEvents:UIControlEventTouchUpInside];

    self.selectGlass = [self glassCircleButton:@"checkmark.circle"
                                        action:@selector(selectTapped)
                                         label:@"选择"];
    self.selectButton = self.selectGlass.contentView.subviews.firstObject;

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

- (void)importTapped:(UIButton *)sender {
    __weak typeof(self) weakSelf = self;
    LAPresentAnchoredMenu(sender, self, @[
        @{@"title": @"从系统相册导入", @"icon": @"photo.on.rectangle",
          @"handler": ^{ [weakSelf importFromPhotos]; }},
        @{@"title": @"从文件导入", @"icon": @"folder",
          @"handler": ^{ [weakSelf importFromFiles]; }},
        @{@"title": @"拍照存入", @"icon": @"camera",
          @"handler": ^{ [weakSelf importFromCamera]; }},
        @{@"title": @"粘贴剪贴板图片", @"icon": @"doc.on.clipboard",
          @"handler": ^{ [weakSelf importFromClipboard]; }},
    ]);
}
- (NSString *)scopeTitle {
    NSString *type = self.scope[@"type"];
    if ([type isEqualToString:@"uncategorized"]) return @"未分类";
    if ([type isEqualToString:@"favorites"]) return @"收藏夹";
    if ([type isEqualToString:@"all"] && self.favFilter) return @"收藏";
    if ([type isEqualToString:@"trash"]) return @"最近删除";
    if ([type isEqualToString:@"album"]) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        NSString *name = album[@"name"] ?: @"相册";
        return self.favFilter ? [name stringByAppendingString:@" · 收藏"] : name;
    }
    if (self.favFilter) return @"收藏";
    return @"所有照片";
}

- (void)refreshTopBar {
    NSString *type = self.scope[@"type"];
    LAStore *store = [LAStore sharedStore];
    self.titleIcon.tintColor = [UIColor systemBlueColor];
    self.titleIcon.contentMode = UIViewContentModeScaleAspectFill;
    if ([type isEqualToString:@"album"]) {
        NSDictionary *album = [store albumWithID:self.scope[@"albumId"]];
        NSDictionary *cover = [store coverItemForAlbumID:self.scope[@"albumId"]];
        UIImage *thumb = cover ? [store thumbnailForItem:cover] : nil;
        if (thumb) {
            self.titleIcon.image = LAResizedImage(thumb, CGSizeMake(78, 78));
        } else {
            self.titleIcon.image = LASymbolImage(
                [album[@"private"] boolValue] ? @"lock.fill" : @"folder.fill", 20);
            self.titleIcon.contentMode = UIViewContentModeCenter;
            if ([album[@"private"] boolValue])
                self.titleIcon.tintColor = [UIColor systemRedColor];
        }
    } else {
        NSString *symbol = @"photo.on.rectangle";
        if ([type isEqualToString:@"uncategorized"]) symbol = @"rectangle.stack.badge.minus";
        else if ([type isEqualToString:@"favorites"]) symbol = @"heart.fill";
        else if ([type isEqualToString:@"trash"]) symbol = @"trash";
        self.titleIcon.image = LASymbolImage(symbol, 20);
        self.titleIcon.contentMode = UIViewContentModeCenter;
        if ([type isEqualToString:@"favorites"])
            self.titleIcon.tintColor = [UIColor systemRedColor];
    }
    self.titleLabel.text = self.selecting
        ? [NSString stringWithFormat:@"已选 %lu 项",
           (unsigned long)self.selectedIDs.count]
        : [self scopeTitle];
    [self.selectButton setImage:LASymbolImage(
        self.selecting ? @"xmark.circle" : @"checkmark.circle", 20)
                       forState:UIControlStateNormal];
    LAIconButtonSetLabel(self.selectButton, self.selecting ? @"取消选择" : @"选择");
    BOOL favVisible = [type isEqualToString:@"all"];
    BOOL titleBar = [LAAppSettings sharedSettings].gridTitleBar || self.selecting;
    self.titleLabel.hidden = !titleBar;
    self.titleIcon.hidden = !titleBar;
    self.favGlass.hidden = !favVisible || !titleBar;
    self.importGlass.hidden = !titleBar;
    self.selectGlass.hidden = !titleBar;
    [self.favButton setImage:LASymbolImage(
        self.favFilter ? @"heart.fill" : @"heart", 20)
                    forState:UIControlStateNormal];
    self.favButton.tintColor = self.favFilter
        ? [UIColor systemRedColor] : [UIColor labelColor];
    LAIconButtonSetLabel(self.favButton,
                         self.favFilter ? @"取消收藏筛选" : @"只看收藏");
    [self.view setNeedsLayout];
}
- (void)favFilterTapped {
    self.favFilter = !self.favFilter;
    if (self.selecting) [self setSelecting:NO];
    [self reloadGrid];
    [self refreshTopBar];
    // Gentle spring settle so the filtered grid does not hard-cut.
    self.collection.alpha = 0.35;
    LAAnimateSpring(0.36, 0.9, 0, ^{ self.collection.alpha = 1; }, nil);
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
    LAConfigureSheet(nav);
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
    LAAnimateSpring(0.38, 0.9, 0, ^{ [self.view layoutIfNeeded]; }, nil);
    if (self.searchVisible) [self.searchBar becomeFirstResponder];
}
- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self reloadGrid];
}

#pragma mark Grid

- (void)buildGrid {
    self.gridLayout = [[LANaturalGridLayout alloc] init];
    self.collection = [[UICollectionView alloc] initWithFrame:CGRectZero
                                         collectionViewLayout:self.gridLayout];
    self.collection.dataSource = self;
    self.collection.delegate = self;
    self.collection.backgroundColor = [UIColor systemBackgroundColor];
    self.collection.alwaysBounceVertical = YES;
    [self applyGridSpacing];
    [self.collection registerClass:[LAGridCell class] forCellWithReuseIdentifier:@"cell"];
    [self.collection registerClass:[LAGridFooterView class]
        forSupplementaryViewOfKind:UICollectionElementKindSectionFooter
               withReuseIdentifier:@"countFooter"];
    [self.view addSubview:self.collection];

    UIPinchGestureRecognizer *pinch =
        [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinched:)];
    [self.collection addGestureRecognizer:pinch];

    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressed:)];
    longPress.minimumPressDuration = 0.45;
    [self.collection addGestureRecognizer:longPress];
    // Press-progress preview (Emil long-press asymmetry): a
    // near-instant recognizer drives a LINEAR shrink over the
    // 0.45s wait; early release snaps back fast ease-out.
    UILongPressGestureRecognizer *pressPreview =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
            action:@selector(pressPreviewChanged:)];
    pressPreview.minimumPressDuration = 0.01;
    pressPreview.cancelsTouchesInView = NO;
    pressPreview.delegate = self;
    [self.collection addGestureRecognizer:pressPreview];

    // Drag-to-select (4.5.4): in select mode a horizontal-dominant
    // drag sweeps a range; vertical drags still scroll the grid.
    // Long-press then drag works too (enters select mode first).
    self.dragSelectPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(dragSelectPanned:)];
    self.dragSelectPan.delegate = self;
    self.dragSelectPan.maximumNumberOfTouches = 1;
    [self.collection addGestureRecognizer:self.dragSelectPan];
    UITapGestureRecognizer *twoFingerTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(twoFingerTapped)];
    twoFingerTap.numberOfTouchesRequired = 2;
    [self.collection addGestureRecognizer:twoFingerTap];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textColor = [UIColor secondaryLabelColor];
    LALabelDynamic(self.emptyLabel, UIFontTextStyleCallout);
    [self.view addSubview:self.emptyLabel];
}

- (void)applyGridSpacing {
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    self.gridLayout.columns = self.columns;
    self.gridLayout.style = settings.layoutStyle;
    self.gridLayout.square = settings.squareView;
    self.gridLayout.spacing = settings.gridSpacingPoints;
    self.gridLayout.inset = settings.gridInsetPoints;
}
- (void)syncLayoutAspects {
    NSMutableArray *aspects = [NSMutableArray arrayWithCapacity:self.items.count];
    for (NSDictionary *item in self.items) {
        double w = [item[@"width"] doubleValue];
        double h = [item[@"height"] doubleValue];
        [aspects addObject:@((w > 0 && h > 0) ? h / w : 1)];
    }
    self.gridLayout.aspects = aspects;
}
- (CGFloat)columnWidthForColumns:(NSInteger)cols {
    CGFloat width = self.collection.bounds.size.width;
    CGFloat inset = self.gridLayout.inset, spacing = self.gridLayout.spacing;
    return floor((width - inset * 2 - spacing * (cols - 1)) / MAX(1, cols));
}
- (void)pinched:(UIPinchGestureRecognizer *)pinch {
    // Continuous preview: column width tracks the pinch 1:1
    // (no stepped jumps), release snaps to the nearest column
    // count with a spring.
    if (pinch.state == UIGestureRecognizerStateBegan) {
        self.pinchStartColumns = self.columns;
        self.pinchStartColW = [self columnWidthForColumns:self.columns];
    } else if (pinch.state == UIGestureRecognizerStateChanged) {
        CGFloat minW = [self columnWidthForColumns:8];
        CGFloat maxW = [self columnWidthForColumns:1];
        CGFloat w = MIN(MAX(self.pinchStartColW * pinch.scale, minW), maxW);
        self.gridLayout.columnWidthOverride = w;
        [self.collection.collectionViewLayout invalidateLayout];
        [self.collection layoutIfNeeded];
    } else if (pinch.state == UIGestureRecognizerStateEnded ||
               pinch.state == UIGestureRecognizerStateCancelled) {
        CGFloat w = self.gridLayout.columnWidthOverride;
        if (w <= 0) return;
        CGFloat width = self.collection.bounds.size.width;
        CGFloat inset = self.gridLayout.inset, spacing = self.gridLayout.spacing;
        NSInteger cols = MAX(1, MIN(8, (NSInteger)llround(
            (width - inset * 2 + spacing) / (w + spacing))));
        self.columns = cols;
        self.applyingLocalChange = YES;
        [LAAppSettings sharedSettings].columns = cols;
        self.applyingLocalChange = NO;
        [self applyGridSpacing];
        self.gridLayout.columnWidthOverride = 0;
        LAAnimateSpring(0.38, 0.9, 0, ^{
            [self.collection.collectionViewLayout invalidateLayout];
            [self.collection layoutIfNeeded];
        }, nil);
    }
}

- (void)pressPreviewChanged:(UILongPressGestureRecognizer *)press {
    CGPoint point = [press locationInView:self.collection];
    if (press.state == UIGestureRecognizerStateBegan) {
        if (self.selecting) return;
        NSIndexPath *path = [self.collection indexPathForItemAtPoint:point];
        if (!path) return;
        self.pressCell = [self.collection cellForItemAtIndexPath:path];
        self.pressStartPoint = point;
        self.pressProgressActive = YES;
        UICollectionViewCell *cell = self.pressCell;
        [UIView animateWithDuration:0.45 delay:0
            options:UIViewAnimationOptionCurveLinear |
                    UIViewAnimationOptionAllowUserInteraction
            animations:^{
                cell.transform = CGAffineTransformMakeScale(0.96, 0.96);
            } completion:nil];
    } else if (press.state == UIGestureRecognizerStateChanged) {
        if (self.pressProgressActive &&
            hypot(point.x - self.pressStartPoint.x,
                  point.y - self.pressStartPoint.y) > 12)
            [self endPressPreviewFast];
    } else if (press.state == UIGestureRecognizerStateEnded ||
               press.state == UIGestureRecognizerStateCancelled) {
        [self endPressPreviewFast];
    }
}
- (void)endPressPreviewFast {
    if (!self.pressProgressActive) return;
    self.pressProgressActive = NO;
    UICollectionViewCell *cell = self.pressCell;
    self.pressCell = nil;
    [cell.layer removeAllAnimations];
    [UIView animateWithDuration:0.15 delay:0
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{ cell.transform = CGAffineTransformIdentity; }
        completion:nil];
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
        // v2.6: one tick per item newly swept in/out; rapid
        // consecutive ticks are allowed (prepare keeps the
        // generator warm so none are swallowed).
        for (NSUInteger i = 0; i < changed.count; i++) {
            [self.selectionFeedback prepare];
            [self.selectionFeedback selectionChanged];
        }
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
    // Speed proportional to how far into the edge zone the finger
    // pushes, scaled by frame dt (120Hz-safe, no fixed 8pt/frame).
    CGFloat dt = self.autoScrollLink.duration;
    if (dt <= 0 || dt > 0.1) dt = 1.0 / 60;
    CGFloat delta = 0;
    if (y < CGRectGetMinY(frame) + 70) {
        CGFloat pen = CGRectGetMinY(frame) + 70 - y;
        delta = -MIN(1200, pen / 70 * 900) * dt;
    } else if (y > CGRectGetMaxY(frame) - 70) {
        CGFloat pen = y - (CGRectGetMaxY(frame) - 70);
        delta = MIN(1200, pen / 70 * 900) * dt;
    }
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
- (UICollectionReusableView *)collectionView:(UICollectionView *)collectionView
    viewForSupplementaryElementOfKind:(NSString *)kind
                          atIndexPath:(NSIndexPath *)indexPath {
    LAGridFooterView *footer = [collectionView
        dequeueReusableSupplementaryViewOfKind:kind
                           withReuseIdentifier:@"countFooter"
                                  forIndexPath:indexPath];
    footer.label.text = [self countText];
    self.countFooter = footer;
    return footer;
}
- (NSString *)countText {
    NSUInteger photos = 0, videos = 0;
    for (NSDictionary *item in self.items) {
        if ([item[@"kind"] isEqualToString:@"video"]) videos++;
        else photos++;
    }
    if (!videos) return [NSString stringWithFormat:@"%@ 张照片", LAFormatCount(photos)];
    if (!photos) return [NSString stringWithFormat:@"%@ 个视频", LAFormatCount(videos)];
    return [NSString stringWithFormat:@"%@ 张照片 · %@ 个视频",
            LAFormatCount(photos), LAFormatCount(videos)];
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
    CGRect rect = [cell isKindOfClass:[LAGridCell class]]
        ? [(LAGridCell *)cell imageRect] : cell.bounds;
    return [cell convertRect:rect toView:nil]; // window coords, photo only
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
    [self.selectionFeedback prepare];
    [self.selectionFeedback selectionChanged]; // v2.6 tap haptic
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

- (void)twoFingerTapped {
    if (self.selecting &&
        [LAAppSettings sharedSettings].doubleTapExitSelect)
        [self setSelecting:NO];
}
- (void)switchToScope:(NSDictionary *)scope {
    if ([LAAppSettings sharedSettings].rememberScroll && self.scope) {
        NSString *key = [NSString stringWithFormat:@"la_scroll_%@_%@",
            self.scope[@"type"], self.scope[@"albumId"] ?: @""];
        [[NSUserDefaults standardUserDefaults]
            setDouble:self.collection.contentOffset.y forKey:key];
    }
    self.favFilter = NO; // switching albums leaves the filter
    // Settings 安全·离开私密相册自动锁： leaving a private album
    // for anything that is not a private album locks immediately.
    if ([LAAppSettings sharedSettings].lockOnLeavePrivate &&
        self.unlockMode != LAUnlockLocked &&
        [self.scope[@"type"] isEqualToString:@"album"]) {
        NSDictionary *from = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        NSDictionary *to = [scope[@"type"] isEqualToString:@"album"]
            ? [[LAStore sharedStore] albumWithID:scope[@"albumId"]] : nil;
        if ([from[@"private"] boolValue] && ![to[@"private"] boolValue]) {
            _scope = scope;
            [self lockNow]; // also reloads; scope is non-private now
            if (self.selecting) [self setSelecting:NO];
            [self refreshTopBar];
            [self rebuildSidebar];
            [self.sidebarTable reloadData];
            return;
        }
    }
    _scope = scope;
    if ([scope[@"type"] isEqualToString:@"album"]) {
        [LAAppSettings sharedSettings].lastAlbumID = scope[@"albumId"];
    }
    if (self.selecting) [self setSelecting:NO];
    [self reloadGrid];
    if ([LAAppSettings sharedSettings].rememberScroll) {
        NSString *key = [NSString stringWithFormat:@"la_scroll_%@_%@",
            scope[@"type"], scope[@"albumId"] ?: @""];
        double y = [[NSUserDefaults standardUserDefaults] doubleForKey:key];
        [self.collection layoutIfNeeded];
        CGFloat maxY = MAX(0, self.collection.contentSize.height -
                           self.collection.bounds.size.height);
        [self.collection setContentOffset:CGPointMake(0, MIN(y, maxY))
                                 animated:NO];
    }
    [self refreshTopBar];
    [self rebuildSidebar];
    [self.sidebarTable reloadData];
}

- (void)reloadGrid {
    NSString *search = self.searchVisible ? self.searchBar.text : nil;
    self.items = [[LAStore sharedStore] itemsForScope:self.scope
                                                search:search
                                                  sort:self.sortKey];
    if (self.favFilter) { // current scope only; scope items already exclude private content unless inside an unlocked private album
        NSMutableArray *favs = [NSMutableArray array];
        for (NSDictionary *i in self.items)
            if ([i[@"favorite"] boolValue]) [favs addObject:i];
        self.items = favs;
    }
    // Drop selections that no longer exist in this scope.
    NSMutableSet *valid = [NSMutableSet set];
    for (NSDictionary *i in self.items) [valid addObject:i[@"id"]];
    [self.selectedIDs intersectSet:valid];
    [self applyGridSpacing];
    [self syncLayoutAspects];
    [self.collection reloadData];
    self.countFooter.label.text = [self countText];
    BOOL empty = self.items.count == 0;
    self.emptyLabel.hidden = !empty;
    if (empty) {
        NSString *type = self.scope[@"type"];
        if ([type isEqualToString:@"trash"]) {
            self.emptyLabel.text = @"最近删除是空的";
        } else if (self.favFilter) {
            self.emptyLabel.text = @"还没有收藏的照片\n打开照片点底部爱心即可收藏";
        } else if (search.length) {
            self.emptyLabel.text = @"没有找到匹配的照片或视频";
        } else {
            self.emptyLabel.text = @"这里还没有内容\n点右上角导入按钮，或从其他 App 分享到「本地相册」";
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

- (void)buildBottomControls {
    // Reference bottom row: "…" circle bottom-left, search circle
    // bottom-right. Multi-select swaps in a floating glass capsule.
    self.moreGlass = LAGlassView(24, YES);
    [self.view addSubview:self.moreGlass];
    UIButton *more = LAIconButtonSized(@"ellipsis", [UIColor labelColor], 20);
    LAIconButtonSetLabel(more, @"更多操作");
    more.frame = CGRectMake(2, 2, 44, 44);
    [more addTarget:self action:@selector(moreTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.moreGlass.contentView addSubview:more];

    // v2.4: bottom-right search circle removed at user request.
    // Search bar machinery stays but is unreachable (no entry).

    self.selectBar = LAGlassView(28, NO);
    self.selectBar.hidden = YES;
    [self.view addSubview:self.selectBar];
    UIView *c = self.selectBar.contentView;
    NSArray *defs = @[
        @[@"square.and.arrow.up", @"shareTapped", @"分享"],
        @[@"folder", @"moveTapped", @"移动"],
        @[@"trash", @"deleteTapped", @"删除"],
        @[@"xmark", @"selectTapped", @"取消"],
    ];
    NSInteger tag = 21;
    for (NSArray *def in defs) {
        UIButton *b = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
        [b setImage:LASymbolImage(def[0], 19) forState:UIControlStateNormal];
        [b setTitle:def[2] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        b.tintColor = [UIColor labelColor];
        [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
        b.tag = tag++;
        b.accessibilityLabel = def[2];
        [b addTarget:self action:NSSelectorFromString(def[1])
            forControlEvents:UIControlEventTouchUpInside];
        [c addSubview:b];
    }
}

- (void)layoutSelectBar {
    UIView *c = self.selectBar.contentView;
    CGFloat w = self.selectBar.bounds.size.width;
    CGFloat slot = w / 4;
    for (NSInteger tag = 21; tag <= 24; tag++) {
        UIButton *b = [c viewWithTag:tag];
        b.frame = CGRectMake((tag - 21) * slot, 4, slot, 48);
        // v2.6 alignment grid: every slot equal width, icon centred
        // on one baseline, label centred under it at one size.
        // Insets derive from the actual image/title sizes so
        // differing symbol widths never shift a column.
        CGSize img = b.currentImage.size;
        CGSize txt = [b.currentTitle sizeWithAttributes:
            @{NSFontAttributeName: b.titleLabel.font}];
        b.imageEdgeInsets = UIEdgeInsetsMake(-16, (txt.width) / 2, 0, -txt.width / 2);
        b.titleEdgeInsets = UIEdgeInsetsMake(22, -img.width / 2, 0, img.width / 2);
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    }
}

- (void)refreshBottomBar {
    BOOL trash = [self.scope[@"type"] isEqualToString:@"trash"];
    BOOL hasSelection = self.selecting && self.selectedIDs.count > 0;
    // Bottom controls cross-swap with a spring (scale+fade from
    // their resting spots) instead of a hidden hard-cut.
    BOOL selecting = self.selecting;
    if (self.selectBar.hidden == selecting) {
        // state actually changed (or first layout): animate
        if (!selecting) self.selectBar.hidden = NO;
        else { self.moreGlass.hidden = NO; }
        LAAnimateSpring(0.36, 0.88, 0.2, ^{
            self.moreGlass.alpha = selecting ? 0 : 1;
            self.moreGlass.transform = selecting
                ? CGAffineTransformMakeScale(0.8, 0.8) : CGAffineTransformIdentity;
            if (!selecting) {
                self.selectBar.alpha = 0;
                self.selectBar.transform = CGAffineTransformConcat(
                    CGAffineTransformMakeTranslation(0, 14),
                    CGAffineTransformMakeScale(0.96, 0.96));
            }
        }, ^(BOOL done) {
            (void)done;
            self.moreGlass.hidden = selecting;
            self.selectBar.hidden = !selecting;
        });
        if (selecting) {
            self.selectBar.alpha = 0;
            self.selectBar.transform = CGAffineTransformConcat(
                CGAffineTransformMakeTranslation(0, 14),
                CGAffineTransformMakeScale(0.96, 0.96));
            self.selectBar.hidden = NO;
            LAAnimateSpring(0.36, 0.88, 0.2, ^{
                self.selectBar.alpha = 1;
                self.selectBar.transform = CGAffineTransformIdentity;
            }, nil);
        }
    }
    UIView *c = self.selectBar.contentView;
    UIButton *share = [c viewWithTag:21];
    UIButton *move = [c viewWithTag:22];
    UIButton *del = [c viewWithTag:23];
    [move setImage:LASymbolImage(trash ? @"arrow.uturn.backward" : @"folder", 19)
          forState:UIControlStateNormal];
    [move setTitle:trash ? @"恢复" : @"移动" forState:UIControlStateNormal];
    move.accessibilityLabel = trash ? @"恢复" : @"移动到相册";
    share.enabled = hasSelection && !trash;
    move.enabled = hasSelection;
    del.enabled = hasSelection;
    share.alpha = share.enabled ? 1 : 0.3;
    move.alpha = move.enabled ? 1 : 0.3;
    del.alpha = del.enabled ? 1 : 0.3;
    del.tintColor = trash ? [UIColor systemRedColor] : [UIColor labelColor];
    [del setTitleColor:del.tintColor forState:UIControlStateNormal];
    self.countFooter.label.text = [self countText];
}

#pragma mark More menu (reference stacked glass cards)

- (NSDictionary *)menuItem:(NSString *)title icon:(NSString *)icon
                       key:(NSString *)key subtitle:(NSString *)subtitle
                     check:(BOOL)check chevron:(BOOL)chevron
                 separator:(BOOL)separator {
    return @{@"title": title ?: @"", @"icon": icon ?: @"", @"key": key ?: @"",
             @"subtitle": subtitle ?: @"", @"check": @(check),
             @"chevron": @(chevron), @"separator": @(separator)};
}

- (NSString *)layoutStyleName {
    return @[@"网格", @"马赛克", @"自然", @"瀑布流"][
        MAX(0, MIN(3, [LAAppSettings sharedSettings].layoutStyle))];
}
- (NSString *)thumbSizeName {
    NSInteger v = [LAAppSettings sharedSettings].thumbSize;
    if (v < 0) return @"自定义";
    return @[@"适应屏幕", @"完整宽度", @"一半宽度", @"超大",
             @"大", @"中", @"小", @"超小"][MIN(7, v)];
}
- (NSString *)thumbInfoName {
    return @[@"文件大小", @"无", @"日期", @"文件名"][
        MAX(0, MIN(3, [LAAppSettings sharedSettings].thumbInfo))];
}
- (NSString *)sortName {
    NSDictionary *names = @{@"dateDesc": @"日期（新到旧）", @"dateAsc": @"日期（旧到新）",
                            @"name": @"名称", @"size": @"大小"};
    return names[self.sortKey] ?: @"日期（新到旧）";
}

- (NSArray<NSDictionary *> *)menuItemsForLevel:(NSString *)level {
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    NSMutableArray *items = [NSMutableArray array];
    if ([level isEqualToString:@"root"]) {
        // v2.5: 添加 merged into the root card — tapping … lists
        // everything in one level (no 查看选项/添加 first step).
        // 新建相册 row and 相册选项 row removed (album rename /
        // pin / move / delete live on the sidebar long-press menu).
        // v2.6: 添加 is one row at the BOTTOM, expanding to its
        // own stacked card （从系统相册/从文件）.
        [items addObject:[self menuItem:@"布局样式" icon:@"square.grid.3x3.fill"
            key:@"layoutStyle" subtitle:[self layoutStyleName]
            check:NO chevron:YES separator:NO]];
        // v1.9: 缩略图尺寸 row removed from this menu (settings
        // centre + pinch-to-change-columns still cover it).
        [items addObject:[self menuItem:@"正方形视图" icon:@"square.dashed"
            key:@"squareView" subtitle:nil check:settings.squareView
            chevron:NO separator:NO]];
        [items addObject:[self menuItem:@"排序方式" icon:@"arrow.up.arrow.down"
            key:@"sort" subtitle:[self sortName]
            check:NO chevron:YES separator:NO]];
        [items addObject:[self menuItem:@"缩略图信息" icon:@"info.circle"
            key:@"thumbInfo" subtitle:[self thumbInfoName]
            check:NO chevron:YES separator:NO]];
        [items addObject:[self menuItem:@"收藏" icon:@"heart"
            key:@"favFilter" subtitle:nil check:self.favFilter
            chevron:NO separator:NO]];
        [items addObject:[self menuItem:@"添加" icon:@"plus"
            key:@"add" subtitle:nil check:NO chevron:YES separator:YES]];
        // v1.9: 显示收藏标记 row removed from this menu (settings
        // centre switch remains).
    } else if ([level isEqualToString:@"add"]) {
        [items addObject:[self menuItem:@"从系统相册" icon:@"photo.on.rectangle"
            key:@"addPhotos" subtitle:nil check:NO chevron:NO separator:NO]];
        [items addObject:[self menuItem:@"从文件" icon:@"folder"
            key:@"addFiles" subtitle:nil check:NO chevron:NO separator:NO]];
    } else if ([level isEqualToString:@"layoutStyle"]) {
        NSArray *names = @[@"网格", @"马赛克", @"自然", @"瀑布流"];
        NSArray *icons = @[@"square.grid.3x3.fill", @"rectangle.3.group",
                           @"square.grid.2x2", @"rectangle.split.2x1"];
        for (NSInteger i = 0; i < 4; i++) {
            [items addObject:[self menuItem:names[i] icon:icons[i]
                key:[NSString stringWithFormat:@"layout:%ld", (long)i]
                subtitle:nil check:settings.layoutStyle == i
                chevron:NO separator:NO]];
        }
    } else if ([level isEqualToString:@"thumbSize"]) {
        NSArray *names = @[@"适应屏幕", @"完整宽度", @"一半宽度", @"超大",
                           @"大", @"中", @"小", @"超小"];
        for (NSInteger i = 0; i < 8; i++) {
            [items addObject:[self menuItem:names[i] icon:nil
                key:[NSString stringWithFormat:@"size:%ld", (long)i]
                subtitle:nil check:settings.thumbSize == i
                chevron:NO separator:NO]];
        }
    } else if ([level isEqualToString:@"thumbInfo"]) {
        NSArray *names = @[@"文件大小", @"无", @"日期", @"文件名"];
        for (NSInteger i = 0; i < 4; i++) {
            [items addObject:[self menuItem:names[i] icon:nil
                key:[NSString stringWithFormat:@"info:%ld", (long)i]
                subtitle:nil check:settings.thumbInfo == i
                chevron:NO separator:NO]];
        }
    } else if ([level isEqualToString:@"sort"]) {
        NSArray *opts = @[@[@"dateDesc", @"日期（新到旧）"],
                          @[@"dateAsc", @"日期（旧到新）"],
                          @[@"name", @"名称"], @[@"size", @"大小"]];
        for (NSArray *opt in opts) {
            [items addObject:[self menuItem:opt[1] icon:nil
                key:[NSString stringWithFormat:@"sort:%@", opt[0]]
                subtitle:nil check:[self.sortKey isEqualToString:opt[0]]
                chevron:NO separator:NO]];
        }
    }
    return items;
}

- (NSString *)menuTitleForLevel:(NSString *)level {
    NSDictionary *titles = @{@"layoutStyle": @"布局样式",
        @"thumbSize": @"缩略图尺寸", @"thumbInfo": @"缩略图信息",
        @"sort": @"排序方式", @"add": @"添加"};
    return titles[level];
}
- (NSString *)menuSubtitleForLevel:(NSString *)level {
    if ([level isEqualToString:@"layoutStyle"]) return [self layoutStyleName];
    if ([level isEqualToString:@"thumbSize"]) return [self thumbSizeName];
    if ([level isEqualToString:@"thumbInfo"]) return [self thumbInfoName];
    if ([level isEqualToString:@"sort"]) return [self sortName];
    return nil;
}

- (void)moreTapped {
    if (self.menuDim) { [self dismissMoreMenu]; return; }
    self.menuMode = 0;
    // The card IS the … button morphing (benchmark): the button
    // glass disappears into the card, restored on close.
    self.menuAnchorRect = self.moreGlass.frame;
    self.moreGlass.hidden = YES;
    UIView *dim = [[UIView alloc] initWithFrame:self.view.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.08];
    dim.alpha = 0;
    [dim addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissMoreMenu)]];
    [self.view addSubview:dim];
    self.menuDim = dim;
    LAAnimateSpring(0.2, 0.92, 0, ^{ dim.alpha = 1; }, nil);
    [self showMenuLevel:@"root" stack:@[]];
}
- (void)dismissMoreMenu {
    if (self.menuApplyPending) {
        self.menuApplyPending = NO;
        self.menuApplyGen++;
        [self reloadGrid];
        [self applyViewSettingChange];
    }
    UIView *peek = [self.view viewWithTag:991];
    UIView *dim = self.menuDim;
    UIVisualEffectView *panel = self.menuPanel;
    self.menuDim = nil;
    self.menuPanel = nil;
    if (!panel && !dim) { [peek removeFromSuperview]; return; }
    // Shrink back into the … button that opened it (system
    // context-menu dismissal), dim fades with it.
    LAAnimateSpring(0.2, 0.92, 0, ^{ dim.alpha = 0; }, nil);
    if (!panel || UIAccessibilityIsReduceMotionEnabled()) {
        [peek removeFromSuperview];
        [dim removeFromSuperview];
        [panel removeFromSuperview];
        self.moreGlass.hidden = NO;
        return;
    }
    UIScrollView *scroll = panel.contentView.subviews.firstObject;
    // Closing mid-grow: capture the visible frame first so the
    // shrink starts where the card actually is, no jump.
    LACapturePresentation(self.menuAnimator,
                          scroll ? @[panel, scroll] : @[panel]);
    self.menuAnimator = nil;
    panel.transform = CGAffineTransformIdentity;
    CGFloat panelW = panel.bounds.size.width;
    CGFloat panelH = panel.bounds.size.height;
    CGFloat bottom = panel.frame.origin.y + panelH;
    panel.clipsToBounds = YES;
    // Reverse morph: the card shrinks back into the … circle
    // (oval mid-state), then the button glass reappears in the
    // exact same frame — one piece of glass throughout.
    CGRect anchor = CGRectIsEmpty(self.menuAnchorRect)
        ? CGRectMake(16, bottom - 48, 48, 48) : self.menuAnchorRect;
    LAMorphCornerRadius(panel, 28, 70, 24, 0.26);
    LAAnimateSpring(0.26, 0.88, 0, ^{
        panel.frame = anchor;
        scroll.frame = CGRectMake(0, 48 - panelH, panelW, panelH);
    }, ^(BOOL done) {
        (void)done;
        self.moreGlass.hidden = NO;
        [peek removeFromSuperview];
        [dim removeFromSuperview];
        [panel removeFromSuperview];
    });
}

// Stacked-card menu: each submenu level is a new glass card laid
// over the previous one (previous card peeks out at the bottom),
// header carries title + current value, tap header to go back.
- (void)showMenuLevel:(NSString *)level stack:(NSArray<NSString *> *)stack {
    // Emil: submenu/switch rows never regrow the whole card from
    // 48x48. Forward/back slide+crossfade between cards; a switch
    // row refreshes checkmarks in place inside the same panel.
    UIVisualEffectView *oldPanel = self.menuPanel;
    NSInteger mode = self.menuMode;
    self.menuMode = 0;
    if (mode == 0) { [oldPanel removeFromSuperview]; oldPanel = nil; }
    NSArray<NSDictionary *> *items = [self menuItemsForLevel:level];
    NSString *title = [self menuTitleForLevel:level];
    CGFloat rowH = 44; // measured from reference video
    CGFloat headerH = title ? 76 : 12;
    CGFloat height = headerH + 16;
    for (NSDictionary *item in items)
        height += [item[@"subtitle"] length] ? 58 : rowH;
    for (NSDictionary *item in items)
        if ([item[@"separator"] boolValue]) height += 13;
    CGRect b = self.view.bounds;
    CGFloat panelW = MIN(280.0, round(b.size.width * 0.56)); // v2.6 measured ~56% of screen
    CGFloat bottom = b.size.height - self.view.safeAreaInsets.bottom - 80;
    // Cap height so long submenus (sizes) still fit on screen.
    height = MIN(height, bottom - self.view.safeAreaInsets.top - 70);
    UIVisualEffectView *panel;
    CGRect finalFrame = CGRectMake(16, bottom - height, panelW, height);
    CGRect startFrame = finalFrame;
    if (mode != 0 && oldPanel) {
        // One glass card for every level (v2.11): creating a
        // second UIGlassEffect card and transforming both glass
        // surfaces during crossfade was the switch jank. Capture
        // the visible frame so rapid taps interrupt cleanly.
        UIScrollView *oldScroll = oldPanel.contentView.subviews.firstObject;
        LACapturePresentation(self.menuAnimator,
                              oldScroll ? @[oldPanel, oldScroll] : @[oldPanel]);
        self.menuAnimator = nil;
        panel = oldPanel;
        panel.transform = CGAffineTransformIdentity;
        startFrame = panel.frame;
        for (UIView *v in [panel.contentView.subviews copy])
            [v removeFromSuperview];
    } else {
        panel = LAGlassView(28, NO);
        panel.frame = finalFrame;
        [self.view addSubview:panel];
    }
    self.menuPanel = panel;
    UIView *c = panel.contentView;

    // Peek of the parent card under the bottom edge.
    if (stack.count && ![self.view viewWithTag:991]) {
        UIVisualEffectView *peek = LAGlassView(24, NO);
        peek.frame = CGRectMake(24, bottom - 14, panelW - 16, 28);
        [self.view insertSubview:peek belowSubview:panel];
        peek.tag = 991;
    }

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:c.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                              UIViewAutoresizingFlexibleHeight;
    [c addSubview:scroll];
    // v2.5 row grid, shared by every menu level: checkmark gets
    // its own column (it used to overlap the icon), icons sit
    // centred in a fixed-width column so differing symbol widths
    // never shift the text, text left edge is one line for all
    // rows, header icon/title use the same columns, and the
    // right chevron right edge is common.
    const CGFloat checkX = 12, checkW = 18;
    const CGFloat iconX = 36, iconW = 26;
    const CGFloat textX = 74;
    const CGFloat chevX = panelW - 40; // 24 wide, right edge panelW-16
    CGFloat y = 6;
    if (title) {
        LAFeedbackButton *header = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
        ((LAFeedbackButton *)header).highlightOnly = YES;
        header.frame = CGRectMake(0, y, panelW, 64);
        header.accessibilityLabel = stack.count ? @"返回上一级菜单" : title;
        [header addTarget:self action:@selector(menuHeaderTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        header.tag = 900;
        objc_setAssociatedObject(header, "laStack", stack,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [scroll addSubview:header];
        UIImageView *icon = [[UIImageView alloc] initWithImage:
            LASymbolImage(@"slider.horizontal.3", 19)];
        icon.tintColor = [UIColor labelColor];
        icon.contentMode = UIViewContentModeCenter;
        // Icon, title (+subtitle group) and chevron all share the
        // header's vertical centre (32) — v1.9 fix for the title
        // sitting high next to its icon (figure 3).
        NSString *subtitle = [self menuSubtitleForLevel:level];
        icon.frame = CGRectMake(iconX, 18, iconW, 28);
        [header addSubview:icon];
        UILabel *t = [[UILabel alloc] initWithFrame:
            CGRectMake(textX, subtitle ? 8 : 17, panelW - textX - 44, subtitle ? 26 : 30)];
        t.text = title;
        t.font = [UIFont systemFontOfSize:19 weight:UIFontWeightSemibold];
        t.textColor = [UIColor labelColor];
        [header addSubview:t];
        if (subtitle) {
            UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(textX, 36, panelW - textX - 44, 20)];
            st.text = subtitle;
            st.font = [UIFont systemFontOfSize:15];
            st.textColor = [UIColor secondaryLabelColor];
            [header addSubview:st];
        }
        UIImageView *chev = [[UIImageView alloc] initWithImage:
            LASymbolImage(@"chevron.down", 14)];
        chev.tintColor = [UIColor secondaryLabelColor];
        chev.contentMode = UIViewContentModeCenter;
        chev.frame = CGRectMake(chevX, 20, 24, 24);
        [header addSubview:chev];
        UIView *line = [[UIView alloc] initWithFrame:
            CGRectMake(24, 70, panelW - 48, 0.5)];
        line.backgroundColor = [UIColor separatorColor];
        [scroll addSubview:line];
        y += headerH;
    }
    for (NSDictionary *item in items) {
        if ([item[@"separator"] boolValue]) {
            UIView *line = [[UIView alloc] initWithFrame:
                CGRectMake(24, y + 6, panelW - 48, 0.5)];
            line.backgroundColor = [UIColor separatorColor];
            [scroll addSubview:line];
            y += 13;
        }
        CGFloat thisRowH = [item[@"subtitle"] length] ? 58 : rowH;
        LAFeedbackButton *row = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
        row.highlightOnly = YES;
        row.frame = CGRectMake(0, y, panelW, thisRowH);
        row.accessibilityLabel = item[@"title"];
        objc_setAssociatedObject(row, "laKey", item[@"key"],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(row, "laLevel", level,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(row, "laStack", stack,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [row addTarget:self action:@selector(menuRowTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [scroll addSubview:row];
        if ([item[@"check"] boolValue]) {
            UIImageView *check = [[UIImageView alloc] initWithImage:
                LASymbolImage(@"checkmark", 15)];
            check.tintColor = [UIColor labelColor];
            check.contentMode = UIViewContentModeCenter;
            check.frame = CGRectMake(checkX, (thisRowH - 24) / 2, checkW, 24);
            [row addSubview:check];
        }
        if ([item[@"icon"] length]) {
            UIImageView *icon = [[UIImageView alloc] initWithImage:
                LASymbolImage(item[@"icon"], 18)];
            icon.tintColor = [item[@"key"] isEqualToString:@"albumDelete"]
                ? [UIColor systemRedColor] : [UIColor labelColor];
            icon.contentMode = UIViewContentModeCenter;
            icon.frame = CGRectMake(iconX, (thisRowH - 26) / 2, iconW, 26);
            [row addSubview:icon];
        }
        BOOL hasSub = [item[@"subtitle"] length] > 0;
        UILabel *label = [[UILabel alloc] initWithFrame:
            CGRectMake(textX, hasSub ? 5 : 0, panelW - textX - 44,
                       hasSub ? 25 : thisRowH)];
        label.text = item[@"title"];
        label.font = [UIFont systemFontOfSize:16];
        label.textColor = [item[@"key"] isEqualToString:@"albumDelete"]
            ? [UIColor systemRedColor] : [UIColor labelColor];
        [row addSubview:label];
        if (hasSub) {
            UILabel *st = [[UILabel alloc] initWithFrame:
                CGRectMake(textX, 32, panelW - textX - 44, 20)];
            st.text = item[@"subtitle"];
            st.font = [UIFont systemFontOfSize:14];
            st.textColor = [UIColor secondaryLabelColor];
            [row addSubview:st];
        }
        if ([item[@"chevron"] boolValue]) {
            UIImageView *chev = [[UIImageView alloc] initWithImage:
                LASymbolImage(@"chevron.right", 13)];
            chev.tintColor = [UIColor tertiaryLabelColor];
            chev.contentMode = UIViewContentModeCenter;
            chev.frame = CGRectMake(chevX, (thisRowH - 24) / 2, 24, 24);
            [row addSubview:chev];
        }
        y += thisRowH;
    }
    scroll.contentSize = CGSizeMake(panelW, y + 10);
    // Grow out of the … button like the reference video: the card
    // frame expands up/right from the button with content anchored
    // bottom-left and clipped — no scale transform on the glass
    // (corner radius/refraction stay true, no square-card bug).
    // Submenu levels instead slide/crossfade; switch rows refresh
    // in place (mode 3) with only a height glide if needed.
    if (UIAccessibilityIsReduceMotionEnabled()) {
        panel.frame = finalFrame;
        if (oldPanel && oldPanel != panel) [oldPanel removeFromSuperview];
    } else if (mode == 1 || mode == 2) {
        // Content slides inside the stable glass card; the card
        // only glides its height. Fast, restrained bounce.
        CGFloat dir = mode == 1 ? 1 : -1;
        panel.frame = startFrame;
        scroll.transform = CGAffineTransformMakeTranslation(24 * dir, 0);
        scroll.alpha = 0;
        self.menuAnimator = LAAnimateSpring(0.26, 0.88, 0, ^{
            panel.frame = finalFrame;
            scroll.transform = CGAffineTransformIdentity;
            scroll.alpha = 1;
        }, nil);
    } else if (mode == 3 && oldPanel == panel) {
        panel.frame = startFrame;
        self.menuAnimator = LAAnimateSpring(0.22, 0.92, 0, ^{
            panel.frame = finalFrame;
        }, nil);
    } else {
        // Liquid-glass morph (benchmark video): the same glass
        // starts exactly as the … circle (trigger hidden) and
        // springs into the card — frame + corner radius together,
        // tall-oval mid-state, content clipped-revealed anchored
        // bottom-left, rows fading in staggered. No transform
        // scale on glass (easeout skill: spring for growth,
        // large-surface bounce ~0.14).
        scroll.autoresizingMask = UIViewAutoresizingNone;
        scroll.frame = CGRectMake(0, 48 - finalFrame.size.height,
                                  panelW, finalFrame.size.height);
        panel.clipsToBounds = YES;
        CGRect anchor = CGRectIsEmpty(self.menuAnchorRect)
            ? CGRectMake(16, bottom - 48, 48, 48) : self.menuAnchorRect;
        panel.frame = anchor;
        panel.layer.cornerRadius = 24;
        [panel layoutIfNeeded];
        NSArray<UIView *> *rows = scroll.subviews;
        for (UIView *row in rows) row.alpha = 0;
        LAMorphCornerRadius(panel, 24, 90, 28, 0.34);
        self.menuAnimator = LAAnimateSpring(0.34, 0.84, 0.3, ^{
            panel.frame = finalFrame;
            scroll.frame = CGRectMake(0, 0, panelW, finalFrame.size.height);
        }, ^(BOOL done) {
            (void)done;
            panel.clipsToBounds = NO;
            for (UIView *row in rows) row.alpha = 1;
        });
        [rows enumerateObjectsUsingBlock:^(UIView *row, NSUInteger i, BOOL *stop) {
            [UIView animateWithDuration:0.18
                                  delay:0.06 + i * 0.025
                                options:UIViewAnimationOptionCurveEaseOut |
                                        UIViewAnimationOptionAllowUserInteraction
                             animations:^{ row.alpha = 1; }
                             completion:nil];
        }];
    }
    // Peek is glass: never animate its alpha (refraction
    // re-render); it simply appears under the card.
}
- (void)menuHeaderTapped:(UIButton *)sender {
    NSArray *stack = objc_getAssociatedObject(sender, "laStack");
    if (!stack.count) { [self dismissMoreMenu]; return; }
    if (stack.count == 1) [[self.view viewWithTag:991] removeFromSuperview];
    self.menuMode = 2;
    [self showMenuLevel:stack.lastObject
                  stack:[stack subarrayWithRange:NSMakeRange(0, stack.count - 1)]];
}

- (void)applyViewSettingChange {
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    self.columns = settings.columns;
    self.sortKey = settings.sortKey;
    [self applyGridSpacing];
    [self syncLayoutAspects];
    [self.collection reloadData];
    [self.collection.collectionViewLayout invalidateLayout];
}

- (void)menuRowTapped:(UIButton *)sender {
    NSString *key = objc_getAssociatedObject(sender, "laKey");
    NSString *level = objc_getAssociatedObject(sender, "laLevel");
    NSArray *stack = objc_getAssociatedObject(sender, "laStack") ?: @[];
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    // Submenu navigation keeps the menu open (stacked cards).
    NSArray *submenus = @[@"layoutStyle", @"thumbSize",
                          @"thumbInfo", @"sort", @"add"];
    if ([submenus containsObject:key]) {
        self.menuMode = 1;
        [self showMenuLevel:key stack:[stack arrayByAddingObject:level]];
        return;
    }
    // Toggle / choice rows refresh the current card in place.
    BOOL stayOpen = NO;
    if ([key hasPrefix:@"layout:"]) {
        settings.layoutStyle = [[key substringFromIndex:7] integerValue];
        stayOpen = YES;
    } else if ([key hasPrefix:@"size:"]) {
        NSInteger size = [[key substringFromIndex:5] integerValue];
        NSInteger cols;
        switch (size) {
            case 0: // 适应屏幕： ~110pt target width
                cols = MAX(2, MIN(6, (NSInteger)llround(
                    self.view.bounds.size.width / 110.0)));
                break;
            case 1: cols = 1; break;
            case 2: cols = 2; break;
            case 3: cols = 3; break;
            case 5: cols = 5; break;
            case 6: cols = 6; break;
            case 7: cols = 8; break;
            default: cols = 4; break;
        }
        self.applyingLocalChange = YES;
        settings.columns = cols;      // syncs档位 (fit may differ)
        settings.thumbSize = size;    // keep the chosen档位 label
        self.applyingLocalChange = NO;
        stayOpen = YES;
    } else if ([key hasPrefix:@"info:"]) {
        settings.thumbInfo = [[key substringFromIndex:5] integerValue];
        stayOpen = YES;
    } else if ([key hasPrefix:@"sort:"]) {
        self.sortKey = [key substringFromIndex:5];
        self.applyingLocalChange = YES;
        settings.sortKey = self.sortKey;
        self.applyingLocalChange = NO;
        stayOpen = YES; // reloadGrid deferred with apply below
    } else if ([key isEqualToString:@"squareView"]) {
        settings.squareView = !settings.squareView;
        stayOpen = YES;
    } else if ([key isEqualToString:@"favFilter"]) {
        self.favFilter = !self.favFilter;
        if (self.selecting) [self setSelecting:NO];
        [self refreshTopBar];
        stayOpen = YES; // reloadGrid deferred with apply below
    } else if ([key isEqualToString:@"badgeFavorite"]) {
        settings.badgeFavorite = !settings.badgeFavorite;
        stayOpen = YES;
    }
    if (stayOpen) {
        LAHapticSelection();
        self.menuMode = 3; // refresh checkmarks in place first
        [self showMenuLevel:level stack:stack];
        // Full grid reload/layout behind the menu blocked the
        // switch animation (v2.11): coalesce and apply after
        // the card settles, or immediately on dismiss.
        self.menuApplyPending = YES;
        NSUInteger gen = ++self.menuApplyGen;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                       (int64_t)(0.32 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (weakSelf.menuApplyPending && weakSelf.menuApplyGen == gen) {
                weakSelf.menuApplyPending = NO;
                [weakSelf reloadGrid];
                [weakSelf applyViewSettingChange];
            }
        });
        return;
    }
    [self dismissMoreMenu];
    [[self.view viewWithTag:991] removeFromSuperview];
    if ([key isEqualToString:@"refresh"]) {
        [[LAStore sharedStore] reload];
        [self reloadAll];
        LAShowToast(self.view, @"已刷新");
    } else if ([key isEqualToString:@"slideshow"]) {
        [self startSlideshow];
    } else if ([key isEqualToString:@"duplicates"]) {
        [self findDuplicates];
    } else if ([key isEqualToString:@"addPhotos"]) {
        [self importFromPhotos];
    } else if ([key isEqualToString:@"addFiles"]) {
        [self importFromFiles];
    } else if ([key isEqualToString:@"camera"]) {
        [self importFromCamera];
    } else if ([key isEqualToString:@"paste"]) {
        [self importFromClipboard];
    } else if ([key isEqualToString:@"newAlbum"]) {
        [self createAlbumFlow];
    } else if ([key isEqualToString:@"settings"]) {
        [self settingsTapped];
    } else if ([key hasPrefix:@"album"]) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        if (!album) return;
        NSDictionary *row = [self rowForAlbum:album indent:NO];
        if ([key isEqualToString:@"albumRename"]) [self renameRow:row];
        else if ([key isEqualToString:@"albumPin"]) {
            [[LAStore sharedStore] setAlbumID:row[@"id"]
                                       pinned:![album[@"pinned"] boolValue]];
            LAShowToast(self.view, [album[@"pinned"] boolValue]
                        ? @"已取消固定" : @"已固定相册");
        }
        else if ([key isEqualToString:@"albumFolder"]) [self moveAlbumToFolder:row];
        else if ([key isEqualToString:@"albumDelete"]) [self deleteAlbumRow:row];
    }
}

- (void)startSlideshow {
    if (!self.items.count) {
        LAShowToast(self.view, @"当前相册没有可播放的内容");
        return;
    }
    LASlideshowViewController *show =
        [[LASlideshowViewController alloc] initWithItems:self.items];
    [self presentViewController:show animated:YES completion:nil];
}

- (void)findDuplicates {
    LAStore *store = [LAStore sharedStore];
    // Whole visible library: private items only when that space is
    // unlocked, trash excluded.
    NSMutableArray *candidates = [NSMutableArray array];
    for (NSDictionary *item in store.items) {
        if ([item[@"deletedAt"] doubleValue] > 0) continue;
        NSString *albumID = item[@"albumId"];
        if (albumID.length) {
            NSDictionary *album = [store albumWithID:albumID];
            if ([album[@"private"] boolValue]) {
                NSString *space = album[@"space"] ?: @"real";
                BOOL visible = (self.unlockMode == LAUnlockReal &&
                                [space isEqualToString:@"real"]) ||
                               (self.unlockMode == LAUnlockDecoy &&
                                [space isEqualToString:@"decoy"]);
                if (!visible) continue;
            }
        }
        [candidates addObject:item];
    }
    UIAlertController *progress = [UIAlertController
        alertControllerWithTitle:@"正在查找重复照片"
                         message:@"按文件大小和内容哈希比对…"
                  preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:progress animated:YES completion:nil];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary<NSNumber *, NSMutableArray *> *bySize =
            [NSMutableDictionary dictionary];
        for (NSDictionary *item in candidates) {
            NSNumber *size = item[@"fileSize"] ?: @0;
            if (!bySize[size]) bySize[size] = [NSMutableArray array];
            [bySize[size] addObject:item];
        }
        NSMutableDictionary<NSString *, NSMutableArray *> *byHash =
            [NSMutableDictionary dictionary];
        for (NSNumber *size in bySize) {
            if (bySize[size].count < 2) continue;
            for (NSDictionary *item in bySize[size]) {
                NSString *hash = [store contentHashForItem:item];
                if (!hash) continue;
                if (!byHash[hash]) byHash[hash] = [NSMutableArray array];
                [byHash[hash] addObject:item];
            }
        }
        NSMutableArray *groups = [NSMutableArray array];
        for (NSString *hash in byHash) {
            if (byHash[hash].count < 2) continue;
            NSArray *sorted = [byHash[hash] sortedArrayUsingComparator:
                ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    return [@([a[@"importedAt"] doubleValue])
                        compare:@([b[@"importedAt"] doubleValue])];
                }];
            [groups addObject:sorted];
        }
        [groups sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
            return [@(b.count) compare:@(a.count)];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            [progress dismissViewControllerAnimated:YES completion:^{
                if (!groups.count) {
                    UIAlertController *none = [UIAlertController
                        alertControllerWithTitle:@"没有重复照片"
                                         message:@"本地图库里没有内容完全相同的文件。"
                                  preferredStyle:UIAlertControllerStyleAlert];
                    [none addAction:[UIAlertAction actionWithTitle:@"好"
                        style:UIAlertActionStyleDefault handler:nil]];
                    [weakSelf presentViewController:none animated:YES completion:nil];
                    return;
                }
                LADuplicatesViewController *vc =
                    [[LADuplicatesViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
                vc.groups = groups;
                vc.onDelete = ^(NSArray<NSString *> *ids) {
                    [[LAStore sharedStore] trashItemIDs:ids];
                    LAShowToast(weakSelf.view,
                        [NSString stringWithFormat:@"%lu 项已移到最近删除",
                         (unsigned long)ids.count]);
                };
                UINavigationController *nav = [[UINavigationController alloc]
                    initWithRootViewController:vc];
                LAConfigureSheet(nav);
                [weakSelf presentViewController:nav animated:YES completion:nil];
            }];
        });
    });
}

- (void)importFromCamera {
    if (![UIImagePickerController isSourceTypeAvailable:
            UIImagePickerControllerSourceTypeCamera]) {
        LAShowToast(self.view, @"这台设备没有可用相机");
        return;
    }
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypeCamera;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)imagePickerController:(UIImagePickerController *)picker
    didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *image = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!image) return;
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.95);
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"相机-%@.jpg",
                      [f stringFromDate:[NSDate date]]];
    NSString *itemID = [[LAStore sharedStore] importImageData:jpeg
                                                      albumID:[self importTargetAlbumID]
                                                 originalName:name];
    LAShowToast(self.view, itemID ? @"已存入本地图库" : @"存入失败");
    if (itemID) [self afterImport];
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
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
        if (item) {
            [urls addObject:[store fileURLForItem:item]];
            NSURL *paired = [store pairedVideoURLForItem:item];
            if (paired) [urls addObject:paired];
        }
    }
    if (!urls.count) return;
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:urls applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.selectBar;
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
    LAConfigureSheet(nav);
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)deleteTapped {
    BOOL trash = [self.scope[@"type"] isEqualToString:@"trash"];
    // Settings 一般·删除前确认 off: straight to 最近删除 (still
    // recoverable). Permanent delete always confirms.
    if (!trash && ![LAAppSettings sharedSettings].confirmDelete) {
        [[LAStore sharedStore] trashItemIDs:[self selectedArray]];
        [self setSelecting:NO];
        LAShowToast(self.view, @"已移到最近删除");
        return;
    }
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
    alert.popoverPresentationController.sourceView = self.selectBar;
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Sidebar

- (void)buildSidebar {
    self.dimView = [[UIView alloc] init];
    self.dimView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
    self.dimView.alpha = 0;
    self.dimView.hidden = YES;
    [self.dimView addGestureRecognizer:
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closeSidebar)]];
    [self.view addSubview:self.dimView];

    // Floating Liquid Glass panel (regular variant: text-heavy
    // sidebar, materials.md). 5.3B card params: corner radius 32
    // continuous, 0.6pt white 28% border. Material stays native
    // UIGlassEffect (real refraction on iOS 27, more transparent
    // than the doc's ultraThinMaterial + 42% white overlay, which
    // would flatten the glass); ultraThinMaterial is the fallback
    // inside LAGlassView for older systems.
    self.sidebar = LAGlassView(32, NO);
    self.sidebar.layer.borderWidth = 0.6;
    self.sidebar.layer.borderColor =
        [UIColor colorWithWhite:1 alpha:0.28].CGColor;
    [self.view addSubview:self.sidebar];
    UIView *panel = self.sidebar.contentView;

    // Top capsule (v2.0): ONE glass layer only. There is a single
    // local-library entry, so no segmented selected pill inside an
    // outer frame (the double-ring look in figure 1); icon + label
    // sit centred in the one capsule, 48pt tall like figure 2.
    self.segmentCapsule = LAGlassView(24, YES);
    [panel addSubview:self.segmentCapsule];
    UIImageView *segIcon = [[UIImageView alloc]
        initWithImage:LASymbolImage(@"photo.on.rectangle.angled", 16)];
    segIcon.tag = 41;
    segIcon.tintColor = [UIColor systemBlueColor];
    segIcon.contentMode = UIViewContentModeCenter;
    [((UIVisualEffectView *)self.segmentCapsule).contentView addSubview:segIcon];
    UILabel *segLabel = [[UILabel alloc] init];
    segLabel.tag = 42;
    segLabel.text = @"本地图库";
    segLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    segLabel.adjustsFontForContentSizeCategory = YES;
    segLabel.textColor = [UIColor labelColor];
    [((UIVisualEffectView *)self.segmentCapsule).contentView addSubview:segLabel];

    self.sidebarTable = [[UITableView alloc] initWithFrame:CGRectZero
                                                     style:UITableViewStylePlain];
    self.sidebarTable.dataSource = self;
    self.sidebarTable.delegate = self;
    self.sidebarTable.rowHeight = 44;
    self.sidebarTable.estimatedRowHeight = 44;
    self.sidebarTable.estimatedSectionHeaderHeight = 44;
    self.sidebarTable.sectionHeaderHeight = 44;
    // 5.3B: list background fully transparent so the glass and
    // the grid behind it show through (cells/headers clear too).
    self.sidebarTable.backgroundColor = [UIColor clearColor];
    self.sidebarTable.backgroundView = nil;
    self.sidebarTable.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.sidebarTable.showsVerticalScrollIndicator = NO;
    [self.sidebarTable registerClass:[LASidebarCell class]
              forCellReuseIdentifier:@"side"];
    [panel addSubview:self.sidebarTable];

    // Bottom row: round gear (settings) only — the … + ＋ capsule
    // was removed per user (v2.3); create flows live in the
    // section … menus, lock in the private section menu.
    UIVisualEffectView *gearFill = LAGlassView(22, YES);
    gearFill.tag = 43;
    [panel addSubview:gearFill];
    UIButton *gear = LAIconButtonSized(@"gearshape", [UIColor labelColor], 20);
    LAIconButtonSetLabel(gear, @"设置");
    gear.tag = 36;
    gear.frame = CGRectMake(0, 0, 44, 44);
    [gear addTarget:self action:@selector(settingsTapped)
   forControlEvents:UIControlEventTouchUpInside];
    [gearFill.contentView addSubview:gear];

    // Edge + global horizontal swipe drives the floating panel
    // with the finger (damped overshoot); tap outside closes.
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(sidebarPanned:)];
    pan.delegate = self;
    [self.view addGestureRecognizer:pan];
    UIScreenEdgePanGestureRecognizer *edge =
        [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self
                                                          action:@selector(sidebarPanned:)];
    edge.edges = UIRectEdgeLeft;
    edge.delegate = self;
    [self.view addGestureRecognizer:edge];

    // Triple-tap the sidebar toggles the private section (doc
    // 4.6): hide it for discretion, triple-tap again to bring it
    // back. Touches still reach the rows underneath.
    UITapGestureRecognizer *tripleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(sidebarTripleTapped)];
    tripleTap.numberOfTapsRequired = 3;
    tripleTap.cancelsTouchesInView = NO;
    [panel addGestureRecognizer:tripleTap];
}
- (void)sidebarTripleTapped {
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    settings.showPrivateSection = !settings.showPrivateSection;
    [self rebuildSidebar];
    [self.sidebarTable reloadData];
    LAShowToast(self.view, settings.showPrivateSection
        ? @"私密相册分区已显示" : @"私密相册分区已隐藏（三击侧边栏恢复）");
}

- (void)layoutSidebar {
    CGRect b = self.sidebar.bounds;
    UIView *panel = self.sidebar.contentView;
    self.segmentCapsule.frame = CGRectMake(16, 14, b.size.width - 32, 44);
    // Icon + label centred as one group inside the single capsule.
    UILabel *segLabel = (UILabel *)[self.segmentCapsule viewWithTag:42];
    CGFloat labelW = [segLabel.text sizeWithAttributes:
        @{NSFontAttributeName: segLabel.font}].width;
    CGFloat groupW = 28 + 8 + labelW;
    CGFloat groupX = (self.segmentCapsule.bounds.size.width - groupW) / 2;
    [self.segmentCapsule viewWithTag:41].frame = CGRectMake(groupX, 8, 28, 28);
    segLabel.frame = CGRectMake(groupX + 36, 0, labelW + 4, 44);

    CGFloat bottomH = 72;
    self.sidebarTable.frame = CGRectMake(8, 70, b.size.width - 16,
                                         b.size.height - 70 - bottomH);
    UIView *gearFill = [panel viewWithTag:43];
    gearFill.frame = CGRectMake(16, b.size.height - 60, 44, 44);
}

- (void)setSidebarProgress:(CGFloat)progress animated:(BOOL)animated {
    [self setSidebarProgress:progress animated:animated velocity:0];
}
- (void)setSidebarProgress:(CGFloat)progress animated:(BOOL)animated
                  velocity:(CGFloat)velocityX {
    CGFloat prevProgress = _sidebarProgress;
    _sidebarProgress = progress;
    self.dimView.hidden = progress <= 0;
    // Invalidate layout BEFORE animating: viewDidLayoutSubviews
    // derives the panel frame from progress, and layoutIfNeeded
    // with no pending layout changes nothing (the v1.2 bug that
    // left the drawer stuck at a partial offset).
    [self.view setNeedsLayout];
    if (!animated) {
        [self.view layoutIfNeeded];
        return;
    }
    if (UIAccessibilityIsReduceMotionEnabled()) {
        self.sidebar.alpha = progress > 0 ? 0 : 1;
        [self.view layoutIfNeeded];
        LAAnimateSpring(0.2, 1.0, 0, ^{
            self.dimView.alpha = progress;
            self.sidebar.alpha = 1;
        }, ^(BOOL done) {
            (void)done;
            self.dimView.hidden = progress <= 0;
        });
        return;
    }
    CGFloat sideW = self.view.bounds.size.width * 0.65;
    // Real release velocity, signed toward the target (negative
    // when flicked away first — fluid reversal, no velocity cliff).
    CGFloat dir = progress >= prevProgress ? 1 : -1;
    CGFloat springVelocity = velocityX == 0 ? 0.2
        : MIN(MAX(dir * velocityX / MAX(sideW, 1), -3.0), 3.0);
    self.sidebarAnimator = LAAnimateSpring(0.42, 0.86, springVelocity,
        ^{ [self.view layoutIfNeeded]; },
        ^(BOOL done) { (void)done; self.dimView.hidden = self.sidebarProgress <= 0; });
}
- (void)openSidebar {
    self.sidebarOpen = YES;
    [self rebuildSidebar];
    [self.sidebarTable reloadData];
    [self setSidebarProgress:1 animated:YES];
}
- (void)closeSidebar {
    self.sidebarOpen = NO;
    [self setSidebarProgress:0 animated:YES];
}

#pragma mark Sidebar pan

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)other {
    // Press-progress preview rides along with scroll/long-press.
    if ([gesture isKindOfClass:[UILongPressGestureRecognizer class]] &&
        [(UILongPressGestureRecognizer *)gesture minimumPressDuration] < 0.1)
        return YES;
    if ([other isKindOfClass:[UILongPressGestureRecognizer class]] &&
        [(UILongPressGestureRecognizer *)other minimumPressDuration] < 0.1)
        return YES;
    return NO;
}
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

- (void)sidebarPanned:(UIPanGestureRecognizer *)pan {
    CGFloat sideW = self.view.bounds.size.width * 0.65;
    if (sideW <= 0) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        // Re-grab mid-flight: capture the panel's presentation
        // frame and continue from the visible progress, no jump.
        if (self.sidebarAnimator &&
            self.sidebarAnimator.state == UIViewAnimatingStateActive) {
            CALayer *p = self.sidebar.layer.presentationLayer;
            if (p) {
                CGFloat travel = sideW + 8;
                _sidebarProgress = 1.0 - (8 - p.frame.origin.x) / travel;
            }
            LACapturePresentation(self.sidebarAnimator, @[self.sidebar]);
            self.sidebarAnimator = nil;
            [self.view setNeedsLayout];
            [self.view layoutIfNeeded];
        }
        self.panStartProgress = self.sidebarProgress;
        if (self.sidebarProgress <= 0) {
            [self rebuildSidebar];
            [self.sidebarTable reloadData];
        }
        self.dimView.hidden = NO;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        // 1:1 finger follow (travel = sideW+8, no +40 lag);
        // overshoot past either end rubber-bands (0.55 formula).
        CGFloat travel = sideW + 8;
        CGFloat raw = self.panStartProgress +
                      [pan translationInView:self.view].x / travel;
        CGFloat progress = raw;
        if (raw > 1)
            progress = 1 + LARubberband((raw - 1) * travel, travel) / travel;
        else if (raw < 0)
            progress = LARubberband(raw * travel, travel) / travel;
        _sidebarProgress = progress;
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat vx = [pan velocityInView:self.view].x;
        // Snap target from momentum projection, not release point.
        CGFloat projected = LAProjectedValue(self.sidebarProgress,
                                             vx / (sideW + 8));
        BOOL open = pan.state == UIGestureRecognizerStateEnded &&
                    projected > 0.5;
        self.sidebarOpen = open;
        [self setSidebarProgress:open ? 1 : 0 animated:YES velocity:vx];
    }
}

- (NSDictionary *)rowForAlbum:(NSDictionary *)album indent:(BOOL)indent {
    return @{@"kind": @"album", @"id": album[@"id"], @"name": album[@"name"],
             @"private": album[@"private"] ?: @NO, @"indent": @(indent)};
}

- (NSArray<NSDictionary *> *)rowsForAlbums:(NSArray<NSDictionary *> *)albums
                                   folders:(NSArray<NSDictionary *> *)folders {
    NSMutableArray *rows = [NSMutableArray array];
    if (![LAAppSettings sharedSettings].showFolders) {
        // Settings 侧边栏·显示文件夹 off: folder rows disappear and
        // their albums surface at top level, nothing unreachable.
        for (NSDictionary *album in albums)
            [rows addObject:[self rowForAlbum:album indent:NO]];
        return rows;
    }
    for (NSDictionary *folder in folders) {
        [rows addObject:@{@"kind": @"folder", @"id": folder[@"id"],
                          @"name": folder[@"name"],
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
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    NSMutableArray *libraryRows = [NSMutableArray arrayWithArray:@[
        @{@"kind": @"scope", @"scopeType": @"all", @"name": @"所有照片",
          @"symbol": @"photo.on.rectangle"},
        // v2.0: 未分类/收藏夹 rows removed from the sidebar only.
        // Uncategorized data, share-import landing and album-delete
        // fallback are unchanged (visible under 所有照片; picker
        // still offers 未分类); favorite hearts stay in the viewer.
    ]];
    if (settings.showTrash) {
        // Settings 资料库·显示最近删除 off hides the entry only;
        // trashed data is retained.
        [libraryRows addObject:@{@"kind": @"scope", @"scopeType": @"trash",
                                 @"name": @"最近删除", @"symbol": @"trash"}];
    }
    [sections addObject:@{@"title": @"本地图库", @"key": @"library",
                          @"rows": libraryRows}];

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

    if (settings.showLocalSection) {
        [sections addObject:@{@"title": @"本地相册", @"key": @"local",
                              @"rows": [self rowsForAlbums:normalAlbums
                                                   folders:normalFolders]}];
    }

    if (!settings.showPrivateSection) {
        // Hidden (settings or triple-tap): no private entry at all.
    } else if (self.unlockMode == LAUnlockLocked) {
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
    return 44;
}
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    NSDictionary *sec = self.sidebarSections[section];
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [UIColor clearColor];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 6, 160, 32)];
    title.text = sec[@"title"];
    title.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    title.adjustsFontForContentSizeCategory = YES;
    title.textColor = [UIColor secondaryLabelColor];
    [header addSubview:title];

    CGFloat w = tableView.bounds.size.width;
    BOOL collapsed = [self.collapsedSections containsObject:sec[@"key"]];
    // Whole title row left of the … button toggles collapse
    // (v2.2: chevron-only was too small a target). Added first
    // so …/lock/chevron stay on top and independent.
    BOOL isPrivate = [sec[@"key"] isEqualToString:@"private"];
    UIButton *rowTap = [[UIButton alloc] initWithFrame:
        CGRectMake(0, 0, w - (isPrivate ? 132 : 95), 44)];
    rowTap.tag = section;
    rowTap.accessibilityLabel = collapsed ? @"展开分区" : @"折叠分区";
    [rowTap addTarget:self action:@selector(sectionCollapseTapped:)
     forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:rowTap];
    UIButton *chev = LAIconButtonSized(@"chevron.right",
                                  [UIColor secondaryLabelColor], 11);
    LAIconButtonSetLabel(chev, collapsed ? @"展开" : @"折叠");
    chev.transform = collapsed ? CGAffineTransformIdentity
        : CGAffineTransformMakeRotation(M_PI_2);
    chev.tag = 1000 + section;
    chev.frame = CGRectMake(w - 48, 2, 44, 44);
    [chev addTarget:self action:@selector(sectionCollapseTapped:)
   forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:chev];

    // Circular … button: native liquid glass (v1.9 figure 2).
    UIVisualEffectView *dotFill = LAGlassView(11, YES);
    dotFill.frame = CGRectMake(w - 84, 11, 22, 22);
    dotFill.userInteractionEnabled = NO;
    [header addSubview:dotFill];
    // Menu button sits in the header itself, NOT inside the
    // glass contentView: the system menu morphs from the button
    // and the glass container's clipping/transform stretched it
    // into a square overflowing card (v2.1 recording).
    UIButton *dots = LAIconButtonSized(@"ellipsis", [UIColor labelColor], 11);
    LAIconButtonSetLabel(dots, @"分区菜单");
    // Frame == the 22pt glass circle (hit area via hitSlop):
    // a 44pt transparent frame made the system menu morph from
    // an oversized square and left a square ring (v2.2).
    dots.frame = CGRectMake(w - 84, 11, 22, 22);
    ((LAFeedbackButton *)dots).hitSlop = 11;
    dots.tag = 2000 + section;
    [dots addTarget:self action:@selector(sectionDotsTapped:)
   forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:dots];

    if ([sec[@"key"] isEqualToString:@"private"]) {
        BOOL locked = self.unlockMode == LAUnlockLocked;
        UIButton *lock = LAIconButtonSized(locked ? @"lock.fill" : @"lock.open.fill",
                                      [UIColor systemRedColor], 15);
        LAIconButtonSetLabel(lock, locked ? @"解锁私密相册" : @"锁定私密相册");
        lock.frame = CGRectMake(w - 130, 2, 44, 44);
        [lock addTarget:self action:@selector(lockButtonTapped)
       forControlEvents:UIControlEventTouchUpInside];
        [header addSubview:lock];
    }
    return header;
}
- (void)sectionCollapseTapped:(UIButton *)sender {
    NSInteger section = sender.tag >= 1000 ? sender.tag - 1000 : sender.tag;
    if (section < 0 || section >= (NSInteger)self.sidebarSections.count) return;
    NSDictionary *sec = self.sidebarSections[section];
    BOOL collapsing = ![self.collapsedSections containsObject:sec[@"key"]];
    NSUInteger rowCount = [sec[@"rows"] count];
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSUInteger i = 0; i < rowCount; i++)
        [paths addObject:[NSIndexPath indexPathForRow:i inSection:section]];
    if (collapsing) [self.collapsedSections addObject:sec[@"key"]];
    else [self.collapsedSections removeObject:sec[@"key"]];
    // Chevron rotates immediately, not after the row animation.
    UIView *header = sender.superview;
    UIButton *chev = (UIButton *)[header viewWithTag:1000 + section];
    LAAnimateSpring(0.32, 0.9, 0, ^{
        chev.transform = collapsing ? CGAffineTransformIdentity
            : CGAffineTransformMakeRotation(M_PI_2);
    }, nil);
    // Incremental insert/delete only (no reloadSections full
    // re-layout over the glass panel). Rapid repeat taps skip
    // animation instead of queueing behind the running one, so
    // continuous toggling stays under the finger (v2.2).
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL rapid = (now - self.lastCollapseToggle) < 0.38;
    self.lastCollapseToggle = now;
    void (^apply)(void) = ^{
        [self.sidebarTable beginUpdates];
        if (collapsing)
            [self.sidebarTable deleteRowsAtIndexPaths:paths
                withRowAnimation:UITableViewRowAnimationAutomatic];
        else
            [self.sidebarTable insertRowsAtIndexPaths:paths
                withRowAnimation:UITableViewRowAnimationAutomatic];
        [self.sidebarTable endUpdates];
    };
    if (rapid || UIAccessibilityIsReduceMotionEnabled())
        [UIView performWithoutAnimation:apply];
    else
        apply();
}
- (void)sectionDotsTapped:(UIButton *)sender {
    NSInteger section = sender.tag - 2000;
    if (section < 0 || section >= (NSInteger)self.sidebarSections.count) return;
    NSString *key = self.sidebarSections[section][@"key"];
    __weak typeof(self) weakSelf = self;
    NSArray *items;
    if ([key isEqualToString:@"private"]) {
        BOOL locked = self.unlockMode == LAUnlockLocked;
        items = @[
            @{@"title": locked ? @"解锁私密相册" : @"锁定私密相册",
              @"icon": locked ? @"lock.open.fill" : @"lock.fill",
              @"handler": ^{ [weakSelf lockButtonTapped]; }},
            @{@"title": @"新建私密相册", @"icon": @"lock.rectangle.stack",
              @"handler": ^{ [weakSelf createPrivateAlbumFlow]; }},
        ];
        if (!locked) {
            items = [items arrayByAddingObject:
                @{@"title": @"新建私密文件夹", @"icon": @"folder",
                  @"handler": ^{ [weakSelf createPrivateFolderFlow]; }}];
        }
    } else {
        items = @[
            @{@"title": @"新建相册", @"icon": @"folder.badge.plus",
              @"handler": ^{ [weakSelf createAlbumFlow]; }},
            @{@"title": @"新建文件夹", @"icon": @"folder",
              @"handler": ^{ [weakSelf createFolderFlow]; }},
        ];
    }
    LAPresentAnchoredMenu(sender, self, items);
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    LASidebarCell *cell = [tableView dequeueReusableCellWithIdentifier:@"side"
                                                          forIndexPath:indexPath];
    NSDictionary *row = self.sidebarSections[indexPath.section][@"rows"][indexPath.row];
    LAStore *store = [LAStore sharedStore];
    NSString *kind = row[@"kind"];
    cell.indentRow = [row[@"indent"] boolValue];
    cell.rowSelected = NO;
    cell.chevView.hidden = YES;
    cell.countLabel.hidden = NO;
    cell.iconView.backgroundColor = [UIColor clearColor];
    cell.nameLabel.text = row[@"name"];

    if ([kind isEqualToString:@"scope"]) {
        cell.iconView.image = LASymbolImage(row[@"symbol"], 15);
        cell.iconView.tintColor = [UIColor systemBlueColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        NSUInteger n = [[store itemsForScope:@{@"type": row[@"scopeType"]}
                                      search:nil sort:@"dateDesc"] count];
        cell.countLabel.text = LAFormatCount(n);
        cell.rowSelected = [self.scope[@"type"] isEqualToString:row[@"scopeType"]];
    } else if ([kind isEqualToString:@"lockedPrivate"]) {
        cell.iconView.image = LASymbolImage(@"lock.fill", 13);
        cell.iconView.tintColor = [UIColor systemRedColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        cell.countLabel.hidden = YES;
    } else if ([kind isEqualToString:@"folder"]) {
        BOOL expanded = [self.expandedFolders containsObject:row[@"id"]];
        cell.iconView.image = LASymbolImage(expanded ? @"folder.fill" : @"folder", 15);
        cell.iconView.tintColor = [UIColor systemBlueColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        cell.countLabel.hidden = YES;
        cell.chevView.hidden = NO;
        cell.chevView.image = LASymbolImage(@"chevron.right", 11);
        cell.chevView.transform = expanded
            ? CGAffineTransformMakeRotation(M_PI_2)
            : CGAffineTransformIdentity;
    } else { // album
        BOOL priv = [row[@"private"] boolValue];
        cell.countLabel.text = LAFormatCount([store countForAlbumID:row[@"id"]]);
        NSDictionary *cover = [store coverItemForAlbumID:row[@"id"]];
        UIImage *thumb = cover ? [store thumbnailForItem:cover] : nil;
        if (thumb) {
            cell.iconView.image = LAResizedImage(thumb, CGSizeMake(64, 64));
            cell.iconView.contentMode = UIViewContentModeScaleAspectFill;
        } else {
            cell.iconView.image = LASymbolImage(priv ? @"lock.fill" : @"folder", priv ? 13 : 15);
            cell.iconView.tintColor = priv ? [UIColor systemRedColor]
                                           : [UIColor systemBlueColor];
            cell.iconView.contentMode = UIViewContentModeCenter;
        }
        cell.rowSelected = [self.scope[@"type"] isEqualToString:@"album"] &&
            [self.scope[@"albumId"] isEqualToString:row[@"id"]];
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
        BOOL expanding = ![self.expandedFolders containsObject:row[@"id"]];
        if (expanding) [self.expandedFolders addObject:row[@"id"]];
        else [self.expandedFolders removeObject:row[@"id"]];
        LASidebarCell *cell = (LASidebarCell *)
            [tableView cellForRowAtIndexPath:indexPath];
        if ([cell isKindOfClass:[LASidebarCell class]] &&
            !UIAccessibilityIsReduceMotionEnabled()) {
            LAAnimateSpring(0.32, 0.9, 0, ^{
                cell.chevView.transform = expanding
                    ? CGAffineTransformMakeRotation(M_PI_2)
                    : CGAffineTransformIdentity;
            }, nil);
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakSelf rebuildSidebar];
                [weakSelf.sidebarTable reloadData];
            });
        } else {
            [self rebuildSidebar];
            [self.sidebarTable reloadData];
        }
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

// Direct create flows: a menu item that already names the type
// goes straight to the name prompt, never a second type picker
// (v2.3).
- (void)createAlbumFlow {
    __weak typeof(self) weakSelf = self;
    [self promptNameWithTitle:@"新建相册" placeholder:@"相册名称" initial:nil
                   completion:^(NSString *name) {
        NSString *albumID = [[LAStore sharedStore] createAlbumWithName:name
                                                               private:NO space:@"real"
                                                              folderID:nil];
        [weakSelf switchToScope:@{@"type": @"album", @"albumId": albumID}];
        [weakSelf closeSidebar];
    }];
}
- (void)createFolderFlow {
    [self promptNameWithTitle:@"新建文件夹" placeholder:@"文件夹名称" initial:nil
                   completion:^(NSString *name) {
        [[LAStore sharedStore] createFolderWithName:name private:NO space:@"real"];
    }];
}
- (void)createPrivateFolderFlow {
    NSString *space = self.unlockMode == LAUnlockDecoy ? @"decoy" : @"real";
    [self promptNameWithTitle:@"新建私密文件夹" placeholder:@"文件夹名称" initial:nil
                   completion:^(NSString *name) {
        [[LAStore sharedStore] createFolderWithName:name private:YES space:space];
    }];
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
        NSString *suggested = provider.suggestedName;
        // Live Photo: load the PHLivePhoto object so the paired
        // .mov comes along (plain file representation drops it).
        if ([provider canLoadObjectOfClass:[PHLivePhoto class]]) {
            dispatch_group_enter(group);
            [provider loadObjectOfClass:[PHLivePhoto class]
                      completionHandler:^(id<NSItemProviderReading> obj, NSError *err) {
                if ([obj isKindOfClass:[PHLivePhoto class]]) {
                    [[LAStore sharedStore] importLivePhoto:(PHLivePhoto *)obj
                        albumID:albumID originalName:suggested
                        completion:^(NSString *itemID) {
                            if (itemID) @synchronized (weakSelf) { imported++; }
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
            typeID = UTTypeGIF.identifier; // keep animated data
        } else if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
            typeID = UTTypeMovie.identifier;
        } else if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
            typeID = UTTypeImage.identifier;
        }
        if (!typeID) continue;
        dispatch_group_enter(group);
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
    // Live Photo pairs exported to Files: same basename image+.mov
    // selected together import as one Live item.
    NSMutableDictionary<NSString *, NSURL *> *movies = [NSMutableDictionary dictionary];
    for (NSURL *url in urls) {
        if ([@[@"mov", @"mp4"] containsObject:url.pathExtension.lowercaseString])
            movies[url.lastPathComponent.stringByDeletingPathExtension.lowercaseString] = url;
    }
    NSMutableSet<NSURL *> *consumed = [NSMutableSet set];
    for (NSURL *url in urls) {
        if ([consumed containsObject:url]) continue;
        NSURL *paired = nil;
        if (![@[@"mov", @"mp4", @"gif"] containsObject:url.pathExtension.lowercaseString]) {
            paired = movies[url.lastPathComponent.stringByDeletingPathExtension.lowercaseString];
            if (paired) [consumed addObject:paired];
        }
        if ([[LAStore sharedStore] importFileAtURL:url pairedVideoURL:paired
                                           albumID:albumID
                                      originalName:url.lastPathComponent]) {
            imported++;
        }
    }
    LAShowToast(self.view,
                [NSString stringWithFormat:@"已导入 %ld 项到本地图库", (long)imported]);
    [self afterImport];
}

- (void)importFromClipboard {
    NSData *gif = [[UIPasteboard generalPasteboard]
        dataForPasteboardType:UTTypeGIF.identifier];
    if (gif.length) {
        NSString *gid = [[LAStore sharedStore] importImageData:gif
            albumID:[self importTargetAlbumID] originalName:@"粘贴的图片.gif"];
        LAShowToast(self.view, gid ? @"已粘贴到本地图库" : @"粘贴失败");
        if (gid) [self afterImport];
        return;
    }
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
    LAConfigureSheet(nav);
    [self presentViewController:nav animated:YES completion:nil];
}

@end

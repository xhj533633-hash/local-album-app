#import "LAEditor.h"
#import "LAUI.h"
#import "LADiagnostics.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>

// v4.04 measured from template screenshot (1320x2868, pt=px/3):
// three mode circles 50pt diameter, centres 71pt apart, selected
// centred, 1.5pt grey ring, filled glyph ~17pt; angle number +
// yellow ring only when non-zero. Bottom floating island pill
// 217x62 (native liquid glass), item centres 48-54pt apart,
// icon glyph ~20-24pt, label native caption size, selected
// black semibold + yellow dot, others grey. Editing behaviour
// unchanged from v4.03 (crop on entry, pinch, ratio strip).
@interface LAEditorViewController ()
@property (nonatomic, strong) NSURL *sourceURL;
@property (nonatomic, assign) BOOL isVideo;
@property (nonatomic, strong) UIView *mediaWrap;
@property (nonatomic, strong) UIView *clipView;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UIView *cropOverlay;
@property (nonatomic, strong) UIButton *doneBtn;
@property (nonatomic, strong) UILabel *angleLabel;
@property (nonatomic, strong) UISlider *angleSlider;
@property (nonatomic, strong) UISlider *startSlider;
@property (nonatomic, strong) UISlider *endSlider;
@property (nonatomic, strong) UILabel *trimLabel;
@property (nonatomic, strong) UIView *trimBox;
@property (nonatomic, strong) UIView *rulerBox;
@property (nonatomic, strong) NSMutableArray<UIButton *> *toolBtns;
@property (nonatomic, assign) CGRect cropNorm; // in displayed media
@property (nonatomic, assign) CGRect mediaRect;
@property (nonatomic, assign) NSInteger quarterTurns;
@property (nonatomic, assign) BOOL flipped;
@property (nonatomic, assign) CGFloat straighten; // degrees
@property (nonatomic, assign) CGFloat aspect; // w/h, 0 free
@property (nonatomic, assign) BOOL dirty;
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) NSInteger dragMode; // 0 none 1 move 2..5 corners
@property (nonatomic, assign) CGPoint dragStart;
@property (nonatomic, assign) CGRect dragCrop;
@property (nonatomic, strong) id timeObserver;
@property (nonatomic, strong) UIImageView *ambientView;
@property (nonatomic, strong) NSMutableArray<UIButton *> *modeBtns;
@property (nonatomic, strong) UIView *selDot;
@property (nonatomic, strong) UIScrollView *ratioStrip;
@property (nonatomic, strong) UIButton *orientBtn;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, assign) NSInteger selTool;
@property (nonatomic, assign) NSInteger rulerMode; // 0 straighten 1 vertical 2 horizontal
@property (nonatomic, assign) CGFloat vertTilt;
@property (nonatomic, assign) CGFloat horizTilt;
@property (nonatomic, assign) CGFloat rulerStartVal;
@property (nonatomic, assign) BOOL ratioOpen;
@property (nonatomic, assign) BOOL adjusting;
@property (nonatomic, assign) BOOL rotating;
@property (nonatomic, assign) CGFloat contentScale;
@property (nonatomic, assign) CGPoint contentOffset;
@property (nonatomic, assign) CGFloat pinchStartScale;
@property (nonatomic, assign) CGPoint dragOffset;
@property (nonatomic, assign) CGSize origMediaSize;
@property (nonatomic, assign) CGRect lastDrawnCrop;
@property (nonatomic, assign) CGSize lastDrawnSize;
@property (nonatomic, assign) CGFloat lastDrawnAspect;
@property (nonatomic, assign) BOOL lastDrawnAdjusting;
@end

@implementation LAEditorViewController
- (instancetype)initWithSourceURL:(NSURL *)url isVideo:(BOOL)isVideo {
    if ((self = [super init])) {
        _sourceURL = url; _isVideo = isVideo;
        _cropNorm = CGRectMake(0, 0, 1, 1); _contentScale = 1;
        _toolBtns = [NSMutableArray array]; _modeBtns = [NSMutableArray array]; _selTool = isVideo ? 1 : 2;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}
- (void)dealloc {
    if (_timeObserver) [_player removeTimeObserver:_timeObserver];
    [_player pause];
}
- (UIButton *)capsule:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [b setTitleColor:[UIColor tertiaryLabelColor] forState:UIControlStateDisabled];
    // v4.08 audit: every floating control sits on glass from
    // the global factory (clear/regular follows la_glass_style).
    b.backgroundColor = [UIColor clearColor];
    b.layer.cornerRadius = 17; b.layer.cornerCurve = kCACornerCurveContinuous;
    UIVisualEffectView *g = LAGlassView(17, YES);
    g.userInteractionEnabled = NO;
    g.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                         UIViewAutoresizingFlexibleHeight;
    [b insertSubview:g atIndex:0];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (UIImage *)modeIcon:(NSInteger)mode {
    // v4.10 measured vs benchmark (fig2): glyph bboxes
    // 21x17 / 17x21 / 21x17pt. Disc/trapezoid bisected by a
    // white axis gap, axis stubs extending past the shape.
    CGSize sz = CGSizeMake(22, 22);
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
    CGContextSetStrokeColorWithColor(ctx, [UIColor blackColor].CGColor);
    CGContextSetLineWidth(ctx, 1.3);
    if (mode == 0) {
        CGContextAddArc(ctx, 11, 11, 7.5, 0, M_PI * 2, NO);
        CGContextFillPath(ctx);
        CGContextSetBlendMode(ctx, kCGBlendModeClear);
        CGContextFillRect(ctx, CGRectMake(3.5, 10.25, 15, 1.5));
        CGContextSetBlendMode(ctx, kCGBlendModeNormal);
        CGContextMoveToPoint(ctx, 0.5, 11); CGContextAddLineToPoint(ctx, 3.5, 11);
        CGContextMoveToPoint(ctx, 18.5, 11); CGContextAddLineToPoint(ctx, 21.5, 11);
        CGContextStrokePath(ctx);
    } else if (mode == 1) {
        // trapezoid: top 10 wide, bottom 16, height 14, rounded
        CGContextMoveToPoint(ctx, 7, 4);
        CGContextAddLineToPoint(ctx, 15, 4);
        CGContextAddQuadCurveToPoint(ctx, 16.2, 4, 16.6, 5.4);
        CGContextAddLineToPoint(ctx, 18.6, 16.2);
        CGContextAddQuadCurveToPoint(ctx, 19, 18, 17.4, 18);
        CGContextAddLineToPoint(ctx, 4.6, 18);
        CGContextAddQuadCurveToPoint(ctx, 3, 18, 3.4, 16.2);
        CGContextAddLineToPoint(ctx, 5.4, 5.4);
        CGContextAddQuadCurveToPoint(ctx, 5.8, 4, 7, 4);
        CGContextClosePath(ctx); CGContextFillPath(ctx);
        CGContextSetBlendMode(ctx, kCGBlendModeClear);
        CGContextFillRect(ctx, CGRectMake(10.25, 4, 1.5, 14));
        CGContextSetBlendMode(ctx, kCGBlendModeNormal);
        CGContextMoveToPoint(ctx, 11, 0.5); CGContextAddLineToPoint(ctx, 11, 4);
        CGContextMoveToPoint(ctx, 11, 18); CGContextAddLineToPoint(ctx, 11, 21.5);
        CGContextStrokePath(ctx);
    } else {
        // horizontal trapezoid: left edge 9, right edge 15
        CGContextMoveToPoint(ctx, 4, 6.5);
        CGContextAddLineToPoint(ctx, 16.2, 3.8);
        CGContextAddQuadCurveToPoint(ctx, 18, 3.4, 18, 5.2);
        CGContextAddLineToPoint(ctx, 18, 16.8);
        CGContextAddQuadCurveToPoint(ctx, 18, 18.6, 16.2, 18.2);
        CGContextAddLineToPoint(ctx, 4, 15.5);
        CGContextAddQuadCurveToPoint(ctx, 2.6, 15.2, 2.6, 13.8);
        CGContextAddLineToPoint(ctx, 2.6, 8.2);
        CGContextAddQuadCurveToPoint(ctx, 2.6, 6.8, 4, 6.5);
        CGContextClosePath(ctx); CGContextFillPath(ctx);
        CGContextSetBlendMode(ctx, kCGBlendModeClear);
        CGContextFillRect(ctx, CGRectMake(2.6, 10.25, 15.4, 1.5));
        CGContextSetBlendMode(ctx, kCGBlendModeNormal);
        CGContextMoveToPoint(ctx, 0.5, 11); CGContextAddLineToPoint(ctx, 2.6, 11);
        CGContextMoveToPoint(ctx, 18, 11); CGContextAddLineToPoint(ctx, 21.5, 11);
        CGContextStrokePath(ctx);
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    // v4.06: do NOT delete last-crash.txt here -- v4.05 did,
    // destroying evidence dismissed with 稍后 before copying.
    // The launch snapshot (pending/archive) is only removed by
    // the popup's explicit 清除并关闭.
    [LADiagnostics log:@"editor entered"];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.ambientView = [[UIImageView alloc] init];
    self.ambientView.contentMode = UIViewContentModeScaleAspectFill;
    self.ambientView.clipsToBounds = YES;
    [self.view addSubview:self.ambientView];
    // v4.05: no full-screen live frost effect view. The ambient
    // backdrop is already a 32px image scaled up (inherently
    // blurred); a live UIVisualEffectView over the whole screen
    // plus the glass pill forced a full-screen backdrop
    // re-render on every alpha/layout change in the ratio/crop
    // path, which flash-exited on device in v4.02-v4.04 despite
    // @try/@catch (not an NSException). Wash only.
    // v4.10: native Photos-style blurred backdrop -- system
    // thin material over the enlarged ambient image. (The
    // v4.05 removal was a wrong suspect; the flash-exit was
    // the setRatioOpen: recursion, fixed in v4.07.)
    UIVisualEffectView *wash = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialLight]];
    wash.tag = 98; wash.userInteractionEnabled = NO;
    [self.view addSubview:wash];
    self.clipView = [[UIView alloc] init];
    self.clipView.clipsToBounds = YES;
    [self.view addSubview:self.clipView];
    self.mediaWrap = [[UIView alloc] init];
    self.mediaWrap.clipsToBounds = NO;
    [self.clipView addSubview:self.mediaWrap];
    if (self.isVideo) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.sourceURL options:nil];
        self.duration = CMTimeGetSeconds(asset.duration);
        if (!isfinite(self.duration) || self.duration <= 0) self.duration = 1;
        self.player = [AVPlayer playerWithURL:self.sourceURL];
        self.player.muted = YES;
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        [self.mediaWrap.layer addSublayer:self.playerLayer];
        __weak typeof(self) ws = self;
        self.timeObserver = [self.player addPeriodicTimeObserverForInterval:
            CMTimeMake(1, 10) queue:dispatch_get_main_queue()
            usingBlock:^(CMTime t) {
                double s = CMTimeGetSeconds(t);
                double end = ws.endSlider.value * ws.duration;
                if (s >= end - 0.05) {
                    [ws.player seekToTime:CMTimeMakeWithSeconds(
                        ws.startSlider.value * ws.duration, 600)
                        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
                }
                [ws updateTrimLabel];
            }];
    } else {
        UIImage *full = [UIImage imageWithContentsOfFile:self.sourceURL.path];
        self.origMediaSize = full.size;
        // Preview downsample: full-res decode + full-screen frost
        // + glass was a jetsam suspect when ratio/crop triggered
        // extra layout passes (v4.03 flash-exit). Export still
        // reads the original file.
        CGFloat longest = MAX(full.size.width, full.size.height);
        if (longest > 1600) {
            CGFloat k = 1600 / longest;
            CGSize sz = CGSizeMake(full.size.width * k, full.size.height * k);
            UIGraphicsBeginImageContextWithOptions(sz, NO, 1);
            [full drawInRect:CGRectMake(0, 0, sz.width, sz.height)];
            full = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
        }
        self.imageView = [[UIImageView alloc] initWithImage:full];
        self.imageView.contentMode = UIViewContentModeScaleAspectFill;
        self.imageView.clipsToBounds = YES;
        [self.mediaWrap addSubview:self.imageView];
    }
    [self loadAmbient];
    self.cropOverlay = [[UIView alloc] init];
    self.cropOverlay.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.cropOverlay];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(cropPan:)];
    pan.maximumNumberOfTouches = 1;
    [self.cropOverlay addGestureRecognizer:pan];
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(cropPinch:)];
    [self.cropOverlay addGestureRecognizer:pinch];

    UIButton *cancel = [self capsule:@"取消" action:@selector(cancelTapped)];
    cancel.tag = 101; [self.view addSubview:cancel];
    self.doneBtn = [self capsule:@"完成" action:@selector(doneTapped)];
    self.doneBtn.tag = 102; self.doneBtn.enabled = NO;
    [self.view addSubview:self.doneBtn];
    // Straighten ruler (image) / trim sliders (video).
    self.rulerBox = [[UIView alloc] init]; self.rulerBox.tag = 110;
    [self.view addSubview:self.rulerBox];
    self.angleLabel = [[UILabel alloc] init];
    self.angleLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.angleLabel.textColor = [UIColor secondaryLabelColor];
    self.angleLabel.textAlignment = NSTextAlignmentCenter;
    self.angleLabel.text = @"0°";
    [self.rulerBox addSubview:self.angleLabel];
    self.angleSlider = [[UISlider alloc] init];
    self.angleSlider.hidden = YES;
    [self.rulerBox addSubview:self.angleSlider];
    UIPanGestureRecognizer *rpan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(rulerPan:)];
    [self.rulerBox addGestureRecognizer:rpan];
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = i; b.tintColor = [UIColor labelColor];
        b.layer.cornerRadius = 25; b.layer.cornerCurve = kCACornerCurveContinuous;
        b.layer.borderWidth = 1.5;
        b.layer.borderColor = [UIColor colorWithWhite:0 alpha:0.33].CGColor;
        // v4.09 fig1 style: plain light fill + thin grey ring,
        // small glyph. Glass here refracted the glyph huge and
        // thickened the ring (fig2), so no glass on the circles.
        b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.55];
        b.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:15
            weight:UIFontWeightMedium];
        [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
        [b setImage:[self modeIcon:i] forState:UIControlStateNormal];
        [b addTarget:self action:@selector(modeTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:b];
        [self.modeBtns addObject:b];
    }
    for (int i = 0; i <= 40; i++) {
        UIView *tick = [[UIView alloc] init];
        tick.backgroundColor = i == 20 ? [UIColor systemYellowColor]
                                       : [UIColor tertiaryLabelColor];
        tick.tag = 200 + i;
        [self.rulerBox addSubview:tick];
    }
    self.rulerBox.hidden = self.isVideo;
    for (UIButton *b in self.modeBtns) b.hidden = self.isVideo;

    self.trimBox = [[UIView alloc] init]; self.trimBox.tag = 111;
    [self.view addSubview:self.trimBox];
    UIVisualEffectView *trimGlass = LAGlassView(16, NO);
    trimGlass.tag = 112; trimGlass.userInteractionEnabled = NO;
    trimGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
    [self.trimBox addSubview:trimGlass];
    self.trimLabel = [[UILabel alloc] init];
    self.trimLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.trimLabel.textColor = [UIColor secondaryLabelColor];
    self.trimLabel.textAlignment = NSTextAlignmentCenter;
    [self.trimBox addSubview:self.trimLabel];
    self.startSlider = [[UISlider alloc] init];
    self.startSlider.minimumValue = 0; self.startSlider.maximumValue = 1;
    self.startSlider.value = 0; self.startSlider.tintColor = [UIColor systemYellowColor];
    self.endSlider = [[UISlider alloc] init];
    self.endSlider.minimumValue = 0; self.endSlider.maximumValue = 1;
    self.endSlider.value = 1; self.endSlider.tintColor = [UIColor systemYellowColor];
    [self.startSlider addTarget:self action:@selector(trimChanged:)
               forControlEvents:UIControlEventValueChanged];
    [self.endSlider addTarget:self action:@selector(trimChanged:)
             forControlEvents:UIControlEventValueChanged];
    [self.trimBox addSubview:self.startSlider];
    [self.trimBox addSubview:self.endSlider];
    self.trimBox.hidden = !self.isVideo;
    [self updateTrimLabel];

    // Bottom tool pill on native glass.
    UIVisualEffectView *pill = LAGlassView(31, YES);
    pill.tag = 120;
    [self.view addSubview:pill];
    NSArray *tools = self.isVideo
        ? @[@[@"时长", @"timeline.selection"], @[@"裁切", @"crop"],
            @[@"旋转", @"rotate.left"], @[@"翻转", @"arrow.left.and.right.righttriangle.left.righttriangle.right"]]
        : @[@[@"旋转", @"rotate.left"],
            @[@"翻转", @"arrow.left.and.right.righttriangle.left.righttriangle.right"],
            @[@"裁切", @"crop"], @[@"比例", @"rectangle.on.rectangle"]];
    for (NSInteger i = 0; i < (NSInteger)tools.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = i;
        b.accessibilityLabel = tools[i][0];
        // Manual icon+label: UIButtonConfiguration squeezed the
        // title into vertical single characters on device (v4.03
        // screenshot). Native caption size, one line, centred.
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
            configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
        UIImageView *iv = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:tools[i][1] withConfiguration:cfg]];
        iv.tag = 401; iv.contentMode = UIViewContentModeCenter;
        iv.userInteractionEnabled = NO;
        [b addSubview:iv];
        UILabel *lb = [[UILabel alloc] init];
        lb.tag = 402; lb.text = tools[i][0];
        lb.font = [UIFont systemFontOfSize:10];
        lb.textAlignment = NSTextAlignmentCenter;
        lb.numberOfLines = 1;
        lb.userInteractionEnabled = NO;
        [b addSubview:lb];
        [b addTarget:self action:@selector(toolTapped:)
    forControlEvents:UIControlEventTouchUpInside];
        [pill.contentView addSubview:b];
        [self.toolBtns addObject:b];
    }
    self.selDot = [[UIView alloc] init];
    self.selDot.backgroundColor = [UIColor clearColor];
    CAShapeLayer *tri = [CAShapeLayer layer];
    UIBezierPath *tp = [UIBezierPath bezierPath];
    [tp moveToPoint:CGPointMake(0, 0)];
    [tp addLineToPoint:CGPointMake(9, 0)];
    [tp addLineToPoint:CGPointMake(4.5, 6)];
    [tp closePath];
    tri.path = tp.CGPath;
    tri.fillColor = [UIColor systemYellowColor].CGColor;
    [self.selDot.layer addSublayer:tri];
    [pill.contentView addSubview:self.selDot];
    // v4.08: ratio opens the fig2 sheet; the old ratio strip is
    // no longer built/shown.
    UIVisualEffectView *toastGlass = LAGlassView(15, NO);
    toastGlass.tag = 121; toastGlass.alpha = 0;
    toastGlass.userInteractionEnabled = NO;
    [self.view addSubview:toastGlass];
    self.toastLabel = [[UILabel alloc] init];
    self.toastLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.toastLabel.textColor = [UIColor labelColor];
    self.toastLabel.textAlignment = NSTextAlignmentCenter;
    self.toastLabel.backgroundColor = [UIColor clearColor];
    self.toastLabel.layer.cornerRadius = 12;
    self.toastLabel.layer.cornerCurve = kCACornerCurveContinuous;
    self.toastLabel.clipsToBounds = YES;
    self.toastLabel.alpha = 0;
    [self.view addSubview:self.toastLabel];
    [self refreshToolSelection];
    [self refreshModeCircles];
    [self markDirty:NO];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.isVideo) [self.player play];
    UIVisualEffectView *pill = [self.view viewWithTag:120];
    pill.transform = CGAffineTransformMakeTranslation(0, 26);
    [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0.4 options:0 animations:^{
        pill.transform = CGAffineTransformIdentity;
    } completion:nil];
}
- (CGSize)mediaSize {
    if (self.isVideo) {
        AVAssetTrack *t = [[AVURLAsset URLAssetWithURL:self.sourceURL options:nil]
            tracksWithMediaType:AVMediaTypeVideo].firstObject;
        CGSize s = t ? CGSizeApplyAffineTransform(t.naturalSize, t.preferredTransform)
                     : CGSizeMake(3, 4);
        return CGSizeMake(fabs(s.width), fabs(s.height));
    }
    if (self.origMediaSize.width > 0) return self.origMediaSize;
    CGSize s = self.imageView.image.size;
    return s.width > 0 ? s : CGSizeMake(3, 4);
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    [self.view viewWithTag:101].frame = CGRectMake(20, top + 8, 86, 34);
    [self.view viewWithTag:102].frame = CGRectMake(b.size.width - 106, top + 8, 86, 34);
    self.ambientView.frame = b;
    [self.view viewWithTag:98].frame = b;
    CGFloat pillW = MIN(218, b.size.width - 120);
    UIVisualEffectView *pill = [self.view viewWithTag:120];
    // bounds+center: pill carries entrance transform, frame is
    // undefined under a non-identity transform.
    pill.bounds = CGRectMake(0, 0, pillW, 62);
    pill.center = CGPointMake(b.size.width / 2, b.size.height - bottom - 27);
    pill.layer.shadowColor = [UIColor blackColor].CGColor;
    pill.layer.shadowOpacity = 0.18; pill.layer.shadowRadius = 18;
    pill.layer.shadowOffset = CGSizeMake(0, 6);
    // v4.12 measured vs benchmark: pill 218x62 capsule (r31),
    // 4pt lower; item centres inset 36.5pt, spacing 48.3pt
    // (was 54.3); label 10pt, glyph y ~40-48 (was 41-50).
    CGFloat tw = (pillW - 73) / MAX(1, (NSInteger)self.toolBtns.count - 1);
    for (NSInteger i = 0; i < (NSInteger)self.toolBtns.count; i++) {
        CGFloat cx = 36.5 + i * tw;
        self.toolBtns[i].frame = CGRectMake(cx - 24, 0, 48, 62);
        [self.toolBtns[i] viewWithTag:401].frame =
            CGRectMake(10, 8, 28, 28);
        [self.toolBtns[i] viewWithTag:402].frame =
            CGRectMake(0, 37, 48, 14);
    }
    CGFloat rulerY = b.size.height - bottom - 60 - 66;
    self.rulerBox.frame = CGRectMake(24, rulerY, b.size.width - 48, 58);
    self.angleLabel.hidden = YES;
    for (int i = 0; i <= 40; i++) {
        UIView *tick = [self.rulerBox viewWithTag:200 + i];
        CGFloat x = self.rulerBox.bounds.size.width * i / 40.0;
        tick.frame = CGRectMake(x - 0.75, 14, 1.5, i % 5 == 0 ? 20 : 13);
    }
    // Mode circles: selected centred above ruler, others beside it.
    for (NSInteger i = 0; i < (NSInteger)self.modeBtns.count; i++) {
        NSInteger rel = i - self.rulerMode;
        CGFloat cx = b.size.width / 2 + rel * 71;
        self.modeBtns[i].frame = CGRectMake(cx - 25, rulerY - 60, 50, 50);
    }
    self.ratioStrip.frame = CGRectMake(0, b.size.height - bottom - 60 - 58,
                                       b.size.width, 44);
    self.orientBtn.frame = CGRectMake((b.size.width - 92) / 2,
                                      b.size.height - bottom - 60 - 112, 92, 40);
    self.toastLabel.frame = CGRectMake((b.size.width - 150) / 2, top + 112, 150, 30);
    [self.view viewWithTag:121].frame = self.toastLabel.frame;
    if (self.toolBtns.count) {
        CGFloat tw2 = (pillW - 73) / MAX(1, (NSInteger)self.toolBtns.count - 1);
        self.selDot.frame = CGRectMake(36.5 + self.selTool * tw2 - 4.5, 4, 9, 6);
    }
    self.trimBox.frame = CGRectMake(24, rulerY - 14, b.size.width - 48, 72);
    self.trimLabel.frame = CGRectMake(0, 0, self.trimBox.bounds.size.width, 16);
    self.startSlider.frame = CGRectMake(0, 18, self.trimBox.bounds.size.width, 24);
    self.endSlider.frame = CGRectMake(0, 44, self.trimBox.bounds.size.width, 24);
    // Media fits between auto row and ruler, never under bars.
    CGRect avail = CGRectMake(12, top + 56, b.size.width - 24,
                              (self.isVideo ? rulerY - 16 : rulerY - 72) - top - 66);
    CGSize ms = [self mediaSize];
    if (self.quarterTurns % 2) ms = CGSizeMake(ms.height, ms.width);
    CGFloat k = MIN(avail.size.width / ms.width, avail.size.height / ms.height);
    CGSize fit = CGSizeMake(ms.width * k, ms.height * k);
    self.mediaRect = CGRectMake((b.size.width - fit.width) / 2,
        avail.origin.y + (avail.size.height - fit.height) / 2, fit.width, fit.height);
    self.clipView.frame = self.mediaRect;
    // Never set frame under the rotation/perspective transform:
    // bounds inflated a little more on every layout pass, the
    // image drifted off the crop frame and eventually crashed.
    // Wrap bounds stay in the media's own orientation: on odd
    // quarter turns the unrotated rect is fit swapped, so the
    // 90-degree rotation lands exactly on fit. (v4.10 set bounds
    // to fit itself, so the image was aspect-filled into the
    // swapped rect, rotated, then clipped by clipView -- it
    // looked zoomed/cropped instead of turning as a whole.)
    CGSize wrapSize = (self.quarterTurns % 2)
        ? CGSizeMake(fit.height, fit.width) : fit;
    self.mediaWrap.bounds = CGRectMake(0, 0, wrapSize.width, wrapSize.height);
    self.mediaWrap.center = CGPointMake(fit.width / 2, fit.height / 2);
    self.imageView.frame = self.mediaWrap.bounds;
    self.playerLayer.frame = self.mediaWrap.bounds;
    CGFloat rad = fabs(self.straighten) * M_PI / 180.0;
    CGFloat ar = fit.height / MAX(1, fit.width);
    CGFloat cover = MAX(cos(rad) + ar * sin(rad),
                        cos(rad) + sin(rad) / MAX(0.01, ar));
    CGAffineTransform t = CGAffineTransformMakeRotation(
        self.quarterTurns * M_PI_2 + self.straighten * M_PI / 180.0);
    CGFloat cs = cover * self.contentScale;
    t = CGAffineTransformScale(t, cs * (self.flipped ? -1 : 1), cs);
    t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(
        self.contentOffset.x, self.contentOffset.y));
    CATransform3D t3 = CATransform3DMakeAffineTransform(t);
    if (!self.isVideo && (self.vertTilt != 0 || self.horizTilt != 0)) {
        CATransform3D persp = CATransform3DIdentity;
        persp.m34 = -1.0 / 700.0;
        persp = CATransform3DRotate(persp, self.vertTilt * M_PI / 360.0, 1, 0, 0);
        persp = CATransform3DRotate(persp, self.horizTilt * M_PI / 360.0, 0, 1, 0);
        t3 = CATransform3DConcat(t3, persp);
    }
    self.mediaWrap.layer.transform = t3;
    self.cropOverlay.frame = self.mediaRect;
    if (!CGSizeEqualToSize(self.lastDrawnSize, self.cropOverlay.bounds.size) ||
        !CGRectEqualToRect(self.lastDrawnCrop, self.cropNorm) ||
        self.lastDrawnAspect != self.aspect ||
        self.lastDrawnAdjusting != self.adjusting) {
        self.lastDrawnSize = self.cropOverlay.bounds.size;
        self.lastDrawnCrop = self.cropNorm;
        self.lastDrawnAspect = self.aspect;
        self.lastDrawnAdjusting = self.adjusting;
        [self drawCrop];
    }
}
- (CGRect)cropRectInOverlay {
    CGRect r = self.cropOverlay.bounds;
    return CGRectMake(r.size.width * self.cropNorm.origin.x,
                      r.size.height * self.cropNorm.origin.y,
                      r.size.width * self.cropNorm.size.width,
                      r.size.height * self.cropNorm.size.height);
}
- (void)drawCrop {
    if (CGRectIsEmpty(self.cropOverlay.bounds) ||
        !isfinite(self.cropNorm.origin.x + self.cropNorm.size.width)) return;
    for (UIView *v in [self.cropOverlay.subviews copy]) [v removeFromSuperview];
    for (CALayer *l in [self.cropOverlay.layer.sublayers copy]) [l removeFromSuperlayer];
    CGRect c = [self cropRectInOverlay];
    CGRect b = self.cropOverlay.bounds;
    UIBezierPath *dim = [UIBezierPath bezierPathWithRect:b];
    [dim appendPath:[[UIBezierPath bezierPathWithRect:c] bezierPathByReversingPath]];
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.path = dim.CGPath; mask.fillRule = kCAFillRuleEvenOdd;
    mask.fillColor = [UIColor colorWithWhite:0 alpha:0.45].CGColor;
    [self.cropOverlay.layer addSublayer:mask];
    CAShapeLayer *border = [CAShapeLayer layer];
    border.path = [UIBezierPath bezierPathWithRect:c].CGPath;
    border.strokeColor = [UIColor labelColor].CGColor;
    border.fillColor = nil; border.lineWidth = 1.5;
    [self.cropOverlay.layer addSublayer:border];
    // thirds
    CAShapeLayer *grid = [CAShapeLayer layer];
    UIBezierPath *g = [UIBezierPath bezierPath];
    for (int i = 1; i < 3; i++) {
        [g moveToPoint:CGPointMake(c.origin.x + c.size.width * i / 3, c.origin.y)];
        [g addLineToPoint:CGPointMake(c.origin.x + c.size.width * i / 3,
                                     c.origin.y + c.size.height)];
        [g moveToPoint:CGPointMake(c.origin.x, c.origin.y + c.size.height * i / 3)];
        [g addLineToPoint:CGPointMake(c.origin.x + c.size.width,
                                     c.origin.y + c.size.height * i / 3)];
    }
    grid.path = g.CGPath;
    grid.strokeColor = [UIColor colorWithWhite:1 alpha:self.adjusting ? 0.65 : 0.35].CGColor;
    grid.lineWidth = 0.5;
    [self.cropOverlay.layer addSublayer:grid];
    // corner handles
    CGPoint corners[4] = {c.origin, {CGRectGetMaxX(c), c.origin.y},
        {c.origin.x, CGRectGetMaxY(c)}, {CGRectGetMaxX(c), CGRectGetMaxY(c)}};
    for (int i = 0; i < 4; i++) {
        CAShapeLayer *h = [CAShapeLayer layer];
        CGFloat sx = (i % 2 == 0) ? 1 : -1, sy = (i < 2) ? 1 : -1;
        UIBezierPath *p = [UIBezierPath bezierPath];
        [p moveToPoint:CGPointMake(corners[i].x + sx * 18, corners[i].y)];
        [p addLineToPoint:corners[i]];
        [p addLineToPoint:CGPointMake(corners[i].x, corners[i].y + sy * 18)];
        h.path = p.CGPath; h.strokeColor = [UIColor labelColor].CGColor;
        h.fillColor = nil; h.lineWidth = 3;
        [self.cropOverlay.layer addSublayer:h];
    }
    CGPoint mids[4] = {{CGRectGetMidX(c), c.origin.y}, {CGRectGetMidX(c), CGRectGetMaxY(c)},
        {c.origin.x, CGRectGetMidY(c)}, {CGRectGetMaxX(c), CGRectGetMidY(c)}};
    for (int i = 0; i < 4; i++) {
        CAShapeLayer *h = [CAShapeLayer layer];
        UIBezierPath *p = [UIBezierPath bezierPath];
        if (i < 2) {
            [p moveToPoint:CGPointMake(mids[i].x - 12, mids[i].y)];
            [p addLineToPoint:CGPointMake(mids[i].x + 12, mids[i].y)];
        } else {
            [p moveToPoint:CGPointMake(mids[i].x, mids[i].y - 12)];
            [p addLineToPoint:CGPointMake(mids[i].x, mids[i].y + 12)];
        }
        h.path = p.CGPath; h.strokeColor = [UIColor labelColor].CGColor;
        h.fillColor = nil; h.lineWidth = 3;
        [self.cropOverlay.layer addSublayer:h];
    }
    if (self.aspect > 0) {
        CATextLayer *lock = [CATextLayer layer];
        lock.string = @"🔒"; lock.fontSize = 13;
        lock.frame = CGRectMake(CGRectGetMaxX(c) - 24, c.origin.y + 6, 18, 18);
        lock.contentsScale = UIScreen.mainScreen.scale;
        [self.cropOverlay.layer addSublayer:lock];
    }
}
- (void)markDirty:(BOOL)d {
    self.dirty = d;
    self.doneBtn.enabled = d;
    self.doneBtn.backgroundColor = d
        ? [[UIColor systemYellowColor] colorWithAlphaComponent:0.88]
        : [UIColor clearColor];
    [self.doneBtn setTitleColor:d ? [UIColor blackColor] : [UIColor labelColor]
                       forState:UIControlStateNormal];
}
- (void)cropPan:(UIPanGestureRecognizer *)g {
    CGPoint p = [g locationInView:self.cropOverlay];
    CGRect c = [self cropRectInOverlay];
    if (g.state == UIGestureRecognizerStateBegan) {
        self.dragStart = p; self.dragCrop = self.cropNorm; self.dragOffset = self.contentOffset;
        CGPoint corners[4] = {c.origin, {CGRectGetMaxX(c), c.origin.y},
            {c.origin.x, CGRectGetMaxY(c)}, {CGRectGetMaxX(c), CGRectGetMaxY(c)}};
        self.dragMode = CGRectContainsPoint(c, p) ? 1 : 0;
        for (int i = 0; i < 4; i++)
            if (hypot(p.x - corners[i].x, p.y - corners[i].y) < 60)
                self.dragMode = 2 + i;
        CGPoint mids[4] = {{CGRectGetMidX(c), c.origin.y}, {CGRectGetMidX(c), CGRectGetMaxY(c)},
            {c.origin.x, CGRectGetMidY(c)}, {CGRectGetMaxX(c), CGRectGetMidY(c)}};
        for (int i = 0; i < 4; i++)
            if (self.dragMode < 2 && hypot(p.x - mids[i].x, p.y - mids[i].y) < 52)
                self.dragMode = 6 + i;
        if (self.dragMode < 2) { // near an edge drags that edge
            if (fabs(p.y - c.origin.y) < 30) self.dragMode = 6;
            else if (fabs(p.y - CGRectGetMaxY(c)) < 30) self.dragMode = 7;
            else if (fabs(p.x - c.origin.x) < 30) self.dragMode = 8;
            else if (fabs(p.x - CGRectGetMaxX(c)) < 30) self.dragMode = 9;
        }
        self.adjusting = self.dragMode != 0;
        [self drawCrop];
    } else if (g.state == UIGestureRecognizerStateChanged && self.dragMode) {
        CGFloat dx = (p.x - self.dragStart.x) / MAX(1, self.cropOverlay.bounds.size.width);
        CGFloat dy = (p.y - self.dragStart.y) / MAX(1, self.cropOverlay.bounds.size.height);
        CGRect n = self.dragCrop;
        if (self.dragMode == 1 && self.contentScale > 1.01) {
            CGFloat mx = (self.contentScale - 1) * self.mediaRect.size.width / 2 + 40;
            CGFloat my = (self.contentScale - 1) * self.mediaRect.size.height / 2 + 40;
            self.contentOffset = CGPointMake(
                MAX(-mx, MIN(mx, self.dragOffset.x + p.x - self.dragStart.x)),
                MAX(-my, MIN(my, self.dragOffset.y + p.y - self.dragStart.y)));
            [self.view setNeedsLayout];
            [self markDirty:YES];
            return;
        }
        if (self.dragMode == 1) {
            n.origin.x += dx; n.origin.y += dy;
        } else if (self.dragMode >= 6) {
            NSInteger i = self.dragMode - 6;
            if (i == 0) { n.origin.y += dy; n.size.height -= dy; }
            if (i == 1) n.size.height += dy;
            if (i == 2) { n.origin.x += dx; n.size.width -= dx; }
            if (i == 3) n.size.width += dx;
            if (self.aspect > 0) {
                CGSize ms = [self mediaSize];
                if (i < 2) {
                    CGFloat wantW = n.size.height * ms.height * self.aspect / ms.width;
                    n.origin.x = CGRectGetMidX(self.dragCrop) - wantW / 2;
                    n.size.width = wantW;
                } else {
                    CGFloat wantH = n.size.width * ms.width / self.aspect / ms.height;
                    n.origin.y = CGRectGetMidY(self.dragCrop) - wantH / 2;
                    n.size.height = wantH;
                }
            }
        } else {
            NSInteger i = self.dragMode - 2;
            if (i % 2 == 0) { n.origin.x += dx; n.size.width -= dx; }
            else n.size.width += dx;
            if (i < 2) { n.origin.y += dy; n.size.height -= dy; }
            else n.size.height += dy;
            if (self.aspect > 0) {
                // keep aspect in media pixels
                CGSize ms = [self mediaSize];
                CGFloat wantH = n.size.width * ms.width / self.aspect / ms.height;
                if (i < 2) n.origin.y = CGRectGetMaxY(self.dragCrop) - wantH;
                n.size.height = wantH;
            }
        }
        n.size.width = MAX(0.08, n.size.width);
        n.size.height = MAX(0.08, n.size.height);
        n.origin.x = MAX(0, MIN(n.origin.x, 1 - n.size.width));
        n.origin.y = MAX(0, MIN(n.origin.y, 1 - n.size.height));
        n.size.width = MIN(n.size.width, 1 - n.origin.x);
        n.size.height = MIN(n.size.height, 1 - n.origin.y);
        self.cropNorm = n;
        [self drawCrop];
        [self markDirty:YES];
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.adjusting = NO; self.dragMode = 0;
        [self drawCrop];
    }
}
- (void)cropPinch:(UIPinchGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        self.pinchStartScale = self.contentScale;
        self.adjusting = YES; [self drawCrop];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        self.contentScale = MAX(1, MIN(5, self.pinchStartScale * g.scale));
        if (self.contentScale <= 1.01) self.contentOffset = CGPointZero;
        [self.view setNeedsLayout];
        [self markDirty:YES];
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.adjusting = NO; [self drawCrop];
    }
}
- (CGRect)effectiveCropNorm {
    CGRect c = self.cropNorm;
    if (self.contentScale <= 1.01) return c;
    CGFloat s = self.contentScale;
    CGFloat ox = self.contentOffset.x / MAX(1, self.mediaRect.size.width);
    CGFloat oy = self.contentOffset.y / MAX(1, self.mediaRect.size.height);
    CGRect r = CGRectMake((c.origin.x - 0.5 - ox) / s + 0.5,
                          (c.origin.y - 0.5 - oy) / s + 0.5,
                          c.size.width / s, c.size.height / s);
    r.origin.x = MAX(0, MIN(r.origin.x, 1 - r.size.width));
    r.origin.y = MAX(0, MIN(r.origin.y, 1 - r.size.height));
    return r;
}
- (void)angleChanged {
    self.straighten = round(self.angleSlider.value);
    self.angleLabel.text = [NSString stringWithFormat:@"%.0f°", self.straighten];
    [self.view setNeedsLayout];
    [self markDirty:YES];
}
- (void)updateTrimLabel {
    if (!self.isVideo) return;
    double s = self.startSlider.value * self.duration;
    double e = self.endSlider.value * self.duration;
    self.trimLabel.text = [NSString stringWithFormat:
        @"%.1fs – %.1fs · 时长 %.1fs", s, e, MAX(0, e - s)];
}
- (void)trimChanged:(UISlider *)s {
    if (self.endSlider.value - self.startSlider.value < 0.02) {
        if (s == self.startSlider) self.startSlider.value = self.endSlider.value - 0.02;
        else self.endSlider.value = self.startSlider.value + 0.02;
    }
    [self updateTrimLabel];
    [self.player seekToTime:CMTimeMakeWithSeconds(
        self.startSlider.value * self.duration, 600)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    [self markDirty:YES];
}
- (void)toolTapped:(UIButton *)b {
    [LADiagnostics log:[NSString stringWithFormat:
        @"DANGER editor tool %ld tap", (long)b.tag]];
    @try { [self toolTappedInner:b]; }
    @catch (NSException *e) {
        [LADiagnostics log:[NSString stringWithFormat:
            @"editor tool %ld exception %@ %@", (long)b.tag, e.name, e.reason]];
    }
}
- (void)toolTappedInner:(UIButton *)b {
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    NSInteger i = b.tag;
    if (self.isVideo) {
        if (i == 0) { self.trimBox.hidden = NO; self.selTool = i; }
        if (i == 1) { self.trimBox.hidden = YES; self.selTool = i; }
        if (i == 2) [self rotate];
        if (i == 3) [self flip];
    } else {
        if (i == 0) [self rotate];
        if (i == 1) [self flip];
        if (i == 2) { self.selTool = i; }
        if (i == 3) { self.selTool = i; [self showAspectSheet]; }
    }
    [self refreshToolSelection];
}
- (void)rotate {
    // v4.11 benchmark rotation (frame-measured from recording):
    // counter-clockwise 90 degrees, the whole image turns as one
    // rigid rect around the centre, scaling to fit the new
    // orientation, ~0.4s ease-out with no overshoot. The crop
    // frame/dim and the ruler + mode circles fade out first and
    // come back after it lands; nothing clips the image mid-turn.
    if (self.rotating) return;
    self.rotating = YES;
    if (self.quarterTurns == -4) self.quarterTurns = 0;
    self.quarterTurns -= 1;
    self.cropNorm = CGRectMake(0, 0, 1, 1); self.aspect = 0;
    self.contentScale = 1; self.contentOffset = CGPointZero;
    self.clipView.clipsToBounds = NO;
    self.cropOverlay.userInteractionEnabled = NO;
    NSMutableArray<UIView *> *fade = [NSMutableArray arrayWithObject:self.cropOverlay];
    if (self.isVideo) { if (!self.trimBox.hidden) [fade addObject:self.trimBox]; }
    else {
        [fade addObject:self.rulerBox];
        [fade addObjectsFromArray:self.modeBtns];
    }
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.1 animations:^{
        for (UIView *v in fade) v.alpha = 0;
    }];
    [UIView animateWithDuration:0.42 delay:0
        options:UIViewAnimationOptionCurveEaseOut animations:^{
        [self.view layoutIfNeeded];
    } completion:^(BOOL finished) {
        self.clipView.clipsToBounds = YES;
        [UIView animateWithDuration:0.2 animations:^{
            for (UIView *v in fade) v.alpha = 1;
        } completion:^(BOOL done) {
            self.cropOverlay.userInteractionEnabled = YES;
            self.rotating = NO;
        }];
    }];
    [self markDirty:YES];
}
- (void)flip {
    self.flipped = !self.flipped;
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0.2 options:0 animations:^{
        [self.view layoutIfNeeded];
    } completion:nil];
    [self markDirty:YES];
}
- (void)resetAll {
    self.cropNorm = CGRectMake(0, 0, 1, 1);
    self.quarterTurns = 0; self.flipped = NO; self.aspect = 0;
    self.straighten = 0; self.vertTilt = 0; self.horizTilt = 0;
    self.contentScale = 1; self.contentOffset = CGPointZero;
    self.angleSlider.value = 0; self.angleLabel.text = @"0°";
    [self applyRatioOpen:NO]; [self refreshModeCircles];
    if (self.isVideo) { self.startSlider.value = 0; self.endSlider.value = 1;
        [self updateTrimLabel]; }
    [self.view setNeedsLayout];
    [self markDirty:NO];
}
- (void)autoTapped { [self resetAll]; }
- (void)cancelTapped {
    // v4.08 user: cancel mid-edit exits directly, no confirm.
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)applyAspect:(CGFloat)aspect {
    self.aspect = aspect;
    if (aspect <= 0) { self.cropNorm = CGRectMake(0, 0, 1, 1); }
    else {
        CGSize ms = [self mediaSize];
        CGFloat w = 1, h = ms.width / aspect / ms.height;
        if (h > 1) { h = 1; w = aspect * ms.height / ms.width; }
        self.cropNorm = CGRectMake((1 - w) / 2, (1 - h) / 2, w, h);
    }
    [UIView animateWithDuration:0.3 animations:^{ [self drawCrop]; }];
    if (aspect > 0) [self showToast:@"宽高比已锁定"];
    [self markDirty:YES];
}
- (void)showAspectSheet {
    UIViewController *sheet = [[UIViewController alloc] init];
    // Clear so the native sheet glass material shows through
    // (fig2 bottom panel); follows system appearance.
    sheet.view.backgroundColor = [UIColor clearColor];
    UILabel *title = [[UILabel alloc] init];
    title.text = @"设置图片比例";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textAlignment = NSTextAlignmentCenter;
    title.tag = 1; [sheet.view addSubview:title];
    // v4.09: plain xmark like fig4, no glass. Crash root cause:
    // the old addTarget:sheet action:dismissViewControllerAnimated:
    // completion: -- UIControl passes (sender, event), so the
    // event object was treated as the completion block and
    // called -> flash-exit on tap. Only the UIAction below.
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark"
        withConfiguration:[UIImageSymbolConfiguration
            configurationWithPointSize:17 weight:UIImageSymbolWeightMedium]]
        forState:UIControlStateNormal];
    close.tintColor = [UIColor labelColor]; close.tag = 2;
    [sheet.view addSubview:close];
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.showsHorizontalScrollIndicator = NO; scroll.tag = 3;
    [sheet.view addSubview:scroll];
    NSArray *names = @[@"还原", @"自由", @"16:9", @"3:2", @"4:3", @"1:1",
                       @"3:4", @"2:3", @"9:16"];
    NSArray *vals = @[@-1, @0, @(16.0/9), @(3.0/2), @(4.0/3), @1,
                      @(3.0/4), @(2.0/3), @(9.0/16)];
    __weak typeof(self) ws = self;
    __weak UIViewController *weakSheet = sheet;
    CGFloat x = 12;
    for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:names[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        CGFloat v = [vals[i] doubleValue];
        BOOL selected = (v == 0 && self.aspect == 0) ||
                        (v > 0 && fabs(v - self.aspect) < 0.01);
        b.backgroundColor = selected ? [UIColor systemBlueColor]
                                     : [UIColor clearColor];
        [b setTitleColor:selected ? [UIColor whiteColor] : [UIColor labelColor]
                forState:UIControlStateNormal];
        b.layer.cornerRadius = 8; b.layer.cornerCurve = kCACornerCurveContinuous;
        b.layer.borderWidth = selected ? 0 : 1.5;
        b.layer.borderColor = [UIColor labelColor].CGColor;
        // v4.09: shrunk so all nine fit one row, no scrolling
        // to reach the right side (fig4 proportions).
        CGFloat widths[] = {36, 42, 44, 40, 40, 36, 30, 28, 36};
        CGFloat w = widths[i], h = 36;
        if (v > 0) h = MAX(34, MIN(56, w / v));
        if (v < 0) { b.layer.borderWidth = 0; }
        b.frame = CGRectMake(x, 70 - h / 2, w, h);
        x += w + 8;
        [b addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
            if (v < 0) [ws resetAll]; else [ws applyAspect:v];
            [weakSheet dismissViewControllerAnimated:YES completion:nil];
        }] forControlEvents:UIControlEventTouchUpInside];
        [scroll addSubview:b];
    }
    scroll.contentSize = CGSizeMake(x + 4, 140);
    [close addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
        [weakSheet dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 16.0, *)) {
        sheet.sheetPresentationController.detents = @[
            [UISheetPresentationControllerDetent customDetentWithIdentifier:@"ratio"
                resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> ctx) {
                    return 190;
                }]];
    } else {
        sheet.sheetPresentationController.detents =
            @[[UISheetPresentationControllerDetent mediumDetent]];
    }
    sheet.sheetPresentationController.prefersGrabberVisible = YES;
    // layout sheet subviews on appear via autoresizing-ish frames
    dispatch_async(dispatch_get_main_queue(), ^{
        CGRect sb = sheet.view.bounds;
        title.frame = CGRectMake(60, 18, sb.size.width - 120, 24);
        close.frame = CGRectMake(sb.size.width - 56, 12, 44, 44);
        scroll.frame = CGRectMake(0, 52, sb.size.width, 140);
    });
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)loadAmbient {
    __weak typeof(self) ws = self;
    void (^setImg)(UIImage *) = ^(UIImage *img) {
        if (!img) return;
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(32, 32), NO, 1);
        [img drawInRect:CGRectMake(0, 0, 32, 32)];
        UIImage *tiny = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        dispatch_async(dispatch_get_main_queue(), ^{ ws.ambientView.image = tiny; });
    };
    if (!self.isVideo) { setImg(self.imageView.image); return; }
    AVAssetImageGenerator *gen = [AVAssetImageGenerator
        assetImageGeneratorWithAsset:[AVURLAsset URLAssetWithURL:self.sourceURL options:nil]];
    gen.appliesPreferredTrackTransform = YES;
    [gen generateCGImagesAsynchronouslyForTimes:
        @[[NSValue valueWithCMTime:CMTimeMakeWithSeconds(0.1, 600)]]
        completionHandler:^(CMTime t, CGImageRef cg, CMTime a,
                            AVAssetImageGeneratorResult r, NSError *e) {
            if (cg) setImg([UIImage imageWithCGImage:cg]);
        }];
}
- (void)refreshToolSelection {
    for (NSInteger i = 0; i < (NSInteger)self.toolBtns.count; i++) {
        BOOL sel = i == self.selTool;
        UIColor *c = sel ? [UIColor labelColor] : [UIColor secondaryLabelColor];
        [(UIImageView *)[self.toolBtns[i] viewWithTag:401] setTintColor:c];
        UILabel *lb = (UILabel *)[self.toolBtns[i] viewWithTag:402];
        lb.textColor = c;
        lb.font = sel ? [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold]
                      : [UIFont systemFontOfSize:10];
    }
    [self.view setNeedsLayout];
}
- (CGFloat)currentRulerValue {
    return self.rulerMode == 0 ? self.straighten
         : self.rulerMode == 1 ? self.vertTilt : self.horizTilt;
}
- (void)refreshModeCircles {
    for (NSInteger i = 0; i < (NSInteger)self.modeBtns.count; i++) {
        UIButton *b = self.modeBtns[i];
        CGFloat v = [self currentRulerValue];
        if (i == self.rulerMode && v != 0) {
            [b setImage:nil forState:UIControlStateNormal];
            [b setTitle:[NSString stringWithFormat:@"%.0f", v]
               forState:UIControlStateNormal];
            b.layer.borderColor = [UIColor systemYellowColor].CGColor;
        } else {
            [b setTitle:nil forState:UIControlStateNormal];
            [b setImage:[self modeIcon:i] forState:UIControlStateNormal];
            b.layer.borderColor = [UIColor colorWithWhite:0 alpha:0.33].CGColor;
        }
    }
}
- (void)modeTapped:(UIButton *)b {
    if (b.tag == self.rulerMode) return;
    self.rulerMode = b.tag;
    [self refreshModeCircles];
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0.3 options:0 animations:^{
        [self.view layoutIfNeeded];
    } completion:nil];
    [self.view setNeedsLayout];
}
- (void)rulerPan:(UIPanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        self.rulerStartVal = [self currentRulerValue];
        self.adjusting = YES; [self drawCrop];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat dx = [g translationInView:self.rulerBox].x;
        CGFloat v = MAX(-45, MIN(45, round(self.rulerStartVal + dx / 6.0)));
        if (v == 0 && [self currentRulerValue] != 0) {
            UISelectionFeedbackGenerator *fb = [[UISelectionFeedbackGenerator alloc] init];
            [fb selectionChanged];
        }
        if (self.rulerMode == 0) self.straighten = v;
        else if (self.rulerMode == 1) self.vertTilt = v;
        else self.horizTilt = v;
        [self refreshModeCircles];
        [self.view setNeedsLayout];
        [self markDirty:YES];
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.adjusting = NO; [self drawCrop];
    }
}
- (void)buildRatioStrip {
    self.ratioStrip = [[UIScrollView alloc] init];
    self.ratioStrip.showsHorizontalScrollIndicator = NO;
    self.ratioStrip.hidden = YES; self.ratioStrip.userInteractionEnabled = NO;
    [self.view addSubview:self.ratioStrip];
    self.orientBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.orientBtn.tintColor = [UIColor labelColor];
    self.orientBtn.backgroundColor = [UIColor colorWithWhite:0.55 alpha:0.55];
    self.orientBtn.layer.cornerRadius = 8;
    self.orientBtn.layer.cornerCurve = kCACornerCurveContinuous;
    [self.orientBtn setImage:[UIImage systemImageNamed:@"rectangle.portrait"
        withConfiguration:[UIImageSymbolConfiguration
            configurationWithPointSize:17 weight:UIImageSymbolWeightRegular]]
        forState:UIControlStateNormal];
    [self.orientBtn setTitle:@"  ⇄" forState:UIControlStateNormal];
    [self.orientBtn setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [self.orientBtn addTarget:self action:@selector(orientTapped)
        forControlEvents:UIControlEventTouchUpInside];
    self.orientBtn.hidden = YES; self.orientBtn.userInteractionEnabled = NO;
    [self.view addSubview:self.orientBtn];
    NSArray *names = @[@"原始比例", @"自由", @"正方形", @"墙纸", @"9:16", @"4:5",
                       @"5:7", @"3:4", @"2:3", @"16:9", @"5:4", @"7:5", @"4:3", @"3:2"];
    CGSize ms = [self mediaSize];
    NSArray *vals = @[@(ms.width / MAX(1, ms.height)), @0, @1, @(9.0/19.5),
                      @(9.0/16), @(4.0/5), @(5.0/7), @(3.0/4), @(2.0/3),
                      @(16.0/9), @(5.0/4), @(7.0/5), @(4.0/3), @(3.0/2)];
    CGFloat x = 24;
    __weak typeof(self) ws = self;
    for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:names[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        [b setTitleColor:[UIColor secondaryLabelColor] forState:UIControlStateNormal];
        b.layer.cornerRadius = 14; b.layer.cornerCurve = kCACornerCurveContinuous;
        b.tag = 300 + i;
        CGSize sz = [names[i] sizeWithAttributes:
            @{NSFontAttributeName: b.titleLabel.font}];
        CGFloat w = sz.width + 26;
        b.frame = CGRectMake(x, 6, w, 32);
        x += w + 14;
        CGFloat v = [vals[i] doubleValue];
        [b addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
            [ws applyAspect:v];
            [ws refreshRatioSelection];
        }] forControlEvents:UIControlEventTouchUpInside];
        [self.ratioStrip addSubview:b];
    }
    self.ratioStrip.contentSize = CGSizeMake(x + 10, 44);
}
- (void)refreshRatioSelection {
    // vals duplicated for matching only
    CGSize ms = [self mediaSize];
    NSArray *vals = @[@(ms.width / MAX(1, ms.height)), @0, @1, @(9.0/19.5),
                      @(9.0/16), @(4.0/5), @(5.0/7), @(3.0/4), @(2.0/3),
                      @(16.0/9), @(5.0/4), @(7.0/5), @(4.0/3), @(3.0/2)];
    for (NSInteger i = 0; i < (NSInteger)vals.count; i++) {
        UIButton *b = [self.ratioStrip viewWithTag:300 + i];
        CGFloat v = [vals[i] doubleValue];
        BOOL sel = (v == 0 && self.aspect == 0) ||
                   (v > 0 && fabs(v - self.aspect) < 0.01);
        b.backgroundColor = sel ? [UIColor colorWithWhite:0.55 alpha:0.55]
                                : [UIColor clearColor];
        [b setTitleColor:sel ? [UIColor labelColor] : [UIColor secondaryLabelColor]
                forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:15
            weight:sel ? UIFontWeightSemibold : UIFontWeightMedium];
    }
}
// NOT named setRatioOpen: — that is the synthesized setter for the
// ratioOpen property, so self.ratioOpen = open inside re-entered
// this method infinitely (log: "ratio open start" repeated within
// the same millisecond until watchdog kill). That was the crash.
- (void)applyRatioOpen:(BOOL)open {
    @try { [self applyRatioOpenInner:open]; }
    @catch (NSException *e) {
        [LADiagnostics log:[NSString stringWithFormat:
            @"editor ratio exception %@ %@", e.name, e.reason]];
    }
}
- (void)applyRatioOpenInner:(BOOL)open {
    if (self.isVideo) open = NO;
    [LADiagnostics log:[NSString stringWithFormat:
        @"DANGER editor ratio %@ start", open ? @"open" : @"close"]];
    self.ratioOpen = open;
    [self refreshRatioSelection];
    // v4.05: hidden toggles, no spring alpha animation. The
    // v4.02-v4.04 crash was on exactly this path (crop tap also
    // lands here with open=NO) and survived @try/@catch, so it
    // was not an NSException; animating alpha of the ruler box
    // (slider + 41 ticks), mode circles and ratio strip over a
    // full-screen live frost + glass pill is the suspect chain
    // removed here. Restore a fade only after device confirms.
    self.ratioStrip.hidden = !open;
    self.orientBtn.hidden = !open;
    for (UIButton *mb in self.modeBtns) mb.hidden = open || self.isVideo;
    self.rulerBox.hidden = open || self.isVideo;
    self.ratioStrip.userInteractionEnabled = open;
    self.orientBtn.userInteractionEnabled = open;
    for (UIButton *mb in self.modeBtns) mb.userInteractionEnabled = !open;
    self.rulerBox.userInteractionEnabled = !open;
    [LADiagnostics log:@"editor ratio done"];
}
- (void)toggleRatio {
    self.selTool = 3;
    [self applyRatioOpen:!self.ratioOpen];
    [self refreshToolSelection];
}
- (void)orientTapped {
    if (self.aspect > 0) [self applyAspect:1.0 / self.aspect];
    [self refreshRatioSelection];
}
- (void)showToast:(NSString *)text {
    self.toastLabel.text = text;
    UIView *tg = [self.view viewWithTag:121];
    [UIView animateWithDuration:0.25 animations:^{
        self.toastLabel.alpha = 1; tg.alpha = 1; }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            UIView *tg2 = [self.view viewWithTag:121];
            [UIView animateWithDuration:0.3 animations:^{
                self.toastLabel.alpha = 0; tg2.alpha = 0; }];
        });
}
- (NSURL *)tempURL:(NSString *)ext {
    return [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:
            @"edited-%@.%@", NSUUID.UUID.UUIDString, ext]]];
}
- (void)doneTapped {
    self.doneBtn.enabled = NO;
    if (self.isVideo) [self exportVideo];
    else [self exportImage];
}
- (void)finishSave:(NSURL *)url {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (url && self.onSave) self.onSave(url);
        [self dismissViewControllerAnimated:YES completion:nil];
    });
}
- (void)exportImage {
    NSURL *src = self.sourceURL;
    CGRect crop = [self effectiveCropNorm];
    NSInteger turns = self.quarterTurns;
    BOOL flipped = self.flipped;
    CGFloat straighten = self.straighten;
    CGFloat vert = self.vertTilt, horiz = self.horizTilt;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *img = [UIImage imageWithContentsOfFile:src.path];
        if (!img) { [self finishSave:nil]; return; }
        // normalize orientation
        UIGraphicsBeginImageContextWithOptions(img.size, NO, img.scale);
        [img drawInRect:CGRectMake(0, 0, img.size.width, img.size.height)];
        img = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        CGFloat angle = turns * M_PI_2 + straighten * M_PI / 180.0;
        if (angle != 0 || flipped) {
            CGSize s = img.size;
            CGRect box = CGRectApplyAffineTransform(
                CGRectMake(0, 0, s.width, s.height),
                CGAffineTransformMakeRotation(angle));
            CGSize out = CGSizeMake(fabs(box.size.width), fabs(box.size.height));
            UIGraphicsBeginImageContextWithOptions(out, NO, img.scale);
            CGContextRef ctx = UIGraphicsGetCurrentContext();
            CGContextTranslateCTM(ctx, out.width / 2, out.height / 2);
            CGContextRotateCTM(ctx, angle);
            if (flipped) CGContextScaleCTM(ctx, -1, 1);
            [img drawInRect:CGRectMake(-s.width / 2, -s.height / 2,
                                       s.width, s.height)];
            img = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
        }
        if (vert != 0 || horiz != 0) {
            CIImage *ci = [CIImage imageWithCGImage:img.CGImage];
            CGFloat W = img.size.width * img.scale, H = img.size.height * img.scale;
            CGFloat vx = vert * 0.004 * W, hy = horiz * 0.004 * H;
            CIFilter *f = [CIFilter filterWithName:@"CIPerspectiveTransform"];
            [f setValue:ci forKey:kCIInputImageKey];
            [f setValue:[CIVector vectorWithX:vx Y:H] forKey:@"inputTopLeft"];
            [f setValue:[CIVector vectorWithX:W - vx Y:H] forKey:@"inputTopRight"];
            [f setValue:[CIVector vectorWithX:-vx Y:0] forKey:@"inputBottomLeft"];
            [f setValue:[CIVector vectorWithX:W + vx Y:0] forKey:@"inputBottomRight"];
            CIContext *ctx = [CIContext contextWithOptions:nil];
            CGImageRef outCG = [ctx createCGImage:f.outputImage
                fromRect:CGRectMake(0, 0, W, H)];
            if (outCG) {
                img = [UIImage imageWithCGImage:outCG scale:img.scale
                                    orientation:UIImageOrientationUp];
                CGImageRelease(outCG);
            }
            (void)hy;
        }
        CGRect px = CGRectMake(img.size.width * crop.origin.x * img.scale,
                               img.size.height * crop.origin.y * img.scale,
                               img.size.width * crop.size.width * img.scale,
                               img.size.height * crop.size.height * img.scale);
        CGImageRef cg = CGImageCreateWithImageInRect(img.CGImage, px);
        if (cg) {
            img = [UIImage imageWithCGImage:cg scale:img.scale
                                orientation:UIImageOrientationUp];
            CGImageRelease(cg);
        }
        NSData *data = UIImageJPEGRepresentation(img, 0.92);
        NSURL *out = [self tempURL:@"jpg"];
        [data writeToURL:out atomically:YES];
        [self finishSave:out];
    });
}
- (void)exportVideo {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.sourceURL options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) { [self finishSave:nil]; return; }
    CGSize natural = CGSizeApplyAffineTransform(track.naturalSize,
                                               track.preferredTransform);
    natural = CGSizeMake(fabs(natural.width), fabs(natural.height));
    CGRect cropPx = CGRectMake(natural.width * [self effectiveCropNorm].origin.x,
                               natural.height * [self effectiveCropNorm].origin.y,
                               natural.width * [self effectiveCropNorm].size.width,
                               natural.height * [self effectiveCropNorm].size.height);
    CGSize render = cropPx.size;
    if (self.quarterTurns % 2) render = CGSizeMake(render.height, render.width);
    render.width = MAX(2, floor(render.width / 2) * 2);
    render.height = MAX(2, floor(render.height / 2) * 2);
    AVMutableComposition *comp = [AVMutableComposition composition];
    double start = self.startSlider.value * self.duration;
    double end = self.endSlider.value * self.duration;
    CMTimeRange range = CMTimeRangeMake(CMTimeMakeWithSeconds(start, 600),
        CMTimeMakeWithSeconds(MAX(0.1, end - start), 600));
    AVMutableCompositionTrack *vt = [comp addMutableTrackWithMediaType:AVMediaTypeVideo
        preferredTrackID:kCMPersistentTrackID_Invalid];
    [vt insertTimeRange:range ofTrack:track atTime:kCMTimeZero error:nil];
    AVAssetTrack *at = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (at) {
        AVMutableCompositionTrack *ct = [comp addMutableTrackWithMediaType:AVMediaTypeAudio
            preferredTrackID:kCMPersistentTrackID_Invalid];
        [ct insertTimeRange:range ofTrack:at atTime:kCMTimeZero error:nil];
    }
    AVMutableVideoComposition *vc = [AVMutableVideoComposition videoComposition];
    vc.renderSize = render;
    vc.frameDuration = CMTimeMake(1, 30);
    AVMutableVideoCompositionInstruction *ins =
        [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    ins.timeRange = CMTimeRangeMake(kCMTimeZero, comp.duration);
    AVMutableVideoCompositionLayerInstruction *layer =
        [AVMutableVideoCompositionLayerInstruction
            videoCompositionLayerInstructionWithAssetTrack:vt];
    // preferred -> crop translate -> flip/rotate about render centre
    CGAffineTransform t = track.preferredTransform;
    t = CGAffineTransformConcat(t,
        CGAffineTransformMakeTranslation(-cropPx.origin.x, -cropPx.origin.y));
    CGFloat angle = self.quarterTurns * M_PI_2;
    CGAffineTransform centre = CGAffineTransformMakeTranslation(
        render.width / 2, render.height / 2);
    CGAffineTransform rot = CGAffineTransformMakeRotation(angle);
    if (self.flipped) rot = CGAffineTransformScale(rot, -1, 1);
    CGAffineTransform back = CGAffineTransformMakeTranslation(
        -cropPx.size.width / 2, -cropPx.size.height / 2);
    t = CGAffineTransformConcat(t, back);
    t = CGAffineTransformConcat(t, rot);
    t = CGAffineTransformConcat(t, centre);
    [layer setTransform:t atTime:kCMTimeZero];
    ins.layerInstructions = @[layer];
    vc.instructions = @[ins];
    NSURL *out = [self tempURL:@"mp4"];
    AVAssetExportSession *ex = [[AVAssetExportSession alloc]
        initWithAsset:comp presetName:AVAssetExportPresetHighestQuality];
    ex.outputURL = out;
    ex.outputFileType = AVFileTypeMPEG4;
    ex.videoComposition = vc;
    ex.shouldOptimizeForNetworkUse = YES;
    [ex exportAsynchronouslyWithCompletionHandler:^{
        [self finishSave:ex.status == AVAssetExportSessionStatusCompleted ? out : nil];
    }];
}
@end

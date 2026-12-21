#import "LAEditor.h"
#import "LAUI.h"
#import <AVFoundation/AVFoundation.h>

// v4.01 first editor. Measured from references (1320px, /3=pt):
// cancel/done capsules 86x34, auto 72x28, dots 50, bottom tool
// pill 218x64 (icon 24, label 11), ruler above pill; ratio sheet
// title 17 semibold, chips 36-64 high, selected system blue.
@interface LAEditorViewController ()
@property (nonatomic, strong) NSURL *sourceURL;
@property (nonatomic, assign) BOOL isVideo;
@property (nonatomic, strong) UIView *mediaWrap;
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
@end

@implementation LAEditorViewController
- (instancetype)initWithSourceURL:(NSURL *)url isVideo:(BOOL)isVideo {
    if ((self = [super init])) {
        _sourceURL = url; _isVideo = isVideo;
        _cropNorm = CGRectMake(0, 0, 1, 1);
        _toolBtns = [NSMutableArray array];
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
    b.backgroundColor = [UIColor secondarySystemBackgroundColor];
    b.layer.cornerRadius = 17; b.layer.cornerCurve = kCACornerCurveContinuous;
    b.layer.borderWidth = 0.5;
    b.layer.borderColor = [UIColor separatorColor].CGColor;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.mediaWrap = [[UIView alloc] init];
    self.mediaWrap.clipsToBounds = NO;
    [self.view addSubview:self.mediaWrap];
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
        self.imageView = [[UIImageView alloc] initWithImage:
            [UIImage imageWithContentsOfFile:self.sourceURL.path]];
        self.imageView.contentMode = UIViewContentModeScaleAspectFill;
        self.imageView.clipsToBounds = YES;
        [self.mediaWrap addSubview:self.imageView];
    }
    self.cropOverlay = [[UIView alloc] init];
    self.cropOverlay.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.cropOverlay];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(cropPan:)];
    [self.cropOverlay addGestureRecognizer:pan];

    UIButton *cancel = [self capsule:@"取消" action:@selector(cancelTapped)];
    cancel.tag = 101; [self.view addSubview:cancel];
    self.doneBtn = [self capsule:@"完成" action:@selector(doneTapped)];
    self.doneBtn.tag = 102; self.doneBtn.enabled = NO;
    [self.view addSubview:self.doneBtn];
    UIButton *autoBtn = [self capsule:@"自动" action:@selector(autoTapped)];
    autoBtn.tag = 103;
    [autoBtn setImage:[UIImage systemImageNamed:@"crop"] forState:UIControlStateNormal];
    autoBtn.tintColor = [UIColor secondaryLabelColor];
    [autoBtn setTitleColor:[UIColor secondaryLabelColor] forState:UIControlStateNormal];
    autoBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [self.view addSubview:autoBtn];
    UIButton *dots = [UIButton buttonWithType:UIButtonTypeSystem];
    dots.tag = 104;
    [dots setImage:[UIImage systemImageNamed:@"ellipsis"] forState:UIControlStateNormal];
    dots.tintColor = [UIColor labelColor];
    dots.backgroundColor = [UIColor secondarySystemBackgroundColor];
    dots.layer.cornerRadius = 25; dots.layer.cornerCurve = kCACornerCurveContinuous;
    dots.menu = [UIMenu menuWithTitle:@"" children:@[
        [UIAction actionWithTitle:@"还原" image:[UIImage systemImageNamed:@"arrow.counterclockwise"]
                       identifier:nil handler:^(__kindof UIAction *a) { [self resetAll]; }]]];
    dots.showsMenuAsPrimaryAction = YES;
    [self.view addSubview:dots];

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
    self.angleSlider.minimumValue = -45; self.angleSlider.maximumValue = 45;
    self.angleSlider.tintColor = [UIColor systemYellowColor];
    [self.angleSlider addTarget:self action:@selector(angleChanged)
               forControlEvents:UIControlEventValueChanged];
    [self.rulerBox addSubview:self.angleSlider];
    for (int i = 0; i <= 40; i++) {
        UIView *tick = [[UIView alloc] init];
        tick.backgroundColor = i == 20 ? [UIColor systemYellowColor]
                                       : [UIColor tertiaryLabelColor];
        tick.tag = 200 + i;
        [self.rulerBox addSubview:tick];
    }
    self.rulerBox.hidden = self.isVideo;

    self.trimBox = [[UIView alloc] init]; self.trimBox.tag = 111;
    [self.view addSubview:self.trimBox];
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
    UIVisualEffectView *pill = LAGlassView(32, YES);
    pill.tag = 120;
    [self.view addSubview:pill];
    NSArray *tools = self.isVideo
        ? @[@[@"时长", @"timeline.selection"], @[@"裁切", @"crop"],
            @[@"旋转", @"rotate.right"], @[@"翻转", @"arrow.left.and.right.righttriangle.left.righttriangle.right"]]
        : @[@[@"旋转", @"rotate.right"],
            @[@"翻转", @"arrow.left.and.right.righttriangle.left.righttriangle.right"],
            @[@"裁切", @"crop"], @[@"比例", @"rectangle.on.rectangle"]];
    for (NSInteger i = 0; i < (NSInteger)tools.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = i;
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
            configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
        [b setImage:[UIImage systemImageNamed:tools[i][1] withConfiguration:cfg]
           forState:UIControlStateNormal];
        [b setTitle:tools[i][0] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        b.tintColor = [UIColor labelColor];
        [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
        UIButtonConfiguration *bc = [UIButtonConfiguration plainButtonConfiguration];
        bc.imagePlacement = NSDirectionalRectEdgeTop;
        bc.imagePadding = 4;
        b.configuration = bc;
        [b addTarget:self action:@selector(toolTapped:)
    forControlEvents:UIControlEventTouchUpInside];
        [pill.contentView addSubview:b];
        [self.toolBtns addObject:b];
    }
    [self markDirty:NO];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.isVideo) [self.player play];
}
- (CGSize)mediaSize {
    if (self.isVideo) {
        AVAssetTrack *t = [[AVURLAsset URLAssetWithURL:self.sourceURL options:nil]
            tracksWithMediaType:AVMediaTypeVideo].firstObject;
        CGSize s = t ? CGSizeApplyAffineTransform(t.naturalSize, t.preferredTransform)
                     : CGSizeMake(3, 4);
        return CGSizeMake(fabs(s.width), fabs(s.height));
    }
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
    [self.view viewWithTag:103].frame =
        CGRectMake((b.size.width - 76) / 2, top + 58, 76, 28);
    [self.view viewWithTag:104].frame =
        CGRectMake(b.size.width - 70, top + 48, 50, 50);
    CGFloat pillW = MIN(300, b.size.width - 80);
    UIVisualEffectView *pill = [self.view viewWithTag:120];
    pill.frame = CGRectMake((b.size.width - pillW) / 2,
                            b.size.height - bottom - 76, pillW, 64);
    CGFloat tw = pillW / MAX(1, (NSInteger)self.toolBtns.count);
    for (NSInteger i = 0; i < (NSInteger)self.toolBtns.count; i++)
        self.toolBtns[i].frame = CGRectMake(i * tw, 0, tw, 64);
    CGFloat rulerY = pill.frame.origin.y - 74;
    self.rulerBox.frame = CGRectMake(24, rulerY, b.size.width - 48, 58);
    self.angleLabel.frame = CGRectMake(0, 0, self.rulerBox.bounds.size.width, 16);
    self.angleSlider.frame = CGRectMake(0, 34, self.rulerBox.bounds.size.width, 24);
    for (int i = 0; i <= 40; i++) {
        UIView *tick = [self.rulerBox viewWithTag:200 + i];
        CGFloat x = self.rulerBox.bounds.size.width * i / 40.0;
        tick.frame = CGRectMake(x - 0.75, 20, 1.5, i % 5 == 0 ? 14 : 9);
    }
    self.trimBox.frame = CGRectMake(24, rulerY - 14, b.size.width - 48, 72);
    self.trimLabel.frame = CGRectMake(0, 0, self.trimBox.bounds.size.width, 16);
    self.startSlider.frame = CGRectMake(0, 18, self.trimBox.bounds.size.width, 24);
    self.endSlider.frame = CGRectMake(0, 44, self.trimBox.bounds.size.width, 24);
    // Media fits between auto row and ruler, never under bars.
    CGRect avail = CGRectMake(12, top + 106, b.size.width - 24,
                              rulerY - top - 118);
    CGSize ms = [self mediaSize];
    if (self.quarterTurns % 2) ms = CGSizeMake(ms.height, ms.width);
    CGFloat k = MIN(avail.size.width / ms.width, avail.size.height / ms.height);
    CGSize fit = CGSizeMake(ms.width * k, ms.height * k);
    self.mediaRect = CGRectMake((b.size.width - fit.width) / 2,
        avail.origin.y + (avail.size.height - fit.height) / 2, fit.width, fit.height);
    self.mediaWrap.frame = self.mediaRect;
    self.imageView.frame = self.mediaWrap.bounds;
    self.playerLayer.frame = self.mediaWrap.bounds;
    CGAffineTransform t = CGAffineTransformMakeRotation(
        self.quarterTurns * M_PI_2 + self.straighten * M_PI / 180.0);
    if (self.flipped) t = CGAffineTransformScale(t, -1, 1);
    self.mediaWrap.transform = t;
    self.cropOverlay.frame = self.mediaRect;
    [self drawCrop];
}
- (CGRect)cropRectInOverlay {
    CGRect r = self.cropOverlay.bounds;
    return CGRectMake(r.size.width * self.cropNorm.origin.x,
                      r.size.height * self.cropNorm.origin.y,
                      r.size.width * self.cropNorm.size.width,
                      r.size.height * self.cropNorm.size.height);
}
- (void)drawCrop {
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
    border.strokeColor = [UIColor whiteColor].CGColor;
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
    grid.strokeColor = [UIColor colorWithWhite:1 alpha:0.5].CGColor;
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
        h.path = p.CGPath; h.strokeColor = [UIColor whiteColor].CGColor;
        h.fillColor = nil; h.lineWidth = 3;
        [self.cropOverlay.layer addSublayer:h];
    }
}
- (void)markDirty:(BOOL)d {
    self.dirty = d;
    self.doneBtn.enabled = d;
}
- (void)cropPan:(UIPanGestureRecognizer *)g {
    CGPoint p = [g locationInView:self.cropOverlay];
    CGRect c = [self cropRectInOverlay];
    if (g.state == UIGestureRecognizerStateBegan) {
        self.dragStart = p; self.dragCrop = self.cropNorm;
        CGPoint corners[4] = {c.origin, {CGRectGetMaxX(c), c.origin.y},
            {c.origin.x, CGRectGetMaxY(c)}, {CGRectGetMaxX(c), CGRectGetMaxY(c)}};
        self.dragMode = CGRectContainsPoint(c, p) ? 1 : 0;
        for (int i = 0; i < 4; i++)
            if (hypot(p.x - corners[i].x, p.y - corners[i].y) < 36)
                self.dragMode = 2 + i;
    } else if (g.state == UIGestureRecognizerStateChanged && self.dragMode) {
        CGFloat dx = (p.x - self.dragStart.x) / MAX(1, self.cropOverlay.bounds.size.width);
        CGFloat dy = (p.y - self.dragStart.y) / MAX(1, self.cropOverlay.bounds.size.height);
        CGRect n = self.dragCrop;
        if (self.dragMode == 1) {
            n.origin.x += dx; n.origin.y += dy;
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
    }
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
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    NSInteger i = b.tag;
    if (self.isVideo) {
        if (i == 0) { // 时长
            self.trimBox.hidden = NO;
            return;
        }
        if (i == 1) { self.trimBox.hidden = YES; return; } // 裁切: drag frame
        if (i == 2) [self rotate];
        if (i == 3) [self flip];
    } else {
        if (i == 0) [self rotate];
        if (i == 1) [self flip];
        if (i == 2) { /* crop frame already active */ }
        if (i == 3) [self showAspectSheet];
    }
}
- (void)rotate {
    self.quarterTurns = (self.quarterTurns + 1) % 4;
    self.cropNorm = CGRectMake(0, 0, 1, 1); self.aspect = 0;
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0.2 options:0 animations:^{
        [self.view layoutIfNeeded];
    } completion:nil];
    [self.view setNeedsLayout];
    [self markDirty:YES];
}
- (void)flip {
    self.flipped = !self.flipped;
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0.2 options:0 animations:^{
        [self.view layoutIfNeeded];
    } completion:nil];
    [self.view setNeedsLayout];
    [self markDirty:YES];
}
- (void)resetAll {
    self.cropNorm = CGRectMake(0, 0, 1, 1);
    self.quarterTurns = 0; self.flipped = NO; self.aspect = 0;
    self.straighten = 0; self.angleSlider.value = 0;
    self.angleLabel.text = @"0°";
    if (self.isVideo) { self.startSlider.value = 0; self.endSlider.value = 1;
        [self updateTrimLabel]; }
    [self.view setNeedsLayout];
    [self markDirty:NO];
}
- (void)autoTapped { [self resetAll]; }
- (void)cancelTapped {
    if (!self.dirty) { [self dismissViewControllerAnimated:YES completion:nil]; return; }
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"放弃编辑？" message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:@"放弃" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *x) { [self dismissViewControllerAnimated:YES completion:nil]; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"继续编辑" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect =
        CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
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
    [self markDirty:YES];
}
- (void)showAspectSheet {
    UIViewController *sheet = [[UIViewController alloc] init];
    sheet.view.backgroundColor = [UIColor systemBackgroundColor];
    UILabel *title = [[UILabel alloc] init];
    title.text = @"设置图片比例";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textAlignment = NSTextAlignmentCenter;
    title.tag = 1; [sheet.view addSubview:title];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = [UIColor labelColor]; close.tag = 2;
    [close addTarget:sheet action:@selector(dismissViewControllerAnimated:completion:)
    forControlEvents:UIControlEventTouchUpInside];
    // target above needs args; use block via action below instead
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
    CGFloat x = 16;
    for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:names[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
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
        CGFloat w = 52, h = 36;
        if (v > 0) { h = MIN(64, MAX(36, 52 / v)); w = h * v; if (w < 40) w = 40; }
        b.frame = CGRectMake(x, 70 - h / 2, w, h);
        x += w + 12;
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
    CGRect crop = self.cropNorm;
    NSInteger turns = self.quarterTurns;
    BOOL flipped = self.flipped;
    CGFloat straighten = self.straighten;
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
    CGRect cropPx = CGRectMake(natural.width * self.cropNorm.origin.x,
                               natural.height * self.cropNorm.origin.y,
                               natural.width * self.cropNorm.size.width,
                               natural.height * self.cropNorm.size.height);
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

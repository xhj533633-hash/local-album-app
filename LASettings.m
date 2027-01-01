#import "LASettings.h"
#import "LAStore.h"
#import "LAUI.h"
#import "LAAppSettings.h"
#import "LAPreviewCache.h"
#import "LADiagnostics.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Photos/Photos.h>
#import <objc/runtime.h>

// Settings centre (handoff doc 4.6). Group structure follows the
// doc: 缩略图 / 查看器 / 侧边栏 / 一般 / 资料库 / 安全与隐私 / 数据 /
// 指南， × top-right closes. Only settings the app can truly honour
// are present — every switch/menu writes LAAppSettings and takes
// effect immediately (Root observes the change notification).
// Unsupported doc items (rating/flags, smart albums, external/system
// libraries, sync, connected accounts, editor, licence/IAP,
// Spotlight, keywords) are deliberately absent, not fake switches.

@interface LAGuideViewController : UIViewController
@end
@implementation LAGuideViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"使用指南";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    UITextView *text = [[UITextView alloc] init];
    text.editable = NO;
    text.font = LAFont(UIFontTextStyleBody);
    text.adjustsFontForContentSizeCategory = YES;
    text.textColor = [UIColor labelColor];
    text.backgroundColor = [UIColor clearColor];
    text.textContainerInset = UIEdgeInsetsMake(16, 16, 32, 16);
    text.translatesAutoresizingMaskIntoConstraints = NO;
    text.text =
        @"分享存入\n"
        @"在系统相册或其他 App 里点分享，选择「本地相册」，再选一个相册（或未分类）即可存入本地图库。存入的是副本，不进系统相册、不上传。也可以在 App 内点右上角导入按钮，从系统相册、文件或剪贴板导入。\n\n"
        @"相册像文件夹\n"
        @"一张照片同时只属于一个相册，归类就是移动。侧边栏管理所有照片、最近删除、本地相册和私密相册；没归入相册的照片在「所有照片」里，删除普通相册时照片回到未分类，不会被删。\n\n"
        @"私密相册\n"
        @"私密相册用密码和 Face ID 保护，不会出现在所有照片里。进后台按「安全与隐私」里的自动锁定档位锁定，侧边栏红色锁可手动锁定。伪密码只显示伪空间的私密相册。在设置里隐藏私密分区后，三击侧边栏可以把它呼回来。忘记密码将无法打开私密相册。\n\n"
        @"手势速查\n"
        @"• 边缘右滑或点左上角按钮：打开侧边栏，点面板外关闭\n"
        @"• 双指捏合网格：改列数（1~8 列，只对当前相册生效）\n"
        @"• 长按照片：进入多选，横向拖动扫选一排\n"
        @"• 点照片：飞入大图；下滑：跟手关闭\n"
        @"• 大图单击：控件→底部文件名→点文件名全屏；双击：以点击点为中心放大\n"
        @"• 大图左右滑换图，底部胶片条可拖动选图\n"
        @"• 点右上相册徽章：打开相册栏，点相册即移动当前照片\n\n"
        @"备份与数据警告\n"
        @"本地图库只存在本 App 的容器里。删除 App 会同时删除本地图库的全部数据，无法恢复。重要内容请先在「数据」里备份本地库，或分享/存回系统相册。备份文件不含私密相册密码，恢复是合并导入，不会覆盖或删除现有数据。";
    [self.view addSubview:text];
    [NSLayoutConstraint activateConstraints:@[
        [text.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [text.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [text.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [text.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}
@end


// v3.84: bottom-third sheet, sliders live-preview on the real
// grid above (no colour tiles). v4.47: spacing split into
// 左右距离 (between columns) and 上下距离 (between rows),
// each 0..24pt, plus 圆角. v4.50: 左右边距 (screen side gaps)
// 0..24pt -- until its slider is dragged it stays derived
// clamp(左右距离+4,2,16) exactly as before and nothing is
// stored; dragging it stores an independent per-album value.
// 恢复默认 clears it back to derived. Per-album scope only;
// defaults 8/8/derived(12)/8. 确定 saves, 取消 restores.
@interface LASpacingCornerViewController ()
@property (nonatomic, strong) UISlider *horizontalSlider;
@property (nonatomic, strong) UISlider *verticalSlider;
@property (nonatomic, strong) UISlider *sideMarginSlider;
@property (nonatomic, strong) UISlider *cornerSlider;
@property (nonatomic, strong) UILabel *horizontalValue;
@property (nonatomic, strong) UILabel *verticalValue;
@property (nonatomic, strong) UILabel *sideMarginValue;
@property (nonatomic, strong) UILabel *cornerValue;
@property (nonatomic, assign) BOOL sideMarginTouched;
@property (nonatomic, assign) BOOL pendingRestoreDefault;
@property (nonatomic, assign) BOOL finished;
@end
@implementation LASpacingCornerViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"间距和圆角";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"取消" style:UIBarButtonItemStylePlain
               target:self action:@selector(cancelTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"确定" style:UIBarButtonItemStyleDone
               target:self action:@selector(doneTapped)];
    LAAppSettings *s = [LAAppSettings sharedSettings];
    UILabel *hl = [self label:@"左右距离"];
    UILabel *vl = [self label:@"上下距离"];
    UILabel *ml = [self label:@"左右边距"];
    UILabel *cl = [self label:@"圆角"];
    self.horizontalValue = [self label:@""];
    self.verticalValue = [self label:@""];
    self.sideMarginValue = [self label:@""];
    self.cornerValue = [self label:@""];
    for (UILabel *v in @[self.horizontalValue, self.verticalValue,
                         self.sideMarginValue, self.cornerValue])
        v.textAlignment = NSTextAlignmentRight;
    self.horizontalSlider = [self sliderWithMax:24
        value:[s gridHorizontalSpacingValueForScopeKey:self.scopeKey]];
    self.verticalSlider = [self sliderWithMax:24
        value:[s gridVerticalSpacingValueForScopeKey:self.scopeKey]];
    // Shows the effective margin (explicit override if this
    // album has one, else the derived value); dragging it is
    // what makes it independent (sideMarginTouched).
    self.sideMarginSlider = [self sliderWithMax:24
        value:[s gridSideMarginValueForScopeKey:self.scopeKey]];
    // An album already adjusted opens independent; only a
    // never-adjusted album follows the derived margin.
    self.sideMarginTouched =
        [s hasGridSideMarginOverrideForScopeKey:self.scopeKey];
    [self.sideMarginSlider removeTarget:self
                                 action:@selector(sliderDragged)
                       forControlEvents:UIControlEventValueChanged];
    [self.sideMarginSlider addTarget:self
                              action:@selector(sideMarginDragged)
                    forControlEvents:UIControlEventValueChanged];
    self.cornerSlider = [self sliderWithMax:32
        value:[s thumbCornerValueForScopeKey:self.scopeKey]];
    UIButton *restore = [UIButton buttonWithType:UIButtonTypeSystem];
    [restore setTitle:@"恢复默认" forState:UIControlStateNormal];
    restore.titleLabel.font = LAFont(UIFontTextStyleBody);
    [restore addTarget:self action:@selector(restoreDefaultTapped)
      forControlEvents:UIControlEventTouchUpInside];
    restore.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:restore];
    for (UIView *v in @[hl, vl, ml, cl, self.horizontalValue,
                        self.verticalValue, self.sideMarginValue,
                        self.cornerValue])
        [self.view addSubview:v];
    for (UIView *v in @[hl, vl, ml, cl, self.horizontalValue,
                        self.verticalValue, self.sideMarginValue,
                        self.cornerValue,
                        self.horizontalSlider, self.verticalSlider,
                        self.sideMarginSlider, self.cornerSlider])
        v.translatesAutoresizingMaskIntoConstraints = NO;
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [hl.topAnchor constraintEqualToAnchor:g.topAnchor constant:12],
        [hl.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.horizontalValue.topAnchor constraintEqualToAnchor:hl.topAnchor],
        [self.horizontalValue.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.horizontalSlider.topAnchor constraintEqualToAnchor:hl.bottomAnchor constant:2],
        [self.horizontalSlider.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.horizontalSlider.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [vl.topAnchor constraintEqualToAnchor:self.horizontalSlider.bottomAnchor constant:10],
        [vl.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.verticalValue.topAnchor constraintEqualToAnchor:vl.topAnchor],
        [self.verticalValue.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.verticalSlider.topAnchor constraintEqualToAnchor:vl.bottomAnchor constant:2],
        [self.verticalSlider.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.verticalSlider.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [ml.topAnchor constraintEqualToAnchor:self.verticalSlider.bottomAnchor constant:10],
        [ml.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.sideMarginValue.topAnchor constraintEqualToAnchor:ml.topAnchor],
        [self.sideMarginValue.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.sideMarginSlider.topAnchor constraintEqualToAnchor:ml.bottomAnchor constant:2],
        [self.sideMarginSlider.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.sideMarginSlider.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [cl.topAnchor constraintEqualToAnchor:self.sideMarginSlider.bottomAnchor constant:10],
        [cl.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.cornerValue.topAnchor constraintEqualToAnchor:cl.topAnchor],
        [self.cornerValue.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.cornerSlider.topAnchor constraintEqualToAnchor:cl.bottomAnchor constant:2],
        [self.cornerSlider.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.cornerSlider.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [restore.topAnchor constraintEqualToAnchor:self.cornerSlider.bottomAnchor constant:10],
        [restore.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [restore.heightAnchor constraintGreaterThanOrEqualToConstant:44],
    ]];
    [self sliderChanged];
}
- (UISlider *)sliderWithMax:(CGFloat)max value:(CGFloat)value {
    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = 0;
    slider.maximumValue = max;
    slider.value = value;
    slider.continuous = YES;
    [slider addTarget:self action:@selector(sliderDragged)
     forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:slider];
    return slider;
}
- (UILabel *)label:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = LAFont(UIFontTextStyleBody);
    l.adjustsFontForContentSizeCategory = YES;
    l.textColor = [UIColor labelColor];
    return l;
}
- (void)sliderDragged {
    self.pendingRestoreDefault = NO;
    [self sliderChanged];
}
- (void)sideMarginDragged {
    self.pendingRestoreDefault = NO;
    self.sideMarginTouched = YES;
    [self sliderChanged];
}
- (void)sliderChanged {
    self.horizontalValue.text = [NSString stringWithFormat:@"%.1f pt",
        self.horizontalSlider.value];
    self.verticalValue.text = [NSString stringWithFormat:@"%.1f pt",
        self.verticalSlider.value];
    if (!self.sideMarginTouched)
        // Untouched: follow the derived margin live as the
        // horizontal spacing moves, exactly the old behaviour.
        self.sideMarginSlider.value =
            MIN(16, MAX(2, self.horizontalSlider.value + 4));
    self.sideMarginValue.text = [NSString stringWithFormat:@"%.1f pt",
        self.sideMarginSlider.value];
    self.cornerValue.text = [NSString stringWithFormat:@"%.1f pt",
        self.cornerSlider.value];
    if (self.onPreview) self.onPreview(self.horizontalSlider.value,
                                       self.verticalSlider.value,
                                       self.sideMarginTouched
                                           ? @(self.sideMarginSlider.value)
                                           : nil,
                                       self.cornerSlider.value);
}
- (void)restoreDefaultTapped {
    self.pendingRestoreDefault = YES;
    self.sideMarginTouched = NO; // back to derived (12 at h=8)
    self.horizontalSlider.value = 8;
    self.verticalSlider.value = 8;
    self.cornerSlider.value = 8;
    [self sliderChanged];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (!self.finished && self.isBeingDismissed && self.onCancel)
        self.onCancel();
}
- (void)cancelTapped {
    self.finished = YES;
    if (self.onCancel) self.onCancel();
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)doneTapped {
    LAAppSettings *s = [LAAppSettings sharedSettings];
    self.finished = YES;
    CGFloat h = self.pendingRestoreDefault ? 8 : self.horizontalSlider.value;
    CGFloat v = self.pendingRestoreDefault ? 8 : self.verticalSlider.value;
    CGFloat c = self.pendingRestoreDefault ? 8 : self.cornerSlider.value;
    // nil = untouched or restore-default: store no explicit
    // margin, the derived inset keeps applying.
    NSNumber *m = (!self.pendingRestoreDefault &&
                   self.sideMarginTouched)
        ? @(self.sideMarginSlider.value) : nil;
    if (self.scopeKey.length) {
        [s setGridHorizontalSpacingValue:h
                    verticalSpacingValue:v
                         sideMarginValue:m
                        thumbCornerValue:c
                             forScopeKey:self.scopeKey];
    } else {
        s.gridHorizontalSpacingValue = h;
        s.gridVerticalSpacingValue = v;
        s.thumbCornerValue = c;
    }
    if (self.onDone) self.onDone();
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

// v4.55: 自动滚动速度调节页。预览区是一面占位缩略图墙，
// 按当前速度真实滚动（CADisplayLink 按 dt 推进，与网格
// 自动滚动同一算法），拖滑杆即时变速并持久化。
@interface LAZoneSpeedViewController : UIViewController
@property (nonatomic, strong) UIView *previewClip;
@property (nonatomic, strong) UIView *previewContent;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, assign) CFTimeInterval lastTick;
@property (nonatomic, assign) CGFloat offsetY;
@end
@implementation LAZoneSpeedViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"自动滚动速度";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    // Preview card
    self.previewClip = [[UIView alloc] init];
    self.previewClip.backgroundColor = [UIColor systemBackgroundColor];
    self.previewClip.layer.cornerRadius = 16;
    self.previewClip.layer.cornerCurve = kCACornerCurveContinuous;
    self.previewClip.clipsToBounds = YES;
    self.previewClip.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.previewClip];
    self.previewContent = [[UIView alloc] init];
    [self.previewClip addSubview:self.previewContent];
    // Placeholder tiles: 4 columns, varied system fills.
    NSArray<UIColor *> *fills = @[
        [UIColor systemGray3Color], [UIColor systemGray4Color],
        [UIColor systemGray5Color], [UIColor systemGray2Color]];
    for (NSInteger i = 0; i < 64; i++) {
        UIView *tile = [[UIView alloc] init];
        tile.backgroundColor = fills[i % fills.count];
        tile.layer.cornerRadius = 8;
        tile.layer.cornerCurve = kCACornerCurveContinuous;
        tile.tag = i + 1;
        [self.previewContent addSubview:tile];
    }
    self.valueLabel = [[UILabel alloc] init];
    self.valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:17
        weight:UIFontWeightSemibold];
    self.valueLabel.textAlignment = NSTextAlignmentCenter;
    self.valueLabel.textColor = [UIColor labelColor];
    self.valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.valueLabel];
    self.slider = [[UISlider alloc] init];
    self.slider.minimumValue = 10;
    self.slider.maximumValue = 600;
    self.slider.value = [LAAppSettings sharedSettings].zoneScrollSpeed;
    self.slider.continuous = YES;
    self.slider.accessibilityLabel = @"自动滚动速度";
    [self.slider addTarget:self action:@selector(sliderChanged)
          forControlEvents:UIControlEventValueChanged];
    self.slider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.slider];
    UILabel *lo = [self boundLabel:@"10"];
    UILabel *hi = [self boundLabel:@"600"];
    UILabel *hint = [[UILabel alloc] init];
    hint.text = @"长按屏幕上部中间区域向上滚动，下部中间区域向下滚动。预览按当前速度滚动。";
    hint.font = LAFont(UIFontTextStyleFootnote);
    hint.adjustsFontForContentSizeCategory = YES;
    hint.textColor = [UIColor secondaryLabelColor];
    hint.numberOfLines = 0;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hint];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.previewClip.topAnchor constraintEqualToAnchor:g.topAnchor
                                                    constant:16],
        [self.previewClip.leadingAnchor constraintEqualToAnchor:g.leadingAnchor
                                                        constant:16],
        [self.previewClip.trailingAnchor constraintEqualToAnchor:g.trailingAnchor
                                                         constant:-16],
        [self.previewClip.heightAnchor constraintEqualToConstant:320],
        [self.valueLabel.topAnchor
            constraintEqualToAnchor:self.previewClip.bottomAnchor constant:20],
        [self.valueLabel.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [self.slider.topAnchor constraintEqualToAnchor:self.valueLabel.bottomAnchor
                                              constant:12],
        [self.slider.leadingAnchor constraintEqualToAnchor:g.leadingAnchor
                                                  constant:52],
        [self.slider.trailingAnchor constraintEqualToAnchor:g.trailingAnchor
                                                   constant:-52],
        [lo.centerYAnchor constraintEqualToAnchor:self.slider.centerYAnchor],
        [lo.trailingAnchor constraintEqualToAnchor:self.slider.leadingAnchor
                                          constant:-8],
        [hi.centerYAnchor constraintEqualToAnchor:self.slider.centerYAnchor],
        [hi.leadingAnchor constraintEqualToAnchor:self.slider.trailingAnchor
                                         constant:8],
        [hint.topAnchor constraintEqualToAnchor:self.slider.bottomAnchor
                                       constant:16],
        [hint.leadingAnchor constraintEqualToAnchor:g.leadingAnchor
                                           constant:32],
        [hint.trailingAnchor constraintEqualToAnchor:g.trailingAnchor
                                            constant:-32],
    ]];
    [self updateValueLabel];
}
- (UILabel *)boundLabel:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont monospacedDigitSystemFontOfSize:13
        weight:UIFontWeightRegular];
    l.textColor = [UIColor secondaryLabelColor];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:l];
    return l;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.previewClip.bounds.size.width;
    if (w <= 0) return;
    CGFloat gap = 8, inset = 12;
    CGFloat tile = (w - inset * 2 - gap * 3) / 4;
    CGFloat rowH = tile + gap;
    for (UIView *t in self.previewContent.subviews) {
        NSInteger i = t.tag - 1;
        t.frame = CGRectMake(inset + (i % 4) * (tile + gap),
                             inset + (i / 4) * rowH, tile, tile);
    }
    self.previewContent.frame = CGRectMake(0, -self.offsetY, w,
                                           inset * 2 + 16 * rowH);
}
- (void)updateValueLabel {
    self.valueLabel.text = [NSString stringWithFormat:@"%ld pt/秒",
        (long)lround(self.slider.value)];
}
- (void)sliderChanged {
    [LAAppSettings sharedSettings].zoneScrollSpeed =
        lround(self.slider.value);
    [self updateValueLabel];
}
- (void)tick:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    CFTimeInterval dt = self.lastTick > 0
        ? MIN(MAX(now - self.lastTick, 0), 0.05) : 1.0 / 120;
    self.lastTick = now;
    CGFloat w = self.previewClip.bounds.size.width;
    if (w <= 0) return;
    CGFloat gap = 8, inset = 12;
    CGFloat rowH = (w - inset * 2 - gap * 3) / 4 + gap;
    self.offsetY = fmod(self.offsetY + self.slider.value * dt,
                        rowH * 8);
    CGRect f = self.previewContent.frame;
    f.origin.y = -self.offsetY;
    self.previewContent.frame = f;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.lastTick = 0;
    self.link = [CADisplayLink displayLinkWithTarget:self
                                            selector:@selector(tick:)];
    if (@available(iOS 15.0, *))
        self.link.preferredFrameRateRange =
            CAFrameRateRangeMake(80, 120, 120);
    [self.link addToRunLoop:[NSRunLoop mainRunLoop]
                    forMode:NSRunLoopCommonModes];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.link invalidate];
    self.link = nil;
}
@end

// v5.41: global thumb-video bitrate page (Settings · 缩略图 ·
// 缩略视频 · 码率). Slider edits stay local until 保存, so a
// drag never clears the preview cache repeatedly; saving a
// changed value clears it once and previews regenerate.
@interface LAThumbVideoBitrateViewController : UIViewController
@property (nonatomic, strong) UISwitch *autoSwitch;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *valueLabel;
@end
@implementation LAThumbVideoBitrateViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"码率";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"保存" style:UIBarButtonItemStyleDone
               target:self action:@selector(saveTapped)];
    double bitrate = [LAAppSettings sharedSettings].thumbVideoBitrateMbps;
    UILabel *autoTitle = [self label:@"码率自动"];
    self.autoSwitch = [[UISwitch alloc] init];
    self.autoSwitch.on = bitrate <= 0;
    self.autoSwitch.accessibilityLabel = @"自动码率";
    [self.autoSwitch addTarget:self action:@selector(controlsChanged)
              forControlEvents:UIControlEventValueChanged];
    UILabel *rateTitle = [self label:@"码率"];
    self.valueLabel = [self label:@""];
    self.valueLabel.textAlignment = NSTextAlignmentRight;
    self.slider = [[UISlider alloc] init];
    self.slider.minimumValue = 0.5;
    self.slider.maximumValue = 3.0;
    NSInteger format = [LAAppSettings sharedSettings].thumbVideoFormat;
    self.slider.value = bitrate > 0 ? (float)bitrate
        : (format == 2 ? 0.8f : format == 1 ? 1.5f : 3.0f);
    self.slider.continuous = YES;
    self.slider.accessibilityLabel = @"缩略视频码率";
    [self.slider addTarget:self action:@selector(controlsChanged)
          forControlEvents:UIControlEventValueChanged];
    UILabel *hint = [self label:
        @"自动按分辨率封顶（360P 0.8 Mbps、540P 1.75 Mbps、720P 3.0 Mbps）；手动码率不超过原视频自身的码率。「原画直通」不转码，码率不生效。保存后会清除预览缓存并按新码率重新生成。"];
    hint.font = LAFont(UIFontTextStyleFootnote);
    hint.textColor = [UIColor secondaryLabelColor];
    hint.numberOfLines = 0;
    for (UIView *v in @[autoTitle, self.autoSwitch, rateTitle,
                        self.valueLabel, self.slider, hint]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:v];
    }
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [autoTitle.topAnchor constraintEqualToAnchor:g.topAnchor constant:20],
        [autoTitle.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.autoSwitch.centerYAnchor constraintEqualToAnchor:autoTitle.centerYAnchor],
        [self.autoSwitch.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [rateTitle.topAnchor constraintEqualToAnchor:autoTitle.bottomAnchor constant:24],
        [rateTitle.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.valueLabel.centerYAnchor constraintEqualToAnchor:rateTitle.centerYAnchor],
        [self.valueLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.slider.topAnchor constraintEqualToAnchor:rateTitle.bottomAnchor constant:8],
        [self.slider.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.slider.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [hint.topAnchor constraintEqualToAnchor:self.slider.bottomAnchor constant:16],
        [hint.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [hint.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
    ]];
    [self controlsChanged];
}
- (UILabel *)label:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = LAFont(UIFontTextStyleBody);
    l.adjustsFontForContentSizeCategory = YES;
    l.textColor = [UIColor labelColor];
    return l;
}
- (void)controlsChanged {
    self.slider.enabled = !self.autoSwitch.on;
    self.valueLabel.text = self.autoSwitch.on ? @"自动"
        : [NSString stringWithFormat:@"%.1f Mbps",
              llround(self.slider.value * 10) / 10.0];
}
- (void)saveTapped {
    double value = self.autoSwitch.on ? 0
        : llround(self.slider.value * 10) / 10.0;
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    if (fabs(settings.thumbVideoBitrateMbps - value) > 0.001) {
        settings.thumbVideoBitrateMbps = value;
        [[LAPreviewCache sharedCache] clearCache];
    }
    [self.navigationController popViewControllerAnimated:YES];
}
@end


// v5.28: per-item thumb-video settings. Starts from the
// item's effective spec; 保存 stores it as this item's
// override (covering 分辨率/时长/码率/内容/分镜段数/每段时长）
// and drops its cached preview so the grid regenerates it.
// 恢复跟随全局 resets the controls to the global spec and
// clears the override on 保存.
@interface LAThumbVideoItemViewController ()
@property (nonatomic, strong) UISegmentedControl *formatControl;
@property (nonatomic, strong) UISegmentedControl *durationControl;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UISegmentedControl *segSecsControl;
@property (nonatomic, strong) UIStepper *segmentsStepper;
@property (nonatomic, strong) UILabel *segmentsValue;
@property (nonatomic, strong) UISlider *bitrateSlider;
@property (nonatomic, strong) UISwitch *bitrateAutoSwitch;
@property (nonatomic, strong) UILabel *bitrateValue;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *segmentsRow;
@property (nonatomic, strong) UIView *segSecsRow;
@property (nonatomic, assign) BOOL pendingClear;
// v5.53: 保存缩略视频 (single + batch) state.
@property (nonatomic, strong) UIButton *saveThumbButton;
@property (nonatomic, strong) UILabel *saveProgressLabel;
@property (nonatomic, assign) BOOL savingThumbs;
@property (nonatomic, assign) BOOL saveThumbsCancelled;
@end
@implementation LAThumbVideoItemViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.items.count > 1 ? @"批量缩略视频设置"
                                      : @"缩略视频设置";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"取消" style:UIBarButtonItemStylePlain
               target:self action:@selector(cancelTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"保存" style:UIBarButtonItemStyleDone
               target:self action:@selector(saveTapped)];
    NSDictionary *spec = [[LAAppSettings sharedSettings]
        thumbVideoSpecForItem:self.item ?: @{}];
    self.statusLabel = [self label:self.items.count > 1
        ? [NSString stringWithFormat:
              @"将应用到选中的 %lu 条视频（以第一条的当前设定为准）",
              (unsigned long)self.items.count]
        : [spec[@"overridden"] boolValue]
        ? @"当前：这个视频单独设定" : @"当前：跟随全局设定"];
    self.statusLabel.font = LAFont(UIFontTextStyleFootnote);
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.formatControl = [self segmented:@[@"360P", @"540P", @"720P", @"原画"]];
    self.formatControl.selectedSegmentIndex =
        [spec[@"format"] integerValue] == 2 ? 0
        : [spec[@"format"] integerValue] == 1 ? 1
        : [spec[@"format"] integerValue] == 3 ? 3 : 2;
    self.durationControl =
        [self segmented:@[@"2 秒", @"5 秒", @"10 秒", @"15 秒",
                          @"20 秒"]];
    self.durationControl.selectedSegmentIndex =
        [self indexOfValue:[spec[@"duration"] integerValue]
                    inList:@[@2, @5, @10, @15, @20]];
    self.modeControl = [self segmented:@[@"前段", @"整段分镜"]];
    self.modeControl.selectedSegmentIndex =
        [spec[@"mode"] integerValue] == 1 ? 1 : 0;
    self.segmentsStepper = [[UIStepper alloc] init];
    self.segmentsStepper.minimumValue = 2;
    self.segmentsStepper.maximumValue = 10;
    self.segmentsStepper.stepValue = 1;
    self.segmentsStepper.value = [spec[@"segments"] doubleValue];
    self.segmentsStepper.accessibilityLabel = @"分镜段数";
    [self.segmentsStepper addTarget:self
        action:@selector(controlsChanged)
        forControlEvents:UIControlEventValueChanged];
    self.segmentsValue = [self label:@""];
    self.segSecsControl =
        [self segmented:@[@"1 秒", @"2 秒", @"3 秒", @"5 秒"]];
    self.segSecsControl.selectedSegmentIndex =
        [self indexOfValue:(NSInteger)[spec[@"segmentSeconds"] doubleValue]
                    inList:@[@1, @2, @3, @5]];
    double bitrate = [spec[@"bitrate"] doubleValue];
    self.bitrateAutoSwitch = [[UISwitch alloc] init];
    self.bitrateAutoSwitch.on = bitrate <= 0;
    self.bitrateAutoSwitch.accessibilityLabel = @"自动码率";
    [self.bitrateAutoSwitch addTarget:self
        action:@selector(controlsChanged)
        forControlEvents:UIControlEventValueChanged];
    self.bitrateSlider = [[UISlider alloc] init];
    self.bitrateSlider.minimumValue = 0.5;
    self.bitrateSlider.maximumValue = 3.0;
    self.bitrateSlider.value = bitrate > 0 ? (float)bitrate
        : ([spec[@"format"] integerValue] == 2 ? 0.8f
           : [spec[@"format"] integerValue] == 1 ? 1.75f : 3.0f);
    self.bitrateSlider.continuous = YES;
    self.bitrateSlider.accessibilityLabel = @"缩略视频码率";
    [self.bitrateSlider addTarget:self action:@selector(controlsChanged)
        forControlEvents:UIControlEventValueChanged];
    self.bitrateValue = [self label:@""];
    UIButton *restore = [UIButton buttonWithType:UIButtonTypeSystem];
    [restore setTitle:@"恢复跟随全局" forState:UIControlStateNormal];
    restore.titleLabel.font = LAFont(UIFontTextStyleBody);
    [restore addTarget:self action:@selector(restoreTapped)
      forControlEvents:UIControlEventTouchUpInside];
    // v5.53: save the current effective-spec preview file(s)
    // to the system photo library. Single and batch pages
    // both get it; batch saves each item at its own spec.
    self.saveThumbButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.saveThumbButton setTitle:@"保存缩略视频"
                          forState:UIControlStateNormal];
    self.saveThumbButton.titleLabel.font = LAFont(UIFontTextStyleBody);
    [self.saveThumbButton addTarget:self
        action:@selector(saveThumbTapped)
        forControlEvents:UIControlEventTouchUpInside];
    self.saveProgressLabel = [self label:@""];
    self.saveProgressLabel.font = LAFont(UIFontTextStyleFootnote);
    self.saveProgressLabel.textColor = [UIColor secondaryLabelColor];
    self.saveProgressLabel.hidden = YES;
    UILabel *hint = [self label:self.items.count > 1
        ? @"对选中的每条视频生效，覆盖全局的缩略视频设定。「原画」不转码、原分辨率原码率秒生成（文件较大），码率设定不生效；其余档位码率不超过原视频自身的码率。保存后这些视频的缩略预览会优先重新生成。"
        : @"只对这个视频生效，覆盖全局的缩略视频设定。「原画」不转码、原分辨率原码率秒生成（文件较大），码率设定不生效；其余档位码率不超过原视频"
        @"自身的码率。保存后这个视频的缩略预览会重新生成。"];
    hint.font = LAFont(UIFontTextStyleFootnote);
    hint.textColor = [UIColor secondaryLabelColor];
    hint.numberOfLines = 0;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 18;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [stack addArrangedSubview:self.statusLabel];
    [stack addArrangedSubview:[self rowWithTitle:@"分辨率"
                                         control:self.formatControl]];
    [stack addArrangedSubview:[self rowWithTitle:@"时长（前段）"
                                         control:self.durationControl]];
    [stack addArrangedSubview:[self rowWithTitle:@"内容"
                                         control:self.modeControl]];
    UIView *segRow = [self rowWithTitle:@"分镜段数"
                                control:self.segmentsStepper];
    [segRow addSubview:self.segmentsValue];
    self.segmentsValue.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.segmentsValue.centerYAnchor
            constraintEqualToAnchor:self.segmentsStepper.centerYAnchor],
        [self.segmentsValue.trailingAnchor
            constraintEqualToAnchor:self.segmentsStepper.leadingAnchor
                           constant:-12],
    ]];
    self.segmentsRow = segRow;
    [stack addArrangedSubview:segRow];
    self.segSecsRow = [self rowWithTitle:@"每段时长"
                                 control:self.segSecsControl];
    [stack addArrangedSubview:self.segSecsRow];
    UIView *autoRow = [self rowWithTitle:@"码率自动"
                                 control:self.bitrateAutoSwitch];
    [stack addArrangedSubview:autoRow];
    UIView *rateRow = [self rowWithTitle:@"码率"
                                 control:self.bitrateSlider];
    [rateRow addSubview:self.bitrateValue];
    self.bitrateValue.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.bitrateValue.centerYAnchor
            constraintEqualToAnchor:self.bitrateSlider.centerYAnchor],
        [self.bitrateValue.trailingAnchor
            constraintEqualToAnchor:self.bitrateSlider.leadingAnchor
                           constant:-12],
        [self.bitrateSlider.widthAnchor
            constraintEqualToConstant:170],
    ]];
    [stack addArrangedSubview:rateRow];
    [stack addArrangedSubview:restore];
    [stack addArrangedSubview:self.saveThumbButton];
    [stack addArrangedSubview:self.saveProgressLabel];
    [stack addArrangedSubview:hint];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:g.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [restore.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [self.saveThumbButton.heightAnchor
            constraintGreaterThanOrEqualToConstant:44],
    ]];
    [self controlsChanged];
}
- (UILabel *)label:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = LAFont(UIFontTextStyleBody);
    l.adjustsFontForContentSizeCategory = YES;
    l.textColor = [UIColor labelColor];
    return l;
}
- (UISegmentedControl *)segmented:(NSArray<NSString *> *)titles {
    UISegmentedControl *c = [[UISegmentedControl alloc]
        initWithItems:titles];
    [c addTarget:self action:@selector(controlsChanged)
        forControlEvents:UIControlEventValueChanged];
    return c;
}
- (UIView *)rowWithTitle:(NSString *)title control:(UIView *)control {
    UIView *row = [[UIView alloc] init];
    UILabel *l = [self label:title];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    control.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:l];
    [row addSubview:control];
    [NSLayoutConstraint activateConstraints:@[
        [l.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [l.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [control.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [control.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [control.leadingAnchor
            constraintGreaterThanOrEqualToAnchor:l.trailingAnchor
                                        constant:12],
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:36],
    ]];
    return row;
}
- (NSInteger)indexOfValue:(NSInteger)value inList:(NSArray *)list {
    for (NSInteger i = 0; i < (NSInteger)list.count; i++)
        if ([list[i] integerValue] == value) return i;
    return (NSInteger)list.count - 1;
}
- (void)controlsChanged {
    self.segmentsValue.text = [NSString stringWithFormat:@"%ld 段",
        (long)llround(self.segmentsStepper.value)];
    BOOL original = self.formatControl.selectedSegmentIndex == 3;
    self.bitrateAutoSwitch.enabled = !original;
    self.bitrateSlider.enabled = !original && !self.bitrateAutoSwitch.on;
    self.bitrateValue.text = original ? @"原画"
        : self.bitrateAutoSwitch.on ? @"自动"
        : [NSString stringWithFormat:@"%.1f Mbps",
              llround(self.bitrateSlider.value * 10) / 10.0];
    BOOL storyboard = self.modeControl.selectedSegmentIndex == 1;
    self.durationControl.enabled = !storyboard;
    self.segmentsStepper.enabled = storyboard;
    self.segSecsControl.enabled = storyboard;
    // v5.29: 分镜段数/每段时长 only apply to 整段分镜; hide
    // both rows in 前段 mode, animated pop-in on switching
    // to 整段分镜 (stack view animates hidden toggles).
    if (self.segmentsRow && self.segmentsRow.hidden == storyboard) {
        if (self.view.window) {
            [UIView animateWithDuration:0.3 animations:^{
                self.segmentsRow.hidden = !storyboard;
                self.segSecsRow.hidden = !storyboard;
                [self.view layoutIfNeeded];
            }];
        } else {
            self.segmentsRow.hidden = !storyboard;
            self.segSecsRow.hidden = !storyboard;
        }
    }
}
- (void)restoreTapped {
    LAAppSettings *s = [LAAppSettings sharedSettings];
    self.pendingClear = YES;
    self.statusLabel.text = @"保存后恢复跟随全局设定";
    // v5.41: seed from the one global spec.
    NSDictionary *lib = [s thumbVideoGlobalSpec];
    NSInteger format = [lib[@"format"] integerValue];
    self.formatControl.selectedSegmentIndex =
        format == 2 ? 0 : format == 1 ? 1 : format == 3 ? 3 : 2;
    self.durationControl.selectedSegmentIndex =
        [self indexOfValue:[lib[@"duration"] integerValue]
                    inList:@[@2, @5, @10, @15, @20]];
    self.modeControl.selectedSegmentIndex =
        [lib[@"mode"] integerValue] == 1 ? 1 : 0;
    self.segmentsStepper.value = [lib[@"segments"] doubleValue];
    self.segSecsControl.selectedSegmentIndex =
        [self indexOfValue:(NSInteger)[lib[@"segmentSeconds"] doubleValue]
                    inList:@[@1, @2, @3, @5]];
    double bitrate = [lib[@"bitrate"] doubleValue];
    self.bitrateAutoSwitch.on = bitrate <= 0;
    if (bitrate > 0)
        self.bitrateSlider.value = (float)bitrate;
    [self controlsChanged];
}

// v5.53: 保存缩略视频 -- save the preview file at each
// item's current effective spec to the system photo
// library. Cached previews save directly; missing ones
// generate first (priority) with x/总数 progress. Batch
// runs sequentially, failures are counted and skipped,
// never aborting the rest; tapping again cancels between
// items. The settings sheet suspends preview generation
// (v5.40 presentation suspension), so explicitly unsuspend
// for this user action and re-suspend afterwards if the
// sheet is still up.
- (void)saveThumbTapped {
    if (self.savingThumbs) {
        self.saveThumbsCancelled = YES;
        self.saveProgressLabel.text = @"正在取消…";
        return;
    }
    NSArray<NSDictionary *> *targets = self.items.count
        ? self.items : (self.item ? @[self.item] : @[]);
    if (!targets.count) return;
    self.savingThumbs = YES;
    self.saveThumbsCancelled = NO;
    [self.saveThumbButton setTitle:@"取消保存"
                          forState:UIControlStateNormal];
    self.saveProgressLabel.hidden = NO;
    self.saveProgressLabel.text = [NSString stringWithFormat:
        @"正在保存 0/%lu…", (unsigned long)targets.count];
    __weak typeof(self) weakSelf = self;
    [PHPhotoLibrary
        requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
        handler:^(PHAuthorizationStatus status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (status != PHAuthorizationStatusAuthorized &&
                status != PHAuthorizationStatusLimited) {
                [weakSelf finishSaveThumbsSaved:0
                    total:targets.count failures:0 cancelled:NO];
                [weakSelf showSaveThumbAlert:@"没有相册保存权限"
                    message:@"请在系统设置里允许本地相册保存到照片后重试。"
                    offerSettings:YES];
                return;
            }
            [[LAPreviewCache sharedCache] setSuspended:NO];
            [weakSelf saveThumbAtIndex:0 targets:targets
                                 saved:0 failures:0];
        });
    }];
}
- (void)saveThumbAtIndex:(NSInteger)index
                 targets:(NSArray<NSDictionary *> *)targets
                   saved:(NSInteger)saved
                failures:(NSInteger)failures {
    if (self.saveThumbsCancelled || index >= (NSInteger)targets.count) {
        [self finishSaveThumbsSaved:saved total:targets.count
            failures:failures
            cancelled:self.saveThumbsCancelled];
        return;
    }
    self.saveProgressLabel.text = [NSString stringWithFormat:
        @"正在保存 %ld/%lu…", (long)index,
        (unsigned long)targets.count];
    NSDictionary *item = targets[index];
    __weak typeof(self) weakSelf = self;
    void (^saveURL)(NSURL *) = ^(NSURL *url) {
        if (!url || weakSelf.saveThumbsCancelled) {
            [weakSelf saveThumbAtIndex:index + 1 targets:targets
                saved:saved
                failures:failures + (url ? 0 : 1)];
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest
                creationRequestForAssetFromVideoAtFileURL:url];
        } completionHandler:^(BOOL ok, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf saveThumbAtIndex:index + 1
                    targets:targets
                    saved:saved + (ok ? 1 : 0)
                    failures:failures + (ok ? 0 : 1)];
            });
        }];
    };
    NSURL *cached = [[LAPreviewCache sharedCache]
        cachedPreviewURLForItem:item];
    if (cached) {
        saveURL(cached);
    } else {
        [[LAPreviewCache sharedCache]
            ensurePriorityPreviewForItem:item
            completion:^(NSURL *url) { saveURL(url); }];
    }
}
- (void)finishSaveThumbsSaved:(NSInteger)saved
                        total:(NSUInteger)total
                     failures:(NSInteger)failures
                    cancelled:(BOOL)cancelled {
    self.savingThumbs = NO;
    [self.saveThumbButton setTitle:@"保存缩略视频"
                          forState:UIControlStateNormal];
    self.saveProgressLabel.hidden = YES;
    // Restore the presentation suspension if the sheet is
    // still up; if it was dismissed mid-save the grid's
    // poller already resumed generation -- do not re-suspend.
    if (self.view.window)
        [[LAPreviewCache sharedCache] setSuspended:YES];
    if (cancelled) {
        LAShowToast(self.view, [NSString stringWithFormat:
            @"已取消，已保存 %ld/%lu",
            (long)saved, (unsigned long)total]);
        return;
    }
    if (failures > 0) {
        [self showSaveThumbAlert:@"保存缩略视频"
            message:[NSString stringWithFormat:
                @"已保存 %ld/%lu，%ld 条失败（生成或保存失败，可重试）。",
                (long)saved, (unsigned long)total, (long)failures]
            offerSettings:NO];
        return;
    }
    if (saved > 0)
        LAShowToast(self.view, total > 1
            ? [NSString stringWithFormat:
                  @"已保存 %ld 条到系统相册", (long)saved]
            : @"已保存到系统相册");
}
- (void)showSaveThumbAlert:(NSString *)title
                   message:(NSString *)message
             offerSettings:(BOOL)offerSettings {
    if (!self.view.window) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:message
        preferredStyle:UIAlertControllerStyleAlert];
    if (offerSettings)
        [alert addAction:[UIAlertAction actionWithTitle:@"去设置"
            style:UIAlertActionStyleDefault handler:^(
                UIAlertAction *action) {
            [[UIApplication sharedApplication]
                openURL:[NSURL URLWithString:
                    UIApplicationOpenSettingsURLString]
                options:@{} completionHandler:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)saveTapped {
    LAAppSettings *s = [LAAppSettings sharedSettings];
    // Drop the old-spec file first, then store the new spec
    // and drop any file already sitting at the new key, so
    // the grid regenerates instead of replaying stale content.
    NSArray<NSDictionary *> *targets = self.items.count
        ? self.items : (self.item ? @[self.item] : @[]);
    for (NSDictionary *target in targets)
        [[LAPreviewCache sharedCache] invalidatePreviewForItem:target];
    if (self.pendingClear) {
        [s setThumbVideoOverride:nil forItems:targets];
    } else {
        NSArray *durations = @[@2, @5, @10, @15, @20];
        NSArray *segSecs = @[@1, @2, @3, @5];
        [s setThumbVideoOverride:@{
            @"format": @(self.formatControl.selectedSegmentIndex == 0
                             ? 2
                             : self.formatControl.selectedSegmentIndex == 1
                             ? 1
                             : self.formatControl.selectedSegmentIndex == 3
                             ? 3 : 0),
            @"duration": durations[MAX(0,
                self.durationControl.selectedSegmentIndex)],
            @"bitrate": @(self.bitrateAutoSwitch.on ? 0
                : llround(self.bitrateSlider.value * 10) / 10.0),
            @"mode": @(self.modeControl.selectedSegmentIndex == 1
                           ? 1 : 0),
            @"segments": @(llround(self.segmentsStepper.value)),
            @"segmentSeconds": segSecs[MAX(0,
                self.segSecsControl.selectedSegmentIndex)],
        } forItems:targets];
    }
    for (NSDictionary *target in targets)
        [[LAPreviewCache sharedCache] invalidatePreviewForItem:target];
    void (^done)(void) = self.onDone;
    [self dismissViewControllerAnimated:YES completion:^{
        if (done) done();
    }];
}
@end

@interface LASettingsViewController () <UITableViewDataSource, UITableViewDelegate,
                                        UIDocumentPickerDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections;
@property (nonatomic, strong) NSDictionary *cachedBreakdown;
@property (nonatomic) BOOL appearedOnce;
@property (nonatomic, copy) NSString *category; // nil = settings home
@end

@implementation LASettingsViewController

- (BOOL)prefersStatusBarHidden {
    return [LAAppSettings sharedSettings].hideStatusBar;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.title = self.category ?: @"设置";
    self.navigationItem.largeTitleDisplayMode = self.category
        ? UINavigationItemLargeTitleDisplayModeNever
        : UINavigationItemLargeTitleDisplayModeAlways;
    // Doc 4.6.3: × top-right returns to the main interface.
    UIButton *close = LAIconButton(@"xmark.circle.fill",
                                   [UIColor secondaryLabelColor]);
    LAIconButtonSetLabel(close, @"关闭设置");
    close.frame = CGRectMake(0, 0, 44, 44);
    [close addTarget:self action:@selector(doneTapped)
    forControlEvents:UIControlEventTouchUpInside];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithCustomView:close];
    self.table = [[UITableView alloc] initWithFrame:CGRectZero
                                              style:UITableViewStyleInsetGrouped];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.rowHeight = UITableViewAutomaticDimension;
    self.table.estimatedRowHeight = 52;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [self.table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self rebuild];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // First appearance: viewDidLoad already built everything;
    // rebuilding again here doubled the first-frame work and
    // made the sheet pop in late (v2.3).
    if (self.appearedOnce) {
        [self rebuild];
        [self.table reloadData];
    }
    self.appearedOnce = YES;
    [self refreshBreakdownAsync];
}

// storageBreakdown scans the whole thumbnail directory with a
// stat per file — synchronous on the main thread it blocked the
// sheet's first frame. Compute off-main after presentation and
// fill the 数据 rows in when ready (placeholder until then).
- (void)refreshBreakdownAsync {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableDictionary *bd = [[[LAStore sharedStore]
            storageBreakdown] mutableCopy];
        bd[@"previewVideoBytes"] = @([[LAPreviewCache sharedCache]
            cacheBytesForLive:NO]);
        bd[@"previewLiveBytes"] = @([[LAPreviewCache sharedCache]
            cacheBytesForLive:YES]);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!weakSelf) return;
            weakSelf.cachedBreakdown = bd;
            [weakSelf rebuild];
            [weakSelf.table reloadData];
        });
    });
}

- (void)doneTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// Category icon tiles are rendered images (system colour baked
// in at draw time); reload on a light/dark flip so they pick up
// the other variant. Everything else is semantic/dynamic.
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle) {
        // v5.39: reloadData rebuilds cells; never inside
        // trait propagation / CA commit (trait-token crash).
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.table reloadData];
        });
    }
}

// Row helpers. switch/menu rows bind to LAAppSettings by KVC key.
- (NSDictionary *)switchRow:(NSString *)title key:(NSString *)key
                     detail:(NSString *)detail {
    return @{@"title": title, @"detail": detail ?: @"",
             @"type": @"switch", @"key": key};
}
- (NSDictionary *)menuRow:(NSString *)title key:(NSString *)key
                  options:(NSArray<NSArray *> *)options {
    return @{@"title": title, @"detail": @"", @"type": @"menu",
             @"key": key, @"options": options};
}
- (NSDictionary *)infoRow:(NSString *)title detail:(NSString *)detail {
    return @{@"title": title, @"detail": detail ?: @"", @"type": @"info"};
}
- (NSDictionary *)actionRow:(NSString *)title detail:(NSString *)detail
                     action:(NSString *)action {
    return @{@"title": title, @"detail": detail ?: @"",
             @"type": @"action", @"action": action};
}

- (void)rebuild {
    LAStore *store = [LAStore sharedStore];
    NSDictionary *bd = self.cachedBreakdown ?: @{@"photoBytes": @0,
        @"videoBytes": @0, @"thumbBytes": @0, @"photos": @0, @"videos": @0};
    NSString *storage = store.groupAvailable
        ? [NSString stringWithFormat:@"App Group 共享容器（与共享扩展共用）\n%@\n%@",
                                     store.resolvedGroupID ?: @"",
                                     store.baseURL.path ?: @""]
        : [NSString stringWithFormat:@"⚠️ App Group 不可用，正在用 App 私有目录。共享扩展将无法存入，请换支持 App Group 的签名方式（如 SideStore/AltStore 并保留扩展）重新签名安装。\n%@",
                                     store.baseURL.path ?: @""];
    NSString *altDetail = store.altAppGroups.count
        ? [store.altAppGroups componentsJoinedByString:@"\n"]
        : @"无（签名工具未写入）";
    NSString *provisionDetail;
    if (!store.provisionPresent) {
        provisionDetail = @"无 embedded.mobileprovision";
    } else if (store.provisionGroupIDs.count) {
        provisionDetail = [NSString stringWithFormat:@"有 application-groups：\n%@",
            [store.provisionGroupIDs componentsJoinedByString:@"\n"]];
    } else {
        provisionDetail = @"描述文件存在，但未授予 application-groups";
    }
    // v5.27 归类整理: each category page is several titled
    // insetGrouped cards (分块卡片+间隔线, native separators)
    // instead of one long card. "category" picks the page,
    // "title" is the card header. Rows/keys/actions unchanged
    // (only exact duplicates across 安全/隐私/侧边栏 merged
    // into 安全与隐私, plus the new 缩略视频格式 row).
    // One global thumb-video group for all three libraries.
    LAAppSettings *thumbSettings = [LAAppSettings sharedSettings];
    NSMutableArray *thumbVideoRows = [NSMutableArray arrayWithArray:@[
        [self switchRow:@"视频缩略图自动播放" key:@"thumbAutoPlay"
                 detail:@"可见视频缩略图静音循环播放，关则静态封面"],
        [self switchRow:@"Live 图缩略图自动播放" key:@"liveThumbAutoPlay"
                 detail:@"可见 Live 图缩略图静音循环播放，关则静态"],
        [self menuRow:@"分辨率" key:@"thumbVideoFormat" options:@[
            @[@2, @"360P（最快）"], @[@1, @"540P（生成快）"],
            @[@0, @"720P（更清晰）"], @[@3, @"原画直通（秒生成）"]]],
        [self menuRow:@"内容" key:@"thumbVideoContentMode" options:@[
            @[@0, @"前段"], @[@1, @"整段分镜"]]],
    ]];
    if (thumbSettings.thumbVideoContentMode == 1) {
        [thumbVideoRows addObject:
            [self menuRow:@"分镜段数" key:@"thumbVideoSegments" options:@[
                @[@2, @"2 段"], @[@3, @"3 段"], @[@4, @"4 段"],
                @[@5, @"5 段"], @[@6, @"6 段"], @[@7, @"7 段"],
                @[@8, @"8 段"], @[@9, @"9 段"], @[@10, @"10 段"]]]];
        [thumbVideoRows addObject:
            [self menuRow:@"每段时长" key:@"thumbVideoSegmentSeconds"
                  options:@[@[@1, @"1 秒"], @[@2, @"2 秒"],
                            @[@3, @"3 秒"], @[@5, @"5 秒"]]]];
    } else {
        [thumbVideoRows addObject:
            [self menuRow:@"时长" key:@"thumbVideoDuration" options:@[
                @[@2, @"2 秒"], @[@5, @"5 秒"], @[@10, @"10 秒"],
                @[@15, @"15 秒"], @[@20, @"20 秒"]]]];
    }
    [thumbVideoRows addObjectsFromArray:@[
        [self actionRow:@"码率"
                 detail:thumbSettings.thumbVideoBitrateMbps <= 0
                     ? @"自动"
                     : [NSString stringWithFormat:@"%.1f Mbps",
                           thumbSettings.thumbVideoBitrateMbps]
                 action:@"thumbBitrate"],
        [self actionRow:@"视频预览缓存"
                 detail:LAFormatBytes([bd[@"previewVideoBytes"] longLongValue])
                 action:@"clearPreviewVideo"],
        [self actionRow:@"Live 图预览缓存"
                 detail:LAFormatBytes([bd[@"previewLiveBytes"] longLongValue])
                 action:@"clearPreviewLive"],
    ]];
    NSArray *allSections = @[
        // ---- 缩略图 ----
        @{@"category": @"缩略图", @"title": @"布局", @"rows": @[
            [self switchRow:@"标题栏" key:@"gridTitleBar"
                     detail:@"关则隐藏网格顶部标题与按钮"],
            [self menuRow:@"布局样式" key:@"layoutStyle" options:@[
                @[@0, @"网格"], @[@1, @"马赛克"], @[@2, @"自然"], @[@3, @"瀑布流"]]],
            [self menuRow:@"缩略图尺寸" key:@"thumbSize" options:@[
                @[@0, @"适应屏幕"], @[@1, @"完整宽度"], @[@2, @"一半宽度"],
                @[@3, @"超大"], @[@4, @"大"], @[@5, @"中"], @[@6, @"小"],
                @[@7, @"超小"], @[@-1, @"自定义"]]],
            [self menuRow:@"默认列数" key:@"columns" options:@[
                @[@1, @"1 列"], @[@2, @"2 列"], @[@3, @"3 列"], @[@4, @"4 列"],
                @[@5, @"5 列"], @[@6, @"6 列"], @[@7, @"7 列"], @[@8, @"8 列"]]],
            [self switchRow:@"正方形视图" key:@"squareView"
                     detail:@"开启后缩略图裁成正方形"],
            [self switchRow:@"横屏图占两列" key:@"landscapeSpan2"
                     detail:@"网格/瀑布流下宽屏图片与视频跨两列，4 列起生效"],
        ]},
        @{@"category": @"缩略图", @"title": @"缩略视频",
          @"rows": thumbVideoRows,
          @"footer": @"本地、系统、外部三库统一这一套规格，不再分库设定。改分辨率、时长、码率、内容或分镜会清除预览缓存并按新规格重新生成；单个视频仍可在多选菜单里单独设定。点预览缓存行可清除对应缓存。"},
        @{@"category": @"缩略图", @"title": @"排序与信息", @"rows": @[
            [self menuRow:@"照片页浏览顺序" key:@"browseOrder" options:@[
                @[@1, @"最新在顶部"], @[@0, @"最新在底部"]]],
            [self menuRow:@"默认排序" key:@"sortKey" options:@[
                @[@"dateAsc", @"日期"], @[@"name", @"名称"],
                @[@"size", @"大小"]]],
            [self menuRow:@"缩略图信息" key:@"thumbInfo" options:@[
                @[@0, @"文件大小"], @[@1, @"无"], @[@2, @"日期"], @[@3, @"文件名"]]],
            [self switchRow:@"显示收藏标记" key:@"badgeFavorite" detail:nil],
        ], @"footer": @"照片页浏览顺序控制日期排序时最新在顶部还是底部，名称/大小排序不受影响。这里调的是全局；网格左下「…」里调布局/正方形/排序/缩略图信息只对当前相册生效。双指捏合改列数只对当前相册生效，没捏过的相册跟随这里的默认列数。"},
        @{@"category": @"缩略图", @"title": @"网格操作", @"rows": @[
            [self switchRow:@"上滑下滑出现到顶部到底部按钮" key:@"scrollArrows"
                     detail:@"关则滚动时不出现到顶部/到底部按钮"],
            [self switchRow:@"显示相册名药丸" key:@"albumNamePill"
                     detail:@"缩略图界面显示当前相册名，可按住拖动，近中间自动对齐"],
            [self switchRow:@"滑动时隐藏左下三点" key:@"hideDotsOnScroll"
                     detail:@"滑动缩略图时自动隐藏，停止滑动后显现"],
            [self switchRow:@"长按区域自动滚动" key:@"zoneAutoScroll"
                     detail:@"长按屏幕上部中间向上滚动、下部中间向下滚动，拉一下缩略图停止；关则该处长按恢复多选"],
            [self actionRow:@"自动滚动速度"
                     detail:[NSString stringWithFormat:@"%ld pt/秒",
                         (long)lround([LAAppSettings sharedSettings]
                             .zoneScrollSpeed)]
                     action:@"zoneSpeed"],
            [self switchRow:@"自动滚动时录屏" key:@"zoneRecord"
                     detail:@"自动滚动时同步录屏，停止后保存到系统相册"],
            [self switchRow:@"记住滚动位置" key:@"rememberScroll"
                     detail:@"切回相册时恢复上次滚动位置"],
            [self switchRow:@"双指点击退出选择模式" key:@"doubleTapExitSelect"
                     detail:nil],
        ]},
        // ---- 查看器 ----
        @{@"category": @"查看器", @"title": @"显示", @"rows": @[
            [self menuRow:@"胶片预览条尺寸" key:@"filmstripSize" options:@[
                @[@0, @"默认"], @[@1, @"大"], @[@2, @"超大"]]],
            [self switchRow:@"胶片预览条" key:@"showFilmstrip"
                     detail:@"大图底部胶片条，关则不显示"],
            [self menuRow:@"背景颜色" key:@"viewerBackground" options:@[
                @[@0, @"白色"], @[@1, @"黑色"], @[@2, @"跟随系统"]]],
            [self switchRow:@"打开媒体显示编辑遮罩" key:@"viewerAmbientMask"
                     detail:@"图片/视频/Live/GIF 打开时背景用与进入编辑时一样的模糊遮罩，覆盖背景颜色"],
            [self switchRow:@"长图片适配显示区" key:@"longImageFitDisplayArea"
                     detail:@"长图片完整显示在灵动岛下方到操作栏上方，上下居中，不裁切"],
            [self switchRow:@"打开默认沉浸" key:@"defaultImmersive"
                     detail:@"进大图直接隐藏控件，单击恢复"],
            [self switchRow:@"相册徽章" key:@"showAlbumBadge"
                     detail:@"右上角显示所属相册，点按移动"],
            [self switchRow:@"图片顶部信息" key:@"showImageTopInfo"
                     detail:@"大图顶部显示文件名与大小"],
            [self switchRow:@"视频顶部信息" key:@"showVideoTopInfo"
                     detail:@"视频顶部显示文件名与大小"],
            [self switchRow:@"沉浸底部信息" key:@"showImmersiveBottomInfo"
                     detail:@"关闭控件后底部显示文件名与大小"],
        ]},
        @{@"category": @"查看器", @"title": @"手势", @"rows": @[
            [self switchRow:@"下滑关闭" key:@"swipeDownDismiss" detail:nil],
            [self switchRow:@"上滑删除需确认" key:@"swipeDeleteNeedsConfirm"
                     detail:@"开：上滑松手弹确认框；关：上滑直接删"],
            [self switchRow:@"上滑预删除" key:@"swipePreDelete"
                     detail:@"开：上滑只标记待删（红色罩层），在缩略图右下角按钮统一删除；关：上滑删除与原来一致"],
            [self switchRow:@"双击缩放" key:@"doubleTapZoom"
                     detail:@"关则双击不放大"],
            [self switchRow:@"双击放大隐藏控件" key:@"doubleTapHideControls"
                     detail:@"双击铺满时底部控件下滑消失，单击原路回来"],
            [self switchRow:@"捏合关闭" key:@"pinchClose"
                     detail:@"双指捏合缩小大图关闭"],
        ]},
        @{@"category": @"查看器", @"title": @"视频播放", @"rows": @[
            [self menuRow:@"打开视频默认铺满" key:@"videoFillDefault" options:@[
                @[@0, @"左右铺满"], @[@1, @"上下铺满"]]],
            [self menuRow:@"短视频摆放位置" key:@"shortVideoPlacement" options:@[
                @[@0, @"居中"], @[@1, @"居中往上"], @[@2, @"置顶"]]],
            [self switchRow:@"自动播放视频" key:@"autoPlayVideo" detail:nil],
            [self switchRow:@"播放时隐藏控件" key:@"hideControlsPlaying" detail:nil],
            [self switchRow:@"长按 2 倍速" key:@"longPressDoubleSpeed"
                     detail:@"看视频时长按加速，松手恢复"],
        ]},
        // ---- 侧边栏 ----
        @{@"category": @"侧边栏", @"title": @"分区显示", @"rows": @[
            [self switchRow:@"显示本地相册分区" key:@"showLocalSection" detail:nil],
            [self switchRow:@"显示文件夹" key:@"showFolders"
                     detail:@"关则文件夹里的相册直接平铺显示"],
        ]},
        @{@"category": @"侧边栏", @"title": @"相册名称", @"rows": @[
            [self menuRow:@"相册名称行数限制" key:@"sidebarNameLines" options:@[
                @[@1, @"1 行"], @[@2, @"2 行"]]],
        ]},
        // ---- 一般 ----
        @{@"category": @"一般", @"title": @"外观", @"rows": @[
            [self menuRow:@"黑暗模式" key:@"appearance" options:@[
                @[@0, @"跟随系统"], @[@1, @"浅色"], @[@2, @"深色"]]],
            [self menuRow:@"玻璃样式" key:@"glassStyle" options:@[
                @[@0, @"纯透明玻璃"], @[@1, @"常规液态玻璃"]]],
            [self menuRow:@"磨砂亮度" key:@"frostBrightness" options:@[
                @[@0, @"亮磨砂"], @[@1, @"暗磨砂"]]],
            [self switchRow:@"隐藏状态栏" key:@"hideStatusBar"
                     detail:@"主界面与大图非沉浸时隐藏顶部状态栏"],
        ], @"footer": @"玻璃样式全 App 生效（侧边栏、按钮、底栏等），切换立即生效；纯透明模式下菜单同为纯透明玻璃，打开侧边栏或菜单时背景预览图会磨砂模糊（亮度由「磨砂亮度」统一控制，侧边栏与菜单一致），常规模式下菜单为系统常规玻璃、背景不模糊。"},
        @{@"category": @"一般", @"title": @"启动与相册", @"rows": @[
            [self menuRow:@"启动目的地" key:@"launchDestination" options:@[
                @[@0, @"所有照片"], @[@1, @"上次打开的相册"],
                @[@2, @"最近项目"]]],
            [self menuRow:@"新建相册位置" key:@"newAlbumPosition" options:@[
                @[@0, @"列表末尾"], @[@1, @"列表顶部"]]],
        ]},
        @{@"category": @"一般", @"title": @"删除", @"rows": @[
            [self switchRow:@"删除前确认" key:@"confirmDelete"
                     detail:@"关则直接移到最近删除；永久删除始终确认"],
        ]},
        // ---- 资料库 ----
        @{@"category": @"资料库", @"title": @"存储", @"rows": @[
            [self switchRow:@"本地媒体存到文件可见目录" key:@"mediaInDocuments"
                     detail:@"开：本地照片/视频存到「文件 → 我的iPhone → 本地相册」，签名失效也能直接挪走；私密相册文件在「文件」里同样可见。关：存 App 共享容器，文件里看不到。切换时已有媒体自动迁移"],
        ]},
        @{@"category": @"资料库", @"title": @"显示", @"rows": @[
            [self switchRow:@"显示最近删除" key:@"showTrash"
                     detail:@"关则侧边栏不显示入口，数据仍保留"],
        ]},
        @{@"category": @"资料库", @"title": @"占用", @"rows": @[
            [self infoRow:@"照片与视频"
                   detail:[NSString stringWithFormat:@"%lu 项（照片 %lu · 视频 %lu）",
                       (unsigned long)store.items.count,
                       (unsigned long)[bd[@"photos"] unsignedLongValue],
                       (unsigned long)[bd[@"videos"] unsignedLongValue]]],
            [self infoRow:@"本地库占用"
                   detail:LAFormatBytes([store totalMediaBytes])],
        ]},
        // ---- 安全与隐私 (v5.27: 安全+隐私合并, 重复行去重) ----
        @{@"category": @"安全与隐私", @"title": @"密码与锁定", @"rows": @[
            [self switchRow:@"Face ID 解锁" key:@"faceID" detail:nil],
            [self actionRow:store.hasPassword ? @"修改密码" : @"设置密码"
                     detail:nil action:@"password"],
            [self actionRow:store.hasDecoyPassword ? @"修改伪密码" : @"设置伪密码"
                     detail:@"伪密码只显示伪空间的私密相册" action:@"decoy"],
            [self menuRow:@"自动锁定" key:@"autoLock" options:@[
                @[@0, @"进后台立即"], @[@1, @"1 分钟后"],
                @[@2, @"5 分钟后"], @[@3, @"不自动锁"]]],
            [self switchRow:@"离开私密相册自动锁" key:@"lockOnLeavePrivate" detail:nil],
            [self actionRow:@"立即锁定" detail:nil action:@"lock"],
        ], @"footer": @"忘记密码将无法打开私密相册。"},
        @{@"category": @"安全与隐私", @"title": @"私密相册", @"rows": @[
            [self switchRow:@"显示私密相册分区" key:@"showPrivateSection"
                     detail:@"隐藏后三击侧边栏可呼回"],
        ], @"footer": @"私密相册内容不会出现在所有照片与收藏里。"},
        // ---- 数据 ----
        @{@"category": @"数据", @"title": @"占用", @"rows": @[
            [self infoRow:@"原图（照片）" detail:LAFormatBytes([bd[@"photoBytes"] longLongValue])],
            [self infoRow:@"原图（视频）" detail:LAFormatBytes([bd[@"videoBytes"] longLongValue])],
            [self infoRow:@"缩略图缓存" detail:LAFormatBytes([bd[@"thumbBytes"] longLongValue])],
            [self infoRow:@"视频预览缓存" detail:LAFormatBytes([bd[@"previewVideoBytes"] longLongValue])],
            [self infoRow:@"Live 图预览缓存" detail:LAFormatBytes([bd[@"previewLiveBytes"] longLongValue])],
        ]},
        @{@"category": @"数据", @"title": @"备份与恢复", @"rows": @[
            [self actionRow:@"备份本地库"
                     detail:@"导出 zip（含元数据与媒体，不含密码）" action:@"backup"],
            [self actionRow:@"从备份恢复"
                     detail:@"合并导入，不覆盖、不删除现有数据" action:@"restore"],
        ], @"footer": @"所有照片和视频只存在本 App 的本地图库里，不进系统相册。删除 App 会同时删除本地图库的全部数据，无法恢复，请先备份或把重要内容存回系统相册。"},
        @{@"category": @"数据", @"title": @"存储详情", @"rows": @[
            [self infoRow:@"存储位置" detail:storage],
            [self infoRow:@"实际 App Group"
                   detail:store.resolvedGroupID ?: @"未解析到（共享容器不可用）"],
            [self infoRow:@"ALTAppGroups" detail:altDetail],
            [self infoRow:@"描述文件权限" detail:provisionDetail],
        ]},
        // ---- 指南 ----
        @{@"category": @"指南", @"title": @"帮助", @"rows": @[
            [self actionRow:@"使用指南" detail:@"分享存入、私密相册、手势速查" action:@"guide"],
            [self actionRow:@"上次崩溃日志" detail:@"查看、复制或分享诊断日志" action:@"crashLog"],
        ]},
        @{@"category": @"指南", @"title": @"关于", @"rows": @[
            [self infoRow:@"版本"
                   detail:[NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @""],
        ]},
    ];
    if (self.category) {
        // Subpage: only this category's card(s), lazily built on push.
        NSMutableArray *filtered = [NSMutableArray array];
        for (NSDictionary *sec in allSections)
            if ([(sec[@"category"] ?: sec[@"title"])
                    isEqualToString:self.category])
                [filtered addObject:sec];
        self.sections = filtered;
    } else {
        // Home: grouped category cards with coloured icons
        // (benchmark two-level structure, v2.3). Only real
        // categories — no 编辑/同步/账户/许可证 fake entries.
        NSArray *cats = @[
            @[@"缩略图", @"square.grid.2x2.fill", [UIColor systemOrangeColor]],
            @[@"查看器", @"photo.fill", [UIColor systemTealColor]],
            @[@"侧边栏", @"sidebar.left", [UIColor systemBrownColor]],
            @[@"一般", @"gearshape.fill", [UIColor systemGrayColor]],
            @[@"资料库", @"books.vertical.fill", [UIColor systemIndigoColor]],
            @[@"安全与隐私", @"lock.shield.fill", [UIColor systemRedColor]],
            @[@"数据", @"externaldrive.fill", [UIColor systemYellowColor]],
            @[@"指南", @"questionmark.circle.fill", [UIColor systemGreenColor]],
        ];
        NSMutableArray *rows = [NSMutableArray array];
        for (NSArray *c in cats)
            [rows addObject:@{@"title": c[0], @"detail": @"",
                              @"type": @"category", @"icon": c[1],
                              @"color": c[2]}];
        // v5.27: home cards grouped 界面 / 资料与安全 / 帮助.
        self.sections = @[
            @{@"title": @"界面", @"rows": [rows subarrayWithRange:NSMakeRange(0, 4)]},
            @{@"title": @"资料与安全", @"rows": [rows subarrayWithRange:NSMakeRange(4, 3)]},
            @{@"title": @"帮助", @"rows": [rows subarrayWithRange:NSMakeRange(7, 1)]},
        ];
    }
}

#pragma mark Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self.sections[section][@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.sections[section][@"title"];
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return self.sections[section][@"footer"];
}

- (NSString *)menuValueLabel:(NSDictionary *)row {
    id current = [[LAAppSettings sharedSettings] valueForKey:row[@"key"]];
    for (NSArray *opt in row[@"options"]) {
        if ([opt[0] isEqual:current]) return opt[1];
    }
    return @"";
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"set"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                              reuseIdentifier:@"set"];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    cell.textLabel.text = row[@"title"];
    LALabelDynamic(cell.textLabel, UIFontTextStyleBody);
    LALabelDynamic(cell.detailTextLabel, UIFontTextStyleFootnote);
    cell.detailTextLabel.text = [row[@"detail"] length] ? row[@"detail"] : nil;
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.imageView.image = nil;
    if ([row[@"type"] isEqualToString:@"category"]) {
        cell.imageView.image = [self categoryIcon:row[@"icon"]
                                            color:row[@"color"]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = [UIColor labelColor];
    NSString *type = row[@"type"];
    if ([type isEqualToString:@"switch"]) {
        UISwitch *sw = [[UISwitch alloc] init];
        if ([row[@"key"] isEqualToString:@"faceID"]) {
            sw.on = [LAStore sharedStore].faceIDEnabled;
        } else {
            sw.on = [[[LAAppSettings sharedSettings] valueForKey:row[@"key"]] boolValue];
        }
        sw.accessibilityLabel = row[@"title"];
        objc_setAssociatedObject(sw, "laKey", row[@"key"],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sw addTarget:self action:@selector(switchToggled:)
     forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"menu"]) {
        UILabel *value = [[UILabel alloc] init];
        value.text = [self menuValueLabel:row];
        value.font = LAFont(UIFontTextStyleBody);
        value.adjustsFontForContentSizeCategory = YES;
        value.textColor = [UIColor secondaryLabelColor];
        [value sizeToFit];
        cell.accessoryView = value;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if ([type isEqualToString:@"info"]) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([type isEqualToString:@"action"]) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        if ([row[@"action"] isEqualToString:@"lock"]) {
            cell.textLabel.textColor = [UIColor systemRedColor];
            cell.accessoryType = UITableViewCellAccessoryNone;
        }
    }
    return cell;
}

- (UIImage *)categoryIcon:(NSString *)symbol color:(UIColor *)color {
    CGSize size = CGSizeMake(30, 30);
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:
            CGRectMake(0, 0, 30, 30) cornerRadius:7];
        [color setFill];
        [path fill];
        UIImage *glyph = [UIImage systemImageNamed:symbol
            withConfiguration:[UIImageSymbolConfiguration
                configurationWithPointSize:15
                                    weight:UIImageSymbolWeightSemibold]];
        glyph = [glyph imageWithTintColor:[UIColor whiteColor]
                            renderingMode:UIImageRenderingModeAlwaysOriginal];
        CGSize gs = glyph.size;
        [glyph drawInRect:CGRectMake((30 - gs.width) / 2,
                                     (30 - gs.height) / 2,
                                     gs.width, gs.height)];
    }];
}
- (void)switchToggled:(UISwitch *)sw {
    NSString *key = objc_getAssociatedObject(sw, "laKey");
    if ([key isEqualToString:@"faceID"]) {
        [LAStore sharedStore].faceIDEnabled = sw.on;
    } else if ([key isEqualToString:@"mediaInDocuments"]) {
        // Migration moves files first; the persisted switch only
        // flips on success, failure rolls back and reverts UI.
        sw.enabled = NO;
        __weak typeof(self) weakSelf = self;
        [[LAStore sharedStore] migrateMediaToDocuments:sw.on
            completion:^(BOOL ok, NSString *error) {
            sw.enabled = YES;
            if (!ok) {
                [sw setOn:!sw.on animated:YES];
                LAShowToast(weakSelf.view,
                    [NSString stringWithFormat:@"迁移失败，已回滚：%@",
                        error ?: @"未知错误"]);
            } else {
                LAShowToast(weakSelf.view, sw.on
                    ? @"本地媒体已移到文件可见目录"
                    : @"本地媒体已移回 App 容器");
                [weakSelf rebuild];
                [weakSelf.table reloadData];
            }
        }];
    } else if (key.length) {
        [[LAAppSettings sharedSettings] setValue:@(sw.on) forKey:key];
    }
    if ([key isEqualToString:@"hideStatusBar"]) {
        [self setNeedsStatusBarAppearanceUpdate];
        [self.navigationController setNeedsStatusBarAppearanceUpdate];
    }
}

- (void)showMenuForRow:(NSDictionary *)row {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:row[@"title"] message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    id current = [[LAAppSettings sharedSettings] valueForKey:row[@"key"]];
    __weak typeof(self) weakSelf = self;
    for (NSArray *opt in row[@"options"]) {
        NSString *title = [opt[0] isEqual:current]
            ? [NSString stringWithFormat:@"✓ %@", opt[1]] : opt[1];
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            // v5.41: changing the global thumb-video spec
            // clears every preview once; the grid regenerates
            // at the new spec (old behaviour).
            BOOL thumbSpec = [@[@"thumbVideoFormat",
                @"thumbVideoDuration", @"thumbVideoContentMode",
                @"thumbVideoSegments", @"thumbVideoSegmentSeconds"]
                containsObject:row[@"key"]];
            BOOL changed = ![opt[0] isEqual:current];
            [[LAAppSettings sharedSettings] setValue:opt[0] forKey:row[@"key"]];
            if (thumbSpec && changed)
                [[LAPreviewCache sharedCache] clearCache];
            // 黑暗模式 flips live: Root also applies on the change
            // notification, but applying to the window right here
            // makes the settings sheet itself switch instantly.
            if ([row[@"key"] isEqualToString:@"appearance"])
                [[LAAppSettings sharedSettings]
                    applyAppearanceToWindow:weakSelf.view.window];
            [weakSelf rebuild];
            [weakSelf.table reloadData];
            if (thumbSpec && changed)
                [weakSelf refreshBreakdownAsync];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.table;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    if ([row[@"type"] isEqualToString:@"category"]) {
        LASettingsViewController *sub = [[LASettingsViewController alloc] init];
        sub.category = row[@"title"];
        sub.cachedBreakdown = self.cachedBreakdown;
        sub.onLockNow = self.onLockNow;
        sub.onChangePassword = self.onChangePassword;
        sub.onSetDecoyPassword = self.onSetDecoyPassword;
        [self.navigationController pushViewController:sub animated:YES];
        return;
    }
    if ([row[@"type"] isEqualToString:@"menu"]) {
        [self showMenuForRow:row];
        return;
    }
    NSString *action = row[@"action"];
    if ([action isEqualToString:@"lock"]) {
        [self dismissViewControllerAnimated:YES completion:^{
            if (self.onLockNow) self.onLockNow();
        }];
    } else if ([action isEqualToString:@"password"]) {
        if (self.onChangePassword) self.onChangePassword();
    } else if ([action isEqualToString:@"decoy"]) {
        if (self.onSetDecoyPassword) self.onSetDecoyPassword();
    } else if ([action isEqualToString:@"crashLog"]) {
        [LADiagnostics presentLatestLogFrom:self];
    } else if ([action isEqualToString:@"thumbBitrate"]) {
        [self.navigationController pushViewController:
            [[LAThumbVideoBitrateViewController alloc] init]
            animated:YES];
    } else if ([action isEqualToString:@"clearPreviewVideo"] ||
               [action isEqualToString:@"clearPreviewLive"]) {
        BOOL live = [action isEqualToString:@"clearPreviewLive"];
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:live ? @"清除 Live 图预览缓存？"
                                          : @"清除视频预览缓存？"
            message:@"将删除全部对应缩略预览缓存，之后按当前规格重新生成。原视频不受影响。"
            preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"清除"
            style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *a) {
                [[LAPreviewCache sharedCache] clearCacheForLive:live];
                [weakSelf refreshBreakdownAsync];
                LAShowToast(weakSelf.view, live
                    ? @"已清除 Live 图预览缓存"
                    : @"已清除视频预览缓存");
            }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else if ([action isEqualToString:@"zoneSpeed"]) {
        [self.navigationController pushViewController:
            [[LAZoneSpeedViewController alloc] init] animated:YES];
    } else if ([action isEqualToString:@"guide"]) {
        [self.navigationController pushViewController:
            [[LAGuideViewController alloc] init] animated:YES];
    } else if ([action isEqualToString:@"backup"]) {
        [self backupTapped];
    } else if ([action isEqualToString:@"restore"]) {
        [self restoreTapped];
    }
}

#pragma mark Backup / restore

- (void)backupTapped {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyyMMdd-HHmm";
    NSString *name = [NSString stringWithFormat:@"本地相册备份-%@.zip",
                      [fmt stringFromDate:[NSDate date]]];
    NSURL *url = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:name];
    __weak typeof(self) weakSelf = self;
    __block BOOL cancelled = NO;
    LAProgressHUD *hud = [LAProgressHUD showOn:self.view
        title:@"正在导出备份" cancel:^{ cancelled = YES; }];
    // Zipping a large library can take a while; keep the UI alive.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL ok = [[LAStore sharedStore] exportBackupToURL:url
            progress:^(double f) { [hud update:f detail:nil]; }
            error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            [hud dismiss];
            if (cancelled) return;
            if (!ok) {
                LAShowToast(weakSelf.view,
                    [NSString stringWithFormat:@"备份失败：%@",
                     error.localizedDescription ?: @"未知错误"]);
                return;
            }
            UIActivityViewController *share = [[UIActivityViewController alloc]
                initWithActivityItems:@[url] applicationActivities:nil];
            share.popoverPresentationController.sourceView = weakSelf.table;
            [weakSelf presentViewController:share animated:YES completion:nil];
        });
    });
}

- (void)restoreTapped {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeZIP] asCopy:YES];
    picker.allowsMultipleSelection = NO;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"从备份恢复？"
                         message:@"将把备份里的相册和照片合并导入本地图库。已存在的同 id 记录会跳过，现有数据不会被覆盖或删除。备份不含私密相册密码，私密相册恢复后仍需用当前密码打开。"
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *error = nil;
            NSDictionary *result = [[LAStore sharedStore]
                restoreBackupAtURL:url error:&error];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!result) {
                    LAShowToast(weakSelf.view,
                        [NSString stringWithFormat:@"恢复失败：%@",
                         error.localizedDescription ?: @"未知错误"]);
                    return;
                }
                LAShowToast(weakSelf.view,
                    [NSString stringWithFormat:@"已恢复 %@ 项照片/视频、%@ 个相册（跳过 %@ 项已存在）",
                     result[@"items"], result[@"albums"], result[@"skipped"]]);
                [weakSelf rebuild];
                [weakSelf.table reloadData];
            });
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

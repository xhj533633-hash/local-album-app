#import "LAWatermarkEditor.h"
#import "WMGlass.h"
#import "WMExporter.h"
#import <CoreImage/CoreImage.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// 可拖双端点时间条：高亮区间 + 两端圆点，拖动改开始/结束比例
@interface WMRangeBarView : UIView
@property (nonatomic) CGFloat startFrac;
@property (nonatomic) CGFloat endFrac;
@property (nonatomic, copy) void (^onChange)(CGFloat startFrac, CGFloat endFrac);
@end

@implementation WMRangeBarView {
    NSInteger _dragHandle; // 0 开始，1 结束，-1 无
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _startFrac = 0.667;
        _endFrac = 1.0;
        _dragHandle = -1;
        self.backgroundColor = [UIColor clearColor];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (void)applyStartFrac:(CGFloat)s endFrac:(CGFloat)e {
    _startFrac = MIN(1.0, MAX(0.0, s));
    _endFrac = MIN(1.0, MAX(_startFrac, e));
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGFloat trackH = 34;
    CGRect track = CGRectMake(9, (rect.size.height - trackH) / 2,
                              rect.size.width - 18, trackH);
    UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:track cornerRadius:10];
    [[UIColor colorWithWhite:0.94 alpha:1] setFill];
    [bg fill];
    CGFloat x0 = track.origin.x + track.size.width * self.startFrac;
    CGFloat x1 = track.origin.x + track.size.width * self.endFrac;
    CGRect hl = CGRectMake(x0, track.origin.y, MAX(0, x1 - x0), trackH);
    UIBezierPath *hlPath = [UIBezierPath bezierPathWithRoundedRect:hl cornerRadius:10];
    [[UIColor colorWithWhite:0.07 alpha:0.88] setFill];
    [hlPath fill];
    for (NSNumber *xNum in @[@(x0), @(x1)]) {
        CGFloat cx = xNum.doubleValue;
        CGRect dot = CGRectMake(cx - 9, rect.size.height / 2 - 9, 18, 18);
        UIBezierPath *circle = [UIBezierPath bezierPathWithOvalInRect:dot];
        [[UIColor whiteColor] setFill];
        [circle fill];
        [[UIColor colorWithWhite:0 alpha:0.15] setStroke];
        circle.lineWidth = 0.5;
        [circle stroke];
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CGFloat trackX = 9, trackW = self.bounds.size.width - 18;
    CGFloat locX = [pan locationInView:self].x;
    CGFloat frac = MIN(1.0, MAX(0.0, (locX - trackX) / MAX(1, trackW)));
    if (pan.state == UIGestureRecognizerStateBegan) {
        CGFloat dStart = fabs(frac - self.startFrac);
        CGFloat dEnd = fabs(frac - self.endFrac);
        _dragHandle = (dStart <= dEnd) ? 0 : 1;
    }
    if (_dragHandle == 0) {
        [self applyStartFrac:MIN(frac, self.endFrac) endFrac:self.endFrac];
    } else if (_dragHandle == 1) {
        [self applyStartFrac:self.startFrac endFrac:MAX(frac, self.startFrac)];
    }
    if (self.onChange) self.onChange(self.startFrac, self.endFrac);
    if (pan.state == UIGestureRecognizerStateEnded ||
        pan.state == UIGestureRecognizerStateCancelled)
        _dragHandle = -1;
}

@end

@interface LAWatermarkEditor () <UITextFieldDelegate, PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic) BOOL doneLongFired;
@property (nonatomic, strong) WMTemplate *work; // 编辑副本，完成才保存
@property (nonatomic, strong) NSURL *videoURL;
@property (nonatomic, strong) AVAsset *videoAsset; // 相册直读预览
@property (nonatomic, strong) UIImage *previewImage; // 图片预览（静态）
@property (nonatomic, strong) UIImageView *previewImageView;
@property (nonatomic, copy) void (^onDone)(WMTemplate *, BOOL);
@property (nonatomic, strong) UIView *previewView;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UIImageView *watermarkView;
@property (nonatomic, strong) UIView *handleView;
@property (nonatomic, strong) UILabel *outsideLabel;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UISlider *progressSlider;
@property (nonatomic, strong) UISegmentedControl *blendSeg;
@property (nonatomic, strong) UISlider *sizeSlider;
@property (nonatomic, strong) UILabel *sizeValue;
@property (nonatomic, strong) UISlider *opacitySlider;
@property (nonatomic, strong) UILabel *opacityValue;
@property (nonatomic, strong) UISlider *toneSlider;
@property (nonatomic, strong) UILabel *toneValue;
@property (nonatomic, strong) CIContext *toneContext; // 图片预览渲染质感用
@property (nonatomic, copy) NSString *toneContextSpaceName; // toneContext 的工作色彩空间名
@property (nonatomic) NSInteger toneRenderGeneration; // 图片预览异步渲染代次，旧结果丢弃
@property (nonatomic, assign) CGColorSpaceRef previewWorkingSpace; // 视频预览工作空间（持有，dealloc 释放）
@property (nonatomic, strong) UISegmentedControl *timeSeg;
@property (nonatomic, strong) UIView *ratioBox;
@property (nonatomic, strong) UIView *secondsBox;
@property (nonatomic, strong) UIView *lastBox;
@property (nonatomic, strong) WMRangeBarView *rangeBar;
@property (nonatomic, strong) UITextField *startPctField;
@property (nonatomic, strong) UITextField *endPctField;
@property (nonatomic, strong) UITextField *startSecField;
@property (nonatomic, strong) UITextField *endSecField;
@property (nonatomic, strong) UITextField *lastSecField;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) CGSize videoSize; // 方向修正后的画面尺寸
@property (nonatomic, strong) id timeObserver;
@end

@implementation LAWatermarkEditor

- (instancetype)initWithTemplate:(WMTemplate *)template
                        videoURL:(NSURL *)videoURL
                          onDone:(void (^)(WMTemplate *, BOOL))onDone {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _work = [template copy];
        _videoURL = videoURL;
        _onDone = onDone;
    }
    return self;
}

- (instancetype)initWithTemplate:(WMTemplate *)template
                    previewImage:(UIImage *)previewImage
                          onDone:(void (^)(WMTemplate *, BOOL))onDone {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _work = [template copy];
        _previewImage = previewImage;
        _onDone = onDone;
    }
    return self;
}

- (instancetype)initWithTemplate:(WMTemplate *)template
                      videoAsset:(AVAsset *)videoAsset
                          onDone:(void (^)(WMTemplate *, BOOL))onDone {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _work = [template copy];
        _videoAsset = videoAsset;
        _onDone = onDone;
    }
    return self;
}

- (void)dealloc {
    if (_previewWorkingSpace) CGColorSpaceRelease(_previewWorkingSpace);
    if (self.timeObserver) [self.player removeTimeObserver:self.timeObserver];
    [self.player pause];
}

- (UILabel *)makeLabel:(NSString *)text size:(CGFloat)size bold:(BOOL)bold {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = bold ? [UIFont boldSystemFontOfSize:size]
                  : [UIFont systemFontOfSize:size];
    l.textColor = [UIColor labelColor];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

- (UITextField *)makeField:(NSString *)placeholder {
    UITextField *f = [[UITextField alloc] init];
    f.placeholder = placeholder;
    f.keyboardType = UIKeyboardTypeDecimalPad;
    f.textAlignment = NSTextAlignmentCenter;
    f.backgroundColor = [UIColor colorWithWhite:0.96 alpha:1];
    f.layer.cornerRadius = 10;
    f.layer.cornerCurve = kCACornerCurveContinuous;
    f.font = [UIFont systemFontOfSize:15];
    f.delegate = self;
    f.translatesAutoresizingMaskIntoConstraints = NO;
    [f addTarget:self action:@selector(fieldChanged:)
        forControlEvents:UIControlEventEditingDidEnd];
    return f;
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor whiteColor];
    self.title = @"编辑水印";

    __weak typeof(self) weakSelf = self;
    UIBarButtonItem *closeItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"xmark"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(closeTapped)];
    closeItem.tintColor = [UIColor labelColor];
    self.navigationItem.leftBarButtonItem = closeItem;

    UIButton *doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [doneBtn setTitle:@"完成" forState:UIControlStateNormal];
    doneBtn.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    [doneBtn setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [doneBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        [weakSelf finishEditingCopy:NO];
    }] forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *doneLP = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(doneLongPressed:)];
    doneLP.minimumPressDuration = 0.45;
    [doneBtn addGestureRecognizer:doneLP];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithCustomView:doneBtn];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    UIView *content = [[UIView alloc] init];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    // 预览区
    self.previewView = [[UIView alloc] init];
    self.previewView.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1];
    self.previewView.layer.cornerRadius = 18;
    self.previewView.layer.cornerCurve = kCACornerCurveContinuous;
    self.previewView.clipsToBounds = YES;
    self.previewView.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.previewView];

    self.watermarkView = [[UIImageView alloc] init];
    self.watermarkView.contentMode = UIViewContentModeScaleAspectFit;
    self.watermarkView.userInteractionEnabled = YES;
    [self.previewView addSubview:self.watermarkView];
    UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleWatermarkDrag:)];
    [self.watermarkView addGestureRecognizer:drag];

    self.handleView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
    self.handleView.backgroundColor = [UIColor whiteColor];
    self.handleView.layer.cornerRadius = 13;
    self.handleView.layer.shadowColor = [UIColor blackColor].CGColor;
    self.handleView.layer.shadowOpacity = 0.3;
    self.handleView.layer.shadowRadius = 4;
    self.handleView.layer.shadowOffset = CGSizeMake(0, 1);
    [self.previewView addSubview:self.handleView];
    UIPanGestureRecognizer *resize = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleResizeDrag:)];
    [self.handleView addGestureRecognizer:resize];

    self.outsideLabel = [self makeLabel:@"此时间无水印" size:12 bold:YES];
    self.outsideLabel.textColor = [UIColor whiteColor];
    self.outsideLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    self.outsideLabel.layer.cornerRadius = 999;
    self.outsideLabel.clipsToBounds = YES;
    self.outsideLabel.textAlignment = NSTextAlignmentCenter;
    [self.previewView addSubview:self.outsideLabel];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handlePreviewTap:)];
    [self.previewView addGestureRecognizer:tap];

    self.timeLabel = [self makeLabel:@"0:00 / 0:00" size:12 bold:NO];
    self.timeLabel.textColor = [UIColor secondaryLabelColor];
    [content addSubview:self.timeLabel];
    self.progressSlider = [[UISlider alloc] init];
    self.progressSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.progressSlider addTarget:self action:@selector(progressChanged:)
                  forControlEvents:UIControlEventValueChanged];
    [content addSubview:self.progressSlider];

    UILabel *hint = [self makeLabel:self.previewImage
        ? @"拖动水印摆位置 · 拉右下角圆点改大小"
        : @"拖动水印摆位置 · 拉右下角圆点改大小 · 点画面播放/暂停"
                               size:12 bold:NO];
    hint.textColor = [UIColor secondaryLabelColor];
    [content addSubview:hint];

    // 位置预设（UIMenu）
    UIButton *presetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [presetBtn setTitle:@"位置预设" forState:UIControlStateNormal];
    presetBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [presetBtn setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    presetBtn.showsMenuAsPrimaryAction = YES;
    presetBtn.menu = [UIMenu menuWithTitle:@"位置预设" children:@[
        [UIAction actionWithTitle:@"左上" image:nil identifier:nil
                          handler:^(__kindof UIAction *a) { [weakSelf applyPresetX:0.03 y:0.03]; }],
        [UIAction actionWithTitle:@"右上" image:nil identifier:nil
                          handler:^(__kindof UIAction *a) {
                              [weakSelf applyPresetX:0.97 - weakSelf.work.widthRatio y:0.03]; }],
        [UIAction actionWithTitle:@"左下" image:nil identifier:nil
                          handler:^(__kindof UIAction *a) { [weakSelf applyPresetX:0.03 y:0.85]; }],
        [UIAction actionWithTitle:@"右下" image:nil identifier:nil
                          handler:^(__kindof UIAction *a) {
                              [weakSelf applyPresetX:0.97 - weakSelf.work.widthRatio y:0.85]; }],
        [UIAction actionWithTitle:@"居中" image:nil identifier:nil
                          handler:^(__kindof UIAction *a) {
                              [weakSelf applyPresetX:(1 - weakSelf.work.widthRatio) / 2 y:0.45]; }],
    ]];
    presetBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:presetBtn];
    // v5.05: 选择水印 (new in LocalAlbum port)
    UIButton *pickBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [pickBtn setTitle:@"选择水印" forState:UIControlStateNormal];
    pickBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [pickBtn setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    pickBtn.translatesAutoresizingMaskIntoConstraints = NO;
    pickBtn.menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:@"从相册选"
            image:[UIImage systemImageNamed:@"photo.on.rectangle"]
            identifier:nil
            handler:^(__kindof UIAction *a) { [weakSelf pickWatermark]; }],
        [UIAction actionWithTitle:@"从文件选"
            image:[UIImage systemImageNamed:@"folder"]
            identifier:nil
            handler:^(__kindof UIAction *a) { [weakSelf pickWatermarkFromFiles]; }],
    ]];
    pickBtn.showsMenuAsPrimaryAction = YES;
    [content addSubview:pickBtn];

    // 混合模式
    self.blendSeg = [[UISegmentedControl alloc]
        initWithItems:@[@"叠加", @"普通", @"正片叠底"]];
    self.blendSeg.selectedSegmentIndex = self.work.blendMode;
    self.blendSeg.translatesAutoresizingMaskIntoConstraints = NO;
    [self.blendSeg addTarget:self action:@selector(blendChanged:)
            forControlEvents:UIControlEventValueChanged];
    [content addSubview:self.blendSeg];

    UILabel *sizeTitle = [self makeLabel:@"大小" size:14 bold:NO];
    [content addSubview:sizeTitle];
    self.sizeValue = [self makeLabel:@"" size:14 bold:YES];
    self.sizeValue.textAlignment = NSTextAlignmentRight;
    [content addSubview:self.sizeValue];
    self.sizeSlider = [[UISlider alloc] init];
    self.sizeSlider.minimumValue = 0.05;
    self.sizeSlider.maximumValue = 0.80;
    self.sizeSlider.value = self.work.widthRatio;
    self.sizeSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sizeSlider addTarget:self action:@selector(sizeChanged:)
              forControlEvents:UIControlEventValueChanged];
    [content addSubview:self.sizeSlider];

    UILabel *opacityTitle = [self makeLabel:@"不透明度" size:14 bold:NO];
    [content addSubview:opacityTitle];
    self.opacityValue = [self makeLabel:@"" size:14 bold:YES];
    self.opacityValue.textAlignment = NSTextAlignmentRight;
    [content addSubview:self.opacityValue];
    self.opacitySlider = [[UISlider alloc] init];
    self.opacitySlider.minimumValue = 0.10;
    self.opacitySlider.maximumValue = 1.00;
    self.opacitySlider.value = self.work.opacity;
    self.opacitySlider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.opacitySlider addTarget:self action:@selector(opacityChanged:)
                 forControlEvents:UIControlEventValueChanged];
    [content addSubview:self.opacitySlider];

    UILabel *toneTitle = [self makeLabel:@"质感" size:14 bold:NO];
    [content addSubview:toneTitle];
    self.toneValue = [self makeLabel:@"" size:14 bold:YES];
    self.toneValue.textAlignment = NSTextAlignmentRight;
    [content addSubview:self.toneValue];
    self.toneSlider = [[UISlider alloc] init];
    self.toneSlider.minimumValue = 0;
    self.toneSlider.maximumValue = 1.00;
    self.toneSlider.value = self.work.toneStrength;
    self.toneSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.toneSlider addTarget:self action:@selector(toneChanged:)
              forControlEvents:UIControlEventValueChanged];
    [content addSubview:self.toneSlider];

    // 时间段
    UILabel *timeTitle = [self makeLabel:@"水印时间段" size:15 bold:YES];
    [content addSubview:timeTitle];
    self.timeSeg = [[UISegmentedControl alloc]
        initWithItems:@[@"按比例", @"按秒数", @"最后 N 秒"]];
    self.timeSeg.selectedSegmentIndex = self.work.timeMode;
    self.timeSeg.translatesAutoresizingMaskIntoConstraints = NO;
    [self.timeSeg addTarget:self action:@selector(timeModeChanged:)
           forControlEvents:UIControlEventValueChanged];
    [content addSubview:self.timeSeg];

    // 按比例：时间条 + 百分比输入
    self.ratioBox = [[UIView alloc] init];
    self.ratioBox.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.ratioBox];
    self.rangeBar = [[WMRangeBarView alloc] init];
    [self.rangeBar applyStartFrac:self.work.startRatio endFrac:self.work.endRatio];
    self.rangeBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.rangeBar.onChange = ^(CGFloat s, CGFloat e) {
        weakSelf.work.startRatio = s;
        weakSelf.work.endRatio = e;
        weakSelf.startPctField.text = [NSString stringWithFormat:@"%.1f", s * 100];
        weakSelf.endPctField.text = [NSString stringWithFormat:@"%.1f", e * 100];
        [weakSelf refreshOutsideState];
    };
    [self.ratioBox addSubview:self.rangeBar];
    self.startPctField = [self makeField:@"开始 %"];
    self.endPctField = [self makeField:@"结束 %"];
    self.startPctField.text = [NSString stringWithFormat:@"%.1f", self.work.startRatio * 100];
    self.endPctField.text = [NSString stringWithFormat:@"%.1f", self.work.endRatio * 100];
    [self.ratioBox addSubview:self.startPctField];
    [self.ratioBox addSubview:self.endPctField];
    UILabel *pctHint = [self makeLabel:@"开始 % – 结束 %，批量里不同时长自动等比"
                                  size:12 bold:NO];
    pctHint.textColor = [UIColor secondaryLabelColor];
    [self.ratioBox addSubview:pctHint];

    // 按秒数
    self.secondsBox = [[UIView alloc] init];
    self.secondsBox.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.secondsBox];
    self.startSecField = [self makeField:@"开始秒"];
    self.endSecField = [self makeField:@"结束秒（0=结尾）"];
    self.startSecField.text = [NSString stringWithFormat:@"%.1f", self.work.startSec];
    self.endSecField.text = [NSString stringWithFormat:@"%.1f", self.work.endSec];
    [self.secondsBox addSubview:self.startSecField];
    [self.secondsBox addSubview:self.endSecField];
    UILabel *secHint = [self makeLabel:@"第几秒到第几秒，结束填 0 是到结尾" size:12 bold:NO];
    secHint.textColor = [UIColor secondaryLabelColor];
    [self.secondsBox addSubview:secHint];

    // 最后 N 秒
    self.lastBox = [[UIView alloc] init];
    self.lastBox.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.lastBox];
    self.lastSecField = [self makeField:@"秒数"];
    self.lastSecField.text = [NSString stringWithFormat:@"%.0f", self.work.lastSec];
    [self.lastBox addSubview:self.lastSecField];
    UILabel *lastHint = [self makeLabel:@"不管视频多长，只在最后 N 秒出现" size:12 bold:NO];
    lastHint.textColor = [UIColor secondaryLabelColor];
    [self.lastBox addSubview:lastHint];

    UILayoutGuide *m = content.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.previewView.topAnchor constraintEqualToAnchor:content.topAnchor constant:12],
        [self.previewView.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.previewView.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [self.previewView.heightAnchor constraintEqualToConstant:440],

        [self.outsideLabel.topAnchor constraintEqualToAnchor:self.previewView.topAnchor constant:12],
        [self.outsideLabel.centerXAnchor constraintEqualToAnchor:self.previewView.centerXAnchor],
        [self.outsideLabel.widthAnchor constraintEqualToConstant:110],
        [self.outsideLabel.heightAnchor constraintEqualToConstant:26],

        [self.timeLabel.topAnchor constraintEqualToAnchor:self.previewView.bottomAnchor constant:10],
        [self.timeLabel.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.progressSlider.centerYAnchor constraintEqualToAnchor:self.timeLabel.centerYAnchor],
        [self.progressSlider.leadingAnchor constraintEqualToAnchor:self.timeLabel.trailingAnchor constant:12],
        [self.progressSlider.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],

        [hint.topAnchor constraintEqualToAnchor:self.timeLabel.bottomAnchor constant:8],
        [hint.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [presetBtn.centerYAnchor constraintEqualToAnchor:hint.centerYAnchor],
        [presetBtn.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [pickBtn.centerYAnchor constraintEqualToAnchor:hint.centerYAnchor],
        [pickBtn.trailingAnchor constraintEqualToAnchor:presetBtn.leadingAnchor constant:-16],

        [self.blendSeg.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:16],
        [self.blendSeg.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.blendSeg.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],

        // v5.05 user: label + slider + percent on ONE row each
        [sizeTitle.topAnchor constraintEqualToAnchor:self.blendSeg.bottomAnchor constant:18],
        [sizeTitle.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [sizeTitle.widthAnchor constraintEqualToConstant:64],
        [self.sizeSlider.centerYAnchor constraintEqualToAnchor:sizeTitle.centerYAnchor],
        [self.sizeSlider.leadingAnchor constraintEqualToAnchor:sizeTitle.trailingAnchor constant:12],
        [self.sizeValue.centerYAnchor constraintEqualToAnchor:sizeTitle.centerYAnchor],
        [self.sizeValue.leadingAnchor constraintEqualToAnchor:self.sizeSlider.trailingAnchor constant:12],
        [self.sizeValue.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [self.sizeValue.widthAnchor constraintEqualToConstant:52],

        [opacityTitle.topAnchor constraintEqualToAnchor:sizeTitle.bottomAnchor constant:26],
        [opacityTitle.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [opacityTitle.widthAnchor constraintEqualToConstant:64],
        [self.opacitySlider.centerYAnchor constraintEqualToAnchor:opacityTitle.centerYAnchor],
        [self.opacitySlider.leadingAnchor constraintEqualToAnchor:opacityTitle.trailingAnchor constant:12],
        [self.opacityValue.centerYAnchor constraintEqualToAnchor:opacityTitle.centerYAnchor],
        [self.opacityValue.leadingAnchor constraintEqualToAnchor:self.opacitySlider.trailingAnchor constant:12],
        [self.opacityValue.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [self.opacityValue.widthAnchor constraintEqualToConstant:52],

        [toneTitle.topAnchor constraintEqualToAnchor:opacityTitle.bottomAnchor constant:26],
        [toneTitle.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [toneTitle.widthAnchor constraintEqualToConstant:64],
        [self.toneSlider.centerYAnchor constraintEqualToAnchor:toneTitle.centerYAnchor],
        [self.toneSlider.leadingAnchor constraintEqualToAnchor:toneTitle.trailingAnchor constant:12],
        [self.toneValue.centerYAnchor constraintEqualToAnchor:toneTitle.centerYAnchor],
        [self.toneValue.leadingAnchor constraintEqualToAnchor:self.toneSlider.trailingAnchor constant:12],
        [self.toneValue.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [self.toneValue.widthAnchor constraintEqualToConstant:52],

        [timeTitle.topAnchor constraintEqualToAnchor:toneTitle.bottomAnchor constant:26],
        [timeTitle.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.timeSeg.topAnchor constraintEqualToAnchor:timeTitle.bottomAnchor constant:10],
        [self.timeSeg.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.timeSeg.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],

        [self.ratioBox.topAnchor constraintEqualToAnchor:self.timeSeg.bottomAnchor constant:12],
        [self.ratioBox.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.ratioBox.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [self.rangeBar.topAnchor constraintEqualToAnchor:self.ratioBox.topAnchor],
        [self.rangeBar.leadingAnchor constraintEqualToAnchor:self.ratioBox.leadingAnchor],
        [self.rangeBar.trailingAnchor constraintEqualToAnchor:self.ratioBox.trailingAnchor],
        [self.rangeBar.heightAnchor constraintEqualToConstant:44],
        [self.startPctField.topAnchor constraintEqualToAnchor:self.rangeBar.bottomAnchor constant:8],
        [self.startPctField.leadingAnchor constraintEqualToAnchor:self.ratioBox.leadingAnchor],
        [self.startPctField.widthAnchor constraintEqualToConstant:110],
        [self.startPctField.heightAnchor constraintEqualToConstant:40],
        [self.endPctField.topAnchor constraintEqualToAnchor:self.startPctField.topAnchor],
        [self.endPctField.leadingAnchor constraintEqualToAnchor:self.startPctField.trailingAnchor constant:12],
        [self.endPctField.widthAnchor constraintEqualToConstant:110],
        [self.endPctField.heightAnchor constraintEqualToConstant:40],
        [pctHint.topAnchor constraintEqualToAnchor:self.startPctField.bottomAnchor constant:8],
        [pctHint.leadingAnchor constraintEqualToAnchor:self.ratioBox.leadingAnchor],
        [pctHint.bottomAnchor constraintEqualToAnchor:self.ratioBox.bottomAnchor],

        [self.secondsBox.topAnchor constraintEqualToAnchor:self.timeSeg.bottomAnchor constant:12],
        [self.secondsBox.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.secondsBox.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [self.startSecField.topAnchor constraintEqualToAnchor:self.secondsBox.topAnchor],
        [self.startSecField.leadingAnchor constraintEqualToAnchor:self.secondsBox.leadingAnchor],
        [self.startSecField.widthAnchor constraintEqualToConstant:110],
        [self.startSecField.heightAnchor constraintEqualToConstant:40],
        [self.endSecField.topAnchor constraintEqualToAnchor:self.startSecField.topAnchor],
        [self.endSecField.leadingAnchor constraintEqualToAnchor:self.startSecField.trailingAnchor constant:12],
        [self.endSecField.widthAnchor constraintEqualToConstant:150],
        [self.endSecField.heightAnchor constraintEqualToConstant:40],
        [secHint.topAnchor constraintEqualToAnchor:self.startSecField.bottomAnchor constant:8],
        [secHint.leadingAnchor constraintEqualToAnchor:self.secondsBox.leadingAnchor],
        [secHint.bottomAnchor constraintEqualToAnchor:self.secondsBox.bottomAnchor],

        [self.lastBox.topAnchor constraintEqualToAnchor:self.timeSeg.bottomAnchor constant:12],
        [self.lastBox.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [self.lastBox.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [self.lastSecField.topAnchor constraintEqualToAnchor:self.lastBox.topAnchor],
        [self.lastSecField.leadingAnchor constraintEqualToAnchor:self.lastBox.leadingAnchor],
        [self.lastSecField.widthAnchor constraintEqualToConstant:110],
        [self.lastSecField.heightAnchor constraintEqualToConstant:40],
        [lastHint.topAnchor constraintEqualToAnchor:self.lastSecField.bottomAnchor constant:8],
        [lastHint.leadingAnchor constraintEqualToAnchor:self.lastBox.leadingAnchor],
        [lastHint.bottomAnchor constraintEqualToAnchor:self.lastBox.bottomAnchor],

        [content.bottomAnchor constraintEqualToAnchor:self.ratioBox.bottomAnchor constant:40],
    ]];

    if (self.previewImage) {
        // 时间段对图片无意义：保留控件（视频还要用）但置灰不可改
        timeTitle.text = @"水印时间段（图片不适用）";
        self.timeSeg.enabled = NO;
        self.timeSeg.alpha = 0.4;
        for (UIView *box in @[self.ratioBox, self.secondsBox, self.lastBox]) {
            box.alpha = 0.4;
            box.userInteractionEnabled = NO;
        }
        self.progressSlider.enabled = NO;
        self.progressSlider.alpha = 0.4;
    }

    [self setupPreview];
    [self applyTonePreview];
    [self applyBlendPreview];
    [self refreshValueLabels];
    [self refreshTimeModeBoxes];
}

- (void)setupPreview {
    UIImage *wm = [UIImage imageWithContentsOfFile:[WMTemplate watermarkImagePath]];
    self.watermarkView.image = wm;
    self.videoSize = CGSizeMake(720, 1280);
    self.duration = 0;
    if (self.previewImage) {
        // 静态图片预览：尺寸按像素算，方向已由 UIImage 处理
        CGFloat scale = MAX(1, self.previewImage.scale);
        self.videoSize = CGSizeMake(self.previewImage.size.width * scale,
                                    self.previewImage.size.height * scale);
        self.duration = 0;
        self.previewImageView = [[UIImageView alloc] initWithImage:self.previewImage];
        self.previewImageView.contentMode = UIViewContentModeScaleAspectFit;
        [self.previewView insertSubview:self.previewImageView atIndex:0];
        [self refreshPlaybackUI];
        return;
    }
    AVAsset *previewAsset = self.videoAsset
        ?: (self.videoURL ? [AVURLAsset URLAssetWithURL:self.videoURL options:nil] : nil);
    if (previewAsset) {
        AVAsset *asset = previewAsset;
        self.duration = CMTimeGetSeconds(asset.duration);
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (track) {
            CGRect r = CGRectApplyAffineTransform(
                CGRectMake(0, 0, track.naturalSize.width, track.naturalSize.height),
                track.preferredTransform);
            self.videoSize = CGSizeMake(fabs(r.size.width), fabs(r.size.height));
        }
        AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
        if (track) {
            // 质感实时预览：videoComposition 逐帧套与导出同一滤镜链，
            // handler 读当前滑杆值，拖动即时生效；强度 0 直通原帧。
            // 色彩与导出对齐（v1.8）：composition 色彩属性和 CI 工作空间
            // 都用导出的同一套（源 primaries 透传、HDR 映射 709 SDR），
            // 否则系统按默认色调映射，滑杆预览与导出成品颜色不一致。
            NSDictionary *colorProps = nil;
            CGColorSpaceRef workingSpace = NULL;
            [WMExporter videoColorInfoForTrack:track
                                    colorProps:&colorProps
                                  workingSpace:&workingSpace];
            self.previewWorkingSpace = workingSpace; // 持有，dealloc 释放
            CIContext *toneCtx = [CIContext contextWithOptions:@{
                kCIContextCacheIntermediates: @NO,
                kCIContextWorkingColorSpace: (__bridge id)workingSpace,
                kCIContextOutputColorSpace: (__bridge id)workingSpace,
            }];
            __weak typeof(self) weakSelfForTone = self;
            AVMutableVideoComposition *comp = [AVMutableVideoComposition
                videoCompositionWithAsset:asset
                applyingCIFiltersWithHandler:^(AVAsynchronousCIImageFilteringRequest *request) {
                    CGFloat strength = weakSelfForTone.work.toneStrength;
                    CIImage *img = request.sourceImage;
                    for (CIFilter *filter in
                         [WMExporter toneFiltersForStrength:strength]) {
                        [filter setValue:img forKey:kCIInputImageKey];
                        img = filter.outputImage ?: img;
                    }
                    [request finishWithImage:img context:toneCtx];
                }];
            comp.renderSize = self.videoSize;
            comp.colorPrimaries = colorProps[AVVideoColorPrimariesKey];
            comp.colorTransferFunction = colorProps[AVVideoTransferFunctionKey];
            comp.colorYCbCrMatrix = colorProps[AVVideoYCbCrMatrixKey];
            if (track.nominalFrameRate > 0)
                comp.frameDuration = CMTimeMake(1, (int32_t)lround(track.nominalFrameRate));
            item.videoComposition = comp;
        }
        self.player = [AVPlayer playerWithPlayerItem:item];
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        [self.previewView.layer insertSublayer:self.playerLayer atIndex:0];
        // 默认跳到区间开始处
        NSTimeInterval s, e;
        [self.work rangeForDuration:self.duration start:&s end:&e];
        [self.player seekToTime:CMTimeMakeWithSeconds(s, 600)
                toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
        __weak typeof(self) weakSelf = self;
        self.timeObserver = [self.player
            addPeriodicTimeObserverForInterval:CMTimeMake(1, 10)
                                         queue:dispatch_get_main_queue()
                                    usingBlock:^(CMTime time) {
            [weakSelf refreshPlaybackUI];
        }];
    } else {
        UILabel *empty = [self makeLabel:@"先选一个素材再预览" size:14 bold:NO];
        empty.textColor = [UIColor colorWithWhite:1 alpha:0.7];
        empty.textAlignment = NSTextAlignmentCenter;
        [self.previewView insertSubview:empty atIndex:0];
        [NSLayoutConstraint activateConstraints:@[
            [empty.centerXAnchor constraintEqualToAnchor:self.previewView.centerXAnchor],
            [empty.centerYAnchor constraintEqualToAnchor:self.previewView.centerYAnchor],
        ]];
    }
    [self refreshPlaybackUI];
}

// 画面在预览区里的实际矩形（aspect fit）
- (CGRect)videoRect {
    CGRect bounds = self.previewView.bounds;
    CGFloat vw = MAX(1, self.videoSize.width), vh = MAX(1, self.videoSize.height);
    CGFloat scale = MIN(bounds.size.width / vw, bounds.size.height / vh);
    CGSize size = CGSizeMake(vw * scale, vh * scale);
    return CGRectMake((bounds.size.width - size.width) / 2,
                      (bounds.size.height - size.height) / 2,
                      size.width, size.height);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.playerLayer.frame = self.previewView.bounds;
    self.previewImageView.frame = [self videoRect];
    [self layoutWatermark];
}

- (void)layoutWatermark {
    CGRect vr = [self videoRect];
    CGFloat wmW = vr.size.width * self.work.widthRatio;
    UIImage *img = self.watermarkView.image;
    CGFloat aspect = (img && img.size.width > 0) ? img.size.height / img.size.width : 0.5;
    CGFloat wmH = wmW * aspect;
    CGFloat x = vr.origin.x + vr.size.width * self.work.xRatio;
    CGFloat y = vr.origin.y + vr.size.height * self.work.yRatio;
    self.watermarkView.frame = CGRectMake(x, y, wmW, wmH);
    self.handleView.center = CGPointMake(x + wmW, y + wmH);
    [self refreshOutsideState];
}

- (void)refreshOutsideState {
    NSTimeInterval t = self.player ? CMTimeGetSeconds(self.player.currentTime) : 0;
    BOOL inside = self.previewImage != nil || (self.duration <= 0) ||
                  [self.work isTimeInRange:t duration:self.duration];
    self.watermarkView.alpha = self.work.opacity * (inside ? 1.0 : 0.25);
    self.outsideLabel.hidden = inside;
}

- (void)refreshPlaybackUI {
    NSTimeInterval t = self.player ? CMTimeGetSeconds(self.player.currentTime) : 0;
    if (!isfinite(t)) t = 0;
    if (self.previewImage) {
        self.timeLabel.text = @"图片";
        [self refreshOutsideState];
        return;
    }
    self.timeLabel.text = [NSString stringWithFormat:@"%d:%02d / %d:%02d",
        (int)t / 60, (int)t % 60, (int)self.duration / 60, (int)self.duration % 60];
    if (self.duration > 0 && !self.progressSlider.isTracking)
        self.progressSlider.value = t / self.duration;
    [self refreshOutsideState];
}

- (void)refreshValueLabels {
    self.sizeValue.text = [NSString stringWithFormat:@"%.0f%%", self.work.widthRatio * 100];
    self.opacityValue.text = [NSString stringWithFormat:@"%.0f%%", self.work.opacity * 100];
    self.toneValue.text = [NSString stringWithFormat:@"%.0f%%", self.work.toneStrength * 100];
}

// 质感预览：图片直接渲染滤镜后的图（与导出同公式）；
// 视频靠 videoComposition handler 读滑杆值，暂停时 seek 当前帧强制刷新。
- (void)applyTonePreview {
    if (self.previewImage && self.previewImageView) {
        NSArray *filters = [WMExporter toneFiltersForStrength:self.work.toneStrength];
        NSInteger generation = ++self.toneRenderGeneration;
        if (filters.count == 0 || !self.previewImage.CGImage) {
            self.previewImageView.image = self.previewImage;
            return;
        }
        // 色彩与导出对齐（v1.8）：工作/输出空间用原图色彩空间（导出同理），
        // 旧版默认 sRGB，P3 原图预览被压色、与导出成品不一致。
        CGColorSpaceRef srcSpace = CGImageGetColorSpace(self.previewImage.CGImage);
        if (!srcSpace || CGColorSpaceGetModel(srcSpace) != kCGColorSpaceModelRGB)
            srcSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        else
            srcSpace = CGColorSpaceRetain(srcSpace);
        NSString *spaceName = (__bridge_transfer NSString *)CGColorSpaceCopyName(srcSpace);
        if (!self.toneContext ||
            ![self.toneContextSpaceName isEqualToString:spaceName ?: @""]) {
            self.toneContext = [CIContext contextWithOptions:@{
                kCIContextCacheIntermediates: @NO,
                kCIContextWorkingColorSpace: (__bridge id)srcSpace,
                kCIContextOutputColorSpace: (__bridge id)srcSpace,
            }];
            self.toneContextSpaceName = spaceName ?: @"";
        }
        CIContext *context = self.toneContext;
        CIImage *img = [CIImage imageWithCGImage:self.previewImage.CGImage];
        CGFloat scale = self.previewImage.scale;
        UIImageOrientation orientation = self.previewImage.imageOrientation;
        __weak typeof(self) weakSelf = self;
        // 后台渲染 + 代次丢弃：滑杆拖动不卡主线程，旧帧不覆盖新帧
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            CIImage *result = img;
            for (CIFilter *filter in filters) {
                [filter setValue:result forKey:kCIInputImageKey];
                result = filter.outputImage ?: result;
            }
            CGImageRef rendered = [context createCGImage:result
                                                fromRect:result.extent
                                                  format:kCIFormatRGBA8
                                              colorSpace:srcSpace];
            CGColorSpaceRelease(srcSpace);
            UIImage *out = rendered
                ? [UIImage imageWithCGImage:rendered
                                      scale:scale
                                orientation:orientation]
                : nil;
            if (rendered) CGImageRelease(rendered);
            if (!out) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (weakSelf.toneRenderGeneration != generation) return;
                weakSelf.previewImageView.image = out;
            });
        });
    } else if (self.player && self.player.rate == 0) {
        [self.player seekToTime:self.player.currentTime
                toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    }
}

- (void)refreshTimeModeBoxes {
    self.ratioBox.hidden = self.work.timeMode != WMTimeModeRatio;
    self.secondsBox.hidden = self.work.timeMode != WMTimeModeSeconds;
    self.lastBox.hidden = self.work.timeMode != WMTimeModeLast;
    [self refreshOutsideState];
}

- (void)applyBlendPreview {
    switch (self.work.blendMode) {
        case WMBlendModeOverlay:
            self.watermarkView.layer.compositingFilter = @"overlayBlendMode";
            break;
        case WMBlendModeMultiply:
            self.watermarkView.layer.compositingFilter = @"multiplyBlendMode";
            break;
        case WMBlendModeNormal:
        default:
            self.watermarkView.layer.compositingFilter = nil;
            break;
    }
}

- (void)applyPresetX:(CGFloat)x y:(CGFloat)y {
    self.work.xRatio = MIN(1.0, MAX(0.0, x));
    self.work.yRatio = MIN(1.0, MAX(0.0, y));
    [self layoutWatermark];
}

#pragma mark - 交互

- (void)handleWatermarkDrag:(UIPanGestureRecognizer *)pan {
    CGRect vr = [self videoRect];
    CGPoint delta = [pan translationInView:self.previewView];
    [pan setTranslation:CGPointZero inView:self.previewView];
    self.work.xRatio = MIN(1.0 - self.work.widthRatio,
                           MAX(0.0, self.work.xRatio + delta.x / MAX(1, vr.size.width)));
    self.work.yRatio = MIN(0.98, MAX(0.0, self.work.yRatio + delta.y / MAX(1, vr.size.height)));
    [self layoutWatermark];
}

- (void)handleResizeDrag:(UIPanGestureRecognizer *)pan {
    CGRect vr = [self videoRect];
    CGPoint loc = [pan locationInView:self.previewView];
    CGFloat wmX = vr.origin.x + vr.size.width * self.work.xRatio;
    self.work.widthRatio = MIN(0.80, MAX(0.05, (loc.x - wmX) / MAX(1, vr.size.width)));
    self.sizeSlider.value = self.work.widthRatio;
    [self refreshValueLabels];
    [self layoutWatermark];
}

- (void)handlePreviewTap:(UITapGestureRecognizer *)tap {
    if (!self.player) return;
    if (self.player.rate > 0) {
        [self.player pause];
    } else {
        NSTimeInterval t = CMTimeGetSeconds(self.player.currentTime);
        if (self.duration > 0 && t >= self.duration - 0.05) {
            // v5.56 replay: zero-tolerance seek to zero and
            // play only after it lands (same as viewer v5.55);
            // tolerant seek + immediate play restarted short
            // videos mid-way. Callback re-checks player/item.
            AVPlayer *pl = self.player;
            AVPlayerItem *item = pl.currentItem;
            __weak typeof(self) weakSelf = self;
            [pl seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero
                toleranceAfter:kCMTimeZero
                completionHandler:^(BOOL done) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!done || weakSelf.player != pl ||
                        pl.currentItem != item)
                        return;
                    [pl playImmediatelyAtRate:1.0];
                });
            }];
        } else {
            [self.player play];
        }
    }
}

- (void)progressChanged:(UISlider *)slider {
    if (!self.player || self.duration <= 0) return;
    [self.player seekToTime:CMTimeMakeWithSeconds(slider.value * self.duration, 600)
            toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    [self refreshOutsideState];
}

- (void)blendChanged:(UISegmentedControl *)seg {
    self.work.blendMode = seg.selectedSegmentIndex;
    [self applyBlendPreview];
}

- (void)sizeChanged:(UISlider *)slider {
    self.work.widthRatio = slider.value;
    [self refreshValueLabels];
    [self layoutWatermark];
}

- (void)opacityChanged:(UISlider *)slider {
    self.work.opacity = slider.value;
    [self refreshValueLabels];
    [self refreshOutsideState];
}

- (void)toneChanged:(UISlider *)slider {
    self.work.toneStrength = slider.value;
    [self refreshValueLabels];
    [self applyTonePreview];
}

- (void)timeModeChanged:(UISegmentedControl *)seg {
    self.work.timeMode = seg.selectedSegmentIndex;
    [self refreshTimeModeBoxes];
}

- (void)fieldChanged:(UITextField *)field {
    [self collectFields];
    [self refreshOutsideState];
}

- (void)collectFields {
    CGFloat sp = self.startPctField.text.doubleValue;
    CGFloat ep = self.endPctField.text.doubleValue;
    if (sp >= 0 && ep > sp && ep <= 100) {
        self.work.startRatio = sp / 100.0;
        self.work.endRatio = ep / 100.0;
        [self.rangeBar applyStartFrac:self.work.startRatio endFrac:self.work.endRatio];
    }
    self.work.startSec = MAX(0, self.startSecField.text.doubleValue);
    self.work.endSec = MAX(0, self.endSecField.text.doubleValue);
    CGFloat last = self.lastSecField.text.doubleValue;
    if (last > 0) self.work.lastSec = last;
}

- (void)doneLongPressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    self.doneLongFired = YES;
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    [self finishEditingCopy:YES]; // long-press 完成: save a copy
}
- (void)finishEditingCopy:(BOOL)copy {
    if (!copy && self.doneLongFired) { self.doneLongFired = NO; return; }
    if (![WMTemplate hasWatermarkImage]) {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"先选择水印"
            message:@"点「选择水印」选一张水印图。"
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好"
            style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    [self.view endEditing:YES];
    [self collectFields];
    [self.player pause];
    [self.work save];
    if (self.onDone) self.onDone(self.work, copy);
}
- (void)pickWatermark {
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.selectionLimit = 1;
    cfg.filter = [PHPickerFilter imagesFilter];
    PHPickerViewController *picker =
        [[PHPickerViewController alloc] initWithConfiguration:cfg];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)pickWatermarkFromFiles {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeImage] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSData *data = [NSData dataWithContentsOfURL:url];
    UIImage *img = data ? [UIImage imageWithData:data] : nil;
    if (img) [self saveWatermarkImage:img];
}
- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider) return;
    __weak typeof(self) ws = self;
    [provider loadObjectOfClass:[UIImage class]
        completionHandler:^(id<NSItemProviderReading> obj, NSError *err) {
        if (![obj isKindOfClass:[UIImage class]]) return;
        [ws saveWatermarkImage:(UIImage *)obj];
    }];
}
- (void)saveWatermarkImage:(UIImage *)img {
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // PNG 不带方向标记、UIImagePNGRepresentation 也不烘焙 orientation：
        // 竖拍水印图存下的是横躺像素，预览靠方向标记看着正、导出合成转 90°。
        // 先按显示尺寸重绘（drawInRect 应用 orientation）把方向烘焙进像素再存。
        UIGraphicsImageRendererFormat *fmt =
            [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = img.scale;
        fmt.opaque = NO;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:img.size format:fmt];
        UIImage *baked = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *ctx) {
            [img drawInRect:CGRectMake(0, 0, img.size.width, img.size.height)];
        }];
        NSData *png = UIImagePNGRepresentation(baked ?: img);
        [png writeToFile:[WMTemplate watermarkImagePath] atomically:YES];
        dispatch_async(dispatch_get_main_queue(), ^{
            ws.watermarkView.image = img;
            ws.work.watermarkName = @"watermark.png";
            [ws layoutWatermark];
        });
    });
}

@end

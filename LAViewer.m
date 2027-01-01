#import "LAViewer.h"
#import "LAUI.h"
#import "LAPicker.h"
#import "LAAppSettings.h"
#import "LALibraries.h"
#import "LAPreviewCache.h"
#import "LAEditor.h"
#import "LALiveText.h"
#import "LADiagnostics.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <ImageIO/ImageIO.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>

// v5.24: cache delivered LOCAL system-video assets by
// phAssetID. Closing and reopening used to re-request
// PhotoKit from scratch every time (spinner again on a
// video that just played). Only file-URL assets are cached:
// a fresh AVPlayerItem can be built from them safely,
// unlike PhotoKit streaming assets (v2.86 session loss).
static NSCache<NSString *, AVAsset *> *LASystemVideoAssetCache(void) {
    static NSCache<NSString *, AVAsset *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 8;
    });
    return cache;
}
static BOOL LAAssetIsLocalFile(AVAsset *a) {
    return [a isKindOfClass:[AVURLAsset class]] &&
        [(AVURLAsset *)a URL].isFileURL;
}
// v5.26: neighbour warm-up requests in flight (by phAssetID),
// so repeated settle passes don't duplicate PhotoKit work.
static NSMutableSet<NSString *> *LANeighborWarmInFlight(void) {
    static NSMutableSet<NSString *> *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}
static void LACacheSystemVideoAsset(NSString *pid, AVAsset *a) {
    if (pid.length && LAAssetIsLocalFile(a))
        [LASystemVideoAssetCache() setObject:a forKey:pid];
}

// v4.62 dark appearance: global style from la_appearance
// (0 follow system / 1 light / 2 dark, window override).
// The viewer may pin its own trait to its backdrop (explicit
// white/black), so the global style is resolved from the
// setting + screen, never from the viewer's traitCollection.
static BOOL LAGlobalDarkAppearance(void) {
    NSInteger a = [LAAppSettings sharedSettings].appearance;
    if (a == 2) return YES;
    if (a == 1) return NO;
    return [UIScreen mainScreen].traitCollection.userInterfaceStyle ==
        UIUserInterfaceStyleDark;
}
static UIUserInterfaceStyle LAGlobalInterfaceStyle(void) {
    return LAGlobalDarkAppearance() ? UIUserInterfaceStyleDark
                                     : UIUserInterfaceStyleLight;
}

// Media fit rules (v2.22, user-specified):
// - shorter than 9:16 (ratio < 16/9, landscape or portrait):
//   centred on screen at full width
// - at least as tall as 9:16: snapped to the screen top,
//   FULL WIDTH growing downward in BOTH chrome and immersive
//   states; no distance limit above the player controls
//   (v2.22: chrome-avoid span used to shrink 9:16 media to
//   ~425pt wide; the full player bar was shortened 88->76
//   so the full-width bottom clears it)
// - super-long media (full-width height past the screen)
//   shrink proportionally to show in full
// v4.63 长图片适配显示区 (setting, default off): a long
// still image (ratio >= 16:9, the existing long-media line)
// fits WHOLE inside avail -- the display area below the
// Dynamic Island / safe-area top and above the bottom stack
// (operation bar, filmstrip when shown) -- centred on Y (and
// X when height-constrained), never cropped, never under the
// island or the bar. Screenshot-measured (440x956pt): image
// top 58.7pt = safe-area top, bottom 862.3pt = ~10pt above
// the operation bar top (872pt), matching avail exactly.
// Video keeps the old rules; switch off = old rules verbatim.
static BOOL LALongImageFitActive(CGRect avail, double mw, double mh,
                                 BOOL isVideo) {
    if (isVideo || mw <= 0 || mh <= 0) return NO;
    if (![LAAppSettings sharedSettings].longImageFitDisplayArea)
        return NO;
    if (avail.size.width <= 0 || avail.size.height <= 0) return NO;
    return mh / mw >= 16.0 / 9.0;
}
static CGRect LAMediaFitRect(CGRect b, CGRect avail, double mw, double mh,
                             BOOL isVideo) {
    double ratio = mh / mw;
    if (LALongImageFitActive(avail, mw, mh, isVideo)) {
        CGFloat fitW = avail.size.width;
        CGFloat fitH = fitW * (CGFloat)ratio;
        if (fitH > avail.size.height) {
            CGFloat k = avail.size.height / fitH;
            fitW *= k; fitH = avail.size.height;
        }
        return CGRectMake(avail.origin.x + (avail.size.width - fitW) / 2,
                          avail.origin.y + (avail.size.height - fitH) / 2,
                          fitW, fitH);
    }
    CGFloat fitW = b.size.width;
    CGFloat fitH = fitW * (CGFloat)ratio;
    if (ratio >= 16.0 / 9.0 && fitH > b.size.height) {
        CGFloat k = b.size.height / fitH;
        fitW *= k; fitH = b.size.height;
    }
    CGFloat x = (b.size.width - fitW) / 2;
    CGFloat y = ratio >= 16.0 / 9.0
        ? 0                                       // top snap
        : (b.size.height - fitH) / 2;             // centred
    return CGRectMake(x, y, fitW, fitH);
}

// v4.45: 设置「打开视频默认铺满」选上下铺满时，只对竖屏且
// 宽高比 9:16 及更竖（宽/高 <= 9/16）的视频生效；其余视频
// （横屏、方形、3:4/4:5 等不够竖的竖屏）一律按左右铺满打开。
// 左右铺满选项不变。尺寸未探明时先左右铺满，探明后由
// configure 的 probe 回调按此规则纠正（仅限仍是默认模式时）。
// 双击手动切换不受此规则限制。
static NSInteger LADefaultFillModeForItem(NSDictionary *item) {
    if (![item[@"kind"] isEqualToString:@"video"]) return 0;
    if ([LAAppSettings sharedSettings].videoFillDefault != 1) return 0;
    double mw = [item[@"width"] doubleValue];
    double mh = [item[@"height"] doubleValue];
    if (mw <= 0 || mh <= 0) return 0;
    return mw / mh <= 9.0 / 16.0 + 1e-9 ? 1 : 0;
}

#pragma mark - Viewer cell

@interface LAViewerCell : UICollectionViewCell <UIScrollViewDelegate,
                                                UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIActivityIndicatorView *loadingSpinner; // v2.85 streaming
- (void)showSpinnerIfStillLoading; // v5.23 delayed spinner
@property (nonatomic, copy) void (^onTap)(void);
@property (nonatomic, copy, nullable) void (^onFillModeChanged)(NSInteger fillMode); // v2.79 video fullscreen chrome
@property (nonatomic, strong, nullable) NSDictionary *item;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, strong, nullable) NSUUID *loadToken;
@property (nonatomic, strong, nullable) PHLivePhotoView *liveView;
@property (nonatomic, strong) LALiveTextController *liveText; // v3.32
@property (nonatomic, strong, nullable) UIImage *lastDisplayedImage; // v3.37
@property (nonatomic, assign) BOOL liveTextDone; // v3.32 analysed this activation
@property (nonatomic, strong) UILongPressGestureRecognizer *longPress; // v3.33
@property (nonatomic, strong) UIView *liveTextHost; // v3.40 sibling host
@property (nonatomic, strong) UIPinchGestureRecognizer *mediaPinch; // v4.44 all media
@property (nonatomic, strong) UIPanGestureRecognizer *liveTextPan; // v3.40
@property (nonatomic, assign) CGFloat pinchStartZoom; // v4.44
@property (nonatomic, assign) CGPoint pinchAnchor; // v4.44 content pt
@property (nonatomic, assign) CGPoint liveTextPanLast; // v3.40
@property (nonatomic, assign) CGPoint pinchLastCentre; // v4.43 last two-finger centre
@property (nonatomic, assign) BOOL pinchZooming; // v4.43
@property (nonatomic, assign) NSUInteger pinchReleaseGeneration; // v4.43
@property (nonatomic, assign) NSTimeInterval pinchGuardUntil; // v4.43
@property (nonatomic, strong, nullable) NSArray<UIImage *> *gifFrames;
@property (nonatomic, strong, nullable) NSArray<NSNumber *> *gifDelays;
@property (nonatomic, strong, nullable) NSTimer *gifTimer;
@property (nonatomic, assign) NSUInteger gifIndex;
@property (nonatomic, strong, nullable) AVPlayerItem *preloadedItem;
@property (nonatomic, assign) PHImageRequestID liveRequestID;
@property (nonatomic, assign) PHImageRequestID videoRequestID;
@property (nonatomic, assign) PHImageRequestID imageRequestID; // v2.82
@property (nonatomic, assign) BOOL systemImageRetried; // v2.82
@property (nonatomic, assign) BOOL systemVideoRetried; // v2.82
// v2.83: monotonic display quality. Several async paths race
// to fill imageView (thumbnail, opportunistic degraded/final,
// retry, local decode, full-res on zoom); every one used to
// assign unconditionally, so a late degraded/thumbnail
// delivery overwrote the sharp final image -- "clear, then
// blurry again". Only a delivery at least as large (pixel
// area), or an equal-size final replacing a degraded, may
// replace what is shown.
@property (nonatomic, assign) CGFloat displayedImagePixelArea;
@property (nonatomic, assign) BOOL displayedImageIsFinal;
@property (nonatomic, assign) BOOL livePhotoIsFinal;
@property (nonatomic, assign) BOOL liveRetried; // v2.84
@property (nonatomic, assign) BOOL videoRequestInFlight; // v2.84
@property (nonatomic, assign) BOOL preloadedItemConsumed; // v2.86
@property (nonatomic, assign) BOOL preloadedItemDegraded; // v2.86
@property (nonatomic, assign) BOOL playerItemDegraded; // v2.86
@property (nonatomic, assign) NSInteger streamWatchdogRetries; // v2.86
@property (nonatomic, assign) BOOL pendingPlayIntent; // v2.87 tap before player ready
@property (nonatomic, assign) BOOL startFromZeroPending; // v5.54 activation must start at 0
@property (nonatomic, assign) BOOL playIntentActive; // v5.54 guards async rewind completion
@property (nonatomic, assign) BOOL useMediumStream; // v2.88 occasional-stuck retry only
@property (nonatomic, assign) BOOL systemVideoLocal; // v5.22 delivered on-device, no network
@property (nonatomic, assign) BOOL systemVideoLocalTried; // v5.22 local-first attempt done
@property (nonatomic, strong, nullable) AVPlayerItem *observedItem; // v2.84 KVO
@property (nonatomic, assign) NSTimeInterval videoStageStamp; // v5.24 timing log
@property (nonatomic, assign) BOOL videoFirstFrameLogged; // v5.24
@property (nonatomic, assign) CGRect chromeAvailRect;
@property (nonatomic, assign) CGRect mediaRect;
@property (nonatomic, assign) CGFloat mediaBottomY;
@property (nonatomic, assign) CGSize chromeFitBoundsSize;
@property (nonatomic, assign) BOOL fullResLoaded;
@property (nonatomic, assign) BOOL fullResLoading;
@property (nonatomic, assign) NSInteger fillMode; // 0左右铺满吸附顶部 1上下铺满
@property (nonatomic, assign) BOOL fillModeFromDefault; // v4.45: NO after double-tap
@property (nonatomic, assign) NSInteger appliedFillMode;
@property (nonatomic, assign) CGSize appliedFillBoundsSize;
@property (nonatomic, assign) CGRect appliedFillMediaRect;
@property (nonatomic, assign) CGPoint appliedFillOffset; // v3.22 drift check
@property (nonatomic, assign) BOOL manualZoom;
@property (nonatomic, assign) BOOL programmaticZoom; // v2.66
@property (nonatomic, assign) BOOL hasTapAnchor; // v2.73
@property (nonatomic, assign) CGFloat tapAnchorMediaX;
@property (nonatomic, assign) CGFloat tapAnchorScreenX;
@property (nonatomic, weak, nullable) UIPanGestureRecognizer *dismissPanDependency;
- (void)configureWithItem:(NSDictionary *)item;
- (BOOL)applyDisplayedImage:(UIImage *)img final:(BOOL)final; // v2.83
- (void)requestSystemVideoPreload; // v2.82
- (void)setActive:(BOOL)active; // video: create/release AVPlayer (4.5.5)
- (void)play;
- (void)pause;
- (BOOL)isVideo;
- (BOOL)isLive;
- (BOOL)isGIF;
- (void)playLive;
- (void)togglePlayback;
- (void)refreshPauseIndicator:(BOOL)scrubbing; // v4.83
- (CGFloat)zoomScale;
// Media gesture state (v2.61 video, v2.73 all kinds):
// 0 = fill mode (swipe down closes), 1 = pinch-enlarged
// past fill (drag moves, incl. down), 2 = shrunk below
// fill (only a gesture that STARTS downward closes; any
// other start direction drags for the whole gesture).
- (BOOL)longImageFitActive; // v4.63
- (NSInteger)videoPanMode;
// The cell scroll pan must wait for the viewer's dismiss pan
// to fail (v2.62): at fill/shrunk scales the scroll pan is
// enabled and won exclusive recognition, so swipe-down to
// close never began. Enlarged / shrunk-other-direction: the
// dismiss recognizer fails in shouldBegin and the drag
// proceeds; fill/shrunk downward: dismiss begins, drag fails.
- (void)requireDismissPanToFail:(UIPanGestureRecognizer *)pan;
- (void)setScrollPanEnabled:(BOOL)enabled;
- (void)restoreScrollPanEnabled;
- (BOOL)pinchReleaseGuardActive; // v4.43
// Long media: shrink the whole canvas into the chrome-free rect
// while controls show; identity (full-screen fit) in immersive.
- (void)applyChromeFitAvailRect:(CGRect)avail;
@end

@implementation LAViewerCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.scrollView = [[UIScrollView alloc] initWithFrame:self.bounds];
        self.scrollView.delegate = self;
        // v2.65: do NOT override scrollView.panGestureRecognizer.delegate
        // (v2.63 did, for direction arbitration; UIScrollView owns
        // that delegate and overriding it broke gesture arbitration
        // -- system-library pages crashed on open). Direction is
        // arbitrated by pan enabled state below instead.
        // Pinch may shrink below fit (v2.9): wherever the user
        // lets go it stays, down to 0.3x; double-tap restores fit.
        self.scrollView.minimumZoomScale = 0.3;
        self.scrollView.maximumZoomScale = 10.0; // 上下铺满宽屏需 >5
        // v4.43: no zoom bounce. A fast pinch past either limit
        // used to overshoot and spring back after release, so the
        // picture never landed exactly where the fingers let go.
        self.scrollView.bouncesZoom = NO;
        // v4.44: the scroll view's own pinch is disabled and
        // replaced by mediaPinch below for every media kind.
        // Native pinch re-anchors on the recognizer centroid;
        // when the first of two fingers lifts, that centroid
        // jumps to the remaining finger and the final zoom
        // frame drags the picture toward that last finger --
        // the shrink/drag/release jump. The custom recognizer
        // anchors the content point under the two-finger
        // centre and, on Ended with one finger already up,
        // keeps the last two-finger centre, so the picture
        // lands exactly where the two fingers left it. This
        // was already the Live Text path (v3.40/v4.43); v4.44
        // makes it the only pinch path (image/video/Live/GIF,
        // all three libraries share this cell).
        self.scrollView.pinchGestureRecognizer.enabled = NO;
        // v3.22: full-screen media must never take the safe-area
        // inset. With automatic adjustment UIKit shifted
        // contentOffset by -safeTop (62pt) when the cell entered
        // the window, leaving a white gap above super-long media
        // whose fill zoom != 1 (layout never re-applied fit).
        // Collection and filmstrip already use Never.
        self.scrollView.contentInsetAdjustmentBehavior =
            UIScrollViewContentInsetAdjustmentNever;
        // v3.33: deliver touches to the Live Text overlay
        // without the scroll-view delay.
        self.scrollView.delaysContentTouches = NO;
        self.scrollView.showsHorizontalScrollIndicator = NO;
        self.scrollView.showsVerticalScrollIndicator = NO;
        self.scrollView.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
        [self.contentView addSubview:self.scrollView];

        self.imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        self.imageView.contentMode = UIViewContentModeScaleAspectFit;
        [self.scrollView addSubview:self.imageView];
        // v3.40: native Live Text host OUTSIDE the scrollView,
        // literal copy of minimal-test variant 5 (the only
        // host shape proven on device): transparent sibling
        // in contentView above the scrollView, below the play
        // button added next; frame synced to the picture's
        // display rect (syncLiveTextHostFrame), contentsRect
        // unit. Anything inside this zoom scrollView (on the
        // imageView v3.32-3.38, bounds-filling subview v3.39)
        // blanked the picture on long-press.
        self.liveTextHost = [[UIView alloc] initWithFrame:CGRectZero];
        self.liveTextHost.backgroundColor = [UIColor clearColor];
        self.liveTextHost.opaque = NO;
        self.liveTextHost.userInteractionEnabled = NO; // hasText only
        [self.contentView addSubview:self.liveTextHost];
        self.liveText = [[LALiveTextController alloc]
            initWithHostView:self.liveTextHost];
        // v4.44: one pinch recognizer on contentView covers
        // the scrollView and the Live Text host (both are
        // descendants), so text and non-text media zoom
        // through the identical anchored path. The host
        // still forwards enlarged-pan touches (liveTextPan),
        // same arbitration as the scrollView's own pan.
        self.mediaPinch = [[UIPinchGestureRecognizer alloc]
            initWithTarget:self action:@selector(mediaPinched:)];
        self.mediaPinch.delegate = self;
        [self.contentView addGestureRecognizer:self.mediaPinch];
        self.liveTextPan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(liveTextPanned:)];
        self.liveTextPan.delegate = self;
        [self.liveTextHost addGestureRecognizer:self.liveTextPan];

        self.playButton = LAIconButtonSized(@"play.circle.fill",
                                            [UIColor colorWithWhite:1 alpha:0.9], 56);
        [self.playButton addTarget:self action:@selector(playTapped)
                  forControlEvents:UIControlEventTouchUpInside];
        self.playButton.hidden = YES;
        [self.contentView addSubview:self.playButton];
        // v2.85: benchmark-style spinner while an iCloud system
        // video streams in (poster stays visible underneath).
        self.loadingSpinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        self.loadingSpinner.color = [UIColor labelColor];
        self.loadingSpinner.hidesWhenStopped = YES;
        [self.contentView addSubview:self.loadingSpinner];

        // Taps live on contentView (full cell), not the scroll
        // view: when long media shrinks to avoid the chrome, or
        // the user pinches below fit, taps in the empty margin
        // still toggle chrome / double-tap back to fit.
        UITapGestureRecognizer *doubleTap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(doubleTapped:)];
        doubleTap.numberOfTapsRequired = 2;
        doubleTap.delegate = self;
        [self.contentView addGestureRecognizer:doubleTap];
        UITapGestureRecognizer *singleTap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(singleTapped)];
        [singleTap requireGestureRecognizerToFail:doubleTap];
        singleTap.delegate = self;
        [self.contentView addGestureRecognizer:singleTap];
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                          action:@selector(longPressed:)];
        longPress.minimumPressDuration = 0.35;
        longPress.delegate = self;
        // v3.33: never cancel/delay the touch -- at 0.35s this
        // recognizer beat ImageAnalysisInteraction's own long
        // press and cancelled touches to its overlay, so Live
        // Text long-press selection never started (button tap
        // still worked). Live play / video 2x still fire.
        longPress.cancelsTouchesInView = NO;
        longPress.delaysTouchesBegan = NO;
        longPress.delaysTouchesEnded = NO;
        self.longPress = longPress;
        [self.contentView addGestureRecognizer:longPress];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // Writing frame while the chrome-avoid transform is active
    // is undefined and shifted long media left on open (v2.11:
    // centred only after a double-tap re-centred the zoom).
    // Size via bounds + centre, which compose with transform.
    // Preserve bounds.origin (= contentOffset): zeroing it in
    // layout dragged zoomed media back / snapped it (v2.58,
    // same class as the v2.35 grid jump-top).
    self.scrollView.bounds = CGRectMake(self.scrollView.contentOffset.x,
                                        self.scrollView.contentOffset.y,
                                        self.bounds.size.width,
                                        self.bounds.size.height);
    self.scrollView.center = CGPointMake(CGRectGetMidX(self.bounds),
                                         CGRectGetMidY(self.bounds));
    // v3.22: also re-assert fit when fill zoom != 1 (super-long
    // media shrink in mediaRect, then width-fill zoom > 1):
    // an offset drift there was never corrected. Manual pinch
    // and the double-tap animation own the offset meanwhile.
    // v3.38: from shouldSelectTextAt (layoutFrozen, earlier
    // than hasActiveSelection) until selection ends, never
    // re-assert fit layout -- magnifier/menu presentation
    // triggers layout passes, and rewriting zoom/offset then
    // pushed the picture offscreen (whole screen blank).
    if (!self.liveText.layoutFrozen &&
        !self.liveText.hasActiveSelection &&
        !self.manualZoom && !self.programmaticZoom) {
        // Explicit media rect (v2.19): bottom-anchored above the
        // chrome stack, full width growing upward; super-long
        // media shrink to fit. No transform on the scroll view,
        // so pinch zoom is measured against the full screen and
        // can always fill it (v2.18 transform multiplied zoom,
        // leaving side blanks on super-long video).
        if (!CGRectIsEmpty(self.chromeAvailRect) && self.item)
            [self applyChromeFitAvailRect:self.chromeAvailRect];
        else
            [self applyFitLayout];
    }
    self.playerLayer.frame = self.imageView.bounds;
    if (self.liveView) self.liveView.frame = self.imageView.bounds;
    // Defensive: if anything cleared the still mid-selection,
    // put the same item's image back (cleared on configure).
    if (!self.imageView.image && self.lastDisplayedImage && self.item)
        self.imageView.image = self.lastDisplayedImage;
    self.playButton.frame = CGRectMake((self.bounds.size.width - 72) / 2,
                                       (self.bounds.size.height - 72) / 2, 72, 72);
    self.loadingSpinner.center = CGPointMake(CGRectGetMidX(self.bounds),
                                             CGRectGetMidY(self.bounds));
    // First real layout may arrive after configure (cell created
    // at a placeholder size, viewer not yet in the window): the
    // chrome-avoid shrink must land in this same layout pass,
    // before the cell is ever drawn full-screen (v2.12). Only
    // on size change, so the immersive spring is never snapped.
    if (!self.liveText.layoutFrozen &&
        !CGSizeEqualToSize(self.chromeFitBoundsSize, self.bounds.size) &&
        !CGRectIsEmpty(self.chromeAvailRect) && self.item) {
        [self applyChromeFitAvailRect:self.chromeAvailRect];
    }
    [self syncLiveTextHostFrame]; // v3.40
}

// v3.40: host frame = picture display rect in contentView
// coordinates (variant 5 literal). Picture rect inside the
// imageView bounds is its aspect-fit rect; convertRect
// carries it through the zoom transform + offset. Never
// written while layoutFrozen: selection owns the geometry
// then, and writing the host frame mid-selection is part
// of what blanked earlier variants.
- (void)syncLiveTextHostFrame {
    if (self.liveText.layoutFrozen) return;
    UIImage *img = self.imageView.image;
    CGRect b = self.imageView.bounds;
    if (!img || img.size.width <= 0 || img.size.height <= 0 ||
        b.size.width <= 0 || b.size.height <= 0) {
        self.liveTextHost.frame = CGRectZero;
        return;
    }
    CGFloat scale = MIN(b.size.width / img.size.width,
                        b.size.height / img.size.height);
    CGSize fit = CGSizeMake(img.size.width * scale,
                            img.size.height * scale);
    CGRect pic = CGRectMake((b.size.width - fit.width) / 2,
                            (b.size.height - fit.height) / 2,
                            fit.width, fit.height);
    self.liveTextHost.frame =
        [self.imageView convertRect:pic toView:self.contentView];
}

// v4.44: the only pinch path (see init). Anchors the
// content point under the two-finger centre; dragging the
// centre drags that point with it, so two-finger position
// drags land where the fingers leave them.
// v4.43: arm the generous inset BEFORE the first zoom frame.
// Expanding it only after scrollViewDidZoom crossed 1x let
// UIKit clamp the offset first (height-fill starts at zero
// inset), losing the pinch anchor -- worst on a fast pinch,
// where the first frame's delta is largest. Offset is
// restored verbatim if the inset write nudges it.
- (void)armPinchInset {
    if (self.scrollView.contentInset.top >= 1000) return;
    CGPoint keep = self.scrollView.contentOffset;
    self.scrollView.contentInset =
        UIEdgeInsetsMake(1200, 1200, 1200, 1200);
    if (!CGPointEqualToPoint(self.scrollView.contentOffset, keep))
        self.scrollView.contentOffset = keep;
}
- (void)mediaPinched:(UIPinchGestureRecognizer *)pinch {
    CGPoint pt = [pinch locationInView:self.contentView];
    if (pinch.state == UIGestureRecognizerStateBegan) {
        self.manualZoom = YES;
        self.pinchZooming = YES;
        self.pinchReleaseGeneration++;
        self.scrollView.panGestureRecognizer.enabled = NO;
        [self armPinchInset];
        self.pinchLastCentre = pt;
        self.pinchStartZoom = self.scrollView.zoomScale;
        CGFloat z = MAX(0.01, self.scrollView.zoomScale);
        self.pinchAnchor = CGPointMake(
            (pt.x + self.scrollView.contentOffset.x) / z,
            (pt.y + self.scrollView.contentOffset.y) / z);
        return;
    }
    if (pinch.state == UIGestureRecognizerStateChanged ||
        pinch.state == UIGestureRecognizerStateEnded) {
        // v4.43/v4.44: apply the Ended frame too -- a fast
        // release moves scale between the last Changed and
        // Ended, and dropping it left the picture short of
        // the release point. The centre only ever updates
        // from a genuine two-finger centroid: at Ended one
        // finger is usually already up and the recognizer
        // location is that remaining finger, which is
        // exactly the jump being fixed. If both fingers
        // lift in the same event (numberOfTouches >= 2),
        // that centroid is real and is used.
        if (pinch.numberOfTouches >= 2)
            self.pinchLastCentre = pt;
        CGPoint centre = self.pinchLastCentre;
        CGFloat z = MAX(self.scrollView.minimumZoomScale,
                    MIN(self.scrollView.maximumZoomScale,
                        self.pinchStartZoom * pinch.scale));
        self.scrollView.zoomScale = z;
        self.scrollView.contentOffset = CGPointMake(
            self.pinchAnchor.x * z - centre.x,
            self.pinchAnchor.y * z - centre.y);
        if (z > 1.05) [self loadFullResolutionIfNeeded];
        [self syncLiveTextHostFrame];
        if (pinch.state == UIGestureRecognizerStateChanged) return;
    }
    if (pinch.state == UIGestureRecognizerStateEnded ||
        pinch.state == UIGestureRecognizerStateCancelled ||
        pinch.state == UIGestureRecognizerStateFailed)
        [self scrollViewDidEndZooming:self.scrollView
                             withView:self.imageView
                              atScale:self.scrollView.zoomScale];
}
- (void)liveTextPanned:(UIPanGestureRecognizer *)pan {
    CGPoint pt = [pan locationInView:self.contentView];
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.liveTextPanLast = pt;
        return;
    }
    if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint off = self.scrollView.contentOffset;
        off.x -= pt.x - self.liveTextPanLast.x;
        off.y -= pt.y - self.liveTextPanLast.y;
        self.liveTextPanLast = pt;
        self.scrollView.contentOffset = off;
        [self syncLiveTextHostFrame];
    }
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return self.imageView; // Live rides inside imageView
}
// v3.40: host follows the picture on scroll (sync is a
// no-op while layoutFrozen). The v3.39 offset pin is gone:
// with the host outside the scrollView (variant 5) the
// picture itself is never repositioned by selection.
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    (void)scrollView;
    [self syncLiveTextHostFrame];
}
// Centre play button keeps its own tap; cell taps ignore it.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
       shouldReceiveTouch:(UITouch *)touch {
    return ![touch.view isKindOfClass:[UIButton class]];
}
// v2.58 free placement: the zoom content IS the media at its
// fit size (origin zero), positioned by contentInset/offset.
// Previously contentSize was the full screen with the media
// offset inside it: zoom scaled that offset too, pushing
// landscape media toward the bottom where offset clamping
// snapped it; shrunk media could not be panned at all.
// Applies to every kind (image/video/Live/GIF) and library:
// one cell class serves all three.
- (void)applyFitLayout {
    CGRect r = CGRectIsEmpty(self.mediaRect) ? self.bounds : self.mediaRect;
    self.imageView.frame = CGRectMake(0, 0, r.size.width, r.size.height);
    if (self.liveView) self.liveView.frame = self.imageView.bounds;
    self.playerLayer.frame = self.imageView.bounds;
    self.scrollView.contentSize = r.size;
    self.scrollView.contentInset = UIEdgeInsetsMake(
        r.origin.y, r.origin.x,
        self.bounds.size.height - CGRectGetMaxY(r),
        self.bounds.size.width - CGRectGetMaxX(r));
    self.scrollView.contentOffset = CGPointMake(-r.origin.x, -r.origin.y);
    self.scrollView.panGestureRecognizer.enabled = NO;
}
- (void)applyChromeFitAvailRect:(CGRect)avail {
    // v3.38: frozen during text selection -- remember the
    // avail rect only; layout re-applies it after unfreeze.
    if (self.liveText.layoutFrozen) {
        self.chromeAvailRect = avail;
        return;
    }
    self.chromeAvailRect = avail;
    self.chromeFitBoundsSize = self.bounds.size;
    CGRect b = self.bounds;
    double mw = [self.item[@"width"] doubleValue];
    double mh = [self.item[@"height"] doubleValue];
    if (b.size.width <= 0 || mw <= 0 || mh <= 0) return;
    self.mediaRect = LAMediaFitRect(b, avail, mw, mh, [self isVideo]);
    self.mediaBottomY = CGRectGetMaxY(self.mediaRect);
    // v4.71: do NOT clear self.transform/cornerRadius here.
    // applyChromeFitAvailRect runs on every layout pass
    // (cell layoutSubviews + viewer applyMediaFit from
    // viewDidLayoutSubviews), and the v4.70 residue clear
    // placed here wiped the pre-delete drag transform on
    // the very next layout -- media stayed frozen while
    // swiping up. Drag residue is cleared in
    // prepareForReuse/configureWithItem instead, which
    // never run mid-drag.
    self.scrollView.transform = CGAffineTransformIdentity;
    // v2.73: fill modes for every kind (image/Live/GIF/video).
    // Images open width-fill; double-tap toggles height-fill.
    if (!self.manualZoom)
        [self applyFillModeAnimated:NO];
    // v2.66: sync pan arbitration with the state just applied.
    // On open the fill layout must own the finger-off state:
    // paging + swipe-down close, never cell pan moving video.
    [self restoreScrollPanEnabled];
}
// Double-tap toggles 上下铺满 <-> 左右铺满吸附顶部 for
// every kind (video v2.59; image/Live/GIF v2.73). Video
// opening default from 设置→查看器; images open width-fill.
- (void)applyFillModeAnimated:(BOOL)animated {
    if (CGRectIsEmpty(self.mediaRect) || self.bounds.size.width <= 0) return;
    // Idempotent re-apply (layoutSubviews fires constantly):
    // same mode + same geometry = already there, whatever the
    // current zoom is. The old guard required zoom != 1, so a
    // mode landing exactly on 1x re-ran on every layout.
    if (!animated && self.appliedFillMode == self.fillMode &&
        CGSizeEqualToSize(self.appliedFillBoundsSize, self.bounds.size) &&
        CGRectEqualToRect(self.appliedFillMediaRect, self.mediaRect) &&
        // height-fill cropped: user pans sideways on purpose
        ([self isHeightFillCropped] ||
         (fabs(self.scrollView.contentOffset.x - self.appliedFillOffset.x) < 0.5 &&
          fabs(self.scrollView.contentOffset.y - self.appliedFillOffset.y) < 0.5)))
        return; // v3.22: offset drift (safe-area shift) re-applies
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    CGFloat mw = self.mediaRect.size.width, mh = self.mediaRect.size.height;
    if (mw <= 0 || mh <= 0) return;
    // Deterministic target from mediaRect + bounds ONLY (v2.60).
    // The old path ran applyFitLayout (writes imageView.frame,
    // undefined under the zoom transform) then zoomToRect:,
    // whose result depends on the incoming zoom/inset/offset;
    // scrollViewDidZoom also swapped in the 1200pt inset
    // mid-animation. State accumulated per toggle: portrait
    // video open 左右铺满 -> 上下铺满 -> 左右铺满 were fine,
    // the third double-tap ran to the top-left corner.
    // Here every toggle recomputes the same scale + offset for
    // the same mode, so cycling is stable forever. Landscape
    // takes the same formulas (mode 0 width-full top-snapped,
    // mode 1 height-full side-cropped centred).
    [self updateLongFitCornerRadiusAnimated:animated];
    CGFloat scale, offsetX, offsetY;
    if (self.fillMode == 1) { // 上下铺满: height fills, sides crop
        scale = H / mh;
        offsetX = (mw * scale - W) / 2; // centred horizontally
        // v2.73: double-tap anchor -- the tapped media point
        // stays under the finger after height-fill zoom
        // (clamped to the cropped range).
        if (animated && self.hasTapAnchor) {
            offsetX = self.tapAnchorMediaX * scale -
                      self.tapAnchorScreenX;
            CGFloat maxX = MAX(0, mw * scale - W);
            offsetX = MAX(0, MIN(maxX, offsetX));
        }
        offsetY = 0;
    } else if ([self longImageFitActive]) {
        // v4.63: mediaRect IS the display rect (fitted whole
        // inside the display area, Y-centred); zoom 1 lands
        // exactly on it. Double-tap to 上下铺满 and back
        // returns here; pinch stays unrestricted.
        scale = 1.0;
        offsetX = -self.mediaRect.origin.x;
        offsetY = -self.mediaRect.origin.y;
    } else {                  // 左右铺满
        scale = W / mw;
        offsetX = 0;
        // Shorter than 9:16 (incl. landscape): centred, NOT
        // top-snapped (v2.62; LAMediaFitRect already centred
        // it, this offset used to override to the top).
        // At least 9:16 tall: top-snapped as before.
        if (mh / mw >= 16.0 / 9.0) {
            offsetY = 0;
        } else if (![self isVideo]) {
            offsetY = (mh * scale - H) / 2; // images centred
        } else {
            // v2.63 short-video placement (settings): centred /
            // centred-up (media centre at 42% height) / top.
            NSInteger place = [LAAppSettings sharedSettings].shortVideoPlacement;
            offsetY = place == 2 ? 0
                    : place == 1 ? mh * scale / 2 - H * 0.42
                                 : (mh * scale - H) / 2;
        }
    }
    scale = MAX(self.scrollView.minimumZoomScale,
                MIN(self.scrollView.maximumZoomScale, scale));
    CGPoint offset = CGPointMake(offsetX, offsetY);
    // Normalise the zoom content geometry without touching
    // frame under transform: bounds + centre are well-defined.
    // Frame origin stays 0 at the current scale, so this is a
    // no-op when healthy and repairs any accumulated drift.
    CGFloat cur = self.scrollView.zoomScale;
    self.imageView.bounds = CGRectMake(0, 0, mw, mh);
    self.imageView.center = CGPointMake(mw * cur / 2, mh * cur / 2);
    if (self.liveView) self.liveView.frame = self.imageView.bounds;
    self.playerLayer.frame = self.imageView.bounds;
    self.scrollView.contentSize = CGSizeMake(mw, mh);
    // Generous inset BEFORE zooming: no offset clamping, and
    // scrollViewDidZoom sees top >= 1000 and never rewrites
    // the inset mid-animation again.
    self.scrollView.contentInset = UIEdgeInsetsMake(1200, 1200, 1200, 1200);
    self.hasTapAnchor = NO;
    self.appliedFillMode = self.fillMode;
    self.appliedFillBoundsSize = self.bounds.size;
    self.appliedFillMediaRect = self.mediaRect;
    self.appliedFillOffset = offset;
    // v2.66: programmatic zoom must not mark manualZoom via
    // scrollViewWillBeginZooming -- on open that made the cell
    // think the user had pinched, so fill layout never applied
    // and pan arbitration judged enlarged: swipes moved the
    // video instead of paging / swipe-down closing.
    self.programmaticZoom = YES;
    // v2.68 height-fill cropped: zero inset clamps the pan to
    // exactly the cropped range horizontally and locks Y at
    // 0, so the finger reveals the sides without drifting
    // vertically (swipe-down close / swipe-up delete keep
    // their vertical gestures via the viewer pan).
    BOOL heightFillPan = [self isHeightFillCropped];
    if (animated) {
        [UIView animateWithDuration:0.3 delay:0
            options:UIViewAnimationOptionBeginFromCurrentState |
                    UIViewAnimationOptionAllowUserInteraction |
                    UIViewAnimationOptionCurveEaseInOut
            animations:^{
                self.scrollView.zoomScale = scale;
                self.scrollView.contentOffset = offset;
            } completion:^(BOOL finished) {
                (void)finished;
                self.programmaticZoom = NO;
                if (heightFillPan)
                    self.scrollView.contentInset = UIEdgeInsetsZero;
                [self restoreScrollPanEnabled];
            }];
    } else {
        self.scrollView.zoomScale = scale;
        self.scrollView.contentOffset = offset;
        self.programmaticZoom = NO;
        if (heightFillPan)
            self.scrollView.contentInset = UIEdgeInsetsZero;
    }
    // Fill mode: cell pan OFF so paging + swipe-down close own
    // the finger (v2.65), except height-fill cropped where
    // horizontal drags move the video (v2.68). Enlarging via
    // pinch re-enables it in scrollViewDidZoom (mode 1).
    self.scrollView.panGestureRecognizer.enabled = heightFillPan;
}
// v3.32 Live Text: still images in all three libraries, Live
// stills included; video posters and GIF frames are not
// analysed (system Photos analyses paused video frames, which
// needs a frame grab -- not in this version).
- (BOOL)liveTextEligible {
    return self.item && ![self isVideo] && ![self isGIF];
}
- (void)refreshLiveText {
    if (!self.active || self.liveTextDone ||
        ![self liveTextEligible] || !self.imageView.image ||
        !self.displayedImageIsFinal)
        return;
    self.liveTextDone = YES;
    [self.liveText setImage:self.imageView.image];
}
- (void)longPressed:(UILongPressGestureRecognizer *)press {
    if ([self isLive]) {
        if (press.state == UIGestureRecognizerStateBegan) [self playLive];
        return;
    }
    if ([self isVideo] && self.player &&
        [LAAppSettings sharedSettings].longPressDoubleSpeed) {
        if (press.state == UIGestureRecognizerStateBegan) {
            if (self.player.rate > 0) self.player.rate = 2.0;
        } else if (press.state == UIGestureRecognizerStateEnded ||
                 press.state == UIGestureRecognizerStateCancelled ||
                 press.state == UIGestureRecognizerStateFailed) {
            if (self.player.rate > 0)
                self.player.rate = [LAAppSettings sharedSettings].playerRate;
        }
    }
}
- (void)scrollViewWillBeginZooming:(UIScrollView *)scrollView
                            withView:(UIView *)view {
    (void)scrollView; (void)view;
    if (!self.programmaticZoom) {
        self.manualZoom = YES; // pinch placement wins over fill mode
        // v4.43: pan stays off for the whole pinch. It used to
        // re-enable mid-pinch in scrollViewDidZoom, so on a
        // fast release the remaining finger took over as a pan
        // flick and the picture slid/decelerated away from the
        // release point.
        self.pinchZooming = YES;
        self.pinchReleaseGeneration++;
        self.scrollView.panGestureRecognizer.enabled = NO;
        [self armPinchInset];
    }
}
- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    // Zoom position is free (v2.21): no centre/top/bottom
    // snapping while pinching or panning; the media stays
    // wherever the gesture leaves it. Only returning to 1x
    // restores the rule layout (scrollViewDidEndZooming).
    // Shrunk below fit, the zoomed content is smaller than
    // the bounds and the scroll view clamped contentOffset
    // to >= 0, snapping the media to the left edge (v2.22).
    // A generous inset while zooming removes the clamp so
    // the pinch anchor/centre is preserved; reset at 1x so
    // the rule layout and paging are unaffected.
    CGFloat s = scrollView.zoomScale;
    // Generous inset while off-fit removes offset clamping in
    // every direction, so zoomed-in AND shrunk media of any
    // aspect stay wherever the gesture leaves them (v2.58).
    // Only write on change: rewriting inset mid-gesture makes
    // the scroll view re-clamp the offset (the bottom snap).
    if (fabs(s - 1.0) > 0.01 &&
        scrollView.contentInset.top < 1000)
        scrollView.contentInset = UIEdgeInsetsMake(1200, 1200, 1200, 1200);
    // Free placement at any off-fit scale; at fit, pan belongs
    // to paging / swipe-down dismiss. Video: pan only when
    // enlarged past fill (mode 1); at fill/shrunk the paging
    // collection and dismiss pan own horizontal/down swipes
    // (v2.63 horizontal swipe moved the video instead of
    // paging; v2.65 arbitrates by enabled state, no delegate).
    NSInteger vm = [self videoPanMode];
    scrollView.panGestureRecognizer.enabled =
        !self.pinchZooming && (vm == 1 || vm == 3);
    if (s > 1.05) [self loadFullResolutionIfNeeded];
    [self syncLiveTextHostFrame]; // v3.40
}
// v2.83: see displayedImagePixelArea. Returns YES if applied.
- (BOOL)applyDisplayedImage:(UIImage *)img final:(BOOL)final {
    if (!img) return NO;
    CGFloat area = img.size.width * img.scale *
                   img.size.height * img.scale;
    if (self.imageView.image) {
        if (area < self.displayedImagePixelArea * 0.99) return NO;
        BOOL equalSize = area <= self.displayedImagePixelArea * 1.01;
        if (equalSize && self.displayedImageIsFinal && !final)
            return NO; // degraded never overwrites the final
        if (equalSize) final = final || self.displayedImageIsFinal;
    }
    self.imageView.image = img;
    self.lastDisplayedImage = img; // v3.37
    self.displayedImagePixelArea = MAX(area,
                                       self.displayedImagePixelArea);
    self.displayedImageIsFinal = final;
    if (final) [self refreshLiveText]; // v3.32
    return YES;
}
// v2.47: zooming past fit loads the ORIGINAL once (system:
// PHImageManagerMaximumSize; local/external: full decode
// capped 4096px) so pinch zoom stays sharp instead of
// magnifying the screen-sized rendition.
- (void)loadFullResolutionIfNeeded {
    if (self.fullResLoaded || self.fullResLoading) return;
    if ([self isVideo] || [self isLive] || [self isGIF]) return;
    NSDictionary *item = self.item;
    if (!item) return;
    self.fullResLoading = YES;
    NSUUID *token = self.loadToken;
    __weak typeof(self) weakSelf = self;
    void (^apply)(UIImage *) = ^(UIImage *img) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![weakSelf.loadToken isEqual:token]) return;
            weakSelf.fullResLoading = NO;
            if (!img) return;
            weakSelf.fullResLoaded = YES;
            [weakSelf applyDisplayedImage:img final:YES]; // v2.83
        });
    };
    if ([item[@"phAssetID"] length]) {
        PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
                          @[item[@"phAssetID"]] options:nil].firstObject;
        if (!asset) { self.fullResLoading = NO; return; }
        PHImageRequestOptions *o = [[PHImageRequestOptions alloc] init];
        o.networkAccessAllowed = YES;
        o.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
        o.resizeMode = PHImageRequestOptionsResizeModeNone;
        [[PHImageManager defaultManager]
            requestImageForAsset:asset
                      targetSize:PHImageManagerMaximumSize
                     contentMode:PHImageContentModeAspectFit
                         options:o
                   resultHandler:^(UIImage *img, NSDictionary *info) {
                       if ([info[PHImageResultIsDegradedKey] boolValue]) return;
                       apply(img);
                   }];
    } else {
        NSURL *url = [[LAStore sharedStore] fileURLForItem:item];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            CGImageSourceRef src = CGImageSourceCreateWithURL(
                (__bridge CFURLRef)url, NULL);
            UIImage *img = nil;
            if (src) {
                NSDictionary *opts = @{
                    (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                    (id)kCGImageSourceThumbnailMaxPixelSize: @4096,
                    (id)kCGImageSourceShouldCacheImmediately: @YES,
                };
                CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(
                    src, 0, (__bridge CFDictionaryRef)opts);
                if (cg) { img = [UIImage imageWithCGImage:cg]; CGImageRelease(cg); }
                CFRelease(src);
            }
            apply(img);
        });
    }
}
- (void)scrollViewDidEndZooming:(UIScrollView *)scrollView
                       withView:(UIView *)view atScale:(CGFloat)scale {
    (void)view;
    BOOL wasPinching = self.pinchZooming;
    self.pinchZooming = NO;
    if (wasPinching) {
        // v4.43: brief guard before pan returns, so the finger
        // that lifts last cannot start a pan/deceleration from
        // the release point. A deliberate drag after the guard
        // behaves exactly as before.
        self.pinchGuardUntil =
            [NSDate timeIntervalSinceReferenceDate] + 0.12;
        NSUInteger gen = ++self.pinchReleaseGeneration;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!weakSelf || weakSelf.pinchZooming ||
                weakSelf.pinchReleaseGeneration != gen) return;
            weakSelf.pinchGuardUntil = 0;
            [weakSelf restoreScrollPanEnabled];
        });
    }
    if (self.liveText.layoutFrozen) return; // v3.38
    if (fabs(scale - 1.0) <= 0.01 && self.manualZoom) {
        if (!CGRectIsEmpty(self.chromeAvailRect) && self.item)
            [self applyChromeFitAvailRect:self.chromeAvailRect];
        else
            [self applyFitLayout];
    }
}

- (void)singleTapped {
    if (self.liveText.hasActiveSelection) return; // v3.32
    if (self.onTap) self.onTap();
}
- (void)doubleTapped:(UITapGestureRecognizer *)tap {
    if (self.liveText.hasActiveSelection) return; // v3.32
    if (![LAAppSettings sharedSettings].doubleTapZoom) return;
    // Toggle 上下铺满 <-> 左右铺满 for every kind (v2.73).
    // Anchor: media point under the tap (screen + offset) /
    // zoom, so height-fill lands showing the tapped place.
    CGPoint screenPt = [tap locationInView:self];
    CGFloat z = MAX(0.01, self.scrollView.zoomScale);
    self.tapAnchorMediaX =
        (screenPt.x + self.scrollView.contentOffset.x) / z;
    self.tapAnchorScreenX = screenPt.x;
    self.hasTapAnchor = self.fillMode != 1;
    self.fillMode = self.fillMode == 1 ? 0 : 1;
    self.fillModeFromDefault = NO; // v4.45: manual choice wins
    self.manualZoom = NO;
    self.appliedFillMode = -1;
    [self applyFillModeAnimated:YES];
    // v2.79 video / v3.24 all kinds: height-fill hides the
    // bottom controls; width-fill restores (gated by setting
    // in the viewer for non-video).
    if (self.onFillModeChanged)
        self.onFillModeChanged(self.fillMode);
}

- (CGFloat)zoomScale { return self.scrollView.zoomScale; }
// v2.68: 上下铺满 with the sides actually cropped: a
// horizontal swipe must move the video to reveal the cropped
// part, not page to the neighbour. (左右铺满 keeps paging.)
// v2.72: portrait video too (user scope widened). Super-tall
// video crops nothing horizontally
// at height-fill, so it stays mode 0 either way.
// v4.63: inset long image carries a system-Photos-style
// corner radius, 28pt continuous curve (measured system
// album inset media ~27-28pt, user confirmed 28). Only in the fitted
// display-area state (fillMode 0); double-tap fill removes
// it, pinch scales it with the picture. Image/Live/GIF
// share imageView/liveView, so all three match.
- (void)updateLongFitCornerRadiusAnimated:(BOOL)animated {
    CGFloat r = ([self longImageFitActive] && self.fillMode == 0)
        ? 28.0 : 0.0;
    NSArray<CALayer *> *layers = @[self.imageView.layer,
        self.liveView.layer ?: [CALayer layer]];
    for (CALayer *layer in layers) {
        layer.cornerCurve = kCACornerCurveContinuous;
        layer.masksToBounds = r > 0;
        if (animated && fabs(layer.cornerRadius - r) > 0.01) {
            CABasicAnimation *a =
                [CABasicAnimation animationWithKeyPath:@"cornerRadius"];
            a.fromValue = @(layer.presentationLayer.cornerRadius);
            a.toValue = @(r);
            a.duration = 0.3;
            a.timingFunction = [CAMediaTimingFunction
                functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [layer addAnimation:a forKey:@"laLongFitRadius"];
        }
        layer.cornerRadius = r;
    }
    self.imageView.clipsToBounds = r > 0;
    if (self.liveView) self.liveView.clipsToBounds = r > 0;
}
- (BOOL)longImageFitActive {
    double mw = [self.item[@"width"] doubleValue];
    double mh = [self.item[@"height"] doubleValue];
    return LALongImageFitActive(self.chromeAvailRect, mw, mh,
                                 [self isVideo]);
}
- (BOOL)isHeightFillCropped {
    if (self.manualZoom || self.fillMode != 1)
        return NO;
    CGFloat mw = self.mediaRect.size.width;
    CGFloat mh = self.mediaRect.size.height;
    if (mw <= 0 || mh <= 0 || self.bounds.size.width <= 0) return NO;
    CGFloat scale = self.bounds.size.height / mh;
    return mw * scale > self.bounds.size.width + 0.5;
}
- (NSInteger)videoPanMode {
    if (!self.manualZoom)
        return [self isHeightFillCropped] ? 3 : 0; // fill
    CGFloat mw = self.mediaRect.size.width;
    CGFloat mh = self.mediaRect.size.height;
    if (mw <= 0 || mh <= 0 || self.bounds.size.width <= 0) return 0;
    CGFloat fillScale = self.fillMode == 1
        ? self.bounds.size.height / mh
        : ([self longImageFitActive] ? 1.0
                                      : self.bounds.size.width / mw);
    CGFloat z = self.scrollView.zoomScale;
    if (z > fillScale * 1.01) return 1; // enlarged: drag moves
    if (z < fillScale * 0.99) return 2; // shrunk: direction lock
    return 0; // back at fill scale: swipe down closes
}
// v4.44: mediaPinch may run alongside the viewer's
// pinch-close recognizer (both are pinches; pinch-close
// only engages at the 0.3x floor, where mediaPinch is
// clamped and merely follows the centre). Every other
// recognizer stays exclusive, as with native pinch.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)other {
    return gesture == self.mediaPinch &&
        [other isKindOfClass:[UIPinchGestureRecognizer class]];
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    // v4.44: mediaPinch always (except mid-selection);
    // host pan forwarding only in the states the
    // scrollView pan itself would own, never mid-selection
    // (selection drag owns the finger then).
    if (gesture == self.mediaPinch)
        return !self.liveText.layoutFrozen;
    if (gesture == self.liveTextPan) {
        if ([self pinchReleaseGuardActive] ||
            self.liveText.layoutFrozen ||
            self.liveText.hasActiveSelection) return NO;
        NSInteger m = [self videoPanMode];
        return m == 1 || m == 3;
    }
    if (gesture != self.scrollView.panGestureRecognizer) return YES;
    if ([self pinchReleaseGuardActive]) return NO; // v4.43
    NSInteger mode = [self videoPanMode];
    if (mode == 1) return YES; // enlarged: drag moves
    if (mode == 0) return NO; // fill: paging + dismiss own it
    // Shrunk: horizontal pages, downward dismisses, only
    // upward drags position. No requireFailure dependency
    // (v2.64: dependencies accumulated across reused cells /
    // dead viewer recognizers on open).
    CGPoint v = [(UIPanGestureRecognizer *)gesture velocityInView:self];
    return v.y < 0 && fabs(v.y) > fabs(v.x);
}
- (void)requireDismissPanToFail:(UIPanGestureRecognizer *)pan {
    if (!pan || self.dismissPanDependency == pan) return;
    self.dismissPanDependency = pan;
    [self.scrollView.panGestureRecognizer
        requireGestureRecognizerToFail:pan];
}
- (void)setScrollPanEnabled:(BOOL)enabled {
    self.scrollView.panGestureRecognizer.enabled = enabled;
}
- (BOOL)pinchReleaseGuardActive {
    return self.pinchZooming ||
        [NSDate timeIntervalSinceReferenceDate] < self.pinchGuardUntil;
}
- (void)restoreScrollPanEnabled {
    if ([self pinchReleaseGuardActive]) {
        self.scrollView.panGestureRecognizer.enabled = NO;
        return;
    }
    NSInteger vm = [self videoPanMode];
    self.scrollView.panGestureRecognizer.enabled =
        vm == 1 || vm == 3;
}
- (BOOL)isVideo { return [self.item[@"kind"] isEqualToString:@"video"]; }
- (BOOL)isLive { return [LAStore isLiveItem:self.item]; }
- (BOOL)isGIF { return [LAStore isGIFItem:self.item]; }
- (void)playLive {
    if (!self.liveView.livePhoto) return;
    [self.liveView startPlaybackWithStyle:PHLivePhotoViewPlaybackStyleFull];
}
- (void)stopGIF {
    [self.gifTimer invalidate];
    self.gifTimer = nil;
}
- (void)stepGIF {
    if (!self.gifFrames.count) return;
    self.gifIndex = (self.gifIndex + 1) % self.gifFrames.count;
    self.imageView.image = self.gifFrames[self.gifIndex];
    double delay = [self.gifDelays[self.gifIndex] doubleValue];
    [self stopGIF];
    if (self.active) {
        self.gifTimer = [NSTimer scheduledTimerWithTimeInterval:MAX(0.02, delay)
            target:self selector:@selector(stepGIF) userInfo:nil repeats:NO];
    }
}
- (void)startGIFIfReady {
    if (!self.active || !self.gifFrames.count || self.gifTimer) return;
    self.gifIndex = 0;
    self.imageView.image = self.gifFrames[0];
    double delay = [self.gifDelays[0] doubleValue];
    self.gifTimer = [NSTimer scheduledTimerWithTimeInterval:MAX(0.02, delay)
        target:self selector:@selector(stepGIF) userInfo:nil repeats:NO];
}

- (void)teardownLiveView {
    if (self.liveRequestID != PHInvalidImageRequestID) {
        [[PHImageManager defaultManager]
            cancelImageRequest:self.liveRequestID];
        self.liveRequestID = PHInvalidImageRequestID;
    }
    [self.liveView stopPlayback];
    self.liveView.livePhoto = nil;
    [self.liveView removeFromSuperview];
    self.liveView = nil;
    self.imageView.hidden = NO;
}
// v2.82: cancelling the preload request here was the
// "some videos cannot play" root cause: activateCurrentCell
// setActive:NOs every neighbour, which cancelled their
// in-flight requestPlayerItemForVideo; paging to that page
// then hit setActive:YES with no preloaded item and a
// phAssetID, and returned forever with no re-request.
// Only configure/prepareForReuse cancel requests now.
- (void)cancelMediaRequests {
    PHImageManager *mgr = [PHImageManager defaultManager];
    if (self.videoRequestID != PHInvalidImageRequestID) {
        [mgr cancelImageRequest:self.videoRequestID];
        self.videoRequestID = PHInvalidImageRequestID;
    }
    self.videoRequestInFlight = NO; // v2.84
    if (self.imageRequestID != PHInvalidImageRequestID) {
        [mgr cancelImageRequest:self.imageRequestID];
        self.imageRequestID = PHInvalidImageRequestID;
    }
}
- (void)releasePlayer {
    if (self.observedItem) {
        [self.observedItem removeObserver:self forKeyPath:@"status"];
        [self.observedItem removeObserver:self
                               forKeyPath:@"playbackLikelyToKeepUp"];
        self.observedItem = nil;
    }
    [self.loadingSpinner stopAnimating]; // v2.85
    self.startFromZeroPending = NO; // v5.54
    self.playIntentActive = NO;
    [self.player pause];
    [self.player replaceCurrentItemWithPlayerItem:nil];
    [self.playerLayer removeFromSuperlayer];
    self.player = nil;
    self.playerLayer = nil;
    if ([self isVideo]) {
        // Autoplay on: never flash a centre icon on the way in.
        self.playButton.hidden =
            [LAAppSettings sharedSettings].autoPlayVideo;
        [self setPlayIcon:@"play.circle.fill"];
    }
}
- (void)showSpinnerIfStillLoading {
    // v5.23: local system videos start within a few hundred
    // ms; showing the spinner immediately made every video
    // flash a spinner. Only show it if still not playing
    // after 0.6s (real iCloud wait).
    NSUUID *token = self.loadToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (![weakSelf.loadToken isEqual:token] || !weakSelf.active) return;
        double cur = weakSelf.player ?
            CMTimeGetSeconds(weakSelf.player.currentTime) : 0;
        if (isfinite(cur) && cur > 0.05) return;
        if (weakSelf.player.currentItem.playbackLikelyToKeepUp &&
            weakSelf.player.rate > 0) return;
        [weakSelf.loadingSpinner startAnimating];
    });
}
- (void)setActive:(BOOL)active {
    _active = active;
    // v3.32: only the current page shows the Live Text button;
    // neighbours clear so paging peeks stay clean.
    if (active) [self refreshLiveText];
    else { [self.liveText clear]; self.liveTextDone = NO; }
    if ([self isLive]) {
        if (active) [self playLive]; // auto-play once on open/page-in
        else [self.liveView stopPlayback];
        return;
    }
    if ([self isGIF]) {
        if (active) [self startGIFIfReady];
        else [self stopGIF];
        return;
    }
    if (![self isVideo]) return;
    if (active && !self.player) {
        // Only the current page owns an AVPlayer (4.5.5); neighbours
        // show the poster thumbnail until they become current. The
        // item was preloaded in configure, so activation does not
        // stall on asset loading (v2.9 open-stutter fix).
        LAStore *store = [LAStore sharedStore];
        // v2.53 crash: the preloaded AVPlayerItem was handed to a
        // NEW AVPlayer on re-activation while the previous player
        // could still be alive (the viewer's observedPlayer keeps
        // a strong reference until the next attach). An item may
        // only belong to one player at a time; reusing it throws.
        // Always build a fresh item from the preloaded asset.
        // v2.86 ROOT CAUSE (recording: spinner 9s+, 0:00, never
        // plays; benchmark <1s): requestPlayerItemForVideo with
        // Automatic delivery hands back a STREAMING item wired
        // to PhotoKit's iCloud download session. Rebuilding a
        // fresh item from pi.asset (v2.53 reuse-crash workaround)
        // throws that session away -- the asset points at a
        // not-yet-downloaded file, so the new item stalls in
        // status=Unknown / playbackLikelyToKeepUp=NO forever,
        // spinner spinning, progress 0:00. It only played after
        // Photos downloaded the whole file. Use the delivered
        // item DIRECTLY, exactly once; on re-activation request
        // a fresh delivered item instead of rebuilding (keeps
        // the v2.53 one-item-one-player rule).
        BOOL isSystemVideo = [self.item[@"phAssetID"] length] > 0;
        if (isSystemVideo && !self.preloadedItem) {
            AVAsset *cached = [LASystemVideoAssetCache()
                objectForKey:self.item[@"phAssetID"]];
            if (cached) {
                self.preloadedItem =
                    [AVPlayerItem playerItemWithAsset:cached];
                self.preloadedItemConsumed = NO;
                self.preloadedItemDegraded = NO;
                self.systemVideoLocal = YES;
                [LADiagnostics log:@"video open: asset cache hit"];
            }
        }
        AVPlayerItem *item = nil;
        if (self.preloadedItem && isSystemVideo &&
            !self.preloadedItemConsumed) {
            item = self.preloadedItem;
            self.preloadedItemConsumed = YES;
            self.playerItemDegraded = self.preloadedItemDegraded;
        } else if (self.preloadedItem && !isSystemVideo) {
            item = [AVPlayerItem playerItemWithAsset:self.preloadedItem.asset];
        } else if (self.preloadedItem && isSystemVideo) {
            // Already consumed by a previous player: drop and
            // re-request a fresh streaming item below.
            self.preloadedItem = nil;
            self.preloadedItemConsumed = NO;
            self.preloadedItemDegraded = NO;
        }
        if (!item && [self.item[@"phAssetID"] length]) {
            // Preload in flight; completion re-activates. v2.82:
            // if it was cancelled/failed, re-request instead of
            // returning forever (page could never play).
            [self requestSystemVideoPreload]; // v2.87 guard dedupes
            self.playButton.hidden = YES;
            [self showSpinnerIfStillLoading];
            return;
        }
        if (!item || item.status == AVPlayerItemStatusFailed) {
            if ([self.item[@"phAssetID"] length]) {
                // v2.84: system item has no local file URL; the
                // old fallback built an item on a nonexistent
                // path that failed silently = occasional
                // "cannot play". Re-request instead.
                self.preloadedItem = nil;
                self.systemVideoRetried = NO;
                [self requestSystemVideoPreload];
                return;
            }
            item = [AVPlayerItem playerItemWithURL:
                    [store fileURLForItem:self.item]];
        }
        // v5.54: a delivered/preloaded item can arrive with a
        // non-zero currentTime (degraded stream already rolling,
        // prior activation residue); the old rewind only fired
        // within 0.05s of the end, so short videos opened near
        // the tail and looped. Every activation starts at 0:
        // play() seeks to zero first, then plays.
        self.startFromZeroPending = YES;
        self.player = [AVPlayer playerWithPlayerItem:item];
        // v2.84: occasional items fail AFTER creation (iCloud
        // stream drop, unplayable track). Nothing observed
        // status, so the page sat on the poster forever.
        self.observedItem = item;
        [item addObserver:self forKeyPath:@"status"
                  options:NSKeyValueObservingOptionNew context:NULL];
        [item addObserver:self forKeyPath:@"playbackLikelyToKeepUp"
                  options:NSKeyValueObservingOptionNew context:NULL];
        // Local file: start on the first frame instead of waiting
        // to build a buffer (that wait was the opening hitch).
        // v2.85: system (iCloud) video streams -- let AVPlayer
        // buffer enough to play smoothly, spinner meanwhile.
        // Local files start on first frame as before.
        // v5.22: on-device system video plays like a local
        // file (first frame); only iCloud streams buffer.
        // v5.24: never wait to build a buffer before the
        // first frame. systemVideoLocal was dead code since
        // v5.23 (only set on the reverted no-network path),
        // so EVERY system video was treated as an iCloud
        // stream: waitsToMinimizeStalling + 2s forward
        // buffer + play() buffering = spinner on local files.
        self.player.automaticallyWaitsToMinimizeStalling = NO;
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        // Player layer rides inside imageView so pinch zoom /
        // double-tap zoom scale the video with the poster.
        self.playerLayer.frame = self.imageView.bounds;
        [self.imageView.layer addSublayer:self.playerLayer];
        item.preferredForwardBufferDuration = 0; // v5.24 first frame now
        if ([LAAppSettings sharedSettings].autoPlayVideo ||
            self.pendingPlayIntent) {
            self.playButton.hidden = YES;
            [self play];
        } else {
            self.playButton.hidden = NO;
            [self setPlayIcon:@"play.circle.fill"];
        }
        if (isSystemVideo) [self armStreamWatchdogForItem:item];
    } else if (!active && self.player) {
        [self releasePlayer];
    }
}

// v2.86: never spin forever. If a system stream has not
// advanced after 7s, drop it and re-request once (fresh
// delivered item); second stall surfaces the play button.
- (void)armStreamWatchdogForItem:(AVPlayerItem *)item {
    NSUUID *token = self.loadToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (![weakSelf.loadToken isEqual:token] || !weakSelf.active ||
            weakSelf.player.currentItem != item) return;
        double cur = CMTimeGetSeconds(item.currentTime);
        // v5.23: rate > 0 only means play was requested
        // (playImmediatelyAtRate sets it before any frame
        // lands); judge by time actually advancing, else a
        // stalled item spins forever and never retries.
        if (isfinite(cur) && cur > 0.1) {
            [weakSelf.loadingSpinner stopAnimating];
            return;
        }
        if (![LAAppSettings sharedSettings].autoPlayVideo &&
            !weakSelf.pendingPlayIntent &&
            weakSelf.streamWatchdogRetries == 0) return; // user paused intent
        [weakSelf releasePlayer];
        weakSelf.preloadedItem = nil;
        weakSelf.preloadedItemConsumed = NO;
        weakSelf.preloadedItemDegraded = NO;
        weakSelf.playerItemDegraded = NO;
        if (weakSelf.streamWatchdogRetries < 1) {
            weakSelf.streamWatchdogRetries++;
            weakSelf.useMediumStream = YES; // v2.88 occasional stuck
            weakSelf.systemVideoLocal = NO;
            weakSelf.systemVideoLocalTried = YES;
            weakSelf.systemVideoRetried = NO;
            weakSelf.videoRequestID = PHInvalidImageRequestID;
            [weakSelf requestSystemVideoPreload];
        } else {
            [weakSelf.loadingSpinner stopAnimating];
            weakSelf.playButton.hidden = NO;
            [weakSelf setPlayIcon:@"play.circle.fill"];
        }
    });
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if ((![keyPath isEqualToString:@"status"] &&
         ![keyPath isEqualToString:@"playbackLikelyToKeepUp"]) ||
        object != self.observedItem) {
        [super observeValueForKeyPath:keyPath ofObject:object
                               change:change context:context];
        return;
    }
    AVPlayerItem *it = object;
    // v2.85: spinner tracks buffering; hide once likely to keep up.
    if ([keyPath isEqualToString:@"playbackLikelyToKeepUp"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.player.currentItem != it) return;
            if (it.playbackLikelyToKeepUp)
                [self.loadingSpinner stopAnimating];
            else if (self.active && [self.item[@"phAssetID"] length])
                [self showSpinnerIfStillLoading];
        });
        return;
    }
    if (it.status == AVPlayerItemStatusReadyToPlay) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.player.currentItem != it) return;
            // v2.86 refresh audit: ready callback must refresh
            // UI and honour autoplay intent even if the first
            // play() landed before the item was ready.
            if (it.playbackLikelyToKeepUp)
                [self.loadingSpinner stopAnimating];
            if (self.active &&
                ([LAAppSettings sharedSettings].autoPlayVideo ||
                 self.pendingPlayIntent) &&
                self.player.rate == 0)
                [self play];
            [self setNeedsLayout];
        });
        return;
    }
    if (it.status != AVPlayerItemStatusFailed) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.player.currentItem != it) return;
        [self releasePlayer];
        self.preloadedItem = nil;
        self.playButton.hidden = NO;
        [self setPlayIcon:@"play.circle.fill"];
        if ([self.item[@"phAssetID"] length]) {
            self.useMediumStream = YES; // v2.88 occasional stuck
            self.systemVideoLocal = NO;
            self.systemVideoLocalTried = YES;
            self.systemVideoRetried = NO;
            [self requestSystemVideoPreload];
        }
    });
}
// v2.82: system-video preload with a real fallback. Before,
// a nil player item (iCloud download hiccup) was dropped and
// the page could never play; now fall back to requestAVAsset
// once, then surface the play button so a tap retries.
- (void)requestSystemVideoPreload {
    NSDictionary *item = self.item;
    if (![item[@"phAssetID"] length] || self.preloadedItem ||
        self.videoRequestInFlight) return; // v2.84 no duplicates
    AVAsset *cachedAsset = [LASystemVideoAssetCache()
        objectForKey:item[@"phAssetID"]];
    if (cachedAsset) {
        self.preloadedItem = [AVPlayerItem playerItemWithAsset:cachedAsset];
        self.preloadedItemConsumed = NO;
        self.preloadedItemDegraded = NO;
        self.systemVideoLocal = YES;
        [LADiagnostics log:@"video preload: asset cache hit"];
        if (self.active && !self.player) {
            self.active = NO;
            [self setActive:YES];
        }
        return;
    }
    self.videoStageStamp = CACurrentMediaTime();
    self.videoFirstFrameLogged = NO;
    [LADiagnostics log:[NSString stringWithFormat:@"video preload: request start mode=%@", self.useMediumStream ? @"medium" : @"automatic"]];
    self.videoRequestInFlight = YES;
    PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
                      @[item[@"phAssetID"]] options:nil].firstObject;
    if (!asset) {
        [self.loadingSpinner stopAnimating];
        self.playButton.hidden = NO;
        return;
    }
    // v5.23 REVERT v5.22 local-first: a no-network request
    // handed back items that never became ready on device
    // (every system video spun at 0:00, and the watchdog's
    // rate check hid the stall). Always allow network like
    // v5.21; on-device files still return immediately.
    BOOL allowNetwork = YES;
    if (self.active) {
        self.playButton.hidden = YES;
        if (allowNetwork) [self showSpinnerIfStillLoading];
    }
    NSUUID *token = self.loadToken;
    __weak typeof(self) weakSelf = self;
    PHVideoRequestOptions *vo = [[PHVideoRequestOptions alloc] init];
    vo.networkAccessAllowed = allowNetwork;
    // v2.85: Automatic = streaming AVPlayerItem (benchmark
    // behaviour). HighQualityFormat (v2.84) forced the whole
    // iCloud video to download before the callback, so it
    // only played after a full download in Photos.
    // v2.88: most videos play on Automatic -- keep that
    // route untouched. Only the occasional stuck one
    // (specific encoding / iCloud state: Automatic picks
    // high-quality and waits for the whole file) retries
    // with MediumQualityFormat, the documented iCloud
    // streaming mode for AVPlayerItem (720p stream;
    // defaults to high quality when already local).
    // v5.25: back to Automatic primary (v2.88 route).
    // v5.24 forced MediumQualityFormat for every video;
    // on device local videos still spun for seconds --
    // Medium can make PhotoKit transcode/stream a 720p
    // rendition instead of handing over the on-device
    // original. Automatic delivers the local file as-is
    // (benchmark behaviour) and streams iCloud; Medium
    // stays the stuck-item retry only.
    vo.deliveryMode = self.useMediumStream
        ? PHVideoRequestOptionsDeliveryModeMediumQualityFormat
        : PHVideoRequestOptionsDeliveryModeAutomatic;
    vo.version = PHVideoRequestOptionsVersionCurrent;
    vo.progressHandler = ^(double progress, NSError *error,
                           BOOL *stop, NSDictionary *info) {
        (void)progress; (void)error; (void)stop; (void)info;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([weakSelf.loadToken isEqual:token] && weakSelf.active &&
                !weakSelf.player)
                [weakSelf showSpinnerIfStillLoading];
        });
    };
    self.videoRequestID = [[PHImageManager defaultManager]
        requestPlayerItemForVideo:asset options:vo
        resultHandler:^(AVPlayerItem *pi, NSDictionary *info) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![weakSelf.loadToken isEqual:token]) return;
                BOOL degraded =
                    [info[PHImageResultIsDegradedKey] boolValue];
                // Automatic may call back degraded (streaming)
                // then final; keep request marked in flight
                // until final so nothing cancels/duplicates it.
                weakSelf.videoRequestInFlight = degraded;
                if (pi && pi.status != AVPlayerItemStatusFailed) {
                    if (LAAssetIsLocalFile(pi.asset)) {
                        weakSelf.systemVideoLocal = YES;
                        LACacheSystemVideoAsset(item[@"phAssetID"],
                                                pi.asset);
                    }
                    [LADiagnostics log:[NSString stringWithFormat:
                        @"video preload: callback degraded=%d local=%d %.2fs",
                        degraded, weakSelf.systemVideoLocal,
                        CACurrentMediaTime() - weakSelf.videoStageStamp]];
                    if (weakSelf.player && !degraded &&
                        weakSelf.playerItemDegraded &&
                        weakSelf.active) {
                        // Final landed while degraded streams:
                        // swap in place, keep time + intent.
                        AVPlayer *pl = weakSelf.player;
                        CMTime t = pl.currentTime;
                        BOOL wasPlaying = pl.rate > 0 ||
                            weakSelf.pendingPlayIntent ||
                            [LAAppSettings sharedSettings].autoPlayVideo;
                        if (weakSelf.observedItem) {
                            [weakSelf.observedItem removeObserver:weakSelf forKeyPath:@"status"];
                            [weakSelf.observedItem removeObserver:weakSelf forKeyPath:@"playbackLikelyToKeepUp"];
                        }
                        pi.preferredForwardBufferDuration = 0; // v5.24
                        weakSelf.observedItem = pi;
                        [pi addObserver:weakSelf forKeyPath:@"status"
                                options:NSKeyValueObservingOptionNew context:NULL];
                        [pi addObserver:weakSelf forKeyPath:@"playbackLikelyToKeepUp"
                                options:NSKeyValueObservingOptionNew context:NULL];
                        weakSelf.playerItemDegraded = NO;
                        weakSelf.preloadedItem = pi;
                        weakSelf.preloadedItemConsumed = YES;
                        weakSelf.preloadedItemDegraded = NO;
                        [pl replaceCurrentItemWithPlayerItem:pi];
                        if (CMTIME_IS_VALID(t) && CMTimeGetSeconds(t) > 0.1)
                            [pi seekToTime:t toleranceBefore:kCMTimeZero
                                toleranceAfter:kCMTimeZero completionHandler:nil];
                        if (wasPlaying) [weakSelf play];
                        return;
                    }
                    if (weakSelf.player) return; // already streaming
                    weakSelf.preloadedItem = pi;
                    weakSelf.preloadedItemConsumed = NO;
                    weakSelf.preloadedItemDegraded = degraded;
                    if (weakSelf.active && !weakSelf.player) {
                        weakSelf.active = NO;
                        [weakSelf setActive:YES];
                    }
                    return;
                }
                weakSelf.videoRequestInFlight = NO;
                if (!allowNetwork) { // v5.22 not on device: stream
                    weakSelf.systemVideoLocalTried = YES;
                    [weakSelf requestSystemVideoPreload];
                    return;
                }
                if (weakSelf.systemVideoRetried) {
                    [weakSelf.loadingSpinner stopAnimating];
                    weakSelf.playButton.hidden = NO;
                    [weakSelf setPlayIcon:@"play.circle.fill"];
                    return;
                }
                weakSelf.systemVideoRetried = YES;
                PHVideoRequestOptions *vo2 = [[PHVideoRequestOptions alloc] init];
                vo2.networkAccessAllowed = YES;
                vo2.deliveryMode = PHVideoRequestOptionsDeliveryModeMediumQualityFormat; // v2.87 stream
                vo2.progressHandler = ^(double progress, NSError *error,
                                        BOOL *stop, NSDictionary *info) {
                    (void)progress; (void)error; (void)stop; (void)info;
                };
                weakSelf.videoRequestInFlight = YES;
                weakSelf.videoRequestID = [[PHImageManager defaultManager]
                    requestAVAssetForVideo:asset options:vo2
                    resultHandler:^(AVAsset *av, AVAudioMix *mix,
                                    NSDictionary *info2) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (![weakSelf.loadToken isEqual:token]) return;
                            weakSelf.videoRequestInFlight = NO;
                            if (!av || !av.playable) {
                                [weakSelf.loadingSpinner stopAnimating];
                                weakSelf.playButton.hidden = NO;
                                [weakSelf setPlayIcon:@"play.circle.fill"];
                                return;
                            }
                            if (LAAssetIsLocalFile(av)) {
                                weakSelf.systemVideoLocal = YES;
                                LACacheSystemVideoAsset(
                                    item[@"phAssetID"], av);
                            }
                            weakSelf.preloadedItem =
                                [AVPlayerItem playerItemWithAsset:av];
                            weakSelf.preloadedItemConsumed = NO;
                            weakSelf.preloadedItemDegraded = NO;
                            if (weakSelf.active && !weakSelf.player) {
                                weakSelf.active = NO;
                                [weakSelf setActive:YES];
                            }
                        });
                    }];
            });
        }];
    // v5.23: preload watchdog -- if PhotoKit never calls
    // back (or only degraded with no player), don't spin
    // forever: cancel and retry once on the medium stream.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (![weakSelf.loadToken isEqual:token] || !weakSelf.active ||
            weakSelf.player || weakSelf.preloadedItem ||
            !weakSelf.videoRequestInFlight) return;
        if (weakSelf.videoRequestID != PHInvalidImageRequestID) {
            [[PHImageManager defaultManager]
                cancelImageRequest:weakSelf.videoRequestID];
            weakSelf.videoRequestID = PHInvalidImageRequestID;
        }
        weakSelf.videoRequestInFlight = NO;
        if (weakSelf.streamWatchdogRetries < 1) {
            weakSelf.streamWatchdogRetries++;
            weakSelf.useMediumStream = YES;
            weakSelf.systemVideoRetried = NO;
            [weakSelf requestSystemVideoPreload];
        } else {
            [weakSelf.loadingSpinner stopAnimating];
            weakSelf.playButton.hidden = NO;
            [weakSelf setPlayIcon:@"play.circle.fill"];
        }
    });
}
- (void)configureWithItem:(NSDictionary *)item {
    // v2.83: reconfiguring the SAME item must not drop back to
    // the 512px thumbnail poster (clear -> blurry -> clear).
    BOOL sameItem = [self.item[@"id"] isEqual:item[@"id"]] &&
                    self.imageView.image != nil;
    UIImage *keptImage = sameItem ? self.imageView.image : nil;
    CGFloat keptArea = sameItem ? self.displayedImagePixelArea : 0;
    BOOL keptFinal = sameItem && self.displayedImageIsFinal;
    [self cancelMediaRequests]; // v2.82: stale requests starve current page
    self.displayedImagePixelArea = keptArea;
    self.displayedImageIsFinal = keptFinal;
    self.livePhotoIsFinal = NO;
    self.liveRetried = NO; // v2.84
    self.systemImageRetried = NO;
    self.systemVideoRetried = NO;
    self.preloadedItemConsumed = NO; // v2.86
    self.preloadedItemDegraded = NO;
    self.playerItemDegraded = NO;
    self.streamWatchdogRetries = 0;
    self.pendingPlayIntent = NO; // v2.87
    self.useMediumStream = NO; // v2.88
    self.systemVideoLocal = NO; // v5.22
    self.systemVideoLocalTried = NO;
    [self releasePlayer];
    [self stopGIF];
    self.gifFrames = nil;
    self.gifDelays = nil;
    [self teardownLiveView];
    self.scrollView.contentInset = UIEdgeInsetsZero;
    self.scrollView.contentOffset = CGPointZero;
    _active = NO;
    [self.liveText clear]; // v3.32
    self.liveTextDone = NO;
    self.lastDisplayedImage = keptImage; // v3.37
    // v2.25: external files need the folder's security scope
    // open before AVPlayer/ImageIO touch the path.
    if ([item[@"externalPath"] length])
        [LALibraries ensureExternalAccessForPath:item[@"externalPath"]];
    self.item = item;
    // v3.33: long press only acts on Live (play) / video (2x);
    // on stills it was a no-op that still stole the touch from
    // Live Text selection. Disable there entirely.
    self.longPress.enabled = [self isLive] || [self isVideo];
    self.loadToken = [NSUUID UUID];
    self.fullResLoaded = NO;
    self.fullResLoading = NO;
    self.preloadedItem = nil;
    self.fillMode = LADefaultFillModeForItem(item); // v4.45
    self.fillModeFromDefault = YES;
    self.appliedFillMode = -1;
    self.manualZoom = NO;
    self.pinchZooming = NO;
    self.pinchReleaseGeneration++;
    self.chromeAvailRect = CGRectZero;
    self.mediaRect = CGRectZero;
    self.mediaBottomY = 0;
    self.chromeFitBoundsSize = CGSizeZero;
    self.transform = CGAffineTransformIdentity; // v4.71 drag residue
    self.layer.cornerRadius = 0;
    self.clipsToBounds = NO;
    self.scrollView.transform = CGAffineTransformIdentity;
    self.programmaticZoom = YES;
    [self.scrollView setZoomScale:1.0 animated:NO];
    self.programmaticZoom = NO;
    self.manualZoom = NO;
    self.scrollView.panGestureRecognizer.enabled = NO;
    LAStore *store = [LAStore sharedStore];
    BOOL isVideo = [self isVideo];
    // v2.25 lazy metadata: external scan no longer probes every
    // file; probe only this page (dims/duration for layout+bar),
    // and resolve system filename for the top info.
    if (([item[@"externalPath"] length] &&
         [item[@"width"] doubleValue] <= 0) ||
        ([item[@"phAssetID"] length] &&
         ![item[@"originalName"] length])) {
        NSUUID *probeToken = nil; // set below via loadToken
        (void)probeToken;
        NSDictionary *probeItem = item;
        __weak typeof(self) weakProbe = self;
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            NSMutableDictionary *m = [probeItem mutableCopy];
            if ([probeItem[@"externalPath"] length]) {
                NSURL *url = [NSURL fileURLWithPath:
                              probeItem[@"externalPath"]];
                if ([probeItem[@"kind"] isEqualToString:@"video"]) {
                    AVURLAsset *asset =
                        [AVURLAsset URLAssetWithURL:url options:nil];
                    double d = CMTimeGetSeconds(asset.duration);
                    if (isfinite(d)) m[@"duration"] = @(d);
                    AVAssetTrack *tr = [asset
                        tracksWithMediaType:AVMediaTypeVideo].firstObject;
                    if (tr) {
                        CGSize sz = CGSizeApplyAffineTransform(
                            tr.naturalSize, tr.preferredTransform);
                        m[@"width"] = @(fabs(sz.width));
                        m[@"height"] = @(fabs(sz.height));
                    }
                } else {
                    CGImageSourceRef src = CGImageSourceCreateWithURL(
                        (__bridge CFURLRef)url, NULL);
                    if (src) {
                        NSDictionary *props =
                            (__bridge_transfer NSDictionary *)
                            CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
                        double w = [props[(id)kCGImagePropertyPixelWidth]
                                    doubleValue];
                        double h = [props[(id)kCGImagePropertyPixelHeight]
                                    doubleValue];
                        NSInteger ori = [props[
                            (id)kCGImagePropertyOrientation] integerValue];
                        if (ori >= 5 && ori <= 8) {
                            double t = w; w = h; h = t;
                        }
                        m[@"width"] = @(w); m[@"height"] = @(h);
                        CFRelease(src);
                    }
                }
            } else if ([probeItem[@"phAssetID"] length]) {
                PHAsset *asset = [PHAsset
                    fetchAssetsWithLocalIdentifiers:
                        @[probeItem[@"phAssetID"]] options:nil].firstObject;
                NSArray<PHAssetResource *> *res = asset
                    ? [PHAssetResource assetResourcesForAsset:asset] : nil;
                if (res.count) {
                    m[@"originalName"] = res.firstObject.originalFilename ?: @"";
                    // fileSize is private KVC; unguarded it can
                    // throw NSUnknownKeyException on a background
                    // queue and crash the open (v2.65 guard).
                    NSNumber *sz = nil;
                    @try { sz = [res.firstObject valueForKey:@"fileSize"]; }
                    @catch (__unused NSException *e) {}
                    m[@"fileSize"] = sz ?: @0;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!weakProbe ||
                    ![weakProbe.item[@"id"] isEqual:probeItem[@"id"]])
                    return;
                weakProbe.item = m;
                // v4.45: dims just landed -- re-derive the
                // default fill mode (9:16 rule) unless the
                // user already double-tapped / pinched.
                if (weakProbe.fillModeFromDefault &&
                    !weakProbe.manualZoom) {
                    NSInteger mode = LADefaultFillModeForItem(m);
                    if (mode != weakProbe.fillMode) {
                        weakProbe.fillMode = mode;
                        weakProbe.appliedFillMode = -1;
                    }
                }
                [weakProbe setNeedsLayout];
                [weakProbe layoutIfNeeded];
            });
        });
    }
    self.scrollView.scrollEnabled = YES; // video pinch-zoom too (video5)
    // Poster/placeholder from the thumbnail first; the full image
    // decodes asynchronously, downsampled to ~2x screen size for
    // zoom headroom, so paging never blocks on a huge original.
    // Memory-cache only on the open path: a synchronous file
    // read + decode here (x3 cells) delayed tap-to-open (v2.19).
    // v2.90: grid-preloaded viewer-size image first -- opening
    // is sharp on the first frame like the benchmark, no
    // 512px-thumb blur phase.
    UIImage *viewerCached = keptImage ? nil :
        [store cachedViewerImageForItem:item];
    self.imageView.image = keptImage ?: viewerCached ?:
        [store cachedThumbnailForItem:item];
    if (viewerCached) {
        self.displayedImagePixelArea =
            viewerCached.size.width * viewerCached.scale *
            viewerCached.size.height * viewerCached.scale;
        self.displayedImageIsFinal = YES;
    } else if (self.imageView.image && !keptImage) {
        UIImage *thumb = self.imageView.image;
        self.displayedImagePixelArea =
            thumb.size.width * thumb.scale *
            thumb.size.height * thumb.scale;
        self.displayedImageIsFinal = NO;
    }
    if (!self.imageView.image) {
        NSUUID *thumbToken = self.loadToken;
        __weak typeof(self) weakCell = self;
        [store loadThumbnailForItem:item targetLongEdge:1024
                         completion:^(UIImage *img) {
            if (img && [weakCell.loadToken isEqual:thumbToken])
                [weakCell applyDisplayedImage:img final:NO]; // v2.83
        }];
    }
    // Centre play icon only when autoplay is off; with autoplay
    // the video starts clean over the poster, no icon flash.
    self.playButton.hidden = !isVideo ||
        [LAAppSettings sharedSettings].autoPlayVideo;
    if (isVideo) {
        // Preload off the open path: creating three AVURLAsset +
        // AVPlayerItem on the main thread during configure stalled
        // the fly-in first frame (v2.19). Neighbours preload a
        // beat later; the current cell creates its item on
        // activation if this has not landed yet.
        NSUUID *preloadToken = self.loadToken;
        NSURL *videoURL = [store fileURLForItem:item];
        __weak typeof(self) weakCell2 = self;
        if ([item[@"phAssetID"] length]) {
            // v2.87: do NOT preload system videos in configure.
            // Viewer configures current + both neighbours, so
            // three iCloud streaming requests competed and the
            // current page starved behind neighbours nobody
            // was watching. Activation requests only the
            // current page, like the benchmark.
            if (self.active) [self requestSystemVideoPreload];
        } else dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoURL options:nil];
            AVPlayerItem *preloaded =
                [AVPlayerItem playerItemWithAsset:asset];
            [asset loadValuesAsynchronouslyForKeys:@[@"playable", @"tracks",
                                                     @"duration"]
                                 completionHandler:^{}];
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([weakCell2.loadToken isEqual:preloadToken] &&
                    !weakCell2.preloadedItem)
                    weakCell2.preloadedItem = preloaded;
            });
        });
    }
    if ([self isLive]) {
      // v2.93: requesting the Live photo + startPlayback during
      // the fly-in competed with the spring (decode/upload on
      // the main thread) = the open hitch. Poster still shows;
      // Live loads/plays just after landing, like Photos' hint.
      NSUUID *liveGateToken = self.loadToken;
      __weak typeof(self) weakGate = self;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                   (int64_t)(0.48 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), ^{
        if (![weakGate.loadToken isEqual:liveGateToken]) return;
        // PHLivePhotoView over the still; the still stays as the
        // poster until the live photo object is ready.
        self.liveView = [[PHLivePhotoView alloc] initWithFrame:self.imageView.bounds];
        self.liveView.contentMode = UIViewContentModeScaleAspectFit;
        self.liveView.muted = NO;
        self.liveView.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // v3.32: touches pass to the still's Live Text
        // interaction; long-press play is our contentView
        // recognizer, not the live view's own.
        self.liveView.userInteractionEnabled = NO;
        [self.imageView addSubview:self.liveView];
        NSUUID *token = self.loadToken;
        NSURL *still = [store fileURLForItem:item];
        NSURL *paired = [store pairedVideoURLForItem:item];
        __weak typeof(self) weakSelf = self;
        if ([item[@"phAssetID"] length]) {
            PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
                              @[item[@"phAssetID"]] options:nil].firstObject;
            if (asset) {
                PHLivePhotoRequestOptions *lo =
                    [[PHLivePhotoRequestOptions alloc] init];
                lo.networkAccessAllowed = YES;
                lo.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat; // v2.84 force iCloud download + final refresh
                // v2.84: CGSizeZero asked for a thumbnail-size
                // Live photo -- occasionally only that degraded
                // delivery arrived (iCloud stall) and it stayed
                // blurry. Request native panel pixels.
                CGSize scr = [UIScreen mainScreen].bounds.size;
                CGFloat nat = [UIScreen mainScreen].nativeScale;
                self.liveRequestID = [[PHImageManager defaultManager]
                    requestLivePhotoForAsset:asset
                                  targetSize:CGSizeMake(scr.width * nat,
                                                        scr.height * nat)
                                 contentMode:PHImageContentModeAspectFit
                                     options:lo
                               resultHandler:^(PHLivePhoto *live, NSDictionary *info) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (![weakSelf.loadToken isEqual:token]) return;
                        if (!live) {
                            // v2.84: iCloud failure -> one high-
                            // quality retry instead of blurry poster.
                            if (info[PHImageErrorKey] &&
                                !weakSelf.liveRetried) {
                                weakSelf.liveRetried = YES;
                                PHLivePhotoRequestOptions *lo2 =
                                    [[PHLivePhotoRequestOptions alloc] init];
                                lo2.networkAccessAllowed = YES;
                                lo2.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
                                CGSize scr2 = [UIScreen mainScreen].bounds.size;
                                CGFloat nat2 = [UIScreen mainScreen].nativeScale;
                                weakSelf.liveRequestID =
                                [[PHImageManager defaultManager]
                                    requestLivePhotoForAsset:asset
                                    targetSize:CGSizeMake(scr2.width * nat2,
                                                          scr2.height * nat2)
                                    contentMode:PHImageContentModeAspectFit
                                    options:lo2
                                    resultHandler:^(PHLivePhoto *live2,
                                                    NSDictionary *info2) {
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                        if (![weakSelf.loadToken isEqual:token] ||
                                            !live2) return;
                                        weakSelf.liveView.livePhoto = live2;
                                        weakSelf.livePhotoIsFinal = YES;
                                        if (weakSelf.active)
                                            [weakSelf playLive];
                                    });
                                }];
                            }
                            return;
                        }
                        BOOL degraded =
                            [info[PHImageResultIsDegradedKey] boolValue];
                        if (degraded && weakSelf.livePhotoIsFinal) return;
                        // v2.84: a degraded Live still covering an
                        // already-sharp poster is the occasional
                        // blur; wait for the final delivery.
                        if (degraded && weakSelf.displayedImageIsFinal)
                            return;
                        weakSelf.liveView.livePhoto = live;
                        if (!degraded) weakSelf.livePhotoIsFinal = YES;
                        // v2.60: never hide imageView here -- liveView
                        // is its subview (rides the zoom, v2.58), so
                        // hiding the parent hid the Live photo too
                        // and the page opened blank. The still stays
                        // as poster/fallback under the live view.
                        if (weakSelf.active) [weakSelf playLive];
                    });
                }];
            }
        } else if (paired) {
            CGSize scr = [UIScreen mainScreen].bounds.size;
            CGFloat nat = [UIScreen mainScreen].nativeScale;
            [PHLivePhoto requestLivePhotoWithResourceFileURLs:@[still, paired]
                placeholderImage:self.imageView.image
                targetSize:CGSizeMake(scr.width * nat, scr.height * nat)
                contentMode:PHImageContentModeAspectFit
                resultHandler:^(PHLivePhoto *live, NSDictionary *info) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (![weakSelf.loadToken isEqual:token] || !live) return;
                        BOOL degraded =
                            [info[PHImageResultIsDegradedKey] boolValue];
                        if (degraded && weakSelf.livePhotoIsFinal) return;
                        if (degraded && weakSelf.displayedImageIsFinal)
                            return; // v2.84 keep sharp poster
                        weakSelf.liveView.livePhoto = live;
                        if (!degraded) weakSelf.livePhotoIsFinal = YES;
                        // v2.60: never hide imageView here -- liveView
                        // is its subview (rides the zoom, v2.58), so
                        // hiding the parent hid the Live photo too
                        // and the page opened blank. The still stays
                        // as poster/fallback under the live view.
                        if (weakSelf.active) [weakSelf playLive];
                    });
                }];
        }
      });
    } else if ([self isGIF] && [item[@"phAssetID"] length]) {
        // System GIF: pull the original data, decode like local.
        NSUUID *token = self.loadToken;
        PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
                          @[item[@"phAssetID"]] options:nil].firstObject;
        __weak typeof(self) weakSelf = self;
        if (asset) {
            PHImageRequestOptions *o = [[PHImageRequestOptions alloc] init];
            o.networkAccessAllowed = YES;
            o.version = PHImageRequestOptionsVersionOriginal;
            [[PHImageManager defaultManager]
                requestImageDataAndOrientationForAsset:asset options:o
                resultHandler:^(NSData *data, NSString *uti,
                                CGImagePropertyOrientation ori,
                                NSDictionary *info) {
                    if (!data) return;
                    NSURL *tmp = [NSURL fileURLWithPath:
                        [NSTemporaryDirectory() stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"la-%@.gif",
                                [NSUUID UUID].UUIDString]]];
                    [data writeToURL:tmp atomically:YES];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (![weakSelf.loadToken isEqual:token]) return;
                        BOOL wasActive = weakSelf.active;
                        NSMutableDictionary *m = [weakSelf.item mutableCopy];
                        m[@"externalPath"] = tmp.path;
                        [m removeObjectForKey:@"phAssetID"];
                        [weakSelf configureWithItem:m];
                        if (wasActive) [weakSelf setActive:YES];
                    });
                }];
        }
    } else if ([self isGIF]) {
        // Decode frames off-thread with a memory cap: downsample
        // large GIFs and cap frame count so a huge GIF cannot OOM.
        NSUUID *token = self.loadToken;
        NSURL *url = [store fileURLForItem:item];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            CGImageSourceRef src = CGImageSourceCreateWithURL(
                (__bridge CFURLRef)url, NULL);
            if (!src) return;
            size_t count = CGImageSourceGetCount(src);
            NSDictionary *props = (__bridge_transfer NSDictionary *)
                CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
            CGFloat pw = [props[(id)kCGImagePropertyPixelWidth] doubleValue];
            CGFloat ph = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
            // ~64MB budget for decoded frames.
            CGFloat maxPixel = 1024;
            double frameBytes = MAX(1.0, pw * ph * 4);
            while (count > 1 && frameBytes * MIN(count, (size_t)240) > 64e6 &&
                   maxPixel > 256) {
                maxPixel *= 0.75;
                double scale = maxPixel / MAX(pw, ph);
                frameBytes = pw * scale * ph * scale * 4;
            }
            NSUInteger step = count > 240 ? (count + 239) / 240 : 1;
            NSMutableArray<UIImage *> *frames = [NSMutableArray array];
            NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
            for (size_t i = 0; i < count; i += step) {
                @autoreleasepool {
                    NSDictionary *opts = @{
                        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                        (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel),
                        (id)kCGImageSourceShouldCacheImmediately: @YES,
                    };
                    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(
                        src, i, (__bridge CFDictionaryRef)opts);
                    if (!cg) continue;
                    [frames addObject:[UIImage imageWithCGImage:cg]];
                    CGImageRelease(cg);
                    NSDictionary *fp = (__bridge_transfer NSDictionary *)
                        CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
                    NSDictionary *gif = fp[(id)kCGImagePropertyGIFDictionary];
                    double delay = [gif[(id)kCGImagePropertyGIFUnclampedDelayTime] doubleValue];
                    if (delay <= 0)
                        delay = [gif[(id)kCGImagePropertyGIFDelayTime] doubleValue];
                    if (delay < 0.02) delay = 0.1; // browsers' floor
                    [delays addObject:@(delay * step)];
                }
            }
            CFRelease(src);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![weakSelf.loadToken isEqual:token] || !frames.count) return;
                weakSelf.gifFrames = frames;
                weakSelf.gifDelays = delays;
                weakSelf.imageView.image = frames[0];
                [weakSelf startGIFIfReady];
            });
        });
    }
    if (isVideo) {
        [self setPlayIcon:@"play.circle.fill"];
    }
    if ([item[@"phAssetID"] length] && ![self isGIF] && !isVideo && !viewerCached) { // v5.22: no native-res poster request for video -- it competed with the player item in PhotoKit queue; grid thumb covers until first frame (was 512px thumb = blurry until play); Live sharp still (v2.60)
        NSUUID *token = self.loadToken;
        PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
                          @[item[@"phAssetID"]] options:nil].firstObject;
        __weak typeof(self) weakSelf = self;
        if (asset) {
            PHImageRequestOptions *o = [[PHImageRequestOptions alloc] init];
            o.networkAccessAllowed = YES;
            // v2.82: opportunistic = degraded first, final
            // replaces it; HighQuality-only could leave the
            // 512px thumbnail up (blurry) if the final request
            // stalled on iCloud. Error retries once below.
            // v2.84: HighQuality forces iCloud download of
            // undownloaded originals and delivers the final
            // image to refresh on screen; opportunistic could
            // stop at the degraded (blurry) delivery.
            o.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
            // v2.47 blur fix: PHImageManager targetSize is in
            // PIXELS. screen*2 = 880x1912px on a 1320x2868px
            // panel is 0.67x native -- visibly soft vs Photos.
            // Request native-resolution pixels.
            CGSize screen = [UIScreen mainScreen].bounds.size;
            CGFloat native = [UIScreen mainScreen].nativeScale;
            self.imageRequestID = [[PHImageManager defaultManager]
                requestImageForAsset:asset
                          targetSize:CGSizeMake(screen.width * native,
                                                screen.height * native)
                         contentMode:PHImageContentModeAspectFit
                             options:o
                       resultHandler:^(UIImage *img, NSDictionary *info) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (![weakSelf.loadToken isEqual:token]) return;
                        if (img) {
                            // v2.83: degraded after final is dropped
                            // by the quality guard, not assigned.
                            BOOL degraded =
                                [info[PHImageResultIsDegradedKey] boolValue];
                            [weakSelf applyDisplayedImage:img
                                                    final:!degraded];
                            return;
                        }
                        // v2.82: failed final image -> one retry
                        // at high quality instead of staying blurry.
                        if (info[PHImageErrorKey] &&
                            !weakSelf.displayedImageIsFinal &&
                            !weakSelf.systemImageRetried) {
                            weakSelf.systemImageRetried = YES;
                            PHImageRequestOptions *o2 =
                                [[PHImageRequestOptions alloc] init];
                            o2.networkAccessAllowed = YES;
                            o2.deliveryMode =
                                PHImageRequestOptionsDeliveryModeHighQualityFormat;
                            weakSelf.imageRequestID =
                                [[PHImageManager defaultManager]
                                    requestImageForAsset:asset
                                              targetSize:CGSizeMake(
                                                  screen.width * native,
                                                  screen.height * native)
                                             contentMode:PHImageContentModeAspectFit
                                                 options:o2
                                           resultHandler:^(UIImage *img2,
                                                           NSDictionary *info2) {
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    if (img2 &&
                                        [weakSelf.loadToken isEqual:token]) {
                                        BOOL degraded2 =
                                            [info2[PHImageResultIsDegradedKey]
                                                boolValue];
                                        [weakSelf applyDisplayedImage:img2
                                                                final:!degraded2];
                                    }
                                });
                            }];
                        }
                    });
                }];
        }
    } else if ([self isGIF]) {
        // frames decode above; thumbnail shows meanwhile
    } else if (!isVideo && !viewerCached) {
        NSUUID *token = self.loadToken;
        NSURL *url = [store fileURLForItem:item];
        CGSize screen = [UIScreen mainScreen].bounds.size;
        CGFloat native = [UIScreen mainScreen].nativeScale;
        // v2.82: decode at native panel pixels via ImageIO.
        // prepareThumbnailOfSize(screen*2 points) landed below
        // the 1320x2868 panel on this device = soft vs Photos.
        CGFloat maxPixel = MAX(screen.width, screen.height) * native;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            CGImageSourceRef src = CGImageSourceCreateWithURL(
                (__bridge CFURLRef)url, NULL);
            UIImage *decoded = nil;
            if (src) {
                NSDictionary *opts = @{
                    (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                    (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel),
                    (id)kCGImageSourceShouldCacheImmediately: @YES,
                };
                CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(
                    src, 0, (__bridge CFDictionaryRef)opts);
                if (cg) {
                    decoded = [UIImage imageWithCGImage:cg];
                    CGImageRelease(cg);
                }
                CFRelease(src);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!decoded) return;
                if (![weakSelf.loadToken isEqual:token]) return;
                [weakSelf applyDisplayedImage:decoded final:YES]; // v2.83
            });
        });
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
    if (!self.player) {
        // v2.87: tap before the streaming item lands used to
        // lose the play intent entirely (setActive returned
        // with no player, play() no-opped, completion then
        // created a paused player). Remember it.
        self.pendingPlayIntent = YES;
        if ([self.item[@"phAssetID"] length] && !self.preloadedItem &&
            !self.videoRequestInFlight) {
            self.systemVideoRetried = NO;
            self.videoRequestID = PHInvalidImageRequestID;
        }
        self.active = NO;
        [self setActive:YES];
        if (self.player) [self play];
        return;
    }
    if (self.player.rate > 0) [self pause]; else [self play];
}
- (void)playTapped {
    [self togglePlayback];
}
- (void)play {
    if (!self.player) { self.pendingPlayIntent = YES; return; }
    self.pendingPlayIntent = NO;
    self.playIntentActive = YES; // v5.54
    if (self.startFromZeroPending) {
        // v5.54: rewind before first play of this activation,
        // whatever currentTime the item arrived with. Resume
        // after a user pause never sets this flag, so scrub /
        // pause positions are preserved.
        self.startFromZeroPending = NO;
        AVPlayer *pl = self.player;
        __weak typeof(self) weakSelf = self;
        [pl seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero
            toleranceAfter:kCMTimeZero completionHandler:^(BOOL done) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!done || weakSelf.player != pl ||
                    !weakSelf.active || !weakSelf.playIntentActive)
                    return;
                [pl playImmediatelyAtRate:
                    [LAAppSettings sharedSettings].playerRate];
            });
        }];
        self.playButton.hidden = YES;
        if (!self.player.currentItem.playbackLikelyToKeepUp)
            [self showSpinnerIfStillLoading];
        return;
    }
    double dur = CMTimeGetSeconds(self.player.currentItem.duration);
    double cur = CMTimeGetSeconds(self.player.currentTime);
    if (isfinite(dur) && dur > 0 && cur >= dur - 0.05) {
        // v5.55: same exact-rewind-then-play as loop restart;
        // playing before the seek lands restarts mid-video.
        AVPlayer *pl = self.player;
        __weak typeof(self) weakSelf = self;
        [pl seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero
            toleranceAfter:kCMTimeZero completionHandler:^(BOOL done) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!done || weakSelf.player != pl ||
                    !weakSelf.active || !weakSelf.playIntentActive)
                    return;
                [pl playImmediatelyAtRate:
                    [LAAppSettings sharedSettings].playerRate];
            });
        }];
        self.playButton.hidden = YES;
        return;
    }
    // No centre pause-icon flash: the button simply hides the
    // moment playback starts (root cause of the v2.8 flash was
    // showing pause.circle.fill for 0.8s on every open).
    self.playButton.hidden = YES;
    // v5.24: first frame immediately for every video;
    // buffering-first play() was part of the spinner wait.
    if (!self.player.currentItem.playbackLikelyToKeepUp)
        [self showSpinnerIfStillLoading];
    [self.player playImmediatelyAtRate:
        [LAAppSettings sharedSettings].playerRate];
}
- (void)pause {
    self.pendingPlayIntent = NO;
    self.playIntentActive = NO; // v5.54
    [self.loadingSpinner stopAnimating]; // v2.85
    [self.liveView stopPlayback];
    [self stopGIF];
    [self.player pause];
    if (self.player) {
        self.playButton.hidden = NO;
        self.playButton.alpha = 1;
        [self setPlayIcon:@"play.circle.fill"];
        [self.contentView bringSubviewToFront:self.playButton];
    }
}
// v4.83: centre pause indicator is state-driven, not a
// one-shot set in pause(). Pauses that bypass cell pause
// (playback end, scrub, external rate change) or a later
// layout/chrome pass could leave a paused video with no
// indicator. The viewer tick re-asserts it from player.rate:
// paused -> show, playing -> hide.
- (void)refreshPauseIndicator:(BOOL)scrubbing {
    if (![self isVideo] || !self.player) return;
    if (self.player.rate > 0) {
        self.playButton.hidden = YES;
        double cur = CMTimeGetSeconds(self.player.currentTime);
        if (isfinite(cur) && cur > 0.05) {
            [self.loadingSpinner stopAnimating]; // v5.23
            if (!self.videoFirstFrameLogged && self.videoStageStamp > 0) {
                self.videoFirstFrameLogged = YES;
                [LADiagnostics log:[NSString stringWithFormat:
                    @"video playing: %.2fs from request",
                    CACurrentMediaTime() - self.videoStageStamp]];
            }
        }
    } else if (!scrubbing && !self.loadingSpinner.isAnimating) {
        if (self.playButton.hidden) {
            [self setPlayIcon:@"play.circle.fill"];
            [self.contentView bringSubviewToFront:self.playButton];
        }
        self.playButton.hidden = NO;
        self.playButton.alpha = 1;
    }
}
- (void)prepareForReuse {
    [super prepareForReuse];
    self.transform = CGAffineTransformIdentity; // v4.71 drag residue
    self.layer.cornerRadius = 0;
    self.clipsToBounds = NO;
    [self cancelMediaRequests]; // v2.82
    self.loadToken = nil; // cancels the pending async decode
    [self stopGIF];
    self.gifFrames = nil;
    self.gifDelays = nil;
    [self teardownLiveView];
    [self releasePlayer];
    _active = NO;
    [self.liveText clear]; // v3.32
    self.liveTextDone = NO;
    self.lastDisplayedImage = nil; // v3.37
    self.item = nil;
    self.preloadedItem = nil;
    self.imageView.image = nil;
    self.displayedImagePixelArea = 0; // v2.83
    self.displayedImageIsFinal = NO;
    self.livePhotoIsFinal = NO;
    self.scrollView.transform = CGAffineTransformIdentity;
    self.programmaticZoom = YES;
    [self.scrollView setZoomScale:1.0 animated:NO];
    self.programmaticZoom = NO;
    self.manualZoom = NO;
    self.fillModeFromDefault = NO; // v4.45
    self.pinchZooming = NO;
    self.pinchReleaseGeneration++;
    self.scrollView.panGestureRecognizer.enabled = NO;
}

@end

#pragma mark - Filmstrip cell (5.5 scrubber)

@interface LAFilmCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
- (void)configureWithItem:(NSDictionary *)item current:(BOOL)current;
@end
@implementation LAFilmCell {
    NSUUID *_thumbToken;
}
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
    self.imageView.image = [[LAStore sharedStore] cachedThumbnailForItem:item];
    if (!self.imageView.image) {
        __weak typeof(self) weakSelf = self;
        // v2.83: capture the token; a neighbour's late thumbnail
        // must not refill a reused film cell.
        __block NSUUID *token = nil;
        token = [[LAStore sharedStore]
            loadThumbnailForItem:item targetLongEdge:512
                      completion:^(UIImage *img) {
                LAFilmCell *cell = weakSelf;
                if (img && cell && cell->_thumbToken == token)
                    cell.imageView.image = img;
            }];
        _thumbToken = token;
    }
    self.imageView.layer.borderWidth = current ? 2 : 0;
    self.imageView.layer.borderColor = [UIColor whiteColor].CGColor;
    self.transform = current ? CGAffineTransformMakeScale(1.18, 1.18)
                             : CGAffineTransformIdentity;
    self.alpha = current ? 1 : 0.75;
}
@end

#pragma mark - Info panel

@interface LAInfoViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) NSDictionary *item;
@property (nonatomic, copy) void (^onItemUpdated)(NSDictionary *item);
@end

@implementation LAInfoViewController {
    NSArray *_rows;
    UITextField *_noteField;
    UITableView *_table;
}
- (BOOL)isLocalItem {
    return ![self.item[@"phAssetID"] length] &&
           ![self.item[@"externalPath"] length];
}
- (BOOL)isSystemItem { return [self.item[@"phAssetID"] length] > 0; }
- (void)rebuildRows {
    LAStore *store = [LAStore sharedStore];
    NSDictionary *album = [store albumWithID:self.item[@"albumId"]];
    BOOL isVideo = [self.item[@"kind"] isEqualToString:@"video"];
    NSMutableArray *rows = [NSMutableArray arrayWithArray:@[
        @[@"文件名", self.item[@"originalName"] ?: @"—"],
        @[@"所在相册", album[@"name"] ?: @"未分类"],
        @[@"类型", isVideo ? @"视频" : ([LAStore isLiveItem:self.item] ? @"实况照片"
                     : ([LAStore isGIFItem:self.item] ? @"GIF 动图" : @"照片"))],
        @[@"尺寸", [NSString stringWithFormat:@"%.0f × %.0f",
                     [self.item[@"width"] doubleValue], [self.item[@"height"] doubleValue]]],
        @[@"大小", LAFormatBytes([self.item[@"fileSize"] longLongValue])],
        @[@"拍摄/创建", LAFormatDate([self.item[@"createdAt"] doubleValue])],
        @[@"导入", LAFormatDate([self.item[@"importedAt"] doubleValue])],
    ]];
    if (isVideo)
        [rows insertObject:@[@"时长", LAFormatDuration([self.item[@"duration"] doubleValue])]
                   atIndex:4];
    if ([self.item[@"placeName"] length])
        [rows addObject:@[@"地点", self.item[@"placeName"]]];
    if (![self isLocalItem]) {
        NSMutableArray *kept = [NSMutableArray array];
        for (NSArray *r in rows)
            if (![r[0] isEqualToString:@"所在相册"] &&
                ![r[0] isEqualToString:@"导入"])
                [kept addObject:r];
        rows = kept;
    }
    _rows = rows;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    // v4.62: info sheet follows the global appearance, not
    // the viewer's backdrop pin (explicit white/black viewer
    // must not force the sheet light/dark). Table, cells and
    // the note field are semantic colours throughout.
    if (self.overrideUserInterfaceStyle != LAGlobalInterfaceStyle())
        self.overrideUserInterfaceStyle = LAGlobalInterfaceStyle();
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.title = @"信息";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone
                                        target:self action:@selector(doneTapped)];
    [self rebuildRows];
    _table = [[UITableView alloc] initWithFrame:CGRectZero
                                          style:UITableViewStyleInsetGrouped];
    _table.dataSource = self;
    _table.delegate = self;
    _table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_table];
    [NSLayoutConstraint activateConstraints:@[
        [_table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}
- (void)applyUpdatedItem:(NSDictionary *)updated {
    if (!updated) return;
    self.item = updated;
    [self rebuildRows];
    [_table reloadData];
    if (self.onItemUpdated) self.onItemUpdated(updated);
}
- (void)showMessage:(NSString *)message {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:nil message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)editName {
    if ([self isSystemItem]) {
        [self showMessage:@"系统相册不允许修改文件名"]; return;
    }
    if (![self isLocalItem]) {
        [self showMessage:@"外部文件只读，不能修改文件名"]; return;
    }
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"修改文件名" message:nil
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.item[@"originalName"];
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            (void)act;
            NSString *name = [a.textFields.firstObject.text
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!name.length) return;
            [[LAStore sharedStore] setItemID:weakSelf.item[@"id"]
                                originalName:name];
            [weakSelf applyUpdatedItem:
                [[LAStore sharedStore] itemWithID:weakSelf.item[@"id"]]];
        }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)editDate {
    if (![self isLocalItem] && ![self isSystemItem]) {
        [self showMessage:@"外部文件只读，不能修改日期"]; return;
    }
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"修改日期" message:@"\n\n\n\n\n\n\n\n"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    UIDatePicker *picker = [[UIDatePicker alloc] init];
    picker.datePickerMode = UIDatePickerModeDateAndTime;
    picker.preferredDatePickerStyle = UIDatePickerStyleWheels;
    picker.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    double ts = [self.item[@"createdAt"] doubleValue];
    picker.date = ts > 0 ? [NSDate dateWithTimeIntervalSince1970:ts]
                         : [NSDate date];
    picker.translatesAutoresizingMaskIntoConstraints = NO;
    [a.view addSubview:picker];
    [NSLayoutConstraint activateConstraints:@[
        [picker.leadingAnchor constraintEqualToAnchor:a.view.leadingAnchor constant:8],
        [picker.trailingAnchor constraintEqualToAnchor:a.view.trailingAnchor constant:-8],
        [picker.topAnchor constraintEqualToAnchor:a.view.topAnchor constant:52],
        [picker.heightAnchor constraintEqualToConstant:180],
    ]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            (void)act;
            NSDate *date = picker.date;
            if ([weakSelf isSystemItem]) {
                [LALibraries setSystemAssetID:weakSelf.item[@"phAssetID"]
                                 creationDate:date
                                   completion:^(BOOL ok, NSString *msg) {
                    if (!ok) { [weakSelf showMessage:msg ?: @"修改日期失败"]; return; }
                    NSMutableDictionary *updated = [weakSelf.item mutableCopy];
                    updated[@"createdAt"] = @(date.timeIntervalSince1970);
                    [weakSelf applyUpdatedItem:updated];
                }];
            } else {
                [[LAStore sharedStore] setItemID:weakSelf.item[@"id"]
                                       createdAt:date.timeIntervalSince1970];
                [weakSelf applyUpdatedItem:
                    [[LAStore sharedStore] itemWithID:weakSelf.item[@"id"]]];
            }
        }]];
    UIPopoverPresentationController *pop = a.popoverPresentationController;
    pop.sourceView = _table;
    pop.sourceRect = CGRectMake(_table.bounds.size.width / 2,
                                _table.bounds.size.height / 2, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self isLocalItem] ? 2 : 1;
}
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
    cell.accessoryType = UITableViewCellAccessoryNone;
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
    NSString *label = _rows[indexPath.row][0];
    if ([label isEqualToString:@"文件名"] ||
        [label isEqualToString:@"拍摄/创建"]) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0) return;
    NSString *label = _rows[indexPath.row][0];
    if ([label isEqualToString:@"文件名"]) [self editName];
    else if ([label isEqualToString:@"拍摄/创建"]) [self editDate];
}
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    // Follow-system toggle while the sheet is open.
    // v5.25: defer + only-on-change (trait-token crash guard,
    // see LAEditor).
    UIUserInterfaceStyle g = LAGlobalInterfaceStyle();
    if (self.overrideUserInterfaceStyle == g) return;
    [LADiagnostics log:@"info sheet trait flip, repin deferred"];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (self && self.overrideUserInterfaceStyle != g)
            self.overrideUserInterfaceStyle = g;
    });
}
- (void)doneTapped {
    if ([self isLocalItem]) {
        [[LAStore sharedStore] setItemID:self.item[@"id"] note:_noteField.text ?: @""];
        NSDictionary *updated = [[LAStore sharedStore] itemWithID:self.item[@"id"]];
        if (updated && self.onItemUpdated) self.onItemUpdated(updated);
    }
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
@property (nonatomic, strong) UIView *ambientWrap; // v4.35 编辑同款遮罩
@property (nonatomic, strong) UIImageView *ambientView;
@property (nonatomic, strong) UIVisualEffectView *ambientWash;
@property (nonatomic, copy, nullable) NSString *ambientItemID;
@property (nonatomic, copy, nullable) NSString *ambientRetryID;
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIVisualEffectView *viewerCloseGlass;
@property (nonatomic, strong) UIToolbar *bottomBar; // v2.81 native toolbar
@property (nonatomic, strong) UICollectionView *filmStrip;
@property (nonatomic, strong) UIVisualEffectView *videoBadge;
@property (nonatomic, strong) UIVisualEffectView *albumBadge;
@property (nonatomic, strong) UILabel *videoBadgeLabel;
@property (nonatomic, strong) UIButton *albumBadgeButton;
@property (nonatomic, strong) UIButton *liveBadgeButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIVisualEffectView *immersiveInfo;
@property (nonatomic, strong) UILabel *immersiveNameLabel;
@property (nonatomic, strong) UILabel *immersiveSizeLabel;
@property (nonatomic, assign) NSInteger filmCount;
- (BOOL)itemPendingDelete:(NSDictionary *)item; // v4.70
- (UIVisualEffectView *)glassCircle:(NSString *)symbol action:(SEL)action diameter:(CGFloat)d;
- (void)updatePendingTrashUI;
- (void)refreshChromeLight;
- (void)refreshChromeHeavy;
- (void)rebuildAlbumBar;
- (void)applyViewerAppearance;
- (NSInteger)effectiveViewerBackground;
@property (nonatomic, strong) UIVisualEffectView *albumBar;
@property (nonatomic, strong) UIScrollView *albumScroll;
@property (nonatomic, strong) UIBarButtonItem *favItem;
@property (nonatomic, strong, nullable) CADisplayLink *playerLink;
@property (nonatomic, copy, nullable) NSString *playerIconState;
@property (nonatomic, assign) NSInteger chromeState; // 0 controls, 1 bottom filename, 2 no UI (v2.23)
@property (nonatomic, assign) BOOL videoFullscreenChrome; // v2.79
@property (nonatomic, assign) BOOL videoPlayerBarHiddenByTap; // v3.68
- (BOOL)chromeHidden;
@property (nonatomic, assign) BOOL albumBarVisible;
@property (nonatomic, strong) UIPanGestureRecognizer *dismissPan;
@property (nonatomic, strong) UIPanGestureRecognizer *preDeletePan; // v4.69
@property (nonatomic) BOOL dismissing;
@property (nonatomic, strong) UIVisualEffectView *deleteHint;
@property (nonatomic, strong) UILabel *deleteHintLabel;
@property (nonatomic, strong) UIView *deleteButtonGlass;
@property (nonatomic, strong) CAShapeLayer *deleteRingLayer;
@property (nonatomic) NSUInteger deleteButtonToken;
@property (nonatomic, strong) UIButton *cancelPendingButton; // v4.67
@property (nonatomic, strong) UIView *pendingTopGradient;
@property (nonatomic, strong) UIVisualEffectView *pendingTrashGlass; // v4.72
@property (nonatomic, strong) UILabel *pendingTrashBadge; // v4.72
// v2.6 video player bar + options menu
@property (nonatomic, strong) UIView *playerWrap;
@property (nonatomic, strong) UIVisualEffectView *playerBar;
@property (nonatomic, strong) UIButton *playBtn;
@property (nonatomic, strong) UIButton *backBtn;
@property (nonatomic, strong) UIButton *fwdBtn;
@property (nonatomic, strong) UIButton *muteBtn;
@property (nonatomic, strong) UIButton *playerMoreBtn;
@property (nonatomic, strong) UISlider *progressSlider;
@property (nonatomic, strong) UIView *thumbStrip;
@property (nonatomic, strong) UIView *thumbPlayhead;
@property (nonatomic, strong) UILabel *curTimeLabel;
@property (nonatomic, strong) UILabel *remTimeLabel;
@property (nonatomic, strong, nullable) AVPlayer *observedPlayer;
@property (nonatomic, strong, nullable) id timeObserver;
@property (nonatomic, assign) BOOL scrubbing;
@property (nonatomic, assign) CGFloat scrubFraction;
@property (nonatomic, assign) double scrubTime;      // frame-quantised
@property (nonatomic, assign) BOOL scrubWasPlaying;
@property (nonatomic, assign) BOOL scrubSeekInFlight;
@property (nonatomic, assign) double scrubSeekPending; // <0 = none
@property (nonatomic, assign) BOOL chromeAnimating;
@property (nonatomic, assign) CGFloat pinchCloseStartZoom;
@property (nonatomic, assign) NSTimeInterval hideControlsAt;
@property (nonatomic, assign) BOOL viewerAppearedOnce;
@property (nonatomic, assign) BOOL viewerMuted;
@property (nonatomic, assign) BOOL pendingPlayIntent;
@property (nonatomic, copy, nullable) NSString *thumbItemID;
@property (nonatomic, strong) UIBarButtonItem *moreItem;
@property (nonatomic, copy, nullable) NSString *playerMenuSignature;
@property (nonatomic, strong, nullable) UIViewPropertyAnimator *dismissAnimator;
@property (nonatomic, assign) CGFloat dismissBaseTX;
@property (nonatomic, assign) CGFloat dismissBaseTY;
@property (nonatomic, assign) CGFloat dismissBaseScale;
@property (nonatomic, assign) BOOL deleteAnimating; // v3.26
@property (nonatomic, assign) BOOL suppressDeleteAnim; // v3.26 fly-out path
@property (nonatomic) NSInteger browseDir; // v4.70 -1 left neighbour (default), +1 right
@property (nonatomic) NSInteger settledIndex; // v4.70
@property (nonatomic, weak, nullable) LAViewerCell *dragCell; // v4.70
@property (nonatomic, assign) CGFloat pendingDragAngle; // v4.73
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
        _browseDir = -1; // v4.70 default: left image comes in
        _settledIndex = _index;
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
- (BOOL)chromeHidden { return self.chromeState != 0; }
// v4.62: effective backdrop style. An explicitly chosen
// white/black/follow keeps its meaning in both appearances;
// a never-set la_viewer_bg (the old white default) follows
// the global appearance instead, so turning dark mode on
// does not leave a white viewer. Light mode: follow resolves
// to white, pixel-identical to the old default.
- (NSInteger)effectiveViewerBackground {
    NSString *gid = [LAStore sharedStore].resolvedGroupID;
    NSUserDefaults *suite = gid.length
        ? [[NSUserDefaults alloc] initWithSuiteName:gid] : nil;
    if (suite && ![suite objectForKey:@"la_viewer_bg"]) return 2;
    if (!suite &&
        ![[NSUserDefaults standardUserDefaults]
            objectForKey:@"la_viewer_bg"]) return 2;
    return [LAAppSettings sharedSettings].viewerBackground;
}
- (UIColor *)backdropColor {
    // v2.18 benchmark logic: background does not change between
    // controls and immersive states (white stays white); only
    // chrome + status bar fade and media scales to full width.
    switch ([self effectiveViewerBackground]) {
        case 1: return [UIColor blackColor];
        case 2: return [UIColor systemBackgroundColor];
        default: return [UIColor whiteColor];
    }
}
// Foreground follows the backdrop, not the appearance --
// except the ambient mask, which covers the backdrop and
// follows the global appearance (v4.62: it used to pin light,
// so dark mode still got a light mask + dark chrome).
// Unspecified inherits the window override = global style.
- (void)applyViewerAppearance {
    // v5.39: only write on change -- a same-value override
    // write still re-invalidates trait tokens, and this runs
    // on paging/open paths that can land inside a CA commit.
    UIUserInterfaceStyle want;
    if ([LAAppSettings sharedSettings].viewerAmbientMask)
        want = UIUserInterfaceStyleUnspecified;
    else switch ([self effectiveViewerBackground]) {
        case 1: want = UIUserInterfaceStyleDark; break;
        case 2: want = UIUserInterfaceStyleUnspecified; break;
        default: want = UIUserInterfaceStyleLight; break;
    }
    if (self.overrideUserInterfaceStyle != want)
        self.overrideUserInterfaceStyle = want;
}
// v4.35: refresh the editor-style mask for the current item.
// Source is the cell poster (image / video poster / Live still /
// GIF frame all land in imageView) or the memory thumbnail;
// drawn down to 32px off-main exactly like LAEditor loadAmbient.
- (void)setAmbientFromImage:(UIImage *)src itemID:(NSString *)iid {
    if (!src || !iid) return;
    self.ambientItemID = iid;
    // v4.36: synchronous 32px render on the main thread (tiny
    // enough to be sub-millisecond) so the mask is already on
    // screen at the opening instant -- the old async hop plus
    // post-landing fade showed plain backdrop first.
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(32, 32), NO, 1);
    [src drawInRect:CGRectMake(0, 0, 32, 32)];
    UIImage *tiny = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    self.ambientView.image = tiny;
    self.ambientWrap.alpha = 1;
    [self.ambientWrap layoutIfNeeded];
    [self.ambientWrap.layer displayIfNeeded];
}
// v4.36: transition hands over the grid thumbnail before the
// fly-in first frame, covering system/external items whose
// poster has not loaded into the cell yet.
- (void)prepareAmbientMaskWithImage:(UIImage *)image {
    if (![LAAppSettings sharedSettings].viewerAmbientMask) return;
    (void)self.view; // force viewDidLoad: ambient views exist
    self.ambientWrap.hidden = NO;
    self.ambientWrap.alpha = 1;
    NSDictionary *item = self.currentItem;
    UIImage *src = image ?: [self currentCell].imageView.image
        ?: [[LAStore sharedStore] cachedThumbnailForItem:item]
        ?: [[LAStore sharedStore] thumbnailForItem:item];
    if (src) [self setAmbientFromImage:src itemID:item[@"id"]];
    [self.view layoutIfNeeded];
    [self.ambientWrap.layer displayIfNeeded];
    [CATransaction flush];
}
- (void)updateAmbientMask {
    BOOL on = [LAAppSettings sharedSettings].viewerAmbientMask;
    self.ambientWrap.hidden = !on;
    if (!on) { self.ambientItemID = nil; return; }
    NSDictionary *item = self.currentItem;
    NSString *iid = item[@"id"];
    if (!iid) return;
    if ([iid isEqualToString:self.ambientItemID] &&
        self.ambientView.image) return;
    UIImage *src = [self currentCell].imageView.image
        ?: [[LAStore sharedStore] cachedThumbnailForItem:item]
        ?: [[LAStore sharedStore] thumbnailForItem:item];
    if (src) { [self setAmbientFromImage:src itemID:iid]; return; }
    // Poster not loaded yet (system/external async): retry once.
    if ([iid isEqualToString:self.ambientRetryID]) return;
    self.ambientRetryID = iid;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (![weakSelf.currentItem[@"id"] isEqualToString:iid]) return;
        if ([iid isEqualToString:weakSelf.ambientItemID] &&
            weakSelf.ambientView.image) return;
        UIImage *retry = [weakSelf currentCell].imageView.image
            ?: [[LAStore sharedStore]
                   cachedThumbnailForItem:weakSelf.currentItem]
            ?: [[LAStore sharedStore]
                   thumbnailForItem:weakSelf.currentItem];
        if (retry) [weakSelf setAmbientFromImage:retry itemID:iid];
    });
}
- (NSArray<UIView *> *)chromeViews {
    return @[self.topBar, self.bottomBar, self.filmStrip,
             self.videoBadge, self.albumBadge, self.playerWrap];
}
// Chrome-free area between the filename block and the bottom
// stack (player bar / filmstrip / bottom bar). Long media fit
// inside it while controls show; immersive returns full bounds.
// The scrub time-label row is excluded so the media does not
// jump when it appears mid-scrub.
// Per-item: a neighbour page must already sit at its own
// chrome-avoid size while paging in, not resize when it becomes
// current and the player bar appears/disappears (v2.12).
// Safe-area/bounds fall back to the window/screen so the rect
// is already correct before the viewer enters the window
// (fly-in target, first layout) instead of shrinking on landing.
- (CGRect)chromeAvailRectForItem:(NSDictionary *)item {
    CGRect b = self.view.bounds;
    if (b.size.width <= 0 || b.size.height <= 0)
        b = [UIScreen mainScreen].bounds;
    BOOL longFit = ![item[@"kind"] isEqualToString:@"video"] &&
        [LAAppSettings sharedSettings].longImageFitDisplayArea;
    // v4.63: long-image display area stays put even when the
    // chrome hides (immersive / tap-hide), so the picture
    // does not jump; everything else expands as before.
    if (self.chromeHidden && !longFit) return b;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    if (safe.top <= 0 && safe.bottom <= 0) {
        UIWindow *win = self.view.window;
        if (!win) {
            for (UIWindow *w in [UIApplication sharedApplication].windows)
                if (w.isKeyWindow) { win = w; break; }
        }
        if (win) safe = win.safeAreaInsets;
    }
    // Bottom anchor (v2.19, screenshot-measured): media bottom
    // sits 11pt above the top of the bottom stack (filmstrip if
    // shown, else player bar for video, else bottom bar) and
    // grows upward to the very top of the screen; only
    // super-long media shrink to fit that span in full.
    CGFloat bottomY = b.size.height - safe.bottom - 50;
    CGFloat filmSide = [LAAppSettings sharedSettings].filmstripItemSide;
    CGFloat filmH = [LAAppSettings sharedSettings].showFilmstrip
        ? filmSide + 12 : 0;
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    CGFloat playerH = isVideo ? [self playerBarHeightForItem:item] : 0;
    CGFloat stackTop;
    if (filmH > 0)
        stackTop = bottomY - (isVideo ? playerH + 16 : 0) - filmH - 8;
    else if (isVideo)
        stackTop = bottomY - 8 - playerH;
    else
        stackTop = bottomY;
    CGFloat anchorY = stackTop - 11;
    if (anchorY < 120) return b; // degenerate: do not shrink
    if (longFit) {
        // Display area: below the Dynamic Island (safe-area
        // top) to above the bottom stack. Landscape safe.top
        // is ~0 and the bar stack still bounds the bottom.
        CGFloat top = safe.top;
        if (anchorY - top < 120) return b;
        return CGRectMake(0, top, b.size.width, anchorY - top);
    }
    return CGRectMake(0, 0, b.size.width, anchorY);
}
- (CGRect)chromeAvailRect {
    return [self chromeAvailRectForItem:self.currentItem];
}
- (void)applyMediaFit {
    for (UICollectionViewCell *cell in self.collection.visibleCells)
        if ([cell isKindOfClass:[LAViewerCell class]]) {
            LAViewerCell *c = (LAViewerCell *)cell;
            [c applyChromeFitAvailRect:[self chromeAvailRectForItem:c.item]];
        }
}
// Where the current media actually sits on screen (fly transition
// target / dismiss start), honouring the chrome-avoid shrink.
- (CGRect)currentMediaDisplayRect {
    CGRect b = self.view.bounds;
    if (b.size.width <= 0) b = [UIScreen mainScreen].bounds;
    NSDictionary *item = self.currentItem;
    double mw = [item[@"width"] doubleValue];
    double mh = [item[@"height"] doubleValue];
    if (mw <= 0 || mh <= 0) return b;
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    CGRect r = LAMediaFitRect(b, [self chromeAvailRect], mw, mh, isVideo);
    // v3.23: the flyer must land on the cell's ACTUAL display
    // rect (applyFillModeAnimated), not the shrunk fit rect.
    // Super-long media shrink in mediaRect (432pt wide, side
    // blanks) then width-fill zoom to 440pt on landing: the
    // open showed white margins, then jumped to full width.
    // Mirror the fill formulas so flight ends exactly where
    // the cell sits -- no intermediate blank, no jump. Same
    // for height-fill video (full height, sides cropped).
    CGFloat W = b.size.width, H = b.size.height;
    NSInteger fillMode = LADefaultFillModeForItem(item); // v4.45
    if (fillMode == 1) { // 上下铺满
        CGFloat scale = H / r.size.height;
        CGFloat w = r.size.width * scale;
        return CGRectMake((W - w) / 2, 0, w, H);
    }
    if (LALongImageFitActive([self chromeAvailRect], mw, mh, isVideo))
        return r; // v4.63: flyer lands on the fitted rect
    CGFloat scale = W / r.size.width; // 左右铺满
    CGFloat h = r.size.height * scale;
    CGFloat offsetY;
    if (mh / mw >= 16.0 / 9.0) offsetY = 0;
    else if (!isVideo) offsetY = (h - H) / 2;
    else {
        NSInteger place = [LAAppSettings sharedSettings].shortVideoPlacement;
        offsetY = place == 2 ? 0
                : place == 1 ? h / 2 - H * 0.42
                             : (h - H) / 2;
    }
    return CGRectMake(0, -offsetY, W, h);
}
- (void)setContentHiddenForTransition:(BOOL)hidden {
    // Chrome (filename/size + bottom controls) is visible from
    // the first transition frame; only the paging collection
    // waits for the flyer to land (v2.8 delay fix).
    self.collection.alpha = hidden ? 0 : 1;
    // v4.36: mask is pre-rendered and visible from the first
    // transition frame, behind the flyer -- no landing fade.
    if ([LAAppSettings sharedSettings].viewerAmbientMask) {
        self.ambientWrap.hidden = NO;
        self.ambientWrap.alpha = 1;
    }
    for (UIView *v in [self chromeViews]) v.alpha = self.chromeHidden ? 0 : 1;
    self.immersiveInfo.alpha = hidden ? 0 : [self immersiveInfoAlpha];
    self.albumBar.alpha = (!hidden && !self.chromeHidden && self.albumBarVisible) ? 1 : 0;
}
- (void)fadeChromeForDismiss:(void (^)(void))completion {
    LAAnimateSpring(0.2, 0.92, 0, ^{
        for (UIView *v in [self chromeViews]) v.alpha = 0;
        self.immersiveInfo.alpha = 0;
        self.albumBar.alpha = 0;
    }, ^(BOOL done) { if (completion) completion(); });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    // v4.70: pending-delete media are skipped while browsing.
    // Filter them out of the paging list entirely (so they
    // never even peek in during a swipe), except the item
    // opened from the grid, which stays so it can be
    // un-marked; settlePage drops it once left behind.
    if ([LAAppSettings sharedSettings].swipePreDelete &&
        self.items.count > 1) {
        NSDictionary *start = self.currentItem;
        NSMutableArray *kept = [NSMutableArray array];
        for (NSDictionary *it in self.items)
            if (it == start || ![self itemPendingDelete:it])
                [kept addObject:it];
        if (kept.count && kept.count != self.items.count) {
            self.items = kept;
            self.index = [kept indexOfObject:start];
            if (self.index == NSNotFound) self.index = 0;
            self.settledIndex = self.index;
        }
    }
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
    // v4.35: editor-identical backdrop mask (ambient tiny image
    // aspect-fill + system thin material wash (trait-following
    // since v4.62; light trait renders the old light material), LAEditor
    // v4.10), under the paging collection; switch-gated, all
    // media kinds (image/video/Live/GIF) share this path.
    self.ambientWrap = [[UIView alloc] initWithFrame:self.view.bounds];
    self.ambientWrap.userInteractionEnabled = NO;
    self.ambientWrap.hidden =
        ![LAAppSettings sharedSettings].viewerAmbientMask;
    self.ambientView = [[UIImageView alloc] init];
    self.ambientView.contentMode = UIViewContentModeScaleAspectFill;
    self.ambientView.clipsToBounds = YES;
    [self.ambientWrap addSubview:self.ambientView];
    self.ambientWash = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
    self.ambientWash.userInteractionEnabled = NO;
    [self.ambientWrap addSubview:self.ambientWash];
    [self.view addSubview:self.ambientWrap];
    [self.view addSubview:self.collection];
    [self updateAmbientMask]; // v4.36 rendered before first frame

    [self buildTopBar];
    [self buildBadges];
    [self buildAlbumBar];
    [self buildFilmStrip];
    [self buildBottomBar];
    [self buildPlayerBar];
    [self refreshChromeLight]; // heavy chrome deferred (v2.19)

    // Swipe-down to dismiss (4.5.2). Delegate gates it to 1x zoom
    // and downward-dominant movement; paging/zoom win otherwise.
    self.dismissPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissPanned:)];
    self.dismissPan.delegate = self;
    self.dismissPan.maximumNumberOfTouches = 1;
    [self.view addGestureRecognizer:self.dismissPan];
    // v4.69: pre-delete gets its own pan so paging can be made
    // to wait for its direction decision ONLY while the switch
    // is on (disabled recognizer = instant failure, so paging
    // is untouched when off). Root cause of neighbour running
    // in: dismissPan recognised simultaneously with the paging
    // pan, so a slight diagonal up-swipe paged instead of
    // dragging the media.
    self.preDeletePan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissPanned:)];
    self.preDeletePan.delegate = self;
    self.preDeletePan.maximumNumberOfTouches = 1;
    self.preDeletePan.enabled = NO;
    [self.view addGestureRecognizer:self.preDeletePan];
    [self.collection.panGestureRecognizer
        requireGestureRecognizerToFail:self.preDeletePan];
    UIPinchGestureRecognizer *pinchClose = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(pinchCloseChanged:)];
    pinchClose.delegate = self;
    [self.view addGestureRecognizer:pinchClose];

    // Swipe-up delete hint capsule (top centre, v2.3).
    self.deleteHint = LAGlassView(18, NO);
    self.deleteHint.alpha = 0;
    self.deleteHint.hidden = YES;
    self.deleteHintLabel = [[UILabel alloc] init];
    self.deleteHintLabel.text = @"上滑删除";
    self.deleteHintLabel.font = [UIFont systemFontOfSize:14
                                                  weight:UIFontWeightSemibold];
    self.deleteHintLabel.textColor = [UIColor systemRedColor];
    self.deleteHintLabel.textAlignment = NSTextAlignmentCenter;
    [self.deleteHint.contentView addSubview:self.deleteHintLabel];
    [self.view addSubview:self.deleteHint];

    // Swipe-up delete indicator (v2.67, benchmark): media
    // stays fixed; a dark trash circle rises from below the
    // media and grows (~30->56pt) while a progress ring
    // fills with the swipe. Release past the threshold pops
    // the delete confirmation; short of it, nothing happens.
    self.deleteButtonGlass = [[UIView alloc] initWithFrame:
        CGRectMake(0, 0, 56, 56)];
    // Dark disc on light backdrop; lighter disc on dark so
    // it does not vanish into a black/follow-dark backdrop.
    // White trash glyph + ring stay (they sit on the disc).
    self.deleteButtonGlass.backgroundColor = LADynamicColor(
        [UIColor colorWithWhite:0.12 alpha:0.82],
        [UIColor colorWithWhite:0.30 alpha:0.92]);
    self.deleteButtonGlass.layer.cornerRadius = 28;
    self.deleteButtonGlass.layer.cornerCurve = kCACornerCurveContinuous;
    self.deleteButtonGlass.userInteractionEnabled = NO;
    self.deleteButtonGlass.hidden = YES;
    UIImageView *trashIcon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"trash"
            withConfiguration:[UIImageSymbolConfiguration
                configurationWithPointSize:22
                                    weight:UIImageSymbolWeightMedium]]];
    trashIcon.tintColor = [UIColor whiteColor];
    trashIcon.contentMode = UIViewContentModeCenter;
    trashIcon.frame = self.deleteButtonGlass.bounds;
    trashIcon.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.deleteButtonGlass addSubview:trashIcon];
    CAShapeLayer *ringBg = [CAShapeLayer layer];
    ringBg.frame = self.deleteButtonGlass.bounds;
    ringBg.path = [UIBezierPath bezierPathWithArcCenter:
        CGPointMake(28, 28) radius:25.5
        startAngle:-M_PI_2 endAngle:M_PI * 1.5 clockwise:YES].CGPath;
    ringBg.fillColor = [UIColor clearColor].CGColor;
    ringBg.strokeColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor;
    ringBg.lineWidth = 3;
    [self.deleteButtonGlass.layer addSublayer:ringBg];
    self.deleteRingLayer = [CAShapeLayer layer];
    self.deleteRingLayer.frame = self.deleteButtonGlass.bounds;
    self.deleteRingLayer.path = ringBg.path;
    self.deleteRingLayer.fillColor = [UIColor clearColor].CGColor;
    self.deleteRingLayer.strokeColor = [UIColor systemPinkColor].CGColor;
    self.deleteRingLayer.lineWidth = 3;
    self.deleteRingLayer.lineCap = kCALineCapRound;
    self.deleteRingLayer.strokeEnd = 0;
    [self.deleteButtonGlass.layer addSublayer:self.deleteRingLayer];
    [self.view addSubview:self.deleteButtonGlass];
    // v4.67 待删: red top gradient + green 取消待删 capsule
    // (fig2 measured 80x34pt, media top centre +8).
    self.pendingTopGradient = [[UIView alloc] init];
    CAGradientLayer *pg = [CAGradientLayer layer];
    pg.colors = @[(id)[[UIColor systemRedColor]
                        colorWithAlphaComponent:0.45].CGColor,
                  (id)[UIColor clearColor].CGColor];
    [self.pendingTopGradient.layer addSublayer:pg];
    self.pendingTopGradient.userInteractionEnabled = NO;
    self.pendingTopGradient.hidden = YES;
    [self.view addSubview:self.pendingTopGradient];
    self.cancelPendingButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.cancelPendingButton setTitle:@"取消待删"
        forState:UIControlStateNormal];
    [self.cancelPendingButton setTitleColor:[UIColor whiteColor]
        forState:UIControlStateNormal];
    self.cancelPendingButton.titleLabel.font =
        [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.cancelPendingButton.backgroundColor =
        [UIColor colorWithRed:0.35 green:0.75 blue:0.10 alpha:1];
    self.cancelPendingButton.layer.cornerRadius = 17;
    self.cancelPendingButton.layer.cornerCurve = kCACornerCurveContinuous;
    self.cancelPendingButton.hidden = YES;
    [self.cancelPendingButton addTarget:self
        action:@selector(cancelPendingTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.cancelPendingButton];
    // v4.72: top-right trash (benchmark), same 50pt glass
    // circle + red count badge as the grid bottom-right
    // delete button. Display only -- no tap action.
    self.pendingTrashGlass = [self glassCircle:@"trash"
                                        action:nil diameter:50];
    self.pendingTrashGlass.userInteractionEnabled = NO;
    self.pendingTrashGlass.hidden = YES;
    [self.view addSubview:self.pendingTrashGlass];
    self.pendingTrashBadge = [[UILabel alloc] init];
    self.pendingTrashBadge.backgroundColor = [UIColor systemRedColor];
    self.pendingTrashBadge.textColor = [UIColor whiteColor];
    self.pendingTrashBadge.font = [UIFont systemFontOfSize:11
        weight:UIFontWeightBold];
    self.pendingTrashBadge.textAlignment = NSTextAlignmentCenter;
    self.pendingTrashBadge.layer.cornerRadius = 9;
    self.pendingTrashBadge.layer.cornerCurve = kCACornerCurveContinuous;
    self.pendingTrashBadge.clipsToBounds = YES;
    self.pendingTrashBadge.userInteractionEnabled = NO;
    self.pendingTrashBadge.hidden = YES;
    [self.view addSubview:self.pendingTrashBadge];
}

#pragma mark Swipe-down dismiss (4.5.2)

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != self.dismissPan && gesture != self.preDeletePan)
        return YES;
    if (self.collection.hidden) return NO; // v4.76 fly/entrance running
    LAViewerCell *cell = [self currentCell];
    if ([cell pinchReleaseGuardActive]) return NO; // v4.43 remaining finger
    CGPoint v = [(UIPanGestureRecognizer *)gesture velocityInView:self.view];
    BOOL vertical = fabs(v.y) > fabs(v.x) * 1.3; // else paging wins
    // v2.71: swipe-up within 45 degrees of vertical (either
    // side) is delete, never paging: |x| <= |y| while moving up.
    BOOL upWithin45 = v.y < 0 && fabs(v.x) <= fabs(v.y);
    if (upWithin45) vertical = YES;
    // v5.01 pre-delete angle tightened (user: too easy to
    // trigger, it is the angle; user-specified 30 degrees):
    // only up swipes within 30 degrees of vertical begin
    // pre-delete -- |vy| > |vx| / tan(30deg) = 1.732|vx|
    // (was 0.6, ~59 degrees, so diagonal up-swipes meant for
    // paging also triggered). More diagonal swipes now fail
    // here and page normally. This overrides the wider
    // vertical/upWithin45 gates above for this recognizer
    // only; dismiss/delete pan is unchanged.
    if (gesture == self.preDeletePan && v.y < 0)
        vertical = fabs(v.y) > fabs(v.x) * 1.732;
    NSInteger videoMode = cell ? [cell videoPanMode] : -1;
    if (videoMode >= 0) {
        // v2.61 video gestures. Enlarged past fill: single
        // finger drags the position in every direction,
        // swipe down included -- never dismiss.
        if (videoMode == 1) return NO;
        if (!vertical) return NO;
        if (v.y > 0) // fill or shrunk, starts downward: close
            return [LAAppSettings sharedSettings].swipeDownDismiss;
        // Shrunk and starts any other direction: drag moves
        // for the whole gesture (hold, then down = still
        // moving, because this recognizer never begins).
        if (videoMode == 2) return NO;
        if (self.readOnly &&
            ![LAAppSettings sharedSettings].swipePreDelete) return NO;
        return v.y < 0; // fill mode swipe-up delete (v2.3)
    }
    if (cell && cell.zoomScale > 1.01) return NO; // zoomed: pan the image
    if (!vertical) return NO;
    if (v.y > 0) return [LAAppSettings sharedSettings].swipeDownDismiss;
    if (self.readOnly &&
        ![LAAppSettings sharedSettings].swipePreDelete)
        return NO; // external: no delete, no fake hint
    return v.y < 0; // swipe-up delete (v2.3)
}

// v2.68: in 上下铺满 the cell pan is enabled for horizontal
// reveal; the vertical dismiss/delete pan must still begin
// alongside it (cell Y is clamped, so no visual fight, and
// dismissPanned disables the cell pan once it owns the
// finger). Horizontal swipes never begin dismissPan
// (shouldBegin gates vertical), so paging is unaffected.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)other {
    // v4.69: never simultaneous with paging -- that was the
    // neighbour-running-in bug. Cell pan may still join.
    if (other == self.collection.panGestureRecognizer) return NO;
    return gesture == self.dismissPan || gesture == self.preDeletePan;
}
- (void)pinchCloseChanged:(UIPinchGestureRecognizer *)pinch {
    if (![LAAppSettings sharedSettings].pinchClose) return;
    LAViewerCell *cell = [self currentCell];
    if (pinch.state == UIGestureRecognizerStateBegan)
        self.pinchCloseStartZoom = cell ? cell.zoomScale : 1.0;
    // Pinch-in first shrinks the media (v2.9, stays where left);
    // pinch-close only engages on a fresh pinch that starts
    // already at the 0.3x floor, so the two never fight.
    if (self.pinchCloseStartZoom > 0.31) return;
    if (pinch.state == UIGestureRecognizerStateChanged) {
        // Rubber-band resistance instead of a hard 0.6 clamp:
        // the further past, the less it follows, never frozen.
        CGFloat h = MAX(1, self.view.bounds.size.height);
        CGFloat shrink = MAX(0, (1.0 - pinch.scale)) * h;
        CGFloat scale = 1.0 - LARubberband(shrink, h) / h;
        // v4.78: current cell only -- scaling the collection
        // pulled neighbour edges in stuck to this media.
        self.dragCell = cell;
        cell.transform = CGAffineTransformMakeScale(scale, scale);
        cell.layer.cornerRadius = 24 * (1 - scale);
        cell.layer.cornerCurve = kCACornerCurveContinuous;
        cell.clipsToBounds = YES;
        self.collection.clipsToBounds = YES;
    } else if (pinch.state == UIGestureRecognizerStateEnded ||
               pinch.state == UIGestureRecognizerStateCancelled ||
               pinch.state == UIGestureRecognizerStateFailed) {
        // Decision by momentum projection using pinch velocity.
        CGFloat projected = LAProjectedValue(pinch.scale, pinch.velocity);
        if (projected < 0.72 &&
            pinch.state == UIGestureRecognizerStateEnded) {
            self.dismissing = YES;
            [self pauseAllCells];
            [self dismissViewControllerAnimated:YES completion:nil];
        } else {
            CGFloat vel = pinch.velocity /
                MAX(0.05, fabs(1.0 - pinch.scale));
            LAViewerCell *pinchCell = self.dragCell;
            self.dismissAnimator = LAAnimateSpringVelocity(0.35, 0.86,
                CGVectorMake(vel, vel), ^{
                pinchCell.transform = CGAffineTransformIdentity;
                pinchCell.layer.cornerRadius = 0;
                self.collection.transform = CGAffineTransformIdentity;
                self.collection.layer.cornerRadius = 0;
            }, nil);
        }
    }
}
// v4.73: neighbour that will land after pre-delete, by the
// v4.70 direction logic (default left, follows last swipe).
- (NSInteger)pendingNeighbourIndex {
    if (self.items.count <= 1) return NSNotFound;
    if (self.browseDir > 0)
        return self.index + 1 < (NSInteger)self.items.count
            ? self.index + 1 : self.index - 1;
    return self.index > 0 ? self.index - 1 : self.index + 1;
}
- (void)dismissPanned:(UIPanGestureRecognizer *)pan {
    CGPoint t = [pan translationInView:self.view];
    if (pan.state == UIGestureRecognizerStateBegan) {
        // Dismiss/delete owns this finger: the cell scroll
        // pan must not also drag the media (fill/shrunk video
        // has pan enabled at off-1x scales, v2.61).
        [[self currentCell] setScrollPanEnabled:NO];
        self.collection.scrollEnabled = NO;
        // v4.69: pin the page -- neighbour must not run in.
        [self.collection setContentOffset:
            CGPointMake(self.index * self.view.bounds.size.width, 0)
                                 animated:NO];
        // Re-grab mid-rebound: capture presentation transform and
        // continue from the visible offset/scale, no jump.
        self.dismissBaseTX = 0; self.dismissBaseTY = 0;
        self.dismissBaseScale = 1.0;
        if (self.dismissAnimator &&
            self.dismissAnimator.state == UIViewAnimatingStateActive) {
            NSMutableArray *views = [NSMutableArray arrayWithObject:self.collection];
            if (self.dragCell) [views addObject:self.dragCell]; // v4.70
            [views addObjectsFromArray:[self chromeViews]];
            LACapturePresentation(self.dismissAnimator, views);
            self.dismissAnimator = nil;
            CGAffineTransform ct = self.dragCell
                ? self.dragCell.transform
                : self.collection.transform; // v4.77
            self.dismissBaseTX = ct.tx;
            self.dismissBaseTY = ct.ty;
            self.dismissBaseScale = ct.a > 0 ? ct.a : 1.0;
        }
    }
    CGFloat dy = self.dismissBaseTY + t.y; // down = dismiss, up = delete
    CGFloat dx = self.dismissBaseTX + t.x * 0.4;
    CGFloat progress = MIN(fabs(dy) / 150.0, 1.0);
    if (pan.state == UIGestureRecognizerStateChanged && dy < 0 &&
        [LAAppSettings sharedSettings].swipePreDelete) {
        // v4.68 interactive pre-delete drag (frame-measured):
        // media follows the finger 1:1 (measured: centre rises
        // ~120pt, bbox 437->~290pt incl. ~8 degree clockwise
        // rotation => scale ~0.60; held far up scale floors
        // ~0.34, bbox ~150pt), red top gradient full by ~90pt.
        // Release past the short 18pt threshold marks pending.
        [self.collection setContentOffset:
            CGPointMake(self.index * self.view.bounds.size.width, 0)
                                 animated:NO]; // v4.69 page pinned
        CGFloat p = MIN(1.0, fabs(dy) / 200.0);
        CGFloat scale = 1.0 - 0.70 * p; // v4.69 benchmark floor 0.30
        // v4.82 damping (user-specified): media displacement is
        // 3/4 of finger displacement, not 1:1. Scale/rotation/
        // gradient progress still follow raw dy; fly-in starts
        // from this damped pose, so no jump on release.
        CGAffineTransform tr = CGAffineTransformMakeTranslation(
            self.dismissBaseTX + t.x * 0.75,
            self.dismissBaseTY + t.y * 0.75);
        tr = CGAffineTransformRotate(tr, 0.20 * p); // ~11.5deg
        tr = CGAffineTransformScale(tr, scale, scale);
        // v4.70 ROOT CAUSE of the runaway: the transform was on
        // self.collection, i.e. the whole paging strip, so every
        // neighbour cell rotated/shrank/slid in together (video:
        // several media flying at once). Transform ONLY the
        // current cell; neighbours stay parked off-screen and
        // the collection clips to the screen.
        LAViewerCell *cell = [self currentCell];
        self.dragCell = cell;
        cell.transform = tr;
        cell.layer.cornerRadius = 14 * p;
        cell.layer.cornerCurve = kCACornerCurveContinuous;
        cell.clipsToBounds = YES;
        self.collection.clipsToBounds = YES;
        self.deleteButtonGlass.hidden = YES;
        self.pendingTopGradient.frame =
            CGRectMake(0, 0, self.view.bounds.size.width, 90);
        for (CALayer *l in self.pendingTopGradient.layer.sublayers)
            l.frame = self.pendingTopGradient.bounds;
        self.pendingTopGradient.hidden = NO;
        self.pendingTopGradient.alpha = MIN(1.0, p * 2.5);
        [self.view bringSubviewToFront:self.pendingTopGradient];
        self.cancelPendingButton.hidden = YES;
        self.pendingDragAngle = 0.20 * p; // v4.73
        return;
    }
    if (pan.state == UIGestureRecognizerStateChanged && dy < 0 &&
        (!self.readOnly ||
         [LAAppSettings sharedSettings].swipePreDelete)) {
        // v2.67 swipe-up delete: media fixed, no chrome/bg
        // change; only the trash circle rises, grows and its
        // ring fills toward the threshold (18pt since v2.71).
        CGFloat p = MIN(1.0, fabs(dy) / 18.0);
        CGFloat h = self.view.bounds.size.height;
        self.deleteButtonGlass.hidden = NO;
        self.deleteButtonGlass.center = CGPointMake(
            self.view.bounds.size.width / 2,
            h * (0.68 - 0.16 * p));
        CGFloat scale = 0.54 + 0.46 * p;
        self.deleteButtonGlass.transform =
            CGAffineTransformMakeScale(scale, scale);
        self.deleteButtonGlass.alpha = MIN(1.0, p * 3.0);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.deleteRingLayer.strokeEnd = p;
        self.deleteRingLayer.strokeColor = (p >= 1.0
            ? [UIColor systemBlueColor]
            : [UIColor systemPinkColor]).CGColor;
        [CATransaction commit];
        return;
    }
    if (pan.state == UIGestureRecognizerStateChanged) {
        self.deleteButtonGlass.hidden = YES;
        CGFloat scale = self.dismissBaseScale * (1.0 - 0.22 * progress);
        scale = MAX(0.6, MIN(1.0, scale));
        CGAffineTransform transform =
            CGAffineTransformScale(CGAffineTransformMakeTranslation(dx, dy),
                                   scale, scale);
        // v4.77: pull-down transforms ONLY the current cell,
        // same mechanism as swipe-up pre-delete. Transforming
        // self.collection dragged the whole paging strip, so
        // neighbour media stuck to the current one and peeked
        // in while pulling down (benchmark: only this media
        // moves). Page pinned, collection clips.
        [self.collection setContentOffset:
            CGPointMake(self.index * self.view.bounds.size.width, 0)
                                 animated:NO];
        LAViewerCell *cell = [self currentCell];
        self.dragCell = cell;
        cell.transform = transform;
        cell.layer.cornerRadius = 20 * progress;
        cell.layer.cornerCurve = kCACornerCurveContinuous;
        cell.clipsToBounds = YES;
        self.collection.transform = CGAffineTransformIdentity;
        self.collection.layer.cornerRadius = 0;
        self.collection.clipsToBounds = YES;
        CGFloat baseWhite = self.chromeHidden ? 0
            : (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? 0 : 1);
        self.view.backgroundColor =
            [UIColor colorWithWhite:baseWhite alpha:1.0 - 0.75 * progress];
        self.ambientWrap.alpha = 1.0 - 0.75 * progress; // v4.35
        CGFloat chrome = (self.chromeHidden ? 0 : 1.0) * MAX(0, 1.0 - progress * 2.8);
        for (UIView *v in [self chromeViews]) v.alpha = chrome;
        self.albumBar.alpha = self.albumBarVisible ? chrome : 0;
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
        [[self currentCell] restoreScrollPanEnabled];
        self.collection.scrollEnabled = YES;
        CGPoint v = [pan velocityInView:self.view];
        CGFloat vy = v.y;
        BOOL needsConfirm =
            [LAAppSettings sharedSettings].swipeDeleteNeedsConfirm;
        // Snap decision from momentum projection: a fast light
        // flick dismisses/deletes even from a short drag; a slow
        // drag past the line with reverse velocity springs back.
        CGFloat projected = LAProjectedValue(dy, vy);
        (void)needsConfirm;
        BOOL deleteFinish = pan.state == UIGestureRecognizerStateEnded &&
            dy < -18; // v2.71: 18pt threshold; short = no popup
        self.deleteButtonGlass.hidden = YES;
        self.deleteButtonGlass.transform = CGAffineTransformIdentity;
        if (deleteFinish) {
            [self swipeUpDeleteWithVelocity:vy offset:dy];
            return;
        }
        self.deleteHint.alpha = 0;
        self.deleteHint.hidden = YES;
        BOOL finish = pan.state == UIGestureRecognizerStateEnded &&
                      projected > 110;
        if (finish) {
            // Hand the dragged frame to the fly-back animation.
            self.dismissStartRect = [self draggedImageRectWithTranslation:t
                                                                 progress:progress];
            self.dismissBackdropAlpha = 1.0 - 0.75 * progress;
            self.dismissCornerRadius = 20 * progress;
            self.dismissing = YES;
            [self pauseAllCells];
            [self dismissViewControllerAnimated:YES completion:nil];
        } else {
            [self restoreAfterDragWithVelocity:v offset:CGPointMake(dx, dy)];
        }
    }
}

// Rebound spring fed the real release velocity: initial velocity
// = velocity / remaining distance, signed toward the target,
// X and Y independent.
- (void)restoreAfterDragWithVelocity:(CGPoint)v offset:(CGPoint)offset {
    self.deleteHint.alpha = 0;
    self.deleteHint.hidden = YES;
    CGFloat velY = -v.y / MAX(40.0, fabs(offset.y));
    CGFloat velX = -v.x / MAX(40.0, fabs(offset.x));
    LAViewerCell *dragCell = self.dragCell;
    self.dismissAnimator = LAAnimateSpringVelocity(0.4, 0.86,
        CGVectorMake(MIN(MAX(velX, -3), 3), MIN(MAX(velY, -3), 3)), ^{
        self.collection.transform = CGAffineTransformIdentity;
        dragCell.transform = CGAffineTransformIdentity; // v4.70
        dragCell.layer.cornerRadius = 0;
        self.collection.layer.cornerRadius = 0;
        self.view.backgroundColor = [self backdropColor];
        self.ambientWrap.alpha = 1; // v4.35
        self.pendingTopGradient.alpha =
            [self currentPendingDelete] ? 1 : 0; // v4.68
        CGFloat chrome = self.chromeHidden ? 0 : 1.0;
        for (UIView *cv in [self chromeViews]) cv.alpha = chrome;
        self.albumBar.alpha = (self.albumBarVisible && !self.chromeHidden) ? chrome : 0;
    }, ^(BOOL done) {
        self.pendingTopGradient.alpha = 1;
        [self updatePendingDeleteUI]; // v4.68
    });
}
- (void)restoreAfterDrag {
    [self restoreAfterDragWithVelocity:CGPointZero offset:CGPointZero];
}

// v4.67 上滑预删除
- (NSString *)pendingSource {
    if (self.systemLibrary) return @"system";
    if (self.readOnly) return @"external";
    return self.currentItem[@"source"] ?: @"local";
}
- (BOOL)itemPendingDelete:(NSDictionary *)item {
    NSString *src = self.systemLibrary ? @"system"
        : self.readOnly ? @"external"
        : (item[@"source"] ?: @"local");
    return [[LAAppSettings sharedSettings]
        isPendingDeleteSource:src itemID:item[@"id"]];
}
- (BOOL)currentPendingDelete {
    return [self itemPendingDelete:self.currentItem];
}
- (void)updatePendingTrashUIWithCount:(NSUInteger)n {
    if (!self.pendingTrashGlass) return;
    // v4.74: top-right trash/badge no longer shown; frame
    // centre is kept only as the fly-in target point.
    (void)n;
    self.pendingTrashGlass.hidden = YES;
    self.pendingTrashBadge.hidden = YES;
    return;
    self.pendingTrashBadge.text =
        [NSString stringWithFormat:@"%lu", (unsigned long)n];
    CGFloat w = self.pendingTrashBadge.text.length <= 1 ? 18
        : MAX(18, 12 + self.pendingTrashBadge.text.length * 7);
    CGPoint c = self.pendingTrashGlass.center;
    self.pendingTrashBadge.frame =
        CGRectMake(c.x + 25 - w + 4, c.y - 25 - 4, w, 18);
    [self.view bringSubviewToFront:self.pendingTrashGlass];
    [self.view bringSubviewToFront:self.pendingTrashBadge];
}
- (void)updatePendingTrashUI {
    [self updatePendingTrashUIWithCount:
        [LAAppSettings sharedSettings].pendingDeleteKeys.count];
}
- (void)updatePendingDeleteUI {
    [self updatePendingTrashUI]; // v4.72
    if (!self.cancelPendingButton) return;
    BOOL pending = [self currentPendingDelete];
    self.cancelPendingButton.hidden = !pending;
    self.pendingTopGradient.hidden = !pending;
    if (!pending) return;
    CGRect media = [self currentMediaDisplayRect];
    // v4.70: below the media bottom edge, symmetric to the
    // old top position, centred below the media.
    CGFloat top = media.size.height > 0
        ? CGRectGetMaxY(media) + 8
        : self.view.bounds.size.height - self.view.safeAreaInsets.bottom - 140;
    top = MIN(top, self.view.bounds.size.height -
              self.view.safeAreaInsets.bottom - 110);
    self.cancelPendingButton.frame = CGRectMake(
        (self.view.bounds.size.width - 80) / 2, top, 80, 34);
    self.pendingTopGradient.frame =
        CGRectMake(0, 0, self.view.bounds.size.width, 140);
    for (CALayer *l in self.pendingTopGradient.layer.sublayers)
        l.frame = self.pendingTopGradient.bounds;
    [self.view bringSubviewToFront:self.cancelPendingButton];
}
- (void)cancelPendingTapped {
    [[LAAppSettings sharedSettings] setPendingDelete:NO
        source:[self pendingSource] itemID:self.currentItem[@"id"]];
    [self updatePendingDeleteUI];
    if (self.onChange) self.onChange();
    LAShowToast(self.view, @"已取消待删");
}
- (void)preDeleteCurrent {
    NSDictionary *item = self.currentItem;
    if (!item) { [self restoreAfterDrag]; return; }
    [[LAAppSettings sharedSettings] setPendingDelete:YES
        source:[self pendingSource] itemID:item[@"id"]];
    LAHapticLight();
    self.deleteHint.alpha = 0;
    self.deleteHint.hidden = YES;
    [self pauseAllCells];
    UIImage *img = [self currentImage];
    CGRect rect = [self currentMediaDisplayRect];
    LAViewerCell *dragCell = self.dragCell ?: [self currentCell];
    CGAffineTransform dragTr = dragCell.transform;
    CGPoint collCenter = dragCell.center;
    collCenter.x -= self.collection.contentOffset.x;
    dragCell.transform = CGAffineTransformIdentity;
    dragCell.layer.cornerRadius = 0;
    self.pendingTopGradient.alpha = 1;
    NSInteger oldIndex = self.index;
    BOOL sole = self.items.count <= 1;
    __block BOOL fromRight = self.browseDir > 0;
    // v4.81 benchmark timing (retrigger) (frame-measured, 30fps):
    // release f19, fly f19-24 (~0.17-0.20s), next starts
    // sliding at f21 when fly is ~40% along (top third),
    // next slides f21-28 (~0.23s) to centre; total ~0.30s.
    // Overlap, not sequential, not simultaneous: fly 0.22s,
    // next starts at 0.09s (~41%), slides 0.20s, total
    // 0.29s. ONE representation of next (real cell only).
    void (^landNext)(void) = ^{
        if (!sole) {
            [self.items removeObjectAtIndex:oldIndex];
            if (fromRight) {
                if (oldIndex >= (NSInteger)self.items.count) {
                    self.index = (NSInteger)self.items.count - 1;
                    fromRight = NO;
                } else self.index = oldIndex;
            } else {
                if (oldIndex > 0) self.index = oldIndex - 1;
                else { self.index = 0; fromRight = YES; }
            }
        }
        self.settledIndex = self.index;
        [self.collection reloadData];
        [self.collection layoutIfNeeded];
        [self.collection setContentOffset:
            CGPointMake(self.index * self.view.bounds.size.width, 0)
                                 animated:NO];
        [self.collection layoutIfNeeded];
        [self refreshChrome];
        [self activateCurrentCell];
        if (self.onChange) self.onChange();
        [self updatePendingDeleteUI];
        if (sole) { self.collection.hidden = NO; return; }
        LAViewerCell *cell = [self currentCell];
        if (!cell) { self.collection.hidden = NO; return; }
        // v4.80 benchmark entrance: next media slides in fast
        // from the side by ~a full screen width (measured
        // ~0.2-0.3s, no fade, no scale). Set the transform
        // BEFORE unhiding, otherwise one frame shows it
        // already landed ("appears out of nowhere").
        CGFloat side = fromRight ? 1 : -1;
        cell.transform = CGAffineTransformMakeTranslation(
            side * self.view.bounds.size.width, 0);
        // Neighbour cells would sit in the vacated viewport
        // during the full-width slide; hide them until landed.
        NSMutableArray *hiddenNeighbours = [NSMutableArray array];
        for (UICollectionViewCell *c in self.collection.visibleCells) {
            if (c != cell && !c.hidden) {
                c.hidden = YES;
                [hiddenNeighbours addObject:c];
            }
        }
        self.collection.hidden = NO;
        [UIView animateWithDuration:0.20 delay:0
            options:UIViewAnimationOptionCurveEaseOut
            animations:^{
                cell.transform = CGAffineTransformIdentity;
            } completion:^(BOOL done) {
                for (UICollectionViewCell *c in hiddenNeighbours)
                    c.hidden = NO;
            }];
    };
    if (!img || rect.size.width <= 0) { landNext(); return; }
    UIImageView *snap = [[UIImageView alloc] initWithImage:img];
    snap.frame = rect;
    snap.contentMode = UIViewContentModeScaleToFill;
    snap.clipsToBounds = YES;
    snap.layer.cornerRadius = 14;
    snap.layer.cornerCurve = kCACornerCurveContinuous;
    CGPoint rc = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    snap.center = CGPointMake(
        collCenter.x + dragTr.a * (rc.x - collCenter.x) +
            dragTr.c * (rc.y - collCenter.y) + dragTr.tx,
        collCenter.y + dragTr.b * (rc.x - collCenter.x) +
            dragTr.d * (rc.y - collCenter.y) + dragTr.ty);
    snap.transform = CGAffineTransformMake(dragTr.a, dragTr.b,
                                           dragTr.c, dragTr.d, 0, 0);
    self.collection.hidden = YES;
    [self.view addSubview:snap];
    CGPoint target = self.pendingTrashGlass.center;
    CGFloat endAngle = self.pendingDragAngle + 0.45;
    [UIView animateWithDuration:0.22 delay:0
        options:UIViewAnimationOptionCurveEaseIn
        animations:^{
            snap.center = target;
            snap.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(0.05, 0.05),
                CGAffineTransformMakeRotation(endAngle));
            snap.alpha = 0;
            if (!sole) self.pendingTopGradient.alpha = 0;
        } completion:^(BOOL done) {
            [snap removeFromSuperview];
        }];
    if (sole) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.22 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{ landNext(); });
    } else {
        // Next starts sliding when fly is ~41% along.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.09 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                landNext();
                [self.view bringSubviewToFront:snap];
            });
    }
}
// Swipe-up delete (v2.3): same confirm setting as the trash
// button. Confirm on: spring back and show the confirm sheet.
// Confirm off (or already-trashed still confirms permanent):
// fly the page up and out, then remove and land on the next
// item (previous if last, close if it was the only one).
- (void)swipeUpDeleteWithVelocity:(CGFloat)vy offset:(CGFloat)dy {
    if ([LAAppSettings sharedSettings].swipePreDelete) {
        [self preDeleteCurrent];
        return;
    }
    if (self.readOnly) { [self restoreAfterDrag]; return; }
    if (![LAAppSettings sharedSettings].swipeDeleteNeedsConfirm) {
        // Direct mode: fly out and delete, no button, no sheet.
        NSDictionary *item = self.currentItem;
        if (!item) { [self restoreAfterDrag]; return; }
        if ([item[@"deletedAt"] doubleValue] > 0) {
            [self restoreAfterDrag];
            [self deleteTapped]; // permanent always confirms
            return;
        }
        self.deleteHint.alpha = 0;
        self.deleteHint.hidden = YES;
        [self pauseAllCells];
        CGFloat h = self.view.bounds.size.height;
        // Fly-out fed the real release velocity / remaining travel.
        CGFloat vel = -vy / MAX(60.0, fabs(-h * 0.7 - dy));
        LAViewerCell *flyCell = [self currentCell]; // v4.78
        self.dragCell = flyCell;
        self.dismissAnimator = LAAnimateSpringVelocity(0.3, 0.9,
            CGVectorMake(0, MIN(MAX(vel, -3), 3)), ^{
            flyCell.transform =
                CGAffineTransformMakeTranslation(0, -h * 0.7);
        }, ^(BOOL done) {
            flyCell.transform = CGAffineTransformIdentity;
            flyCell.layer.cornerRadius = 0;
            self.collection.transform = CGAffineTransformIdentity;
            self.collection.layer.cornerRadius = 0;
            self.view.backgroundColor = [self backdropColor];
            for (UIView *v in [self chromeViews])
                v.alpha = self.chromeHidden ? 0 : 1;
            self.suppressDeleteAnim = YES; // already flown out
            [self deleteCurrentDirect];
        });
        return;
    }
    // Video4 logic: swipe up and release -> confirmation pops
    // straight away (anchored to the delete key), image springs
    // back behind it with the release velocity; cancel / tap
    // outside keeps the item.
    [self restoreAfterDragWithVelocity:CGPointMake(0, vy)
                                offset:CGPointMake(0, dy)];
    [self presentDeleteConfirmCentered:YES];
}
- (void)hideSwipeDeleteButton {
    if (self.deleteButtonGlass.hidden) return;
    self.deleteButtonToken++;
    LAAnimateSpring(0.28, 0.92, 0, ^{
        self.deleteButtonGlass.transform =
            CGAffineTransformMakeTranslation(0, 24);
    }, ^(BOOL done) {
        self.deleteButtonGlass.hidden = YES;
        self.deleteButtonGlass.transform = CGAffineTransformIdentity;
    });
}
- (void)swipeDeleteButtonTapped {
    self.deleteButtonGlass.hidden = YES;
    self.deleteButtonToken++;
    NSDictionary *item = self.currentItem;
    // Tapping the revealed button IS the confirmation, so no
    // second confirm sheet (the 删除前确认 switch still governs
    // the trash button). Permanent delete always confirms.
    if (item && [item[@"deletedAt"] doubleValue] > 0) [self deleteTapped];
    else [self deleteCurrentDirect];
}
// Trash current item and land on next (previous if last, close
// if only one). Shared by swipe-delete paths.
- (void)deleteSystemCurrent {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    // PhotoKit presents the system delete confirmation; do not
    // stack our own confirm on top of it.
    LAHapticLight(); // v2.71: haptic as confirm popup appears
    __weak typeof(self) weakSelf = self;
    [LALibraries deleteSystemAssetIDs:@[item[@"id"]]
        completion:^(BOOL ok, NSString *err) {
        if (ok) {
            LAShowToast(weakSelf.view, @"已删除");
            [weakSelf removeCurrentItemAndAdvance];
        } else if (err) {
            LAShowToast(weakSelf.view, err);
        }
    }];
}
// v3.26 benchmark delete animation, frame-measured (30fps):
// deleted media shrinks toward its centre to ~0.35 scale and
// fades out over ~0.22s (ease-in), brief blank, then the
// neighbour slides in from the left over ~0.28s (strong
// ease-out). Chrome stays put throughout. The removal block
// performs the existing mutation/reload/advance unchanged.
- (void)advanceAfterRemoval:(void (^)(void))removal {
    BOOL suppress = self.suppressDeleteAnim;
    self.suppressDeleteAnim = NO;
    UIImage *img = suppress ? nil : [self currentImage];
    CGRect rect = [self currentMediaDisplayRect];
    BOOL animate = img && !self.deleteAnimating &&
        self.items.count > 1 && rect.size.width > 0;
    if (!animate) { removal(); return; }
    self.deleteAnimating = YES;
    [self pauseAllCells];
    UIImageView *snap = [[UIImageView alloc] initWithImage:img];
    snap.frame = rect;
    snap.contentMode = UIViewContentModeScaleToFill;
    snap.clipsToBounds = YES;
    [self.view insertSubview:snap aboveSubview:self.collection];
    removal();
    if (!self.items.count) { // closed by removal; drop snapshot
        [snap removeFromSuperview];
        self.deleteAnimating = NO;
        return;
    }
    self.collection.alpha = 0;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.22 delay:0
        options:UIViewAnimationOptionCurveEaseIn
        animations:^{
            snap.transform = CGAffineTransformMakeScale(0.35, 0.35);
            snap.alpha = 0;
        } completion:^(BOOL done) {
            [snap removeFromSuperview];
            // v4.78: entrance transforms ONLY the new current
            // cell (sequential: shrink-out done, then slide
            // in); translating the collection dragged the
            // whole strip and neighbours peeked stuck-on.
            CGFloat w = weakSelf.view.bounds.size.width;
            LAViewerCell *inCell = [weakSelf currentCell];
            inCell.transform =
                CGAffineTransformMakeTranslation(-w, 0);
            weakSelf.collection.alpha = 1;
            [UIView animateWithDuration:0.28 delay:0
                options:UIViewAnimationOptionCurveEaseOut
                animations:^{
                    inCell.transform = CGAffineTransformIdentity;
                } completion:^(BOOL d2) {
                    inCell.transform = CGAffineTransformIdentity;
                    weakSelf.deleteAnimating = NO;
                }];
        }];
}
- (void)deleteCurrentDirect {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    if (self.systemLibrary) { [self deleteSystemCurrent]; return; }
    __weak typeof(self) weakSelf = self;
    [self advanceAfterRemoval:^{
        [[LAStore sharedStore] trashItemIDs:@[item[@"id"]]];
        [weakSelf.items removeObjectAtIndex:weakSelf.index];
        if (weakSelf.onChange) weakSelf.onChange();
        if (!weakSelf.items.count) { [weakSelf closeTapped]; return; }
        weakSelf.index = MIN(weakSelf.index,
                             (NSInteger)weakSelf.items.count - 1);
        [weakSelf.collection reloadData];
        [weakSelf.collection layoutIfNeeded];
        [weakSelf.collection setContentOffset:
            CGPointMake(weakSelf.index * weakSelf.view.bounds.size.width, 0)
                                 animated:NO];
        [weakSelf refreshChrome];
        [weakSelf activateCurrentCell];
        LAShowToast(weakSelf.view, @"已移到最近删除");
    }];
}
// Aspect-fit image rect after the drag transform, in window coords.
- (CGRect)draggedImageRectWithTranslation:(CGPoint)t progress:(CGFloat)progress {
    UIImage *img = [self currentImage];
    CGRect bounds = self.view.bounds;
    if (!img || img.size.width <= 0 || img.size.height <= 0) return CGRectZero;
    // Start from where the media actually sits (chrome-avoid
    // shrink for long media), not the full-screen fit.
    CGRect fit = [self currentMediaDisplayRect];
    CGSize size = fit.size;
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
    self.ambientWrap.frame = b;
    self.ambientView.frame = b;
    self.ambientWash.frame = b;
    self.collection.frame = b;
    UICollectionViewFlowLayout *layout =
        (UICollectionViewFlowLayout *)self.collection.collectionViewLayout;
    if (!CGSizeEqualToSize(layout.itemSize, b.size)) {
        layout.itemSize = b.size;
        [layout invalidateLayout];
        [self.collection setContentOffset:CGPointMake(self.index * b.size.width, 0)
                                 animated:NO];
    }
    self.topBar.frame = CGRectMake(16, safe.top + 6, b.size.width - 32, 56);
    [self updatePendingDeleteUI]; // v4.67
    self.viewerCloseGlass.frame = CGRectMake(16, safe.top + 6, 48, 48);
    self.pendingTrashGlass.frame =
        CGRectMake(b.size.width - 16 - 50, safe.top + 6, 50, 50);
    [self updatePendingTrashUI]; // v4.72
    CGFloat infoW = MIN(320, b.size.width - 48);
    self.immersiveInfo.frame = CGRectMake((b.size.width - infoW) / 2,
        b.size.height - safe.bottom - 60, infoW, 44);
    self.immersiveNameLabel.frame = CGRectMake(16, 4, infoW - 32, 20);
    self.immersiveSizeLabel.frame = CGRectMake(16, 24, infoW - 32, 16);
    self.videoBadge.frame = CGRectMake(16, safe.top + 74, 84, 32);
    self.liveBadgeButton.frame = self.videoBadge.bounds;
    self.albumBadge.frame = CGRectMake(b.size.width - 16 - 104, safe.top + 74, 104, 32);
    self.albumBadgeButton.frame = self.albumBadge.bounds;
    CGFloat bottomY = b.size.height - safe.bottom - 50;
    // bounds+center, never frame: v2.79 fullscreen slides the
    // bar out via transform, and writing frame under a transform
    // snapped it back under the player glass (v2.80 fix).
    // v2.81: toolbar inset so its glass groups land at the
    // system Photos edge margin (~27pt, screenshot-measured).
    self.bottomBar.bounds = CGRectMake(0, 0, b.size.width - 22, 50);
    self.bottomBar.center = CGPointMake(b.size.width / 2, bottomY + 25);
    // Settings 查看器·胶片条尺寸： 44/56/72 item side.
    CGFloat filmSide = [LAAppSettings sharedSettings].filmstripItemSide;
    UICollectionViewFlowLayout *filmLayout =
        (UICollectionViewFlowLayout *)self.filmStrip.collectionViewLayout;
    if (filmLayout.itemSize.width != filmSide) {
        filmLayout.itemSize = CGSizeMake(filmSide, filmSide);
        [filmLayout invalidateLayout];
    }
    BOOL showFilm = [LAAppSettings sharedSettings].showFilmstrip;
    CGFloat filmH = showFilm ? filmSide + 12 : 0; // off: space reclaimed
    self.filmStrip.hidden = !showFilm;
    CGFloat playerExtra = [self playerBarVisible]
        ? [self playerBarHeight] + 16 : 0;
    self.filmStrip.frame = CGRectMake(0, bottomY - playerExtra - filmH - 8, b.size.width, filmH);
    CGFloat filmInset = MAX(0, (b.size.width - filmSide) / 2);
    self.filmStrip.contentInset = UIEdgeInsetsMake(0, filmInset, 0, filmInset);
    self.albumBar.frame = CGRectMake(12, bottomY - playerExtra - filmH - 84, b.size.width - 24, 68);
    self.albumScroll.frame = self.albumBar.bounds;
    self.deleteHint.frame = CGRectMake((b.size.width - 140) / 2,
                                       safe.top + 70, 140, 36);
    self.deleteHintLabel.frame = self.deleteHint.bounds;
    if (self.deleteButtonGlass.hidden)
        self.deleteButtonGlass.center =
            CGPointMake(b.size.width / 2, b.size.height * 0.68);
    [self layoutBarButtons];
    [self layoutPlayerBar];
    // Keep long media clear of the chrome; skip mid-animation so
    // the spring transform is not snapped by a layout pass.
    if (!self.chromeAnimating) [self applyMediaFit];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle ==
        self.traitCollection.userInterfaceStyle) return;
    // v5.39: defer all of it -- swapping the ambient effect
    // and rebuilding the album bar inside trait propagation
    // mutates the hierarchy mid-CA-commit (trait-token
    // SIGNAL 11). CGColor snapshots and the blur material do
    // not follow trait changes by themselves; semantic
    // UIColors do.
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self || !self.isViewLoaded) return;
        if (!self.dismissing && self.viewIfLoaded.window)
            self.view.backgroundColor = [self backdropColor];
        self.ambientWash.effect = [UIBlurEffect
            effectWithStyle:UIBlurEffectStyleSystemThinMaterial];
        self.deleteRingLayer.strokeColor =
            (self.deleteRingLayer.strokeEnd >= 1.0
                ? [UIColor systemBlueColor]
                : [UIColor systemPinkColor]).CGColor;
        if (self.albumBarVisible) [self rebuildAlbumBar];
        [self setNeedsStatusBarAppearanceUpdate];
    });
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // v4.69: exactly one vertical pan live, by the switch.
    BOOL preDelete = [LAAppSettings sharedSettings].swipePreDelete;
    self.preDeletePan.enabled = preDelete;
    self.dismissPan.enabled = !preDelete;
    if (self.viewerAppearedOnce) {
        // Returning from a modal (info/share/menu): keep chrome
        // state and playback position instead of resetting.
        [self refreshChromeLight];
        return;
    }
    self.viewerAppearedOnce = YES;
    self.collection.transform = CGAffineTransformIdentity;
    self.collection.layer.cornerRadius = 0;
    self.dismissCornerRadius = 0;
    // Settings 查看器·打开默认沉浸： straight to black, HUD hidden.
    _chromeState = [LAAppSettings sharedSettings].defaultImmersive ? ([LAAppSettings sharedSettings].showImmersiveBottomInfo ? 1 : 2) : 0;
    self.view.backgroundColor = [self backdropColor];
    for (UIView *v in [self chromeViews]) v.alpha = _chromeState ? 0 : 1;
    self.immersiveInfo.alpha = [self immersiveInfoAlpha];
    self.albumBadge.hidden = self.readOnly || self.systemLibrary || ![LAAppSettings sharedSettings].showAlbumBadge;
    if (!self.albumBadge.hidden) {
        NSDictionary *alb = [[LAStore sharedStore]
            albumWithID:self.currentItem[@"albumId"]];
        [self.albumBadgeButton setTitle:
            [NSString stringWithFormat:@"%@⌄", alb[@"name"] ?: @"未分类"]
            forState:UIControlStateNormal];
    }
    self.viewerCloseGlass.hidden =
        [LAAppSettings sharedSettings].swipeDownDismiss ||
        self.chromeState != 0;
    [self applyViewerAppearance]; // v4.62, see backdropColor
    [self setNeedsStatusBarAppearanceUpdate];
    self.dismissStartRect = CGRectZero;
    self.dismissBackdropAlpha = 0;
    [self.collection reloadData];
    [self.collection setContentOffset:
        CGPointMake(self.index * self.view.bounds.size.width, 0) animated:NO];
    [self refreshChromeLight];
    [self.view layoutIfNeeded]; // one layout pass pre-transition
    [self applyMediaFit]; // anchored from the first frame
    // Activation (AVPlayer creation) and heavy chrome (filmstrip
    // reload/layout, thumb frames) wait until after the fly-in
    // first frame is on screen: tap-to-open must be instant
    // (v2.19). The poster thumbnail covers the gap.
    __weak typeof(self) weakSelf = self;
    // v2.93: dispatch_async ran on the next runloop, i.e. during
    // the 0.42s fly-in: activation (Live/video start) + filmstrip
    // reload/layout competed with the spring on the main thread
    // and the open hitched (frame-measured: fly ~0.30s, hold,
    // then a jump frame as chrome/content landed). Wait until
    // the flyer has landed; the poster covers the gap.
    // v5.22: activate video on the next runloop, not after
    // the fly-in -- the fixed 0.48s gate was the "wait a
    // while before it plays" on local/external/system alike.
    // Player creation is cheap/async; heavy chrome still waits.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!weakSelf.view.window) return;
        [weakSelf activateCurrentCell];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.48 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf.view.window) return;
        [weakSelf activateCurrentCell];
        [weakSelf refreshChromeHeavy];
    });
}

#pragma mark Chrome

- (UIButton *)barButton:(NSString *)symbol action:(SEL)action in:(UIView *)parent {
    UIButton *b = LAIconButton(symbol, [UIColor labelColor]);
    NSDictionary *labels = @{@"chevron.left": @"返回", @"heart": @"收藏",
        @"info.circle": @"信息", @"square.and.arrow.up": @"分享",
        @"folder": @"移动到相册", @"trash": @"删除", @"ellipsis": @"更多",
        @"photo.badge.plus": @"存回系统相册",
        @"slider.horizontal.3": @"查看器选项"};
    if (labels[symbol]) LAIconButtonSetLabel(b, labels[symbol]);
    if (action) [b addTarget:self action:action
            forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:b];
    return b;
}


// 5.5 GlassControlFactory, adapted: native liquid glass (LAGlassView,
// iOS 27 refraction) instead of the doc's flat secondarySystemBackground
// 88% fill; 44pt circles/capsules, label-coloured symbols so controls
// stay readable on the white default background.
- (UIVisualEffectView *)glassCircle:(NSString *)symbol action:(SEL)action {
    return [self glassCircle:symbol action:action diameter:48];
}
- (UIVisualEffectView *)glassCircle:(NSString *)symbol action:(SEL)action
                           diameter:(CGFloat)d {
    UIVisualEffectView *g = LAGlassView(d / 2, YES);
    UIButton *b = [self barButton:symbol action:action in:g.contentView];
    b.frame = CGRectMake(0, 0, d, d);
    return g;
}

- (void)buildTopBar {
    // v2.7: no top buttons (back via swipe-down dismiss; info moved
    // to bottom capsule; viewer options live in Settings). Centred
    // two lines: file name / file size.
    self.topBar = [[UIView alloc] init];
    [self.view addSubview:self.topBar];
    // Exit when swipe-down dismiss is off (else trapped).
    self.viewerCloseGlass = [self glassCircle:@"chevron.left"
                                       action:@selector(closeTapped)];
    [self.view addSubview:self.viewerCloseGlass];
    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    self.titleLabel.textColor = [UIColor labelColor];
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.topBar addSubview:self.titleLabel];
    self.subtitleLabel = [[UILabel alloc] init];
    self.subtitleLabel.font = [UIFont systemFontOfSize:13];
    self.subtitleLabel.textColor = [UIColor secondaryLabelColor];
    self.subtitleLabel.textAlignment = NSTextAlignmentCenter;
    self.subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.topBar addSubview:self.subtitleLabel];
    // Immersive bottom info (v2.21): filename + size in a glass
    // capsule at the bottom while chrome is hidden.
    self.immersiveInfo = LAGlassView(22, NO);
    self.immersiveInfo.alpha = 0;
    self.immersiveInfo.userInteractionEnabled = YES;
    [self.immersiveInfo addGestureRecognizer:
        [[UITapGestureRecognizer alloc] initWithTarget:self
            action:@selector(immersiveInfoTapped)]];
    self.immersiveNameLabel = [[UILabel alloc] init];
    self.immersiveNameLabel.font =
        [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.immersiveNameLabel.textColor = [UIColor labelColor];
    self.immersiveNameLabel.textAlignment = NSTextAlignmentCenter;
    self.immersiveNameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.immersiveInfo.contentView addSubview:self.immersiveNameLabel];
    self.immersiveSizeLabel = [[UILabel alloc] init];
    self.immersiveSizeLabel.font = [UIFont systemFontOfSize:12];
    self.immersiveSizeLabel.textColor = [UIColor secondaryLabelColor];
    self.immersiveSizeLabel.textAlignment = NSTextAlignmentCenter;
    [self.immersiveInfo.contentView addSubview:self.immersiveSizeLabel];
    [self.view addSubview:self.immersiveInfo];
}
- (CGFloat)immersiveInfoAlpha {
    return (self.chromeState == 1 &&
            [LAAppSettings sharedSettings].showImmersiveBottomInfo) ? 1 : 0;
}

- (void)buildBadges {
    // Second row (figure 1): left LIVE capsule (Live only; video
    // shows duration, GIF shows GIF), right 添加到⌄ capsule opening
    // the album bar. Both liquid glass.
    self.videoBadge = LAGlassView(16, YES);
    self.liveBadgeButton = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
    self.liveBadgeButton.titleLabel.font =
        [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [self.liveBadgeButton setTitleColor:[UIColor labelColor]
                               forState:UIControlStateNormal];
    [self.liveBadgeButton addTarget:self action:@selector(liveBadgeTapped)
                   forControlEvents:UIControlEventTouchUpInside];
    LAIconButtonSetLabel(self.liveBadgeButton, @"实况照片，点按播放");
    [self.videoBadge.contentView addSubview:self.liveBadgeButton];
    [self.view addSubview:self.videoBadge];

    self.albumBadge = LAGlassView(16, YES);
    self.albumBadgeButton = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
    self.albumBadgeButton.titleLabel.font =
        [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [self.albumBadgeButton setTitle:@"添加到⌄" forState:UIControlStateNormal];
    [self.albumBadgeButton setTitleColor:[UIColor labelColor]
                                forState:UIControlStateNormal];
    [self.albumBadgeButton addTarget:self action:@selector(toggleAlbumBar)
                    forControlEvents:UIControlEventTouchUpInside];
    LAIconButtonSetLabel(self.albumBadgeButton, @"添加到相册");
    [self.albumBadge.contentView addSubview:self.albumBadgeButton];
    [self.view addSubview:self.albumBadge];
}

- (void)liveBadgeTapped {
    LAViewerCell *cell = [self currentCell];
    if ([cell isLive]) [cell playLive];
    else if ([cell isVideo]) [cell togglePlayback];
}

- (void)buildFilmStrip {
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    layout.itemSize = CGSizeMake(44, 44);
    layout.minimumLineSpacing = 6;
    layout.sectionInset = UIEdgeInsetsMake(6, 8, 6, 8);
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
    // v2.81: native UIToolbar -- system owns position, glass
    // grouping ([share] [fav info ...] [delete]) and the menu
    // morph animation; button functions stay ours. Transparent
    // bar background so only the system glass groups show.
    self.bottomBar = [[UIToolbar alloc] init];
    self.bottomBar.tintColor = [UIColor labelColor];
    [self.bottomBar setBackgroundImage:[[UIImage alloc] init]
                    forToolbarPosition:UIBarPositionAny
                            barMetrics:UIBarMetricsDefault];
    [self.bottomBar setShadowImage:[[UIImage alloc] init]
                forToolbarPosition:UIBarPositionAny];
    [self.view addSubview:self.bottomBar];

    UIBarButtonItem *share = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(shareTapped)];
    share.accessibilityLabel = @"分享";
    self.favItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"heart"]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(favTapped)];
    self.favItem.accessibilityLabel = @"收藏";
    UIBarButtonItem *info = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"info.circle"]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(infoTapped)];
    info.accessibilityLabel = @"信息";
    // Bar-item menu: system morphs the glass group into the
    // menu and back (native shape animation, v2.81).
    // v4.01: ellipsis becomes the edit button (slider icon).
    self.moreItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"slider.horizontal.3"]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(editTapped)];
    self.moreItem.accessibilityLabel = @"编辑";
    UIBarButtonItem *del = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"trash"]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(deleteTapped)];
    del.accessibilityLabel = @"删除";
    UIBarButtonItem *flex = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    if (self.readOnly) {
        // External: share + info only, info stays centred.
        UIBarButtonItem *spacer = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemFixedSpace
                                 target:nil action:nil];
        spacer.width = 50;
        self.bottomBar.items = @[share, flex, info, self.moreItem, flex, spacer];
    } else {
        self.bottomBar.items = @[share, flex, self.favItem, info,
                                 self.moreItem, flex, del];
    }
}


// v4.33: after an overwrite the viewer's snapshot dict and
// cells still show the pre-edit media; refresh in place.
- (void)refreshCurrentAfterOverwrite {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    [LAStore evictCachesForItemID:item[@"id"]];
    NSDictionary *fresh = nil;
    if ([item[@"phAssetID"] length]) {
        PHAsset *a = [PHAsset fetchAssetsWithLocalIdentifiers:
            @[item[@"phAssetID"]] options:nil].firstObject;
        if (a) {
            NSMutableDictionary *m = [item mutableCopy];
            m[@"width"] = @(a.pixelWidth);
            m[@"height"] = @(a.pixelHeight);
            m[@"duration"] = @(a.duration);
            fresh = m;
        }
    } else {
        fresh = [[LAStore sharedStore] itemWithID:item[@"id"]];
    }
    if (fresh && self.index < (NSInteger)self.items.count)
        self.items[self.index] = fresh;
    [self.collection reloadData];
    [self.collection layoutIfNeeded];
    [self.collection setContentOffset:
        CGPointMake(self.index * self.view.bounds.size.width, 0)
                             animated:NO];
    [self.filmStrip reloadData];
    [self refreshChrome];
    [self activateCurrentCell];
}

// v4.33 system-library 保存: write the edited file back as a
// PhotoKit content-editing output. Photos keeps the original
// plus our adjustment data, so 还原 in the system album
// restores the pre-edit media (same channel HashPhotos uses).
- (void)overwriteSystemItem:(NSDictionary *)item
                  editedURL:(NSURL *)edited
                    isVideo:(BOOL)isVideo {
    __weak typeof(self) weakSelf = self;
    PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
        @[item[@"phAssetID"] ?: @""] options:nil].firstObject;
    if (!asset) { LAShowToast(self.view, @"保存失败"); return; }
    PHContentEditingInputRequestOptions *opts =
        [[PHContentEditingInputRequestOptions alloc] init];
    opts.networkAccessAllowed = YES;
    opts.canHandleAdjustmentData = ^BOOL(PHAdjustmentData *d) {
        (void)d; return YES;
    };
    [asset requestContentEditingInputWithOptions:opts
        completionHandler:^(PHContentEditingInput *input,
                            NSDictionary *info) {
        (void)info;
        if (!input) {
            dispatch_async(dispatch_get_main_queue(), ^{
                LAShowToast(weakSelf.view, @"保存失败");
            });
            return;
        }
        PHContentEditingOutput *output = [[PHContentEditingOutput alloc]
            initWithContentEditingInput:input];
        output.adjustmentData = [[PHAdjustmentData alloc]
            initWithFormatIdentifier:@"app.celery2320.parsnip828.edit"
                       formatVersion:@"1.0"
                                data:[@"edit" dataUsingEncoding:
                                      NSUTF8StringEncoding]];
        NSURL *rendered = output.renderedContentURL;
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            NSFileManager *fm = [NSFileManager defaultManager];
            [fm removeItemAtURL:rendered error:nil];
            BOOL ok = NO;
            NSString *ext = rendered.pathExtension.lowercaseString;
            if (!isVideo && ([ext isEqualToString:@"heic"] ||
                             [ext isEqualToString:@"heif"] ||
                             [ext isEqualToString:@"png"])) {
                // Placeholder format must match its extension:
                // transcode the edited JPEG into it.
                UIImage *img = [UIImage imageWithContentsOfFile:edited.path];
                if (img) {
                    NSString *type = [ext isEqualToString:@"png"]
                        ? @"public.png" : @"public.heic";
                    CGImageDestinationRef dest =
                        CGImageDestinationCreateWithURL(
                            (__bridge CFURLRef)rendered,
                            (__bridge CFStringRef)type, 1, NULL);
                    if (dest) {
                        CGImageDestinationAddImage(dest, img.CGImage, NULL);
                        ok = CGImageDestinationFinalize(dest);
                        CFRelease(dest);
                    }
                }
            } else {
                // jpg placeholder, or mp4 bytes in a .mov/.mp4
                // placeholder (same container family).
                ok = [fm copyItemAtURL:edited toURL:rendered error:nil];
            }
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    LAShowToast(weakSelf.view, @"保存失败");
                });
                return;
            }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetChangeRequest *req = [PHAssetChangeRequest
                    changeRequestForAsset:asset];
                req.contentEditingOutput = output;
            } completionHandler:^(BOOL done, NSError *e) {
                (void)e;
                dispatch_async(dispatch_get_main_queue(), ^{
                    // v4.48: same id/createdAt/fileSize=0 means
                    // the same preview key -- without this the
                    // grid would keep autoplaying the pre-edit
                    // preview. Local overwrite clears in
                    // LAStore replaceItemID.
                    if (done) [[LAPreviewCache sharedCache]
                        removePreviewForItem:item];
                    if (done) [weakSelf refreshCurrentAfterOverwrite];
                    LAShowToast(weakSelf.view, done
                        ? @"已保存，系统相册可还原" : @"保存失败");
                    if (done && weakSelf.onChange) weakSelf.onChange();
                });
            }];
        });
    }];
}

- (void)editTapped {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    // v4.28: entering the editor stops the viewer's video /
    // Live playback (and its sound) right away.
    [[self currentCell] pause];
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    __weak typeof(self) weakSelf = self;
    void (^present)(NSURL *) = ^(NSURL *url) {
        if (!url) { LAShowToast(weakSelf.view, @"无法打开编辑"); return; }
        LAEditorViewController *ed =
            [[LAEditorViewController alloc] initWithSourceURL:url isVideo:isVideo];
        void (^saveEdited)(NSArray<NSURL *> *) = ^(NSArray<NSURL *> *files) {
            if (weakSelf.systemLibrary) {
                [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                    for (NSURL *edited in files) {
                        if (isVideo)
                            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:edited];
                        else
                            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:edited];
                    }
                } completionHandler:^(BOOL ok, NSError *e) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        LAShowToast(weakSelf.view, ok
                            ? (files.count > 1
                                ? [NSString stringWithFormat:@"已保存 %lu 段",
                                      (unsigned long)files.count]
                                : @"已保存编辑副本")
                            : @"保存失败");
                        if (ok && weakSelf.onChange) weakSelf.onChange();
                    });
                }];
            } else {
                NSString *albumID = weakSelf.readOnly ? @"" : (item[@"albumId"] ?: @"");
                NSInteger saved = 0;
                for (NSURL *edited in files) {
                    NSString *nid = [[LAStore sharedStore] importFileAtURL:edited
                        albumID:albumID originalName:edited.lastPathComponent];
                    if (nid) saved++;
                }
                LAShowToast(weakSelf.view, saved
                    ? (files.count > 1
                        ? [NSString stringWithFormat:@"已保存 %ld 段", (long)saved]
                        : @"已保存编辑副本")
                    : @"保存失败");
                if (saved && weakSelf.onChange) weakSelf.onChange();
            }
        };
        ed.onSave = ^(NSURL *edited) { saveEdited(@[edited]); };
        ed.onSaveMultiple = ^(NSArray<NSURL *> *files) { saveEdited(files); };
        // v4.33: 完成 menu. 保存 overwrites (system: PhotoKit
        // content-editing output, revertible in Photos; local:
        // in-place file replace). External is read-only and a
        // system Live Photo has no still-only overwrite, so
        // 保存 greys out there and only 保存为拷贝 works.
        BOOL systemLive = weakSelf.systemLibrary &&
            [item[@"pairedVideoName"] length] > 0;
        ed.overwriteEnabled = !weakSelf.readOnly && !systemLive;
        ed.overwriteNote = weakSelf.readOnly
            ? @"外部只读，只能保存为拷贝"
            : @"实况照片只能保存为拷贝";
        ed.onSaveOverwrite = ^(NSURL *edited) {
            if (weakSelf.systemLibrary)
                [weakSelf overwriteSystemItem:item editedURL:edited
                                      isVideo:isVideo];
            else if (weakSelf.readOnly)
                saveEdited(@[edited]); // unreachable: menu disabled
            else {
                BOOL ok = [[LAStore sharedStore]
                    replaceItemID:item[@"id"] withFileAtURL:edited];
                if (ok) [weakSelf refreshCurrentAfterOverwrite];
                LAShowToast(weakSelf.view, ok ? @"已保存" : @"保存失败");
                if (ok && weakSelf.onChange) weakSelf.onChange();
            }
        };
        // v4.34: previously edited media opens with a red
        // 复原 button instead of 完成. System: adjustment data
        // on the asset (ours or Photos'); revert goes through
        // PhotoKit back to the original. Local: original
        // backup kept by the first overwrite. External: never.
        if (weakSelf.systemLibrary) {
            PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
                @[item[@"phAssetID"] ?: @""] options:nil].firstObject;
            if (asset) {
                PHContentEditingInputRequestOptions *o =
                    [[PHContentEditingInputRequestOptions alloc] init];
                o.networkAccessAllowed = NO;
                o.canHandleAdjustmentData =
                    ^BOOL(PHAdjustmentData *d) { (void)d; return YES; };
                __weak LAEditorViewController *weakEd = ed;
                [asset requestContentEditingInputWithOptions:o
                    completionHandler:^(PHContentEditingInput *input,
                                        NSDictionary *info) {
                    (void)info;
                    if (!input.adjustmentData) return;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        weakEd.revertAvailable = YES;
                    });
                }];
            }
            ed.onRevert = ^{
                PHAsset *a = [PHAsset fetchAssetsWithLocalIdentifiers:
                    @[item[@"phAssetID"] ?: @""] options:nil].firstObject;
                if (!a) { LAShowToast(weakSelf.view, @"复原失败"); return; }
                [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                    PHAssetChangeRequest *req = [PHAssetChangeRequest
                        changeRequestForAsset:a];
                    [req revertAssetContentToOriginal];
                } completionHandler:^(BOOL done, NSError *e) {
                    (void)e;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (done) [[LAPreviewCache sharedCache]
                            removePreviewForItem:item];
                        if (done) [weakSelf refreshCurrentAfterOverwrite];
                        LAShowToast(weakSelf.view,
                            done ? @"已复原" : @"复原失败");
                        if (done && weakSelf.onChange)
                            weakSelf.onChange();
                    });
                }];
            };
        } else if (!weakSelf.readOnly) {
            ed.revertAvailable = [[LAStore sharedStore]
                hasOriginalBackupForItemID:item[@"id"]];
            ed.onRevert = ^{
                BOOL ok = [[LAStore sharedStore]
                    revertItemID:item[@"id"]];
                if (ok) [weakSelf refreshCurrentAfterOverwrite];
                LAShowToast(weakSelf.view, ok ? @"已复原" : @"复原失败");
                if (ok && weakSelf.onChange) weakSelf.onChange();
            };
        }
        [weakSelf presentViewController:ed animated:YES completion:nil];
    };
    if ([item[@"phAssetID"] length]) {
        LAShowToast(self.view, @"正在准备编辑…");
        [LALibraries exportSystemAssetID:item[@"phAssetID"]
            completion:^(NSURL *url, NSString *msg) {
                dispatch_async(dispatch_get_main_queue(), ^{ present(url); });
            }];
    } else {
        present([[LAStore sharedStore] fileURLForItem:item]);
    }
}
- (void)refreshViewerMenu {
    if (!self.moreItem) return;
    __weak typeof(self) weakSelf = self;
    if (self.systemLibrary) {
        NSMutableArray *items = [NSMutableArray arrayWithObject:
            LAMenuAction(@"添加到相册", @"folder.badge.plus", nil, NO, NO,
                         ^{ [weakSelf moveTapped]; })];
        if (self.systemCollectionID.length) {
            [items addObject:LAMenuAction(@"从当前相册移除",
                @"folder.badge.minus", nil, NO, NO,
                ^{ [weakSelf removeFromSystemAlbum]; })];
        }
        self.moreItem.menu =
            [UIMenu menuWithTitle:@"" children:items];
        return;
    }
    self.moreItem.menu = [UIMenu menuWithTitle:@""
        children:@[
        LAMenuAction(@"存回系统相册", @"photo.badge.plus", nil, NO, NO,
                     ^{ [weakSelf saveToPhotos]; }),
        LAMenuAction(@"移动到相册", @"folder", nil, NO, NO,
                     ^{ [weakSelf moveTapped]; }),
    ]];
}
- (void)removeFromSystemAlbum {
    NSDictionary *item = self.currentItem;
    if (!item || !self.systemCollectionID.length) return;
    __weak typeof(self) weakSelf = self;
    [LALibraries removeSystemAssetIDs:@[item[@"id"]]
                     fromCollectionID:self.systemCollectionID
        completion:^(BOOL ok, NSString *err) {
        if (!ok) { LAShowToast(weakSelf.view, err ?: @"移除失败"); return; }
        LAShowToast(weakSelf.view, @"已从当前相册移除");
        [weakSelf removeCurrentItemAndAdvance];
    }];
}
- (void)removeCurrentItemAndAdvance {
    if (!self.items.count) return;
    __weak typeof(self) weakSelf = self;
    [self advanceAfterRemoval:^{
        [weakSelf.items removeObjectAtIndex:weakSelf.index];
        if (weakSelf.onChange) weakSelf.onChange();
        if (!weakSelf.items.count) { [weakSelf closeTapped]; return; }
        weakSelf.index = MIN(weakSelf.index,
                             (NSInteger)weakSelf.items.count - 1);
        [weakSelf.collection reloadData];
        [weakSelf.collection layoutIfNeeded];
        [weakSelf.collection setContentOffset:
            CGPointMake(weakSelf.index * weakSelf.view.bounds.size.width, 0)
                                 animated:NO];
        [weakSelf refreshChrome];
        [weakSelf activateCurrentCell];
    }];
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
    CGFloat textX = 24, textW = MAX(0, w - 48);
    self.titleLabel.frame = CGRectMake(textX, 4, textW, 22);
    self.subtitleLabel.frame = CGRectMake(textX, 28, textW, 18);

}

- (NSString *)viewerDateText:(double)ts {
    // Figure 1: 12月1日 周二 晚上11:58 (year added when not current).
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:ts];
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSInteger year = [cal component:NSCalendarUnitYear fromDate:date];
    NSInteger nowYear = [cal component:NSCalendarUnitYear fromDate:[NSDate date]];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    BOOL h24 = [LAAppSettings sharedSettings].use24Hour;
    f.dateFormat = h24 ? (year == nowYear ? @"M月d日 EEE HH:mm"
                                          : @"yyyy年M月d日 EEE HH:mm")
                       : (year == nowYear ? @"M月d日 EEE a h:mm"
                                   : @"yyyy年M月d日 EEE a h:mm");
    return [f stringFromDate:date];
}

- (void)refreshChrome {
    [self refreshChromeLight];
    [self refreshChromeHeavy];
    [self updatePendingDeleteUI];
}
- (void)refreshChromeLight {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    [self updateAmbientMask]; // v4.35 page/open follows current
    NSString *place = item[@"placeName"];
    self.titleLabel.text = item[@"originalName"] ?: item[@"fileName"];
    self.subtitleLabel.text =
        LAFormatBytes([item[@"fileSize"] longLongValue]);
    // v2.30: system items carry no filename/size (per-asset
    // resource query was the grid stall). Resolve the single
    // opened asset lazily and write it back into items[] so
    // top info + immersive bottom capsule both show it. The
    // cell probe alone never reached currentItem.
    if ([item[@"phAssetID"] length] &&
        (![item[@"originalName"] length] ||
         [item[@"fileSize"] longLongValue] <= 0) &&
        ![item[@"infoProbed"] boolValue]) {
        NSMutableDictionary *marked = [item mutableCopy];
        marked[@"infoProbed"] = @YES;
        if (self.index < (NSInteger)self.items.count)
            self.items[self.index] = marked;
        NSString *assetID = item[@"phAssetID"];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            PHAsset *asset = [PHAsset
                fetchAssetsWithLocalIdentifiers:@[assetID]
                                        options:nil].firstObject;
            NSArray<PHAssetResource *> *res = asset
                ? [PHAssetResource assetResourcesForAsset:asset] : nil;
            PHAssetResource *primary = nil;
            for (PHAssetResource *r in res) {
                if (r.type == PHAssetResourceTypePhoto ||
                    r.type == PHAssetResourceTypeVideo ||
                    r.type == PHAssetResourceTypeFullSizePhoto ||
                    r.type == PHAssetResourceTypeFullSizeVideo) {
                    primary = r; break;
                }
            }
            if (!primary) primary = res.firstObject;
            if (!primary) return;
            NSString *name = primary.originalFilename;
            NSNumber *size = nil;
            @try { size = [primary valueForKey:@"fileSize"]; }
            @catch (__unused NSException *e) {}
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!weakSelf ||
                    ![weakSelf.currentItem[@"phAssetID"]
                        isEqualToString:assetID]) return;
                NSMutableDictionary *m =
                    [weakSelf.currentItem mutableCopy];
                if (name.length) m[@"originalName"] = name;
                if (size) m[@"fileSize"] = size;
                if (weakSelf.index < (NSInteger)weakSelf.items.count)
                    weakSelf.items[weakSelf.index] = m;
                [weakSelf refreshChromeLight];
            });
        });
    }
    if ([item[@"externalPath"] length] &&
        [item[@"width"] doubleValue] <= 0 &&
        ![item[@"infoProbed"] boolValue]) {
        NSMutableDictionary *marked = [item mutableCopy];
        marked[@"infoProbed"] = @YES;
        if (self.index < (NSInteger)self.items.count)
            self.items[self.index] = marked;
        NSString *path = item[@"externalPath"];
        NSString *itemID = item[@"id"];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            NSURL *url = [NSURL fileURLWithPath:path];
            NSMutableDictionary *m = [marked mutableCopy];
            NSDictionary *attrs = [[NSFileManager defaultManager]
                attributesOfItemAtPath:path error:nil];
            if (attrs) m[@"fileSize"] = attrs[NSFileSize] ?: @0;
            if ([marked[@"kind"] isEqualToString:@"video"]) {
                AVURLAsset *asset =
                    [AVURLAsset URLAssetWithURL:url options:nil];
                double d = CMTimeGetSeconds(asset.duration);
                if (isfinite(d)) m[@"duration"] = @(d);
                AVAssetTrack *tr = [asset
                    tracksWithMediaType:AVMediaTypeVideo].firstObject;
                if (tr) {
                    CGSize sz = CGSizeApplyAffineTransform(
                        tr.naturalSize, tr.preferredTransform);
                    m[@"width"] = @(fabs(sz.width));
                    m[@"height"] = @(fabs(sz.height));
                }
            } else {
                CGImageSourceRef src = CGImageSourceCreateWithURL(
                    (__bridge CFURLRef)url, NULL);
                if (src) {
                    NSDictionary *props = (__bridge_transfer NSDictionary *)
                        CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
                    double w = [props[(id)kCGImagePropertyPixelWidth]
                        doubleValue];
                    double h = [props[(id)kCGImagePropertyPixelHeight]
                        doubleValue];
                    NSInteger ori = [props[
                        (id)kCGImagePropertyOrientation] integerValue];
                    if (ori >= 5 && ori <= 8) { double t = w; w = h; h = t; }
                    m[@"width"] = @(w); m[@"height"] = @(h);
                    CFRelease(src);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!weakSelf ||
                    ![weakSelf.currentItem[@"id"] isEqual:itemID]) return;
                if (weakSelf.index < (NSInteger)weakSelf.items.count)
                    weakSelf.items[weakSelf.index] = m;
                [weakSelf refreshChrome];
            });
        });
    }
    self.immersiveNameLabel.text = self.titleLabel.text;
    self.immersiveSizeLabel.text = self.subtitleLabel.text;
    if (!self.chromeAnimating)
        self.immersiveInfo.alpha = [self immersiveInfoAlpha];
    [self layoutBarButtons];
    // Reverse-geocode EXIF GPS once, cache placeName on the record.
    if (!place.length && item[@"latitude"] && item[@"longitude"] &&
        ![item[@"placeTried"] boolValue]) {
        NSString *itemID = item[@"id"];
        CLLocation *loc = [[CLLocation alloc]
            initWithLatitude:[item[@"latitude"] doubleValue]
                   longitude:[item[@"longitude"] doubleValue]];
        __weak typeof(self) weakSelf = self;
        [[[CLGeocoder alloc] init]
            reverseGeocodeLocation:loc
            preferredLocale:[NSLocale localeWithLocaleIdentifier:@"zh_CN"]
            completionHandler:^(NSArray<CLPlacemark *> *marks, NSError *err) {
                CLPlacemark *m = marks.firstObject;
                NSString *city = m.locality ?: m.administrativeArea;
                NSString *district = m.subLocality ?: m.subAdministrativeArea;
                NSString *name = nil;
                if (city.length && district.length &&
                    ![city isEqualToString:district])
                    name = [NSString stringWithFormat:@"%@ - %@", city, district];
                else
                    name = city ?: district;
                if (name.length) {
                    [[LAStore sharedStore] setItemID:itemID placeName:name];
                    NSDictionary *updated = [[LAStore sharedStore] itemWithID:itemID];
                    if (updated && [weakSelf.currentItem[@"id"] isEqualToString:itemID]) {
                        weakSelf.items[weakSelf.index] = updated;
                        [weakSelf refreshChrome];
                    }
                }
            }];
    }
    self.albumBadge.hidden = self.readOnly || self.systemLibrary || ![LAAppSettings sharedSettings].showAlbumBadge;
    if (!self.albumBadge.hidden) {
        NSDictionary *alb = [[LAStore sharedStore]
            albumWithID:item[@"albumId"]];
        [self.albumBadgeButton setTitle:
            [NSString stringWithFormat:@"%@⌄", alb[@"name"] ?: @"未分类"]
            forState:UIControlStateNormal];
    }
    self.viewerCloseGlass.hidden =
        [LAAppSettings sharedSettings].swipeDownDismiss ||
        self.chromeState != 0;
    [self applyViewerAppearance]; // v4.62, see backdropColor
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    // Top filename/size per-kind switches (v2.20, default on).
    self.topBar.hidden = !(isVideo
        ? [LAAppSettings sharedSettings].showVideoTopInfo
        : [LAAppSettings sharedSettings].showImageTopInfo);
    BOOL isLive = [LAStore isLiveItem:item];
    BOOL isGIF = [LAStore isGIFItem:item];
    // Video duration capsule removed (v2.20); LIVE/GIF stay.
    self.videoBadge.hidden = !(isLive || isGIF) || self.chromeHidden;
    if (isLive) [self.liveBadgeButton setTitle:@"◉ LIVE" forState:UIControlStateNormal];
    else if (isGIF) [self.liveBadgeButton setTitle:@"GIF" forState:UIControlStateNormal];
    self.liveBadgeButton.enabled = isLive;
    LAIconButtonSetLabel(self.liveBadgeButton,
        isGIF ? @"GIF 动图" : @"实况照片，点按播放");
    BOOL fav = [item[@"favorite"] boolValue];
    self.favItem.image =
        [UIImage systemImageNamed:fav ? @"heart.fill" : @"heart"];
    self.favItem.tintColor =
        fav ? [UIColor systemRedColor] : [UIColor labelColor];
    if (!self.chromeAnimating) [self applyMediaFit];
    [self.view setNeedsLayout];
    [self layoutPlayerBar];
}
- (void)refreshChromeHeavy {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    if (self.albumBarVisible) [self rebuildAlbumBar];
    [self syncFilmStrip];
    [self attachPlayerObserver];
    if (isVideo) [self generateThumbFramesIfNeeded];
}

- (void)syncFilmStrip {
    if (self.filmCount != (NSInteger)self.items.count) {
        self.filmCount = (NSInteger)self.items.count;
        [self.filmStrip reloadData];
        [self.filmStrip layoutIfNeeded];
    } else {
        // Animate the current-item emphasis (scale/alpha) instead
        // of hard-cutting it; scroll-to-centre below is animated.
        LAAnimateSpring(0.32, 0.86, 0.2, ^{
            for (UICollectionViewCell *cell in self.filmStrip.visibleCells) {
                NSIndexPath *path = [self.filmStrip indexPathForCell:cell];
                if (path && [cell isKindOfClass:[LAFilmCell class]]) {
                    [(LAFilmCell *)cell configureWithItem:self.items[path.item]
                                                  current:path.item == self.index];
                }
            }
        }, nil);
    }
    if (self.items.count && self.filmStrip.bounds.size.width > 0) {
        [self.filmStrip scrollToItemAtIndexPath:
            [NSIndexPath indexPathForItem:self.index inSection:0]
            atScrollPosition:UICollectionViewScrollPositionCenteredHorizontally
            animated:YES];
    }
}

// Single tap = immersive toggle (5.5): white + HUD <-> black, no HUD.
- (void)immersiveInfoTapped {
    // Filename capsule tap: hide it, full-screen no UI (v2.23).
    if (self.chromeState == 1) [self setChromeState:2];
}
- (void)advanceChromeState {
    // Controls -> bottom filename -> (capsule) no UI -> controls.
    // Media tap in filename state returns to controls; with the
    // bottom-info setting off, filename state is skipped.
    if (self.chromeState == 0)
        [self setChromeState:[LAAppSettings sharedSettings].showImmersiveBottomInfo ? 1 : 2];
    else
        [self setChromeState:0];
}
// v2.79: video double-tap height-fill (fullscreen) hides the
// bottom action bar and sinks the player bar to the bottom;
// double-tap back to width-fill restores both. One native
// spring, translation/frame only -- glass never alpha/scale.
- (void)setVideoFullscreenChrome:(BOOL)on animated:(BOOL)animated {
    if (self.videoFullscreenChrome == on) return;
    self.videoFullscreenChrome = on;
    // v3.68: leaving fill restores the player bar too.
    if (!on) self.videoPlayerBarHiddenByTap = NO;
    CGFloat dy = 50 + self.view.safeAreaInsets.bottom + 16;
    // v2.80: truly gone once slid out -- hidden, so nothing
    // shows through the sunken player bar's glass. Unhide
    // before sliding back.
    if (!on) { self.bottomBar.hidden = NO; self.filmStrip.hidden = NO; }
    void (^apply)(void) = ^{
        // v3.24: every bottom control slides out together
        // (translation only, glass alpha/scale untouched).
        CGAffineTransform t = on
            ? CGAffineTransformMakeTranslation(0, dy + 60)
            : CGAffineTransformIdentity;
        self.bottomBar.transform = t;
        self.filmStrip.transform = t;
        self.albumBar.transform = t;
        self.playerWrap.transform = CGAffineTransformIdentity;
        [self layoutPlayerBar]; // frame sinks / rises with state
    };
    if (animated && self.chromeState == 0) {
        LAAnimateSpring(0.35, 0.88, 0, apply, ^(BOOL done) {
            if (done && self.videoFullscreenChrome) {
                self.bottomBar.hidden = YES;
                self.filmStrip.hidden = YES;
            }
        });
    } else {
        apply();
        if (on) { self.bottomBar.hidden = YES; self.filmStrip.hidden = YES; }
    }
}
// v3.68: video fill state -- single tap toggles ONLY the
// progress/play bar; bottom action bar returns on double-tap.
- (void)toggleVideoPlayerBarByTap {
    BOOL hide = !self.videoPlayerBarHiddenByTap;
    CGFloat dy = 50 + self.view.safeAreaInsets.bottom + 76;
    if (hide) {
        self.videoPlayerBarHiddenByTap = YES;
        LAAnimateSpring(0.35, 0.88, 0, ^{
            self.playerWrap.transform =
                CGAffineTransformMakeTranslation(0, dy);
        }, ^(BOOL done) {
            if (done && self.videoPlayerBarHiddenByTap)
                self.playerWrap.hidden = YES;
        });
    } else {
        self.videoPlayerBarHiddenByTap = NO;
        [self layoutPlayerBar];
        self.playerWrap.transform =
            CGAffineTransformMakeTranslation(0, dy);
        LAAnimateSpring(0.35, 0.88, 0, ^{
            self.playerWrap.transform = CGAffineTransformIdentity;
        }, nil);
    }
}
- (void)setChromeState:(NSInteger)state {
    _chromeState = state;
    BOOL hidden = state != 0;
    self.chromeAnimating = YES;
    [self setNeedsStatusBarAppearanceUpdate];
    // Alpha + 6pt drift (top up, bottom down), never a hard cut.
    // Long media shrink into / grow out of the chrome-free area
    // in the same spring (reference recording).
    NSArray<UIView *> *topViews = @[self.topBar, self.videoBadge, self.albumBadge];
    NSArray<UIView *> *bottomViews = @[self.bottomBar, self.filmStrip, self.albumBar, self.playerWrap];
    LAAnimateSpring(0.25, 0.9, 0, ^{
        [self applyMediaFit];
        self.view.backgroundColor = [self backdropColor];
        for (UIView *v in topViews) {
            v.alpha = hidden ? 0 : 1;
            v.transform = hidden ? CGAffineTransformMakeTranslation(0, -6)
                                 : CGAffineTransformIdentity;
        }
        for (UIView *v in bottomViews) {
            if ((v == self.bottomBar || v == self.filmStrip ||
                 v == self.albumBar) && !hidden &&
                self.videoFullscreenChrome) {
                // v2.79/v3.24: stay slid out while height-fill.
                CGFloat dy = 50 + self.view.safeAreaInsets.bottom + 76;
                v.transform = CGAffineTransformMakeTranslation(0, dy);
            } else {
                v.transform = hidden ? CGAffineTransformMakeTranslation(0, 6)
                                     : CGAffineTransformIdentity;
            }
        }
        self.immersiveInfo.alpha = [self immersiveInfoAlpha];
        self.bottomBar.alpha = hidden ? 0 : 1;
        self.filmStrip.alpha = hidden ? 0 : 1;
        self.playerWrap.alpha = hidden ? 0 : 1;
        self.albumBar.alpha = (!hidden && self.albumBarVisible) ? 1 : 0;
    }, ^(BOOL done) {
        if (!done) return;
        self.chromeAnimating = NO;
        // v2.80: fullscreen action bar stays truly hidden.
        if (self.videoFullscreenChrome) {
            self.bottomBar.hidden = YES;
            self.filmStrip.hidden = YES;
        }
        NSDictionary *cur = self.currentItem;
        self.videoBadge.hidden = hidden ||
            !([LAStore isLiveItem:cur] || [LAStore isGIFItem:cur]);
    });
}
- (BOOL)prefersStatusBarHidden {
    // Immersive always hides it; otherwise follow the setting.
    return self.chromeHidden ||
        [LAAppSettings sharedSettings].hideStatusBar;
}
- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.chromeHidden ? UIStatusBarStyleLightContent
                             : UIStatusBarStyleDefault;
}

#pragma mark Album Bar

- (void)toggleAlbumBar {
    if (self.readOnly || self.systemLibrary) return;
    self.albumBarVisible = !self.albumBarVisible;
    if (self.albumBarVisible) {
        self.albumBar.hidden = NO;
        [self rebuildAlbumBar];
    }
    if (self.albumBarVisible) {
        self.albumBar.transform = CGAffineTransformMakeTranslation(0, 60);
    }
    // v2.24: glass translation only, no alpha (square rebound).
    self.albumBar.alpha = 1;
    LAAnimateSpring(0.36, 0.88, 0.2, ^{
        self.albumBar.transform = self.albumBarVisible
            ? CGAffineTransformIdentity
            : CGAffineTransformMakeTranslation(0, 60);
    }, ^(BOOL done) {
        if (!done) return;
        if (!self.albumBarVisible) self.albumBar.hidden = YES;
        self.albumBar.transform = CGAffineTransformIdentity;
    });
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
        UIButton *chip = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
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

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // v2.69: closing (any route) stops video/Live audio at once;
    // dismissing blocks cellForItem re-activation during the
    // transition, which restarted playback after swipe-down.
    if (self.isBeingDismissed || self.isMovingFromParentViewController) {
        self.dismissing = YES;
        [self pauseAllCells];
        if (self.onDismiss) self.onDismiss(); // v5.26
    }
}
- (void)closeTapped {
    self.dismissing = YES;
    [self pauseAllCells];
    self.dismissStartRect = CGRectZero;
    self.dismissBackdropAlpha = 0;
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)favTapped {
    if (self.readOnly) return;
    NSDictionary *item = self.currentItem;
    if (!item) return;
    BOOL fav = ![item[@"favorite"] boolValue];
    if (self.systemLibrary) {
        __weak typeof(self) weakSelf = self;
        NSString *itemID = item[@"id"];
        [LALibraries setSystemAssetIDs:@[itemID] favorite:fav
            completion:^(BOOL ok, NSString *err) {
            if (!ok) {
                LAShowToast(weakSelf.view, err ?: @"收藏失败"); return;
            }
            if ([weakSelf.currentItem[@"id"] isEqualToString:itemID]) {
                NSMutableDictionary *updated =
                    [weakSelf.items[weakSelf.index] mutableCopy];
                updated[@"favorite"] = @(fav);
                weakSelf.items[weakSelf.index] = updated;
                [weakSelf refreshChromeLight];
            }
            if (weakSelf.onChange) weakSelf.onChange();
        }];
        return;
    }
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
    info.onItemUpdated = ^(NSDictionary *updated) {
        if (updated &&
            [weakSelf.currentItem[@"id"] isEqual:item[@"id"]] &&
            weakSelf.index < (NSInteger)weakSelf.items.count) {
            weakSelf.items[weakSelf.index] = updated;
            [weakSelf refreshChrome];
        }
        if (weakSelf.onChange) weakSelf.onChange();
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:info];
    LAConfigureSheet(nav);
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)shareTapped {
    NSDictionary *item = self.currentItem;
    if (!item) return;
    LAStore *store = [LAStore sharedStore];
    if ([item[@"phAssetID"] length]) {
        // v3.75: shared/iCloud assets download first; show feedback
        // immediately instead of looking like no reaction.
        LAShowToast(self.view, @"正在准备分享…");
        __weak typeof(self) weakSelf = self;
        [LALibraries exportSystemAssetID:item[@"phAssetID"]
            completion:^(NSURL *url, NSString *message) {
            if (!url) {
                LAShowToast(weakSelf.view, message ?: @"分享失败");
                return;
            }
            UIActivityViewController *share =
                [[UIActivityViewController alloc]
                    initWithActivityItems:@[url]
                    applicationActivities:nil];
            share.popoverPresentationController.sourceView =
                weakSelf.bottomBar;
            [weakSelf presentViewController:share animated:YES
                                 completion:nil];
        }];
        return;
    }
    NSMutableArray *urls = [NSMutableArray arrayWithObject:
                            [store fileURLForItem:item]];
    NSURL *paired = [store pairedVideoURLForItem:item];
    if (paired) [urls addObject:paired]; // Live: share still + .mov
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:urls
                                              applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.bottomBar;
    [self presentViewController:share animated:YES completion:nil];
}
- (void)moveTapped {
    if (self.readOnly) return;
    NSDictionary *item = self.currentItem;
    if (!item) return;
    if (self.systemLibrary) {
        NSArray<NSString *> *ids = @[item[@"id"]];
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"添加到相册" message:nil
            preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        for (NSDictionary *album in [LALibraries cachedSystemAlbums]) {
            [sheet addAction:[UIAlertAction actionWithTitle:album[@"name"]
                style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                [LALibraries addSystemAssetIDs:ids
                              toCollectionID:album[@"id"]
                    completion:^(BOOL ok, NSString *err) {
                    LAShowToast(weakSelf.view, ok
                        ? [NSString stringWithFormat:@"已添加到「%@」",
                           album[@"name"]]
                        : (err ?: @"添加失败"));
                    if (ok && weakSelf.onChange) weakSelf.onChange();
                }];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"新建相册…"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"新建相册" message:nil
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                tf.placeholder = @"相册名称";
            }];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"创建"
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *a2) {
                NSString *name = alert.textFields.firstObject.text;
                [LALibraries createSystemAlbumNamed:name
                    completion:^(NSString *cid, NSString *err) {
                    if (!cid) {
                        LAShowToast(weakSelf.view, err ?: @"新建失败");
                        return;
                    }
                    [LALibraries addSystemAssetIDs:ids toCollectionID:cid
                        completion:^(BOOL ok, NSString *err2) {
                        LAShowToast(weakSelf.view, ok
                            ? [NSString stringWithFormat:@"已添加到「%@」",
                               name.length ? name : @"未命名相册"]
                            : (err2 ?: @"添加失败"));
                        if (ok && weakSelf.onChange) weakSelf.onChange();
                    }];
                }];
            }]];
            [weakSelf presentViewController:alert animated:YES
                                 completion:nil];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = self.bottomBar;
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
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
    LAConfigureSheet(nav);
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)deleteTapped {
    if (self.readOnly) return;
    NSDictionary *item = self.currentItem;
    if (!item) return;
    if (self.systemLibrary) { [self deleteSystemCurrent]; return; }
    BOOL trashed = [item[@"deletedAt"] doubleValue] > 0;
    if (!trashed && ![LAAppSettings sharedSettings].confirmDelete) {
        [self deleteCurrentDirect];
        return;
    }
    [self presentDeleteConfirmCentered:NO];
}
// Trash-button confirmation anchored to the bottom-right
// delete circle (popover card, arrow at the key). Swipe-up
// delete confirmation is a centred system alert (v2.20).
- (void)presentDeleteConfirmCentered:(BOOL)centered {
    if (self.systemLibrary) { [self deleteSystemCurrent]; return; }
    LAHapticLight(); // v2.71: haptic as confirm popup appears
    NSDictionary *item = self.currentItem;
    if (!item) return;
    BOOL trashed = [item[@"deletedAt"] doubleValue] > 0;
    __weak typeof(self) weakSelf = self;
    void (^doDelete)(void) = ^{
        [weakSelf advanceAfterRemoval:^{
            LAStore *store = [LAStore sharedStore];
            if (trashed) [store purgeItemIDs:@[item[@"id"]]];
            else [store trashItemIDs:@[item[@"id"]]];
            if (!weakSelf.items.count) return;
            [weakSelf.items removeObjectAtIndex:weakSelf.index];
            if (weakSelf.onChange) weakSelf.onChange();
            if (!weakSelf.items.count) { [weakSelf closeTapped]; return; }
            weakSelf.index = MIN(weakSelf.index,
                                 (NSInteger)weakSelf.items.count - 1);
            [weakSelf.collection reloadData];
            [weakSelf.collection layoutIfNeeded];
            [weakSelf.collection setContentOffset:
                CGPointMake(weakSelf.index *
                            weakSelf.view.bounds.size.width, 0)
                                         animated:NO];
            [weakSelf refreshChrome];
            [weakSelf activateCurrentCell];
            if (!trashed) LAShowToast(weakSelf.view, @"已移到最近删除");
        }];
    };
    NSString *title = trashed ? @"永久删除这项？" : @"移到最近删除？";
    NSString *message = trashed ? @"文件将被永久删除，无法恢复。"
                                : @"可在侧边栏「最近删除」里恢复。";
    NSString *confirm = trashed ? @"永久删除" : @"删除";
    if (centered) {
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:title
                                                message:message
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:confirm
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *a) {
                                                    doDelete();
                                                }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else {
        CGRect barB = self.bottomBar.bounds;
        LAPresentAnchoredConfirmRect(self.bottomBar,
            CGRectMake(barB.size.width - 50, 0, 50, 50), self,
            title, message, confirm, doDelete);
    }
}
- (void)saveToPhotos {
    if (self.readOnly || self.systemLibrary) return;
    NSDictionary *item = self.currentItem;
    if (!item) return;
    LAStore *store = [LAStore sharedStore];
    NSURL *url = [store fileURLForItem:item];
    NSURL *paired = [store pairedVideoURLForItem:item];
    BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
    __weak typeof(self) weakSelf = self;
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        if (isVideo) {
            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
        } else if (paired) {
            // Restore as a real Live Photo (photo + paired video).
            PHAssetCreationRequest *req =
                [PHAssetCreationRequest creationRequestForAsset];
            [req addResourceWithType:PHAssetResourceTypePhoto
                             fileURL:url options:nil];
            [req addResourceWithType:PHAssetResourceTypePairedVideo
                             fileURL:paired options:nil];
        } else {
            // GIF file URL keeps the original animated data.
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
    if (index > self.index) self.browseDir = 1; // v4.70
    else if (index < self.index) self.browseDir = -1;
    self.index = index;
    self.settledIndex = index;
    [self setVideoFullscreenChrome:NO animated:NO];
    [self activateCurrentCell]; // stop previous page audio now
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
    [cell applyChromeFitAvailRect:
        [self chromeAvailRectForItem:self.items[indexPath.item]]];
    __weak typeof(self) weakSelf = self;
    __weak LAViewerCell *weakCell = cell;
    // Video tap = play/pause and keep HUD up; photo tap toggles
    // HUD (4.5.3). Single tap already waits for double-tap to fail,
    // so the HUD never flickers on a zoom double-tap.
    cell.onTap = ^{
        (void)weakCell;
        if (!weakSelf.deleteButtonGlass.hidden) {
            [weakSelf hideSwipeDeleteButton];
            return;
        }
        // Video1/5 logic: single tap toggles immersive for photo
        // AND video (controls + filename hide, black backdrop,
        // status bar hides; tap again restores). Play/pause lives
        // on the player bar / centre button, not the tap.
        // v3.24: single tap brings back controls hidden by
        // double-tap fill, instead of advancing chrome state.
        // v3.68: video differs from photo -- in fill state a
        // single tap toggles only the progress/play bar; the
        // bottom action bar comes back on double-tap only.
        if (weakSelf.videoFullscreenChrome &&
            [weakSelf.currentItem[@"kind"] isEqualToString:@"video"]) {
            [weakSelf toggleVideoPlayerBarByTap];
            return;
        }
        if (weakSelf.videoFullscreenChrome &&
            [LAAppSettings sharedSettings].doubleTapHideControls) {
            [weakSelf setVideoFullscreenChrome:NO animated:YES];
            return;
        }
        [weakSelf advanceChromeState];
    };
    cell.onFillModeChanged = ^(NSInteger fillMode) {
        // v3.24: switch on = every kind hides; switch off =
        // pre-v3.24 behaviour (video-only fullscreen chrome).
        BOOL isVideo = [weakSelf.currentItem[@"kind"]
            isEqualToString:@"video"];
        if (!isVideo &&
            ![LAAppSettings sharedSettings].doubleTapHideControls) {
            if (weakSelf.videoFullscreenChrome)
                [weakSelf setVideoFullscreenChrome:NO animated:YES];
            return;
        }
        [weakSelf setVideoFullscreenChrome:(fillMode == 1)
                                  animated:YES];
    };
    if (indexPath.item == self.index && !self.dismissing)
        [cell setActive:YES];
    return cell;
}
- (void)collectionView:(UICollectionView *)collectionView
       willDisplayCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView != self.collection ||
        ![cell isKindOfClass:[LAViewerCell class]]) return;
    if (self.chromeAnimating) return;
    [(LAViewerCell *)cell applyChromeFitAvailRect:
        [self chromeAvailRectForItem:self.items[indexPath.item]]];
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView != self.collection) return;
    if (!scrollView.isDragging && !scrollView.isDecelerating) return;
    CGFloat w = self.view.bounds.size.width;
    if (w <= 0 || !self.items.count) return;
    NSInteger page = (NSInteger)llround(scrollView.contentOffset.x / w);
    page = MAX(0, MIN(page, (NSInteger)self.items.count - 1));
    if (page == self.index) return;
    // Crossed halfway: previous video/Live stops NOW, not at
    // deceleration end (its audio kept playing over the new
    // page). activateCurrentCell setActive:NOs every other
    // visible cell, which pauses/releases its player.
    self.index = page;
    [self setVideoFullscreenChrome:NO animated:NO];
    [self refreshChrome];
    [self activateCurrentCell];
}
- (void)collectionView:(UICollectionView *)collectionView
  didEndDisplayingCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == self.collection &&
        [cell isKindOfClass:[LAViewerCell class]] &&
        indexPath.item != self.index)
        [(LAViewerCell *)cell setActive:NO];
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
    // v4.70 direction memory: swipe left (page grows) -> next
    // pre-delete brings the right image in; swipe right ->
    // the left image. Default (no swipe yet) is left.
    if (page > self.settledIndex) self.browseDir = 1;
    else if (page < self.settledIndex) self.browseDir = -1;
    // v4.70: the grid-opened pending item is exempt only
    // while it is on screen; once left behind it leaves the
    // paging list so swiping back skips it like the rest.
    if ([LAAppSettings sharedSettings].swipePreDelete &&
        page != self.settledIndex &&
        self.settledIndex >= 0 &&
        self.settledIndex < (NSInteger)self.items.count &&
        [self itemPendingDelete:self.items[self.settledIndex]]) {
        [self.items removeObjectAtIndex:self.settledIndex];
        if (page > self.settledIndex) page--;
        self.index = page;
        [self.collection reloadData];
        [self.collection layoutIfNeeded];
        [self.collection setContentOffset:
            CGPointMake(page * w, 0) animated:NO];
        [self refreshChrome];
        if (self.onChange) self.onChange();
    } else if (page != self.index) {
        self.index = page;
        [self refreshChrome];
    }
    self.settledIndex = self.index;
    [self activateCurrentCell];
}
- (void)activateCurrentCell {
    for (UICollectionViewCell *cell in self.collection.visibleCells) {
        if (![cell isKindOfClass:[LAViewerCell class]]) continue;
        NSIndexPath *path = [self.collection indexPathForCell:cell];
        [(LAViewerCell *)cell setActive:(path && path.item == self.index)];
    }
    [self attachPlayerObserver];
    [self layoutPlayerBar];
    // v5.26: true neighbour preload. v5.25 iterated
    // visibleCells, but at rest only the current page is
    // visible (full-width paging), so neighbours were never
    // preloaded and every swipe issued a fresh request.
    // Now address idx-1/idx+1 by index: use the cell when
    // it exists, otherwise warm the shared local-asset
    // cache directly so the neighbour cell hits it on
    // configure. Still gated on the current page playing
    // (v2.87 competition), with retries while it buffers.
    [self preloadNeighborsForIndex:self.index attempt:0];
}
- (void)preloadNeighborsForIndex:(NSInteger)idx attempt:(NSInteger)attempt {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf || weakSelf.index != idx || weakSelf.dismissing)
            return;
        UICollectionViewCell *curCell = [weakSelf.collection
            cellForItemAtIndexPath:
                [NSIndexPath indexPathForItem:idx inSection:0]];
        LAViewerCell *cur = [curCell isKindOfClass:[LAViewerCell class]]
            ? (LAViewerCell *)curCell : nil;
        BOOL curSystemVideo = [cur.item[@"phAssetID"] length] &&
            [cur.item[@"kind"] isEqualToString:@"video"];
        if (curSystemVideo && !(cur.player.rate > 0)) {
            if (attempt < 4)
                [weakSelf preloadNeighborsForIndex:idx
                                           attempt:attempt + 1];
            return;
        }
        for (NSInteger n = idx - 1; n <= idx + 1; n += 2) {
            if (n < 0 || n >= (NSInteger)weakSelf.items.count)
                continue;
            NSDictionary *item = weakSelf.items[n];
            if (![item[@"phAssetID"] length] ||
                ![item[@"kind"] isEqualToString:@"video"])
                continue;
            UICollectionViewCell *cell = [weakSelf.collection
                cellForItemAtIndexPath:
                    [NSIndexPath indexPathForItem:n inSection:0]];
            if ([cell isKindOfClass:[LAViewerCell class]]) {
                [(LAViewerCell *)cell requestSystemVideoPreload];
                continue;
            }
            // No cell yet: warm the local-asset cache.
            NSString *pid = item[@"phAssetID"];
            if ([LASystemVideoAssetCache() objectForKey:pid] ||
                [LANeighborWarmInFlight() containsObject:pid])
                continue;
            PHAsset *asset = [PHAsset
                fetchAssetsWithLocalIdentifiers:@[pid]
                                        options:nil].firstObject;
            if (!asset) continue;
            [LANeighborWarmInFlight() addObject:pid];
            PHVideoRequestOptions *vo =
                [[PHVideoRequestOptions alloc] init];
            vo.networkAccessAllowed = YES;
            vo.deliveryMode =
                PHVideoRequestOptionsDeliveryModeAutomatic;
            vo.version = PHVideoRequestOptionsVersionCurrent;
            [[PHImageManager defaultManager]
                requestPlayerItemForVideo:asset options:vo
                resultHandler:^(AVPlayerItem *pi,
                                NSDictionary *info) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        BOOL degraded =
                            [info[PHImageResultIsDegradedKey]
                                boolValue];
                        if (pi && LAAssetIsLocalFile(pi.asset))
                            LACacheSystemVideoAsset(pid, pi.asset);
                        if (!degraded)
                            [LANeighborWarmInFlight()
                                removeObject:pid];
                    });
                }];
        }
    });
}

#pragma mark Video player bar (v2.6)

- (BOOL)playerIsFullForItem:(NSDictionary *)item {
    NSInteger style = [LAAppSettings sharedSettings].playerControlStyle;
    if (style == 1) return NO;
    if (style == 2) return YES;
    // 自动： long or landscape -> 全部
    return [item[@"duration"] doubleValue] >= 60 ||
           [item[@"width"] doubleValue] > [item[@"height"] doubleValue];
}
- (BOOL)playerIsFull { return [self playerIsFullForItem:self.currentItem]; }
- (CGFloat)playerBarHeightForItem:(NSDictionary *)item {
    return [self playerIsFullForItem:item] ? 76 : 48;
}
- (CGFloat)playerBarHeight { return [self playerIsFull] ? 76 : 48; }
- (BOOL)playerBarVisible {
    return [self.currentItem[@"kind"] isEqualToString:@"video"] &&
           !self.chromeHidden && !self.videoPlayerBarHiddenByTap;
}
- (UIButton *)playerButton:(NSString *)symbol action:(SEL)action label:(NSString *)label {
    UIButton *b = LAIconButtonSized(symbol, [UIColor labelColor], 18);
    LAIconButtonSetLabel(b, label);
    if (action) [b addTarget:self action:action
            forControlEvents:UIControlEventTouchUpInside];
    [self.playerBar.contentView addSubview:b];
    return b;
}
- (void)buildPlayerBar {
    self.playerWrap = [[UIView alloc] init];
    self.playerWrap.hidden = YES;
    [self.view addSubview:self.playerWrap];
    self.curTimeLabel = [[UILabel alloc] init];
    self.remTimeLabel = [[UILabel alloc] init];
    for (UILabel *l in @[self.curTimeLabel, self.remTimeLabel]) {
        // HIG subheadline size (v2.23): 15pt tabular digits.
        l.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
        l.adjustsFontSizeToFitWidth = YES;
        l.minimumScaleFactor = 0.55;
        l.textColor = [UIColor labelColor];
    }
    self.remTimeLabel.textAlignment = NSTextAlignmentRight;
    self.playerBar = LAGlassView(24, NO);
    [self.playerWrap addSubview:self.playerBar];
    // Elapsed / total time lives inside the bar, in the blank
    // right of the fast-forward button (v2.21); no time row
    // above the bar any more.
    self.curTimeLabel.textAlignment = NSTextAlignmentCenter;
    [self.playerBar.contentView addSubview:self.curTimeLabel];
    [self.playerBar.contentView addSubview:self.remTimeLabel];
    self.playBtn = [self playerButton:@"play.fill" action:@selector(playerPlayTapped) label:@"播放或暂停"];
    self.backBtn = [self playerButton:@"gobackward" action:@selector(playerBackTapped) label:@"快退"];
    self.fwdBtn = [self playerButton:@"goforward" action:@selector(playerFwdTapped) label:@"快进"];
    self.muteBtn = [self playerButton:@"speaker.wave.2.fill" action:@selector(playerMuteTapped) label:@"静音"];
    self.playerMoreBtn = [self playerButton:@"ellipsis.circle" action:nil label:@"播放器选项"];
    [self refreshPlayerMenu];
    self.progressSlider = [[UISlider alloc] init];
    self.progressSlider.minimumValue = 0; self.progressSlider.maximumValue = 1;
    self.progressSlider.minimumTrackTintColor = [UIColor labelColor];
    self.progressSlider.maximumTrackTintColor = [UIColor tertiaryLabelColor];
    [self.progressSlider setThumbImage:LASymbolImage(@"circle.fill", 13)
                              forState:UIControlStateNormal];
    self.progressSlider.tintColor = [UIColor labelColor];
    [self.progressSlider addTarget:self action:@selector(sliderChanged:)
                  forControlEvents:UIControlEventValueChanged];
    [self.progressSlider addTarget:self action:@selector(sliderEnded:)
                  forControlEvents:UIControlEventTouchUpInside |
                                   UIControlEventTouchUpOutside |
                                   UIControlEventTouchCancel];
    [self.playerBar.contentView addSubview:self.progressSlider];
    // Thumbnail scrub strip: frame thumbnails + playhead line.
    self.thumbStrip = [[UIView alloc] init];
    self.thumbStrip.layer.cornerRadius = 8;
    self.thumbStrip.layer.cornerCurve = kCACornerCurveContinuous;
    self.thumbStrip.clipsToBounds = YES;
    self.thumbStrip.backgroundColor = [UIColor tertiarySystemFillColor];
    [self.playerBar.contentView addSubview:self.thumbStrip];
    self.thumbPlayhead = [[UIView alloc] init];
    self.thumbPlayhead.backgroundColor = [UIColor whiteColor];
    self.thumbPlayhead.layer.shadowColor = [UIColor blackColor].CGColor;
    self.thumbPlayhead.layer.shadowOpacity = 0.5;
    self.thumbPlayhead.layer.shadowRadius = 2;
    [self.thumbStrip addSubview:self.thumbPlayhead];
    // Same menu-anchor rule as the bottom capsule: sibling
    // above the glass bar, not inside its contentView.
    [self.playerWrap addSubview:self.playerMoreBtn];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(thumbScrubbed:)];
    [self.thumbStrip addGestureRecognizer:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(thumbScrubbed:)];
    [self.thumbStrip addGestureRecognizer:tap];
}
- (void)layoutPlayerBar {
    // v3.68: tap-hidden player bar stays out; mid slide-out
    // (transform applied) don't cut the animation short.
    if (self.videoPlayerBarHiddenByTap) {
        if (CGAffineTransformIsIdentity(self.playerWrap.transform))
            self.playerWrap.hidden = YES;
        return;
    }
    BOOL visible = [self playerBarVisible];
    self.playerWrap.hidden = !visible;
    if (!visible) return;
    CGRect b = self.view.bounds;
    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat bottomY = b.size.height - safeBottom - 50; // bottomBar top
    CGFloat barH = [self playerBarHeight];
    // v2.79: fullscreen sinks the player bar into the hidden
    // bottom bar's slot (bottomY); otherwise it sits above it.
    CGFloat wrapY = self.videoFullscreenChrome
        ? bottomY + 50 - barH : bottomY - 8 - barH;
    self.playerWrap.frame = CGRectMake(16, wrapY,
                                       b.size.width - 32, barH);
    self.playerBar.frame = CGRectMake(0, 0, b.size.width - 32, barH);
    BOOL full = [self playerIsFull];
    BOOL swap = [LAAppSettings sharedSettings].playerSwapControls;
    BOOL thumb = [LAAppSettings sharedSettings].playerThumbSlider;
    CGFloat W = b.size.width - 32;
    self.backBtn.hidden = self.fwdBtn.hidden = !full;
    self.progressSlider.hidden = thumb;
    self.thumbStrip.hidden = !thumb;
    CGFloat sliderY = full ? 6 : (barH - 32) / 2;
    CGFloat btnY = full ? barH - 44 : (barH - 44) / 2;
    // Order left->right; swap mirrors the whole row.
    NSMutableArray<UIButton *> *left = [NSMutableArray array];
    NSMutableArray<UIButton *> *right = [NSMutableArray array];
    if (!swap) {
        [left addObject:self.playBtn];
        if (full) { [left addObject:self.backBtn]; [left addObject:self.fwdBtn]; }
        [right addObject:self.muteBtn]; [right addObject:self.playerMoreBtn];
    } else {
        [left addObject:self.playerMoreBtn]; [left addObject:self.muteBtn];
        if (full) { [right addObject:self.backBtn]; [right addObject:self.fwdBtn]; }
        [right addObject:self.playBtn];
    }
    CGFloat x = 6;
    for (UIButton *btn in left) { btn.frame = CGRectMake(x, btnY, 44, 44); x += 44; }
    CGFloat rx = W - 6 - 44 * (CGFloat)right.count;
    for (UIButton *btn in right) { btn.frame = CGRectMake(rx, btnY, 44, 44); rx += 44; }
    // Time text in the blank between the button groups (full
    // layout only; compact has the slider there instead).
    BOOL showTime = (full &&
        [LAAppSettings sharedSettings].playerAlwaysShowTime) ||
        self.scrubbing;
    self.curTimeLabel.hidden = !showTime;
    self.remTimeLabel.hidden = YES;
    if (showTime) {
        if (full) {
            CGFloat blankX = x + 2;
            CGFloat blankW = MAX(0, (W - 6 - 44 * (CGFloat)right.count) - blankX - 2);
            self.curTimeLabel.frame = CGRectMake(blankX, btnY, blankW, 44);
        } else {
            self.curTimeLabel.frame = CGRectMake(0, -30, W, 24);
        }
    }
    CGFloat sx = full ? 16 : x + 4;
    CGFloat sw = full ? W - 32 : (W - 6 - 44 * (CGFloat)right.count) - sx - 4;
    if (thumb) {
        self.thumbStrip.frame = CGRectMake(sx, full ? 3 : 8, sw, full ? 28 : barH - 16);
        [self layoutThumbFrames];
    } else {
        self.progressSlider.frame = CGRectMake(sx, sliderY, sw, 32);
    }
    [self updatePlayerTimeUI];
}
- (void)layoutThumbFrames {
    CGFloat w = self.thumbStrip.bounds.size.width;
    CGFloat h = self.thumbStrip.bounds.size.height;
    NSArray<UIView *> *subs = self.thumbStrip.subviews;
    NSInteger n = 0;
    for (UIView *v in subs) if (v != self.thumbPlayhead) n++;
    NSInteger i = 0;
    for (UIView *v in subs) {
        if (v == self.thumbPlayhead) continue;
        v.frame = CGRectMake(w * i / MAX(1, n), 0, w / MAX(1, n) + 1, h);
        i++;
    }
    [self.thumbStrip bringSubviewToFront:self.thumbPlayhead];
}
- (NSString *)timeText:(double)s {
    if (!isfinite(s) || s < 0) s = 0;
    NSInteger t = (NSInteger)llround(s);
    if (t >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld",
        (long)(t/3600), (long)((t/60)%60), (long)(t%60)];
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(t/60), (long)(t%60)];
}
- (NSString *)timeTextMillis:(double)s {
    if (!isfinite(s) || s < 0) s = 0;
    NSInteger t = (NSInteger)s;
    NSInteger ms = (NSInteger)llround((s - t) * 1000);
    if (ms == 1000) { t++; ms = 0; }
    if (t >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld.%03ld",
        (long)(t/3600), (long)((t/60)%60), (long)(t%60), (long)ms];
    return [NSString stringWithFormat:@"%ld:%02ld.%03ld",
        (long)(t/60), (long)(t%60), (long)ms];
}
- (void)updatePlayerTimeUI {
    AVPlayer *player = [self currentCell].player;
    double dur = CMTimeGetSeconds(player.currentItem.duration);
    if (!isfinite(dur) || dur <= 0) dur = [self.currentItem[@"duration"] doubleValue];
    double cur = player ? CMTimeGetSeconds(player.currentTime) : 0;
    if (!isfinite(cur)) cur = 0;
    if (self.scrubbing) cur = self.scrubTime;
    // Elapsed / total: seconds while playing, milliseconds
    // while scrubbing (v2.23).
    NSString *curText = self.scrubbing ? [self timeTextMillis:cur]
                                       : [self timeText:cur];
    self.curTimeLabel.text = [NSString stringWithFormat:@"%@ / %@",
                              curText, [self timeText:dur]];
    CGFloat frac = dur > 0 ? MIN(1, MAX(0, cur / dur)) : 0;
    if (!self.scrubbing) self.progressSlider.value = frac;
    CGFloat w = self.thumbStrip.bounds.size.width;
    self.thumbPlayhead.frame = CGRectMake(frac * MAX(0, w - 3), 0, 3,
                                          self.thumbStrip.bounds.size.height);
    // Icons only when state changes: rebuilding SF symbols every
    // display frame was a jank source.
    BOOL playing = player && player.rate > 0;
    [[self currentCell] refreshPauseIndicator:self.scrubbing]; // v4.83
    if (player) self.viewerMuted = player.muted;
    NSInteger skip = [LAAppSettings sharedSettings].playerSkipSeconds;
    NSString *state = [NSString stringWithFormat:@"%d-%d-%ld",
        playing, player.muted, (long)skip];
    if (![state isEqualToString:self.playerIconState]) {
        self.playerIconState = state;
        [self.playBtn setImage:LASymbolImage(playing ? @"pause.fill" : @"play.fill", 18)
                      forState:UIControlStateNormal];
        [self.muteBtn setImage:LASymbolImage(player.muted ? @"speaker.slash.fill"
                                                           : @"speaker.wave.2.fill", 18)
                      forState:UIControlStateNormal];
        [self.backBtn setImage:LASymbolImage(
            [NSString stringWithFormat:@"gobackward.%ld", (long)skip], 18)
                      forState:UIControlStateNormal];
        [self.fwdBtn setImage:LASymbolImage(
            [NSString stringWithFormat:@"goforward.%ld", (long)skip], 18)
                     forState:UIControlStateNormal];
    }
}
- (void)ensurePlayerLink {
    // v2.51: progress froze until a manual drag. The link could
    // be dead while observedPlayer still matched (pauseAllCells
    // invalidated it; attach early-returned without reviving),
    // and scrub-end was the only path recreating it. Every
    // attach/play path now guarantees a live link.
    if (self.playerLink && !self.playerLink.paused) return;
    [self.playerLink invalidate];
    self.playerLink = [CADisplayLink displayLinkWithTarget:self
                                                  selector:@selector(playerTick)];
    [self.playerLink addToRunLoop:[NSRunLoop mainRunLoop]
                          forMode:NSRunLoopCommonModes];
}
- (void)attachPlayerObserver {
    AVPlayer *player = [self currentCell].player;
    if (player && player == self.observedPlayer) {
        [self ensurePlayerLink];
        [self updatePlayerTimeUI];
        return;
    }
    if (self.timeObserver && self.observedPlayer)
        [self.observedPlayer removeTimeObserver:self.timeObserver];
    self.timeObserver = nil;
    self.observedPlayer = player;
    if (!player) {
        if (![self.currentItem[@"kind"] isEqualToString:@"video"]) {
            [self.playerLink invalidate]; self.playerLink = nil;
            return;
        }
        // v2.31: system-library videos create their AVPlayer
        // asynchronously (requestPlayerItemForVideo lands after
        // refreshChrome). Killing the link here meant nobody
        // ever re-attached and the progress bar never moved.
        // Keep ticking; playerTick attaches when it appears.
        if ([self.currentItem[@"kind"] isEqualToString:@"video"])
            [self ensurePlayerLink];
        return;
    }
    // CADisplayLink drives the progress bar at display rate
    // (120Hz) so it flows steplessly instead of stepping 4x/s.
    // Periodic observer is the belt-and-braces backup so the
    // bar moves from playback start even if a link dies.
    [self ensurePlayerLink];
    __weak typeof(self) weakSelf = self;
    self.timeObserver = [player
        addPeriodicTimeObserverForInterval:CMTimeMake(1, 4)
        queue:dispatch_get_main_queue()
        usingBlock:^(CMTime t) { (void)t;
            [weakSelf ensurePlayerLink];
            [weakSelf updatePlayerTimeUI];
        }];
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(playerEnded:)
        name:AVPlayerItemDidPlayToEndTimeNotification
        object:player.currentItem];
    player.muted = self.viewerMuted;
    if (self.pendingPlayIntent) {
        self.pendingPlayIntent = NO;
        [[self currentCell] play];
    }
    [self updatePlayerTimeUI];
}
- (void)playerTick {
    AVPlayer *player = [self currentCell].player;
    if (player && player != self.observedPlayer) {
        [self attachPlayerObserver];
        [self generateThumbFramesIfNeeded];
        [self layoutPlayerBar];
    }
    if (!self.observedPlayer) return;
    // 播放时隐藏控件 (was a dead setting): 3s after playback
    // is running with controls up, drop to filename/no-UI.
    if ([LAAppSettings sharedSettings].hideControlsPlaying &&
        self.observedPlayer.rate > 0 && self.chromeState == 0 &&
        !self.scrubbing && !self.presentedViewController) {
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (self.hideControlsAt <= 0) self.hideControlsAt = now + 3.0;
        else if (now >= self.hideControlsAt) {
            self.hideControlsAt = 0;
            [self setChromeState:
                [LAAppSettings sharedSettings].showImmersiveBottomInfo
                    ? 1 : 2];
        }
    } else {
        self.hideControlsAt = 0;
    }
    [self updatePlayerTimeUI];
}
- (void)playerEnded:(NSNotification *)note {
    AVPlayer *player = [self currentCell].player;
    if (!player) return;
    if (note.object && note.object != player.currentItem) return;
    if ([LAAppSettings sharedSettings].playerLoop) {
        // v5.55: plain seekToTime: is tolerance-based and lands
        // on a nearby keyframe (mid-video on short clips), and
        // setRate before it completes plays from there. Exact
        // zero-tolerance seek, resume only on completion.
        AVPlayerItem *endedItem = player.currentItem;
        __weak typeof(self) weakSelf = self;
        [player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero
            toleranceAfter:kCMTimeZero completionHandler:^(BOOL done) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!done || !strongSelf) return;
                if ([strongSelf currentCell].player != player ||
                    player.currentItem != endedItem) return;
                if (![LAAppSettings sharedSettings].playerLoop) return;
                [player playImmediatelyAtRate:
                    [LAAppSettings sharedSettings].playerRate];
                [strongSelf updatePlayerTimeUI];
            });
        }];
    } else {
        [[self currentCell] pause];
    }
    [self updatePlayerTimeUI];
}
- (void)playerPlayTapped {
    if (![self currentCell].player &&
        [[self currentCell] isVideo]) {
        self.pendingPlayIntent = YES;
        [[self currentCell] setActive:YES];
        [self attachPlayerObserver];
        return;
    }
    [[self currentCell] togglePlayback];
    [self attachPlayerObserver];
    [self updatePlayerTimeUI];
}
- (void)playerMuteTapped {
    self.viewerMuted = !self.viewerMuted;
    AVPlayer *p = [self currentCell].player;
    if (p) p.muted = self.viewerMuted;
    [self updatePlayerTimeUI];
}
- (void)playerSkip:(double)delta {
    AVPlayer *p = [self currentCell].player;
    if (!p) return;
    double dur = CMTimeGetSeconds(p.currentItem.duration);
    double cur = CMTimeGetSeconds(p.currentTime);
    double target = MAX(0, MIN(isfinite(dur) ? dur : cur + delta, cur + delta));
    [p seekToTime:CMTimeMakeWithSeconds(target, NSEC_PER_SEC)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    [self updatePlayerTimeUI];
}
- (void)playerBackTapped { [self playerSkip:-[LAAppSettings sharedSettings].playerSkipSeconds]; }
- (void)playerFwdTapped { [self playerSkip:[LAAppSettings sharedSettings].playerSkipSeconds]; }
- (void)seekToFraction:(CGFloat)frac {
    AVPlayer *p = [self currentCell].player;
    if (!p) return;
    double dur = CMTimeGetSeconds(p.currentItem.duration);
    if (!isfinite(dur) || dur <= 0) return;
    [p seekToTime:CMTimeMakeWithSeconds(frac * dur, NSEC_PER_SEC)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
}
// Frame-accurate scrubbing (v2.9): target times quantise to the
// video's frame grid, seeks are zero-tolerance and coalesced —
// one in flight, latest pending wins — so a slow drag walks
// frame by frame with the picture following exactly, no
// keyframe snapping or blurry tolerant seeks.
- (double)frameDurationForPlayer:(AVPlayer *)p {
    AVAssetTrack *track = [p.currentItem.asset
        tracksWithMediaType:AVMediaTypeVideo].firstObject;
    float fps = track ? track.nominalFrameRate : 0;
    if (fps < 1 || fps > 240) fps = 30;
    return 1.0 / fps;
}
- (void)scrubBegin {
    if (self.scrubbing) return;
    self.scrubbing = YES;
    self.scrubSeekPending = -1;
    AVPlayer *p = [self currentCell].player;
    self.scrubWasPlaying = p && p.rate > 0;
    if (self.scrubWasPlaying) [p pause]; // frame-step on a still
    [self layoutPlayerBar]; // time labels appear
}
- (void)scrubToFraction:(CGFloat)frac {
    AVPlayer *p = [self currentCell].player;
    double dur = p ? CMTimeGetSeconds(p.currentItem.duration) : 0;
    if (!p || !isfinite(dur) || dur <= 0) return;
    double frame = [self frameDurationForPlayer:p];
    double t = llround(frac * dur / frame) * frame;
    t = MAX(0, MIN(dur, t));
    self.scrubTime = t;
    self.scrubFraction = dur > 0 ? t / dur : 0;
    self.progressSlider.value = (float)self.scrubFraction;
    if (self.scrubSeekInFlight) {
        self.scrubSeekPending = t; // coalesce: latest wins
    } else {
        [self issueScrubSeek:t];
    }
    [self updatePlayerTimeUI];
}
- (void)issueScrubSeek:(double)t {
    AVPlayer *p = [self currentCell].player;
    if (!p) { self.scrubSeekInFlight = NO; return; }
    self.scrubSeekInFlight = YES;
    __weak typeof(self) weakSelf = self;
    [p seekToTime:CMTimeMakeWithSeconds(t, NSEC_PER_SEC)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) {
            (void)finished;
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.scrubSeekInFlight = NO;
                double pending = weakSelf.scrubSeekPending;
                weakSelf.scrubSeekPending = -1;
                if (weakSelf.scrubbing && pending >= 0 &&
                    fabs(pending - t) > 0.0005)
                    [weakSelf issueScrubSeek:pending];
            });
        }];
}
- (void)scrubEnd {
    AVPlayer *p = [self currentCell].player;
    BOOL wasPlaying = self.scrubWasPlaying;
    // Clear scrubbing FIRST (v2.21 bug: progress dot stuck
    // after scrubbing). The old code resumed playback while
    // the zero-tolerance seek was still pending and left
    // scrubbing set until after; a late ValueChanged could
    // re-enter scrubBegin, and updatePlayerTimeUI kept
    // suppressing slider updates while scrubbing. Now: clear
    // state, land on the frame, resume in the seek
    // completion, and make sure the display link is alive.
    self.scrubbing = NO;
    self.scrubWasPlaying = NO;
    self.scrubSeekPending = -1;
    self.scrubSeekInFlight = NO;
    if (p) {
        [p.currentItem cancelPendingSeeks];
        __weak typeof(self) weakSelf = self;
        [p seekToTime:CMTimeMakeWithSeconds(self.scrubTime, NSEC_PER_SEC)
            toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
            completionHandler:^(BOOL finished) {
                (void)finished;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (wasPlaying && !weakSelf.scrubbing &&
                        [weakSelf currentCell].player == p)
                        [p playImmediatelyAtRate:
                            [LAAppSettings sharedSettings].playerRate];
                    [weakSelf updatePlayerTimeUI];
                });
            }];
    }
    if (!self.playerLink && self.observedPlayer) {
        self.playerLink = [CADisplayLink displayLinkWithTarget:self
                                                      selector:@selector(playerTick)];
        [self.playerLink addToRunLoop:[NSRunLoop mainRunLoop]
                              forMode:NSRunLoopCommonModes];
    }
    [self layoutPlayerBar];
    [self updatePlayerTimeUI];
}
- (void)sliderChanged:(UISlider *)s {
    // Ignore a late ValueChanged delivered after touch-up:
    // re-entering scrubBegin there re-paused playback and
    // froze the progress dot (v2.21).
    if (!s.tracking && !self.scrubbing) return;
    [self scrubBegin];
    [self scrubToFraction:s.value];
}
- (void)sliderEnded:(UISlider *)s {
    [self scrubToFraction:s.value];
    [self scrubEnd];
}
- (void)thumbScrubbed:(UIGestureRecognizer *)g {
    CGFloat w = self.thumbStrip.bounds.size.width;
    if (w <= 0) return;
    CGFloat frac = MIN(1, MAX(0, [g locationInView:self.thumbStrip].x / w));
    if ([g isKindOfClass:[UITapGestureRecognizer class]]) {
        // Tap-to-seek: frame-quantised, playback state untouched.
        AVPlayer *p = [self currentCell].player;
        double dur = p ? CMTimeGetSeconds(p.currentItem.duration) : 0;
        if (p && isfinite(dur) && dur > 0) {
            double frame = [self frameDurationForPlayer:p];
            double t = MAX(0, MIN(dur, llround(frac * dur / frame) * frame));
            [p seekToTime:CMTimeMakeWithSeconds(t, NSEC_PER_SEC)
                toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
        }
        [self updatePlayerTimeUI];
        return;
    }
    if (g.state == UIGestureRecognizerStateBegan ||
        g.state == UIGestureRecognizerStateChanged) {
        [self scrubBegin];
        [self scrubToFraction:frac];
    }
    if (g.state == UIGestureRecognizerStateEnded ||
        g.state == UIGestureRecognizerStateCancelled) {
        [self scrubToFraction:frac];
        [self scrubEnd];
    }
}
- (void)generateThumbFramesIfNeeded {
    NSString *itemID = self.currentItem[@"id"];
    if (!itemID || [itemID isEqualToString:self.thumbItemID]) return;
    self.thumbItemID = itemID;
    for (UIView *v in [self.thumbStrip.subviews copy])
        if (v != self.thumbPlayhead) [v removeFromSuperview];
    NSURL *url = [[LAStore sharedStore] fileURLForItem:self.currentItem];
    double dur = [self.currentItem[@"duration"] doubleValue];
    // System items have no file URL; use the player item's asset.
    AVAsset *playerAsset = [self.currentItem[@"phAssetID"] length]
        ? [self currentCell].player.currentItem.asset : nil;
    if (dur <= 0 || (!playerAsset &&
        ([self.currentItem[@"phAssetID"] length] || !url))) {
        self.thumbItemID = nil; // retry when the player lands
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVAsset *asset = playerAsset ?: [AVAsset assetWithURL:url];
        AVAssetImageGenerator *gen =
            [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(160, 90);
        gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(1, NSEC_PER_SEC);
        gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(1, NSEC_PER_SEC);
        NSMutableArray<UIImage *> *frames = [NSMutableArray array];
        for (NSInteger i = 0; i < 10; i++) {
            CMTime t = CMTimeMakeWithSeconds(dur * (i + 0.5) / 10, NSEC_PER_SEC);
            CGImageRef cg = [gen copyCGImageAtTime:t actualTime:NULL error:NULL];
            if (cg) { [frames addObject:[UIImage imageWithCGImage:cg]]; CGImageRelease(cg); }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![weakSelf.thumbItemID isEqualToString:itemID]) return;
            for (UIImage *img in frames) {
                UIImageView *iv = [[UIImageView alloc] initWithImage:img];
                iv.contentMode = UIViewContentModeScaleAspectFill;
                iv.clipsToBounds = YES;
                [weakSelf.thumbStrip insertSubview:iv
                                      belowSubview:weakSelf.thumbPlayhead];
            }
            [weakSelf layoutPlayerBar];
        });
    });
}
- (void)saveCurrentFrame {
    // v4.86: the frame lands right after the video in the SAME
    // library/album (creation time = video's + 1ms), never in
    // the local library by default.
    AVPlayer *p = [self currentCell].player;
    NSDictionary *item = self.currentItem;
    NSURL *url = [[LAStore sharedStore] fileURLForItem:item];
    AVAsset *playerAsset = [item[@"phAssetID"] length]
        ? p.currentItem.asset : nil;
    if (!playerAsset && ([item[@"phAssetID"] length] || !url)) {
        LAShowToast(self.view, @"视频尚未就绪");
        return;
    }
    double cur = p ? CMTimeGetSeconds(p.currentTime) : 0;
    double videoCreated = [item[@"createdAt"] doubleValue];
    double frameCreated = videoCreated > 0 ? videoCreated + 0.001 : 0;
    NSString *albumID = item[@"albumId"] ?: @"";
    NSString *phID = item[@"phAssetID"] ?: @"";
    NSString *extPath = item[@"externalPath"] ?: @"";
    NSString *collectionID = self.systemCollectionID;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVAsset *asset = playerAsset ?: [AVAsset assetWithURL:url];
        AVAssetImageGenerator *gen =
            [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        CGImageRef cg = [gen copyCGImageAtTime:
            CMTimeMakeWithSeconds(MAX(0, cur), NSEC_PER_SEC)
            actualTime:NULL error:NULL];
        NSData *jpeg = nil;
        if (cg) {
            jpeg = UIImageJPEGRepresentation(
                [UIImage imageWithCGImage:cg], 0.92);
            CGImageRelease(cg);
        }
        if (!jpeg) {
            dispatch_async(dispatch_get_main_queue(), ^{
                LAShowToast(weakSelf.view, @"保存失败");
            });
            return;
        }
        if (phID.length) {
            // System library: same album (when opened from one),
            // creationDate just after the video's.
            NSString *tmp = [NSTemporaryDirectory()
                stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"%@-frame.jpg",
                        [[NSUUID UUID] UUIDString]]];
            if (![jpeg writeToFile:tmp atomically:YES]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    LAShowToast(weakSelf.view, @"保存失败");
                });
                return;
            }
            NSDictionary *g = @{@"url": [NSURL fileURLWithPath:tmp],
                @"kind": @"image", @"createdAt": @(frameCreated)};
            [LALibraries saveMediaGroups:@[g]
                        toCollectionID:collectionID
                            completion:^(BOOL ok, NSString *msg) {
                [[NSFileManager defaultManager] removeItemAtPath:tmp
                                                           error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{
                    LAShowToast(weakSelf.view,
                        ok ? @"已保存到视频后面" : (msg ?: @"保存失败"));
                    if (ok && weakSelf.onChange) weakSelf.onChange();
                });
            }];
            return;
        }
        if (extPath.length) {
            // External library: write beside the video file with
            // mtime just after the video's; read-only folders fail
            // explicitly instead of falling back to local.
            [LALibraries ensureExternalAccessForPath:extPath];
            NSString *dir = extPath.stringByDeletingLastPathComponent;
            NSString *base = [[extPath.lastPathComponent
                stringByDeletingPathExtension]
                stringByAppendingString:@"-视频帧"];
            NSString *dest = [dir stringByAppendingPathComponent:
                [base stringByAppendingPathExtension:@"jpg"]];
            for (NSInteger n = 2;
                 [[NSFileManager defaultManager] fileExistsAtPath:dest];
                 n++)
                dest = [dir stringByAppendingPathComponent:
                    [[NSString stringWithFormat:@"%@(%ld)", base, (long)n]
                        stringByAppendingPathExtension:@"jpg"]];
            BOOL ok = [jpeg writeToFile:dest atomically:YES];
            if (ok && frameCreated > 0) {
                NSDate *when = [NSDate
                    dateWithTimeIntervalSince1970:frameCreated];
                [[NSFileManager defaultManager] setAttributes:@{
                    NSFileModificationDate: when,
                    NSFileCreationDate: when}
                    ofItemAtPath:dest error:nil];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                LAShowToast(weakSelf.view, ok ? @"已保存到视频后面"
                    : @"外部文件夹只读，无法保存到视频旁");
                if (ok && weakSelf.onChange) weakSelf.onChange();
            });
            return;
        }
        // Local library: same album, createdAt just after video.
        NSString *newID = [[LAStore sharedStore] importImageData:jpeg
            albumID:albumID originalName:@"视频帧.jpg"];
        if (newID && frameCreated > 0)
            [[LAStore sharedStore] setItemID:newID
                                   createdAt:frameCreated];
        dispatch_async(dispatch_get_main_queue(), ^{
            LAShowToast(weakSelf.view,
                newID ? @"已保存到视频后面" : @"保存失败");
            if (newID && weakSelf.onChange) weakSelf.onChange();
        });
    });
}

#pragma mark Player options menu (system UIMenu)

- (NSDictionary *)pItem:(NSString *)title icon:(NSString *)icon key:(NSString *)key
               subtitle:(NSString *)sub check:(BOOL)check chevron:(BOOL)chev
              separator:(BOOL)sep {
    return @{@"title": title ?: @"", @"icon": icon ?: @"", @"key": key ?: @"",
             @"subtitle": sub ?: @"", @"check": @(check),
             @"chevron": @(chev), @"separator": @(sep)};
}
- (NSArray<NSDictionary *> *)playerMenuItems:(NSString *)level {
    LAAppSettings *s = [LAAppSettings sharedSettings];
    NSMutableArray *items = [NSMutableArray array];
    if ([level isEqualToString:@"root"]) {
        [items addObject:[self pItem:@"选项" icon:@"slider.horizontal.3" key:@"options"
            subtitle:nil check:NO chevron:YES separator:NO]];
        [items addObject:[self pItem:@"跳过秒数" icon:@"goforward" key:@"skip"
            subtitle:[NSString stringWithFormat:@"%lds", (long)s.playerSkipSeconds]
            check:NO chevron:YES separator:NO]];
        [items addObject:[self pItem:@"播放速度" icon:@"gauge.with.dots.needle.33percent"
            key:@"speed" subtitle:[NSString stringWithFormat:@"%gx", s.playerRate]
            check:NO chevron:YES separator:NO]];
        [items addObject:[self pItem:s.playerLoop ? @"循环播放" : @"播放一次"
            icon:@"repeat" key:@"loop" subtitle:nil check:s.playerLoop
            chevron:NO separator:YES]];
        [items addObject:[self pItem:@"将视频帧保存为照片" icon:@"photo.badge.plus"
            key:@"saveFrame" subtitle:nil check:NO chevron:NO separator:NO]];
    } else if ([level isEqualToString:@"options"]) {
        [items addObject:[self pItem:@"控制样式" icon:nil key:@"section"
            subtitle:nil check:NO chevron:NO separator:NO]];
        NSArray *names = @[@"自动", @"紧凑", @"全部"];
        for (NSInteger i = 0; i < 3; i++)
            [items addObject:[self pItem:names[i] icon:nil
                key:[NSString stringWithFormat:@"style:%ld", (long)i]
                subtitle:nil check:s.playerControlStyle == i
                chevron:NO separator:NO]];
        [items addObject:[self pItem:@"交换控制位置" icon:nil key:@"swap"
            subtitle:nil check:s.playerSwapControls chevron:NO separator:YES]];
        [items addObject:[self pItem:s.playerThumbSlider ? @"使用进度条" : @"使用缩略图滑动条"
            icon:nil key:@"thumb" subtitle:nil check:NO chevron:NO separator:NO]];
        [items addObject:[self pItem:@"始终显示时间" icon:nil key:@"time"
            subtitle:nil check:s.playerAlwaysShowTime chevron:NO separator:NO]];
    } else if ([level isEqualToString:@"skip"]) {
        for (NSNumber *n in @[@5, @10, @15, @30, @45, @60])
            [items addObject:[self pItem:[NSString stringWithFormat:@"%@s", n]
                icon:nil key:[NSString stringWithFormat:@"skip:%@", n]
                subtitle:nil check:s.playerSkipSeconds == [n integerValue]
                chevron:NO separator:NO]];
    } else if ([level isEqualToString:@"speed"]) {
        for (NSNumber *n in @[@0.1, @0.25, @0.5, @0.75, @1.0, @1.25, @1.5, @2.0, @4.0, @8.0])
            [items addObject:[self pItem:[NSString stringWithFormat:@"%gx", [n doubleValue]]
                icon:nil key:[NSString stringWithFormat:@"rate:%@", n]
                subtitle:nil check:fabs(s.playerRate - [n doubleValue]) < 0.001
                chevron:NO separator:NO]];
    }
    return items;
}
// System UIMenu from the same item data: chevron rows nest,
// check = state, current value = subtitle, separator = inline
// group, the old "section" label row becomes an inline group
// title. Anchor button frame is its 44pt slot in the glass bar;
// the system owns morph/size/position.
- (NSArray<UIMenuElement *> *)playerMenuElementsForLevel:(NSString *)level {
    NSMutableArray<UIMenuElement *> *out = [NSMutableArray array];
    NSMutableArray<UIMenuElement *> *group = nil;
    NSString *groupTitle = nil;
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *item in [self playerMenuItems:level]) {
        NSString *key = item[@"key"];
        if ([key isEqualToString:@"section"]) {
            groupTitle = item[@"title"];
            group = [NSMutableArray array];
            continue;
        }
        UIMenuElement *el;
        if ([item[@"chevron"] boolValue]) {
            el = LAMenuSubmenu(item[@"title"], item[@"icon"],
                               item[@"subtitle"],
                               [self playerMenuElementsForLevel:key]);
        } else {
            el = LAMenuAction(item[@"title"], item[@"icon"], nil,
                              [item[@"check"] boolValue], NO,
                              ^{ [weakSelf applyPlayerMenuKey:key]; });
        }
        if ([item[@"separator"] boolValue] && !group) {
            group = [NSMutableArray arrayWithObject:el];
            groupTitle = nil;
            [out addObject:LAMenuGroup(group)];
        } else if (group) {
            [group addObject:el];
            UIMenu *g = [UIMenu menuWithTitle:groupTitle ?: @""
                                        image:nil identifier:nil
                                      options:UIMenuOptionsDisplayInline
                                     children:[group copy]];
            if (out.count && [out.lastObject isKindOfClass:[UIMenu class]] &&
                ((UIMenu *)out.lastObject).options & UIMenuOptionsDisplayInline)
                out[out.count - 1] = g;
            else
                [out addObject:g];
        } else {
            [out addObject:el];
        }
    }
    return out;
}
- (void)refreshPlayerMenu {
    if (!self.playerMoreBtn) return;
    LAAppSettings *st = [LAAppSettings sharedSettings];
    NSString *sig = [NSString stringWithFormat:@"%ld|%d|%d|%d|%d|%ld|%g",
        (long)st.playerControlStyle, st.playerSwapControls,
        st.playerThumbSlider, st.playerAlwaysShowTime, st.playerLoop,
        (long)st.playerSkipSeconds, st.playerRate];
    if ([sig isEqualToString:self.playerMenuSignature]) return;
    self.playerMenuSignature = sig;
    LAAttachSystemMenu(self.playerMoreBtn,
        [UIMenu menuWithTitle:@"" children:
            [self playerMenuElementsForLevel:@"root"]]);
}
- (void)applyPlayerMenuKey:(NSString *)key {
    LAAppSettings *s = [LAAppSettings sharedSettings];
    if ([key isEqualToString:@"saveFrame"]) {
        [self saveCurrentFrame];
        return;
    }
    if ([key hasPrefix:@"style:"]) s.playerControlStyle = [[key substringFromIndex:6] integerValue];
    else if ([key isEqualToString:@"swap"]) s.playerSwapControls = !s.playerSwapControls;
    else if ([key isEqualToString:@"thumb"]) s.playerThumbSlider = !s.playerThumbSlider;
    else if ([key isEqualToString:@"time"]) s.playerAlwaysShowTime = !s.playerAlwaysShowTime;
    else if ([key isEqualToString:@"loop"]) s.playerLoop = !s.playerLoop;
    else if ([key hasPrefix:@"skip:"]) s.playerSkipSeconds = [[key substringFromIndex:5] integerValue];
    else if ([key hasPrefix:@"rate:"]) {
        s.playerRate = [[key substringFromIndex:5] doubleValue];
        AVPlayer *pl = [self currentCell].player;
        if (pl && pl.rate > 0) pl.rate = s.playerRate;
    }
    LAHapticSelection();
    [self.view setNeedsLayout];
    [self layoutPlayerBar];
    [self generateThumbFramesIfNeeded];
    [self refreshPlayerMenu];
}

- (void)pauseAllCells {
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [self.playerLink invalidate]; self.playerLink = nil;
    if (self.timeObserver && self.observedPlayer)
        [self.observedPlayer removeTimeObserver:self.timeObserver];
    self.timeObserver = nil;
    self.observedPlayer = nil;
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
    if (self.presenting) return 0.42; // v2.93 match fly spring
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
    // Land where the media will actually sit: long media shrink
    // clear of the chrome, so the fly target is that rect, not
    // the full-screen fit (otherwise it jumps on landing).
    CGRect fitRect = [viewer currentMediaDisplayRect];
    if (CGRectIsEmpty(fitRect))
        fitRect = LAAspectFitRect(image.size, container.bounds);

    UIView *backdrop = [[UIView alloc] initWithFrame:container.bounds];
    // Presenting: light keeps the old systemBackground fade;
    // dark fades to the viewer's own backdrop so an explicit
    // white backdrop (or the mask) does not land from black.
    backdrop.backgroundColor = self.presenting && !LAGlobalDarkAppearance()
        ? [UIColor systemBackgroundColor]
        : [viewer backdropColor];
    UIImageView *flyer = [[UIImageView alloc] initWithImage:image];
    flyer.contentMode = UIViewContentModeScaleAspectFill;
    flyer.clipsToBounds = YES;
    flyer.layer.cornerCurve = kCACornerCurveContinuous;

    if (self.presenting) {
        toVC.view.frame = [ctx finalFrameForViewController:toVC];
        backdrop.alpha = 0;
        [container addSubview:backdrop];
        [container addSubview:toVC.view];
        // Viewer bg clear during the flight so backdrop + chrome
        // show through; restored on landing.
        toVC.view.backgroundColor = [UIColor clearColor];
        [viewer prepareAmbientMaskWithImage:image]; // v4.36
        [viewer setContentHiddenForTransition:YES];
        [viewer.view layoutIfNeeded];
        // Now in the window with real safe area: fly straight to
        // the chrome-avoid rect, no full-screen -> shrink on landing.
        fitRect = [viewer currentMediaDisplayRect];
        flyer.frame = cellInContainer;
        flyer.layer.cornerRadius = 8; // grid cell radius -> 0
        [container addSubview:flyer];
        if (itemID && self.owner.willFlyForItemID) self.owner.willFlyForItemID(itemID);
        LAAnimateSpring(0.42, 0.88, 0.25, ^{
            flyer.frame = fitRect;
            // v4.63: land on the long-fit radius, no pop
            flyer.layer.cornerRadius =
                LALongImageFitActive([viewer chromeAvailRect],
                    [viewer.currentItem[@"width"] doubleValue],
                    [viewer.currentItem[@"height"] doubleValue],
                    [viewer.currentItem[@"kind"]
                        isEqualToString:@"video"]) ? 28.0 : 0;
            backdrop.alpha = 1;
        }, ^(BOOL done) {
            [flyer removeFromSuperview];
            [backdrop removeFromSuperview];
            toVC.view.backgroundColor = [viewer backdropColor];
            [viewer setContentHiddenForTransition:NO];
            if (itemID && self.owner.didFinishForItemID) {
                self.owner.didFinishForItemID(itemID);
            }
            [ctx completeTransition:![ctx transitionWasCancelled]];
        });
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
        flyer.layer.cornerRadius = fromPan ? viewer.dismissCornerRadius
            : (LALongImageFitActive([viewer chromeAvailRect],
                [viewer.currentItem[@"width"] doubleValue],
                [viewer.currentItem[@"height"] doubleValue],
                [viewer.currentItem[@"kind"]
                    isEqualToString:@"video"]) ? 28.0 : 0);
        [container addSubview:flyer];
        if (itemID && self.owner.willFlyForItemID) self.owner.willFlyForItemID(itemID);
        void (^flyBack)(void) = ^{
            fromVC.view.alpha = 0;
            LAAnimateSpring(0.36, 0.90, 0.2, ^{
                flyer.frame = cellInContainer;
                flyer.layer.cornerRadius = 8; // back to grid radius
                backdrop.alpha = 0;
            }, ^(BOOL done) {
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
            });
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
        LAViewerViewController *viewer =
            (LAViewerViewController *)toVC;
        [viewer prepareAmbientMaskWithImage:viewer.currentImage];
        toVC.view.alpha = 0;
        [container addSubview:toVC.view];
        LAAnimateSpring(0.25, 1.0, 0, ^{
            toVC.view.alpha = 1;
        }, ^(BOOL done) {
            [ctx completeTransition:![ctx transitionWasCancelled]];
        });
    } else {
        // Same OverFullScreen reparenting trap as the fly-back
        // path: never move toVC.view if it is already on screen.
        if (!toVC.view.superview) {
            [container insertSubview:toVC.view belowSubview:fromVC.view];
        }
        toVC.view.frame = [ctx finalFrameForViewController:toVC];
        toVC.view.alpha = 1;
        toVC.view.userInteractionEnabled = YES;
        LAAnimateSpring(0.25, 1.0, 0, ^{
            fromVC.view.alpha = 0;
        }, ^(BOOL done) {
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
        });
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

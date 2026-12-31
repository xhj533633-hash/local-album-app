#import "RootViewController.h"
#import "LAStore.h"
#import "LAUI.h"
#import "LAPicker.h"
#import "LAViewer.h"
#import "LASettings.h"
#import "LAAppSettings.h"
#import "LALibraries.h"
#import "LAPreviewCache.h"
#import "LADiagnostics.h"
#import "LAFolderPicker.h"
#import "LAWatermarkEditor.h"
#import "LASttn.h"
#import "LAInpaint.h"
#import "WMExporter.h"
#import <CoreImage/CoreImage.h>
#import <PhotosUI/PhotosUI.h>
#import <Photos/Photos.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <AVFoundation/AVFoundation.h>
#import <ReplayKit/ReplayKit.h>
#import <CoreMedia/CoreMedia.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import <os/log.h>
static os_log_t LASwitchLog(void){static os_log_t l;static dispatch_once_t o;dispatch_once(&o,^{l=os_log_create("app.celery2320.parsnip828","switch");});return l;}

// v3.44 sidebar dark text over clear glass (user-confirmed
// preview, left): black semibold text, no stroke/halo.
static void LASidebarSetText(UILabel *label, NSString *text) {
    label.attributedText = nil;
    label.text = text;
}

#pragma mark - Grid cell

@interface LAGridCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *sizeLabel;
@property (nonatomic, strong) UIView *durationBadge;
@property (nonatomic, strong) UILabel *durationIcon;
@property (nonatomic, strong) UILabel *durationText;
@property (nonatomic, copy) NSString *badgeIconText;
@property (nonatomic, assign) NSInteger badgeKind; // 0 none 1 video 2 live 3 gif
@property (nonatomic, strong) UIImageView *liveIcon;
@property (nonatomic, strong) UIImageView *favBadge;
@property (nonatomic, strong) UIImageView *checkBadge;
@property (nonatomic, strong) UIView *selBorder;
@property (nonatomic, strong) UIView *pendingOverlay; // v4.67 待删红罩
@property (nonatomic, strong) UIImageView *pendingTrash;
@property (nonatomic, assign) BOOL pendingDelete;
@property (nonatomic, assign) BOOL cellSelected;
@property (nonatomic, strong, nullable) NSUUID *thumbToken;
@property (nonatomic, copy, nullable) NSString *itemID;
@property (nonatomic, assign) CGFloat aspect; // height / width
@property (nonatomic, assign) NSInteger effLayoutStyle; // v3.25 per-album
@property (nonatomic, assign) BOOL effSquareView;
@property (nonatomic, assign) NSInteger effThumbInfo;
@property (nonatomic, assign) BOOL effBadgeDuration; // v3.76 per-album
@property (nonatomic, assign) CGFloat effThumbCorner; // v3.83 per-album
@property (nonatomic, strong, nullable) AVPlayer *thumbPlayer;
@property (nonatomic, strong, nullable) AVPlayerItem *thumbTemplateItem; // v5.43 current item (KVO/end target)
@property (nonatomic, strong, nullable) AVPlayerLayer *thumbPlayerLayer;
@property (nonatomic, copy, nullable) NSString *thumbPlayingID;
@property (nonatomic, copy, nullable) NSString *thumbPlayingKey; // v5.31 spec key of playing preview
@property (nonatomic, copy, nullable) NSString *thumbRequestedID; // v4.31 scroll: dedupe preview requests
@property (nonatomic, copy, nullable) NSString *thumbRequestedKey; // v5.31 spec key of in-flight request
// v5.46 diagnostics only: thumb start segment timing.
@property (nonatomic, assign) NSTimeInterval diagTrigger;
@property (nonatomic, assign) NSTimeInterval diagBuildDone;
@property (nonatomic, assign) NSTimeInterval diagReady;
@property (nonatomic, copy, nullable) NSString *diagSource;
@property (nonatomic, assign) BOOL diagCacheHit;
@property (nonatomic, assign) NSInteger diagColumns;
@property (nonatomic, assign) BOOL diagReported;
// v5.48: queued start (waiting for a build->ready slot)
// and whether this cell currently occupies a slot.
@property (nonatomic, strong, nullable) AVPlayerItem *thumbQueuedItem;
@property (nonatomic, copy, nullable) NSString *thumbQueuedID;
@property (nonatomic, copy, nullable) NSString *thumbQueuedKey;
@property (nonatomic, assign) BOOL thumbSlotHeld;
@property (nonatomic, assign) NSTimeInterval diagQueueWait;
@property (nonatomic, assign) BOOL diagPoolHit;
@property (nonatomic, copy, nullable) NSString *fitSizeText;
@property (nonatomic, assign) CGFloat fitSizeW;
@property (nonatomic, copy, nullable) NSString *fitDurText;
@property (nonatomic, assign) CGFloat fitDurW;
- (void)startThumbPlayback:(AVPlayerItem *)playerItem itemID:(NSString *)itemID key:(NSString *)key
                diagSource:(NSString *)diagSource diagCacheHit:(BOOL)diagCacheHit
               diagColumns:(NSInteger)diagColumns diagTrigger:(NSTimeInterval)diagTrigger;
- (void)stopThumbPlayback;
- (void)diagFirstFrame; // v5.46 diag
// v5.40: every cell with a live thumbnail player, visible or
// not. Opening the viewer / a sheet / a fullscreen page must
// stop them ALL -- stopping only visibleCells left off-screen
// players (started by a late generation callback) decoding
// underneath.
+ (NSArray<LAGridCell *> *)liveThumbCells;
+ (void)clearThumbStartQueue; // v5.48 stopAll: cancel queued starts
- (void)configureWithItem:(NSDictionary *)item selecting:(BOOL)selecting selected:(BOOL)selected;
- (CGRect)imageRect;
@end

// v5.46 diagnostics only: aggregate thumb-start segment
// timings, one summary line per 20 first frames (no
// per-cell log spam). Segments: trigger->build done,
// build->item ready, ready->layer readyForDisplay.
static NSInteger LADiagN, LADiagHit, LADiagMiss, LADiagDropped;
static NSInteger LADiagSrcWill, LADiagSrcPass, LADiagSrcGen;
static double LADiagSum1, LADiagSum2, LADiagSum3, LADiagSumT;
static double LADiagMax1, LADiagMax2, LADiagMax3, LADiagMaxT;
static NSInteger LADiagPlayersLast, LADiagPlayersMax, LADiagCols;
static double LADiagSumQ, LADiagMaxQ; static NSInteger LADiagPoolHit;
static void LAThumbDiagRecord(NSString *source, BOOL hit,
                              NSInteger cols, NSInteger players,
                              double seg1, double seg2, double seg3,
                              double queueWait, BOOL poolHit) {
    LADiagN++;
    if (hit) LADiagHit++; else LADiagMiss++;
    if ([source isEqualToString:@"willDisplay"]) LADiagSrcWill++;
    else if ([source isEqualToString:@"pass"]) LADiagSrcPass++;
    else LADiagSrcGen++;
    LADiagSum1 += seg1; LADiagSum2 += seg2; LADiagSum3 += seg3;
    double tot = seg1 + seg2 + seg3;
    LADiagSumT += tot;
    LADiagMax1 = MAX(LADiagMax1, seg1);
    LADiagMax2 = MAX(LADiagMax2, seg2);
    LADiagMax3 = MAX(LADiagMax3, seg3);
    LADiagMaxT = MAX(LADiagMaxT, tot);
    LADiagSumQ += queueWait;
    LADiagMaxQ = MAX(LADiagMaxQ, queueWait);
    if (poolHit) LADiagPoolHit++;
    LADiagPlayersLast = players;
    LADiagPlayersMax = MAX(LADiagPlayersMax, players);
    LADiagCols = cols;
    if (LADiagN < 20) return;
    [LADiagnostics log:[NSString stringWithFormat:
        @"thumb start diag n=%ld hit=%ld miss=%ld dropped=%ld "
        @"src(willDisplay/pass/gen)=%ld/%ld/%ld cols=%ld "
        @"players(last/max)=%ld/%ld "
        @"trig->build avg/max=%.0f/%.0fms "
        @"build->ready avg/max=%.0f/%.0fms "
        @"ready->frame avg/max=%.0f/%.0fms "
        @"total avg/max=%.0f/%.0fms "
        @"queue avg/max=%.0f/%.0fms poolHit=%ld/%ld",
        (long)LADiagN, (long)LADiagHit, (long)LADiagMiss,
        (long)LADiagDropped, (long)LADiagSrcWill,
        (long)LADiagSrcPass, (long)LADiagSrcGen,
        (long)LADiagCols, (long)LADiagPlayersLast,
        (long)LADiagPlayersMax,
        LADiagSum1 / LADiagN * 1000, LADiagMax1 * 1000,
        LADiagSum2 / LADiagN * 1000, LADiagMax2 * 1000,
        LADiagSum3 / LADiagN * 1000, LADiagMax3 * 1000,
        LADiagSumT / LADiagN * 1000, LADiagMaxT * 1000,
        LADiagSumQ / LADiagN * 1000, LADiagMaxQ * 1000,
        (long)LADiagPoolHit, (long)LADiagN]];
    LADiagN = LADiagHit = LADiagMiss = LADiagDropped = 0;
    LADiagSrcWill = LADiagSrcPass = LADiagSrcGen = 0;
    LADiagSum1 = LADiagSum2 = LADiagSum3 = LADiagSumT = 0;
    LADiagMax1 = LADiagMax2 = LADiagMax3 = LADiagMaxT = 0;
    LADiagPlayersLast = LADiagPlayersMax = 0;
    LADiagSumQ = LADiagMaxQ = 0; LADiagPoolHit = 0;
}

@implementation LAGridCell
+ (NSHashTable<LAGridCell *> *)liveThumbRegistry {
    static NSHashTable<LAGridCell *> *registry;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        registry = [NSHashTable weakObjectsHashTable];
    });
    return registry;
}
+ (NSArray<LAGridCell *> *)liveThumbCells {
    return [self liveThumbRegistry].allObjects;
}
// v5.48: player reuse pool + start concurrency limit.
// Diag (v5.46/47): build->ready avg 0.7-2.4s with only
// 10-25 players -- decoder sessions queue when a whole
// screenful starts at once. Pool: stopped players return
// paused with NO item (no decoder session held), cap 32.
// Queue: at most 4 starts in build->ready at once; the
// rest wait on their poster. Playing total stays uncapped.
static NSMutableArray<AVPlayer *> *LAThumbPlayerPool;
static NSMutableArray<LAGridCell *> *LAThumbStartQueue;
static NSInteger LAThumbStartsInFlight;
static const NSInteger LAThumbMaxConcurrentStarts = 4;
static const NSInteger LAThumbPlayerPoolCap = 32;
+ (NSMutableArray<AVPlayer *> *)thumbPlayerPool {
    if (!LAThumbPlayerPool)
        LAThumbPlayerPool = [NSMutableArray array];
    return LAThumbPlayerPool;
}
+ (NSMutableArray<LAGridCell *> *)thumbStartQueue {
    if (!LAThumbStartQueue)
        LAThumbStartQueue = [NSMutableArray array];
    return LAThumbStartQueue;
}
+ (void)clearThumbStartQueue {
    for (LAGridCell *cell in [[self thumbStartQueue] copy]) {
        if (cell.diagTrigger > 0 && !cell.diagReported)
            LADiagDropped++;
        cell.diagTrigger = 0;
        cell.thumbQueuedItem = nil;
        cell.thumbQueuedID = nil;
        cell.thumbQueuedKey = nil;
    }
    [[self thumbStartQueue] removeAllObjects];
    // Pool kept: pooled players are paused with no item,
    // so they hold no decoder session under the viewer.
}
- (void)releaseThumbStartSlot {
    if (!self.thumbSlotHeld) return;
    self.thumbSlotHeld = NO;
    if (LAThumbStartsInFlight > 0) LAThumbStartsInFlight--;
    [LAGridCell pumpThumbStartQueue];
}
+ (void)pumpThumbStartQueue {
    while (LAThumbStartsInFlight < LAThumbMaxConcurrentStarts &&
           [self thumbStartQueue].count > 0) {
        LAGridCell *cell = [self thumbStartQueue].firstObject;
        [[self thumbStartQueue] removeObjectAtIndex:0];
        AVPlayerItem *item = cell.thumbQueuedItem;
        NSString *qid = cell.thumbQueuedID;
        NSString *qkey = cell.thumbQueuedKey;
        cell.thumbQueuedItem = nil;
        cell.thumbQueuedID = nil;
        cell.thumbQueuedKey = nil;
        // Recycled / scrolled off while queued: skip.
        if (!item || ![cell.itemID isEqualToString:qid]) {
            if (cell.diagTrigger > 0 && !cell.diagReported)
                LADiagDropped++;
            cell.diagTrigger = 0;
            continue;
        }
        cell.diagQueueWait =
            CACurrentMediaTime() - cell.diagTrigger;
        cell.thumbSlotHeld = YES;
        LAThumbStartsInFlight++;
        [cell buildThumbPlayer:item itemID:qid key:qkey];
    }
}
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
// v3.85: corner must apply the moment the slider moves.
// Previously cornerRadius was only written in
// configureWithItem, so dragging the corner slider changed
// effThumbCorner but nothing on screen until cells were
// reconfigured (e.g. by a spacing change).
- (void)setEffThumbCorner:(CGFloat)effThumbCorner {
    _effThumbCorner = effThumbCorner;
    if (self.imageView &&
        self.imageView.layer.cornerRadius != effThumbCorner) {
        self.imageView.layer.cornerRadius = effThumbCorner;
        self.selBorder.layer.cornerRadius = effThumbCorner;
    }
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _effThumbCorner = 8;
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
        // v2.49: duration/LIVE badge = icon + text in one
        // capsule. At 7-8 columns the icon (▶ / ◉) shrinks and
        // fades out continuously with tile width (pinch-driven,
        // no pop), leaving only the duration / "LIVE"; the
        // capsule is always clamped inside the thumbnail.
        self.durationBadge = [[UIView alloc] init];
        self.durationBadge.backgroundColor =
            [UIColor colorWithWhite:1 alpha:0.92];
        self.durationBadge.layer.cornerRadius = 6;
        self.durationBadge.layer.cornerCurve = kCACornerCurveContinuous;
        self.durationBadge.clipsToBounds = YES;
        [self.contentView addSubview:self.durationBadge];
        self.durationIcon = [[UILabel alloc] init];
        self.durationIcon.font = [UIFont systemFontOfSize:10
                                                   weight:UIFontWeightSemibold];
        self.durationIcon.textColor = [UIColor blackColor];
        self.durationIcon.textAlignment = NSTextAlignmentCenter;
        [self.durationBadge addSubview:self.durationIcon];
        self.durationText = [[UILabel alloc] init];
        self.durationText.font =
            [UIFont monospacedDigitSystemFontOfSize:11
                                             weight:UIFontWeightSemibold];
        self.durationText.textColor = [UIColor blackColor];
        self.durationText.textAlignment = NSTextAlignmentCenter;
        self.durationText.adjustsFontSizeToFitWidth = YES;
        self.durationText.minimumScaleFactor = 0.7;
        self.durationText.lineBreakMode = NSLineBreakByTruncatingTail;
        [self.durationBadge addSubview:self.durationText];
        // v2.50: Live = small ring icon top-left only
        // (benchmark measured ~18pt, inset ~6pt), no capsule.
        self.liveIcon = [[UIImageView alloc]
            initWithImage:LASymbolImage(@"livephoto", 18)];
        self.liveIcon.tintColor = [UIColor whiteColor];
        self.liveIcon.contentMode = UIViewContentModeScaleAspectFit;
        self.liveIcon.layer.shadowColor = [UIColor blackColor].CGColor;
        self.liveIcon.layer.shadowOpacity = 0.45;
        self.liveIcon.layer.shadowRadius = 2;
        self.liveIcon.layer.shadowOffset = CGSizeZero;
        [self.contentView addSubview:self.liveIcon];

        self.favBadge = [[UIImageView alloc] initWithImage:LASymbolImage(@"heart.fill", 14)];
        self.favBadge.tintColor = [UIColor systemRedColor];
        self.favBadge.layer.shadowColor = [UIColor blackColor].CGColor;
        self.favBadge.layer.shadowOpacity = 0.35;
        self.favBadge.layer.shadowRadius = 2;
        self.favBadge.layer.shadowOffset = CGSizeZero;
        [self.contentView addSubview:self.favBadge];

        self.checkBadge = [[UIImageView alloc] init];
        // v2.51: selected = red ring around the photo + red
        // check bottom-right (benchmark fig2), nothing else.
        self.selBorder = [[UIView alloc] init];
        self.selBorder.layer.borderColor = [UIColor systemRedColor].CGColor;
        self.selBorder.layer.borderWidth = 2.5;
        self.selBorder.layer.cornerCurve = kCACornerCurveContinuous;
        self.selBorder.userInteractionEnabled = NO;
        self.selBorder.hidden = YES;
        [self.contentView addSubview:self.selBorder];
        [self.contentView addSubview:self.checkBadge];
        // v4.67 待删: red wash + white trash bottom-left (fig1).
        self.pendingOverlay = [[UIView alloc] init];
        self.pendingOverlay.backgroundColor =
            [[UIColor systemRedColor] colorWithAlphaComponent:0.42];
        self.pendingOverlay.layer.cornerCurve = kCACornerCurveContinuous;
        self.pendingOverlay.userInteractionEnabled = NO;
        self.pendingOverlay.hidden = YES;
        [self.contentView addSubview:self.pendingOverlay];
        self.pendingTrash = [[UIImageView alloc] initWithImage:
            LASymbolImage(@"trash", 20)];
        self.pendingTrash.tintColor = [UIColor whiteColor];
        self.pendingTrash.contentMode = UIViewContentModeCenter;
        self.pendingTrash.layer.shadowColor = [UIColor blackColor].CGColor;
        self.pendingTrash.layer.shadowOpacity = 0.35;
        self.pendingTrash.layer.shadowRadius = 2;
        self.pendingTrash.layer.shadowOffset = CGSizeZero;
        self.pendingTrash.hidden = YES;
        [self.contentView addSubview:self.pendingTrash];
    }
    return self;
}
// The actual photo rect inside the cell box. Natural layouts fit
// the whole photo in (centered, never cropped); square view and
// mosaic fill the box and crop.
- (CGRect)imageRect {
    CGRect b = self.bounds;
    if (self.effSquareView || self.effLayoutStyle == 1) return b;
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
    if (self.thumbPlayerLayer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.thumbPlayerLayer.frame = self.imageView.bounds;
        [CATransaction commit];
    }
    // v4.31 scroll: sizeThatFits per layoutSubviews (every cell,
    // every scroll frame) was main-thread text measurement;
    // cache by text -- width only changes when text does.
    if (![self.fitSizeText isEqualToString:self.sizeLabel.text]) {
        self.fitSizeText = self.sizeLabel.text;
        self.fitSizeW = [self.sizeLabel
            sizeThatFits:CGSizeMake(1000, 18)].width;
    }
    CGFloat sizeW = MIN(self.fitSizeW + 12, MAX(24, r.size.width - 12));
    self.sizeLabel.frame = CGRectMake(r.origin.x + 6,
        MAX(r.origin.y + 2, CGRectGetMaxY(r) - 24), sizeW,
        MIN(18, MAX(10, r.size.height - 8)));
    // Icon presence is a smooth function of thumbnail width:
    // full at >=70pt (<=5 cols), gone at <=54pt (7-8 cols),
    // shrinking/fading between -- pinch drives width every
    // frame, so the transition is continuous, never a pop.
    // v2.50: video 6/7/8 cols (tile <=~62pt) triangle only;
    // duration text shrinks/fades smoothly 76->62pt as pinch
    // narrows tiles, capsule follows, no pop. Live is the
    // separate ring icon; GIF keeps its text capsule.
    CGFloat textT = 1;
    if (self.badgeKind == 1) {
        textT = MIN(MAX((r.size.width - 62) / 14.0, 0), 1);
        textT = textT * textT * (3 - 2 * textT);
    }
    if (![self.durationIcon.text isEqualToString:self.badgeIconText])
        self.durationIcon.text = self.badgeIconText;
    self.durationIcon.alpha = 1;
    self.durationText.alpha = textT;
    if (![self.fitDurText isEqualToString:self.durationText.text]) {
        self.fitDurText = self.durationText.text;
        self.fitDurW = [self.durationText
            sizeThatFits:CGSizeMake(90, 18)].width;
    }
    CGFloat iconW = self.badgeIconText.length ? 14 : 0;
    CGFloat textW = self.fitDurW * textT;
    CGFloat pad = 6;
    CGFloat maxBadgeW = MAX(20, r.size.width - 12);
    // v2.51: triangle-only badge is 18x18 at inset 6 -- exactly
    // the Live icon's size and position (benchmark fig1).
    CGFloat badgeW = self.badgeKind == 1
        ? MIN(18 + textW + (textT > 0 ? pad : 0), maxBadgeW)
        : MIN(iconW + textW + pad * 2, maxBadgeW);
    CGFloat badgeH = MIN(18, MAX(12, r.size.height - 12));
    self.durationBadge.frame = CGRectMake(r.origin.x + 6, r.origin.y + 6,
                                          badgeW, badgeH);
    // v2.52: triangle-only badge is a circle.
    self.durationBadge.layer.cornerRadius =
        (self.badgeKind == 1 && textT <= 0.01) ? badgeH / 2 : 6;
    CGFloat iconX = (self.badgeKind == 1 && textT <= 0.01)
        ? (badgeW - iconW) / 2 : (self.badgeKind == 1 ? 2 : pad - 2);
    self.durationIcon.frame = CGRectMake(iconX, 0, iconW, badgeH);
    self.durationText.frame = CGRectMake(iconX + iconW, 0,
        MAX(0, badgeW - iconX - iconW - 4), badgeH);
    CGFloat liveSize = MIN(18, MAX(12, r.size.width - 12));
    self.liveIcon.frame = CGRectMake(r.origin.x + 6, r.origin.y + 6,
                                     liveSize, liveSize);
    self.favBadge.frame = CGRectMake(
        MAX(r.origin.x, CGRectGetMaxX(r) - 24), r.origin.y + 6, 18, 18);
    if (self.imageView.layer.cornerRadius != self.effThumbCorner)
        self.imageView.layer.cornerRadius = self.effThumbCorner;
    self.selBorder.frame = r;
    self.selBorder.layer.cornerRadius = self.imageView.layer.cornerRadius;
    self.pendingOverlay.frame = r;
    self.pendingOverlay.layer.cornerRadius = self.imageView.layer.cornerRadius;
    self.pendingOverlay.hidden = !self.pendingDelete;
    self.pendingTrash.hidden = !self.pendingDelete;
    CGFloat ptSize = MIN(24, MAX(14, r.size.width * 0.28));
    self.pendingTrash.frame = CGRectMake(r.origin.x + 6,
        MAX(r.origin.y, CGRectGetMaxY(r) - ptSize - 6), ptSize, ptSize);
    if (self.cellSelected) {
        self.checkBadge.frame = CGRectMake(
            MAX(r.origin.x, CGRectGetMaxX(r) - 30),
            MAX(r.origin.y, CGRectGetMaxY(r) - 30), 24, 24);
    } else {
        self.checkBadge.frame = CGRectMake(
            MAX(r.origin.x, CGRectGetMaxX(r) - 30), r.origin.y + 6, 24, 24);
    }
}
- (void)configureWithItem:(NSDictionary *)item selecting:(BOOL)selecting selected:(BOOL)selected {
    self.imageView.layer.cornerRadius = self.effThumbCorner;
    LAStore *store = [LAStore sharedStore];
    // v2.38 flash fix: reconfiguring the SAME item (pinch layout
    // churn recycles/reconfigures cells) must not cancel the
    // in-flight thumb or clear the shown image -- that was the
    // white blink. Only a different item starts a new load.
    BOOL sameItem = [self.itemID isEqualToString:item[@"id"]];
    if (!sameItem) [self stopThumbPlayback];
    // v5.31: same item, new thumb spec (custom/global change):
    // the old preview must not survive reconfiguration.
    if (sameItem && self.thumbPlayer &&
        ![self.thumbPlayingKey isEqualToString:
            [[LAPreviewCache sharedCache] previewKeyForItem:item]]) {
        [self stopThumbPlayback];
        self.thumbRequestedID = nil;
        self.thumbRequestedKey = nil;
    }
    if (!sameItem && self.thumbToken)
        [store cancelThumbnailLoad:self.thumbToken];
    self.itemID = item[@"id"];
    double w = [item[@"width"] doubleValue];
    double h = [item[@"height"] doubleValue];
    self.aspect = (w > 0 && h > 0) ? (CGFloat)(h / w) : 1;
    // v5.42: poster stays under the player layer for the
    // whole session (early behaviour); v5.41 dropped it at
    // first frame and restored it on stop, which churned
    // image reloads on every stop/start cycle.
    if (!sameItem || !self.imageView.image)
        self.imageView.image = [store cachedThumbnailForItem:item];
    // v5.41: a resident smaller-tier poster upgrades when this
    // cell is bigger (pinch to fewer columns); sufficient
    // tier skips the load entirely.
    CGRect posterRect0 = [self imageRect];
    CGFloat posterNeed = MAX(posterRect0.size.width,
                             posterRect0.size.height) *
        [UIScreen mainScreen].nativeScale;
    CGFloat haveLong = self.imageView.image
        ? MAX(self.imageView.image.size.width,
              self.imageView.image.size.height) *
              self.imageView.image.scale
        : 0;
    BOOL posterSufficient = haveLong >=
        MIN(posterNeed, 1024) * 0.9;
    if (!posterSufficient && !sameItem) {
        NSString *itemID = self.itemID;
        __weak typeof(self) weakSelf = self;
        CGRect posterRect = [self imageRect];
        CGFloat posterTarget = MAX(posterRect.size.width,
                                   posterRect.size.height) *
            [UIScreen mainScreen].nativeScale;
        self.thumbToken = [store loadThumbnailForItem:item
                                      targetLongEdge:posterTarget
                                           completion:^(UIImage *image) {
            if (image && [weakSelf.itemID isEqualToString:itemID]) {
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
    switch (self.effThumbInfo) {
        case 1: self.sizeLabel.hidden = YES; break;
        case 2: {
            self.sizeLabel.hidden = NO;
            double ts = [item[@"createdAt"] doubleValue];
            static NSDateFormatter *f;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ f = [[NSDateFormatter alloc] init];
                                    f.dateFormat = @"yyyy-MM-dd"; });
            self.sizeLabel.text = ts > 0
                ? [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]] : @"—";
            break;
        }
        case 3: {
            self.sizeLabel.hidden = NO;
            NSString *nm = item[@"originalName"];
            self.sizeLabel.text = nm.length ? nm : @"…";
            if (!nm.length) [self resolveInfoForItem:item];
            break;
        }
        default: {
            self.sizeLabel.hidden = !settings.badgeFileSize;
            long long sz = [item[@"fileSize"] longLongValue];
            self.sizeLabel.text = sz > 0 ? LAFormatBytes(sz) : @"…";
            if (sz <= 0 && !self.sizeLabel.hidden)
                [self resolveInfoForItem:item];
            break;
        }
    }
    BOOL isLive = [LAStore isLiveItem:item];
    BOOL isGIF = [LAStore isGIFItem:item];
    self.badgeKind = isLive ? 2 : isGIF ? 3 : isVideo ? 1 : 0;
    self.liveIcon.hidden = !isLive || !self.effBadgeDuration;
    self.durationBadge.hidden = !(isVideo || isGIF) ||
                                !self.effBadgeDuration;
    if (isGIF) {
        self.badgeIconText = @"";
        self.durationText.text = @"GIF";
    } else if (isVideo) {
        self.badgeIconText = @"▶";
        self.durationText.text =
            LAFormatDuration([item[@"duration"] doubleValue]);
    } else {
        self.badgeIconText = @"";
        self.durationText.text = @"";
    }
    self.favBadge.hidden = ![item[@"favorite"] boolValue] || selecting ||
        !settings.badgeFavorite;
    self.checkBadge.hidden = !selecting;
    self.cellSelected = selecting && selected;
    self.selBorder.hidden = !self.cellSelected;
    self.imageView.alpha = 1.0;
    if (selecting) {
        self.checkBadge.image = LASymbolImage(
            selected ? @"checkmark.circle.fill" : @"circle", 22);
        self.checkBadge.tintColor = selected ? [UIColor systemRedColor]
                                             : [UIColor colorWithWhite:1 alpha:0.9];
    }
    [self setNeedsLayout];
}
- (void)resolveInfoForItem:(NSDictionary *)item {
    // v2.39: system items carry fileSize 0 / empty name in the
    // grid (per-asset PHAssetResource for thousands was the old
    // stall). Resolve only visible cells, cached, off-main.
    NSString *itemID = self.itemID;
    __weak typeof(self) weakSelf = self;
    void (^apply)(NSString *, long long) = ^(NSString *name, long long size) {
        if (![weakSelf.itemID isEqualToString:itemID]) return;
        if (weakSelf.effThumbInfo == 3 && name.length)
            weakSelf.sizeLabel.text = name;
        else if (weakSelf.effThumbInfo == 0 && size > 0)
            weakSelf.sizeLabel.text = LAFormatBytes(size);
        [weakSelf setNeedsLayout];
    };
    if ([item[@"source"] isEqualToString:@"local"] ||
        !item[@"source"]) {
        // Local record missing size/name: stat the stored file.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSURL *url = [[LAStore sharedStore] fileURLForItem:item];
            NSDictionary *attrs = [[NSFileManager defaultManager]
                attributesOfItemAtPath:url.path error:nil];
            long long size = [attrs[NSFileSize] longLongValue];
            NSString *name = [item[@"originalName"] length]
                ? item[@"originalName"] : url.lastPathComponent;
            dispatch_async(dispatch_get_main_queue(), ^{ apply(name, size); });
        });
    } else {
        [LALibraries resolveInfoForItem:item completion:apply];
    }
}
// v3.10: muted looping thumbnail playback. Poster shows
// under the player layer (aspect-fill, clipped by
// imageView's corner radius), badges untouched.
// v5.44: build synchronously. The v5.42 duration preload
// gate (looper-era need) left newly appearing cells as
// posters until scrolling stopped -- its completion was
// dispatched to the main queue and only ran at settle.
// The single player (v5.43) needs no duration up front,
// and nothing here touches tracks/metadata synchronously.
- (void)startThumbPlayback:(AVPlayerItem *)playerItem itemID:(NSString *)itemID key:(NSString *)key
                diagSource:(NSString *)diagSource diagCacheHit:(BOOL)diagCacheHit
               diagColumns:(NSInteger)diagColumns diagTrigger:(NSTimeInterval)diagTrigger {
    if (!playerItem || ![self.itemID isEqualToString:itemID]) return;
    // v5.31: same item but new spec key must replace the old
    // preview; only same id+key is a continue-playing no-op.
    if ([self.thumbPlayingID isEqualToString:itemID] &&
        [self.thumbPlayingKey isEqualToString:key] && self.thumbPlayer) {
        [self.thumbPlayer play];
        return;
    }
    [self stopThumbPlayback];
    self.diagTrigger = diagTrigger;
    self.diagBuildDone = 0;
    self.diagReady = 0;
    self.diagSource = diagSource;
    self.diagCacheHit = diagCacheHit;
    self.diagColumns = diagColumns;
    self.diagReported = NO;
    self.diagQueueWait = 0;
    self.diagPoolHit = NO;
    playerItem.preferredForwardBufferDuration = 0; // v3.71 local preview file, no buffering wait
    // v5.47: restore 4.54 player config (diag: build->ready
    // avg 0.9-2.4s). Disable audio tracks like 4.54 did.
    for (AVPlayerItemTrack *t in playerItem.tracks)
        if ([t.assetTrack.mediaType isEqualToString:AVMediaTypeAudio])
            t.enabled = NO;
    // v5.48: queue for a build->ready slot (max 4).
    // willDisplay (newly appearing / edge) jumps ahead of
    // pass-sourced entries, keeping FIFO within each class.
    self.thumbQueuedItem = playerItem;
    self.thumbQueuedID = itemID;
    self.thumbQueuedKey = key;
    NSMutableArray<LAGridCell *> *queue =
        [LAGridCell thumbStartQueue];
    if ([diagSource isEqualToString:@"willDisplay"]) {
        NSUInteger idx = 0;
        while (idx < queue.count &&
               [queue[idx].diagSource
                   isEqualToString:@"willDisplay"])
            idx++;
        [queue insertObject:self atIndex:idx];
    } else {
        [queue addObject:self];
    }
    [LAGridCell pumpThumbStartQueue];
}
- (void)buildThumbPlayer:(AVPlayerItem *)playerItem
                  itemID:(NSString *)itemID key:(NSString *)key {
    // v5.43: back to the pre-v5.38 single player (user
    // decision "回退无缝"). One AVPlayer + one item per
    // cell; at the end, seek to zero and play again (see
    // thumbItemDidPlayToEnd:). The looper pre-queued
    // several copies per cell -- dozens of cells meant
    // 100+ queued items competing for decoder sessions.
    // v5.48: prefer a pooled (warm) player.
    NSMutableArray<AVPlayer *> *pool =
        [LAGridCell thumbPlayerPool];
    AVPlayer *player = pool.lastObject;
    if (player) {
        [pool removeLastObject];
        self.diagPoolHit = YES;
        [player replaceCurrentItemWithPlayerItem:playerItem];
    } else {
        player = [AVPlayer playerWithPlayerItem:playerItem];
    }
    player.muted = YES;
    // v5.47: automaticallyWaitsToMinimizeStalling left at
    // system default (YES) like 4.54; setting NO coincided
    // with multi-second build->ready queueing in diag.
    // Keep the last frame up at the end instead of pausing
    // on it; the end handler seeks to zero and resumes, so
    // the seam is a brief hold, never a black frame.
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    self.thumbPlayer = player;
    self.thumbTemplateItem = playerItem;
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(thumbItemDidPlayToEnd:)
               name:AVPlayerItemDidPlayToEndTimeNotification
             object:playerItem];
    self.thumbPlayingID = itemID;
    self.thumbPlayingKey = key;
    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
    layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    layer.frame = self.imageView.bounds;
    [self.imageView.layer addSublayer:layer];
    self.thumbPlayerLayer = layer;
    // v5.31: a preview that fails to load must not wedge the
    // cell as "playing" forever; clear state so the next grid
    // pass can retry / regenerate.
    [playerItem addObserver:self forKeyPath:@"status"
                    options:NSKeyValueObservingOptionNew context:NULL];
    [layer addObserver:self forKeyPath:@"readyForDisplay"
               options:NSKeyValueObservingOptionNew context:NULL];
    [[LAGridCell liveThumbRegistry] addObject:self]; // v5.40
    [player playImmediatelyAtRate:1.0]; // v3.71 no rate ramp wait
    self.diagBuildDone = CACurrentMediaTime(); // v5.46 diag
    if (playerItem.status == AVPlayerItemStatusReadyToPlay) {
        self.diagReady = self.diagBuildDone;
        [self releaseThumbStartSlot]; // v5.48 already ready
    }
    if (layer.readyForDisplay)
        [self diagFirstFrame];
}
// v5.43 loop seam: exact seek to zero, resume on
// completion. Guarded by item/player identity so a cell
// stopped or recycled mid-seek never revives playback.
- (void)thumbItemDidPlayToEnd:(NSNotification *)note {
    AVPlayerItem *item = note.object;
    AVPlayer *player = self.thumbPlayer;
    if (!player || item != self.thumbTemplateItem) return;
    __weak typeof(self) weakSelf = self;
    [item seekToTime:kCMTimeZero
        toleranceBefore:kCMTimeZero
         toleranceAfter:kCMTimeZero
      completionHandler:^(BOOL finished) {
        // v5.44: common modes so the seam resumes mid-scroll.
        CFRunLoopPerformBlock(CFRunLoopGetMain(),
                              kCFRunLoopCommonModes, ^{
            LAGridCell *cell = weakSelf;
            if (!finished || !cell ||
                cell.thumbPlayer != player ||
                cell.thumbTemplateItem != item)
                return;
            [player play]; // v5.47: 4.54 seam resume
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
    }];
}
// v5.46 diagnostics only.
- (void)diagFirstFrame {
    if (self.diagReported || self.diagTrigger <= 0 ||
        self.diagBuildDone <= 0) return;
    self.diagReported = YES;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval ready = self.diagReady > 0
        ? self.diagReady : now;
    LAThumbDiagRecord(self.diagSource, self.diagCacheHit,
                      self.diagColumns,
                      (NSInteger)[LAGridCell liveThumbCells].count,
                      self.diagBuildDone - self.diagTrigger,
                      ready - self.diagBuildDone,
                      now - ready,
                      self.diagQueueWait, self.diagPoolHit);
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if ([keyPath isEqualToString:@"readyForDisplay"] &&
        object == self.thumbPlayerLayer &&
        ((AVPlayerLayer *)object).readyForDisplay) {
        [self releaseThumbStartSlot]; // v5.48 safety
        [self diagFirstFrame]; // v5.46 diag
        return;
    }
    if ([keyPath isEqualToString:@"status"] &&
        object == self.thumbTemplateItem &&
        ((AVPlayerItem *)object).status == AVPlayerItemStatusReadyToPlay) {
        if (self.diagReady <= 0) // v5.46 diag
            self.diagReady = CACurrentMediaTime();
        [self releaseThumbStartSlot]; // v5.48
        return;
    }
    if ([keyPath isEqualToString:@"status"] &&
        object == self.thumbTemplateItem &&
        ((AVPlayerItem *)object).status == AVPlayerItemStatusFailed) {
        // v5.41: dead/corrupt cached file leaves the index
        // so the next pass regenerates instead of retrying.
        [[LAPreviewCache sharedCache]
            notePreviewPlaybackFailedForKey:self.thumbPlayingKey];
        [self stopThumbPlayback];
        self.thumbRequestedID = nil;
        self.thumbRequestedKey = nil;
    }
}
- (void)stopThumbPlayback {
    if (self.diagTrigger > 0 && !self.diagReported &&
        (self.thumbPlayer || self.thumbQueuedItem))
        LADiagDropped++; // v5.46 diag: stopped before 1st frame
    self.diagTrigger = 0;
    // v5.48: cancel queued start, free slot.
    [[LAGridCell thumbStartQueue] removeObject:self];
    self.thumbQueuedItem = nil;
    self.thumbQueuedID = nil;
    self.thumbQueuedKey = nil;
    [self releaseThumbStartSlot];
    [[LAGridCell liveThumbRegistry] removeObject:self]; // v5.40
    if (!self.thumbPlayer) {
        self.thumbPlayingID = nil;
        self.thumbPlayingKey = nil;
        return;
    }
    @try {
        [self.thumbTemplateItem removeObserver:self
                                    forKeyPath:@"status"];
    } @catch (NSException *e) {}
    @try {
        [self.thumbPlayerLayer removeObserver:self
                                   forKeyPath:@"readyForDisplay"];
    } @catch (NSException *e) {}
    [[NSNotificationCenter defaultCenter]
        removeObserver:self
                  name:AVPlayerItemDidPlayToEndTimeNotification
                object:self.thumbTemplateItem];
    self.thumbTemplateItem = nil;
    [self.thumbPlayer pause];
    [self.thumbPlayer replaceCurrentItemWithPlayerItem:nil];
    [self.thumbPlayerLayer removeFromSuperlayer];
    self.thumbPlayerLayer = nil;
    // v5.48: return player to pool (paused, no item =
    // no decoder session held); over cap, destroy.
    NSMutableArray<AVPlayer *> *pool =
        [LAGridCell thumbPlayerPool];
    if ((NSInteger)pool.count < LAThumbPlayerPoolCap)
        [pool addObject:self.thumbPlayer];
    self.thumbPlayer = nil;
    self.thumbPlayingID = nil;
    self.thumbPlayingKey = nil;
}
// v4.62: selection ring is a CGColor snapshot of systemRed
// (light/dark reds differ); re-resolve on trait flips. All
// other cell badges sit on media and keep their colours.
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle)
        self.selBorder.layer.borderColor =
            [[UIColor systemRedColor]
                resolvedColorWithTraitCollection:
                    self.traitCollection].CGColor;
}
- (void)prepareForReuse {
    [super prepareForReuse];
    [self stopThumbPlayback];
    if (self.thumbToken) {
        [[LAStore sharedStore] cancelThumbnailLoad:self.thumbToken];
        self.thumbToken = nil;
    }
    self.itemID = nil;
    self.thumbRequestedID = nil;
    self.thumbRequestedKey = nil;
    self.imageView.image = nil;
    self.imageView.alpha = 1.0;
    self.alpha = 1.0;
    self.transform = CGAffineTransformIdentity;
    [self.layer removeAllAnimations];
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
@property (nonatomic, assign) BOOL landscapeSpan2; // v3.08 横屏图占两列
@property (nonatomic, assign) CGFloat horizontalSpacing; // v4.47 左右距离
@property (nonatomic, assign) CGFloat verticalSpacing; // v4.47 上下距离
@property (nonatomic, assign) CGFloat inset;
@property (nonatomic, assign) CGFloat columnWidthOverride; // pinch preview, 0=auto
@property (nonatomic, strong) NSArray<NSNumber *> *aspects; // h/w
@property (nonatomic, assign) CGSize contentSize;
@property (nonatomic, assign) CGRect footerFrame;
@property (nonatomic, copy, nullable) NSString *layoutSignature;
// v2.44: frames live in a C array; layoutAttributes objects
// are created ONLY for the visible rect. prepareLayout is a
// pure C loop (aspects precomputed into a C float array), so
// a pinch frame relayouts the real grid at 120Hz without
// O(library) ObjC work or cell churn -- the benchmark way:
// continuous column width, every tile travels to its slot.
@property (nonatomic, strong, nullable) NSData *framesData;
@property (nonatomic, assign) NSInteger framesCount;
@property (nonatomic, strong, nullable) NSData *aspectData;
- (CGRect)frameForItem:(NSInteger)item;
@end

@implementation LANaturalGridLayout
- (instancetype)init {
    self = [super init];
    if (self) { _columns = 4; _horizontalSpacing = 8; _verticalSpacing = 8; _inset = 12; _aspects = @[]; }
    return self;
}
- (void)setAspects:(NSArray<NSNumber *> *)aspects {
    if (_aspects == aspects) return;
    _aspects = aspects;
    NSMutableData *d = [NSMutableData dataWithLength:
        sizeof(float) * MAX(1, (NSInteger)aspects.count)];
    float *f = d.mutableBytes;
    for (NSInteger i = 0; i < (NSInteger)aspects.count; i++) {
        double a = [aspects[i] doubleValue];
        if (!(a > 0) || !isfinite(a)) a = 1;
        f[i] = (float)MAX(0.3, MIN(2.6, a));
    }
    self.aspectData = d;
    self.layoutSignature = nil;
}
- (CGFloat)aspectAt:(NSInteger)i {
    if (self.square) return 1;
    if (i < 0 || i >= (NSInteger)self.aspects.count) return 1;
    return ((const float *)self.aspectData.bytes)[i];
}
- (CGRect)frameForItem:(NSInteger)item {
    if (item < 0 || item >= self.framesCount) return CGRectZero;
    return ((const CGRect *)self.framesData.bytes)[item];
}
// v3.08 横屏图占两列 (switch: LAAppSettings.landscapeSpan2).
// All span logic lives in this helper + the two branches marked
// v3.08 in computeFramesForColumns: -- delete those and the
// feature is gone. Applies to 网格 (0) and 瀑布流 (3) only;
// 马赛克 already spans, 自然 keeps its fixed box, square view
// never spans. Aspect is h/w, so w/h >= 4:3 means aspect <= 0.75 (v3.09).
// Kind-agnostic: photo / video / Live all feed the same aspect
// array, so landscape media of every kind spans alike.
- (BOOL)span2ActiveForColumns:(NSInteger)cols {
    return self.landscapeSpan2 && !self.square && cols >= 4 &&
           (self.style == 0 || self.style == 3);
}
- (NSInteger)spanForItem:(NSInteger)i active:(BOOL)active {
    return (active && [self aspectAt:i] <= 0.75) ? 2 : 1;
}
- (CGFloat)computeFramesForColumns:(NSInteger)cols colW:(CGFloat)colW
                              base:(NSInteger)base
                              into:(CGRect *)frames count:(NSInteger)count {
    CGFloat width = self.collectionView.bounds.size.width;
    CGFloat y = 4;
    if (self.style == 3) { // 瀑布流
        CGFloat *colY = malloc(sizeof(CGFloat) * MAX(1, cols));
        for (NSInteger c = 0; c < cols; c++) colY[c] = y;
        BOOL spanActive = [self span2ActiveForColumns:cols]; // v3.08
        for (NSInteger i = 0; i < count; i++) {
            if ([self spanForItem:base + i active:spanActive] == 2) {
                // v3.08: widest tile takes the adjacent column
                // pair whose taller side is lowest; the shorter
                // side's gap is filled by later 1-column tiles
                // via the shortest-column rule below.
                NSInteger col = 0;
                for (NSInteger c = 1; c + 1 < cols; c++)
                    if (MAX(colY[c], colY[c + 1]) <
                        MAX(colY[col], colY[col + 1])) col = c;
                CGFloat w = colW * 2 + self.horizontalSpacing;
                CGFloat h = w * [self aspectAt:base + i];
                CGFloat top = MAX(colY[col], colY[col + 1]);
                frames[i] = CGRectMake(
                    self.inset + col * (colW + self.horizontalSpacing),
                    top, w, h);
                colY[col] = colY[col + 1] =
                    top + h + self.verticalSpacing;
                continue;
            }
            NSInteger col = 0;
            for (NSInteger c = 1; c < cols; c++)
                if (colY[c] < colY[col]) col = c;
            CGFloat h = colW * [self aspectAt:base + i];
            frames[i] = CGRectMake(
                self.inset + col * (colW + self.horizontalSpacing),
                colY[col], colW, h);
            colY[col] += h + self.verticalSpacing;
        }
        y = 4;
        for (NSInteger c = 0; c < cols; c++) y = MAX(y, colY[c]);
        free(colY);
    } else if (self.style == 1) { // 马赛克
        // v2.43: C bitmap instead of NSMutableArray<NSNumber> --
        // exact first-fit placement, but simulating thousands
        // of items (pinch overlay, prepareLayout) stays <1ms
        // instead of tens of ms of NSNumber boxing.
        NSInteger unitCols = MAX(3, cols);
        CGFloat unit = (width - self.inset * 2 -
                        self.horizontalSpacing * (unitCols - 1)) / unitCols;
        static const NSInteger pattern[12][2] = {
            {2,2},{1,1},{1,1},{1,2},{1,1},{2,1},
            {1,1},{1,1},{1,1},{2,2},{1,1},{1,1}};
        NSInteger capRows = 64, rows = 0;
        uint8_t *grid = calloc(capRows * unitCols, 1);
        for (NSInteger i = 0; i < count; i++) {
            NSInteger sw = MIN(pattern[(base + i) % 12][0], unitCols);
            NSInteger sh = pattern[(base + i) % 12][1];
            if (self.square) { sw = 1; sh = 1; }
            NSInteger placedRow = -1, placedCol = 0;
            for (NSInteger r = 0; placedRow < 0; r++) {
                while (rows < r + sh) {
                    if (rows == capRows) {
                        capRows *= 2;
                        grid = realloc(grid, capRows * unitCols);
                        memset(grid + rows * unitCols, 0,
                               (capRows - rows) * unitCols);
                    }
                    rows++;
                }
                for (NSInteger c = 0; c + sw <= unitCols && placedRow < 0; c++) {
                    BOOL free_ = YES;
                    for (NSInteger dr = 0; dr < sh && free_; dr++)
                        for (NSInteger dc = 0; dc < sw && free_; dc++)
                            if (grid[(r + dr) * unitCols + c + dc]) free_ = NO;
                    if (free_) { placedRow = r; placedCol = c; }
                }
            }
            for (NSInteger dr = 0; dr < sh; dr++)
                for (NSInteger dc = 0; dc < sw; dc++)
                    grid[(placedRow + dr) * unitCols + placedCol + dc] = 1;
            frames[i] = CGRectMake(
                self.inset + placedCol * (unit + self.horizontalSpacing),
                4 + placedRow * (unit + self.verticalSpacing),
                sw * unit + (sw - 1) * self.horizontalSpacing,
                sh * unit + (sh - 1) * self.verticalSpacing);
        }
        free(grid);
        y = 4 + rows * (unit + self.verticalSpacing);
    } else if (self.style == 0 &&
               [self span2ActiveForColumns:cols]) { // v3.08 网格跨列
        // Row-wise packing: a span-2 tile that would land on the
        // last column wraps to the next row, leaving a 1-column
        // hole; the next 1-column tile backfills the earliest
        // hole （补位填洞）, so no gap survives unless the library
        // ends on span-2 tiles. Row heights are finalised after
        // assignment (a backfilled tile can grow its row), then
        // y is accumulated in a second pass. Pure C arrays, same
        // pinch-frame budget as the plain grid.
        NSInteger *itemRow = malloc(sizeof(NSInteger) * count);
        NSInteger *itemCol = malloc(sizeof(NSInteger) * count);
        CGFloat *rowH = calloc(MAX(1, count), sizeof(CGFloat));
        NSInteger *holeRow = malloc(sizeof(NSInteger) * count);
        NSInteger *holeCol = malloc(sizeof(NSInteger) * count);
        NSInteger holeHead = 0, holeTail = 0;
        NSInteger row = 0, col = 0, rows = 0;
        for (NSInteger i = 0; i < count; i++) {
            NSInteger span = [self spanForItem:base + i active:YES];
            NSInteger r, c;
            if (span == 1 && holeHead < holeTail) {
                r = holeRow[holeHead]; c = holeCol[holeHead++];
            } else if (col + span <= cols) {
                r = row; c = col; col += span;
                if (col == cols) { row++; col = 0; }
            } else { // span 2 at last column: wrap, leave hole
                holeRow[holeTail] = row; holeCol[holeTail++] = col;
                row++; r = row; c = 0; col = span;
            }
            CGFloat w = span * colW + (span - 1) * self.horizontalSpacing;
            CGFloat h = w * [self aspectAt:base + i];
            itemRow[i] = r; itemCol[i] = c;
            frames[i] = CGRectMake(
                self.inset + c * (colW + self.horizontalSpacing),
                0, w, h); // y filled below
            if (h > rowH[r]) rowH[r] = h;
            if (r + 1 > rows) rows = r + 1;
        }
        CGFloat *rowY = malloc(sizeof(CGFloat) * MAX(1, rows));
        CGFloat acc = y;
        for (NSInteger r = 0; r < rows; r++) {
            rowY[r] = acc;
            acc += rowH[r] + self.verticalSpacing;
        }
        for (NSInteger i = 0; i < count; i++)
            frames[i].origin.y = rowY[itemRow[i]];
        free(itemRow); free(itemCol); free(rowH);
        free(holeRow); free(holeCol); free(rowY);
        y = acc;
    } else { // 网格 (0) / 自然 (2)
        CGFloat rowY = y;
        for (NSInteger rowStart = 0; rowStart < count; rowStart += cols) {
            NSInteger n = MIN(cols, count - rowStart);
            CGFloat rowH = 0;
            for (NSInteger j = 0; j < n; j++) {
                CGFloat h = self.style == 2 ? colW * 1.08
                    : colW * [self aspectAt:base + rowStart + j];
                rowH = MAX(rowH, h);
            }
            for (NSInteger j = 0; j < n; j++) {
                CGFloat h = self.style == 2 ? colW * 1.08
                    : colW * [self aspectAt:base + rowStart + j];
                frames[rowStart + j] = CGRectMake(
                    self.inset + j * (colW + self.horizontalSpacing),
                    rowY, colW, h);
            }
            rowY += rowH + self.verticalSpacing;
        }
        y = rowY;
    }
    return y;
}
- (void)prepareLayout {
    [super prepareLayout];
    NSString *sig = [NSString stringWithFormat:
        @"%.2f|%ld|%ld|%d|%d|%.1f|%.1f|%.1f|%.2f|%ld|%p",
        self.collectionView.bounds.size.width, (long)self.columns,
        (long)self.style, self.square, self.landscapeSpan2,
        self.horizontalSpacing, self.verticalSpacing, self.inset,
        self.columnWidthOverride,
        (long)[self.collectionView numberOfItemsInSection:0],
        (void *)self.aspects];
    if ([sig isEqualToString:self.layoutSignature] && self.framesData)
        return;
    self.layoutSignature = sig;
    NSInteger count = [self.collectionView numberOfItemsInSection:0];
    CGFloat width = self.collectionView.bounds.size.width;
    if (count == 0) {
        self.framesData = nil;
        self.framesCount = 0;
        self.footerFrame = CGRectMake(0, 12, width, 0);
        self.contentSize = CGSizeMake(width, 12);
        return;
    }
    CGRect *frames = malloc(sizeof(CGRect) * count);
    CGFloat y;
    if (self.columnWidthOverride > 0) {
        // v2.42 interactive layout transition: finger drives a
        // continuous column width; cell frames interpolate
        // between the two neighbouring integer-column layouts
        // (benchmark trajectory: every tile visibly travels to
        // its new slot, overlapping mid-transition). No whole-
        // grid transform.
        CGFloat colsFloat = (width - self.inset * 2 + self.horizontalSpacing) /
                            (self.columnWidthOverride + self.horizontalSpacing);
        colsFloat = MAX(1, MIN(8, colsFloat));
        // v2.46: the snapped target width is floored
        // (columnWidthForColumns:), so colsFloat lands a hair
        // above the integer. Snap it back: the final pinch
        // frame must be geometrically IDENTICAL to the auto
        // layout, or clearing the override at settle-end
        // snaps every tile (the end-of-animation hitch).
        if (fabs(colsFloat - llround(colsFloat)) < 0.025)
            colsFloat = llround(colsFloat);
        NSInteger c0 = (NSInteger)floor(colsFloat);
        NSInteger c1 = (NSInteger)ceil(colsFloat);
        CGFloat t = colsFloat - c0; // 0 at c0, 1 at c1
        if (c0 == c1 || t < 0.001) {
            NSInteger c = MAX(1, c0);
            CGFloat colW = floor((width - self.inset * 2 -
                            self.horizontalSpacing * (c - 1)) / c);
            y = [self computeFramesForColumns:c colW:colW base:0
                                         into:frames count:count];
        } else {
            CGRect *other = malloc(sizeof(CGRect) * count);
            CGFloat colW0 = floor((width - self.inset * 2 -
                             self.horizontalSpacing * (c0 - 1)) / c0);
            CGFloat colW1 = floor((width - self.inset * 2 -
                             self.horizontalSpacing * (c1 - 1)) / c1);
            CGFloat y0 = [self computeFramesForColumns:c0 colW:colW0 base:0
                                                  into:frames count:count];
            CGFloat y1 = [self computeFramesForColumns:c1 colW:colW1 base:0
                                                  into:other count:count];
            // v2.47: regrouping interpolation makes tiles cross
            // each other (worst at 5+ columns, where a row
            // regroup moves many tiles at once) -- visible as
            // overlapping photos mid-pinch. Shrink each tile
            // toward its centre mid-transition (benchmark
            // tiles also pull in while travelling); endpoints
            // t=0/1 are exact, so settle geometry is unchanged.
            CGFloat pull = 1.0 - 0.30 * sin(M_PI * t);
            for (NSInteger i = 0; i < count; i++) {
                CGRect a = frames[i], b = other[i];
                CGFloat w = (a.size.width + (b.size.width - a.size.width) * t) * pull;
                CGFloat h = (a.size.height + (b.size.height - a.size.height) * t) * pull;
                CGFloat cx = CGRectGetMidX(a) + (CGRectGetMidX(b) - CGRectGetMidX(a)) * t;
                CGFloat cy = CGRectGetMidY(a) + (CGRectGetMidY(b) - CGRectGetMidY(a)) * t;
                frames[i] = CGRectMake(cx - w / 2, cy - h / 2, w, h);
            }
            y = y0 + (y1 - y0) * t;
            free(other);
        }
    } else {
        NSInteger cols = MAX(1, self.columns);
        CGFloat colW = floor((width - self.inset * 2 -
                              self.horizontalSpacing * (cols - 1)) / cols);
        y = [self computeFramesForColumns:cols colW:colW base:0
                                     into:frames count:count];
    }
    // C frames only; attrs are built per visible rect below.
    self.framesData = [NSData dataWithBytes:frames
                                     length:sizeof(CGRect) * count];
    self.framesCount = count;
    free(frames);
    CGFloat footerH = 64;
    self.footerFrame = CGRectMake(0, y + 8, width, footerH);
    self.contentSize = CGSizeMake(width, y + 8 + footerH + 12);
}
- (CGSize)collectionViewContentSize { return self.contentSize; }
- (NSArray<UICollectionViewLayoutAttributes *> *)layoutAttributesForElementsInRect:(CGRect)rect {
    NSMutableArray *result = [NSMutableArray array];
    // Visible window only: C scan over frames (thousands of
    // rect checks, microseconds), ObjC attrs solely for the
    // intersecting items the collection will actually show.
    const CGRect *frames = (const CGRect *)self.framesData.bytes;
    for (NSInteger i = 0; i < self.framesCount; i++) {
        if (!CGRectIntersectsRect(frames[i], rect)) continue;
        UICollectionViewLayoutAttributes *a =
            [UICollectionViewLayoutAttributes layoutAttributesForCellWithIndexPath:
                [NSIndexPath indexPathForItem:i inSection:0]];
        a.frame = frames[i];
        [result addObject:a];
    }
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
    if (indexPath.item < 0 || indexPath.item >= self.framesCount) return nil;
    UICollectionViewLayoutAttributes *a =
        [UICollectionViewLayoutAttributes layoutAttributesForCellWithIndexPath:indexPath];
    a.frame = [self frameForItem:indexPath.item];
    return a;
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
    // v3.41: system-library items have no file URL; load via
    // PHImageManager (poster + full image / AVPlayerItem).
    if ([item[@"phAssetID"] length]) {
        NSInteger shown = self.index;
        PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
            @[item[@"phAssetID"]] options:nil].firstObject;
        __weak typeof(self) weakSelf = self;
        if (asset && isVideo) {
            PHVideoRequestOptions *vo = [[PHVideoRequestOptions alloc] init];
            vo.networkAccessAllowed = YES;
            [[PHImageManager defaultManager]
                requestPlayerItemForVideo:asset options:vo
                resultHandler:^(AVPlayerItem *pi, NSDictionary *info) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!pi || weakSelf.index != shown) return;
                    [weakSelf.player pause];
                    [weakSelf.playerLayer removeFromSuperlayer];
                    weakSelf.player = [AVPlayer playerWithPlayerItem:pi];
                    weakSelf.playerLayer = [AVPlayerLayer
                        playerLayerWithPlayer:weakSelf.player];
                    weakSelf.playerLayer.videoGravity =
                        AVLayerVideoGravityResizeAspect;
                    weakSelf.playerLayer.frame = weakSelf.view.bounds;
                    [weakSelf.view.layer insertSublayer:weakSelf.playerLayer
                        above:weakSelf.imageView.layer];
                    if (!weakSelf.paused) [weakSelf.player play];
                });
            }];
        } else if (asset) {
            PHImageRequestOptions *io = [[PHImageRequestOptions alloc] init];
            io.networkAccessAllowed = YES;
            io.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
            [[PHImageManager defaultManager]
                requestImageForAsset:asset
                targetSize:CGSizeMake(1800, 1800)
                contentMode:PHImageContentModeAspectFit options:io
                resultHandler:^(UIImage *img, NSDictionary *info) {
                if (img && weakSelf.index == shown)
                    weakSelf.imageView.image = img;
            }];
        }
        self.imageView.image = poster;
        [self scheduleNext];
        return;
    }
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
@property (nonatomic, strong) UIButton *chevButton; // v4.41 external collapse tap
@property (nonatomic, copy) void (^onChevTap)(void);
@property (nonatomic, assign) BOOL indentRow;
@property (nonatomic, assign) NSInteger indentLevel; // v3.98 external nesting
@property (nonatomic, assign) BOOL rowSelected;
@property (nonatomic, strong) UIView *selCapsule;
@end

@implementation LASidebarCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        // v3.41 selected capsule: inset 8 (table x) / h36 / r14.
        self.selCapsule = [[UIView alloc] init];
        self.selCapsule.layer.cornerRadius = 18; // v3.42
        self.selCapsule.layer.cornerCurve = kCACornerCurveContinuous;
        self.selCapsule.userInteractionEnabled = NO;
        [self.contentView addSubview:self.selCapsule];
        self.iconView = [[UIImageView alloc] init];
        self.iconView.contentMode = UIViewContentModeScaleAspectFill;
        self.iconView.layer.cornerRadius = 8;
        self.iconView.layer.cornerCurve = kCACornerCurveContinuous;
        self.iconView.clipsToBounds = YES;
        [self.contentView addSubview:self.iconView];
        self.nameLabel = [[UILabel alloc] init];
        self.nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]; // v3.44 dark text
        self.nameLabel.adjustsFontForContentSizeCategory = YES;
        // v3.44 black semibold; v4.62 dynamic (light = exact
        // v3.44 black, dark = white over the dark frost).
        self.nameLabel.textColor = LADynamicColor(
            [UIColor blackColor], [UIColor whiteColor]);
        self.nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.nameLabel.numberOfLines =
            [LAAppSettings sharedSettings].sidebarNameLines;
        [self.contentView addSubview:self.nameLabel];
        self.countLabel = [[UILabel alloc] init];
        // Tabular digits in a fixed-width right-aligned frame:
        // count changes update in place, never reflow the row.
        self.countLabel.font =
            [UIFont monospacedDigitSystemFontOfSize:12
                                             weight:UIFontWeightSemibold];
        self.countLabel.adjustsFontForContentSizeCategory = YES;
        // v3.44 darkGray; v4.62 dynamic (light exact, dark
        // white 0.62 -- darkGray would sink into dark frost).
        self.countLabel.textColor = LADynamicColor(
            [UIColor darkGrayColor],
            [UIColor colorWithWhite:1 alpha:0.62]);
        self.countLabel.textAlignment = NSTextAlignmentRight;
        [self.contentView addSubview:self.countLabel];
        self.chevView = [[UIImageView alloc] initWithImage:LASymbolImage(@"chevron.right", 11)];
        self.chevView.tintColor = [UIColor tertiaryLabelColor];
        self.chevView.contentMode = UIViewContentModeCenter;
        [self.contentView addSubview:self.chevView];
        // v4.41: transparent 44pt tap target over the chevron
        // (external folders collapse from here; the row itself
        // still enters the folder grid).
        self.chevButton = [UIButton buttonWithType:UIButtonTypeCustom];
        self.chevButton.hidden = YES;
        [self.chevButton addTarget:self action:@selector(chevTapped)
                  forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:self.chevButton];
    }
    return self;
}
- (void)chevTapped { if (self.onChevTap) self.onChevTap(); }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    // v3.42 benchmark: icon x35 in panel (table x8 + 27), name
    // x67, count right 31 from panel edge, capsule inset 15/37/r18.
    CGFloat x = 27 + (self.indentRow ? 20 : 0) +
        MIN(MAX(self.indentLevel, 0), 6) * 14; // v3.98
    self.iconView.frame = CGRectMake(x, (b.size.height - 28) / 2, 28, 28);
    // Symbol icons unclipped; cover photos
    // (AspectFill) stay clipped to the rounded rect.
    self.iconView.clipsToBounds =
        self.iconView.contentMode == UIViewContentModeScaleAspectFill;
    self.chevView.frame = CGRectMake(b.size.width - 40, (b.size.height - 24) / 2, 24, 24);
    self.chevButton.frame = CGRectMake(b.size.width - 48, 0, 44, b.size.height);
    // v4.41: chevron + count together (external folders) --
    // count shifts left clear of the chevron; folder rows
    // (count hidden) keep their exact old layout.
    BOOL chevCount = !self.chevView.hidden && !self.countLabel.hidden;
    self.countLabel.frame = CGRectMake(b.size.width - (chevCount ? 122 : 98), 0, 76, b.size.height);
    // v3.80 benchmark fig2: cover right edge to name gap
    // ~35px/3 = 12pt (was 4pt, name too close to cover).
    self.nameLabel.frame = CGRectMake(x + 40, 0,
                                      b.size.width - (x + 40) - (chevCount ? 128 : 104), b.size.height);
    self.selCapsule.frame = CGRectMake(7, (b.size.height - 37) / 2,
                                       b.size.width - 14, 37);
    self.selCapsule.backgroundColor = self.rowSelected
        ? [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            return tc.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor colorWithWhite:1 alpha:0.12]
                : [UIColor colorWithWhite:0 alpha:0.07];
        }] : [UIColor clearColor];
}
@end

#pragma mark - Cover picker (v3.79)

// Choose a cover from the album itself: grid of its media,
// tap one = set cover + dismiss. System items load via
// PHImageManager, local items via the store thumbnail.
@interface LACoverPickerViewController : UICollectionViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, copy) void (^onPick)(NSDictionary *item);
@end
@implementation LACoverPickerViewController
- (instancetype)init {
    UICollectionViewFlowLayout *layout =
        [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = 2;
    layout.minimumLineSpacing = 2;
    return [super initWithCollectionViewLayout:layout];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择封面图";
    self.collectionView.backgroundColor =
        [UIColor systemBackgroundColor];
    [self.collectionView registerClass:[UICollectionViewCell class]
        forCellWithReuseIdentifier:@"cover"];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
        target:self action:@selector(cancelTapped)];
}
- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (NSInteger)collectionView:(UICollectionView *)cv
    numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.items.count;
}
- (CGSize)collectionView:(UICollectionView *)cv
    layout:(UICollectionViewLayout *)layout
    sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat w = (cv.bounds.size.width - 6) / 4;
    return CGSizeMake(w, w);
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv
    cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [cv
        dequeueReusableCellWithReuseIdentifier:@"cover"
        forIndexPath:indexPath];
    UIImageView *iv = [cell.contentView viewWithTag:7];
    if (!iv) {
        iv = [[UIImageView alloc] init];
        iv.tag = 7;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        [cell.contentView addSubview:iv];
    }
    iv.frame = cell.contentView.bounds;
    iv.image = nil;
    NSDictionary *item = self.items[indexPath.row];
    cell.contentView.backgroundColor =
        [UIColor secondarySystemBackgroundColor];
    if ([item[@"phAssetID"] length]) {
        PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
            @[item[@"phAssetID"]] options:nil].firstObject;
        if (!asset) return cell;
        PHImageRequestOptions *o = [[PHImageRequestOptions alloc] init];
        o.networkAccessAllowed = NO;
        o.deliveryMode =
            PHImageRequestOptionsDeliveryModeOpportunistic;
        NSInteger row = indexPath.row;
        __weak typeof(self) weakSelf = self;
        [[PHImageManager defaultManager] requestImageForAsset:asset
            targetSize:CGSizeMake(240, 240)
            contentMode:PHImageContentModeAspectFill options:o
            resultHandler:^(UIImage *img, NSDictionary *info) {
                if (!img) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    UICollectionViewCell *c = [weakSelf.collectionView
                        cellForItemAtIndexPath:
                            [NSIndexPath indexPathForRow:row inSection:0]];
                    UIImageView *v = [c.contentView viewWithTag:7];
                    if (v) v.image = img;
                });
            }];
    } else {
        // v4.95: async load (generates+persist poster for
        // scan-imported videos); sync thumbnailForItem left
        // those cells blank in the cover picker.
        iv.image = [[LAStore sharedStore] thumbnailForItem:item];
        if (!iv.image) {
            NSInteger row = indexPath.row;
            __weak typeof(self) weakSelf = self;
            [[LAStore sharedStore] loadThumbnailForItem:item
                completion:^(UIImage *img) {
                    if (!img) return;
                    UICollectionViewCell *c = [weakSelf.collectionView
                        cellForItemAtIndexPath:
                            [NSIndexPath indexPathForRow:row inSection:0]];
                    UIImageView *v = [c.contentView viewWithTag:7];
                    if (v) v.image = img;
                }];
        }
    }
    return cell;
}
- (void)collectionView:(UICollectionView *)cv
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.items[indexPath.row];
    void (^pick)(NSDictionary *) = self.onPick;
    [self dismissViewControllerAnimated:YES completion:^{
        if (pick) pick(item);
    }];
}
@end

#pragma mark - Root

@interface LAEdgeContainerView : UIView
@end
@implementation LAEdgeContainerView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point; (void)event;
    return nil; // touches pass to the grid; blur only
}
@end

// v5.15: batch image watermark removal framing page. First
// selected image, same mask tools as single-image inpaint
// (涂抹/框选/新增选框/清除, normalized coords apply to the
// whole batch), dual landing buttons like the video page:
// 覆盖 N 张 / 另存为新图片.
@interface LABatchInpaintViewController : UIViewController
    <UIScrollViewDelegate>
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) UIScrollView *zoomScroll;
@property (nonatomic, strong) UIView *zoomContent;
@property (nonatomic, assign) CGSize lastZoomSize;
@property (nonatomic, assign) NSInteger count;
@property (nonatomic, copy) void (^onDone)(LAInpaintOverlay *overlay,
                                           BOOL copy);
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) LAInpaintOverlay *overlay;
@property (nonatomic, strong) UIVisualEffectView *toolBar;
@property (nonatomic, strong) UIButton *overwriteButton;
@property (nonatomic, strong) UIButton *saveCopyButton;
@end
@implementation LABatchInpaintViewController
- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)sv {
    return self.zoomContent;
}
- (void)scrollViewDidZoom:(UIScrollView *)sv {
    self.overlay.zoomScale = sv.zoomScale;
}
- (void)zoomDoubleTapped:(UITapGestureRecognizer *)g {
    if (self.zoomScroll.zoomScale > 1.01) {
        [self.zoomScroll setZoomScale:1 animated:YES];
    } else {
        CGPoint p = [g locationInView:self.zoomContent];
        CGFloat w = self.zoomScroll.bounds.size.width / 2.5;
        CGFloat h = self.zoomScroll.bounds.size.height / 2.5;
        [self.zoomScroll zoomToRect:CGRectMake(
            p.x - w / 2, p.y - h / 2, w, h) animated:YES];
    }
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"批量去水印";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    __weak typeof(self) ws = self;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
            target:self action:@selector(cancelTapped)];
    // v5.19: pinch zoom to 50x for precise brush/box work;
    // one finger paints/drags, two fingers pan.
    self.zoomScroll = [[UIScrollView alloc] init];
    self.zoomScroll.minimumZoomScale = 1;
    self.zoomScroll.maximumZoomScale = 50;
    self.zoomScroll.showsVerticalScrollIndicator = NO;
    self.zoomScroll.showsHorizontalScrollIndicator = NO;
    self.zoomScroll.delegate = self;
    self.zoomScroll.panGestureRecognizer.minimumNumberOfTouches = 2;
    self.zoomScroll.delaysContentTouches = NO; // brush tracks finger
    [self.view addSubview:self.zoomScroll];
    self.zoomContent = [[UIView alloc] init];
    [self.zoomScroll addSubview:self.zoomContent];
    self.imageView = [[UIImageView alloc] initWithImage:self.image];
    self.imageView.contentMode = UIViewContentModeScaleAspectFit;
    [self.zoomContent addSubview:self.imageView];
    self.overlay = [[LAInpaintOverlay alloc] init];
    [self.zoomContent addSubview:self.overlay];
    UITapGestureRecognizer *dt = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(zoomDoubleTapped:)];
    dt.numberOfTapsRequired = 2;
    dt.cancelsTouchesInView = NO;
    [self.zoomScroll addGestureRecognizer:dt];
    self.toolBar = LAGlassView(20, NO);
    [self.view addSubview:self.toolBar];
    NSArray *names = @[@"涂抹", @"框选", @"新增选框", @"撤销", @"清除"];
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = 700 + i;
        [b setTitle:names[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14
            weight:UIFontWeightSemibold];
        b.layer.cornerRadius = 10;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        [b addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *a) { [ws toolTapped:i]; }]
            forControlEvents:UIControlEventTouchUpInside];
        [self.toolBar.contentView addSubview:b];
    }
    self.overwriteButton =
        [UIButton buttonWithType:UIButtonTypeSystem];
    [self.overwriteButton setTitle:
        [NSString stringWithFormat:@"覆盖 %ld 张", (long)self.count]
        forState:UIControlStateNormal];
    self.overwriteButton.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    self.overwriteButton.layer.cornerRadius = 14;
    self.overwriteButton.layer.cornerCurve =
        kCACornerCurveContinuous;
    self.overwriteButton.backgroundColor =
        [[UIColor systemBlueColor] colorWithAlphaComponent:0.14];
    [self.overwriteButton addAction:[UIAction
        actionWithHandler:^(__kindof UIAction *a) {
            [ws finishCopy:NO];
        }] forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.overwriteButton];
    self.saveCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.saveCopyButton setTitle:@"另存为新图片"
                     forState:UIControlStateNormal];
    [self.saveCopyButton setTitleColor:[UIColor labelColor]
                          forState:UIControlStateNormal];
    self.saveCopyButton.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    self.saveCopyButton.layer.cornerRadius = 14;
    self.saveCopyButton.layer.cornerCurve = kCACornerCurveContinuous;
    self.saveCopyButton.backgroundColor =
        [UIColor secondarySystemBackgroundColor];
    [self.saveCopyButton addAction:[UIAction
        actionWithHandler:^(__kindof UIAction *a) {
            [ws finishCopy:YES];
        }] forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.saveCopyButton];
    [self refreshTools];
}
- (void)refreshTools {
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [self.toolBar.contentView viewWithTag:700 + i];
        BOOL sel = (i == 0 && !self.overlay.boxMode) ||
                   (i == 1 && self.overlay.boxMode);
        b.backgroundColor = sel ? [UIColor systemBlueColor]
                                : [UIColor clearColor];
        [b setTitleColor:sel ? [UIColor whiteColor]
                             : [UIColor labelColor]
                forState:UIControlStateNormal];
    }
}
- (void)toolTapped:(NSInteger)i {
    if (i == 0) self.overlay.boxMode = NO;
    else if (i == 1) self.overlay.boxMode = YES;
    else if (i == 2) {
        self.overlay.boxMode = YES;
        [self.overlay addBox];
    } else if (i == 3) [self.overlay undoStroke];
    else [self.overlay clearMask];
    [self refreshTools];
}
- (void)finishCopy:(BOOL)copy {
    if (!self.overlay.hasMask) {
        LAShowToast(self.view, @"先涂抹或框选水印");
        return;
    }
    if (self.onDone) self.onDone(self.overlay, copy);
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    CGFloat panelH = 132;
    CGRect area = CGRectMake(safe.origin.x + 12, safe.origin.y + 8,
        safe.size.width - 24,
        safe.size.height - panelH - 16);
    CGSize img = self.image.size;
    CGRect shown = area;
    if (img.width > 0 && img.height > 0) {
        CGFloat k = MIN(area.size.width / img.width,
                        area.size.height / img.height);
        CGSize s = CGSizeMake(img.width * k, img.height * k);
        shown = CGRectMake(
            area.origin.x + (area.size.width - s.width) / 2,
            area.origin.y + (area.size.height - s.height) / 2,
            s.width, s.height);
    }
    self.zoomScroll.frame = area;
    if (!CGSizeEqualToSize(area.size, self.lastZoomSize)) {
        self.lastZoomSize = area.size;
        self.zoomScroll.zoomScale = 1;
        self.zoomScroll.contentOffset = CGPointZero;
        self.zoomScroll.contentSize = area.size;
        self.zoomContent.frame = CGRectMake(0, 0,
            area.size.width, area.size.height);
    }
    CGRect shownInContent = CGRectMake(
        shown.origin.x - area.origin.x,
        shown.origin.y - area.origin.y,
        shown.size.width, shown.size.height);
    self.imageView.frame = shownInContent;
    self.overlay.frame = shownInContent;
    CGFloat barY = CGRectGetMaxY(safe) - panelH;
    self.toolBar.frame = CGRectMake(safe.origin.x + 12, barY,
                                    safe.size.width - 24, 52);
    CGFloat bw = (safe.size.width - 24) / 5;
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [self.toolBar.contentView viewWithTag:700 + i];
        b.frame = CGRectMake(i * bw + 4, 6, bw - 8, 40);
    }
    CGFloat btnY = barY + 64;
    CGFloat half = (safe.size.width - 24 - 12) / 2;
    self.overwriteButton.frame =
        CGRectMake(safe.origin.x + 12, btnY, half, 52);
    self.saveCopyButton.frame =
        CGRectMake(safe.origin.x + 24 + half, btnY, half, 52);
}
@end

// v4.55: local-library batch rename sheet. Template tokens
// {n}序号 {name}原名（不含扩展名）{date}日期（yyyyMMdd，
// 取媒体日期）；扩展名原样保留。重名（与库内其他文件或
// 本批内）自动加 (2)/(3)… 避让，预览即最终名。
@interface LABatchRenameViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) NSArray<NSDictionary *> *items; // grid order
@property (nonatomic, strong) NSSet<NSString *> *takenNames; // lowercase, excl. batch
@property (nonatomic, copy) void (^onDone)(NSDictionary<NSString *, NSString *> *names);
@property (nonatomic, strong) UISegmentedControl *presetSeg;
@property (nonatomic, strong) UITextField *templateField;
@property (nonatomic, strong) UITextField *startField;
@property (nonatomic, strong) UIStepper *digitsStepper;
@property (nonatomic, strong) UILabel *digitsLabel;
@property (nonatomic, strong) UILabel *previewLabel;
@end
@implementation LABatchRenameViewController
- (NSDictionary<NSString *, NSString *> *)plannedNames {
    NSString *tpl = self.templateField.text.length
        ? self.templateField.text : @"{name}";
    NSInteger start = MAX(0, self.startField.text.integerValue);
    NSInteger digits = (NSInteger)self.digitsStepper.value;
    NSMutableSet<NSString *> *taken = [self.takenNames mutableCopy];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyyMMdd";
    NSCharacterSet *bad = [NSCharacterSet
        characterSetWithCharactersInString:@"/:\\"];
    for (NSInteger i = 0; i < (NSInteger)self.items.count; i++) {
        NSDictionary *item = self.items[i];
        NSString *orig = item[@"originalName"] ?: @"";
        NSString *ext = orig.pathExtension;
        NSString *base = [orig stringByDeletingPathExtension];
        if (!base.length) base = @"未命名";
        NSString *num = [NSString stringWithFormat:@"%0*ld",
            (int)digits, (long)(start + i)];
        NSTimeInterval t = [item[@"createdAt"] doubleValue];
        NSString *date = t > 0 ? [fmt stringFromDate:
            [NSDate dateWithTimeIntervalSince1970:t]] : @"";
        NSString *stem = [[tpl stringByReplacingOccurrencesOfString:@"{n}"
            withString:num]
            stringByReplacingOccurrencesOfString:@"{name}" withString:base];
        stem = [stem stringByReplacingOccurrencesOfString:@"{date}"
                                               withString:date];
        stem = [[stem componentsSeparatedByCharactersInSet:bad]
            componentsJoinedByString:@"-"];
        stem = [stem stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!stem.length) stem = base;
        NSString *name = ext.length
            ? [stem stringByAppendingPathExtension:ext] : stem;
        NSInteger suffix = 2;
        while ([taken containsObject:name.lowercaseString]) {
            NSString *s = [NSString stringWithFormat:@"%@ (%ld)",
                stem, (long)suffix++];
            name = ext.length
                ? [s stringByAppendingPathExtension:ext] : s;
        }
        [taken addObject:name.lowercaseString];
        if (item[@"id"]) out[item[@"id"]] = name;
    }
    return out;
}
- (void)refreshPreview {
    self.digitsLabel.text = [NSString stringWithFormat:@"%ld 位",
        (long)self.digitsStepper.value];
    NSDictionary *names = [self plannedNames];
    NSMutableString *text = [NSMutableString string];
    NSInteger show = MIN((NSInteger)self.items.count, 5);
    for (NSInteger i = 0; i < show; i++) {
        NSDictionary *item = self.items[i];
        [text appendFormat:@"%@  →  %@\n",
            item[@"originalName"] ?: @"未命名",
            names[item[@"id"]] ?: @""];
    }
    if (self.items.count > 5)
        [text appendFormat:@"… 共 %lu 项",
            (unsigned long)self.items.count];
    self.previewLabel.text = text;
}
- (UITextField *)fieldWithText:(NSString *)text
                   placeholder:(NSString *)placeholder
                      keyboard:(UIKeyboardType)keyboard {
    UITextField *f = [[UITextField alloc] init];
    f.text = text;
    f.placeholder = placeholder;
    f.borderStyle = UITextBorderStyleRoundedRect;
    f.font = LAFont(UIFontTextStyleBody);
    f.adjustsFontForContentSizeCategory = YES;
    f.keyboardType = keyboard;
    f.autocorrectionType = UITextAutocorrectionTypeNo;
    f.autocapitalizationType = UITextAutocapitalizationTypeNone;
    f.delegate = self;
    f.translatesAutoresizingMaskIntoConstraints = NO;
    [f addTarget:self action:@selector(refreshPreview)
        forControlEvents:UIControlEventEditingChanged];
    return f;
}
- (UILabel *)caption:(NSString *)text {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = LAFont(UIFontTextStyleSubheadline);
    l.adjustsFontForContentSizeCategory = YES;
    l.textColor = [UIColor secondaryLabelColor];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [NSString stringWithFormat:@"批量重命名（%lu 项）",
        (unsigned long)self.items.count];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"取消" style:UIBarButtonItemStylePlain
               target:self action:@selector(cancelTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"重命名" style:UIBarButtonItemStyleDone
               target:self action:@selector(doneTapped)];
    UILabel *tplCap = [self caption:@"命名模板（{n} 序号 · {name} 原名 · {date} 日期）"];
    // 原名+序号后缀 presets (separator variants); picking one
    // fills the template, start/digits stay adjustable below.
    self.presetSeg = [[UISegmentedControl alloc] initWithItems:
        @[@"原名1", @"原名 1", @"原名-1", @"原名_1", @"自定义"]];
    self.presetSeg.selectedSegmentIndex = 1;
    self.presetSeg.translatesAutoresizingMaskIntoConstraints = NO;
    [self.presetSeg addTarget:self action:@selector(presetChanged)
             forControlEvents:UIControlEventValueChanged];
    self.templateField = [self fieldWithText:@"{name} {n}"
        placeholder:@"如 照片 {n}" keyboard:UIKeyboardTypeDefault];
    [self.templateField addTarget:self action:@selector(templateEdited)
                 forControlEvents:UIControlEventEditingChanged];
    UILabel *startCap = [self caption:@"起始序号"];
    self.startField = [self fieldWithText:@"1" placeholder:@"1"
                                 keyboard:UIKeyboardTypeNumberPad];
    UILabel *digitsCap = [self caption:@"序号位数"];
    self.digitsStepper = [[UIStepper alloc] init];
    self.digitsStepper.minimumValue = 1;
    self.digitsStepper.maximumValue = 6;
    self.digitsStepper.value = 3;
    self.digitsStepper.translatesAutoresizingMaskIntoConstraints = NO;
    [self.digitsStepper addTarget:self action:@selector(refreshPreview)
                 forControlEvents:UIControlEventValueChanged];
    self.digitsLabel = [self caption:@""];
    self.digitsLabel.font = [UIFont monospacedDigitSystemFontOfSize:15
        weight:UIFontWeightRegular];
    self.digitsLabel.textColor = [UIColor labelColor];
    UILabel *prevCap = [self caption:@"预览（重名自动加序号避让，扩展名不变）"];
    self.previewLabel = [[UILabel alloc] init];
    self.previewLabel.font = LAFont(UIFontTextStyleFootnote);
    self.previewLabel.textColor = [UIColor labelColor]; // v4.62 explicit (was default)
    self.previewLabel.adjustsFontForContentSizeCategory = YES;
    self.previewLabel.numberOfLines = 0;
    self.previewLabel.translatesAutoresizingMaskIntoConstraints = NO;
    for (UIView *v in @[tplCap, self.presetSeg, self.templateField, startCap,
                        self.startField, digitsCap, self.digitsStepper,
                        self.digitsLabel, prevCap, self.previewLabel])
        [self.view addSubview:v];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [tplCap.topAnchor constraintEqualToAnchor:g.topAnchor constant:20],
        [tplCap.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.presetSeg.topAnchor constraintEqualToAnchor:tplCap.bottomAnchor constant:8],
        [self.presetSeg.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.presetSeg.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.templateField.topAnchor constraintEqualToAnchor:self.presetSeg.bottomAnchor constant:12],
        [self.templateField.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.templateField.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.templateField.heightAnchor constraintEqualToConstant:44],
        [startCap.topAnchor constraintEqualToAnchor:self.templateField.bottomAnchor constant:20],
        [startCap.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.startField.topAnchor constraintEqualToAnchor:startCap.bottomAnchor constant:8],
        [self.startField.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.startField.widthAnchor constraintEqualToConstant:120],
        [self.startField.heightAnchor constraintEqualToConstant:44],
        [digitsCap.topAnchor constraintEqualToAnchor:self.startField.bottomAnchor constant:20],
        [digitsCap.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.digitsStepper.topAnchor constraintEqualToAnchor:digitsCap.bottomAnchor constant:8],
        [self.digitsStepper.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.digitsLabel.centerYAnchor constraintEqualToAnchor:self.digitsStepper.centerYAnchor],
        [self.digitsLabel.leadingAnchor constraintEqualToAnchor:self.digitsStepper.trailingAnchor constant:12],
        [prevCap.topAnchor constraintEqualToAnchor:self.digitsStepper.bottomAnchor constant:24],
        [prevCap.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.previewLabel.topAnchor constraintEqualToAnchor:prevCap.bottomAnchor constant:8],
        [self.previewLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.previewLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
    ]];
    [self refreshPreview];
}
- (void)presetChanged {
    NSArray *tpls = @[@"{name}{n}", @"{name} {n}",
                      @"{name}-{n}", @"{name}_{n}"];
    NSInteger i = self.presetSeg.selectedSegmentIndex;
    if (i >= 0 && i < (NSInteger)tpls.count) {
        self.templateField.text = tpls[i];
        [self refreshPreview];
    }
}
- (void)templateEdited {
    self.presetSeg.selectedSegmentIndex = 4; // 自定义
}
- (BOOL)textFieldShouldReturn:(UITextField *)field {
    [field resignFirstResponder];
    return YES;
}
- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)doneTapped {
    NSDictionary *names = [self plannedNames];
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onDone) self.onDone(names);
    }];
}
@end

@interface RootViewController () <UICollectionViewDataSource, UICollectionViewDelegate,
                                  UICollectionViewDataSourcePrefetching,
                                  UITableViewDataSource, UITableViewDelegate,
                                  UISearchBarDelegate, PHPickerViewControllerDelegate,
                                  UIDocumentPickerDelegate, UIGestureRecognizerDelegate,
                                  UIImagePickerControllerDelegate,
                                  UINavigationControllerDelegate,
                                  UIAdaptivePresentationControllerDelegate>
@property (nonatomic, strong) NSDictionary *scope;
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedIDs;
@property (nonatomic, strong) AVAssetExportSession *batchCropExport; // v5.00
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
@property (nonatomic, strong) NSNumber *previewHorizontalSpacing;
@property (nonatomic, strong) NSNumber *previewVerticalSpacing;
@property (nonatomic, strong) NSNumber *previewSideMargin; // v4.50 nil while sheet open = derived
@property (nonatomic, strong) NSNumber *previewCorner;
@property (nonatomic, strong) UIView *topEdgeContainer;
@property (nonatomic, assign) BOOL topEdgeInstalled;
@property (nonatomic, strong) LANaturalGridLayout *gridLayout;
@property (nonatomic, strong) UIView *selectBar;
// v4.24 selection top corners: select-all (left) / exit (right),
// same 48pt glass circles, shown only while selecting.
@property (nonatomic, strong) UIVisualEffectView *selectAllGlass;
@property (nonatomic, strong) UIButton *selectAllButton;
- (void)refreshSelectionMenu:(UIButton *)button;
- (BOOL)allItemsSelected;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, weak, nullable) LAGridFooterView *countFooter;
@property (nonatomic, strong) UIButton *moreButton;
@property (nonatomic, strong) UIVisualEffectView *pendingDeleteGlass; // v4.67
@property (nonatomic, strong) UIButton *pendingDeleteButton;
@property (nonatomic, strong) UILabel *pendingDeleteBadge;
@property (nonatomic, strong) UIVisualEffectView *pendingRefreshGlass; // v4.69
@property (nonatomic, strong) UIButton *pendingRefreshButton;
@property (nonatomic, strong) NSSet *pendingDeleteKeysCache;
@property (nonatomic, assign) BOOL moreHiddenByTripleTap; // v3.74
@property (nonatomic, assign) BOOL moreHiddenByScroll; // v3.81
@property (nonatomic, assign) BOOL moreHiddenByZoneScroll; // v4.53
@property (nonatomic, assign) NSUInteger moreVisibilityToken;
@property (nonatomic, strong) UIVisualEffectView *albumPill; // v3.72
@property (nonatomic, strong) UILabel *albumPillLabel;
@property (nonatomic, assign) CGPoint albumPillDragStart;
@property (nonatomic, assign) BOOL albumPillSnappedX;
@property (nonatomic, assign) BOOL albumPillSnappedY;
@property (nonatomic, assign) BOOL albumPillDragging;
@property (nonatomic, strong) UIVisualEffectView *scrollTopGlass;
@property (nonatomic, strong) UIVisualEffectView *scrollBottomGlass;
@property (nonatomic, strong) UIButton *scrollTopButton;
@property (nonatomic, strong) UIButton *scrollBottomButton;
@property (nonatomic, assign) CGFloat scrollTrackY;
@property (nonatomic, assign) CGFloat scrollTrackStartY;
@property (nonatomic, assign) NSTimeInterval scrollTrackStartTime;
@property (nonatomic, assign) NSInteger scrollTrackDirection;
@property (nonatomic, strong, nullable) NSTimer *scrollArrowTimer;
@property (nonatomic, assign) BOOL scrollArrowTopShown;
@property (nonatomic, assign) CGPoint scrollArrowDragStart; // v4.32
@property (nonatomic, assign) BOOL scrollArrowDragging; // v4.32
@property (nonatomic, strong) UIButton *importButton;
@property (nonatomic, copy, nullable) NSString *moreMenuSignature;
@property (nonatomic, strong, nullable) UIViewPropertyAnimator *sidebarAnimator;
@property (nonatomic, assign) NSInteger pinchStartColumns;
@property (nonatomic, assign) CGFloat pinchStartColW;
@property (nonatomic, strong) NSIndexPath *pinchAnchorPath;
@property (nonatomic, copy, nullable) NSString *pinchAnchorID;
@property (nonatomic, assign) BOOL pinchActive;
@property (nonatomic, assign) CGFloat pinchAppliedWidth;
@property (nonatomic, assign) CGFloat pinchTargetWidth;
@property (nonatomic, strong, nullable) CADisplayLink *pinchLink;
@property (nonatomic, assign) CFTimeInterval pinchLastTick;
@property (nonatomic, assign) BOOL pinchSettling;
@property (nonatomic, assign) BOOL pinchFinalFrameShown;
@property (nonatomic, assign) NSInteger pinchFinalColumns;
@property (nonatomic, strong, nullable) void (^deferredGridRefresh)(void);
@property (nonatomic, assign) CGPoint pinchAnchorFraction;
@property (nonatomic, assign) CGPoint pinchStartOffset;
@property (nonatomic, assign) CGPoint pinchStartLoc;
@property (nonatomic, assign) CGPoint pinchCurrentLoc; // v4.43 last two-finger centre
@property (nonatomic, assign) CGFloat pinchVelocity; // v4.43
// v3.27 grid delete fill animation (pinch damping reused)
@property (nonatomic, strong, nullable) NSSet *pendingGridDeleteIDs;
@property (nonatomic, assign) BOOL gridDeleteAnimating;
@property (nonatomic, strong, nullable) CADisplayLink *gridDeleteLink;
@property (nonatomic, strong, nullable) NSArray *gridDeleteAnims;
@property (nonatomic, assign) CFTimeInterval gridDeleteLastTick;
@property (nonatomic, assign) CFTimeInterval gridDeleteElapsed;
@property (nonatomic, assign) CGFloat gridDeleteProgress;
@property (nonatomic, assign) CGFloat gridDeleteFinalOffsetY;
@property (nonatomic, weak, nullable) UICollectionViewCell *pressCell;
@property (nonatomic, assign) CGPoint pressStartPoint;
@property (nonatomic, assign) BOOL pressProgressActive;

@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UIVisualEffectView *sidebar;
@property (nonatomic, strong) UIView *segmentCapsule;
@property (nonatomic, assign) NSInteger libraryMode; // 0 local 1 system 2 external
@property (nonatomic, strong) UIView *segmentPill;
@property (nonatomic, strong) NSArray<UIButton *> *segmentButtons;
@property (nonatomic, strong) UIVisualEffectView *sidebarBottomCapsule;
@property (nonatomic, strong) UIButton *sidebarDotsButton;
@property (nonatomic, strong) UIButton *sidebarPlusButton;
@property (nonatomic, strong) UIView *externalEmptyView;
@property (nonatomic, assign) BOOL pickingExternalFolder;
@property (nonatomic, strong, nullable) UIWindow *externalPickerWindow;
@property (nonatomic, strong, nullable) UIViewController *externalFolderPicker;
@property (nonatomic, assign) BOOL pickingExternalFiles;
@property (nonatomic, copy, nullable) NSString *reauthorizingSourceID;
@property (nonatomic, copy, nullable) NSString *pendingImportCollectionID;
@property (nonatomic, copy, nullable) NSString *pendingImportFolderID; // v3.79
@property (nonatomic, strong) UITableView *sidebarTable;
@property (nonatomic, strong) NSArray<UITableView *> *sidebarTables;
@property (nonatomic, strong) NSMutableArray *sidebarLoadedByMode;
@property (nonatomic, strong) NSMutableSet *coverLoadInFlight;
@property (nonatomic, assign) NSInteger pendingRestoreMode;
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
@property (nonatomic, strong, nullable) NSSet<NSString *> *dragBaseSelectedIDs;
@property (nonatomic, strong, nullable) NSMutableSet<NSString *> *dragTouchedIDs;
@property (nonatomic, assign) CGPoint dragTouchInView;
@property (nonatomic, strong, nullable) CADisplayLink *autoScrollLink;
// v4.51 invisible long-press auto-scroll zones (top/bottom
// centre of the grid): direction -1 toward top, +1 toward
// bottom, 0 idle. Separate link from drag-select auto-scroll.
@property (nonatomic, strong, nullable) UILongPressGestureRecognizer *zoneScrollPress;
@property (nonatomic, strong, nullable) CADisplayLink *zoneScrollLink;
@property (nonatomic, assign) NSInteger zoneScrollDirection;
@property (nonatomic, assign) CFTimeInterval zoneScrollLastTick;
@property (nonatomic, assign) NSInteger zoneScrollArrowWasShown; // v4.53: 0 none, 1 top, 2 bottom
// v4.54: auto system recording tied to the zone-scroll session
// (always on, no switch). Capture samples are written to a temp
// MP4 and saved to Photos on stop; an externally started
// recording is never started over or stopped by us.
@property (nonatomic, strong, nullable) AVAssetWriter *zoneRecordWriter;
@property (nonatomic, strong, nullable) AVAssetWriterInput *zoneRecordInput;
@property (nonatomic, strong, nullable) NSURL *zoneRecordURL;
@property (nonatomic, strong, nullable) dispatch_queue_t zoneRecordQueue;
@property (nonatomic, assign) BOOL zoneRecordStarting; // consent/start in flight, scroll deferred
@property (nonatomic, assign) BOOL zoneRecordActive;   // our capture is running
@property (nonatomic, assign) BOOL zoneRecordWanted;   // scroll session still wants the recording
@property (nonatomic, assign) BOOL zoneRecordWriterStarted;
@property (nonatomic, strong) UISelectionFeedbackGenerator *selectionFeedback;
@property (nonatomic, assign) NSTimeInterval backgroundedAt;
@property (nonatomic, assign) BOOL applyingLocalChange;
@property (nonatomic, assign) BOOL pendingScrollPreferredEdge; // v4.49 browse-order edge
@property (nonatomic, assign) NSInteger lastBrowseOrder; // v4.49 flip detection
@property (nonatomic, assign) NSUInteger gridLoadToken;
@property (nonatomic, assign) NSUInteger bottomBarToken;
@property (nonatomic, strong) UIViewPropertyAnimator *bottomBarAnimator;
@property (nonatomic, assign) BOOL bottomBarSelectingState;
@property (nonatomic, assign) BOOL bottomBarStateKnown;
@property (nonatomic, strong) NSMutableArray *sidebarCacheByMode;
@property (nonatomic, strong) NSMutableArray *sidebarSigByMode;
@property (nonatomic, assign) BOOL sidebarRefreshScheduled;
@property (nonatomic, strong) NSMutableDictionary *sidebarMenusByMode;
@property (nonatomic, assign) BOOL externalEmptyCached;
// v2.28 per-library session snapshots (scroll/selection/filter
// never leak across libraries) + PhotoKit dirty flag.
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *librarySessions;
@property (nonatomic, assign) BOOL systemLibraryDirty;
@property (nonatomic, strong, nullable) NSNumber *pendingRestoreOffset;
// v4.42: move-to-local delete anchor. Raw offset restore
// clamped to the top when the post-delete reload ran on an
// invalidated (empty) system cache; anchor on a surviving
// neighbour item + its screen Y instead.
@property (nonatomic, copy, nullable) NSString *pendingAnchorID;
@property (nonatomic, assign) CGFloat pendingAnchorScreenY;
// v4.57: pre-favorites-filter anchor. Filtering shrinks the
// content and clamps the raw offset toward the top; cancelling
// then restored that clamped offset instead of where the user
// was. Capture the first visible item + screen Y + raw offset
// (and the ordered ids, to find a surviving neighbour if the
// anchor was deleted while filtered) before filtering.
@property (nonatomic, copy, nullable) NSString *favAnchorID;
@property (nonatomic, assign) CGFloat favAnchorScreenY;
@property (nonatomic, assign) CGFloat favAnchorOffsetY;
@property (nonatomic, strong, nullable) NSArray<NSString *> *favAnchorOrderedIDs;
@property (nonatomic, assign) NSInteger favAnchorIndex;
@property (nonatomic, strong, nullable) NSDictionary *favAnchorScope;
@property (nonatomic, assign) BOOL favAnchorAtBottom;
@property (nonatomic, strong, nullable) NSDictionary *lastGridScope;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSUUID *> *prefetchTokens;
@property (nonatomic, assign) NSUInteger viewerPreloadToken;
@property (nonatomic, assign) NSUInteger thumbPlayToken;
// v5.40: presentations from the grid (viewer / sheet /
// fullscreen page / alert) suspend thumbnail playback +
// transcoding; depth-counted, resumed when the last one is
// gone. See presentViewController: override.
@property (nonatomic, assign) NSInteger thumbSuspensionDepth;
// v5.40: generation counter for staggered settle starts and
// finger-down suspension resume checks.
@property (nonatomic, assign) NSTimeInterval lastThumbPlayUpdate; // v3.71/v5.42 80ms scroll throttle
// v4.31 scroll: eff* snapshot. Each getter built the scope key
// and re-read the whole overrides dict from defaults; cellForItem
// called five per cell while scrolling. Refreshed on reloadGrid /
// viewWillAppear / spacing-corner preview.
@property (nonatomic, assign) NSInteger effCacheLayout;
@property (nonatomic, assign) BOOL effCacheSquare;
@property (nonatomic, assign) NSInteger effCacheInfo;
@property (nonatomic, assign) BOOL effCacheBadge;
@property (nonatomic, assign) CGFloat effCacheCorner;
@property (nonatomic, assign) BOOL effCacheValid;
@property (nonatomic, assign) NSUInteger countPhotos;
@property (nonatomic, assign) NSUInteger countVideos;
@property (nonatomic, copy, nullable) NSString *titleCoverKey;
@end

@implementation RootViewController

// 隐藏状态栏 setting: grid/sidebar follow it; layout already
// keys off safeAreaInsets.top, which keeps the island clearance
// on Dynamic Island devices when the bar is hidden.
- (BOOL)prefersStatusBarHidden {
    return [LAAppSettings sharedSettings].hideStatusBar;
}

// v4.62 dark appearance: nearly everything here already uses
// semantic/dynamic colours or the LAUI glass factory (which
// rebuilds tint/frost/borders itself on trait flips). The one
// Root-owned snapshot left is the selection bar's shadow
// strength: 0.16 light (unchanged), stronger in dark so the
// forced-regular-glass bar still lifts off the dark grid.
- (void)applySelectionBarShadowForTrait {
    BOOL dark = self.traitCollection.userInterfaceStyle ==
        UIUserInterfaceStyleDark;
    for (NSInteger tag = 30; tag <= 32; tag++)
        [self.selectBar viewWithTag:tag].layer.shadowOpacity =
            dark ? 0.45 : 0.16;
}
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle)
        [self applySelectionBarShadowForTrait];
}

- (NSDictionary *)launchScope {
    // v3.66: 0 所有照片 / 1 上次相册 / 2 最近项目 (default).
    // 最近项目 = all system media sorted by added-to-library time
    // (existing fetch, untouched).
    NSInteger dest = [LAAppSettings sharedSettings].launchDestination;
    if (dest == 0)
        return @{@"type": @"system", @"smart": @"all",
                 @"title": @"所有照片", @"symbol": @"photo.on.rectangle"};
    if (dest == 1) {
        NSString *aid = [LAAppSettings sharedSettings].lastAlbumID;
        NSDictionary *album = aid.length
            ? [[LAStore sharedStore] albumWithID:aid] : nil;
        if (album && ![album[@"private"] boolValue])
            return @{@"type": @"album", @"albumId": aid};
    }
    return @{@"type": @"system", @"smart": @"recent",
             @"title": @"最近项目", @"symbol": @"clock"};
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    // v3.66: launch destination from settings (default 最近项目，
    // sorting untouched: recent still by added-to-library time).
    self.scope = [self launchScope];
    self.selectedIDs = [NSMutableSet set];
    self.dragAnchor = -1;
    self.dragLastIndex = -1;
    self.selectionFeedback = [[UISelectionFeedbackGenerator alloc] init];
    self.libraryMode = [self.scope[@"type"] isEqualToString:@"system"] ? 1 : 0;
    self.librarySessions = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++)
        [self.librarySessions addObject:[NSMutableDictionary dictionary]];
    self.prefetchTokens = [NSMutableDictionary dictionary];
    [self loadSidebarExpansionState]; // v4.85
    self.unlockMode = LAUnlockLocked;
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    self.lastBrowseOrder = settings.browseOrder;
    self.columns = [self effColumns];
    // v2.25 placement: oldest top, newest bottom (benchmark).
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"la_sort_v225"]) {
        settings.sortKey = @"dateAsc";
        [[NSUserDefaults standardUserDefaults] setBool:YES
                                                forKey:@"la_sort_v225"];
    }
    [self syncEffectiveSortKey];

    [[LAStore sharedStore] backfillMissingDimensions];
    [self buildGrid]; // grid first: top bar must sit above it
    [self applyTopEdgeEffect];
    [self buildTopBar];
    [self buildBottomControls];
    [self buildAlbumNamePill]; // v3.72, below sidebar/dim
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
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(systemLibraryChanged)
                                                 name:LALibrariesSystemDidChangeNotification
                                               object:nil];
    [LALibraries startSystemChangeMonitoring];
    [LALibraries consumePendingExternalFolders]; // v3.04 share queue
    [LALibraries recoverImportedExternalFiles]; // v3.06 restore imports
    [self reloadAll];
    self.pendingScrollPreferredEdge = YES;
    // Prefetch system sections in background so the first
    // three-library switch is instant (v2.25).
    if ([LALibraries systemAuthorized])
        [LALibraries refreshSystemSections:nil];
}

// v5.45: gridScrolling gate removed -- willDisplay starts
// cached previews mid-scroll too.
// v5.40: stop EVERY live thumbnail player, not just the
// visible cells (off-screen residue included).
- (void)stopAllThumbPlayback {
    self.thumbPlayToken++;
    [LAGridCell clearThumbStartQueue]; // v5.48
    for (LAGridCell *cell in [LAGridCell liveThumbCells])
        [cell stopThumbPlayback];
}
// v5.40: any presentation from the grid -- viewer, sheet,
// fullscreen page (batch watermark / STTN / editor entry /
// settings / pickers), alert -- stops thumbnail playback
// and suspends preview transcoding for its whole lifetime,
// then resumes and re-starts visible previews at once.
// Previously only the viewer did this; sheets kept playing
// underneath and grid-direct fullscreen pages kept both
// playing and transcoding. Dismissal is detected by polling
// presentedViewController (presentationController.delegate
// may belong to the presented page; polling cannot steal
// it, and a cancelled interactive dismiss simply keeps
// waiting).
- (void)beginThumbSuspension {
    self.thumbSuspensionDepth++;
    [self stopAllThumbPlayback];
    [[LAPreviewCache sharedCache] setSuspended:YES];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf pollThumbSuspensionEnd];
    });
}
- (void)pollThumbSuspensionEnd {
    if (self.presentedViewController) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf pollThumbSuspensionEnd];
        });
        return;
    }
    if (self.thumbSuspensionDepth > 0)
        self.thumbSuspensionDepth--;
    if (self.thumbSuspensionDepth == 0 &&
        self.view.window) {
        [[LAPreviewCache sharedCache] setSuspended:NO];
        [self updateThumbPlayback]; // settle: start at once
    }
}
- (void)presentViewController:(UIViewController *)viewControllerToPresent
                     animated:(BOOL)flag
                   completion:(void (^)(void))completion {
    [self beginThumbSuspension];
    [super presentViewController:viewControllerToPresent
                        animated:flag completion:completion];
}

- (void)viewWillAppear:(BOOL)animated {
    // v5.40: only resume when nothing is presented -- a
    // cancelled interactive dismiss also fires viewWillAppear
    // while the modal is still up.
    if (!self.presentedViewController)
        [[LAPreviewCache sharedCache] setSuspended:NO]; // v5.26
    [self refreshEffCache]; // v4.31 settings may have changed
    [super viewWillAppear:animated];
    [[LAStore sharedStore] reload];
    [self reloadAll];
    // v5.38: entering the album starts previews now, not
    // after the 0.2s settle debounce.
    [self.collection layoutIfNeeded];
    [self updateThumbPlayback];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // v5.41: explicit staggered start on appear -- album
    // entry must not wait for a scroll event to notice the
    // visible thumbnails.
    if (!self.presentedViewController) {
        [self.collection layoutIfNeeded];
        [self updateThumbPlayback];
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopZoneScroll]; // v4.51
    [self stopAllThumbPlayback]; // v5.40 incl. off-screen
}

- (void)storeChanged {
    if (self.pendingGridDeleteIDs || self.gridDeleteAnimating) return;
    static BOOL pending = NO;
    if (pending) return;
    pending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        pending = NO;
        [self reloadAll];
    });
}

- (void)appDidEnterBackground {
    [self stopZoneScroll]; // v4.51
    // v5.40: nothing keeps decoding/transcoding behind the
    // home screen; foreground resumes below.
    [self stopAllThumbPlayback];
    [[LAPreviewCache sharedCache] setSuspended:YES];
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
    // v4.98: re-read the index on foreground. The share
    // extension may have saved new items while backgrounded;
    // without this the main app kept its stale in-memory
    // index and the next save overwrote the extension's
    // records. Also picks up Files-side changes + sync.
    [[LAStore sharedStore] reload];
    // v3.04: folders shared from Files while backgrounded.
    [LALibraries consumePendingExternalFolders];
    [self reloadAll];
    // v5.40: resume what backgrounding suspended, unless a
    // presented page still owns the suspension (its poller
    // resumes when it goes away).
    if (!self.presentedViewController) {
        [[LAPreviewCache sharedCache] setSuspended:NO];
        [self scheduleThumbPlayback];
    }
}
- (void)settingsChanged {
    if (![LAAppSettings sharedSettings].hideDotsOnScroll &&
        self.moreHiddenByScroll) {
        self.moreHiddenByScroll = NO;
        [self applyMoreVisibilityAnimated:YES];
    }
    [self refreshMoreMenu];
    [self scheduleThumbPlayback];
    if (self.applyingLocalChange) return;
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    // v3.08: toggling 横屏图占两列 reflows every row height, so
    // reloadGrid's keep-same-offsetY would land on different
    // photos. Anchor on the first visible item instead: capture
    // its index + intra-tile fraction before, restore after.
    // Only runs when the span switch itself flipped.
    BOOL spanFlipped =
        self.gridLayout.landscapeSpan2 != settings.landscapeSpan2;
    NSInteger anchorItem = -1;
    CGFloat anchorFrac = 0;
    if (spanFlipped && self.items.count > 0) {
        for (NSIndexPath *ip in self.collection.indexPathsForVisibleItems)
            if (anchorItem < 0 || ip.item < anchorItem)
                anchorItem = ip.item;
        if (anchorItem >= 0) {
            CGRect f = [self.gridLayout frameForItem:anchorItem];
            if (f.size.height > 0)
                anchorFrac = MAX(0, MIN(1,
                    (self.collection.contentOffset.y - f.origin.y) /
                    f.size.height));
            else anchorItem = -1;
        }
    }
    // v4.49: flipping 照片页浏览顺序 reverses date order in
    // every library. Land on the new edge (top = newest,
    // bottom = newest) instead of keeping a now-meaningless
    // offset; name/size albums keep their position. Other
    // libraries' saved offsets are stale too: mark unvisited
    // so they open at the preferred edge. 记住滚动位置 keys
    // carry the browse order, so no stale offset is restored.
    BOOL browseFlipped = self.lastBrowseOrder != settings.browseOrder;
    if (browseFlipped) {
        self.lastBrowseOrder = settings.browseOrder;
        for (NSMutableDictionary *session in self.librarySessions) {
            [session removeObjectForKey:@"visited"];
            [session removeObjectForKey:@"offsetY"];
        }
        if (![self.sortKey isEqualToString:@"name"] &&
            ![self.sortKey isEqualToString:@"size"]) {
            self.pendingRestoreOffset = nil;
            self.pendingAnchorID = nil;
            self.pendingScrollPreferredEdge = YES;
        }
    }
    self.columns = [self effColumns];
    [self syncEffectiveSortKey];
    [settings applyAppearanceToWindow:self.view.window];
    [self setNeedsStatusBarAppearanceUpdate];
    [self applyGridSpacing];
    [self.collection.collectionViewLayout invalidateLayout];
    [self reloadAll];
    if (browseFlipped &&
        ![self.sortKey isEqualToString:@"name"] &&
        ![self.sortKey isEqualToString:@"size"])
        [self scrollGridToPreferredEdge];
    if (anchorItem >= 0 && anchorItem < (NSInteger)self.items.count) {
        [self.gridLayout prepareLayout];
        CGRect f = [self.gridLayout frameForItem:anchorItem];
        if (f.size.height > 0) {
            CGFloat maxY = MAX(0, self.gridLayout.contentSize.height -
                               self.collection.bounds.size.height);
            CGFloat oy = MAX(0, MIN(maxY,
                f.origin.y + anchorFrac * f.size.height));
            self.collection.contentOffset = CGPointMake(0, oy);
        }
    }
}

- (void)applySidebarProgress {
    CGFloat p = self.sidebarProgress;
    CGFloat sideW = MIN(280.0, self.view.bounds.size.width - 16); // v3.41
    self.sidebar.transform =
        CGAffineTransformMakeTranslation(-(1.0 - p) * (sideW + 8), 0);
    // Frosted backdrop only in clear-glass mode; regular keeps
    // the plain light dim. Alpha = progress: blur fades in with
    // the slide/pan and reverses on close.
    LASetBackdropFrosted((UIVisualEffectView *)self.dimView,
                         [LAAppSettings sharedSettings].glassStyle == 0);
    self.dimView.alpha = MAX(0, MIN(1, p));
    self.sidebar.accessibilityElementsHidden = p < 0.01;
    CGFloat bgScale = 1.0 - 0.015 * MAX(0, MIN(1, p));
    // Never stomp the pinch transform mid-gesture.
    if (!self.pinchActive)
        self.collection.transform = CGAffineTransformMakeScale(bgScale, bgScale);
}

#pragma mark Layout

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;

    // Grid extends under the floating glass controls; insets keep
    // the first/last rows clear of the glass at rest.
    // bounds+center, never frame: collection carries the sidebar
    // bg-scale transform and frame-under-transform is undefined.
    // Preserve bounds.origin: for a scroll view it IS the
    // contentOffset. Zeroing it here reset the grid to the top
    // on every layout pass -- tapping ... presents a system
    // menu, which triggers layout, so the grid jumped to the
    // top before any menu action ran (v2.31 offset restore in
    // reloadGrid never got a chance; the jump was here).
    self.collection.bounds = CGRectMake(self.collection.contentOffset.x,
                                        self.collection.contentOffset.y,
                                        b.size.width, b.size.height);
    self.collection.center = CGPointMake(b.size.width / 2, b.size.height / 2);
    CGFloat searchH = self.searchVisible ? 64 : 0;
    self.collection.contentInset = UIEdgeInsetsMake(safe.top + 8, 0,
                                                    safe.bottom + 84 + searchH, 0);
    self.collection.verticalScrollIndicatorInsets = self.collection.contentInset;
    self.emptyLabel.frame = CGRectInset(b, 32, 220);

    CGFloat topY = safe.top + 8;
    self.sidebarButtonGlass.frame = CGRectMake(16, topY, 48, 48);
    CGFloat titleX = 76;
    CGFloat titleMaxX = b.size.width - 16;
    self.titleIcon.frame = CGRectMake(titleX, topY + 11, 26, 26);
    self.titleLabel.frame = CGRectMake(titleX + 34, topY,
                                       MAX(40, titleMaxX - titleX - 34), 48);
    self.titleButton.frame = CGRectMake(titleX, topY,
                                        MAX(74, titleMaxX - titleX), 48);
    self.favGlass.frame = CGRectMake(b.size.width - 176, topY, 48, 48);
    self.importGlass.frame = CGRectMake(b.size.width - 120, topY, 48, 48);
    self.selectGlass.frame = CGRectMake(b.size.width - 64, topY, 48, 48);
    // v4.28: select-all moves to the top-right (the old X
    // spot); cancel-selection lives in the capsule centre.
    // bounds+center, never frame -- it carries the slide
    // translation transform while selecting.
    for (UIView *v in @[self.selectAllGlass, self.selectAllButton]) {
        v.bounds = CGRectMake(0, 0, 48, 48);
        v.center = CGPointMake(b.size.width - 16 - 24, topY + 24);
    }

    CGFloat bottomY = b.size.height - safe.bottom - 12 - 56;
    // v3.29: match viewer share circle (measured fig1: 50pt,
    // x=20, bottom flush on safe area) -- was 48pt at x=16,
    // bottom 12 above safe area (fig2: bigger/lower look).
    // bounds+center, never frame: both carry the slide
    // translation transform during the select swap, and
    // setting frame under a transform shifts center to
    // compensate -- the async cell reload after tapping
    // 取消选择 triggered a layout pass mid-slide that
    // dragged the bar up before it slid down (v4.29
    // recording). Same rule as the sidebar / select-all.
    self.moreGlass.bounds = CGRectMake(0, 0, 50, 50);
    self.moreGlass.center = CGPointMake(45,
        b.size.height - safe.bottom - 25);
    // v2.51: multi-select bar = viewer bottom bar geometry:
    // 50 tall flush on safe-area bottom, margins 16.
    self.selectBar.bounds = CGRectMake(0, 0, b.size.width - 32, 50);
    self.selectBar.center = CGPointMake(b.size.width / 2,
        b.size.height - safe.bottom - 25);
    [self layoutSelectBar];
    self.searchBarGlass.frame = CGRectMake(16, bottomY - 64, b.size.width - 32, 52);
    self.searchBarGlass.hidden = !self.searchVisible;
    self.searchBar.frame = self.searchBarGlass.bounds;
    self.importButton.frame = self.importGlass.frame;
    self.moreButton.bounds = self.moreGlass.bounds;
    self.moreButton.center = self.moreGlass.center;
    // v4.67: pending-delete button mirrors the … circle.
    self.pendingDeleteGlass.bounds = CGRectMake(0, 0, 50, 50);
    self.pendingDeleteGlass.center = CGPointMake(b.size.width - 45,
        b.size.height - safe.bottom - 25);
    self.pendingDeleteButton.bounds = self.pendingDeleteGlass.bounds;
    self.pendingDeleteButton.center = self.pendingDeleteGlass.center;
    self.pendingRefreshGlass.bounds = CGRectMake(0, 0, 50, 50);
    self.pendingRefreshGlass.center = CGPointMake(b.size.width / 2,
        b.size.height - safe.bottom - 25);
    self.pendingRefreshButton.bounds = self.pendingRefreshGlass.bounds;
    self.pendingRefreshButton.center = self.pendingRefreshGlass.center;
    [self refreshPendingDeleteButton];
    // v4.31: arrows at the fig1 right-middle circled spot
    // (red annotation measured centre x387pt/y503pt on the
    // 440x956pt screen: 53pt from the right edge, 52.6% of
    // the height), clear of the selection pill. bounds+center:
    // they carry the show/hide translation transform.
    // v4.32: press-hold drag moves the shared spot; the saved
    // bounds fraction wins over the default, clamped on screen.
    // While dragging the pan owns the centre (layout must not
    // fight the finger, same rule as the album pill).
    {
        LAAppSettings *arrowSettings = [LAAppSettings sharedSettings];
        CGPoint arrowCenter;
        if (arrowSettings.scrollArrowCenterX >= 0 &&
            arrowSettings.scrollArrowCenterY >= 0) {
            arrowCenter = CGPointMake(
                arrowSettings.scrollArrowCenterX * b.size.width,
                arrowSettings.scrollArrowCenterY * b.size.height);
        } else {
            arrowCenter = CGPointMake(b.size.width - 53,
                b.size.height * 0.526);
        }
        arrowCenter.x = MAX(8 + 25,
            MIN(b.size.width - 8 - 25, arrowCenter.x));
        arrowCenter.y = MAX(safe.top + 4 + 25,
            MIN(b.size.height - safe.bottom - 4 - 25, arrowCenter.y));
        for (UIView *v in @[self.scrollTopGlass, self.scrollTopButton,
                            self.scrollBottomGlass, self.scrollBottomButton]) {
            v.bounds = CGRectMake(0, 0, 50, 50);
            if (!self.scrollArrowDragging) v.center = arrowCenter;
        }
    }
    self.topEdgeContainer.frame = CGRectMake(0, 0, b.size.width, safe.top + 56);
    [self applyTopEdgeEffect];

    // Floating glass sidebar panel: margins on every side, grid
    // visible (lightly dimmed) around it.
    CGFloat sideW = MIN(280.0, b.size.width - 16); // v3.41 measured
    CGFloat panelY = safe.top; // v3.42 benchmark top 62
    CGFloat panelH = b.size.height - panelY - safe.bottom; // flush
    // v2.26: panel frame FIXED at the open position; progress is
    // a transform translation only. Moving the frame every pan /
    // animation frame forced the liquid-glass layer to redraw
    // its refraction per frame (sidebar + switching stall).
    // bounds+center at the OPEN position, never frame: the panel
    // carries the progress translation transform, and setting
    // frame under a transform shifts center to compensate --
    // every layout pass (reloadData etc.) dragged the closing
    // panel back on screen, so the sidebar could not close
    // (v2.26 regression, user recording).
    self.sidebar.bounds = CGRectMake(0, 0, sideW, panelH);
    self.sidebar.center = CGPointMake(8 + sideW / 2, panelY + panelH / 2);
    self.dimView.frame = b;
    [self applySidebarProgress];
    [self layoutSidebar];
    [self layoutAlbumNamePill]; // v3.72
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
    // Menu anchor lives OUTSIDE the glass container (v2.1 lesson):
    // the system menu morphs from the button frame itself.
    [self.view addSubview:add];
    self.importButton = add;
    // v3.30 sibling sweep: same standalone glass circle + system
    // menu as the grid ... button -- glass on the button so its
    // menu morphs from the circle too.
    if (LAApplyNativeGlassButton(add, @"tray", 20))
        [self.importGlass removeFromSuperview];
    [self refreshImportMenu];

    self.selectGlass = [self glassCircleButton:@"checkmark.circle"
                                        action:@selector(selectTapped)
                                         label:@"选择"];
    self.selectButton = self.selectGlass.contentView.subviews.firstObject;
    self.favGlass.hidden = YES;
    self.importGlass.hidden = YES;
    self.importButton.hidden = YES;
    self.selectGlass.hidden = YES;
    self.selectButton.hidden = YES;

    // v4.28: select-all glass circle at the top-right (old X
    // spot), 48pt at the top-bar inset. Glass sibling with
    // the button above it (editor v4.18 lesson: glyphs inside
    // the glass layer refract and deform). Hidden until
    // selecting; refreshBottomBar slides it with the bar.
    self.selectAllGlass = LAGlassView(24, YES);
    self.selectAllButton = LAIconButtonSized(@"checkmark.circle",
        [UIColor labelColor], 20);
    LAIconButtonSetLabel(self.selectAllButton, @"全选");
    [self.selectAllButton addTarget:self
        action:@selector(selectAllTapped)
        forControlEvents:UIControlEventTouchUpInside];
    for (UIView *v in @[self.selectAllGlass, self.selectAllButton]) {
        v.hidden = YES;
        [self.view addSubview:v];
    }

    self.searchBarGlass = LAGlassView(26, NO);
    self.searchBarGlass.hidden = YES;
    [self.view addSubview:self.searchBarGlass];
    self.searchBar = [[UISearchBar alloc] init];
    self.searchBar.placeholder = @"搜索文件名或备注";
    // v4.62: pin the system-dynamic colours explicitly (same
    // values the search bar defaults to; placeholder/cancel/
    // keyboard already follow the trait).
    self.searchBar.searchTextField.textColor = [UIColor labelColor];
    self.searchBar.tintColor = [UIColor labelColor];
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.backgroundImage = [[UIImage alloc] init];
    self.searchBar.delegate = self;
    [self.searchBarGlass.contentView addSubview:self.searchBar];
}

- (void)refreshImportMenu {
    __weak typeof(self) weakSelf = self;
    LAAttachSystemMenu(self.importButton, [UIMenu menuWithTitle:@""
        children:@[
        LAMenuAction(@"从系统相册导入", @"photo.on.rectangle", nil, NO, NO,
                     ^{ [weakSelf importFromPhotos]; }),
        LAMenuAction(@"从文件导入", @"folder", nil, NO, NO,
                     ^{ [weakSelf importFromFiles]; }),
        LAMenuAction(@"拍照存入", @"camera", nil, NO, NO,
                     ^{ [weakSelf importFromCamera]; }),
        LAMenuAction(@"粘贴剪贴板图片", @"doc.on.clipboard", nil, NO, NO,
                     ^{ [weakSelf importFromClipboard]; }),
    ]]);
}
- (BOOL)scopeReadOnly {
    NSString *t = self.scope[@"type"];
    return [t isEqualToString:@"system"] || [t isEqualToString:@"external"];
}
- (BOOL)scopeSystem {
    return [self.scope[@"type"] isEqualToString:@"system"];
}
- (BOOL)scopeExternal {
    return [self.scope[@"type"] isEqualToString:@"external"];
}
// v3.25: stable per-album key for view overrides, all three
// libraries. Local albums by id, system by collection/smart,
// external by source+subpath, built-in scopes by type.
- (NSString *)scopeViewKeyForScope:(NSDictionary *)sc {
    NSString *type = sc[@"type"] ?: @"all";
    if ([type isEqualToString:@"album"])
        return [@"local:album:" stringByAppendingString:sc[@"albumId"] ?: @""];
    if ([type isEqualToString:@"system"]) {
        if (sc[@"collectionID"])
            return [@"system:col:" stringByAppendingString:sc[@"collectionID"]];
        return [@"system:smart:" stringByAppendingString:sc[@"smart"] ?: @"all"];
    }
    if ([type isEqualToString:@"external"])
        return [NSString stringWithFormat:@"external:%@:%@",
                sc[@"sourceId"] ?: @"", sc[@"subpath"] ?: @""];
    return [@"local:" stringByAppendingString:type];
}
- (NSString *)scopeViewKey {
    return [self scopeViewKeyForScope:self.scope];
}
// v4.49: remembered offsets are per scope AND per browse
// order; an offset saved newest-at-bottom is meaningless
// after flipping to newest-at-top (and vice versa).
- (NSString *)scrollMemoryKeyForScope:(NSDictionary *)scope {
    return [NSString stringWithFormat:@"la_scroll_v449_%@_%ld",
        [self scopeViewKeyForScope:scope],
        (long)[LAAppSettings sharedSettings].browseOrder];
}
- (NSInteger)effLayoutStyle {
    return [[LAAppSettings sharedSettings]
        layoutStyleForScopeKey:[self scopeViewKey]];
}
// v4.39: pinch columns per album; unset follows global default.
- (NSInteger)effColumns {
    return [[LAAppSettings sharedSettings]
        columnsForScopeKey:[self scopeViewKey]];
}
- (BOOL)effSquareView {
    return [[LAAppSettings sharedSettings]
        squareViewForScopeKey:[self scopeViewKey]];
}
- (NSInteger)effThumbInfo {
    return [[LAAppSettings sharedSettings]
        thumbInfoForScopeKey:[self scopeViewKey]];
}
- (BOOL)effBadgeDuration {
    return [[LAAppSettings sharedSettings]
        badgeDurationForScopeKey:[self scopeViewKey]];
}
- (CGFloat)effHorizontalSpacing {
    if (self.previewHorizontalSpacing)
        return self.previewHorizontalSpacing.doubleValue;
    return [[LAAppSettings sharedSettings]
        gridHorizontalSpacingValueForScopeKey:[self scopeViewKey]];
}
- (CGFloat)effVerticalSpacing {
    if (self.previewVerticalSpacing)
        return self.previewVerticalSpacing.doubleValue;
    return [[LAAppSettings sharedSettings]
        gridVerticalSpacingValueForScopeKey:[self scopeViewKey]];
}
- (CGFloat)effSideMargin {
    if (self.previewSideMargin)
        return self.previewSideMargin.doubleValue;
    if (self.previewHorizontalSpacing)
        // Sheet open, margin slider untouched: derive from the
        // preview horizontal spacing, the pre-v4.50 behaviour.
        return MIN(16, MAX(2,
            self.previewHorizontalSpacing.doubleValue + 4));
    return [[LAAppSettings sharedSettings]
        gridSideMarginValueForScopeKey:[self scopeViewKey]];
}
- (CGFloat)effThumbCornerValue {
    if (self.previewCorner) return self.previewCorner.doubleValue;
    return [[LAAppSettings sharedSettings]
        thumbCornerValueForScopeKey:[self scopeViewKey]];
}
- (void)refreshEffCache {
    self.effCacheLayout = [self effLayoutStyle];
    self.effCacheSquare = [self effSquareView];
    self.effCacheInfo = [self effThumbInfo];
    self.effCacheBadge = [self effBadgeDuration];
    self.effCacheCorner = [self effThumbCornerValue];
    self.effCacheValid = YES;
}
- (void)applySpacingCornerPreview:(NSNumber *)horizontal
                         vertical:(NSNumber *)vertical
                       sideMargin:(NSNumber *)sideMargin
                           corner:(NSNumber *)corner {
    // v3.85: spacing changes reflow every row, so keeping the
    // same contentOffset landed on different photos and the
    // grid ran up/down under the finger. Anchor the item
    // nearest the centre of the uncovered area (sheet covers
    // the bottom third) and keep its centre at the same
    // screen Y. Corner-only changes skip layout entirely and
    // just restyle visible cells, so the corner slider is
    // live on its own.
    CGFloat oldH = [self effHorizontalSpacing];
    CGFloat oldV = [self effVerticalSpacing];
    CGFloat oldM = [self effSideMargin];
    self.previewHorizontalSpacing = horizontal;
    self.previewVerticalSpacing = vertical;
    self.previewSideMargin = sideMargin;
    self.previewCorner = corner;
    [self refreshEffCache]; // v4.31 corner preview for new cells
    if (fabs([self effHorizontalSpacing] - oldH) > 0.001 ||
        fabs([self effVerticalSpacing] - oldV) > 0.001 ||
        fabs([self effSideMargin] - oldM) > 0.001) {
        NSInteger anchorItem = -1;
        CGFloat anchorScreenMidY = 0;
        if (self.items.count > 0) {
            CGFloat centreY = self.collection.contentOffset.y +
                self.collection.bounds.size.height / 3.0;
            CGFloat best = CGFLOAT_MAX;
            for (NSIndexPath *ip in
                 [self.collection indexPathsForVisibleItems]) {
                if (ip.item >= (NSInteger)self.items.count) continue;
                CGRect f = [self.gridLayout frameForItem:ip.item];
                if (f.size.height <= 0) continue;
                CGFloat d = fabs(CGRectGetMidY(f) - centreY);
                if (d < best) {
                    best = d;
                    anchorItem = ip.item;
                    anchorScreenMidY = CGRectGetMidY(f) -
                        self.collection.contentOffset.y;
                }
            }
        }
        [self applyGridSpacing];
        [self.gridLayout prepareLayout];
        [self.collection.collectionViewLayout invalidateLayout];
        if (anchorItem >= 0) {
            CGRect f = [self.gridLayout frameForItem:anchorItem];
            if (f.size.height > 0) {
                CGFloat maxY = MAX(-self.collection.contentInset.top,
                    self.gridLayout.contentSize.height -
                    self.collection.bounds.size.height +
                    self.collection.contentInset.bottom);
                CGFloat oy = CGRectGetMidY(f) - anchorScreenMidY;
                oy = MIN(MAX(oy, -self.collection.contentInset.top), maxY);
                self.collection.contentOffset = CGPointMake(0, oy);
            }
        }
    }
    for (UICollectionViewCell *c in self.collection.visibleCells) {
        if ([c respondsToSelector:@selector(setEffThumbCorner:)])
            [(id)c setEffThumbCorner:[self effThumbCornerValue]];
    }
    [self.collection layoutIfNeeded];
}
- (void)syncEffectiveSortKey {
    self.sortKey = [[LAAppSettings sharedSettings]
        sortKeyForScopeKey:[self scopeViewKey]];
}
- (NSString *)scopeTitle {
    NSString *type = self.scope[@"type"];
    if ([type isEqualToString:@"uncategorized"])
        return self.favFilter ? @"未分类 · 收藏" : @"未分类";
    if ([type isEqualToString:@"favorites"]) return @"收藏夹";
    if ([type isEqualToString:@"all"] && self.favFilter) return @"收藏";
    if ([type isEqualToString:@"trash"])
        return self.favFilter ? @"最近删除 · 收藏" : @"最近删除";
    if ([type isEqualToString:@"hidden"])
        return self.favFilter ? @"已隐藏 · 收藏" : @"已隐藏";
    if ([self scopeReadOnly]) return self.scope[@"title"] ?: @"图库";
    if ([type isEqualToString:@"album"]) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        NSString *name = album[@"name"] ?: @"相册";
        return self.favFilter ? [name stringByAppendingString:@" · 收藏"] : name;
    }
    if (self.favFilter) return @"收藏";
    return @"所有照片";
}

+ (NSCache *)resizedThumbCache {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSCache alloc] init];
                            cache.countLimit = 120; });
    return cache;
}
- (UIImage *)peekResizedThumbForItem:(NSDictionary *)item size:(CGFloat)size {
    NSString *key = [NSString stringWithFormat:@"%@|%g", item[@"id"], size];
    return [[RootViewController resizedThumbCache] objectForKey:key];
}
- (UIImage *)cachedResizedThumbForItem:(NSDictionary *)item size:(CGFloat)size {
    NSCache *cache = [RootViewController resizedThumbCache];
    NSString *key = [NSString stringWithFormat:@"%@|%g", item[@"id"], size];
    UIImage *hit = [cache objectForKey:key];
    if (hit) return hit;
    UIImage *thumb = [[LAStore sharedStore] thumbnailForItem:item];
    if (!thumb) return nil;
    UIImage *resized = LAResizedImage(thumb, CGSizeMake(size, size));
    if (resized) [cache setObject:resized forKey:key];
    return resized;
}
- (void)refreshTopBar {
    [self refreshMoreMenu];
    NSString *type = self.scope[@"type"];
    LAStore *store = [LAStore sharedStore];
    self.titleIcon.tintColor = [UIColor systemBlueColor];
    self.titleIcon.contentMode = UIViewContentModeScaleAspectFill;
    if ([type isEqualToString:@"album"]) {
        NSDictionary *album = [store albumWithID:self.scope[@"albumId"]];
        NSDictionary *cover = [store coverItemForAlbumID:self.scope[@"albumId"]];
        // Resized-cover cache: refreshTopBar runs on every
        // selection tap; decode+resize there was a tap stall.
        NSString *coverKey = cover ? [NSString stringWithFormat:@"%@|78",
            cover[@"id"]] : nil;
        UIImage *thumb = coverKey ? [self cachedResizedThumbForItem:cover
                                                               size:78] : nil;
        if (thumb) {
            self.titleIcon.image = thumb;
        } else {
            self.titleIcon.image = LASymbolImage(
                [album[@"private"] boolValue] ? @"lock.fill" : @"folder.fill", 20);
            self.titleIcon.contentMode = UIViewContentModeCenter;
            if ([album[@"private"] boolValue])
                self.titleIcon.tintColor = [UIColor systemRedColor];
        }
    } else {
        NSString *symbol = self.scope[@"symbol"] ?: @"photo.on.rectangle";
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
    [self refreshAlbumNamePill]; // v3.72 scope may have changed
    [self.selectButton setImage:LASymbolImage(
        self.selecting ? @"xmark.circle" : @"checkmark.circle", 20)
                       forState:UIControlStateNormal];
    LAIconButtonSetLabel(self.selectButton, self.selecting ? @"取消选择" : @"选择");
    // v2.33 user: top-left circle + album icon/title removed;
    // sidebar opens by left-edge swipe. Grid is full-screen.
    self.sidebarButtonGlass.hidden = YES;
    self.titleLabel.hidden = YES;
    self.titleIcon.hidden = YES;
    // v2.32: top-right heart/tray/select circles removed at user
    // request (surfaced by v2.31 build-order fix). Functions stay:
    // import + favorites filter in the ... menu, select by long-press.
    self.favGlass.hidden = YES;
    self.importGlass.hidden = YES;
    self.importButton.hidden = YES;
    self.selectGlass.hidden = YES;
    self.selectButton.hidden = YES;
    self.titleButton.hidden = YES;
    self.titleButton.enabled = NO;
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
    if (!self.favFilter) {
        // Entering the filter: remember where we are so
        // cancelling returns here instead of the top.
        [self.collection layoutIfNeeded];
        CGFloat offsetY = self.collection.contentOffset.y;
        self.favAnchorOffsetY = offsetY;
        // v4.57: user was at the very bottom before filtering;
        // cancelling must land exactly at the bottom again.
        CGFloat maxY = MAX(-self.collection.contentInset.top,
            self.collection.contentSize.height -
            self.collection.bounds.size.height +
            self.collection.contentInset.bottom);
        self.favAnchorAtBottom = offsetY >= maxY - 2;
        self.favAnchorScope = [self.scope copy];
        self.favAnchorID = nil;
        self.favAnchorIndex = -1;
        NSMutableArray<NSString *> *ids =
            [NSMutableArray arrayWithCapacity:self.items.count];
        for (NSDictionary *i in self.items)
            [ids addObject:i[@"id"] ?: @""];
        self.favAnchorOrderedIDs = ids;
        CGFloat viewH = self.collection.bounds.size.height;
        for (NSInteger i = 0; i < (NSInteger)self.items.count; i++) {
            CGRect f = [self.gridLayout frameForItem:i];
            if (f.size.height <= 0) continue;
            if (CGRectGetMaxY(f) > offsetY &&
                f.origin.y < offsetY + viewH) {
                self.favAnchorID = self.items[i][@"id"];
                self.favAnchorScreenY = f.origin.y - offsetY;
                self.favAnchorIndex = i;
                break;
            }
        }
    } else {
        // v4.58: cancelling the favourites filter lands on the
        // newest end of the browse order (bottom by default,
        // top when 最新在顶部), per user. pendingScrollPreferredEdge
        // is re-applied by reloadGrid sync and by the read-only
        // async refresh landing, so no later reload overrides it.
        self.pendingAnchorID = nil;
        self.pendingRestoreOffset = nil;
        self.pendingScrollPreferredEdge = YES;
    }
    self.favFilter = !self.favFilter;
    if (self.selecting) [self setSelecting:NO];
    [self reloadGrid];
    [self refreshTopBar];
    // Gentle spring settle so the filtered grid does not hard-cut.
    self.collection.alpha = 0.35;
    LAAnimateSpring(0.36, 0.9, 0, ^{ self.collection.alpha = 1; }, nil);
}

- (void)titleTapped {
    if (self.selecting || [self scopeReadOnly]) return;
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
    self.collection.prefetchDataSource = self;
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
    longPress.minimumPressDuration = 0.225; // v2.94: halved
    [self.collection addGestureRecognizer:longPress];
    // Press-progress preview (Emil long-press asymmetry): a
    // near-instant recognizer drives a LINEAR shrink over the
    // 0.225s wait; early release snaps back fast ease-out.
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
    // v3.74: triple-tap blank grid area toggles bottom-left ... .
    UITapGestureRecognizer *blankTripleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
            action:@selector(blankTripleTapped:)];
    blankTripleTap.numberOfTapsRequired = 3;
    blankTripleTap.cancelsTouchesInView = NO;
    [self.collection addGestureRecognizer:blankTripleTap];
    // v4.51: invisible long-press auto-scroll zones. No overlay
    // views (they would block taps); one recognizer on the root
    // view whose delegate only receives touches inside the two
    // 80x60pt centre zones. Short taps never recognise, so
    // opening media is untouched; a drag before the press
    // duration fails the recognizer and scrolls normally.
    // The existing long-press-select / press-preview yield
    // inside the zones (see longPressed:/pressPreviewChanged:).
    self.zoneScrollPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(zoneScrollPressed:)];
    self.zoneScrollPress.minimumPressDuration = 0.2; // v4.52: beats select's 0.225
    self.zoneScrollPress.delegate = self;
    [self.view addGestureRecognizer:self.zoneScrollPress];

    self.emptyLabel = [[UILabel alloc] init];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textColor = [UIColor secondaryLabelColor];
    LALabelDynamic(self.emptyLabel, UIFontTextStyleCallout);
    [self.view addSubview:self.emptyLabel];
}

- (void)blankTripleTapped:(UITapGestureRecognizer *)tap {
    if (tap.state != UIGestureRecognizerStateEnded) return;
    CGPoint pt = [tap locationInView:self.collection];
    // Blank only: a media cell under the taps means no toggle
    // (and normal tap/long-press selection is untouched).
    if ([self.collection indexPathForItemAtPoint:pt]) return;
    if (self.selecting) return;
    self.moreHiddenByTripleTap = !self.moreHiddenByTripleTap;
    [self applyMoreVisibilityAnimated:YES];
}
// v3.81: single visibility rule for the bottom-left ... --
// hidden by triple-tap (v3.74) OR by scrolling (opt-in
// la_hide_dots_on_scroll) OR while selecting OR during an
// invisible-zone auto-scroll run (v4.53). The hide sources are
// independent: ending one never undoes another, so stopping a
// zone run restores exactly the prior state. Translation only;
// the glass layer never animates alpha/scale.
- (void)applyMoreVisibilityAnimated:(BOOL)animated {
    BOOL hide = self.moreHiddenByTripleTap ||
                self.moreHiddenByScroll || self.selecting ||
                self.moreHiddenByZoneScroll;
    NSUInteger token = ++self.moreVisibilityToken;
    if (!animated) {
        self.moreGlass.hidden = hide;
        self.moreButton.hidden = hide;
        self.moreGlass.transform = CGAffineTransformIdentity;
        self.moreButton.transform = CGAffineTransformIdentity;
        return;
    }
    if (!hide && self.moreGlass.hidden) {
        self.moreGlass.hidden = NO;
        self.moreButton.hidden = NO;
        self.moreGlass.transform = CGAffineTransformMakeTranslation(0, 70);
        self.moreButton.transform = CGAffineTransformMakeTranslation(0, 70);
    }
    [UIView animateWithDuration:0.28 delay:0
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            CGAffineTransform t = hide
                ? CGAffineTransformMakeTranslation(0, 70)
                : CGAffineTransformIdentity;
            self.moreGlass.transform = t;
            self.moreButton.transform = t;
        } completion:^(BOOL finished) {
            (void)finished;
            if (token != self.moreVisibilityToken) return;
            BOOL nowHide = self.moreHiddenByTripleTap ||
                           self.moreHiddenByScroll || self.selecting ||
                           self.moreHiddenByZoneScroll;
            if (nowHide) {
                self.moreGlass.hidden = YES;
                self.moreButton.hidden = YES;
            }
            self.moreGlass.transform = CGAffineTransformIdentity;
            self.moreButton.transform = CGAffineTransformIdentity;
        }];
}
- (void)applyGridSpacing {
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    // v4.39: entering an album picks up its own pinch columns
    // (or the global default when never pinched there). Never
    // stomp the live pinch columns mid-gesture/settle.
    if (!self.pinchActive) self.columns = [self effColumns];
    self.gridLayout.columns = self.columns;
    self.gridLayout.style = [self effLayoutStyle];
    self.gridLayout.square = [self effSquareView];
    self.gridLayout.landscapeSpan2 = settings.landscapeSpan2; // v3.08
    self.gridLayout.horizontalSpacing = [self effHorizontalSpacing];
    self.gridLayout.verticalSpacing = [self effVerticalSpacing];
    // v4.50: explicit per-album 左右边距 if adjusted, else the
    // derived clamp(horizontal+4,2,16). Every layout style,
    // square view, landscape span-2 and pinch column width read
    // this one inset, so all follow together.
    self.gridLayout.inset = [self effSideMargin];
}
- (void)syncLayoutAspects {
    // Single pass: aspects + photo/video counts (countText used
    // to rescan all items on every bottom-bar refresh).
    NSMutableArray *aspects = [NSMutableArray arrayWithCapacity:self.items.count];
    NSUInteger photos = 0, videos = 0;
    for (NSDictionary *item in self.items) {
        double w = [item[@"width"] doubleValue];
        double h = [item[@"height"] doubleValue];
        [aspects addObject:@((w > 0 && h > 0) ? h / w : 1)];
        if ([item[@"kind"] isEqualToString:@"video"]) videos++;
        else photos++;
    }
    self.countPhotos = photos;
    self.countVideos = videos;
    self.gridLayout.aspects = aspects;
}
- (CGFloat)columnWidthForColumns:(NSInteger)cols {
    CGFloat width = self.collection.bounds.size.width;
    CGFloat inset = self.gridLayout.inset, spacing = self.gridLayout.horizontalSpacing;
    return floor((width - inset * 2 - spacing * (cols - 1)) / MAX(1, cols));
}
// v2.44 pinch, benchmark form. HashPhotos relayouts the REAL
// grid every finger frame: continuous column width, frames
// interpolate between neighbouring integer-column layouts,
// every tile visibly travels to its slot, release = already
// done (zero settle delay). Earlier attempts flashed because
// prepareLayout built O(library) ObjC attrs and cells were
// recycled/cleared. Now frames are a C array, attrs exist
// only for the visible rect, same-item cells never clear --
// so each pinch frame is: set width, C relayout, pin anchor
// offset, layout visible cells. No overlay, no fake tiles.
// v2.45: finger sets a TARGET width; a display-link spring
// eases the applied width toward it (tau ~90ms). The lag is
// small enough to stay responsive but stretches each tile's
// travel so the trajectory is visible, like the benchmark.
// Release retargets the spring at the snapped column width,
// so settling takes ~0.35s instead of an instant jump.
- (void)applyPinchWidth:(CGFloat)w {
    self.pinchAppliedWidth = w;
    self.gridLayout.columnWidthOverride = w;
    [self.collection.collectionViewLayout invalidateLayout];
    [self.gridLayout prepareLayout];
    // v4.43: anchor under the CURRENT finger centre, not the
    // start centre -- fingers drift while pinching, and pinning
    // to the start point made the grid land offset from where
    // the fingers actually let go (worst on a fast release).
    [self restorePinchAnchorAtLocation:
        CGPointEqualToPoint(self.pinchCurrentLoc, CGPointZero)
            ? self.pinchStartLoc : self.pinchCurrentLoc];
    [self.collection layoutIfNeeded];
}
- (void)startPinchLink {
    if (self.pinchLink) return;
    self.pinchLastTick = 0;
    self.pinchLink = [CADisplayLink displayLinkWithTarget:self
                                                 selector:@selector(pinchTick:)];
    if (@available(iOS 15.0, *))
        self.pinchLink.preferredFrameRateRange =
            CAFrameRateRangeMake(80, 120, 120);
    [self.pinchLink addToRunLoop:[NSRunLoop mainRunLoop]
                         forMode:NSRunLoopCommonModes];
}
- (void)stopPinchLink {
    [self.pinchLink invalidate];
    self.pinchLink = nil;
}
- (void)pinchTick:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    CFTimeInterval dt = self.pinchLastTick > 0
        ? MIN(MAX(now - self.pinchLastTick, 0), 0.05) : 1.0 / 120.0;
    self.pinchLastTick = now;
    CGFloat diff = self.pinchTargetWidth - self.pinchAppliedWidth;
    if (self.pinchSettling && fabs(diff) < 0.1) {
        // v2.46: show one frame at the exact final geometry
        // first; state cleanup happens on the NEXT tick, so
        // nothing visual shares a frame with the teardown.
        if (!self.pinchFinalFrameShown) {
            self.pinchFinalFrameShown = YES;
            [self applyPinchWidth:self.pinchTargetWidth];
            return;
        }
        [self finishPinchSettle];
        return;
    }
    if (fabs(diff) < 0.05) {
        [self stopPinchLink];
        return;
    }
    // v4.43: catch up faster when the fingers move fast (or
    // the lag is large), so the applied width is already at
    // the release width instead of travelling after release.
    // Slow pinches keep the accepted tau=0.09 feel.
    CGFloat tau = 0.09;
    CGFloat speed = fabs(self.pinchVelocity);
    if (speed > 0.5) tau = MAX(0.03, 0.09 / (1.0 + speed * 0.9));
    if (fabs(diff) > 24) tau = MIN(tau, 0.04);
    else if (fabs(diff) > 12) tau = MIN(tau, 0.06);
    CGFloat alpha = 1.0 - exp(-dt / tau);
    [self applyPinchWidth:self.pinchAppliedWidth + diff * alpha];
}
- (void)finishPinchSettle {
    // v2.48: v2.46 cleared the override WITHOUT invalidating,
    // assuming the final pinch frame was already identical to
    // the auto layout. It was not at 5+ columns: the floored
    // target width (e.g. 76pt at 5 cols on a 440pt screen)
    // maps back to colsFloat 5.048, outside the 0.025 integer
    // snap, so the last frame was still interpolating toward
    // 6 columns -- tiles left overlapping after settle, only
    // fixed when a scroll/screenshot forced a layout pass.
    // Two-part fix: the settle target is now the EXACT width
    // whose colsFloat is the integer (see pinched: Ended), so
    // the final frame is geometrically identical to auto; and
    // teardown still invalidates + prepares + lays out once
    // and aligns every visible cell to its final frame, so no
    // stale interpolated frame can survive settle. Geometry
    // is identical, so this pass moves nothing (no hitch, no
    // jump on screenshot/layout change); offset is preserved.
    [self stopPinchLink];
    self.pinchSettling = NO;
    self.pinchFinalFrameShown = NO;
    self.columns = self.pinchFinalColumns;
    self.gridLayout.columns = self.pinchFinalColumns;
    self.gridLayout.columnWidthOverride = 0;
    self.collection.scrollEnabled = YES;
    self.collection.transform = CGAffineTransformIdentity;
    CGPoint keepOffset = self.collection.contentOffset;
    [self.collection.collectionViewLayout invalidateLayout];
    [self.gridLayout prepareLayout];
    [self.collection layoutIfNeeded];
    for (UICollectionViewCell *cell in self.collection.visibleCells) {
        NSIndexPath *ip = [self.collection indexPathForCell:cell];
        if (ip) cell.frame = [self.gridLayout frameForItem:ip.item];
    }
    if (!CGPointEqualToPoint(self.collection.contentOffset, keepOffset))
        [self.collection setContentOffset:keepOffset animated:NO];
    self.pinchAnchorPath = nil;
    self.pinchAnchorID = nil;
    self.pinchAppliedWidth = 0;
    self.pinchTargetWidth = 0;
    self.pinchCurrentLoc = CGPointZero;
    self.pinchVelocity = 0;
    self.pinchActive = NO;
    [self scheduleThumbPlayback]; // pinch settled
    // Non-visual work one runloop turn later, off the
    // animation's final frame entirely.
    NSInteger cols = self.pinchFinalColumns;
    NSString *pinchScopeKey = [self scopeViewKey];
    void (^pending)(void) = self.deferredGridRefresh;
    self.deferredGridRefresh = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.applyingLocalChange = YES;
        // v4.39: only the album pinched in; global default and
        // every other album keep their own column count.
        [[LAAppSettings sharedSettings] setColumns:cols
                                      forScopeKey:pinchScopeKey];
        self.applyingLocalChange = NO;
        self.collection.showsVerticalScrollIndicator = YES;
        self.collection.showsHorizontalScrollIndicator = YES;
        if (pending) pending();
    });
}
- (void)pinched:(UIPinchGestureRecognizer *)pinch {
    CGPoint loc = [pinch locationInView:self.view];
    CGPoint contentLoc = CGPointMake(loc.x + self.collection.contentOffset.x,
                                     loc.y + self.collection.contentOffset.y);
    if (pinch.state == UIGestureRecognizerStateBegan) {
        [self stopZoneScroll]; // v4.51 pinch takes over
        if (!self.items.count) return;
        // Interrupt a settling spring: keep current applied width.
        BOOL wasSettling = self.pinchSettling;
        [self stopPinchLink];
        self.pinchSettling = NO;
        self.pinchFinalFrameShown = NO;
        self.pinchActive = YES;
        self.pendingScrollPreferredEdge = NO;
        self.collection.scrollEnabled = NO;
        self.pinchStartOffset = self.collection.contentOffset;
        self.pinchStartLoc = loc;
        self.pinchCurrentLoc = loc;
        self.pinchVelocity = 0;
        self.collection.showsVerticalScrollIndicator = NO;
        self.collection.showsHorizontalScrollIndicator = NO;
        self.pinchStartColumns = self.columns;
        self.pinchStartColW = wasSettling && self.pinchAppliedWidth > 0
            ? self.pinchAppliedWidth
            : [self columnWidthForColumns:self.columns];
        self.pinchAppliedWidth = self.pinchStartColW;
        self.pinchTargetWidth = self.pinchStartColW;
        self.pinchAnchorPath = [self.collection indexPathForItemAtPoint:contentLoc];
        if (!self.pinchAnchorPath) {
            CGFloat best = CGFLOAT_MAX;
            for (NSIndexPath *ip in self.collection.indexPathsForVisibleItems) {
                CGRect f = [self.collection layoutAttributesForItemAtIndexPath:ip].frame;
                CGFloat d = hypot(CGRectGetMidX(f) - contentLoc.x,
                                  CGRectGetMidY(f) - contentLoc.y);
                if (d < best) { best = d; self.pinchAnchorPath = ip; }
            }
        }
        self.pinchAnchorID = self.pinchAnchorPath
            ? self.items[self.pinchAnchorPath.item][@"id"] : nil;
        if (self.pinchAnchorPath) {
            CGRect f = [self.collection layoutAttributesForItemAtIndexPath:self.pinchAnchorPath].frame;
            self.pinchAnchorFraction = CGPointMake(
                f.size.width > 0 ? MIN(MAX((contentLoc.x - f.origin.x) / f.size.width, 0), 1) : 0.5,
                f.size.height > 0 ? MIN(MAX((contentLoc.y - f.origin.y) / f.size.height, 0), 1) : 0.5);
        }
    } else if (pinch.state == UIGestureRecognizerStateChanged) {
        if (!self.pinchActive || self.pinchSettling) return;
        CGFloat minS = [self columnWidthForColumns:8] / MAX(1, self.pinchStartColW);
        CGFloat maxS = [self columnWidthForColumns:1] / MAX(1, self.pinchStartColW);
        CGFloat sc = MIN(MAX(pinch.scale, minS), maxS);
        self.pinchTargetWidth = self.pinchStartColW * sc;
        self.pinchCurrentLoc = loc;
        self.pinchVelocity = pinch.velocity;
        [self startPinchLink];
    } else if (pinch.state == UIGestureRecognizerStateEnded ||
               pinch.state == UIGestureRecognizerStateCancelled ||
               pinch.state == UIGestureRecognizerStateFailed) {
        if (!self.pinchActive || self.pinchSettling) return;
        // v4.43: settle from the FINAL scale, not the last
        // Changed frame -- a fast release moves scale between
        // Changed and Ended, and the stale target landed the
        // grid short of (then jumping past) the release point.
        // Anchor centre stays the last two-finger centre: at
        // Ended one finger may be up and the centroid jumps.
        // Cancelled/Failed keep the last Changed target.
        if (pinch.state == UIGestureRecognizerStateEnded &&
            pinch.scale > 0) {
            CGFloat minS = [self columnWidthForColumns:8] /
                           MAX(1, self.pinchStartColW);
            CGFloat maxS = [self columnWidthForColumns:1] /
                           MAX(1, self.pinchStartColW);
            CGFloat sc = MIN(MAX(pinch.scale, minS), maxS);
            self.pinchTargetWidth = self.pinchStartColW * sc;
            self.pinchVelocity = pinch.velocity;
        }
        CGFloat w = self.pinchTargetWidth > 0
            ? self.pinchTargetWidth : self.pinchStartColW;
        CGFloat width = self.collection.bounds.size.width;
        CGFloat inset = self.gridLayout.inset, spacing = self.gridLayout.horizontalSpacing;
        NSInteger cols = MAX(1, MIN(8, (NSInteger)llround(
            (width - inset * 2 + spacing) / (w + spacing))));
        self.pinchFinalColumns = cols;
        // v2.48: settle at the EXACT width for this column
        // count, not the floored tile width. Floored width
        // maps back to colsFloat above the integer at 5+
        // columns (76pt -> 5.048), leaving the final frame
        // mid-interpolation with overlapping tiles. Exact
        // width gives colsFloat == cols, and prepareLayout's
        // integer branch floors the tile width itself, so
        // the final frame equals the auto layout exactly.
        self.pinchTargetWidth =
            (width - inset * 2 + spacing) / cols - spacing;
        self.pinchSettling = YES;
        self.pinchFinalFrameShown = NO;
        [self startPinchLink];
    }
}
- (void)restorePinchAnchorAtLocation:(CGPoint)loc {
    if (!self.pinchAnchorPath) return;
    // Anchor by id: an async system refresh may have replaced
    // items mid-pinch, shifting the anchor's index.
    if (self.pinchAnchorID &&
        (self.pinchAnchorPath.item >= (NSInteger)self.items.count ||
         ![self.items[self.pinchAnchorPath.item][@"id"]
             isEqual:self.pinchAnchorID])) {
        NSInteger found = NSNotFound;
        for (NSInteger i = 0; i < (NSInteger)self.items.count; i++)
            if ([self.items[i][@"id"] isEqual:self.pinchAnchorID]) {
                found = i; break;
            }
        if (found == NSNotFound) return;
        self.pinchAnchorPath =
            [NSIndexPath indexPathForItem:found inSection:0];
    }
    if (self.pinchAnchorPath.item >= (NSInteger)self.items.count) return;
    CGRect f = [self.gridLayout frameForItem:self.pinchAnchorPath.item];
    if (CGRectIsEmpty(f)) return;
    CGFloat maxY = MAX(-self.collection.contentInset.top,
        self.gridLayout.contentSize.height - self.collection.bounds.size.height +
        self.collection.contentInset.bottom);
    CGFloat y = f.origin.y + self.pinchAnchorFraction.y * f.size.height - loc.y;
    y = MIN(MAX(y, -self.collection.contentInset.top), maxY);
    [self.collection setContentOffset:CGPointMake(0, y) animated:NO];
}

- (void)pressPreviewChanged:(UILongPressGestureRecognizer *)press {
    CGPoint point = [press locationInView:self.collection];
    if (press.state == UIGestureRecognizerStateBegan) {
        if (self.selecting) return;
        // v4.51: no shrink preview inside an auto-scroll zone.
        if ([self zoneScrollActiveAtPoint:
                [press locationInView:self.view]]) return;
        NSIndexPath *path = [self.collection indexPathForItemAtPoint:point];
        if (!path) return;
        self.pressCell = [self.collection cellForItemAtIndexPath:path];
        self.pressStartPoint = point;
        self.pressProgressActive = YES;
        UICollectionViewCell *cell = self.pressCell;
        [UIView animateWithDuration:0.225 delay:0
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
               press.state == UIGestureRecognizerStateCancelled ||
               press.state == UIGestureRecognizerStateFailed) {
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
        // v4.51: inside an auto-scroll zone the zone recognizer
        // owns the long press; selection long-press works
        // everywhere else (and inside the zones while already
        // selecting, where zoneScrollActiveAtPoint: is NO).
        if ([self zoneScrollActiveAtPoint:
                [press locationInView:self.view]]) return;
        // v3.91: external selects too (fig2 menu works there;
        // originals stay read-only, delete stays disabled).
        NSIndexPath *path = [self.collection indexPathForItemAtPoint:point];
        if (!path) return;
        if (!self.selecting) [self setSelecting:YES];
        { // v2.94: stronger haptic on long-press select
            UIImpactFeedbackGenerator *heavy = [[UIImpactFeedbackGenerator alloc]
                initWithStyle:UIImpactFeedbackStyleHeavy];
            [heavy prepare];
            [heavy impactOccurredWithIntensity:1.0];
        }
        [self beginDragSelectAtIndex:path.item];
    } else if (press.state == UIGestureRecognizerStateChanged) {
        [self updateDragSelectAtPoint:point];
    } else if (press.state == UIGestureRecognizerStateEnded ||
               press.state == UIGestureRecognizerStateCancelled ||
               press.state == UIGestureRecognizerStateFailed) {
        [self endDragSelect];
    }
}

- (void)dragSelectPanned:(UIPanGestureRecognizer *)pan {
    CGPoint point = [pan locationInView:self.collection];
    self.dragTouchInView = [pan locationInView:self.view];
    if (pan.state == UIGestureRecognizerStateBegan) {
        if (!self.selecting) return;
        NSInteger index = [self dragIndexAtPoint:point];
        if (index < 0) return;
        [self beginDragSelectAtIndex:index];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        [self updateDragSelectAtPoint:point];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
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
    // v4.59: snapshot pre-drag selection so dragging back
    // symmetrically restores exactly what this sweep changed,
    // without touching selections made before the drag.
    self.dragBaseSelectedIDs = [self.selectedIDs copy];
    self.dragTouchedIDs = [NSMutableSet set];
    [self.selectionFeedback prepare];
    self.collection.scrollEnabled = NO; // range sweep owns the drag
    [self applyDragRangeToIndex:index];
    [self startAutoScrollIfNeeded];
}
// v4.61: map a drag point to an item even in blank space.
// The last row often has media only on the left; pulling into
// the blank right side (or below the content end) used to hit
// indexPathForItemAtPoint == nil and freeze the sweep, so the
// left-hand items never got selected. Blank points resolve to
// the last item at or left of the finger in that row (row
// layouts), or the nearest item / content end (waterfall and
// mosaic), keeping v4.60 left-of-finger semantics. Moving back
// out restores symmetrically via the pre-drag snapshot.
- (NSInteger)dragIndexAtPoint:(CGPoint)point {
    NSInteger count = (NSInteger)self.items.count;
    if (count == 0) return -1;
    NSIndexPath *path = [self.collection indexPathForItemAtPoint:point];
    if (path) return path.item;
    NSInteger style = self.gridLayout.style;
    if (style == 0 || style == 2) {
        // Find the row band containing the point; gaps between
        // rows belong to the row above, below the last row to
        // the last row, above the first to the first.
        CGFloat rowY = -1;
        for (NSInteger i = 0; i < count; i++) {
            CGRect f = [self.gridLayout frameForItem:i];
            if (CGRectIsEmpty(f)) continue;
            if (CGRectGetMinY(f) <= point.y + 1)
                rowY = MAX(rowY, CGRectGetMinY(f));
        }
        if (rowY < 0) { // above first row
            rowY = CGFLOAT_MAX;
            for (NSInteger i = 0; i < count; i++) {
                CGRect f = [self.gridLayout frameForItem:i];
                if (!CGRectIsEmpty(f))
                    rowY = MIN(rowY, CGRectGetMinY(f));
            }
        }
        NSInteger best = -1;
        CGFloat bestX = -CGFLOAT_MAX;
        NSInteger rowFirst = -1;
        CGFloat rowFirstX = CGFLOAT_MAX;
        for (NSInteger i = 0; i < count; i++) {
            CGRect f = [self.gridLayout frameForItem:i];
            if (CGRectIsEmpty(f) ||
                fabs(CGRectGetMinY(f) - rowY) > 1) continue;
            if (CGRectGetMinX(f) < rowFirstX) {
                rowFirstX = CGRectGetMinX(f);
                rowFirst = i;
            }
            if (CGRectGetMinX(f) <= point.x + 1 &&
                CGRectGetMinX(f) > bestX) {
                bestX = CGRectGetMinX(f);
                best = i;
            }
        }
        if (best >= 0) return best;
        // Finger left of the whole row: previous row's last
        // item, so nothing right of the finger gets selected.
        NSInteger prev = -1;
        CGFloat prevY = -1, prevX = -CGFLOAT_MAX;
        for (NSInteger i = 0; i < count; i++) {
            CGRect f = [self.gridLayout frameForItem:i];
            if (CGRectIsEmpty(f) || CGRectGetMinY(f) >= rowY - 1)
                continue;
            if (CGRectGetMinY(f) > prevY ||
                (fabs(CGRectGetMinY(f) - prevY) <= 1 &&
                 CGRectGetMinX(f) > prevX)) {
                prevY = CGRectGetMinY(f);
                prevX = CGRectGetMinX(f);
                prev = i;
            }
        }
        return prev >= 0 ? prev : rowFirst;
    }
    // Waterfall / mosaic: below the content end maps to the
    // last item; other blanks map to the nearest item centre
    // at or above the finger where possible.
    CGFloat maxBottom = 0;
    for (NSInteger i = 0; i < count; i++) {
        CGRect f = [self.gridLayout frameForItem:i];
        if (!CGRectIsEmpty(f))
            maxBottom = MAX(maxBottom, CGRectGetMaxY(f));
    }
    if (point.y >= maxBottom) return count - 1;
    NSInteger best = -1;
    CGFloat bestDist = CGFLOAT_MAX;
    for (NSInteger i = 0; i < count; i++) {
        CGRect f = [self.gridLayout frameForItem:i];
        if (CGRectIsEmpty(f)) continue;
        CGFloat dx = CGRectGetMidX(f) - point.x;
        CGFloat dy = CGRectGetMidY(f) - point.y;
        CGFloat dist = dx * dx + dy * dy;
        if (dist < bestDist) {
            bestDist = dist;
            best = i;
        }
    }
    return best;
}
- (void)updateDragSelectAtPoint:(CGPoint)point {
    if (self.dragAnchor < 0) return;
    NSInteger index = [self dragIndexAtPoint:point];
    if (index < 0) return;
    if (index != self.dragLastIndex) {
        self.dragLastIndex = index;
        [self applyDragRangeToIndex:index];
    }
}
- (void)applyDragRangeToIndex:(NSInteger)index {
    NSInteger count = (NSInteger)self.items.count;
    if (index < 0 || index >= count || self.dragAnchor < 0) return;
    NSInteger lo = MIN(self.dragAnchor, index);
    NSInteger hi = MAX(self.dragAnchor, index);
    // v4.60: fill is the continuous anchor-to-finger interval
    // only. In the finger's current row, cells left of (and
    // under) the finger are selected; cells right of the
    // finger are NOT (v4.59 wrongly added the whole current
    // row). Dragging down, the interval already ends at the
    // finger cell; dragging up, the interval would include
    // current-row peers right of the finger, so drop those.
    // Row layouts （网格/自然， incl. landscape span-2 backfill)
    // identify peers by shared frame origin.y; 瀑布流/马赛克
    // have no clean rows, interval alone is the fill there.
    NSMutableIndexSet *effective =
        [NSMutableIndexSet indexSetWithIndexesInRange:
            NSMakeRange((NSUInteger)lo, (NSUInteger)(hi - lo + 1))];
    NSInteger style = self.gridLayout.style;
    if (style == 0 || style == 2) {
        CGRect anchorFrame =
            [self.gridLayout frameForItem:self.dragAnchor];
        CGRect currentFrame = [self.gridLayout frameForItem:index];
        if (!CGRectIsEmpty(anchorFrame) &&
            !CGRectIsEmpty(currentFrame) &&
            fabs(CGRectGetMinY(currentFrame) -
                 CGRectGetMinY(anchorFrame)) > 1) {
            for (NSInteger i = 0; i < count; i++) {
                CGRect f = [self.gridLayout frameForItem:i];
                if (CGRectIsEmpty(f) ||
                    fabs(CGRectGetMinY(f) -
                         CGRectGetMinY(currentFrame)) > 1)
                    continue;
                // Current row: finger cell and everything left
                // of it in, everything right of it out. Adding
                // left peers also covers span-2 backfill items
                // whose index sits past the finger.
                if (CGRectGetMinX(f) <=
                    CGRectGetMinX(currentFrame) + 1)
                    [effective addIndex:(NSUInteger)i];
                else
                    [effective removeIndex:(NSUInteger)i];
            }
        }
    }
    if (!self.dragTouchedIDs) self.dragTouchedIDs = [NSMutableSet set];
    if (!self.dragBaseSelectedIDs)
        self.dragBaseSelectedIDs = [self.selectedIDs copy];
    NSMutableArray<NSIndexPath *> *changed = [NSMutableArray array];
    for (NSInteger i = 0; i < count; i++) {
        NSString *itemID = self.items[i][@"id"];
        if (!itemID) continue;
        BOOL inRange = [effective containsIndex:(NSUInteger)i];
        if (!inRange && ![self.dragTouchedIDs containsObject:itemID])
            continue;
        if (inRange) [self.dragTouchedIDs addObject:itemID];
        // In range: sweep target. Dragged back out of range:
        // restore the pre-drag state (symmetric undo of the
        // row fill and the interval alike).
        BOOL desired = inRange ? self.dragTargetSelected
            : [self.dragBaseSelectedIDs containsObject:itemID];
        BOOL isSelected = [self.selectedIDs containsObject:itemID];
        if (isSelected == desired) continue;
        if (desired) [self.selectedIDs addObject:itemID];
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
    // v3.18: a deselect sweep that ends at zero selected exits
    // selection mode on release, same as tapping down to zero.
    if (self.selecting && self.selectedIDs.count == 0)
        [self setSelecting:NO];
    self.collection.scrollEnabled = YES;
    self.dragAnchor = -1;
    self.dragLastIndex = -1;
    self.dragBaseSelectedIDs = nil;
    self.dragTouchedIDs = nil;
    [self.autoScrollLink invalidate];
    self.autoScrollLink = nil;
}
#pragma mark Invisible zone auto-scroll (v4.51)

// Zone geometry from the user's annotated screenshot
// (440x956pt, confirmed with a second marked image): red
// boxes ~x565-800px/y190-370px and ~x575-815px/y2640-2820px,
// centres ~(227,93)pt and ~(232,910)pt, box ~78x60pt.
// Implemented as 80x60pt zones at those centres, scaled by
// bounds proportion so other sizes keep the same spots;
// clear of the bottom-left ... / right arrow horizontally.
- (NSInteger)zoneScrollDirectionAtPoint:(CGPoint)point {
    CGRect b = self.view.bounds;
    if (b.size.width <= 0 || b.size.height <= 0) return 0;
    CGFloat topCX = b.size.width * (227.0 / 440.0);
    CGFloat bottomCX = b.size.width * (232.0 / 440.0);
    CGFloat topCY = b.size.height * (93.0 / 956.0);
    CGFloat bottomCY = b.size.height * (910.0 / 956.0);
    // v4.52: 140x100pt zones (was 80x60, too small to hit
    // reliably); still centred, clear of ... / arrow.
    if (fabs(point.x - topCX) <= 70 &&
        fabs(point.y - topCY) <= 50) return -1;
    if (fabs(point.x - bottomCX) <= 70 &&
        fabs(point.y - bottomCY) <= 50) return 1;
    return 0;
}
- (BOOL)zoneScrollActiveAtPoint:(CGPoint)point {
    // v4.55: switch off -> zones are inert; shouldReceiveTouch
    // rejects the zone recognizer and the select long-press /
    // press preview stop being suppressed inside the zones.
    if (![LAAppSettings sharedSettings].zoneAutoScroll) return NO;
    if ([self zoneScrollDirectionAtPoint:point] == 0) return NO;
    // Never while selecting, sidebar open/opening, a viewer or
    // sheet is presented, mid-pinch, or mid delete-animation.
    return !self.selecting && !self.sidebarOpen &&
           self.sidebarProgress <= 0.01 &&
           !self.presentedViewController && self.view.window &&
           self.items.count > 0 && !self.pinchActive &&
           !self.gridDeleteAnimating;
}
- (void)zoneScrollPressed:(UILongPressGestureRecognizer *)press {
    // Began only: releasing the finger keeps the grid running
    // (user semantics) until a pull on the thumbnails, the
    // opposite zone, or either content edge stops it.
    if (press.state != UIGestureRecognizerStateBegan) return;
    CGPoint point = [press locationInView:self.view];
    if (![self zoneScrollActiveAtPoint:point]) return;
    [self startZoneScrollDirection:
        [self zoneScrollDirectionAtPoint:point]];
}
- (void)beginZoneScrollLink {
    if (self.zoneScrollLink || self.zoneScrollDirection == 0) return;
    self.zoneScrollLastTick = 0;
    self.zoneScrollLink = [CADisplayLink displayLinkWithTarget:self
        selector:@selector(zoneScrollTick:)];
    if (@available(iOS 15.0, *))
        self.zoneScrollLink.preferredFrameRateRange =
            CAFrameRateRangeMake(80, 120, 120);
    [self.zoneScrollLink addToRunLoop:[NSRunLoop mainRunLoop]
                              forMode:NSRunLoopCommonModes];
}
// v4.54: ReplayKit capture -> temp MP4 -> Photos on stop.
// v4.55: gated by the 自动滚动时录屏 setting (default on).
// The scroll link is deferred until the system consent/start
// completes (success OR failure), so the grid does not run
// away behind the consent dialog and a refusal still scrolls.
- (dispatch_queue_t)zoneRecordSerialQueue {
    if (!self.zoneRecordQueue)
        self.zoneRecordQueue = dispatch_queue_create(
            "la.zone-record", DISPATCH_QUEUE_SERIAL);
    return self.zoneRecordQueue;
}
- (void)appendZoneRecordSample:(CMSampleBufferRef)sample {
    // Runs on zoneRecordQueue only.
    if (!CMSampleBufferIsValid(sample) ||
        !CMSampleBufferDataIsReady(sample)) return;
    if (!self.zoneRecordWriter) {
        CMFormatDescriptionRef fmt =
            CMSampleBufferGetFormatDescription(sample);
        if (!fmt) return;
        CMVideoDimensions dim =
            CMVideoFormatDescriptionGetDimensions(fmt);
        if (dim.width <= 0 || dim.height <= 0 || !self.zoneRecordURL)
            return;
        NSError *err = nil;
        AVAssetWriter *writer = [[AVAssetWriter alloc]
            initWithURL:self.zoneRecordURL
               fileType:AVFileTypeMPEG4 error:&err];
        if (!writer) return;
        NSDictionary *settings = @{
            AVVideoCodecKey: AVVideoCodecTypeHEVC,
            AVVideoWidthKey: @(dim.width),
            AVVideoHeightKey: @(dim.height),
            AVVideoCompressionPropertiesKey: @{
                AVVideoAverageBitRateKey: @16000000,
                AVVideoExpectedSourceFrameRateKey: @60,
            },
        };
        AVAssetWriterInput *input = [[AVAssetWriterInput alloc]
            initWithMediaType:AVMediaTypeVideo
               outputSettings:settings
             sourceFormatHint:fmt];
        input.expectsMediaDataInRealTime = YES;
        if (![writer canAddInput:input]) return;
        [writer addInput:input];
        if (![writer startWriting]) return;
        self.zoneRecordWriter = writer;
        self.zoneRecordInput = input;
        self.zoneRecordWriterStarted = NO;
    }
    if (self.zoneRecordWriter.status != AVAssetWriterStatusWriting)
        return;
    if (!self.zoneRecordWriterStarted) {
        [self.zoneRecordWriter startSessionAtSourceTime:
            CMSampleBufferGetPresentationTimeStamp(sample)];
        self.zoneRecordWriterStarted = YES;
    }
    if (self.zoneRecordInput.isReadyForMoreMediaData)
        [self.zoneRecordInput appendSampleBuffer:sample];
}
- (void)discardZoneRecordFile:(NSURL *)url {
    if (url) [[NSFileManager defaultManager] removeItemAtURL:url
                                                        error:nil];
}
- (void)saveZoneRecordFileToPhotos:(NSURL *)url {
    if (!url) return;
    void (^cleanup)(void) = ^{ [self discardZoneRecordFile:url]; };
    [PHPhotoLibrary
        requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
        handler:^(PHAuthorizationStatus status) {
            if (status != PHAuthorizationStatusAuthorized &&
                status != PHAuthorizationStatusLimited) {
                cleanup();
                return;
            }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [PHAssetChangeRequest
                    creationRequestForAssetFromVideoAtFileURL:url];
            } completionHandler:^(BOOL ok, NSError *error) {
                (void)ok; (void)error;
                cleanup();
            }];
        }];
}
- (void)finishZoneRecordingSave:(BOOL)save expectedURL:(NSURL *)url {
    // Capture has stopped; flush the writer on its queue, then
    // save (or discard) the temp file. The URL is captured by
    // the caller so a quickly restarted session (which replaces
    // zoneRecordURL and queues its samples behind this block)
    // cannot steal or lose this recording.
    dispatch_async([self zoneRecordSerialQueue], ^{
        AVAssetWriter *writer = self.zoneRecordWriter;
        AVAssetWriterInput *input = self.zoneRecordInput;
        BOOL started = self.zoneRecordWriterStarted;
        self.zoneRecordWriter = nil;
        self.zoneRecordInput = nil;
        if (self.zoneRecordURL == url) self.zoneRecordURL = nil;
        self.zoneRecordWriterStarted = NO;
        if (!writer || !started ||
            writer.status != AVAssetWriterStatusWriting) {
            [writer cancelWriting];
            [self discardZoneRecordFile:url];
            return;
        }
        [input markAsFinished];
        [writer finishWritingWithCompletionHandler:^{
            NSNumber *size = nil;
            [url getResourceValue:&size forKey:NSURLFileSizeKey
                            error:nil];
            if (save && writer.status == AVAssetWriterStatusCompleted &&
                size.longLongValue > 0)
                [self saveZoneRecordFileToPhotos:url];
            else
                [self discardZoneRecordFile:url];
        }];
    });
}
- (void)stopZoneRecordingSave:(BOOL)save {
    self.zoneRecordWanted = NO;
    if (self.zoneRecordStarting) return; // start completion stops+discards
    if (!self.zoneRecordActive) return;
    self.zoneRecordActive = NO;
    NSURL *url = self.zoneRecordURL;
    [[RPScreenRecorder sharedRecorder]
        stopCaptureWithHandler:^(NSError *error) {
            (void)error;
            [self finishZoneRecordingSave:save expectedURL:url];
        }];
}
// Returns YES when the scroll start is deferred behind the
// recording consent/start; NO to scroll immediately (recorder
// unavailable, or a recording we do not own is already running).
- (BOOL)startZoneRecordingDeferringScroll {
    RPScreenRecorder *recorder = [RPScreenRecorder sharedRecorder];
    if (!recorder.isAvailable || recorder.isRecording ||
        self.zoneRecordActive || self.zoneRecordStarting)
        return NO;
    NSString *name = [NSString stringWithFormat:
        @"zone-scroll-%@.mp4", NSUUID.UUID.UUIDString];
    self.zoneRecordURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    [self discardZoneRecordFile:self.zoneRecordURL];
    self.zoneRecordWanted = YES;
    self.zoneRecordStarting = YES;
    recorder.microphoneEnabled = NO;
    __weak typeof(self) weakSelf = self;
    [recorder startCaptureWithHandler:^(
            CMSampleBufferRef sample, RPSampleBufferType type,
            NSError *error) {
        if (error || type != RPSampleBufferTypeVideo) return;
        // Retain across the queue hop.
        CFRetain(sample);
        dispatch_async([weakSelf zoneRecordSerialQueue], ^{
            [weakSelf appendZoneRecordSample:sample];
            CFRelease(sample);
        });
    } completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.zoneRecordStarting = NO;
            if (error) {
                // Refused/failed: scroll anyway, no recording.
                self.zoneRecordActive = NO;
                dispatch_async([self zoneRecordSerialQueue], ^{
                    [self.zoneRecordWriter cancelWriting];
                    self.zoneRecordWriter = nil;
                    self.zoneRecordInput = nil;
                    self.zoneRecordWriterStarted = NO;
                    [self discardZoneRecordFile:self.zoneRecordURL];
                    self.zoneRecordURL = nil;
                });
                if (self.zoneRecordWanted &&
                    self.zoneScrollDirection != 0)
                    [self beginZoneScrollLink];
                return;
            }
            self.zoneRecordActive = YES;
            if (self.zoneRecordWanted &&
                self.zoneScrollDirection != 0) {
                [self beginZoneScrollLink];
            } else {
                // Session was stopped behind the consent dialog.
                [self stopZoneRecordingSave:NO];
            }
        });
    }];
    return YES;
}
- (void)startZoneScrollDirection:(NSInteger)direction {
    if (direction == 0) return;
    BOOL wasRunning = self.zoneScrollLink != nil ||
                      self.zoneRecordStarting ||
                      self.zoneScrollDirection != 0;
    if (!wasRunning) {
        // Already at the edge in that direction: nothing to
        // scroll, so do not start a recording for a blank clip.
        CGFloat minY = -self.collection.contentInset.top;
        CGFloat maxY = self.collection.contentSize.height +
                       self.collection.contentInset.bottom -
                       self.collection.bounds.size.height;
        CGFloat y = self.collection.contentOffset.y;
        if (maxY <= minY ||
            (direction < 0 && y <= minY + 0.5) ||
            (direction > 0 && y >= maxY - 0.5)) {
            UIImpactFeedbackGenerator *light =
                [[UIImpactFeedbackGenerator alloc]
                    initWithStyle:UIImpactFeedbackStyleMedium];
            [light prepare];
            [light impactOccurred];
            return;
        }
    }
    self.zoneScrollDirection = direction;
    if (!wasRunning) {
        // v4.53: no floating chrome during the run -- hide the
        // bottom-left ... (independent flag, prior hide state
        // preserved) and any shown jump arrow (remembered so
        // stop can restore it; never forced on if it was off).
        self.moreHiddenByZoneScroll = YES;
        [self applyMoreVisibilityAnimated:YES];
        self.zoneScrollArrowWasShown =
            !self.scrollTopGlass.hidden ? 1 :
            !self.scrollBottomGlass.hidden ? 2 : 0;
        [self.scrollArrowTimer invalidate];
        self.scrollArrowTimer = nil;
        [self hideScrollArrows];
    }
    self.pendingScrollPreferredEdge = NO;
    // User: starting the run hides the right scroll indicator.
    self.collection.showsVerticalScrollIndicator = NO;
    UIImpactFeedbackGenerator *light = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium]; // v4.52: clear trigger cue
    [light prepare];
    [light impactOccurred];
    if (wasRunning) return; // direction flip: link + recording continue
    // v4.54: recording consent first, scroll after (either way).
    // v4.55: record switch off -> never touch ReplayKit.
    if (![LAAppSettings sharedSettings].zoneRecord ||
        ![self startZoneRecordingDeferringScroll])
        [self beginZoneScrollLink];
}
- (void)stopZoneScroll {
    if (!self.zoneScrollLink && self.zoneScrollDirection == 0 &&
        !self.zoneRecordStarting && !self.zoneRecordActive) return;
    // v4.54: every stop path ends the recording and saves it.
    [self stopZoneRecordingSave:YES];
    [self.zoneScrollLink invalidate];
    self.zoneScrollLink = nil;
    self.zoneScrollDirection = 0;
    self.zoneScrollLastTick = 0;
    // v4.53: restore chrome to its pre-run state. The ... rule
    // re-evaluates triple-tap / scroll-hide / selecting, so an
    // originally hidden ... stays hidden; the arrow only comes
    // back if it was shown before the run and the switch is on.
    if (self.moreHiddenByZoneScroll) {
        self.moreHiddenByZoneScroll = NO;
        [self applyMoreVisibilityAnimated:YES];
    }
    if (self.zoneScrollArrowWasShown &&
        [LAAppSettings sharedSettings].scrollArrows) {
        [self setScrollArrowTop:self.zoneScrollArrowWasShown == 1
                          shown:YES];
        [self.scrollArrowTimer invalidate];
        self.scrollArrowTimer = [NSTimer
            scheduledTimerWithTimeInterval:2.5 target:self
            selector:@selector(hideScrollArrows) userInfo:nil repeats:NO];
    }
    self.zoneScrollArrowWasShown = 0;
    // Restore the indicator (pinch re-hides it itself when the
    // stop came from a pinch beginning).
    if (!self.pinchActive)
        self.collection.showsVerticalScrollIndicator = YES;
    // v5.40: zone scroll settled -- start visible previews
    // (gated inside if the user grabbed the grid instead).
    [self scheduleThumbPlayback];
}
- (void)zoneScrollTick:(CADisplayLink *)link {
    if (self.zoneScrollDirection == 0 || self.selecting ||
        self.sidebarProgress > 0.01 || self.presentedViewController ||
        !self.view.window) {
        [self stopZoneScroll];
        return;
    }
    CFTimeInterval now = link.timestamp;
    CFTimeInterval dt = self.zoneScrollLastTick > 0
        ? MIN(MAX(now - self.zoneScrollLastTick, 0), 0.05)
        : 1.0 / 120.0;
    self.zoneScrollLastTick = now;
    // Speed from settings (v4.55, default 60pt/s as measured
    // from the user's reference video, range 10-600).
    CGFloat speed = [LAAppSettings sharedSettings].zoneScrollSpeed;
    CGFloat minY = -self.collection.contentInset.top;
    CGFloat maxY = self.collection.contentSize.height +
                   self.collection.contentInset.bottom -
                   self.collection.bounds.size.height;
    if (maxY <= minY) { [self stopZoneScroll]; return; }
    CGFloat y = self.collection.contentOffset.y +
                self.zoneScrollDirection * speed * dt;
    y = MIN(MAX(y, minY), maxY);
    if (y == self.collection.contentOffset.y) {
        [self stopZoneScroll]; // reached the edge
        return;
    }
    self.collection.contentOffset = CGPointMake(0, y);
    if ((self.zoneScrollDirection < 0 && y <= minY) ||
        (self.zoneScrollDirection > 0 && y >= maxY))
        [self stopZoneScroll];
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
    CGFloat offset = MIN(MAX(-self.collection.contentInset.top,
                             self.collection.contentOffset.y + delta), maxOffset);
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
    if (!self.effCacheValid) [self refreshEffCache];
    cell.effLayoutStyle = self.effCacheLayout;
    cell.effSquareView = self.effCacheSquare;
    cell.effThumbInfo = self.effCacheInfo;
    cell.effBadgeDuration = self.effCacheBadge;
    cell.effThumbCorner = self.effCacheCorner;
    [cell configureWithItem:item
                  selecting:self.selecting
                   selected:[self.selectedIDs containsObject:item[@"id"]]];
    if (!self.pendingDeleteKeysCache)
        self.pendingDeleteKeysCache =
            [LAAppSettings sharedSettings].pendingDeleteKeys;
    NSString *src = item[@"source"] ?: @"local";
    cell.pendingDelete = [self.pendingDeleteKeysCache containsObject:
        [NSString stringWithFormat:@"%@|%@", src, item[@"id"] ?: @""]];
    [cell setNeedsLayout];
    return cell;
}
// A newly appearing cell starts its cached preview
// immediately when the grid is settled (entering the album,
// returning from the viewer). While dragging / coasting,
// the 80ms throttled scroll pass starts it (v5.42, early
// behaviour -- v5.40's settle-only gate left every new
// cell static until scrolling stopped). Uncached previews
// go through updateThumbPlayback's generation request;
// completion starts playback itself if still visible.
- (void)collectionView:(UICollectionView *)collectionView
       willDisplayCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    NSTimeInterval diagT0 = CACurrentMediaTime(); // v5.46 diag
    if (collectionView != self.collection ||
        ![cell isKindOfClass:[LAGridCell class]] ||
        indexPath.item < 0 ||
        indexPath.item >= (NSInteger)self.items.count ||
        self.presentedViewController || !self.view.window ||
        [UIApplication sharedApplication].applicationState !=
            UIApplicationStateActive)
        return;
    // v5.45: no scroll gate -- a cached preview starts the
    // moment its cell appears, even mid-scroll, instead of
    // waiting for the 80ms scroll pass. Uncached cells fall
    // through below (preview nil) and the pass requests
    // generation; willDisplay never starts a transcode.
    LAGridCell *gridCell = (LAGridCell *)cell;
    NSDictionary *item = self.items[indexPath.item];
    if (![gridCell.itemID isEqualToString:item[@"id"]]) return;
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    BOOL isLive = [LAStore isLiveItem:item] ||
        ([item[@"kind"] isEqualToString:@"image"] &&
         [item[@"externalPath"] length] &&
         [item[@"liveSibling"] boolValue]);
    BOOL playable = ([item[@"kind"] isEqualToString:@"video"] &&
                     settings.thumbAutoPlay) ||
                    (isLive && settings.liveThumbAutoPlay);
    if (!playable) return; // v5.41 autoplay switch only
    NSString *key = [[LAPreviewCache sharedCache]
        previewKeyForItem:item];
    if ([gridCell.thumbPlayingID isEqualToString:item[@"id"]] &&
        [gridCell.thumbPlayingKey isEqualToString:key]) {
        [gridCell.thumbPlayer play];
        return;
    }
    NSURL *preview = [[LAPreviewCache sharedCache]
        cachedPreviewURLForKey:key]; // v5.41 index, no re-hash
    if (preview)
        [gridCell startThumbPlayback:
            [AVPlayerItem playerItemWithURL:preview]
                              itemID:item[@"id"] key:key
                          diagSource:@"willDisplay" diagCacheHit:YES
                         diagColumns:self.columns diagTrigger:diagT0];
}
// v5.38: free the decoder the moment a cell leaves the
// screen instead of at the next throttled sweep, so newly
// appearing cells are not queued behind off-screen players.
- (void)collectionView:(UICollectionView *)collectionView
    didEndDisplayingCell:(UICollectionViewCell *)cell
      forItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == self.collection &&
        [cell isKindOfClass:[LAGridCell class]])
        [(LAGridCell *)cell stopThumbPlayback];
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
    NSUInteger photos = self.countPhotos, videos = self.countVideos;
    if (!videos) return [NSString stringWithFormat:@"%@ 张照片", LAFormatCount(photos)];
    if (!photos) return [NSString stringWithFormat:@"%@ 个视频", LAFormatCount(videos)];
    return [NSString stringWithFormat:@"%@ 张照片 · %@ 个视频",
            LAFormatCount(photos), LAFormatCount(videos)];
}
- (void)collectionView:(UICollectionView *)collectionView
    didHighlightItemAtIndexPath:(NSIndexPath *)indexPath {
    // v2.90: finger-down starts the viewer-size load, ahead of
    // the tap-up open (benchmark feel).
    if (indexPath.item >= 0 &&
        indexPath.item < (NSInteger)self.items.count)
        [[LAStore sharedStore] preloadViewerImagesForItems:
            @[self.items[indexPath.item]]];
    // v5.42: finger-down does NOT stop thumbnail playback
    // (v5.40 stopped every player + suspended transcoding
    // at highlight; any drag / long-press / pinch then tore
    // down the whole screenful and rebuilt it on resume).
    // didSelect stops everything as the viewer presents.
}
- (void)collectionView:(UICollectionView *)collectionView
    didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item < 0 ||
        indexPath.item >= (NSInteger)self.items.count) return;
    if (self.selecting) {
        [self toggleSelectionAtIndexPath:indexPath];
        return;
    }
    if (self.presentedViewController) return;
    [self stopZoneScroll]; // v4.51 opening media stops the run
    // v5.26: viewer is OverFullScreen, so viewWillDisappear
    // never fires and every visible thumbnail preview kept
    // decoding under the viewer, starving its playback.
    // Stop them all and suspend preview transcoding until
    // the viewer dismisses (onDismiss below).
    [self stopAllThumbPlayback]; // v5.40 incl. off-screen
    [[LAPreviewCache sharedCache] setSuspended:YES];
    LAViewerViewController *viewer =
        [[LAViewerViewController alloc] initWithItems:self.items
                                           startIndex:indexPath.item
                                           unlockMode:self.unlockMode];
    viewer.readOnly = [self scopeExternal];
    viewer.systemLibrary = [self scopeSystem];
    viewer.systemCollectionID = self.scope[@"collectionID"];
    __weak typeof(self) weakSelf = self;
    viewer.onChange = ^{ [weakSelf reloadAll]; };
    viewer.onDismiss = ^{
        [[LAPreviewCache sharedCache] setSuspended:NO];
        [weakSelf updateThumbPlayback]; // v5.38 no 0.2s wait
    };
    // Shared-element fly-in/fly-out (4.5.1). On dismiss the grid
    // first scrolls to wherever the viewer ended up.
    LAViewerTransition *transition = [[LAViewerTransition alloc] init];
    transition.rectForItemID = ^CGRect(NSString *itemID) {
        return [weakSelf gridRectForItemID:itemID];
    };
    transition.imageForItemID = ^UIImage *(NSString *itemID) {
        // v2.26: system thumbnails are async-only, so the sync
        // store lookup returned nil and system media hard-cut /
        // crossfaded instead of flying like local. The visible
        // cell already holds the decoded thumbnail: fly that.
        // Same shared-element fly-in/fly-back, all three libraries.
        NSInteger idx = [weakSelf gridIndexForItemID:itemID];
        if (idx >= 0) {
            UIImage *sharp = [[LAStore sharedStore]
                cachedViewerImageForItem:weakSelf.items[idx]];
            if (sharp) return sharp; // v2.90 fly sharp, not thumb
            UICollectionViewCell *cell = [weakSelf.collection
                cellForItemAtIndexPath:
                    [NSIndexPath indexPathForItem:idx inSection:0]];
            if ([cell isKindOfClass:[LAGridCell class]]) {
                UIImage *img = [(LAGridCell *)cell imageView].image;
                if (img) return img;
            }
            return [[LAStore sharedStore]
                thumbnailForItem:weakSelf.items[idx]];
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
    if (indexPath.item < 0 ||
        indexPath.item >= (NSInteger)self.items.count) return;
    NSString *itemID = self.items[indexPath.item][@"id"];
    if ([self.selectedIDs containsObject:itemID]) [self.selectedIDs removeObject:itemID];
    else [self.selectedIDs addObject:itemID];
    [self.selectionFeedback prepare];
    [self.selectionFeedback selectionChanged]; // v2.6 tap haptic
    // v3.18: deselecting down to zero exits selection mode
    // cleanly -- check rings vanish, the action bar slides away
    // and the ... button returns (setSelecting: reloads the
    // visible cells and animates the bottom-bar swap).
    if (self.selectedIDs.count == 0) {
        [self setSelecting:NO];
        return;
    }
    [self.collection reloadItemsAtIndexPaths:@[indexPath]];
    [self refreshTopBar];
    [self refreshBottomBar];
}

#pragma mark Thumbnail prefetch (v2.28)

// Converged window: UICollectionView asks only around the
// visible rect; cap in-flight prefetches and cancel the ones
// that scroll away (real PhotoKit cancellation in LAStore).
- (void)collectionView:(UICollectionView *)collectionView
    prefetchItemsAtIndexPaths:(NSArray<NSIndexPath *> *)indexPaths {
    if (self.prefetchTokens.count > 24) return;
    for (NSIndexPath *ip in indexPaths) {
        if (ip.item < 0 || ip.item >= (NSInteger)self.items.count) continue;
        NSDictionary *item = self.items[ip.item];
        if ([[LAStore sharedStore] cachedThumbnailForItem:item]) continue;
        if (self.prefetchTokens[item[@"id"]]) continue;
        __weak typeof(self) weakSelf = self;
        CGFloat prefetchTarget = self.collection.bounds.size.width /
            MAX(1, self.columns) *
            [UIScreen mainScreen].nativeScale * 1.5;
        NSUUID *token = [[LAStore sharedStore]
            loadThumbnailForItem:item targetLongEdge:prefetchTarget
                      completion:^(UIImage *img) {
                (void)img;
                [weakSelf.prefetchTokens removeObjectForKey:item[@"id"]];
            }];
        self.prefetchTokens[item[@"id"]] = token;
    }
}
- (void)collectionView:(UICollectionView *)collectionView
    cancelPrefetchingForItemsAtIndexPaths:
        (NSArray<NSIndexPath *> *)indexPaths {
    for (NSIndexPath *ip in indexPaths) {
        if (ip.item < 0 || ip.item >= (NSInteger)self.items.count) continue;
        NSString *itemID = self.items[ip.item][@"id"];
        NSUUID *token = self.prefetchTokens[itemID];
        if (token) {
            [[LAStore sharedStore] cancelThumbnailLoad:token];
            [self.prefetchTokens removeObjectForKey:itemID];
        }
    }
}
- (void)setSelecting:(BOOL)selecting {
    if (selecting) [self stopZoneScroll]; // v4.51
    _selecting = selecting;
    if (!selecting) [self.selectedIDs removeAllObjects];
    // Only visible cells change appearance; full reloadData
    // re-laid-out the whole grid on every select toggle.
    [self refreshBottomBar];
    // v3.19: start the bar spring before the synchronous cell
    // reload + top-bar rebuild, which stole its first frames.
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf; if (!self) return;
        if (self.gridDeleteAnimating) { [self refreshTopBar]; return; }
        NSArray *visible = [self.collection indexPathsForVisibleItems];
        if (visible.count) [self.collection reloadItemsAtIndexPaths:visible];
        // v4.95: reloadItems recycles cells (prepareForReuse stops
        // preview playback); without this, poster-less videos
        // (Files scan imports) stayed blank until the next scroll.
        [self scheduleThumbPlayback];
        [self refreshTopBar];
    });
}

- (void)twoFingerTapped {
    if (self.selecting &&
        [LAAppSettings sharedSettings].doubleTapExitSelect)
        [self setSelecting:NO];
}
- (void)switchToScope:(NSDictionary *)scope {
    [self stopZoneScroll]; // v4.51
    self.pendingRestoreMode = -1;
    self.pendingAnchorID = nil; // v4.42 anchor is scope-local
    if ([scope isEqual:self.scope]) {
        // v3.98: re-entering the current external source must
        // re-trigger its scan; the old early return left an
        // empty grid at 诊断：尚未扫描 with no scan ever queued.
        if ([scope[@"type"] isEqualToString:@"external"] &&
            self.items.count == 0) {
            [self reloadGrid];
            return;
        }
        [self scrollGridToPreferredEdge]; return;
    }
    if ([LAAppSettings sharedSettings].rememberScroll && self.scope) {
        [[NSUserDefaults standardUserDefaults]
            setDouble:self.collection.contentOffset.y
               forKey:[self scrollMemoryKeyForScope:self.scope]];
    }
    self.favFilter = NO; // switching albums leaves the filter
    self.favAnchorID = nil; // v4.57 anchor is scope-local
    self.favAnchorOrderedIDs = nil;
    self.favAnchorScope = nil;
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
            [self syncEffectiveSortKey];
            self.pendingScrollPreferredEdge = YES;
            [self lockNow]; // also reloads; scope is non-private now
            if (self.selecting) [self setSelecting:NO];
            [self refreshTopBar];
            [self scheduleSidebarRefresh];
    // v2.33: settle at the bottom after the sidebar-close /
    // cross-dissolve layout passes (they could clamp the offset
    // set during reload when contentSize was still stale).
    // Cleared early if the user drags the grid.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakSelf.pendingScrollPreferredEdge) {
            weakSelf.pendingScrollPreferredEdge = NO;
            [weakSelf scrollGridToPreferredEdge];
        }
    });
            return;
        }
    }
    _scope = scope;
    [self syncEffectiveSortKey];
    if ([scope[@"type"] isEqualToString:@"album"]) {
        [LAAppSettings sharedSettings].lastAlbumID = scope[@"albumId"];
    }
    if (self.selecting) [self setSelecting:NO];
    // v4.49: albums open on the browse-order edge （最新在顶部
    // 落顶部 / 最新在底部落底部）; 记住滚动位置 opt-in restores
    // the offset saved under the same browse order instead.
    self.pendingScrollPreferredEdge = YES;
    if ([LAAppSettings sharedSettings].rememberScroll) {
        NSNumber *saved = [[NSUserDefaults standardUserDefaults]
            objectForKey:[self scrollMemoryKeyForScope:scope]];
        if (saved) {
            self.pendingScrollPreferredEdge = NO;
            self.pendingRestoreOffset = saved;
        }
    }
    // System-style cross-dissolve on the grid + title, synced
    // with the sidebar close that follows (v2.27: hard cut
    // behind the panel read as stiff). Snapshot dissolve only;
    // no glass layer is scaled/faded.
    void (^applyScope)(void) = ^{
        [self reloadGrid];
        if (self.pendingScrollPreferredEdge)
            [self scrollGridToPreferredEdge];
        [self refreshTopBar];
    };
    if (UIAccessibilityIsReduceMotionEnabled()) {
        applyScope();
    } else {
        [UIView transitionWithView:self.collection duration:0.3
            options:UIViewAnimationOptionTransitionCrossDissolve |
                    UIViewAnimationOptionBeginFromCurrentState |
                    UIViewAnimationOptionAllowUserInteraction
            animations:applyScope completion:nil];
    }
    // Selection highlight refresh deferred past the sidebar
    // close animation; rebuild+reload here blocked it.
    [self scheduleSidebarRefresh];
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView != self.collection) return;
    // v4.51: any pull on the thumbnails stops the zone run.
    [self stopZoneScroll];
    self.pendingScrollPreferredEdge = NO;
    // v3.81 opt-in: hide bottom-left ... while scrolling.
    if ([LAAppSettings sharedSettings].hideDotsOnScroll &&
        !self.selecting && !self.moreHiddenByScroll) {
        self.moreHiddenByScroll = YES;
        [self applyMoreVisibilityAnimated:YES];
    }
}
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView
                  willDecelerate:(BOOL)decelerate {
    if (scrollView != self.collection || decelerate) return;
    if (self.moreHiddenByScroll) {
        self.moreHiddenByScroll = NO;
        [self applyMoreVisibilityAnimated:YES];
    }
    [self updateThumbPlayback]; // scroll ended: catch up now
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView != self.collection) return;
    if (self.moreHiddenByScroll) {
        self.moreHiddenByScroll = NO;
        [self applyMoreVisibilityAnimated:YES];
    }
    [self updateThumbPlayback]; // scroll ended: catch up now
}
- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView {
    if (scrollView != self.collection) return;
    [self updateThumbPlayback]; // programmatic jump landed
}
// v2.57: official iOS 26 UIScrollEdgeEffect on the grid's
// top edge (soft style, same as system Photos). No custom
// mask/backdrop. Reflection so the old local SDK compiles;
// on iOS < 26 this is a no-op. Re-applied on every layout
// because iOS 27 can re-resolve automatic to hard after
// the page appears.
- (void)applyTopEdgeEffect {
    if (!self.collection) return;
    Class styleCls = NSClassFromString(@"UIScrollEdgeEffectStyle");
    Class interactionCls = NSClassFromString(@"UIScrollEdgeElementContainerInteraction");
    if (!styleCls || !interactionCls) return;
    if (![self.collection respondsToSelector:NSSelectorFromString(@"topEdgeEffect")]) return;
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id effect = [self.collection performSelector:NSSelectorFromString(@"topEdgeEffect")];
        id soft = nil;
        if ([styleCls respondsToSelector:NSSelectorFromString(@"softStyle")])
            soft = [styleCls performSelector:NSSelectorFromString(@"softStyle")];
        if (!soft && [styleCls respondsToSelector:NSSelectorFromString(@"soft")])
            soft = [styleCls performSelector:NSSelectorFromString(@"soft")];
        if (!effect || !soft) return;
        // Re-apply on EVERY layout (v2.65): iOS 27 re-resolves
        // automatic->hard after appear; the v2.64 one-shot
        // topEdgeInstalled gate meant the soft style was set
        // once (possibly before the window) and then lost.
        [effect performSelector:NSSelectorFromString(@"setStyle:") withObject:soft];
        if ([effect respondsToSelector:NSSelectorFromString(@"setHidden:")]) {
            NSMethodSignature *sig = [effect methodSignatureForSelector:NSSelectorFromString(@"setHidden:")];
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:effect];
            [inv setSelector:NSSelectorFromString(@"setHidden:")];
            BOOL no = NO;
            [inv setArgument:&no atIndex:2];
            [inv invoke];
        }
        if (!self.topEdgeContainer) {
            // v2.65: container must be interaction-ENABLED for
            // the interaction to shape the effect (v2.64 set
            // userInteractionEnabled=NO, so nothing drew), and
            // the shaping descendant must have non-clear
            // content (a clear-text label is ignored). The
            // container itself passes touches through via
            // hitTest in LAEdgeContainerView; the shape label
            // is near-invisible (alpha 0.01) -- blur only, no
            // visible entry, per user instruction.
            self.topEdgeContainer = [[LAEdgeContainerView alloc] initWithFrame:CGRectZero];
            self.topEdgeContainer.backgroundColor = [UIColor clearColor];
            UILabel *shape = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, 300, 44)];
            shape.text = @" ";
            shape.textColor = [UIColor colorWithWhite:1 alpha:0.01];
            shape.backgroundColor = [UIColor colorWithWhite:1 alpha:0.01];
            [self.topEdgeContainer addSubview:shape];
            [self.view insertSubview:self.topEdgeContainer aboveSubview:self.collection];
            id interaction = [[interactionCls alloc] init];
            [interaction setValue:self.collection forKey:@"scrollView"];
            [interaction setValue:@(UIRectEdgeTop) forKey:@"edge"];
            [self.topEdgeContainer addInteraction:interaction];
            self.topEdgeInstalled = YES;
        }
#pragma clang diagnostic pop
    } @catch (NSException *e) {}
}
// v2.54: both jump arrows live bottom-centre on the same row
// as the ... circle; appear/disappear with a native spring
// (translation only -- glass never animates alpha/scale).
- (void)setScrollArrowTop:(BOOL)top shown:(BOOL)shown {
    UIVisualEffectView *glass = top ? self.scrollTopGlass
                                    : self.scrollBottomGlass;
    UIButton *button = top ? self.scrollTopButton
                           : self.scrollBottomButton;
    // v4.53: a mid-hide arrow is still !hidden; re-showing it
    // (zone run stopped quickly) must cancel the hide spring
    // instead of early-returning and letting it vanish.
    if (shown == !glass.hidden &&
        (!shown || CGAffineTransformIsIdentity(glass.transform)))
        return;
    if (shown) {
        [glass.layer removeAllAnimations];
        [button.layer removeAllAnimations];
        glass.hidden = NO; button.hidden = NO;
        glass.transform = CGAffineTransformMakeTranslation(0, 14);
        button.transform = glass.transform;
        LAAnimateSpring(0.38, 0.82, 0.4, ^{
            glass.transform = CGAffineTransformIdentity;
            button.transform = CGAffineTransformIdentity;
        }, nil);
    } else {
        LAAnimateSpring(0.3, 0.9, 0, ^{
            glass.transform = CGAffineTransformMakeTranslation(0, 14);
            button.transform = glass.transform;
        }, ^(BOOL finished) {
            if (finished) {
                glass.hidden = YES; button.hidden = YES;
                glass.transform = CGAffineTransformIdentity;
                button.transform = CGAffineTransformIdentity;
            }
        });
    }
}
- (void)hideScrollArrows {
    if (self.scrollArrowDragging) return; // v4.32: never vanish mid-drag
    [self setScrollArrowTop:YES shown:NO];
    [self setScrollArrowTop:NO shown:NO];
}
// v4.32: press-hold drag on a shown arrow moves the shared
// to-top/to-bottom spot (only one shows at a time). A plain
// tap still jumps: the pan only recognises once the finger
// moves, and cancels the button touch so releasing after a
// drag never fires the jump. Position persists as a bounds
// fraction, so rotation/resize keeps the spot.
- (void)scrollArrowPanned:(UIPanGestureRecognizer *)pan {
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.scrollArrowDragStart = self.scrollTopButton.center;
        self.scrollArrowDragging = YES;
        [self.scrollArrowTimer invalidate];
        self.scrollArrowTimer = nil;
        // Grabbing mid show/hide spring: drop the translation
        // so the circle sits exactly under the finger.
        for (UIView *v in @[self.scrollTopGlass, self.scrollTopButton,
                            self.scrollBottomGlass, self.scrollBottomButton]) {
            [v.layer removeAllAnimations];
            v.transform = CGAffineTransformIdentity;
        }
        LAHapticSelection();
    }
    CGPoint t = [pan translationInView:self.view];
    CGPoint c = CGPointMake(self.scrollArrowDragStart.x + t.x,
                            self.scrollArrowDragStart.y + t.y);
    c.x = MAX(8 + 25, MIN(b.size.width - 8 - 25, c.x));
    c.y = MAX(safe.top + 4 + 25,
              MIN(b.size.height - safe.bottom - 4 - 25, c.y));
    for (UIView *v in @[self.scrollTopGlass, self.scrollTopButton,
                        self.scrollBottomGlass, self.scrollBottomButton])
        v.center = c;
    if (pan.state == UIGestureRecognizerStateEnded ||
        pan.state == UIGestureRecognizerStateCancelled ||
        pan.state == UIGestureRecognizerStateFailed) {
        LAAppSettings *s = [LAAppSettings sharedSettings];
        s.scrollArrowCenterX = c.x / b.size.width;
        s.scrollArrowCenterY = c.y / b.size.height;
        self.scrollArrowDragging = NO;
        // Restart the usual auto-hide from release.
        [self.scrollArrowTimer invalidate];
        self.scrollArrowTimer = [NSTimer
            scheduledTimerWithTimeInterval:2.5 target:self
            selector:@selector(hideScrollArrows) userInfo:nil repeats:NO];
    }
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView != self.collection) return;
    // v5.42: early behaviour -- thumbnail starts and
    // generation requests run DURING scrolling on an 80ms
    // throttle (v3.71), so cells are already moving when
    // they arrive. v5.40 gated everything to scroll-settle,
    // which read as "nothing plays until I stop". The pass
    // itself is cheap now (memoised keys + memory index);
    // player builds are synchronous and metadata-free.
    NSTimeInterval tNow = [NSDate date].timeIntervalSince1970;
    if (tNow - self.lastThumbPlayUpdate > 0.08) {
        self.lastThumbPlayUpdate = tNow;
        [self updateThumbPlayback];
    }
    CGFloat y = scrollView.contentOffset.y;
    if (self.scrollArrowDragging) { // v4.32: momentum behind the drag must not swap/hide the arrow
        self.scrollTrackY = y;
        return;
    }
    CGFloat dy = y - self.scrollTrackY;
    self.scrollTrackY = y;
    // v4.53: zone auto-scroll must not summon the jump arrows.
    if (self.zoneScrollLink) return;
    if (fabs(dy) < 0.5) return;
    NSInteger dir = dy > 0 ? 1 : -1; // 1 toward bottom, -1 toward top
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (dir != self.scrollTrackDirection) {
        self.scrollTrackDirection = dir;
        self.scrollTrackStartY = y;
        self.scrollTrackStartTime = now;
        return;
    }
    // Sustained same-direction scroll: >500pt over >0.6s.
    if (![LAAppSettings sharedSettings].scrollArrows) { [self hideScrollArrows]; return; }
    if (fabs(y - self.scrollTrackStartY) > 500 &&
        now - self.scrollTrackStartTime > 0.6) {
        CGFloat maxY = scrollView.contentSize.height -
            scrollView.bounds.size.height + scrollView.contentInset.bottom;
        BOOL showTop = dir < 0 && y > -scrollView.contentInset.top + 200;
        BOOL showBottom = dir > 0 && y < maxY - 200; // v4.30: arrows sit clear of the pill, show while selecting too
        [self setScrollArrowTop:YES shown:showTop];
        [self scheduleViewerPreload];
        [self setScrollArrowTop:NO shown:showBottom];
        [self.scrollArrowTimer invalidate];
        self.scrollArrowTimer = [NSTimer
            scheduledTimerWithTimeInterval:2.5 target:self
            selector:@selector(hideScrollArrows) userInfo:nil repeats:NO];
    }
}
// v3.10/v3.11/v3.14: thumbnail autoplay (video + Live). Existing players keep
// playing during scroll (benchmark recording); new ones start
// on the 80ms throttled scroll pass (v5.42) or this 0.2s
// debounced pass for non-scroll triggers. v3.11 plays pre-generated
// preview files (LAPreviewCache) with no concurrency cap --
// originals stuttered past a handful of simultaneous decodes.
// Off-screen / reused cells stop in prepareForReuse + the sweep
// in updateThumbPlayback.
- (void)scheduleThumbPlayback {
    NSUInteger token = ++self.thumbPlayToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf || token != weakSelf.thumbPlayToken) return;
        [weakSelf updateThumbPlayback];
    });
}
- (void)updateThumbPlayback {
    NSTimeInterval diagT0 = CACurrentMediaTime(); // v5.46 diag
    LAAppSettings *playSettings = [LAAppSettings sharedSettings];
    BOOL on = (playSettings.thumbAutoPlay ||
               playSettings.liveThumbAutoPlay) &&
              !self.presentedViewController && self.view.window &&
              [UIApplication sharedApplication].applicationState ==
                  UIApplicationStateActive;
    // v5.40: a settle pass with nothing presented owns the
    // resume (finger-down suspension, sheet close, viewer
    // close all funnel here); never resume in background.
    if (!self.presentedViewController && self.view.window &&
        [UIApplication sharedApplication].applicationState ==
            UIApplicationStateActive)
        [[LAPreviewCache sharedCache] setSuspended:NO];
    // v3.11: every visible video thumbnail plays its cached
    // preview file -- no concurrency cap. Not generated yet:
    // static poster while LAPreviewCache transcodes in the
    // background, then playback starts on completion.
    // (cell,item) pairs; UIView is not NSCopying, no dict keys.
    NSMutableArray<NSArray *> *candidates = [NSMutableArray array];
    NSMutableSet<LAGridCell *> *candidateCells = [NSMutableSet set];
    if (on) {
        for (NSIndexPath *ip in [self.collection indexPathsForVisibleItems]) {
            if (ip.item < 0 || ip.item >= (NSInteger)self.items.count)
                continue;
            NSDictionary *item = self.items[ip.item];
            // v3.14: Live photos autoplay their paired video in
            // the grid too (preview-cached like videos); external
            // Live = still with a same-basename .mov sibling.
            // v3.16: video and Live have separate switches.
            BOOL isLive = [LAStore isLiveItem:item];
            BOOL playable = ([item[@"kind"] isEqualToString:@"video"] &&
                             playSettings.thumbAutoPlay) ||
                            (isLive && playSettings.liveThumbAutoPlay);
            if (!playable && !isLive &&
                playSettings.liveThumbAutoPlay &&
                [item[@"externalPath"] length] &&
                [item[@"kind"] isEqualToString:@"image"]) {
                // v3.99: scan records liveSibling from the
                // enumerated set; stat-ing the provider per
                // visible cell on main stalled scroll updates.
                if (item[@"liveSibling"])
                    playable = [item[@"liveSibling"] boolValue];
                else {
                    NSString *base = [item[@"externalPath"]
                        stringByDeletingPathExtension];
                    NSFileManager *fm = [NSFileManager defaultManager];
                    playable = [fm fileExistsAtPath:
                                    [base stringByAppendingPathExtension:@"mov"]] ||
                               [fm fileExistsAtPath:
                                    [base stringByAppendingPathExtension:@"MOV"]];
                }
            }
            if (!playable) continue;
            UICollectionViewCell *c =
                [self.collection cellForItemAtIndexPath:ip];
            if ([c isKindOfClass:[LAGridCell class]]) {
                // v5.41: key + cache state computed once here
                // (memoised key, memory index); centre distance
                // orders starts below.
                NSString *key = [[LAPreviewCache sharedCache]
                    previewKeyForItem:item];
                BOOL cached = [[LAPreviewCache sharedCache]
                    cachedPreviewURLForKey:key] != nil;
                CGFloat dx = CGRectGetMidX(c.frame) -
                    (self.collection.contentOffset.x +
                     self.collection.bounds.size.width / 2);
                CGFloat dy = CGRectGetMidY(c.frame) -
                    (self.collection.contentOffset.y +
                     self.collection.bounds.size.height / 2);
                [candidates addObject:@[(LAGridCell *)c, item, key,
                    @(cached), @(dx * dx + dy * dy)]];
                [candidateCells addObject:(LAGridCell *)c];
            }
        }
    }
    // v5.41: cached previews first, then nearest the
    // viewport centre -- playable cells start ahead of
    // uncached generation requests. Every visible candidate
    // still starts (no playback cap).
    // v5.45: while scrolling, reverse the distance order --
    // the newly appearing edge cells are the ones that must
    // start first; centre cells are already playing. At
    // rest, centre-first as before.
    BOOL thumbScrolling = self.collection.isDragging ||
                          self.collection.isDecelerating;
    [candidates sortUsingComparator:
        ^NSComparisonResult(NSArray *a, NSArray *b) {
            BOOL ca = [a[3] boolValue], cb = [b[3] boolValue];
            if (ca != cb) return ca ? NSOrderedAscending
                                    : NSOrderedDescending;
            return thumbScrolling ? [b[4] compare:a[4]]
                                  : [a[4] compare:b[4]];
        }];
    for (UICollectionViewCell *c in self.collection.visibleCells)
        if ([c isKindOfClass:[LAGridCell class]] &&
            ![candidateCells containsObject:(LAGridCell *)c])
            [(LAGridCell *)c stopThumbPlayback];
    // v5.42: queued normal transcodes for items that left
    // the visible set drop to Low priority and stay queued
    // as prefetch (early behaviour); v5.40 cancelled them,
    // so generation never ran ahead of the scroll.
    {
        // v5.45: pass the keys already computed for the
        // candidates; demote used to recompute keyForItem
        // per item every pass.
        NSMutableSet<NSString *> *candidateKeys =
            [NSMutableSet setWithCapacity:candidates.count];
        for (NSArray *pair in candidates)
            [candidateKeys addObject:pair[2]];
        [[LAPreviewCache sharedCache]
            demoteQueuedPreviewsExceptKeys:candidateKeys];
    }
    // v5.42: every candidate processes in this pass, no
    // settle gate and no stagger (v5.40). Player builds are
    // synchronous but touch no asset metadata (v5.44).
    __weak typeof(self) weakSelf = self;
    void (^processPair)(NSArray *) = ^(NSArray *pair) {
        LAGridCell *cell = pair[0];
        NSString *itemID = cell.itemID;
        if (!itemID) return;
        NSDictionary *item = pair[1];
        if (![item[@"id"] isEqualToString:itemID]) return;
        if (![weakSelf.collection.visibleCells containsObject:cell])
            return;
        // v5.31: judge by spec key, not item id alone -- after
        // a custom/global spec change the old preview is still
        // playing under the same id and must be replaced.
        // v5.41: key carried from candidate build (memoised).
        NSString *key = pair[2];
        if ([cell.thumbPlayingID isEqualToString:itemID] &&
            [cell.thumbPlayingKey isEqualToString:key]) {
            [cell.thumbPlayer play];
            return; // already playing
        }
        NSURL *preview = [[LAPreviewCache sharedCache]
            cachedPreviewURLForKey:key]; // no key recompute
        if (preview) {
            [cell startThumbPlayback:[AVPlayerItem playerItemWithURL:preview]
                              itemID:itemID key:key
                          diagSource:@"pass" diagCacheHit:YES
                         diagColumns:weakSelf.columns diagTrigger:diagT0];
        } else if (![cell.thumbRequestedKey isEqualToString:key]) {
            // v4.31: one in-flight request per cell/item; repeated
            // passes re-asked for every uncached preview.
            // v5.31: keyed by spec, so a new spec re-asks even
            // while an old-spec request is still in flight.
            if ([cell.thumbPlayingID isEqualToString:itemID])
                [cell stopThumbPlayback]; // old spec: stop now
            cell.thumbRequestedID = itemID;
            cell.thumbRequestedKey = key;
            __weak LAGridCell *weakCell = cell;
            __weak typeof(self) weakRoot = self;
            [[LAPreviewCache sharedCache] ensurePreviewForItem:item
                completion:^(NSURL *url) {
                    if ([weakCell.thumbRequestedKey isEqualToString:key]) {
                        weakCell.thumbRequestedID = nil;
                        weakCell.thumbRequestedKey = nil;
                    }
                    // v5.26: never resurrect thumbnail playback
                    // under the viewer / off-window, nor on a
                    // cell that scrolled off screen while
                    // generating, nor when the spec changed
                    // under it. v5.42: mid-scroll is fine --
                    // generation completing starts playback at
                    // once, like the early versions.
                    if (url && weakRoot &&
                        !weakRoot.presentedViewController &&
                        weakRoot.view.window &&
                        [weakRoot.collection.visibleCells
                            containsObject:weakCell] &&
                        [weakCell.itemID isEqualToString:itemID] &&
                        [[[LAPreviewCache sharedCache]
                            previewKeyForItem:item]
                            isEqualToString:key] &&
                        !([weakCell.thumbPlayingID isEqualToString:itemID] &&
                          [weakCell.thumbPlayingKey isEqualToString:key]) &&
                        ([LAStore isLiveItem:item] ||
                         ([item[@"kind"] isEqualToString:@"image"] &&
                          [item[@"externalPath"] length])
                            ? [LAAppSettings sharedSettings].liveThumbAutoPlay
                            : [LAAppSettings sharedSettings].thumbAutoPlay))
                        [weakCell startThumbPlayback:
                            [AVPlayerItem playerItemWithURL:url]
                                              itemID:itemID key:key
                                          diagSource:@"gen" diagCacheHit:NO
                                         diagColumns:weakRoot.columns
                                         diagTrigger:CACurrentMediaTime()];
                }];
        }
    };
    for (NSArray *pair in candidates) processPair(pair);
}
// v2.90: preload viewer-size stills for the visible window
// (debounced until scrolling settles) so tap-to-open is sharp
// on the first frame like the benchmark.
- (void)scheduleViewerPreload {
    NSUInteger token = ++self.viewerPreloadToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf || token != weakSelf.viewerPreloadToken) return;
        if (weakSelf.presentedViewController) return;
        NSMutableArray *visible = [NSMutableArray array];
        NSArray *paths = [weakSelf.collection
            indexPathsForVisibleItems];
        paths = [paths sortedArrayUsingComparator:
            ^NSComparisonResult(NSIndexPath *a, NSIndexPath *b) {
                return [@(a.item) compare:@(b.item)];
            }];
        for (NSIndexPath *ip in paths)
            if (ip.item >= 0 &&
                ip.item < (NSInteger)weakSelf.items.count)
                [visible addObject:weakSelf.items[ip.item]];
        // v5.41: viewer-size preload is only the centre image
        // plus its immediate image neighbours (max 3), not the
        // whole screenful at high priority competing with
        // thumbnail decode/generation. Finger-down still
        // priority-loads the exact tapped item.
        if (paths.count) {
            NSInteger centre = ((NSIndexPath *)
                paths[paths.count / 2]).item;
            NSMutableArray *neighbours = [NSMutableArray array];
            for (NSInteger i = centre - 4; i <= centre + 4; i++) {
                if (i < 0 || i >= (NSInteger)weakSelf.items.count)
                    continue;
                NSDictionary *item = weakSelf.items[i];
                if ([item[@"kind"] isEqualToString:@"video"] ||
                    [LAStore isGIFItem:item]) continue;
                [neighbours addObject:item];
                if (neighbours.count >= 3 &&
                    i >= centre) break;
            }
            // Keep the 3 nearest the centre when both sides hit.
            if (neighbours.count > 3)
                neighbours = [[neighbours subarrayWithRange:
                    NSMakeRange(neighbours.count - 3, 3)] mutableCopy];
            [[LAStore sharedStore]
                preloadViewerImagesForItems:neighbours];
        }
        // v4.00: dimensions/durations probe for the visible
        // external window only (scan no longer probes the
        // whole tree). Merge results and relayout in place.
        if ([weakSelf.scope[@"type"] isEqualToString:@"external"]) {
            NSMutableArray *need = [NSMutableArray array];
            for (NSDictionary *item in visible)
                if ([item[@"externalPath"] length] &&
                    ([item[@"width"] doubleValue] <= 0 ||
                     [item[@"height"] doubleValue] <= 0 ||
                     ([item[@"kind"] isEqualToString:@"video"] &&
                      [item[@"duration"] doubleValue] <= 0)))
                    [need addObject:item];
            if (need.count) {
                NSString *sid = weakSelf.scope[@"sourceId"];
                [LALibraries probeExternalVisibleItems:need
                    sourceID:sid
                  completion:^(NSDictionary *updates) {
                    if (!updates.count || !weakSelf) return;
                    NSMutableArray *merged =
                        [NSMutableArray arrayWithCapacity:
                            weakSelf.items.count];
                    BOOL changed = NO;
                    for (NSDictionary *item in weakSelf.items) {
                        NSDictionary *u =
                            updates[item[@"externalPath"] ?: @""];
                        if (!u) { [merged addObject:item]; continue; }
                        NSMutableDictionary *m = [item mutableCopy];
                        m[@"width"] = u[@"width"];
                        m[@"height"] = u[@"height"];
                        if ([u[@"duration"] doubleValue] > 0)
                            m[@"duration"] = u[@"duration"];
                        [merged addObject:m];
                        changed = YES;
                    }
                    if (!changed) return;
                    // v5.41: dimensions landed -- relayout in
                    // place and patch visible cells' aspect /
                    // duration. reloadData here recycled the
                    // whole screen and tore down every playing
                    // thumbnail for a metadata backfill.
                    CGPoint offset = weakSelf.collection.contentOffset;
                    weakSelf.items = merged;
                    [weakSelf syncLayoutAspects];
                    [weakSelf.collection.collectionViewLayout
                        invalidateLayout];
                    [weakSelf.collection layoutIfNeeded];
                    weakSelf.collection.contentOffset = offset;
                    for (NSIndexPath *ip in
                         [weakSelf.collection
                             indexPathsForVisibleItems]) {
                        if (ip.item < 0 ||
                            ip.item >= (NSInteger)merged.count)
                            continue;
                        UICollectionViewCell *c = [weakSelf.collection
                            cellForItemAtIndexPath:ip];
                        if (![c isKindOfClass:[LAGridCell class]])
                            continue;
                        LAGridCell *cell = (LAGridCell *)c;
                        NSDictionary *item = merged[ip.item];
                        double w = [item[@"width"] doubleValue];
                        double h = [item[@"height"] doubleValue];
                        if (w > 0 && h > 0) cell.aspect = h / w;
                        if ([item[@"kind"] isEqualToString:@"video"])
                            cell.durationText.text = LAFormatDuration(
                                [item[@"duration"] doubleValue]);
                        [cell setNeedsLayout];
                    }
                    [weakSelf updateThumbPlayback];
                }];
            }
        }
    });
}
- (void)scrollToTopTapped {
    [self hideScrollArrows];
    [self.collection setContentOffset:
        CGPointMake(0, -self.collection.contentInset.top) animated:YES];
}
- (void)scrollToBottomTapped {
    [self hideScrollArrows];
    [self.collection layoutIfNeeded];
    CGFloat maxY = MAX(-self.collection.contentInset.top,
        self.collection.contentSize.height -
        self.collection.bounds.size.height +
        self.collection.contentInset.bottom);
    [self.collection setContentOffset:CGPointMake(0, maxY) animated:YES];
}
- (void)scrollGridToBottom {
    // v5.41 single-screen landing: compute frames/content
    // size without creating cells, set the target offset,
    // then lay out ONCE at the target. The old order laid
    // out a screen at the previous album's offset (building
    // and tearing down its thumbnail players), then jumped
    // and laid out the real screen.
    [self.gridLayout prepareLayout];
    CGFloat maxY = MAX(-self.collection.contentInset.top,
                       self.gridLayout.contentSize.height -
                       self.collection.bounds.size.height +
                       self.collection.contentInset.bottom);
    [self.collection setContentOffset:CGPointMake(0, maxY) animated:NO];
    [self.collection layoutIfNeeded];
}
// v4.49: date criterion + 最新在顶部 lands at the top; every
// other case keeps the long-standing bottom landing (name/size
// order is untouched by browse order).
- (BOOL)browseLatestAtTop {
    return [LAAppSettings sharedSettings].browseOrder == 1 &&
        ![self.sortKey isEqualToString:@"name"] &&
        ![self.sortKey isEqualToString:@"size"];
}
- (void)scrollGridToPreferredEdge {
    if ([self browseLatestAtTop]) {
        [self.gridLayout prepareLayout]; // v5.41 see above
        [self.collection setContentOffset:
            CGPointMake(0, -self.collection.contentInset.top)
                                animated:NO];
        [self.collection layoutIfNeeded];
    } else {
        [self scrollGridToBottom];
    }
}
- (NSArray *)sortedItems:(NSArray *)items {
    // v2.30: sort applies to ALL libraries. System/external
    // items arrive date-ascending from their fetchers and used
    // to ignore the menu sort entirely.
    if (!items.count) return items;
    // Fast paths: fetchers deliver date-ascending; avoid an
    // O(n log n) boxed-comparator sort on the main thread for
    // multi-thousand-item system scopes.
    // v4.49: per-album sort picks the criterion （日期/名称/大小）;
    // 照片页浏览顺序 picks the date direction. Legacy dateDesc
    // overrides are the same 日期 criterion. Name/size ignore it.
    BOOL newestFirst =
        [LAAppSettings sharedSettings].browseOrder == 1;
    if ([self scopeReadOnly]) {
        if (![self.sortKey isEqualToString:@"name"] &&
            ![self.sortKey isEqualToString:@"size"]) {
            if (newestFirst)
                return [[items reverseObjectEnumerator] allObjects];
            return items;
        }
    }
    NSComparator cmp;
    if ([self.sortKey isEqualToString:@"name"]) {
        cmp = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [(a[@"originalName"] ?: @"")
                localizedStandardCompare:(b[@"originalName"] ?: @"")];
        };
    } else if ([self.sortKey isEqualToString:@"size"]) {
        cmp = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [@([b[@"fileSize"] longLongValue])
                compare:@([a[@"fileSize"] longLongValue])];
        };
    } else { // 日期： browse order decides newest top vs bottom
        cmp = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return newestFirst
                ? [@([b[@"createdAt"] doubleValue])
                      compare:@([a[@"createdAt"] doubleValue])]
                : [@([a[@"createdAt"] doubleValue])
                      compare:@([b[@"createdAt"] doubleValue])];
        };
    }
    return [items sortedArrayUsingComparator:cmp];
}
// Restore a captured grid offset, clamped to the new content.
- (void)restoreGridOffsetY:(CGFloat)y {
    [self.gridLayout prepareLayout]; // v5.41 single-screen
    CGFloat maxY = MAX(-self.collection.contentInset.top,
        self.gridLayout.contentSize.height -
        self.collection.bounds.size.height +
        self.collection.contentInset.bottom);
    [self.collection setContentOffset:
        CGPointMake(0, MIN(MAX(y, -self.collection.contentInset.top), maxY))
                                animated:NO];
    [self.collection layoutIfNeeded];
}
// v4.42: put the anchored survivor back at its captured
// screen Y. Returns YES when the anchor was found/applied.
- (BOOL)applyPendingAnchor {
    if (!self.pendingAnchorID.length) return NO;
    NSInteger idx = -1;
    for (NSInteger i = 0; i < (NSInteger)self.items.count; i++) {
        if ([self.items[i][@"id"] isEqualToString:self.pendingAnchorID]) {
            idx = i; break;
        }
    }
    if (idx < 0) return NO;
    [self.gridLayout prepareLayout];
    CGRect f = [self.gridLayout frameForItem:idx];
    if (f.size.height <= 0) return NO;
    [self restoreGridOffsetY:f.origin.y - self.pendingAnchorScreenY];
    return YES;
}
- (void)reloadGrid {
    self.pendingDeleteKeysCache = nil; // v4.67 re-read marks
    [self refreshPendingDeleteButton];
    [self refreshEffCache]; // v4.31 eff snapshot per reload
    [self syncEffectiveSortKey]; // v3.25 per-album sort
    // v2.31: reloadData + layout invalidation used to drop the
    // grid back to the top (tap ... / pick a view option, return
    // from viewer/settings, store change). Capture and restore
    // unless a scope change explicitly wants bottom/restore.
    CGFloat keepY = self.collection.contentOffset.y;
    BOOL keepOffset = self.items.count > 0 &&
        !self.pendingScrollPreferredEdge && !self.pendingRestoreOffset &&
        !self.pendingAnchorID.length;
    NSString *search = self.searchVisible ? self.searchBar.text : nil;
    NSDictionary *prevGridScope = self.lastGridScope;
    self.lastGridScope = [self.scope copy];
    if ([self scopeReadOnly]) {
        // v2.25: show cache instantly, refresh in background;
        // never fetch/scan on the main thread (switch stall).
        NSArray *cached = [LALibraries cachedItemsForScope:self.scope];
        // v4.42: a system change invalidates the cache, so the
        // post-delete reload read an empty cache, emptied the
        // grid and clamped the offset to the top before the
        // background refresh landed. Same scope: keep showing
        // current items until fresh ones arrive.
        if (cached.count || ![self.scope isEqual:prevGridScope] ||
            !self.items.count)
            self.items = [self sortedItems:cached];
        NSUInteger token = ++self.gridLoadToken;
        NSDictionary *scopeCopy = [self.scope copy];
        __weak typeof(self) weakSelf = self;
        [LALibraries refreshItemsForScope:scopeCopy
                               completion:^(NSArray *fresh) {
            if (!weakSelf || token != weakSelf.gridLoadToken) return;
            if (weakSelf.pinchActive) {
                // Replacing items + reloadData mid-pinch fought
                // the anchor (system library only -- local has no
                // async refresh). Apply after the pinch ends.
                weakSelf.deferredGridRefresh = ^{
                    if (token == weakSelf.gridLoadToken)
                        [weakSelf reloadGrid];
                };
                return;
            }
            if (![weakSelf.scope isEqual:scopeCopy]) return;
            // Re-apply search/fav filters: fresh is unfiltered,
            // assigning it raw dropped the filter while the
            // title/heart still showed it (audit v2.31).
            NSArray *filtered = [weakSelf sortedItems:fresh];
            NSString *q = weakSelf.searchVisible
                ? weakSelf.searchBar.text : nil;
            if (q.length) {
                NSMutableArray *f = [NSMutableArray array];
                for (NSDictionary *i in filtered)
                    if ([i[@"originalName"]
                            localizedCaseInsensitiveContainsString:q])
                        [f addObject:i];
                filtered = f;
            }
            if (weakSelf.favFilter) {
                NSMutableArray *f = [NSMutableArray array];
                for (NSDictionary *i in filtered)
                    if ([i[@"favorite"] boolValue]) [f addObject:i];
                filtered = f;
            }
            // v3.69: same ids but newly probed external dimensions
            // must still land, or layouts stay square forever.
            BOOL dimsChanged = NO;
            if (filtered.count == weakSelf.items.count) {
                for (NSUInteger i = 0; i < filtered.count; i++) {
                    if ([filtered[i][@"width"] doubleValue] !=
                            [weakSelf.items[i][@"width"] doubleValue] ||
                        [filtered[i][@"height"] doubleValue] !=
                            [weakSelf.items[i][@"height"] doubleValue] ||
                        [filtered[i][@"favorite"] boolValue] !=
                            [weakSelf.items[i][@"favorite"] boolValue] ||
                        [filtered[i][@"hidden"] boolValue] !=
                            [weakSelf.items[i][@"hidden"] boolValue]) {
                        dimsChanged = YES; break;
                    }
                }
            }
            if (!dimsChanged &&
                filtered.count == weakSelf.items.count &&
                [filtered.firstObject[@"id"] isEqual:weakSelf.items.firstObject[@"id"]] &&
                [filtered.lastObject[@"id"] isEqual:weakSelf.items.lastObject[@"id"]]) {
                // v3.98: an empty external scan lands here
                // (0 == 0, first/last id both nil); refresh the
                // empty-state diagnostic or it stays at the
                // pre-scan 尚未扫描 text forever.
                if (filtered.count == 0 &&
                    [scopeCopy[@"type"] isEqualToString:@"external"] &&
                    ![scopeCopy[@"hiddenOnly"] boolValue]) {
                    weakSelf.emptyLabel.hidden = NO;
                    weakSelf.emptyLabel.text =
                        [NSString stringWithFormat:
                            @"这里还没有内容\n诊断：%@",
                            [LALibraries
                                externalScanDiagnosticForSourceID:
                                    scopeCopy[@"sourceId"]]];
                    weakSelf.countFooter.label.text =
                        [weakSelf countText];
                }
                // Settle pending flags or the next reload jumps.
                if (weakSelf.pendingAnchorID.length) {
                    if (![weakSelf applyPendingAnchor] &&
                        weakSelf.pendingRestoreOffset)
                        [weakSelf restoreGridOffsetY:
                            weakSelf.pendingRestoreOffset.doubleValue];
                    weakSelf.pendingAnchorID = nil;
                    weakSelf.pendingRestoreOffset = nil;
                } else if (weakSelf.pendingRestoreOffset) {
                    CGFloat y = weakSelf.pendingRestoreOffset.doubleValue;
                    weakSelf.pendingRestoreOffset = nil;
                    [weakSelf restoreGridOffsetY:y];
                } else if (weakSelf.pendingScrollPreferredEdge)
                    [weakSelf scrollGridToPreferredEdge];
                // v5.41: async refresh landed -- start visible
                // thumbnails explicitly, no scroll-event wait.
                [weakSelf updateThumbPlayback];
                return; // unchanged
            }
            CGFloat asyncKeepY = weakSelf.collection.contentOffset.y;
            BOOL asyncKeep = weakSelf.items.count > 0 &&
                !weakSelf.pendingScrollPreferredEdge &&
                !weakSelf.pendingRestoreOffset &&
                !weakSelf.pendingAnchorID.length;
            weakSelf.items = filtered;
            [weakSelf applyGridSpacing];
            [weakSelf syncLayoutAspects];
            [weakSelf.collection reloadData];
            if (asyncKeep) [weakSelf restoreGridOffsetY:asyncKeepY];
            weakSelf.countFooter.label.text = [weakSelf countText];
            weakSelf.emptyLabel.hidden = filtered.count > 0;
            if (weakSelf.pendingAnchorID.length) {
                BOOL anchored = [weakSelf applyPendingAnchor];
                NSNumber *fallback = weakSelf.pendingRestoreOffset;
                weakSelf.pendingAnchorID = nil;
                weakSelf.pendingRestoreOffset = nil;
                if (!anchored && fallback)
                    [weakSelf restoreGridOffsetY:fallback.doubleValue];
            } else if (weakSelf.pendingRestoreOffset) {
                CGFloat y = weakSelf.pendingRestoreOffset.doubleValue;
                weakSelf.pendingRestoreOffset = nil;
                [weakSelf restoreGridOffsetY:y]; // v5.41
            } else if (weakSelf.pendingScrollPreferredEdge) {
                [weakSelf scrollGridToPreferredEdge];
            }
            // v5.41: explicit staggered start after the async
            // reload's final layout (see above).
            [weakSelf updateThumbPlayback];
        }];
    } else {
        self.items = [self sortedItems:
            [[LAStore sharedStore] itemsForScope:self.scope
                                          search:search
                                            sort:self.sortKey]];
    }
    if (search.length && [self scopeReadOnly]) {
        NSMutableArray *f = [NSMutableArray array];
        for (NSDictionary *i in self.items)
            if ([i[@"originalName"] localizedCaseInsensitiveContainsString:search])
                [f addObject:i];
        self.items = f;
    }
    if (self.favFilter) { // current scope only; scope items already exclude private content unless inside an unlocked private album
        NSMutableArray *favs = [NSMutableArray array];
        for (NSDictionary *i in self.items)
            if ([i[@"favorite"] boolValue]) [favs addObject:i];
        self.items = favs;
    }
    // Drop selections that no longer exist in this scope.
    if (self.selecting && self.selectedIDs.count) {
        NSMutableSet *valid = [NSMutableSet setWithCapacity:self.items.count];
        for (NSDictionary *i in self.items) [valid addObject:i[@"id"]];
        [self.selectedIDs intersectSet:valid];
    }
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
        } else if ([type isEqualToString:@"hidden"] ||
                   [self.scope[@"hiddenOnly"] boolValue]) {
            self.emptyLabel.text = @"没有隐藏的照片或视频";
        } else if (self.favFilter) {
            self.emptyLabel.text = @"还没有收藏的照片\n打开照片点底部爱心即可收藏";
        } else if (search.length) {
            self.emptyLabel.text = @"没有找到匹配的照片或视频";
        } else if ([type isEqualToString:@"external"]) {
            // v3.96: zero-count external folder explains itself.
            self.emptyLabel.text = [NSString stringWithFormat:
                @"这里还没有内容\n诊断：%@",
                [LALibraries externalScanDiagnosticForSourceID:
                    self.scope[@"sourceId"]]];
        } else if ([self scopeReadOnly]) {
            self.emptyLabel.text = @"这里还没有内容";
        } else {
            self.emptyLabel.text = @"这里还没有内容\n点右上角导入按钮，或从其他 App 分享到「本地相册」";
        }
    }
    [self refreshBottomBar];
    if (self.pendingScrollPreferredEdge && self.items.count) {
        [self scrollGridToPreferredEdge]; // pending cleared on settle/drag
    } else if (self.pendingAnchorID.length) {
        // Apply now if the survivor is already listed, but
        // read-only scopes refresh again in the background
        // (deleted rows leaving shifts everything), so keep
        // the anchor pinned until that completion re-applies.
        BOOL anchored = [self applyPendingAnchor];
        if (![self scopeReadOnly]) {
            if (!anchored && self.pendingRestoreOffset)
                [self restoreGridOffsetY:
                    self.pendingRestoreOffset.doubleValue];
            self.pendingAnchorID = nil;
            self.pendingRestoreOffset = nil;
        }
    } else if (self.pendingRestoreOffset) {
        CGFloat y = self.pendingRestoreOffset.doubleValue;
        // Read-only scopes reload again when the background
        // refresh lands; consuming the pinned offset on this
        // cache reload (whose content may be shorter) clamped
        // it to the top and the async reload then kept the
        // top -- the multi-select delete jump. Keep it pinned
        // until the async completion applies it.
        if (![self scopeReadOnly]) self.pendingRestoreOffset = nil;
        [self restoreGridOffsetY:y];
    } else if (keepOffset) {
        [self restoreGridOffsetY:keepY];
    }
    // v5.41: explicit staggered thumbnail start after every
    // reload's final layout (album switch included) instead
    // of relying on scroll/settle side effects. Gates inside
    // (presented / scrolling / background) keep it safe.
    [self updateThumbPlayback];
    [self scheduleViewerPreload]; // v2.90
}

- (void)reloadAll {
    // If the current private album got locked/deleted, fall back to all.
    if ([self.scope[@"type"] isEqualToString:@"album"]) {
        NSDictionary *album = [[LAStore sharedStore] albumWithID:self.scope[@"albumId"]];
        if (!album || ([album[@"private"] boolValue] && self.unlockMode == LAUnlockLocked)) {
            // v2.50: launch defaults to system library (benchmark
    // opens on 最近项目), segment selected on system.
    self.scope = @{@"type": @"system", @"smart": @"recent",
                   @"title": @"最近项目", @"symbol": @"clock"};
        }
    }
    [self reloadGrid];
    [self refreshTopBar];
    [self rebuildSidebar]; // signature-gated reload inside
}


#pragma mark Album name pill (v3.72)

// Opt-in (la_album_name_pill, default off): floating glass
// capsule on the grid showing the current album/folder name,
// up to two lines. Glass comes from the factory, so it follows
// the global clear/regular switch like every other surface.
// Drag anywhere; near the horizontal/vertical centre it snaps
// to centre (selection haptic once per snap). Position persists
// as a bounds fraction, so rotation/resize keeps the spot.
- (void)buildAlbumNamePill {
    self.albumPill = LAGlassView(22, YES);
    self.albumPill.hidden = YES;
    self.albumPillLabel = [[UILabel alloc] init];
    self.albumPillLabel.font =
        [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.albumPillLabel.textColor = [UIColor labelColor];
    self.albumPillLabel.textAlignment = NSTextAlignmentCenter;
    self.albumPillLabel.numberOfLines = 2;
    self.albumPillLabel.lineBreakMode = NSLineBreakByWordWrapping; // v3.73 explicit \n = second line
    [self.albumPill.contentView addSubview:self.albumPillLabel];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(albumPillPanned:)];
    [self.albumPill addGestureRecognizer:pan];
    [self.view addSubview:self.albumPill];
    [self refreshAlbumNamePill];
}

- (void)refreshAlbumNamePill {
    if (!self.albumPill) return;
    BOOL on = [LAAppSettings sharedSettings].albumNamePill;
    self.albumPill.hidden = !on || self.selecting;
    if (!on) return;
    NSString *name = [self scopeTitle];
    if (![self.albumPillLabel.text isEqualToString:name])
        self.albumPillLabel.text = name;
    self.albumPill.accessibilityLabel = name;
    [self layoutAlbumNamePill];
}

- (void)layoutAlbumNamePill {
    if (!self.albumPill || self.albumPill.hidden ||
        self.albumPillDragging) return; // drag owns the centre
    CGRect b = self.view.bounds;
    if (b.size.width < 10 || b.size.height < 10) return;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat maxTextW = MIN(280.0, b.size.width - 64);
    CGSize text = [self.albumPillLabel sizeThatFits:
        CGSizeMake(maxTextW, CGFLOAT_MAX)];
    CGFloat w = MAX(80.0, MIN(b.size.width - 16, text.width + 44));
    CGFloat h = MAX(56.0, text.height + 28); // v3.73 taller, two lines fit
    LAAppSettings *s = [LAAppSettings sharedSettings];
    CGPoint c;
    if (s.albumPillCenterX >= 0 && s.albumPillCenterY >= 0) {
        c = CGPointMake(s.albumPillCenterX * b.size.width,
                        s.albumPillCenterY * b.size.height);
    } else { // default: top centre, below the island clearance
        c = CGPointMake(b.size.width / 2, safe.top + 8 + h / 2);
    }
    c.x = MAX(8 + w / 2, MIN(b.size.width - 8 - w / 2, c.x));
    c.y = MAX(safe.top + 4 + h / 2,
              MIN(b.size.height - safe.bottom - 4 - h / 2, c.y));
    self.albumPill.bounds = CGRectMake(0, 0, w, h);
    self.albumPill.center = c;
    CGFloat r = h / 2; // capsule; two lines grow the radius too
    self.albumPill.layer.cornerRadius = r;
    self.albumPill.contentView.layer.cornerRadius = r;
    self.albumPillLabel.frame = CGRectInset(self.albumPill.bounds, 22, 14);
}

- (void)albumPillPanned:(UIPanGestureRecognizer *)pan {
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGSize sz = self.albumPill.bounds.size;
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.albumPillDragStart = self.albumPill.center;
        self.albumPillSnappedX = NO;
        self.albumPillSnappedY = NO;
        self.albumPillDragging = YES;
    }
    CGPoint t = [pan translationInView:self.view];
    CGPoint c = CGPointMake(self.albumPillDragStart.x + t.x,
                            self.albumPillDragStart.y + t.y);
    // Snap to centre within 24pt, each axis independently.
    BOOL snapX = fabs(c.x - b.size.width / 2) < 24;
    BOOL snapY = fabs(c.y - b.size.height / 2) < 24;
    if (snapX) c.x = b.size.width / 2;
    if (snapY) c.y = b.size.height / 2;
    if ((snapX && !self.albumPillSnappedX) ||
        (snapY && !self.albumPillSnappedY))
        LAHapticSelection();
    self.albumPillSnappedX = snapX;
    self.albumPillSnappedY = snapY;
    c.x = MAX(8 + sz.width / 2, MIN(b.size.width - 8 - sz.width / 2, c.x));
    c.y = MAX(safe.top + 4 + sz.height / 2,
              MIN(b.size.height - safe.bottom - 4 - sz.height / 2, c.y));
    self.albumPill.center = c;
    if (pan.state == UIGestureRecognizerStateEnded ||
        pan.state == UIGestureRecognizerStateCancelled) {
        LAAppSettings *s = [LAAppSettings sharedSettings];
        s.albumPillCenterX = c.x / b.size.width;
        s.albumPillCenterY = c.y / b.size.height;
        self.albumPillDragging = NO;
    }
}

#pragma mark Bottom bar

- (void)buildBottomControls {
    // Reference bottom row: "…" circle bottom-left, search circle
    // bottom-right. Multi-select swaps in a floating glass capsule.
    self.moreGlass = LAGlassView(25, YES); // v3.29: 50pt, same as viewer share circle
    [self.view addSubview:self.moreGlass];
    UIButton *more = LAIconButtonSized(@"ellipsis", [UIColor labelColor], 17); // v3.31 benchmark dot size
    LAIconButtonSetLabel(more, @"更多操作");
    // Frame == the 50pt glass circle, sibling above the glass (not
    // inside its contentView) so the system UIMenu morphs from the
    // visible circle with no square ring (v2.1/v2.2 lessons).
    more.frame = CGRectMake(20, 0, 50, 50);
    [self.view addSubview:more];
    self.moreButton = more;
    // v3.30: glass ON the button (system configuration), so the
    // menu morphs out of the circle itself like the benchmark;
    // the separate glass sibling stayed put behind the menu.
    // Frame/position unchanged (50pt, x=20, safe-area bottom).
    if (LAApplyNativeGlassButton(more, @"ellipsis", 17))
        [self.moreGlass removeFromSuperview];
    // v4.67 待删删除按钮: same 50pt glass circle, mirrored right.
    self.pendingDeleteGlass = LAGlassView(25, YES);
    [self.view addSubview:self.pendingDeleteGlass];
    UIButton *pdel = LAIconButtonSized(@"trash", [UIColor labelColor], 20);
    LAIconButtonSetLabel(pdel, @"删除待删媒体");
    [pdel addTarget:self action:@selector(pendingDeleteTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:pdel];
    self.pendingDeleteButton = pdel;
    if (LAApplyNativeGlassButton(pdel, @"trash", 20))
        [self.pendingDeleteGlass removeFromSuperview];
    self.pendingDeleteBadge = [[UILabel alloc] init];
    self.pendingDeleteBadge.backgroundColor = [UIColor systemRedColor];
    self.pendingDeleteBadge.textColor = [UIColor whiteColor];
    self.pendingDeleteBadge.font = [UIFont systemFontOfSize:11
        weight:UIFontWeightBold];
    self.pendingDeleteBadge.textAlignment = NSTextAlignmentCenter;
    self.pendingDeleteBadge.layer.cornerRadius = 9;
    self.pendingDeleteBadge.layer.cornerCurve = kCACornerCurveContinuous;
    self.pendingDeleteBadge.clipsToBounds = YES;
    self.pendingDeleteBadge.userInteractionEnabled = NO;
    [self.view addSubview:self.pendingDeleteBadge];
    // v4.69: bottom-centre refresh circle, same 50pt glass;
    // clears every pending-delete mark.
    self.pendingRefreshGlass = LAGlassView(25, YES);
    [self.view addSubview:self.pendingRefreshGlass];
    UIButton *pref = LAIconButtonSized(@"arrow.clockwise",
        [UIColor labelColor], 20);
    LAIconButtonSetLabel(pref, @"取消所有待删");
    [pref addTarget:self action:@selector(pendingRefreshTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:pref];
    self.pendingRefreshButton = pref;
    if (LAApplyNativeGlassButton(pref, @"arrow.clockwise", 20))
        [self.pendingRefreshGlass removeFromSuperview];
    [self refreshPendingDeleteButton];
    // v2.52: sustained-scroll jump arrows (glass circles matching
    // the bottom-left ... circle; bottom one mirrors it).
    self.scrollTopGlass = LAGlassView(25, YES);
    self.scrollBottomGlass = LAGlassView(25, YES);
    self.scrollTopGlass.hidden = YES;
    self.scrollBottomGlass.hidden = YES;
    [self.view addSubview:self.scrollTopGlass];
    [self.view addSubview:self.scrollBottomGlass];
    self.scrollTopButton = LAIconButtonSized(@"chevron.up",
        [UIColor labelColor], 20);
    self.scrollBottomButton = LAIconButtonSized(@"chevron.down",
        [UIColor labelColor], 20);
    LAIconButtonSetLabel(self.scrollTopButton, @"到顶部");
    LAIconButtonSetLabel(self.scrollBottomButton, @"到底部");
    self.scrollTopButton.hidden = YES;
    self.scrollBottomButton.hidden = YES;
    [self.scrollTopButton addTarget:self action:@selector(scrollToTopTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.scrollBottomButton addTarget:self action:@selector(scrollToBottomTapped)
        forControlEvents:UIControlEventTouchUpInside];
    // v4.32: press-hold drag either arrow to move the shared spot.
    for (UIButton *arrow in @[self.scrollTopButton, self.scrollBottomButton]) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(scrollArrowPanned:)];
        pan.maximumNumberOfTouches = 1;
        [arrow addGestureRecognizer:pan];
        arrow.accessibilityHint = @"按住拖动可调节位置";
    }
    [self.view addSubview:self.scrollTopButton];
    [self.view addSubview:self.scrollBottomButton];
    [self refreshMoreMenu];

    // v2.4: bottom-right search circle removed at user request.
    // Search bar machinery stays but is unreachable (no entry).

    // v2.51: same style as the viewer bottom bar -- left glass
    // circle (share), centre glass capsule (album/move +
    // cancel), right glass circle (delete), icon-only.
    // v3.91: cancel X becomes ... opening the fig2 menu
    // (palette 拷贝/复制/隐藏, 收藏, 添加到). Exit selection by
    // deselecting to zero / two-finger tap, as before.
    self.selectBar = [[UIView alloc] init];
    self.selectBar.hidden = YES;
    [self.view addSubview:self.selectBar];
    // v4.26: bottom bar forced regular glass + shadow (user
    // choice): clear glass over the white grid footer rendered
    // pure white; the benchmark bar is regular glass with grey
    // tone, edge highlight and shadow. Glass clips to bounds,
    // so each piece sits in a plain wrapper carrying the
    // shadow; wrappers keep tags 30/31/32 for layoutSelectBar.
    // v4.24 arrangement kept: buttons ABOVE the glass as
    // siblings so glyphs stay crisp over the refraction.
    UIView *(^barPiece)(NSInteger) = ^UIView *(NSInteger tag) {
        UIView *wrap = [[UIView alloc] init];
        wrap.tag = tag;
        wrap.layer.shadowColor = [UIColor blackColor].CGColor;
        wrap.layer.shadowOpacity = 0.16;
        wrap.layer.shadowRadius = 14;
        wrap.layer.shadowOffset = CGSizeMake(0, 5);
        UIVisualEffectView *glass = LAGlassViewRegular(25, YES);
        glass.frame = wrap.bounds;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
        [wrap addSubview:glass];
        [self.selectBar addSubview:wrap];
        return wrap;
    };
    UIView *left = barPiece(31);
    UIView *capsule = barPiece(30);
    UIView *right = barPiece(32);
    NSArray *defs = @[
        @[@"square.and.arrow.up", @"shareTapped", @"分享", left],
        @[@"folder", @"moveTapped", @"移动", capsule],
        @[@"ellipsis", @"selectMenuTapped", @"更多操作", capsule],
        @[@"trash", @"deleteTapped", @"删除", right],
    ];
    NSInteger tag = 21;
    for (NSArray *def in defs) {
        UIButton *b = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
        [b setImage:LASymbolImage(def[0], 20) forState:UIControlStateNormal];
        b.tintColor = [UIColor labelColor];
        b.tag = tag++;
        b.accessibilityLabel = def[2];
        [b addTarget:self action:NSSelectorFromString(def[1])
            forControlEvents:UIControlEventTouchUpInside];
        (void)def[3];
        [self.selectBar addSubview:b];
    }
    // v4.29: 取消选择 in the centre of the middle capsule,
    // X only (no caption), same 20pt symbol spec as the
    // share/trash icons so it centres and aligns with them;
    // tag 25 keeps 21-24 stable.
    UIButton *dup = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
    dup.tag = 25;
    dup.tintColor = [UIColor labelColor];
    dup.accessibilityLabel = @"取消选择";
    [dup setImage:LASymbolImage(@"arrow.clockwise", 20) // v4.70 icon only, action unchanged
         forState:UIControlStateNormal];
    [dup addTarget:self action:@selector(exitSelectTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.selectBar addSubview:dup];
    [self applySelectionBarShadowForTrait]; // v4.62
}

- (void)layoutSelectBar {
    CGFloat bw = self.selectBar.bounds.size.width;
    [self.selectBar viewWithTag:31].frame = CGRectMake(0, 0, 50, 50);
    UIView *mid = [self.selectBar viewWithTag:30];
    CGFloat midW = 190; // v4.28: three controls (move/取消选择/...)
    mid.frame = CGRectMake((bw - midW) / 2, 0, midW, 50);
    [self.selectBar viewWithTag:32].frame = CGRectMake(bw - 50, 0, 50, 50);
    // v4.26: explicit shadow paths (no offscreen pass while the
    // bar slides); radius 25 = piece height/2.
    for (NSInteger tag = 30; tag <= 32; tag++) {
        UIView *piece = [self.selectBar viewWithTag:tag];
        piece.layer.shadowPath =
            [UIBezierPath bezierPathWithRoundedRect:piece.bounds
                                       cornerRadius:25].CGPath;
    }
    // Tags: 21 share (left), 22 move + 25 取消选择 + 23 ...
    // (capsule), 24 delete (right). v4.24 buttons are
    // selectBar siblings above the glass, so frames are in
    // selectBar coordinates. Capsule controls: centres inset
    // 36.5 from the ends (editor-pill inset), 取消选择 dead
    // centre, even 58.5 spacing, 48 hit frames.
    CGFloat midX = (bw - midW) / 2;
    [[self.selectBar viewWithTag:21] setFrame:CGRectMake(1, 1, 48, 48)];
    [[self.selectBar viewWithTag:22] setFrame:CGRectMake(midX + 12.5, 1, 48, 48)];
    [[self.selectBar viewWithTag:25]
        setFrame:CGRectMake(midX + 71, 1, 48, 48)];
    [[self.selectBar viewWithTag:23] setFrame:CGRectMake(midX + 129.5, 1, 48, 48)];
    [[self.selectBar viewWithTag:24] setFrame:CGRectMake(bw - 49, 1, 48, 48)];
}

- (void)refreshBottomBar {
    BOOL trash = [self.scope[@"type"] isEqualToString:@"trash"];
    // v3.19: while exiting keep icons lit until the bar is hidden;
    // greying first read as a stutter frame.
    BOOL hasSelection = self.selectedIDs.count > 0 || !self.selecting;
    // Bottom controls cross-swap with a spring (scale+fade from
    // their resting spots) instead of a hidden hard-cut.
    BOOL selecting = self.selecting;
    if (!self.bottomBarStateKnown ||
        self.bottomBarSelectingState != selecting) {
        BOOL firstLayout = !self.bottomBarStateKnown;
        self.bottomBarStateKnown = YES;
        self.bottomBarSelectingState = selecting;
        NSUInteger token = ++self.bottomBarToken;
        // v3.20 (benchmark frame check): the action bar simply
        // slides up in / down out, ease-out, no overshoot. The
        // old underdamped spring (0.86) overshot past the rest
        // spot and bounced back -- the visible jump on cancel --
        // and the ... button sliding down/up alongside was extra
        // motion the benchmark does not have: it stays put while
        // the bar rises and is already back at rest while the
        // bar slides down away. Glass: translation only.
        if (self.bottomBarAnimator.state == UIViewAnimatingStateActive)
            LACapturePresentation(self.bottomBarAnimator,
                @[self.selectBar, self.moreGlass, self.moreButton,
                  self.selectAllGlass, self.selectAllButton]);
        self.moreGlass.transform = CGAffineTransformIdentity;
        self.moreButton.transform = CGAffineTransformIdentity;
        self.moreGlass.hidden = self.moreHiddenByTripleTap || self.moreHiddenByScroll || self.moreHiddenByZoneScroll;
        self.moreButton.hidden = self.moreHiddenByTripleTap || self.moreHiddenByScroll || self.moreHiddenByZoneScroll;
        if (firstLayout) {
            self.selectBar.transform = CGAffineTransformIdentity;
            self.selectBar.hidden = !selecting;
            for (UIView *v in @[self.selectAllGlass, self.selectAllButton]) {
                v.transform = CGAffineTransformIdentity;
                v.hidden = !selecting;
            }
            self.moreGlass.hidden = selecting || self.moreHiddenByTripleTap || self.moreHiddenByScroll || self.moreHiddenByZoneScroll;
            self.moreButton.hidden = selecting || self.moreHiddenByTripleTap || self.moreHiddenByScroll || self.moreHiddenByZoneScroll;
        } else {
            if (selecting &&
                CGAffineTransformIsIdentity(self.selectBar.transform))
                self.selectBar.transform =
                    CGAffineTransformMakeTranslation(0, 70);
            self.selectBar.hidden = NO;
            // v4.24: top corners slide down in / up out with the
            // bar (translation only, glass never fades/scales).
            if (selecting &&
                CGAffineTransformIsIdentity(self.selectAllGlass.transform))
                for (UIView *v in @[self.selectAllGlass, self.selectAllButton])
                    v.transform = CGAffineTransformMakeTranslation(0, -70);
            for (UIView *v in @[self.selectAllGlass, self.selectAllButton])
                v.hidden = NO;
            UICubicTimingParameters *easeOut =
                [[UICubicTimingParameters alloc]
                    initWithAnimationCurve:UIViewAnimationCurveEaseOut];
            UIViewPropertyAnimator *animator =
                [[UIViewPropertyAnimator alloc] initWithDuration:0.28
                    timingParameters:easeOut];
            [animator addAnimations:^{
                self.selectBar.transform = selecting
                    ? CGAffineTransformIdentity
                    : CGAffineTransformMakeTranslation(0, 70);
                for (UIView *v in @[self.selectAllGlass, self.selectAllButton])
                    v.transform = selecting
                        ? CGAffineTransformIdentity
                        : CGAffineTransformMakeTranslation(0, -70);
            }];
            [animator addCompletion:^(UIViewAnimatingPosition pos) {
                (void)pos;
                if (token != self.bottomBarToken) return; // superseded
                // Judge by the CURRENT mode, not the captured
                // one -- a tap during the swap must not hide the bar.
                BOOL nowSelecting = self.selecting;
                self.moreGlass.hidden = nowSelecting || self.moreHiddenByTripleTap || self.moreHiddenByScroll || self.moreHiddenByZoneScroll;
                self.moreButton.hidden = nowSelecting || self.moreHiddenByTripleTap || self.moreHiddenByScroll || self.moreHiddenByZoneScroll;
                self.selectBar.hidden = !nowSelecting;
                self.moreGlass.transform = CGAffineTransformIdentity;
                self.moreButton.transform = CGAffineTransformIdentity;
                self.selectBar.transform = CGAffineTransformIdentity;
                for (UIView *v in @[self.selectAllGlass, self.selectAllButton]) {
                    v.hidden = !nowSelecting;
                    v.transform = CGAffineTransformIdentity;
                }
            }];
            self.bottomBarAnimator = animator;
            [animator startAnimation];
        }
    }
    UIButton *share = [self.selectBar viewWithTag:21];
    UIButton *move = [self.selectBar viewWithTag:22];
    UIButton *del = [self.selectBar viewWithTag:24];
    UIButton *more = [self.selectBar viewWithTag:23];
    UIButton *dup = [self.selectBar viewWithTag:25];
    BOOL systemLib = [self scopeSystem];
    BOOL external = [self scopeExternal];
    // v3.94: system-library folder button becomes
    // move-to-local (tray.and.arrow.down, fig1 bottom bar);
    // other libraries keep the folder glyph.
    [move setImage:LASymbolImage(trash ? @"arrow.uturn.backward"
        : systemLib ? @"tray.and.arrow.down" : @"folder", 19)
          forState:UIControlStateNormal];
    move.accessibilityLabel = trash ? @"恢复"
        : systemLib ? @"移动到本地相册"
        : external ? @"添加到本地相册" : @"移动到相册";
    // v3.91: ... dots at the benchmark 17pt Regular size.
    [more setImage:LASymbolImage(@"ellipsis", 17)
          forState:UIControlStateNormal];
    more.accessibilityLabel = @"更多操作";
    share.enabled = hasSelection && !trash;
    move.enabled = hasSelection;
    // External originals are read-only: no delete there.
    del.enabled = hasSelection && !external;
    more.enabled = hasSelection;
    dup.enabled = YES; // 取消选择 works at zero selected too
    share.alpha = share.enabled ? 1 : 0.3;
    move.alpha = move.enabled ? 1 : 0.3;
    del.alpha = del.enabled ? 1 : 0.3;
    more.alpha = more.enabled ? 1 : 0.3;
    dup.alpha = 1;
    if (selecting && hasSelection)
        [self refreshSelectionMenu:more];
    // v3.94: move button menu only in the system library;
    // elsewhere its plain tap (moveTapped) must stay live.
    if (systemLib && selecting && hasSelection)
        [self refreshMoveMenu:move];
    else if (!systemLib)
        LADetachSystemMenu(move);
    del.tintColor = trash ? [UIColor systemRedColor] : [UIColor labelColor];
    // v4.24: select-all filled once everything is selected.
    // v4.25: it toggles -- tap again deselects all (staying in
    // selection mode; 取消选择 in the capsule exits).
    BOOL allSelected = [self allItemsSelected];
    [self.selectAllButton setImage:LASymbolImage(
        allSelected ? @"checkmark.circle.fill" : @"checkmark.circle", 20)
        forState:UIControlStateNormal];
    LAIconButtonSetLabel(self.selectAllButton,
        allSelected ? @"取消全选" : @"全选");
    self.selectAllButton.enabled = self.items.count > 0;
    self.selectAllButton.alpha = self.items.count > 0 ? 1 : 0.3;
    self.countFooter.label.text = [self countText];
}

#pragma mark More menu (system UIMenu)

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
        MAX(0, MIN(3, [self effLayoutStyle]))];
}
- (NSString *)thumbSizeName {
    NSInteger v = [LAAppSettings sharedSettings].thumbSize;
    if (v < 0) return @"自定义";
    return @[@"适应屏幕", @"完整宽度", @"一半宽度", @"超大",
             @"大", @"中", @"小", @"超小"][MIN(7, v)];
}
- (NSString *)thumbInfoName {
    return @[@"文件大小", @"无", @"日期", @"文件名"][
        MAX(0, MIN(3, [self effThumbInfo]))];
}
- (NSString *)sortName {
    // v4.49: 日期 is one criterion; direction is the global
    // 照片页浏览顺序 setting. Legacy dateDesc overrides read
    // as 日期 too.
    if ([self.sortKey isEqualToString:@"name"]) return @"名称";
    if ([self.sortKey isEqualToString:@"size"]) return @"大小";
    return @"日期";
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
            key:@"squareView" subtitle:nil check:[self effSquareView]
            chevron:NO separator:NO]];
        [items addObject:[self menuItem:@"排序方式" icon:@"arrow.up.arrow.down"
            key:@"sort" subtitle:[self sortName]
            check:NO chevron:YES separator:NO]];
        [items addObject:[self menuItem:@"缩略图信息" icon:@"info.circle"
            key:@"thumbInfo" subtitle:[self thumbInfoName]
            check:NO chevron:YES separator:NO]];
        [items addObject:[self menuItem:@"视频时长角标" icon:@"clock"
            key:@"badgeDuration" subtitle:nil check:[self effBadgeDuration]
            chevron:NO separator:NO]];
        // v3.83: third from top in the upward menu
        // （添加/收藏/间距和圆角/视频时长角标/…).
        [items addObject:[self menuItem:@"间距和圆角" icon:@"square.grid.3x3"
            key:@"spacingCorner"
            subtitle:[NSString stringWithFormat:
                @"左右%.1f 上下%.1f 边距%.1f 圆角%.1f",
                [self effHorizontalSpacing], [self effVerticalSpacing],
                [self effSideMargin], [self effThumbCornerValue]]
            check:NO chevron:NO separator:NO]];
        // v3.86: 恢复全局设置 row removed per user.
        // v3.91: external favorites exist (overlay), filter too.
        [items addObject:[self menuItem:@"收藏" icon:@"heart"
            key:@"favFilter" subtitle:nil check:self.favFilter
            chevron:NO separator:NO]];
        if (![self scopeReadOnly]) {
            [items addObject:[self menuItem:@"添加" icon:@"plus"
                key:@"add" subtitle:nil check:NO chevron:YES separator:YES]];
        }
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
                subtitle:nil check:[self effLayoutStyle] == i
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
                subtitle:nil check:[self effThumbInfo] == i
                chevron:NO separator:NO]];
        }
    } else if ([level isEqualToString:@"sort"]) {
        NSArray *opts = @[@[@"dateAsc", @"日期"],
                          @[@"name", @"名称"], @[@"size", @"大小"]];
        for (NSArray *opt in opts) {
            BOOL on = [opt[0] isEqualToString:@"dateAsc"]
                ? ![self.sortKey isEqualToString:@"name"] &&
                  ![self.sortKey isEqualToString:@"size"]
                : [self.sortKey isEqualToString:opt[0]];
            [items addObject:[self menuItem:opt[1] icon:nil
                key:[NSString stringWithFormat:@"sort:%@", opt[0]]
                subtitle:nil check:on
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

// System UIMenu built from the same item data the old hand-drawn
// card used: chevron rows become nested UIMenus, check = state,
// current value = subtitle, separator row starts an inline group.
- (NSArray<UIMenuElement *> *)systemMenuElementsForLevel:(NSString *)level {
    NSMutableArray<UIMenuElement *> *out = [NSMutableArray array];
    NSMutableArray<UIMenuElement *> *group = nil;
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *item in [self menuItemsForLevel:level]) {
        NSString *key = item[@"key"];
        UIMenuElement *el;
        if ([item[@"chevron"] boolValue]) {
            el = LAMenuSubmenu(item[@"title"], item[@"icon"],
                               item[@"subtitle"],
                               [self systemMenuElementsForLevel:key]);
        } else {
            el = LAMenuAction(item[@"title"], item[@"icon"], nil,
                              [item[@"check"] boolValue],
                              [item[@"destructive"] boolValue],
                              ^{ [weakSelf applyMenuKey:key]; });
        }
        if ([item[@"separator"] boolValue]) {
            group = [NSMutableArray arrayWithObject:el];
            [out addObject:LAMenuGroup(group)];
        } else if (group) {
            // Rebuild the trailing inline group with the new row.
            [group addObject:el];
            out[out.count - 1] = LAMenuGroup([group copy]);
        } else {
            [out addObject:el];
        }
    }
    return out;
}
- (void)refreshMoreMenu {
    if (!self.moreButton) return;
    LAAppSettings *st = [LAAppSettings sharedSettings];
    NSString *sig = [NSString stringWithFormat:
        @"%ld|%d|%@|%ld|%d|%@|%d|%d|%.2f|%.2f|%.2f|%.2f|%ld",
        (long)[self effLayoutStyle], [self effSquareView], self.sortKey,
        (long)[self effThumbInfo], self.favFilter, [self scopeViewKey],
        [st hasViewOverrideForScopeKey:[self scopeViewKey]],
        [self effBadgeDuration], [self effHorizontalSpacing],
        [self effVerticalSpacing], [self effSideMargin],
        [self effThumbCornerValue],
        (long)st.browseOrder];
    if ([sig isEqualToString:self.moreMenuSignature]) return;
    self.moreMenuSignature = sig;
    LAAttachSystemMenu(self.moreButton,
        [UIMenu menuWithTitle:@"" children:
            [self systemMenuElementsForLevel:@"root"]]);
}
- (void)applyViewSettingChange {
    self.columns = [self effColumns];
    [self syncEffectiveSortKey];
    [self applyGridSpacing];
    [self syncLayoutAspects];
    // No second reloadData here: reloadGrid already reloaded,
    // and reload+invalidate dropped the offset to the top.
    CGFloat keepY = self.collection.contentOffset.y;
    [self.collection.collectionViewLayout invalidateLayout];
    [self restoreGridOffsetY:keepY];
}

- (void)applyMenuKey:(NSString *)key {
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    BOOL viewChange = NO;
    // v2.61: layout-style and square-view switches keep the
    // same photos at the same screen position. Capture the
    // anchor BEFORE the setting changes, choosing the item
    // whose centre is nearest the screen centre: anchoring
    // the topmost (often half-clipped) item made both
    // non-square -> grid and square -> non-square jump up
    // a little, and layout: switches had no anchor at all.
    NSIndexPath *layoutAnchor = nil;
    CGFloat layoutAnchorScreenMidY = 0;
    if ([key hasPrefix:@"layout:"] ||
        [key isEqualToString:@"squareView"]) {
        CGFloat centreY = self.collection.contentOffset.y +
            self.collection.bounds.size.height / 2;
        CGFloat best = CGFLOAT_MAX;
        for (NSIndexPath *ip in
             [self.collection indexPathsForVisibleItems]) {
            UICollectionViewLayoutAttributes *at = [self.collection
                layoutAttributesForItemAtIndexPath:ip];
            if (!at) continue;
            CGFloat d = fabs(CGRectGetMidY(at.frame) - centreY);
            if (d < best) {
                best = d;
                layoutAnchor = ip;
                layoutAnchorScreenMidY = CGRectGetMidY(at.frame) -
                    self.collection.contentOffset.y;
            }
        }
    }
    if ([key hasPrefix:@"layout:"]) {
        self.applyingLocalChange = YES;
        [settings setLayoutStyle:[[key substringFromIndex:7] integerValue]
                     forScopeKey:[self scopeViewKey]];
        self.applyingLocalChange = NO;
        viewChange = YES;
    } else if ([key hasPrefix:@"size:"]) {
        NSInteger size = [[key substringFromIndex:5] integerValue];
        NSInteger cols;
        switch (size) {
            case 0:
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
        settings.columns = cols;
        settings.thumbSize = size;
        self.applyingLocalChange = NO;
        viewChange = YES;
    } else if ([key hasPrefix:@"info:"]) {
        self.applyingLocalChange = YES;
        [settings setThumbInfo:[[key substringFromIndex:5] integerValue]
                   forScopeKey:[self scopeViewKey]];
        self.applyingLocalChange = NO;
        viewChange = YES;
    } else if ([key hasPrefix:@"sort:"]) {
        self.sortKey = [key substringFromIndex:5];
        self.applyingLocalChange = YES;
        [settings setSortKey:self.sortKey forScopeKey:[self scopeViewKey]];
        self.applyingLocalChange = NO;
        viewChange = YES;
    } else if ([key isEqualToString:@"squareView"]) {
        self.applyingLocalChange = YES;
        [settings setSquareView:![self effSquareView]
                    forScopeKey:[self scopeViewKey]];
        self.applyingLocalChange = NO;
        viewChange = YES;
    } else if ([key isEqualToString:@"resetAlbumView"]) {
        self.applyingLocalChange = YES;
        [settings clearViewOverrideForScopeKey:[self scopeViewKey]];
        self.applyingLocalChange = NO;
        [self syncEffectiveSortKey];
        viewChange = YES;
    } else if ([key isEqualToString:@"favFilter"]) {
        // v4.58: this menu path bypassed favFilterTapped (the
        // v4.57 anchor never ran from the ... menu). Cancelling
        // here pins the newest-end landing the same way.
        if (self.favFilter) {
            self.pendingAnchorID = nil;
            self.pendingRestoreOffset = nil;
            self.pendingScrollPreferredEdge = YES;
        }
        self.favFilter = !self.favFilter;
        if (self.selecting) [self setSelecting:NO];
        [self refreshTopBar];
        viewChange = YES;
    } else if ([key isEqualToString:@"badgeDuration"]) {
        self.applyingLocalChange = YES;
        [settings setBadgeDuration:![self effBadgeDuration]
                    forScopeKey:[self scopeViewKey]];
        self.applyingLocalChange = NO;
        viewChange = YES;
    } else if ([key isEqualToString:@"badgeFavorite"]) {
        settings.badgeFavorite = !settings.badgeFavorite;
        viewChange = YES;
    }
    if (viewChange) {
        LAHapticSelection();
        BOOL sortChange = [key hasPrefix:@"sort:"];
        if (sortChange)
            self.pendingScrollPreferredEdge = YES; // v4.49 land on browse edge
        [self reloadGrid];
        [self applyViewSettingChange];
        if (sortChange ||
            ([key isEqualToString:@"favFilter"] && !self.favFilter)) {
            // v4.49: date lands on the browse-order edge;
            // name/size keep the bottom landing (v2.31 rule).
            // v4.58: cancelling favourites filter likewise,
            // forced again after applyViewSettingChange.
            [self scrollGridToPreferredEdge];
        }
        if (layoutAnchor && layoutAnchor.item < (NSInteger)self.items.count) {
            [self.collection layoutIfNeeded];
            UICollectionViewLayoutAttributes *at = [self.collection
                layoutAttributesForItemAtIndexPath:layoutAnchor];
            if (at) {
                CGFloat y = CGRectGetMidY(at.frame) -
                    layoutAnchorScreenMidY;
                [self restoreGridOffsetY:y];
                // Read-only scopes reload again when the async
                // refresh lands; pin the anchored offset so
                // that reload cannot re-jump (v2.57 lesson).
                if ([self scopeReadOnly])
                    self.pendingRestoreOffset = @(y);
            }
        }
        [self refreshMoreMenu];
        return;
    }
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
    } else if ([key isEqualToString:@"spacingCorner"]) {
        LASpacingCornerViewController *vc =
            [[LASpacingCornerViewController alloc] init];
        vc.scopeKey = [self scopeViewKey];
        __weak typeof(self) weakSelf = self;
        vc.onPreview = ^(CGFloat h, CGFloat v, NSNumber *m, CGFloat co) {
            [weakSelf applySpacingCornerPreview:@(h) vertical:@(v)
                                     sideMargin:m corner:@(co)];
        };
        vc.onCancel = ^{
            [weakSelf applySpacingCornerPreview:nil vertical:nil
                                     sideMargin:nil corner:nil];
        };
        vc.onDone = ^{
            [weakSelf applySpacingCornerPreview:nil vertical:nil
                                     sideMargin:nil corner:nil];
        };
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        if (@available(iOS 16.0, *)) {
            UISheetPresentationController *sheet = nav.sheetPresentationController;
            UISheetPresentationControllerDetent *third =
                [UISheetPresentationControllerDetent
                    customDetentWithIdentifier:@"la-third"
                    resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> ctx) {
                        return ctx.maximumDetentValue / 3.0 + 112; // v4.50 4 rows
                    }];
            sheet.detents = @[third];
            sheet.prefersGrabberVisible = YES;
            sheet.largestUndimmedDetentIdentifier = @"la-third";
        }
        [self presentViewController:nav animated:YES completion:nil];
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
// v4.24: top-left select-all / top-right exit while selecting.
// v4.25: select-all toggles. Deselecting all keeps selection
// mode (bottom bar greys out, corners stay); only the X -- or
// tapping/dragging down to zero by hand -- exits.
- (BOOL)allItemsSelected {
    if (self.items.count == 0) return NO;
    for (NSDictionary *item in self.items)
        if (item[@"id"] && ![self.selectedIDs containsObject:item[@"id"]])
            return NO;
    return YES;
}
- (void)selectAllTapped {
    if (!self.selecting || self.items.count == 0) return;
    if ([self allItemsSelected]) {
        [self.selectedIDs removeAllObjects];
    } else {
        for (NSDictionary *item in self.items)
            if (item[@"id"]) [self.selectedIDs addObject:item[@"id"]];
    }
    [self.selectionFeedback prepare];
    [self.selectionFeedback selectionChanged];
    NSArray *visible = [self.collection indexPathsForVisibleItems];
    if (visible.count) [self.collection reloadItemsAtIndexPaths:visible];
    [self refreshTopBar];
    [self refreshBottomBar];
}
- (void)exitSelectTapped {
    if (self.selecting) [self setSelecting:NO];
}
- (NSArray<NSString *> *)selectedArray {
    return [self.selectedIDs allObjects];
}
// Selection menu. Visual order (top to bottom, v3.93
// vertical): 拷贝/复制/隐藏/收藏/添加到›. Upward system
// menus display children reversed (first child nearest the
// anchor), so children are built bottom-first. Clear mode
// mirrors it; the 添加到 submenu keeps its v3.92 layout.
- (void)selectMenuTapped {
    // Menu presentation is owned by LAAttachSystemMenu
    // (system UIMenu in regular mode, clear-glass menu in
    // clear mode); this target only keeps the button wired.
}
- (NSArray<NSDictionary *> *)selectedItems {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *item in self.items)
        if ([self.selectedIDs containsObject:item[@"id"]])
            [out addObject:item];
    return out;
}
- (NSURL *)externalPairedURLForItem:(NSDictionary *)item {
    if (![item[@"kind"] isEqualToString:@"image"]) return nil;
    NSString *base = [item[@"externalPath"] stringByDeletingPathExtension];
    if (!base.length) return nil;
    for (NSString *ext in @[@"mov", @"MOV", @"mp4", @"MP4"]) {
        NSString *cand = [base stringByAppendingPathExtension:ext];
        if ([[NSFileManager defaultManager] fileExistsAtPath:cand])
            return [NSURL fileURLWithPath:cand];
    }
    return nil;
}
// File groups for copy / cross-library add. System assets
// export first (iCloud download included, v3.75 path).
- (void)selectedFileGroups:(void (^)(NSArray<NSDictionary *> *))done {
    NSArray<NSDictionary *> *items = [self selectedItems];
    if ([self scopeSystem]) {
        NSMutableArray *groups = [NSMutableArray array];
        dispatch_group_t group = dispatch_group_create();
        for (NSDictionary *item in items) {
            dispatch_group_enter(group);
            [LALibraries exportSystemAssetID:item[@"id"]
                completion:^(NSURL *url, NSString *message) {
                (void)message;
                if (url) @synchronized (groups) {
                    [groups addObject:@{@"url": url,
                        @"kind": item[@"kind"] ?: @"image",
                        @"createdAt": item[@"createdAt"] ?: @0,
                        @"favorite": item[@"favorite"] ?: @NO,
                        @"hidden": item[@"hidden"] ?: @NO}];
                }
                dispatch_group_leave(group);
            }];
        }
        dispatch_group_notify(group, dispatch_get_main_queue(), ^{
            done(groups);
        });
        return;
    }
    NSMutableArray *groups = [NSMutableArray array];
    LAStore *store = [LAStore sharedStore];
    for (NSDictionary *item in items) {
        NSURL *url = [self scopeExternal]
            ? [NSURL fileURLWithPath:item[@"externalPath"] ?: @""]
            : [store fileURLForItem:item];
        if (!url.path.length) continue;
        NSMutableDictionary *g = [@{@"url": url,
            @"kind": item[@"kind"] ?: @"image",
            @"createdAt": item[@"createdAt"] ?: @0,
            @"favorite": item[@"favorite"] ?: @NO,
            @"hidden": item[@"hidden"] ?: @NO,
            @"originalName": item[@"originalName"] ?: url.lastPathComponent}
            mutableCopy];
        NSURL *paired = [self scopeExternal]
            ? [self externalPairedURLForItem:item]
            : [store pairedVideoURLForItem:item];
        if (paired) g[@"pairedURL"] = paired;
        [groups addObject:g];
    }
    done(groups);
}
- (void)finishSelectionAction:(NSString *)toast {
    [self setSelecting:NO];
    [self reloadGrid];
    [self rebuildSidebar];
    if (toast.length) LAShowToast(self.view, toast);
}
- (void)copySelected {
    LAShowToast(self.view, @"正在拷贝…");
    __weak typeof(self) weakSelf = self;
    [self selectedFileGroups:^(NSArray<NSDictionary *> *groups) {
        if (!groups.count) {
            LAShowToast(weakSelf.view, @"拷贝失败，请检查网络后重试");
            return;
        }
        NSMutableArray<NSItemProvider *> *providers = [NSMutableArray array];
        for (NSDictionary *g in groups) {
            NSURL *url = g[@"url"];
            NSItemProvider *p = [[NSItemProvider alloc]
                initWithContentsOfURL:url];
            if (!p) {
                NSData *data = [NSData dataWithContentsOfURL:url];
                UTType *type = [UTType typeWithFilenameExtension:
                    url.pathExtension];
                if (data.length && type) {
                    p = [[NSItemProvider alloc] init];
                    [p registerDataRepresentationForTypeIdentifier:
                        type.identifier
                        visibility:NSItemProviderRepresentationVisibilityAll
                        loadHandler:^NSProgress *(
                            void (^done)(NSData *, NSError *)) {
                            done(data, nil);
                            return nil;
                        }];
                }
            }
            if (p) [providers addObject:p];
        }
        if (!providers.count) {
            LAShowToast(weakSelf.view, @"拷贝失败");
            return;
        }
        if (@available(iOS 16.0, *)) {
            [[UIPasteboard generalPasteboard]
                setItemProviders:providers localOnly:NO
                  expirationDate:nil];
        } else {
            NSMutableArray *items = [NSMutableArray array];
            for (NSDictionary *g in groups) {
                NSURL *url = g[@"url"];
                NSData *data = [NSData dataWithContentsOfURL:url];
                UTType *type = [UTType typeWithFilenameExtension:
                    url.pathExtension];
                if (data.length && type)
                    [items addObject:@{type.identifier: data}];
            }
            [UIPasteboard generalPasteboard].items = items;
        }
        [weakSelf finishSelectionAction:@"已拷贝"];
    }];
}
- (void)duplicateSelected {
    NSArray<NSString *> *ids = [self selectedArray];
    __weak typeof(self) weakSelf = self;
    if ([self scopeSystem]) {
        LAShowToast(self.view, @"正在复制…");
        [LALibraries duplicateSystemAssetIDs:ids
            inCollectionID:self.scope[@"collectionID"]
            completion:^(BOOL ok, NSString *err) {
            if (ok) [weakSelf finishSelectionAction:@"已复制"];
            else LAShowToast(weakSelf.view, err ?: @"复制失败");
        }];
        return;
    }
    if ([self scopeExternal]) {
        // Duplicate beside the original in the same folder;
        // the grant is read/write for user-picked folders, and
        // a refusal surfaces as a toast, never a silent copy
        // into the sandbox.
        NSUInteger done = 0;
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSDictionary *item in [self selectedItems]) {
            NSString *path = item[@"externalPath"];
            if (!path.length) continue;
            [LALibraries ensureExternalAccessForPath:path];
            NSString *dir = path.stringByDeletingLastPathComponent;
            NSString *base = path.lastPathComponent
                .stringByDeletingPathExtension;
            NSString *ext = path.pathExtension;
            NSString *name = [NSString stringWithFormat:@"%@ 副本", base];
            NSString *dest = [[dir stringByAppendingPathComponent:name]
                stringByAppendingPathExtension:ext];
            NSInteger n = 2;
            while ([fm fileExistsAtPath:dest]) {
                name = [NSString stringWithFormat:@"%@ 副本 %ld",
                        base, (long)n++];
                dest = [[dir stringByAppendingPathComponent:name]
                    stringByAppendingPathExtension:ext];
            }
            NSError *err = nil;
            if (![fm copyItemAtPath:path toPath:dest error:&err])
                continue;
            NSURL *paired = [self externalPairedURLForItem:item];
            if (paired &&
                ![self.selectedIDs containsObject:paired.path]) {
                NSString *pdest = [[dir
                    stringByAppendingPathComponent:name]
                    stringByAppendingPathExtension:paired.pathExtension];
                [fm copyItemAtURL:paired
                            toURL:[NSURL fileURLWithPath:pdest]
                            error:nil];
            }
            done++;
        }
        if (done) {
            [LALibraries invalidateExternalSourceID:self.scope[@"sourceId"]];
            [self finishSelectionAction:@"已复制"];
        } else {
            LAShowToast(self.view, @"复制失败，这个文件夹不允许写入");
        }
        return;
    }
    NSUInteger done = [[LAStore sharedStore] duplicateItemIDs:ids];
    if (done) [self finishSelectionAction:@"已复制"];
    else LAShowToast(self.view, @"复制失败");
}
- (void)toggleHiddenSelected {
    NSArray<NSDictionary *> *items = [self selectedItems];
    NSArray<NSString *> *ids = [self selectedArray];
    BOOL allHidden = items.count > 0;
    for (NSDictionary *i in items)
        if (![i[@"hidden"] boolValue]) allHidden = NO;
    BOOL target = !allHidden;
    __weak typeof(self) weakSelf = self;
    if ([self scopeSystem]) {
        [LALibraries setSystemAssetIDs:ids hidden:target
            completion:^(BOOL ok, NSString *err) {
            if (ok) [weakSelf finishSelectionAction:
                target ? @"已隐藏" : @"已取消隐藏"];
            else LAShowToast(weakSelf.view, err ?: @"操作失败");
        }];
    } else if ([self scopeExternal]) {
        [LALibraries setExternalPaths:ids hidden:target];
        [LALibraries invalidateExternalSourceID:self.scope[@"sourceId"]];
        [self finishSelectionAction:target ? @"已隐藏" : @"已取消隐藏"];
    } else {
        [[LAStore sharedStore] setItemIDs:ids hidden:target];
        [self finishSelectionAction:target ? @"已隐藏" : @"已取消隐藏"];
    }
}
- (void)toggleFavoriteSelected {
    NSArray<NSDictionary *> *items = [self selectedItems];
    NSArray<NSString *> *ids = [self selectedArray];
    BOOL allFav = items.count > 0;
    for (NSDictionary *i in items)
        if (![i[@"favorite"] boolValue]) allFav = NO;
    BOOL target = !allFav;
    __weak typeof(self) weakSelf = self;
    if ([self scopeSystem]) {
        [LALibraries setSystemAssetIDs:ids favorite:target
            completion:^(BOOL ok, NSString *err) {
            if (ok) [weakSelf finishSelectionAction:
                target ? @"已收藏" : @"已取消收藏"];
            else LAShowToast(weakSelf.view, err ?: @"收藏失败");
        }];
    } else if ([self scopeExternal]) {
        [LALibraries setExternalPaths:ids favorite:target];
        [LALibraries invalidateExternalSourceID:self.scope[@"sourceId"]];
        [self finishSelectionAction:target ? @"已收藏" : @"已取消收藏"];
    } else {
        [[LAStore sharedStore] setItemIDs:ids favorite:target];
        [self finishSelectionAction:target ? @"已收藏" : @"已取消收藏"];
    }
}
// Local destinations honour privacy: private selections only
// ever list private albums of the same space.
- (NSArray<NSDictionary *> *)localAlbumDestinations {
    LAStore *store = [LAStore sharedStore];
    NSString *space = nil;
    BOOL anyPrivate = NO, mixed = NO;
    if (![self scopeExternal]) {
        for (NSDictionary *item in [self selectedItems]) {
            NSDictionary *album = [store albumWithID:item[@"albumId"]];
            if ([album[@"private"] boolValue]) {
                anyPrivate = YES;
                if (space && ![space isEqualToString:album[@"space"]])
                    mixed = YES;
                space = album[@"space"] ?: @"real";
            }
        }
    }
    if (mixed) return nil;
    NSMutableArray *out = [NSMutableArray array];
    if (!anyPrivate)
        [out addObject:@{@"id": @"", @"name": @"未分类"}];
    NSArray *albums = anyPrivate
        ? [store albumsPrivate:YES space:space ?: @"real"]
        : [store albumsPrivate:NO space:@"real"];
    albums = [albums sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedStandardCompare:b[@"name"]];
        }];
    for (NSDictionary *a in albums)
        [out addObject:@{@"id": a[@"id"], @"name": a[@"name"] ?: @"相册"}];
    return out;
}
- (void)addSelectedToLocalAlbumID:(NSString *)albumID name:(NSString *)name {
    __weak typeof(self) weakSelf = self;
    if ([self scopeExternal]) {
        [self selectedFileGroups:^(NSArray<NSDictionary *> *groups) {
            NSUInteger done = 0;
            for (NSDictionary *g in groups) {
                NSString *newID = [[LAStore sharedStore]
                    importFileAtURL:g[@"url"]
                    pairedVideoURL:g[@"pairedURL"]
                           albumID:albumID
                      originalName:g[@"originalName"]];
                if (newID) done++;
            }
            if (done) [weakSelf finishSelectionAction:
                [NSString stringWithFormat:@"已添加到「%@」", name]];
            else LAShowToast(weakSelf.view, @"添加失败");
        }];
        return;
    }
    [[LAStore sharedStore] moveItemIDs:[self selectedArray]
                             toAlbumID:albumID];
    [self finishSelectionAction:
        [NSString stringWithFormat:@"已移动到「%@」", name]];
}
- (void)addSelectedToSystemAlbumID:(NSString *)collectionID
                              name:(NSString *)name {
    __weak typeof(self) weakSelf = self;
    if ([self scopeSystem]) {
        [LALibraries addSystemAssetIDs:[self selectedArray]
                      toCollectionID:collectionID
                          completion:^(BOOL ok, NSString *err) {
            if (ok) [weakSelf finishSelectionAction:
                [NSString stringWithFormat:@"已添加到「%@」", name]];
            else LAShowToast(weakSelf.view, err ?: @"添加失败");
        }];
        return;
    }
    LAShowToast(self.view, @"正在添加…");
    [self selectedFileGroups:^(NSArray<NSDictionary *> *groups) {
        [LALibraries saveMediaGroups:groups toCollectionID:collectionID
            completion:^(BOOL ok, NSString *err) {
            if (ok) [weakSelf finishSelectionAction:
                [NSString stringWithFormat:@"已添加到「%@」", name]];
            else LAShowToast(weakSelf.view, err ?: @"添加失败");
        }];
    }];
}
- (NSArray<UIMenuElement *> *)addToMenuChildren {
    // v3.92 fig2 structure (visual top to bottom): group of
    // album-kind submenus, group of new-album actions, then a
    // 最近项目 titled group with clock-icon subtitle rows.
    // Upward menus display children reversed, so groups and
    // their children are encoded bottom-first at the end.
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenu *> *visualGroups = [NSMutableArray array];
    NSArray * (^sorted)(NSArray *) = ^NSArray *(NSArray *a) {
        return [a sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
                return [x[@"name"] localizedStandardCompare:y[@"name"]];
            }];
    };
    if ([self scopeSystem]) {
        NSArray *albums = sorted([LALibraries cachedSystemAlbums]);
        NSArray *shared = sorted([LALibraries cachedSystemSharedAlbums]);
        NSMutableArray<UIMenuElement *> *albumRows =
            [NSMutableArray array];
        for (NSDictionary *d in albums) {
            NSString *cid = d[@"id"], *name = d[@"name"];
            [albumRows addObject:LAMenuAction(name,
                @"photo.on.rectangle", nil, NO, NO,
                ^{ [weakSelf addSelectedToSystemAlbumID:cid
                                                    name:name]; })];
        }
        if (!albumRows.count)
            [albumRows addObject:LAMenuAction(@"无相簿", @"folder",
                nil, NO, NO, ^{})];
        NSMutableArray<UIMenuElement *> *sharedRows =
            [NSMutableArray array];
        for (NSDictionary *d in shared) {
            NSString *cid = d[@"id"], *name = d[@"name"];
            [sharedRows addObject:LAMenuAction(name, @"person.2",
                nil, NO, NO,
                ^{ [weakSelf addSelectedToSystemAlbumID:cid
                                                    name:name]; })];
        }
        if (!sharedRows.count)
            [sharedRows addObject:LAMenuAction(@"无共享相簿",
                @"person.2", nil, NO, NO, ^{})];
        [visualGroups addObject:LAMenuGroup(@[
            LAMenuSubmenu(@"相簿", @"rectangle.stack", nil,
                [[albumRows reverseObjectEnumerator] allObjects]),
            LAMenuSubmenu(@"共享相簿", @"person.2", nil,
                [[sharedRows reverseObjectEnumerator] allObjects]),
        ])];
        [visualGroups addObject:LAMenuGroup(@[
            LAMenuAction(@"新建相簿", @"rectangle.stack", nil,
                NO, NO, ^{
                [weakSelf promptNameWithTitle:@"新建相册"
                    placeholder:@"相册名称" initial:nil
                    completion:^(NSString *name) {
                    [LALibraries createSystemAlbumNamed:name
                        completion:^(NSString *cid, NSString *err) {
                        if (cid) [weakSelf
                            addSelectedToSystemAlbumID:cid name:name];
                        else LAShowToast(weakSelf.view,
                            err ?: @"新建相册失败");
                    }];
                }];
            }),
        ])];
        NSMutableArray<UIMenuElement *> *recent =
            [NSMutableArray array];
        for (NSDictionary *d in albums) {
            if (recent.count >= 2) break;
            NSString *cid = d[@"id"], *name = d[@"name"];
            [recent addObject:LAMenuAction(name, @"clock", @"相簿",
                NO, NO,
                ^{ [weakSelf addSelectedToSystemAlbumID:cid
                                                    name:name]; })];
        }
        if (recent.count)
            [visualGroups addObject:
                LAMenuTitledGroup(@"最近项目", recent)];
    } else {
        NSArray *dests = [self localAlbumDestinations];
        if (!dests) {
            [visualGroups addObject:LAMenuGroup(@[
                LAMenuAction(@"无法添加到相册", @"folder",
                    @"所选媒体分属不同私密空间", NO, NO, ^{})])];
        } else {
            NSMutableArray<UIMenuElement *> *localRows =
                [NSMutableArray array];
            for (NSDictionary *d in dests) {
                NSString *aid = d[@"id"], *name = d[@"name"];
                [localRows addObject:LAMenuAction(name, @"folder",
                    nil, NO, NO,
                    ^{ [weakSelf addSelectedToLocalAlbumID:aid
                                                       name:name]; })];
            }
            NSMutableArray<UIMenuElement *> *kinds =
                [NSMutableArray arrayWithObject:
                LAMenuSubmenu([self scopeExternal] ? @"本地相册"
                                                   : @"相册",
                    @"rectangle.stack", nil,
                    [[localRows reverseObjectEnumerator]
                        allObjects])];
            if ([self scopeExternal]) {
                NSArray *albums =
                    sorted([LALibraries cachedSystemAlbums]);
                NSMutableArray<UIMenuElement *> *sysRows =
                    [NSMutableArray array];
                for (NSDictionary *d in albums) {
                    NSString *cid = d[@"id"], *name = d[@"name"];
                    [sysRows addObject:LAMenuAction(name,
                        @"photo.on.rectangle", nil, NO, NO,
                        ^{ [weakSelf addSelectedToSystemAlbumID:cid
                                                            name:name]; })];
                }
                if (!sysRows.count)
                    [sysRows addObject:LAMenuAction(@"无相册",
                        @"folder", nil, NO, NO, ^{})];
                [kinds addObject:LAMenuSubmenu(@"系统相册",
                    @"person.2", nil,
                    [[sysRows reverseObjectEnumerator] allObjects])];
            }
            [visualGroups addObject:LAMenuGroup(kinds)];
            [visualGroups addObject:LAMenuGroup(@[
                LAMenuAction(@"新建相册", @"rectangle.stack", nil,
                    NO, NO, ^{
                    [weakSelf promptNameWithTitle:@"新建相册"
                        placeholder:@"相册名称" initial:nil
                        completion:^(NSString *name) {
                        NSString *aid = [[LAStore sharedStore]
                            createAlbumWithName:name private:NO
                            space:@"real" folderID:nil];
                        if (aid) [weakSelf
                            addSelectedToLocalAlbumID:aid name:name];
                    }];
                }),
            ])];
            NSMutableArray<UIMenuElement *> *recent =
                [NSMutableArray array];
            for (NSDictionary *d in dests) {
                if (recent.count >= 2) break;
                NSString *aid = d[@"id"], *name = d[@"name"];
                [recent addObject:LAMenuAction(name, @"clock",
                    [self scopeExternal] ? @"本地相册" : @"相册",
                    NO, NO,
                    ^{ [weakSelf addSelectedToLocalAlbumID:aid
                                                       name:name]; })];
            }
            if (recent.count)
                [visualGroups addObject:
                    LAMenuTitledGroup(@"最近项目", recent)];
        }
    }
    // Encode bottom-first for upward presentation.
    NSMutableArray<UIMenuElement *> *out = [NSMutableArray array];
    for (UIMenu *g in [visualGroups reverseObjectEnumerator]) {
        NSArray *kids = [[g.children reverseObjectEnumerator]
            allObjects];
        [out addObject:g.title.length
            ? LAMenuTitledGroup(g.title, kids)
            : LAMenuGroup(kids)];
    }
    return out;
}
// v5.28: per-item thumb-video settings sheet. Saving drops
// the item's cached preview; reload so the cell regenerates
// and replays with the new spec.
- (void)thumbVideoSettingsForItems:(NSArray<NSDictionary *> *)items {
    if (!items.count) return;
    LAThumbVideoItemViewController *vc =
        [[LAThumbVideoItemViewController alloc] init];
    vc.item = items.firstObject;
    vc.items = items;
    __weak typeof(self) weakSelf = self;
    vc.onDone = ^{
        // v5.31: stop the old-spec preview on these items'
        // cells right away; it otherwise keeps playing under
        // the same item id and the new preview never swaps in.
        NSMutableSet<NSString *> *ids = [NSMutableSet set];
        for (NSDictionary *item in items)
            if ([item[@"id"] isKindOfClass:[NSString class]])
                [ids addObject:item[@"id"]];
        for (UICollectionViewCell *c in weakSelf.collection.visibleCells)
            if ([c isKindOfClass:[LAGridCell class]] &&
                [ids containsObject:((LAGridCell *)c).itemID]) {
                [(LAGridCell *)c stopThumbPlayback];
                ((LAGridCell *)c).thumbRequestedID = nil;
                ((LAGridCell *)c).thumbRequestedKey = nil;
            }
        [weakSelf reloadGrid];
        [weakSelf scheduleThumbPlayback];
        LAShowToast(weakSelf.view, items.count > 1
            ? [NSString stringWithFormat:
                  @"%lu 条视频的缩略视频设置已保存，正在优先重新生成",
                  (unsigned long)items.count]
            : @"缩略视频设置已保存，正在重新生成");
        // v5.30: generate the customised previews first, right
        // now -- not via the grid pass, which never asks when
        // thumbnail autoplay is off, the cell already has a
        // request in flight for the old spec, or the item is
        // off-screen, and otherwise queues them behind every
        // other visible preview. Priority jumps the queue;
        // a batch generates ahead of normal work.
        __block NSInteger remaining = (NSInteger)items.count;
        __block NSInteger failures = 0;
        for (NSDictionary *item in items) {
            [[LAPreviewCache sharedCache]
                ensurePriorityPreviewForItem:item
                completion:^(NSURL *url) {
                    remaining--;
                    if (!url) {
                        // v5.31: generation failure was silent --
                        // old preview stopped, nothing replaced
                        // it, user waited with no signal. One
                        // summary toast for the whole batch.
                        failures++;
                        if (remaining == 0 && failures > 0 &&
                            weakSelf && weakSelf.view.window)
                            LAShowToast(weakSelf.view, items.count > 1
                                ? [NSString stringWithFormat:
                                      @"%ld 条缩略视频生成失败，请重试",
                                      (long)failures]
                                : @"缩略视频生成失败，请重试");
                        [weakSelf scheduleThumbPlayback];
                        return;
                    }
                    // v5.31: swap the new preview in directly
                    // (respecting autoplay switches and never
                    // resurrecting under a presented viewer).
                    NSString *key = [[LAPreviewCache sharedCache]
                        previewKeyForItem:item];
                    BOOL isLive = [LAStore isLiveItem:item] ||
                        ([item[@"kind"] isEqualToString:@"image"] &&
                         [item[@"externalPath"] length]);
                    BOOL autoplay = isLive
                        ? [LAAppSettings sharedSettings].liveThumbAutoPlay
                        : [LAAppSettings sharedSettings].thumbAutoPlay;
                    if (autoplay && weakSelf &&
                        !weakSelf.presentedViewController &&
                        weakSelf.view.window)
                        for (UICollectionViewCell *c in
                                 weakSelf.collection.visibleCells)
                            if ([c isKindOfClass:[LAGridCell class]] &&
                                [((LAGridCell *)c).itemID
                                    isEqualToString:item[@"id"]])
                                [(LAGridCell *)c startThumbPlayback:
                                    [AVPlayerItem playerItemWithURL:url]
                                    itemID:item[@"id"] key:key
                                    diagSource:@"gen" diagCacheHit:NO
                                    diagColumns:weakSelf.columns
                                    diagTrigger:CACurrentMediaTime()];
                    [weakSelf scheduleThumbPlayback];
                }];
        }
    };
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)refreshSelectionMenu:(UIButton *)button {
    NSArray<NSDictionary *> *items = [self selectedItems];
    if (!items.count) return;
    BOOL allHidden = YES;
    for (NSDictionary *i in items) {
        if (![i[@"hidden"] boolValue]) allHidden = NO;
    }
    __weak typeof(self) weakSelf = self;
    UIMenu *addTo = LAMenuSubmenu(@"添加到", @"photo.stack", nil,
                                  [self addToMenuChildren]);
    // v3.93: vertical rows like the grid ... menu (fig2):
    // plain actions, icon left / title aligned, no palette
    // columns and no section groups. Visual top to bottom
    // 复制/拷贝/隐藏/添加到 (v4.28: 复制 back on top of the
    // menu, 收藏 removed at user request); upward menus
    // display children reversed, encode bottom-first.
    NSMutableArray *children = [NSMutableArray array];
    // v5.28: selected video/Live gets its own thumb-video
    // settings (override of the global spec); v5.35: a
    // multi-selection batch-sets every playable item at
    // once (images in the selection are ignored). Long-press
    // enters selection, so this menu is the long-press menu;
    // encoded first = visual bottom row.
    {
        NSMutableArray<NSDictionary *> *playable =
            [NSMutableArray array];
        for (NSDictionary *only in items)
            if ([only[@"kind"] isEqualToString:@"video"] ||
                [LAStore isLiveItem:only] ||
                ([only[@"kind"] isEqualToString:@"image"] &&
                 [only[@"externalPath"] length] &&
                 [only[@"liveSibling"] boolValue]))
                [playable addObject:only];
        if (playable.count == 1)
            [children addObject:LAMenuAction(@"缩略视频设置",
                @"film", nil, NO, NO,
                ^{ [weakSelf thumbVideoSettingsForItems:playable]; })];
        else if (playable.count > 1)
            [children addObject:LAMenuAction(@"批量缩略视频设置",
                @"film",
                [NSString stringWithFormat:@"%lu 条视频",
                    (unsigned long)playable.count],
                NO, NO,
                ^{ [weakSelf thumbVideoSettingsForItems:playable]; })];
    }
    // v4.55: batch rename is local-library only (system file
    // names are not writable, external is read-only) -- the
    // entry simply does not appear in those libraries.
    // Visual bottom row, so encoded first (upward menu).
    if (![self scopeSystem] && ![self scopeExternal])
        [children addObject:LAMenuAction(@"批量重命名",
            @"textformat.abc", nil, NO, NO,
            ^{ [weakSelf batchRenameSelected]; })];
    [children addObject:[self batchCropMenu]];
    [children addObject:LAMenuAction(@"批量加水印", @"drop.fill",
        nil, NO, NO, ^{ [weakSelf batchWatermarkSelected]; })];
    [children addObject:LAMenuAction(@"批量去水印", @"wand.and.stars",
        nil, NO, NO, ^{ [weakSelf batchSttnSelected]; })];
    [children addObjectsFromArray:@[addTo,
            LAMenuAction(allHidden ? @"取消隐藏" : @"隐藏",
                         @"eye.slash", nil, NO, NO,
                         ^{ [weakSelf toggleHiddenSelected]; }),
            LAMenuAction(@"拷贝", @"doc.on.doc", nil, NO, NO,
                         ^{ [weakSelf copySelected]; }),
            LAMenuAction(@"复制", @"plus.square.on.square", nil, NO, NO,
                         ^{ [weakSelf duplicateSelected]; }),
        ]];
    LAAttachSystemMenu(button, [UIMenu menuWithTitle:@""
                                            children:children]);
}
// v5.00: batch center-crop selected media to one ratio.
// Local: overwrite via replaceItemID (original backup kept,
// revertible in editor). System: PhotoKit content-editing
// output (revertible in Photos); Live saves a copy. External
// read-only: cropped copy into local 未分类.
- (UIMenu *)batchCropMenu {
    __weak typeof(self) weakSelf = self;
    NSArray *names = @[@"全屏", @"16:9", @"3:2", @"4:3", @"1:1",
                       @"3:4", @"2:3", @"9:16"];
    NSArray *vals = @[@-2, @(16.0/9), @(3.0/2), @(4.0/3), @1,
                      @(3.0/4), @(2.0/3), @(9.0/16)];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
        CGFloat v = [vals[i] doubleValue];
        NSString *name = names[i];
        [rows addObject:LAMenuAction(name, @"crop", nil, NO, NO,
            ^{ [weakSelf batchCropSelectedAspect:v name:name]; })];
    }
    // Upward submenu shows children reversed: encode reversed
    // so 全屏 sits on top like the editor ratio bar.
    return LAMenuSubmenu(@"批量裁切", @"crop", nil,
        [[rows reverseObjectEnumerator] allObjects]);
}
- (CGSize)batchCropDimsOfURL:(NSURL *)url isVideo:(BOOL)isVideo {
    if (isVideo) {
        AVURLAsset *a = [AVURLAsset URLAssetWithURL:url options:nil];
        AVAssetTrack *t = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!t) return CGSizeZero;
        CGSize s = CGSizeApplyAffineTransform(t.naturalSize,
                                              t.preferredTransform);
        return CGSizeMake(fabs(s.width), fabs(s.height));
    }
    CGImageSourceRef src = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)url, NULL);
    if (!src) return CGSizeZero;
    NSDictionary *p = (__bridge_transfer NSDictionary *)
        CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    CFRelease(src);
    CGFloat w = [p[(id)kCGImagePropertyPixelWidth] doubleValue];
    CGFloat h = [p[(id)kCGImagePropertyPixelHeight] doubleValue];
    NSInteger o = [p[(id)kCGImagePropertyOrientation] integerValue];
    if (o >= 5 && o <= 8) { CGFloat tmp = w; w = h; h = tmp; }
    return CGSizeMake(w, h);
}
- (CGFloat)batchCropAspect:(CGFloat)v dims:(CGSize)dims {
    if (v != -2) return v; // 全屏 9:19.5, landscape reciprocal
    CGFloat r = 9.0 / 19.5;
    return dims.width > dims.height ? 1.0 / r : r;
}
- (NSURL *)batchCropImageURL:(NSURL *)url aspect:(CGFloat)aspect {
    UIImage *img = [UIImage imageWithContentsOfFile:url.path];
    if (!img) return nil;
    UIGraphicsBeginImageContextWithOptions(img.size, YES, img.scale);
    [[UIColor whiteColor] setFill];
    UIRectFill(CGRectMake(0, 0, img.size.width, img.size.height));
    [img drawInRect:CGRectMake(0, 0, img.size.width, img.size.height)];
    img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    CGFloat W = img.size.width * img.scale;
    CGFloat H = img.size.height * img.scale;
    CGFloat cw = W, ch = W / aspect;
    if (ch > H) { ch = H; cw = H * aspect; }
    CGRect px = CGRectMake((W - cw) / 2, (H - ch) / 2, cw, ch);
    CGImageRef cg = CGImageCreateWithImageInRect(img.CGImage, px);
    if (!cg) return nil;
    img = [UIImage imageWithCGImage:cg scale:img.scale
                        orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    NSData *data = UIImageJPEGRepresentation(img, 0.92);
    if (!data) return nil;
    NSURL *out = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:
            @"batchcrop-%@.jpg", NSUUID.UUID.UUIDString]]];
    return [data writeToURL:out atomically:YES] ? out : nil;
}
- (void)batchCropVideoURL:(NSURL *)url aspect:(CGFloat)aspect
                 progress:(void (^)(float))progress
               completion:(void (^)(NSURL *))completion {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AVAssetTrack *track =
        [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) { completion(nil); return; }
    CGSize natural = CGSizeApplyAffineTransform(track.naturalSize,
                                                track.preferredTransform);
    natural = CGSizeMake(fabs(natural.width), fabs(natural.height));
    CGFloat cw = natural.width, ch = natural.width / aspect;
    if (ch > natural.height) { ch = natural.height; cw = ch * aspect; }
    cw = MAX(2, floor(cw / 2) * 2);
    ch = MAX(2, floor(ch / 2) * 2);
    CGRect cropPx = CGRectMake((natural.width - cw) / 2,
                               (natural.height - ch) / 2, cw, ch);
    AVMutableComposition *comp = [AVMutableComposition composition];
    AVMutableCompositionTrack *vt = [comp
        addMutableTrackWithMediaType:AVMediaTypeVideo
        preferredTrackID:kCMPersistentTrackID_Invalid];
    AVAssetTrack *at =
        [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    AVMutableCompositionTrack *ct = at ? [comp
        addMutableTrackWithMediaType:AVMediaTypeAudio
        preferredTrackID:kCMPersistentTrackID_Invalid] : nil;
    NSError *err = nil;
    if (![vt insertTimeRange:track.timeRange ofTrack:track
                      atTime:kCMTimeZero error:&err]) {
        completion(nil); return;
    }
    if (ct) [ct insertTimeRange:at.timeRange ofTrack:at
                         atTime:kCMTimeZero error:nil];
    AVMutableVideoComposition *vc =
        [AVMutableVideoComposition videoComposition];
    double rate = track.nominalFrameRate;
    if (!(rate > 0)) {
        CMTime md = track.minFrameDuration;
        if (CMTIME_IS_VALID(md) && CMTimeCompare(md, kCMTimeZero) > 0) {
            double secs = CMTimeGetSeconds(md);
            if (secs > 0) rate = 1.0 / secs;
        }
    }
    NSInteger fps = rate > 0 ? (NSInteger)llround(rate) : 30;
    if (fps < 1) fps = 30;
    if (fps > 240) fps = 240;
    vc.frameDuration = CMTimeMake(1, (int32_t)fps);
    CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)
        track.formatDescriptions.firstObject;
    if (fmt) {
        NSDictionary *ext = (__bridge NSDictionary *)
            CMFormatDescriptionGetExtensions(fmt);
        vc.colorPrimaries =
            ext[(id)kCMFormatDescriptionExtension_ColorPrimaries];
        vc.colorTransferFunction =
            ext[(id)kCMFormatDescriptionExtension_TransferFunction];
        vc.colorYCbCrMatrix =
            ext[(id)kCMFormatDescriptionExtension_YCbCrMatrix];
    }
    vc.renderSize = CGSizeMake(cw, ch);
    AVMutableVideoCompositionInstruction *ins =
        [AVMutableVideoCompositionInstruction
            videoCompositionInstruction];
    ins.timeRange = CMTimeRangeMake(kCMTimeZero, comp.duration);
    AVMutableVideoCompositionLayerInstruction *layer =
        [AVMutableVideoCompositionLayerInstruction
            videoCompositionLayerInstructionWithAssetTrack:vt];
    CGAffineTransform t = CGAffineTransformConcat(
        track.preferredTransform,
        CGAffineTransformMakeTranslation(-cropPx.origin.x,
                                         -cropPx.origin.y));
    [layer setTransform:t atTime:kCMTimeZero];
    ins.layerInstructions = @[layer];
    vc.instructions = @[ins];
    NSArray *compatible = [AVAssetExportSession
        exportPresetsCompatibleWithAsset:comp];
    NSString *preset =
        [compatible containsObject:AVAssetExportPresetHEVCHighestQuality]
        ? AVAssetExportPresetHEVCHighestQuality
        : AVAssetExportPresetHighestQuality;
    AVAssetExportSession *ex = [[AVAssetExportSession alloc]
        initWithAsset:comp presetName:preset];
    NSURL *out = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:
            @"batchcrop-%@.mp4", NSUUID.UUID.UUIDString]]];
    ex.outputURL = out;
    ex.outputFileType = AVFileTypeMPEG4;
    ex.metadata = asset.metadata;
    ex.videoComposition = vc;
    ex.shouldOptimizeForNetworkUse = YES;
    self.batchCropExport = ex;
    // v5.03: real export progress polled for the HUD.
    __block NSTimer *timer = nil;
    if (progress) {
        timer = [NSTimer scheduledTimerWithTimeInterval:0.1
            repeats:YES block:^(NSTimer *t) { progress(ex.progress); }];
    }
    [ex exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [timer invalidate];
            if (progress && ex.status ==
                AVAssetExportSessionStatusCompleted) progress(1);
            completion(ex.status ==
                AVAssetExportSessionStatusCompleted ? out : nil);
        });
    }];
}
- (void)batchCropOverwriteSystemItem:(NSDictionary *)item
                           editedURL:(NSURL *)edited
                             isVideo:(BOOL)isVideo
                          completion:(void (^)(BOOL, NSString *))completion {
    PHAsset *asset = [PHAsset fetchAssetsWithLocalIdentifiers:
        @[item[@"id"] ?: @""] options:nil].firstObject;
    if (!asset) { completion(NO, nil); return; }
    if ([item[@"pairedVideoName"] length] > 0) {
        // System Live: no still-only overwrite, save a copy.
        __block NSString *createdID = nil;
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            PHAssetChangeRequest *req = [PHAssetChangeRequest
                creationRequestForAssetFromImageAtFileURL:edited];
            createdID =
                req.placeholderForCreatedAsset.localIdentifier;
        } completionHandler:^(BOOL ok, NSError *e) {
            dispatch_async(dispatch_get_main_queue(),
                           ^{ completion(ok, ok ? createdID : nil); });
        }];
        return;
    }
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
            dispatch_async(dispatch_get_main_queue(),
                           ^{ completion(NO, nil); });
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
                UIImage *img =
                    [UIImage imageWithContentsOfFile:edited.path];
                if (img) {
                    NSString *type = [ext isEqualToString:@"png"]
                        ? @"public.png" : @"public.heic";
                    CGImageDestinationRef dest =
                        CGImageDestinationCreateWithURL(
                            (__bridge CFURLRef)rendered,
                            (__bridge CFStringRef)type, 1, NULL);
                    if (dest) {
                        CGImageDestinationAddImage(dest,
                                                   img.CGImage, NULL);
                        ok = CGImageDestinationFinalize(dest);
                        CFRelease(dest);
                    }
                }
            } else {
                ok = [fm copyItemAtURL:edited toURL:rendered error:nil];
            }
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(),
                               ^{ completion(NO, nil); });
                return;
            }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetChangeRequest *req = [PHAssetChangeRequest
                    changeRequestForAsset:asset];
                req.contentEditingOutput = output;
            } completionHandler:^(BOOL done, NSError *e) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (done) [[LAPreviewCache sharedCache]
                        removePreviewForItem:item];
                    completion(done, nil);
                });
            }];
        });
    }];
}
// v5.02: confirm before batch crop (counts + Live warning),
// snapshot each item pre-crop, offer whole-batch undo.
- (void)batchCropSelectedAspect:(CGFloat)value name:(NSString *)name {
    NSArray<NSDictionary *> *items = [self selectedItems];
    if (!items.count) return;
    BOOL system = [self scopeSystem];
    BOOL external = [self scopeExternal];
    NSInteger crop = 0, skip = 0, live = 0;
    for (NSDictionary *item in items) {
        if ([LAStore isGIFItem:item]) { skip++; continue; }
        CGFloat w = [item[@"width"] doubleValue];
        CGFloat h = [item[@"height"] doubleValue];
        if (w > 0 && h > 0) {
            CGFloat aspect = [self batchCropAspect:value
                dims:CGSizeMake(w, h)];
            if (fabs(w / h - aspect) / aspect < 0.005) {
                skip++; continue;
            }
        }
        crop++;
        if ([item[@"pairedVideoName"] length] > 0) live++;
    }
    NSMutableString *msg = [NSMutableString stringWithFormat:
        @"将裁切 %ld 项", (long)crop];
    if (!external) [msg appendString:@"（覆盖原图）"];
    else [msg appendString:@"（副本存本地未分类，原图不动）"];
    if (skip) [msg appendFormat:@"\n跳过 %ld 项（GIF/已是该比例）",
        (long)skip];
    if (live) {
        if (system) [msg appendFormat:
            @"\n其中实况 %ld 项另存静态拷贝，原图不动", (long)live];
        else if (external) [msg appendFormat:
            @"\n其中实况 %ld 项副本为静态图", (long)live];
        else [msg appendFormat:
            @"\n其中实况 %ld 项将变静态图", (long)live];
    }
    [msg appendString:@"\n裁完可撤销整批，恢复裁切前版本"];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:
            @"批量裁切 %@", name]
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"开始裁切"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) {
            [weakSelf batchCropRunAspect:value name:name];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)batchCropUndoSnapshots:(NSArray<NSDictionary *> *)snaps
                    completion:(void (^)(NSInteger, NSInteger))done {
    BOOL system = [self scopeSystem];
    BOOL external = [self scopeExternal];
    __weak typeof(self) weakSelf = self;
    __block NSInteger ok = 0, bad = 0;
    __block void (^step)(NSInteger) = nil;
    step = ^(NSInteger idx) {
        if (idx < 0) { done(ok, bad); step = nil; return; }
        NSDictionary *snap = snaps[idx];
        NSDictionary *item = snap[@"item"];
        void (^next)(BOOL) = ^(BOOL good) {
            if (good) ok++; else bad++;
            step(idx - 1);
        };
        if (external) {
            NSString *nid = snap[@"importedID"];
            if (nid.length)
                [[LAStore sharedStore] purgeItemIDs:@[nid]];
            next(nid.length > 0);
        } else if (system) {
            NSString *created = snap[@"createdID"];
            if (created.length) {
                PHFetchResult *fr = [PHAsset
                    fetchAssetsWithLocalIdentifiers:@[created]
                    options:nil];
                [[PHPhotoLibrary sharedPhotoLibrary]
                    performChanges:^{
                        [PHAssetChangeRequest deleteAssets:fr];
                    } completionHandler:^(BOOL good, NSError *e) {
                        dispatch_async(dispatch_get_main_queue(),
                                       ^{ next(good); });
                    }];
            } else {
                [weakSelf batchCropOverwriteSystemItem:item
                    editedURL:snap[@"snapshotURL"]
                    isVideo:[snap[@"isVideo"] boolValue]
                    completion:^(BOOL good, NSString *cid) {
                        next(good);
                    }];
            }
        } else {
            next([[LAStore sharedStore] restoreItemID:item[@"id"]
                withFileAtURL:snap[@"snapshotURL"]
                pairedVideoURL:snap[@"pairedURL"]]);
        }
    };
    step((NSInteger)snaps.count - 1);
}
- (void)batchCropRunAspect:(CGFloat)value name:(NSString *)name {
    NSArray<NSDictionary *> *items = [self selectedItems];
    if (!items.count) return;
    BOOL system = [self scopeSystem];
    BOOL external = [self scopeExternal];
    __weak typeof(self) weakSelf = self;
    __block BOOL cancelled = NO;
    __block NSInteger done = 0, skipped = 0, failed = 0, liveDone = 0;
    NSMutableArray<NSDictionary *> *snapshots = [NSMutableArray array];
    // v5.03: progress HUD with percent + tappable cancel.
    LAProgressHUD *hud = [LAProgressHUD showOn:self.view
        title:[NSString stringWithFormat:@"批量裁切 %@", name]
        cancel:^{
            cancelled = YES;
            [weakSelf.batchCropExport cancelExport];
        }];
    __block void (^step)(NSInteger) = nil;
    void (^finish)(void) = ^{
        [hud update:1 detail:@"100%"];
        [hud dismiss];
        NSMutableString *msg = [NSMutableString stringWithFormat:
            @"已裁切 %ld 项", (long)done];
        if (skipped) [msg appendFormat:@"，跳过 %ld 项", (long)skipped];
        if (failed) [msg appendFormat:@"，失败 %ld 项", (long)failed];
        if (external && done)
            [msg appendString:@"，副本在本地未分类"];
        if (liveDone) {
            if (system) [msg appendFormat:
                @"\n实况 %ld 项已另存静态拷贝，原图未动",
                (long)liveDone];
            else if (external) [msg appendFormat:
                @"\n实况 %ld 项副本为静态图", (long)liveDone];
            else [msg appendFormat:
                @"\n实况 %ld 项已变静态图", (long)liveDone];
        }
        if (cancelled) [msg appendString:@"（已取消）"];
        [weakSelf finishSelectionAction:nil];
        NSMutableArray *doneSnaps = [NSMutableArray array];
        for (NSDictionary *snap in snapshots)
            if ([snap[@"done"] boolValue]) [doneSnaps addObject:snap];
        NSArray<NSDictionary *> *snaps = [doneSnaps copy];
        void (^cleanup)(void) = ^{
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSDictionary *snap in snapshots) {
                if (snap[@"snapshotURL"])
                    [fm removeItemAtURL:snap[@"snapshotURL"] error:nil];
                if (snap[@"pairedURL"])
                    [fm removeItemAtURL:snap[@"pairedURL"] error:nil];
            }
        };
        if (!done || !snaps.count) {
            cleanup();
            LAShowToast(weakSelf.view, msg);
            step = nil;
            return;
        }
        UIAlertController *result = [UIAlertController
            alertControllerWithTitle:@"批量裁切完成" message:msg
            preferredStyle:UIAlertControllerStyleAlert];
        [result addAction:[UIAlertAction actionWithTitle:@"完成"
            style:UIAlertActionStyleCancel
            handler:^(UIAlertAction *a) { cleanup(); }]];
        [result addAction:[UIAlertAction actionWithTitle:@"撤销整批"
            style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *a) {
                [weakSelf batchCropUndoSnapshots:snaps
                    completion:^(NSInteger ok, NSInteger bad) {
                        cleanup();
                        [weakSelf reloadGrid];
                        [weakSelf rebuildSidebar];
                        LAShowToast(weakSelf.view, bad
                            ? [NSString stringWithFormat:
                                @"已撤销 %ld 项，%ld 项失败",
                                (long)ok, (long)bad]
                            : @"已撤销整批，恢复裁切前版本");
                    }];
            }]];
        [weakSelf presentViewController:result animated:YES
                             completion:nil];
        step = nil;
    };
    step = ^(NSInteger idx) {
        if (cancelled || idx >= (NSInteger)items.count) {
            finish(); return;
        }
        [hud update:items.count ? (double)idx / items.count : 0
             detail:[NSString stringWithFormat:@"%ld / %lu · %d%%",
                 (long)idx, (unsigned long)items.count,
                 items.count ? (int)llround(100.0 * idx /
                     items.count) : 0]];
        NSDictionary *item = items[idx];
        BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
        if ([LAStore isGIFItem:item]) {
            skipped++; step(idx + 1); return;
        }
        void (^process)(NSURL *) = ^(NSURL *src) {
            if (!src) { failed++; step(idx + 1); return; }
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_USER_INITIATED, 0), ^{
                CGSize dims = [weakSelf batchCropDimsOfURL:src
                                                   isVideo:isVideo];
                CGFloat aspect = [weakSelf batchCropAspect:value
                                                      dims:dims];
                BOOL already = dims.width > 0 && dims.height > 0 &&
                    fabs(dims.width / dims.height - aspect) / aspect
                        < 0.005;
                // v5.03: snapshot on this background queue,
                // hard link first (instant, no extra space),
                // copy fallback. External and system-Live undo
                // never reads the snapshot, so skip it there.
                // Local Live paired snapshot failure skips item.
                BOOL isLive = [item[@"pairedVideoName"] length] > 0;
                BOOL needSnap = !external && !(system && isLive);
                NSMutableDictionary *snap = [@{
                    @"item": item, @"isVideo": @(isVideo)} mutableCopy];
                BOOL snapOK = YES;
                if (needSnap && !already && dims.width > 0) {
                    NSFileManager *fm = [NSFileManager defaultManager];
                    BOOL (^snapFile)(NSURL *, NSString *) =
                        ^BOOL(NSURL *from, NSString *key) {
                        NSString *sext = from.pathExtension.length
                            ? from.pathExtension
                            : (isVideo ? @"mp4" : @"jpg");
                        NSURL *to = [NSURL fileURLWithPath:
                            [NSTemporaryDirectory()
                            stringByAppendingPathComponent:
                            [NSString stringWithFormat:
                                @"batchsnap-%@.%@",
                                NSUUID.UUID.UUIDString, sext]]];
                        BOOL ok = [fm linkItemAtURL:from toURL:to
                                              error:nil] ||
                            [fm copyItemAtURL:from toURL:to error:nil];
                        if (ok) snap[key] = to;
                        return ok;
                    };
                    snapOK = snapFile(src, @"snapshotURL");
                    if (snapOK && !system && !external) {
                        NSURL *paired = [[LAStore sharedStore]
                            pairedVideoURLForItem:item];
                        if (paired)
                            snapOK = snapFile(paired, @"pairedURL");
                    }
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (cancelled) { finish(); return; }
                    if (already || dims.width <= 0) {
                        if (already) skipped++; else failed++;
                        step(idx + 1); return;
                    }
                    if (!snapOK) { failed++; step(idx + 1); return; }
                    [snapshots addObject:snap];
                    void (^save)(NSURL *) = ^(NSURL *edited) {
                        if (!edited) { failed++; step(idx + 1); return; }
                        if (system) {
                            [weakSelf batchCropOverwriteSystemItem:item
                                editedURL:edited isVideo:isVideo
                                completion:^(BOOL ok, NSString *cid) {
                                if (ok) {
                                    done++; snap[@"done"] = @YES;
                                    if ([item[@"pairedVideoName"]
                                            length] > 0) liveDone++;
                                    if (cid.length)
                                        snap[@"createdID"] = cid;
                                } else failed++;
                                step(idx + 1);
                            }];
                        } else if (external) {
                            // v5.02: ratio suffix, no same-name pile.
                            NSString *suffix = [name isEqualToString:@"全屏"]
                                ? @"9x19.5"
                                : [name stringByReplacingOccurrencesOfString:@":"
                                    withString:@"x"];
                            NSString *orig = item[@"originalName"]
                                ?: edited.lastPathComponent;
                            NSString *base = [orig
                                stringByDeletingPathExtension];
                            NSString *copyName = [NSString stringWithFormat:
                                @"%@-%@.%@", base, suffix,
                                edited.pathExtension.length
                                    ? edited.pathExtension : @"jpg"];
                            NSString *nid = [[LAStore sharedStore]
                                importFileAtURL:edited albumID:@""
                                originalName:copyName];
                            if (nid) {
                                done++; snap[@"done"] = @YES;
                                snap[@"importedID"] = nid;
                                if ([item[@"pairedVideoName"]
                                        length] > 0) liveDone++;
                            } else failed++;
                            step(idx + 1);
                        } else {
                            BOOL ok = [[LAStore sharedStore]
                                replaceItemID:item[@"id"]
                                withFileAtURL:edited];
                            if (ok) {
                                done++; snap[@"done"] = @YES;
                                if ([item[@"pairedVideoName"]
                                        length] > 0) liveDone++;
                            } else failed++;
                            step(idx + 1);
                        }
                    };
                    if (isVideo) {
                        [weakSelf batchCropVideoURL:src aspect:aspect
                            progress:^(float pr) {
                                double f = items.count
                                    ? (idx + MAX(0, MIN(1, pr))) /
                                        items.count : 0;
                                [hud update:f detail:
                                    [NSString stringWithFormat:
                                        @"%ld / %lu · %d%%",
                                        (long)idx,
                                        (unsigned long)items.count,
                                        (int)llround(f * 100)]];
                            }
                                         completion:save];
                    } else {
                        dispatch_async(dispatch_get_global_queue(
                            QOS_CLASS_USER_INITIATED, 0), ^{
                            NSURL *edited = [weakSelf
                                batchCropImageURL:src aspect:aspect];
                            dispatch_async(dispatch_get_main_queue(),
                                           ^{ save(edited); });
                        });
                    }
                });
            });
        };
        if (system) {
            [LALibraries exportSystemAssetID:item[@"id"]
                completion:^(NSURL *url, NSString *msg) {
                dispatch_async(dispatch_get_main_queue(),
                               ^{ process(url); });
            }];
        } else if (external) {
            process([item[@"externalPath"] length]
                ? [NSURL fileURLWithPath:item[@"externalPath"]] : nil);
        } else {
            process([[LAStore sharedStore] fileURLForItem:item]);
        }
    };
    step(0);
}

// v5.05 批量加水印: same template whole batch. Opens the
// watermark editor on the first selected item to set the
// template, 完成 runs the batch with progress + cancel.
// v5.08: tap 完成 = overwrite whole batch, long-press 完成 =
// save whole batch as copies (local same album, system new
// assets, external local 未分类), same as single edit.
- (void)batchWatermarkSelected {
    NSArray<NSDictionary *> *items = [self selectedItems];
    if (!items.count) return;
    NSDictionary *first = items.firstObject;
    BOOL firstVideo = [first[@"kind"] isEqualToString:@"video"];
    __weak typeof(self) weakSelf = self;
    void (^present)(NSURL *) = ^(NSURL *src) {
        WMTemplate *tpl = [WMTemplate loadTemplate];
        void (^done)(WMTemplate *, BOOL) = ^(WMTemplate *saved, BOOL copy) {
            [weakSelf dismissViewControllerAnimated:YES completion:^{
                [weakSelf batchWatermarkRunItems:items template:saved
                                            copy:copy];
            }];
        };
        LAWatermarkEditor *wm;
        if (firstVideo && src) {
            wm = [[LAWatermarkEditor alloc] initWithTemplate:tpl
                videoURL:src onDone:done];
        } else {
            UIImage *img = src ? [UIImage imageWithContentsOfFile:src.path] : nil;
            wm = [[LAWatermarkEditor alloc] initWithTemplate:tpl
                previewImage:img onDone:done];
        }
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:wm];
        nav.modalPresentationStyle = UIModalPresentationFullScreen;
        [weakSelf presentViewController:nav animated:YES completion:nil];
    };
    if ([self scopeSystem]) {
        [LALibraries exportSystemAssetID:first[@"id"]
            completion:^(NSURL *url, NSString *msg) {
            dispatch_async(dispatch_get_main_queue(), ^{ present(url); });
        }];
    } else if ([self scopeExternal]) {
        present([first[@"externalPath"] length]
            ? [NSURL fileURLWithPath:first[@"externalPath"]] : nil);
    } else {
        present([[LAStore sharedStore] fileURLForItem:first]);
    }
}
- (void)batchWatermarkRunItems:(NSArray<NSDictionary *> *)items
                      template:(WMTemplate *)tpl
                          copy:(BOOL)saveCopy {
    BOOL system = [self scopeSystem];
    BOOL external = [self scopeExternal];
    __weak typeof(self) weakSelf = self;
    __block BOOL cancelled = NO;
    __block NSInteger done = 0, skipped = 0, failed = 0;
    __block WMExportJob *currentJob = nil;
    LAProgressHUD *hud = [LAProgressHUD showOn:self.view
        title:@"批量加水印" cancel:^{
            cancelled = YES; currentJob.cancelled = YES;
        }];
    __block void (^step)(NSInteger) = nil;
    step = ^(NSInteger idx) {
        if (cancelled || idx >= (NSInteger)items.count) {
            [hud dismiss];
            NSMutableString *msg = [NSMutableString stringWithFormat:
                saveCopy ? @"已另存水印副本 %ld 项"
                         : @"已加水印 %ld 项", (long)done];
            if (skipped) [msg appendFormat:@"，跳过 %ld 项", (long)skipped];
            if (failed) [msg appendFormat:@"，失败 %ld 项", (long)failed];
            if (external && done) [msg appendString:@"，副本在本地未分类"];
            if (cancelled) [msg appendString:@"（已取消）"];
            [weakSelf finishSelectionAction:msg];
            step = nil;
            return;
        }
        NSDictionary *item = items[idx];
        BOOL isVideo = [item[@"kind"] isEqualToString:@"video"];
        if ([LAStore isGIFItem:item]) { skipped++; step(idx + 1); return; }
        void (^process)(NSURL *) = ^(NSURL *src) {
            if (!src) { failed++; step(idx + 1); return; }
            WMExportJob *job = [[WMExportJob alloc] init];
            currentJob = job;
            job.inputURL = src;
            job.outputURL = [NSURL fileURLWithPath:
                [NSTemporaryDirectory() stringByAppendingPathComponent:
                [NSString stringWithFormat:@"la-bwm-%@.%@",
                    NSUUID.UUID.UUIDString, isVideo ? @"mp4" : @"jpg"]]];
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_USER_INITIATED, 0), ^{
                CIImage *wmImg = [CIImage imageWithContentsOfURL:
                    [NSURL fileURLWithPath:[WMTemplate watermarkImagePath]]];
                NSError *err = nil;
                void (^prog)(double) = ^(double fr) {
                    double f = items.count
                        ? (idx + MAX(0, MIN(1, fr))) / items.count : 0;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [hud update:f detail:[NSString stringWithFormat:
                            @"%ld / %lu · %d%%", (long)idx,
                            (unsigned long)items.count,
                            (int)llround(f * 100)]];
                    });
                };
                BOOL ok = isVideo
                    ? [WMExporter exportJob:job template:tpl
                        watermarkImage:wmImg progress:prog error:&err]
                    : [WMExporter exportImageJob:job template:tpl
                        watermarkImage:wmImg progress:prog error:&err];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!ok || cancelled) {
                        if (!cancelled) failed++;
                        step(idx + 1); return;
                    }
                    NSURL *edited = job.outputURL;
                    if (system && saveCopy) {
                        // v5.08 另存为: new system asset, original
                        // untouched (same as single-edit copy).
                        [[PHPhotoLibrary sharedPhotoLibrary]
                            performChanges:^{
                            if (isVideo)
                                [PHAssetChangeRequest
                                    creationRequestForAssetFromVideoAtFileURL:edited];
                            else
                                [PHAssetChangeRequest
                                    creationRequestForAssetFromImageAtFileURL:edited];
                        } completionHandler:^(BOOL ok2, NSError *e) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if (ok2) done++; else failed++;
                                step(idx + 1);
                            });
                        }];
                    } else if (system) {
                        [weakSelf batchCropOverwriteSystemItem:item
                            editedURL:edited isVideo:isVideo
                            completion:^(BOOL ok2, NSString *cid) {
                            if (ok2) done++; else failed++;
                            step(idx + 1);
                        }];
                    } else if (external || saveCopy) {
                        // External always lands in local 未分类;
                        // local 另存为 lands back in the same album.
                        NSString *orig = item[@"originalName"]
                            ?: edited.lastPathComponent;
                        NSString *copyName = [NSString stringWithFormat:
                            @"%@-水印.%@",
                            [orig stringByDeletingPathExtension],
                            edited.pathExtension.length
                                ? edited.pathExtension : @"jpg"];
                        NSString *nid = [[LAStore sharedStore]
                            importFileAtURL:edited
                            albumID:external ? @"" : (item[@"albumId"] ?: @"")
                            originalName:copyName];
                        if (nid) done++; else failed++;
                        step(idx + 1);
                    } else {
                        BOOL ok2 = [[LAStore sharedStore]
                            replaceItemID:item[@"id"]
                            withFileAtURL:edited];
                        if (ok2) done++; else failed++;
                        step(idx + 1);
                    }
                });
            });
        };
        if (system) {
            [LALibraries exportSystemAssetID:item[@"id"]
                completion:^(NSURL *url, NSString *msg) {
                dispatch_async(dispatch_get_main_queue(),
                               ^{ process(url); });
            }];
        } else if (external) {
            process([item[@"externalPath"] length]
                ? [NSURL fileURLWithPath:item[@"externalPath"]] : nil);
        } else {
            process([[LAStore sharedStore] fileURLForItem:item]);
        }
    };
    step(0);
}

// v5.09 批量去水印: STTN module ported from QuZimu v1.10.
// First video frames the selection, same normalized rect
// applies to every selected video, processed one by one
// with a failure summary. 点开始覆盖（本地可复原 / 系统
// PhotoKit 覆盖 / 外部副本存本地未分类），长按开始另存副本。
// v5.15: images batch through LaMa with the same framing/
// landing rules; a mixed selection picks 图片 or 视频 first
// (the other kind counts as skipped in the summary). GIFs
// are skipped either way.
- (void)batchSttnSelected {
    NSArray<NSDictionary *> *items = [self selectedItems];
    NSMutableArray<NSDictionary *> *videos = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *images = [NSMutableArray array];
    NSInteger skipped = 0;
    for (NSDictionary *item in items) {
        if ([LAStore isGIFItem:item]) skipped++;
        else if ([item[@"kind"] isEqualToString:@"video"])
            [videos addObject:item];
        else if ([item[@"kind"] isEqualToString:@"image"])
            [images addObject:item];
        else skipped++;
    }
    if (!videos.count && !images.count) {
        LAShowToast(self.view, @"选中的没有图片或视频");
        return;
    }
    if (videos.count && images.count) {
        __weak typeof(self) weakSelf = self;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"批量去水印"
            message:[NSString stringWithFormat:
                @"图片 %lu 张 · 视频 %lu 条，处理哪种？",
                (unsigned long)images.count,
                (unsigned long)videos.count]
            preferredStyle:UIAlertControllerStyleActionSheet];
        [alert addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:
                @"处理图片（%lu 张）", (unsigned long)images.count]
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                [weakSelf batchInpaintImages:images
                    skipped:skipped + (NSInteger)videos.count];
            }]];
        [alert addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:
                @"处理视频（%lu 条）", (unsigned long)videos.count]
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                [weakSelf batchSttnVideos:videos
                    skipped:skipped + (NSInteger)images.count];
            }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        alert.popoverPresentationController.sourceView = self.view;
        alert.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(self.view.bounds),
                       CGRectGetMaxY(self.view.bounds) - 80, 1, 1);
        [self presentViewController:alert animated:YES
                         completion:nil];
        return;
    }
    if (videos.count)
        [self batchSttnVideos:videos skipped:skipped];
    else
        [self batchInpaintImages:images skipped:skipped];
}
- (void)batchSttnVideos:(NSArray<NSDictionary *> *)videos
                skipped:(NSInteger)skipped {
    BOOL system = [self scopeSystem];
    BOOL external = [self scopeExternal];
    __weak typeof(self) weakSelf = self;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    __block void (^resolve)(NSInteger) = nil;
    resolve = ^(NSInteger idx) {
        if (idx >= (NSInteger)videos.count) {
            resolve = nil;
            [weakSelf batchSttnPresentItems:videos urls:urls
                names:names skipped:skipped system:system
                external:external];
            return;
        }
        NSDictionary *item = videos[idx];
        NSString *name = item[@"originalName"]
            ?: [NSString stringWithFormat:@"视频 %ld", (long)idx + 1];
        void (^add)(NSURL *) = ^(NSURL *url) {
            // Keep index alignment: unreadable items get a
            // placeholder path, load failure joins the summary.
            [urls addObject:url ?: [NSURL fileURLWithPath:@"/dev/null"]];
            [names addObject:name];
            resolve(idx + 1);
        };
        if (system) {
            [LALibraries exportSystemAssetID:item[@"id"]
                completion:^(NSURL *url, NSString *msg) {
                dispatch_async(dispatch_get_main_queue(),
                               ^{ add(url); });
            }];
        } else if (external) {
            add([item[@"externalPath"] length]
                ? [NSURL fileURLWithPath:item[@"externalPath"]] : nil);
        } else {
            add([[LAStore sharedStore] fileURLForItem:item]);
        }
    };
    resolve(0);
}
- (void)batchSttnPresentItems:(NSArray<NSDictionary *> *)videos
                         urls:(NSArray<NSURL *> *)urls
                        names:(NSArray<NSString *> *)names
                      skipped:(NSInteger)skipped
                       system:(BOOL)system
                     external:(BOOL)external {
    __weak typeof(self) weakSelf = self;
    UIViewController *vc = [LASttnFactory
        makeViewControllerWithURLs:urls names:names
        onItemDone:^(NSInteger index, NSURL *outputURL, BOOL copy,
                     void (^completion)(BOOL, NSString *)) {
            if (index < 0 || index >= (NSInteger)videos.count) {
                completion(NO, @"条目对不上");
                return;
            }
            NSDictionary *item = videos[index];
            if (system && copy) {
                [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                    [PHAssetChangeRequest
                        creationRequestForAssetFromVideoAtFileURL:outputURL];
                } completionHandler:^(BOOL ok, NSError *e) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion(ok, ok ? nil
                            : e.localizedDescription);
                    });
                }];
            } else if (system) {
                [weakSelf batchCropOverwriteSystemItem:item
                    editedURL:outputURL isVideo:YES
                    completion:^(BOOL ok, NSString *cid) {
                    completion(ok, ok ? nil : @"系统相册覆盖失败");
                }];
            } else if (external || copy) {
                NSString *orig = item[@"originalName"]
                    ?: outputURL.lastPathComponent;
                NSString *copyName = [NSString stringWithFormat:
                    @"%@-去水印.mp4",
                    [orig stringByDeletingPathExtension]];
                NSString *nid = [[LAStore sharedStore]
                    importFileAtURL:outputURL
                    albumID:external ? @"" : (item[@"albumId"] ?: @"")
                    originalName:copyName];
                completion(nid != nil, nid ? nil : @"副本保存失败");
            } else {
                BOOL ok = [[LAStore sharedStore]
                    replaceItemID:item[@"id"] withFileAtURL:outputURL];
                completion(ok, ok ? nil : @"覆盖原视频失败");
            }
        }
        onFinish:^(NSInteger success, NSArray<NSString *> *failures,
                   BOOL cancelled) {
            [weakSelf dismissViewControllerAnimated:YES
                completion:^{
                NSMutableString *msg = [NSMutableString
                    stringWithFormat:@"已去水印 %ld 条", (long)success];
                if (skipped)
                    [msg appendFormat:@"，跳过 %ld 项（非视频）",
                        (long)skipped];
                if (failures.count)
                    [msg appendFormat:@"，失败 %ld 条",
                        (long)failures.count];
                if (external && success)
                    [msg appendString:@"，副本在本地未分类"];
                if (cancelled) [msg appendString:@"（已取消）"];
                [weakSelf finishSelectionAction:msg];
            }];
        }];
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:nav animated:YES completion:nil];
}
// v5.15 批量图片去水印: first image frames the mask, same
// normalized mask applies to every selected image (LaMa,
// model download shared with single-image/逐帧), landing
// rules identical to 批量加水印/视频批量去水印.
- (void)batchInpaintImages:(NSArray<NSDictionary *> *)images
                   skipped:(NSInteger)skipped {
    if (!images.count) return;
    NSDictionary *first = images.firstObject;
    __weak typeof(self) weakSelf = self;
    void (^present)(NSURL *) = ^(NSURL *src) {
        UIImage *img = src
            ? [UIImage imageWithContentsOfFile:src.path] : nil;
        if (!img) {
            LAShowToast(weakSelf.view, @"第一张图片读取失败");
            return;
        }
        LABatchInpaintViewController *vc =
            [[LABatchInpaintViewController alloc] init];
        vc.image = img;
        vc.count = (NSInteger)images.count;
        vc.onDone = ^(LAInpaintOverlay *overlay, BOOL copy) {
            [weakSelf dismissViewControllerAnimated:YES
                completion:^{
                    [weakSelf batchInpaintRunItems:images
                        overlay:overlay copy:copy
                        skipped:skipped];
                }];
        };
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFullScreen;
        [weakSelf presentViewController:nav animated:YES
                             completion:nil];
    };
    if ([self scopeSystem]) {
        [LALibraries exportSystemAssetID:first[@"id"]
            completion:^(NSURL *url, NSString *msg) {
            dispatch_async(dispatch_get_main_queue(),
                           ^{ present(url); });
        }];
    } else if ([self scopeExternal]) {
        present([first[@"externalPath"] length]
            ? [NSURL fileURLWithPath:first[@"externalPath"]] : nil);
    } else {
        present([[LAStore sharedStore] fileURLForItem:first]);
    }
}
- (void)batchInpaintRunItems:(NSArray<NSDictionary *> *)items
                     overlay:(LAInpaintOverlay *)overlay
                        copy:(BOOL)saveCopy
                     skipped:(NSInteger)skipped {
    BOOL system = [self scopeSystem];
    BOOL external = [self scopeExternal];
    __weak typeof(self) weakSelf = self;
    __block BOOL cancelled = NO;
    __block NSInteger done = 0, failed = 0;
    LAProgressHUD *hud = [LAProgressHUD showOn:self.view
        title:@"批量去水印" cancel:^{
            cancelled = YES;
            [LAInpaint cancelCurrent];
        }];
    __block void (^step)(NSInteger) = nil;
    step = ^(NSInteger idx) {
        if (cancelled || idx >= (NSInteger)items.count) {
            [hud dismiss];
            NSMutableString *msg = [NSMutableString stringWithFormat:
                saveCopy ? @"已另存去水印副本 %ld 张"
                         : @"已去水印 %ld 张", (long)done];
            if (skipped)
                [msg appendFormat:@"，跳过 %ld 项（非图片）",
                    (long)skipped];
            if (failed)
                [msg appendFormat:@"，失败 %ld 张", (long)failed];
            if (external && done)
                [msg appendString:@"，副本在本地未分类"];
            if (cancelled) [msg appendString:@"（已取消）"];
            [weakSelf finishSelectionAction:msg];
            step = nil;
            return;
        }
        NSDictionary *item = items[idx];
        void (^process)(NSURL *) = ^(NSURL *src) {
            if (!src) { failed++; step(idx + 1); return; }
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_USER_INITIATED, 0), ^{
                UIImage *img = nil;
                @autoreleasepool {
                    img = [UIImage
                        imageWithContentsOfFile:src.path];
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (cancelled) { step(idx); return; }
                    if (!img) { failed++; step(idx + 1); return; }
                    [LAInpaint inpaintImage:img overlay:overlay
                        progress:^(double f, NSString *detail) {
                            double fr = items.count
                                ? (idx + MAX(0, MIN(1, f)))
                                    / items.count : 0;
                            [hud update:fr detail:
                                [NSString stringWithFormat:
                                    @"%ld / %lu · %d%%%@",
                                    (long)idx,
                                    (unsigned long)items.count,
                                    (int)llround(fr * 100),
                                    detail.length
                                        ? [@" · "
                                            stringByAppendingString:
                                                detail]
                                        : @""]];
                        }
                        completion:^(UIImage *result,
                                     NSString *error) {
                            if (cancelled) { step(idx); return; }
                            if (!result) {
                                failed++; step(idx + 1); return;
                            }
                            // v5.16: JPEG-encode off the main
                            // thread inside a pool so the
                            // full-res result + JPEG data are
                            // released before the next item;
                            // peak memory stays flat per item.
                            NSURL *edited = [NSURL
                                fileURLWithPath:
                                [NSTemporaryDirectory()
                                    stringByAppendingPathComponent:
                                    [NSString stringWithFormat:
                                        @"la-binpaint-%@.jpg",
                                        NSUUID.UUID.UUIDString]]];
                            dispatch_async(
                                dispatch_get_global_queue(
                                    QOS_CLASS_USER_INITIATED, 0), ^{
                                BOOL wrote = NO;
                                @autoreleasepool {
                                    NSData *jpg =
                                        UIImageJPEGRepresentation(
                                            result, 0.92);
                                    wrote = jpg &&
                                        [jpg writeToURL:edited
                                             atomically:YES];
                                }
                                dispatch_async(
                                    dispatch_get_main_queue(), ^{
                                    if (cancelled) {
                                        step(idx); return;
                                    }
                                    if (!wrote) {
                                        failed++;
                                        step(idx + 1); return;
                                    }
                                    [weakSelf
                                        batchInpaintLandItem:item
                                        editedURL:edited
                                        system:system
                                        external:external
                                        saveCopy:saveCopy
                                        completion:^(BOOL ok2) {
                                            if (ok2) done++;
                                            else failed++;
                                            [[NSFileManager
                                                defaultManager]
                                                removeItemAtURL:edited
                                                error:nil];
                                            step(idx + 1);
                                        }];
                                });
                            });
                            return;
                        }];
                });
            });
        };
        if (system) {
            [LALibraries exportSystemAssetID:item[@"id"]
                completion:^(NSURL *url, NSString *msg) {
                dispatch_async(dispatch_get_main_queue(),
                               ^{ process(url); });
            }];
        } else if (external) {
            process([item[@"externalPath"] length]
                ? [NSURL fileURLWithPath:item[@"externalPath"]] : nil);
        } else {
            process([[LAStore sharedStore] fileURLForItem:item]);
        }
    };
    step(0);
}
// v5.16: one landing path for batch image inpaint; always
// calls completion exactly once so a failure never stalls
// or kills the rest of the batch.
- (void)batchInpaintLandItem:(NSDictionary *)item
                   editedURL:(NSURL *)edited
                      system:(BOOL)system
                    external:(BOOL)external
                    saveCopy:(BOOL)saveCopy
                  completion:(void (^)(BOOL))completion {
    if (system && saveCopy) {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest
                creationRequestForAssetFromImageAtFileURL:edited];
        } completionHandler:^(BOOL ok2, NSError *e) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok2);
            });
        }];
    } else if (system) {
        [self batchCropOverwriteSystemItem:item
            editedURL:edited isVideo:NO
            completion:^(BOOL ok2, NSString *cid) {
                completion(ok2);
            }];
    } else if (external || saveCopy) {
        NSString *orig = item[@"originalName"]
            ?: edited.lastPathComponent;
        NSString *copyName = [NSString stringWithFormat:
            @"%@-去水印.jpg",
            [orig stringByDeletingPathExtension]];
        NSString *nid = [[LAStore sharedStore]
            importFileAtURL:edited
            albumID:external ? @"" : (item[@"albumId"] ?: @"")
            originalName:copyName];
        completion(nid != nil);
    } else {
        completion([[LAStore sharedStore]
            replaceItemID:item[@"id"] withFileAtURL:edited]);
    }
}
- (void)batchRenameSelected {
    NSArray<NSDictionary *> *items = [self selectedItems];
    if (!items.count || [self scopeSystem] || [self scopeExternal])
        return;
    // Names already taken in the local library (excluding the
    // batch itself, whose old names are being replaced).
    NSMutableSet<NSString *> *batchIDs = [NSMutableSet set];
    for (NSDictionary *i in items)
        if (i[@"id"]) [batchIDs addObject:i[@"id"]];
    NSMutableSet<NSString *> *taken = [NSMutableSet set];
    for (NSDictionary *i in [LAStore sharedStore].items) {
        if ([batchIDs containsObject:i[@"id"]]) continue;
        NSString *n = i[@"originalName"];
        if (n.length) [taken addObject:n.lowercaseString];
    }
    LABatchRenameViewController *vc =
        [[LABatchRenameViewController alloc] init];
    vc.items = items;
    vc.takenNames = taken;
    __weak typeof(self) weakSelf = self;
    vc.onDone = ^(NSDictionary<NSString *, NSString *> *names) {
        NSInteger n = [[LAStore sharedStore]
            renameItemsWithNames:names];
        [weakSelf finishSelectionAction:
            [NSString stringWithFormat:@"已重命名 %ld 项", (long)n]];
    };
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

// v3.94 move-to-local (fig1): header 本地相册, local album
// rows, 选择 row at the bottom. Panel measured 250pt wide;
// height follows the album count (38pt rows). The album most
// recently moved to sits lowest (nearest the thumb, just
// above 选择); recency persists in la_move_local_recent
// (oldest first). Never-moved albums keep name order above.
- (NSArray<NSDictionary *> *)moveLocalDestinations {
    LAStore *store = [LAStore sharedStore];
    NSMutableArray *dests = [NSMutableArray arrayWithObject:
        @{@"id": @"", @"name": @"未分类"}];
    NSArray *albums = [[store albumsPrivate:NO space:@"real"]
        sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedStandardCompare:b[@"name"]];
        }];
    for (NSDictionary *a in albums)
        [dests addObject:@{@"id": a[@"id"],
                           @"name": a[@"name"] ?: @"相册"}];
    NSArray *recent = [[NSUserDefaults standardUserDefaults]
        arrayForKey:@"la_move_local_recent"] ?: @[];
    return [dests sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger ia = [recent indexOfObject:a[@"id"]];
            NSInteger ib = [recent indexOfObject:b[@"id"]];
            if (ia == NSNotFound) ia = -1;
            if (ib == NSNotFound) ib = -1;
            if (ia != ib) return ia < ib ? NSOrderedAscending
                                         : NSOrderedDescending;
            return NSOrderedSame; // stable: keep name order
        }];
}
- (void)refreshMoveMenu:(UIButton *)button {
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *rows = [NSMutableArray array];
    for (NSDictionary *d in [self moveLocalDestinations]) {
        NSString *aid = d[@"id"], *name = d[@"name"];
        [rows addObject:LAMenuAction(name, @"rectangle.stack",
            nil, NO, NO,
            ^{ [weakSelf moveSelectedToLocalAlbumID:aid
                                                name:name]; })];
    }
    // Visual top to bottom: header / albums / 选择. Upward
    // menus display children reversed, so encode bottom-first.
    UIMenu *menu = [UIMenu menuWithTitle:@"本地相册"
        image:[UIImage systemImageNamed:@"photo.stack"]
        identifier:nil options:0 children:@[
            LAMenuGroup(@[LAMenuAction(@"选择",
                @"ellipsis.circle", nil, NO, NO,
                ^{ [weakSelf presentLocalMovePicker]; })]),
            LAMenuGroup([[rows reverseObjectEnumerator]
                allObjects]),
        ]];
    LAAttachSystemMenu(button, menu);
}
- (void)presentLocalMovePicker {
    LAPickerViewController *picker =
        [[LAPickerViewController alloc] init];
    picker.pickerTitle = @"移动到本地相册";
    picker.includePrivate = NO;
    picker.allowCreate = YES;
    picker.showCancel = YES;
    __weak typeof(self) weakSelf = self;
    picker.onPickAlbum = ^(NSString *albumID) {
        NSDictionary *album =
            [[LAStore sharedStore] albumWithID:albumID];
        [weakSelf moveSelectedToLocalAlbumID:albumID
            name:album[@"name"] ?: @"未分类"];
    };
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:picker];
    LAConfigureSheet(nav);
    [self presentViewController:nav animated:YES completion:nil];
}
// Import the selection into the local album, then delete the
// system originals (PhotoKit shows its own confirmation, as
// in the benchmark recording). Only successfully imported
// assets are deleted; cancelling the system dialog keeps the
// originals and the imported copies.
- (void)moveSelectedToLocalAlbumID:(NSString *)albumID
                              name:(NSString *)name {
    NSArray<NSString *> *ids = [self selectedArray];
    if (!ids.count) return;
    // v4.42: anchor on the first surviving item at/after the
    // visible area so deleting the originals (which empties
    // the system cache and reflows the grid) lands back at
    // the same place instead of jumping to the top.
    {
        NSSet *moving = [NSSet setWithArray:ids];
        [self.gridLayout prepareLayout];
        CGFloat offsetY = self.collection.contentOffset.y;
        NSInteger best = -1;
        for (NSInteger i = 0; i < (NSInteger)self.items.count; i++) {
            if ([moving containsObject:self.items[i][@"id"]]) continue;
            CGRect f = [self.gridLayout frameForItem:i];
            if (CGRectGetMaxY(f) <= offsetY) continue;
            best = i; break;
        }
        if (best >= 0) {
            CGRect f = [self.gridLayout frameForItem:best];
            self.pendingAnchorID = self.items[best][@"id"];
            self.pendingAnchorScreenY = f.origin.y - offsetY;
        } else {
            self.pendingAnchorID = nil;
        }
        self.pendingRestoreOffset = @(offsetY);
    }
    LAShowToast(self.view, @"正在移动…");
    __weak typeof(self) weakSelf = self;
    [LALibraries exportSystemAssetGroupsForIDs:ids
        completion:^(NSArray<NSDictionary *> *groups) {
        LAStore *store = [LAStore sharedStore];
        NSMutableArray<NSString *> *imported = [NSMutableArray array];
        for (NSDictionary *g in groups) {
            NSString *newID = [store importFileAtURL:g[@"url"]
                pairedVideoURL:g[@"pairedURL"]
                       albumID:albumID
                  originalName:g[@"url"] ?
                      [g[@"url"] lastPathComponent] : nil];
            if (!newID) continue;
            if ([g[@"createdAt"] doubleValue] > 0)
                [store setItemID:newID
                       createdAt:[g[@"createdAt"] doubleValue]];
            if ([g[@"favorite"] boolValue])
                [store setItemIDs:@[newID] favorite:YES];
            if ([g[@"hidden"] boolValue])
                [store setItemIDs:@[newID] hidden:YES];
            [imported addObject:g[@"id"]];
        }
        if (!imported.count) {
            weakSelf.pendingAnchorID = nil;
            weakSelf.pendingRestoreOffset = nil;
            LAShowToast(weakSelf.view,
                @"移动失败，请检查网络后重试");
            return;
        }
        // Most-recent destination goes lowest next time.
        NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];
        NSMutableArray *recent = [[defs
            arrayForKey:@"la_move_local_recent"] ?: @[]
            mutableCopy];
        [recent removeObject:albumID ?: @""];
        [recent addObject:albumID ?: @""];
        [defs setObject:recent forKey:@"la_move_local_recent"];
        [LALibraries deleteSystemAssetIDs:imported
            completion:^(BOOL ok, NSString *err) {
            if (ok) {
                [weakSelf finishSelectionAction:
                    [NSString stringWithFormat:
                        @"已移动到「%@」", name]];
            } else {
                // System dialog cancelled: copies stay local,
                // originals stay in Photos.
                [weakSelf finishSelectionAction:
                    [NSString stringWithFormat:
                        @"已导入「%@」，系统原图未删除", name]];
            }
            [weakSelf scheduleSidebarRefresh];
        }];
    }];
}
- (void)presentSystemAlbumPickerForIDs:(NSArray<NSString *> *)ids {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"添加到相册" message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *album in [LALibraries cachedSystemAlbums]) {
        [sheet addAction:[UIAlertAction actionWithTitle:album[@"name"]
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [LALibraries addSystemAssetIDs:ids toCollectionID:album[@"id"]
                completion:^(BOOL ok, NSString *err) {
                if (ok) {
                    LAShowToast(weakSelf.view, [NSString stringWithFormat:
                        @"已添加到「%@」", album[@"name"]]);
                    [weakSelf setSelecting:NO];
                    [weakSelf scheduleSidebarRefresh];
                } else LAShowToast(weakSelf.view, err ?: @"添加失败");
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
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a2) {
            NSString *name = alert.textFields.firstObject.text;
            [LALibraries createSystemAlbumNamed:name
                completion:^(NSString *cid, NSString *err) {
                if (!cid) { LAShowToast(weakSelf.view, err ?: @"新建失败"); return; }
                [LALibraries addSystemAssetIDs:ids toCollectionID:cid
                    completion:^(BOOL ok, NSString *err2) {
                    LAShowToast(weakSelf.view, ok
                        ? [NSString stringWithFormat:@"已添加到「%@」",
                           name.length ? name : @"未命名相册"]
                        : (err2 ?: @"添加失败"));
                    if (ok) [weakSelf setSelecting:NO];
                    [weakSelf scheduleSidebarRefresh];
                }];
            }];
        }]];
        [weakSelf presentViewController:alert animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.selectBar;
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)presentSystemBatchMenu {
    NSArray<NSString *> *ids = [self selectedArray];
    if (!ids.count) return;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:nil message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"添加到相册…"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf presentSystemAlbumPickerForIDs:ids];
    }]];
    NSString *cid = self.scope[@"collectionID"];
    if (cid.length) {
        [sheet addAction:[UIAlertAction
            actionWithTitle:@"从当前相册移除"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [LALibraries removeSystemAssetIDs:ids fromCollectionID:cid
                completion:^(BOOL ok, NSString *err) {
                LAShowToast(weakSelf.view, ok ? @"已从当前相册移除"
                                              : (err ?: @"移除失败"));
                if (ok) { [weakSelf setSelecting:NO];
                          [weakSelf reloadGrid];
                          [weakSelf scheduleSidebarRefresh]; }
            }];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"收藏"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [LALibraries setSystemAssetIDs:ids favorite:YES
            completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok ? @"已收藏" : (err ?: @"收藏失败"));
            if (ok) { [weakSelf setSelecting:NO]; [weakSelf reloadGrid]; }
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消收藏"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [LALibraries setSystemAssetIDs:ids favorite:NO
            completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok ? @"已取消收藏"
                                          : (err ?: @"取消收藏失败"));
            if (ok) { [weakSelf setSelecting:NO]; [weakSelf reloadGrid]; }
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.selectBar;
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)shareTapped {
    if ([self scopeSystem]) {
        NSArray<NSString *> *ids = [self selectedArray];
        if (!ids.count) return;
        LAShowToast(self.view, @"正在准备分享…");
        __weak typeof(self) weakSelf = self;
        NSMutableArray *urls = [NSMutableArray array];
        dispatch_group_t group = dispatch_group_create();
        for (NSString *aid in ids) {
            dispatch_group_enter(group);
            [LALibraries exportSystemAssetID:aid
                completion:^(NSURL *url, NSString *message) {
                (void)message;
                if (url) @synchronized (urls) { [urls addObject:url]; }
                dispatch_group_leave(group);
            }];
        }
        dispatch_group_notify(group, dispatch_get_main_queue(), ^{
            if (!urls.count) {
                LAShowToast(weakSelf.view, @"分享失败，请检查网络后重试");
                return;
            }
            UIActivityViewController *share =
                [[UIActivityViewController alloc]
                    initWithActivityItems:urls applicationActivities:nil];
            share.popoverPresentationController.sourceView =
                weakSelf.selectBar;
            [weakSelf presentViewController:share animated:YES
                                 completion:nil];
        });
        return;
    }
    if ([self scopeExternal]) {
        NSMutableArray *urls = [NSMutableArray array];
        for (NSDictionary *item in [self selectedItems]) {
            if (![item[@"externalPath"] length]) continue;
            [LALibraries ensureExternalAccessForPath:item[@"externalPath"]];
            [urls addObject:[NSURL fileURLWithPath:item[@"externalPath"]]];
            NSURL *paired = [self externalPairedURLForItem:item];
            if (paired && ![self.selectedIDs containsObject:paired.path])
                [urls addObject:paired];
        }
        if (!urls.count) return;
        UIActivityViewController *share =
            [[UIActivityViewController alloc]
                initWithActivityItems:urls applicationActivities:nil];
        share.popoverPresentationController.sourceView = self.selectBar;
        [self presentViewController:share animated:YES completion:nil];
        return;
    }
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
    // v3.94: system library shows the move-to-local menu via
    // LAAttachSystemMenu; this target only keeps it wired.
    if ([self scopeSystem]) return;
    if ([self scopeExternal]) {
        // Folder button imports copies into a local album;
        // originals stay put (read-only external library).
        LAPickerViewController *picker =
            [[LAPickerViewController alloc] init];
        picker.pickerTitle = @"添加到本地相册";
        picker.includePrivate = NO;
        picker.allowCreate = YES;
        picker.showCancel = YES;
        __weak typeof(self) weakSelf = self;
        picker.onPickAlbum = ^(NSString *albumID) {
            NSDictionary *album =
                [[LAStore sharedStore] albumWithID:albumID];
            [weakSelf addSelectedToLocalAlbumID:albumID
                name:album[@"name"] ?: @"未分类"];
        };
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:picker];
        LAConfigureSheet(nav);
        [self presentViewController:nav animated:YES completion:nil];
        return;
    }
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
// v3.27: grid multi-select delete fill animation, benchmark
// form: deleted tiles shrink+fade, survivors travel to their
// new slots, tiles below the fold travel in. Motion reuses
// the pinch column-change damping verbatim -- the same
// exponential approach alpha = 1-exp(-dt/0.09) pinchTick:
// uses -- so delete fill and pinch settle feel identical.
// Data/layout switch to final geometry up front (no
// reloadData); visible cells are interpolated frame by
// frame, then one reloadAll at the end syncs counts/sidebar.
- (void)animateGridDeletionOfIDs:(NSSet *)ids {
    if (!ids.count || self.pinchActive ||
        UIAccessibilityIsReduceMotionEnabled()) {
        self.pendingGridDeleteIDs = nil;
        [self reloadGrid];
        return;
    }
    NSMutableArray *kept = [NSMutableArray array];
    NSMutableDictionary *newIndexByID = [NSMutableDictionary dictionary];
    for (NSDictionary *item in self.items) {
        if ([ids containsObject:item[@"id"]]) continue;
        newIndexByID[item[@"id"]] = @(kept.count);
        [kept addObject:item];
    }
    if (kept.count == self.items.count) {
        self.pendingGridDeleteIDs = nil;
        [self reloadGrid];
        return;
    }
    CGRect visibleRect = CGRectMake(0, self.collection.contentOffset.y,
        self.collection.bounds.size.width,
        self.collection.bounds.size.height);
    // Old frames for kept tiles near/below the fold (entering).
    NSMutableDictionary *oldFrameByID = [NSMutableDictionary dictionary];
    CGRect expanded = CGRectInset(visibleRect, 0,
        -self.collection.bounds.size.height);
    for (NSInteger i = 0; i < (NSInteger)self.items.count; i++) {
        CGRect f = [self.gridLayout frameForItem:i];
        if (CGRectIntersectsRect(f, expanded))
            oldFrameByID[self.items[i][@"id"]] =
                [NSValue valueWithCGRect:f];
    }
    NSMutableArray *anims = [NSMutableArray array];
    NSMutableSet *visibleIDs = [NSMutableSet set];
    for (UICollectionViewCell *cell in self.collection.visibleCells) {
        NSIndexPath *ip = [self.collection indexPathForCell:cell];
        if (!ip || ip.item >= (NSInteger)self.items.count) continue;
        NSDictionary *item = self.items[ip.item];
        [visibleIDs addObject:item[@"id"]];
        cell.transform = CGAffineTransformIdentity;
        [anims addObject:@{@"cell": cell, @"id": item[@"id"],
            @"from": [NSValue valueWithCGRect:cell.frame],
            @"deleted": @([ids containsObject:item[@"id"]]),
            @"manual": @NO}];
    }
    // v3.28: deleting the bottom row(s) shrinks content height;
    // survivors keep their content frames, so the offset clamp
    // at reload shifted the whole grid down in one frame (no
    // sink animation, a flash). Fold the offset delta into the
    // fill targets: tiles travel to their final screen spots
    // (benchmark sink), finish then sets the final offset under
    // a snapshot so screen positions do not move.
    CGFloat oldOffsetY = self.collection.contentOffset.y;
    CGFloat oldMaxY = MAX(-self.collection.contentInset.top,
        self.gridLayout.contentSize.height -
        self.collection.bounds.size.height +
        self.collection.contentInset.bottom);
    BOOL wasAtBottom = oldOffsetY >= oldMaxY - 2;
    // Switch data + layout to final geometry, read targets.
    self.items = kept;
    [self syncLayoutAspects];
    [self.gridLayout prepareLayout];
    CGFloat finalMaxY = MAX(-self.collection.contentInset.top,
        self.gridLayout.contentSize.height -
        self.collection.bounds.size.height +
        self.collection.contentInset.bottom);
    CGFloat finalOffsetY = wasAtBottom ? finalMaxY
        : MIN(oldOffsetY, finalMaxY);
    finalOffsetY = MAX(finalOffsetY,
                       -self.collection.contentInset.top);
    self.gridDeleteFinalOffsetY = finalOffsetY;
    CGFloat shiftY = oldOffsetY - finalOffsetY;
    NSMutableArray *finalAnims = [NSMutableArray array];
    for (NSDictionary *a in anims) {
        CGRect from = [a[@"from"] CGRectValue];
        CGRect to;
        if ([a[@"deleted"] boolValue]) {
            to = CGRectInset(from, from.size.width * 0.12,
                             from.size.height * 0.12);
        } else {
            NSInteger ni = [newIndexByID[a[@"id"]] integerValue];
            to = [self.gridLayout frameForItem:ni];
            if (CGRectIsEmpty(to)) to = from;
            else to.origin.y += shiftY; // final screen spot
        }
        NSMutableDictionary *m = [a mutableCopy];
        m[@"to"] = [NSValue valueWithCGRect:to];
        [finalAnims addObject:m];
    }
    // Entering tiles: final frame on screen, was not visible.
    for (NSDictionary *item in kept) {
        if ([visibleIDs containsObject:item[@"id"]]) continue;
        NSInteger ni = [newIndexByID[item[@"id"]] integerValue];
        CGRect to = [self.gridLayout frameForItem:ni];
        if (CGRectIsEmpty(to)) continue;
        to.origin.y += shiftY; // final screen spot (v3.28)
        if (!CGRectIntersectsRect(to, visibleRect)) continue;
        NSValue *oldV = oldFrameByID[item[@"id"]];
        CGRect from = oldV ? [oldV CGRectValue]
            : CGRectOffset(to, 0, to.size.height + self.gridLayout.verticalSpacing);
        LAGridCell *cell = [[LAGridCell alloc] initWithFrame:from];
        cell.effLayoutStyle = [self effLayoutStyle];
        cell.effSquareView = [self effSquareView];
        cell.effThumbInfo = [self effThumbInfo];
        cell.effBadgeDuration = [self effBadgeDuration];
    cell.effThumbCorner = [self effThumbCornerValue];
        [cell configureWithItem:item selecting:NO selected:NO];
        [self.collection addSubview:cell];
        [finalAnims addObject:@{@"cell": cell, @"id": item[@"id"],
            @"from": [NSValue valueWithCGRect:from],
            @"to": [NSValue valueWithCGRect:to],
            @"deleted": @NO, @"manual": @YES}];
    }
    self.gridDeleteAnims = finalAnims;
    self.gridDeleteAnimating = YES;
    self.gridDeleteProgress = 0;
    self.gridDeleteElapsed = 0;
    self.gridDeleteLastTick = 0;
    self.collection.scrollEnabled = NO;
    self.gridDeleteLink = [CADisplayLink
        displayLinkWithTarget:self
                     selector:@selector(gridDeleteTick:)];
    if (@available(iOS 15.0, *)) {
        self.gridDeleteLink.preferredFrameRateRange =
            CAFrameRateRangeMake(80, 120, 120);
    }
    [self.gridDeleteLink addToRunLoop:[NSRunLoop mainRunLoop]
                              forMode:NSRunLoopCommonModes];
}
- (void)gridDeleteTick:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    CFTimeInterval dt = self.gridDeleteLastTick > 0
        ? MIN(MAX(now - self.gridDeleteLastTick, 0), 0.05)
        : 1.0 / 120.0;
    self.gridDeleteLastTick = now;
    self.gridDeleteElapsed += dt;
    // Same damping as pinchTick: (tau = 0.09s).
    CGFloat alpha = 1.0 - exp(-dt / 0.09);
    self.gridDeleteProgress +=
        (1.0 - self.gridDeleteProgress) * alpha;
    CGFloat p = self.gridDeleteProgress;
    for (NSDictionary *a in self.gridDeleteAnims) {
        UICollectionViewCell *cell = a[@"cell"];
        CGRect from = [a[@"from"] CGRectValue];
        CGRect to = [a[@"to"] CGRectValue];
        cell.frame = CGRectMake(
            from.origin.x + (to.origin.x - from.origin.x) * p,
            from.origin.y + (to.origin.y - from.origin.y) * p,
            from.size.width + (to.size.width - from.size.width) * p,
            from.size.height + (to.size.height - from.size.height) * p);
        if ([a[@"deleted"] boolValue]) cell.alpha = 1.0 - p;
    }
    if (p > 0.995 || self.gridDeleteElapsed > 0.6)
        [self finishGridDeleteAnimation];
}
- (void)finishGridDeleteAnimation {
    [self.gridDeleteLink invalidate];
    self.gridDeleteLink = nil;
    // Land exactly on targets (progress stops at 0.995).
    for (NSDictionary *a in self.gridDeleteAnims) {
        UICollectionViewCell *cell = a[@"cell"];
        cell.frame = [a[@"to"] CGRectValue];
        cell.alpha = [a[@"deleted"] boolValue] ? 0 : 1.0;
    }
    // v3.28: reloadAll's reloadData reconfigured every cell and
    // thumbnails reloaded async -- the settle flash (middle
    // delete) and the offset-clamp jump (bottom delete). Mask
    // the reload with a snapshot of the settled grid, pin the
    // final offset, then fade the snapshot out over the fresh
    // cells (identical screen positions, no visible change).
    UIView *mask = [self.collection
        snapshotViewAfterScreenUpdates:NO];
    mask.frame = self.collection.frame;
    mask.userInteractionEnabled = NO;
    [self.view insertSubview:mask aboveSubview:self.collection];
    for (NSDictionary *a in self.gridDeleteAnims) {
        UICollectionViewCell *cell = a[@"cell"];
        cell.alpha = 1.0;
        if ([a[@"manual"] boolValue]) [cell removeFromSuperview];
    }
    self.gridDeleteAnims = nil;
    self.gridDeleteAnimating = NO;
    self.pendingGridDeleteIDs = nil;
    self.collection.scrollEnabled = YES;
    self.pendingScrollPreferredEdge = NO;
    self.pendingRestoreOffset = @(self.gridDeleteFinalOffsetY);
    [self reloadAll]; // counts/sidebar/empty state sync
    [self.collection layoutIfNeeded];
    [self restoreGridOffsetY:self.gridDeleteFinalOffsetY];
    [self scheduleThumbPlayback];
    [UIView animateWithDuration:0.15 delay:0.05
        options:UIViewAnimationOptionCurveEaseOut
        animations:^{ mask.alpha = 0; }
        completion:^(BOOL done) { [mask removeFromSuperview]; }];
}
// v4.67 上滑预删除: badge button bottom-right, mirrored ….
- (void)refreshPendingDeleteButton {
    if (!self.pendingDeleteButton) return;
    NSUInteger n = [LAAppSettings sharedSettings].pendingDeleteKeys.count;
    BOOL show = n > 0 && !self.selecting;
    self.pendingDeleteButton.hidden = !show;
    self.pendingDeleteGlass.hidden = !show;
    self.pendingDeleteBadge.hidden = !show;
    self.pendingRefreshButton.hidden = !show; // v4.69
    self.pendingRefreshGlass.hidden = !show;
    if (!show) return;
    self.pendingDeleteBadge.text =
        [NSString stringWithFormat:@"%lu", (unsigned long)n];
    // v4.68: single digit = true circle (18x18, radius 9);
    // multi-digit widens into a capsule, height stays 18.
    CGFloat w = self.pendingDeleteBadge.text.length <= 1 ? 18
        : MAX(18, 12 + self.pendingDeleteBadge.text.length * 7);
    CGPoint c = self.pendingDeleteButton.center;
    self.pendingDeleteBadge.frame =
        CGRectMake(c.x + 25 - w + 4, c.y - 25 - 4, w, 18);
    [self.view bringSubviewToFront:self.pendingDeleteButton];
    [self.view bringSubviewToFront:self.pendingDeleteBadge];
    [self.view bringSubviewToFront:self.pendingRefreshButton];
}
// v4.69: refresh = cancel every pending-delete mark.
- (void)pendingRefreshTapped {
    NSSet *keys = [LAAppSettings sharedSettings].pendingDeleteKeys;
    if (!keys.count) return;
    [[LAAppSettings sharedSettings] clearPendingDeleteKeys:keys];
    LAHapticLight();
    [self reloadGrid]; // red wash off, both buttons hide
    LAShowToast(self.view, @"已取消所有待删");
}
- (void)pendingDeleteTapped {
    NSSet *keys = [LAAppSettings sharedSettings].pendingDeleteKeys;
    if (!keys.count) return;
    NSMutableArray *localIDs = [NSMutableArray array];
    NSMutableArray *systemIDs = [NSMutableArray array];
    NSMutableArray *externalKeys = [NSMutableArray array];
    for (NSString *k in keys) {
        NSRange r = [k rangeOfString:@"|"];
        if (r.location == NSNotFound) continue;
        NSString *src = [k substringToIndex:r.location];
        NSString *iid = [k substringFromIndex:r.location + 1];
        if ([src isEqualToString:@"system"]) [systemIDs addObject:iid];
        else if ([src isEqualToString:@"external"])
            [externalKeys addObject:k];
        else [localIDs addObject:iid];
    }
    NSMutableArray *purgeIDs = [NSMutableArray array];
    NSMutableArray *trashIDs = [NSMutableArray array];
    NSMutableArray *goneIDs = [NSMutableArray array];
    for (NSString *iid in localIDs) {
        NSDictionary *it = [[LAStore sharedStore] itemWithID:iid];
        if (!it) [goneIDs addObject:iid];
        else if ([it[@"deletedAt"] doubleValue] > 0)
            [purgeIDs addObject:iid];
        else [trashIDs addObject:iid];
    }
    __weak typeof(self) weakSelf = self;
    void (^proceed)(void) = ^{
        LAAppSettings *settings = [LAAppSettings sharedSettings];
        NSMutableSet *gridIDs = [NSMutableSet set];
        if (trashIDs.count) {
            [[LAStore sharedStore] trashItemIDs:trashIDs];
            [settings clearPendingDeleteSource:@"local" itemIDs:trashIDs];
            [gridIDs addObjectsFromArray:trashIDs];
        }
        if (purgeIDs.count) {
            [[LAStore sharedStore] purgeItemIDs:purgeIDs];
            [settings clearPendingDeleteSource:@"local" itemIDs:purgeIDs];
            [gridIDs addObjectsFromArray:purgeIDs];
        }
        if (goneIDs.count)
            [settings clearPendingDeleteSource:@"local" itemIDs:goneIDs];
        if (gridIDs.count) {
            weakSelf.pendingRestoreOffset =
                @(weakSelf.collection.contentOffset.y);
            weakSelf.pendingGridDeleteIDs = gridIDs;
            [weakSelf animateGridDeletionOfIDs:gridIDs];
        }
        if (systemIDs.count) {
            [LALibraries deleteSystemAssetIDs:systemIDs
                completion:^(BOOL ok, NSString *err) {
                if (ok) {
                    [[LAAppSettings sharedSettings]
                        clearPendingDeleteSource:@"system"
                                         itemIDs:systemIDs];
                    LAShowToast(weakSelf.view, @"已删除");
                    weakSelf.pendingRestoreOffset =
                        @(weakSelf.collection.contentOffset.y);
                    weakSelf.pendingGridDeleteIDs =
                        [NSSet setWithArray:systemIDs];
                    [weakSelf animateGridDeletionOfIDs:
                        [NSSet setWithArray:systemIDs]];
                    [weakSelf scheduleSidebarRefresh];
                } else if (err) {
                    LAShowToast(weakSelf.view, err);
                }
                [weakSelf refreshPendingDeleteButton];
            }];
        } else if (trashIDs.count || purgeIDs.count) {
            LAShowToast(weakSelf.view, @"已删除待删媒体");
        }
        if (externalKeys.count) {
            UIAlertController *a = [UIAlertController
                alertControllerWithTitle:@"外部媒体无法删除"
                message:[NSString stringWithFormat:
                    @"%lu 项外部媒体是只读的，原文件无法删除，待删标记已保留。",
                    (unsigned long)externalKeys.count]
                preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"清除待删标记"
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *act) {
                    [[LAAppSettings sharedSettings]
                        clearPendingDeleteKeys:
                            [NSSet setWithArray:externalKeys]];
                    [weakSelf reloadGrid];
                }]];
            [a addAction:[UIAlertAction actionWithTitle:@"保留"
                style:UIAlertActionStyleCancel handler:nil]];
            [weakSelf presentViewController:a animated:YES completion:nil];
        }
        [weakSelf refreshPendingDeleteButton];
    };
    if (purgeIDs.count) {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:[NSString stringWithFormat:
                @"永久删除 %lu 项？", (unsigned long)purgeIDs.count]
            message:@"其中包含已在「最近删除」的媒体，文件将被永久删除，无法恢复。"
            preferredStyle:UIAlertControllerStyleActionSheet];
        [a addAction:[UIAlertAction actionWithTitle:@"永久删除"
            style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *act) { proceed(); }]];
        [a addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        a.popoverPresentationController.sourceView =
            self.pendingDeleteButton;
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    proceed();
}
- (void)deleteTapped {
    if ([self scopeExternal]) return; // originals read-only
    // v2.52: deleting must not jump to the top. Pin the current
    // offset across the PhotoKit/store change reloads.
    self.pendingScrollPreferredEdge = NO;
    self.pendingRestoreOffset = @(self.collection.contentOffset.y);
    if ([self scopeSystem]) {
        // PhotoKit shows the system delete confirmation itself;
        // no local confirm stacked on top.
        NSArray<NSString *> *ids = [self selectedArray];
        self.pendingGridDeleteIDs = [NSSet setWithArray:ids];
        __weak typeof(self) weakSelf = self;
        [LALibraries deleteSystemAssetIDs:ids
            completion:^(BOOL ok, NSString *err) {
            if (ok) {
                LAShowToast(weakSelf.view, @"已删除");
                [weakSelf setSelecting:NO];
                [weakSelf animateGridDeletionOfIDs:
                    [NSSet setWithArray:ids]];
                [weakSelf scheduleSidebarRefresh];
            } else {
                weakSelf.pendingGridDeleteIDs = nil;
                if (err) LAShowToast(weakSelf.view, err);
            }
        }];
        return;
    }
    BOOL trash = [self.scope[@"type"] isEqualToString:@"trash"];
    // Settings 一般·删除前确认 off: straight to 最近删除 (still
    // recoverable). Permanent delete always confirms.
    if (!trash && ![LAAppSettings sharedSettings].confirmDelete) {
        NSArray<NSString *> *ids = [self selectedArray];
        self.pendingGridDeleteIDs = [NSSet setWithArray:ids];
        [[LAStore sharedStore] trashItemIDs:ids];
        [self setSelecting:NO];
        [self animateGridDeletionOfIDs:[NSSet setWithArray:ids]];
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
        NSArray<NSString *> *ids = [weakSelf selectedArray];
        weakSelf.pendingGridDeleteIDs = [NSSet setWithArray:ids];
        if (trash) [[LAStore sharedStore] purgeItemIDs:ids];
        else [[LAStore sharedStore] trashItemIDs:ids];
        [weakSelf setSelecting:NO];
        [weakSelf animateGridDeletionOfIDs:[NSSet setWithArray:ids]];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel handler:nil]];
    alert.popoverPresentationController.sourceView = self.selectBar;
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Sidebar

- (void)buildSidebar {
    // v3.49: frosted backdrop (blur + light wash) over the whole
    // grid while the sidebar is open; alpha rides sidebarProgress
    // in applySidebarProgress, so pan/spring/reverse all sync.
    self.dimView = LABackdropBlurView();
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
    self.sidebar = LAGlassViewStyled(32, NO, 1); // v3.42 clear
    self.sidebar.layer.borderWidth = 0.5;
    // v4.62 dynamic border (light white 0.28 unchanged, dark
    // white 0.22); factory glass subclass re-resolves the
    // CGColor snapshot on trait flips.
    LASetDynamicBorderColor(self.sidebar, LADynamicColor(
        [UIColor colorWithWhite:1 alpha:0.28],
        [UIColor colorWithWhite:1 alpha:0.22]));
    [self.view addSubview:self.sidebar];
    UIView *panel = self.sidebar.contentView;

    // Top capsule (v2.24 three libraries, benchmark recording):
    // one glass capsule, three icon segments -- system Photos
    // (flower), local library (gradient ring), external sources
    // (drive) -- selected segment on a fill pill that slides.
    // Measured: capsule inset 16, height 44, segments equal thirds.
    self.segmentCapsule = LAGlassView(22, YES);
    [panel addSubview:self.segmentCapsule];
    UIView *segContent = ((UIVisualEffectView *)self.segmentCapsule).contentView;
    self.segmentPill = LAFillView(19);
    [segContent addSubview:self.segmentPill];
    NSMutableArray<UIButton *> *segBtns = [NSMutableArray array];
    NSArray *segLabels = @[@"系统图库", @"本地图库", @"外部来源"];
    for (NSInteger i = 0; i < 3; i++) {
        // v2.37: plain button, switch on touch-DOWN. The old
        // TouchUpInside + press-shrink meant highlight flashed
        // on touch-down but pill+list waited for finger lift
        // (recording: 12-13 frames / ~0.4s gap, three times).
        // Benchmark segments respond on touch-down.
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = i;
        b.accessibilityLabel = segLabels[i];
        [b addTarget:self action:@selector(segmentTapped:)
            forControlEvents:UIControlEventTouchDown];
        [segContent addSubview:b];
        [segBtns addObject:b];
    }
    self.segmentButtons = segBtns;
    [self refreshSegmentIcons];

    // v2.29: three pre-built sidebar tables, one per library.
    // Switching toggles hidden only -- no reloadData, no cell/
    // header rebuild, no glass creation on the switch turn
    // (the remaining three-library hitch: reloadData rebuilt
    // every visible cell+header, local headers each creating a
    // UIGlassEffect, album cells sync-reading cover files).
    NSMutableArray *tables = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        UITableView *t = [[UITableView alloc] initWithFrame:CGRectZero
                                                      style:UITableViewStylePlain];
        t.tag = 700 + i;
        t.dataSource = self;
        t.delegate = self;
        t.rowHeight = 42; // v2.89 benchmark row pitch
        t.estimatedRowHeight = 42;
        t.estimatedSectionHeaderHeight = 50;
        t.sectionHeaderHeight = 50; // v2.89 benchmark group pitch
        t.estimatedSectionFooterHeight = 0;
        t.sectionFooterHeight = 0;
        t.backgroundColor = [UIColor clearColor];
        t.backgroundView = nil;
        t.separatorStyle = UITableViewCellSeparatorStyleNone;
        t.showsVerticalScrollIndicator = NO;
        // v3.42: benchmark group pitch is exactly the 50pt header;
        // default top padding + safe-area inset added ~22pt/section.
        t.contentInsetAdjustmentBehavior =
            UIScrollViewContentInsetAdjustmentNever;
        if (@available(iOS 15.0, *)) t.sectionHeaderTopPadding = 0;
        [t registerClass:[LASidebarCell class]
            forCellReuseIdentifier:@"side"];
        t.hidden = i != 0;
        [panel addSubview:t];
        [tables addObject:t];
    }
    self.sidebarTables = tables;
    self.sidebarTable = tables[0];
    self.sidebarLoadedByMode = [@[[NSNull null], [NSNull null],
                                  [NSNull null]] mutableCopy];
    self.coverLoadInFlight = [NSMutableSet set];
    self.pendingRestoreMode = -1;

    // Bottom row: round gear (settings) only — the … + ＋ capsule
    // was removed per user (v2.3); create flows live in the
    // section … menus, lock in the private section menu.
    UIVisualEffectView *gearFill = LAGlassView(25, YES);
    gearFill.tag = 43;
    [panel addSubview:gearFill];
    UIButton *gear = LAIconButtonSized(@"gearshape", [UIColor labelColor], 21);
    LAIconButtonSetLabel(gear, @"设置");
    gear.tag = 36;
    gear.frame = CGRectMake(0, 0, 50, 50);
    [gear addTarget:self action:@selector(settingsTapped)
   forControlEvents:UIControlEventTouchUpInside];
    [gearFill.contentView addSubview:gear];

    // Bottom-right … + capsule (benchmark): external mode adds
    // sources from Files; local mode creates album/folder. Menu
    // anchors live OUTSIDE the glass container (square-morph).
    self.sidebarBottomCapsule = LAGlassView(25, YES);
    [panel addSubview:self.sidebarBottomCapsule];
    self.sidebarDotsButton = LAIconButtonSized(@"ellipsis",
                                               [UIColor labelColor], 16);
    LAIconButtonSetLabel(self.sidebarDotsButton, @"更多");
    [panel addSubview:self.sidebarDotsButton];
    self.sidebarPlusButton = LAIconButtonSized(@"plus",
                                               [UIColor labelColor], 16);
    LAIconButtonSetLabel(self.sidebarPlusButton, @"添加");
    [panel addSubview:self.sidebarPlusButton];
    [self refreshSidebarBottomMenus];

    // External empty state (benchmark).
    self.externalEmptyView = [[UIView alloc] init];
    self.externalEmptyView.hidden = YES;
    self.externalEmptyView.userInteractionEnabled = NO;
    UIImageView *emptyIcon = [[UIImageView alloc]
        initWithImage:LASymbolImage(@"externaldrive.badge.plus", 40)];
    emptyIcon.tintColor = [UIColor secondaryLabelColor];
    emptyIcon.contentMode = UIViewContentModeCenter;
    emptyIcon.tag = 51;
    [self.externalEmptyView addSubview:emptyIcon];
    UILabel *emptyTitle = [[UILabel alloc] init];
    emptyTitle.text = @"没有外部来源";
    emptyTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    emptyTitle.textColor = [UIColor labelColor];
    emptyTitle.textAlignment = NSTextAlignmentCenter;
    emptyTitle.tag = 52;
    [self.externalEmptyView addSubview:emptyTitle];
    UILabel *emptySub = [[UILabel alloc] init];
    emptySub.text = @"点击下方的 +\n按钮以添加来源。";
    emptySub.numberOfLines = 2;
    emptySub.font = [UIFont systemFontOfSize:14];
    emptySub.textColor = [UIColor secondaryLabelColor];
    emptySub.textAlignment = NSTextAlignmentCenter;
    emptySub.tag = 53;
    [self.externalEmptyView addSubview:emptySub];
    UILabel *emptyDiag = [[UILabel alloc] init];
    emptyDiag.numberOfLines = 2;
    emptyDiag.font = [UIFont systemFontOfSize:11];
    emptyDiag.textColor = [UIColor tertiaryLabelColor];
    emptyDiag.textAlignment = NSTextAlignmentCenter;
    emptyDiag.tag = 54;
    [self.externalEmptyView addSubview:emptyDiag];
    [panel addSubview:self.externalEmptyView];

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
    LAShowToast(self.view, settings.showPrivateSection
        ? @"私密相册分区已显示" : @"私密相册分区已隐藏（三击侧边栏恢复）");
}


// v3.45: one integrated clear-glass panel (user): no separate
// frosted layer at the top. Default automatic edge effect
// resolved to hard on iOS 27: scrolling drew a square frosted
// block under the segment capsule (and above the bottom row).
// Hide both edge effects entirely -- rows slide under the
// capsule on the same clear glass, no layering, no boundary.
- (void)applySidebarEdgeEffects {
    Class styleCls = NSClassFromString(@"UIScrollEdgeEffectStyle");
    if (!styleCls) return;
    id soft = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    if ([styleCls respondsToSelector:NSSelectorFromString(@"softStyle")])
        soft = [styleCls performSelector:NSSelectorFromString(@"softStyle")];
    if (!soft && [styleCls respondsToSelector:NSSelectorFromString(@"soft")])
        soft = [styleCls performSelector:NSSelectorFromString(@"soft")];
    if (!soft) return;
    for (UITableView *t in self.sidebarTables) {
        for (NSString *sel in @[@"topEdgeEffect", @"bottomEdgeEffect"]) {
            if (![t respondsToSelector:NSSelectorFromString(sel)]) continue;
            @try {
                id effect = [t performSelector:NSSelectorFromString(sel)];
                [effect performSelector:NSSelectorFromString(@"setStyle:")
                             withObject:soft];
                if ([effect respondsToSelector:NSSelectorFromString(@"setHidden:")]) {
                    NSMethodSignature *sig = [effect methodSignatureForSelector:
                        NSSelectorFromString(@"setHidden:")];
                    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                    [inv setTarget:effect];
                    [inv setSelector:NSSelectorFromString(@"setHidden:")];
                    BOOL yes = YES;
                    [inv setArgument:&yes atIndex:2];
                    [inv invoke];
                }
            } @catch (NSException *e) {}
        }
    }
#pragma clang diagnostic pop
}
- (void)layoutSidebar {
    CGRect b = self.sidebar.bounds;
    UIView *panel = self.sidebar.contentView;
    self.segmentCapsule.frame = CGRectMake(30, 10, b.size.width - 60, 44); // v3.42
    CGFloat segW = self.segmentCapsule.bounds.size.width / 3;
    NSInteger sel = self.libraryMode == 0 ? 1
                  : self.libraryMode == 1 ? 0 : 2;
    self.segmentPill.frame = CGRectMake(sel * segW + 3, 3, segW - 6, 38);
    for (NSInteger i = 0; i < 3; i++)
        self.segmentButtons[i].frame = CGRectMake(i * segW, 0, segW, 44);
    // v3.62: list fills the whole panel (under the capsule to
    // the panel bottom); rows slide under the floating gear/＋
    // buttons. Bottom inset keeps the last row scrollable clear
    // of the gear zone at rest.
    for (UITableView *t in self.sidebarTables) {
        t.frame = CGRectMake(8, 58, b.size.width - 16,
                             b.size.height - 58);
        t.contentInset = UIEdgeInsetsMake(0, 0, 84, 0);
    }
    [self applySidebarEdgeEffects]; // v3.45 hidden, re-applied per layout
    UIView *gearFill = [panel viewWithTag:43];
    gearFill.frame = CGRectMake(27, b.size.height - 75, 50, 50); // v3.42
    // v3.61: only ＋ round button (same as gear), external only.
    BOOL showPlus = self.libraryMode == 2;
    self.sidebarBottomCapsule.frame =
        CGRectMake(b.size.width - 29 - 50, b.size.height - 75, 50, 50);
    self.sidebarBottomCapsule.hidden = !showPlus;
    CGFloat capX = self.sidebarBottomCapsule.frame.origin.x;
    CGFloat capY = self.sidebarBottomCapsule.frame.origin.y;
    self.sidebarDotsButton.frame = CGRectMake(capX, capY, 50, 50);
    self.sidebarPlusButton.frame = CGRectMake(capX, capY, 50, 50);
    self.sidebarDotsButton.hidden = YES;
    self.sidebarPlusButton.hidden = !showPlus;
    BOOL extEmpty = self.libraryMode == 2 && self.externalEmptyCached;
    self.externalEmptyView.hidden = !extEmpty;
    if (extEmpty) {
        CGFloat cy = b.size.height * 0.42;
        self.externalEmptyView.frame =
            CGRectMake(16, cy - 80, b.size.width - 32, 160);
        CGFloat w = self.externalEmptyView.bounds.size.width;
        [self.externalEmptyView viewWithTag:51].frame = CGRectMake(0, 0, w, 52);
        [self.externalEmptyView viewWithTag:52].frame = CGRectMake(0, 60, w, 22);
        [self.externalEmptyView viewWithTag:53].frame = CGRectMake(0, 86, w, 44);
        UILabel *diag = (UILabel *)[self.externalEmptyView viewWithTag:54];
        diag.frame = CGRectMake(0, 134, w, 30);
        diag.text = [NSString stringWithFormat:@"诊断：%@ 来源%lu",
            [[NSUserDefaults standardUserDefaults]
                stringForKey:@"la_ext_diag"] ?: @"未尝试",
            (unsigned long)[LALibraries externalSources].count];
    }
}
- (UIImage *)flowerIcon {
    static UIImage *cached;
    if (cached) return cached;
    CGSize size = CGSizeMake(24, 24);
    UIGraphicsImageRenderer *r =
        [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        NSArray<UIColor *> *colors = @[
            [UIColor systemRedColor], [UIColor systemOrangeColor],
            [UIColor systemYellowColor], [UIColor systemGreenColor],
            [UIColor systemTealColor], [UIColor systemBlueColor],
            [UIColor systemPurpleColor], [UIColor systemPinkColor]];
        for (NSInteger i = 0; i < 8; i++) {
            CGFloat a = i * M_PI / 4;
            CGPoint c = CGPointMake(12 + cos(a) * 5.5, 12 + sin(a) * 5.5);
            [colors[i] setFill];
            // v3.42 elongated translucent petals, not solid dots.
            CGContextRef g = UIGraphicsGetCurrentContext();
            CGContextSaveGState(g);
            CGContextTranslateCTM(g, c.x, c.y);
            CGContextRotateCTM(g, a);
            [[colors[i] colorWithAlphaComponent:0.75] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:
                CGRectMake(-5, -3.2, 10, 6.4)] fill];
            CGContextRestoreGState(g);
        }
    }];
    cached = img;
    return cached;
}
- (UIImage *)ringIcon {
    static UIImage *cached;
    if (cached) return cached;
    CGSize size = CGSizeMake(20, 20);
    UIGraphicsImageRenderer *r =
        [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        NSArray<UIColor *> *colors = @[
            [UIColor systemPurpleColor], [UIColor systemPinkColor],
            [UIColor systemOrangeColor], [UIColor systemBlueColor]];
        for (NSInteger i = 0; i < 4; i++) {
            [colors[i] setStroke];
            UIBezierPath *p = [UIBezierPath bezierPathWithArcCenter:
                CGPointMake(10, 10) radius:7
                startAngle:i * M_PI_2 endAngle:(i + 1) * M_PI_2
                clockwise:YES];
            p.lineWidth = 2.6; // v3.42 thin ring
            [p stroke];
        }
    }];
    cached = img;
    return cached;
}
- (void)refreshSegmentIcons {
    if (self.segmentButtons.count < 3) return;
    [self.segmentButtons[0] setImage:[self flowerIcon]
                             forState:UIControlStateNormal];
    [self.segmentButtons[1] setImage:[self ringIcon]
                             forState:UIControlStateNormal];
    [self.segmentButtons[2] setImage:
        LASymbolImage(@"externaldrive", 17) forState:UIControlStateNormal];
    self.segmentButtons[2].tintColor = [UIColor labelColor];
}
#pragma mark Library sessions (v2.28)

- (BOOL)scope:(NSDictionary *)scope belongsToMode:(NSInteger)mode {
    NSString *type = scope[@"type"];
    if (mode == 1) return [type isEqualToString:@"system"];
    if (mode == 2) return [type isEqualToString:@"external"];
    return ![type isEqualToString:@"system"] &&
           ![type isEqualToString:@"external"];
}
- (void)saveLibrarySession {
    if (!self.librarySessions) return;
    // Grid may still show another library's album (segment tap
    // no longer switches the grid, v2.30): save under the
    // scope's own mode, not the sidebar segment mode.
    NSInteger mode = [self.scope[@"type"] isEqualToString:@"system"] ? 1
        : [self.scope[@"type"] isEqualToString:@"external"] ? 2 : 0;
    NSMutableDictionary *s = self.librarySessions[mode];
    s[@"scope"] = [self.scope copy];
    s[@"offsetY"] = @(self.collection.contentOffset.y);
    s[@"selecting"] = @(self.selecting);
    s[@"selectedIDs"] = [self.selectedIDs copy] ?: [NSSet set];
    s[@"favFilter"] = @(self.favFilter);
    s[@"visited"] = @YES;
}
- (NSDictionary *)defaultScopeForMode:(NSInteger)mode {
    if (mode == 1)
        return @{@"type": @"system", @"smart": @"all",
                 @"title": @"所有照片", @"symbol": @"photo.on.rectangle"};
    if (mode == 2) {
        NSDictionary *src = [LALibraries externalSources].firstObject;
        if (src) return @{@"type": @"external", @"sourceId": src[@"id"],
                          @"title": src[@"name"], @"symbol": @"folder"};
        return @{@"type": @"external", @"title": @"外部来源",
                 @"symbol": @"folder"};
    }
    return @{@"type": @"all"};
}
- (void)restoreLibrarySession {
    NSMutableDictionary *s = self.librarySessions[self.libraryMode];
    NSDictionary *scope = s[@"scope"];
    if (!scope || ![self scope:scope belongsToMode:self.libraryMode])
        scope = [self defaultScopeForMode:self.libraryMode];
    // Locked private album must never resurrect via a snapshot.
    if ([scope[@"type"] isEqualToString:@"album"]) {
        NSDictionary *album =
            [[LAStore sharedStore] albumWithID:scope[@"albumId"]];
        if (!album || ([album[@"private"] boolValue] &&
                       self.unlockMode == LAUnlockLocked))
            scope = @{@"type": @"all"};
    }
    _scope = scope;
    [self syncEffectiveSortKey];
    self.favFilter = [s[@"favFilter"] boolValue];
    BOOL visited = [s[@"visited"] boolValue];
    self.pendingScrollPreferredEdge = !visited;
    self.pendingRestoreOffset = visited ? s[@"offsetY"] : nil;
    [self reloadGrid]; // cache first, background refresh fills in
    if (self.pendingRestoreOffset) {
        CGFloat y = self.pendingRestoreOffset.doubleValue;
        [self.collection layoutIfNeeded];
        CGFloat maxY = MAX(-self.collection.contentInset.top,
            self.collection.contentSize.height -
            self.collection.bounds.size.height +
            self.collection.contentInset.bottom);
        [self.collection setContentOffset:
            CGPointMake(0, MIN(MAX(y, -self.collection.contentInset.top),
                               maxY)) animated:NO];
    }
    // Selection state restored after reload (reloadGrid prunes
    // ids that no longer exist in this scope).
    self.selectedIDs = [[s[@"selectedIDs"] mutableCopy]
                        ?: [NSMutableSet set] mutableCopy];
    BOOL selecting = [s[@"selecting"] boolValue];
    if (selecting != self.selecting) [self setSelecting:selecting];
    else { [self refreshTopBar]; [self refreshBottomBar]; }
    if (self.libraryMode == 1 && self.systemLibraryDirty) {
        self.systemLibraryDirty = NO;
        [self scheduleSidebarRefresh]; // dirty syncs on arrival
    }
}
- (void)systemLibraryChanged {
    // Unified coordinator, throttled in LALibraries. Only the
    // visible library refreshes; the others just go dirty.
    if (![self scopeSystem]) { self.systemLibraryDirty = YES; return; }
    if (self.pendingGridDeleteIDs || self.gridDeleteAnimating) return;
    [self scheduleSidebarRefresh];
    [self reloadGrid]; // cached items now, fresh in background
}
- (void)segmentTapped:(UIButton *)sender {
    NSInteger mode = sender.tag == 0 ? 1 : sender.tag == 1 ? 0 : 2;
    if (mode == self.libraryMode) {
        // Tapping the current library: close, keep position.
        [self closeSidebar];
        return;
    }
    [self saveLibrarySession];
    self.libraryMode = mode;
    LAHapticSelection();
    // v2.26: animation first, data after. Slide the pill and show
    // this mode's cached sections in the same turn; rebuild +
    // background refresh are deferred past the animation and
    // coalesced, so switching never waits on fetch/count/cover.
    // Content first, same turn as the tap; pill slides over it.
    // Animate ONLY the pill frame: animating layoutSidebar
    // re-laid-out table/capsule/buttons every frame and redrew
    // the segment glass (switch hitch).
    CGRect pillFrom = self.segmentPill.frame;
    [self showCachedSidebarSections];
    [self refreshSidebarBottomMenus];
    [self layoutSidebar];
    CGRect pillTo = self.segmentPill.frame;
    self.segmentPill.frame = pillFrom;
    LAAnimateSpring(0.34, 0.88, 0, ^{
        self.segmentPill.frame = pillTo;
    }, nil);
    if (mode == 1 && ![LALibraries systemAuthorized]) {
        __weak typeof(self) weakSelf = self;
        [LALibraries requestSystemAuthorization:^(BOOL granted) {
            (void)granted;
            [weakSelf rebuildSidebar];
        }];
    }
    // Background refresh AFTER the pill animation: the cached
    // list already switched this frame; rebuildSidebar on the
    // next runloop competed with the pill spring for frames.
    __weak typeof(self) weakSelf2 = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf2 rebuildSidebar];
    });
    // First frame above changed only selection + pill + cached
    // sections. The grid session swap runs next turn, behind
    // the sidebar, from caches; data fills in asynchronously.
    os_log(LASwitchLog(), "segment to %ld first-frame done",
           (long)mode);
    // v2.30 (benchmark behaviour): segment tap swaps ONLY the
    // sidebar list. The grid behind keeps showing the current
    // album; it switches when a row is tapped. No grid reload,
    // sort or session restore on this turn -- zero data work.
}
- (void)showCachedSidebarSections {
    if (!self.sidebarCacheByMode) {
        self.sidebarCacheByMode = [@[[NSNull null], [NSNull null],
                                     [NSNull null]] mutableCopy];
        self.sidebarSigByMode = [@[[NSNull null], [NSNull null],
                                   [NSNull null]] mutableCopy];
    }
    id cached = self.sidebarCacheByMode[self.libraryMode];
    // Pre-built table per library: switch is hidden-toggle only.
    for (NSInteger i = 0; i < 3; i++)
        self.sidebarTables[i].hidden = i != self.libraryMode;
    self.sidebarTable = self.sidebarTables[self.libraryMode];
    if ([cached isKindOfClass:[NSArray class]]) {
        self.sidebarSections = cached;
        if (self.sidebarLoadedByMode[self.libraryMode] != cached) {
            self.sidebarLoadedByMode[self.libraryMode] = cached;
            [self.sidebarTable reloadData];
        }
    } else {
        [self rebuildSidebar]; // first visit: in-memory caches only
    }
}
- (void)scheduleSidebarRefresh {
    // Next runloop turn, NOT a timed delay: the v2.26 0.38s
    // deferral read as switching lag (user). Cached sections
    // already show synchronously; this only coalesces the
    // signature-gated background refresh into the same frame
    // turn, so pill + content switch together.
    if (self.sidebarRefreshScheduled) return;
    self.sidebarRefreshScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        weakSelf.sidebarRefreshScheduled = NO;
        [weakSelf rebuildSidebar]; // signature-gated reload
    });
}
- (NSString *)sidebarSignatureForSections:(NSArray *)sections {
    NSMutableString *sig = [NSMutableString stringWithFormat:
        @"%ld|%@|%@|%@|%@|%@|%ld|", (long)self.libraryMode,
        self.scope[@"type"] ?: @"", self.scope[@"albumId"] ?: @"",
        self.scope[@"sourceId"] ?: @"", self.scope[@"collectionID"] ?: @"",
        self.scope[@"smart"] ?: @"", (long)self.unlockMode];
    LAStore *store = [LAStore sharedStore];
    for (NSDictionary *sec in sections) {
        [sig appendFormat:@"%@:%d;", sec[@"key"],
            [self.collapsedSections containsObject:sec[@"key"]]];
        for (NSDictionary *row in sec[@"rows"]) {
            [sig appendFormat:@"%@/%@/%@/%@/%@/%d,", row[@"kind"], row[@"id"],
                row[@"name"], row[@"count"], row[@"subpath"] ?: @"",
                [row[@"collapsed"] boolValue]];
            if ([row[@"kind"] isEqualToString:@"album"]) {
                [sig appendFormat:@"%lu:%@,",
                    (unsigned long)[store countForAlbumID:row[@"id"]],
                    [store coverItemForAlbumID:row[@"id"]][@"id"] ?: @""];
            } else if ([row[@"kind"] isEqualToString:@"scope"]) {
                [sig appendFormat:@"%lu,",
                    (unsigned long)([row[@"scopeType"] isEqualToString:@"hidden"]
                        ? [store countForHiddenUnlockMode:self.unlockMode]
                        : [store countForScopeType:row[@"scopeType"]])];
            } else if ([row[@"kind"] isEqualToString:@"folder"] ||
                       [row[@"kind"] isEqualToString:@"systemFolder"]) {
                [sig appendFormat:@"%d,",
                    [self.expandedFolders containsObject:row[@"id"]]];
            }
        }
    }
    return sig;
}
- (void)applySidebarSections:(NSArray *)sections {
    if (!self.sidebarCacheByMode) [self showCachedSidebarSections];
    self.sidebarCacheByMode[self.libraryMode] = sections ?: @[];
    NSString *sig = [self sidebarSignatureForSections:sections ?: @[]];
    id old = self.sidebarSigByMode[self.libraryMode];
    if (self.libraryMode == (NSInteger)(self.sidebarTable.tag - 700))
        self.sidebarSections = sections;
    if (![sig isEqual:old]) {
        self.sidebarSigByMode[self.libraryMode] = sig;
        self.sidebarLoadedByMode[self.libraryMode] = sections ?: @[];
        [self.sidebarTables[self.libraryMode] reloadData];
    }
}
- (void)refreshSidebarBottomMenus {
    if (!self.sidebarPlusButton) return;
    // Menus are static per mode; rebuilding UIMenu/UIActions on
    // every three-library tap was switch-turn waste. Cache the
    // pair and re-attach only when the mode actually changes.
    NSNumber *modeKey = @(self.libraryMode); // v3.41 three modes
    if (!self.sidebarMenusByMode)
        self.sidebarMenusByMode = [NSMutableDictionary dictionary];
    NSArray *cachedMenus = self.sidebarMenusByMode[modeKey];
    if (cachedMenus) {
        if (self.sidebarPlusButton.menu != cachedMenus[0]) {
            LAAttachSystemMenu(self.sidebarPlusButton, cachedMenus[0]);
            LAAttachSystemMenu(self.sidebarDotsButton, cachedMenus[1]);
        }
        return;
    }
    __weak typeof(self) weakSelf = self;
    if (self.libraryMode == 1) {
        UIMenu *m = [UIMenu menuWithTitle:@"" children:@[
            LAMenuAction(@"新建相册", @"folder.badge.plus", nil, NO, NO, ^{
                [weakSelf createSystemAlbumFlow];
            })]];
        LAAttachSystemMenu(self.sidebarPlusButton, m);
        LAAttachSystemMenu(self.sidebarDotsButton, m);
        self.sidebarMenusByMode[modeKey] = @[m, m];
    } else if (self.libraryMode == 2) {
        UIMenu *m = [UIMenu menuWithTitle:@"" children:@[
            LAMenuAction(@"分享原文件夹与检查访问", @"square.and.arrow.down", nil,
                         NO, NO, ^{
                if ([LALibraries consumePendingExternalFolders] > 0) [weakSelf reloadAll];
                NSString *message = [NSString stringWithFormat:
                    @"在系统「文件」中长按文件夹 → 分享 → LocalAlbum。返回后打开外部库。重启 App 后可在此复查。\n\n%@",
                    [LALibraries sharedFolderReport]];
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"原文件夹访问"
                    message:message preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:alert animated:YES completion:nil];
            }),
            LAMenuAction(@"从「文件」添加文件夹", @"folder", nil,
                         NO, NO, ^{ [weakSelf addExternalFolder]; }),
]];
        UIMenu *dots = m;
        LAAttachSystemMenu(self.sidebarPlusButton, m);
        LAAttachSystemMenu(self.sidebarDotsButton, dots);
        self.sidebarMenusByMode[modeKey] = @[m, dots];
    } else {
        UIMenu *m = [UIMenu menuWithTitle:@"" children:@[
            LAMenuAction(@"新建相册", @"folder.badge.plus", nil,
                         NO, NO, ^{ [weakSelf createAlbumFlow]; }),
            LAMenuAction(@"新建文件夹", @"folder", nil,
                         NO, NO, ^{ [weakSelf createFolderFlow]; })]];
        UIMenu *dots = m;
        LAAttachSystemMenu(self.sidebarPlusButton, m);
        LAAttachSystemMenu(self.sidebarDotsButton, dots);
        self.sidebarMenusByMode[modeKey] = @[m, dots];
    }
}
- (void)dismissExternalPickerWindow {
    if (!self.externalPickerWindow) return;
    self.externalFolderPicker = nil;
    self.externalPickerWindow.hidden = YES;
    self.externalPickerWindow.rootViewController = nil;
    self.externalPickerWindow = nil;
    [self.view.window makeKeyAndVisible];
}
- (void)addExternalFolder {
    // v3.03: SwiftUI .fileImporter([.folder]) route. The UIKit
    // UIDocumentPickerViewController never delivered didPick on
    // device across v2.95-v3.02 (blue Open bounces/spins, system
    // routes to wasCancelled, sources stay 0; UTTypeDirectory
    // has no Open button at all), while the benchmark app picks
    // the same folder fine -- the remaining difference is the
    // presentation route. Keep the fresh-window presentation +
    // strong ref + diagnostics; route the SwiftUI completion
    // into the existing didPick / wasCancelled handlers so
    // addExternalSourceAtURL, reauthorize and diag codes are
    // unchanged.
    [self closeSidebar];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                     (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf || weakSelf.externalPickerWindow) return;
        UIWindowScene *scene = weakSelf.view.window.windowScene;
        if (!scene) return;
        weakSelf.pickingExternalFolder = YES;
        UIViewController *host = [LAFolderPickerFactory
            makeViewControllerWithCompletion:
                ^(NSArray<NSURL *> * _Nullable urls) {
            if (!weakSelf) return;
            if (urls.count) {
                [weakSelf documentPicker:(UIDocumentPickerViewController *)weakSelf.externalFolderPicker
                    didPickDocumentsAtURLs:urls];
            } else {
                [weakSelf documentPickerWasCancelled:(UIDocumentPickerViewController *)weakSelf.externalFolderPicker];
            }
        }];
        UIWindow *win = [[UIWindow alloc] initWithWindowScene:scene];
        win.rootViewController = host;
        win.windowLevel = UIWindowLevelNormal + 1;
        weakSelf.externalFolderPicker = host;
        weakSelf.externalPickerWindow = win;
        [win makeKeyAndVisible];
        [[NSUserDefaults standardUserDefaults]
            setObject:@"picking swiftui fileImporter types=folder"
            forKey:@"la_ext_diag"];
    });
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [[NSUserDefaults standardUserDefaults]
        setObject:@"idle picker已取消(无回调)" forKey:@"la_ext_diag"];
    self.pickingExternalFolder = NO;
    self.pickingExternalFiles = NO;
    self.reauthorizingSourceID = nil;
    [self dismissExternalPickerWindow];
}
// v3.01: singular (deprecated) callback too -- if the system
// routes folder picks here instead of the plural one, forward.
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentAtURL:(NSURL *)url {
    [[NSUserDefaults standardUserDefaults]
        setObject:@"单数回调触发" forKey:@"la_ext_diag"];
    [self documentPicker:controller
        didPickDocumentsAtURLs:url ? @[url] : @[]];
}
- (void)presentationControllerDidDismiss:
    (UIPresentationController *)presentationController {
    if (self.pickingExternalFolder) {
        [[NSUserDefaults standardUserDefaults]
            setObject:@"sheet被下拉关闭(无回调)" forKey:@"la_ext_diag"];
        self.pickingExternalFolder = NO;
        [self dismissExternalPickerWindow];
    }
}

- (void)setSidebarProgress:(CGFloat)progress animated:(BOOL)animated {
    [self setSidebarProgress:progress animated:animated velocity:0];
}
- (void)setSidebarProgress:(CGFloat)progress animated:(BOOL)animated
                  velocity:(CGFloat)velocityX {
    CGFloat prevProgress = _sidebarProgress;
    _sidebarProgress = progress;
    self.dimView.hidden = progress <= 0 && prevProgress <= 0;
    if (!animated) {
        [self applySidebarProgress];
        self.dimView.hidden = progress <= 0;
        return;
    }
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [self applySidebarProgress];
        LAAnimateSpring(0.2, 1.0, 0, ^{
            self.dimView.alpha = progress;
        }, ^(BOOL done) {
            (void)done;
            self.dimView.hidden = progress <= 0;
        });
        return;
    }
    // Kill any in-flight open/close animator first: two property
    // animators on the same transform fight and the older one
    // can win, snapping the panel back open.
    if (self.sidebarAnimator &&
        self.sidebarAnimator.state == UIViewAnimatingStateActive) {
        [self.sidebarAnimator stopAnimation:YES];
        self.sidebarAnimator = nil;
    }
    CGFloat sideW = self.view.bounds.size.width * 0.65;
    CGFloat dir = progress >= prevProgress ? 1 : -1;
    CGFloat springVelocity = velocityX == 0 ? 0.2
        : MIN(MAX(dir * velocityX / MAX(sideW, 1), -3.0), 3.0);
    // Animate transform/dim/bg-scale only. Animating
    // layoutIfNeeded re-laid-out grid+top+bottom+sidebar and
    // redrew the glass panel every frame.
    self.sidebarAnimator = LAAnimateSpring(0.42, 0.86, springVelocity,
        ^{ [self applySidebarProgress]; },
        ^(BOOL done) { (void)done;
                       self.dimView.hidden = self.sidebarProgress <= 0; });
}
// v4.85: sidebar expansion persists across entries/restarts.
// First run: only 系统图库 (syslib) expanded, everything else
// collapsed. New sections/external folders default collapsed.
- (NSArray<NSString *> *)allSidebarSectionKeys {
    NSMutableArray *keys = [NSMutableArray arrayWithArray:@[
        @"syslib", @"syspin", @"sysalbums", @"sysshared",
        @"systypes", @"library", @"pinned", @"local", @"private"]];
    for (NSDictionary *src in [LALibraries externalSources])
        [keys addObject:[@"ext-" stringByAppendingString:src[@"id"]]];
    return keys;
}
- (NSArray<NSString *> *)allExternalFolderKeys {
    NSMutableArray *ext = [NSMutableArray array];
    for (NSDictionary *src in [LALibraries externalSources]) {
        [ext addObject:[self externalCollapseKey:src[@"id"] subpath:@""]];
        NSString *root = [LALibraries externalRootPathForSourceID:src[@"id"]];
        while (root.length > 1 && [root hasSuffix:@"/"])
            root = [root substringToIndex:root.length - 1];
        NSArray *items = [LALibraries cachedItemsForScope:
            @{@"type": @"external", @"sourceId": src[@"id"]}];
        NSMutableSet *subs = [NSMutableSet set];
        for (NSDictionary *item in items) {
            NSString *path = item[@"externalPath"] ?: @"";
            NSString *rel = nil;
            NSString *root2 = [root hasPrefix:@"/private/"]
                ? [root substringFromIndex:8] : root;
            for (NSString *pre in @[[root stringByAppendingString:@"/"],
                    [root2 stringByAppendingString:@"/"]])
                if ([path hasPrefix:pre]) {
                    rel = [path substringFromIndex:pre.length]; break;
                }
            if (!rel) continue;
            NSArray *comps = rel.pathComponents;
            NSMutableString *acc = [NSMutableString string];
            for (NSUInteger i = 0; i + 1 < comps.count; i++) {
                if (i) [acc appendString:@"/"];
                [acc appendString:comps[i]];
                [subs addObject:[acc copy]];
            }
        }
        for (NSString *sub in subs)
            [ext addObject:[self externalCollapseKey:src[@"id"]
                                            subpath:sub]];
    }
    return ext;
}
- (void)saveSidebarExpansionState {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:self.collapsedSections.allObjects
          forKey:@"la_sidebar_collapsed_sections"];
    [d setObject:self.expandedFolders.allObjects
          forKey:@"la_sidebar_expanded_folders"];
}
- (void)loadSidebarExpansionState {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSArray *collapsed = [d arrayForKey:@"la_sidebar_collapsed_sections"];
    if (collapsed) {
        self.collapsedSections = [NSMutableSet setWithArray:collapsed];
    } else {
        // First run (or pre-v4.85): only syslib expanded.
        self.collapsedSections = [NSMutableSet setWithArray:@[
            @"syspin", @"sysalbums", @"sysshared", @"systypes",
            @"library", @"pinned", @"local", @"private"]];
        for (NSDictionary *src in [LALibraries externalSources])
            [self.collapsedSections addObject:
                [@"ext-" stringByAppendingString:src[@"id"]]];
        if (![d objectForKey:@"la_sysfolder_expanded"])
            [d setObject:@[] forKey:@"la_sysfolder_expanded"];
        if (![d objectForKey:@"la_extfolder_collapsed"])
            [d setObject:[self allExternalFolderKeys]
                  forKey:@"la_extfolder_collapsed"];
    }
    self.expandedFolders = [NSMutableSet setWithArray:
        [d arrayForKey:@"la_sidebar_expanded_folders"] ?: @[]];
    [self saveSidebarExpansionState];
    // Baseline known keys so later additions default collapsed
    // without disturbing the state restored above.
    if (![d arrayForKey:@"la_sidebar_known_sections"])
        [d setObject:[self allSidebarSectionKeys]
              forKey:@"la_sidebar_known_sections"];
    if (![d arrayForKey:@"la_sidebar_known_extfolders"])
        [d setObject:[self allExternalFolderKeys]
              forKey:@"la_sidebar_known_extfolders"];
}
// On sidebar entry: keep last state; only brand-new sections /
// external folders (never seen) start collapsed.
- (void)prepareSidebarExpansion {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL changed = NO;
    NSMutableSet *knownSec = [NSMutableSet setWithArray:
        [d arrayForKey:@"la_sidebar_known_sections"] ?: @[]];
    for (NSString *key in [self allSidebarSectionKeys]) {
        if ([knownSec containsObject:key]) continue;
        [knownSec addObject:key];
        if (![key isEqualToString:@"syslib"])
            [self.collapsedSections addObject:key];
        changed = YES;
    }
    [d setObject:knownSec.allObjects
          forKey:@"la_sidebar_known_sections"];
    NSMutableSet *knownExt = [NSMutableSet setWithArray:
        [d arrayForKey:@"la_sidebar_known_extfolders"] ?: @[]];
    NSMutableArray *extCollapsed = [[d arrayForKey:
        @"la_extfolder_collapsed"] mutableCopy]
        ?: [NSMutableArray array];
    for (NSString *key in [self allExternalFolderKeys]) {
        if ([knownExt containsObject:key]) continue;
        [knownExt addObject:key];
        if (![extCollapsed containsObject:key])
            [extCollapsed addObject:key];
        changed = YES;
    }
    [d setObject:knownExt.allObjects
          forKey:@"la_sidebar_known_extfolders"];
    [d setObject:extCollapsed forKey:@"la_extfolder_collapsed"];
    if (changed) {
        [self saveSidebarExpansionState];
        self.sidebarSigByMode = nil;
        self.sidebarCacheByMode = nil;
        self.sidebarLoadedByMode = [@[[NSNull null], [NSNull null],
                                     [NSNull null]] mutableCopy];
    }
}
- (void)openSidebar {
    [self stopZoneScroll]; // v4.51
    [self prepareSidebarExpansion]; // v4.85 keep last state
    self.sidebarOpen = YES;
    [self showCachedSidebarSections];
    [self setSidebarProgress:1 animated:YES];
    [self scheduleSidebarRefresh];
}
- (void)closeSidebar {
    self.sidebarOpen = NO;
    [self setSidebarProgress:0 animated:YES];
}

#pragma mark Sidebar pan

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
       shouldReceiveTouch:(UITouch *)touch {
    if (gesture != self.zoneScrollPress) return YES;
    // v4.51: only inside the two zones, and never on floating
    // controls that happen to sit there (search bar, album
    // pill, ... / arrows, selection bar, sidebar/dim).
    if (![self zoneScrollActiveAtPoint:
            [touch locationInView:self.view]]) return NO;
    NSArray *excluded = @[
        self.searchBarGlass ?: [NSNull null],
        self.albumPill ?: [NSNull null],
        self.moreGlass ?: [NSNull null],
        self.moreButton ?: [NSNull null],
        self.scrollTopGlass ?: [NSNull null],
        self.scrollTopButton ?: [NSNull null],
        self.scrollBottomGlass ?: [NSNull null],
        self.scrollBottomButton ?: [NSNull null],
        self.selectBar ?: [NSNull null],
        self.sidebar ?: [NSNull null],
        self.dimView ?: [NSNull null],
    ];
    for (UIView *v = touch.view; v && v != self.view;
         v = v.superview)
        if ([excluded containsObject:v]) return NO;
    return YES;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)other {
    // v4.52: zone press must recognise alongside the select
    // long-press. Both were 0.225s with simultaneous=NO, so
    // the select recognizer (on the collection, nearer the
    // touch) won the race, its handler yielded inside the
    // zone, and the zone recognizer failed -- nothing ran.
    if ((gesture == self.zoneScrollPress ||
         other == self.zoneScrollPress) &&
        [gesture isKindOfClass:[UILongPressGestureRecognizer class]] &&
        [other isKindOfClass:[UILongPressGestureRecognizer class]])
        return YES;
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
        [self stopZoneScroll]; // v4.51 sidebar pan takes over
        // Re-grab mid-flight: capture the panel's presentation
        // frame and continue from the visible progress, no jump.
        if (self.sidebarAnimator &&
            self.sidebarAnimator.state == UIViewAnimatingStateActive) {
            CALayer *p = self.sidebar.layer.presentationLayer;
            if (p) {
                CGFloat travel = sideW + 8;
                _sidebarProgress = 1.0 + p.transform.m41 / travel;
            }
            LACapturePresentation(self.sidebarAnimator, @[self.sidebar]);
            self.sidebarAnimator = nil;
            [self applySidebarProgress];
        }
        self.panStartProgress = self.sidebarProgress;
        if (self.sidebarProgress <= 0) {
            [self prepareSidebarExpansion]; // v4.85 keep last state
            [self showCachedSidebarSections];
            [self scheduleSidebarRefresh];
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
        [self applySidebarProgress]; // transform only, no layout
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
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
    return [self rowForAlbum:album depth:indent ? 1 : 0];
}
- (NSDictionary *)rowForAlbum:(NSDictionary *)album depth:(NSInteger)depth {
    return @{@"kind": @"album", @"id": album[@"id"] ?: @"",
             @"name": album[@"name"] ?: @"",
             @"private": album[@"private"] ?: @NO,
             @"indent": @(depth > 0), @"indentLevel": @(depth)};
}
// v4.93 nested folders: folder rows carry direct children
// (subfolders first, then albums), expanded folders splice
// their visible descendants in. Depth drives indentation.
- (NSArray<NSDictionary *> *)rowsForAlbums:(NSArray<NSDictionary *> *)albums
                                   folders:(NSArray<NSDictionary *> *)folders {
    NSMutableArray *rows = [NSMutableArray array];
    if (![LAAppSettings sharedSettings].showFolders) {
        for (NSDictionary *album in albums)
            [rows addObject:[self rowForAlbum:album indent:NO]];
        return rows;
    }
    [self appendFolderRows:rows albums:albums folders:folders
                  parentID:@"" depth:0];
    for (NSDictionary *album in albums) {
        NSString *fid = [album[@"folderId"]
            isKindOfClass:[NSString class]] ? album[@"folderId"] : @"";
        BOOL known = NO;
        for (NSDictionary *f in folders)
            if ([f[@"id"] isEqualToString:fid]) known = YES;
        if (!fid.length || !known)
            [rows addObject:[self rowForAlbum:album depth:0]];
    }
    return rows;
}
- (void)appendFolderRows:(NSMutableArray *)rows
                  albums:(NSArray<NSDictionary *> *)albums
                 folders:(NSArray<NSDictionary *> *)folders
                parentID:(NSString *)parentID
                   depth:(NSInteger)depth {
    for (NSDictionary *folder in folders) {
        NSString *pid = [folder[@"parentId"]
            isKindOfClass:[NSString class]] ? folder[@"parentId"] : @"";
        if (![pid isEqualToString:parentID]) continue;
        NSMutableArray *children = [NSMutableArray array];
        [self appendFolderRows:children albums:albums folders:folders
                      parentID:folder[@"id"] ?: @"" depth:depth + 1];
        for (NSDictionary *album in albums)
            if ([album[@"folderId"] isEqualToString:folder[@"id"]])
                [children addObject:[self rowForAlbum:album
                                                depth:depth + 1]];
        [rows addObject:@{@"kind": @"folder",
                          @"id": folder[@"id"] ?: @"",
                          @"name": folder[@"name"] ?: @"",
                          @"private": folder[@"private"] ?: @NO,
                          @"indent": @(depth > 0),
                          @"indentLevel": @(depth),
                          @"children": children}];
        if ([self.expandedFolders containsObject:folder[@"id"]])
            [rows addObjectsFromArray:
                [self visibleChildRows:children]];
    }
}
// Rows actually visible under an expanded folder: direct
// children plus descendants of expanded subfolders.
- (NSArray<NSDictionary *> *)visibleChildRows:
        (NSArray<NSDictionary *> *)children {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *child in children) {
        [out addObject:child];
        if ([child[@"kind"] isEqualToString:@"folder"] &&
            [self.expandedFolders containsObject:child[@"id"]])
            [out addObjectsFromArray:
                [self visibleChildRows:child[@"children"] ?: @[]]];
    }
    return out;
}

// v4.41: external subfolders collapse from their chevron
// (row tap still enters the grid). Collapsed keys persist as
// "sourceId|subpath" (root subpath is ""); default expanded,
// so existing sidebars look unchanged until a chevron is hit.
- (NSString *)externalCollapseKey:(NSString *)sourceID
                          subpath:(NSString *)subpath {
    return [NSString stringWithFormat:@"%@|%@", sourceID, subpath ?: @""];
}
- (NSArray *)buildExternalSections {
    // v2.98 benchmark flow: each source is a sidebar section
    // (e.g. Documents); its immediate subfolders are album rows
    // with media-only counts, tap enters that subfolder grid.
    NSMutableArray *sections = [NSMutableArray array];
    NSSet *collapsedExt = [NSSet setWithArray:
        [[NSUserDefaults standardUserDefaults]
            arrayForKey:@"la_extfolder_collapsed"] ?: @[]];
    for (NSDictionary *src in [LALibraries externalSources]) {
        NSArray *items = [LALibraries cachedItemsForScope:
            @{@"type": @"external", @"sourceId": src[@"id"]}];
        NSString *root = [LALibraries externalRootPathForSourceID:src[@"id"]];
        while (root.length > 1 && [root hasSuffix:@"/"])
            root = [root substringToIndex:root.length - 1];
        // v3.98: every ancestor folder at every nesting depth
        // gets a row (subpath = full relative path, count =
        // recursive media under it), so any level can be
        // tapped into.
        // v3.99: plain prefix strip (both /var spellings) --
        // canonicalizing every item path resolved symlinks
        // per item on the main thread and stalled the sidebar
        // at thousands of items. Canonical stays as fallback.
        NSMutableArray<NSString *> *prefixes = [NSMutableArray array];
        if (root.length) {
            [prefixes addObject:[root stringByAppendingString:@"/"]];
            if ([root hasPrefix:@"/private/"])
                [prefixes addObject:[[root substringFromIndex:8]
                    stringByAppendingString:@"/"]];
            else
                [prefixes addObject:[@"/private" stringByAppendingString:
                    [root stringByAppendingString:@"/"]]];
        }
        NSString *canonRoot = nil;
        NSMutableDictionary<NSString *, NSNumber *> *subCounts =
            [NSMutableDictionary dictionary];
        for (NSDictionary *item in items) {
            NSString *path = item[@"externalPath"] ?: @"";
            NSString *rel = nil;
            for (NSString *prefix in prefixes)
                if ([path hasPrefix:prefix]) {
                    rel = [path substringFromIndex:prefix.length];
                    break;
                }
            if (!rel) {
                if (!canonRoot)
                    canonRoot = [LALibraries canonicalExternalPath:root];
                NSString *canon =
                    [LALibraries canonicalExternalPath:path];
                NSString *prefix =
                    [canonRoot stringByAppendingString:@"/"];
                if (!canonRoot.length || ![canon hasPrefix:prefix])
                    continue;
                rel = [canon substringFromIndex:prefix.length];
            }
            NSArray *comps = rel.pathComponents;
            NSMutableString *acc = [NSMutableString string];
            for (NSUInteger i = 0; i + 1 < comps.count; i++) {
                if (i) [acc appendString:@"/"];
                [acc appendString:comps[i]];
                NSString *key = [acc copy];
                subCounts[key] =
                    @(subCounts[key].unsignedIntegerValue + 1);
            }
        }
        NSMutableArray *rows = [NSMutableArray array];
        // v4.41: which folders have subfolders (parent set),
        // and hide rows under a collapsed ancestor.
        NSMutableSet *hasChild = [NSMutableSet set];
        for (NSString *sub in subCounts.allKeys) {
            NSString *parent = [sub stringByDeletingLastPathComponent];
            [hasChild addObject:parent ?: @""];
        }
        // v3.97: always show the source root row with the total
        // recursive count. It used to be omitted when the root
        // held only subfolders, leaving no row that enters the
        // whole source (subfolder rows alone, count zero when
        // the scan had not reached inside them).
        if (YES) {
            [rows addObject:@{@"kind": @"externalSource", @"id": src[@"id"],
                @"name": src[@"name"], @"symbol": @"folder",
                @"subpath": @"", @"sourceName": src[@"name"],
                @"hasChildren": @([hasChild containsObject:@""]),
                @"collapsed": @([collapsedExt containsObject:
                    [self externalCollapseKey:src[@"id"] subpath:@""]]),
                @"count": @(items.count)}];
        }
        for (NSString *sub in [subCounts.allKeys
                 sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
            // Hidden while any ancestor (root included) is
            // collapsed; the collapsed row itself stays.
            BOOL hiddenByAncestor = [collapsedExt containsObject:
                [self externalCollapseKey:src[@"id"] subpath:@""]];
            NSString *ancestor = sub;
            while (!hiddenByAncestor &&
                   [ancestor stringByDeletingLastPathComponent].length) {
                ancestor = [ancestor stringByDeletingLastPathComponent];
                hiddenByAncestor = [collapsedExt containsObject:
                    [self externalCollapseKey:src[@"id"]
                                      subpath:ancestor]];
            }
            if (hiddenByAncestor) continue;
            NSUInteger depth = sub.pathComponents.count;
            [rows addObject:@{@"kind": @"externalSource", @"id": src[@"id"],
                @"name": sub.lastPathComponent, @"symbol": @"folder",
                @"subpath": sub, @"indentLevel": @(depth - 1),
                @"hasChildren": @([hasChild containsObject:sub]),
                @"collapsed": @([collapsedExt containsObject:
                    [self externalCollapseKey:src[@"id"] subpath:sub]]),
                @"sourceName": src[@"name"], @"count": subCounts[sub]}];
        }
        // v3.91: 已隐藏 recovery row per source, only while
        // something from it is hidden.
        NSUInteger hiddenN =
            [LALibraries externalHiddenCountForSourceID:src[@"id"]];
        if (hiddenN > 0) {
            [rows addObject:@{@"kind": @"externalSource", @"id": src[@"id"],
                @"name": @"已隐藏", @"symbol": @"eye.slash", @"subpath": @"",
                @"hiddenOnly": @YES,
                @"sourceName": src[@"name"], @"count": @(hiddenN)}];
        }
        [sections addObject:@{@"title": src[@"name"],
            @"key": [@"ext-" stringByAppendingString:src[@"id"]],
            @"sourceId": src[@"id"], @"sourceName": src[@"name"],
            @"rows": rows}];
    }
    return sections;
}
- (void)applyExternalSections {
    NSArray *sections = [self buildExternalSections];
    self.externalEmptyCached = sections.count == 0;
    [self applySidebarSections:sections];
    [self.view setNeedsLayout];
}
// v4.41: chevron tap toggles one external folder, animated
// with the same incremental insert/delete as local/system
// folders (v3.78). Row identity = source|subpath|hiddenOnly.
- (void)toggleExternalFolderCollapsed:(NSDictionary *)row {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSMutableArray *arr = [[d arrayForKey:@"la_extfolder_collapsed"]
        mutableCopy] ?: [NSMutableArray array];
    NSString *key = [self externalCollapseKey:row[@"id"]
                                      subpath:row[@"subpath"]];
    BOOL collapsing = ![arr containsObject:key];
    if (collapsing) [arr addObject:key]; else [arr removeObject:key];
    [d setObject:arr forKey:@"la_extfolder_collapsed"];

    UITableView *table = self.sidebarTables[2];
    NSArray *oldSections = [self sectionsForTable:table];
    NSArray *newSections = [self buildExternalSections];
    self.externalEmptyCached = newSections.count == 0;
    NSInteger secIdx = -1;
    for (NSInteger i = 0; i < (NSInteger)oldSections.count; i++)
        if ([oldSections[i][@"sourceId"] isEqualToString:row[@"id"]])
            secIdx = i;
    BOOL canAnimate = self.libraryMode == 2 && secIdx >= 0 &&
        secIdx < (NSInteger)newSections.count &&
        ![self.collapsedSections containsObject:
            oldSections[secIdx][@"key"]];
    if (!canAnimate) { [self applyExternalSections]; return; }
    NSArray *oldRows = oldSections[secIdx][@"rows"];
    NSArray *newRows = newSections[secIdx][@"rows"];
    NSMutableSet *oldIDs = [NSMutableSet set], *newIDs = [NSMutableSet set];
    for (NSDictionary *r in oldRows)
        [oldIDs addObject:[NSString stringWithFormat:@"%@|%@|%d",
            r[@"id"], r[@"subpath"] ?: @"", [r[@"hiddenOnly"] boolValue]]];
    for (NSDictionary *r in newRows)
        [newIDs addObject:[NSString stringWithFormat:@"%@|%@|%d",
            r[@"id"], r[@"subpath"] ?: @"", [r[@"hiddenOnly"] boolValue]]];
    NSMutableArray *deletes = [NSMutableArray array];
    NSMutableArray *inserts = [NSMutableArray array];
    for (NSUInteger i = 0; i < oldRows.count; i++) {
        NSDictionary *r = oldRows[i];
        NSString *rid = [NSString stringWithFormat:@"%@|%@|%d",
            r[@"id"], r[@"subpath"] ?: @"", [r[@"hiddenOnly"] boolValue]];
        if (![newIDs containsObject:rid])
            [deletes addObject:[NSIndexPath indexPathForRow:i
                                                  inSection:secIdx]];
    }
    for (NSUInteger i = 0; i < newRows.count; i++) {
        NSDictionary *r = newRows[i];
        NSString *rid = [NSString stringWithFormat:@"%@|%@|%d",
            r[@"id"], r[@"subpath"] ?: @"", [r[@"hiddenOnly"] boolValue]];
        if (![oldIDs containsObject:rid])
            [inserts addObject:[NSIndexPath indexPathForRow:i
                                                  inSection:secIdx]];
    }
    // Rotate the tapped chevron immediately.
    for (NSUInteger i = 0; i < oldRows.count; i++) {
        NSDictionary *r = oldRows[i];
        if ([r[@"id"] isEqualToString:row[@"id"]] &&
            [(r[@"subpath"] ?: @"") isEqualToString:(row[@"subpath"] ?: @"")] &&
            ![r[@"hiddenOnly"] boolValue]) {
            LASidebarCell *cell = (LASidebarCell *)[table
                cellForRowAtIndexPath:
                    [NSIndexPath indexPathForRow:i inSection:secIdx]];
            if ([cell isKindOfClass:[LASidebarCell class]])
                LAAnimateSpring(0.32, 0.9, 0, ^{
                    cell.chevView.transform = collapsing
                        ? CGAffineTransformIdentity
                        : CGAffineTransformMakeRotation(M_PI_2);
                }, nil);
            break;
        }
    }
    if (!self.sidebarCacheByMode) [self showCachedSidebarSections];
    self.sidebarCacheByMode[2] = newSections;
    self.sidebarLoadedByMode[2] = newSections;
    self.sidebarSections = newSections;
    self.sidebarSigByMode[2] =
        [self sidebarSignatureForSections:newSections];
    if (!deletes.count && !inserts.count) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL rapid = (now - self.lastCollapseToggle) < 0.38;
    self.lastCollapseToggle = now;
    void (^apply)(void) = ^{
        [table beginUpdates];
        if (deletes.count)
            [table deleteRowsAtIndexPaths:deletes
                withRowAnimation:UITableViewRowAnimationAutomatic];
        if (inserts.count)
            [table insertRowsAtIndexPaths:inserts
                withRowAnimation:UITableViewRowAnimationAutomatic];
        [table endUpdates];
    };
    if (rapid || UIAccessibilityIsReduceMotionEnabled())
        [UIView performWithoutAnimation:apply];
    else
        apply();
}

// v2.98 benchmark external-source menu: 信息/重命名/刷新/移除文件夹.
// (No 连接服务器/Dropbox -- user explicitly excluded those.)
- (NSArray<UIMenuElement *> *)externalSourceMenuItems:(NSString *)sourceID
                                                 name:(NSString *)name {
    __weak typeof(self) weakSelf = self;
    UIAction *info = [UIAction actionWithTitle:@"信息"
        image:[UIImage systemImageNamed:@"info.circle"] identifier:nil
        handler:^(UIAction *a) {
            NSUInteger n = [LALibraries cachedItemsForScope:
                @{@"type": @"external", @"sourceId": sourceID}].count;
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:name
                message:[NSString stringWithFormat:@"%lu 项图片/视频\n诊断：%@",
                         (unsigned long)n,
                         [LALibraries externalScanDiagnosticForSourceID:sourceID]]
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleDefault handler:nil]];
            [[weakSelf topPresenter] presentViewController:alert
                animated:YES completion:nil];
        }];
    UIAction *rename = [UIAction actionWithTitle:@"重命名"
        image:[UIImage systemImageNamed:@"pencil"] identifier:nil
        handler:^(UIAction *a) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"重命名" message:nil
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                tf.text = name;
            }];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"保存"
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *act) {
                    NSString *newName = alert.textFields.firstObject.text;
                    if (newName.length) {
                        [LALibraries renameExternalSourceID:sourceID
                                                      name:newName];
                        [weakSelf rebuildSidebar];
                    }
                }]];
            [[weakSelf topPresenter] presentViewController:alert
                animated:YES completion:nil];
        }];
    UIAction *refresh = [UIAction actionWithTitle:@"刷新"
        image:[UIImage systemImageNamed:@"arrow.clockwise"] identifier:nil
        handler:^(UIAction *a) {
            [LALibraries invalidateExternalSourceID:sourceID];
            [LALibraries refreshItemsForScope:
                @{@"type": @"external", @"sourceId": sourceID}
                completion:^(NSArray *items) {
                    (void)items;
                    [weakSelf rebuildSidebar];
                    LAShowToast(weakSelf.view, @"已刷新");
                }];
            [weakSelf rebuildSidebar];
        }];
    UIAction *remove = [UIAction actionWithTitle:@"移除文件夹"
        image:[UIImage systemImageNamed:@"trash"] identifier:nil
        handler:^(UIAction *a) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:[NSString stringWithFormat:
                    @"要将 %@ 从侧边栏中移除吗？", name]
                message:nil preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"移除"
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *act) {
                    [LALibraries removeExternalSourceID:sourceID];
                    if ([weakSelf.scope[@"sourceId"] isEqualToString:sourceID])
                        [weakSelf switchToScope:@{@"type": @"all"}];
                    [weakSelf rebuildSidebar];
                    [weakSelf.view setNeedsLayout];
                }]];
            [[weakSelf topPresenter] presentViewController:alert
                animated:YES completion:nil];
        }];
    remove.attributes = UIMenuElementAttributesDestructive;
    UIAction *reauth = [UIAction actionWithTitle:@"重新授权文件夹"
        image:[UIImage systemImageNamed:@"key"] identifier:nil
        handler:^(UIAction *a) {
            weakSelf.reauthorizingSourceID = sourceID;
            [weakSelf addExternalFolder];
        }];
    return @[info, rename, refresh, reauth, remove];
}
- (void)rebuildSidebar {
    if (self.libraryMode == 1) {
        if ([LALibraries systemAuthorized]) {
            [self applySidebarSections:[LALibraries cachedSystemSections]];
            __weak typeof(self) weakSelf = self;
            [LALibraries refreshSystemSections:^(NSArray *sections) {
                if (weakSelf.libraryMode != 1) return;
                [weakSelf applySidebarSections:sections];
            }];
        } else {
            [self applySidebarSections:@[@{
                @"title": @"系统图库", @"key": @"syslib", @"rows": @[
                    @{@"kind": @"systemAuth",
                      @"name": @"授权访问系统相册",
                      @"symbol": @"photo.on.rectangle"}]}]];
        }
        return;
    }
    if (self.libraryMode == 2) {
        [self applyExternalSections];
        // Background count refresh, coalesced in LALibraries.
        // Completion updates sections in place (signature-gated)
        // and must NOT call rebuildSidebar: that re-started a
        // refresh per source -> infinite scan/reload loop, the
        // main three-library switching stall (v2.26).
        __weak typeof(self) weakSelf = self;
        for (NSDictionary *src in [LALibraries externalSources]) {
            [LALibraries refreshItemsForScope:
                @{@"type": @"external", @"sourceId": src[@"id"]}
                completion:^(NSArray *items) {
                    (void)items;
                    if (weakSelf.libraryMode == 2)
                        [weakSelf applyExternalSections];
                }];
        }
        return;
    }
    LAStore *store = [LAStore sharedStore];
    NSMutableArray *sections = [NSMutableArray array];
    LAAppSettings *settings = [LAAppSettings sharedSettings];
    NSMutableArray *libraryRows = [NSMutableArray arrayWithArray:@[
        @{@"kind": @"scope", @"scopeType": @"all", @"name": @"所有照片",
          @"symbol": @"photo.on.rectangle"},
        // v4.42: 未分类 back in the sidebar under 所有照片
        // (user request; scope/count/title already existed).
        @{@"kind": @"scope", @"scopeType": @"uncategorized",
          @"name": @"未分类", @"symbol": @"rectangle.stack.badge.minus"},
    ]];
    if (settings.showTrash) {
        // Settings 资料库·显示最近删除 off hides the entry only;
        // trashed data is retained.
        [libraryRows addObject:@{@"kind": @"scope", @"scopeType": @"trash",
                                 @"name": @"最近删除", @"symbol": @"trash"}];
    }
    // v3.91: 已隐藏 recovery row, only while something is
    // hidden (private hidden counts only in its unlocked space).
    if ([store countForHiddenUnlockMode:self.unlockMode] > 0) {
        [libraryRows addObject:@{@"kind": @"scope", @"scopeType": @"hidden",
                                 @"name": @"已隐藏", @"symbol": @"eye.slash"}];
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
    [self applySidebarSections:sections];
}

- (NSArray *)sectionsForTable:(UITableView *)tableView {
    NSInteger mode = tableView.tag - 700;
    if (mode < 0 || mode > 2) return self.sidebarSections ?: @[];
    id cached = self.sidebarCacheByMode[mode];
    return [cached isKindOfClass:[NSArray class]] ? cached : @[];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self sectionsForTable:tableView].count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSDictionary *sec = [self sectionsForTable:tableView][section];
    if ([self.collapsedSections containsObject:sec[@"key"]]) return 0;
    return [sec[@"rows"] count];
}
- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 50; // v2.89
}
- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    return 0; // v2.89 no extra group gap
}
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    NSDictionary *sec = [self sectionsForTable:tableView][section];
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [UIColor clearColor];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(24, 9, 160, 32)]; // v3.42 x32 in panel
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]; // v2.89
    title.adjustsFontForContentSizeCategory = YES;
    title.textColor = LADynamicColor([UIColor blackColor],
                                     [UIColor whiteColor]); // v3.44; v4.62 dark=white
    LASidebarSetText(title, sec[@"title"]); // font/color now set
    [header addSubview:title];

    CGFloat w = tableView.bounds.size.width;
    BOOL collapsed = [self.collapsedSections containsObject:sec[@"key"]];
    // v3.64: whole header row toggles collapse. Added first so
    // …/lock/chevron stay on top and intercept their own taps;
    // the old w-95 width left a dead strip left of the chevron
    // on groups without a … button.
    UIButton *rowTap = [[UIButton alloc] initWithFrame:
        CGRectMake(0, 0, w, 50)];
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
    chev.frame = CGRectMake(w - 54, 3, 44, 44);
    [chev addTarget:self action:@selector(sectionCollapseTapped:)
   forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:chev];

    // v3.41: section … only where benchmark shows it -- system
    // mode: 系统图库/相册 groups only; local/private and external
    // source groups keep theirs.
    NSInteger tableMode = tableView.tag - 700;
    NSString *secKey = sec[@"key"];
    BOOL showDots = tableMode == 0 ||
        (tableMode == 1 && ([secKey isEqualToString:@"syslib"] ||
                            [secKey isEqualToString:@"sysalbums"])) ||
        (tableMode == 2 && sec[@"sourceId"] != nil);
    // v3.42 benchmark dots: bare black outline circle, no glass fill.
    (void)showDots;
    // Menu button sits in the header itself, NOT inside the
    // glass contentView: the system menu morphs from the button
    // and the glass container's clipping/transform stretched it
    // into a square overflowing card (v2.1 recording).
    UIButton *dots = LAIconButtonSized(@"ellipsis", [UIColor labelColor], 10);
    LAIconButtonSetLabel(dots, @"分区菜单");
    // Frame == the 22pt glass circle (hit area via hitSlop):
    // a 44pt transparent frame made the system menu morph from
    // an oversized square and left a square ring (v2.2).
    dots.frame = CGRectMake(w - 67, 15, 19, 19);
    // v3.56: border ring needs explicit radius -- without it the
    // layer border is a square (clear mode showed square ring;
    // regular mode's system menu button config masked it).
    dots.layer.cornerRadius = 9.5;
    dots.layer.cornerCurve = kCACornerCurveContinuous;
    dots.clipsToBounds = YES;
    dots.layer.borderWidth = 1.2;
    // v4.62: registered dynamic border -- a bare dynamic
    // colour's CGColor is a snapshot; LAFeedbackButton's trait
    // hook re-resolves it so live headers flip immediately.
    LASetDynamicBorderColor(dots, LADynamicColor(
        [UIColor colorWithWhite:0 alpha:0.85],
        [UIColor colorWithWhite:1 alpha:0.85]));
    ((LAFeedbackButton *)dots).hitSlop = 12;
    dots.tag = 2000 + section;
    dots.hidden = !showDots;
    [header addSubview:dots];
    if (showDots) [self attachSectionMenu:dots section:sec mode:tableMode];

    if ([sec[@"key"] isEqualToString:@"private"]) {
        BOOL locked = self.unlockMode == LAUnlockLocked;
        UIButton *lock = LAIconButtonSized(locked ? @"lock.fill" : @"lock.open.fill",
                                      [UIColor systemRedColor], 15);
        LAIconButtonSetLabel(lock, locked ? @"解锁私密相册" : @"锁定私密相册");
        lock.frame = CGRectMake(w - 140, 3, 44, 44);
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
    [self saveSidebarExpansionState]; // v4.85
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
- (void)attachSectionMenu:(UIButton *)dots section:(NSDictionary *)sec
                     mode:(NSInteger)mode {
    NSString *key = sec[@"key"];
    if (mode == 2) {
        if (!sec[@"sourceId"]) { dots.hidden = YES; return; }
        LAAttachSystemMenu(dots, [UIMenu menuWithTitle:@""
            children:[self externalSourceMenuItems:sec[@"sourceId"]
                                              name:sec[@"sourceName"]]]);
        return;
    }
    if (mode == 1) {
        __weak typeof(self) weakSelf = self;
        if (![key isEqualToString:@"sysalbums"]) {
            LAAttachSystemMenu(dots, [UIMenu menuWithTitle:@"" children:@[
                LAMenuAction(@"新建相册", @"folder.badge.plus", nil, NO, NO, ^{
                    [weakSelf createSystemAlbumFlow];
                })]]);
            return;
        }
        // v3.67 相册 group: create album/folder + sort by name or
        // creation date. First select new-to-old, re-tap toggles.
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSString *sort = [d stringForKey:@"la_sysalbum_sort"];
        BOOL asc = [d boolForKey:@"la_sysalbum_sort_asc"];
        void (^pickSort)(NSString *) = ^(NSString *which) {
            NSUserDefaults *dd = [NSUserDefaults standardUserDefaults];
            if ([[dd stringForKey:@"la_sysalbum_sort"] isEqualToString:which]) {
                [dd setBool:![dd boolForKey:@"la_sysalbum_sort_asc"]
                     forKey:@"la_sysalbum_sort_asc"];
            } else {
                [dd setObject:which forKey:@"la_sysalbum_sort"];
                [dd setBool:NO forKey:@"la_sysalbum_sort_asc"]; // new->old
            }
            [LALibraries invalidateSystemCaches];
            [weakSelf rebuildSidebar];
        };
        BOOL nameOn = [sort isEqualToString:@"name"];
        BOOL dateOn = [sort isEqualToString:@"date"];
        LAAttachSystemMenu(dots, [UIMenu menuWithTitle:@"" children:@[
            LAMenuAction(@"新建相册", @"folder.badge.plus", nil, NO, NO, ^{
                [weakSelf createSystemAlbumFlow];
            }),
            LAMenuAction(@"新建文件夹", @"folder", nil, NO, NO, ^{
                [weakSelf createSystemFolderFlow];
            }),
            LAMenuAction(@"按文件夹名排序", @"textformat",
                nameOn ? (asc ? @"旧到新" : @"新到旧") : nil,
                nameOn, NO, ^{ pickSort(@"name"); }),
            LAMenuAction(@"按创建日期排序", @"calendar",
                dateOn ? (asc ? @"旧到新" : @"新到旧") : nil,
                dateOn, NO, ^{ pickSort(@"date"); }),
        ]]);
        return;
    }
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
    if ([key isEqualToString:@"private"]) {
        BOOL locked = self.unlockMode == LAUnlockLocked;
        [items addObject:LAMenuAction(
            locked ? @"解锁私密相册" : @"锁定私密相册",
            locked ? @"lock.open.fill" : @"lock.fill", nil, NO, NO,
            ^{ [weakSelf lockButtonTapped]; })];
        [items addObject:LAMenuAction(@"新建私密相册",
            @"lock.rectangle.stack", nil, NO, NO,
            ^{ [weakSelf createPrivateAlbumFlow]; })];
        if (!locked)
            [items addObject:LAMenuAction(@"新建私密文件夹", @"folder",
                nil, NO, NO, ^{ [weakSelf createPrivateFolderFlow]; })];
    } else {
        [items addObject:LAMenuAction(@"新建相册", @"folder.badge.plus",
            nil, NO, NO, ^{ [weakSelf createAlbumFlow]; })];
        [items addObject:LAMenuAction(@"新建文件夹", @"folder",
            nil, NO, NO, ^{ [weakSelf createFolderFlow]; })];
    }
    LAAttachSystemMenu(dots, [UIMenu menuWithTitle:@"" children:items]);
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    LASidebarCell *cell = [tableView dequeueReusableCellWithIdentifier:@"side"
                                                          forIndexPath:indexPath];
    NSDictionary *row = [self sectionsForTable:tableView][indexPath.section][@"rows"][indexPath.row];
    LAStore *store = [LAStore sharedStore];
    NSString *kind = row[@"kind"];
    cell.indentRow = [row[@"indent"] boolValue];
    cell.indentLevel = [row[@"indentLevel"] integerValue];
    cell.rowSelected = NO;
    cell.chevView.hidden = YES;
    cell.chevView.transform = CGAffineTransformIdentity;
    cell.chevButton.hidden = YES;
    cell.onChevTap = nil;
    cell.countLabel.hidden = NO;
    cell.iconView.backgroundColor = [UIColor clearColor];
    LASidebarSetText(cell.nameLabel, row[@"name"]);
    cell.nameLabel.numberOfLines =
        [LAAppSettings sharedSettings].sidebarNameLines;

    if ([kind isEqualToString:@"systemScope"] ||
        [kind isEqualToString:@"externalSource"] ||
        [kind isEqualToString:@"systemAuth"]) {
        cell.iconView.image = LASymbolImage(row[@"symbol"], 15);
        cell.iconView.tintColor = [UIColor systemBlueColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        // v3.79 album cover (fig2): newest/chosen asset thumb
        // replaces the symbol icon on album rows.
        NSString *coverID = row[@"coverAssetID"];
        if (coverID.length) {
            NSString *key = [@"syscover|" stringByAppendingString:coverID];
            UIImage *thumb = [[RootViewController resizedThumbCache]
                objectForKey:key];
            if (thumb) {
                cell.iconView.image = thumb;
                cell.iconView.contentMode =
                    UIViewContentModeScaleAspectFill;
            } else if (![self.coverLoadInFlight containsObject:key]) {
                [self.coverLoadInFlight addObject:key];
                __weak typeof(self) weakSelf = self;
                NSIndexPath *path = indexPath;
                dispatch_async(dispatch_get_global_queue(
                    QOS_CLASS_USER_INITIATED, 0), ^{
                    PHAsset *asset = [PHAsset
                        fetchAssetsWithLocalIdentifiers:@[coverID]
                        options:nil].firstObject;
                    if (!asset) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [weakSelf.coverLoadInFlight
                                removeObject:key];
                        });
                        return;
                    }
                    PHImageRequestOptions *o =
                        [[PHImageRequestOptions alloc] init];
                    o.networkAccessAllowed = NO;
                    o.deliveryMode =
                        PHImageRequestOptionsDeliveryModeHighQualityFormat;
                    o.synchronous = YES;
                    [[PHImageManager defaultManager]
                        requestImageForAsset:asset
                        targetSize:CGSizeMake(84, 84)
                        contentMode:PHImageContentModeAspectFill
                        options:o
                        resultHandler:^(UIImage *img,
                                        NSDictionary *info) {
                            if (img)
                                [[RootViewController
                                    resizedThumbCache]
                                    setObject:img forKey:key];
                        }];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakSelf.coverLoadInFlight removeObject:key];
                        UITableView *t = weakSelf.libraryMode == 1
                            ? weakSelf.sidebarTable : nil;
                        if (t && [t cellForRowAtIndexPath:path])
                            [t reloadRowsAtIndexPaths:@[path]
                                withRowAnimation:
                                    UITableViewRowAnimationNone];
                    });
                });
            }
        }
        if ([kind isEqualToString:@"systemAuth"]) {
            cell.countLabel.hidden = YES;
        } else {
            LASidebarSetText(cell.countLabel,
                LAFormatCount([row[@"count"] unsignedIntegerValue]));
        }
        if ([kind isEqualToString:@"systemScope"]) {
            NSDictionary *sc = row[@"scope"];
            cell.rowSelected =
                [self.scope[@"type"] isEqualToString:@"system"] &&
                ((sc[@"collectionID"] &&
                  [self.scope[@"collectionID"] isEqualToString:sc[@"collectionID"]]) ||
                 (sc[@"smart"] &&
                  [self.scope[@"smart"] isEqualToString:sc[@"smart"]]));
        } else if ([kind isEqualToString:@"externalSource"]) {
            cell.rowSelected =
                [self.scope[@"type"] isEqualToString:@"external"] &&
                [self.scope[@"sourceId"] isEqualToString:row[@"id"]] &&
                [(self.scope[@"subpath"] ?: @"") isEqualToString:(row[@"subpath"] ?: @"")] &&
                [self.scope[@"hiddenOnly"] boolValue] ==
                    [row[@"hiddenOnly"] boolValue];
            // v4.41: folders with subfolders get a collapse
            // chevron (tap chevron = 收起/展开, tap row = 进入).
            if ([row[@"hasChildren"] boolValue] &&
                ![row[@"hiddenOnly"] boolValue]) {
                BOOL collapsed = [row[@"collapsed"] boolValue];
                cell.chevView.hidden = NO;
                cell.chevView.image = LASymbolImage(@"chevron.right", 11);
                cell.chevView.transform = collapsed
                    ? CGAffineTransformIdentity
                    : CGAffineTransformMakeRotation(M_PI_2);
                cell.chevButton.hidden = NO;
                cell.chevButton.accessibilityLabel =
                    collapsed ? @"展开子文件夹" : @"收起子文件夹";
                __weak typeof(self) weakSelf = self;
                NSDictionary *tapRow = row;
                cell.onChevTap = ^{
                    [weakSelf toggleExternalFolderCollapsed:tapRow];
                };
            }
        }
    } else if ([kind isEqualToString:@"scope"]) {
        cell.iconView.image = LASymbolImage(row[@"symbol"], 15);
        cell.iconView.tintColor = [UIColor systemBlueColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        NSUInteger n = [row[@"scopeType"] isEqualToString:@"hidden"]
            ? [store countForHiddenUnlockMode:self.unlockMode]
            : [store countForScopeType:row[@"scopeType"]];
        LASidebarSetText(cell.countLabel, LAFormatCount(n));
        cell.rowSelected = [self.scope[@"type"] isEqualToString:row[@"scopeType"]];
    } else if ([kind isEqualToString:@"lockedPrivate"]) {
        cell.iconView.image = LASymbolImage(@"lock.fill", 13);
        cell.iconView.tintColor = [UIColor systemRedColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        cell.countLabel.hidden = YES;
    } else if ([kind isEqualToString:@"folder"] ||
               [kind isEqualToString:@"systemFolder"]) {
        BOOL expanded = [kind isEqualToString:@"systemFolder"]
            ? [[[NSUserDefaults standardUserDefaults]
                arrayForKey:@"la_sysfolder_expanded"] containsObject:row[@"id"]]
            : [self.expandedFolders containsObject:row[@"id"]];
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
        LASidebarSetText(cell.countLabel, LAFormatCount([store countForAlbumID:row[@"id"]]));
        NSDictionary *cover = [store coverItemForAlbumID:row[@"id"]];
        // Cache-hit only on the cell path: a miss used to sync-
        // read + decode the cover file on the main thread for
        // every album row during sidebar reload (switch hitch).
        UIImage *thumb = cover ? [self peekResizedThumbForItem:cover
                                                          size:64] : nil;
        if (cover && !thumb &&
            ![self.coverLoadInFlight containsObject:cover[@"id"]]) {
            [self.coverLoadInFlight addObject:cover[@"id"]];
            __weak typeof(self) weakSelf = self;
            NSIndexPath *path = indexPath;
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_USER_INITIATED, 0), ^{
                [weakSelf cachedResizedThumbForItem:cover size:64];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf.coverLoadInFlight removeObject:cover[@"id"]];
                    if (weakSelf.libraryMode == 0 &&
                        [weakSelf.sidebarTable cellForRowAtIndexPath:path])
                        [weakSelf.sidebarTable
                            reloadRowsAtIndexPaths:@[path]
                                  withRowAnimation:UITableViewRowAnimationNone];
                });
            });
        }
        if (thumb) {
            cell.iconView.image = thumb;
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
    NSDictionary *row = [self sectionsForTable:tableView][indexPath.section][@"rows"][indexPath.row];
    NSString *kind = row[@"kind"];
    if ([kind isEqualToString:@"systemScope"]) {
        [self switchToScope:row[@"scope"]];
        [self closeSidebar];
    } else if ([kind isEqualToString:@"externalSource"]) {
        NSMutableDictionary *scope = [@{@"type": @"external",
                               @"sourceId": row[@"id"],
                               @"subpath": row[@"subpath"] ?: @"",
                               @"title": row[@"name"],
                               @"symbol": row[@"symbol"] ?: @"folder"}
                               mutableCopy];
        if ([row[@"hiddenOnly"] boolValue]) scope[@"hiddenOnly"] = @YES;
        [self switchToScope:scope];
        [self closeSidebar];
    } else if ([kind isEqualToString:@"systemAuth"]) {
        __weak typeof(self) weakSelf = self;
        [LALibraries requestSystemAuthorization:^(BOOL granted) {
            (void)granted;
            [weakSelf rebuildSidebar];
        }];
    } else if ([kind isEqualToString:@"scope"]) {
        NSMutableDictionary *scope =
            [@{@"type": row[@"scopeType"]} mutableCopy];
        if ([row[@"scopeType"] isEqualToString:@"hidden"])
            scope[@"unlockMode"] = @(self.unlockMode);
        [self switchToScope:scope];
        [self closeSidebar];
    } else if ([kind isEqualToString:@"album"]) {
        [[LAStore sharedStore] touchAlbumID:row[@"id"]];
        [self switchToScope:@{@"type": @"album", @"albumId": row[@"id"]}];
        [self closeSidebar];
    } else if ([kind isEqualToString:@"systemFolder"] ||
               [kind isEqualToString:@"folder"]) {
        // v3.78: folder expand/collapse uses the same incremental
        // insert/delete row animation as group collapse; the old
        // full reload had no animation at all.
        BOOL system = [kind isEqualToString:@"systemFolder"];
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSMutableArray *exp = system
            ? ([[d arrayForKey:@"la_sysfolder_expanded"] mutableCopy]
               ?: [NSMutableArray array]) : nil;
        BOOL expanding = system ? ![exp containsObject:row[@"id"]]
            : ![self.expandedFolders containsObject:row[@"id"]];
        if (system) {
            if (expanding) [exp addObject:row[@"id"]];
            else [exp removeObject:row[@"id"]];
            [d setObject:exp forKey:@"la_sysfolder_expanded"];
        } else {
            if (expanding) [self.expandedFolders addObject:row[@"id"]];
            else [self.expandedFolders removeObject:row[@"id"]];
            [self saveSidebarExpansionState]; // v4.85
        }
        LASidebarCell *cell = (LASidebarCell *)
            [tableView cellForRowAtIndexPath:indexPath];
        if ([cell isKindOfClass:[LASidebarCell class]])
            LAAnimateSpring(0.32, 0.9, 0, ^{
                cell.chevView.transform = expanding
                    ? CGAffineTransformMakeRotation(M_PI_2)
                    : CGAffineTransformIdentity;
            }, nil);
        // Splice child rows into the cached sections so the table
        // counts match the insert/delete below.
        NSInteger mode = tableView.tag - 700;
        if (mode < 0 || mode > 2) mode = self.libraryMode;
        NSMutableArray *sections =
            [[self sectionsForTable:tableView] mutableCopy];
        if (indexPath.section >= (NSInteger)sections.count) return;
        NSMutableDictionary *sec =
            [sections[indexPath.section] mutableCopy];
        NSMutableArray *rows = [sec[@"rows"] mutableCopy];
        NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
        if (expanding) {
            NSArray *children = [row[@"children"]
                isKindOfClass:[NSArray class]] ? row[@"children"] : @[];
            if (!system)
                children = [self visibleChildRows:children];
            NSUInteger at = indexPath.row + 1;
            for (NSDictionary *child in children) {
                [rows insertObject:child atIndex:at];
                [paths addObject:[NSIndexPath indexPathForRow:at
                    inSection:indexPath.section]];
                at++;
            }
        } else {
            NSUInteger at = indexPath.row + 1;
            NSInteger parentDepth =
                [row[@"indentLevel"] integerValue];
            while (at < rows.count &&
                   ([rows[at][@"indentLevel"] integerValue] >
                        parentDepth ||
                    (system && [rows[at][@"indent"] boolValue]))) {
                [paths addObject:[NSIndexPath indexPathForRow:at
                    inSection:indexPath.section]];
                at++;
            }
            if (paths.count)
                [rows removeObjectsInRange:
                    NSMakeRange(indexPath.row + 1, paths.count)];
        }
        sec[@"rows"] = rows;
        sections[indexPath.section] = sec;
        if (!self.sidebarCacheByMode) [self showCachedSidebarSections];
        self.sidebarCacheByMode[mode] = sections;
        self.sidebarLoadedByMode[mode] = sections;
        if (mode == self.libraryMode) self.sidebarSections = sections;
        // Pre-set the signature so the next background refresh
        // (same rows) does not reloadData over the animation.
        self.sidebarSigByMode[mode] =
            [self sidebarSignatureForSections:sections];
        if (!paths.count) return;
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        BOOL rapid = (now - self.lastCollapseToggle) < 0.38;
        self.lastCollapseToggle = now;
        void (^apply)(void) = ^{
            [tableView beginUpdates];
            if (expanding)
                [tableView insertRowsAtIndexPaths:paths
                    withRowAnimation:UITableViewRowAnimationAutomatic];
            else
                [tableView deleteRowsAtIndexPaths:paths
                    withRowAnimation:UITableViewRowAnimationAutomatic];
            [tableView endUpdates];
        };
        if (rapid || UIAccessibilityIsReduceMotionEnabled())
            [UIView performWithoutAnimation:apply];
        else
            apply();
    } else if ([kind isEqualToString:@"lockedPrivate"]) {
        __weak typeof(self) weakSelf = self;
        [self unlockWithCompletion:^(LAUnlockMode mode) {
            if (mode != LAUnlockLocked) {
                [weakSelf rebuildSidebar];
                [weakSelf.view setNeedsLayout];
            }
        }];
    }
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    NSDictionary *row = [self sectionsForTable:tableView][indexPath.section][@"rows"][indexPath.row];
    NSString *kind = row[@"kind"];
    if ([kind isEqualToString:@"externalSource"]) {
        __weak typeof(self) weakSelf = self;
        NSString *srcName = row[@"sourceName"] ?: row[@"name"];
        return [UIContextMenuConfiguration configurationWithIdentifier:nil
            previewProvider:nil
            actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
                (void)suggested;
                return [UIMenu menuWithTitle:srcName children:
                    [weakSelf externalSourceMenuItems:row[@"id"]
                                                 name:srcName]];
            }];
    }
    if ([kind isEqualToString:@"systemScope"]) {
        __weak typeof(self) weakSelf = self;
        return [UIContextMenuConfiguration configurationWithIdentifier:nil
            previewProvider:nil
            actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
                (void)suggested;
                return [UIMenu menuWithTitle:row[@"name"] ?: @""
                    children:[weakSelf systemRowMenuItems:row]];
            }];
    }
    if ([kind isEqualToString:@"systemFolder"]) {
        __weak typeof(self) weakSelf = self;
        return [UIContextMenuConfiguration configurationWithIdentifier:nil
            previewProvider:nil
            actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
                (void)suggested;
                return [UIMenu menuWithTitle:row[@"name"] ?: @""
                    children:[weakSelf systemFolderMenuItems:row]];
            }];
    }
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
                [actions addObject:[UIAction actionWithTitle:@"选择封面图"
                    image:[UIImage systemImageNamed:@"photo"] identifier:nil
                    handler:^(UIAction *a) {
                        [weakSelf chooseCoverForLocalAlbumRow:row];
                    }]];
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

#pragma mark System sidebar row menu (v3.41)

- (void)createSystemAlbumFlow {
    __weak typeof(self) weakSelf = self;
    [self promptNameWithTitle:@"新建相册" placeholder:@"相册名称" initial:nil
                   completion:^(NSString *name) {
        [LALibraries createSystemAlbumNamed:name
            completion:^(NSString *cid, NSString *err) {
            if (cid) {
                LAShowToast(weakSelf.view, @"已新建相册");
                [weakSelf rebuildSidebar];
            } else {
                LAShowToast(weakSelf.view, err ?: @"新建相册失败");
            }
        }];
    }];
}

- (void)createSystemFolderFlow {
    __weak typeof(self) weakSelf = self;
    [self promptNameWithTitle:@"新建文件夹" placeholder:@"文件夹名称" initial:nil
                   completion:^(NSString *name) {
        [LALibraries createSystemFolderNamed:name
            completion:^(NSString *cid, NSString *err) {
            if (cid) {
                LAShowToast(weakSelf.view, @"已新建文件夹");
                [weakSelf rebuildSidebar];
            } else {
                LAShowToast(weakSelf.view, err ?: @"新建文件夹失败");
            }
        }];
    }];
}

- (NSArray<UIMenuElement *> *)systemRowMenuItems:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
    NSString *secKey = row[@"secKey"];
    BOOL editableAlbum = [secKey isEqualToString:@"sysalbums"] &&
        [row[@"scope"][@"collectionID"] length] > 0;
    BOOL pinned = [row[@"pinned"] boolValue];
    [items addObject:LAMenuAction(pinned ? @"取消置顶" : @"置顶相册",
        pinned ? @"pin.slash" : @"pin", nil, NO, NO, ^{
            [weakSelf toggleSystemPinForRow:row];
        })];
    if (editableAlbum) {
        // 移至: other user albums; move = add there + remove here.
        NSMutableArray<UIMenuElement *> *targets = [NSMutableArray array];
        for (NSDictionary *a in [LALibraries cachedSystemAlbums]) {
            if ([a[@"id"] isEqualToString:row[@"scope"][@"collectionID"]])
                continue;
            NSString *tid = a[@"id"];
            [targets addObject:LAMenuAction(a[@"name"], @"rectangle.stack",
                nil, NO, NO, ^{
                    [weakSelf moveSystemAlbumRow:row toCollectionID:tid];
                })];
        }
        if (targets.count)
            [items addObject:LAMenuSubmenu(@"移至", @"folder", nil, targets)];
        // v3.77 classify album into a system folder / out.
        NSMutableArray<UIMenuElement *> *folderTargets =
            [NSMutableArray array];
        for (NSDictionary *f in [LALibraries cachedSystemFolders]) {
            if ([f[@"id"] isEqualToString:row[@"folderID"]]) continue;
            NSString *fid = f[@"id"];
            [folderTargets addObject:LAMenuAction(f[@"name"], @"folder",
                nil, NO, NO, ^{
                    [weakSelf moveSystemAlbumRow:row toFolderID:fid];
                })];
        }
        if (folderTargets.count)
            [items addObject:LAMenuSubmenu(@"移到文件夹", @"folder",
                nil, folderTargets)];
        if (row[@"folderID"])
            [items addObject:LAMenuAction(@"移出文件夹", @"folder.badge.minus",
                nil, NO, NO, ^{
                    [weakSelf moveSystemAlbumRow:row toFolderID:nil];
                })];
        [items addObject:LAMenuAction(@"重命名相册", @"pencil", nil, NO, NO, ^{
            [weakSelf renameSystemAlbumRow:row];
        })];
        [items addObject:LAMenuAction(@"删除相册", @"trash", nil, NO, YES, ^{
            [weakSelf deleteSystemAlbumRow:row];
        })];
    }
    if (row[@"scope"][@"collectionID"]) {
        // v3.79 选择封面图 from this album (user + shared).
        [items addObject:LAMenuAction(@"选择封面图", @"photo",
            nil, NO, NO, ^{
                [weakSelf chooseCoverForSystemRow:row];
            })];
    }
    [items addObject:LAMenuSubmenu(@"导出", @"square.and.arrow.up", nil, @[
        LAMenuAction(@"分享 / 导出到文件", @"square.and.arrow.up", nil, NO, NO, ^{
            [weakSelf exportSystemRow:row toLocal:NO];
        }),
        LAMenuAction(@"导出到本地图库", @"arrow.down.to.line", nil, NO, NO, ^{
            [weakSelf exportSystemRow:row toLocal:YES];
        }),
    ])];
    if (editableAlbum) {
        [items addObject:LAMenuSubmenu(@"导入", @"square.and.arrow.down", nil, @[
            LAMenuAction(@"从系统相册添加", @"photo.on.rectangle", nil, NO, NO, ^{
                [weakSelf importIntoSystemAlbumRow:row fromFiles:NO];
            }),
            LAMenuAction(@"从文件导入", @"folder", nil, NO, NO, ^{
                [weakSelf importIntoSystemAlbumRow:row fromFiles:YES];
            }),
        ])];
    }
    [items addObject:LAMenuAction(@"概览", @"info.circle", nil, NO, NO, ^{
        [weakSelf showSystemRowOverview:row];
    })];
    [items addObject:LAMenuAction(@"幻灯片", @"play.rectangle", nil, NO, NO, ^{
        [weakSelf slideshowSystemRow:row];
    })];
    [items addObject:LAMenuAction(@"相册选项", @"slider.horizontal.3", nil, NO, NO, ^{
        [weakSelf albumOptionsForSystemRow:row];
    })];
    return items;
}

- (void)toggleSystemPinForRow:(NSDictionary *)row {
    NSString *key = row[@"pinKey"];
    if (!key.length) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSMutableArray *pins = [[d arrayForKey:@"la_system_pinned"] mutableCopy]
        ?: [NSMutableArray array];
    BOOL nowPinned;
    if ([pins containsObject:key]) {
        [pins removeObject:key]; nowPinned = NO;
    } else {
        [pins addObject:key]; nowPinned = YES;
    }
    [d setObject:pins forKey:@"la_system_pinned"];
    LAShowToast(self.view, nowPinned ? @"已置顶" : @"已取消置顶");
    __weak typeof(self) weakSelf = self;
    [LALibraries refreshSystemSections:^(NSArray *sections) {
        if (weakSelf.libraryMode == 1)
            [weakSelf applySidebarSections:sections];
    }];
}

- (void)moveSystemAlbumRow:(NSDictionary *)row
          toCollectionID:(NSString *)targetID {
    NSString *srcID = row[@"scope"][@"collectionID"];
    __weak typeof(self) weakSelf = self;
    LAShowToast(self.view, @"正在移至…");
    [LALibraries refreshItemsForScope:row[@"scope"]
        completion:^(NSArray *items) {
        NSMutableArray *ids = [NSMutableArray array];
        for (NSDictionary *it in items)
            if (it[@"phAssetID"]) [ids addObject:it[@"phAssetID"]];
        if (!ids.count) {
            LAShowToast(weakSelf.view, @"相册是空的"); return;
        }
        [LALibraries addSystemAssetIDs:ids toCollectionID:targetID
            completion:^(BOOL ok, NSString *err) {
            if (!ok) {
                LAShowToast(weakSelf.view, err ?: @"移至失败"); return;
            }
            [LALibraries removeSystemAssetIDs:ids fromCollectionID:srcID
                completion:^(BOOL ok2, NSString *err2) {
                LAShowToast(weakSelf.view,
                    ok2 ? @"已移至" : (err2 ?: @"已添加，原相册移除失败"));
                [weakSelf rebuildSidebar];
                [weakSelf reloadGrid];
            }];
        }];
    }];
}

- (void)moveSystemAlbumRow:(NSDictionary *)row toFolderID:(NSString *)fid {
    __weak typeof(self) weakSelf = self;
    [LALibraries moveSystemAlbumID:row[@"scope"][@"collectionID"]
        toFolderID:fid fromFolderID:row[@"folderID"]
        completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok
                ? (fid ? @"已移到文件夹" : @"已移出文件夹")
                : (err ?: @"移动失败"));
            if (ok) [weakSelf rebuildSidebar];
        }];
}
- (void)renameSystemFolderRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    [self promptNameWithTitle:@"重命名文件夹" placeholder:@"文件夹名称"
                      initial:row[@"name"]
                   completion:^(NSString *name) {
        [LALibraries renameSystemFolderID:row[@"id"] name:name
            completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok ? @"已重命名" : (err ?: @"重命名失败"));
            if (ok) [weakSelf rebuildSidebar];
        }];
    }];
}

#pragma mark System folder menu (v3.79, fig1)

// 移至 / 重命名文件夹 / 删除文件夹 / 新文件夹 / 新相册 /
// 导出 / 导入文件夹… (no 概览/幻灯片/附加功能 per user).
- (NSArray<UIMenuElement *> *)systemFolderMenuItems:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *moveTargets =
        [NSMutableArray array];
    for (NSDictionary *f in [LALibraries cachedSystemFolders]) {
        if ([f[@"id"] isEqualToString:row[@"id"]] ||
            [f[@"id"] isEqualToString:row[@"parentID"]]) continue;
        NSString *fid = f[@"id"];
        [moveTargets addObject:LAMenuAction(f[@"name"], @"folder",
            nil, NO, NO, ^{
                [weakSelf moveSystemFolderRow:row toFolderID:fid];
            })];
    }
    if (row[@"parentID"])
        [moveTargets addObject:LAMenuAction(@"移到顶层",
            @"arrow.up.to.line", nil, NO, NO, ^{
                [weakSelf moveSystemFolderRow:row toFolderID:nil];
            })];
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
    NSMutableArray<UIMenuElement *> *g1 = [NSMutableArray array];
    if (moveTargets.count)
        [g1 addObject:LAMenuSubmenu(@"移至",
            @"arrow.up.arrow.down.circle", nil, moveTargets)];
    [g1 addObject:LAMenuAction(@"重命名文件夹", @"pencil",
        nil, NO, NO, ^{ [weakSelf renameSystemFolderRow:row]; })];
    [g1 addObject:LAMenuAction(@"删除文件夹", @"trash",
        nil, NO, YES, ^{ [weakSelf deleteSystemFolderRow:row]; })];
    [items addObject:[UIMenu menuWithTitle:@""
        image:nil identifier:nil
        options:UIMenuOptionsDisplayInline children:g1]];
    [items addObject:[UIMenu menuWithTitle:@""
        image:nil identifier:nil
        options:UIMenuOptionsDisplayInline children:@[
            LAMenuAction(@"新文件夹", @"folder.badge.plus",
                nil, NO, NO, ^{
                    [weakSelf createInSystemFolderRow:row album:NO];
                }),
            LAMenuAction(@"新相册", @"rectangle.stack.badge.plus",
                nil, NO, NO, ^{
                    [weakSelf createInSystemFolderRow:row album:YES];
                }),
        ]]];
    [items addObject:[UIMenu menuWithTitle:@""
        image:nil identifier:nil
        options:UIMenuOptionsDisplayInline children:@[
            LAMenuSubmenu(@"导出", @"square.and.arrow.up", nil, @[
                LAMenuAction(@"分享 / 导出到文件",
                    @"square.and.arrow.up", nil, NO, NO, ^{
                        [weakSelf exportSystemFolderRow:row
                                                toLocal:NO];
                    }),
                LAMenuAction(@"导出到本地图库",
                    @"arrow.down.to.line", nil, NO, NO, ^{
                        [weakSelf exportSystemFolderRow:row
                                                toLocal:YES];
                    }),
            ]),
            LAMenuAction(@"导入文件夹…", @"square.and.arrow.down",
                nil, NO, NO, ^{
                    [weakSelf importFolderIntoSystemFolderRow:row];
                }),
        ]]];
    return items;
}
- (void)moveSystemFolderRow:(NSDictionary *)row
                 toFolderID:(NSString *)fid {
    __weak typeof(self) weakSelf = self;
    [LALibraries moveSystemFolderID:row[@"id"] toFolderID:fid
        fromFolderID:row[@"parentID"]
        completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok ? @"已移至"
                : (err ?: @"移动失败"));
            if (ok) [weakSelf rebuildSidebar];
        }];
}
- (void)deleteSystemFolderRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:
            @"删除文件夹「%@」？", row[@"name"] ?: @"文件夹"]
        message:@"文件夹里的相册会被删除，照片和视频不会被删除。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除文件夹"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) {
            [LALibraries deleteSystemFolderID:row[@"id"]
                completion:^(BOOL ok, NSString *err) {
                    LAShowToast(weakSelf.view, ok ? @"已删除文件夹"
                        : (err ?: @"删除失败"));
                    if (ok) [weakSelf rebuildSidebar];
                }];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)createInSystemFolderRow:(NSDictionary *)row album:(BOOL)album {
    __weak typeof(self) weakSelf = self;
    [self promptNameWithTitle:album ? @"新相册" : @"新文件夹"
        placeholder:album ? @"相册名称" : @"文件夹名称" initial:nil
        completion:^(NSString *name) {
            void (^done)(NSString *, NSString *) =
                ^(NSString *cid, NSString *err) {
                    LAShowToast(weakSelf.view, cid
                        ? (album ? @"已新建相册" : @"已新建文件夹")
                        : (err ?: @"新建失败"));
                    if (cid) [weakSelf rebuildSidebar];
                };
            if (album)
                [LALibraries createSystemAlbumNamed:name
                    inFolderID:row[@"id"] completion:done];
            else
                [LALibraries createSystemFolderNamed:name
                    inFolderID:row[@"id"] completion:done];
        }];
}
// All album rows under a folder, recursively.
- (void)collectAlbumRows:(NSArray *)rows
                    into:(NSMutableArray *)into {
    for (NSDictionary *r in rows ?: @[]) {
        if ([r[@"kind"] isEqualToString:@"systemFolder"])
            [self collectAlbumRows:r[@"children"] into:into];
        else if (r[@"scope"][@"collectionID"])
            [into addObject:r];
    }
}
- (void)exportSystemFolderRow:(NSDictionary *)row
                      toLocal:(BOOL)toLocal {
    NSMutableArray *albums = [NSMutableArray array];
    [self collectAlbumRows:row[@"children"] into:albums];
    if (!albums.count) {
        LAShowToast(self.view, @"文件夹里没有相册"); return;
    }
    __weak typeof(self) weakSelf = self;
    __block BOOL cancelled = NO;
    LAProgressHUD *hud = [LAProgressHUD showOn:self.view
        title:@"正在导出" cancel:^{ cancelled = YES; }];
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *allURLs = [NSMutableArray array];
        __block NSInteger total = 0, finished = 0;
        for (NSDictionary *album in albums) {
            NSString *cid0 = album[@"scope"][@"collectionID"];
            PHAssetCollection *col0 = [PHAssetCollection
                fetchAssetCollectionsWithLocalIdentifiers:@[cid0]
                options:nil].firstObject;
            if (col0) total += [PHAsset
                fetchAssetsInAssetCollection:col0 options:nil].count;
        }
        NSMutableDictionary *urlsByAlbum = [NSMutableDictionary dictionary];
        for (NSDictionary *album in albums) {
            NSString *cid = album[@"scope"][@"collectionID"];
            PHAssetCollection *col = [PHAssetCollection
                fetchAssetCollectionsWithLocalIdentifiers:@[cid]
                options:nil].firstObject;
            if (!col) continue;
            PHFetchResult<PHAsset *> *assets =
                [PHAsset fetchAssetsInAssetCollection:col options:nil];
            NSMutableArray *urls = [NSMutableArray array];
            dispatch_group_t group = dispatch_group_create();
            [assets enumerateObjectsUsingBlock:
                ^(PHAsset *asset, NSUInteger i, BOOL *stop) {
                PHAssetResource *res = [PHAssetResource
                    assetResourcesForAsset:asset].firstObject;
                if (!res) return;
                NSString *dir = [NSTemporaryDirectory()
                    stringByAppendingPathComponent:
                        [NSUUID UUID].UUIDString];
                [[NSFileManager defaultManager]
                    createDirectoryAtPath:dir
                    withIntermediateDirectories:YES
                    attributes:nil error:nil];
                NSURL *tmp = [NSURL fileURLWithPath:[dir
                    stringByAppendingPathComponent:
                        res.originalFilename ?: @"media"]];
                PHAssetResourceRequestOptions *o =
                    [[PHAssetResourceRequestOptions alloc] init];
                o.networkAccessAllowed = YES;
                dispatch_group_enter(group);
                [[PHAssetResourceManager defaultManager]
                    writeDataForAssetResource:res toFile:tmp options:o
                    completionHandler:^(NSError *err) {
                        if (!err) @synchronized (urls) {
                            [urls addObject:tmp];
                        }
                        NSInteger f;
                        @synchronized (urls) { f = ++finished; }
                        [hud update:total ? (double)f / total : 0
                             detail:[NSString stringWithFormat:
                                 @"%ld / %ld · %d%%", (long)f,
                                 (long)total, total
                                     ? (int)llround(100.0 * f / total)
                                     : 0]];
                        dispatch_group_leave(group);
                    }];
            }];
            dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            urlsByAlbum[cid] = urls;
            [allURLs addObjectsFromArray:urls];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [hud dismiss];
            if (cancelled) return;
            if (!allURLs.count) {
                LAShowToast(weakSelf.view, @"没有可导出的内容");
                return;
            }
            if (toLocal) {
                NSInteger n = 0;
                for (NSDictionary *album in albums) {
                    NSArray *urls =
                        urlsByAlbum[album[@"scope"][@"collectionID"]];
                    if (!urls.count) continue;
                    NSString *albumID = [[LAStore sharedStore]
                        createAlbumWithName:album[@"name"] ?: @"导出"
                        private:NO space:@"real" folderID:nil];
                    for (NSURL *u in urls)
                        if ([[LAStore sharedStore]
                                importFileAtURL:u albumID:albumID
                                originalName:u.lastPathComponent]) n++;
                }
                LAShowToast(weakSelf.view, [NSString
                    stringWithFormat:@"已导出 %ld 项到本地图库",
                    (long)n]);
                [weakSelf reloadAll];
            } else {
                UIActivityViewController *share =
                    [[UIActivityViewController alloc]
                        initWithActivityItems:allURLs
                        applicationActivities:nil];
                share.popoverPresentationController.sourceView =
                    weakSelf.sidebar;
                [weakSelf presentViewController:share animated:YES
                                     completion:nil];
            }
        });
    });
}
- (void)importFolderIntoSystemFolderRow:(NSDictionary *)row {
    // Pick a folder in Files; its media becomes a new system
    // album (named after the folder) inside this folder.
    self.pendingImportFolderID = row[@"id"];
    [self closeSidebar];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    picker.allowsMultipleSelection = NO;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)finishImportFolderAtURL:(NSURL *)folderURL
                     intoFolder:(NSString *)folderID {
    __weak typeof(self) weakSelf = self;
    LAShowToast(self.view, @"正在导入文件夹…");
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [folderURL
            startAccessingSecurityScopedResource];
        NSMutableArray<NSURL *> *media = [NSMutableArray array];
        NSDirectoryEnumerator *en = [[NSFileManager defaultManager]
            enumeratorAtURL:folderURL
            includingPropertiesForKeys:@[NSURLIsRegularFileKey]
            options:NSDirectoryEnumerationSkipsHiddenFiles
            errorHandler:nil];
        NSSet *exts = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png",
            @"heic", @"heif", @"gif", @"webp", @"tiff", @"bmp",
            @"mov", @"mp4", @"m4v", @"avi", @"mkv"]];
        for (NSURL *u in en)
            if ([exts containsObject:
                    u.pathExtension.lowercaseString])
                [media addObject:u];
        if (!media.count) {
            if (scoped) [folderURL
                stopAccessingSecurityScopedResource];
            dispatch_async(dispatch_get_main_queue(), ^{
                LAShowToast(weakSelf.view,
                    @"这个文件夹里没有图片或视频");
            });
            return;
        }
        NSString *albumName = folderURL.lastPathComponent;
        [LALibraries createSystemAlbumNamed:albumName
            inFolderID:folderID
            completion:^(NSString *cid, NSString *err) {
            if (!cid) {
                if (scoped) [folderURL
                    stopAccessingSecurityScopedResource];
                LAShowToast(weakSelf.view, err ?: @"导入失败");
                return;
            }
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_USER_INITIATED, 0), ^{
                __block NSInteger added = 0;
                dispatch_semaphore_t sem =
                    dispatch_semaphore_create(0);
                [[PHPhotoLibrary sharedPhotoLibrary]
                    performChanges:^{
                    PHAssetCollection *col = [PHAssetCollection
                        fetchAssetCollectionsWithLocalIdentifiers:
                            @[cid] options:nil].firstObject;
                    if (!col) return;
                    PHAssetCollectionChangeRequest *colReq =
                        [PHAssetCollectionChangeRequest
                            changeRequestForAssetCollection:col];
                    NSSet *videoExts = [NSSet setWithArray:
                        @[@"mov", @"mp4", @"m4v", @"avi", @"mkv"]];
                    for (NSURL *u in media) {
                        PHAssetCreationRequest *req =
                            [PHAssetCreationRequest
                                creationRequestForAsset];
                        [req addResourceWithType:
                            [videoExts containsObject:
                                u.pathExtension.lowercaseString]
                                ? PHAssetResourceTypeVideo
                                : PHAssetResourceTypePhoto
                            fileURL:u options:nil];
                        if (req.placeholderForCreatedAsset)
                            [colReq addAssets:
                                @[req.placeholderForCreatedAsset]];
                        added++;
                    }
                } completionHandler:^(BOOL ok, NSError *e2) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        LAShowToast(weakSelf.view, ok
                            ? [NSString stringWithFormat:
                                @"已导入 %ld 项", (long)added]
                            : (e2.localizedDescription
                                ?: @"导入失败"));
                        if (ok) {
                            [LALibraries invalidateSystemCaches];
                            [weakSelf rebuildSidebar];
                        }
                    });
                    dispatch_semaphore_signal(sem);
                }];
                dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                if (scoped) [folderURL
                    stopAccessingSecurityScopedResource];
            });
        }];
    });
}

#pragma mark Choose cover (v3.79)

- (void)presentCoverPickerWithItems:(NSArray *)items
                             onPick:(void (^)(NSDictionary *))onPick {
    if (!items.count) {
        LAShowToast(self.view, @"相册是空的，没有可作封面的图");
        return;
    }
    LACoverPickerViewController *picker =
        [[LACoverPickerViewController alloc] init];
    picker.items = items;
    picker.onPick = onPick;
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:picker];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)chooseCoverForSystemRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    NSString *cid = row[@"scope"][@"collectionID"];
    [LALibraries refreshItemsForScope:row[@"scope"]
        completion:^(NSArray *items) {
        // Newest first in the picker.
        NSArray *sorted = [items sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"createdAt"] compare:a[@"createdAt"]];
            }];
        [weakSelf presentCoverPickerWithItems:sorted
            onPick:^(NSDictionary *item) {
                NSUserDefaults *d =
                    [NSUserDefaults standardUserDefaults];
                NSMutableDictionary *covers = [[d
                    dictionaryForKey:@"la_album_covers"] mutableCopy]
                    ?: [NSMutableDictionary dictionary];
                if (item[@"phAssetID"])
                    covers[cid] = item[@"phAssetID"];
                [d setObject:covers forKey:@"la_album_covers"];
                // Drop the cached thumb so the new cover loads.
                [[RootViewController resizedThumbCache]
                    removeObjectForKey:[@"syscover|"
                        stringByAppendingString:
                            item[@"phAssetID"] ?: @""]];
                [LALibraries invalidateSystemCaches];
                LAShowToast(weakSelf.view, @"已设为封面图");
                [weakSelf rebuildSidebar];
            }];
    }];
}
- (void)chooseCoverForLocalAlbumRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    NSArray *items = [[LAStore sharedStore]
        itemsForScope:@{@"type": @"album", @"albumId": row[@"id"]}
        search:nil sort:@"dateAsc"];
    [self presentCoverPickerWithItems:items
        onPick:^(NSDictionary *item) {
            [[LAStore sharedStore] setCoverItemID:item[@"id"]
                forAlbumID:row[@"id"]];
            LAShowToast(weakSelf.view, @"已设为封面图");
            [weakSelf rebuildSidebar];
        }];
}

- (void)renameSystemAlbumRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    [self promptNameWithTitle:@"重命名相册" placeholder:@"相册名称"
                      initial:row[@"name"]
                   completion:^(NSString *name) {
        [LALibraries renameSystemCollectionID:row[@"scope"][@"collectionID"]
            name:name completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok ? @"已重命名" : (err ?: @"重命名失败"));
            if (ok) [weakSelf rebuildSidebar];
        }];
    }];
}

- (void)deleteSystemAlbumRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:
            @"删除相册「%@」？", row[@"name"] ?: @"相册"]
        message:@"相册里的照片和视频不会被删除。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除相册"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) {
        [LALibraries deleteSystemCollectionID:row[@"scope"][@"collectionID"]
            completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok ? @"已删除相册" : (err ?: @"删除失败"));
            if (ok) {
                if ([weakSelf.scope[@"collectionID"]
                        isEqualToString:row[@"scope"][@"collectionID"]])
                    [weakSelf switchToScope:@{@"type": @"system",
                        @"smart": @"recent", @"title": @"最近项目",
                        @"symbol": @"clock"}];
                [weakSelf rebuildSidebar];
            }
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Export whole album: write originals to temp files (background),
// then share sheet, or copy into a same-name local album.
- (void)exportSystemRow:(NSDictionary *)row toLocal:(BOOL)toLocal {
    __weak typeof(self) weakSelf = self;
    __block BOOL cancelled = NO;
    LAProgressHUD *hud = [LAProgressHUD showOn:self.view
        title:@"正在导出" cancel:^{ cancelled = YES; }];
    [LALibraries refreshItemsForScope:row[@"scope"]
        completion:^(NSArray *items) {
        NSMutableArray *ids = [NSMutableArray array];
        for (NSDictionary *it in items)
            if (it[@"phAssetID"]) [ids addObject:it[@"phAssetID"]];
        if (!ids.count) {
            [hud dismiss];
            LAShowToast(weakSelf.view, @"没有可导出的内容"); return;
        }
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            NSMutableArray *urls = [NSMutableArray array];
            __block NSInteger finished = 0;
            NSInteger total = ids.count;
            PHFetchResult<PHAsset *> *assets =
                [PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil];
            dispatch_group_t group = dispatch_group_create();
            [assets enumerateObjectsUsingBlock:
                ^(PHAsset *asset, NSUInteger i, BOOL *stop) {
                PHAssetResource *res =
                    [PHAssetResource assetResourcesForAsset:asset].firstObject;
                if (!res) return;
                NSString *dir = [NSTemporaryDirectory()
                    stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
                [[NSFileManager defaultManager] createDirectoryAtPath:dir
                    withIntermediateDirectories:YES attributes:nil error:nil];
                NSURL *tmp = [NSURL fileURLWithPath:[dir
                    stringByAppendingPathComponent:
                        res.originalFilename ?: @"media"]];
                PHAssetResourceRequestOptions *o =
                    [[PHAssetResourceRequestOptions alloc] init];
                o.networkAccessAllowed = YES;
                dispatch_group_enter(group);
                [[PHAssetResourceManager defaultManager]
                    writeDataForAssetResource:res toFile:tmp options:o
                    completionHandler:^(NSError *err) {
                        if (!err) @synchronized (urls) { [urls addObject:tmp]; }
                        NSInteger f;
                        @synchronized (urls) { f = ++finished; }
                        [hud update:total ? (double)f / total : 0
                             detail:[NSString stringWithFormat:
                                 @"%ld / %ld · %d%%", (long)f,
                                 (long)total, total
                                     ? (int)llround(100.0 * f / total)
                                     : 0]];
                        dispatch_group_leave(group);
                    }];
            }];
            dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            dispatch_async(dispatch_get_main_queue(), ^{
                [hud dismiss];
                if (cancelled) return;
                if (!urls.count) {
                    LAShowToast(weakSelf.view, @"导出失败"); return;
                }
                if (toLocal) {
                    NSString *albumID = [[LAStore sharedStore]
                        createAlbumWithName:row[@"name"] ?: @"导出"
                        private:NO space:@"real" folderID:nil];
                    NSInteger n = 0;
                    for (NSURL *u in urls)
                        if ([[LAStore sharedStore] importFileAtURL:u
                                albumID:albumID
                                originalName:u.lastPathComponent]) n++;
                    LAShowToast(weakSelf.view, [NSString stringWithFormat:
                        @"已导出 %ld 项到本地图库", (long)n]);
                    [weakSelf reloadAll];
                } else {
                    UIActivityViewController *share =
                        [[UIActivityViewController alloc]
                            initWithActivityItems:urls
                            applicationActivities:nil];
                    share.popoverPresentationController.sourceView =
                        weakSelf.sidebar;
                    [weakSelf presentViewController:share animated:YES
                                         completion:nil];
                }
            });
        });
    }];
}

- (void)importIntoSystemAlbumRow:(NSDictionary *)row fromFiles:(BOOL)fromFiles {
    self.pendingImportCollectionID = row[@"scope"][@"collectionID"];
    [self closeSidebar];
    if (fromFiles) {
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:@[UTTypeImage, UTTypeMovie]
                                    asCopy:YES];
        picker.allowsMultipleSelection = YES;
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    } else {
        PHPickerConfiguration *config = [[PHPickerConfiguration alloc]
            initWithPhotoLibrary:[PHPhotoLibrary sharedPhotoLibrary]];
        config.selectionLimit = 0;
        config.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[
            [PHPickerFilter imagesFilter], [PHPickerFilter videosFilter]]];
        PHPickerViewController *picker =
            [[PHPickerViewController alloc] initWithConfiguration:config];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }
}

- (void)showSystemRowOverview:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    [LALibraries refreshItemsForScope:row[@"scope"]
        completion:^(NSArray *items) {
        NSUInteger photos = 0, videos = 0, live = 0;
        double earliest = 0, latest = 0;
        long long bytes = 0;
        for (NSDictionary *it in items) {
            if ([it[@"kind"] isEqualToString:@"video"]) videos++;
            else photos++;
            if ([it[@"pairedVideoName"] length] &&
                ![it[@"kind"] isEqualToString:@"video"]) live++;
            double t = [it[@"createdAt"] doubleValue];
            if (t > 0) {
                if (!earliest || t < earliest) earliest = t;
                if (t > latest) latest = t;
            }
            bytes += [it[@"fileSize"] longLongValue];
        }
        NSMutableString *msg = [NSMutableString stringWithFormat:
            @"共 %@ 项（照片 %@ · 视频 %@ · 实况 %@）",
            LAFormatCount(items.count), LAFormatCount(photos),
            LAFormatCount(videos), LAFormatCount(live)];
        if (earliest > 0)
            [msg appendFormat:@"\n%@ 至 %@",
                LAFormatDate(earliest), LAFormatDate(latest)];
        if (bytes > 0)
            [msg appendFormat:@"\n已知大小 %@", LAFormatBytes(bytes)];
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:row[@"name"] ?: @"概览"
            message:msg preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
            style:UIAlertActionStyleDefault handler:nil]];
        [weakSelf presentViewController:alert animated:YES completion:nil];
    }];
}

- (void)slideshowSystemRow:(NSDictionary *)row {
    __weak typeof(self) weakSelf = self;
    [self closeSidebar];
    [LALibraries refreshItemsForScope:row[@"scope"]
        completion:^(NSArray *items) {
        if (!items.count) {
            LAShowToast(weakSelf.view, @"当前相册没有可播放的内容");
            return;
        }
        LASlideshowViewController *show =
            [[LASlideshowViewController alloc] initWithItems:items];
        [weakSelf presentViewController:show animated:YES completion:nil];
    }];
}

- (void)albumOptionsForSystemRow:(NSDictionary *)row {
    // Reuse the grid … two-level view settings for this album:
    // switch to it, close the sidebar, open its options sheet.
    [self switchToScope:row[@"scope"]];
    [self closeSidebar];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf presentAlbumOptionsSheet];
    });
}

- (void)presentAlbumOptionsSheet {
    // Options = the same root menu the grid … button carries
    // (layout / square / sort / thumb info / reset-global),
    // presented as a system action sheet for the current album.
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[self scopeTitle] message:@"相册选项"
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *item in [self menuItemsForLevel:@"root"]) {
        NSString *key = item[@"key"];
        if ([key isEqualToString:@"add"] ||
            [key isEqualToString:@"favFilter"]) continue;
        NSString *title = item[@"title"];
        if ([item[@"subtitle"] length])
            title = [NSString stringWithFormat:@"%@：%@",
                     title, item[@"subtitle"]];
        if ([item[@"check"] boolValue])
            title = [@"✓ " stringByAppendingString:title];
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
            if ([item[@"chevron"] boolValue])
                [weakSelf presentAlbumOptionsLevel:key];
            else
                [weakSelf applyMenuKey:key];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.moreButton;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentAlbumOptionsLevel:(NSString *)level {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[self menuTitleForLevel:level]
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *item in [self menuItemsForLevel:level]) {
        NSString *key = item[@"key"];
        NSString *title = [item[@"check"] boolValue]
            ? [@"✓ " stringByAppendingString:item[@"title"]]
            : item[@"title"];
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                [weakSelf applyMenuKey:key];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"返回"
        style:UIAlertActionStyleCancel
        handler:^(UIAlertAction *a) {
            [weakSelf presentAlbumOptionsSheet];
        }]];
    sheet.popoverPresentationController.sourceView = self.moreButton;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark Album management

- (void)promptNameWithTitle:(NSString *)title
                placeholder:(NSString *)placeholder
                    initial:(NSString *)initial
                 completion:(void (^)(NSString *name))completion {
    // v3.73: multiline name input (return = newline, pill shows
    // line 2). A single-line text field cannot do this, so use a
    // native sheet with a text view.
    UIViewController *vc = [[UIViewController alloc] init];
    vc.title = title;
    vc.view.backgroundColor = [UIColor systemBackgroundColor];
    UITextView *tv = [[UITextView alloc] init];
    tv.font = [UIFont systemFontOfSize:17];
    tv.text = initial ?: @"";
    tv.returnKeyType = UIReturnKeyDefault;
    tv.backgroundColor = [UIColor secondarySystemBackgroundColor];
    tv.textColor = [UIColor labelColor]; // v4.62 explicit (was default)
    tv.layer.cornerRadius = 12;
    tv.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:tv];
    UILabel *ph = [[UILabel alloc] init];
    ph.text = placeholder;
    ph.font = tv.font;
    ph.textColor = [UIColor placeholderTextColor];
    ph.hidden = tv.text.length > 0;
    ph.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:ph];
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.topAnchor constant:16],
        [tv.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor constant:16],
        [tv.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor constant:-16],
        [tv.heightAnchor constraintEqualToConstant:96],
        [ph.topAnchor constraintEqualToAnchor:tv.topAnchor constant:12],
        [ph.leadingAnchor constraintEqualToAnchor:tv.leadingAnchor constant:17],
    ]];
    __weak UITextView *weakTV = tv;
    __weak UILabel *weakPH = ph;
    [[NSNotificationCenter defaultCenter] addObserverForName:UITextViewTextDidChangeNotification
        object:tv queue:nil usingBlock:^(NSNotification *n) {
            weakPH.hidden = weakTV.text.length > 0;
        }];
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:vc];
    __weak UIViewController *weakVC = vc;
    vc.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"取消" style:UIBarButtonItemStylePlain
        target:nil action:nil];
    vc.navigationItem.leftBarButtonItem.primaryAction =
        [UIAction actionWithHandler:^(__kindof UIAction *a) {
            [weakVC dismissViewControllerAnimated:YES completion:nil];
        }];
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"好" style:UIBarButtonItemStyleDone
        target:nil action:nil];
    vc.navigationItem.rightBarButtonItem.primaryAction =
        [UIAction actionWithHandler:^(__kindof UIAction *a) {
            NSString *name = [weakTV.text stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            [weakVC dismissViewControllerAnimated:YES completion:^{
                if (name.length && completion) completion(name);
            }];
        }];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents =
            @[UISheetPresentationControllerDetent.mediumDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [self presentViewController:nav animated:YES completion:^{
        [tv becomeFirstResponder];
    }];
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
        if ([album[@"private"] boolValue]) // v2.50: launch defaults to system library (benchmark
    // opens on 最近项目), segment selected on system.
    self.scope = @{@"type": @"system", @"smart": @"recent",
                   @"title": @"最近项目", @"symbol": @"clock"};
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
    if (!results.count) { self.pendingImportCollectionID = nil; return; }
    if (self.pendingImportCollectionID) {
        NSString *cid = self.pendingImportCollectionID;
        self.pendingImportCollectionID = nil;
        NSMutableArray *ids = [NSMutableArray array];
        for (PHPickerResult *r in results)
            if (r.assetIdentifier) [ids addObject:r.assetIdentifier];
        __weak typeof(self) weakSelf = self;
        [LALibraries addSystemAssetIDs:ids toCollectionID:cid
            completion:^(BOOL ok, NSString *err) {
            LAShowToast(weakSelf.view, ok
                ? [NSString stringWithFormat:@"已添加 %lu 项",
                   (unsigned long)ids.count]
                : (err ?: @"添加失败"));
            if (ok) { [weakSelf rebuildSidebar]; [weakSelf reloadGrid]; }
        }];
        return;
    }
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
    if (self.pendingImportFolderID) {
        NSString *fid = self.pendingImportFolderID;
        self.pendingImportFolderID = nil;
        if (urls.firstObject)
            [self finishImportFolderAtURL:urls.firstObject
                               intoFolder:fid];
        return;
    }
    if (self.pendingImportCollectionID) {
        NSString *cid = self.pendingImportCollectionID;
        self.pendingImportCollectionID = nil;
        __weak typeof(self) weakSelf = self;
        LAShowToast(self.view, @"正在导入…");
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            __block NSInteger added = 0;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetCollection *col = [PHAssetCollection
                    fetchAssetCollectionsWithLocalIdentifiers:@[cid]
                    options:nil].firstObject;
                if (!col) return;
                PHAssetCollectionChangeRequest *colReq =
                    [PHAssetCollectionChangeRequest
                        changeRequestForAssetCollection:col];
                for (NSURL *u in urls) {
                    BOOL scoped =
                        [u startAccessingSecurityScopedResource];
                    PHAssetCreationRequest *req =
                        [PHAssetCreationRequest creationRequestForAsset];
                    [req addResourceWithType:PHAssetResourceTypePhoto
                                     fileURL:u options:nil];
                    if (req.placeholderForCreatedAsset)
                        [colReq addAssets:@[req.placeholderForCreatedAsset]];
                    if (scoped) [u stopAccessingSecurityScopedResource];
                    added++;
                }
            } completionHandler:^(BOOL ok, NSError *err) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    LAShowToast(weakSelf.view, ok
                        ? [NSString stringWithFormat:@"已导入 %ld 项",
                           (long)added]
                        : (err.localizedDescription ?: @"导入失败"));
                    if (ok) {
                        [LALibraries invalidateSystemCaches];
                        [weakSelf rebuildSidebar];
                        [weakSelf reloadGrid];
                    }
                });
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        });
        return;
    }
    if (self.pickingExternalFiles) {
        self.pickingExternalFiles = NO;
        NSArray<NSURL *> *picked = [urls copy];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *sid = [LALibraries
                addExternalFilesSourceWithURLs:picked name:@"外部文件"];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (sid) {
                    weakSelf.libraryMode = 2;
                    LAShowToast(weakSelf.view, @"已添加外部来源");
                    [weakSelf switchToScope:@{@"type": @"external",
                        @"sourceId": sid, @"title": @"外部文件",
                        @"symbol": @"folder"}];
                } else {
                    LAShowToast(weakSelf.view, @"添加失败：没有选中文件");
                }
                [weakSelf rebuildSidebar];
                [weakSelf.view setNeedsLayout];
            });
        });
        return;
    }
    if (self.pickingExternalFolder && self.reauthorizingSourceID) {
        NSString *sid = self.reauthorizingSourceID;
        self.reauthorizingSourceID = nil;
        self.pickingExternalFolder = NO;
        [self dismissExternalPickerWindow];
        BOOL ok = urls.firstObject &&
            [LALibraries reauthorizeExternalSourceID:sid
                                               atURL:urls.firstObject];
        LAShowToast(self.view, ok ? @"已重新授权" : @"重新授权失败");
        [self rebuildSidebar];
        [self.view setNeedsLayout];
        return;
    }
    if (self.pickingExternalFolder) {
        // v3.01 diag codes: distinguish the four failure points.
        NSURL *picked = urls.firstObject;
        NSNumber *isDir = nil;
        [picked getResourceValue:&isDir forKey:NSURLIsDirectoryKey
                           error:nil];
        NSString *diag;
        if (!urls.count) diag = @"error urls=[] E1 picker返回0条";
        else if (!isDir.boolValue)
            diag = [NSString stringWithFormat:@"error notDir E2 非文件夹 %@",
                    picked.lastPathComponent ?: @""];
        else {
            BOOL scoped = [picked startAccessingSecurityScopedResource];
            NSError *bmErr = nil;
            NSData *bm = [picked bookmarkDataWithOptions:
                NSURLBookmarkCreationMinimalBookmark
                includingResourceValuesForKeys:nil
                relativeToURL:nil error:&bmErr];
            if (!scoped && !bm)
                diag = @"permissionLost accessDenied E3 startAccessing失败";
            else if (!bm)
                diag = [NSString stringWithFormat:@"error bookmarkErr E4 bookmark失败 %@",
                        bmErr.localizedDescription ?: @""];
            else
                diag = [NSString stringWithFormat:
                    @"scanning OK 回调%lu条 %@ isDir=1",
                    (unsigned long)urls.count,
                    picked.lastPathComponent ?: @""];
            if (scoped) [picked stopAccessingSecurityScopedResource];
        }
        [[NSUserDefaults standardUserDefaults] setObject:diag
            forKey:@"la_ext_diag"];
        self.pickingExternalFolder = NO;
        [self dismissExternalPickerWindow];
        NSURL *folder = urls.firstObject;
        NSError *err = nil;
        NSString *sid = folder
            ? [LALibraries addExternalSourceAtURL:folder error:&err] : nil;
        if (sid) {
            self.libraryMode = 2;
            LAShowToast(self.view, @"已添加外部来源");
            [self switchToScope:@{@"type": @"external", @"sourceId": sid,
                                   @"title": folder.lastPathComponent ?: @"文件夹",
                                   @"symbol": @"folder"}];
        } else {
            LAShowToast(self.view, err.localizedDescription
                ? [NSString stringWithFormat:@"添加来源失败：%@",
                   err.localizedDescription]
                : @"添加来源失败：没有选中文件夹");
        }
        [self rebuildSidebar];
        [self.view setNeedsLayout];
        return;
    }
    NSString *albumID = [self importTargetAlbumID];
    NSArray<NSURL *> *picked = [urls copy];
    __weak typeof(self) weakSelf = self;
    // Import (file copy + thumbnail decode) off the main thread;
    // it used to run synchronously in the picker callback.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSInteger imported = 0;
        NSMutableDictionary<NSString *, NSURL *> *movies =
            [NSMutableDictionary dictionary];
        for (NSURL *url in picked) {
            if ([@[@"mov", @"mp4"] containsObject:
                    url.pathExtension.lowercaseString])
                movies[url.lastPathComponent
                    .stringByDeletingPathExtension.lowercaseString] = url;
        }
        NSMutableSet<NSURL *> *consumed = [NSMutableSet set];
        for (NSURL *url in picked) {
            if ([consumed containsObject:url]) continue;
            NSURL *paired = nil;
            if (![@[@"mov", @"mp4", @"gif"] containsObject:
                    url.pathExtension.lowercaseString]) {
                paired = movies[url.lastPathComponent
                    .stringByDeletingPathExtension.lowercaseString];
                if (paired) [consumed addObject:paired];
            }
            BOOL scoped = [url startAccessingSecurityScopedResource];
            if ([[LAStore sharedStore] importFileAtURL:url
                                        pairedVideoURL:paired
                                               albumID:albumID
                                          originalName:url.lastPathComponent])
                imported++;
            if (scoped) [url stopAccessingSecurityScopedResource];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            LAShowToast(weakSelf.view,
                [NSString stringWithFormat:@"已导入 %ld 项到本地图库",
                 (long)imported]);
            [weakSelf afterImport];
        });
    });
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

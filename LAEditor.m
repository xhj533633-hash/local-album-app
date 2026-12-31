#import "LAEditor.h"
#import "LAInpaint.h"
#import "LAWatermarkEditor.h"
#import "LASttn.h"
#import "WMExporter.h"
#import "LAUI.h"
#import "LAAppSettings.h"
#import "LADiagnostics.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>

// v4.62 dark appearance: editor follows the global style
// (la_appearance 0 system / 1 light / 2 dark), never the
// presenting viewer's backdrop pin. Resolved from the
// setting + screen because the editor's own trait may be
// inherited from that pin at presentation time.
static UIUserInterfaceStyle LAGlobalInterfaceStyle(void) {
    NSInteger a = [LAAppSettings sharedSettings].appearance;
    BOOL dark = a == 2 || (a == 0 &&
        [UIScreen mainScreen].traitCollection.userInterfaceStyle ==
            UIUserInterfaceStyleDark);
    return dark ? UIUserInterfaceStyleDark
                : UIUserInterfaceStyleLight;
}

// v4.23: preview and export share one geometry. The image is
// rotated into its bounding box (white corners kept, no cover
// zoom), then the vertical/horizontal circles map that box to
// the quadrilateral below. Export feeds the same quadrilateral
// to CIPerspectiveTransform; preview applies the identical
// homography as a layer transform, so the angle seen while
// adjusting is the angle saved, white border included.
// Quadrilateral (UIKit coords, canvas W x H):
//   TL (vx,-hy)  TR (W-vx,hy)  BR (W+vx,H-hy)  BL (-vx,H+hy)
// with vx = vert*0.004*W, hy = horiz*0.004*H. Positive vert
// narrows the top, positive horiz narrows the right, matching
// the circles' previous direction.
static CATransform3D LAPerspectiveTransform(CGSize size,
                                            CGFloat vert,
                                            CGFloat horiz) {
    if ((vert == 0 && horiz == 0) || size.width <= 0 || size.height <= 0)
        return CATransform3DIdentity;
    CGFloat W = size.width, H = size.height;
    CGFloat vx = vert * 0.004 * W, hy = horiz * 0.004 * H;
    // Source corners and destination quad, both centred on the
    // layer anchor point.
    double sx[4] = {-W / 2, W / 2, W / 2, -W / 2};
    double sy[4] = {-H / 2, -H / 2, H / 2, H / 2};
    double dx[4] = {vx - W / 2, W - vx - W / 2,
                    W + vx - W / 2, -vx - W / 2};
    double dy[4] = {-hy - H / 2, hy - H / 2,
                    H - hy - H / 2, H + hy - H / 2};
    // Solve the 8 homography coefficients (h33 = 1) by
    // Gauss-Jordan elimination with partial pivoting.
    double a[8][9];
    for (int i = 0; i < 4; i++) {
        double x = sx[i], y = sy[i], X = dx[i], Y = dy[i];
        double r0[9] = {x, y, 1, 0, 0, 0, -X * x, -X * y, X};
        double r1[9] = {0, 0, 0, x, y, 1, -Y * x, -Y * y, Y};
        for (int j = 0; j < 9; j++) { a[2 * i][j] = r0[j]; a[2 * i + 1][j] = r1[j]; }
    }
    for (int c = 0; c < 8; c++) {
        int piv = c;
        for (int r = c + 1; r < 8; r++)
            if (fabs(a[r][c]) > fabs(a[piv][c])) piv = r;
        if (fabs(a[piv][c]) < 1e-12) return CATransform3DIdentity;
        if (piv != c)
            for (int j = 0; j < 9; j++) {
                double tmp = a[c][j]; a[c][j] = a[piv][j]; a[piv][j] = tmp;
            }
        double d = a[c][c];
        for (int j = 0; j < 9; j++) a[c][j] /= d;
        for (int r = 0; r < 8; r++) {
            if (r == c) continue;
            double f = a[r][c];
            for (int j = 0; j < 9; j++) a[r][j] -= f * a[c][j];
        }
    }
    double h[8];
    for (int i = 0; i < 8; i++) h[i] = a[i][8];
    // CATransform3D is row-vector: x' = x*m11 + y*m21 + m41,
    // y' = x*m12 + y*m22 + m42, w' = x*m14 + y*m24 + m44.
    CATransform3D t = CATransform3DIdentity;
    t.m11 = h[0]; t.m12 = h[3]; t.m14 = h[6];
    t.m21 = h[1]; t.m22 = h[4]; t.m24 = h[7];
    t.m41 = h[2]; t.m42 = h[5]; t.m44 = 1;
    return t;
}


// v4.97 speed slider, measured from the reference recording
// (1320px wide = 440pt): track x 77-363pt, white thumb
// diameter 62px = 20.7pt, grey 2pt track, red segment from
// the 1x position to the thumb, red current value centred
// above the thumb following the drag, endpoint values at
// both ends. Range here 0.10x-5.00x, log mapping so the
// low end stays fine-grained; small snap at exactly 1x.
@interface LASpeedControl : UIControl
@property (nonatomic, assign) double speedValue;
@end
@implementation LASpeedControl
- (instancetype)init {
    if ((self = [super init])) {
        _speedValue = 1.0;
        self.backgroundColor = [UIColor clearColor];
        self.accessibilityLabel = @"倍速";
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitAdjustable;
    }
    return self;
}
- (CGFloat)trackLeft { return 52; }
- (CGFloat)trackRight { return self.bounds.size.width - 52; }
- (CGFloat)xForSpeed:(double)v {
    double f = log(v / 0.1) / log(50.0);
    return [self trackLeft] + f * ([self trackRight] - [self trackLeft]);
}
- (double)speedForX:(CGFloat)x {
    double f = (x - [self trackLeft]) /
        MAX(1, [self trackRight] - [self trackLeft]);
    f = MAX(0, MIN(1, f));
    double v = 0.1 * pow(50.0, f);
    if (fabs(v - 1.0) < 0.02) v = 1.0; // snap: 1x = passthrough
    return MAX(0.1, MIN(5.0, v));
}
- (void)setSpeedValue:(double)v {
    _speedValue = MAX(0.1, MIN(5.0, v));
    self.accessibilityValue =
        [NSString stringWithFormat:@"%.2f倍", _speedValue];
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGFloat cy = 32;
    CGFloat lx = [self trackLeft], rx = [self trackRight];
    CGFloat tx = [self xForSpeed:self.speedValue];
    CGFloat oneX = [self xForSpeed:1.0];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    // endpoint values
    NSDictionary *attr = @{
        NSFontAttributeName: [UIFont systemFontOfSize:13],
        NSForegroundColorAttributeName: [UIColor labelColor]};
    NSString *lo = @"0.10X", *hi = @"5.00X";
    CGSize ls = [lo sizeWithAttributes:attr];
    CGSize hs = [hi sizeWithAttributes:attr];
    [lo drawAtPoint:CGPointMake(lx - 8 - ls.width, cy - ls.height / 2)
     withAttributes:attr];
    [hi drawAtPoint:CGPointMake(rx + 8, cy - hs.height / 2)
     withAttributes:attr];
    // grey track
    CGContextSetStrokeColorWithColor(ctx,
        [UIColor tertiaryLabelColor].CGColor);
    CGContextSetLineWidth(ctx, 2);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextMoveToPoint(ctx, lx, cy);
    CGContextAddLineToPoint(ctx, rx, cy);
    CGContextStrokePath(ctx);
    // red deviation segment from 1x to thumb
    CGContextSetStrokeColorWithColor(ctx,
        [UIColor systemRedColor].CGColor);
    CGContextMoveToPoint(ctx, oneX, cy);
    CGContextAddLineToPoint(ctx, tx, cy);
    CGContextStrokePath(ctx);
    // white thumb, diameter 21pt (measured 20.7)
    CGRect thumb = CGRectMake(tx - 10.5, cy - 10.5, 21, 21);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1), 3,
        [UIColor colorWithWhite:0 alpha:0.25].CGColor);
    CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextFillEllipseInRect(ctx, thumb);
    CGContextSetShadowWithColor(ctx, CGSizeZero, 0, NULL);
    CGContextSetStrokeColorWithColor(ctx,
        [UIColor colorWithWhite:0 alpha:0.12].CGColor);
    CGContextSetLineWidth(ctx, 0.5);
    CGContextStrokeEllipseInRect(ctx, thumb);
    // red current value above thumb, follows drag
    NSDictionary *vattr = @{
        NSFontAttributeName: [UIFont systemFontOfSize:15
            weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [UIColor systemRedColor]};
    NSString *val = [NSString stringWithFormat:@"%.2fX",
        self.speedValue];
    CGSize vs = [val sizeWithAttributes:vattr];
    CGFloat vx = MAX(lx - 20, MIN(rx + 20 - vs.width,
                                  tx - vs.width / 2));
    [val drawAtPoint:CGPointMake(vx, 0) withAttributes:vattr];
}
- (BOOL)beginTrackingWithTouch:(UITouch *)touch
                     withEvent:(UIEvent *)event {
    [self applyTouch:touch];
    return YES;
}
- (BOOL)continueTrackingWithTouch:(UITouch *)touch
                        withEvent:(UIEvent *)event {
    [self applyTouch:touch];
    return YES;
}
- (void)applyTouch:(UITouch *)touch {
    double v = [self speedForX:
        [touch locationInView:self].x];
    if (v != self.speedValue) {
        self.speedValue = v;
        [self sendActionsForControlEvents:
            UIControlEventValueChanged];
    }
}
- (void)accessibilityIncrement {
    self.speedValue = MIN(5.0, self.speedValue * 1.1);
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}
- (void)accessibilityDecrement {
    self.speedValue = MAX(0.1, self.speedValue / 1.1);
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}
@end

// v4.20 instant thumbnail strip. The old path generated up to
// 96 frames one generator at a time with +-0.5s tolerance
// (near-exact seeks into long-GOP video), copied the slot
// array and redrew the whole strip every 6 frames, while
// playback redrew it again 20x/sec. Now: a coarse pass
// (~12 frames, wide tolerance = nearest keyframe, 4 parallel
// generators) fills the whole strip first, a refine pass
// replaces every slot at full strip resolution, each arrival
// invalidates only its own cells, playback no longer redraws
// the strip, and the finished strip is cached in memory and
// on disk so reopening the same video is instant.
static NSCache *LATimelineMemoryCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.totalCostLimit = 24 * 1024 * 1024;
    });
    return cache;
}
// Force-decode off the main thread so drawRect never pays
// lazy JPEG/CGImage decode while the strip is loading.
static UIImage *LADecodedImage(CGImageRef cg) {
    if (!cg) return nil;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (!w || !h) return [UIImage imageWithCGImage:cg];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) return [UIImage imageWithCGImage:cg];
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    UIImage *img = out ? [UIImage imageWithCGImage:out]
                       : [UIImage imageWithCGImage:cg];
    if (out) CGImageRelease(out);
    return img;
}
// Disk identity from size + duration + head/middle/tail
// samples: the same video exported to a fresh temp file by
// the system library still hits the cache, unlike a path key.
static NSString *LATimelineDiskKey(NSURL *url, double duration,
                                   NSInteger count) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingFromURL:url
                                                            error:nil];
    if (!fh) return nil;
    unsigned long long size = [fh seekToEndOfFile];
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    NSString *meta = [NSString stringWithFormat:@"%llu|%.3f|%ld|",
                      size, duration, (long)count];
    NSData *md = [meta dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA256_Update(&ctx, md.bytes, (CC_LONG)md.length);
    unsigned long long offs[3] = {0, size / 2,
                                  size > 32768 ? size - 32768 : 0};
    for (int i = 0; i < 3; i++) {
        [fh seekToFileOffset:offs[i]];
        NSData *d = [fh readDataOfLength:32768];
        if (d.length)
            CC_SHA256_Update(&ctx, d.bytes, (CC_LONG)d.length);
    }
    [fh closeFile];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
static NSString *LATimelineCacheRoot(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return [caches stringByAppendingPathComponent:@"TimelineThumbs"];
}
static NSArray *LATimelineLoadDisk(NSString *key, NSInteger count) {
    if (!key) return nil;
    NSString *dir = [LATimelineCacheRoot()
        stringByAppendingPathComponent:key];
    NSMutableArray *thumbs = [NSMutableArray arrayWithCapacity:count];
    for (NSInteger i = 0; i < count; i++) {
        NSString *path = [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%03ld.jpg", (long)i]];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) return nil;
        CGImageSourceRef src = CGImageSourceCreateWithData(
            (__bridge CFDataRef)data, nil);
        CGImageRef cg = src ? CGImageSourceCreateImageAtIndex(src, 0, nil)
                            : nil;
        if (src) CFRelease(src);
        if (!cg) return nil;
        [thumbs addObject:LADecodedImage(cg)];
        CGImageRelease(cg);
    }
    return thumbs;
}
static void LATimelineSaveDisk(NSString *key, NSArray *thumbs) {
    if (!key || !thumbs.count) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = LATimelineCacheRoot();
    NSString *dir = [root stringByAppendingPathComponent:key];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                   attributes:nil error:nil];
    for (NSInteger i = 0; i < (NSInteger)thumbs.count; i++) {
        id obj = thumbs[i];
        if (![obj isKindOfClass:[UIImage class]]) continue;
        NSData *jpg = UIImageJPEGRepresentation(obj, 0.72);
        NSString *path = [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%03ld.jpg", (long)i]];
        [jpg writeToFile:path atomically:YES];
    }
    // Cap the whole strip cache at ~48MB, oldest video first.
    NSMutableArray *entries = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil]) {
        NSString *path = [root stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (![attrs[NSFileType] isEqualToString:NSFileTypeDirectory])
            continue;
        unsigned long long bytes = 0;
        for (NSString *f in [fm contentsOfDirectoryAtPath:path error:nil]) {
            NSDictionary *fa = [fm attributesOfItemAtPath:
                [path stringByAppendingPathComponent:f] error:nil];
            bytes += [fa[NSFileSize] unsignedLongLongValue];
        }
        total += bytes;
        [entries addObject:@{@"path": path, @"bytes": @(bytes),
                             @"date": attrs[NSFileModificationDate]
                                 ?: [NSDate distantPast]}];
    }
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                      NSDictionary *b) {
        return [a[@"date"] compare:b[@"date"]];
    }];
    for (NSDictionary *e in entries) {
        if (total <= 48ULL * 1024 * 1024) break;
        if ([e[@"path"] isEqualToString:dir]) continue;
        [fm removeItemAtPath:e[@"path"] error:nil];
        total -= [e[@"bytes"] unsignedLongLongValue];
    }
}

// v4.04 measured from template screenshot (1320x2868, pt=px/3):
// three mode circles 50pt diameter, centres 71pt apart, selected
// centred, 1.5pt grey ring, filled glyph ~17pt; angle number +
// yellow ring only when non-zero. Bottom floating island pill
// 217x62 (native liquid glass), item centres 48-54pt apart,
// icon glyph ~20-24pt, label native caption size, selected
// black semibold + yellow dot, others grey. Editing behaviour
// unchanged from v4.03 (crop on entry, pinch, ratio strip).

// v4.13 multi-segment video trim (preview-approved): thumbnail
// strip, yellow segment frames with end handles, white playhead.
// Empty selection = whole video. Touch routing: handles/segment
// are handled here (scroll pan disabled on touch-down).
// v4.16: the white bar is stationary in the panel (default
// centred, manually draggable to any position); the thumbnail
// strip scrolls underneath it during playback, and dragging
// the strip scrubs steplessly -- the time under the bar is the
// current time and where 开始/结束 cut. The bar itself is an
// overlay in the editor, not drawn here. A short tap on empty
// strip moves the bar there and deselects. Pinch zoom lives
// on the panel in the editor.
// v4.22: tiled backing. At max precision the strip is up to
// 8000pt wide; as one plain layer that is a single huge
// backing store (24000px at 3x) composited on every scroll /
// playback frame -- the strip juddered while playing and
// while sliding. Tiles bound the backing to the visible
// region and only visible tiles redraw on invalidation.
@interface LATimelineTiledLayer : CATiledLayer
@end
@implementation LATimelineTiledLayer
+ (CFTimeInterval)fadeDuration { return 0; }
@end
@interface LATimelineContentView : UIView
@property (nonatomic, strong) NSArray *segments; // dicts s/e seconds
@property (nonatomic, strong) NSArray *thumbs;   // UIImage or NSNull
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) double pxPerSec;
@property (nonatomic, assign) double playhead;
@property (nonatomic, assign) double pendingStart; // -1 none (v4.14 marking)
@property (nonatomic, assign) double pendingEnd;
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, weak) UIScrollView *scrollView;
@property (nonatomic, copy) void (^onSelect)(NSInteger idx);
@property (nonatomic, copy) void (^onEdge)(NSInteger idx, BOOL isStart,
                                           double target, NSInteger state);
@property (nonatomic, copy) void (^onMove)(NSInteger idx, double delta,
                                           NSInteger state);
@property (nonatomic, copy) void (^onScrub)(double time, NSInteger state);
@property (nonatomic, copy) void (^onTapEmpty)(double time, CGFloat viewportX);
@property (nonatomic, assign) NSInteger dragMode; //0 empty 1 start 2 end 3 move 4 scrub
@property (nonatomic, assign) NSInteger dragIndex;
@property (nonatomic, assign) CGPoint dragStartPt;
@property (nonatomic, assign) double dragOrigS;
@property (nonatomic, assign) double dragOrigE;
@property (nonatomic, assign) NSTimeInterval touchStart;
@property (nonatomic, assign) BOOL scrubFromEmpty; // v4.15 slider drag
@property (nonatomic, strong) NSTimer *edgeTimer;
@property (nonatomic, assign) CGFloat edgeVelocity;
@property (nonatomic, assign) CGFloat lastViewportX;
@end
@implementation LATimelineContentView
+ (Class)layerClass { return [LATimelineTiledLayer class]; }
- (instancetype)init {
    if ((self = [super init])) {
        self.backgroundColor = [UIColor clearColor];
        self.selectedIndex = -1;
        self.pendingStart = -1;
        // Resize (precision slider / pinch) redraws instead of
        // stretching the old bitmap; with tiles only the
        // visible ones actually draw.
        self.contentMode = UIViewContentModeRedraw;
        CATiledLayer *tl = (CATiledLayer *)self.layer;
        tl.tileSize = CGSizeMake(256, 128);
        tl.levelsOfDetail = 1;
        tl.levelsOfDetailBias = 0;
        tl.contentsScale = [UIScreen mainScreen].scale;
    }
    return self;
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) {
        self.layer.contentsScale = self.window.screen.scale;
        [self setNeedsDisplay];
    }
}
// v4.62: segment duration labels are semantic colours drawn
// into tiles; a trait flip must redraw them. The strip
// placeholder, outside-segment dim, yellow frames/handles
// and handle ticks sit on thumbnails/yellow and stay as-is.
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle)
        [self setNeedsDisplay];
}
- (double)timeAtX:(CGFloat)x {
    return MAX(0, MIN(self.duration, x / MAX(0.01, self.pxPerSec)));
}
- (void)stopEdgeTimer {
    [self.edgeTimer invalidate];
    self.edgeTimer = nil;
    self.edgeVelocity = 0;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    if (!newWindow) [self stopEdgeTimer]; // timer retains target
}
- (void)edgeTick {
    if (self.dragMode != 4 || !self.scrollView) { [self stopEdgeTimer]; return; }
    CGFloat vw = self.scrollView.bounds.size.width;
    CGFloat maxOff = MAX(0, self.scrollView.contentSize.width - vw);
    CGFloat off = MAX(0, MIN(maxOff,
        self.scrollView.contentOffset.x + self.edgeVelocity));
    [self.scrollView setContentOffset:CGPointMake(off, 0) animated:NO];
    if (self.onScrub)
        self.onScrub([self timeAtX:off + self.lastViewportX], 1);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint pt = [touches.anyObject locationInView:self];
    if (touches.count > 1) { // second finger: pinch takes over
        if (self.dragMode == 4 && self.onScrub)
            self.onScrub([self timeAtX:pt.x], 2);
        [self stopEdgeTimer];
        self.dragMode = 0;
        self.scrollView.panGestureRecognizer.enabled = YES;
        return;
    }
    self.dragStartPt = pt; self.touchStart = [NSDate timeIntervalSinceReferenceDate];
    self.dragMode = 0; self.dragIndex = -1; self.scrubFromEmpty = NO;
    if (pt.y < 60) {
        // handles first, selected segment wins ties
        for (NSInteger pass = 0; pass < 2 && self.dragMode == 0; pass++) {
            for (NSInteger i = 0; i < (NSInteger)self.segments.count; i++) {
                if (pass == 0 && i != self.selectedIndex) continue;
                if (pass == 1 && i == self.selectedIndex) continue;
                NSDictionary *g = self.segments[i];
                CGFloat sx = [g[@"s"] doubleValue] * self.pxPerSec;
                CGFloat ex = [g[@"e"] doubleValue] * self.pxPerSec;
                if (fabs(pt.x - sx) < 22) { self.dragMode = 1; self.dragIndex = i; }
                else if (fabs(pt.x - ex) < 22) { self.dragMode = 2; self.dragIndex = i; }
                if (self.dragMode) {
                    self.dragOrigS = [g[@"s"] doubleValue];
                    self.dragOrigE = [g[@"e"] doubleValue];
                    break;
                }
            }
        }
        if (self.dragMode == 0) {
            for (NSInteger i = 0; i < (NSInteger)self.segments.count; i++) {
                NSDictionary *g = self.segments[i];
                CGFloat sx = [g[@"s"] doubleValue] * self.pxPerSec;
                CGFloat ex = [g[@"e"] doubleValue] * self.pxPerSec;
                if (pt.x > sx && pt.x < ex) {
                    self.dragMode = 3; self.dragIndex = i;
                    self.dragOrigS = [g[@"s"] doubleValue];
                    self.dragOrigE = [g[@"e"] doubleValue];
                    break;
                }
            }
        }
        // v4.16: empty strip keeps the scroll pan enabled --
        // dragging the thumbnail strip scrolls it under the
        // stationary white bar and scrubs (editor delegate).
    }
    if (self.dragMode != 0) {
        self.scrollView.panGestureRecognizer.enabled = NO;
        if (self.dragMode == 3 && self.onSelect) self.onSelect(self.dragIndex);
        if ((self.dragMode == 1 || self.dragMode == 2) && self.onEdge)
            self.onEdge(self.dragIndex, self.dragMode == 1,
                        self.dragMode == 1 ? self.dragOrigS : self.dragOrigE, 0);
        if (self.dragMode == 3 && self.onMove) self.onMove(self.dragIndex, 0, 0);
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.dragMode == 0) return;
    CGPoint pt = [touches.anyObject locationInView:self];
    double dt = (pt.x - self.dragStartPt.x) / MAX(0.01, self.pxPerSec);
    if (self.dragMode == 1 && self.onEdge)
        self.onEdge(self.dragIndex, YES, self.dragOrigS + dt, 1);
    else if (self.dragMode == 2 && self.onEdge)
        self.onEdge(self.dragIndex, NO, self.dragOrigE + dt, 1);
    else if (self.dragMode == 3 && self.onMove)
        self.onMove(self.dragIndex, dt, 1);
}
- (void)endTouch:(NSSet<UITouch *> *)touches cancelled:(BOOL)cancelled {
    CGPoint pt = [touches.anyObject locationInView:self];
    [self stopEdgeTimer];
    if (self.dragMode == 1 || self.dragMode == 2) {
        if (self.onEdge) self.onEdge(self.dragIndex, self.dragMode == 1, 0, 2);
    } else if (self.dragMode == 3) {
        if (self.onMove) self.onMove(self.dragIndex, 0, 2);
    } else if (self.dragMode == 0) {
        // Short tap on empty strip: move the white bar to the
        // tapped position (its time becomes current) and
        // deselect. A real drag is taken over by the scroll
        // pan and arrives here as cancelled, so no tap fires.
        if (!cancelled && pt.y < 60 &&
            hypot(pt.x - self.dragStartPt.x, pt.y - self.dragStartPt.y) < 10 &&
            [NSDate timeIntervalSinceReferenceDate] - self.touchStart < 0.4 &&
            self.onTapEmpty) {
            CGFloat pad = self.scrollView.bounds.size.width / 2;
            self.onTapEmpty([self timeAtX:pt.x],
                pad + pt.x - self.scrollView.contentOffset.x);
        }
    }
    self.dragMode = 0;
    self.scrubFromEmpty = NO;
    self.scrollView.panGestureRecognizer.enabled = YES;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self endTouch:touches cancelled:NO];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self endTouch:touches cancelled:YES];
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat W = self.bounds.size.width;
    CGRect strip = CGRectMake(0, 10, W, 44);
    [[UIColor colorWithWhite:0.45 alpha:0.35] setFill];
    CGContextFillRect(ctx, strip);
    NSInteger n = self.thumbs.count;
    if (n > 0) {
        CGFloat tw = W / n;
        for (NSInteger i = 0; i < n; i++) {
            CGRect cell = CGRectMake(i * tw, 10, tw + 1, 44);
            if (!CGRectIntersectsRect(cell, rect)) continue;
            id obj = self.thumbs[i];
            if (![obj isKindOfClass:[UIImage class]]) continue;
            UIImage *img = obj;
            CGContextSaveGState(ctx);
            CGContextClipToRect(ctx, cell);
            CGFloat k = MAX(cell.size.width / MAX(1, img.size.width),
                            cell.size.height / MAX(1, img.size.height));
            CGSize ds = CGSizeMake(img.size.width * k, img.size.height * k);
            [img drawInRect:CGRectMake(CGRectGetMidX(cell) - ds.width / 2,
                                       CGRectGetMidY(cell) - ds.height / 2,
                                       ds.width, ds.height)];
            CGContextRestoreGState(ctx);
        }
    }
    // dim everything outside the chosen segments
    if (self.segments.count) {
        [[UIColor colorWithWhite:0 alpha:0.38] setFill];
        double cursor = 0;
        for (NSDictionary *g in self.segments) {
            double gs = [g[@"s"] doubleValue], ge = [g[@"e"] doubleValue];
            if (gs > cursor)
                CGContextFillRect(ctx, CGRectMake(cursor * self.pxPerSec, 10,
                    (gs - cursor) * self.pxPerSec, 44));
            cursor = MAX(cursor, ge);
        }
        if (cursor < self.duration)
            CGContextFillRect(ctx, CGRectMake(cursor * self.pxPerSec, 10,
                (self.duration - cursor) * self.pxPerSec, 44));
    }
    for (NSInteger i = 0; i < (NSInteger)self.segments.count; i++) {
        NSDictionary *g = self.segments[i];
        double gs = [g[@"s"] doubleValue], ge = [g[@"e"] doubleValue];
        CGFloat x = gs * self.pxPerSec, w = MAX(4, (ge - gs) * self.pxPerSec);
        BOOL sel = i == self.selectedIndex;
        UIBezierPath *frame = [UIBezierPath bezierPathWithRoundedRect:
            CGRectMake(x, 8, w, 48) cornerRadius:8];
        [[UIColor systemYellowColor] setStroke];
        frame.lineWidth = sel ? 3 : 2;
        [frame stroke];
        for (int e = 0; e < 2; e++) {
            CGFloat cx = e == 0 ? x : x + w;
            UIBezierPath *h = [UIBezierPath bezierPathWithRoundedRect:
                CGRectMake(cx - 7, 13, 14, 38) cornerRadius:7];
            [[UIColor systemYellowColor] setFill];
            [h fill];
            [[UIColor colorWithWhite:0 alpha:0.55] setStroke];
            UIBezierPath *tick = [UIBezierPath bezierPath];
            [tick moveToPoint:CGPointMake(cx, 26)];
            [tick addLineToPoint:CGPointMake(cx, 38)];
            tick.lineWidth = 1.6;
            [tick stroke];
        }
        if (w >= 30 || sel) {
            NSString *txt = [NSString stringWithFormat:@"%.1fs", ge - gs];
            NSDictionary *attr = @{
                NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:11
                    weight:sel ? UIFontWeightSemibold : UIFontWeightRegular],
                NSForegroundColorAttributeName: sel ? [UIColor labelColor]
                                                    : [UIColor secondaryLabelColor]};
            CGSize ts = [txt sizeWithAttributes:attr];
            [txt drawAtPoint:CGPointMake(x + (w - ts.width) / 2, 58)
              withAttributes:attr];
        }
    }
    // v4.14: segment being marked (开始 tapped, not yet 结束):
    // translucent yellow span from the start mark to the playhead.
    if (self.pendingStart >= 0) {
        double ps = MIN(self.pendingStart, self.pendingEnd);
        double pe = MAX(self.pendingStart, self.pendingEnd);
        CGFloat x = ps * self.pxPerSec;
        CGFloat w = MAX(3, (pe - ps) * self.pxPerSec);
        UIBezierPath *pend = [UIBezierPath bezierPathWithRoundedRect:
            CGRectMake(x, 8, w, 48) cornerRadius:8];
        [[[UIColor systemYellowColor] colorWithAlphaComponent:0.35] setFill];
        [pend fill];
        [[UIColor systemYellowColor] setStroke];
        pend.lineWidth = 2;
        [pend stroke];
        CGFloat sx = self.pendingStart * self.pxPerSec;
        UIBezierPath *h = [UIBezierPath bezierPathWithRoundedRect:
            CGRectMake(sx - 7, 13, 14, 38) cornerRadius:7];
        [[UIColor systemYellowColor] setFill];
        [h fill];
    }
    // White bar drawn by the editor as a stationary overlay.
}
@end


// v4.31: video crop gains the three angle circles. An affine
// layer instruction cannot express straighten-into-bounding-box
// plus the vertical/horizontal perspective quad, so when any
// angle is non-zero export runs through this compositor: the
// same canvas geometry as the preview (preferred -> rotate/flip
// into the bounding-box canvas -> perspective quad -> crop),
// composited over white so the border matches the preview.
@interface LAAngleVideoInstruction : AVMutableVideoCompositionInstruction
@property (nonatomic, assign) CGAffineTransform sourceTransform; // UIKit coords, source px -> canvas px
@property (nonatomic, assign) CGSize canvasSize;
@property (nonatomic, assign) CGRect cropRect; // canvas px
@property (nonatomic, assign) CGFloat vertTilt;
@property (nonatomic, assign) CGFloat horizTilt;
@end
@implementation LAAngleVideoInstruction
- (NSArray<NSValue *> *)requiredSourceTrackIDs {
    NSMutableArray *ids = [NSMutableArray array];
    for (AVVideoCompositionLayerInstruction *l in self.layerInstructions)
        [ids addObject:@(l.trackID)];
    return ids;
}
- (id)copyWithZone:(NSZone *)zone {
    LAAngleVideoInstruction *c = [super copyWithZone:zone];
    c.sourceTransform = self.sourceTransform;
    c.canvasSize = self.canvasSize;
    c.cropRect = self.cropRect;
    c.vertTilt = self.vertTilt;
    c.horizTilt = self.horizTilt;
    return c;
}
@end

@interface LAAngleVideoCompositor : NSObject <AVVideoCompositing>
@property (nonatomic, strong) AVVideoCompositionRenderContext *renderContext;
@property (nonatomic, strong) CIContext *ciContext;
@end
@implementation LAAngleVideoCompositor
- (NSDictionary *)sourcePixelBufferAttributes {
    return @{(id)kCVPixelBufferPixelFormatTypeKey:
        @[@(kCVPixelFormatType_32BGRA)]};
}
- (NSDictionary *)requiredPixelBufferAttributesForRenderContext {
    return @{(id)kCVPixelBufferPixelFormatTypeKey:
        @(kCVPixelFormatType_32BGRA)};
}
- (void)renderContextChanged:(AVVideoCompositionRenderContext *)ctx {
    self.renderContext = ctx;
    if (!self.ciContext)
        self.ciContext = [CIContext contextWithOptions:
            @{kCIContextWorkingColorSpace: [NSNull null]}];
}
- (void)cancelAllPendingVideoCompositionRequests {}
- (void)startVideoCompositionRequest:(AVAsynchronousVideoCompositionRequest *)request {
    LAAngleVideoInstruction *ins =
        (LAAngleVideoInstruction *)request.videoCompositionInstruction;
    CVPixelBufferRef src = [request sourceFrameByTrackID:
        ins.layerInstructions.firstObject.trackID];
    CVPixelBufferRef out = [self.renderContext newPixelBuffer];
    if (!src || !out) {
        if (out) CVPixelBufferRelease(out);
        [request finishWithError:[NSError errorWithDomain:@"LAEditor"
            code:1 userInfo:nil]];
        return;
    }
    CIImage *img = [CIImage imageWithCVPixelBuffer:src];
    // UIKit (top-left, y down) -> Core Image (bottom-left, y up):
    // conjugate the affine by the source-height flip, then the
    // canvas-height flip is folded into the quad/crop below by
    // rendering the crop rect flipped. Simpler: build the whole
    // mapping in CI coords directly.
    CGFloat srcH = CVPixelBufferGetHeight(src);
    CGFloat canvasW = ins.canvasSize.width, canvasH = ins.canvasSize.height;
    CGAffineTransform flipSrc = CGAffineTransformMake(1, 0, 0, -1, 0, srcH);
    CGAffineTransform flipCanvas = CGAffineTransformMake(1, 0, 0, -1, 0, canvasH);
    CGAffineTransform t = CGAffineTransformConcat(flipSrc,
        CGAffineTransformConcat(ins.sourceTransform, flipCanvas));
    img = [img imageByApplyingTransform:t];
    if (ins.vertTilt != 0 || ins.horizTilt != 0) {
        CGFloat vx = ins.vertTilt * 0.004 * canvasW;
        CGFloat hy = ins.horizTilt * 0.004 * canvasH;
        CIFilter *f = [CIFilter filterWithName:@"CIPerspectiveTransform"];
        [f setValue:img forKey:kCIInputImageKey];
        [f setValue:[CIVector vectorWithX:vx Y:canvasH + hy]
             forKey:@"inputTopLeft"];
        [f setValue:[CIVector vectorWithX:canvasW - vx Y:canvasH - hy]
             forKey:@"inputTopRight"];
        [f setValue:[CIVector vectorWithX:-vx Y:-hy]
             forKey:@"inputBottomLeft"];
        [f setValue:[CIVector vectorWithX:canvasW + vx Y:hy]
             forKey:@"inputBottomRight"];
        img = f.outputImage;
    }
    CGRect crop = ins.cropRect;
    CGRect ciCrop = CGRectMake(crop.origin.x,
        canvasH - crop.origin.y - crop.size.height,
        crop.size.width, crop.size.height);
    CIImage *white = [[CIImage imageWithColor:[CIColor whiteColor]]
        imageByCroppingToRect:ciCrop];
    img = [[img imageByCroppingToRect:ciCrop]
        imageByCompositingOverImage:white];
    // Shift the crop to the render origin.
    img = [img imageByApplyingTransform:
        CGAffineTransformMakeTranslation(-ciCrop.origin.x, -ciCrop.origin.y)];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    [self.ciContext render:img toCVPixelBuffer:out
        bounds:CGRectMake(0, 0, crop.size.width, crop.size.height)
        colorSpace:cs];
    CGColorSpaceRelease(cs);
    [request finishWithComposedVideoFrame:out];
    CVPixelBufferRelease(out);
}
@end

@interface LAEditorViewController () <UIScrollViewDelegate>
@property (nonatomic, strong) NSURL *sourceURL;
@property (nonatomic, assign) BOOL traitRefreshScheduled; // v5.25
@property (nonatomic, assign) BOOL isVideo;
@property (nonatomic, strong) UIView *mediaWrap;
@property (nonatomic, strong) UIView *clipView;
// v4.23 canvas stack: clipView (output rect, white) >
// canvasView (pinch zoom of the whole final canvas, image) >
// whiteView (white border) + perspView (homography, clips to
// the quad) > mediaWrap (quarter/straighten/flip).
@property (nonatomic, strong) UIView *canvasView;
@property (nonatomic, strong) UIView *whiteView;
@property (nonatomic, strong) UIView *perspView;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UIView *cropOverlay;
@property (nonatomic, strong) UIButton *doneBtn;
@property (nonatomic, assign) BOOL doneLongPressFired; // v4.65
@property (nonatomic, strong) UILabel *angleLabel;
@property (nonatomic, strong) UISlider *angleSlider;
@property (nonatomic, strong) UILabel *trimTimeLabel;
@property (nonatomic, strong) UISlider *precisionSlider; // v4.17 stepless timeline zoom
@property (nonatomic, strong) LASpeedControl *speedControl; // v4.97
@property (nonatomic, assign) double speed; // v4.97 0.1-5, 1 = passthrough
@property (nonatomic, assign) BOOL exportInFlight; // v4.98
@property (nonatomic, assign) BOOL exportCancelled; // v4.98
@property (nonatomic, strong) AVAssetExportSession *exportSession; // v4.98
@property (nonatomic, strong) LAProgressHUD *exportHUD; // v5.03
@property (nonatomic, strong) NSTimer *exportTimer; // v5.03
@property (nonatomic, assign) double exportBase; // v5.03 segment offset
@property (nonatomic, assign) double exportSpan; // v5.03 segment share
@property (nonatomic, strong) UIButton *exportBtn;
@property (nonatomic, strong) UIButton *playPauseBtn;
@property (nonatomic, assign) BOOL userPaused; // v4.15 explicit pause
@property (nonatomic, strong) UIButton *startEndBtn;
// v4.18: glyphs live in overlays ABOVE the glass. A UIButton's
// own imageView is refracted by the glass subview (pause bars /
// record circle blown up into distorted blobs, screenshot
// 2026-12-21); foreground overlays are not.
@property (nonatomic, strong) UIImageView *playPauseIcon;
@property (nonatomic, strong) UIStackView *startEndStack;
@property (nonatomic, strong) UIImageView *startEndIcon;
@property (nonatomic, strong) UILabel *startEndLabel;
@property (nonatomic, strong) UIButton *deleteSegmentBtn;
@property (nonatomic, assign) BOOL marking; // v4.14 开始 tapped, awaiting 结束
@property (nonatomic, assign) double markStart;
@property (nonatomic, assign) BOOL scrubDrag; // dragging on the video frame
@property (nonatomic, assign) double scrubDragStartTime;
@property (nonatomic, assign) double scrubLatest;
@property (nonatomic, assign) BOOL scrubInFlight;
@property (nonatomic, assign) BOOL scrubPending;
@property (nonatomic, strong) UILabel *bubbleLabel;
@property (nonatomic, strong) UIScrollView *timelineScroll;
@property (nonatomic, strong) UIView *playheadBar; // v4.16 stationary white bar
@property (nonatomic, assign) CGFloat barX; // bar centre in scroll viewport, -1 unset
@property (nonatomic, assign) CGFloat barDragStartX;
@property (nonatomic, assign) BOOL barDragging;
@property (nonatomic, assign) BOOL stripScrubbing; // dragging thumbnail strip
@property (nonatomic, strong) LATimelineContentView *timelineContent;
@property (nonatomic, strong) NSMutableArray *thumbSlots; // v4.20
@property (nonatomic, strong) NSMutableIndexSet *thumbExact;
@property (nonatomic, strong) NSMutableArray *thumbGenerators;
@property (nonatomic, assign) NSInteger thumbLoadToken;
@property (nonatomic, copy) NSString *thumbMemoryKey;
@property (nonatomic, copy) NSString *thumbDiskKey;
@property (nonatomic, strong) NSMutableArray *segments;
@property (nonatomic, assign) NSInteger selectedSegment;
@property (nonatomic, assign) double playheadTime;
@property (nonatomic, assign) double lastPlayTime;
@property (nonatomic, assign) double pxPerSec;
@property (nonatomic, assign) double pinchStartPPS;
@property (nonatomic, assign) BOOL timelineDragging;
@property (nonatomic, assign) double lastDrawnPlayhead;
@property (nonatomic, assign) BOOL precisionDefaulted; // v4.28 slider starts middle
@property (nonatomic, strong) CADisplayLink *stripLink; // v4.22 per-frame strip sync
@property (nonatomic, assign) double tickPlayhead; // interpolation base
@property (nonatomic, assign) NSTimeInterval tickTimestamp;
@property (nonatomic, assign) NSInteger lastLabelTenth;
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
@property (nonatomic, assign) BOOL pendingOverwrite; // v4.33
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) NSInteger dragMode; // 0 none 1 move 2..5 corners
@property (nonatomic, assign) CGPoint dragStart;
@property (nonatomic, assign) CGRect dragCrop;
@property (nonatomic, strong) id timeObserver;
@property (nonatomic, strong) UIImageView *ambientView;
@property (nonatomic, strong) NSMutableArray<UIButton *> *modeBtns;
@property (nonatomic, strong) UIView *selDot;
@property (nonatomic, strong) UIScrollView *ratioStrip;
@property (nonatomic, strong) UIVisualEffectView *ratioBar;
@property (nonatomic, strong) UIVisualEffectView *inpaintBar; // v5.04
@property (nonatomic, strong) LAInpaintOverlay *inpaintOverlay; // v5.04
@property (nonatomic, strong) UIImage *inpaintedImage; // v5.04 full-res result
@property (nonatomic, strong) LAProgressHUD *inpaintHUD; // v5.04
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
@property (nonatomic, assign) NSInteger rotateGen; // v4.28 continuous taps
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
        _sourceURL = url; _isVideo = isVideo; _overwriteEnabled = YES;
        _cropNorm = CGRectMake(0, 0, 1, 1); _contentScale = 1;
        _toolBtns = [NSMutableArray array]; _modeBtns = [NSMutableArray array]; _selTool = 0; // v4.89 image crop/flip/rotate, video duration/crop/flip/rotate
        _segments = [NSMutableArray array]; _selectedSegment = -1; _speed = 1.0;
        _barX = -1; _lastLabelTenth = -1;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}
- (void)dealloc {
    [_stripLink invalidate];
    if (_timeObserver) [_player removeTimeObserver:_timeObserver];
    [_player pause];
    for (AVAssetImageGenerator *gen in _thumbGenerators)
        [gen cancelAllCGImageGeneration];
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
- (void)addGlassToButton:(UIButton *)b radius:(CGFloat)radius {
    // v4.17: 开始/暂停/导出 on liquid glass from the global
    // factory, so they follow the clear/regular glass switch.
    b.backgroundColor = [UIColor clearColor];
    b.layer.cornerRadius = radius;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    UIVisualEffectView *g = LAGlassView(radius, YES);
    g.userInteractionEnabled = NO;
    g.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                         UIViewAutoresizingFlexibleHeight;
    [b insertSubview:g atIndex:0];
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
    // v4.62: global appearance, not the viewer's backdrop pin.
    // v5.39: only write on change (trait-token crash guard).
    if (self.overrideUserInterfaceStyle != LAGlobalInterfaceStyle())
        self.overrideUserInterfaceStyle = LAGlobalInterfaceStyle();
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
    // thin material over the enlarged ambient image (v4.62:
    // trait-following material, not the Light variant; the
    // light trait renders the identical light material). (The
    // v4.05 removal was a wrong suspect; the flash-exit was
    // the setRatioOpen: recursion, fixed in v4.07.)
    UIVisualEffectView *wash = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
    wash.tag = 98; wash.userInteractionEnabled = NO;
    [self.view addSubview:wash];
    self.clipView = [[UIView alloc] init];
    self.clipView.clipsToBounds = YES;
    // White canvas is export content, not chrome: preview
    // white border == exported white border in both
    // appearances (whiteView below, export fills). Kept.
    self.clipView.backgroundColor = [UIColor whiteColor];
    [self.view addSubview:self.clipView];
    self.canvasView = [[UIView alloc] init];
    self.canvasView.backgroundColor = [UIColor clearColor];
    self.canvasView.clipsToBounds = NO;
    [self.clipView addSubview:self.canvasView];
    self.whiteView = [[UIView alloc] init];
    self.whiteView.backgroundColor = [UIColor whiteColor];
    self.whiteView.userInteractionEnabled = NO;
    [self.canvasView addSubview:self.whiteView];
    self.perspView = [[UIView alloc] init];
    self.perspView.backgroundColor = [UIColor clearColor];
    self.perspView.clipsToBounds = YES;
    [self.canvasView addSubview:self.perspView];
    self.mediaWrap = [[UIView alloc] init];
    self.mediaWrap.clipsToBounds = NO;
    [self.perspView addSubview:self.mediaWrap];
    if (self.isVideo) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.sourceURL options:nil];
        self.duration = CMTimeGetSeconds(asset.duration);
        if (!isfinite(self.duration) || self.duration <= 0) self.duration = 1;
        self.player = [AVPlayer playerWithURL:self.sourceURL];
        self.player.muted = YES;
        // v4.28: entering video edit stops playback; the
        // play/pause button shows ▶ until the user plays.
        self.userPaused = YES;
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        [self.mediaWrap.layer addSublayer:self.playerLayer];
        __weak typeof(self) ws = self;
        self.timeObserver = [self.player addPeriodicTimeObserverForInterval:
            CMTimeMake(1, 20) queue:dispatch_get_main_queue()
            usingBlock:^(CMTime t) { [ws playbackTick:CMTimeGetSeconds(t)]; }];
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
    // v4.65: tap 完成 overwrites the original, long-press
    // 完成 saves a copy; no save menu. The long press fires
    // on Began and sets doneLongPressFired so the touch-up
    // click that follows is swallowed (no double save).
    // Touch-down clears the flag for the next press. In the
    // red 复原 state dirty is NO, so the long press is inert
    // and only the tap-to-revert path runs.
    [self.doneBtn addTarget:self action:@selector(doneTouchDown)
           forControlEvents:UIControlEventTouchDown];
    // v4.66: press-and-hold enlarge feedback on 完成 only
    // (measured from system Photos: ~1.30x, ~0.15s to settle,
    // slight overshoot). Resting size unchanged; release
    // springs back. Cancel button untouched.
    [self.doneBtn addTarget:self action:@selector(donePressIn)
           forControlEvents:UIControlEventTouchDragEnter];
    [self.doneBtn addTarget:self action:@selector(donePressOut)
           forControlEvents:UIControlEventTouchUpInside |
                            UIControlEventTouchUpOutside |
                            UIControlEventTouchCancel |
                            UIControlEventTouchDragExit];
    UILongPressGestureRecognizer *doneLP =
        [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(doneLongPress:)];
    doneLP.minimumPressDuration = 0.45;
    [self.doneBtn addGestureRecognizer:doneLP];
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
        // v4.62: ring/fill flip with the trait (light values
        // are the v4.09 literals). Border goes through
        // LASetDynamicBorderColor + refreshModeCircles on
        // trait change: a CGColor snapshot alone would stick.
        LASetDynamicBorderColor(b, LADynamicColor(
            [UIColor colorWithWhite:0 alpha:0.33],
            [UIColor colorWithWhite:1 alpha:0.38]));
        // v4.09 fig1 style: plain light fill + thin grey ring,
        // small glyph. Glass here refracted the glyph huge and
        // thickened the ring (fig2), so no glass on the circles.
        b.backgroundColor = LADynamicColor(
            [UIColor colorWithWhite:1 alpha:0.55],
            [UIColor colorWithWhite:0 alpha:0.45]);
        // v4.31: the value lives in its own label above the
        // button (benchmark: number stays visible while the
        // ruler is dragged; the UIButton title vanished
        // mid-adjust on device).
        UILabel *val = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 50, 50)];
        val.tag = 410; val.hidden = YES;
        val.font = [UIFont monospacedDigitSystemFontOfSize:15
            weight:UIFontWeightMedium];
        val.textColor = [UIColor labelColor];
        val.textAlignment = NSTextAlignmentCenter;
        val.userInteractionEnabled = NO;
        [b addSubview:val];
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
    [self updateAngleControlsVisibility];

    self.trimBox = [[UIView alloc] init]; self.trimBox.tag = 111;
    [self.view addSubview:self.trimBox];
    UIVisualEffectView *trimGlass = LAGlassView(24, NO);
    trimGlass.tag = 112; trimGlass.userInteractionEnabled = NO;
    trimGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
    [self.trimBox addSubview:trimGlass];
    self.trimTimeLabel = [[UILabel alloc] init];
    self.trimTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:13
        weight:UIFontWeightMedium];
    self.trimTimeLabel.textColor = [UIColor secondaryLabelColor];
    [self.trimBox addSubview:self.trimTimeLabel];
    // v4.17: position 5 text removed; a stepless precision
    // slider (timeline zoom, px/sec) sits there instead.
    self.precisionSlider = [[UISlider alloc] init];
    self.precisionSlider.minimumValue = 0;
    self.precisionSlider.maximumValue = 1;
    self.precisionSlider.value = 0.5; // v4.28: default middle
    self.precisionSlider.continuous = YES;
    self.precisionSlider.minimumTrackTintColor = [UIColor systemYellowColor];
    self.precisionSlider.accessibilityLabel = @"视频精度";
    [self.precisionSlider addTarget:self action:@selector(precisionChanged:)
        forControlEvents:UIControlEventValueChanged];
    [self.trimBox addSubview:self.precisionSlider];
    // v4.14: top-right of the trim panel is 导出 (was +片段);
    // segment marking moved to the 开始/结束 button centred
    // below the video frame.
    self.exportBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.exportBtn setTitle:@"导出" forState:UIControlStateNormal];
    self.exportBtn.titleLabel.font = [UIFont systemFontOfSize:14
        weight:UIFontWeightSemibold];
    [self.exportBtn setTitleColor:[UIColor labelColor]
        forState:UIControlStateNormal];
    [self addGlassToButton:self.exportBtn radius:22];
    self.exportBtn.accessibilityLabel = @"导出";
    [self.exportBtn addTarget:self action:@selector(exportTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.trimBox addSubview:self.exportBtn];
    self.startEndBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self addGlassToButton:self.startEndBtn radius:22];
    self.startEndIcon = [[UIImageView alloc] init];
    self.startEndIcon.contentMode = UIViewContentModeCenter;
    self.startEndIcon.tintColor = [UIColor labelColor];
    [self.startEndIcon.widthAnchor constraintEqualToConstant:20].active = YES;
    [self.startEndIcon.heightAnchor constraintEqualToConstant:20].active = YES;
    self.startEndLabel = [[UILabel alloc] init];
    self.startEndLabel.text = @"开始";
    self.startEndLabel.font = [UIFont systemFontOfSize:15
        weight:UIFontWeightSemibold];
    self.startEndLabel.textColor = [UIColor labelColor];
    self.startEndStack = [[UIStackView alloc]
        initWithArrangedSubviews:@[self.startEndIcon, self.startEndLabel]];
    self.startEndStack.axis = UILayoutConstraintAxisHorizontal;
    self.startEndStack.alignment = UIStackViewAlignmentCenter;
    self.startEndStack.spacing = 6;
    self.startEndStack.userInteractionEnabled = NO;
    self.startEndStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.startEndBtn addSubview:self.startEndStack];
    [self.startEndStack.centerXAnchor
        constraintEqualToAnchor:self.startEndBtn.centerXAnchor].active = YES;
    [self.startEndStack.centerYAnchor
        constraintEqualToAnchor:self.startEndBtn.centerYAnchor].active = YES;
    self.startEndBtn.accessibilityLabel = @"开始选段";
    self.startEndBtn.hidden = !self.isVideo;
    [self.startEndBtn addTarget:self action:@selector(startEndTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.startEndBtn addTarget:self action:@selector(glassBtnDown:)
        forControlEvents:UIControlEventTouchDown];
    [self.startEndBtn addTarget:self action:@selector(glassBtnUp:)
        forControlEvents:UIControlEventTouchUpInside |
                         UIControlEventTouchUpOutside |
                         UIControlEventTouchCancel];
    [self.trimBox addSubview:self.startEndBtn];
    [self refreshStartEndBtn];
    // v4.15: play/pause round button left of 开始/结束, same
    // black style; the pair is centred as one group in layout.
    self.playPauseBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self addGlassToButton:self.playPauseBtn radius:22];
    self.playPauseIcon = [[UIImageView alloc] init];
    self.playPauseIcon.contentMode = UIViewContentModeCenter;
    self.playPauseIcon.tintColor = [UIColor labelColor];
    self.playPauseIcon.userInteractionEnabled = NO;
    self.playPauseIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [self.playPauseBtn addSubview:self.playPauseIcon];
    [self.playPauseIcon.centerXAnchor
        constraintEqualToAnchor:self.playPauseBtn.centerXAnchor].active = YES;
    [self.playPauseIcon.centerYAnchor
        constraintEqualToAnchor:self.playPauseBtn.centerYAnchor].active = YES;
    [self.playPauseIcon.widthAnchor constraintEqualToConstant:22].active = YES;
    [self.playPauseIcon.heightAnchor constraintEqualToConstant:22].active = YES;
    self.playPauseBtn.hidden = !self.isVideo;
    [self.playPauseBtn addTarget:self action:@selector(playPauseTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.playPauseBtn addTarget:self action:@selector(glassBtnDown:)
        forControlEvents:UIControlEventTouchDown];
    [self.playPauseBtn addTarget:self action:@selector(glassBtnUp:)
        forControlEvents:UIControlEventTouchUpInside |
                         UIControlEventTouchUpOutside |
                         UIControlEventTouchCancel];
    [self.trimBox addSubview:self.playPauseBtn];
    [self refreshPlayPauseBtn];
    self.timelineScroll = [[UIScrollView alloc] init];
    self.timelineScroll.showsHorizontalScrollIndicator = NO;
    self.timelineScroll.delaysContentTouches = NO;
    self.timelineScroll.bounces = NO;
    self.timelineScroll.delegate = self;
    self.timelineScroll.panGestureRecognizer.maximumNumberOfTouches = 1;
    [self.trimBox addSubview:self.timelineScroll];
    // v4.97: speed row under the timeline, pill unchanged.
    self.speedControl = [[LASpeedControl alloc] init];
    [self.speedControl addTarget:self action:@selector(speedChanged:)
        forControlEvents:UIControlEventValueChanged];
    [self.trimBox addSubview:self.speedControl];
    // v4.16 stationary white bar: fixed in the panel while the
    // strip scrolls under it; drag it to move its position.
    // 44pt wide hit area, 2pt white line + 12pt dot on top.
    self.playheadBar = [[UIView alloc] init];
    self.playheadBar.backgroundColor = [UIColor clearColor];
    self.playheadBar.accessibilityLabel = @"播放位置白条，可拖动";
    UIView *barLine = [[UIView alloc] init];
    barLine.tag = 301;
    barLine.backgroundColor = [UIColor whiteColor];
    barLine.layer.shadowColor = [UIColor blackColor].CGColor;
    barLine.layer.shadowOpacity = 0.35;
    barLine.layer.shadowRadius = 3;
    barLine.layer.shadowOffset = CGSizeMake(0, 1);
    barLine.userInteractionEnabled = NO;
    [self.playheadBar addSubview:barLine];
    UIView *barDot = [[UIView alloc] init];
    barDot.tag = 302;
    barDot.backgroundColor = [UIColor whiteColor];
    barDot.layer.cornerRadius = 6;
    barDot.layer.shadowColor = [UIColor blackColor].CGColor;
    barDot.layer.shadowOpacity = 0.35;
    barDot.layer.shadowRadius = 3;
    barDot.layer.shadowOffset = CGSizeMake(0, 1);
    barDot.userInteractionEnabled = NO;
    [self.playheadBar addSubview:barDot];
    UIPanGestureRecognizer *barPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(playheadBarPan:)];
    [self.playheadBar addGestureRecognizer:barPan];
    [self.trimBox addSubview:self.playheadBar];
    self.timelineContent = [[LATimelineContentView alloc] init];
    self.timelineContent.scrollView = self.timelineScroll;
    self.timelineContent.duration = self.duration;
    [self.timelineScroll addSubview:self.timelineContent];
    __weak typeof(self) weakSelf = self;
    self.timelineContent.onSelect = ^(NSInteger idx) {
        [weakSelf selectSegment:idx seek:YES];
    };
    self.timelineContent.onEdge = ^(NSInteger idx, BOOL isStart,
                                     double target, NSInteger state) {
        [weakSelf segmentEdge:idx isStart:isStart target:target state:state];
    };
    self.timelineContent.onMove = ^(NSInteger idx, double delta, NSInteger state) {
        [weakSelf segmentMove:idx delta:delta state:state];
    };
    self.timelineContent.onScrub = ^(double time, NSInteger state) {
        [weakSelf timelineScrub:time state:state];
    };
    self.timelineContent.onTapEmpty = ^(double time, CGFloat viewportX) {
        weakSelf.selectedSegment = -1;
        CGFloat vw = weakSelf.timelineScroll.bounds.size.width;
        weakSelf.barX = MAX(0, MIN(vw, viewportX));
        [weakSelf layoutPlayheadBar];
        [weakSelf seekPlayhead:time exact:YES];
        [weakSelf resumePlaybackIfWanted];
        [weakSelf updateTimelineUI];
    };
    self.bubbleLabel = [[UILabel alloc] init];
    self.bubbleLabel.font = [UIFont monospacedDigitSystemFontOfSize:12
        weight:UIFontWeightMedium];
    // Time bubble: black pill/white text in light (unchanged),
    // inverted in dark so it reads on the dark trim panel.
    self.bubbleLabel.textColor = LADynamicColor(
        [UIColor whiteColor], [UIColor blackColor]);
    self.bubbleLabel.textAlignment = NSTextAlignmentCenter;
    self.bubbleLabel.backgroundColor = LADynamicColor(
        [UIColor colorWithWhite:0 alpha:0.85],
        [UIColor colorWithWhite:1 alpha:0.92]);
    self.bubbleLabel.layer.cornerRadius = 12;
    self.bubbleLabel.layer.cornerCurve = kCACornerCurveContinuous;
    self.bubbleLabel.clipsToBounds = YES;
    self.bubbleLabel.hidden = YES;
    [self.trimBox addSubview:self.bubbleLabel];
    UIPinchGestureRecognizer *tpinch = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(timelinePinch:)];
    [self.trimBox addGestureRecognizer:tpinch];
    self.deleteSegmentBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.deleteSegmentBtn setTitle:@"删除" forState:UIControlStateNormal];
    self.deleteSegmentBtn.titleLabel.font = [UIFont systemFontOfSize:15
        weight:UIFontWeightSemibold];
    [self.deleteSegmentBtn setTitleColor:[UIColor whiteColor]
        forState:UIControlStateNormal];
    self.deleteSegmentBtn.backgroundColor = [UIColor systemRedColor];
    self.deleteSegmentBtn.layer.cornerRadius = 18;
    self.deleteSegmentBtn.layer.cornerCurve = kCACornerCurveContinuous;
    self.deleteSegmentBtn.accessibilityLabel = @"删除片段";
    self.deleteSegmentBtn.hidden = YES;
    [self.deleteSegmentBtn addTarget:self action:@selector(deleteSegmentTapped)
        forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.deleteSegmentBtn];
    self.trimBox.hidden = !self.isVideo;
    if (self.isVideo) [self loadTimelineThumbs];
    [self updateTimelineUI];

    // Bottom tool pill on native glass.
    UIVisualEffectView *pill = LAGlassView(31, YES);
    pill.tag = 120;
    [self.view addSubview:pill];
    // v4.30 user order: image ratio/crop/flip/rotate.
    // v4.46: video duration/crop/ratio/flip/rotate -- ratio
    // sits in the middle of the pill, same sheet as image.
    NSArray *tools = self.isVideo
        ? @[@[@"时长", @"timeline.selection"], @[@"裁切", @"crop"],
            @[@"去水印", @"wand.and.stars"],
            @[@"加水印", @"drop.fill"],
            @[@"翻转", @"arrow.left.and.right.righttriangle.left.righttriangle.right"],
            @[@"旋转", @"rotate.left"]]
        : @[@[@"裁切", @"crop"], @[@"去水印", @"wand.and.stars"],
            @[@"加水印", @"drop.fill"],
            @[@"翻转", @"arrow.left.and.right.righttriangle.left.righttriangle.right"],
            @[@"旋转", @"rotate.left"]];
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
    // v4.89: ratio lives inside crop -- glass bar above pill,
    // shown only while crop tool selected, tap applies directly.
    self.ratioBar = LAGlassView(20, NO);
    [self.view addSubview:self.ratioBar];
    {
        NSArray *rnames = @[@"还原", @"自由", @"全屏", @"16:9", @"3:2",
                            @"4:3", @"1:1", @"3:4", @"2:3", @"9:16"];
        // -2 = full screen, resolved at tap time (orientation)
        NSArray *rvals = @[@-1, @0, @-2, @(16.0/9), @(3.0/2), @(4.0/3),
                           @1, @(3.0/4), @(2.0/3), @(9.0/16)];
        __weak typeof(self) ws = self;
        for (NSInteger i = 0; i < (NSInteger)rnames.count; i++) {
            UIButton *rb = [UIButton buttonWithType:UIButtonTypeSystem];
            rb.tag = 500 + i;
            [rb setTitle:rnames[i] forState:UIControlStateNormal];
            rb.titleLabel.font = [UIFont systemFontOfSize:13
                weight:UIFontWeightSemibold];
            rb.layer.cornerRadius = 10;
            rb.layer.cornerCurve = kCACornerCurveContinuous;
            CGFloat v = [rvals[i] doubleValue];
            [rb addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
                if (v == -1) [ws resetAll];
                else [ws applyAspect:(v == -2 ? [ws fullScreenAspect] : v)];
                [ws refreshRatioSelection];
            }] forControlEvents:UIControlEventTouchUpInside];
            [self.ratioBar.contentView addSubview:rb];
        }
    }
    [self refreshRatioSelection];
    // v5.04: inpaint controls bar above pill (image only),
    // same slot as ratioBar; mask overlay over the media.
    self.inpaintOverlay = [[LAInpaintOverlay alloc] init];
    self.inpaintOverlay.hidden = YES;
    [self.view addSubview:self.inpaintOverlay];
    self.inpaintBar = LAGlassView(20, NO);
    self.inpaintBar.hidden = YES;
    [self.view addSubview:self.inpaintBar];
    {
        NSArray *names = @[@"涂抹", @"框选", @"新增选框", @"撤销", @"清除", @"开始去水印"];
        __weak typeof(self) ws = self;
        for (NSInteger i = 0; i < 6; i++) {
            UIButton *ib = [UIButton buttonWithType:UIButtonTypeSystem];
            ib.tag = 600 + i;
            [ib setTitle:names[i] forState:UIControlStateNormal];
            ib.titleLabel.font = [UIFont systemFontOfSize:14
                weight:UIFontWeightSemibold];
            ib.titleLabel.adjustsFontSizeToFitWidth = YES;
            ib.titleLabel.minimumScaleFactor = 0.75;
            ib.layer.cornerRadius = 10;
            ib.layer.cornerCurve = kCACornerCurveContinuous;
            [ib addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) {
                [ws inpaintBarTapped:i];
            }] forControlEvents:UIControlEventTouchUpInside];
            [self.inpaintBar.contentView addSubview:ib];
        }
    }
    [self refreshInpaintBar];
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
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    // Follow-system toggle while editing: the explicit
    // override masks the flip in traitCollection itself, so
    // compare against the global style, not previous/current.
    // Re-pin, then re-resolve every CGColor snapshot (crop
    // border/handles, mode-circle rings, selDot) and the
    // ambient material. Semantic UIColors and dynamic
    // LADynamicColor backgrounds follow on their own.
    UIUserInterfaceStyle global = LAGlobalInterfaceStyle();
    BOOL flipped = self.overrideUserInterfaceStyle != global ||
        previous.userInterfaceStyle !=
            self.traitCollection.userInterfaceStyle;
    if (!flipped || !self.isViewLoaded) return;
    // v5.25: never write overrideUserInterfaceStyle (or rebuild
    // effect views) synchronously inside trait propagation --
    // that re-invalidates trait tokens during the CA commit
    // and crashed in _UITraitTokenSetIntersectsSet. Defer one
    // runloop, coalesced, weak self.
    if (self.traitRefreshScheduled) return;
    self.traitRefreshScheduled = YES;
    [LADiagnostics log:@"editor trait flip, refresh deferred"];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        self.traitRefreshScheduled = NO;
        UIUserInterfaceStyle g = LAGlobalInterfaceStyle();
        if (self.overrideUserInterfaceStyle != g)
            self.overrideUserInterfaceStyle = g;
        [self refreshAfterTraitFlip];
    });
}
- (void)refreshAfterTraitFlip {
    UIVisualEffectView *wash = [self.view viewWithTag:98];
    wash.effect = [UIBlurEffect
        effectWithStyle:UIBlurEffectStyleSystemThinMaterial];
    [self drawCrop];
    [self refreshModeCircles];
    [self refreshRatioSelection];
    CAShapeLayer *tri = (CAShapeLayer *)
        self.selDot.layer.sublayers.firstObject;
    tri.fillColor = [[UIColor systemYellowColor]
        resolvedColorWithTraitCollection:self.traitCollection].CGColor;
    [self.timelineContent setNeedsDisplay];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Appearance may have changed under a presented sheet.
    if (self.overrideUserInterfaceStyle != LAGlobalInterfaceStyle())
        self.overrideUserInterfaceStyle = LAGlobalInterfaceStyle();
    if (self.isVideo) {
        [self resumePlaybackIfWanted];
        [self startStripLink];
    }
    UIVisualEffectView *pill = [self.view viewWithTag:120];
    pill.transform = CGAffineTransformMakeTranslation(0, 26);
    [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.86
          initialSpringVelocity:0.4 options:0 animations:^{
        pill.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // The link retains its target; stop it so the editor can
    // deallocate on dismiss. Restarted in viewDidAppear.
    [self.stripLink invalidate];
    self.stripLink = nil;
}
// v4.22: the strip used to move only on the 20Hz time
// observer, i.e. in ~2.4pt steps at max precision -- visibly
// juddery next to the 120Hz video. A display link now
// interpolates the playhead between observer ticks and
// scrolls the strip every frame; the observer still owns
// segment-end jumping and re-bases the interpolation.
- (void)startStripLink {
    if (self.stripLink || !self.isVideo) return;
    self.stripLink = [CADisplayLink displayLinkWithTarget:self
        selector:@selector(stripLinkTick:)];
    if (@available(iOS 15.0, *))
        self.stripLink.preferredFrameRateRange =
            CAFrameRateRangeMake(60, 120, 120);
    [self.stripLink addToRunLoop:[NSRunLoop mainRunLoop]
                         forMode:NSRunLoopCommonModes];
}
- (void)rebaseTick:(double)t {
    self.tickPlayhead = t;
    self.tickTimestamp = CACurrentMediaTime();
}
- (void)stripLinkTick:(CADisplayLink *)link {
    if (!self.isVideo || self.trimBox.hidden || self.userPaused ||
        self.timelineDragging || self.stripScrubbing ||
        self.barDragging || self.player.rate <= 0) return;
    NSTimeInterval now = CACurrentMediaTime();
    if (self.tickTimestamp <= 0) { [self rebaseTick:self.playheadTime]; return; }
    double t = self.tickPlayhead +
        (now - self.tickTimestamp) * self.player.rate;
    // Stale base (long pause / seek the observer has not
    // reported yet): re-base instead of jumping ahead.
    if (t - self.playheadTime > 0.25) { [self rebaseTick:self.playheadTime]; return; }
    if (t < self.playheadTime) t = self.playheadTime;
    t = MIN(self.duration, t);
    // Hold at a segment end until the observer jumps to the
    // next segment, instead of overshooting and snapping back.
    if (!self.marking) {
        for (NSDictionary *g in self.segments) {
            double gs = [g[@"s"] doubleValue], ge = [g[@"e"] doubleValue];
            if (self.playheadTime >= gs - 0.05 &&
                self.playheadTime < ge && t >= ge) t = ge;
        }
    }
    self.playheadTime = t;
    [self updateTimelineUI:NO];
}
- (CGSize)mediaSize {
    // v4.20: cache after first read -- layout calls this every
    // pass, and building an AVURLAsset + loading tracks
    // synchronously each time stalled the main thread (and
    // the strip's first paint) during presentation.
    if (self.origMediaSize.width > 0) return self.origMediaSize;
    if (self.isVideo) {
        AVAssetTrack *t = [[AVURLAsset URLAssetWithURL:self.sourceURL options:nil]
            tracksWithMediaType:AVMediaTypeVideo].firstObject;
        CGSize s = t ? CGSizeApplyAffineTransform(t.naturalSize, t.preferredTransform)
                     : CGSizeMake(3, 4);
        self.origMediaSize = CGSizeMake(fabs(s.width), fabs(s.height));
        return self.origMediaSize;
    }
    CGSize s = self.imageView.image.size;
    return s.width > 0 ? s : CGSizeMake(3, 4);
}
// v4.23: output canvas = bounding box of the media rotated by
// quarter turns + straighten. Preview fits this box on screen
// and cropNorm is a fraction of it; export renders the same
// box at full resolution and crops the same fraction, so the
// white corners and angles match exactly.
- (CGSize)canvasSize {
    CGSize ms = [self mediaSize];
    CGFloat angle = (self.quarterTurns * 90.0 +
        self.straighten) * M_PI / 180.0; // v4.31 video too
    CGFloat c = fabs(cos(angle)), s = fabs(sin(angle));
    return CGSizeMake(ms.width * c + ms.height * s,
                      ms.width * s + ms.height * c);
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    [self.view viewWithTag:101].frame = CGRectMake(20, top + 8, 86, 34);
    // bounds+center: done button carries press-scale transform
    UIView *doneV = [self.view viewWithTag:102];
    doneV.bounds = CGRectMake(0, 0, 86, 34);
    doneV.center = CGPointMake(b.size.width - 63, top + 25);
    self.ambientView.frame = b;
    [self.view viewWithTag:98].frame = b;
    // v4.46: video pill carries five tools; widen it so the
    // measured 36.5pt inset / 48.3pt spacing stay unchanged
    // (73 + 4*48.3 = 266.2). Image pill stays 218.
    CGFloat pillW = MIN(self.isVideo ? 314 : 266,
                        b.size.width - 24); // v5.09 video six tools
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
    BOOL cropSel = self.isVideo ? (self.selTool == 1 && self.trimBox.hidden)
                                : (self.selTool == 0);
    self.ratioBar.hidden = !cropSel;
    CGFloat ratioH = cropSel ? 52 : 0;
    CGFloat pillTop = b.size.height - bottom - 58;
    self.ratioBar.frame = CGRectMake(12, pillTop - 10 - 52,
                                     b.size.width - 24, 52);
    for (NSInteger i = 0; i < 10; i++) {
        UIButton *rb = [self.ratioBar.contentView viewWithTag:500 + i];
        CGFloat bw = (b.size.width - 24 - 20) / 10.0;
        rb.frame = CGRectMake(10 + i * bw, 8, bw - 4, 36);
    }
    BOOL inpaintSel = !self.isVideo && self.selTool == 1;
    self.inpaintBar.hidden = !inpaintSel;
    self.inpaintOverlay.hidden = !inpaintSel;
    self.inpaintBar.frame = CGRectMake(12, pillTop - 10 - 52,
                                       b.size.width - 24, 52);
    for (NSInteger i = 0; i < 6; i++) {
        UIButton *ib = [self.inpaintBar.contentView viewWithTag:600 + i];
        CGFloat bw = (b.size.width - 24 - 20) / 6.0;
        ib.frame = CGRectMake(10 + i * bw, 8, bw - 4, 36);
    }
    CGFloat rulerY = b.size.height - bottom - 60 - 66 - (ratioH ? ratioH + 10 : 0);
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
    // v4.17 annotated layout: 4=current/total top-left,
    // 5=precision slider top-centre, strip, then bottom row
    // 3=pause left, 1=开始/结束 centre, 2=导出 right.
    CGFloat trimH = 222; // v4.97 +44 speed row
    self.trimBox.frame = CGRectMake(16, b.size.height - bottom - 68 - trimH,
                                    b.size.width - 32, trimH);
    CGFloat tw3 = self.trimBox.bounds.size.width;
    self.trimTimeLabel.frame = CGRectMake(16, 10, 150, 22);
    self.precisionSlider.frame = CGRectMake(176, 4, tw3 - 192, 32);
    self.timelineScroll.frame = CGRectMake(12, 42, tw3 - 24, 72);
    self.speedControl.frame = CGRectMake(12, 116, tw3 - 24, 46);
    self.playPauseBtn.frame = CGRectMake(12, 166, 44, 44);
    self.startEndBtn.frame = CGRectMake((tw3 - 116) / 2, 166, 116, 44);
    self.exportBtn.frame = CGRectMake(tw3 - 104, 166, 92, 44);
    [self layoutTimelineContent];
    [self layoutPlayheadBar];
    [self syncStripToPlayhead];
    [self syncPrecisionSlider];
    [self positionDeleteButton];
    CGFloat mediaBottom = self.isVideo && !self.trimBox.hidden
        ? self.trimBox.frame.origin.y - 52
        : (!self.isVideo && self.selTool == 1)
            ? pillTop - 10 - 52 - 12 // v5.04 inpaint: no ruler
            : rulerY - 72; // v4.31 video crop shows circles+ruler
    CGRect avail = CGRectMake(12, top + 56, b.size.width - 24,
                              mediaBottom - top - 66);
    // v4.23: fit the rotated bounding-box canvas, not the
    // media rect. No cover zoom: straightening shows the same
    // white corners inside the crop frame that export saves.
    CGSize ms = [self mediaSize];
    CGSize canvas = [self canvasSize];
    CGFloat k = MIN(avail.size.width / MAX(1, canvas.width),
                    avail.size.height / MAX(1, canvas.height));
    CGSize fit = CGSizeMake(canvas.width * k, canvas.height * k);
    self.mediaRect = CGRectMake((b.size.width - fit.width) / 2,
        avail.origin.y + (avail.size.height - fit.height) / 2, fit.width, fit.height);
    self.clipView.frame = self.mediaRect;
    self.inpaintOverlay.frame = self.mediaRect; // v5.04
    // Clamp pan so the crop frame always stays inside the
    // zoomed canvas; effectiveCropNorm then never has to clamp
    // (which would shift the saved crop away from the preview).
    if (self.contentScale > 1.01) {
        CGFloat s = self.contentScale;
        CGRect c = self.cropNorm;
        CGFloat minOx = (-(1 - c.origin.x - c.size.width) - (s - 1) / 2) * fit.width;
        CGFloat maxOx = (c.origin.x + (s - 1) / 2) * fit.width;
        CGFloat minOy = (-(1 - c.origin.y - c.size.height) - (s - 1) / 2) * fit.height;
        CGFloat maxOy = (c.origin.y + (s - 1) / 2) * fit.height;
        self.contentOffset = CGPointMake(
            MAX(minOx, MIN(maxOx, self.contentOffset.x)),
            MAX(minOy, MIN(maxOy, self.contentOffset.y)));
    }
    // Never set frame under a transform: bounds inflated a
    // little more on every layout pass, the image drifted off
    // the crop frame and eventually crashed. Bounds+centre
    // everywhere a transform is applied.
    self.canvasView.bounds = CGRectMake(0, 0, fit.width, fit.height);
    self.canvasView.center = CGPointMake(fit.width / 2, fit.height / 2);
    // Pinch zooms the whole final canvas (white border and
    // perspective included), so export is a plain crop of
    // that canvas -- exact at any zoom/offset. v4.31: video
    // uses the same canvas stack as image.
    CGAffineTransform zoom = CGAffineTransformMakeScale(
        self.contentScale, self.contentScale);
    self.canvasView.transform = CGAffineTransformConcat(zoom,
        CGAffineTransformMakeTranslation(self.contentOffset.x,
                                         self.contentOffset.y));
    self.whiteView.frame = CGRectMake(0, 0, fit.width, fit.height);
    self.perspView.bounds = CGRectMake(0, 0, fit.width, fit.height);
    self.perspView.center = CGPointMake(fit.width / 2, fit.height / 2);
    self.perspView.layer.transform =
        LAPerspectiveTransform(fit, self.vertTilt, self.horizTilt);
    // Wrap bounds stay in the media's own orientation, scaled
    // by the canvas fit factor, so quarter+straighten rotation
    // lands its corners exactly on the canvas edges.
    CGSize wrapSize = CGSizeMake(ms.width * k, ms.height * k);
    self.mediaWrap.bounds = CGRectMake(0, 0, wrapSize.width, wrapSize.height);
    self.mediaWrap.center = CGPointMake(fit.width / 2, fit.height / 2);
    self.imageView.frame = self.mediaWrap.bounds;
    self.playerLayer.frame = self.mediaWrap.bounds;
    CGAffineTransform t = CGAffineTransformMakeRotation(
        self.quarterTurns * M_PI_2 +
        self.straighten * M_PI / 180.0);
    t = CGAffineTransformScale(t, self.flipped ? -1 : 1, 1);
    self.mediaWrap.layer.transform = CATransform3DMakeAffineTransform(t);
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
    // Border/handles: label colour (black light / white
    // dark), resolved for the current trait; trait flips
    // redraw via traitCollectionDidChange. The black dim
    // outside the crop and the white thirds grid sit on the
    // media itself and stay in both appearances.
    UIColor *frameColor = [[UIColor labelColor]
        resolvedColorWithTraitCollection:self.traitCollection];
    CAShapeLayer *border = [CAShapeLayer layer];
    border.path = [UIBezierPath bezierPathWithRect:c].CGPath;
    border.strokeColor = frameColor.CGColor;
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
        h.path = p.CGPath; h.strokeColor = frameColor.CGColor;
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
        h.path = p.CGPath; h.strokeColor = frameColor.CGColor;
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
- (void)setRevertAvailable:(BOOL)revertAvailable {
    _revertAvailable = revertAvailable;
    if (self.doneBtn) [self markDirty:self.dirty];
}
- (void)markDirty:(BOOL)d {
    self.dirty = d;
    if (!self.doneBtn) return;
    BOOL revert = !d && self.revertAvailable;
    [self.doneBtn setTitle:revert ? @"复原" : @"完成"
                  forState:UIControlStateNormal];
    self.doneBtn.enabled = (d || revert) && !self.exportInFlight; // v4.98
    self.doneBtn.backgroundColor = d
        ? [[UIColor systemYellowColor] colorWithAlphaComponent:0.88]
        : [UIColor clearColor];
    [self.doneBtn setTitleColor:revert ? [UIColor systemRedColor]
        : (d ? [UIColor blackColor] : [UIColor labelColor])
                       forState:UIControlStateNormal];
    [self.doneBtn removeTarget:self action:@selector(revertTapped)
              forControlEvents:UIControlEventTouchUpInside];
    [self.doneBtn removeTarget:self action:@selector(doneTapped)
              forControlEvents:UIControlEventTouchUpInside];
    if (revert)
        [self.doneBtn addTarget:self action:@selector(revertTapped)
               forControlEvents:UIControlEventTouchUpInside];
    else if (d)
        [self.doneBtn addTarget:self action:@selector(doneTapped)
               forControlEvents:UIControlEventTouchUpInside];
}
- (void)doneTouchDown {
    self.doneLongPressFired = NO;
    [self donePressIn];
}
- (void)donePressIn {
    if (!self.doneBtn.enabled) return;
    [UIView animateWithDuration:0.30 delay:0
        usingSpringWithDamping:0.58 initialSpringVelocity:0.6
        options:UIViewAnimationOptionBeginFromCurrentState |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            self.doneBtn.transform =
                CGAffineTransformMakeScale(1.30, 1.30);
        } completion:nil];
}
- (void)donePressOut {
    [UIView animateWithDuration:0.30 delay:0
        usingSpringWithDamping:0.62 initialSpringVelocity:0.4
        options:UIViewAnimationOptionBeginFromCurrentState |
                UIViewAnimationOptionAllowUserInteraction
        animations:^{
            self.doneBtn.transform = CGAffineTransformIdentity;
        } completion:nil];
}
- (void)doneLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (!self.dirty || !self.doneBtn.enabled) return;
    self.doneLongPressFired = YES;
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    [self startSaveOverwrite:NO]; // long press: save a copy
}
- (void)doneTapped {
    if (self.doneLongPressFired) { // swallow post-long-press tap
        self.doneLongPressFired = NO;
        return;
    }
    if (!self.dirty) return;
    if (self.overwriteEnabled) {
        [self startSaveOverwrite:YES]; // tap: overwrite original
        return;
    }
    // Overwrite unavailable (external read-only / system Live):
    // say so and offer the copy path instead of failing silently.
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"无法覆盖原图"
        message:self.overwriteNote.length ? self.overwriteNote
            : @"此媒体不能覆盖保存，可保存为一个拷贝。"
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) ws = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存为拷贝"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            (void)a; [ws startSaveOverwrite:NO];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)revertTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"复原到原始媒体？"
        message:@"之前的编辑将被移除。"
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) ws = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"复原"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) {
            (void)a;
            if (ws.onRevert) ws.onRevert();
            [ws dismissViewControllerAnimated:YES completion:nil];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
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
        // v4.14: on the duration tool, dragging inside the frame
        // scrubs the video steplessly (开始 -> drag -> 结束);
        // crop corners/edges still win, pinch-zoomed content
        // still pans.
        self.scrubDrag = self.isVideo && !self.trimBox.hidden &&
            self.dragMode == 1 && self.contentScale <= 1.01;
        if (self.scrubDrag) {
            self.scrubDragStartTime = self.playheadTime;
            self.timelineDragging = YES;
            [self.player pause];
        }
        [self drawCrop];
    } else if (g.state == UIGestureRecognizerStateChanged && self.scrubDrag) {
        double secPerPt = self.duration /
            MAX(1, self.cropOverlay.bounds.size.width);
        [self smoothSeek:self.scrubDragStartTime +
            (p.x - self.dragStart.x) * secPerPt];
    } else if (g.state == UIGestureRecognizerStateChanged && self.dragMode) {
        CGFloat dx = (p.x - self.dragStart.x) / MAX(1, self.cropOverlay.bounds.size.width);
        CGFloat dy = (p.y - self.dragStart.y) / MAX(1, self.cropOverlay.bounds.size.height);
        CGRect n = self.dragCrop;
        if (self.dragMode == 1 && self.contentScale > 1.01) {
            // Exact pan bounds: crop frame stays inside the
            // zoomed canvas, so saved crop == preview crop.
            CGFloat sc = self.contentScale;
            CGRect dc = self.dragCrop;
            CGFloat minOx = (-(1 - dc.origin.x - dc.size.width) - (sc - 1) / 2)
                * self.mediaRect.size.width;
            CGFloat maxOx = (dc.origin.x + (sc - 1) / 2)
                * self.mediaRect.size.width;
            CGFloat minOy = (-(1 - dc.origin.y - dc.size.height) - (sc - 1) / 2)
                * self.mediaRect.size.height;
            CGFloat maxOy = (dc.origin.y + (sc - 1) / 2)
                * self.mediaRect.size.height;
            self.contentOffset = CGPointMake(
                MAX(minOx, MIN(maxOx, self.dragOffset.x + p.x - self.dragStart.x)),
                MAX(minOy, MIN(maxOy, self.dragOffset.y + p.y - self.dragStart.y)));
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
                CGSize ms = [self canvasSize];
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
                // keep aspect in canvas pixels
                CGSize ms = [self canvasSize];
                CGFloat wantH = n.size.width * ms.width / self.aspect / ms.height;
                if (i < 2) n.origin.y = CGRectGetMaxY(self.dragCrop) - wantH;
                n.size.height = wantH;
            }
        }
        n.size.width = MAX(0.08, n.size.width);
        n.size.height = MAX(0.08, n.size.height);
        if (self.aspect > 0) {
            // v4.46: dragging past an edge must not truncate
            // one side only and break the locked ratio --
            // scale both sides down together, then shift in.
            CGFloat f = MIN(1, MIN(1 / n.size.width, 1 / n.size.height));
            n.size.width *= f; n.size.height *= f;
            n.origin.x = MAX(0, MIN(n.origin.x, 1 - n.size.width));
            n.origin.y = MAX(0, MIN(n.origin.y, 1 - n.size.height));
        } else {
            n.origin.x = MAX(0, MIN(n.origin.x, 1 - n.size.width));
            n.origin.y = MAX(0, MIN(n.origin.y, 1 - n.size.height));
            n.size.width = MIN(n.size.width, 1 - n.origin.x);
            n.size.height = MIN(n.size.height, 1 - n.origin.y);
        }
        self.cropNorm = n;
        [self drawCrop];
        [self.view setNeedsLayout];
        [self markDirty:YES];
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.adjusting = NO; self.dragMode = 0;
        if (self.scrubDrag) {
            self.scrubDrag = NO;
            self.timelineDragging = NO;
            [self resumePlaybackIfWanted];
        }
        [self drawCrop];
    }
}
- (void)cropPinch:(UIPinchGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        self.pinchStartScale = self.contentScale;
        self.adjusting = YES; [self drawCrop];
    } else if (g.state == UIGestureRecognizerStateChanged ||
               g.state == UIGestureRecognizerStateEnded) {
        // v4.43: apply the Ended frame too (fast release).
        self.contentScale = MAX(1, MIN(5, self.pinchStartScale * g.scale));
        if (self.contentScale <= 1.01) self.contentOffset = CGPointZero;
        [self.view setNeedsLayout];
        [self markDirty:YES];
        if (g.state == UIGestureRecognizerStateChanged) return;
        self.adjusting = NO; [self drawCrop];
    } else if (g.state == UIGestureRecognizerStateCancelled) {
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
- (NSString *)formatTime:(double)t {
    NSInteger m = (NSInteger)(t / 60);
    return [NSString stringWithFormat:@"%ld:%04.1f", (long)m, t - m * 60];
}
- (void)seekPlayhead:(double)t exact:(BOOL)exact {
    t = MAX(0, MIN(self.duration, t));
    self.playheadTime = t; self.lastPlayTime = t;
    [self rebaseTick:t];
    CMTime tol = exact ? kCMTimeZero : CMTimeMake(1, 10);
    [self.player seekToTime:CMTimeMakeWithSeconds(t, 600)
        toleranceBefore:tol toleranceAfter:tol];
    [self updateTimelineUI];
}
- (void)playbackTick:(double)s {
    if (!self.isVideo) return;
    [self rebaseTick:s];
    if (self.timelineDragging) { self.playheadTime = s; return; }
    if (self.userPaused) { // no segment jumping while paused
        self.lastPlayTime = s;
        self.playheadTime = s;
        [self updateTimelineUI:NO];
        return;
    }
    if (self.marking) {
        // No segment jumping while marking; reaching the end
        // closes the segment there.
        self.lastPlayTime = s;
        self.playheadTime = s;
        if (s >= self.duration - 0.05) { [self finishMarking:self.duration]; return; }
        [self updateTimelineUI:NO];
        return;
    }
    if (self.segments.count) {
        // Jump only when playback crosses a segment end; a manual
        // seek into a gap plays through so a new segment can be
        // added there by marking.
        for (NSInteger i = 0; i < (NSInteger)self.segments.count; i++) {
            NSDictionary *g = self.segments[i];
            double gs = [g[@"s"] doubleValue], ge = [g[@"e"] doubleValue];
            if (self.lastPlayTime >= gs - 0.05 &&
                self.lastPlayTime < ge - 0.03 &&
                s >= ge - 0.03 && s < ge + 0.6) {
                NSInteger nxt = (i + 1) % (NSInteger)self.segments.count;
                double target = [self.segments[nxt][@"s"] doubleValue];
                self.selectedSegment = nxt;
                [self seekPlayhead:target exact:YES];
                return;
            }
        }
        if (s >= self.duration - 0.05) {
            [self seekPlayhead:[self.segments[0][@"s"] doubleValue] exact:YES];
            return;
        }
    } else if (s >= self.duration - 0.05) {
        [self seekPlayhead:0 exact:YES];
        return;
    }
    self.lastPlayTime = s;
    self.playheadTime = s;
    [self updateTimelineUI:NO];
}
- (void)layoutTimelineContent {
    if (!self.isVideo) return;
    CGFloat vw = self.timelineScroll.bounds.size.width;
    if (vw <= 0 || self.duration <= 0) return;
    double fit = vw / self.duration;
    if (!self.precisionDefaulted) {
        // v4.28: precision slider defaults to the middle
        // (log midpoint of px/sec) on first layout.
        double mn, mx; [self precisionRangeMin:&mn max:&mx];
        self.pxPerSec = sqrt(MAX(mn, 0.0001) * MAX(mx, mn));
        self.precisionDefaulted = YES;
    }
    if (self.pxPerSec < fit) self.pxPerSec = fit;
    // cap content width: a huge backing layer for a long video
    // at high zoom would waste memory; 8000pt is plenty precise
    double cap = 8000 / self.duration;
    if (cap > fit && self.pxPerSec > cap) self.pxPerSec = cap;
    // Side padding of half the viewport each end lets the
    // strip scroll under the stationary bar for the whole
    // duration, short videos included: offset 0 puts t=0
    // under a centred bar, max offset puts t=duration there.
    CGFloat cw = self.duration * self.pxPerSec;
    CGFloat pad = vw / 2;
    self.timelineContent.frame = CGRectMake(pad, 0, cw, 72);
    self.timelineScroll.contentSize = CGSizeMake(cw + pad * 2, 72);
    self.timelineContent.pxPerSec = self.pxPerSec;
    self.timelineContent.duration = self.duration;
}
- (void)positionDeleteButton {
    if (self.isVideo && !self.trimBox.hidden &&
        self.selectedSegment >= 0 &&
        self.selectedSegment < (NSInteger)self.segments.count) {
        NSDictionary *g = self.segments[self.selectedSegment];
        double mid = ([g[@"s"] doubleValue] + [g[@"e"] doubleValue]) / 2;
        CGFloat cx = self.trimBox.frame.origin.x + 12 +
            self.timelineScroll.bounds.size.width / 2 +
            mid * self.pxPerSec - self.timelineScroll.contentOffset.x;
        cx = MAX(54, MIN(self.view.bounds.size.width - 54, cx));
        CGRect f = CGRectMake(cx - 38,
            self.trimBox.frame.origin.y - 44, 76, 36);
        if (!CGRectEqualToRect(f, self.deleteSegmentBtn.frame))
            self.deleteSegmentBtn.frame = f;
        self.deleteSegmentBtn.hidden = NO;
    } else if (!self.deleteSegmentBtn.hidden) {
        self.deleteSegmentBtn.hidden = YES;
    }
}
- (void)updateTimelineUI { [self updateTimelineUI:YES]; }
- (void)invalidateTimelineFrom:(double)a to:(double)b {
    CGFloat x = MIN(a, b) * self.pxPerSec - 16;
    CGFloat w = fabs(b - a) * self.pxPerSec + 32;
    [self.timelineContent setNeedsDisplayInRect:
        CGRectMake(x, 0, w, 72)];
}
- (void)updateTimelineUI:(BOOL)force {
    if (!self.isVideo) return;
    // Position 4: current seconds / total duration. The label
    // shows tenths, so only touch it when the tenth changes
    // (this runs every display frame while playing).
    NSInteger tenth = (NSInteger)floor(self.playheadTime * 10);
    if (tenth != self.lastLabelTenth) {
        self.lastLabelTenth = tenth;
        self.trimTimeLabel.text = [NSString stringWithFormat:@"%@ / %@",
            [self formatTime:self.playheadTime],
            [self formatTime:self.duration]];
    }
    self.timelineContent.pendingStart = self.marking ? self.markStart : -1;
    self.timelineContent.pendingEnd = self.playheadTime;
    self.timelineContent.segments = self.segments;
    self.timelineContent.selectedIndex = self.selectedSegment;
    self.timelineContent.playhead = self.playheadTime;
    self.timelineContent.pxPerSec = self.pxPerSec;
    // v4.20: playback ticks must not redraw the whole strip --
    // the white bar is a separate overlay and segment frames
    // are static; only the pending span grows while marking.
    // v4.22: while marking invalidate only the band between
    // the last drawn playhead and the current one (the span
    // edge), not the full strip every frame.
    if (self.marking) {
        [self invalidateTimelineFrom:self.lastDrawnPlayhead
                                  to:self.playheadTime];
        self.lastDrawnPlayhead = self.playheadTime;
    } else if (force) {
        self.lastDrawnPlayhead = self.playheadTime;
        [self.timelineContent setNeedsDisplay];
    }
    [self syncStripToPlayhead];
    [self positionDeleteButton];
}
// v4.16 stationary white bar. barX is its centre in the
// scroll viewport; the strip is offset so playheadTime sits
// exactly under it. Dragging the strip or the bar itself
// suppresses the sync (the finger drives the time instead),
// as does dragging a segment handle/body (the handle must
// stay under the finger).
- (void)layoutPlayheadBar {
    CGFloat vw = self.timelineScroll.bounds.size.width;
    if (vw <= 0) return;
    if (self.barX < 0) self.barX = vw / 2;
    self.barX = MAX(0, MIN(vw, self.barX));
    self.playheadBar.frame = CGRectMake(
        self.timelineScroll.frame.origin.x + self.barX - 22,
        self.timelineScroll.frame.origin.y, 44, 72);
    UIView *barLine = [self.playheadBar viewWithTag:301];
    UIView *barDot = [self.playheadBar viewWithTag:302];
    barLine.frame = CGRectMake(21, 4, 2, 54);
    barDot.frame = CGRectMake(16, 0, 12, 12);
    // Explicit shadow paths: without them the bar's shadows
    // force an offscreen pass over the scrolling strip.
    barLine.layer.shadowPath = [UIBezierPath
        bezierPathWithRect:barLine.bounds].CGPath;
    barDot.layer.shadowPath = [UIBezierPath
        bezierPathWithOvalInRect:barDot.bounds].CGPath;
    self.playheadBar.hidden = !self.isVideo || self.trimBox.hidden;
}
- (double)timeUnderBar {
    CGFloat vw = self.timelineScroll.bounds.size.width;
    if (vw <= 0 || self.pxPerSec <= 0) return self.playheadTime;
    CGFloat barX = self.barX < 0 ? vw / 2 : self.barX;
    double t = (self.timelineScroll.contentOffset.x + barX - vw / 2) /
               self.pxPerSec;
    return MAX(0, MIN(self.duration, t));
}
- (void)syncStripToPlayhead {
    if (!self.isVideo || self.stripScrubbing || self.barDragging) return;
    NSInteger dm = self.timelineContent.dragMode;
    if (dm >= 1 && dm <= 3) return;
    CGFloat vw = self.timelineScroll.bounds.size.width;
    if (vw <= 0 || self.pxPerSec <= 0) return;
    if (self.barX < 0) self.barX = vw / 2;
    CGFloat desired = vw / 2 + self.playheadTime * self.pxPerSec - self.barX;
    CGFloat maxOff = MAX(0, self.timelineScroll.contentSize.width - vw);
    desired = MAX(0, MIN(maxOff, desired));
    if (fabs(desired - self.timelineScroll.contentOffset.x) > 0.01)
        [self.timelineScroll setContentOffset:CGPointMake(desired, 0)
                                     animated:NO];
}
- (void)playheadBarPan:(UIPanGestureRecognizer *)g {
    CGFloat vw = self.timelineScroll.bounds.size.width;
    if (g.state == UIGestureRecognizerStateBegan) {
        self.barDragging = YES;
        self.timelineDragging = YES;
        self.barDragStartX = self.barX < 0 ? vw / 2 : self.barX;
        [self autoPauseForStripSlide];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        // Bar moves, strip stays: time under the bar scrubs
        // steplessly as it is dragged.
        self.barX = MAX(0, MIN(vw,
            self.barDragStartX + [g translationInView:self.trimBox].x));
        [self layoutPlayheadBar];
        [self smoothSeek:[self timeUnderBar]];
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.barDragging = NO;
        self.timelineDragging = NO;
        [self seekPlayhead:[self timeUnderBar] exact:YES];
        [self resumePlaybackIfWanted];
        [self updateTimelineUI];
    }
}
// Dragging the thumbnail strip scrolls it under the fixed
// bar; the time under the bar scrubs steplessly, including
// through deceleration after a flick.
- (void)scrollViewWillBeginDragging:(UIScrollView *)sv {
    if (sv != self.timelineScroll) return;
    self.stripScrubbing = YES;
    self.timelineDragging = YES;
    [self autoPauseForStripSlide];
}
- (void)scrollViewDidScroll:(UIScrollView *)sv {
    if (sv != self.timelineScroll || !self.stripScrubbing) return;
    [self smoothSeek:[self timeUnderBar]];
}
- (void)endStripScrub {
    if (!self.stripScrubbing) return;
    self.stripScrubbing = NO;
    self.timelineDragging = NO;
    [self seekPlayhead:[self timeUnderBar] exact:YES];
    [self resumePlaybackIfWanted];
    [self updateTimelineUI];
}
- (void)scrollViewDidEndDragging:(UIScrollView *)sv
                  willDecelerate:(BOOL)decelerate {
    if (sv == self.timelineScroll && !decelerate) [self endStripScrub];
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)sv {
    if (sv == self.timelineScroll) [self endStripScrub];
}
- (void)sortSegments {
    id sel = (self.selectedSegment >= 0 &&
              self.selectedSegment < (NSInteger)self.segments.count)
        ? self.segments[self.selectedSegment] : nil;
    [self.segments sortUsingComparator:^NSComparisonResult(id a, id b) {
        double d = [a[@"s"] doubleValue] - [b[@"s"] doubleValue];
        return d < 0 ? NSOrderedAscending : d > 0 ? NSOrderedDescending
                                                  : NSOrderedSame;
    }];
    if (sel) self.selectedSegment = [self.segments indexOfObject:sel];
}
- (void)selectSegment:(NSInteger)idx seek:(BOOL)seek {
    if (idx < 0 || idx >= (NSInteger)self.segments.count) return;
    self.selectedSegment = idx;
    if (seek) [self seekPlayhead:[self.segments[idx][@"s"] doubleValue]
                           exact:YES];
    [self updateTimelineUI];
}
- (void)showBubbleForSegment:(NSInteger)idx {
    if (idx < 0 || idx >= (NSInteger)self.segments.count) return;
    NSDictionary *g = self.segments[idx];
    self.bubbleLabel.text = [NSString stringWithFormat:@"%.1fs – %.1fs",
        [g[@"s"] doubleValue], [g[@"e"] doubleValue]];
    CGFloat x = 12 + self.timelineScroll.bounds.size.width / 2 +
                [g[@"s"] doubleValue] * self.pxPerSec -
                self.timelineScroll.contentOffset.x;
    x = MAX(8, MIN(self.trimBox.bounds.size.width - 96, x));
    self.bubbleLabel.frame = CGRectMake(x, 44, 88, 24);
    self.bubbleLabel.hidden = NO;
}
- (void)segmentEdge:(NSInteger)idx isStart:(BOOL)isStart
             target:(double)target state:(NSInteger)state {
    if (idx < 0 || idx >= (NSInteger)self.segments.count) return;
    NSInteger prevSelected = self.selectedSegment;
    self.selectedSegment = idx;
    NSMutableDictionary *g = self.segments[idx];
    if (state == 0) {
        self.timelineDragging = YES;
        [self showBubbleForSegment:idx];
        [self invalidateTimelineFrom:[g[@"s"] doubleValue]
                                  to:[g[@"e"] doubleValue]];
        if (prevSelected >= 0 && prevSelected != idx &&
            prevSelected < (NSInteger)self.segments.count) {
            NSDictionary *pg = self.segments[prevSelected];
            [self invalidateTimelineFrom:[pg[@"s"] doubleValue]
                                      to:[pg[@"e"] doubleValue]];
        }
        [self updateTimelineUI:NO];
        return;
    }
    if (state == 2) {
        self.timelineDragging = NO;
        self.bubbleLabel.hidden = YES;
        [self sortSegments];
        [self seekPlayhead:[g[@"s"] doubleValue] exact:YES];
        [self resumePlaybackIfWanted];
        [self updateTimelineUI];
        return;
    }
    double prevEnd = idx > 0 ? [self.segments[idx - 1][@"e"] doubleValue] : 0;
    double nextStart = idx + 1 < (NSInteger)self.segments.count
        ? [self.segments[idx + 1][@"s"] doubleValue] : self.duration;
    double gs = [g[@"s"] doubleValue], ge = [g[@"e"] doubleValue];
    double os = gs, oe = ge;
    if (isStart) gs = MAX(prevEnd, MIN(target, ge - 0.3));
    else ge = MIN(nextStart, MAX(target, gs + 0.3));
    g[@"s"] = @(gs); g[@"e"] = @(ge);
    [self showBubbleForSegment:idx];
    [self smoothSeek:isStart ? gs : MAX(gs, ge - 0.1)];
    [self markDirty:YES];
    [self invalidateTimelineFrom:MIN(os, gs) to:MAX(oe, ge)];
    [self updateTimelineUI:NO];
}
- (void)segmentMove:(NSInteger)idx delta:(double)delta state:(NSInteger)state {
    if (idx < 0 || idx >= (NSInteger)self.segments.count) return;
    self.selectedSegment = idx;
    NSMutableDictionary *g = self.segments[idx];
    if (state == 0) {
        self.timelineDragging = YES;
        g[@"os"] = g[@"s"]; g[@"oe"] = g[@"e"];
        [self showBubbleForSegment:idx];
        return;
    }
    if (state == 2) {
        self.timelineDragging = NO;
        self.bubbleLabel.hidden = YES;
        [g removeObjectForKey:@"os"]; [g removeObjectForKey:@"oe"];
        [self sortSegments];
        [self seekPlayhead:[g[@"s"] doubleValue] exact:YES];
        [self resumePlaybackIfWanted];
        [self updateTimelineUI];
        return;
    }
    double os = [g[@"os"] doubleValue], oe = [g[@"oe"] doubleValue];
    double prevEnd = idx > 0 ? [self.segments[idx - 1][@"e"] doubleValue] : 0;
    double nextStart = idx + 1 < (NSInteger)self.segments.count
        ? [self.segments[idx + 1][@"s"] doubleValue] : self.duration;
    double d = MAX(prevEnd - os, MIN(nextStart - oe, delta));
    double ps = [g[@"s"] doubleValue], pe = [g[@"e"] doubleValue];
    g[@"s"] = @(os + d); g[@"e"] = @(oe + d);
    [self showBubbleForSegment:idx];
    [self smoothSeek:os + d];
    [self markDirty:YES];
    [self invalidateTimelineFrom:MIN(ps, os + d)
                              to:MAX(pe, oe + d)];
    [self updateTimelineUI:NO];
}
- (void)timelineScrub:(double)time state:(NSInteger)state {
    if (state == 0) { self.timelineDragging = YES; [self autoPauseForStripSlide]; }
    [self smoothSeek:time];
    if (state == 2) { self.timelineDragging = NO; [self resumePlaybackIfWanted]; }
}
// v4.14 stepless scrub: zero-tolerance seeks, coalesced so
// only one is in flight and the latest target wins -- the
// frame follows the finger continuously instead of jumping
// in tolerance-sized steps.
- (void)smoothSeek:(double)t {
    t = MAX(0, MIN(self.duration, t));
    self.playheadTime = t; self.lastPlayTime = t;
    [self rebaseTick:t];
    self.scrubLatest = t;
    // v4.22: no forced redraw while sliding -- nothing in the
    // strip changes except the growing pending span while
    // marking, which updateTimelineUI:NO invalidates locally.
    // The old forced full-strip redraw on every scroll event
    // was the sliding judder.
    [self updateTimelineUI:NO];
    if (self.scrubInFlight) { self.scrubPending = YES; return; }
    self.scrubInFlight = YES;
    __weak typeof(self) ws = self;
    [self.player seekToTime:CMTimeMakeWithSeconds(t, 600)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) {
            ws.scrubInFlight = NO;
            if (ws.scrubPending) {
                ws.scrubPending = NO;
                [ws smoothSeek:ws.scrubLatest];
            }
        }];
}
// v4.15 play/pause: userPaused is the desired state. Scrubbing,
// segment edits and exporting pause the player temporarily and
// resume through here, so an explicit pause is never undone
// behind the user's back.
- (void)glassBtnDown:(UIButton *)b {
    UIView *o = (b == self.playPauseBtn) ? self.playPauseIcon
                                         : self.startEndStack;
    o.alpha = 0.55;
}
- (void)glassBtnUp:(UIButton *)b {
    UIView *o = (b == self.playPauseBtn) ? self.playPauseIcon
                                         : self.startEndStack;
    o.alpha = b.enabled ? 1.0 : 0.35;
}
- (void)refreshPlayPauseBtn {
    self.playPauseIcon.image = [UIImage systemImageNamed:
        self.userPaused ? @"play.fill" : @"pause.fill"
        withConfiguration:[UIImageSymbolConfiguration
            configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold]];
    [self.playPauseBtn bringSubviewToFront:self.playPauseIcon];
    self.playPauseBtn.accessibilityLabel = self.userPaused ? @"播放" : @"暂停";
}
// v4.28: sliding the thumbnail strip auto-pauses (desired
// state, not just during the drag): playback does not resume
// on release; the user taps ▶ to play again.
- (void)autoPauseForStripSlide {
    if (!self.userPaused) {
        self.userPaused = YES;
        [self refreshPlayPauseBtn];
    }
    [self.player pause];
}
- (void)speedChanged:(LASpeedControl *)c {
    if (self.exportInFlight) { // v4.98: no edits mid-export
        c.speedValue = self.speed;
        return;
    }
    self.speed = c.speedValue;
    // Live preview at the chosen rate; rebase the strip
    // interpolation so the playhead does not jump.
    [self rebaseTick:self.playheadTime];
    if (!self.userPaused && self.player.rate > 0)
        self.player.rate = (float)self.speed;
    [self markDirty:YES];
}
- (void)resumePlaybackIfWanted {
    [self rebaseTick:self.playheadTime];
    if (self.isVideo && !self.userPaused) {
        [self.player play];
        self.player.rate = (float)self.speed;
    }
    [self refreshPlayPauseBtn];
}
- (void)playPauseTapped {
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    self.userPaused = !self.userPaused;
    [self rebaseTick:self.playheadTime];
    if (self.userPaused) [self.player pause];
    else { [self.player play]; self.player.rate = (float)self.speed; }
    [self refreshPlayPauseBtn];
}
- (void)refreshStartEndBtn {
    self.startEndLabel.text = self.marking ? @"结束" : @"开始";
    self.startEndIcon.image = [UIImage systemImageNamed:
        self.marking ? @"stop.fill" : @"record.circle"
        withConfiguration:[UIImageSymbolConfiguration
            configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold]];
    // Glass stays; marking tints it red with white text.
    self.startEndBtn.backgroundColor = self.marking
        ? [[UIColor systemRedColor] colorWithAlphaComponent:0.9]
        : [UIColor clearColor];
    UIColor *fg = self.marking ? [UIColor whiteColor]
                               : [UIColor labelColor];
    self.startEndLabel.textColor = fg;
    self.startEndIcon.tintColor = fg;
    [self.startEndBtn bringSubviewToFront:self.startEndStack];
    self.startEndBtn.accessibilityLabel = self.marking ? @"结束选段" : @"开始选段";
}
- (void)startEndTapped {
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    if (!self.marking) {
        // Cut point is where the white bar stands.
        double t = self.playheadTime;
        self.marking = YES;
        self.markStart = MAX(0, MIN(self.duration, t));
        self.lastDrawnPlayhead = self.markStart;
        self.selectedSegment = -1;
        [self refreshStartEndBtn];
        // Deselection changes a segment frame; the marking
        // band invalidation alone would not redraw it.
        [self.timelineContent setNeedsDisplay];
        [self updateTimelineUI];
    } else {
        [self finishMarking:self.playheadTime];
    }
}
- (void)cancelMarking {
    if (!self.marking) return;
    self.marking = NO;
    [self refreshStartEndBtn];
    [self updateTimelineUI];
}
- (void)finishMarking:(double)endTime {
    double s = MIN(self.markStart, endTime);
    double e = MAX(self.markStart, endTime);
    s = MAX(0, s); e = MIN(self.duration, e);
    self.marking = NO;
    [self refreshStartEndBtn];
    if (e - s < 0.3) {
        [self showToast:@"片段太短"];
        [self updateTimelineUI];
        return;
    }
    for (NSDictionary *g in self.segments) {
        if (s < [g[@"e"] doubleValue] - 0.01 &&
            e > [g[@"s"] doubleValue] + 0.01) {
            [self showToast:@"与已有片段重叠"];
            [self updateTimelineUI];
            return;
        }
    }
    NSMutableDictionary *g = [@{@"s": @(s), @"e": @(e)} mutableCopy];
    [self.segments addObject:g];
    self.selectedSegment = self.segments.count - 1;
    [self sortSegments];
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    [self markDirty:YES];
    // v4.19: stay where 结束 was tapped instead of jumping
    // back to the segment start, so the next segment can be
    // marked from there. Seeking to the end point (rather
    // than not seeking at all) also resets lastPlayTime, so
    // playbackTick does not see a segment-end crossing and
    // jump to the next/first segment.
    [self seekPlayhead:MAX(0, MIN(self.duration, endTime)) exact:YES];
    [self resumePlaybackIfWanted];
    [self updateTimelineUI];
}
- (void)exportTapped {
    if (self.marking) { [self showToast:@"先点结束完成片段"]; return; }
    if (!self.segments.count) { [self showToast:@"先点开始选一段"]; return; }
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:
            @"导出 %ld 段", (long)self.segments.count]
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) ws = self;
    [sheet addAction:[UIAlertAction
        actionWithTitle:[NSString stringWithFormat:
            @"分段（%ld条）", (long)self.segments.count]
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) { [ws exportSeparate]; }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:@"拼接"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) { [ws exportSpliced]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.exportBtn;
    sheet.popoverPresentationController.sourceRect = self.exportBtn.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)setExporting:(BOOL)on {
    self.exportInFlight = on; // v4.98
    if (on) self.exportCancelled = NO;
    self.speedControl.userInteractionEnabled = !on;
    self.exportBtn.enabled = !on;
    self.startEndBtn.enabled = !on;
    self.playPauseBtn.enabled = !on;
    self.startEndStack.alpha = on ? 0.35 : 1.0;
    self.playPauseIcon.alpha = on ? 0.35 : 1.0;
    self.doneBtn.enabled = !on && self.dirty;
    [self.exportBtn setTitle:on ? @"导出中…" : @"导出"
        forState:UIControlStateNormal];
    if (on) { [self.player pause]; [self showExportProgress]; }
    else { [self hideExportProgress]; [self resumePlaybackIfWanted]; }
}
- (void)exportSpliced {
    self.pendingOverwrite = NO; // 导出 always saves a copy
    [self setExporting:YES];
    __weak typeof(self) ws = self;
    [self exportVideoRanges:self.segments completion:^(NSURL *url) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (url) [ws finishSave:url];
            else { [ws setExporting:NO]; [ws showToast:@"导出失败"]; }
        });
    }];
}
- (void)exportSeparate {
    self.pendingOverwrite = NO;
    [self setExporting:YES];
    NSMutableArray *urls = [NSMutableArray array];
    [self exportSeparateAt:0 urls:urls];
}
- (void)exportSeparateAt:(NSInteger)idx urls:(NSMutableArray *)urls {
    if (self.exportCancelled) { // v4.98
        for (NSURL *u in urls)
            [[NSFileManager defaultManager] removeItemAtURL:u
                                                      error:nil];
        return;
    }
    if (idx >= (NSInteger)self.segments.count) {
        [self.exportHUD update:1 detail:@"100%"];
        [self hideExportProgress];
        if (self.onSaveMultiple) self.onSaveMultiple(urls);
        else for (NSURL *u in urls) if (self.onSave) self.onSave(u);
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    self.exportBase = self.segments.count
        ? (double)idx / self.segments.count : 0;
    self.exportSpan = self.segments.count
        ? 1.0 / self.segments.count : 1;
    __weak typeof(self) ws = self;
    [self exportVideoRanges:@[self.segments[idx]] completion:^(NSURL *url) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!url) {
                [ws setExporting:NO];
                if (ws.exportCancelled) { // v4.98: save nothing
                    for (NSURL *u in urls)
                        [[NSFileManager defaultManager]
                            removeItemAtURL:u error:nil];
                    return;
                }
                [ws showToast:idx ? @"部分导出失败" : @"导出失败"];
                if (urls.count) {
                    if (ws.onSaveMultiple) ws.onSaveMultiple(urls);
                    else for (NSURL *u in urls) if (ws.onSave) ws.onSave(u);
                }
                return;
            }
            [urls addObject:url];
            [ws exportSeparateAt:idx + 1 urls:urls];
        });
    }];
}
- (void)deleteSegmentTapped {
    if (self.selectedSegment < 0 ||
        self.selectedSegment >= (NSInteger)self.segments.count) return;
    [self.segments removeObjectAtIndex:self.selectedSegment];
    self.selectedSegment = -1;
    [self markDirty:YES];
    [self updateTimelineUI];
}
- (void)precisionRangeMin:(double *)mn max:(double *)mx {
    CGFloat vw = self.timelineScroll.bounds.size.width;
    double fit = vw / MAX(0.01, self.duration);
    double cap = MIN(MAX(fit * 10, 80), MAX(fit, 8000 / MAX(0.01, self.duration)));
    if (mn) *mn = fit;
    if (mx) *mx = MAX(fit, cap);
}
- (void)syncPrecisionSlider {
    if (!self.isVideo || !self.precisionSlider) return;
    double mn, mx; [self precisionRangeMin:&mn max:&mx];
    if (mx <= mn || self.pxPerSec <= 0) { self.precisionSlider.value = 0.5; return; }
    double v = log(MAX(mn, MIN(mx, self.pxPerSec)) / mn) / log(mx / mn);
    self.precisionSlider.value = (float)MAX(0, MIN(1, v));
}
- (void)precisionChanged:(UISlider *)slider {
    // Stepless: logarithmic px/sec between fit and the cap,
    // anchored on the time under the stationary white bar.
    double mn, mx; [self precisionRangeMin:&mn max:&mx];
    self.pxPerSec = mn * pow(mx / mn, slider.value);
    [self layoutTimelineContent];
    [self updateTimelineUI:NO]; // resize redraws visible tiles
}
- (void)timelinePinch:(UIPinchGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        self.pinchStartPPS = self.pxPerSec;
    } else if (g.state == UIGestureRecognizerStateChanged ||
               g.state == UIGestureRecognizerStateEnded) {
        // v4.43: apply the Ended frame too (fast release).
        CGFloat vw = self.timelineScroll.bounds.size.width;
        double fit = vw / MAX(0.01, self.duration);
        double maxPPS = MIN(MAX(fit * 10, 80), MAX(fit, 8000 / self.duration));
        // Zoom around the time under the stationary bar.
        self.pxPerSec = MAX(fit, MIN(maxPPS, self.pinchStartPPS * g.scale));
        [self layoutTimelineContent];
        [self syncPrecisionSlider];
        [self updateTimelineUI:NO]; // resize redraws visible tiles
    }
}
- (void)loadTimelineThumbs {
    NSInteger count = self.duration <= 30 ? 24
                    : self.duration <= 120 ? 48 : 96;
    NSMutableArray *slots = [NSMutableArray arrayWithCapacity:count];
    for (NSInteger i = 0; i < count; i++) [slots addObject:[NSNull null]];
    self.thumbSlots = slots;
    self.thumbExact = [NSMutableIndexSet indexSet];
    self.timelineContent.thumbs = slots;
    NSInteger token = ++self.thumbLoadToken;
    // Memory cache first, keyed by path+size+mtime: reopening
    // the same file in this session paints the strip in
    // viewDidLoad, before the presentation animation ends.
    NSDictionary *attrs = [[NSFileManager defaultManager]
        attributesOfItemAtPath:self.sourceURL.path error:nil];
    if (attrs) {
        self.thumbMemoryKey = [NSString stringWithFormat:@"%@|%llu|%.0f|%ld",
            self.sourceURL.path,
            [attrs[NSFileSize] unsignedLongLongValue],
            [attrs[NSFileModificationDate] timeIntervalSince1970],
            (long)count];
        NSArray *cached = [LATimelineMemoryCache()
            objectForKey:self.thumbMemoryKey];
        if (cached.count == (NSUInteger)count) {
            [slots setArray:cached];
            [self.thumbExact addIndexesInRange:NSMakeRange(0, count)];
            [self.timelineContent setNeedsDisplay];
            return;
        }
    }
    // Disk cache (identity by content samples, so a fresh
    // system-library temp export still hits), else generate.
    NSURL *url = self.sourceURL;
    double duration = self.duration;
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *diskKey = LATimelineDiskKey(url, duration, count);
        NSArray *disk = LATimelineLoadDisk(diskKey, count);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ws || ws.thumbLoadToken != token) return;
            ws.thumbDiskKey = diskKey;
            if (disk) {
                [ws.thumbSlots setArray:disk];
                [ws.thumbExact addIndexesInRange:NSMakeRange(0, count)];
                if (ws.thumbMemoryKey)
                    [LATimelineMemoryCache() setObject:[disk copy]
                        forKey:ws.thumbMemoryKey cost:count * 60000];
                [ws.timelineContent setNeedsDisplay];
                return;
            }
            [ws generateTimelineThumbs:count token:token];
        });
    });
}
- (void)generateTimelineThumbs:(NSInteger)count token:(NSInteger)token {
    // Coarse pass: ~12 frames at block centres, wide tolerance
    // (nearest keyframe, no long-GOP exact seek), each arrival
    // placeholder-fills its whole block so the strip is fully
    // covered almost immediately. Refine pass then replaces
    // every slot at full strip resolution, uniform order.
    NSInteger stride = count > 48 ? 8 : 4;
    NSMutableArray *coarse = [NSMutableArray array];
    for (NSInteger i = stride / 2; i < count; i += stride)
        [coarse addObject:@(i)];
    __weak typeof(self) ws = self;
    [self generateThumbIndices:coarse count:count maxSize:112
        tolerance:MAX(0.5, self.duration / MAX(1, (NSInteger)coarse.count) / 2)
        token:token placeholderStride:stride completion:^{
            if (!ws || ws.thumbLoadToken != token) return;
            NSMutableArray *rest = [NSMutableArray array];
            for (NSInteger off = 0; off < stride; off++)
                for (NSInteger i = off; i < count; i += stride)
                    if (![coarse containsObject:@(i)])
                        [rest addObject:@(i)];
            [rest addObjectsFromArray:coarse]; // refresh coarse last
            [ws generateThumbIndices:rest count:count maxSize:160
                tolerance:MAX(0.5, ws.duration / count / 2)
                token:token placeholderStride:0 completion:^{
                    [ws finishTimelineThumbs:count token:token];
                }];
        }];
}
- (void)generateThumbIndices:(NSArray<NSNumber *> *)indices
                       count:(NSInteger)count
                     maxSize:(CGFloat)maxSize
                   tolerance:(double)tolerance
                       token:(NSInteger)token
           placeholderStride:(NSInteger)stride
                  completion:(void (^)(void))completion {
    if (!indices.count) { if (completion) completion(); return; }
    // 4 parallel generators, indices dealt round-robin so the
    // first arrivals already spread across the whole timeline.
    NSInteger lanes = MIN(4, (NSInteger)indices.count);
    __block NSInteger finished = 0;
    __block BOOL completed = NO;
    __weak typeof(self) ws = self;
    double duration = self.duration;
    for (NSInteger lane = 0; lane < lanes; lane++) {
        NSMutableArray *times = [NSMutableArray array];
        for (NSInteger j = lane; j < (NSInteger)indices.count; j += lanes) {
            NSInteger idx = [indices[j] integerValue];
            [times addObject:[NSValue valueWithCMTime:
                CMTimeMakeWithSeconds(duration * (idx + 0.5) / count, 600)]];
        }
        AVAssetImageGenerator *gen = [AVAssetImageGenerator
            assetImageGeneratorWithAsset:
                [AVURLAsset URLAssetWithURL:self.sourceURL options:nil]];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(maxSize, maxSize);
        gen.requestedTimeToleranceBefore =
            CMTimeMakeWithSeconds(tolerance, 600);
        gen.requestedTimeToleranceAfter =
            CMTimeMakeWithSeconds(tolerance, 600);
        if (!self.thumbGenerators)
            self.thumbGenerators = [NSMutableArray array];
        [self.thumbGenerators addObject:gen];
        [gen generateCGImagesAsynchronouslyForTimes:times
            completionHandler:^(CMTime t, CGImageRef cg, CMTime a,
                                AVAssetImageGeneratorResult r, NSError *e) {
                UIImage *img = cg ? LADecodedImage(cg) : nil;
                double sec = CMTimeGetSeconds(t);
                NSInteger idx = (NSInteger)llround(
                    sec / MAX(0.01, duration) * count - 0.5);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!ws || ws.thumbLoadToken != token) return;
                    if (img)
                        [ws placeTimelineThumb:img index:idx count:count
                            placeholderStride:stride];
                    if (++finished >= (NSInteger)indices.count &&
                        !completed) {
                        completed = YES;
                        if (completion) completion();
                    }
                });
            }];
    }
}
- (void)placeTimelineThumb:(UIImage *)img index:(NSInteger)idx
                     count:(NSInteger)count
         placeholderStride:(NSInteger)stride {
    if (idx < 0 || idx >= count ||
        idx >= (NSInteger)self.thumbSlots.count) return;
    self.thumbSlots[idx] = img;
    [self.thumbExact addIndex:idx];
    NSInteger lo = idx, hi = idx;
    if (stride > 1) {
        lo = MAX(0, idx - stride / 2);
        hi = MIN(count - 1, lo + stride - 1);
        lo = MAX(0, hi - stride + 1);
        for (NSInteger i = lo; i <= hi; i++)
            if (![self.thumbExact containsIndex:i])
                self.thumbSlots[i] = img;
    }
    self.timelineContent.thumbs = self.thumbSlots;
    CGFloat w = self.timelineContent.bounds.size.width;
    if (w > 0) {
        CGFloat tw = w / count;
        [self.timelineContent setNeedsDisplayInRect:
            CGRectMake(lo * tw, 0, (hi - lo + 1) * tw, 72)];
    } else {
        [self.timelineContent setNeedsDisplay];
    }
}
- (void)finishTimelineThumbs:(NSInteger)count token:(NSInteger)token {
    if (token != self.thumbLoadToken) return;
    // Only cache a (near-)complete strip; a mostly-failed load
    // retries next open instead of caching placeholders.
    if ((NSInteger)self.thumbExact.count < count * 9 / 10) return;
    NSArray *snapshot = [self.thumbSlots copy];
    if (self.thumbMemoryKey)
        [LATimelineMemoryCache() setObject:snapshot
            forKey:self.thumbMemoryKey cost:count * 60000];
    NSString *diskKey = self.thumbDiskKey;
    if (diskKey)
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            LATimelineSaveDisk(diskKey, snapshot);
        });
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
        // v4.89 order: duration/crop/flip/rotate.
        if (i == 0) { self.trimBox.hidden = NO; self.selTool = i; }
        if (i == 1) {
            [self cancelMarking];
            self.trimBox.hidden = YES; self.selTool = i;
        }
        if (i == 0 || i == 1) {
            [self updateAngleControlsVisibility];
            [self.view setNeedsLayout];
            [UIView animateWithDuration:0.35 delay:0
                usingSpringWithDamping:0.86 initialSpringVelocity:0.2
                options:0 animations:^{ [self.view layoutIfNeeded]; }
                completion:nil];
        }
        if (i == 2) [self openSttnEditor];
        if (i == 3) [self openWatermarkEditor];
        if (i == 4) [self flip];
        if (i == 5) [self rotate];
    } else {
        // v5.04 order: crop/inpaint/flip/rotate.
        if (i == 0 || i == 1) {
            self.selTool = i;
            [self updateAngleControlsVisibility];
            [self.view setNeedsLayout];
            [UIView animateWithDuration:0.35 delay:0
                usingSpringWithDamping:0.86 initialSpringVelocity:0.2
                options:0 animations:^{ [self.view layoutIfNeeded]; }
                completion:nil];
        }
        if (i == 2) [self openWatermarkEditor];
        if (i == 3) [self flip];
        if (i == 4) [self rotate];
    }
    [self.view setNeedsLayout];
    [self refreshToolSelection];
}
- (void)rotate {
    // v4.11 benchmark rotation: counter-clockwise 90 degrees,
    // the whole image turns as one rigid rect around the
    // centre, scaling to fit the new orientation, ease-out
    // with no overshoot; crop frame/dim and ruler + mode
    // circles fade out and come back after it lands; nothing
    // clips the image mid-turn.
    // v4.28 (benchmark recording, frame-measured): each turn
    // is ~0.3s and taps during a turn retarget immediately --
    // continuous tapping keeps it spinning with no dead time
    // (was 0.42s + 0.2s fade-in with taps blocked, ~0.62s per
    // turn). Controls stay hidden until the final landing.
    self.rotating = YES;
    NSInteger gen = ++self.rotateGen;
    if (self.quarterTurns == -4) self.quarterTurns = 0;
    self.quarterTurns -= 1;
    self.cropNorm = CGRectMake(0, 0, 1, 1); self.aspect = 0;
    self.contentScale = 1; self.contentOffset = CGPointZero;
    self.clipView.clipsToBounds = NO;
    // v4.23: no white rectangle / quad clip mid-turn; both
    // come back when the image lands.
    self.clipView.backgroundColor = [UIColor clearColor];
    self.whiteView.alpha = 0;
    self.perspView.clipsToBounds = NO;
    self.cropOverlay.userInteractionEnabled = NO;
    NSMutableArray<UIView *> *fade = [NSMutableArray arrayWithObject:self.cropOverlay];
    if (self.isVideo && !self.trimBox.hidden) {
        [fade addObject:self.trimBox];
        if (!self.deleteSegmentBtn.hidden) [fade addObject:self.deleteSegmentBtn];
    } else {
        [fade addObject:self.rulerBox];
        if (self.ratioBar) [fade addObject:self.ratioBar];
        [fade addObjectsFromArray:self.modeBtns];
    }
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.1 animations:^{
        for (UIView *v in fade) v.alpha = 0;
    }];
    [UIView animateWithDuration:0.3 delay:0
        options:UIViewAnimationOptionCurveEaseOut |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
        [self.view layoutIfNeeded];
    } completion:^(BOOL finished) {
        if (gen != self.rotateGen) return; // superseded tap
        self.clipView.clipsToBounds = YES;
        self.clipView.backgroundColor = [UIColor whiteColor];
        self.perspView.clipsToBounds = YES;
        [UIView animateWithDuration:0.15 animations:^{
            self.whiteView.alpha = 1;
            for (UIView *v in fade) v.alpha = 1;
        } completion:^(BOOL done) {
            if (gen != self.rotateGen) return;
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
    if (self.inpaintedImage) { // v5.04 还原 drops inpaint result
        self.inpaintedImage = nil;
        [self.inpaintOverlay clearMask];
        UIImage *full = [UIImage imageWithContentsOfFile:self.sourceURL.path];
        CGFloat longest = MAX(full.size.width, full.size.height);
        if (longest > 1600) {
            CGFloat k = 1600 / longest;
            CGSize sz = CGSizeMake(full.size.width * k, full.size.height * k);
            UIGraphicsBeginImageContextWithOptions(sz, NO, 1);
            [full drawInRect:CGRectMake(0, 0, sz.width, sz.height)];
            full = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
        }
        self.imageView.image = full;
    }
    self.cropNorm = CGRectMake(0, 0, 1, 1);
    self.quarterTurns = 0; self.flipped = NO; self.aspect = 0;
    self.straighten = 0; self.vertTilt = 0; self.horizTilt = 0;
    self.contentScale = 1; self.contentOffset = CGPointZero;
    self.angleSlider.value = 0; self.angleLabel.text = @"0°";
    [self applyRatioOpen:NO]; [self refreshModeCircles];
    if (self.isVideo) {
        // v4.98: 还原 clears speed too (slider, preview rate).
        self.speed = 1.0;
        self.speedControl.speedValue = 1.0;
        if (!self.userPaused && self.player.rate > 0)
            self.player.rate = 1.0;
        [self cancelMarking];
        [self.segments removeAllObjects];
        self.selectedSegment = -1;
        [self seekPlayhead:0 exact:YES];
        [self updateTimelineUI];
    }
    [self.view setNeedsLayout];
    [self markDirty:NO];
}
- (void)autoTapped { [self resetAll]; }
- (void)cancelTapped {
    // v4.98: cancel during export really cancels: kill the
    // session and make finishSave drop the result, so a 0.1x
    // export no longer overwrites the original after dismiss.
    if (self.exportInFlight) {
        self.exportCancelled = YES;
        [self.exportSession cancelExport];
    }
    // v4.08 user: cancel mid-edit exits directly, no confirm.
    [self dismissViewControllerAnimated:YES completion:nil];
}
// v4.23: cropNorm is a fraction of the rotated canvas, so a
// locked ratio must be computed against the canvas size and
// re-derived when straightening changes that size -- otherwise
// the saved output is not the selected ratio.
- (void)maintainAspectCrop {
    if (self.aspect <= 0) return;
    CGSize canvas = [self canvasSize];
    CGRect c = self.cropNorm;
    CGFloat wantH = c.size.width * canvas.width /
        (self.aspect * MAX(1, canvas.height));
    if (wantH <= 1) {
        c.origin.y += (c.size.height - wantH) / 2;
        c.size.height = wantH;
    } else {
        CGFloat wantW = self.aspect * canvas.height / MAX(1, canvas.width);
        c.origin.x += (c.size.width - wantW) / 2;
        c.size.width = wantW;
        c.origin.y += (c.size.height - 1) / 2;
        c.size.height = 1;
    }
    c.origin.x = MAX(0, MIN(c.origin.x, 1 - c.size.width));
    c.origin.y = MAX(0, MIN(c.origin.y, 1 - c.size.height));
    self.cropNorm = c;
}
- (CGFloat)fullScreenAspect {
    // v4.99: full screen 9:19.5 (iPhone 16/17/18 Pro Max),
    // fixed ratio; landscape media gets the reciprocal.
    CGSize ms = [self canvasSize];
    CGFloat r = 9.0 / 19.5;
    return ms.width > ms.height ? 1.0 / r : r;
}
- (void)applyAspect:(CGFloat)aspect {
    self.aspect = aspect;
    if (aspect <= 0) { self.cropNorm = CGRectMake(0, 0, 1, 1); }
    else {
        CGSize ms = [self canvasSize];
        CGFloat w = 1, h = ms.width / aspect / ms.height;
        if (h > 1) { h = 1; w = aspect * ms.height / ms.width; }
        self.cropNorm = CGRectMake((1 - w) / 2, (1 - h) / 2, w, h);
    }
    [self.view setNeedsLayout];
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
    title.text = self.isVideo ? @"设置视频比例" : @"设置图片比例";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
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
    NSArray *names = @[@"还原", @"自由", @"全屏", @"16:9", @"3:2", @"4:3",
                       @"1:1", @"3:4", @"2:3", @"9:16"];
    NSArray *vals = @[@-1, @0, @([self fullScreenAspect]), @(16.0/9),
                      @(3.0/2), @(4.0/3), @1, @(3.0/4), @(2.0/3), @(9.0/16)];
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
        // Label-colour ring, re-resolved on trait flips
        // (plain UIButton: LASetDynamicBorderColor stores it;
        // the sheet is rebuilt per open in the current trait).
        LASetDynamicBorderColor(b, [UIColor labelColor]);
        // v4.09: shrunk so all nine fit one row, no scrolling
        // to reach the right side (fig4 proportions).
        CGFloat widths[] = {36, 42, 42, 44, 40, 40, 36, 30, 28, 36};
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
    // v4.20: ambient is drawn at 32px; without a cap this
    // decoded a full-resolution frame at editor open,
    // competing with the thumbnail strip for the decoder.
    gen.maximumSize = CGSizeMake(64, 64);
    gen.requestedTimeToleranceBefore = CMTimeMake(1, 1);
    gen.requestedTimeToleranceAfter = CMTimeMake(1, 1);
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
- (void)updateAngleControlsVisibility {
    // Image: always (ratio sheet hides via applyRatioOpen).
    // Video: only on the crop tool (duration tool has trimBox).
    BOOL show = (!self.isVideo && self.selTool != 1) ||
        (self.isVideo && self.trimBox.hidden); // v5.04
    if (self.ratioOpen) show = NO;
    self.rulerBox.hidden = !show;
    for (UIButton *b in self.modeBtns) b.hidden = !show;
    self.rulerBox.userInteractionEnabled = show;
    for (UIButton *b in self.modeBtns) b.userInteractionEnabled = show;
}
- (CGFloat)rulerValueForMode:(NSInteger)mode {
    return mode == 0 ? self.straighten
         : mode == 1 ? self.vertTilt : self.horizTilt;
}
- (void)setRulerValue:(CGFloat)v forMode:(NSInteger)mode {
    if (mode == 0) { self.straighten = v; [self maintainAspectCrop]; }
    else if (mode == 1) self.vertTilt = v;
    else self.horizTilt = v;
}
- (void)refreshModeCircles {
    for (NSInteger i = 0; i < (NSInteger)self.modeBtns.count; i++) {
        UIButton *b = self.modeBtns[i];
        UILabel *val = [b viewWithTag:410];
        CGFloat v = [self rulerValueForMode:i];
        // v4.31 benchmark: the selected circle shows its number
        // live while adjusting and after; yellow ring while
        // non-zero. Own label, never the button title.
        if (i == self.rulerMode && v != 0) {
            [b setImage:nil forState:UIControlStateNormal];
            val.text = [NSString stringWithFormat:@"%.0f", v];
            val.hidden = NO;
            LASetDynamicBorderColor(b, [UIColor systemYellowColor]);
        } else {
            val.hidden = YES;
            [b setImage:[self modeIcon:i] forState:UIControlStateNormal];
            LASetDynamicBorderColor(b, v != 0
                ? [UIColor systemYellowColor]
                : LADynamicColor(
                      [UIColor colorWithWhite:0 alpha:0.33],
                      [UIColor colorWithWhite:1 alpha:0.38]));
        }
    }
}
- (void)modeTapped:(UIButton *)b {
    if (b.tag == self.rulerMode) {
        // v4.31 benchmark: tapping the selected circle after
        // adjusting resets that angle to the default (0),
        // animated back; other circles keep their values.
        CGFloat v = [self currentRulerValue];
        if (v == 0) return;
        UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleLight];
        [fb impactOccurred];
        NSInteger mode = self.rulerMode;
        [self setRulerValue:0 forMode:mode];
        [self refreshModeCircles];
        [self.view setNeedsLayout];
        [UIView animateWithDuration:0.35 delay:0
            usingSpringWithDamping:0.86 initialSpringVelocity:0.2
            options:0 animations:^{ [self.view layoutIfNeeded]; }
            completion:nil];
        [self markDirty:YES];
        return;
    }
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
        [self setRulerValue:v forMode:self.rulerMode];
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
    self.orientBtn.backgroundColor = LADynamicColor(
        [UIColor colorWithWhite:0.55 alpha:0.55],
        [UIColor colorWithWhite:1 alpha:0.25]);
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
    {
        NSArray *rvals = @[@-1, @0, @([self fullScreenAspect]),
                           @(16.0/9), @(3.0/2), @(4.0/3), @1,
                           @(3.0/4), @(2.0/3), @(9.0/16)];
        for (NSInteger i = 0; i < (NSInteger)rvals.count; i++) {
            UIButton *rb = [self.ratioBar.contentView viewWithTag:500 + i];
            if (!rb) continue;
            CGFloat v = [rvals[i] doubleValue];
            BOOL sel = (v == 0 && self.aspect == 0) ||
                       (v > 0 && fabs(v - self.aspect) < 0.01);
            rb.backgroundColor = sel ? [UIColor systemBlueColor]
                                     : [UIColor clearColor];
            [rb setTitleColor:sel ? [UIColor whiteColor]
                                  : [UIColor labelColor]
                     forState:UIControlStateNormal];
        }
    }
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
        b.backgroundColor = sel ? LADynamicColor(
                                      [UIColor colorWithWhite:0.55 alpha:0.55],
                                      [UIColor colorWithWhite:1 alpha:0.25])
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
    self.ratioStrip.userInteractionEnabled = open;
    self.orientBtn.userInteractionEnabled = open;
    [self updateAngleControlsVisibility];
    [LADiagnostics log:@"editor ratio done"];
}
- (void)toggleRatio {
    self.selTool = 0;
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
- (void)showExportProgress {
    if (self.exportHUD) return;
    self.exportBase = 0; self.exportSpan = 1;
    __weak typeof(self) ws = self;
    self.exportHUD = [LAProgressHUD showOn:self.view title:@"正在导出"
        cancel:^{ [ws cancelTapped]; }];
    [self.exportTimer invalidate];
    self.exportTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
        repeats:YES block:^(NSTimer *t) {
            AVAssetExportSession *ex = ws.exportSession;
            if (!ex) return;
            double f = ws.exportBase +
                ws.exportSpan * MAX(0, MIN(1, ex.progress));
            [ws.exportHUD update:f detail:nil];
        }];
}
- (void)hideExportProgress {
    [self.exportTimer invalidate]; self.exportTimer = nil;
    [self.exportHUD dismiss]; self.exportHUD = nil;
}
- (void)startSaveOverwrite:(BOOL)overwrite {
    if (self.exportInFlight) return; // v4.98: no concurrent export
    self.exportInFlight = YES;
    self.exportCancelled = NO;
    self.speedControl.userInteractionEnabled = NO;
    self.pendingOverwrite = overwrite;
    self.doneBtn.enabled = NO;
    [self showExportProgress]; // v5.03
    [self.player pause];
    if (self.isVideo) {
        NSArray *ranges = self.segments.count ? self.segments
            : @[@{@"s": @0, @"e": @(self.duration)}];
        __weak typeof(self) ws = self;
        [self exportVideoRanges:ranges completion:^(NSURL *url) {
            [ws finishSave:url];
        }];
    }
    else [self exportImage];
}
- (void)finishSave:(NSURL *)url {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.exportInFlight = NO;
        self.exportSession = nil;
        [self hideExportProgress]; // v5.03
        self.speedControl.userInteractionEnabled = YES;
        if (self.exportCancelled) {
            // v4.98: user cancelled mid-export; drop the file,
            // never overwrite / save a copy behind their back.
            if (url) [[NSFileManager defaultManager]
                removeItemAtURL:url error:nil];
            return;
        }
        if (!url) {
            // Export failed: stay in the editor, let them retry
            // instead of dismissing silently (pre-v4.33 did).
            self.doneBtn.enabled = self.dirty;
            [self showToast:@"导出失败"];
            return;
        }
        if (self.pendingOverwrite && self.onSaveOverwrite)
            self.onSaveOverwrite(url);
        else if (self.onSave) self.onSave(url);
        [self dismissViewControllerAnimated:YES completion:nil];
    });
}

// v5.05 加水印: ported batch-watermark editor, full screen.
// 完成 tap = overwrite (revertable), long-press = copy.
- (void)openWatermarkEditor {
    WMTemplate *tpl = [WMTemplate loadTemplate];
    __weak typeof(self) ws = self;
    void (^done)(WMTemplate *, BOOL) = ^(WMTemplate *saved, BOOL copy) {
        [ws exportWatermark:saved copy:copy];
    };
    LAWatermarkEditor *wm;
    if (self.isVideo) {
        wm = [[LAWatermarkEditor alloc] initWithTemplate:tpl
            videoURL:self.sourceURL onDone:done];
    } else {
        UIImage *img = [UIImage imageWithContentsOfFile:self.sourceURL.path];
        wm = [[LAWatermarkEditor alloc] initWithTemplate:tpl
            previewImage:img onDone:done];
    }
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:wm];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:nav animated:YES completion:nil];
}
// v5.09 视频去水印: STTN module ported from QuZimu v1.10.
// 底部双按钮覆盖原视频（可复原）/另存为新视频；外部只读时
// 覆盖自动落拷贝路径（onSave）。
// v5.12: onSave/onSaveOverwrite are asynchronous for the
// system library (requestContentEditingInput, then copy the
// edited file; PHAsset creation reads the file later), but
// this callback reported completion immediately and the
// processing screen deleted the temp output right after --
// so overwrite silently kept the original and 另存 created
// nothing. Copy the finished file to our own temp first;
// that copy outlives the processing screen's cleanup.
- (void)openSttnEditor {
    [self.player pause];
    __weak typeof(self) ws = self;
    __block BOOL savedCopy = NO;
    UIViewController *presenter = self.presentingViewController;
    UIViewController *vc = [LASttnFactory
        makeViewControllerWithURLs:@[self.sourceURL]
        names:@[self.sourceURL.lastPathComponent ?: @"视频"]
        onItemDone:^(NSInteger index, NSURL *outputURL, BOOL copy,
                     void (^completion)(BOOL, NSString *)) {
            (void)index;
            NSString *ext = outputURL.pathExtension.length
                ? outputURL.pathExtension : @"mp4";
            NSURL *keep = [NSURL fileURLWithPath:
                [NSTemporaryDirectory() stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"la-sttn-save-%@.%@",
                        NSUUID.UUID.UUIDString, ext]]];
            NSError *err = nil;
            if (![[NSFileManager defaultManager]
                    copyItemAtURL:outputURL toURL:keep error:&err]) {
                completion(NO, err.localizedDescription
                    ?: @"成品文件读取失败");
                return;
            }
            savedCopy = copy || !ws.overwriteEnabled;
            if (!copy && ws.overwriteEnabled && ws.onSaveOverwrite)
                ws.onSaveOverwrite(keep);
            else if (ws.onSave) ws.onSave(keep);
            else {
                completion(NO, @"没有保存入口");
                return;
            }
            completion(YES, nil);
        }
        onFinish:^(NSInteger success, NSArray<NSString *> *failures,
                   BOOL cancelled) {
            (void)failures; (void)cancelled;
            [ws dismissViewControllerAnimated:YES completion:^{
                if (success > 0) {
                    [ws dismissViewControllerAnimated:YES
                        completion:^{
                        // v5.12: the viewer's own save toast fired
                        // under the presented editor and expired
                        // unseen; say where it landed now.
                        if (presenter.view)
                            LAShowToast(presenter.view, savedCopy
                                ? @"已另存为新视频"
                                : @"已覆盖原视频");
                    }];
                }
            }];
        }];
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:nav animated:YES completion:nil];
}
- (void)exportWatermark:(WMTemplate *)tpl copy:(BOOL)copy {
    UIViewController *host = self.presentedViewController ?: self;
    WMExportJob *job = [[WMExportJob alloc] init];
    job.inputURL = self.sourceURL;
    NSString *ext = self.isVideo ? @"mp4" : @"jpg";
    NSString *out = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"la-wm-%@.%@",
            [[NSUUID UUID] UUIDString], ext]];
    job.outputURL = [NSURL fileURLWithPath:out];
    __block LAProgressHUD *hud = [LAProgressHUD showOn:host.view
        title:@"正在加水印" cancel:^{ job.cancelled = YES; }];
    BOOL isVideo = self.isVideo;
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CIImage *wmImg = [CIImage imageWithContentsOfURL:
            [NSURL fileURLWithPath:[WMTemplate watermarkImagePath]]];
        NSError *err = nil;
        BOOL ok = isVideo
            ? [WMExporter exportJob:job template:tpl watermarkImage:wmImg
                progress:^(double fr) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [hud update:fr detail:nil]; });
                } error:&err]
            : [WMExporter exportImageJob:job template:tpl watermarkImage:wmImg
                progress:^(double fr) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [hud update:fr detail:nil]; });
                } error:&err];
        dispatch_async(dispatch_get_main_queue(), ^{
            [hud dismiss];
            if (!ok || job.cancelled) {
                if (!job.cancelled) {
                    UIAlertController *a = [UIAlertController
                        alertControllerWithTitle:@"加水印失败"
                        message:err.localizedDescription ?: @"导出失败"
                        preferredStyle:UIAlertControllerStyleAlert];
                    [a addAction:[UIAlertAction actionWithTitle:@"好"
                        style:UIAlertActionStyleDefault handler:nil]];
                    [host presentViewController:a animated:YES completion:nil];
                }
                return;
            }
            NSURL *url = job.outputURL;
            [ws dismissViewControllerAnimated:YES completion:^{
                if (!copy && ws.overwriteEnabled && ws.onSaveOverwrite)
                    ws.onSaveOverwrite(url);
                else if (ws.onSave) ws.onSave(url);
                [ws dismissViewControllerAnimated:YES completion:nil];
            }];
        });
    });
}
- (void)refreshInpaintBar {
    for (NSInteger i = 0; i < 6; i++) {
        UIButton *ib = [self.inpaintBar.contentView viewWithTag:600 + i];
        BOOL sel = (i == 0 && !self.inpaintOverlay.boxMode) ||
                   (i == 1 && self.inpaintOverlay.boxMode);
        ib.backgroundColor = sel ? [UIColor systemBlueColor]
                                 : [UIColor clearColor];
        [ib setTitleColor:sel ? [UIColor whiteColor] : [UIColor labelColor]
                 forState:UIControlStateNormal];
    }
}
- (void)inpaintBarTapped:(NSInteger)i {
    if (i == 0) self.inpaintOverlay.boxMode = NO;
    else if (i == 1) self.inpaintOverlay.boxMode = YES;
    else if (i == 2) {
        self.inpaintOverlay.boxMode = YES;
        [self.inpaintOverlay addBox];
    }
    else if (i == 3) [self.inpaintOverlay undoStroke];
    else if (i == 4) [self.inpaintOverlay clearMask];
    else [self startInpaint];
    [self refreshInpaintBar];
}
- (void)startInpaint {
    if (!self.inpaintOverlay.hasMask) {
        [self showToast:@"先涂抹或框选水印"];
        return;
    }
    // Mask coords are in untransformed media space.
    if (self.quarterTurns % 4 != 0 || self.flipped ||
        self.straighten != 0 || self.vertTilt != 0 || self.horizTilt != 0 ||
        !CGRectEqualToRect(self.cropNorm, CGRectMake(0, 0, 1, 1))) {
        [self showToast:@"先点还原再去水印"];
        return;
    }
    UIImage *src = self.inpaintedImage ?:
        [UIImage imageWithContentsOfFile:self.sourceURL.path];
    if (!src) { [self showToast:@"图片读取失败"]; return; }
    __weak typeof(self) ws = self;
    self.inpaintHUD = [LAProgressHUD showOn:self.view title:@"正在去水印"
        cancel:^{ [LAInpaint cancelCurrent]; }];
    [LAInpaint inpaintImage:src overlay:self.inpaintOverlay
        progress:^(double f, NSString *detail) {
            [ws.inpaintHUD update:f detail:detail];
        } completion:^(UIImage *result, NSString *error) {
            [ws.inpaintHUD dismiss]; ws.inpaintHUD = nil;
            if (!result) {
                [ws showToast:error ?: @"去水印失败"];
                return;
            }
            ws.inpaintedImage = result;
            [ws.inpaintOverlay clearMask];
            UIImage *preview = result;
            CGFloat longest = MAX(result.size.width, result.size.height);
            if (longest > 1600) {
                CGFloat k = 1600 / longest;
                CGSize sz = CGSizeMake(result.size.width * k,
                                       result.size.height * k);
                UIGraphicsBeginImageContextWithOptions(sz, NO, 1);
                [result drawInRect:CGRectMake(0, 0, sz.width, sz.height)];
                preview = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
            }
            ws.imageView.image = preview;
            [ws markDirty:YES];
            [ws showToast:@"去水印完成"];
        }];
}
- (void)exportImage {
    NSURL *src = self.sourceURL;
    CGRect crop = [self effectiveCropNorm];
    NSInteger turns = self.quarterTurns;
    BOOL flipped = self.flipped;
    CGFloat straighten = self.straighten;
    CGFloat vert = self.vertTilt, horiz = self.horizTilt;
    UIImage *inpainted = self.inpaintedImage; // v5.04
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self.exportHUD update:0.15 detail:nil];
        UIImage *img = inpainted ?: [UIImage imageWithContentsOfFile:src.path];
        if (!img) { [self finishSave:nil]; return; }
        [self.exportHUD update:0.45 detail:nil];
        // Normalize orientation onto white (preview shows the
        // image over a white canvas, so transparent pixels and
        // the rotated corners save white, not black/transparent).
        UIGraphicsBeginImageContextWithOptions(img.size, YES, img.scale);
        [[UIColor whiteColor] setFill];
        UIRectFill(CGRectMake(0, 0, img.size.width, img.size.height));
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
            UIGraphicsBeginImageContextWithOptions(out, YES, img.scale);
            [[UIColor whiteColor] setFill];
            UIRectFill(CGRectMake(0, 0, out.width, out.height));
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
            // Same quadrilateral as the preview homography
            // (LAPerspectiveTransform), converted to Core Image
            // bottom-left coordinates. Horizontal now applies
            // too (it was computed and discarded before v4.23).
            CIImage *ci = [CIImage imageWithCGImage:img.CGImage];
            CGFloat W = img.size.width * img.scale, H = img.size.height * img.scale;
            CGFloat vx = vert * 0.004 * W, hy = horiz * 0.004 * H;
            CIFilter *f = [CIFilter filterWithName:@"CIPerspectiveTransform"];
            [f setValue:ci forKey:kCIInputImageKey];
            [f setValue:[CIVector vectorWithX:vx Y:H + hy] forKey:@"inputTopLeft"];
            [f setValue:[CIVector vectorWithX:W - vx Y:H - hy] forKey:@"inputTopRight"];
            [f setValue:[CIVector vectorWithX:-vx Y:-hy] forKey:@"inputBottomLeft"];
            [f setValue:[CIVector vectorWithX:W + vx Y:hy] forKey:@"inputBottomRight"];
            // White outside the quad, matching the preview canvas.
            CIImage *white = [[CIImage imageWithColor:[CIColor whiteColor]]
                imageByCroppingToRect:CGRectMake(0, 0, W, H)];
            CIImage *comp = [f.outputImage imageByCompositingOverImage:white];
            CIContext *ctx = [CIContext contextWithOptions:nil];
            CGImageRef outCG = [ctx createCGImage:comp
                fromRect:CGRectMake(0, 0, W, H)];
            if (outCG) {
                img = [UIImage imageWithCGImage:outCG scale:img.scale
                                    orientation:UIImageOrientationUp];
                CGImageRelease(outCG);
            }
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
        [self.exportHUD update:0.8 detail:nil];
        NSData *data = UIImageJPEGRepresentation(img, 0.92);
        [self.exportHUD update:0.95 detail:nil];
        NSURL *out = [self tempURL:@"jpg"];
        [data writeToURL:out atomically:YES];
        [self finishSave:out];
    });
}
- (void)exportVideoRanges:(NSArray *)ranges
               completion:(void (^)(NSURL *))completion {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.sourceURL options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) { completion(nil); return; }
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
    // v4.13/v4.14: ranges concatenated in order (all segments
    // for splice/完成, one segment per file for 分段导出).
    // Original file is never touched.
    AVMutableCompositionTrack *vt = [comp addMutableTrackWithMediaType:AVMediaTypeVideo
        preferredTrackID:kCMPersistentTrackID_Invalid];
    AVAssetTrack *at = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    AVMutableCompositionTrack *ct = at
        ? [comp addMutableTrackWithMediaType:AVMediaTypeAudio
            preferredTrackID:kCMPersistentTrackID_Invalid] : nil;
    CMTime cursor = kCMTimeZero;
    for (NSDictionary *g in ranges) {
        double start = [g[@"s"] doubleValue];
        double end = [g[@"e"] doubleValue];
        CMTimeRange range = CMTimeRangeMake(
            CMTimeMakeWithSeconds(start, 600),
            CMTimeMakeWithSeconds(MAX(0.1, end - start), 600));
        NSError *err = nil;
        if (![vt insertTimeRange:range ofTrack:track atTime:cursor error:&err]) {
            [LADiagnostics log:[NSString stringWithFormat:
                @"editor export segment insert failed %@", err]];
            completion(nil);
            return;
        }
        if (ct) {
            CMTimeRange arange = CMTimeRangeGetIntersection(range, at.timeRange);
            if (CMTimeCompare(arange.duration, kCMTimeZero) > 0)
                [ct insertTimeRange:arange ofTrack:at
                    atTime:CMTimeAdd(cursor,
                        CMTimeSubtract(arange.start, range.start)) error:nil];
        }
        cursor = CMTimeAdd(cursor, range.duration);
    }
    // v4.97: retime the whole composition (segments/splice
    // included). Audio pitch is preserved at export via
    // audioTimePitchAlgorithm below.
    BOOL speedChange = fabs(self.speed - 1.0) > 0.001;
    if (speedChange && CMTimeCompare(cursor, kCMTimeZero) > 0) {
        [comp scaleTimeRange:CMTimeRangeMake(kCMTimeZero, cursor)
                  toDuration:CMTimeMakeWithSeconds(
                      CMTimeGetSeconds(cursor) / self.speed, 600)];
    }
    AVMutableVideoComposition *vc = [AVMutableVideoComposition videoComposition];
    // v4.84 original frame rate, normalized: never force
    // 30fps, but never trust minFrameDuration raw either --
    // on variable-rate / Dolby Vision tracks it can be a
    // single timescale tick (e.g. 1/600), which v4.83 turned
    // into a 500+fps export after cropping. Derive fps from
    // nominalFrameRate, round it, clamp to a sane range
    // (original rate, max 240), and use CMTimeMake(1, fps).
    double rate = track.nominalFrameRate;
    if (!(rate > 0)) {
        CMTime minDur = track.minFrameDuration;
        if (CMTIME_IS_VALID(minDur) && !CMTIME_IS_INDEFINITE(minDur) &&
            CMTimeCompare(minDur, kCMTimeZero) > 0) {
            double secs = CMTimeGetSeconds(minDur);
            if (secs > 0) rate = 1.0 / secs;
        }
    }
    NSInteger fps = rate > 0 ? (NSInteger)llround(rate) : 30;
    if (fps < 1) fps = 30;
    if (fps > 240) fps = 240;
    vc.frameDuration = CMTimeMake(1, (int32_t)fps);
    // v4.83 original colour space (HDR stays tagged as source).
    CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)
        track.formatDescriptions.firstObject;
    if (fmt) {
        NSDictionary *ext = (__bridge NSDictionary *)
            CMFormatDescriptionGetExtensions(fmt);
        vc.colorPrimaries = ext[(id)kCMFormatDescriptionExtension_ColorPrimaries];
        vc.colorTransferFunction =
            ext[(id)kCMFormatDescriptionExtension_TransferFunction];
        vc.colorYCbCrMatrix = ext[(id)kCMFormatDescriptionExtension_YCbCrMatrix];
    }
    if (self.straighten != 0 || self.vertTilt != 0 || self.horizTilt != 0 ||
        self.flipped || self.quarterTurns % 4 != 0) {
        // v4.31 angle path: same canvas geometry as preview.
        // v4.46: flip/quarter-turns take it too -- cropNorm is
        // a fraction of the displayed canvas, so a ratio crop
        // chosen after flipping/rotating must crop the canvas,
        // not the unrotated source rect (wrong side / swapped
        // axes on the affine path).
        CGSize canvas = [self canvasSize];
        CGRect ec = [self effectiveCropNorm];
        CGRect cropRect = CGRectMake(canvas.width * ec.origin.x,
            canvas.height * ec.origin.y,
            canvas.width * ec.size.width, canvas.height * ec.size.height);
        cropRect.size.width = MAX(2, floor(cropRect.size.width / 2) * 2);
        cropRect.size.height = MAX(2, floor(cropRect.size.height / 2) * 2);
        vc.renderSize = cropRect.size;
        vc.customVideoCompositorClass = [LAAngleVideoCompositor class];
        LAAngleVideoInstruction *ins = [[LAAngleVideoInstruction alloc] init];
        ins.timeRange = CMTimeRangeMake(kCMTimeZero, comp.duration);
        ins.canvasSize = canvas;
        ins.cropRect = cropRect;
        ins.vertTilt = self.vertTilt;
        ins.horizTilt = self.horizTilt;
        // preferred -> centre -> flip -> quarter+straighten ->
        // canvas centre (point order, UIKit coords).
        CGAffineTransform t = track.preferredTransform;
        t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(
            -natural.width / 2, -natural.height / 2));
        if (self.flipped)
            t = CGAffineTransformConcat(t, CGAffineTransformMakeScale(-1, 1));
        t = CGAffineTransformConcat(t, CGAffineTransformMakeRotation(
            self.quarterTurns * M_PI_2 + self.straighten * M_PI / 180.0));
        t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(
            canvas.width / 2, canvas.height / 2));
        ins.sourceTransform = t;
        ins.layerInstructions = @[[AVMutableVideoCompositionLayerInstruction
            videoCompositionLayerInstructionWithAssetTrack:vt]];
        vc.instructions = @[ins];
    } else {
        vc.renderSize = render;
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
    }
    // v4.83 original quality route:
    // - Trim/concatenate only (full frame, no crop/rotate/flip/
    //   angle): Passthrough remux, samples copied bit-exact --
    //   original codec, bitrate, frame rate, resolution, HDR.
    // - Any visual change: re-encode at original pixel size
    //   (renderSize above is source pixels, crop = crop-region
    //   source pixels, never scaled) with HEVC HighestQuality
    //   when compatible, else HighestQuality. No bitrate cap
    //   is set by us; the preset picks its highest.
    CGRect ecrop = [self effectiveCropNorm];
    BOOL visualChange = self.straighten != 0 || self.vertTilt != 0 ||
        self.horizTilt != 0 || self.flipped ||
        self.quarterTurns % 4 != 0 ||
        fabs(ecrop.origin.x) > 0.001 || fabs(ecrop.origin.y) > 0.001 ||
        fabs(ecrop.size.width - 1) > 0.001 ||
        fabs(ecrop.size.height - 1) > 0.001;
    NSArray *compatible = [AVAssetExportSession
        exportPresetsCompatibleWithAsset:comp];
    // v4.87: Passthrough is NEVER in the compatible-presets
    // array (Apple header: "not included in the arrays
    // returned by exportPresetsCompatibleWithAsset"), so the
    // old containsObject gate was always NO and every
    // trim-only export silently re-encoded at HEVC
    // HighestQuality -- the "只剪时长也很慢" bug. Trim /
    // splice with no visual change goes straight to
    // passthrough remux; failure falls back to re-encode.
    BOOL passthrough = !visualChange && !speedChange; // v4.97 1x only
    NSString *preset = passthrough ? AVAssetExportPresetPassthrough
        : ([compatible containsObject:AVAssetExportPresetHEVCHighestQuality]
            ? AVAssetExportPresetHEVCHighestQuality
            : AVAssetExportPresetHighestQuality);
    __block void (^runExport)(NSString *, BOOL) = nil;
    runExport = ^(NSString *usePreset, BOOL isPassthrough) {
        // Single range: remux the original asset directly with
        // a timeRange -- no composition at all, sample copy
        // only, near-instant like system Photos. Multiple
        // ranges: composition + passthrough (segments are
        // sample-copied in order). Re-encode keeps comp + vc.
        BOOL singleTrim = isPassthrough && ranges.count == 1;
        AVAssetExportSession *ex = [[AVAssetExportSession alloc]
            initWithAsset:(singleTrim ? (AVAsset *)asset : (AVAsset *)comp)
            presetName:usePreset];
        if (singleTrim) {
            double s = [ranges[0][@"s"] doubleValue];
            double e = [ranges[0][@"e"] doubleValue];
            double total = CMTimeGetSeconds(asset.duration);
            if (total > 0) e = MIN(e, total);
            s = MAX(0, MIN(s, MAX(0, e - 0.1)));
            ex.timeRange = CMTimeRangeMake(
                CMTimeMakeWithSeconds(s, 600),
                CMTimeMakeWithSeconds(MAX(0.1, e - s), 600));
        }
        AVFileType fileType = AVFileTypeMPEG4;
        NSString *ext = @"mp4";
        if (isPassthrough &&
            ![ex.supportedFileTypes containsObject:AVFileTypeMPEG4] &&
            [ex.supportedFileTypes containsObject:AVFileTypeQuickTimeMovie]) {
            fileType = AVFileTypeQuickTimeMovie;
            ext = @"mov";
        }
        NSURL *out = [self tempURL:ext];
        ex.outputURL = out;
        ex.outputFileType = fileType;
        ex.metadata = asset.metadata;
        // v4.97: speed change without pitch shift.
        ex.audioTimePitchAlgorithm =
            AVAudioTimePitchAlgorithmSpectral;
        if (isPassthrough) {
            // Orientation lives on the track when remuxing.
            vt.preferredTransform = track.preferredTransform;
        } else {
            vt.preferredTransform = CGAffineTransformIdentity;
            ex.videoComposition = vc;
        }
        // Optimize-for-network rewrites the whole file a
        // second time to move the moov atom; pointless for a
        // local save and it doubled trim export time.
        ex.shouldOptimizeForNetworkUse = isPassthrough ? NO : YES;
        self.exportSession = ex; // v4.98: cancel reaches it
        [ex exportAsynchronouslyWithCompletionHandler:^{
            if (self.exportCancelled ||
                ex.status == AVAssetExportSessionStatusCancelled) {
                runExport = nil;
                completion(nil);
            } else if (ex.status == AVAssetExportSessionStatusCompleted) {
                runExport = nil;
                completion(out);
            } else if (isPassthrough) {
                // Some codecs/containers refuse remux; fall back
                // to highest-quality re-encode, same frame rate
                // and original resolution, instead of failing.
                [LADiagnostics log:[NSString stringWithFormat:
                    @"editor passthrough failed %@, re-encode",
                    ex.error]];
                NSString *fb = [compatible containsObject:
                    AVAssetExportPresetHEVCHighestQuality]
                    ? AVAssetExportPresetHEVCHighestQuality
                    : AVAssetExportPresetHighestQuality;
                runExport(fb, NO);
            } else {
                runExport = nil;
                completion(nil);
            }
        }];
    };
    runExport(preset, passthrough);
}
@end

// v4.97 retrigger

// v4.98 retrigger
// v4.98 retrigger 2

// retrigger v4.99
// retrigger v5.00
// retrigger v5.00 2
// retrigger v5.00 3

// retrigger v5.03
// retrigger v5.03 2

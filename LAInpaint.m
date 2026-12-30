#import "LAInpaint.h"
#import "LADiagnostics.h"
#import <CoreML/CoreML.h>
#import <CoreImage/CoreImage.h>
#import <CommonCrypto/CommonDigest.h>
#import <Vision/Vision.h>

// ----------------------------------------------------------------
// Mask overlay
// ----------------------------------------------------------------
@interface LAInpaintOverlay ()
@property (nonatomic, strong) NSMutableArray *strokes;
@property (nonatomic, strong) NSMutableArray *rects;
@property (nonatomic, strong) NSMutableArray *currentPts;
@property (nonatomic, assign) CGPoint boxStart;
@property (nonatomic, assign) CGRect currentBox; // normalized, w<0 none
@property (nonatomic, assign) NSInteger selBox; // index or -1
@property (nonatomic, assign) NSInteger dragBox; // index or -1
@property (nonatomic, assign) NSInteger dragCorner; // 0-3 or -1 move
@property (nonatomic, assign) CGPoint dragStart;
@property (nonatomic, assign) CGRect dragOrig;
// v5.20 incremental brush layers (one per touch batch) +
// predicted-touch tip; undo removes the last group.
@property (nonatomic, strong) NSMutableArray *strokeGroups;
@property (nonatomic, strong) NSMutableArray *currentLayers;
@property (nonatomic, strong) CAShapeLayer *predictedLayer;
@property (nonatomic, assign) CGPoint lastPoint;
@property (nonatomic, assign) CGSize lastBoundsSize;
@property (nonatomic, assign) CGFloat currentWidth;
@end

@implementation LAInpaintOverlay
- (instancetype)init {
    if ((self = [super init])) {
        _strokes = [NSMutableArray array];
        _rects = [NSMutableArray array];
        _strokeGroups = [NSMutableArray array];
        _zoomScale = 1;
        _currentBox = CGRectMake(0, 0, -1, -1);
        _selBox = -1; _dragBox = -1; _dragCorner = -1;
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
    }
    return self;
}
- (BOOL)hasMask { return self.strokes.count || self.rects.count; }
- (void)clearMask {
    [self.strokes removeAllObjects];
    [self.rects removeAllObjects];
    self.currentPts = nil;
    self.currentBox = CGRectMake(0, 0, -1, -1);
    self.selBox = -1; self.dragBox = -1;
    for (NSArray *g in self.strokeGroups)
        for (CALayer *l in g) [l removeFromSuperlayer];
    [self.strokeGroups removeAllObjects];
    for (CALayer *l in self.currentLayers) [l removeFromSuperlayer];
    self.currentLayers = nil;
    [self.predictedLayer removeFromSuperlayer];
    self.predictedLayer = nil;
    [self setNeedsDisplay];
}
- (void)undoStroke {
    if (!self.strokes.count) return;
    [self.strokes removeLastObject];
    if (self.strokeGroups.count) {
        for (CALayer *l in self.strokeGroups.lastObject)
            [l removeFromSuperlayer];
        [self.strokeGroups removeLastObject];
    }
}
- (CGFloat)brushWidthNorm {
    // Constant on-screen width at any zoom (0.07 at 1x).
    return MAX(0.001, 0.07 / MAX(1, self.zoomScale));
}
- (CAShapeLayer *)makeStrokeLayer:(CGFloat)widthNorm {
    CAShapeLayer *l = [CAShapeLayer layer];
    l.frame = self.bounds;
    l.strokeColor = [[UIColor systemRedColor]
        colorWithAlphaComponent:0.45].CGColor;
    l.fillColor = nil;
    l.lineCap = kCALineCapRound;
    l.lineJoin = kCALineJoinRound;
    l.lineWidth = MAX(0.5, widthNorm * self.bounds.size.width);
    l.contentsScale = [UIScreen mainScreen].scale *
        MIN(4, MAX(1, self.zoomScale));
    [self.layer addSublayer:l];
    return l;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (CGSizeEqualToSize(self.bounds.size, self.lastBoundsSize))
        return;
    self.lastBoundsSize = self.bounds.size;
    // Bounds changed: rebuild stroke layers at new size.
    for (NSArray *g in self.strokeGroups)
        for (CALayer *l in g) [l removeFromSuperlayer];
    [self.strokeGroups removeAllObjects];
    CGSize s = self.bounds.size;
    for (NSDictionary *st in self.strokes) {
        CAShapeLayer *l = [self makeStrokeLayer:
            [st[@"w"] doubleValue]];
        CGMutablePathRef path = CGPathCreateMutable();
        NSArray *pts = st[@"pts"];
        for (NSInteger i = 0; i < (NSInteger)pts.count; i++) {
            CGPoint q = [pts[i] CGPointValue];
            q = CGPointMake(q.x * s.width, q.y * s.height);
            if (i == 0) CGPathMoveToPoint(path, NULL, q.x, q.y);
            else CGPathAddLineToPoint(path, NULL, q.x, q.y);
        }
        if (pts.count == 1) {
            CGPoint q = [pts[0] CGPointValue];
            CGPathAddLineToPoint(path, NULL,
                q.x * s.width + 0.1, q.y * s.height);
        }
        l.path = path;
        CGPathRelease(path);
        [self.strokeGroups addObject:@[l]];
    }
}
- (void)addBox {
    // Offset successive boxes so they do not stack invisibly.
    CGFloat off = (self.rects.count % 5) * 0.04;
    CGRect r = CGRectMake(0.25 + off, 0.42 + off, 0.5, 0.16);
    r.origin.x = MIN(r.origin.x, 1 - r.size.width);
    r.origin.y = MIN(r.origin.y, 1 - r.size.height);
    [self.rects addObject:[NSValue valueWithCGRect:r]];
    self.selBox = (NSInteger)self.rects.count - 1;
    [self setNeedsDisplay];
}
- (CGPoint)norm:(CGPoint)p {
    CGSize s = self.bounds.size;
    return CGPointMake(MAX(0, MIN(1, p.x / MAX(1, s.width))),
                       MAX(0, MIN(1, p.y / MAX(1, s.height))));
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    CGPoint p = [self norm:[touches.anyObject locationInView:self]];
    if (self.boxMode) {
        // Touch inside an existing box moves it; near a corner
        // resizes it. Touch outside draws a new box.
        self.dragBox = -1; self.dragCorner = -1;
        CGSize sz = self.bounds.size;
        for (NSInteger i = (NSInteger)self.rects.count - 1; i >= 0; i--) {
            CGRect r = [self.rects[i] CGRectValue];
            CGPoint corners[4] = {
                {r.origin.x, r.origin.y},
                {CGRectGetMaxX(r), r.origin.y},
                {r.origin.x, CGRectGetMaxY(r)},
                {CGRectGetMaxX(r), CGRectGetMaxY(r)}};
            for (int c = 0; c < 4; c++) {
                if (fabs(p.x - corners[c].x) * sz.width < 30 &&
                    fabs(p.y - corners[c].y) * sz.height < 30) {
                    self.dragBox = i; self.dragCorner = c;
                    break;
                }
            }
            if (self.dragBox < 0 && CGRectContainsPoint(r, p))
                self.dragBox = i;
            if (self.dragBox >= 0) {
                self.selBox = i;
                self.dragStart = p;
                self.dragOrig = r;
                break;
            }
        }
        if (self.dragBox < 0) {
            self.boxStart = p;
            self.currentBox = CGRectMake(p.x, p.y, 0, 0);
        }
    } else {
        self.currentPts = [NSMutableArray arrayWithObject:
            [NSValue valueWithCGPoint:p]];
        self.currentWidth = [self brushWidthNorm];
        CGPoint q = [touches.anyObject locationInView:self];
        self.lastPoint = q;
        CAShapeLayer *l = [self makeStrokeLayer:self.currentWidth];
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathMoveToPoint(path, NULL, q.x, q.y);
        CGPathAddLineToPoint(path, NULL, q.x + 0.1, q.y);
        l.path = path;
        CGPathRelease(path);
        self.currentLayers = [NSMutableArray arrayWithObject:l];
        return; // no full redraw while painting
    }
    [self setNeedsDisplay];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    CGPoint p = [self norm:[touches.anyObject locationInView:self]];
    if (self.boxMode && self.dragBox >= 0) {
        CGRect o = self.dragOrig;
        CGFloat dx = p.x - self.dragStart.x;
        CGFloat dy = p.y - self.dragStart.y;
        CGRect r = o;
        if (self.dragCorner < 0) {
            r.origin.x = MAX(0, MIN(1 - o.size.width, o.origin.x + dx));
            r.origin.y = MAX(0, MIN(1 - o.size.height, o.origin.y + dy));
        } else {
            CGFloat x0 = o.origin.x, y0 = o.origin.y;
            CGFloat x1 = CGRectGetMaxX(o), y1 = CGRectGetMaxY(o);
            if (self.dragCorner == 0 || self.dragCorner == 2)
                x0 = MAX(0, MIN(x1 - 0.02, x0 + dx));
            else x1 = MIN(1, MAX(x0 + 0.02, x1 + dx));
            if (self.dragCorner < 2)
                y0 = MAX(0, MIN(y1 - 0.02, y0 + dy));
            else y1 = MIN(1, MAX(y0 + 0.02, y1 + dy));
            r = CGRectMake(x0, y0, x1 - x0, y1 - y0);
        }
        self.rects[self.dragBox] = [NSValue valueWithCGRect:r];
    } else if (self.boxMode) {
        self.currentBox = CGRectMake(
            MIN(self.boxStart.x, p.x), MIN(self.boxStart.y, p.y),
            fabs(p.x - self.boxStart.x), fabs(p.y - self.boxStart.y));
    } else if (self.currentPts) {
        // v5.20: coalesced samples (accuracy) + predicted tip
        // (keeps up with finger); threshold in screen points
        // so zoomed painting stays dense; incremental layer
        // per batch instead of redrawing every stroke.
        UITouch *touch = touches.anyObject;
        NSArray *samples = [e coalescedTouchesForTouch:touch];
        if (!samples.count) samples = @[touch];
        CGMutablePathRef path = CGPathCreateMutable();
        BOOL started = NO;
        for (UITouch *sample in samples) {
            CGPoint q = [sample locationInView:self];
            CGFloat d = hypot(q.x - self.lastPoint.x,
                              q.y - self.lastPoint.y) *
                        MAX(1, self.zoomScale);
            if (d < 1.5) continue;
            if (!started) {
                CGPathMoveToPoint(path, NULL,
                    self.lastPoint.x, self.lastPoint.y);
                started = YES;
            }
            CGPathAddLineToPoint(path, NULL, q.x, q.y);
            [self.currentPts addObject:
                [NSValue valueWithCGPoint:[self norm:q]]];
            self.lastPoint = q;
        }
        if (started) {
            CAShapeLayer *l = [self makeStrokeLayer:self.currentWidth];
            l.path = path;
            [self.currentLayers addObject:l];
        }
        CGPathRelease(path);
        NSArray *predicted = [e predictedTouchesForTouch:touch];
        if (predicted.count) {
            if (!self.predictedLayer)
                self.predictedLayer =
                    [self makeStrokeLayer:self.currentWidth];
            CGMutablePathRef tip = CGPathCreateMutable();
            CGPathMoveToPoint(tip, NULL,
                self.lastPoint.x, self.lastPoint.y);
            for (UITouch *sample in predicted) {
                CGPoint q = [sample locationInView:self];
                CGPathAddLineToPoint(tip, NULL, q.x, q.y);
            }
            self.predictedLayer.path = tip;
            CGPathRelease(tip);
        } else {
            self.predictedLayer.path = nil;
        }
        return;
    }
    [self setNeedsDisplay];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    [self touchesMoved:touches withEvent:e];
    if (self.boxMode) {
        if (self.dragBox >= 0) {
            self.dragBox = -1; self.dragCorner = -1;
        } else if (self.currentBox.size.width > 0.005 &&
            self.currentBox.size.height > 0.005) {
            [self.rects addObject:
                [NSValue valueWithCGRect:self.currentBox]];
            self.selBox = (NSInteger)self.rects.count - 1;
        }
        self.currentBox = CGRectMake(0, 0, -1, -1);
    } else if (self.currentPts.count) {
        [self.predictedLayer removeFromSuperlayer];
        self.predictedLayer = nil;
        [self.strokes addObject:@{@"pts": [self.currentPts copy],
                                  @"w": @(self.currentWidth)}];
        [self.strokeGroups addObject:
            self.currentLayers ?: [NSMutableArray array]];
        self.currentLayers = nil;
        self.currentPts = nil;
        return;
    }
    [self setNeedsDisplay];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    self.currentPts = nil;
    self.dragBox = -1; self.dragCorner = -1;
    self.currentBox = CGRectMake(0, 0, -1, -1);
    for (CALayer *l in self.currentLayers) [l removeFromSuperlayer];
    self.currentLayers = nil;
    [self.predictedLayer removeFromSuperlayer];
    self.predictedLayer = nil;
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGSize s = self.bounds.size;
    UIColor *fill = [[UIColor systemRedColor] colorWithAlphaComponent:0.45];
    [fill setFill]; [fill setStroke];
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    for (NSInteger i = 0; i < (NSInteger)self.rects.count; i++) {
        CGRect r = [self.rects[i] CGRectValue];
        CGRect dr = CGRectMake(r.origin.x * s.width,
                               r.origin.y * s.height,
                               r.size.width * s.width,
                               r.size.height * s.height);
        UIRectFill(dr);
        if (i == self.selBox) {
            [[UIColor systemRedColor] setStroke];
            CGContextSetLineWidth(ctx, 2);
            CGContextStrokeRect(ctx, dr);
            [[UIColor whiteColor] setFill];
            CGPoint cs[4] = {{dr.origin.x, dr.origin.y},
                {CGRectGetMaxX(dr), dr.origin.y},
                {dr.origin.x, CGRectGetMaxY(dr)},
                {CGRectGetMaxX(dr), CGRectGetMaxY(dr)}};
            for (int c = 0; c < 4; c++)
                CGContextFillEllipseInRect(ctx, CGRectMake(
                    cs[c].x - 7, cs[c].y - 7, 14, 14));
            [fill setFill]; [fill setStroke];
        }
    }
    if (self.currentBox.size.width >= 0) {
        CGRect r = self.currentBox;
        UIRectFill(CGRectMake(r.origin.x * s.width, r.origin.y * s.height,
                              r.size.width * s.width,
                              r.size.height * s.height));
    }
}
@end

// ----------------------------------------------------------------
// LaMa model download / compile / inference
// ----------------------------------------------------------------
static NSString *const kLamaBase =
    @"https://huggingface.co/mlboydaisuke/LaMa-CoreML/resolve/main/"
    @"LaMa.mlpackage/";
static const long long kLamaWeightBytes = 215544960LL;
static NSString *const kLamaWeightSHA =
    @"d0541f6044a94cd4982bfdac074fc1ccfe11d8f1f590c299d6b5071b501fc184";

@interface LAInpaint () <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDownloadTask *task;
@property (nonatomic, copy) void (^progress)(double, NSString *);
@property (nonatomic, copy) void (^completion)(UIImage *, NSString *);
@property (nonatomic, strong) UIImage *pendingImage;
@property (nonatomic, strong) NSArray *pendingStrokes;
@property (nonatomic, strong) NSArray *pendingRects;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL ensureOnly;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, copy) void (^ensureCompletion)(NSString *);
- (UIImage *)glyphMaskForCrop:(UIImage *)crop rects:(NSArray *)rects
                       region:(CGRect)region
                       imageW:(CGFloat)W imageH:(CGFloat)H;
@end

@implementation LAInpaint

+ (instancetype)shared {
    static LAInpaint *one;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ one = [[LAInpaint alloc] init]; });
    return one;
}
+ (NSString *)supportDir {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES)
        .firstObject stringByAppendingPathComponent:@"LaMa"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
+ (NSString *)compiledPath {
    return [[self supportDir]
        stringByAppendingPathComponent:@"LaMa.mlmodelc"];
}
+ (BOOL)modelReady {
    return [[NSFileManager defaultManager]
        fileExistsAtPath:[self compiledPath]];
}
+ (NSString *)compiledModelPath { return [self compiledPath]; }
+ (void)ensureModelWithProgress:(void (^)(double, NSString *))progress
                     completion:(void (^)(NSString *))completion {
    if (@available(iOS 17.0, *)) {
        if ([self modelReady]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil);
            });
            return;
        }
        LAInpaint *s = [self shared];
        if (s.running) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(@"正在处理中，请稍候");
            });
            return;
        }
        s.running = YES;
        s.cancelled = NO;
        s.ensureOnly = YES;
        s.progress = progress;
        s.ensureCompletion = completion;
        [s downloadModel];
    } else if (completion) {
        completion(@"去水印需要 iOS 17 或更高");
    }
}
+ (void)cancelCurrent {
    LAInpaint *s = [self shared];
    s.cancelled = YES;
    [s.task cancel];
}

+ (void)inpaintImage:(UIImage *)image
             overlay:(LAInpaintOverlay *)overlay
            progress:(void (^)(double, NSString *))progress
          completion:(void (^)(UIImage *, NSString *))completion {
    LAInpaint *s = [self shared];
    if (s.running) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(nil, @"正在处理中，请稍候");
        });
        return;
    }
    s.running = YES;
    s.cancelled = NO;
    s.ensureOnly = NO;
    s.progress = progress;
    s.completion = completion;
    s.pendingImage = image;
    s.pendingStrokes = [overlay.strokes copy];
    s.pendingRects = [overlay.rects copy];
    if (@available(iOS 17.0, *)) {
        if ([self modelReady]) [s runInference];
        else [s downloadModel];
    } else {
        s.running = NO;
        completion(nil, @"去水印需要 iOS 17 或更高");
    }
}

- (void)report:(double)f detail:(NSString *)d {
    void (^p)(double, NSString *) = self.progress;
    if (p) dispatch_async(dispatch_get_main_queue(), ^{ p(f, d); });
}
- (void)finish:(UIImage *)img error:(NSString *)err {
    // v5.16: drop every per-item reference here so a batch
    // never accumulates images/masks/sessions across items.
    self.running = NO;
    self.pendingStrokes = nil;
    self.pendingRects = nil;
    [self.session invalidateAndCancel];
    self.session = nil;
    self.task = nil;
    if (self.ensureOnly) {
        self.ensureOnly = NO;
        void (^ec)(NSString *) = self.ensureCompletion;
        self.ensureCompletion = nil; self.progress = nil;
        if (ec) dispatch_async(dispatch_get_main_queue(), ^{ ec(err); });
        return;
    }
    void (^c)(UIImage *, NSString *) = self.completion;
    self.completion = nil; self.progress = nil;
    self.pendingImage = nil;
    if (c) dispatch_async(dispatch_get_main_queue(), ^{ c(img, err); });
}

// Sequential small files first, then the 215MB weights with
// real byte progress; sha256 verified before compiling so a
// truncated/proxied download never reaches Core ML.
- (void)downloadModel {
    [self report:0.01 detail:@"下载模型约206MB·仅首次"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *pkg = [[LAInpaint supportDir]
            stringByAppendingPathComponent:@"LaMa.mlpackage"];
        NSString *core = [pkg stringByAppendingPathComponent:
            @"Data/com.apple.CoreML"];
        [fm createDirectoryAtPath:[core stringByAppendingPathComponent:
            @"weights"] withIntermediateDirectories:YES
            attributes:nil error:nil];
        NSArray *small = @[
            @[@"Manifest.json",
              [pkg stringByAppendingPathComponent:@"Manifest.json"]],
            @[@"Data/com.apple.CoreML/model.mlmodel",
              [core stringByAppendingPathComponent:@"model.mlmodel"]]];
        for (NSArray *pair in small) {
            if (self.cancelled) { [self finish:nil error:@"已取消"]; return; }
            NSURL *u = [NSURL URLWithString:
                [kLamaBase stringByAppendingString:pair[0]]];
            NSData *d = [NSData dataWithContentsOfURL:u];
            if (!d.length) {
                [self finish:nil error:@"模型下载失败，检查网络后重试"];
                return;
            }
            [d writeToFile:pair[1] atomically:YES];
        }
        NSString *weightPath = [core stringByAppendingPathComponent:
            @"weights/weight.bin"];
        NSDictionary *attrs = [fm attributesOfItemAtPath:weightPath
                                                   error:nil];
        if ([attrs[NSFileSize] longLongValue] == kLamaWeightBytes) {
            [self compilePackage:pkg];
            return;
        }
        NSURLSessionConfiguration *cfg =
            [NSURLSessionConfiguration defaultSessionConfiguration];
        self.session = [NSURLSession sessionWithConfiguration:cfg
            delegate:self delegateQueue:nil];
        NSURL *u = [NSURL URLWithString:[kLamaBase stringByAppendingString:
            @"Data/com.apple.CoreML/weights/weight.bin"]];
        self.task = [self.session downloadTaskWithURL:u];
        [self.task resume];
    });
}
- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)task
      didWriteData:(int64_t)written
 totalBytesWritten:(int64_t)total
totalBytesExpectedToWrite:(int64_t)expected {
    double f = expected > 0 ? (double)total / expected : 0;
    [self report:0.02 + 0.83 * f
          detail:[NSString stringWithFormat:
              @"下载模型 %.0f/206MB·仅首次",
              total / 1048576.0]];
}
- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)task
didFinishDownloadingToURL:(NSURL *)location {
    NSString *pkg = [[LAInpaint supportDir]
        stringByAppendingPathComponent:@"LaMa.mlpackage"];
    NSString *weightPath = [pkg stringByAppendingPathComponent:
        @"Data/com.apple.CoreML/weights/weight.bin"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:weightPath error:nil];
    NSError *err = nil;
    if (![fm moveItemAtPath:location.path toPath:weightPath error:&err]) {
        [self finish:nil error:@"模型保存失败"];
        return;
    }
    [self report:0.87 detail:@"正在校验模型"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (![self verifySHA256:weightPath]) {
            [fm removeItemAtPath:weightPath error:nil];
            [self finish:nil error:@"模型校验失败，请重试"];
            return;
        }
        [self compilePackage:pkg];
    });
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (!error) return;
    [self finish:nil error:self.cancelled ? @"已取消"
                                           : @"模型下载失败，检查网络后重试"];
}
- (BOOL)verifySHA256:(NSString *)path {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;
    CC_SHA256_CTX ctx; CC_SHA256_Init(&ctx);
    while (YES) {
        @autoreleasepool {
            NSData *d = [fh readDataOfLength:1 << 20];
            if (!d.length) break;
            CC_SHA256_Update(&ctx, d.bytes, (CC_LONG)d.length);
        }
    }
    [fh closeFile];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return [hex isEqualToString:kLamaWeightSHA];
}
- (void)compilePackage:(NSString *)pkg {
    [self report:0.90 detail:@"编译模型·仅首次"];
    NSError *err = nil;
    NSURL *compiled = [MLModel compileModelAtURL:
        [NSURL fileURLWithPath:pkg] error:&err];
    if (!compiled) {
        [LADiagnostics log:[NSString stringWithFormat:
            @"lama compile failed %@", err]];
        [self finish:nil error:@"模型编译失败"];
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dest = [LAInpaint compiledPath];
    [fm removeItemAtPath:dest error:nil];
    if (![fm moveItemAtPath:compiled.path toPath:dest error:&err]) {
        [self finish:nil error:@"模型保存失败"];
        return;
    }
    // Compiled model is self-contained; drop the package so
    // the 215MB is not stored twice.
    [fm removeItemAtPath:pkg error:nil];
    if (self.ensureOnly) [self finish:nil error:nil];
    else [self runInference];
}

// ----------------------------------------------------------------
// Inference. The mask bbox gets a square context region
// (1.9x the bbox, at least 35% of the image) cropped from
// the full-resolution original, resized to the model's
// 800x800; only masked pixels are composited back, so the
// rest of the photo stays pixel-identical.
- (void)runInference {
    UIImage *image = self.pendingImage;
    NSArray *strokes = self.pendingStrokes;
    NSArray *rects = self.pendingRects;
    [self report:0.93 detail:@"正在去水印"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            UIImage *result = nil;
            NSString *error = nil;
            @try {
                result = [self inpaint:image strokes:strokes
                                 rects:rects error:&error];
            } @catch (NSException *e) {
                error = @"去水印失败";
                [LADiagnostics log:[NSString stringWithFormat:
                    @"lama exception %@ %@", e.name, e.reason]];
            }
            if (self.cancelled) { [self finish:nil error:@"已取消"]; return; }
            [self report:1.0 detail:@"完成"];
            [self finish:result error:error];
        }
    });
}

- (UIImage *)inpaint:(UIImage *)image strokes:(NSArray *)strokes
               rects:(NSArray *)rects error:(NSString **)error {
    // Normalize orientation first: mask coords are in
    // displayed-image space.
    // v5.16: an already-upright image needs no full-size
    // flatten copy (one less full-resolution buffer alive).
    UIImage *flat = image;
    if (image.imageOrientation != UIImageOrientationUp) {
        UIGraphicsBeginImageContextWithOptions(image.size, YES,
                                               image.scale);
        [image drawInRect:CGRectMake(0, 0, image.size.width,
                                     image.size.height)];
        flat = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    if (!flat) { *error = @"图片读取失败"; return nil; }
    CGFloat W = flat.size.width * flat.scale;
    CGFloat H = flat.size.height * flat.scale;

    // Mask bbox in normalized coords.
    CGRect bbox = CGRectNull;
    for (NSDictionary *st in strokes) {
        CGFloat r = [st[@"w"] doubleValue] / 2;
        for (NSValue *v in st[@"pts"]) {
            CGPoint p = [v CGPointValue];
            bbox = CGRectUnion(bbox, CGRectMake(p.x - r, p.y - r,
                                                2 * r, 2 * r * W / H));
        }
    }
    for (NSValue *v in rects) bbox = CGRectUnion(bbox, [v CGRectValue]);
    if (CGRectIsNull(bbox)) { *error = @"先涂抹或框选水印区域"; return nil; }

    // Square context region in pixels.
    CGFloat cx = CGRectGetMidX(bbox) * W, cy = CGRectGetMidY(bbox) * H;
    CGFloat side = MAX(bbox.size.width * W, bbox.size.height * H) * 1.9;
    side = MAX(side, MAX(W, H) * 0.35);
    side = MIN(side, MAX(W, H));
    CGFloat rx = MAX(0, MIN(W - MIN(side, W), cx - side / 2));
    CGFloat ry = MAX(0, MIN(H - MIN(side, H), cy - side / 2));
    CGRect region = CGRectMake(rx, ry, MIN(side, W), MIN(side, H));

    CGImageRef cropCG = CGImageCreateWithImageInRect(flat.CGImage, region);
    if (!cropCG) { *error = @"图片裁剪失败"; return nil; }
    UIImage *crop = [UIImage imageWithCGImage:cropCG];
    CGImageRelease(cropCG);

    // v5.16: mask rendered straight at 800x800 (was region
    // resolution, up to ~4000x4000, then resized) and the
    // model is loaded ONCE and cached -- reloading the
    // 206MB model for every image in a batch made peak
    // memory grow until the system killed the app mid-batch.
    // v5.17: rect selections segment to text pixels so
    // only glyphs are repaired/composited; nil (weak
    // signal, e.g. semi-transparent) keeps whole-rect.
    UIImage *glyphMask = rects.count
        ? [self glyphMaskForCrop:crop rects:rects
                          region:region imageW:W imageH:H]
        : nil;
    UIImage *mask800 = nil;
    UIImage *in800 = nil;
    @autoreleasepool {
        mask800 = [self renderMask:strokes rects:rects
                            region:region imageW:W imageH:H
                             scale:1.0 glyph:glyphMask
                        outputSize:CGSizeMake(800, 800)];
        in800 = [self resize:crop to:CGSizeMake(800, 800)];
    }
    crop = nil;
    NSError *err = nil;
    MLModel *model = [LAInpaint cachedModel:&err];
    if (!model) { *error = @"模型加载失败"; return nil; }
    CVPixelBufferRef imgBuf = [self pixelBuffer:in800 grayscale:NO];
    CVPixelBufferRef maskBuf = [self pixelBuffer:mask800 grayscale:YES];
    if (!imgBuf || !maskBuf) {
        if (imgBuf) CVPixelBufferRelease(imgBuf);
        if (maskBuf) CVPixelBufferRelease(maskBuf);
        *error = @"去水印失败"; return nil;
    }
    MLDictionaryFeatureProvider *input =
        [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{
            @"image": [MLFeatureValue featureValueWithPixelBuffer:imgBuf],
            @"mask": [MLFeatureValue featureValueWithPixelBuffer:maskBuf],
        } error:&err];
    id<MLFeatureProvider> out = input
        ? [model predictionFromFeatures:input error:&err] : nil;
    CVPixelBufferRelease(imgBuf);
    CVPixelBufferRelease(maskBuf);
    CVPixelBufferRef outBuf = out
        ? [out featureValueForName:@"output"].imageBufferValue : NULL;
    if (!outBuf) {
        [LADiagnostics log:[NSString stringWithFormat:
            @"lama predict failed %@", err]];
        *error = @"去水印失败"; return nil;
    }
    in800 = nil;
    mask800 = nil;
    CIImage *ci = [CIImage imageWithCVPixelBuffer:outBuf];
    CIContext *cictx = [LAInpaint sharedCIContext];
    CGImageRef outCG = [cictx createCGImage:ci fromRect:ci.extent];
    if (!outCG) { *error = @"去水印失败"; return nil; }
    UIImage *filled = [UIImage imageWithCGImage:outCG];
    CGImageRelease(outCG);

    // Composite: original full-res, filled region clipped
    // to a slightly dilated feathered mask. v5.16: clip
    // mask capped at 1600px (ClipToMask scales it to the
    // region; the slight softness is the feather).
    CGFloat clipScale = MIN(1.0, 1600.0 /
        MAX(region.size.width, region.size.height));
    UIImage *clipMask = [self renderMask:strokes rects:rects
                                  region:region imageW:W imageH:H
                                   scale:1.35 glyph:glyphMask
                              outputSize:CGSizeMake(
                                  MAX(2, region.size.width * clipScale),
                                  MAX(2, region.size.height * clipScale))];
    UIGraphicsBeginImageContextWithOptions(flat.size, YES, flat.scale);
    [flat drawInRect:CGRectMake(0, 0, flat.size.width, flat.size.height)];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSaveGState(ctx);
    CGRect regionPt = CGRectMake(region.origin.x / flat.scale,
                                 region.origin.y / flat.scale,
                                 region.size.width / flat.scale,
                                 region.size.height / flat.scale);
    // ClipToMask: white keeps painting. The mask image is
    // region-sized; flip Y for CG image coordinates.
    CGContextTranslateCTM(ctx, regionPt.origin.x,
                          regionPt.origin.y + regionPt.size.height);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextClipToMask(ctx, CGRectMake(0, 0, regionPt.size.width,
                                        regionPt.size.height),
                        clipMask.CGImage);
    CGContextTranslateCTM(ctx, 0, regionPt.size.height);
    CGContextScaleCTM(ctx, 1, -1);
    [filled drawInRect:CGRectMake(0, 0, regionPt.size.width,
                                  regionPt.size.height)];
    CGContextRestoreGState(ctx);
    UIImage *result = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return result;
}

+ (MLModel *)cachedModel:(NSError **)error {
    static MLModel *model;
    @synchronized ([LAInpaint class]) {
        if (!model) {
            MLModelConfiguration *cfg =
                [[MLModelConfiguration alloc] init];
            cfg.computeUnits = MLComputeUnitsAll;
            model = [MLModel modelWithContentsOfURL:
                [NSURL fileURLWithPath:[LAInpaint compiledPath]]
                configuration:cfg error:error];
        }
    }
    return model;
}
+ (CIContext *)sharedCIContext {
    static CIContext *ctx;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ctx = [CIContext contextWithOptions:nil];
    });
    return ctx;
}

// v5.17: text-pixel mask for rect selections. Vision
// finds the text line band inside each rect (when it can),
// LAGlyphMaskCompute segments the strokes inside the band.
// nil = weak signal, caller keeps the whole-rect mask.
- (UIImage *)glyphMaskForCrop:(UIImage *)crop rects:(NSArray *)rects
                       region:(CGRect)region
                       imageW:(CGFloat)W imageH:(CGFloat)H {
    if (!crop.CGImage) return nil;
    CGFloat segScale = MIN(1.0, 1600.0 /
        MAX(region.size.width, region.size.height));
    int segW = MAX(8, (int)lround(region.size.width * segScale));
    int segH = MAX(8, (int)lround(region.size.height * segScale));
    NSMutableData *pixels = [NSMutableData dataWithLength:
        (NSUInteger)segW * segH * 4];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        pixels.mutableBytes, segW, segH, 8, segW * 4, cs,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast |
        kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, segW, segH),
                       crop.CGImage);
    CGContextRelease(ctx);

    // Vision text boxes (normalized, bottom-left origin) in
    // crop space -> user-rect space for band building.
    NSMutableArray *textBoxes = [NSMutableArray array];
    if (@available(iOS 17.0, *)) {
        VNRecognizeTextRequest *req =
            [[VNRecognizeTextRequest alloc] init];
        req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        req.recognitionLanguages = @[@"zh-Hans", @"zh-Hant", @"en"];
        req.usesLanguageCorrection = NO;
        VNImageRequestHandler *handler =
            [[VNImageRequestHandler alloc]
                initWithCGImage:crop.CGImage
                    orientation:kCGImagePropertyOrientationUp
                        options:@{}];
        if ([handler performRequests:@[req] error:nil]) {
            for (VNRecognizedTextObservation *obs in req.results) {
                CGRect b = obs.boundingBox;
                // Crop-normalized top-left -> image-normalized.
                CGRect img = CGRectMake(
                    (region.origin.x + b.origin.x *
                        region.size.width) / W,
                    (region.origin.y + (1 - CGRectGetMaxY(b)) *
                        region.size.height) / H,
                    b.size.width * region.size.width / W,
                    b.size.height * region.size.height / H);
                [textBoxes addObject:[NSValue valueWithCGRect:img]];
            }
        }
    }

    // Allowed bands in seg coords: Vision line band when
    // found (full rect width so longer lines still segment,
    // padded height), else the rect itself.
    CGRect *allowed = malloc(sizeof(CGRect) * MAX(1, rects.count));
    if (!allowed) return nil;
    int allowedCount = 0;
    for (NSValue *v in rects) {
        CGRect r = [v CGRectValue];
        CGRect band = r;
        CGRect hit = CGRectNull;
        for (NSValue *bv in textBoxes) {
            CGRect b = [bv CGRectValue];
            if (CGRectIntersectsRect(b, r))
                hit = CGRectUnion(hit, b);
        }
        if (!CGRectIsNull(hit)) {
            CGFloat padY = hit.size.height * 0.35;
            CGFloat y0 = MAX(r.origin.y - r.size.height * 0.15,
                             hit.origin.y - padY);
            CGFloat y1 = MIN(CGRectGetMaxY(r) +
                                 r.size.height * 0.15,
                             CGRectGetMaxY(hit) + padY);
            band = CGRectMake(r.origin.x, y0, r.size.width,
                              MAX(0.001, y1 - y0));
        }
        allowed[allowedCount++] = CGRectMake(
            (band.origin.x * W - region.origin.x) * segScale,
            (band.origin.y * H - region.origin.y) * segScale,
            band.size.width * W * segScale,
            band.size.height * H * segScale);
    }

    NSMutableData *alpha = [NSMutableData dataWithLength:
        (NSUInteger)segW * segH];
    int dilate = (int)lround(segW / 400.0);
    if (dilate < 2) dilate = 2;
    if (dilate > 6) dilate = 6;
    float coverage = 0;
    BOOL ok = LAGlyphMaskCompute(
        pixels.bytes, segW * 4, 0, 0, segW, segH, NO,
        allowed, allowedCount, dilate,
        alpha.mutableBytes, &coverage);
    free(allowed);
    [LADiagnostics log:[NSString stringWithFormat:
        @"glyph mask image ok=%d coverage=%.3f visionBoxes=%lu",
        ok, coverage, (unsigned long)textBoxes.count]];
    if (!ok) return nil;

    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGDataProviderRef provider = CGDataProviderCreateWithCFData(
        (__bridge CFDataRef)alpha);
    CGImageRef img = CGImageCreate(
        segW, segH, 8, 8, segW, gray, (CGBitmapInfo)kCGImageAlphaNone,
        provider, NULL, NO, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(gray);
    if (!img) return nil;
    UIImage *mask = [UIImage imageWithCGImage:img];
    CGImageRelease(img);
    return mask;
}

- (UIImage *)renderMask:(NSArray *)strokes rects:(NSArray *)rects
                 region:(CGRect)region imageW:(CGFloat)W imageH:(CGFloat)H
                  scale:(CGFloat)widthScale glyph:(UIImage *)glyph
             outputSize:(CGSize)size {
    CGFloat sx = size.width / MAX(1, region.size.width);
    CGFloat sy = size.height / MAX(1, region.size.height);
    UIGraphicsBeginImageContextWithOptions(size, YES, 1);
    [[UIColor blackColor] setFill];
    UIRectFill(CGRectMake(0, 0, size.width, size.height));
    [[UIColor whiteColor] setFill];
    [[UIColor whiteColor] setStroke];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    for (NSDictionary *st in strokes) {
        NSArray *pts = st[@"pts"];
        CGContextSetLineWidth(ctx,
            [st[@"w"] doubleValue] * W * widthScale * sx);
        for (NSInteger i = 0; i < (NSInteger)pts.count; i++) {
            CGPoint p = [pts[i] CGPointValue];
            CGPoint q = CGPointMake((p.x * W - region.origin.x) * sx,
                                    (p.y * H - region.origin.y) * sy);
            if (i == 0) {
                CGContextMoveToPoint(ctx, q.x, q.y);
                if (pts.count == 1)
                    CGContextAddLineToPoint(ctx, q.x + 0.1, q.y);
            } else CGContextAddLineToPoint(ctx, q.x, q.y);
        }
        CGContextStrokePath(ctx);
    }
    if (glyph) {
        // Glyph alpha image is region-sized; white = repair.
        [glyph drawInRect:CGRectMake(0, 0, size.width, size.height)];
        [[UIColor whiteColor] setFill];
        [[UIColor whiteColor] setStroke];
    }
    for (NSValue *v in glyph ? @[] : rects) {
        CGRect r = [v CGRectValue];
        CGFloat grow = (widthScale - 1) * 0.01;
        CGRect px = CGRectMake(
            ((r.origin.x - grow) * W - region.origin.x) * sx,
            ((r.origin.y - grow) * H - region.origin.y) * sy,
            (r.size.width + 2 * grow) * W * sx,
            (r.size.height + 2 * grow) * H * sy);
        UIRectFill(px);
    }
    UIImage *mask = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return mask;
}

- (UIImage *)resize:(UIImage *)img to:(CGSize)size {
    UIGraphicsBeginImageContextWithOptions(size, YES, 1);
    [img drawInRect:CGRectMake(0, 0, size.width, size.height)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

- (CVPixelBufferRef)pixelBuffer:(UIImage *)img grayscale:(BOOL)gray {
    int w = 800, h = 800;
    OSType fmt = gray ? kCVPixelFormatType_OneComponent8
                      : kCVPixelFormatType_32BGRA;
    CVPixelBufferRef buf = NULL;
    NSDictionary *attrs = @{
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES};
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt,
            (__bridge CFDictionaryRef)attrs, &buf) != kCVReturnSuccess)
        return NULL;
    CVPixelBufferLockBaseAddress(buf, 0);
    void *base = CVPixelBufferGetBaseAddress(buf);
    size_t rowBytes = CVPixelBufferGetBytesPerRow(buf);
    CGColorSpaceRef cs = gray ? CGColorSpaceCreateDeviceGray()
                              : CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, rowBytes, cs,
        gray ? kCGImageAlphaNone
             : (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
               kCGBitmapByteOrder32Little);
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img.CGImage);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(buf, 0);
    return buf;
}
@end

// ----------------------------------------------------------------
// v5.17 text-pixel mask (see LAInpaint.h). Plain C so the
// Swift video engines can call it per frame without copies.
// ----------------------------------------------------------------
#include <stdlib.h>
#include <string.h>
#include <math.h>

// Separable box blur, replicate edges. src/dst: channels
// interleaved uint8, w*h*channels, tightly packed.
static void LABoxBlur(const uint8_t *src, uint8_t *dst,
                      int w, int h, int channels, int radius) {
    if (radius < 1) {
        memcpy(dst, src, (size_t)w * h * channels);
        return;
    }
    uint8_t *tmp = malloc((size_t)w * h * channels);
    if (!tmp) { memcpy(dst, src, (size_t)w * h * channels); return; }
    int win = radius * 2 + 1;
    for (int y = 0; y < h; y++) {
        const uint8_t *row = src + (size_t)y * w * channels;
        uint8_t *out = tmp + (size_t)y * w * channels;
        for (int c = 0; c < channels; c++) {
            int sum = 0;
            for (int k = -radius; k <= radius; k++) {
                int x = k < 0 ? 0 : (k >= w ? w - 1 : k);
                sum += row[x * channels + c];
            }
            for (int x = 0; x < w; x++) {
                out[x * channels + c] = (uint8_t)(sum / win);
                int sub = x - radius; if (sub < 0) sub = 0;
                int add = x + radius + 1; if (add >= w) add = w - 1;
                sum += row[add * channels + c]
                     - row[sub * channels + c];
            }
        }
    }
    for (int x = 0; x < w; x++) {
        for (int c = 0; c < channels; c++) {
            int sum = 0;
            for (int k = -radius; k <= radius; k++) {
                int y = k < 0 ? 0 : (k >= h ? h - 1 : k);
                sum += tmp[((size_t)y * w + x) * channels + c];
            }
            for (int y = 0; y < h; y++) {
                dst[((size_t)y * w + x) * channels + c] =
                    (uint8_t)(sum / win);
                int sub = y - radius; if (sub < 0) sub = 0;
                int add = y + radius + 1; if (add >= h) add = h - 1;
                sum += tmp[((size_t)add * w + x) * channels + c]
                     - tmp[((size_t)sub * w + x) * channels + c];
            }
        }
    }
    free(tmp);
}

// Separable max filter (dilation) on a 0/1 mask.
static void LADilateMask(const uint8_t *src, uint8_t *dst,
                         int w, int h, int radius) {
    if (radius < 1) { memcpy(dst, src, (size_t)w * h); return; }
    uint8_t *tmp = malloc((size_t)w * h);
    if (!tmp) { memcpy(dst, src, (size_t)w * h); return; }
    for (int y = 0; y < h; y++) {
        const uint8_t *row = src + (size_t)y * w;
        uint8_t *out = tmp + (size_t)y * w;
        int count = 0;
        for (int k = -radius; k <= radius; k++)
            if (k >= 0 && k < w) count += row[k] ? 1 : 0;
        for (int x = 0; x < w; x++) {
            out[x] = count > 0 ? 1 : 0;
            int sub = x - radius, add = x + radius + 1;
            if (sub >= 0 && sub < w && row[sub]) count--;
            if (add >= 0 && add < w && row[add]) count++;
        }
    }
    for (int x = 0; x < w; x++) {
        int count = 0;
        for (int k = -radius; k <= radius; k++)
            if (k >= 0 && k < h) count += tmp[(size_t)k * w + x] ? 1 : 0;
        for (int y = 0; y < h; y++) {
            dst[(size_t)y * w + x] = count > 0 ? 1 : 0;
            int sub = y - radius, add = y + radius + 1;
            if (sub >= 0 && sub < h && tmp[(size_t)sub * w + x]) count--;
            if (add >= 0 && add < h && tmp[(size_t)add * w + x]) count++;
        }
    }
    free(tmp);
}

BOOL LAGlyphMaskCompute(const uint8_t *src, int srcRowBytes,
                        int srcX, int srcY, int w, int h,
                        BOOL bgra, const CGRect *allowed,
                        int allowedCount, int dilate,
                        uint8_t *outAlpha, float *outCoverage) {
    if (outCoverage) *outCoverage = 0;
    if (!src || !outAlpha || w < 8 || h < 8) return NO;
    long long pxll = (long long)w * h;
    if (pxll > 64000000LL) return NO;
    int px = w * h;
    memset(outAlpha, 0, px);

    uint8_t *rgb = malloc((size_t)px * 3);
    uint8_t *bg = malloc((size_t)px * 3);
    uint8_t *dev = malloc(px);
    uint8_t *allow = calloc(px, 1);
    uint8_t *mask = calloc(px, 1);
    if (!rgb || !bg || !dev || !allow || !mask) {
        free(rgb); free(bg); free(dev); free(allow); free(mask);
        return NO;
    }
    int ro = bgra ? 2 : 0, bo = bgra ? 0 : 2;
    for (int y = 0; y < h; y++) {
        const uint8_t *row = src + (size_t)(srcY + y) * srcRowBytes
                           + (size_t)srcX * 4;
        uint8_t *out = rgb + (size_t)y * w * 3;
        for (int x = 0; x < w; x++) {
            out[x * 3] = row[x * 4 + ro];
            out[x * 3 + 1] = row[x * 4 + 1];
            out[x * 3 + 2] = row[x * 4 + bo];
        }
    }
    if (allowed && allowedCount > 0) {
        for (int i = 0; i < allowedCount; i++) {
            int x0 = (int)floor(CGRectGetMinX(allowed[i]));
            int y0 = (int)floor(CGRectGetMinY(allowed[i]));
            int x1 = (int)ceil(CGRectGetMaxX(allowed[i]));
            int y1 = (int)ceil(CGRectGetMaxY(allowed[i]));
            if (x0 < 0) x0 = 0; if (y0 < 0) y0 = 0;
            if (x1 > w) x1 = w; if (y1 > h) y1 = h;
            for (int y = y0; y < y1; y++)
                memset(allow + (size_t)y * w + x0, 1, x1 - x0);
        }
    } else {
        memset(allow, 1, px);
    }
    long allowedPx = 0;
    for (int i = 0; i < px; i++) allowedPx += allow[i];
    if (allowedPx < 200) {
        free(rgb); free(bg); free(dev); free(allow); free(mask);
        return NO;
    }

    // Local background estimate: blur radius well above
    // stroke width so glyphs mostly vanish from it, well
    // below selection size so real background gradients
    // (sky/ground) stay in it and do not read as text.
    int blurR = (w < h ? w : h) / 8;
    if (blurR < 6) blurR = 6;
    if (blurR > 28) blurR = 28;
    LABoxBlur(rgb, bg, w, h, 3, blurR);
    long hist[256] = {0};
    for (int i = 0; i < px; i++) {
        int d0 = abs((int)rgb[i * 3] - bg[i * 3]);
        int d1 = abs((int)rgb[i * 3 + 1] - bg[i * 3 + 1]);
        int d2 = abs((int)rgb[i * 3 + 2] - bg[i * 3 + 2]);
        int d = d0 > d1 ? d0 : d1;
        if (d2 > d) d = d2;
        dev[i] = (uint8_t)d;
        if (allow[i]) hist[d]++;
    }
    free(rgb); free(bg);

    // Otsu threshold on deviation inside the allowed area.
    double total = (double)allowedPx, sumAll = 0;
    for (int i = 0; i < 256; i++) sumAll += (double)i * hist[i];
    double sumB = 0, wB = 0, bestVar = -1;
    int otsu = 24;
    for (int t = 0; t < 255; t++) {
        wB += hist[t];
        if (wB == 0) continue;
        double wF = total - wB;
        if (wF == 0) break;
        sumB += (double)t * hist[t];
        double mB = sumB / wB;
        double mF = (sumAll - sumB) / wF;
        double var = wB * wF * (mB - mF) * (mB - mF);
        if (var > bestVar) { bestVar = var; otsu = t; }
    }
    int thr = otsu;
    if (thr < 16) thr = 16;
    if (thr > 80) thr = 80;
    long above = 0, below = 0;
    double sumAbove = 0, sumBelow = 0;
    for (int i = 0; i < px; i++) {
        if (!allow[i]) continue;
        if (dev[i] > thr) {
            mask[i] = 1; above++; sumAbove += dev[i];
        } else {
            below++; sumBelow += dev[i];
        }
    }
    double coverage = (double)above / (double)allowedPx;
    double meanAbove = above ? sumAbove / above : 0;
    double meanBelow = below ? sumBelow / below : 0;
    if (outCoverage) *outCoverage = (float)coverage;
    // Weak signal = semi-transparent watermark / no text /
    // texture everywhere: whole-rectangle fallback.
    if (above < 30 || coverage < 0.003 || coverage > 0.60 ||
        meanAbove < 36 || meanAbove - meanBelow < 22) {
        free(dev); free(allow); free(mask);
        return NO;
    }

    // Hole fill: outlined glyphs (white fill, dark stroke)
    // segment as a ring; the fill inside must be repaired
    // too. Flood the allowed background from its border;
    // allowed non-mask pixels never reached are enclosed
    // interiors.
    uint8_t *seen = calloc(px, 1);
    int *queue = malloc((size_t)px * sizeof(int));
    if (seen && queue) {
        int qh = 0, qt = 0;
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                int i = y * w + x;
                if (!allow[i] || mask[i] || seen[i]) continue;
                BOOL border = x == 0 || y == 0 || x == w - 1 ||
                              y == h - 1 || !allow[i - 1] ||
                              !allow[i + 1] || !allow[i - w] ||
                              !allow[i + w];
                if (border) { seen[i] = 1; queue[qt++] = i; }
            }
        }
        while (qh < qt) {
            int i = queue[qh++];
            int x = i % w, y = i / w;
            const int nb[4] = {i - 1, i + 1, i - w, i + w};
            const BOOL ok[4] = {x > 0, x < w - 1, y > 0, y < h - 1};
            for (int k = 0; k < 4; k++) {
                int j = nb[k];
                if (ok[k] && allow[j] && !mask[j] && !seen[j]) {
                    seen[j] = 1; queue[qt++] = j;
                }
            }
        }
        long filled = 0;
        for (int i = 0; i < px; i++) {
            if (allow[i] && !mask[i] && !seen[i]) {
                mask[i] = 1; filled++;
            }
        }
        // Enclosed area dwarfing the strokes means the
        // segmentation sealed off background compartments,
        // not glyph interiors: distrust it.
        if (filled > above * 2 + allowedPx / 4) {
            free(dev); free(allow); free(mask);
            free(seen); free(queue);
            return NO;
        }
        if (outCoverage)
            *outCoverage = (float)((above + filled) /
                                   (double)allowedPx);
    }
    free(seen); free(queue); free(dev); free(allow);

    // Dilate over the antialias halo, then feather so the
    // transition lands in background where repaired and
    // original already agree.
    int dil = dilate;
    if (dil < 1) dil = 1;
    if (dil > 10) dil = 10;
    uint8_t *dilated = malloc(px);
    if (!dilated) { free(mask); return NO; }
    LADilateMask(mask, dilated, w, h, dil);
    free(mask);
    for (int i = 0; i < px; i++) outAlpha[i] = dilated[i] ? 255 : 0;
    free(dilated);
    int feather = dil / 2;
    if (feather < 1) feather = 1;
    if (feather > 4) feather = 4;
    uint8_t *soft = malloc(px);
    if (soft) {
        LABoxBlur(outAlpha, soft, w, h, 1, feather);
        memcpy(outAlpha, soft, px);
        free(soft);
    }
    return YES;
}

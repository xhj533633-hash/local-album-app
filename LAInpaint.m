#import "LAInpaint.h"
#import "LADiagnostics.h"
#import <CoreML/CoreML.h>
#import <CoreImage/CoreImage.h>
#import <CommonCrypto/CommonDigest.h>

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
@end

@implementation LAInpaintOverlay
- (instancetype)init {
    if ((self = [super init])) {
        _strokes = [NSMutableArray array];
        _rects = [NSMutableArray array];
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
    [self setNeedsDisplay];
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
        [self.currentPts addObject:[NSValue valueWithCGPoint:p]];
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
        // Brush width ~7% of overlay width: covers typical
        // watermark text in one pass without eating context.
        [self.strokes addObject:@{@"pts": [self.currentPts copy],
                                  @"w": @0.07}];
        self.currentPts = nil;
    }
    [self setNeedsDisplay];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    self.currentPts = nil;
    self.dragBox = -1; self.dragCorner = -1;
    self.currentBox = CGRectMake(0, 0, -1, -1);
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGSize s = self.bounds.size;
    UIColor *fill = [[UIColor systemRedColor] colorWithAlphaComponent:0.45];
    [fill setFill]; [fill setStroke];
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    NSMutableArray *all = [self.strokes mutableCopy];
    if (self.currentPts.count)
        [all addObject:@{@"pts": self.currentPts, @"w": @0.07}];
    for (NSDictionary *st in all) {
        NSArray *pts = st[@"pts"];
        CGContextSetLineWidth(ctx, [st[@"w"] doubleValue] * s.width);
        for (NSInteger i = 0; i < (NSInteger)pts.count; i++) {
            CGPoint p = [pts[i] CGPointValue];
            CGPoint q = CGPointMake(p.x * s.width, p.y * s.height);
            if (i == 0) {
                CGContextMoveToPoint(ctx, q.x, q.y);
                if (pts.count == 1) CGContextAddLineToPoint(ctx, q.x + 0.1, q.y);
            } else CGContextAddLineToPoint(ctx, q.x, q.y);
        }
        CGContextStrokePath(ctx);
    }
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
    UIImage *mask800 = nil;
    UIImage *in800 = nil;
    @autoreleasepool {
        mask800 = [self renderMask:strokes rects:rects
                            region:region imageW:W imageH:H
                             scale:1.0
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
                                   scale:1.35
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

- (UIImage *)renderMask:(NSArray *)strokes rects:(NSArray *)rects
                 region:(CGRect)region imageW:(CGFloat)W imageH:(CGFloat)H
                  scale:(CGFloat)widthScale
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
    for (NSValue *v in rects) {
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

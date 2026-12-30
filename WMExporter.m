#import "WMExporter.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Photos/Photos.h>
#import <ImageIO/ImageIO.h>
#import <unistd.h>

@implementation WMExportJob
@end

static NSError *WMError(NSString *msg) {
    return [NSError errorWithDomain:@"BatchWatermark" code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

// ---- 色彩透传（v1.6 修导出变色）----
// 旧管线合成强制 sRGB 渲染、writer 不带色彩标记：P3/709 素材被压进
// sRGB 又被播放器按另一套标准解读，成品变暗、饱和拉高、肤色发暖。
// 现在：读源色彩信息，合成工作色彩空间与源匹配，标记原样透传。

// 视频：从轨 format description 读 primaries/transfer/matrix。
// 输出 writer 用的 AVVideoColorProperties 字典 + 合成工作色彩空间（调用方释放）。
// HDR（HLG/PQ）8bit BGRA 管线保不住，明确转 BT.709 SDR 并打 709 标记，
// 由 CI 做色调映射，至少不变暗；其余 SDR 原样透传。读不到回退 sRGB/709 标记。
static void WMVideoColorInfo(AVAssetTrack *track,
                             NSDictionary **colorPropsOut,
                             CGColorSpaceRef *workingSpaceOut) {
    NSString *primaries = nil, *transfer = nil, *matrix = nil;
    CMFormatDescriptionRef desc =
        (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
    if (desc) {
        CFDictionaryRef ext = CMFormatDescriptionGetExtensions(desc);
        if (ext) {
            NSDictionary *d = (__bridge NSDictionary *)ext;
            primaries = d[(NSString *)kCMFormatDescriptionExtension_ColorPrimaries];
            transfer  = d[(NSString *)kCMFormatDescriptionExtension_TransferFunction];
            matrix    = d[(NSString *)kCMFormatDescriptionExtension_YCbCrMatrix];
        }
    }
    BOOL isHDR = [transfer isEqualToString:(NSString *)kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG] ||
                 [transfer isEqualToString:(NSString *)kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ];
    NSString *outPrimaries, *outTransfer, *outMatrix;
    CFStringRef spaceName;
    if (isHDR) {
        outPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
        outTransfer  = AVVideoTransferFunction_ITU_R_709_2;
        outMatrix    = AVVideoYCbCrMatrix_ITU_R_709_2;
        spaceName = kCGColorSpaceITUR_709;
    } else if ([primaries isEqualToString:AVVideoColorPrimaries_P3_D65]) {
        outPrimaries = primaries;
        outTransfer  = AVVideoTransferFunction_ITU_R_709_2;
        outMatrix    = matrix ?: AVVideoYCbCrMatrix_ITU_R_709_2;
        spaceName = kCGColorSpaceDisplayP3;
    } else if ([primaries isEqualToString:AVVideoColorPrimaries_ITU_R_2020]) {
        outPrimaries = primaries;
        outTransfer  = AVVideoTransferFunction_ITU_R_709_2;
        outMatrix    = matrix ?: AVVideoYCbCrMatrix_ITU_R_2020;
        spaceName = kCGColorSpaceITUR_2020;
    } else if ([primaries isEqualToString:AVVideoColorPrimaries_ITU_R_709_2]) {
        outPrimaries = primaries;
        outTransfer  = AVVideoTransferFunction_ITU_R_709_2;
        outMatrix    = matrix ?: AVVideoYCbCrMatrix_ITU_R_709_2;
        spaceName = kCGColorSpaceITUR_709;
    } else {
        // SMPTE_C/EBU/未知：sRGB 合成 + 709 标记，标记与像素一致不打架
        outPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
        outTransfer  = AVVideoTransferFunction_ITU_R_709_2;
        outMatrix    = AVVideoYCbCrMatrix_ITU_R_709_2;
        spaceName = kCGColorSpaceSRGB;
    }
    // transfer 原样透传仅限 writer 认的 709；sRGB(IEC_61966_2_1) 等
    // 统一落 709（伽马接近），避免 writer 拒绝或误标。
    if (colorPropsOut) {
        *colorPropsOut = @{
            AVVideoColorPrimariesKey: outPrimaries,
            AVVideoTransferFunctionKey: outTransfer,
            AVVideoYCbCrMatrixKey: outMatrix,
        };
    }
    if (workingSpaceOut)
        *workingSpaceOut = CGColorSpaceCreateWithName(spaceName);
}

// 图片：取原图色彩空间（ICC profile 对应空间），调用方释放。
// 非 RGB（灰度/CMYK）或读不到回退 sRGB。
static CGColorSpaceRef WMImageColorSpace(NSData *data) {
    CGColorSpaceRef space = NULL;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (src) {
        CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        if (img) {
            CGColorSpaceRef imgSpace = CGImageGetColorSpace(img);
            if (imgSpace && CGColorSpaceGetModel(imgSpace) == kCGColorSpaceModelRGB)
                space = CGColorSpaceRetain(imgSpace);
            CGImageRelease(img);
        }
        CFRelease(src);
    }
    if (!space) space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    return space;
}

// 水印层预构造（尺寸/位置/不透明度按模板比例，宽=画面宽×widthRatio，
// 保持水印自身宽高比）。叠加等价构造：水印先 source-over 到 50% 灰层，
// 再与画面 overlay——透明区=纯灰，overlay 后画面不变，黑部压暗、白部
// 提亮，与电脑版 ffmpeg 构造一致。正片叠底同理用白层。普通模式直接叠。
// renderRect 为画面矩形（原点 0,0）。任一出参可为 NULL。
static void WMPrepareWatermark(CIImage *watermark, WMTemplate *template,
                               CGRect renderRect,
                               CIImage **preparedWatermarkOut,
                               CIFilter **blendFilterOut) {
    if (preparedWatermarkOut) *preparedWatermarkOut = nil;
    if (blendFilterOut) *blendFilterOut = nil;
    if (!watermark) return;
    // 兜底：水印文件若带 EXIF 方向（旧存法/外部带入），先转正再量 extent，
    // 否则横躺像素原样合成、水印转 90° 且宽高比互为倒数。与主图路径同写法。
    NSNumber *wmExif =
        watermark.properties[(NSString *)kCGImagePropertyOrientation];
    NSInteger wmOrientation = wmExif ? wmExif.integerValue : 1;
    if (wmOrientation >= 2 && wmOrientation <= 8)
        watermark = [watermark imageByApplyingOrientation:(int)wmOrientation];
    watermark = [watermark imageByApplyingTransform:
        CGAffineTransformMakeTranslation(-watermark.extent.origin.x,
                                         -watermark.extent.origin.y)];
    CGFloat renderW = renderRect.size.width;
    CGFloat renderH = renderRect.size.height;
    CGFloat wmW = renderW * template.widthRatio;
    CGFloat wmH = wmW * watermark.extent.size.height / MAX(1, watermark.extent.size.width);
    CGFloat wmX = renderW * template.xRatio;
    CGFloat wmYTop = renderH * template.yRatio;
    CGFloat wmY = renderH - wmYTop - wmH; // CI 坐标原点在左下
    CIImage *wm = [watermark imageByApplyingTransform:
        CGAffineTransformMakeTranslation(-watermark.extent.origin.x,
                                         -watermark.extent.origin.y)];
    wm = [wm imageByApplyingTransform:
        CGAffineTransformMakeScale(wmW / MAX(1, watermark.extent.size.width),
                                   wmH / MAX(1, watermark.extent.size.height))];
    if (template.opacity < 0.999) {
        CIFilter *alpha = [CIFilter filterWithName:@"CIColorMatrix"];
        [alpha setValue:wm forKey:kCIInputImageKey];
        [alpha setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:template.opacity]
                 forKey:@"inputAVector"];
        wm = alpha.outputImage;
    }
    wm = [wm imageByApplyingTransform:CGAffineTransformMakeTranslation(wmX, wmY)];
    if (preparedWatermarkOut) *preparedWatermarkOut = wm;
    if (template.blendMode != WMBlendModeNormal) {
        CGFloat base = (template.blendMode == WMBlendModeOverlay) ? 0.5 : 1.0;
        CIFilter *constant = [CIFilter filterWithName:@"CIConstantColorGenerator"];
        [constant setValue:[CIColor colorWithRed:base green:base blue:base alpha:1]
                    forKey:kCIInputColorKey];
        CIImage *baseLayer = [constant.outputImage imageByCroppingToRect:renderRect];
        CIImage *preparedLayer = [wm imageByCompositingOverImage:baseLayer];
        CIFilter *blendFilter = [CIFilter filterWithName:
            template.blendMode == WMBlendModeOverlay
                ? @"CIOverlayBlendMode" : @"CIMultiplyBlendMode"];
        [blendFilter setValue:preparedLayer forKey:kCIInputImageKey];
        if (blendFilterOut) *blendFilterOut = blendFilter;
    }
}

// 质感色调：整条素材统一压暗+对比+饱和+微暖，区间内外一致应用，
// 水印出现时不跳色。强度 0 时滤镜链为空，完全直通不改像素。
// 在调用方的原色彩空间工作流里做，不动色彩透传标记。
static CIImage *WMApplyToneFilters(CIImage *image, NSArray<CIFilter *> *filters) {
    CIImage *result = image;
    for (CIFilter *filter in filters) {
        [filter setValue:result forKey:kCIInputImageKey];
        result = filter.outputImage ?: result;
    }
    return result;
}

@implementation WMExporter

+ (NSArray *)toneFiltersForStrength:(CGFloat)strength {
    CGFloat s = MIN(1.0, MAX(0.0, strength));
    if (s <= 0.001) return @[];
    CIFilter *exposure = [CIFilter filterWithName:@"CIExposureAdjust"];
    [exposure setValue:@(-0.5 * s) forKey:@"inputEV"];
    CIFilter *controls = [CIFilter filterWithName:@"CIColorControls"];
    [controls setValue:@(-0.12 * s) forKey:@"inputBrightness"];
    [controls setValue:@(1.0 + 0.30 * s) forKey:@"inputContrast"];
    [controls setValue:@(1.0 + 0.24 * s) forKey:@"inputSaturation"];
    // 微暖：红通道略增、蓝通道略减（肤色发暖是旧版压暗的特征之一）
    CIFilter *warm = [CIFilter filterWithName:@"CIColorMatrix"];
    [warm setValue:[CIVector vectorWithX:1.0 + 0.06 * s Y:0 Z:0 W:0]
            forKey:@"inputRVector"];
    [warm setValue:[CIVector vectorWithX:0 Y:1 Z:0 W:0] forKey:@"inputGVector"];
    [warm setValue:[CIVector vectorWithX:0 Y:0 Z:1.0 - 0.06 * s W:0]
            forKey:@"inputBVector"];
    [warm setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:1] forKey:@"inputAVector"];
    return @[exposure, controls, warm];
}

+ (void)videoColorInfoForTrack:(AVAssetTrack *)track
                    colorProps:(NSDictionary **)colorProps
                  workingSpace:(CGColorSpaceRef *)workingSpace {
    WMVideoColorInfo(track, colorProps, workingSpace);
}

+ (NSString *)directoryNamed:(NSString *)name {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [docs stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

+ (NSString *)outputDirectory { return [self directoryNamed:@"Output"]; }
+ (NSString *)inboxDirectory { return [self directoryNamed:@"Imported"]; }

+ (NSTimeInterval)durationOfVideo:(NSURL *)url {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSTimeInterval d = CMTimeGetSeconds(asset.duration);
    return (d > 0 && isfinite(d)) ? d : 0;
}

+ (PHAsset *)phAssetForIdentifier:(NSString *)identifier {
    if (!identifier.length) return nil;
    PHFetchResult<PHAsset *> *result =
        [PHAsset fetchAssetsWithLocalIdentifiers:@[identifier] options:nil];
    return result.firstObject;
}

+ (long long)fileSizeForAssetIdentifier:(NSString *)identifier {
    PHAsset *asset = [self phAssetForIdentifier:identifier];
    if (!asset) return 0;
    for (PHAssetResource *res in [PHAssetResource assetResourcesForAsset:asset]) {
        if (res.type == PHAssetResourceTypeVideo ||
            res.type == PHAssetResourceTypeFullSizeVideo) {
            // fileSize 不是公开属性，KVC 取，取不到就 0（上层按码率估算兜底）
            @try {
                NSNumber *size = [res valueForKey:@"fileSize"];
                if (size.longLongValue > 0) return size.longLongValue;
            } @catch (NSException *e) {
            }
        }
    }
    return 0;
}

+ (AVAsset *)resolveAVAssetForAssetIdentifier:(NSString *)identifier
                             downloadProgress:(void (^)(double))downloadProgress
                                        error:(NSError **)error {
    PHAsset *phAsset = [self phAssetForIdentifier:identifier];
    if (!phAsset) {
        if (error) *error = WMError(@"相册里找不到这个视频了（可能已被删除）");
        return nil;
    }
    PHVideoRequestOptions *options = [[PHVideoRequestOptions alloc] init];
    options.version = PHVideoRequestOptionsVersionCurrent;
    options.deliveryMode = PHVideoRequestOptionsDeliveryModeHighQualityFormat;
    options.networkAccessAllowed = YES; // iCloud 视频允许下载
    if (downloadProgress) {
        options.progressHandler = ^(double progress, NSError *err,
                                    BOOL *stop, NSDictionary *info) {
            downloadProgress(progress);
        };
    }
    __block AVAsset *resolved = nil;
    __block NSError *resolveErr = nil;
    __block BOOL signaled = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[PHImageManager defaultManager]
        requestAVAssetForVideo:phAsset
                       options:options
                 resultHandler:^(AVAsset *asset, AVAudioMix *audioMix,
                                 NSDictionary *info) {
        if (signaled) return;
        // 高质量模式只回调一次最终结果；保险起见跳过降级帧
        if ([info[PHImageResultIsDegradedKey] boolValue]) return;
        signaled = YES;
        resolved = asset;
        resolveErr = info[PHImageErrorKey];
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (!resolved && error) {
        *error = WMError([NSString stringWithFormat:@"读取相册视频失败：%@",
                          resolveErr.localizedDescription ?: @"未知原因"]);
    }
    return resolved;
}

+ (BOOL)saveMediaToPhotos:(NSURL *)url isVideo:(BOOL)isVideo error:(NSError **)error {
    __block PHAuthorizationStatus status = PHAuthorizationStatusNotDetermined;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                               handler:^(PHAuthorizationStatus s) {
        status = s;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        if (error) *error = WMError(@"没有相册保存权限，成品已留在「文件」里");
        return NO;
    }
    __block BOOL ok = NO;
    __block NSError *saveErr = nil;
    dispatch_semaphore_t sem2 = dispatch_semaphore_create(0);
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        if (isVideo)
            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
        else
            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *err) {
        ok = success;
        saveErr = err;
        dispatch_semaphore_signal(sem2);
    }];
    dispatch_semaphore_wait(sem2, DISPATCH_TIME_FOREVER);
    if (!ok && error)
        *error = WMError([NSString stringWithFormat:@"存相册失败：%@，成品已留在「文件」里",
                          saveErr.localizedDescription ?: @"未知原因"]);
    return ok;
}

+ (BOOL)saveVideoToPhotos:(NSURL *)url error:(NSError **)error {
    return [self saveMediaToPhotos:url isVideo:YES error:error];
}

+ (BOOL)saveImageToPhotos:(NSURL *)url error:(NSError **)error {
    return [self saveMediaToPhotos:url isVideo:NO error:error];
}

+ (NSData *)resolveImageDataForAssetIdentifier:(NSString *)identifier
                              downloadProgress:(void (^)(double))downloadProgress
                                   orientation:(NSInteger *)orientationOut
                                         error:(NSError **)error {
    PHAsset *phAsset = [self phAssetForIdentifier:identifier];
    if (!phAsset) {
        if (error) *error = WMError(@"相册里找不到这张图片了（可能已被删除）");
        return nil;
    }
    PHImageRequestOptions *options = [[PHImageRequestOptions alloc] init];
    options.version = PHImageRequestOptionsVersionCurrent;
    options.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
    options.networkAccessAllowed = YES; // iCloud 原图允许下载
    options.resizeMode = PHImageRequestOptionsResizeModeNone;
    if (downloadProgress) {
        options.progressHandler = ^(double progress, NSError *err,
                                    BOOL *stop, NSDictionary *info) {
            downloadProgress(progress);
        };
    }
    __block NSData *resolved = nil;
    __block NSInteger resolvedOrientation = 1;
    __block NSError *resolveErr = nil;
    __block BOOL signaled = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    // Live Photo 这里只拿到静态图数据，动态部分不处理
    [[PHImageManager defaultManager]
        requestImageDataAndOrientationForAsset:phAsset
                                       options:options
                                 resultHandler:^(NSData *imageData, NSString *dataUTI,
                                                 CGImagePropertyOrientation orientation,
                                                 NSDictionary *info) {
        if (signaled) return;
        if ([info[PHImageResultIsDegradedKey] boolValue]) return;
        signaled = YES;
        resolved = imageData;
        resolvedOrientation = (NSInteger)orientation;
        resolveErr = info[PHImageErrorKey];
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (!resolved && error) {
        *error = WMError([NSString stringWithFormat:@"读取相册图片失败：%@",
                          resolveErr.localizedDescription ?: @"未知原因"]);
    }
    if (orientationOut) *orientationOut = resolvedOrientation;
    return resolved;
}

+ (BOOL)exportImageJob:(WMExportJob *)job
              template:(WMTemplate *)template
        watermarkImage:(id)watermarkCIImage
              progress:(void (^)(double))progress
                 error:(NSError **)error {
    CIImage *watermark = (CIImage *)watermarkCIImage;
    NSData *data = job.inputImageData;
    if (!data && job.inputURL)
        data = [NSData dataWithContentsOfURL:job.inputURL];
    if (!data.length) {
        if (error) *error = WMError(@"读不到图片数据");
        return NO;
    }
    if (job.cancelled) {
        if (error) *error = WMError(@"已取消");
        return NO;
    }
    // 方向：相册直读以 PH 给的 orientation 为准；文件图读 EXIF。
    // 只应用一次，避免数据里带 EXIF 时双重旋转。
    CIImage *image = [CIImage imageWithData:data];
    if (!image) {
        if (error) *error = WMError(@"图片解码失败（格式不支持）");
        return NO;
    }
    NSInteger orientation = job.inputImageOrientation;
    if (orientation < 1 || orientation > 8) {
        NSNumber *exif = image.properties[(NSString *)kCGImagePropertyOrientation];
        orientation = exif ? exif.integerValue : 1;
    }
    if (orientation >= 1 && orientation <= 8 && orientation != 1)
        image = [image imageByApplyingOrientation:(int)orientation];
    // 归一化到原点，宽高即显示方向尺寸，保持原分辨率
    image = [image imageByApplyingTransform:
        CGAffineTransformMakeTranslation(-image.extent.origin.x,
                                         -image.extent.origin.y)];
    CGRect renderRect = CGRectMake(0, 0,
                                   floor(image.extent.size.width),
                                   floor(image.extent.size.height));
    if (renderRect.size.width < 1 || renderRect.size.height < 1) {
        if (error) *error = WMError(@"图片尺寸异常");
        return NO;
    }
    image = [image imageByCroppingToRect:renderRect];

    CIImage *preparedWatermark = nil;
    CIFilter *blendFilter = nil;
    WMPrepareWatermark(watermark, template, renderRect,
                       &preparedWatermark, &blendFilter);
    CIImage *result = image;
    if (watermark) {
        if (template.blendMode == WMBlendModeNormal) {
            result = [preparedWatermark imageByCompositingOverImage:image];
        } else if (blendFilter) {
            [blendFilter setValue:image forKey:kCIInputBackgroundImageKey];
            result = blendFilter.outputImage ?: image;
        }
        result = [result imageByCroppingToRect:renderRect];
    }
    // 质感色调：合成后、写出前统一应用（压白底之前，透明区不被压灰）
    result = WMApplyToneFilters(result,
        [self toneFiltersForStrength:template.toneStrength]);
    // JPEG 无透明通道：透明区（PNG 等）压到白底再编码
    CIFilter *white = [CIFilter filterWithName:@"CIConstantColorGenerator"];
    [white setValue:[CIColor colorWithRed:1 green:1 blue:1 alpha:1]
             forKey:kCIInputColorKey];
    result = [result imageByCompositingOverImage:
                  [white.outputImage imageByCroppingToRect:renderRect]];

    // 色彩透传：工作空间与写出都用原图色彩空间（P3 原图出 P3 JPEG，
    // CGImageDestination 把该空间的 ICC profile 嵌进文件），不再压 sRGB。
    // 水印 PNG 的 sRGB 色彩由 CI 在合成时正确转换到工作空间。
    CGColorSpaceRef srcSpace = WMImageColorSpace(data);
    CIContext *context = [CIContext contextWithOptions:@{
        kCIContextCacheIntermediates: @NO,
        kCIContextWorkingColorSpace: (__bridge id)srcSpace,
        kCIContextOutputColorSpace: (__bridge id)srcSpace,
    }];
    CGImageRef rendered = [context createCGImage:result
                                        fromRect:renderRect
                                          format:kCIFormatRGBA8
                                      colorSpace:srcSpace];
    NSData *jpeg = nil;
    if (rendered) {
        NSMutableData *buf = [NSMutableData data];
        CGImageDestinationRef dest = CGImageDestinationCreateWithData(
            (__bridge CFMutableDataRef)buf, CFSTR("public.jpeg"), 1, NULL);
        if (dest) {
            CGImageDestinationAddImage(dest, rendered, (__bridge CFDictionaryRef)@{
                (NSString *)kCGImageDestinationLossyCompressionQuality: @0.92,
            });
            if (CGImageDestinationFinalize(dest)) jpeg = buf;
            CFRelease(dest);
        }
        CGImageRelease(rendered);
    }
    CGColorSpaceRelease(srcSpace);
    if (!jpeg.length) {
        if (error) *error = WMError(@"图片编码失败");
        return NO;
    }
    [[NSFileManager defaultManager] removeItemAtURL:job.outputURL error:nil];
    NSError *writeErr = nil;
    if (![jpeg writeToURL:job.outputURL options:NSDataWritingAtomic error:&writeErr]) {
        if (error) *error = WMError([NSString stringWithFormat:@"写成品失败：%@",
                                     writeErr.localizedDescription ?: @"未知原因"]);
        return NO;
    }
    // 校验成品：非空且能解码、尺寸与原图一致（不信写入状态，防假成功）
    CIImage *check = [CIImage imageWithData:jpeg];
    if (!check ||
        fabs(check.extent.size.width - renderRect.size.width) > 1 ||
        fabs(check.extent.size.height - renderRect.size.height) > 1) {
        [[NSFileManager defaultManager] removeItemAtURL:job.outputURL error:nil];
        if (error) *error = WMError(@"成品校验不过（空文件或尺寸不对），已删除");
        return NO;
    }
    if (progress) progress(1.0);
    return YES;
}

+ (BOOL)exportJob:(WMExportJob *)job
         template:(WMTemplate *)template
    watermarkImage:(id)watermarkCIImage
         progress:(void (^)(double))progress
            error:(NSError **)error {
    CIImage *watermark = (CIImage *)watermarkCIImage;
    // 相册直读优先用解析好的 AVAsset（可能是 AVComposition），
    // 文件来源走 inputURL。
    AVAsset *asset = job.inputAsset
        ?: (job.inputURL ? [AVURLAsset URLAssetWithURL:job.inputURL options:nil] : nil);
    if (!asset) {
        if (error) *error = WMError(@"没有可读的视频来源");
        return NO;
    }
    NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
    if (!(duration > 0) || !isfinite(duration)) {
        if (error) *error = WMError(@"读不到视频时长");
        return NO;
    }
    AVAssetTrack *videoTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!videoTrack) {
        if (error) *error = WMError(@"没有视频轨道");
        return NO;
    }
    AVAssetTrack *audioTrack = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;

    // 方向：preferredTransform 作用后得到实际画面尺寸，取偶数（编码器要求）
    CGAffineTransform transform = videoTrack.preferredTransform;
    CGRect naturalRect = CGRectMake(0, 0, videoTrack.naturalSize.width, videoTrack.naturalSize.height);
    CGRect orientedRect = CGRectApplyAffineTransform(naturalRect, transform);
    NSInteger renderW = (NSInteger)floor(fabs(orientedRect.size.width) / 2.0) * 2;
    NSInteger renderH = (NSInteger)floor(fabs(orientedRect.size.height) / 2.0) * 2;
    if (renderW < 2 || renderH < 2) {
        if (error) *error = WMError(@"视频尺寸异常");
        return NO;
    }
    CGRect renderRect = CGRectMake(0, 0, renderW, renderH);
    float fps = videoTrack.nominalFrameRate > 0 ? videoTrack.nominalFrameRate : 30;

    NSTimeInterval rangeStart, rangeEnd;
    [template rangeForDuration:duration start:&rangeStart end:&rangeEnd];

    // 码率：按原片文件大小估总码率，再按体积模式封顶
    double fileSize = (double)job.inputFileSize;
    if (fileSize <= 0 && job.inputURL) {
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:job.inputURL.path error:nil];
        fileSize = [attrs[NSFileSize] doubleValue];
    }
    if (fileSize <= 0 && [asset isKindOfClass:[AVURLAsset class]]) {
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:((AVURLAsset *)asset).URL.path error:nil];
        fileSize = [attrs[NSFileSize] doubleValue];
    }
    // 仍拿不到大小（相册资产且 fileSize 不可用）：按轨道码率估总码率，
    // 保持 80% 封顶语义；轨道码率也为 0 时落到下方 4Mbps 兜底。
    double trackBps = 0;
    if (fileSize <= 0) {
        trackBps = videoTrack.estimatedDataRate;
        if (audioTrack) trackBps += audioTrack.estimatedDataRate;
    }
    double totalBps = fileSize > 0 ? fileSize * 8.0 / duration
                      : (trackBps > 0 ? trackBps : 4000000);
    double audioBps = audioTrack ? 128000 : 0;
    double videoBps;
    switch (template.sizeMode) {
        case WMSizeModeOriginal:
            videoBps = totalBps - audioBps;
            break;
        case WMSizeModeHigh:
            videoBps = MAX(totalBps * 1.2, renderW * renderH * fps * 0.15);
            break;
        case WMSizeModeCap80:
        default:
            videoBps = totalBps * 0.8 - audioBps;
            break;
    }
    videoBps = MIN(100000000, MAX(300000, videoBps));

    // Reader
    NSError *readerErr = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&readerErr];
    if (!reader) {
        if (error) *error = WMError([NSString stringWithFormat:@"打开视频失败：%@",
                                     readerErr.localizedDescription ?: @"未知原因"]);
        return NO;
    }
    // v5.06 方向修复：preferredTransform 是 AVFoundation 显示坐标
    // （y 向下），直接套 CIImage（y 向上）旋转方向反了，竖屏视频
    // 导出后画面与水印一起转错。改走 video composition：renderSize
    // = oriented 尺寸，layer instruction 设 preferredTransform，
    // 系统先把帧转正，再在 CI 里合成水印（与 LAPreviewCache /
    // LAEditor 已验证路径一致）。origin 归一化防 Live 配对视频
    // preferredTransform 带平移时画面偏移留黑边；逐轴缩放精确
    // 映射到偶数 renderSize，边缘不缺像素。
    NSDictionary *colorProps = nil;
    CGColorSpaceRef workingSpace = NULL;
    WMVideoColorInfo(videoTrack, &colorProps, &workingSpace);
    AVMutableVideoComposition *videoComposition =
        [AVMutableVideoComposition videoComposition];
    videoComposition.renderSize = CGSizeMake(renderW, renderH);
    NSInteger compFps = fps > 0 ? (NSInteger)llround(fps) : 30;
    if (compFps < 1) compFps = 30;
    if (compFps > 240) compFps = 240;
    videoComposition.frameDuration = CMTimeMake(1, (int32_t)compFps);
    videoComposition.colorPrimaries = colorProps[AVVideoColorPrimariesKey];
    videoComposition.colorTransferFunction =
        colorProps[AVVideoTransferFunctionKey];
    videoComposition.colorYCbCrMatrix = colorProps[AVVideoYCbCrMatrixKey];
    AVMutableVideoCompositionInstruction *instruction =
        [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    instruction.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);
    AVMutableVideoCompositionLayerInstruction *layer =
        [AVMutableVideoCompositionLayerInstruction
            videoCompositionLayerInstructionWithAssetTrack:videoTrack];
    CGAffineTransform norm = CGAffineTransformConcat(transform,
        CGAffineTransformMakeTranslation(-orientedRect.origin.x,
                                         -orientedRect.origin.y));
    [layer setTransform:CGAffineTransformConcat(norm,
        CGAffineTransformMakeScale(
            (CGFloat)renderW / MAX(1, fabs(orientedRect.size.width)),
            (CGFloat)renderH / MAX(1, fabs(orientedRect.size.height))))
              atTime:kCMTimeZero];
    instruction.layerInstructions = @[layer];
    videoComposition.instructions = @[instruction];
    AVAssetReaderVideoCompositionOutput *videoOutput =
        [[AVAssetReaderVideoCompositionOutput alloc]
            initWithVideoTracks:@[videoTrack]
                videoSettings:@{(NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                                AVVideoAllowWideColorKey: @YES}];
    videoOutput.videoComposition = videoComposition;
    videoOutput.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:videoOutput]) {
        if (error) *error = WMError(@"视频解码不支持");
        CGColorSpaceRelease(workingSpace);
        return NO;
    }
    [reader addOutput:videoOutput];

    AVAssetReaderTrackOutput *audioOutput = nil;
    if (audioTrack) {
        audioOutput = [[AVAssetReaderTrackOutput alloc]
            initWithTrack:audioTrack
           outputSettings:@{
               AVFormatIDKey: @(kAudioFormatLinearPCM),
               AVSampleRateKey: @44100,
               AVNumberOfChannelsKey: @2,
               AVLinearPCMBitDepthKey: @16,
               AVLinearPCMIsFloatKey: @NO,
               AVLinearPCMIsBigEndianKey: @NO,
               AVLinearPCMIsNonInterleavedKey: @NO,
           }];
        audioOutput.alwaysCopiesSampleData = NO;
        if ([reader canAddOutput:audioOutput]) {
            [reader addOutput:audioOutput];
        } else {
            audioOutput = nil; // 音频读不了就无声导出，不整条失败
        }
    }

    // Writer
    [[NSFileManager defaultManager] removeItemAtURL:job.outputURL error:nil];
    NSError *writerErr = nil;
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:job.outputURL
                                                      fileType:AVFileTypeMPEG4
                                                         error:&writerErr];
    if (!writer) {
        if (error) *error = WMError([NSString stringWithFormat:@"创建成品失败：%@",
                                     writerErr.localizedDescription ?: @"未知原因"]);
        CGColorSpaceRelease(workingSpace);
        return NO;
    }
    writer.shouldOptimizeForNetworkUse = YES;

    NSMutableDictionary *compression = [@{
        AVVideoAverageBitRateKey: @((NSInteger)videoBps),
        AVVideoMaxKeyFrameIntervalKey: @((NSInteger)MAX(1, fps * 2)),
    } mutableCopy];
    if (template.codec == WMCodecH264)
        compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
    // 色彩透传：源标记原样写进成品（HDR 转 709 SDR，见 WMVideoColorInfo；
    // colorProps/workingSpace 已在 reader 段取好，composition 与 writer 共用）
    NSDictionary *videoSettings = @{
        AVVideoCodecKey: template.codec == WMCodecHEVC ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
        AVVideoWidthKey: @(renderW),
        AVVideoHeightKey: @(renderH),
        AVVideoCompressionPropertiesKey: compression,
        AVVideoColorPropertiesKey: colorProps,
    };
    AVAssetWriterInput *videoInput = [[AVAssetWriterInput alloc]
        initWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
    videoInput.expectsMediaDataInRealTime = NO;
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [[AVAssetWriterInputPixelBufferAdaptor alloc]
        initWithAssetWriterInput:videoInput
     sourcePixelBufferAttributes:@{
         (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
         (NSString *)kCVPixelBufferWidthKey: @(renderW),
         (NSString *)kCVPixelBufferHeightKey: @(renderH),
     }];
    if (![writer canAddInput:videoInput]) {
        if (error) *error = WMError(@"编码器不支持这个尺寸/编码");
        CGColorSpaceRelease(workingSpace);
        return NO;
    }
    [writer addInput:videoInput];

    AVAssetWriterInput *audioInput = nil;
    if (audioOutput) {
        audioInput = [[AVAssetWriterInput alloc]
            initWithMediaType:AVMediaTypeAudio
               outputSettings:@{
                   AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                   AVSampleRateKey: @44100,
                   AVNumberOfChannelsKey: @2,
                   AVEncoderBitRateKey: @128000,
               }];
        audioInput.expectsMediaDataInRealTime = NO;
        if ([writer canAddInput:audioInput]) {
            [writer addInput:audioInput];
        } else {
            audioInput = nil;
        }
    }

    // 水印层预构造（与图片单帧共用同一混合构造），逐帧只做混合
    CIImage *preparedWatermark = nil; // normal 直接叠
    CIFilter *blendFilter = nil;      // overlay/multiply 用
    WMPrepareWatermark(watermark, template, renderRect,
                       &preparedWatermark, &blendFilter);

    NSArray<CIFilter *> *toneFilters =
        [self toneFiltersForStrength:template.toneStrength];

    CIContext *context = [CIContext contextWithOptions:@{
        kCIContextCacheIntermediates: @NO,
        kCIContextWorkingColorSpace: (__bridge id)workingSpace,
        kCIContextOutputColorSpace: (__bridge id)workingSpace,
    }];

    if (![reader startReading]) {
        if (error) *error = WMError([NSString stringWithFormat:@"读取视频失败：%@",
                                     reader.error.localizedDescription ?: @"未知原因"]);
        CGColorSpaceRelease(workingSpace);
        return NO;
    }
    if (![writer startWriting]) {
        [reader cancelReading];
        if (error) *error = WMError([NSString stringWithFormat:@"写入成品失败：%@",
                                     writer.error.localizedDescription ?: @"未知原因"]);
        CGColorSpaceRelease(workingSpace);
        return NO;
    }
    [writer startSessionAtSourceTime:kCMTimeZero];

    BOOL videoDone = NO, audioDone = (audioInput == nil);
    BOOL failed = NO;
    while (!videoDone || !audioDone) {
        if (job.cancelled) break;
        if (reader.status == AVAssetReaderStatusFailed ||
            writer.status == AVAssetWriterStatusFailed) { failed = YES; break; }
        BOOL progressed = NO;
        @autoreleasepool {
            if (!videoDone && videoInput.readyForMoreMediaData) {
                CMSampleBufferRef sample = [videoOutput copyNextSampleBuffer];
                if (!sample) {
                    videoDone = YES;
                    [videoInput markAsFinished];
                } else {
                    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
                    CVPixelBufferRef src = CMSampleBufferGetImageBuffer(sample);
                    if (src) {
                        // 帧已由 video composition 转正到 renderSize，
                        // CI 里不再套 preferredTransform（v5.06）
                        CIImage *frame = [CIImage imageWithCVPixelBuffer:src];
                        frame = [frame imageByApplyingTransform:
                            CGAffineTransformMakeTranslation(-frame.extent.origin.x,
                                                             -frame.extent.origin.y)];
                        frame = [frame imageByCroppingToRect:renderRect];
                        NSTimeInterval t = CMTimeGetSeconds(pts);
                        CIImage *result = frame;
                        if (watermark && t >= rangeStart && t <= rangeEnd) {
                            if (template.blendMode == WMBlendModeNormal) {
                                result = [preparedWatermark imageByCompositingOverImage:frame];
                            } else {
                                [blendFilter setValue:frame forKey:kCIInputBackgroundImageKey];
                                result = blendFilter.outputImage ?: frame;
                                result = [result imageByCroppingToRect:renderRect];
                            }
                        }
                        // 质感整条一致：区间内外帧都应用，水印出现不跳色
                        result = WMApplyToneFilters(result, toneFilters);
                        CVPixelBufferRef dst = NULL;
                        if (adaptor.pixelBufferPool &&
                            CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &dst) == kCVReturnSuccess &&
                            dst) {
                            // dst 缓冲打上与 writer 一致的色彩附件，
                            // 编码器不再猜（区间外帧同路径，颜色不变）
                            CVBufferSetAttachment(dst, kCVImageBufferColorPrimariesKey,
                                (__bridge CFStringRef)colorProps[AVVideoColorPrimariesKey],
                                kCVAttachmentMode_ShouldPropagate);
                            CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey,
                                (__bridge CFStringRef)colorProps[AVVideoTransferFunctionKey],
                                kCVAttachmentMode_ShouldPropagate);
                            CVBufferSetAttachment(dst, kCVImageBufferYCbCrMatrixKey,
                                (__bridge CFStringRef)colorProps[AVVideoYCbCrMatrixKey],
                                kCVAttachmentMode_ShouldPropagate);
                            CVBufferSetAttachment(dst, kCVImageBufferCGColorSpaceKey,
                                workingSpace, kCVAttachmentMode_ShouldPropagate);
                            [context render:result toCVPixelBuffer:dst
                                     bounds:renderRect colorSpace:workingSpace];
                            if (![adaptor appendPixelBuffer:dst withPresentationTime:pts]) {
                                failed = YES;
                            }
                            CVPixelBufferRelease(dst);
                        } else {
                            failed = YES;
                        }
                        if (progress && duration > 0)
                            progress(MIN(1.0, MAX(0.0, t / duration)));
                    }
                    CFRelease(sample);
                }
                progressed = YES;
            }
            if (!audioDone && audioInput.readyForMoreMediaData) {
                CMSampleBufferRef sample = [audioOutput copyNextSampleBuffer];
                if (!sample) {
                    audioDone = YES;
                    [audioInput markAsFinished];
                } else {
                    if (![audioInput appendSampleBuffer:sample]) failed = YES;
                    CFRelease(sample);
                }
                progressed = YES;
            }
        }
        if (failed) break;
        if (!progressed) usleep(5000);
    }

    CGColorSpaceRelease(workingSpace);

    if (job.cancelled) {
        [reader cancelReading];
        [writer cancelWriting];
        [[NSFileManager defaultManager] removeItemAtURL:job.outputURL error:nil];
        if (error) *error = WMError(@"已取消");
        return NO;
    }
    if (failed || reader.status == AVAssetReaderStatusFailed ||
        writer.status == AVAssetWriterStatusFailed) {
        [reader cancelReading];
        [writer cancelWriting];
        [[NSFileManager defaultManager] removeItemAtURL:job.outputURL error:nil];
        NSString *why = writer.error.localizedDescription
            ?: reader.error.localizedDescription ?: @"编码失败";
        if (error) *error = WMError(why);
        return NO;
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (writer.status != AVAssetWriterStatusCompleted) {
        [[NSFileManager defaultManager] removeItemAtURL:job.outputURL error:nil];
        if (error) *error = WMError(writer.error.localizedDescription ?: @"收尾失败");
        return NO;
    }

    // 校验成品：存在、非空、时长 ≥ 原片 90%（不信退出状态，防假成功）
    NSDictionary *outAttrs = [[NSFileManager defaultManager]
        attributesOfItemAtPath:job.outputURL.path error:nil];
    NSTimeInterval outDuration = [self durationOfVideo:job.outputURL];
    if ([outAttrs[NSFileSize] longLongValue] <= 0 || outDuration < duration * 0.9) {
        [[NSFileManager defaultManager] removeItemAtURL:job.outputURL error:nil];
        if (error) *error = WMError(@"成品校验不过（空文件或时长不足），已删除");
        return NO;
    }
    if (progress) progress(1.0);
    return YES;
}

@end

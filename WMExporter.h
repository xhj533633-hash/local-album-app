#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "WMTemplate.h"

// 一条导出任务。cancelled 可从任意线程置 YES，导出循环会停并删半成品。
@interface WMExportJob : NSObject
@property (nonatomic, strong) NSURL *inputURL;
// 相册直读时填解析好的 AVAsset（可能是 AVComposition 等非 URL 资产），
// 导出管线优先用它；inputURL 仅作文件大小估算的兜底。
@property (nonatomic, strong) AVAsset *inputAsset;
// 原片文件大小（字节），相册资产从 PHAssetResource 取；0 = 未知
@property (nonatomic) long long inputFileSize;
@property (nonatomic, strong) NSURL *outputURL;
// 图片条目：相册直读解析好的原图数据（文件图片走 inputURL）
@property (nonatomic, strong) NSData *inputImageData;
// 图片方向（CGImagePropertyOrientation 1–8）；0 = 用文件 EXIF
@property (nonatomic) NSInteger inputImageOrientation;
@property (nonatomic) BOOL cancelled; // atomic 语义靠 volatile 读写，单写多读
@end

// 导出管线：AVAssetReader/Writer 逐帧 Core Image 合成。
// 同步执行（阻塞当前线程），调用方放后台队列逐条跑；
// progress 在导出线程回调，调用方自行切主线程刷 UI。
@interface WMExporter : NSObject

// 质感色调滤镜链（CIFilter 数组，顺序即应用顺序），导出与编辑预览共用
// 同一公式，保证所见即所得。strength 0 返回空数组（完全直通）。
// 映射（s=强度 0–1）：exposureEV=-0.5s，brightness=-0.12s，
// contrast=1+0.30s，saturation=1+0.24s，红增益 1+0.06s/蓝增益 1-0.06s（微暖）。
// s=0.5 时约等于旧版压暗：EV-0.25、亮度-0.06、对比1.15、饱和1.12。
+ (NSArray *)toneFiltersForStrength:(CGFloat)strength;

// 视频色彩信息（与导出同一套逻辑，供编辑预览对齐）：colorProps 为
// AVVideoColorProperties 字典（primaries/transfer/matrix，HDR 已映射
// 709 SDR），workingSpace 为合成工作色彩空间，调用方负责释放。

+ (void)videoColorInfoForTrack:(AVAssetTrack *)track
                    colorProps:(NSDictionary **)colorProps
                  workingSpace:(CGColorSpaceRef *)workingSpace;

// 成品目录 Documents/Output（不存在自动建）
+ (NSString *)outputDirectory;
// 导入副本目录 Documents/Imported（Documents/Inbox 是系统专用，不能写）
+ (NSString *)inboxDirectory;

// 导出一条。成功返回 YES；失败返回 NO 并填 error（中文原因）。
// 校验：成品存在、非空、时长 ≥ 原片 90%，否则算失败并删成品。
+ (BOOL)exportJob:(WMExportJob *)job
         template:(WMTemplate *)template
    watermarkImage:(id)watermarkCIImage // CIImage，避免头文件引 CoreImage
         progress:(void (^)(double fraction))progress
            error:(NSError **)error;

// 保存视频到相册（同步等待结果）。失败填 error。
+ (BOOL)saveVideoToPhotos:(NSURL *)url error:(NSError **)error;

// 导出一张图片：单帧合成（混合构造与视频一致），统一高质量 JPEG
// 写到 job.outputURL，保持原分辨率与显示方向。同步执行，失败填 error。
+ (BOOL)exportImageJob:(WMExportJob *)job
              template:(WMTemplate *)template
        watermarkImage:(id)watermarkCIImage
              progress:(void (^)(double fraction))progress
                 error:(NSError **)error;

// 保存图片到相册（同步等待结果）。失败填 error。
+ (BOOL)saveImageToPhotos:(NSURL *)url error:(NSError **)error;

// 相册图片 localIdentifier → 原图数据（同步等待，调用方放后台队列）。
// networkAccessAllowed=YES，iCloud 原图会先下载，downloadProgress 回报 0–1。
// orientationOut 回填 CGImagePropertyOrientation（1–8）。失败返回 nil 填 error。
// Live Photo 只取静态图数据。
+ (NSData *)resolveImageDataForAssetIdentifier:(NSString *)identifier
                              downloadProgress:(void (^)(double fraction))downloadProgress
                                   orientation:(NSInteger *)orientationOut
                                         error:(NSError **)error;

// 视频时长（秒），读不到返回 0
+ (NSTimeInterval)durationOfVideo:(NSURL *)url;

// 相册资产 localIdentifier → AVAsset（同步等待，调用方放后台队列）。
// networkAccessAllowed=YES，iCloud 视频会先下载，downloadProgress 回报 0–1。
// 失败返回 nil 并填 error（中文原因）。
+ (AVAsset *)resolveAVAssetForAssetIdentifier:(NSString *)identifier
                             downloadProgress:(void (^)(double fraction))downloadProgress
                                        error:(NSError **)error;

// 相册资产原片文件大小（字节），取不到返回 0
+ (long long)fileSizeForAssetIdentifier:(NSString *)identifier;

@end

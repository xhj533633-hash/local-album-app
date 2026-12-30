#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

// 混合模式
typedef NS_ENUM(NSInteger, WMBlendMode) {
    WMBlendModeOverlay = 0,   // 叠加（默认，用户明确要的）
    WMBlendModeNormal = 1,    // 普通
    WMBlendModeMultiply = 2,  // 正片叠底
};

// 时间段模式
typedef NS_ENUM(NSInteger, WMTimeMode) {
    WMTimeModeRatio = 0,    // 按比例（默认 66.7%–100%）
    WMTimeModeSeconds = 1,  // 按秒数，结束 0 = 到结尾
    WMTimeModeLast = 2,     // 最后 N 秒
};

// 导出编码
typedef NS_ENUM(NSInteger, WMCodec) {
    WMCodecHEVC = 0,  // 默认，体积更小
    WMCodecH264 = 1,
};

// 体积模式
typedef NS_ENUM(NSInteger, WMSizeMode) {
    WMSizeModeCap80 = 0,     // 约等于原片：码率封顶原片 80%
    WMSizeModeOriginal = 1,  // 原片码率
    WMSizeModeHigh = 2,      // 高质量
};

// 保存位置
typedef NS_ENUM(NSInteger, WMSaveTarget) {
    WMSaveTargetPhotos = 0,  // 相册（默认；存入后删沙盒成品，不两边都留）
    WMSaveTargetFiles = 1,   // 只留文件（Documents/Output，「文件」App 可见）
};

// 水印模板：位置/大小/不透明度/混合/时间段 + 导出设置。
// 位置与宽度一律存比例（相对画面宽/高），一套模板适配混合分辨率。
// 持久化到 NSUserDefaults，水印图本体存 Documents/watermark.png。
@interface WMTemplate : NSObject <NSCopying>

@property (nonatomic) CGFloat xRatio;       // 水印左上角 x / 画面宽，默认 0.72
@property (nonatomic) CGFloat yRatio;       // 水印左上角 y / 画面高，默认 0.85
@property (nonatomic) CGFloat widthRatio;   // 水印宽 / 画面宽，默认 0.25（0.05–0.80）
@property (nonatomic) CGFloat opacity;      // 0.10–1.00，默认 1.00
@property (nonatomic) CGFloat toneStrength; // 质感强度 0–1，默认 0=原色（压暗+对比+饱和）
@property (nonatomic) WMBlendMode blendMode;
@property (nonatomic) WMTimeMode timeMode;
@property (nonatomic) CGFloat startRatio;   // 默认 0.667
@property (nonatomic) CGFloat endRatio;     // 默认 1.000
@property (nonatomic) CGFloat startSec;     // 默认 0
@property (nonatomic) CGFloat endSec;       // 默认 0 = 到结尾
@property (nonatomic) CGFloat lastSec;      // 默认 5
@property (nonatomic) WMCodec codec;
@property (nonatomic) WMSizeMode sizeMode;
@property (nonatomic) WMSaveTarget saveTarget;
@property (nonatomic, copy) NSString *watermarkName; // 水印图文件名（展示用）

// 从 NSUserDefaults 恢复（无记录时全默认）
+ (instancetype)loadTemplate;
// 保存到 NSUserDefaults
- (void)save;

// 水印图持久化路径 Documents/watermark.png；不存在返回 nil
+ (NSString *)watermarkImagePath;
+ (BOOL)hasWatermarkImage;

// 给定视频时长，算水印出现区间 [start, end]（秒），已夹紧到 [0, duration]
- (void)rangeForDuration:(NSTimeInterval)duration
                   start:(NSTimeInterval *)startOut
                     end:(NSTimeInterval *)endOut;
- (BOOL)isTimeInRange:(NSTimeInterval)time duration:(NSTimeInterval)duration;

// 摘要文案，如「叠加 · 右下 · 宽 25% · 最后 1/3」
- (NSString *)summaryText;
- (NSString *)blendName;
- (NSString *)timeSummaryText;
- (NSString *)positionName;

@end

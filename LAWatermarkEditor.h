#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "WMTemplate.h"

// 编辑页（modal）：拖水印摆位/拉角改大小、混合模式、大小/不透明度、
// 时间段三模式 + 可拖双端点时间条。点「完成」保存模板并回调；
// 点 ✕ 丢弃本次修改（内部操作的是模板副本）。
@interface LAWatermarkEditor : UIViewController

- (instancetype)initWithTemplate:(WMTemplate *)template
                        videoURL:(NSURL *)videoURL
                          onDone:(void (^)(WMTemplate *saved, BOOL saveCopy))onDone;
// 图片预览（静态图；时间段控件置灰标注不适用，模板值保留给视频用）
- (instancetype)initWithTemplate:(WMTemplate *)template
                    previewImage:(UIImage *)previewImage
                          onDone:(void (^)(WMTemplate *saved, BOOL saveCopy))onDone;
// 相册直读：传解析好的 AVAsset 预览（不拷贝原片）
- (instancetype)initWithTemplate:(WMTemplate *)template
                      videoAsset:(AVAsset *)videoAsset
                          onDone:(void (^)(WMTemplate *saved, BOOL saveCopy))onDone;

@end

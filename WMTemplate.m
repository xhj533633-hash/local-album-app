#import "WMTemplate.h"

static NSString *const kPrefix = @"bw_";

@implementation WMTemplate

- (instancetype)init {
    if ((self = [super init])) {
        _xRatio = 0.72;
        _yRatio = 0.85;
        _widthRatio = 0.25;
        _opacity = 1.00;
        _toneStrength = 0;
        _blendMode = WMBlendModeOverlay;
        _timeMode = WMTimeModeRatio;
        _startRatio = 0.667;
        _endRatio = 1.000;
        _startSec = 0;
        _endSec = 0;
        _lastSec = 5;
        _codec = WMCodecHEVC;
        _sizeMode = WMSizeModeOriginal;
        _saveTarget = WMSaveTargetPhotos;
        _watermarkName = @"watermark.png";
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    WMTemplate *c = [[WMTemplate allocWithZone:zone] init];
    c.xRatio = self.xRatio;
    c.yRatio = self.yRatio;
    c.widthRatio = self.widthRatio;
    c.opacity = self.opacity;
    c.toneStrength = self.toneStrength;
    c.blendMode = self.blendMode;
    c.timeMode = self.timeMode;
    c.startRatio = self.startRatio;
    c.endRatio = self.endRatio;
    c.startSec = self.startSec;
    c.endSec = self.endSec;
    c.lastSec = self.lastSec;
    c.codec = self.codec;
    c.sizeMode = self.sizeMode;
    c.saveTarget = self.saveTarget;
    c.watermarkName = self.watermarkName;
    return c;
}

+ (instancetype)loadTemplate {
    WMTemplate *t = [[WMTemplate alloc] init];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (![d boolForKey:[kPrefix stringByAppendingString:@"saved"]]) return t;
    t.xRatio = [d doubleForKey:[kPrefix stringByAppendingString:@"xRatio"]];
    t.yRatio = [d doubleForKey:[kPrefix stringByAppendingString:@"yRatio"]];
    t.widthRatio = [d doubleForKey:[kPrefix stringByAppendingString:@"widthRatio"]];
    t.opacity = [d doubleForKey:[kPrefix stringByAppendingString:@"opacity"]];
    t.toneStrength = [d doubleForKey:[kPrefix stringByAppendingString:@"toneStrength"]]; // 旧模板无此键读到 0
    t.blendMode = [d integerForKey:[kPrefix stringByAppendingString:@"blendMode"]];
    t.timeMode = [d integerForKey:[kPrefix stringByAppendingString:@"timeMode"]];
    t.startRatio = [d doubleForKey:[kPrefix stringByAppendingString:@"startRatio"]];
    t.endRatio = [d doubleForKey:[kPrefix stringByAppendingString:@"endRatio"]];
    t.startSec = [d doubleForKey:[kPrefix stringByAppendingString:@"startSec"]];
    t.endSec = [d doubleForKey:[kPrefix stringByAppendingString:@"endSec"]];
    t.lastSec = [d doubleForKey:[kPrefix stringByAppendingString:@"lastSec"]];
    t.codec = [d integerForKey:[kPrefix stringByAppendingString:@"codec"]];
    t.sizeMode = [d integerForKey:[kPrefix stringByAppendingString:@"sizeMode"]];
    t.saveTarget = [d integerForKey:[kPrefix stringByAppendingString:@"saveTarget"]];
    // v1.3 一次性迁移：用户明确要求导出后直接放相册，
    // 旧模板的 saveTarget 强制改相册；之后用户在设置里改回文件会被尊重
    // （save 时置迁移标记）。
    if (![d boolForKey:[kPrefix stringByAppendingString:@"saveTargetMigratedV13"]]) {
        t.saveTarget = WMSaveTargetPhotos;
        [d setInteger:WMSaveTargetPhotos
               forKey:[kPrefix stringByAppendingString:@"saveTarget"]];
        [d setBool:YES
            forKey:[kPrefix stringByAppendingString:@"saveTargetMigratedV13"]];
    }
    // v1.6 一次性迁移：体积默认改原片码率；之后用户改回会被尊重
    if (![d boolForKey:[kPrefix stringByAppendingString:@"sizeModeMigratedV16"]]) {
        t.sizeMode = WMSizeModeOriginal;
        [d setInteger:t.sizeMode
               forKey:[kPrefix stringByAppendingString:@"sizeMode"]];
        [d setBool:YES
            forKey:[kPrefix stringByAppendingString:@"sizeModeMigratedV16"]];
    }
    NSString *name = [d stringForKey:[kPrefix stringByAppendingString:@"watermarkName"]];
    if (name.length) t.watermarkName = name;
    // 夹紧，防止旧数据/异常值把界面带偏
    t.widthRatio = MIN(0.80, MAX(0.05, t.widthRatio));
    t.opacity = MIN(1.00, MAX(0.10, t.opacity));
    t.toneStrength = MIN(1.0, MAX(0.0, t.toneStrength));
    t.xRatio = MIN(1.0, MAX(0.0, t.xRatio));
    t.yRatio = MIN(1.0, MAX(0.0, t.yRatio));
    t.startRatio = MIN(1.0, MAX(0.0, t.startRatio));
    t.endRatio = MIN(1.0, MAX(t.startRatio, t.endRatio));
    if (t.lastSec <= 0) t.lastSec = 5;
    return t;
}

- (void)save {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:YES forKey:[kPrefix stringByAppendingString:@"saved"]];
    [d setDouble:self.xRatio forKey:[kPrefix stringByAppendingString:@"xRatio"]];
    [d setDouble:self.yRatio forKey:[kPrefix stringByAppendingString:@"yRatio"]];
    [d setDouble:self.widthRatio forKey:[kPrefix stringByAppendingString:@"widthRatio"]];
    [d setDouble:self.opacity forKey:[kPrefix stringByAppendingString:@"opacity"]];
    [d setDouble:self.toneStrength forKey:[kPrefix stringByAppendingString:@"toneStrength"]];
    [d setInteger:self.blendMode forKey:[kPrefix stringByAppendingString:@"blendMode"]];
    [d setInteger:self.timeMode forKey:[kPrefix stringByAppendingString:@"timeMode"]];
    [d setDouble:self.startRatio forKey:[kPrefix stringByAppendingString:@"startRatio"]];
    [d setDouble:self.endRatio forKey:[kPrefix stringByAppendingString:@"endRatio"]];
    [d setDouble:self.startSec forKey:[kPrefix stringByAppendingString:@"startSec"]];
    [d setDouble:self.endSec forKey:[kPrefix stringByAppendingString:@"endSec"]];
    [d setDouble:self.lastSec forKey:[kPrefix stringByAppendingString:@"lastSec"]];
    [d setInteger:self.codec forKey:[kPrefix stringByAppendingString:@"codec"]];
    [d setInteger:self.sizeMode forKey:[kPrefix stringByAppendingString:@"sizeMode"]];
    [d setInteger:self.saveTarget forKey:[kPrefix stringByAppendingString:@"saveTarget"]];
    [d setBool:YES forKey:[kPrefix stringByAppendingString:@"saveTargetMigratedV13"]];
    [d setBool:YES forKey:[kPrefix stringByAppendingString:@"sizeModeMigratedV16"]];
    [d setObject:self.watermarkName ?: @"watermark.png"
          forKey:[kPrefix stringByAppendingString:@"watermarkName"]];
}

+ (NSString *)watermarkImagePath {
    // v5.05 in LocalAlbum: Application Support, not Documents
    // (Documents is two-way sync-scanned as media).
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"watermark.png"];
}

+ (BOOL)hasWatermarkImage {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self watermarkImagePath]];
}

- (void)rangeForDuration:(NSTimeInterval)duration
                   start:(NSTimeInterval *)startOut
                     end:(NSTimeInterval *)endOut {
    NSTimeInterval s = 0, e = duration;
    switch (self.timeMode) {
        case WMTimeModeSeconds:
            s = self.startSec;
            e = (self.endSec <= 0 || self.endSec > duration) ? duration : self.endSec;
            break;
        case WMTimeModeLast:
            s = MAX(0, duration - self.lastSec);
            e = duration;
            break;
        case WMTimeModeRatio:
        default:
            s = duration * self.startRatio;
            e = duration * self.endRatio;
            break;
    }
    s = MIN(duration, MAX(0, s));
    e = MIN(duration, MAX(s, e));
    if (startOut) *startOut = s;
    if (endOut) *endOut = e;
}

- (BOOL)isTimeInRange:(NSTimeInterval)time duration:(NSTimeInterval)duration {
    NSTimeInterval s, e;
    [self rangeForDuration:duration start:&s end:&e];
    return time >= s && time <= e;
}

- (NSString *)blendName {
    switch (self.blendMode) {
        case WMBlendModeNormal: return @"普通";
        case WMBlendModeMultiply: return @"正片叠底";
        case WMBlendModeOverlay:
        default: return @"叠加";
    }
}

- (NSString *)positionName {
    // 按水印中心所在区域粗判，和预设位置对应
    CGFloat cx = self.xRatio + self.widthRatio / 2.0;
    CGFloat cy = self.yRatio + 0.05;
    if (cx > 0.38 && cx < 0.62 && cy > 0.35 && cy < 0.65) return @"居中";
    NSString *v = (cy < 0.5) ? @"上" : @"下";
    NSString *h = (cx < 0.5) ? @"左" : @"右";
    return [h stringByAppendingString:v];
}

- (NSString *)timeSummaryText {
    switch (self.timeMode) {
        case WMTimeModeSeconds:
            if (self.endSec <= 0)
                return [NSString stringWithFormat:@"%.1f 秒起", self.startSec];
            return [NSString stringWithFormat:@"%.1f–%.1f 秒", self.startSec, self.endSec];
        case WMTimeModeLast:
            return [NSString stringWithFormat:@"最后 %.0f 秒", self.lastSec];
        case WMTimeModeRatio:
        default:
            if (fabs(self.startRatio - 0.667) < 0.01 && fabs(self.endRatio - 1.0) < 0.001)
                return @"最后 1/3";
            if (self.startRatio < 0.001 && fabs(self.endRatio - 1.0) < 0.001)
                return @"全程";
            return [NSString stringWithFormat:@"%.1f%%–%.1f%%",
                    self.startRatio * 100, self.endRatio * 100];
    }
}

- (NSString *)summaryText {
    NSString *base = [NSString stringWithFormat:@"%@ · %@ · 宽 %.0f%% · %@",
            [self blendName], [self positionName],
            self.widthRatio * 100, [self timeSummaryText]];
    if (self.toneStrength > 0.001)
        base = [base stringByAppendingFormat:@" · 质感 %.0f%%",
                self.toneStrength * 100];
    return base;
}

@end

#import "LAAppSettings.h"
#import "LAStore.h"

NSString * const LAAppSettingsDidChangeNotification = @"LAAppSettingsDidChange";

@interface LAAppSettings ()
@property (nonatomic, strong) NSUserDefaults *defaults;
// v5.38: thumb-video spec dicts cached in memory; the grid
// asks for a spec per visible cell per scroll pass, and
// each ask used to re-read both dicts from defaults.
@property (nonatomic, strong, nullable) NSDictionary *cachedThumbOverrides;
@end

@implementation LAAppSettings

+ (instancetype)sharedSettings {
    static LAAppSettings *settings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ settings = [[LAAppSettings alloc] init]; });
    return settings;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // Same suite the extension can read: the resolved App Group.
        // LAStore resolves the (possibly rewritten) group id; reuse it
        // so both processes land on the same defaults domain.
        NSString *gid = [LAStore sharedStore].resolvedGroupID;
        NSUserDefaults *suite = gid.length
            ? [[NSUserDefaults alloc] initWithSuiteName:gid] : nil;
        _defaults = suite ?: [NSUserDefaults standardUserDefaults];
        // Migrate pre-1.6 keys (la_columns / la_sort lived in the
        // standard defaults) so the user's grid survives the upgrade.
        NSUserDefaults *std = [NSUserDefaults standardUserDefaults];
        if (![_defaults objectForKey:@"la_columns"] &&
            [std objectForKey:@"la_columns"]) {
            [_defaults setInteger:[std integerForKey:@"la_columns"]
                           forKey:@"la_columns"];
        }
        if (![_defaults objectForKey:@"la_sort"] &&
            [std stringForKey:@"la_sort"]) {
            [_defaults setObject:[std stringForKey:@"la_sort"] forKey:@"la_sort"];
        }
        // v4.49: browse order takes over date direction. Seed it
        // once from the legacy global sort so an existing
        // newest-at-top user (dateDesc) stays that way; everyone
        // else keeps the current newest-at-bottom default.
        if (![_defaults objectForKey:@"la_browse_order"]) {
            [_defaults setInteger:
                [[_defaults stringForKey:@"la_sort"]
                    isEqualToString:@"dateDesc"] ? 1 : 0
                           forKey:@"la_browse_order"];
        }
        // v5.41: thumb video back to ONE global spec (user
        // call). One-time migration: global format = 540P for
        // all three libraries, per-library specs dropped,
        // per-item overrides cleared so nothing stays at
        // 720P/原画. Preview files clear once on LAPreviewCache
        // first use (flag below; extension-safe). Runs once --
        // a later Settings change is never forced back.
        if (![_defaults boolForKey:
                @"la_thumb_video_global_v541_migrated"]) {
            [_defaults setInteger:1
                           forKey:@"la_thumb_video_format"];
            [_defaults removeObjectForKey:
                @"la_thumb_video_library_specs"];
            [_defaults removeObjectForKey:
                @"la_thumb_video_overrides"];
            [_defaults setBool:YES forKey:
                @"la_thumb_video_global_v541_cache_clear"];
            [_defaults setBool:YES forKey:
                @"la_thumb_video_global_v541_migrated"];
        }
    }
    return self;
}

- (void)changed {
    self.cachedThumbOverrides = nil;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:LAAppSettingsDidChangeNotification object:self];
}

- (BOOL)boolForKey:(NSString *)key default:(BOOL)def {
    id v = [self.defaults objectForKey:key];
    return v ? [v boolValue] : def;
}
- (void)setBool:(BOOL)value forKey:(NSString *)key {
    [self.defaults setBool:value forKey:key];
    [self changed];
}
- (NSInteger)intForKey:(NSString *)key default:(NSInteger)def {
    id v = [self.defaults objectForKey:key];
    return v ? [v integerValue] : def;
}
- (void)setInt:(NSInteger)value forKey:(NSString *)key {
    [self.defaults setInteger:value forKey:key];
    [self changed];
}

#pragma mark 缩略图

- (NSInteger)columns {
    NSInteger c = [self intForKey:@"la_columns" default:4];
    return MAX(1, MIN(8, c));
}
- (void)setColumns:(NSInteger)columns {
    NSInteger c = MAX(1, MIN(8, columns));
    [self.defaults setInteger:c forKey:@"la_columns"];
    // Keep 缩略图尺寸档位 in sync when the column count matches a
    //档位 exactly; otherwise it becomes 自定义 (pinch/menu changes).
    NSInteger size = -1;
    switch (c) {
        case 1: size = 1; break; // 完整宽度
        case 2: size = 2; break; // 一半宽度
        case 3: size = 3; break; // 超大
        case 4: size = 4; break; // 大
        case 5: size = 5; break; // 中
        case 6: size = 6; break; // 小
        case 8: size = 7; break; // 超小
        default: size = -1; break;
    }
    [self.defaults setInteger:size forKey:@"la_thumb_size"];
    [self changed];
}
- (NSInteger)layoutStyle { return [self intForKey:@"la_layout_style" default:0]; }
- (void)setLayoutStyle:(NSInteger)v { [self setInt:MAX(0, MIN(3, v)) forKey:@"la_layout_style"]; }
- (NSInteger)thumbSize {
    id v = [self.defaults objectForKey:@"la_thumb_size"];
    if (v) return [v integerValue];
    // Unset: derive from the stored column count (大 = 4 default).
    switch (self.columns) {
        case 1: return 1; case 2: return 2; case 3: return 3;
        case 5: return 5; case 6: return 6; case 8: return 7;
        case 4: return 4; default: return -1;
    }
}
- (void)setThumbSize:(NSInteger)v {
    [self.defaults setInteger:v forKey:@"la_thumb_size"];
    //档位 drives column count (settings centre and 查看选项 share
    // this): 完整1 一半2 超大3 大4 中5 小6 超小8; 适应屏幕 fits
    // ~110pt-wide thumbnails to the screen; 自定义 leaves columns.
    NSInteger cols = 0;
    switch (v) {
        case 0: cols = MAX(2, MIN(6, (NSInteger)llround(
                    [UIScreen mainScreen].bounds.size.width / 110.0))); break;
        case 1: cols = 1; break;
        case 2: cols = 2; break;
        case 3: cols = 3; break;
        case 4: cols = 4; break;
        case 5: cols = 5; break;
        case 6: cols = 6; break;
        case 7: cols = 8; break;
        default: break;
    }
    if (cols) [self.defaults setInteger:cols forKey:@"la_columns"];
    [self changed];
}
- (BOOL)squareView { return [self boolForKey:@"la_square_view" default:NO]; }
- (void)setSquareView:(BOOL)v { [self setBool:v forKey:@"la_square_view"]; }
// v3.08 横屏图占两列: whole feature hangs off this one switch;
// deleting the switch row + this property + the span branches in
// LANaturalGridLayout removes it cleanly.
- (BOOL)landscapeSpan2 { return [self boolForKey:@"la_landscape_span2" default:YES]; }
- (void)setLandscapeSpan2:(BOOL)v { [self setBool:v forKey:@"la_landscape_span2"]; }
// v3.10 缩略图自动播放: whole feature hangs off this switch.
- (BOOL)thumbAutoPlay { return [self boolForKey:@"la_thumb_autoplay" default:YES]; }
- (void)setThumbAutoPlay:(BOOL)v { [self setBool:v forKey:@"la_thumb_autoplay"]; }
// v3.16: Live split from video; la_thumb_autoplay stays the video switch.
- (BOOL)liveThumbAutoPlay { return [self boolForKey:@"la_live_thumb_autoplay" default:YES]; }
- (void)setLiveThumbAutoPlay:(BOOL)v { [self setBool:v forKey:@"la_live_thumb_autoplay"]; }
// v5.27 缩略视频格式: 0=720P 1=540P (v5.41 migration sets
// every existing install to 540P once) (faster to generate/decode) 2=360P (v5.33,
// fastest) 3=原画直通 (v5.35, passthrough remux,
// original resolution/bitrate/fps). LAPreviewCache
// reads this for its transcode spec + cache key; LASettings
// clears the preview cache when it flips.
- (NSInteger)thumbVideoFormat { return MAX(0, MIN(3, [self intForKey:@"la_thumb_video_format" default:0])); }
- (void)setThumbVideoFormat:(NSInteger)v { [self setInt:MAX(0, MIN(3, v)) forKey:@"la_thumb_video_format"]; }
// v5.28: free thumb-video spec. Defaults reproduce v5.27 exactly
// (20s front clip, auto bitrate), so upgrading keeps every
// existing preview cache file valid.
- (NSInteger)thumbVideoDuration {
    NSInteger v = [self intForKey:@"la_thumb_video_duration" default:20];
    return (v == 2 || v == 5 || v == 10 || v == 15 || v == 20) ? v : 20;
}
- (void)setThumbVideoDuration:(NSInteger)v {
    if (v != 2 && v != 5 && v != 10 && v != 15 && v != 20) v = 20;
    [self setInt:v forKey:@"la_thumb_video_duration"];
}
- (double)thumbVideoBitrateMbps {
    id v = [self.defaults objectForKey:@"la_thumb_video_bitrate"];
    double b = v ? [v doubleValue] : 0;
    return b <= 0 ? 0 : MAX(0.5, MIN(3.0, b));
}
- (void)setThumbVideoBitrateMbps:(double)v {
    double b = v <= 0 ? 0 : MAX(0.5, MIN(3.0, v));
    [self.defaults setDouble:b forKey:@"la_thumb_video_bitrate"];
    [self changed];
}
- (NSInteger)thumbVideoContentMode {
    return [self intForKey:@"la_thumb_video_mode" default:0] == 1 ? 1 : 0;
}
- (void)setThumbVideoContentMode:(NSInteger)v {
    [self setInt:(v == 1 ? 1 : 0) forKey:@"la_thumb_video_mode"];
}
- (NSInteger)thumbVideoSegments {
    return MAX(2, MIN(10,
        [self intForKey:@"la_thumb_video_segments" default:3]));
}
- (void)setThumbVideoSegments:(NSInteger)v {
    [self setInt:MAX(2, MIN(10, v)) forKey:@"la_thumb_video_segments"];
}
- (double)thumbVideoSegmentSeconds {
    id v = [self.defaults objectForKey:@"la_thumb_video_segment_seconds"];
    double s = v ? [v doubleValue] : 2;
    return (s == 1 || s == 2 || s == 3 || s == 5) ? s : 2;
}
- (void)setThumbVideoSegmentSeconds:(double)v {
    if (v != 1 && v != 2 && v != 3 && v != 5) v = 2;
    [self.defaults setDouble:v forKey:@"la_thumb_video_segment_seconds"];
    [self changed];
}
// Per-item overrides keyed by library-qualified identity, so a
// local uuid, a PhotoKit id and an external path can never
// collide. Stored as one dict in the shared defaults.
- (NSString *)thumbVideoItemKey:(NSDictionary *)item {
    NSString *iid = [item[@"id"] isKindOfClass:[NSString class]]
        ? item[@"id"] : @"";
    if ([item[@"phAssetID"] length])
        return [@"sys|" stringByAppendingString:item[@"phAssetID"]];
    if ([item[@"externalPath"] length])
        return [@"ext|" stringByAppendingString:item[@"externalPath"]];
    return [@"local|" stringByAppendingString:iid];
}
- (NSDictionary *)thumbVideoOverrides {
    if (!self.cachedThumbOverrides) {
        id v = [self.defaults objectForKey:@"la_thumb_video_overrides"];
        self.cachedThumbOverrides =
            [v isKindOfClass:[NSDictionary class]] ? v : @{};
    }
    return self.cachedThumbOverrides;
}
- (NSDictionary *)thumbVideoOverrideForItem:(NSDictionary *)item {
    if (!item) return nil;
    id o = [self thumbVideoOverrides][[self thumbVideoItemKey:item]];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}
- (void)setThumbVideoOverride:(NSDictionary *)spec
                      forItem:(NSDictionary *)item {
    if (!item) return;
    NSMutableDictionary *all = [[self thumbVideoOverrides] mutableCopy];
    NSString *key = [self thumbVideoItemKey:item];
    if (spec.count) all[key] = spec; else [all removeObjectForKey:key];
    [self.defaults setObject:[all copy]
                      forKey:@"la_thumb_video_overrides"];
    [self changed];
}
- (void)setThumbVideoOverride:(NSDictionary *)spec
                     forItems:(NSArray<NSDictionary *> *)items {
    if (!items.count) return;
    NSMutableDictionary *all = [[self thumbVideoOverrides] mutableCopy];
    for (NSDictionary *item in items) {
        NSString *key = [self thumbVideoItemKey:item];
        if (spec.count) all[key] = spec;
        else [all removeObjectForKey:key];
    }
    [self.defaults setObject:[all copy]
                      forKey:@"la_thumb_video_overrides"];
    [self changed];
}

// v5.41: one global spec for local/system/external alike;
// autoplay switches (thumbAutoPlay / liveThumbAutoPlay)
// control generation + playback again, as before v5.36.
- (NSDictionary *)thumbVideoGlobalSpec {
    return @{@"format": @(self.thumbVideoFormat),
             @"duration": @(self.thumbVideoDuration),
             @"bitrate": @(self.thumbVideoBitrateMbps),
             @"mode": @(self.thumbVideoContentMode),
             @"segments": @(self.thumbVideoSegments),
             @"segmentSeconds": @(self.thumbVideoSegmentSeconds),
             @"overridden": @NO};
}
- (BOOL)thumbVideoMigrationCacheClearPending {
    return [self.defaults boolForKey:
        @"la_thumb_video_global_v541_cache_clear"];
}
- (void)markThumbVideoMigrationCacheCleared {
    [self.defaults removeObjectForKey:
        @"la_thumb_video_global_v541_cache_clear"];
}
- (NSDictionary *)thumbVideoSpecForItem:(NSDictionary *)item {
    NSDictionary *o = [self thumbVideoOverrideForItem:item];
    NSDictionary *g = [self thumbVideoGlobalSpec];
    NSInteger format = o[@"format"]
        ? MAX(0, MIN(3, [o[@"format"] integerValue]))
        : [g[@"format"] integerValue];
    NSInteger duration = o[@"duration"] ? [o[@"duration"] integerValue]
                                        : [g[@"duration"] integerValue];
    if (duration != 2 && duration != 5 && duration != 10 &&
        duration != 15 && duration != 20)
        duration = 20;
    double bitrate = o[@"bitrate"] ? [o[@"bitrate"] doubleValue]
                                   : [g[@"bitrate"] doubleValue];
    bitrate = bitrate <= 0 ? 0 : MAX(0.5, MIN(3.0, bitrate));
    NSInteger mode = o[@"mode"] ? ([o[@"mode"] integerValue] == 1 ? 1 : 0)
                                : [g[@"mode"] integerValue];
    NSInteger segments = o[@"segments"] ? [o[@"segments"] integerValue]
                                        : [g[@"segments"] integerValue];
    segments = MAX(2, MIN(10, segments));
    double segSecs = o[@"segmentSeconds"]
        ? [o[@"segmentSeconds"] doubleValue]
        : [g[@"segmentSeconds"] doubleValue];
    if (segSecs != 1 && segSecs != 2 && segSecs != 3 && segSecs != 5)
        segSecs = 2;
    return @{@"format": @(format), @"duration": @(duration),
             @"bitrate": @(bitrate), @"mode": @(mode),
             @"segments": @(segments),
             @"segmentSeconds": @(segSecs),
             @"overridden": @(o != nil)};
}
- (NSInteger)thumbInfo { return [self intForKey:@"la_thumb_info" default:0]; }
- (void)setThumbInfo:(NSInteger)v { [self setInt:MAX(0, MIN(3, v)) forKey:@"la_thumb_info"]; }
- (NSString *)sortKey {
    NSString *v = [self.defaults stringForKey:@"la_sort"];
    // v4.49: dateAsc/dateDesc are now one 日期 criterion; the
    // direction lives in browseOrder.
    return (!v.length || [v isEqualToString:@"dateDesc"])
        ? @"dateAsc" : v;
}
- (void)setSortKey:(NSString *)sortKey {
    if (!sortKey.length || [sortKey isEqualToString:@"dateDesc"])
        sortKey = @"dateAsc";
    [self.defaults setObject:sortKey forKey:@"la_sort"];
    [self changed];
}
- (NSInteger)browseOrder {
    return [self intForKey:@"la_browse_order" default:0] == 1 ? 1 : 0;
}
- (void)setBrowseOrder:(NSInteger)v {
    [self setInt:(v == 1 ? 1 : 0) forKey:@"la_browse_order"];
}
// v3.25 per-album overrides: one dict in defaults,
// {scopeKey: {layoutStyle/squareView/thumbInfo/sortKey}}.
- (NSDictionary *)albumViewOverrides {
    id v = [self.defaults objectForKey:@"la_album_view_overrides"];
    return [v isKindOfClass:[NSDictionary class]] ? v : @{};
}
- (id)overrideValue:(NSString *)field forScopeKey:(NSString *)key {
    if (!key.length) return nil;
    id o = [self albumViewOverrides][key];
    return [o isKindOfClass:[NSDictionary class]] ? o[field] : nil;
}
- (void)setOverrideValue:(id)value field:(NSString *)field
             forScopeKey:(NSString *)key {
    if (!key.length) return;
    NSMutableDictionary *all = [[self albumViewOverrides] mutableCopy];
    NSMutableDictionary *o = [all[key] isKindOfClass:[NSDictionary class]]
        ? [all[key] mutableCopy] : [NSMutableDictionary dictionary];
    if (value) o[field] = value; else [o removeObjectForKey:field];
    if (o.count) all[key] = [o copy]; else [all removeObjectForKey:key];
    [self.defaults setObject:[all copy]
                      forKey:@"la_album_view_overrides"];
    [self changed];
}
// v4.39: pinch column count is per-album only. Unset albums
// follow the global default （设置·默认列数）; pinching writes an
// override for the current scope and never touches the global.
- (NSInteger)columnsForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"columns" forScopeKey:key];
    return v ? MAX(1, MIN(8, [v integerValue])) : self.columns;
}
- (void)setColumns:(NSInteger)v forScopeKey:(NSString *)key {
    [self setOverrideValue:@(MAX(1, MIN(8, v)))
                     field:@"columns" forScopeKey:key];
}
- (NSInteger)layoutStyleForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"layoutStyle" forScopeKey:key];
    return v ? MAX(0, MIN(3, [v integerValue])) : self.layoutStyle;
}
- (BOOL)squareViewForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"squareView" forScopeKey:key];
    return v ? [v boolValue] : self.squareView;
}
- (NSInteger)thumbInfoForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"thumbInfo" forScopeKey:key];
    return v ? MAX(0, MIN(3, [v integerValue])) : self.thumbInfo;
}
- (BOOL)badgeDurationForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"badgeDuration" forScopeKey:key];
    return v ? [v boolValue] : self.badgeDuration;
}
- (NSString *)sortKeyForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"sortKey" forScopeKey:key];
    return [v isKindOfClass:[NSString class]] && [v length]
        ? v : self.sortKey;
}
- (void)setLayoutStyle:(NSInteger)v forScopeKey:(NSString *)key {
    [self setOverrideValue:@(MAX(0, MIN(3, v)))
                     field:@"layoutStyle" forScopeKey:key];
}
- (void)setSquareView:(BOOL)v forScopeKey:(NSString *)key {
    [self setOverrideValue:@(v) field:@"squareView" forScopeKey:key];
}
- (void)setThumbInfo:(NSInteger)v forScopeKey:(NSString *)key {
    [self setOverrideValue:@(MAX(0, MIN(3, v)))
                     field:@"thumbInfo" forScopeKey:key];
}
// v3.89: an album never adjusted by hand defaults straight to
// the pre-slider 8/8. It must not inherit the global values the
// v3.82 settings page wrote (la_grid_spacing_value /
// la_thumb_corner_value, or the older tier keys) -- that made
// every album come up non-default after reinstall/upgrade until
// the user opened the sheet and tapped 恢复默认 per album.
// Hand-adjusted per-album overrides are kept as-is.
- (CGFloat)gridHorizontalSpacingValueForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"gridHorizontalSpacingValue"
                   forScopeKey:key];
    if (!v) v = [self overrideValue:@"gridSpacingValue"
                        forScopeKey:key]; // v4.47 legacy 单边距迁移
    return v ? MIN(24, MAX(0, [v doubleValue])) : 8;
}
- (CGFloat)gridVerticalSpacingValueForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"gridVerticalSpacingValue"
                   forScopeKey:key];
    if (!v) v = [self overrideValue:@"gridSpacingValue"
                        forScopeKey:key]; // v4.47 legacy 单边距迁移
    return v ? MIN(24, MAX(0, [v doubleValue])) : 8;
}
- (CGFloat)gridSpacingValueForScopeKey:(NSString *)key {
    return [self gridHorizontalSpacingValueForScopeKey:key];
}
// v4.50 左右边距 (screen side gaps): only an explicit per-album
// override counts. Albums never adjusted keep the pre-v4.50
// derived inset clamp(horizontal+4, 2, 16), so upgrading (and
// later horizontal-spacing changes) look exactly as before.
- (CGFloat)gridSideMarginValueForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"gridSideMarginValue"
                   forScopeKey:key];
    if (v) return MIN(24, MAX(0, [v doubleValue]));
    return MIN(16, MAX(2,
        [self gridHorizontalSpacingValueForScopeKey:key] + 4));
}
- (BOOL)hasGridSideMarginOverrideForScopeKey:(NSString *)key {
    return [self overrideValue:@"gridSideMarginValue"
                   forScopeKey:key] != nil;
}
- (CGFloat)thumbCornerValueForScopeKey:(NSString *)key {
    id v = [self overrideValue:@"thumbCornerValue" forScopeKey:key];
    return v ? MIN(32, MAX(0, [v doubleValue])) : 8;
}
- (void)setGridHorizontalSpacingValue:(CGFloat)horizontal
             verticalSpacingValue:(CGFloat)vertical
                 thumbCornerValue:(CGFloat)corner
                      forScopeKey:(NSString *)key {
    // Legacy entry: keep any explicit side-margin override.
    id side = [self overrideValue:@"gridSideMarginValue"
                      forScopeKey:key];
    [self setGridHorizontalSpacingValue:horizontal
                   verticalSpacingValue:vertical
                        sideMarginValue:side
                       thumbCornerValue:corner
                            forScopeKey:key];
}
- (void)setGridHorizontalSpacingValue:(CGFloat)horizontal
             verticalSpacingValue:(CGFloat)vertical
                  sideMarginValue:(NSNumber *)sideMargin
                 thumbCornerValue:(CGFloat)corner
                      forScopeKey:(NSString *)key {
    if (!key.length) return;
    NSMutableDictionary *all = [[self albumViewOverrides] mutableCopy];
    NSMutableDictionary *o = [all[key] isKindOfClass:[NSDictionary class]]
        ? [all[key] mutableCopy] : [NSMutableDictionary dictionary];
    o[@"gridHorizontalSpacingValue"] = @(MIN(24, MAX(0, horizontal)));
    o[@"gridVerticalSpacingValue"] = @(MIN(24, MAX(0, vertical)));
    // nil sideMargin = never adjusted / restore-default: store
    // nothing, the derived inset keeps applying.
    if (sideMargin)
        o[@"gridSideMarginValue"] =
            @(MIN(24, MAX(0, sideMargin.doubleValue)));
    else
        [o removeObjectForKey:@"gridSideMarginValue"];
    o[@"thumbCornerValue"] = @(MIN(32, MAX(0, corner)));
    [o removeObjectForKey:@"gridSpacingValue"]; // migrated
    all[key] = [o copy];
    [self.defaults setObject:[all copy]
                      forKey:@"la_album_view_overrides"];
    [self changed];
}
- (void)setGridSpacingValue:(CGFloat)spacing
           thumbCornerValue:(CGFloat)corner
                forScopeKey:(NSString *)key {
    [self setGridHorizontalSpacingValue:spacing
                   verticalSpacingValue:spacing
                       thumbCornerValue:corner
                            forScopeKey:key];
}
- (void)clearSpacingCornerOverrideForScopeKey:(NSString *)key {
    if (!key.length) return;
    NSMutableDictionary *all = [[self albumViewOverrides] mutableCopy];
    NSMutableDictionary *o = [all[key] isKindOfClass:[NSDictionary class]]
        ? [all[key] mutableCopy] : [NSMutableDictionary dictionary];
    [o removeObjectForKey:@"gridSpacingValue"];
    [o removeObjectForKey:@"gridHorizontalSpacingValue"];
    [o removeObjectForKey:@"gridVerticalSpacingValue"];
    [o removeObjectForKey:@"gridSideMarginValue"];
    [o removeObjectForKey:@"thumbCornerValue"];
    if (o.count) all[key] = [o copy]; else [all removeObjectForKey:key];
    [self.defaults setObject:[all copy]
                      forKey:@"la_album_view_overrides"];
    [self changed];
}
- (void)setBadgeDuration:(BOOL)v forScopeKey:(NSString *)key {
    [self setOverrideValue:@(v) field:@"badgeDuration" forScopeKey:key];
}
- (void)setSortKey:(NSString *)v forScopeKey:(NSString *)key {
    if (!v.length || [v isEqualToString:@"dateDesc"]) v = @"dateAsc";
    [self setOverrideValue:v field:@"sortKey" forScopeKey:key];
}
- (BOOL)hasViewOverrideForScopeKey:(NSString *)key {
    id o = key.length ? [self albumViewOverrides][key] : nil;
    return [o isKindOfClass:[NSDictionary class]] && [o count] > 0;
}
- (void)clearViewOverrideForScopeKey:(NSString *)key {
    if (!key.length) return;
    NSMutableDictionary *all = [[self albumViewOverrides] mutableCopy];
    [all removeObjectForKey:key];
    [self.defaults setObject:[all copy]
                      forKey:@"la_album_view_overrides"];
    [self changed];
}
- (NSInteger)gridSpacing { return [self intForKey:@"la_grid_spacing" default:1]; }
- (void)setGridSpacing:(NSInteger)v { [self setInt:v forKey:@"la_grid_spacing"]; }
- (BOOL)badgeFileSize { return [self boolForKey:@"la_badge_size" default:YES]; }
- (void)setBadgeFileSize:(BOOL)v { [self setBool:v forKey:@"la_badge_size"]; }
- (BOOL)badgeDuration { return [self boolForKey:@"la_badge_duration" default:YES]; }
- (void)setBadgeDuration:(BOOL)v { [self setBool:v forKey:@"la_badge_duration"]; }
- (BOOL)badgeFavorite { return [self boolForKey:@"la_badge_favorite" default:YES]; }
- (void)setBadgeFavorite:(BOOL)v { [self setBool:v forKey:@"la_badge_favorite"]; }

#pragma mark 查看器

- (NSInteger)filmstripSize { return [self intForKey:@"la_film_size" default:0]; }
- (void)setFilmstripSize:(NSInteger)v { [self setInt:v forKey:@"la_film_size"]; }
- (BOOL)swipeDownDismiss { return [self boolForKey:@"la_swipe_dismiss" default:YES]; }
- (void)setSwipeDownDismiss:(BOOL)v { [self setBool:v forKey:@"la_swipe_dismiss"]; }
- (BOOL)swipeDeleteNeedsConfirm { return [self boolForKey:@"la_swipe_delete_confirm" default:YES]; }
- (void)setSwipeDeleteNeedsConfirm:(BOOL)v { [self setBool:v forKey:@"la_swipe_delete_confirm"]; }
- (BOOL)swipePreDelete { return [self boolForKey:@"la_swipe_pre_delete" default:NO]; }
- (void)setSwipePreDelete:(BOOL)v { [self setBool:v forKey:@"la_swipe_pre_delete"]; }
- (NSString *)pendingDeleteKeySource:(NSString *)source itemID:(NSString *)itemID {
    return [NSString stringWithFormat:@"%@|%@", source.length ? source : @"local", itemID ?: @""];
}
- (NSSet<NSString *> *)pendingDeleteKeys {
    NSArray *a = [self.defaults arrayForKey:@"la_pending_delete_keys"];
    NSMutableSet *s = [NSMutableSet set];
    for (id v in a) if ([v isKindOfClass:[NSString class]]) [s addObject:v];
    return s;
}
- (void)savePendingDeleteKeys:(NSSet<NSString *> *)keys {
    [self.defaults setObject:[[keys allObjects] sortedArrayUsingSelector:@selector(compare:)]
                      forKey:@"la_pending_delete_keys"];
    [self changed];
}
- (BOOL)isPendingDeleteSource:(NSString *)source itemID:(NSString *)itemID {
    if (!itemID.length) return NO;
    return [[self pendingDeleteKeys] containsObject:
        [self pendingDeleteKeySource:source itemID:itemID]];
}
- (void)setPendingDelete:(BOOL)pending source:(NSString *)source itemID:(NSString *)itemID {
    if (!itemID.length) return;
    NSMutableSet *s = [[self pendingDeleteKeys] mutableCopy];
    NSString *k = [self pendingDeleteKeySource:source itemID:itemID];
    if (pending) [s addObject:k]; else [s removeObject:k];
    [self savePendingDeleteKeys:s];
}
- (void)clearPendingDeleteKeys:(NSSet<NSString *> *)keys {
    if (!keys.count) return;
    NSMutableSet *s = [[self pendingDeleteKeys] mutableCopy];
    [s minusSet:keys];
    [self savePendingDeleteKeys:s];
}
- (void)clearPendingDeleteSource:(NSString *)source itemIDs:(NSArray<NSString *> *)itemIDs {
    NSMutableSet *ks = [NSMutableSet set];
    for (NSString *i in itemIDs)
        [ks addObject:[self pendingDeleteKeySource:source itemID:i]];
    [self clearPendingDeleteKeys:ks];
}
- (BOOL)gridTitleBar { return [self boolForKey:@"la_grid_titlebar" default:YES]; }
- (void)setGridTitleBar:(BOOL)v { [self setBool:v forKey:@"la_grid_titlebar"]; }
- (NSInteger)thumbCorner { return [self intForKey:@"la_thumb_corner" default:1]; }
- (void)setThumbCorner:(NSInteger)v { [self setInt:v forKey:@"la_thumb_corner"]; }
- (BOOL)rememberScroll { return [self boolForKey:@"la_remember_scroll" default:NO]; }
- (void)setRememberScroll:(BOOL)v { [self setBool:v forKey:@"la_remember_scroll"]; }
- (BOOL)doubleTapExitSelect { return [self boolForKey:@"la_dt_exit_select" default:YES]; }
- (void)setDoubleTapExitSelect:(BOOL)v { [self setBool:v forKey:@"la_dt_exit_select"]; }
- (NSInteger)viewerBackground { return [self intForKey:@"la_viewer_bg" default:0]; }
- (void)setViewerBackground:(NSInteger)v { [self setInt:v forKey:@"la_viewer_bg"]; }
- (BOOL)viewerAmbientMask { return [self boolForKey:@"la_viewer_ambient_mask" default:NO]; }
- (void)setViewerAmbientMask:(BOOL)v { [self setBool:v forKey:@"la_viewer_ambient_mask"]; }
- (BOOL)longImageFitDisplayArea { return [self boolForKey:@"la_long_image_fit_display" default:NO]; }
- (void)setLongImageFitDisplayArea:(BOOL)v { [self setBool:v forKey:@"la_long_image_fit_display"]; }
- (BOOL)showFilmstrip { return [self boolForKey:@"la_show_filmstrip" default:YES]; }
- (void)setShowFilmstrip:(BOOL)v { [self setBool:v forKey:@"la_show_filmstrip"]; }
- (BOOL)pinchClose { return [self boolForKey:@"la_pinch_close" default:YES]; }
- (void)setPinchClose:(BOOL)v { [self setBool:v forKey:@"la_pinch_close"]; }
- (BOOL)autoPlayVideo { return [self boolForKey:@"la_autoplay_video" default:NO]; }
- (void)setAutoPlayVideo:(BOOL)v { [self setBool:v forKey:@"la_autoplay_video"]; }
- (BOOL)hideControlsPlaying { return [self boolForKey:@"la_hide_controls_playing" default:NO]; }
- (void)setHideControlsPlaying:(BOOL)v { [self setBool:v forKey:@"la_hide_controls_playing"]; }
- (BOOL)longPressDoubleSpeed { return [self boolForKey:@"la_longpress_2x" default:YES]; }
- (void)setLongPressDoubleSpeed:(BOOL)v { [self setBool:v forKey:@"la_longpress_2x"]; }
- (NSInteger)sidebarNameLines { return [self intForKey:@"la_side_name_lines" default:1]; }
- (void)setSidebarNameLines:(NSInteger)v { [self setInt:v forKey:@"la_side_name_lines"]; }
- (BOOL)hideStatusBar { return [self boolForKey:@"la_hide_statusbar" default:NO]; }
- (void)setHideStatusBar:(BOOL)v { [self setBool:v forKey:@"la_hide_statusbar"]; }
- (BOOL)use24Hour { return [self boolForKey:@"la_24hour" default:NO]; }
- (void)setUse24Hour:(BOOL)v { [self setBool:v forKey:@"la_24hour"]; }
- (BOOL)doubleTapZoom { return [self boolForKey:@"la_double_tap_zoom" default:YES]; }
- (void)setDoubleTapZoom:(BOOL)v { [self setBool:v forKey:@"la_double_tap_zoom"]; }
- (BOOL)doubleTapHideControls { return [self boolForKey:@"la_dt_hide_controls" default:YES]; }
- (void)setDoubleTapHideControls:(BOOL)v { [self setBool:v forKey:@"la_dt_hide_controls"]; }
- (BOOL)scrollArrows { return [self boolForKey:@"la_scroll_arrows" default:YES]; }
- (void)setScrollArrows:(BOOL)v { [self setBool:v forKey:@"la_scroll_arrows"]; }
- (BOOL)albumNamePill { return [self boolForKey:@"la_album_name_pill" default:NO]; }
- (void)setAlbumNamePill:(BOOL)v { [self setBool:v forKey:@"la_album_name_pill"]; }
- (BOOL)hideDotsOnScroll { return [self boolForKey:@"la_hide_dots_on_scroll" default:NO]; }
- (void)setHideDotsOnScroll:(BOOL)v { [self setBool:v forKey:@"la_hide_dots_on_scroll"]; }
// v4.55: invisible-zone auto-scroll trio. Defaults reproduce
// v4.51-v4.54 behaviour exactly (on, 60pt/s, record on).
- (BOOL)zoneAutoScroll { return [self boolForKey:@"la_zone_auto_scroll" default:YES]; }
- (void)setZoneAutoScroll:(BOOL)v { [self setBool:v forKey:@"la_zone_auto_scroll"]; }
- (double)zoneScrollSpeed {
    id v = [self.defaults objectForKey:@"la_zone_scroll_speed"];
    double s = v ? [v doubleValue] : 60;
    return MAX(10, MIN(600, s));
}
- (void)setZoneScrollSpeed:(double)v {
    [self.defaults setDouble:MAX(10, MIN(600, v))
                      forKey:@"la_zone_scroll_speed"];
    [self changed];
}
- (BOOL)zoneRecord { return [self boolForKey:@"la_zone_record" default:YES]; }
- (void)setZoneRecord:(BOOL)v { [self setBool:v forKey:@"la_zone_record"]; }
// v3.72 pill position: silent (no changed notification) so
// saving on drag-end never reloads the grid under the finger.
- (double)albumPillCenterX { id v=[self.defaults objectForKey:@"la_album_pill_cx"]; return v?[v doubleValue]:-1; }
- (void)setAlbumPillCenterX:(double)v { [self.defaults setDouble:v forKey:@"la_album_pill_cx"]; }
- (double)albumPillCenterY { id v=[self.defaults objectForKey:@"la_album_pill_cy"]; return v?[v doubleValue]:-1; }
- (void)setAlbumPillCenterY:(double)v { [self.defaults setDouble:v forKey:@"la_album_pill_cy"]; }
// v4.32 scroll-arrow position: silent like the pill, so saving
// on drag-end never reloads the grid under the finger.
- (double)scrollArrowCenterX { id v=[self.defaults objectForKey:@"la_scroll_arrow_cx"]; return v?[v doubleValue]:-1; }
- (void)setScrollArrowCenterX:(double)v { [self.defaults setDouble:v forKey:@"la_scroll_arrow_cx"]; }
- (double)scrollArrowCenterY { id v=[self.defaults objectForKey:@"la_scroll_arrow_cy"]; return v?[v doubleValue]:-1; }
- (void)setScrollArrowCenterY:(double)v { [self.defaults setDouble:v forKey:@"la_scroll_arrow_cy"]; }
- (NSInteger)videoFillDefault { return [self intForKey:@"la_media_fill_default" default:0]; }
- (void)setVideoFillDefault:(NSInteger)v { [self setInt:MAX(0,MIN(1,v)) forKey:@"la_media_fill_default"]; }
- (NSInteger)shortVideoPlacement { return [self intForKey:@"la_short_video_placement" default:0]; }
- (void)setShortVideoPlacement:(NSInteger)v { [self setInt:MAX(0,MIN(2,v)) forKey:@"la_short_video_placement"]; }
- (BOOL)defaultImmersive { return [self boolForKey:@"la_default_immersive" default:NO]; }
- (void)setDefaultImmersive:(BOOL)v { [self setBool:v forKey:@"la_default_immersive"]; }
- (BOOL)showAlbumBadge { return [self boolForKey:@"la_album_badge" default:YES]; }
- (void)setShowAlbumBadge:(BOOL)v { [self setBool:v forKey:@"la_album_badge"]; }
- (BOOL)showImageTopInfo { return [self boolForKey:@"la_image_top_info" default:YES]; }
- (void)setShowImageTopInfo:(BOOL)v { [self setBool:v forKey:@"la_image_top_info"]; }
- (BOOL)showVideoTopInfo { return [self boolForKey:@"la_video_top_info" default:YES]; }
- (void)setShowVideoTopInfo:(BOOL)v { [self setBool:v forKey:@"la_video_top_info"]; }
- (BOOL)showImmersiveBottomInfo { return [self boolForKey:@"la_immersive_bottom_info" default:YES]; }
- (void)setShowImmersiveBottomInfo:(BOOL)v { [self setBool:v forKey:@"la_immersive_bottom_info"]; }
- (NSInteger)playerControlStyle { return [self intForKey:@"la_player_style" default:0]; }
- (void)setPlayerControlStyle:(NSInteger)v { [self setInt:MAX(0,MIN(2,v)) forKey:@"la_player_style"]; }
- (BOOL)playerSwapControls { return [self boolForKey:@"la_player_swap" default:NO]; }
- (void)setPlayerSwapControls:(BOOL)v { [self setBool:v forKey:@"la_player_swap"]; }
- (BOOL)playerThumbSlider { return [self boolForKey:@"la_player_thumb" default:NO]; }
- (void)setPlayerThumbSlider:(BOOL)v { [self setBool:v forKey:@"la_player_thumb"]; }
- (BOOL)playerAlwaysShowTime { return [self boolForKey:@"la_player_time" default:YES]; }
- (void)setPlayerAlwaysShowTime:(BOOL)v { [self setBool:v forKey:@"la_player_time"]; }
- (NSInteger)playerSkipSeconds { return [self intForKey:@"la_player_skip" default:10]; }
- (void)setPlayerSkipSeconds:(NSInteger)v { [self setInt:v forKey:@"la_player_skip"]; }
- (double)playerRate { id v=[self.defaults objectForKey:@"la_player_rate"]; return v?[v doubleValue]:1.0; }
- (void)setPlayerRate:(double)v { [self.defaults setDouble:v forKey:@"la_player_rate"]; [self changed]; }
- (BOOL)playerLoop { return [self boolForKey:@"la_player_loop" default:NO]; }
- (void)setPlayerLoop:(BOOL)v { [self setBool:v forKey:@"la_player_loop"]; }

#pragma mark 侧边栏

- (BOOL)showLocalSection { return [self boolForKey:@"la_side_local" default:YES]; }
- (void)setShowLocalSection:(BOOL)v { [self setBool:v forKey:@"la_side_local"]; }
- (BOOL)showPrivateSection { return [self boolForKey:@"la_side_private" default:YES]; }
- (void)setShowPrivateSection:(BOOL)v { [self setBool:v forKey:@"la_side_private"]; }
- (BOOL)showFolders { return [self boolForKey:@"la_side_folders" default:YES]; }
- (void)setShowFolders:(BOOL)v { [self setBool:v forKey:@"la_side_folders"]; }

#pragma mark 一般

// 黑暗模式: 0 跟随系统 (default) 1 浅色 2 深色. Persisted in
// the App Group suite, so the share extension reads the same
// value; setInt posts the change notification and Root applies
// the style to the (single) window immediately — presented
// sheets/alerts inherit the window trait, no restart needed.
- (NSInteger)appearance { return [self intForKey:@"la_appearance" default:0]; }
- (void)setAppearance:(NSInteger)v {
    // Root observes the change notification and applies the style
    // to its window (sharedApplication is unavailable in the
    // share extension, which also compiles this file).
    [self setInt:MAX(0, MIN(2, v)) forKey:@"la_appearance"];
}
// v3.46: global glass material. 0 clear (default, the sidebar's
// pure-transparent look), 1 regular liquid glass. LAUI's factory
// reads this for every glass view/button and refreshes live ones
// on the change notification, so the switch applies app-wide
// with no restart. System UIMenu material is fixed by the OS.
- (NSInteger)glassStyle { return [self intForKey:@"la_glass_style" default:0]; }
- (void)setGlassStyle:(NSInteger)v { [self setInt:MAX(0, MIN(1, v)) forKey:@"la_glass_style"]; }
// v3.58: backdrop frost brightness, sidebar + menu unified.
// 0 bright (default, sidebar look: light material + white wash),
// 1 dark (adaptive material + black wash). LAUI refreshes live
// backdrops on the change notification.
- (NSInteger)frostBrightness { return [self intForKey:@"la_frost_brightness" default:0]; }
- (void)setFrostBrightness:(NSInteger)v { [self setInt:MAX(0, MIN(1, v)) forKey:@"la_frost_brightness"]; }
- (NSInteger)launchDestination { return [self intForKey:@"la_launch_dest" default:2]; }
- (void)setLaunchDestination:(NSInteger)v { [self setInt:v forKey:@"la_launch_dest"]; }
- (NSInteger)newAlbumPosition { return [self intForKey:@"la_new_album_pos" default:0]; }
- (void)setNewAlbumPosition:(NSInteger)v { [self setInt:v forKey:@"la_new_album_pos"]; }
- (BOOL)confirmDelete { return [self boolForKey:@"la_confirm_delete" default:YES]; }
- (void)setConfirmDelete:(BOOL)v { [self setBool:v forKey:@"la_confirm_delete"]; }
- (NSString *)lastAlbumID { return [self.defaults stringForKey:@"la_last_album"]; }
- (void)setLastAlbumID:(NSString *)albumID {
    if (albumID.length) [self.defaults setObject:albumID forKey:@"la_last_album"];
    else [self.defaults removeObjectForKey:@"la_last_album"];
    // No change notification: this is bookkeeping, not a preference
    // the UI needs to react to.
}

#pragma mark 资料库

- (BOOL)mediaInDocuments { return [self boolForKey:@"la_media_in_documents" default:NO]; }
- (void)setMediaInDocuments:(BOOL)v { [self setBool:v forKey:@"la_media_in_documents"]; }
- (BOOL)showTrash { return [self boolForKey:@"la_show_trash" default:YES]; }
- (void)setShowTrash:(BOOL)v { [self setBool:v forKey:@"la_show_trash"]; }

#pragma mark 安全

- (NSInteger)autoLock { return [self intForKey:@"la_auto_lock" default:0]; }
- (void)setAutoLock:(NSInteger)v { [self setInt:v forKey:@"la_auto_lock"]; }
- (BOOL)lockOnLeavePrivate { return [self boolForKey:@"la_lock_on_leave" default:NO]; }
- (void)setLockOnLeavePrivate:(BOOL)v { [self setBool:v forKey:@"la_lock_on_leave"]; }

#pragma mark Derived

- (CGFloat)gridHorizontalSpacingValue { return 8; }
- (void)setGridHorizontalSpacingValue:(CGFloat)v {
    [self.defaults setDouble:MIN(24,MAX(0,v))
                      forKey:@"la_grid_horizontal_spacing_value"];
    [self changed];
}
- (CGFloat)gridVerticalSpacingValue { return 8; }
- (void)setGridVerticalSpacingValue:(CGFloat)v {
    [self.defaults setDouble:MIN(24,MAX(0,v))
                      forKey:@"la_grid_vertical_spacing_value"];
    [self changed];
}
- (CGFloat)gridSpacingValue {
    // v3.89: legacy global keys are ignored (see above); the
    // only spacing that counts is the per-album override, else 8.
    return 8;
}
- (void)setGridSpacingValue:(CGFloat)v {
    [self.defaults setDouble:MIN(24,MAX(0,v)) forKey:@"la_grid_spacing_value"];
    [self changed];
}
- (CGFloat)thumbCornerValue {
    // v3.89: legacy global keys are ignored (see above); the
    // only corner that counts is the per-album override, else 8.
    return 8;
}
- (void)setThumbCornerValue:(CGFloat)v {
    [self.defaults setDouble:MIN(32,MAX(0,v)) forKey:@"la_thumb_corner_value"];
    [self changed];
}
- (CGFloat)gridSpacingPoints { return self.gridHorizontalSpacingValue; }
- (CGFloat)gridInsetPoints {
    return MIN(16,MAX(2,self.gridHorizontalSpacingValue+4));
}
- (CGFloat)filmstripItemSide {
    switch (self.filmstripSize) {
        case 1: return 56;
        case 2: return 72;
        default: return 44; // pre-1.6 filmstrip
    }
}
- (NSTimeInterval)autoLockInterval {
    switch (self.autoLock) {
        case 1: return 60;
        case 2: return 300;
        case 3: return -1;
        default: return 0; // immediate, pre-1.6 behaviour
    }
}
- (UIUserInterfaceStyle)preferredInterfaceStyle {
    switch (self.appearance) {
        case 1: return UIUserInterfaceStyleLight;
        case 2: return UIUserInterfaceStyleDark;
        default: return UIUserInterfaceStyleUnspecified; // 跟随系统
    }
}
- (void)applyAppearanceToWindow:(UIWindow *)window {
    if (!window) return;
    if (window.overrideUserInterfaceStyle !=
        self.preferredInterfaceStyle)
        window.overrideUserInterfaceStyle =
            self.preferredInterfaceStyle;
}
- (void)applyAppearanceToViewController:(UIViewController *)vc {
    if (!vc) return;
    if (vc.overrideUserInterfaceStyle !=
        self.preferredInterfaceStyle)
        vc.overrideUserInterfaceStyle = self.preferredInterfaceStyle;
}

@end

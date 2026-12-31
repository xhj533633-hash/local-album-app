#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Unified settings model (handoff doc 4.6). Every value is persisted
// in the App Group shared defaults suite (standard defaults when the
// group is unavailable) so the share extension reads the same values
// as the main app. Defaults reproduce the pre-1.6 behaviour exactly,
// so upgrading changes nothing until the user touches a switch.
extern NSString * const LAAppSettingsDidChangeNotification;

@interface LAAppSettings : NSObject
+ (instancetype)sharedSettings;

// 缩略图
@property (nonatomic, assign) NSInteger columns;        // 1..8, default 4 (大)
@property (nonatomic, assign) NSInteger layoutStyle;    // 0 网格 1 马赛克 2 自然 3 瀑布流
@property (nonatomic, assign) NSInteger thumbSize;      // 0适应 1完整 2一半 3超大 4大 5中 6小 7超小 -1自定义
@property (nonatomic, assign) BOOL squareView;          // 正方形裁切
@property (nonatomic, assign) BOOL landscapeSpan2;      // 横屏图占两列, default YES (v3.08)
@property (nonatomic, assign) BOOL thumbAutoPlay;       // 视频缩略图自动播放, default YES (v3.10, split v3.16)
@property (nonatomic, assign) BOOL liveThumbAutoPlay;   // Live 图缩略图自动播放, default YES (v3.16)
// v5.40: the six thumbVideo* globals below are seed defaults
// ONLY, for libraries never touched in the grid … menu. No UI
// writes them anymore (settings rows removed); specs live in
// per-library dicts + per-item overrides.
@property (nonatomic, assign) NSInteger thumbVideoFormat; // 0=720P 1=540P 2=360P 3=原画直通 (seed)
@property (nonatomic, assign) NSInteger thumbVideoDuration; // 前段时长 2/5/10/15/20秒, default 20
@property (nonatomic, assign) double thumbVideoBitrateMbps; // 码率 0.5..3.0 Mbps, 0=自动(旧公式封顶); 不超过原视频码率
@property (nonatomic, assign) NSInteger thumbVideoContentMode; // 0=前xx秒(default) 1=整段分镜
@property (nonatomic, assign) NSInteger thumbVideoSegments; // 分镜段数 2..10, default 3
@property (nonatomic, assign) double thumbVideoSegmentSeconds; // 每段秒数 1/2/3/5, default 2
// Effective spec for one item: per-item override merged over
// the library spec. Keys: format/duration/bitrate/mode/segments/
// segmentSeconds (NSNumber), overridden (BOOL).
- (NSDictionary *)thumbVideoSpecForItem:(NSDictionary *)item;
// v5.36: per-library thumb-video switch + spec (local/system/
// external), edited from the grid … menu. Generation is OFF by
// default per library until the user enables it there; spec
// fields seed from the globals above.
- (NSString *)thumbVideoLibraryKeyForItem:(NSDictionary *)item;
- (NSDictionary *)thumbVideoSpecForLibrary:(NSString *)library;
- (void)setThumbVideoSpec:(NSDictionary *)spec forLibrary:(NSString *)library;
- (nullable NSDictionary *)thumbVideoOverrideForItem:(NSDictionary *)item;
// nil clears the override (back to following the library).
- (void)setThumbVideoOverride:(nullable NSDictionary *)spec
                      forItem:(NSDictionary *)item;
// v5.35: batch variant -- one defaults write for all items.
- (void)setThumbVideoOverride:(nullable NSDictionary *)spec
                     forItems:(NSArray<NSDictionary *> *)items;
@property (nonatomic, assign) NSInteger thumbInfo;      // 0文件大小 1无 2日期 3文件名
@property (nonatomic, copy) NSString *sortKey;          // dateAsc(日期)/name/size; legacy dateDesc normalized to dateAsc
@property (nonatomic, assign) NSInteger browseOrder;    // v4.49 0 最新在底部(default) 1 最新在顶部; controls date direction only
@property (nonatomic, assign) NSInteger gridSpacing;    // legacy档位
@property (nonatomic, assign) CGFloat gridSpacingValue; // legacy 单边距 0..24pt
@property (nonatomic, assign) CGFloat gridHorizontalSpacingValue; // v4.47 左右距离 0..24pt
@property (nonatomic, assign) CGFloat gridVerticalSpacingValue; // v4.47 上下距离 0..24pt
@property (nonatomic, assign) CGFloat thumbCornerValue; // v3.82 无极 0..32pt
@property (nonatomic, assign) BOOL badgeFileSize;       // default YES
@property (nonatomic, assign) BOOL badgeDuration;       // default YES
@property (nonatomic, assign) BOOL badgeFavorite;       // default YES

// 查看器
@property (nonatomic, assign) NSInteger filmstripSize;  // 0 默认 1 大 2 超大
@property (nonatomic, assign) BOOL swipeDownDismiss;    // default YES
@property (nonatomic, assign) BOOL swipeDeleteNeedsConfirm; // default YES
@property (nonatomic, assign) BOOL swipePreDelete; // default NO (v4.67 上滑预删除)
@property (nonatomic, assign) BOOL gridTitleBar;        // default YES
@property (nonatomic, assign) NSInteger thumbCorner;    // 0无 1小 2大, default 1
@property (nonatomic, assign) BOOL rememberScroll;      // default NO
@property (nonatomic, assign) BOOL doubleTapExitSelect; // default YES
@property (nonatomic, assign) NSInteger viewerBackground; // 0白 1黑 2跟随, default 0
@property (nonatomic, assign) BOOL viewerAmbientMask; // default NO (v4.35 打开媒体编辑同款遮罩)
@property (nonatomic, assign) BOOL longImageFitDisplayArea; // default NO (v4.63 长图片适配显示区)
@property (nonatomic, assign) BOOL showFilmstrip;       // default YES
@property (nonatomic, assign) BOOL pinchClose;          // default YES
@property (nonatomic, assign) BOOL autoPlayVideo;       // default NO
@property (nonatomic, assign) BOOL hideControlsPlaying; // default NO
@property (nonatomic, assign) BOOL longPressDoubleSpeed;// default YES
@property (nonatomic, assign) NSInteger sidebarNameLines;// 1/2, default 1
@property (nonatomic, assign) BOOL use24Hour;           // default NO
@property (nonatomic, assign) BOOL doubleTapZoom;       // default YES
@property (nonatomic, assign) BOOL doubleTapHideControls; // default YES (v3.24)
@property (nonatomic, assign) BOOL scrollArrows; // default YES (v3.70)
@property (nonatomic, assign) BOOL albumNamePill; // default NO (v3.72)
@property (nonatomic, assign) BOOL hideDotsOnScroll; // default NO (v3.81)
@property (nonatomic, assign) BOOL zoneAutoScroll; // default YES (v4.55 长按区域自动滚动)
@property (nonatomic, assign) double zoneScrollSpeed; // pt/s 10..600, default 60 (v4.55, max raised v4.56)
@property (nonatomic, assign) BOOL zoneRecord; // default YES (v4.55 自动滚动时录屏)
@property (nonatomic, assign) double albumPillCenterX; // 0..1 of bounds, -1 unset
@property (nonatomic, assign) double albumPillCenterY; // 0..1 of bounds, -1 unset
@property (nonatomic, assign) double scrollArrowCenterX; // 0..1 of bounds, -1 unset (v4.32 drag)
@property (nonatomic, assign) double scrollArrowCenterY; // 0..1 of bounds, -1 unset (v4.32 drag)
@property (nonatomic, assign) NSInteger videoFillDefault; // video only: 0左右铺满吸附顶部 1上下铺满, default 0
@property (nonatomic, assign) NSInteger shortVideoPlacement; // video <9:16: 0居中 1居中往上 2置顶, default 0
@property (nonatomic, assign) BOOL defaultImmersive;    // default NO
@property (nonatomic, assign) BOOL showAlbumBadge;      // default YES
@property (nonatomic, assign) BOOL showImageTopInfo;    // default YES
@property (nonatomic, assign) BOOL showVideoTopInfo;    // default YES
@property (nonatomic, assign) BOOL showImmersiveBottomInfo; // default YES
// 视频播放器 (v2.6)
@property (nonatomic, assign) NSInteger playerControlStyle; // 0自动 1紧凑 2全部
@property (nonatomic, assign) BOOL playerSwapControls;  // 交换控制位置
@property (nonatomic, assign) BOOL playerThumbSlider;   // 缩略图滑动条 vs 进度条
@property (nonatomic, assign) BOOL playerAlwaysShowTime;// default YES
@property (nonatomic, assign) NSInteger playerSkipSeconds; // default 10
@property (nonatomic, assign) double playerRate;        // default 1.0
@property (nonatomic, assign) BOOL playerLoop;          // 循环 vs 播放一次

// 侧边栏
@property (nonatomic, assign) BOOL showLocalSection;    // default YES
@property (nonatomic, assign) BOOL showPrivateSection;  // default YES (triple-tap toggles)
@property (nonatomic, assign) BOOL showFolders;         // default YES

// 一般
@property (nonatomic, assign) NSInteger appearance;     // 黑暗模式 0 跟随系统 1 浅色 2 深色
@property (nonatomic, assign) NSInteger glassStyle;     // 0 纯透明玻璃(default, v3.46) 1 常规液态玻璃, global
@property (nonatomic, assign) NSInteger frostBrightness; // 0 亮磨砂(default, v3.58) 1 暗磨砂, sidebar+menu backdrop
@property (nonatomic, assign) NSInteger launchDestination; // 0 所有照片 1 上次相册 2 最近项目 (default)
@property (nonatomic, assign) NSInteger newAlbumPosition;  // 0 末尾(default) 1 顶部
@property (nonatomic, assign) BOOL confirmDelete;       // default YES
@property (nonatomic, assign) BOOL hideStatusBar;       // default NO
@property (nonatomic, copy, nullable) NSString *lastAlbumID; // for launch destination

// 资料库
@property (nonatomic, assign) BOOL mediaInDocuments; // v4.88 本地媒体存文件可见目录, default NO
@property (nonatomic, assign) BOOL showTrash;           // default YES

// 安全
@property (nonatomic, assign) NSInteger autoLock;       // 0 立即(default) 1 一分钟 2 五分钟 3 不自动锁
@property (nonatomic, assign) BOOL lockOnLeavePrivate;  // default NO

// v3.25 per-album view overrides （布局/正方形/缩略图信息/排序）:
// settings centre edits the globals above; the in-album … menu
// writes an override for that scope key only. Unset keys follow
// the global value.
- (NSInteger)columnsForScopeKey:(nullable NSString *)key;
- (void)setColumns:(NSInteger)v forScopeKey:(NSString *)key;
- (NSInteger)layoutStyleForScopeKey:(nullable NSString *)key;
- (BOOL)squareViewForScopeKey:(nullable NSString *)key;
- (NSInteger)thumbInfoForScopeKey:(nullable NSString *)key;
- (BOOL)badgeDurationForScopeKey:(nullable NSString *)key;
- (CGFloat)gridSpacingValueForScopeKey:(nullable NSString *)key;
- (CGFloat)gridHorizontalSpacingValueForScopeKey:(nullable NSString *)key;
- (CGFloat)gridVerticalSpacingValueForScopeKey:(nullable NSString *)key;
- (CGFloat)gridSideMarginValueForScopeKey:(nullable NSString *)key; // v4.50 explicit override, else derived clamp(h+4,2,16)
- (BOOL)hasGridSideMarginOverrideForScopeKey:(nullable NSString *)key;
- (CGFloat)thumbCornerValueForScopeKey:(nullable NSString *)key;
- (void)setGridSpacingValue:(CGFloat)spacing thumbCornerValue:(CGFloat)corner forScopeKey:(NSString *)key;
- (void)setGridHorizontalSpacingValue:(CGFloat)horizontal
             verticalSpacingValue:(CGFloat)vertical
                 thumbCornerValue:(CGFloat)corner
                      forScopeKey:(NSString *)key;
// v4.50: sideMargin nil = untouched/restore-default: no explicit
// override is stored, so the margin keeps deriving from the
// horizontal spacing. Non-nil stores an independent per-album value.
- (void)setGridHorizontalSpacingValue:(CGFloat)horizontal
             verticalSpacingValue:(CGFloat)vertical
                  sideMarginValue:(nullable NSNumber *)sideMargin
                 thumbCornerValue:(CGFloat)corner
                      forScopeKey:(NSString *)key;
- (void)clearSpacingCornerOverrideForScopeKey:(NSString *)key;
- (NSString *)sortKeyForScopeKey:(nullable NSString *)key;
- (void)setLayoutStyle:(NSInteger)v forScopeKey:(NSString *)key;
- (void)setSquareView:(BOOL)v forScopeKey:(NSString *)key;
- (void)setThumbInfo:(NSInteger)v forScopeKey:(NSString *)key;
- (void)setBadgeDuration:(BOOL)v forScopeKey:(NSString *)key;
- (void)setSortKey:(NSString *)v forScopeKey:(NSString *)key;
- (BOOL)hasViewOverrideForScopeKey:(nullable NSString *)key;
- (void)clearViewOverrideForScopeKey:(NSString *)key;

// v4.67 上滑预删除: pending-delete marks persisted as
// "source|itemID" (source local/system/external), survive relaunch.
- (NSSet<NSString *> *)pendingDeleteKeys;
- (BOOL)isPendingDeleteSource:(nullable NSString *)source itemID:(nullable NSString *)itemID;
- (void)setPendingDelete:(BOOL)pending source:(nullable NSString *)source itemID:(nullable NSString *)itemID;
- (void)clearPendingDeleteKeys:(NSSet<NSString *> *)keys;
- (void)clearPendingDeleteSource:(nullable NSString *)source itemIDs:(NSArray<NSString *> *)itemIDs;

// Derived values
- (CGFloat)gridSpacingPoints;   // inter-item spacing for the档位
- (CGFloat)gridInsetPoints;     // section side inset for the档位
- (CGFloat)filmstripItemSide;   // 44 / 56 / 72
- (NSTimeInterval)autoLockInterval; // seconds, -1 = never
- (void)applyAppearanceToWindow:(nullable UIWindow *)window;
// Share extension has no window of its own: override on its root
// VC instead (children and presented alerts inherit the trait).
- (void)applyAppearanceToViewController:(nullable UIViewController *)vc;

@end

NS_ASSUME_NONNULL_END

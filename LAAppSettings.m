#import "LAAppSettings.h"
#import "LAStore.h"

NSString * const LAAppSettingsDidChangeNotification = @"LAAppSettingsDidChange";

@interface LAAppSettings ()
@property (nonatomic, strong) NSUserDefaults *defaults;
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
    }
    return self;
}

- (void)changed {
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
    NSInteger c = [self intForKey:@"la_columns" default:3];
    return MAX(2, MIN(6, c));
}
- (void)setColumns:(NSInteger)columns {
    [self setInt:MAX(2, MIN(6, columns)) forKey:@"la_columns"];
}
- (NSString *)sortKey {
    return [self.defaults stringForKey:@"la_sort"] ?: @"dateDesc";
}
- (void)setSortKey:(NSString *)sortKey {
    [self.defaults setObject:sortKey ?: @"dateDesc" forKey:@"la_sort"];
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
- (BOOL)doubleTapZoom { return [self boolForKey:@"la_double_tap_zoom" default:YES]; }
- (void)setDoubleTapZoom:(BOOL)v { [self setBool:v forKey:@"la_double_tap_zoom"]; }
- (BOOL)defaultImmersive { return [self boolForKey:@"la_default_immersive" default:NO]; }
- (void)setDefaultImmersive:(BOOL)v { [self setBool:v forKey:@"la_default_immersive"]; }
- (BOOL)showAlbumBadge { return [self boolForKey:@"la_album_badge" default:YES]; }
- (void)setShowAlbumBadge:(BOOL)v { [self setBool:v forKey:@"la_album_badge"]; }

#pragma mark 侧边栏

- (BOOL)showLocalSection { return [self boolForKey:@"la_side_local" default:YES]; }
- (void)setShowLocalSection:(BOOL)v { [self setBool:v forKey:@"la_side_local"]; }
- (BOOL)showPrivateSection { return [self boolForKey:@"la_side_private" default:YES]; }
- (void)setShowPrivateSection:(BOOL)v { [self setBool:v forKey:@"la_side_private"]; }
- (BOOL)showFolders { return [self boolForKey:@"la_side_folders" default:YES]; }
- (void)setShowFolders:(BOOL)v { [self setBool:v forKey:@"la_side_folders"]; }

#pragma mark 一般

- (NSInteger)appearance { return [self intForKey:@"la_appearance" default:0]; }
- (void)setAppearance:(NSInteger)v {
    // Root observes the change notification and applies the style
    // to its window (sharedApplication is unavailable in the
    // share extension, which also compiles this file).
    [self setInt:v forKey:@"la_appearance"];
}
- (NSInteger)launchDestination { return [self intForKey:@"la_launch_dest" default:0]; }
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

- (BOOL)showTrash { return [self boolForKey:@"la_show_trash" default:YES]; }
- (void)setShowTrash:(BOOL)v { [self setBool:v forKey:@"la_show_trash"]; }

#pragma mark 安全

- (NSInteger)autoLock { return [self intForKey:@"la_auto_lock" default:0]; }
- (void)setAutoLock:(NSInteger)v { [self setInt:v forKey:@"la_auto_lock"]; }
- (BOOL)lockOnLeavePrivate { return [self boolForKey:@"la_lock_on_leave" default:NO]; }
- (void)setLockOnLeavePrivate:(BOOL)v { [self setBool:v forKey:@"la_lock_on_leave"]; }

#pragma mark Derived

- (CGFloat)gridSpacingPoints {
    switch (self.gridSpacing) {
        case 0: return 2;
        case 2: return 16;
        default: return 8; // pre-1.6 spacing
    }
}
- (CGFloat)gridInsetPoints {
    switch (self.gridSpacing) {
        case 0: return 4;
        case 2: return 16;
        default: return 12; // pre-1.6 inset
    }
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
- (void)applyAppearanceToWindow:(UIWindow *)window {
    if (!window) return;
    switch (self.appearance) {
        case 1: window.overrideUserInterfaceStyle = UIUserInterfaceStyleLight; break;
        case 2: window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark; break;
        default: window.overrideUserInterfaceStyle = UIUserInterfaceStyleUnspecified; break;
    }
}

@end

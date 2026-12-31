#import "LAUI.h"
#import "LAAppSettings.h"
#import <objc/runtime.h>

// v4.62 dark appearance (la_appearance 0 system / 1 light /
// 2 dark, window override). Light values everywhere below are
// the exact pre-dark colours; only the dark trait gets new
// values, so light mode stays pixel-identical.
UIColor *LADynamicColor(UIColor *light, UIColor *dark) {
    return [UIColor colorWithDynamicProvider:
        ^UIColor *(UITraitCollection *tc) {
            return tc.userInterfaceStyle == UIUserInterfaceStyleDark
                ? dark : light;
        }];
}
// Effective dark state: the appearance setting wins (it is
// applied as a window override, but observers can run before
// Root applies it); follow-system reads the view trait, with
// the screen trait as fallback for views not yet in a window.
static BOOL LAAppearanceIsDark(UITraitCollection *tc) {
    NSInteger a = [LAAppSettings sharedSettings].appearance;
    if (a == 2) return YES;
    if (a == 1) return NO;
    if (tc.userInterfaceStyle != UIUserInterfaceStyleUnspecified)
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark;
    return [UIScreen mainScreen].traitCollection.userInterfaceStyle ==
        UIUserInterfaceStyleDark;
}
// Dynamic border colours: layer.borderColor takes a CGColor
// snapshot, so store the dynamic UIColor on the view and
// re-resolve it whenever the trait flips (hooks in the glass /
// backdrop / feedback-button classes below).
static const void *kLADynamicBorderKey = &kLADynamicBorderKey;
static void LARefreshDynamicBorder(UIView *view) {
    UIColor *c = objc_getAssociatedObject(view, kLADynamicBorderKey);
    if (c) view.layer.borderColor =
        [c resolvedColorWithTraitCollection:view.traitCollection].CGColor;
}
void LASetDynamicBorderColor(UIView *view, UIColor *dynamicColor) {
    if (!view) return;
    objc_setAssociatedObject(view, kLADynamicBorderKey, dynamicColor,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LARefreshDynamicBorder(view);
}

// v3.46 global glass style: one switch (la_glass_style) drives
// every glass surface in the app. 0 = clear (pure transparent,
// default -- the sidebar look since v3.42), 1 = regular liquid
// glass (frosted, like the system menu). The factory registers
// every live glass view / native-glass button weakly and, on the
// settings-change notification, rebuilds their effects in place
// so toggling applies immediately with no restart and no layout
// change. System UIMenu / UIToolbar material is fixed by the OS
// and cannot follow this switch.
static NSInteger LAGlassEffectStyle(void) {
    // UIGlassEffect style values: 0 regular, 1 clear.
    return [LAAppSettings sharedSettings].glassStyle == 1 ? 0 : 1;
}
static NSHashTable *LAGlassViews(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}
static NSHashTable *LAGlassButtons(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}
static const void *kLAGlassInteractiveKey = &kLAGlassInteractiveKey;
static const void *kLAGlassForcedRegularKey = &kLAGlassForcedRegularKey;
static const void *kLAGlassSymbolKey = &kLAGlassSymbolKey;
static const void *kLAGlassPointSizeKey = &kLAGlassPointSizeKey;

static UIVisualEffect *LAGlassEffectWithStyleDark(BOOL interactive,
                                                  NSInteger style,
                                                  BOOL dark) {
    // Device-proven path (TextMark + LocalAlbum v2.10, both verified
    // liquid glass on iOS 27): bare alloc/init of UIGlassEffect,
    // style/interactive/tint via KVC, layer cornerRadius on the
    // effect view AND its contentView, clipsToBounds.
    // Do NOT use initWithStyle: -- that is the Swift init(style:)
    // spelling; the ObjC runtime has no such selector, so v2.14/2.15
    // silently fell through to the UltraThin blur fallback and the
    // bars rendered solid white. cornerConfiguration reflection is
    // likewise dropped (unproven, v2.15).
    Class glassCls = NSClassFromString(@"UIGlassEffect");
    if (glassCls) {
        @try {
            id glass = [[glassCls alloc] init];
            if (glass) {
                if ([glass respondsToSelector:NSSelectorFromString(@"setStyle:")]) {
                    [glass setValue:@(style) forKey:@"style"];
                }
                if ([glass respondsToSelector:NSSelectorFromString(@"setInteractive:")]) {
                    [glass setValue:@(interactive) forKey:@"interactive"];
                }
                if ([glass respondsToSelector:NSSelectorFromString(@"setTintColor:")]) {
                    // v4.62: regular glass tint flips with the
                    // trait (white 0.03 light, black 0.03 dark)
                    // so dark glass is not milked by a white
                    // tint; clear stays untinted both ways.
                    // Rebuilt on trait/appearance flips by the
                    // glass view subclass + settings refresh.
                    [glass setValue:[UIColor colorWithWhite:(dark ? 0.0 : 1.0)
                                                      alpha:(style == 1 ? 0.0 : 0.03)]
                             forKey:@"tintColor"];
                }
                if ([glass isKindOfClass:[UIVisualEffect class]]) return glass;
            }
        } @catch (NSException *e) {
        }
    }
    // Below iOS 26 there is no clear/regular distinction to honour:
    // ultra-thin material for both.
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
}
static UIVisualEffect *LAGlassEffectWithStyle(BOOL interactive, NSInteger style) {
    return LAGlassEffectWithStyleDark(interactive, style,
                                      LAAppearanceIsDark(nil));
}
static UIVisualEffect *LAGlassEffect(BOOL interactive) {
    return LAGlassEffectWithStyle(interactive, LAGlassEffectStyle());
}


// v3.47: clear glass resolves its light/dark look from the
// backdrop (small glass flips dark over dark thumbnails) and a
// UIMenu morphing out of the button inherits that dark look --
// the grid "..." menu turned dark grey with white text in clear
// mode. System menu material itself cannot be made clear (no
// API; UIMenu is regular glass, fixed by the OS), so pin the
// menu anchor to light appearance in clear mode: menu stays
// light frosted, morph and native behaviour untouched. A dark
// app appearance (setting or a dark ancestor, e.g. viewer black
// background) is respected and keeps the dark menu.
static void LAApplyMenuAppearance(UIButton *button) {
    if (!button) return;
    BOOL clear = [LAAppSettings sharedSettings].glassStyle == 0;
    // v4.62: setting-aware (follow-system reads trait/screen),
    // so a dark app never gets the light-menu pin, even before
    // the button is in a window.
    BOOL dark = LAAppearanceIsDark(button.traitCollection);
    for (UIView *v = button.superview; v && !dark; v = v.superview) {
        if (v.overrideUserInterfaceStyle == UIUserInterfaceStyleDark)
            dark = YES;
    }
    // v5.25: only write on change -- writing the same override
    // during trait propagation re-invalidates trait tokens
    // mid-commit (SIGNAL 11 in _UITraitTokenSetIntersectsSet).
    UIUserInterfaceStyle want = (clear && !dark)
        ? UIUserInterfaceStyleLight
        : UIUserInterfaceStyleUnspecified;
    if (button.overrideUserInterfaceStyle != want)
        button.overrideUserInterfaceStyle = want;
}
static NSHashTable *LAMenuButtons(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}

static void LAUpdateMenuMode(UIButton *button);
static void LARefreshGlassStyle(void);
// Rebuild one live glass view's effect for the current style +
// trait (tint flips with dark, v4.62) and re-resolve any
// dynamic border CGColor snapshot.
static void LARebuildGlassView(UIVisualEffectView *v) {
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        v.effect = nil;
        v.backgroundColor = [UIColor secondarySystemBackgroundColor];
    } else {
        BOOL interactive = [objc_getAssociatedObject(
            v, kLAGlassInteractiveKey) boolValue];
        BOOL forcedRegular = [objc_getAssociatedObject(
            v, kLAGlassForcedRegularKey) boolValue];
        BOOL dark = LAAppearanceIsDark(v.traitCollection);
        v.backgroundColor = [UIColor clearColor];
        v.effect = forcedRegular
            ? LAGlassEffectWithStyleDark(interactive, 0, dark)
            : LAGlassEffectWithStyleDark(interactive,
                                         LAGlassEffectStyle(), dark);
    }
    LARefreshDynamicBorder(v);
}
static NSInteger LALastGlassStyle = -1;
static BOOL LALastDark = NO;
static void LARefreshGlassStyle(void) {
    NSInteger style = LAGlassEffectStyle();
    BOOL dark = LAAppearanceIsDark(nil);
    // v4.62: an appearance flip rebuilds too (glass tint, menu
    // light-pin, native-glass buttons), not only a style flip.
    if (style == LALastGlassStyle && dark == LALastDark) return;
    LALastGlassStyle = style;
    LALastDark = dark;
    for (UIVisualEffectView *v in [LAGlassViews() allObjects])
        LARebuildGlassView(v);
    for (UIButton *b in [LAMenuButtons() allObjects])
        LAUpdateMenuMode(b);
    for (UIButton *b in [LAGlassButtons() allObjects]) {
        NSString *symbol = objc_getAssociatedObject(b, kLAGlassSymbolKey);
        CGFloat ps = [objc_getAssociatedObject(b, kLAGlassPointSizeKey)
                      doubleValue];
        if (symbol.length) LAApplyNativeGlassButton(b, symbol, ps);
    }
}
static void LAObserveGlassStyle(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LALastGlassStyle = LAGlassEffectStyle();
        LALastDark = LAAppearanceIsDark(nil);
        [[NSNotificationCenter defaultCenter]
            addObserverForName:LAAppSettingsDidChangeNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *n) {
                        LARefreshGlassStyle();
                    }];
    });
}

UIVisualEffectView *LAGlassView(CGFloat radius, BOOL interactive) {
    return LAGlassViewStyled(radius, interactive, 0);
}
// The style argument is legacy (sidebar used to force clear);
// v3.46 the global switch wins for every surface, whichever the
// caller asked for, so the app never mixes clear and regular.
// v4.62: factory glass views rebuild their effect (tint) and
// re-resolve dynamic border snapshots when the trait flips --
// follow-system appearance changes arrive with no settings
// notification, so the view itself must react.
@interface LAGlassEffectView : UIVisualEffectView
@end
@implementation LAGlassEffectView
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle) {
        // v5.39: defer the effect rebuild too -- swapping a
        // visual effect inside trait propagation mutates the
        // effect subview tree mid-CA-commit (trait-token
        // SIGNAL 11, editor entered).
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf) LARebuildGlassView(weakSelf);
        });
        // Follow-system flip: menu anchors pinned to light in
        // clear mode see no trait change of their own, so let
        // any glass view's flip drive the global refresh
        // (gated inside on an actual dark-state change).
        // v5.25: defer + coalesce -- the refresh writes
        // overrideUserInterfaceStyle on menu buttons, which
        // must not happen re-entrantly inside trait
        // propagation / CA commit (trait-token SIGNAL 11).
        static BOOL refreshScheduled = NO;
        if (!refreshScheduled) {
            refreshScheduled = YES;
            // (no LADiagnostics here: LAUI is shared with
            // the share extension, which does not link it)
            dispatch_async(dispatch_get_main_queue(), ^{
                refreshScheduled = NO;
                LARefreshGlassStyle();
            });
        }
    }
}
@end
static UIVisualEffectView *LAGlassViewInternal(CGFloat radius, BOOL interactive,
                                               BOOL forcedRegular) {
    LAObserveGlassStyle();
    UIVisualEffectView *v;
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        v = [[LAGlassEffectView alloc] initWithEffect:nil];
        v.backgroundColor = [UIColor secondarySystemBackgroundColor];
        v.layer.borderWidth = 0.5;
        LASetDynamicBorderColor(v, [UIColor separatorColor]);
    } else {
        UIVisualEffect *effect = forcedRegular
            ? LAGlassEffectWithStyle(interactive, 0)
            : LAGlassEffect(interactive);
        v = [[LAGlassEffectView alloc] initWithEffect:effect];
        v.backgroundColor = [UIColor clearColor];
    }
    v.layer.cornerRadius = radius;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.clipsToBounds = YES;
    v.contentView.layer.cornerRadius = radius;
    v.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    v.contentView.clipsToBounds = YES;
    objc_setAssociatedObject(v, kLAGlassInteractiveKey, @(interactive),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (forcedRegular)
        objc_setAssociatedObject(v, kLAGlassForcedRegularKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [LAGlassViews() addObject:v];
    return v;
}
UIVisualEffectView *LAGlassViewStyled(CGFloat radius, BOOL interactive, NSInteger style) {
    (void)style;
    return LAGlassViewInternal(radius, interactive, NO);
}
// v4.26: selection bottom bar only -- regular glass + caller
// shadow, so it reads as glass over the white grid footer like
// the benchmark instead of vanishing into pure white.
UIVisualEffectView *LAGlassViewRegular(CGFloat radius, BOOL interactive) {
    return LAGlassViewInternal(radius, interactive, YES);
}

// v3.49 frosted backdrop for sidebar/menu, lightened in v3.50,
// blur halved in v3.51 (0.55 -> 0.27), v3.52 to 2/3 (0.27 -> 0.18):
// user circled the sidebar interior -- outlines readable, details
// not. SystemThinMaterialLight was too foggy, so: ultra-thin
// material scrubbed to a partial fraction (paused animator, the
// standard partial-blur technique) + white wash 0.10 -> 0.04.
// Thumbnail shapes/colors stay recognizable under the clear
// glass, fine detail stays soft. Driven by alpha from the
// caller, in sync with panel slide / menu morph.
static const void *kLABackdropAnimatorKey = &kLABackdropAnimatorKey;
static const void *kLABackdropFrostedKey = &kLABackdropFrostedKey;
static const CGFloat kLABackdropBlurFraction = 0.15;
static NSHashTable *LABackdropViews(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}
// v3.58 frost brightness (la_frost_brightness): sidebar and menu
// share this one factory, so both always match. 0 bright (default,
// the sidebar look): ultra-thin LIGHT material + white wash.
// 1 dark: ultra-thin DARK material + black wash.
// v3.59: user could not tell bright/dark apart and sidebar vs
// menu still differed. Root: the blur is scrubbed to fraction
// 0.18, so the material's own light/dark tint is diluted to
// ~18% of itself, and wash 0.04 vs 0.04 was a 0.08 swing --
// both below perception. The wash (full alpha, not scrubbed)
// is the lever: 0.22 white vs 0.22 black, a 0.44 swing, plus
// the dark material variant. Panel stacks also unified below
// (menu border/shadow matched to the sidebar panel).
// v3.65: user asked wash back to 0.04 both ways.
// v3.87: user asked blur 0.18 -> 0.30, wash 0.04 -> 0.10 both ways.
// v3.88: user asked blur 0.30 -> 0.15, wash stays 0.10.
// v3.89: user asked blur stays 0.15, wash 0.10 -> 0 both ways.
// v3.90: user asked blur stays 0.15, wash 0 -> 0.10 both ways.
// v4.62: dark appearance forces dark frost -- the default
// bright frost (light material + white wash) under white
// label text would be unreadable. In light appearance the
// frost-brightness setting keeps its exact old meaning.
static BOOL LAFrostDarkForView(UIView *view) {
    if (LAAppearanceIsDark(view.traitCollection)) return YES;
    return [LAAppSettings sharedSettings].frostBrightness == 1;
}
static UIColor *LAFrostWashColorForView(UIView *view) {
    return LAFrostDarkForView(view)
        ? [UIColor colorWithWhite:0 alpha:0.10]
        : [UIColor colorWithWhite:1 alpha:0.10];
}
static UIColor *LAFrostReduceColorForView(UIView *view) {
    return LAFrostDarkForView(view)
        ? [UIColor colorWithWhite:0 alpha:0.55]
        : [UIColor colorWithWhite:1 alpha:0.55];
}
static void LAApplyBackdropBlur(UIVisualEffectView *view) {
    UIViewPropertyAnimator *old =
        objc_getAssociatedObject(view, kLABackdropAnimatorKey);
    [old stopAnimation:YES];
    view.effect = nil;
    UIBlurEffectStyle style = LAFrostDarkForView(view)
        ? UIBlurEffectStyleSystemUltraThinMaterialDark
        : UIBlurEffectStyleSystemUltraThinMaterialLight;
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc]
        initWithDuration:1 curve:UIViewAnimationCurveLinear animations:^{
            view.effect = [UIBlurEffect effectWithStyle:style];
        }];
    anim.fractionComplete = kLABackdropBlurFraction;
    objc_setAssociatedObject(view, kLABackdropAnimatorKey, anim,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (UIView *sub in view.contentView.subviews)
        if (sub.tag == 58) {
            sub.backgroundColor = LAFrostWashColorForView(view);
            // v3.59: pin wash to full bounds explicitly -- it was
            // created at zero frame and relied on autoresizing
            // deltas, which can differ between the long-lived
            // sidebar backdrop and a fresh menu backdrop.
            sub.frame = view.bounds;
        }
}
// v3.53: a paused scrub animator does not survive the app going
// to the background / the view leaving the window -- the system
// finishes it, fraction lands on 1 and the backdrop returns as
// the v3.49 full fog. The sidebar backdrop is built once, so
// re-apply the partial blur to every live frosted backdrop on
// foregrounding; LASetBackdropFrosted also self-heals on show.
static void LAObserveBackdropLifecycle(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void (^reapply)(NSNotification *) = ^(NSNotification *n) {
            if (UIAccessibilityIsReduceTransparencyEnabled()) return;
            for (UIVisualEffectView *v in [LABackdropViews() allObjects]) {
                if ([objc_getAssociatedObject(v, kLABackdropFrostedKey)
                        boolValue])
                    LAApplyBackdropBlur(v);
            }
        };
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:reapply];
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:reapply];
        // v3.58: frost brightness switch applies immediately to
        // every live frosted backdrop (sidebar + menu).
        [[NSNotificationCenter defaultCenter]
            addObserverForName:LAAppSettingsDidChangeNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:reapply];
    });
}
// v4.62: follow-system appearance flips arrive as trait
// changes with no settings notification; a frosted backdrop
// re-applies material + wash for the new trait immediately
// (sidebar backdrop is built once and lives across flips).
@interface LABackdropEffectView : UIVisualEffectView
@end
@implementation LABackdropEffectView
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle ==
        self.traitCollection.userInterfaceStyle) return;
    if (![objc_getAssociatedObject(self, kLABackdropFrostedKey)
            boolValue])
        return; // plain dim (black 0.10) reads the same both ways
    // v5.39: defer out of trait propagation (see glass view).
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        if (UIAccessibilityIsReduceTransparencyEnabled())
            self.backgroundColor = LAFrostReduceColorForView(self);
        else
            LAApplyBackdropBlur(self);
    });
}
@end
UIVisualEffectView *LABackdropBlurView(void) {
    UIVisualEffectView *v;
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        v = [[LABackdropEffectView alloc] initWithEffect:nil];
        v.backgroundColor = LAFrostReduceColorForView(v);
    } else {
        v = [[LABackdropEffectView alloc] initWithEffect:nil];
        UIView *wash = [[UIView alloc] init];
        wash.tag = 58;
        wash.backgroundColor = LAFrostWashColorForView(v);
        wash.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight;
        [v.contentView addSubview:wash];
        LAApplyBackdropBlur(v);
        objc_setAssociatedObject(v, kLABackdropFrostedKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [LABackdropViews() addObject:v];
        LAObserveBackdropLifecycle();
    }
    v.alpha = 0;
    return v;
}
void LASetBackdropFrosted(UIVisualEffectView *view, BOOL frosted) {
    if (!view) return;
    BOOL isFrosted = [objc_getAssociatedObject(view, kLABackdropFrostedKey) boolValue];
    if (frosted == isFrosted &&
        !UIAccessibilityIsReduceTransparencyEnabled()) {
        // v3.53 self-heal: already frosted but the paused scrub
        // animator was finished/reset by the system (background,
        // window detach) -- fraction drifted off target, rebuild.
        // Called per sidebar-progress frame; a healthy animator
        // costs one comparison, no rebuild mid-slide.
        if (frosted) {
            UIViewPropertyAnimator *anim =
                objc_getAssociatedObject(view, kLABackdropAnimatorKey);
            if (!anim || anim.state == UIViewAnimatingStateStopped ||
                fabs(anim.fractionComplete - kLABackdropBlurFraction) > 0.01)
                LAApplyBackdropBlur(view);
        }
        return;
    }
    objc_setAssociatedObject(view, kLABackdropFrostedKey, @(frosted),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (frosted && !UIAccessibilityIsReduceTransparencyEnabled()) {
        view.backgroundColor = [UIColor clearColor];
        LAApplyBackdropBlur(view);
        for (UIView *sub in view.contentView.subviews) sub.alpha = 1;
    } else if (frosted) {
        UIViewPropertyAnimator *old =
            objc_getAssociatedObject(view, kLABackdropAnimatorKey);
        [old stopAnimation:YES];
        view.effect = nil;
        view.backgroundColor = LAFrostReduceColorForView(view);
    } else {
        UIViewPropertyAnimator *old =
            objc_getAssociatedObject(view, kLABackdropAnimatorKey);
        [old stopAnimation:YES];
        objc_setAssociatedObject(view, kLABackdropAnimatorKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.effect = nil;
        view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.10];
        for (UIView *sub in view.contentView.subviews) sub.alpha = 0;
    }
}

UIView *LAFillView(CGFloat radius) {
    UIView *v = [[UIView alloc] init];
    // Semantic fill, not a second material: controls on glass stay
    // one layer deep (liquid-glass.md layer discipline).
    v.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:1 alpha:0.14]
            : [UIColor colorWithWhite:1 alpha:0.55];
    }];
    v.layer.cornerRadius = radius;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.clipsToBounds = YES;
    return v;
}


// Press feedback for every icon button (HIG buttons.md: always a
// press state): quick spring micro-shrink + dim while highlighted,
// spring back on release — the system glass-button feel.
@implementation LAFeedbackButton
// v4.62: trait flip re-resolves dynamic border snapshots,
// re-evaluates the clear-mode menu light-pin, and reapplies
// native-glass configuration colours for the new trait.
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle ==
        self.traitCollection.userInterfaceStyle) return;
    // v5.39: defer -- LAUpdateMenuMode writes
    // overrideUserInterfaceStyle and the native-glass path
    // rewrites button configuration; neither may run inside
    // trait propagation / CA commit (trait-token crash).
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        LARefreshDynamicBorder(self);
        if ([LAMenuButtons() containsObject:self])
            LAUpdateMenuMode(self);
        if (self.nativeGlass) {
            NSString *symbol = objc_getAssociatedObject(
                self, kLAGlassSymbolKey);
            CGFloat ps = [objc_getAssociatedObject(
                self, kLAGlassPointSizeKey) doubleValue];
            if (symbol.length)
                LAApplyNativeGlassButton(self, symbol, ps);
        }
    });
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hitSlop > 0)
        return CGRectContainsPoint(CGRectInset(self.bounds, -self.hitSlop,
                                               -self.hitSlop), point);
    return [super pointInside:point withEvent:event];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.showsMenuAsPrimaryAction) {
        // Menu source rect = button bounds: keep it the visible
        // circle (round corners, no background platter) so the
        // morph grows from the circle and leaves no square ring.
        self.layer.cornerRadius = MIN(self.bounds.size.width,
                                      self.bounds.size.height) / 2;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;
        self.backgroundColor = [UIColor clearColor];
        // v3.30: a native-glass button keeps its configuration --
        // nil-ing it would strip the glass back off the button.
        if (!self.nativeGlass) {
            if (@available(iOS 15.0, *)) self.configuration = nil;
        }
    }
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if (!self.enabled) return;
    // Menu-anchor buttons: the system menu morphs out of this
    // button and inherits its transform — a press scale here
    // stretches the menu into a square, overflowing card and
    // forces offscreen glass re-render (v2.1 recording bug).
    // Alpha-only feedback for these.
    if (self.showsMenuAsPrimaryAction) {
        // v2.24: no alpha either -- the menu morph snapshots this
        // button; a dimmed/transformed anchor rebounds as a square
        // blob over the capsule (user recording). System owns the
        // press/morph feedback entirely.
        self.alpha = 1.0;
        if (!highlighted) {
            self.transform = CGAffineTransformIdentity;
            self.selected = NO;
            self.backgroundColor = [UIColor clearColor];
        }
        return;
    }
    if (self.highlightOnly) {
        // Native menu/list row: instant highlight platter, no
        // scale, no spring — response lands on touch-down.
        self.backgroundColor = highlighted
            ? [UIColor tertiarySystemFillColor] : [UIColor clearColor];
        return;
    }
    if (highlighted) LAHapticLight();
    if (UIAccessibilityIsReduceMotionEnabled()) {
        self.alpha = highlighted ? 0.6 : 1.0;
        return;
    }
    // Press: fast critically-damped shrink on touch-down;
    // release: spring back with restrained bounce (~0.18).
    LAAnimateSpring(highlighted ? 0.12 : 0.28, highlighted ? 1.0 : 0.82,
                    0, ^{
        self.transform = highlighted
            ? CGAffineTransformMakeScale(0.97, 0.97)
            : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.85 : 1.0;
    }, nil);
}
@end

void LAHapticLight(void) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - last < 0.08) return; // one tick per action
    last = now;
    static UIImpactFeedbackGenerator *gen = nil;
    if (!gen) gen = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [gen prepare];
    [gen impactOccurredWithIntensity:0.6];
}
void LAHapticSelection(void) {
    static UISelectionFeedbackGenerator *gen = nil;
    if (!gen) gen = [[UISelectionFeedbackGenerator alloc] init];
    [gen prepare];
    [gen selectionChanged];
}

UIViewPropertyAnimator *LAAnimateSpringVelocity(NSTimeInterval duration,
                     CGFloat damping, CGVector velocity,
                     void (^animations)(void),
                     void (^completion)(BOOL finished)) {
    if (!animations) { if (completion) completion(YES); return nil; }
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc]
        initWithDampingRatio:reduce ? 1.0 : damping
             initialVelocity:reduce ? CGVectorMake(0, 0) : velocity];
    UIViewPropertyAnimator *animator = [[UIViewPropertyAnimator alloc]
        initWithDuration:reduce ? MIN(duration, 0.2) : duration
        timingParameters:spring];
    [animator addAnimations:animations];
    if (completion) {
        [animator addCompletion:^(UIViewAnimatingPosition pos) {
            completion(pos == UIViewAnimatingPositionEnd);
        }];
    }
    [animator startAnimation];
    return animator;
}
UIViewPropertyAnimator *LAAnimateSpring(NSTimeInterval duration, CGFloat damping,
                     CGFloat velocity, void (^animations)(void),
                     void (^completion)(BOOL finished)) {
    return LAAnimateSpringVelocity(duration, damping,
                                   CGVectorMake(velocity, 0),
                                   animations, completion);
}
void LACapturePresentation(UIViewPropertyAnimator *animator,
                           NSArray<UIView *> *views) {
    if (!animator || animator.state != UIViewAnimatingStateActive) return;
    [animator pauseAnimation];
    for (UIView *v in views) {
        CALayer *p = v.layer.presentationLayer;
        if (!p) continue;
        v.alpha = p.opacity;
        CATransform3D t = p.transform;
        if (fabs(t.m34) < 0.0001) {
            v.transform = CGAffineTransformMake(t.m11, t.m12, t.m21,
                                                t.m22, t.m41, t.m42);
        }
        // Frame only when untransformed: setting frame under a
        // transform is undefined; transform capture covers those.
        if (CGAffineTransformIsIdentity(v.transform))
            v.frame = p.frame;
    }
    [animator stopAnimation:NO];
    [animator finishAnimationAtPosition:UIViewAnimatingPositionCurrent];
}
CGFloat LARubberband(CGFloat overshoot, CGFloat dimension) {
    if (dimension <= 0) return 0;
    return overshoot * dimension * 0.55 /
           (dimension + 0.55 * fabs(overshoot));
}
CGFloat LAProjectedValue(CGFloat current, CGFloat velocityPerSecond) {
    // Exponential-decay projection, rate 0.99: (v/1000)*99.
    return current + (velocityPerSecond / 1000.0) * 99.0;
}

void LAConfigureSheet(UIViewController *vc) {
    vc.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = vc.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                          UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
        sheet.preferredCornerRadius = 28;
    }
}

UIImage *LASymbolImage(NSString *symbol, CGFloat pointSize) {
    // Cached: menu rebuilds asked the system for the same symbols
    // on every level switch, a visible hitch source (v2.11).
    static NSCache<NSString *, UIImage *> *cache = nil;
    if (!cache) cache = [[NSCache alloc] init];
    NSString *key = [NSString stringWithFormat:@"%@|%.1f", symbol, pointSize];
    UIImage *img = [cache objectForKey:key];
    if (img) return img;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:pointSize
                                                        weight:UIImageSymbolWeightMedium];
    img = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    if (!img) img = [UIImage systemImageNamed:@"photo.on.rectangle" withConfiguration:cfg];
    if (img) [cache setObject:img forKey:key];
    return img;
}

UIButton *LAIconButtonSized(NSString *symbol, UIColor *tint, CGFloat pointSize) {
    UIButton *b = [[LAFeedbackButton alloc] initWithFrame:CGRectZero];
    b.adjustsImageWhenHighlighted = NO;
    [b setImage:LASymbolImage(symbol, pointSize) forState:UIControlStateNormal];
    b.tintColor = tint;
    b.accessibilityLabel = symbol;
    return b;
}
UIButton *LAIconButton(NSString *symbol, UIColor *tint) {
    return LAIconButtonSized(symbol, tint, 20);
}
void LAIconButtonSetLabel(UIButton *button, NSString *label) {
    button.accessibilityLabel = label;
}

BOOL LAApplyNativeGlassButton(UIButton *button, NSString *symbol,
                              CGFloat pointSize) {
    if (!button || UIAccessibilityIsReduceTransparencyEnabled())
        return NO;
    // iOS 26 glass button configuration, by reflection (the
    // local/old SDK has no symbol; cloud SDK 26 compiles this
    // file unchanged). Bare selector spelling verified against
    // the ObjC name, not the Swift .glass() spelling -- the
    // v2.14 UIGlassEffect lesson.
    // v3.46: follow the global glass switch -- clearGlass for
    // pure transparent, glass for regular (both iOS 26 selectors
    // verified against the ObjC names, not Swift spellings).
    SEL sel = NSSelectorFromString(LAGlassEffectStyle() == 1
        ? @"clearGlassButtonConfiguration"
        : @"glassButtonConfiguration");
    if (![UIButtonConfiguration respondsToSelector:sel]) return NO;
    @try {
        UIButtonConfiguration *cfg =
            [UIButtonConfiguration performSelector:sel];
        if (!cfg) return NO;
        // v3.31: benchmark dots measured 3.3pt each, 17pt total
        // (51px/3 in 1320px screenshot): regular weight, default
        // scale at 17pt. Foreground pinned to labelColor so the
        // glass layer never greys it.
        BOOL dots = [symbol isEqualToString:@"ellipsis"];
        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration
            configurationWithPointSize:pointSize
                                weight:dots ? UIImageSymbolWeightRegular
                                            : UIImageSymbolWeightMedium
                                 scale:UIImageSymbolScaleDefault];
        cfg.image = [UIImage systemImageNamed:symbol
                            withConfiguration:symCfg]
            ?: LASymbolImage(symbol, pointSize);
        cfg.preferredSymbolConfigurationForImage = symCfg;
        cfg.baseForegroundColor = [UIColor labelColor];
        cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        if (dots) {
            // v3.31: benchmark circle edge is a visible ~0.5pt grey
            // ring (edge grey 175-235 vs interior ~251 on white);
            // ours had none (~253). Stroke lives in the button
            // configuration background so it morphs with the menu.
            cfg.background.strokeWidth = 0.5;
            cfg.background.strokeColor =
                [[UIColor labelColor] colorWithAlphaComponent:0.18];
        }
        cfg.contentInsets = NSDirectionalEdgeInsetsZero;
        if ([button isKindOfClass:[LAFeedbackButton class]])
            ((LAFeedbackButton *)button).nativeGlass = YES;
        button.configuration = cfg;
        button.tintColor = [UIColor labelColor];
        LAApplyMenuAppearance(button);
        // Register for live restyle when the switch flips.
        LAObserveGlassStyle();
        objc_setAssociatedObject(button, kLAGlassSymbolKey, symbol,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(button, kLAGlassPointSizeKey,
                                 @(pointSize),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [LAGlassButtons() addObject:button];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

UIFont *LAFont(UIFontTextStyle style) {
    return [UIFont preferredFontForTextStyle:style];
}
UIFont *LAFontWeighted(UIFontTextStyle style, UIFontWeight weight) {
    UIFont *base = [UIFont preferredFontForTextStyle:style];
    UIFontDescriptor *desc = [base.fontDescriptor
        fontDescriptorWithSymbolicTraits:(weight >= UIFontWeightSemibold
                                              ? UIFontDescriptorTraitBold : 0)];
    return [UIFont fontWithDescriptor:desc size:base.pointSize] ?: base;
}
void LALabelDynamic(UILabel *label, UIFontTextStyle style) {
    label.font = LAFont(style);
    label.adjustsFontForContentSizeCategory = YES;
}


#pragma mark System-native menus (UIMenu; no hand-drawn cards)

UIMenuElement *LAMenuAction(NSString *title, NSString *icon,
                            NSString *subtitle, BOOL checked,
                            BOOL destructive, void (^handler)(void)) {
    UIImage *img = icon.length ? [UIImage systemImageNamed:icon] : nil;
    UIAction *a = [UIAction actionWithTitle:title ?: @""
                                      image:img
                                 identifier:nil
                                    handler:^(__kindof UIAction *act) {
        (void)act;
        if (handler) handler();
    }];
    if (subtitle.length) a.subtitle = subtitle;
    a.state = checked ? UIMenuElementStateOn : UIMenuElementStateOff;
    if (destructive) a.attributes = UIMenuElementAttributesDestructive;
    return a;
}
UIMenu *LAMenuSubmenu(NSString *title, NSString *icon,
                      NSString *subtitle,
                      NSArray<UIMenuElement *> *children) {
    UIImage *img = icon.length ? [UIImage systemImageNamed:icon] : nil;
    UIMenu *m = [UIMenu menuWithTitle:title ?: @"" image:img
                           identifier:nil options:0 children:children];
    if (subtitle.length) m.subtitle = subtitle;
    return m;
}
UIMenu *LAMenuGroup(NSArray<UIMenuElement *> *children) {
    return [UIMenu menuWithTitle:@"" image:nil identifier:nil
                         options:UIMenuOptionsDisplayInline
                        children:children];
}
UIMenu *LAMenuTitledGroup(NSString *title,
                          NSArray<UIMenuElement *> *children) {
    return [UIMenu menuWithTitle:title ?: @"" image:nil identifier:nil
                         options:UIMenuOptionsDisplayInline
                        children:children];
}
UIMenu *LAMenuPaletteGroup(NSArray<UIMenuElement *> *children) {
    // UIMenuOptionsDisplayAsPalette (iOS 17+, value 1<<7).
    // Spelled as the bit so the local 16.5 SDK syntax check
    // passes; older systems ignore it and degrade to a plain
    // inline section, clear mode still draws columns.
    UIMenuOptions options = UIMenuOptionsDisplayInline |
        (UIMenuOptions)(1 << 7);
    return [UIMenu menuWithTitle:@"" image:nil identifier:nil
                         options:options
                        children:children];
}
// v3.47 clear-mode menu: system UIMenu material is regular glass
// fixed by the OS -- it cannot be made clear, and morphing out of
// a clear-glass button it flips dark over dark thumbnails. User
// wants the menu transparent like the sidebar in clear mode, so
// clear mode draws its own menu: one clear-glass panel (same
// LAGlassView factory, so it follows the switch), dark semibold
// text like the sidebar, morphing out of the anchor button frame
// with a spring. Regular mode keeps the system UIMenu untouched.
// Menu content is read from the same UIMenu tree the system menu
// would show (titles/icons/subtitles/checkmarks/destructive/
// submenus/inline groups); actions fire via performWithSender:.
@class LAGlassMenuOverlay;
static void LAUpdateMenuMode(UIButton *button);
@interface LAGlassMenuPresenter : NSObject
+ (instancetype)shared;
- (void)buttonTapped:(UIButton *)button;
@end

@interface LAGlassMenuOverlay : UIView
@property (nonatomic, strong) UIButton *anchor;
@property (nonatomic, strong) NSMutableArray<UIMenu *> *stack;
@property (nonatomic, strong) UIVisualEffectView *backdrop;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIView *content;
@property (nonatomic) CGRect anchorRect;
@property (nonatomic) BOOL growUp;
@property (nonatomic) BOOL dismissing;
@property (nonatomic) BOOL selectionMenu; // v3.92 measured geometry
@property (nonatomic) BOOL localMoveMenu; // v3.94 fig1 geometry
- (instancetype)initWithMenu:(UIMenu *)menu anchor:(UIButton *)anchor;
- (void)show;
- (void)dismissThen:(void (^)(void))done;
@end

static BOOL LAIsPaletteMenu(UIMenu *menu) {
    return (menu.options & UIMenuOptionsDisplayInline) &&
           (menu.options & (UIMenuOptions)(1 << 7));
}
@implementation LAGlassMenuOverlay
- (instancetype)initWithMenu:(UIMenu *)menu anchor:(UIButton *)anchor {
    UIWindow *win = anchor.window;
    self = [super initWithFrame:win.bounds];
    if (!self) return nil;
    _anchor = anchor;
    _stack = [NSMutableArray arrayWithObject:menu];
    // v3.93: the selection ... menu is vertical rows with the
    // standard grid-menu geometry; only its 添加到 submenu
    // keeps the v3.92 benchmark-measured geometry. Detect it
    // by the 添加到 submenu (no palette group any more).
    for (UIMenuElement *el in menu.children)
        if ([el isKindOfClass:[UIMenu class]] &&
            [((UIMenu *)el).title isEqualToString:@"添加到"])
            _selectionMenu = YES;
    // v3.94: move-to-local menu (fig1: panel x501..1250px =
    // 250pt wide, 本地相册 header row, album rows, 选择 row).
    if ([menu.title isEqualToString:@"本地相册"])
        _localMoveMenu = YES;
    _anchorRect = [anchor convertRect:anchor.bounds toView:win];
    _growUp = CGRectGetMidY(_anchorRect) > win.bounds.size.height / 2;
    self.backgroundColor = [UIColor clearColor];
    // v3.49: frosted backdrop over the whole grid, alpha synced
    // with the menu morph in show/dismissThen:.
    _backdrop = LABackdropBlurView();
    _backdrop.frame = self.bounds;
    _backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
    _backdrop.userInteractionEnabled = NO;
    [self addSubview:_backdrop];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(backgroundTapped:)];
    tap.cancelsTouchesInView = NO;
    [self addGestureRecognizer:tap];
    _panel = [[UIView alloc] init];
    _panel.layer.shadowColor = [UIColor blackColor].CGColor;
    _panel.layer.shadowOpacity =
        LAAppearanceIsDark(nil) ? 0.35 : 0.12; // v3.59 light value; v4.62 dark needs more to read
    _panel.layer.shadowRadius = 24;
    _panel.layer.shadowOffset = CGSizeMake(0, 8);
    [self addSubview:_panel];
    // v3.55 corner radius re-measured against the system menu
    // (fig1): bottom-right border trace (right edge x798 flat to
    // y2680, insets 4/9/17/30/52px at 73/58/43/28/13px above
    // the y2768 bottom) fits a ~114px = 38pt continuous corner,
    // not 24pt. Fig2's own trace fits its 24pt. Curve type is
    // continuous (kCACornerCurveContinuous, set by the factory).
    UIVisualEffectView *glass = LAGlassView(38, NO);
    glass.tag = 77;
    glass.layer.borderWidth = 0.5;
    // v3.59: same as sidebar panel border. v4.62: dynamic --
    // white 0.28 light (unchanged), white 0.22 dark; the glass
    // subclass re-resolves the CGColor snapshot on trait flips.
    LASetDynamicBorderColor(glass, LADynamicColor(
        [UIColor colorWithWhite:1 alpha:0.28],
        [UIColor colorWithWhite:1 alpha:0.22]));
    [_panel addSubview:glass];
    _scroll = [[UIScrollView alloc] init];
    _scroll.showsVerticalScrollIndicator = NO;
    _scroll.alwaysBounceVertical = NO;
    [_panel addSubview:_scroll];
    _content = [[UIView alloc] init];
    [_scroll addSubview:_content];
    return self;
}
// v3.60: menu backdrop must cover the whole screen with the
// exact sidebar parameters. It already used the shared factory,
// but the wash subview was created at zero frame and only
// autoresized; if that delta never landed, the menu got blur
// without the white wash and read darker than the sidebar.
// Pin backdrop + wash to full bounds on every layout pass.
// v4.62: rows/separators use dynamic UIColors (auto-flip);
// only the panel shadow needs a trait-driven value.
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (previous.userInterfaceStyle !=
        self.traitCollection.userInterfaceStyle)
        _panel.layer.shadowOpacity =
            LAAppearanceIsDark(self.traitCollection) ? 0.35 : 0.12;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _backdrop.frame = self.bounds;
    for (UIView *sub in _backdrop.contentView.subviews)
        if (sub.tag == 58) sub.frame = _backdrop.bounds;
}
- (void)backgroundTapped:(UITapGestureRecognizer *)g {
    if (!CGRectContainsPoint(_panel.frame, [g locationInView:self]))
        [self dismissThen:nil];
}
// Flatten inline groups into rows + separator markers (NSNull).
- (void)flatten:(NSArray<UIMenuElement *> *)children
           into:(NSMutableArray *)rows top:(BOOL)top {
    BOOL first = YES;
    for (UIMenuElement *el in children) {
        if ([el isKindOfClass:[UIMenu class]] &&
            (((UIMenu *)el).options & UIMenuOptionsDisplayInline)) {
            if (!top || !first) [rows addObject:[NSNull null]];
            // v3.91: a palette group stays one row marker; its
            // children render as equal columns (fig2 top row),
            // not flattened into full-width rows.
            if (LAIsPaletteMenu((UIMenu *)el)) {
                [rows addObject:el];
                first = NO;
                continue;
            }
            if (((UIMenu *)el).title.length)
                [rows addObject:el]; // section-header marker
            [self flatten:((UIMenu *)el).children into:rows top:NO];
        } else {
            [rows addObject:el];
        }
        first = NO;
    }
}
// v3.93: measured submenu geometry only below the top
// level; the top level matches the grid ... menu (252 wide).
- (BOOL)selSub {
    return (_selectionMenu && _stack.count > 1) || _localMoveMenu;
}
- (CGFloat)menuWidth { return [self selSub] ? 250 : 252; }
- (CGFloat)buildRows {
    for (UIView *v in [_content.subviews copy]) [v removeFromSuperview];
    UIMenu *menu = _stack.lastObject;
    NSMutableArray *rows = [NSMutableArray array];
    [self flatten:menu.children into:rows top:YES];
    // System UIMenu anchored below the button displays children
    // reversed (first child nearest the anchor); match it.
    if (_growUp) {
        rows = [[rows reverseObjectEnumerator] allObjects].mutableCopy;
        // A titled group's header marker lands at the end of
        // its segment after reversing; move it back to the
        // segment start (v3.92 最近项目 header).
        for (NSInteger i = (NSInteger)rows.count - 1; i >= 0; i--) {
            id it = rows[i];
            if (![it isKindOfClass:[UIMenu class]] ||
                LAIsPaletteMenu((UIMenu *)it) ||
                !((UIMenu *)it).title.length ||
                !(((UIMenu *)it).options &
                  UIMenuOptionsDisplayInline)) continue;
            NSInteger start = i;
            while (start > 0 &&
                   ![rows[start - 1] isKindOfClass:[NSNull class]])
                start--;
            if (start != i) {
                [rows removeObjectAtIndex:i];
                [rows insertObject:it atIndex:start];
            }
        }
    }
    // v3.92 measured (1320x2868, px/3=pt): panel x343..1094
    // = 250pt wide; palette section 69, single-row groups 58,
    // submenu header 58, simple rows 38, subtitle rows 54,
    // group padding 11/9 around separators, separator inset
    // 25. Other menus keep w252/y6.
    CGFloat w = [self menuWidth];
    CGFloat y = [self selSub] ? 0 : 6;
    if (_stack.count > 1 || (_localMoveMenu && menu.title.length)) {
        CGFloat bh = [self selSub] ? 58 : 38;
        UIButton *back = [self rowButtonHeight:bh];
        back.frame = CGRectMake(0, y, w, bh);
        if ([self selSub]) {
            // Fig2 header: submenu icon + title + chevron.down
            // at the right (centre ~220pt), tap returns.
            [self fillRow:back title:menu.title ?: @""
                     icon:menu.image subtitle:nil checked:NO
              destructive:NO chevron:NO mark:@"chevron.down"];
        } else {
            [self fillRow:back title:menu.title ?: @""
                     icon:[UIImage systemImageNamed:@"chevron.left"]
                 subtitle:nil checked:NO destructive:NO chevron:NO];
        }
        [back addTarget:self
                 action:_stack.count > 1 ? @selector(backTapped)
                                         : @selector(headerTapped)
            forControlEvents:UIControlEventTouchUpInside];
        [_content addSubview:back];
        y += bh;
        [self addSeparatorAtY:y width:w];
        y += [self selSub] ? 11 : 9;
    }
    for (id item in rows) {
        if ([item isKindOfClass:[NSNull class]]) {
            if ([self selSub]) {
                y += 9;
                [self addSeparatorAtY:y width:w];
                y += 11;
            } else {
                y += 4;
                [self addSeparatorAtY:y width:w];
                y += 5;
            }
            continue;
        }
        // v3.92 section header (最近项目): glyph x29, 13pt,
        // 45pt tall below the separator.
        if ([item isKindOfClass:[UIMenu class]] &&
            !LAIsPaletteMenu((UIMenu *)item) &&
            ((UIMenu *)item).title.length &&
            (((UIMenu *)item).options &
             UIMenuOptionsDisplayInline)) {
            UILabel *hd = [[UILabel alloc] initWithFrame:
                CGRectMake(29, y + 14, w - 58, 18)];
            hd.text = ((UIMenu *)item).title;
            hd.font = [UIFont systemFontOfSize:13];
            hd.textColor = [UIColor secondaryLabelColor];
            [_content addSubview:hd];
            y += 45;
            continue;
        }
        UIMenuElement *el = item;
        // v3.91 palette row: icon over label, equal columns,
        // measured from fig2 (top section ~72pt in a 252pt
        // panel; glyph ~24pt, label 15pt, centres at sixths).
        if ([el isKindOfClass:[UIMenu class]] &&
            LAIsPaletteMenu((UIMenu *)el)) {
            NSArray<UIMenuElement *> *cols = ((UIMenu *)el).children;
            CGFloat ph = 76;
            // Measured column centres 46/125/203 in a 250
            // panel: 78pt columns with 8pt side margins.
            CGFloat cw = cols.count ? w / cols.count : w;
            CGFloat cx0 = 0;
            for (NSUInteger ci = 0; ci < cols.count; ci++) {
                UIMenuElement *cel = cols[ci];
                UIAction *cact = [cel isKindOfClass:[UIAction class]]
                    ? (UIAction *)cel : nil;
                UIButton *col = [self rowButtonHeight:ph];
                col.frame = CGRectMake(cx0 + ci * cw, y, cw, ph);
                BOOL cdis = cact && (cact.attributes &
                    UIMenuElementAttributesDisabled);
                BOOL cdes = cact && (cact.attributes &
                    UIMenuElementAttributesDestructive);
                UIColor *cfg = cdes ? [UIColor systemRedColor]
                                    : [UIColor labelColor];
                if (cel.image) {
                    UIImageView *iv = [[UIImageView alloc] initWithImage:
                        [cel.image imageWithRenderingMode:
                            UIImageRenderingModeAlwaysTemplate]];
                    iv.tintColor = cfg;
                    iv.contentMode = UIViewContentModeScaleAspectFit;
                    CGFloat isz = 26;
                    iv.frame = CGRectMake((cw - isz) / 2,
                        12, isz, isz);
                    iv.userInteractionEnabled = NO;
                    [col addSubview:iv];
                }
                UILabel *t = [[UILabel alloc] initWithFrame:
                    CGRectMake(2, 44, cw - 4, 20)];
                t.text = cel.title;
                t.font = [UIFont systemFontOfSize:15];
                t.textColor = cfg;
                t.textAlignment = NSTextAlignmentCenter;
                t.userInteractionEnabled = NO;
                [col addSubview:t];
                col.enabled = !cdis;
                col.alpha = cdis ? 0.35 : 1.0;
                col.accessibilityLabel = cel.title;
                objc_setAssociatedObject(col, @selector(rowTapped:),
                    cel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [col addTarget:self action:@selector(rowTapped:)
                    forControlEvents:UIControlEventTouchUpInside];
                [_content addSubview:col];
            }
            y += ph;
            continue;
        }
        BOOL isMenu = [el isKindOfClass:[UIMenu class]];
        UIAction *act = isMenu ? nil : (UIAction *)el;
        NSString *subtitle = isMenu ? ((UIMenu *)el).subtitle
                                    : act.subtitle;
        CGFloat h = subtitle.length ? 54 : 38;
        UIButton *row = [self rowButtonHeight:h];
        row.frame = CGRectMake(0, y, w, h);
        BOOL destructive = act &&
            (act.attributes & UIMenuElementAttributesDestructive);
        BOOL disabled = act &&
            (act.attributes & UIMenuElementAttributesDisabled);
        [self fillRow:row title:el.title icon:el.image
             subtitle:subtitle
              checked:(act && act.state == UIMenuElementStateOn)
          destructive:destructive chevron:isMenu];
        row.enabled = !disabled;
        row.alpha = disabled ? 0.35 : 1.0;
        objc_setAssociatedObject(row, @selector(rowTapped:), el,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [row addTarget:self action:@selector(rowTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [_content addSubview:row];
        y += h;
    }
    y += [self selSub] ? 0 : 6;
    // v3.57: single-row system menu measured 175px = 58pt tall
    // with capsule ends (right-edge trace fits R = h/2 = 29pt
    // semicircle exactly). Pad short menus to 58, rows centred,
    // so the capped radius matches that arc, not a smaller one.
    if (y < 58) {
        CGFloat dy = (58 - y) / 2;
        for (UIView *v in _content.subviews) {
            CGRect f = v.frame;
            f.origin.y += dy;
            v.frame = f;
        }
        y = 58;
    }
    _content.frame = CGRectMake(0, 0, w, y);
    _scroll.contentSize = CGSizeMake(w, y);
    return y;
}
- (UIButton *)rowButtonHeight:(CGFloat)h {
    LAFeedbackButton *b = [[LAFeedbackButton alloc] init];
    b.highlightOnly = YES;
    b.layer.cornerRadius = 16;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    b.clipsToBounds = YES;
    return b;
}
- (void)addSeparatorAtY:(CGFloat)y width:(CGFloat)w {
    CGFloat inset = [self selSub] ? 25 : 20;
    UIView *sep = [[UIView alloc]
        initWithFrame:CGRectMake(inset, y, w - inset * 2, 0.5)];
    sep.backgroundColor =
        [[UIColor labelColor] colorWithAlphaComponent:0.14];
    [_content addSubview:sep];
}
- (void)fillRow:(UIButton *)row title:(NSString *)title
           icon:(UIImage *)icon subtitle:(NSString *)subtitle
        checked:(BOOL)checked destructive:(BOOL)destructive
        chevron:(BOOL)chevron {
    [self fillRow:row title:title icon:icon subtitle:subtitle
          checked:checked destructive:destructive
          chevron:chevron mark:nil];
}
- (void)fillRow:(UIButton *)row title:(NSString *)title
           icon:(UIImage *)icon subtitle:(NSString *)subtitle
        checked:(BOOL)checked destructive:(BOOL)destructive
        chevron:(BOOL)chevron mark:(NSString *)markName {
    CGFloat w = [self menuWidth];
    CGFloat h = row.bounds.size.height;
    UIColor *fg = destructive ? [UIColor systemRedColor]
                              : [UIColor labelColor];
    if (icon) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:
            [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        iv.tintColor = fg;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.frame = CGRectMake(28, (h - 20) / 2, 20, 20);
        iv.userInteractionEnabled = NO;
        [row addSubview:iv];
    }
    UILabel *t = [[UILabel alloc] initWithFrame:
        CGRectMake(61, subtitle.length ? 8 : (h - 20) / 2,
                   w - 61 - 40, 20)];
    t.text = title;
    t.font = [UIFont systemFontOfSize:15];
    t.textColor = fg;
    t.userInteractionEnabled = NO;
    [row addSubview:t];
    if (subtitle.length) {
        UILabel *s = [[UILabel alloc] initWithFrame:
            CGRectMake(61, 30, w - 61 - 40, 18)];
        s.text = subtitle;
        s.font = [UIFont systemFontOfSize:13];
        s.textColor = [UIColor secondaryLabelColor];
        s.userInteractionEnabled = NO;
        [row addSubview:s];
    }
    NSString *mark = markName ?: (checked ? @"checkmark"
                             : (chevron ? @"chevron.right" : nil));
    if (mark) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:
            [[UIImage systemImageNamed:mark]
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        iv.tintColor = [UIColor secondaryLabelColor];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.frame = CGRectMake(w - 38, (h - 14) / 2, 14, 14);
        iv.userInteractionEnabled = NO;
        [row addSubview:iv];
    }
}
- (CGRect)finalFrameForHeight:(CGFloat)h {
    CGSize win = self.bounds.size;
    CGFloat w = [self menuWidth];
    CGFloat maxH = win.height * 0.72;
    h = MIN(h, maxH);
    CGFloat x = MIN(MAX(CGRectGetMinX(_anchorRect) - 5, 12),
                    win.width - w - 12);
    CGFloat y = _growUp ? CGRectGetMaxY(_anchorRect) - 4 - h
                        : CGRectGetMinY(_anchorRect) + 4;
    y = MIN(MAX(y, 12), win.height - h - 12);
    return CGRectMake(x, y, w, h);
}
- (void)layoutPanel:(CGRect)frame {
    _panel.frame = frame;
    UIVisualEffectView *glass = [_panel viewWithTag:77];
    glass.frame = _panel.bounds;
    // v3.55: corner radius morphs with the panel -- anchor
    // button radius (half its short side) at the button frame,
    // 38pt continuous at the menu frame, interpolated by width
    // progress. Set inside the caller's animation block so the
    // radius springs in sync with the frame, both directions.
    CGFloat anchorR = MIN(_anchorRect.size.width,
                          _anchorRect.size.height) / 2;
    CGFloat span = MAX([self menuWidth] -
                       _anchorRect.size.width, 1);
    CGFloat t = MIN(MAX((frame.size.width - _anchorRect.size.width)
                        / span, 0), 1);
    CGFloat radius = anchorR + (38 - anchorR) * t;
    // v3.57: cap at half the panel height -- a single-row menu
    // is 50pt tall, and radius 38 > 25 pinched both ends into
    // points. Capping per layout pass keeps the morph in sync
    // for every row count (tall menus still reach 38).
    radius = MIN(radius, frame.size.height / 2);
    glass.layer.cornerRadius = radius;
    glass.layer.cornerCurve = kCACornerCurveContinuous;
    glass.contentView.layer.cornerRadius = radius;
    glass.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    _panel.layer.shadowPath =
        [UIBezierPath bezierPathWithRoundedRect:_panel.bounds
                                   cornerRadius:radius].CGPath;
    _scroll.frame = _panel.bounds;
}
- (void)show {
    UIWindow *win = _anchor.window;
    if (!win) return;
    [win addSubview:self];
    _anchor.hidden = YES; // morph: button becomes the menu
    // v3.60: full-screen frost, same as sidebar -- force frame,
    // wash pin and blur re-apply at final bounds before fading
    // in, so material/wash/fraction/brightness match exactly.
    self.frame = win.bounds;
    [self layoutSubviews];
    if (!UIAccessibilityIsReduceTransparencyEnabled())
        LAApplyBackdropBlur(_backdrop);
    LASetBackdropFrosted(_backdrop, YES); // v3.53: heal scrub fraction
    [self layoutSubviews];
    CGFloat h = [self buildRows];
    CGRect final = [self finalFrameForHeight:h];
    // Morph out of the anchor: start at the button rect (rows
    // clipped inside), spring to the menu frame.
    CGRect start = _anchorRect;
    start.size.width = MAX(start.size.width, 44);
    start.size.height = MAX(start.size.height, 44);
    [self layoutPanel:start];
    _content.alpha = 0;
    LAHapticLight();
    [UIView animateWithDuration:0.42 delay:0
        usingSpringWithDamping:0.82 initialSpringVelocity:0.4
        options:UIViewAnimationOptionAllowUserInteraction
        animations:^{ [self layoutPanel:final]; } completion:nil];
    [UIView animateWithDuration:0.22 delay:0.08 options:0
        animations:^{ self->_content.alpha = 1; } completion:nil];
    [UIView animateWithDuration:0.38 delay:0
        options:UIViewAnimationOptionCurveEaseOut
        animations:^{ self->_backdrop.alpha = 1; } completion:nil];
}
- (void)relayoutAnimated {
    CGFloat h = [self buildRows];
    CGRect final = [self finalFrameForHeight:h];
    [UIView animateWithDuration:0.36 delay:0
        usingSpringWithDamping:0.86 initialSpringVelocity:0
        options:UIViewAnimationOptionAllowUserInteraction
        animations:^{ [self layoutPanel:final]; } completion:nil];
}
- (void)headerTapped { [self dismissThen:nil]; }
- (void)backTapped {
    if (_stack.count > 1) [_stack removeLastObject];
    [self relayoutAnimated];
}
- (void)rowTapped:(UIButton *)row {
    UIMenuElement *el = objc_getAssociatedObject(row,
                                                 @selector(rowTapped:));
    if ([el isKindOfClass:[UIMenu class]]) {
        [_stack addObject:(UIMenu *)el];
        [self relayoutAnimated];
        return;
    }
    UIAction *act = (UIAction *)el;
    UIButton *anchor = _anchor;
    [self dismissThen:^{
        [act performWithSender:anchor target:nil];
    }];
}
- (void)dismissThen:(void (^)(void))done {
    if (_dismissing) return;
    _dismissing = YES;
    CGRect start = _anchorRect;
    start.size.width = MAX(start.size.width, 44);
    start.size.height = MAX(start.size.height, 44);
    [UIView animateWithDuration:0.30 delay:0
        options:UIViewAnimationOptionCurveEaseIn
        animations:^{
            self->_content.alpha = 0;
            self->_backdrop.alpha = 0;
        } completion:nil];
    [UIView animateWithDuration:0.34 delay:0
        usingSpringWithDamping:0.88 initialSpringVelocity:0
        options:UIViewAnimationOptionAllowUserInteraction
        animations:^{ [self layoutPanel:start]; }
        completion:^(BOOL finished) {
            self->_anchor.hidden = NO;
            [self removeFromSuperview];
            if (done) done();
        }];
}
@end

@implementation LAGlassMenuPresenter
+ (instancetype)shared {
    static LAGlassMenuPresenter *p;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ p = [[LAGlassMenuPresenter alloc] init]; });
    return p;
}
- (void)buttonTapped:(UIButton *)button {
    if (!button.menu || !button.window) return;
    LAGlassMenuOverlay *o =
        [[LAGlassMenuOverlay alloc] initWithMenu:button.menu
                                          anchor:button];
    [o show];
}
@end

// Clear mode: intercept the tap and draw the clear-glass menu
// over the frosted backdrop (v3.49; backdrop only in clear
// mode per user). Regular mode: system UIMenu, untouched.
static void LAUpdateMenuMode(UIButton *button) {
    if (!button) return;
    LAApplyMenuAppearance(button);
    BOOL clear = [LAAppSettings sharedSettings].glassStyle == 0;
    [button removeTarget:[LAGlassMenuPresenter shared]
                  action:@selector(buttonTapped:)
        forControlEvents:UIControlEventTouchUpInside];
    if (clear) {
        button.showsMenuAsPrimaryAction = NO;
        [button addTarget:[LAGlassMenuPresenter shared]
                   action:@selector(buttonTapped:)
         forControlEvents:UIControlEventTouchUpInside];
    } else {
        button.showsMenuAsPrimaryAction = YES;
    }
}

void LAAttachSystemMenu(UIButton *button, UIMenu *menu) {
    if (!button || !menu) return;
    LAObserveGlassStyle();
    [LAMenuButtons() addObject:button];
    button.menu = menu;
    LAUpdateMenuMode(button); // v3.49 sets showsMenuAsPrimaryAction=NO
}
void LADetachSystemMenu(UIButton *button) {
    if (!button) return;
    [LAMenuButtons() removeObject:button];
    [button removeTarget:[LAGlassMenuPresenter shared]
                  action:@selector(buttonTapped:)
        forControlEvents:UIControlEventTouchUpInside];
    button.menu = nil;
    button.showsMenuAsPrimaryAction = NO;
}

@interface LAAnchoredConfirmVC : UIViewController <UIPopoverPresentationControllerDelegate>
@property (nonatomic, copy) NSString *confirmTitle;
@property (nonatomic, copy) NSString *confirmMessage;
@property (nonatomic, copy) NSString *destructiveTitle;
@property (nonatomic, copy) void (^confirmHandler)(void);
@end
@implementation LAAnchoredConfirmVC
- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:
    (UIPresentationController *)controller {
    return UIModalPresentationNone;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    CGFloat w = self.preferredContentSize.width;
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 16, w - 40, 26)];
    title.text = self.confirmTitle;
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
    [self.view addSubview:title];
    UILabel *msg = [[UILabel alloc] initWithFrame:CGRectMake(20, 46, w - 40, 42)];
    msg.text = self.confirmMessage;
    msg.font = [UIFont systemFontOfSize:14];
    msg.textColor = [UIColor secondaryLabelColor];
    msg.numberOfLines = 2;
    [self.view addSubview:msg];
    UIButton *del = [[LAFeedbackButton alloc]
        initWithFrame:CGRectMake(16, 96, w - 32, 50)];
    del.backgroundColor = [UIColor tertiarySystemFillColor];
    del.layer.cornerRadius = 25;
    del.layer.cornerCurve = kCACornerCurveContinuous;
    del.clipsToBounds = YES;
    [del setTitle:self.destructiveTitle forState:UIControlStateNormal];
    [del setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    del.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [del addTarget:self action:@selector(confirmTapped)
  forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:del];
}
- (void)confirmTapped {
    void (^handler)(void) = self.confirmHandler;
    [self dismissViewControllerAnimated:YES completion:^{
        if (handler) handler();
    }];
}
@end

void LAPresentAnchoredConfirm(UIButton *button, UIViewController *presenter,
                              NSString *title, NSString *message,
                              NSString *destructiveTitle,
                              void (^handler)(void)) {
    LAPresentAnchoredConfirmRect(button, button.bounds, presenter,
                                 title, message, destructiveTitle, handler);
}
void LAPresentAnchoredConfirmRect(UIView *sourceView, CGRect sourceRect,
                              UIViewController *presenter,
                              NSString *title, NSString *message,
                              NSString *destructiveTitle,
                              void (^handler)(void)) {
    if (!sourceView || !presenter) return;
    LAAnchoredConfirmVC *vc = [[LAAnchoredConfirmVC alloc] init];
    vc.confirmTitle = title;
    vc.confirmMessage = message;
    vc.destructiveTitle = destructiveTitle;
    vc.confirmHandler = handler;
    vc.preferredContentSize = CGSizeMake(280, 162);
    vc.modalPresentationStyle = UIModalPresentationPopover;
    UIPopoverPresentationController *pop = vc.popoverPresentationController;
    pop.sourceView = sourceView;
    pop.sourceRect = sourceRect;
    pop.permittedArrowDirections = UIPopoverArrowDirectionDown;
    pop.delegate = vc;
    [presenter presentViewController:vc animated:YES completion:nil];
}

@interface LAProgressHUD ()
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIProgressView *bar;
@property (nonatomic, strong) UIButton *cancelBtn;
@property (nonatomic, copy) void (^onCancel)(void);
@end
@implementation LAProgressHUD
+ (instancetype)showOn:(UIView *)host title:(NSString *)title
                cancel:(void (^)(void))cancel {
    if (!host) return nil;
    LAProgressHUD *hud = [[LAProgressHUD alloc] init];
    hud.frame = host.bounds;
    hud.autoresizingMask = UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;
    hud.backgroundColor = [[UIColor blackColor]
        colorWithAlphaComponent:0.25];
    hud.onCancel = cancel;
    UIVisualEffectView *card = LAGlassView(24, NO);
    card.tag = 77;
    [hud addSubview:card];
    hud.titleLabel = [[UILabel alloc] init];
    hud.titleLabel.text = title;
    hud.titleLabel.font = [UIFont systemFontOfSize:16
        weight:UIFontWeightSemibold];
    hud.titleLabel.textColor = [UIColor labelColor];
    hud.titleLabel.textAlignment = NSTextAlignmentCenter;
    [card.contentView addSubview:hud.titleLabel];
    hud.bar = [[UIProgressView alloc]
        initWithProgressViewStyle:UIProgressViewStyleDefault];
    hud.bar.progressTintColor = [UIColor systemBlueColor];
    [card.contentView addSubview:hud.bar];
    hud.detailLabel = [[UILabel alloc] init];
    hud.detailLabel.text = @"0%";
    hud.detailLabel.font = [UIFont monospacedDigitSystemFontOfSize:14
        weight:UIFontWeightMedium];
    hud.detailLabel.textColor = [UIColor secondaryLabelColor];
    hud.detailLabel.textAlignment = NSTextAlignmentCenter;
    [card.contentView addSubview:hud.detailLabel];
    if (cancel) {
        hud.cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [hud.cancelBtn setTitle:@"取消" forState:UIControlStateNormal];
        hud.cancelBtn.titleLabel.font = [UIFont systemFontOfSize:15
            weight:UIFontWeightMedium];
        __weak LAProgressHUD *weakHud = hud;
        [hud.cancelBtn addAction:[UIAction
            actionWithHandler:^(__kindof UIAction *a) {
                void (^cb)(void) = weakHud.onCancel;
                [weakHud dismiss];
                if (cb) cb();
            }] forControlEvents:UIControlEventTouchUpInside];
        [card.contentView addSubview:hud.cancelBtn];
    }
    [host addSubview:hud];
    [hud setNeedsLayout];
    return hud;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    UIView *card = [self viewWithTag:77];
    CGFloat w = MIN(300, self.bounds.size.width - 64);
    CGFloat h = self.cancelBtn ? 168 : 128;
    card.frame = CGRectMake((self.bounds.size.width - w) / 2,
        (self.bounds.size.height - h) / 2, w, h);
    self.titleLabel.frame = CGRectMake(16, 20, w - 32, 24);
    self.bar.frame = CGRectMake(24, 62, w - 48, 4);
    self.detailLabel.frame = CGRectMake(16, 76, w - 32, 22);
    self.cancelBtn.frame = CGRectMake((w - 88) / 2, 108, 88, 44);
}
- (void)update:(double)fraction detail:(NSString *)detail {
    double f = MAX(0, MIN(1, fraction));
    dispatch_async(dispatch_get_main_queue(), ^{
        self.bar.progress = (float)f;
        self.detailLabel.text = detail.length ? detail
            : [NSString stringWithFormat:@"%d%%", (int)llround(f * 100)];
    });
}
- (void)dismiss {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self removeFromSuperview];
    });
}
@end

void LAShowToast(UIView *host, NSString *text) {
    if (!host) return;
    UIVisualEffectView *glass = LAGlassView(18, NO);
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    LALabelDynamic(label, UIFontTextStyleSubheadline);
    label.textColor = [UIColor labelColor];
    label.textAlignment = NSTextAlignmentCenter;
    [glass.contentView addSubview:label];
    CGFloat w = MIN(host.bounds.size.width - 48,
                    [text sizeWithAttributes:@{NSFontAttributeName: label.font}].width + 36);
    CGFloat y = host.bounds.size.height - host.safeAreaInsets.bottom - 120;
    glass.frame = CGRectMake((host.bounds.size.width - w) / 2, y, w, 36);
    label.frame = glass.bounds;
    glass.transform = CGAffineTransformMakeTranslation(0, 12);
    [host addSubview:glass];
    LAAnimateSpring(0.3, 0.84, 0.3, ^{
        glass.transform = CGAffineTransformIdentity;
    }, nil);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LAAnimateSpring(0.22, 0.92, 0, ^{
            glass.transform = CGAffineTransformMakeTranslation(0, 10);
        }, ^(BOOL done) { [glass removeFromSuperview]; });
    });
}

UIImage *LAResizedImage(UIImage *image, CGSize size) {
    if (!image) return nil;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGFloat scale = MAX(size.width / image.size.width, size.height / image.size.height);
        CGSize drawn = CGSizeMake(image.size.width * scale, image.size.height * scale);
        [image drawInRect:CGRectMake((size.width - drawn.width) / 2,
                                     (size.height - drawn.height) / 2,
                                     drawn.width, drawn.height)];
    }];
}

NSString *LAFormatBytes(long long bytes) {
    // HashPhotos-style badge text: 205 kB, 616 kB, 5.9 MB, 4 MB.
    double b = (double)bytes;
    NSArray *units = @[@"B", @"kB", @"MB", @"GB"];
    NSInteger u = 0;
    while (b >= 1000 && u < 3) { b /= 1000; u++; }
    if (u == 0) return [NSString stringWithFormat:@"%lld B", bytes];
    if (b >= 100 || fabs(b - llround(b)) < 0.05)
        return [NSString stringWithFormat:@"%.0f %@", b, units[u]];
    return [NSString stringWithFormat:@"%.1f %@", b, units[u]];
}
NSString *LAFormatDuration(double seconds) {
    NSInteger s = (NSInteger)llround(seconds);
    if (s >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld",
                           (long)(s / 3600), (long)((s % 3600) / 60), (long)(s % 60)];
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(s / 60), (long)(s % 60)];
}
NSString *LAFormatDate(double timestamp) {
    if (timestamp <= 0) return @"—";
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"yyyy-MM-dd HH:mm";
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}
NSString *LAFormatCount(NSUInteger count) {
    NSNumberFormatter *f = [[NSNumberFormatter alloc] init];
    f.numberStyle = NSNumberFormatterDecimalStyle;
    return [f stringFromNumber:@(count)] ?: [NSString stringWithFormat:@"%lu", (unsigned long)count];
}

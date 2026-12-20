#import "LAUI.h"
#import "LAAppSettings.h"
#import <objc/runtime.h>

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
static const void *kLAGlassSymbolKey = &kLAGlassSymbolKey;
static const void *kLAGlassPointSizeKey = &kLAGlassPointSizeKey;

static UIVisualEffect *LAGlassEffect(BOOL interactive) {
    NSInteger style = LAGlassEffectStyle();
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
                    [glass setValue:[UIColor colorWithWhite:1.0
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
    BOOL dark = [LAAppSettings sharedSettings].appearance == 2;
    if (!dark && button.window &&
        button.window.traitCollection.userInterfaceStyle ==
            UIUserInterfaceStyleDark)
        dark = YES;
    for (UIView *v = button.superview; v && !dark; v = v.superview) {
        if (v.overrideUserInterfaceStyle == UIUserInterfaceStyleDark)
            dark = YES;
    }
    button.overrideUserInterfaceStyle =
        (clear && !dark) ? UIUserInterfaceStyleLight
                         : UIUserInterfaceStyleUnspecified;
}
static NSHashTable *LAMenuButtons(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}

static NSInteger LALastGlassStyle = -1;
static void LARefreshGlassStyle(void) {
    NSInteger style = LAGlassEffectStyle();
    if (style == LALastGlassStyle) return;
    LALastGlassStyle = style;
    BOOL reduce = UIAccessibilityIsReduceTransparencyEnabled();
    for (UIVisualEffectView *v in [LAGlassViews() allObjects]) {
        if (reduce) {
            v.effect = nil;
            v.backgroundColor = [UIColor secondarySystemBackgroundColor];
        } else {
            BOOL interactive = [objc_getAssociatedObject(
                v, kLAGlassInteractiveKey) boolValue];
            v.backgroundColor = [UIColor clearColor];
            v.effect = LAGlassEffect(interactive);
        }
    }
    for (UIButton *b in [LAMenuButtons() allObjects])
        LAApplyMenuAppearance(b);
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
UIVisualEffectView *LAGlassViewStyled(CGFloat radius, BOOL interactive, NSInteger style) {
    (void)style;
    LAObserveGlassStyle();
    UIVisualEffectView *v;
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        v = [[UIVisualEffectView alloc] initWithEffect:nil];
        v.backgroundColor = [UIColor secondarySystemBackgroundColor];
        v.layer.borderWidth = 0.5;
        v.layer.borderColor = [UIColor separatorColor].CGColor;
    } else {
        v = [[UIVisualEffectView alloc] initWithEffect:LAGlassEffect(interactive)];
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
    [LAGlassViews() addObject:v];
    return v;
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
void LAAttachSystemMenu(UIButton *button, UIMenu *menu) {
    if (!button || !menu) return;
    LAObserveGlassStyle();
    LAApplyMenuAppearance(button);
    [LAMenuButtons() addObject:button];
    button.menu = menu;
    button.showsMenuAsPrimaryAction = YES;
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

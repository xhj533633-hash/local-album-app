#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Liquid Glass functional layer (HIG materials.md / liquid-glass.md):
// native UIGlassEffect (regular) on iOS 26+ via runtime reflection
// (old SDK has no symbol), ultra-thin material below, opaque
// semantic background when Reduce Transparency is on. Tint is kept
// at alpha 0.06 so refraction/highlight edge carries the material
// (user preference: glass must stay clear, not milky).
// v4.62 dark appearance: dynamic colour with the light value
// pinned to the exact pre-dark colour (light pixels unchanged),
// dark value chosen for the dark trait. For CGColor borders use
// LASetDynamicBorderColor: a dynamic colour's CGColor is a
// snapshot and does not follow trait changes on its own.
UIColor *LADynamicColor(UIColor *light, UIColor *dark);
void LASetDynamicBorderColor(UIView *view, UIColor *dynamicColor);
UIVisualEffectView *LAGlassView(CGFloat radius, BOOL interactive);
// style arg is legacy; v3.46 the global la_glass_style switch
// (0 clear default / 1 regular) drives every glass surface.
UIVisualEffectView *LAGlassViewStyled(CGFloat radius, BOOL interactive, NSInteger style);
// v4.26: forced regular liquid glass, ignoring the global
// clear/regular switch (selection bottom bar: clear glass over
// the white grid footer rendered pure white, benchmark bar is
// regular glass with grey tone + shadow). Refresh keeps it
// regular when the switch toggles.
UIVisualEffectView *LAGlassViewRegular(CGFloat radius, BOOL interactive);
// v3.49 backdrop frost: whole-grid blur + light wash shown while
// the sidebar / "..." menu is open, so clear-glass panels and
// dark text stay readable over busy thumbnails. Caller drives
// alpha 0->1 in sync with the panel/menu animation.
UIVisualEffectView *LABackdropBlurView(void);
// Frosted only in clear-glass mode (user 2026-12-20); regular
// mode keeps the old plain light dim. Safe to call per frame.
void LASetBackdropFrosted(UIVisualEffectView *view, BOOL frosted);

// Fill surface for controls that sit ON glass (segment capsule,
// sidebar bottom buttons, viewer chips): no second glass layer.
UIView *LAFillView(CGFloat radius);

// SF Symbol with consistent weight; falls back if a newer symbol
// name is unavailable on the running OS.
UIImage * _Nullable LASymbolImage(NSString *symbol, CGFloat pointSize);
// UIButton with official press feedback (spring micro-shrink).
@interface LAFeedbackButton : UIButton
// Extra hit area (pt per side) WITHOUT growing the frame:
// menu anchors must keep frame == visible circle or the system
// menu morph uses the oversized square bounds as its source
// rect and leaves a square ring after dismissal (v2.2).
@property (nonatomic) CGFloat hitSlop;
// Menu/list rows: native highlight background, no scale (HIG:
// rows highlight, buttons shrink).
@property (nonatomic) BOOL highlightOnly;
// YES when the button carries the system glass configuration
// itself (v3.30): the glass is part of the button, so a system
// menu morphs out of the visible circle instead of leaving a
// separate glass sibling sitting still behind the menu.
@property (nonatomic) BOOL nativeGlass;
@end
// Put the system glass material ON the button (iOS 26
// UIButtonConfiguration glass via reflection; old SDK has no
// symbol). Returns NO below iOS 26 / on failure -- caller keeps
// its separate glass sibling as the fallback appearance.
BOOL LAApplyNativeGlassButton(UIButton *button, NSString *symbol,
                              CGFloat pointSize);
void LAHapticLight(void);
void LAHapticSelection(void);
UIButton *LAIconButton(NSString *symbol, UIColor *tint);
UIButton *LAIconButtonSized(NSString *symbol, UIColor *tint, CGFloat pointSize);
void LAIconButtonSetLabel(UIButton *button, NSString *label);

// Dynamic Type helpers (HIG typography.md: body 17 default, 11 min).
UIFont *LAFont(UIFontTextStyle style);
UIFont *LAFontWeighted(UIFontTextStyle style, UIFontWeight weight);
void LALabelDynamic(UILabel *label, UIFontTextStyle style);

// Official-feel motion (HIG motion.md / menus.md / buttons.md):
// every pop-in/out runs a UIViewPropertyAnimator with
// UISpringTimingParameters (damping 0.86-0.92), menus scale+fade
// from their trigger anchor like the system context menu, and
// Reduce Motion collapses everything to a short fade.
// Returns the animator so callers can interrupt mid-flight and
// capture the presentation value (Emil fluid rules: a grabbed
// animation continues from where it visibly is, never jumps).
UIViewPropertyAnimator *LAAnimateSpring(NSTimeInterval duration, CGFloat damping,
                     CGFloat velocity, void (^animations)(void),
                     void (^ _Nullable completion)(BOOL finished));
// 2D variant: X/Y carry independent initial velocities.
UIViewPropertyAnimator *LAAnimateSpringVelocity(NSTimeInterval duration,
                     CGFloat damping, CGVector velocity,
                     void (^animations)(void),
                     void (^ _Nullable completion)(BOOL finished));
// Pause + stop an animator and sync each view's model frame /
// transform / alpha from its presentationLayer, so a re-grab or
// reversal starts from the visible state.
void LACapturePresentation(UIViewPropertyAnimator * _Nullable animator,
                           NSArray<UIView *> *views);
// Apple fluid formulas (Emil): rubber-band overshoot resistance
// and momentum projection for snap-target decisions.
CGFloat LARubberband(CGFloat overshoot, CGFloat dimension);
CGFloat LAProjectedValue(CGFloat current, CGFloat velocityPerSecond);
// System-native menus only (user rule 2026-12-15: no hand-drawn
// menu cards). Build UIAction/UIMenu trees and attach them to the
// trigger button; the system owns the liquid-glass morph, size,
// position, checkmarks (state), subtitles and submenu navigation.
UIMenuElement *LAMenuAction(NSString *title,
                            NSString * _Nullable icon,
                            NSString * _Nullable subtitle,
                            BOOL checked, BOOL destructive,
                            void (^handler)(void));
UIMenu *LAMenuSubmenu(NSString *title, NSString * _Nullable icon,
                      NSString * _Nullable subtitle,
                      NSArray<UIMenuElement *> *children);
// Inline group (separator-delimited section inside a menu).
UIMenu *LAMenuGroup(NSArray<UIMenuElement *> *children);
// Inline group with a section header (v3.92 最近项目).
UIMenu *LAMenuTitledGroup(NSString *title,
                          NSArray<UIMenuElement *> *children);
// v3.91 palette group: system Photos-style top row (icon over
// label, equal columns) via UIMenuOptionsDisplayAsPalette in
// regular mode; the clear-glass menu renders the same columns.
UIMenu *LAMenuPaletteGroup(NSArray<UIMenuElement *> *children);
void LAAttachSystemMenu(UIButton *button, UIMenu *menu);
// v3.94: selection folder button carries a menu only in the
// system library; detach restores its plain tap elsewhere.
void LADetachSystemMenu(UIButton *button);
// System sheet presentation: page sheet + medium/large detents +
// grabber, so settings/picker/info/dupes ride the official
// interactive sheet transition instead of a custom pop.
void LAConfigureSheet(UIViewController *vc);

// Destructive confirmation as a system popover anchored to its
// trigger button (arrow points at the button, card grows from it,
// tap outside cancels) instead of a centred alert.
void LAPresentAnchoredConfirmRect(UIView *sourceView, CGRect sourceRect,
                              UIViewController *presenter,
                              NSString *title, NSString *message,
                              NSString *destructiveTitle,
                              void (^handler)(void));
void LAPresentAnchoredConfirm(UIButton *button,
                              UIViewController *presenter,
                              NSString *title, NSString *message,
                              NSString *destructiveTitle,
                              void (^handler)(void));

// Short toast pinned above the bottom bar.
void LAShowToast(UIView *host, NSString *text);

// v5.03: export progress HUD (real fraction + percent +
// tappable cancel). Every export path shows one.
@interface LAProgressHUD : UIView
+ (instancetype)showOn:(UIView *)host title:(NSString *)title
                cancel:(void (^)(void))cancel;
- (void)update:(double)fraction detail:(nullable NSString *)detail;
- (void)dismiss;
@end

UIImage *LAResizedImage(UIImage *image, CGSize size);
NSString *LAFormatBytes(long long bytes);   // 5.9 MB / 205 kB style
NSString *LAFormatDuration(double seconds);
NSString *LAFormatDate(double timestamp);
NSString *LAFormatCount(NSUInteger count);  // 2,629 style

NS_ASSUME_NONNULL_END

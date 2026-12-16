#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Liquid Glass functional layer (HIG materials.md / liquid-glass.md):
// native UIGlassEffect (regular) on iOS 26+ via runtime reflection
// (old SDK has no symbol), ultra-thin material below, opaque
// semantic background when Reduce Transparency is on. Tint is kept
// at alpha 0.06 so refraction/highlight edge carries the material
// (user preference: glass must stay clear, not milky).
UIVisualEffectView *LAGlassView(CGFloat radius, BOOL interactive);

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
// Whole-pill/bar menu anchor (v2.69 morph): only this rect
// (the ... slot) responds, so sibling controls over the rest
// of the pill keep their own taps (v2.72). Zero = full bounds.
@property (nonatomic) CGRect menuHitRect;
// Anchor narrower than its glass (player bar v2.74, so the
// system menu lands near the ... slot): glass overflows the
// anchor bounds and must not be clipped; corner radius then
// matches the glass, not half the anchor height.
@property (nonatomic) BOOL menuOverflow;
@property (nonatomic) CGFloat menuCornerRadius;
// Menu/list rows: native highlight background, no scale (HIG:
// rows highlight, buttons shrink).
@property (nonatomic) BOOL highlightOnly;
@end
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
void LAAttachSystemMenu(UIButton *button, UIMenu *menu);
// System sheet presentation: page sheet + medium/large detents +
// grabber, so settings/picker/info/dupes ride the official
// interactive sheet transition instead of a custom pop.
void LAConfigureSheet(UIViewController *vc);

// Destructive confirmation as a system popover anchored to its
// trigger button (arrow points at the button, card grows from it,
// tap outside cancels) instead of a centred alert.
void LAPresentAnchoredConfirm(UIButton *button,
                              UIViewController *presenter,
                              NSString *title, NSString *message,
                              NSString *destructiveTitle,
                              void (^handler)(void));

// Short toast pinned above the bottom bar.
void LAShowToast(UIView *host, NSString *text);

UIImage *LAResizedImage(UIImage *image, CGSize size);
NSString *LAFormatBytes(long long bytes);   // 5.9 MB / 205 kB style
NSString *LAFormatDuration(double seconds);
NSString *LAFormatDate(double timestamp);
NSString *LAFormatCount(NSUInteger count);  // 2,629 style

NS_ASSUME_NONNULL_END

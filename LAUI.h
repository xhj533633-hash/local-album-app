#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Liquid Glass functional layer (HIG materials.md / liquid-glass.md):
// native UIGlassEffect (regular) on iOS 26+ via runtime reflection
// (old SDK has no symbol), ultra-thin material below, opaque
// semantic background when Reduce Transparency is on. Tint is kept
// at alpha 0.06 so refraction/highlight edge carries the material
// (user preference: glass must stay clear, not milky).
UIVisualEffectView *LAGlassView(CGFloat radius, BOOL interactive);

// v1.2 style tokens (Gemini handoff doc section 4): systemOrange is
// the single app accent; the drawer/viewer/picker surfaces are a
// fixed dark (white 0.11) that marks the local library, while the
// grid stays white. Dark glass is the same regular Liquid Glass
// with a dark tint so controls over photos/dark surfaces stay
// legible; Reduce Transparency falls back to opaque dark.
UIColor *LAAccentColor(void);
UIColor *LADrawerColor(void);
UIVisualEffectView *LADarkGlassView(CGFloat radius, BOOL interactive);
UIView *LADarkFillView(CGFloat radius);

// Fill surface for controls that sit ON glass (segment capsule,
// sidebar bottom buttons, viewer chips): no second glass layer.
UIView *LAFillView(CGFloat radius);

// SF Symbol with consistent weight; falls back if a newer symbol
// name is unavailable on the running OS.
UIImage * _Nullable LASymbolImage(NSString *symbol, CGFloat pointSize);
UIButton *LAIconButton(NSString *symbol, UIColor *tint);
UIButton *LAIconButtonSized(NSString *symbol, UIColor *tint, CGFloat pointSize);
void LAIconButtonSetLabel(UIButton *button, NSString *label);

// Dynamic Type helpers (HIG typography.md: body 17 default, 11 min).
UIFont *LAFont(UIFontTextStyle style);
UIFont *LAFontWeighted(UIFontTextStyle style, UIFontWeight weight);
void LALabelDynamic(UILabel *label, UIFontTextStyle style);

// Short toast pinned above the bottom bar.
void LAShowToast(UIView *host, NSString *text);

UIImage *LAResizedImage(UIImage *image, CGSize size);
NSString *LAFormatBytes(long long bytes);   // 5.9 MB / 205 kB style
NSString *LAFormatDuration(double seconds);
NSString *LAFormatDate(double timestamp);
NSString *LAFormatCount(NSUInteger count);  // 2,629 style

NS_ASSUME_NONNULL_END

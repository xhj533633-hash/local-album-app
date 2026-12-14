#import "LAUI.h"

UIVisualEffectView *LAGlassView(CGFloat radius, BOOL interactive) {
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:nil];
        v.backgroundColor = [UIColor secondarySystemBackgroundColor];
        v.layer.cornerRadius = radius;
        v.layer.cornerCurve = kCACornerCurveContinuous;
        v.layer.borderWidth = 0.5;
        v.layer.borderColor = [UIColor separatorColor].CGColor;
        v.clipsToBounds = YES;
        return v;
    }
    UIVisualEffect *effect = nil;
    Class glassCls = NSClassFromString(@"UIGlassEffect");
    if (glassCls) {
        id glass = [[glassCls alloc] init];
        [glass setValue:@0 forKey:@"style"]; // 0 = regular (text-heavy surfaces)
        [glass setValue:@(interactive) forKey:@"interactive"];
        [glass setValue:[UIColor colorWithWhite:1 alpha:0.06] forKey:@"tintColor"];
        effect = glass;
    } else {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
    }
    UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:effect];
    v.layer.cornerRadius = radius;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.clipsToBounds = YES;
    v.layer.shadowColor = [UIColor blackColor].CGColor;
    v.layer.shadowOpacity = 0.08;
    v.layer.shadowRadius = 12;
    v.layer.shadowOffset = CGSizeMake(0, 2);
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
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if (!self.enabled) return;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        self.alpha = highlighted ? 0.6 : 1.0;
        return;
    }
    LAAnimateSpring(highlighted ? 0.18 : 0.32, highlighted ? 0.92 : 0.86,
                    0, ^{
        self.transform = highlighted
            ? CGAffineTransformMakeScale(0.93, 0.93)
            : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.75 : 1.0;
    }, nil);
}
@end

void LAAnimateSpring(NSTimeInterval duration, CGFloat damping,
                     CGFloat velocity, void (^animations)(void),
                     void (^completion)(BOOL finished)) {
    if (!animations) { if (completion) completion(YES); return; }
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc]
        initWithDampingRatio:reduce ? 1.0 : damping
             initialVelocity:CGVectorMake(reduce ? 0 : velocity, 0)];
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
}

// Anchor the layer at the trigger point so scaling grows out of
// the button that opened the menu (system context-menu geometry),
// then restore the centre anchor so later layout math is normal.
static void LASetAnchor(UIView *view, CGPoint anchorInSuperview) {
    CGRect f = view.frame;
    if (f.size.width <= 0 || f.size.height <= 0) return;
    CGPoint a = CGPointMake((anchorInSuperview.x - f.origin.x) / f.size.width,
                            (anchorInSuperview.y - f.origin.y) / f.size.height);
    a.x = MIN(MAX(a.x, 0), 1); a.y = MIN(MAX(a.y, 0), 1);
    view.layer.anchorPoint = a;
    view.layer.position = anchorInSuperview;
}
static void LAResetAnchor(UIView *view) {
    CGRect f = view.frame;
    view.layer.anchorPoint = CGPointMake(0.5, 0.5);
    view.layer.position = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
}
void LAAnimateMenuIn(UIView *view, CGPoint anchorInSuperview) {
    [view.layer removeAllAnimations];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        view.alpha = 0;
        LAAnimateSpring(0.2, 1.0, 0, ^{ view.alpha = 1; }, nil);
        return;
    }
    LASetAnchor(view, anchorInSuperview);
    view.alpha = 0;
    view.transform = CGAffineTransformMakeScale(0.82, 0.82);
    LAAnimateSpring(0.38, 0.88, 0.3, ^{
        view.alpha = 1;
        view.transform = CGAffineTransformIdentity;
    }, ^(BOOL done) { if (done) LAResetAnchor(view); });
}
void LAAnimateMenuOut(UIView *view, CGPoint anchorInSuperview,
                      void (^completion)(void)) {
    [view.layer removeAllAnimations];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        LAAnimateSpring(0.18, 1.0, 0, ^{ view.alpha = 0; },
                        ^(BOOL done) { if (completion) completion(); });
        return;
    }
    LASetAnchor(view, anchorInSuperview);
    LAAnimateSpring(0.26, 0.92, 0, ^{
        view.alpha = 0;
        view.transform = CGAffineTransformMakeScale(0.88, 0.88);
    }, ^(BOOL done) { if (completion) completion(); });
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
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:pointSize
                                                        weight:UIImageSymbolWeightMedium];
    UIImage *img = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    if (!img) img = [UIImage systemImageNamed:@"photo.on.rectangle" withConfiguration:cfg];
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
    glass.alpha = 0;
    glass.transform = CGAffineTransformConcat(
        CGAffineTransformMakeTranslation(0, 10),
        CGAffineTransformMakeScale(0.94, 0.94));
    [host addSubview:glass];
    LAAnimateSpring(0.38, 0.86, 0.3, ^{
        glass.alpha = 1;
        glass.transform = CGAffineTransformIdentity;
    }, nil);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LAAnimateSpring(0.28, 0.92, 0, ^{
            glass.alpha = 0;
            glass.transform = CGAffineTransformConcat(
                CGAffineTransformMakeTranslation(0, 6),
                CGAffineTransformMakeScale(0.96, 0.96));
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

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
    // Official usage (Apple UIGlassEffect docs, iOS 26+):
    //   UIGlassEffect *glass = [[UIGlassEffect alloc]
    //       initWithStyle:UIGlassEffectStyleRegular]; // raw 0
    //   glass.interactive = interactive;  // isInteractive
    //   // tintColor left nil: no flat tint over the material
    //   UIVisualEffectView *v =
    //       [[UIVisualEffectView alloc] initWithEffect:glass];
    //   v.backgroundColor = [UIColor clearColor];
    //   // content goes in v.contentView (call sites do this)
    // Reflection only because the local check SDK predates the
    // class; the cloud build links the iOS 26+ SDK (build.sh
    // asserts it), which is what makes the system render glass.
    UIVisualEffect *effect = nil;
    Class glassCls = NSClassFromString(@"UIGlassEffect");
    if (glassCls) {
        @try {
            SEL initSel = NSSelectorFromString(@"initWithStyle:");
            id glass = nil;
            if ([glassCls instancesRespondToSelector:initSel]) {
                NSMethodSignature *sig =
                    [glassCls instanceMethodSignatureForSelector:initSel];
                if (sig && sig.numberOfArguments == 3) {
                    NSInvocation *inv =
                        [NSInvocation invocationWithMethodSignature:sig];
                    NSInteger style = 0; // UIGlassEffectStyleRegular
                    [inv setTarget:[glassCls alloc]];
                    [inv setSelector:initSel];
                    [inv setArgument:&style atIndex:2];
                    [inv invoke];
                    __unsafe_unretained id result = nil;
                    [inv getReturnValue:&result];
                    glass = result;
                }
            }
            if ([glass isKindOfClass:[UIVisualEffect class]]) {
                SEL setSel = NSSelectorFromString(@"setInteractive:");
                if ([glass respondsToSelector:setSel]) {
                    NSMethodSignature *sig =
                        [glass methodSignatureForSelector:setSel];
                    if (sig && sig.numberOfArguments == 3) {
                        NSInvocation *inv =
                            [NSInvocation invocationWithMethodSignature:sig];
                        BOOL flag = interactive;
                        [inv setTarget:glass];
                        [inv setSelector:setSel];
                        [inv setArgument:&flag atIndex:2];
                        [inv invoke];
                    }
                }
                effect = glass;
            }
        } @catch (NSException *e) {
            effect = nil;
        }
    }
    if (!effect) {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
    }
    UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:effect];
    v.backgroundColor = [UIColor clearColor];
    // Official corner shaping is cornerConfiguration (iOS 26+);
    // fall back to layer radius on older systems.
    SEL cornerSel = NSSelectorFromString(@"setCornerConfiguration:");
    Class cornerCls = NSClassFromString(@"UICornerConfiguration");
    BOOL shaped = NO;
    Class radiusCls = NSClassFromString(@"UICornerRadius");
    if (cornerCls && radiusCls && [v respondsToSelector:cornerSel] &&
        [cornerCls respondsToSelector:NSSelectorFromString(@"configurationWithRadius:")] &&
        [radiusCls respondsToSelector:NSSelectorFromString(@"fixedRadius:")]) {
        @try {
            // [UICornerConfiguration configurationWithRadius:
            //     [UICornerRadius fixedRadius:radius]]
            NSMethodSignature *rsig = [radiusCls methodSignatureForSelector:
                NSSelectorFromString(@"fixedRadius:")];
            NSInvocation *rinv = [NSInvocation invocationWithMethodSignature:rsig];
            CGFloat r = radius;
            [rinv setTarget:radiusCls];
            [rinv setSelector:NSSelectorFromString(@"fixedRadius:")];
            [rinv setArgument:&r atIndex:2];
            [rinv invoke];
            __unsafe_unretained id cornerRadius = nil;
            [rinv getReturnValue:&cornerRadius];
            NSMethodSignature *sig = [cornerCls methodSignatureForSelector:
                NSSelectorFromString(@"configurationWithRadius:")];
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:cornerCls];
            [inv setSelector:NSSelectorFromString(@"configurationWithRadius:")];
            [inv setArgument:&cornerRadius atIndex:2];
            [inv invoke];
            __unsafe_unretained id cfg = nil;
            [inv getReturnValue:&cfg];
            if (cfg) {
                NSMethodSignature *sig2 = [v methodSignatureForSelector:cornerSel];
                NSInvocation *inv2 = [NSInvocation invocationWithMethodSignature:sig2];
                [inv2 setTarget:v];
                [inv2 setSelector:cornerSel];
                [inv2 setArgument:&cfg atIndex:2];
                [inv2 invoke];
                shaped = YES;
            }
        } @catch (NSException *e) {
            shaped = NO;
        }
    }
    if (!shaped) {
        v.layer.cornerRadius = radius;
        v.layer.cornerCurve = kCACornerCurveContinuous;
    }
    v.clipsToBounds = YES;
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
        if (@available(iOS 15.0, *)) self.configuration = nil;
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
        self.alpha = highlighted ? 0.6 : 1.0;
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
void LAMorphCornerRadius(UIView *view, CGFloat from, CGFloat peak,
                         CGFloat to, NSTimeInterval duration) {
    if (UIAccessibilityIsReduceMotionEnabled()) {
        view.layer.cornerRadius = to;
        return;
    }
    CAKeyframeAnimation *anim =
        [CAKeyframeAnimation animationWithKeyPath:@"cornerRadius"];
    anim.values = @[@(from), @(peak), @(to)];
    anim.keyTimes = @[@0, @0.45, @1];
    anim.duration = duration;
    anim.timingFunctions = @[
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
    ];
    view.layer.cornerRadius = to;
    [view.layer addAnimation:anim forKey:@"laMorphRadius"];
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

void LAAnimateMenuIn(UIView *view, CGPoint anchorInSuperview) {
    (void)anchorInSuperview;
    [view.layer removeAllAnimations];
    view.transform = CGAffineTransformIdentity;
    // Layout the final frame BEFORE animating, then translation
    // only: never animate alpha/scale on a glass surface — it
    // deforms corner radius/refraction mid-flight (square-card
    // bug) and re-renders glass offscreen (jank). User rule
    // 2026-12-14: system animation first; glass stays put.
    [view layoutIfNeeded];
    view.alpha = 1;
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    view.transform = CGAffineTransformMakeTranslation(0, 12);
    LAAnimateSpring(0.28, 0.86, 0.2, ^{
        view.transform = CGAffineTransformIdentity;
    }, nil);
}
void LAAnimateMenuOut(UIView *view, CGPoint anchorInSuperview,
                      void (^completion)(void)) {
    (void)anchorInSuperview;
    [view.layer removeAllAnimations];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        if (completion) completion();
        return;
    }
    LAAnimateSpring(0.2, 0.92, 0, ^{
        view.transform = CGAffineTransformMakeTranslation(0, 10);
    }, ^(BOOL done) {
        view.transform = CGAffineTransformIdentity;
        if (completion) completion();
    });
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

@interface LAAnchoredMenuVC : UIViewController <UIPopoverPresentationControllerDelegate>
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@end
@implementation LAAnchoredMenuVC
- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:
    (UIPresentationController *)controller {
    return UIModalPresentationNone; // popover even on iPhone
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    CGFloat w = self.preferredContentSize.width;
    CGFloat y = 6;
    for (NSUInteger i = 0; i < self.items.count; i++) {
        NSDictionary *item = self.items[i];
        LAFeedbackButton *row = [[LAFeedbackButton alloc] initWithFrame:CGRectMake(6, y, w - 12, 44)];
        row.highlightOnly = YES;
        row.layer.cornerRadius = 10;
        row.layer.cornerCurve = kCACornerCurveContinuous;
        row.tag = (NSInteger)i;
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        BOOL destructive = [item[@"destructive"] boolValue];
        UIColor *tint = destructive ? [UIColor systemRedColor]
                                    : [UIColor labelColor];
        [row setTitle:item[@"title"] forState:UIControlStateNormal];
        [row setTitleColor:tint forState:UIControlStateNormal];
        row.titleLabel.font = [UIFont systemFontOfSize:16];
        row.tintColor = tint;
        if (item[@"icon"]) {
            [row setImage:LASymbolImage(item[@"icon"], 17)
                 forState:UIControlStateNormal];
            row.imageEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 0);
            row.titleEdgeInsets = UIEdgeInsetsMake(0, 20, 0, 0);
        } else {
            row.titleEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 0);
        }
        if ([item[@"checked"] boolValue]) {
            UILabel *check = [[UILabel alloc] initWithFrame:
                CGRectMake(w - 40, y, 24, 44)];
            check.text = @"✓";
            check.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
            check.textColor = [UIColor systemBlueColor];
            check.textAlignment = NSTextAlignmentCenter;
            [self.view addSubview:check];
        }
        [row addTarget:self action:@selector(rowTapped:)
              forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:row];
        y += 44;
        if (i + 1 < self.items.count) {
            UIView *sep = [[UIView alloc] initWithFrame:
                CGRectMake(16, y, w - 32, 0.5)];
            sep.backgroundColor = [UIColor separatorColor];
            [self.view addSubview:sep];
        }
    }
}
- (void)rowTapped:(UIButton *)sender {
    void (^handler)(void) = self.items[sender.tag][@"handler"];
    [self dismissViewControllerAnimated:YES completion:^{
        if (handler) handler();
    }];
}
@end

void LAPresentAnchoredMenu(UIButton *button, UIViewController *presenter,
                           NSArray<NSDictionary *> *items) {
    if (!button || !presenter || !items.count) return;
    LAAnchoredMenuVC *vc = [[LAAnchoredMenuVC alloc] init];
    vc.items = items;
    CGFloat w = 220;
    for (NSDictionary *item in items) {
        CGFloat tw = [item[@"title"] sizeWithAttributes:
            @{NSFontAttributeName: [UIFont systemFontOfSize:16]}].width;
        w = MAX(w, MIN(300, tw + 96));
    }
    vc.preferredContentSize = CGSizeMake(w, items.count * 44 + 12);
    vc.modalPresentationStyle = UIModalPresentationPopover;
    UIPopoverPresentationController *pop = vc.popoverPresentationController;
    pop.sourceView = button;
    pop.sourceRect = button.bounds;
    // Adjacent to the button (below normally, above near the
    // bottom edge); the card never covers the trigger.
    pop.permittedArrowDirections =
        UIPopoverArrowDirectionUp | UIPopoverArrowDirectionDown;
    pop.delegate = vc;
    [presenter presentViewController:vc animated:YES completion:nil];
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
    if (!button || !presenter) return;
    LAAnchoredConfirmVC *vc = [[LAAnchoredConfirmVC alloc] init];
    vc.confirmTitle = title;
    vc.confirmMessage = message;
    vc.destructiveTitle = destructiveTitle;
    vc.confirmHandler = handler;
    vc.preferredContentSize = CGSizeMake(280, 162);
    vc.modalPresentationStyle = UIModalPresentationPopover;
    UIPopoverPresentationController *pop = vc.popoverPresentationController;
    pop.sourceView = button;
    pop.sourceRect = button.bounds;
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

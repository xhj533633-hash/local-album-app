#import "WMGlass.h"
#import <QuartzCore/QuartzCore.h>

static UIVisualEffect *WMGlassEffect(BOOL interactive) {
    Class glassClass = NSClassFromString(@"UIGlassEffect");
    if (glassClass) {
        id glass = [[glassClass alloc] init]; // 正确创建方式，不要用 initWithStyle:
        if (glass) {
            @try {
                if ([glass respondsToSelector:NSSelectorFromString(@"setStyle:")])
                    [glass setValue:@0 forKey:@"style"]; // 0 = regular
                if ([glass respondsToSelector:NSSelectorFromString(@"setInteractive:")])
                    [glass setValue:@(interactive) forKey:@"interactive"];
                if ([glass respondsToSelector:NSSelectorFromString(@"setTintColor:")])
                    [glass setValue:[UIColor colorWithWhite:1 alpha:0.06] forKey:@"tintColor"];
                if ([glass isKindOfClass:[UIVisualEffect class]])
                    return glass;
            } @catch (NSException *e) {}
        }
    }
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
}

UIVisualEffectView *WMGlassView(CGFloat cornerRadius, BOOL interactive) {
    UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:nil];
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        view.effect = nil;
        view.backgroundColor = [UIColor secondarySystemBackgroundColor];
    } else {
        view.backgroundColor = [UIColor clearColor];
        view.effect = WMGlassEffect(interactive);
    }
    view.layer.cornerRadius = cornerRadius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    view.clipsToBounds = YES;
    return view;
}

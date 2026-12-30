#import <UIKit/UIKit.h>

// 液态玻璃工厂：iOS 26+ 真 UIGlassEffect（反射创建，裸 alloc/init + KVC，
// 已验证路径；Swift 的 init(style:) 拼写在 ObjC 不存在，不要照抄），
// 低版本回退 UltraThinMaterial，Reduce Transparency 回退不透明系统背景。
// 玻璃只上浮动控制层；调用方不要再往玻璃上叠假高光/描边/白洗，
// 也不要对玻璃层做 alpha/缩放动画（圆角变形+卡帧的根源）。
UIVisualEffectView *WMGlassView(CGFloat cornerRadius, BOOL interactive);

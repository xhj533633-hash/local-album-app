// Ported from QuZimu v1.15 (~/workspace/quzimu-cloud),
// renamed LASttn* for LocalAlbum. Parity port: keep in
// sync with the standalone app when fixing the engine.
import UIKit

/// Liquid LASttnGlass factory. iOS 26+ uses the real UIGlassEffect;
/// iOS 17-25 falls back to an ultra-thin blur material.
/// LASttnGlass goes on the floating control layer only, never on content.
enum LASttnGlass {
    static func makeView(cornerRadius: CGFloat, interactive: Bool = false,
                         tint: UIColor? = nil) -> UIVisualEffectView {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = interactive
            if let tint { glass.tintColor = tint.withAlphaComponent(0.18) }
            effect = glass
        } else {
            effect = UIBlurEffect(style: .systemUltraThinMaterialLight)
        }
        let view = UIVisualEffectView(effect: effect)
        view.layer.cornerRadius = cornerRadius
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
        return view
    }

    /// A glass pill button with a bold title and no dark background
    /// (Jack's primary-action preference: bold, never black-filled).
    static func pillButton(title: String, tint: UIColor? = nil) -> (container: UIVisualEffectView, button: UIButton) {
        let glass = makeView(cornerRadius: 26, interactive: true, tint: tint)
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(.label, for: .normal)
        button.setTitleColor(.tertiaryLabel, for: .disabled)
        button.titleLabel?.font = .systemFont(ofSize: 17, weight: .bold)
        button.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            button.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            button.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])
        return (glass, button)
    }
}

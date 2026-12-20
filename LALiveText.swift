import UIKit
import VisionKit

// v3.35: Live Text, re-implemented as a dedicated selection
// layer. v3.32-3.34 attached ImageAnalysisInteraction directly
// to the viewer cell's imageView -- inside a zooming scroll
// view, in a reused collection cell, under chrome transforms.
// On device, long-pressing text gave the selection haptic and
// then the app vanished to a white screen (crash), twice,
// even after dropping data detectors. The interaction's
// overlay and its menu presentation clearly do not tolerate
// that environment.
//
// New design: the viewer NEVER hosts the interaction. It only
// runs ImageAnalyzer on the displayed still to learn whether
// text exists (drives our bottom-right Live Text button).
// Long-pressing the still, or tapping that button, presents a
// plain full-screen view controller -- black background, one
// centred aspect-fit UIImageView, no scroll view, no zoom, no
// cell reuse -- and the system interaction lives there, where
// long-press selection / button highlight / copy menu are all
// native and stable. Close button dismisses back to the
// viewer untouched.
@MainActor
@objc(LALiveTextController)
public final class LALiveTextController: NSObject {
    // ImageAnalyzer / ImageAnalysis are iOS 16+; kept as
    // AnyObject so the class itself stays iOS 15-loadable.
    private var analyzerBox: AnyObject?
    private var analysisBox: AnyObject?
    private var image: UIImage?
    private var generation = 0

    @objc public var hasText = false
    // Fired on the main thread when analysis lands (hasText
    // may have changed); the cell shows/hides its button.
    @objc public var onAnalysisChanged: (() -> Void)?

    @objc public override init() {
        super.init()
        guard #available(iOS 16.0, *) else { return }
        analyzerBox = ImageAnalyzer()
    }

    // Kept for source compatibility; the imageView is no
    // longer used -- nothing is attached to the viewer.
    @objc public convenience init(imageView: UIImageView) {
        self.init()
    }

    // Analyse `image` (the still currently displayed) for
    // text presence only. A nil image clears.
    @objc public func setImage(_ image: UIImage?) {
        generation += 1
        let gen = generation
        analysisBox = nil
        self.image = image
        if hasText {
            hasText = false
            onAnalysisChanged?()
        }
        guard #available(iOS 16.0, *),
              let analyzer = analyzerBox as? ImageAnalyzer,
              let image = image else { return }
        // Text only (v3.34): data detectors / visual look up
        // stay off; NSContactsUsageDescription in Info.plist
        // remains as a guard.
        let configuration = ImageAnalyzer.Configuration([.text])
        Task { [weak self] in
            let analysis = try? await analyzer.analyze(
                image, configuration: configuration)
            guard let self = self, self.generation == gen,
                  let analysis = analysis else { return }
            self.analysisBox = analysis
            let found = analysis.hasResults(for: .text)
            if found != self.hasText {
                self.hasText = found
                self.onAnalysisChanged?()
            }
        }
    }

    @objc public func clear() { setImage(nil) }

    // No-op now: no overlay lives in the viewer (v3.35).
    @objc public func bringOverlayToFront() {}

    // The viewer hosts no selection any more (v3.35).
    @objc public var hasActiveSelection: Bool { false }

    // Present the full-screen native selection layer.
    @objc public func presentSelectionLayer(
        from presenter: UIViewController) {
        guard #available(iOS 16.0, *), let image = image,
              presenter.presentedViewController == nil else { return }
        let layer = LALiveTextLayerViewController(
            image: image,
            analysis: analysisBox as? ImageAnalysis)
        layer.modalPresentationStyle = .fullScreen
        presenter.present(layer, animated: true)
    }
}

// Plain full-screen selection layer: the only place
// ImageAnalysisInteraction is hosted (v3.35). No scroll view,
// no zoom transform, no reuse -- the environment the system
// interaction expects.
@available(iOS 16.0, *)
@MainActor
private final class LALiveTextLayerViewController: UIViewController {
    private let image: UIImage
    private var analysis: ImageAnalysis?
    private let imageView = UIImageView()
    private let interaction = ImageAnalysisInteraction()

    init(image: UIImage, analysis: ImageAnalysis?) {
        self.image = image
        self.analysis = analysis
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(
                equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(
                equalTo: view.trailingAnchor),
            imageView.topAnchor.constraint(
                equalTo: view.topAnchor),
            imageView.bottomAnchor.constraint(
                equalTo: view.bottomAnchor),
        ])
        interaction.preferredInteractionTypes = [.textSelection]
        interaction.allowLongPressForDataDetectorsInTextMode = false
        imageView.addInteraction(interaction)
        if let analysis = analysis {
            interaction.analysis = analysis
        } else {
            // Analysis had not landed when the layer opened;
            // run it here so selection still works.
            let analyzer = ImageAnalyzer()
            let configuration = ImageAnalyzer.Configuration([.text])
            let image = self.image
            Task { [weak self] in
                let result = try? await analyzer.analyze(
                    image, configuration: configuration)
                guard let self = self, let result = result
                else { return }
                self.analysis = result
                self.interaction.analysis = result
            }
        }
        let close = UIButton(type: .system)
        close.setImage(
            UIImage(systemName: "xmark.circle.fill"),
            for: .normal)
        close.tintColor = .white
        close.translatesAutoresizingMaskIntoConstraints = false
        close.addTarget(self, action: #selector(closeTapped),
                        for: .touchUpInside)
        view.addSubview(close)
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor,
                constant: 8),
            close.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -16),
            close.widthAnchor.constraint(equalToConstant: 44),
            close.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    @objc private func closeTapped() {
        dismiss(animated: true)
    }
}

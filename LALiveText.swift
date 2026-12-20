import UIKit
import VisionKit

// v3.36 diagnostic build. The v3.35 selection layer is
// scrapped (user decision); this restores the v3.34 chain --
// ImageAnalysisInteraction attached directly to the viewer
// cell's imageView, long-press selects text in place -- so
// the white-screen crash reproduces under LADiagnostics
// capture (exception/signal handler + breadcrumbs below).
// Analysis stays text-only (v3.34); NSContactsUsageDescription
// remains in Info.plist as a guard.
@MainActor
@objc(LALiveTextController)
public final class LALiveTextController: NSObject {
    // ImageAnalyzer / ImageAnalysisInteraction are iOS 16+;
    // kept as AnyObject so the class stays iOS 15-loadable.
    private var analyzerBox: AnyObject?
    private var interactionBox: AnyObject?
    private weak var imageView: UIImageView?
    private var generation = 0

    @objc public var hasText = false

    // Breadcrumb into LADiagnostics (ObjC, runtime lookup --
    // this file compiles standalone without a bridging header).
    private func diag(_ message: String) {
        if let cls = NSClassFromString("LADiagnostics") as? NSObject.Type {
            _ = cls.perform(Selector(("log:")), with: message)
        }
    }

    @objc public init(imageView: UIImageView) {
        super.init()
        self.imageView = imageView
        guard #available(iOS 16.0, *) else { return }
        analyzerBox = ImageAnalyzer()
        let interaction = ImageAnalysisInteraction()
        interaction.preferredInteractionTypes = [.textSelection]
        interaction.allowLongPressForDataDetectorsInTextMode = false
        interaction.delegate = self
        imageView.isUserInteractionEnabled = true
        imageView.addInteraction(interaction)
        interactionBox = interaction
        diag("liveText interaction attached to viewer imageView")
    }

    // Analyse `image` (the still currently displayed) and hand
    // the analysis to the interaction. A nil image clears.
    @objc public func setImage(_ image: UIImage?) {
        generation += 1
        let gen = generation
        hasText = false
        if #available(iOS 16.0, *),
           let interaction = interactionBox as? ImageAnalysisInteraction {
            interaction.analysis = nil
        }
        guard #available(iOS 16.0, *),
              let analyzer = analyzerBox as? ImageAnalyzer,
              let image = image else { return }
        diag("liveText analysis start")
        let configuration = ImageAnalyzer.Configuration([.text])
        Task { [weak self] in
            let analysis = try? await analyzer.analyze(
                image, configuration: configuration)
            guard let self = self, self.generation == gen else { return }
            guard let analysis = analysis else {
                self.diag("liveText analysis finished: no result")
                return
            }
            self.hasText = analysis.hasResults(for: .text)
            if let interaction =
                self.interactionBox as? ImageAnalysisInteraction {
                interaction.analysis = analysis
            }
            self.diag("liveText analysis finished hasText=\(self.hasText)")
        }
    }

    @objc public func clear() { setImage(nil) }

    // The interaction overlay is a subview of imageView; keep
    // it above the Live photo view added later.
    @objc public func bringOverlayToFront() {
        guard let imageView = imageView else { return }
        for sub in imageView.subviews {
            imageView.bringSubviewToFront(sub)
        }
    }

    @objc public var hasActiveSelection: Bool {
        guard #available(iOS 16.0, *),
              let interaction = interactionBox as? ImageAnalysisInteraction
        else { return false }
        return interaction.hasActiveTextSelection
    }
}

@available(iOS 16.0, *)
extension LALiveTextController: ImageAnalysisInteractionDelegate {
    // Long-press / tap landed on text: selection is about to
    // form. This is the reported crash point.
    public func imageAnalysisInteraction(
        _ interaction: ImageAnalysisInteraction,
        shouldSelectTextAt point: CGPoint) -> Bool {
        diag("DANGER liveText long-press hit text at \(point)")
        return true
    }

    public func imageAnalysisInteraction(
        _ interaction: ImageAnalysisInteraction,
        didChangeHasActiveTextSelection hasActiveTextSelection: Bool) {
        diag("DANGER liveText selection changed active=\(hasActiveTextSelection)")
    }
}

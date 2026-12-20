import UIKit
import VisionKit

// v3.37: long-pressing text made the photo go blank (app
// alive, no crash -- the v3.36 diagnostic popup never fired).
// The interaction used to sit directly on the viewer cell's
// zooming imageView; when selection formed, the system took
// over that view's rendering and the picture vanished (white
// backdrop). Fix: the interaction now lives on a separate
// transparent plain-UIView host that exactly covers the
// displayed image rect (cell keeps its frame synced through
// zoom/layout). The host has no image of its own, so the
// system overlay can only draw highlights/handles/menu over
// the untouched imageView underneath. contentsRect is the
// unit rect because the host IS the image content rect.
// Analysis stays text-only; NSContactsUsageDescription
// remains in Info.plist as a guard.
@MainActor
@objc(LALiveTextController)
public final class LALiveTextController: NSObject {
    // ImageAnalyzer / ImageAnalysisInteraction are iOS 16+;
    // kept as AnyObject so the class stays iOS 15-loadable.
    private var analyzerBox: AnyObject?
    private var interactionBox: AnyObject?
    private weak var hostView: UIView?
    private var generation = 0

    @objc public var hasText = false {
        didSet { onHasTextChanged?(hasText) }
    }
    // Cell enables the host only when text exists, so video /
    // GIF / text-less stills keep their old touch path.
    @objc public var onHasTextChanged: ((Bool) -> Void)?

    // Breadcrumb into LADiagnostics (ObjC, runtime lookup --
    // this file compiles standalone without a bridging header).
    private func diag(_ message: String) {
        if let cls = NSClassFromString("LADiagnostics") as? NSObject.Type {
            _ = cls.perform(Selector(("log:")), with: message)
        }
    }

    @objc public init(hostView: UIView) {
        super.init()
        self.hostView = hostView
        guard #available(iOS 16.0, *) else { return }
        analyzerBox = ImageAnalyzer()
        let interaction = ImageAnalysisInteraction()
        interaction.preferredInteractionTypes = [.textSelection]
        interaction.allowLongPressForDataDetectorsInTextMode = false
        interaction.delegate = self
        hostView.isUserInteractionEnabled = true
        hostView.addInteraction(interaction)
        interactionBox = interaction
        diag("liveText interaction attached to transparent host")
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
            if let interaction =
                self.interactionBox as? ImageAnalysisInteraction {
                interaction.analysis = analysis
            }
            self.hasText = analysis.hasResults(for: .text)
            self.diag("liveText analysis finished hasText=\(self.hasText)")
        }
    }

    @objc public func clear() { setImage(nil) }

    @objc public var hasActiveSelection: Bool {
        guard #available(iOS 16.0, *),
              let interaction = interactionBox as? ImageAnalysisInteraction
        else { return false }
        return interaction.hasActiveTextSelection
    }
}

@available(iOS 16.0, *)
extension LALiveTextController: ImageAnalysisInteractionDelegate {
    // Host frame == displayed image content rect (cell-synced),
    // so the content area is the whole host.
    public func contentsRect(
        for interaction: ImageAnalysisInteraction) -> CGRect {
        return CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    public func imageAnalysisInteraction(
        _ interaction: ImageAnalysisInteraction,
        shouldSelectTextAt point: CGPoint) -> Bool {
        diag("liveText long-press hit text at \(point)")
        return true
    }

    public func imageAnalysisInteraction(
        _ interaction: ImageAnalysisInteraction,
        didChangeHasActiveTextSelection hasActiveTextSelection: Bool) {
        diag("liveText selection changed active=\(hasActiveTextSelection)")
    }
}

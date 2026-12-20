import UIKit
import VisionKit

// v3.38: long-pressing text blanked the whole screen; with
// a black viewer background the screen went fully black, so
// the picture was being moved/cleared, not covered by an
// opaque overlay. Suspect: selection/menu presentation
// triggers layout, and the cell's fill re-assert rewrote
// zoom/offset before hasActiveTextSelection flipped true,
// pushing the picture out of the visible area. Two fixes
// stacked: (1) layoutFrozen is set in shouldSelectTextAt --
// earlier than hasActiveTextSelection -- and the cell skips
// every fill/layout rewrite until selection ends; (2) back
// to Apple's stock combination, never yet device-tested
// here: interaction directly on the imageView, no
// contentsRect delegate (UIImageView computes it from
// contentMode), .automaticTextOnly on iOS 17+ (.automatic
// below), allowLongPressForDataDetectorsInTextMode left at
// its default. v3.37's transparent host is gone. Analysis
// stays text-only; NSContactsUsageDescription remains in
// Info.plist as a guard.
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
    // v3.38: true from shouldSelectTextAt until selection
    // ends; the cell freezes fill/layout rewrites meanwhile.
    @objc public private(set) var layoutFrozen = false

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
        if #available(iOS 17.0, *) {
            interaction.preferredInteractionTypes = .automaticTextOnly
        } else {
            interaction.preferredInteractionTypes = .automatic
        }
        interaction.delegate = self
        hostView.isUserInteractionEnabled = true
        hostView.addInteraction(interaction)
        interactionBox = interaction
        diag("liveText interaction attached to imageView (stock)")
    }

    // Analyse `image` (the still currently displayed) and hand
    // the analysis to the interaction. A nil image clears.
    @objc public func setImage(_ image: UIImage?) {
        layoutFrozen = false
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
    // No contentsRect: the interaction sits on the UIImageView
    // itself, which computes it from contentMode (stock path).
    public func imageAnalysisInteraction(
        _ interaction: ImageAnalysisInteraction,
        shouldSelectTextAt point: CGPoint) -> Bool {
        // Freeze cell layout NOW: the magnifier/menu layout
        // passes that follow must not rewrite zoom/offset.
        layoutFrozen = true
        diag("liveText long-press hit text at \(point), layout frozen")
        return true
    }

    public func imageAnalysisInteraction(
        _ interaction: ImageAnalysisInteraction,
        didChangeHasActiveTextSelection hasActiveTextSelection: Bool) {
        if !hasActiveTextSelection { layoutFrozen = false }
        diag("liveText selection changed active=\(hasActiveTextSelection)")
    }
}

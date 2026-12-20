import UIKit
import VisionKit

// v3.40: literal copy of minimal-test variant 5, the
// only host shape proven on device. Variant 4 (the
// album geometry: collection cell, zooming imageView,
// mediaRect bounds + 1200pt inset + fill offset) blanked
// with the interaction anywhere INSIDE that scrollView
// -- on the imageView (v3.32-3.38) and on a bounds-
// filling subview of it (v3.39, still blank on device).
// Variant 5 selected fine: transparent host as a SIBLING
// of the image, frame = the picture's display rect,
// contentsRect = unit rect. So the cell now owns the
// host in its contentView (sibling above the scrollView,
// below the play button), syncs its frame to the
// displayed picture rect on layout/scroll/zoom (never
// while layoutFrozen), and this controller attaches the
// interaction directly to that host. Host eats touches
// only when text exists. Layout freeze (v3.38) kept;
// the v3.39 contentOffset pin is gone.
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
        didSet {
            // v3.40: host eats touches only when text exists,
            // so video / GIF / text-less stills and the
            // pre-analysis moment keep their old touch path.
            hostView?.isUserInteractionEnabled = hasText
            onHasTextChanged?(hasText)
        }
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
        // v3.40: interaction directly on the cell-owned
        // transparent sibling host (variant 5 literal).
        hostView.backgroundColor = .clear
        hostView.isOpaque = false
        hostView.isUserInteractionEnabled = false
        hostView.addInteraction(interaction)
        interactionBox = interaction
        diag("liveText interaction on sibling host outside scrollView")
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
    // v3.40: host frame IS the picture display rect
    // (variant 5), so contents are the whole host.
    public func contentsRect(
        for interaction: ImageAnalysisInteraction) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }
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

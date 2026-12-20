import UIKit
import VisionKit

// v3.39: minimal-test verdict (LiveTextTest, device):
// only variant 4 blanked -- interaction directly on the
// zooming imageView inside a collection cell whose
// scrollView carries mediaRect bounds + 1200pt inset +
// fill offset. Variants 1/2 (plain), 3 (standard zoom
// scrollView) and 5 (transparent host + contentsRect)
// all selected fine. So the interaction must not sit on
// the zooming view itself in this geometry: VisionKit
// takes over / repositions that view on selection and
// the picture leaves the screen (toolbar stays, black
// background = whole screen black, no crash).
// Fix, minimal: transparent host as a SUBVIEW of the
// imageView, filling its bounds with autoresizing -- it
// rides the zoom transform, needs no manual frame sync
// (v3.37's sibling host with hand-synced frames still
// blanked), and contentsRect is computed from the
// image's aspect-fit rect inside the bounds. The cell
// also pins contentOffset while layoutFrozen, so a
// system scroll-to-reveal during selection cannot move
// the picture either. Layout freeze (v3.38) kept.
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
    @objc public private(set) var layoutFrozen = false {
        didSet {
            if layoutFrozen != oldValue {
                onLayoutFrozenChanged?(layoutFrozen)
            }
        }
    }
    // v3.39: cell pins contentOffset while frozen.
    @objc public var onLayoutFrozenChanged: ((Bool) -> Void)?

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
        // v3.39: host is a transparent subview filling the
        // imageView bounds (autoresizing, rides the zoom
        // transform); the interaction never touches the
        // zooming view itself. See header note.
        let host = UIView(frame: hostView.bounds)
        host.backgroundColor = .clear
        host.isOpaque = false
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.isUserInteractionEnabled = true
        hostView.addSubview(host)
        host.addInteraction(interaction)
        self.hostView = host
        interactionBox = interaction
        diag("liveText interaction on bounds-filling subview host")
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
            if let host = self.hostView {
                host.superview?.bringSubviewToFront(host)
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
    // Host fills the imageView bounds; the picture is the
    // aspect-fit rect of the image inside those bounds.
    public func contentsRect(
        for interaction: ImageAnalysisInteraction) -> CGRect {
        guard let host = hostView,
              let iv = host.superview as? UIImageView,
              let img = iv.image,
              host.bounds.width > 0, host.bounds.height > 0,
              img.size.width > 0, img.size.height > 0
        else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let scale = min(host.bounds.width / img.size.width,
                        host.bounds.height / img.size.height)
        let w = img.size.width * scale / host.bounds.width
        let h = img.size.height * scale / host.bounds.height
        return CGRect(x: (1 - w) / 2, y: (1 - h) / 2,
                      width: w, height: h)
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

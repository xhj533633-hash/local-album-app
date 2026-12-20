import UIKit
import VisionKit

// v3.32: native Live Text (VisionKit ImageAnalysisInteraction,
// iOS 16+) for the viewer, matching the system Photos behaviour
// in the benchmark recording: a Live Text button appears at the
// image's lower-right when text is found, tapping it highlights
// selectable text, long-press selects directly, and the system
// menu offers copy / translate / look up. Everything (button,
// highlight, selection handles, menu) is system-drawn; this shim
// only feeds the displayed still image to ImageAnalyzer and
// hands the analysis to the interaction on the cell's imageView.
// The interaction overlay rides inside imageView (the zooming
// view), so it follows pinch zoom / fill mode automatically.
// Below iOS 16 every entry point is a no-op.
@MainActor
@objc(LALiveTextController)
public final class LALiveTextController: NSObject {
    private weak var imageView: UIImageView?
    // ImageAnalysisInteraction / ImageAnalyzer are iOS 16+; kept
    // as AnyObject so the class itself stays iOS 15-loadable.
    private var interactionBox: AnyObject?
    private var analyzerBox: AnyObject?
    private var generation = 0
    // Subviews the system added for its overlay, remembered so
    // they can be brought back above the Live photo view (which
    // is added over the still ~0.48s after open).
    private var overlayViews: [WeakView] = []

    private final class WeakView {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    @objc public init(imageView: UIImageView) {
        self.imageView = imageView
        super.init()
        guard #available(iOS 16.0, *) else { return }
        let interaction = ImageAnalysisInteraction()
        interaction.preferredInteractionTypes = []
        imageView.isUserInteractionEnabled = true
        imageView.addInteraction(interaction)
        interactionBox = interaction
        analyzerBox = ImageAnalyzer()
    }

    // Analyse `image` (the still currently displayed) and show
    // the system Live Text affordance. A nil image clears.
    @objc public func setImage(_ image: UIImage?) {
        generation += 1
        let gen = generation
        guard #available(iOS 16.0, *),
              let interaction = interactionBox as? ImageAnalysisInteraction,
              let analyzer = analyzerBox as? ImageAnalyzer,
              let imageView = imageView else { return }
        interaction.preferredInteractionTypes = []
        interaction.analysis = nil
        guard let image = image else { return }
        let before = Set(imageView.subviews.map { ObjectIdentifier($0) })
        // v3.34: text only. v3.33 added .dataDetectors (and the
        // analysis carried machine-readable codes / visual look
        // up); long-pressing text that looks like a phone number
        // or address then makes the system touch Contacts, and
        // without NSContactsUsageDescription that is a privacy
        // SIGABRT -- haptic, then the app vanished to a white
        // screen on device. Pure text analysis never computes
        // data detectors, so selection/copy/translate stay
        // stable; the usage description is also in Info.plist
        // as a guard so no system path can abort the app.
        let configuration = ImageAnalyzer.Configuration([.text])
        // @MainActor class: the task inherits the main actor,
        // analyze suspends off-thread and resumes here.
        Task { [weak self] in
            let analysis = try? await analyzer.analyze(
                image, configuration: configuration)
            guard let self = self, self.generation == gen,
                  let analysis = analysis else { return }
            interaction.analysis = analysis
            // v3.33: name text selection explicitly (long-press
            // select) instead of relying on .automatic.
            // v3.34: text selection ONLY -- .dataDetectors /
            // .visualLookUp here re-armed the Contacts privacy
            // crash above on long-press.
            interaction.allowLongPressForDataDetectorsInTextMode = false
            interaction.preferredInteractionTypes = [.textSelection]
            // Remember the overlay subviews the system just
            // added so bringOverlayToFront can keep them
            // visible above the Live photo view.
            self.overlayViews = imageView.subviews
                .filter { !before.contains(ObjectIdentifier($0)) }
                .map { WeakView($0) }
            self.bringOverlayToFront()
        }
    }

    @objc public func clear() { setImage(nil) }

    @objc public func bringOverlayToFront() {
        guard let imageView = imageView else { return }
        for box in overlayViews {
            if let view = box.view, view.superview === imageView {
                imageView.bringSubviewToFront(view)
            }
        }
    }

    // True while the user has text selected; the viewer uses it
    // to keep tap / double-tap chrome gestures from fighting
    // the selection.
    @objc public var hasActiveSelection: Bool {
        guard #available(iOS 16.0, *),
              let interaction = interactionBox as? ImageAnalysisInteraction
        else { return false }
        if #available(iOS 17.0, *) {
            return !(interaction.selectedText ?? "").isEmpty
        }
        return false
    }
}

// Ported from QuZimu v1.15 (~/workspace/quzimu-cloud),
// renamed LASttn* for LocalAlbum. Parity port: keep in
// sync with the standalone app when fixing the engine.
import AVFoundation
import UIKit

/// Crop screen (v1.15): video fills everything between the
/// nav bar and a fixed, always-visible control bar (timeline,
/// box buttons, batch options when batching, start). No
/// annotation/estimate text, no tier selector (quality tier
/// only), no collapsible panel. Boxes stored normalized.
/// Scrubbing the timeline shows frames live (zero tolerance,
/// latest-request-wins coalescing).
@available(iOS 17.0, *)
final class LASttnCropViewController: UIViewController {
    private let info: LASttnVideoInfo
    /// Batch mode: every picked video (first is `info`); the
    /// normalized selection framed here applies to each by its
    /// own size. Empty/single = original single flow.
    private let batchInfos: [LASttnVideoInfo]
    private let importFailures: [String]
    private let onItemDone: (Int, URL, Bool, @escaping (Bool, String?) -> Void) -> Void
    private let onFinish: (Int, [String], Bool) -> Void
    private var saveCopy = false
    private var pushedProcessing = false
    private var isBatch: Bool { batchInfos.count > 1 }
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let imageView = UIImageView()
    private var lastPreviewSize: CGSize = .zero
    private let overlay = LASttnSelectionOverlayView()
    private let slider = UISlider()
    private let currentTimeLabel = UILabel()
    private let totalTimeLabel = UILabel()
    private var scrubGenerator: AVAssetImageGenerator?
    private var scrubTask: Task<Void, Never>?
    private var pendingScrubTime: Double?
    private let quality: LASttnQuality = .quality
    private var frameAlertShown = false
    private var detectButton: UIButton!
    private var addBoxButton: UIButton!
    private var clearBoxButton: UIButton!
    private var brushButton: UIButton!
    private var detecting = false
    /// Batch only: false = apply first video's boxes to all,
    /// true = auto-detect each video before processing it.
    private var batchPerItemDetect = false
    private var engine: LASttnEngine = .remembered
    private var engineControl: UISegmentedControl!
    private var batchOptionIcons: [UIImageView] = []
    private let detectOverlay = UIView()

    init(info: LASttnVideoInfo, batchInfos: [LASttnVideoInfo] = [],
         importFailures: [String] = [],
         onItemDone: @escaping (Int, URL, Bool, @escaping (Bool, String?) -> Void) -> Void,
         onFinish: @escaping (Int, [String], Bool) -> Void) {
        self.info = info
        self.batchInfos = batchInfos
        self.importFailures = importFailures
        self.onItemDone = onItemDone
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = batchInfos.count > 1
            ? "框选区域（共 \(batchInfos.count) 条）" : "框选区域"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "取消", style: .plain,
            target: self, action: #selector(reselect))
        view.backgroundColor = .systemBackground

        // Preview in the upper area (rounded card). Pinch /
        // two-finger pan zooms for precise selection; the
        // selection is stored normalized, so zoom and panel
        // height never change the coordinates that reach the
        // processor.
        let frameContainer = UIView()
        frameContainer.backgroundColor = .secondarySystemBackground
        frameContainer.layer.cornerRadius = 24
        frameContainer.layer.cornerCurve = .continuous
        frameContainer.clipsToBounds = true
        frameContainer.translatesAutoresizingMaskIntoConstraints = false
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 50
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.delegate = self
        scrollView.panGestureRecognizer.minimumNumberOfTouches = 2
        // v5.20: no touch-down delay -- brush must track finger.
        scrollView.delaysContentTouches = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        contentView.translatesAutoresizingMaskIntoConstraints = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        contentView.addSubview(imageView)
        contentView.addSubview(overlay)
        scrollView.addSubview(contentView)
        frameContainer.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(
                equalTo: frameContainer.topAnchor),
            scrollView.bottomAnchor.constraint(
                equalTo: frameContainer.bottomAnchor),
            scrollView.leadingAnchor.constraint(
                equalTo: frameContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(
                equalTo: frameContainer.trailingAnchor),
        ])
        let doubleTap = UITapGestureRecognizer(
            target: self, action: #selector(previewDoubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        scrollView.addGestureRecognizer(doubleTap)

        // Playhead row (fixed height, never squeezed out).
        currentTimeLabel.font = .monospacedDigitSystemFont(
            ofSize: 13, weight: .regular)
        currentTimeLabel.textColor = .secondaryLabel
        currentTimeLabel.text = "00:00"
        totalTimeLabel.font = currentTimeLabel.font
        totalTimeLabel.textColor = .secondaryLabel
        totalTimeLabel.text = LASttnFormat.clock(info.duration)
        slider.minimumValue = 0
        slider.maximumValue = Float(info.duration)
        slider.value = Float(min(1, info.duration / 2))
        slider.addTarget(self, action: #selector(sliderChanged),
                         for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderEnded),
                         for: [.touchUpInside, .touchUpOutside])
        let timeRow = UIStackView(arrangedSubviews: [
            currentTimeLabel, slider, totalTimeLabel,
        ])
        timeRow.axis = .horizontal
        timeRow.alignment = .center
        timeRow.spacing = 12
        timeRow.heightAnchor.constraint(equalToConstant: 40).isActive = true

        // Auto-detect / add / clear row.
        func smallPill(_ title: String, _ action: Selector)
            -> (UIVisualEffectView, UIButton) {
            let (glass, button) = LASttnGlass.pillButton(title: title)
            button.titleLabel?.font = .systemFont(
                ofSize: 15, weight: .semibold)
            button.addTarget(self, action: action,
                             for: .touchUpInside)
            glass.heightAnchor.constraint(
                equalToConstant: 44).isActive = true
            return (glass, button)
        }
        let (detectGlass, detectBtn) = smallPill(
            "自动检测", #selector(detectTapped))
        let (addGlass, addBtn) = smallPill(
            "＋新增框", #selector(addBoxTapped))
        let (clearGlass, clearBtn) = smallPill(
            "清空", #selector(clearBoxTapped))
        let (brushGlass, brushBtn) = smallPill(
            "涂抹", #selector(brushTapped))
        let (undoGlass, _) = smallPill(
            "撤销", #selector(undoStrokeTapped))
        detectButton = detectBtn
        addBoxButton = addBtn
        clearBoxButton = clearBtn
        brushButton = brushBtn
        let boxRow = UIStackView(arrangedSubviews: [
            detectGlass, addGlass, brushGlass, undoGlass, clearGlass,
        ])
        boxRow.axis = .horizontal
        boxRow.spacing = 10
        boxRow.distribution = .fillEqually
        boxRow.setContentCompressionResistancePriority(
            .required, for: .vertical)

        // Engine choice (v5.14): glass segmented STTN /
        // per-frame LaMa, last choice remembered.
        let engineGlass = LASttnGlass.makeView(
            cornerRadius: 22, interactive: true)
        engineGlass.heightAnchor.constraint(
            equalToConstant: 44).isActive = true
        let segmented = UISegmentedControl(items:
            LASttnEngine.allCases.map(\.title))
        segmented.selectedSegmentIndex =
            LASttnEngine.allCases.firstIndex(of: engine) ?? 0
        segmented.addTarget(self, action: #selector(engineChanged),
                            for: .valueChanged)
        segmented.translatesAutoresizingMaskIntoConstraints = false
        engineGlass.contentView.addSubview(segmented)
        NSLayoutConstraint.activate([
            segmented.topAnchor.constraint(
                equalTo: engineGlass.contentView.topAnchor, constant: 4),
            segmented.bottomAnchor.constraint(
                equalTo: engineGlass.contentView.bottomAnchor, constant: -4),
            segmented.leadingAnchor.constraint(
                equalTo: engineGlass.contentView.leadingAnchor, constant: 4),
            segmented.trailingAnchor.constraint(
                equalTo: engineGlass.contentView.trailingAnchor, constant: -4),
        ])
        engineControl = segmented

        // Batch mode card with two radio options (batch only),
        // as in v1.11.
        let batchCard = makeBatchCard()
        batchCard.isHidden = !isBatch

        // Dual landing buttons (preview): overwrite (blue) /
        // save as new video, chosen before processing.
        let (overwriteGlass, overwriteButton) = LASttnGlass.pillButton(
            title: batchInfos.count > 1
                ? "覆盖 \(batchInfos.count) 条" : "覆盖原视频",
            tint: .systemBlue)
        overwriteButton.setTitleColor(.systemBlue, for: .normal)
        overwriteButton.addTarget(
            self, action: #selector(overwriteTapped),
            for: .touchUpInside)
        overwriteGlass.heightAnchor.constraint(
            equalToConstant: 52).isActive = true
        let (saveGlass, saveButton) = LASttnGlass.pillButton(
            title: "另存为新视频")
        saveButton.addTarget(self, action: #selector(saveCopyTapped),
                             for: .touchUpInside)
        saveGlass.heightAnchor.constraint(
            equalToConstant: 52).isActive = true
        let startGlass = UIStackView(arrangedSubviews: [
            overwriteGlass, saveGlass,
        ])
        startGlass.axis = .horizontal
        startGlass.spacing = 12
        startGlass.distribution = .fillEqually

        // Fixed control bar, always visible: timeline, box
        // buttons, batch options (batch only), start. The
        // preview takes every point above it.
        let panelStack = UIStackView(arrangedSubviews: [
            timeRow, boxRow, engineGlass, batchCard, startGlass,
        ])
        panelStack.axis = .vertical
        panelStack.spacing = 10
        panelStack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(frameContainer)
        view.addSubview(panelStack)
        NSLayoutConstraint.activate([
            frameContainer.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            frameContainer.leadingAnchor.constraint(
                equalTo: view.leadingAnchor, constant: 16),
            frameContainer.trailingAnchor.constraint(
                equalTo: view.trailingAnchor, constant: -16),
            frameContainer.bottomAnchor.constraint(
                equalTo: panelStack.topAnchor, constant: -8),
            panelStack.leadingAnchor.constraint(
                equalTo: view.leadingAnchor, constant: 16),
            panelStack.trailingAnchor.constraint(
                equalTo: view.trailingAnchor, constant: -16),
            panelStack.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -10),
        ])

        // Detecting overlay: glass card centred on the preview
        // while Vision samples frames.
        detectOverlay.isHidden = true
        detectOverlay.translatesAutoresizingMaskIntoConstraints = false
        let detectCard = LASttnGlass.makeView(cornerRadius: 20)
        detectCard.translatesAutoresizingMaskIntoConstraints = false
        let detectTitle = UILabel()
        detectTitle.text = "正在自动检测字幕…"
        detectTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        detectTitle.textColor = .label
        detectTitle.textAlignment = .center
        let detectSub = UILabel()
        detectSub.text = "抽样 12 帧识别文字位置"
        detectSub.font = .preferredFont(forTextStyle: .subheadline)
        detectSub.textColor = .secondaryLabel
        detectSub.textAlignment = .center
        let detectStack = UIStackView(arrangedSubviews: [
            detectTitle, detectSub,
        ])
        detectStack.axis = .vertical
        detectStack.spacing = 4
        detectStack.translatesAutoresizingMaskIntoConstraints = false
        detectCard.contentView.addSubview(detectStack)
        detectOverlay.addSubview(detectCard)
        view.addSubview(detectOverlay)
        NSLayoutConstraint.activate([
            detectOverlay.topAnchor.constraint(
                equalTo: frameContainer.topAnchor),
            detectOverlay.bottomAnchor.constraint(
                equalTo: frameContainer.bottomAnchor),
            detectOverlay.leadingAnchor.constraint(
                equalTo: frameContainer.leadingAnchor),
            detectOverlay.trailingAnchor.constraint(
                equalTo: frameContainer.trailingAnchor),
            detectCard.centerXAnchor.constraint(
                equalTo: detectOverlay.centerXAnchor),
            detectCard.centerYAnchor.constraint(
                equalTo: detectOverlay.centerYAnchor),
            detectStack.topAnchor.constraint(
                equalTo: detectCard.contentView.topAnchor,
                constant: 16),
            detectStack.bottomAnchor.constraint(
                equalTo: detectCard.contentView.bottomAnchor,
                constant: -16),
            detectStack.leadingAnchor.constraint(
                equalTo: detectCard.contentView.leadingAnchor,
                constant: 22),
            detectStack.trailingAnchor.constraint(
                equalTo: detectCard.contentView.trailingAnchor,
                constant: -22),
        ])

        overlay.videoAspect = info.displaySize.width
            / max(1, info.displaySize.height)
        updateBatchOptions()
        requestFrame(at: Double(slider.value), initial: true)
    }

    /// Batch options card (v1.11): two radio rows.
    private func makeBatchCard() -> UIView {
        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
        func optionRow(title: String, index: Int) -> UIView {
            let icon = UIImageView()
            icon.tintColor = .systemBlue
            icon.contentMode = .scaleAspectFit
            icon.widthAnchor.constraint(
                equalToConstant: 26).isActive = true
            icon.heightAnchor.constraint(
                equalToConstant: 26).isActive = true
            batchOptionIcons.append(icon)
            let titleLabel = UILabel()
            titleLabel.text = title
            titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
            titleLabel.textColor = .label
            let row = UIStackView(arrangedSubviews: [icon, titleLabel])
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 12
            row.isUserInteractionEnabled = true
            let tap = UITapGestureRecognizer(
                target: self, action: #selector(batchOptionTapped(_:)))
            row.addGestureRecognizer(tap)
            row.tag = index
            return row
        }
        let stack = UIStackView(arrangedSubviews: [
            optionRow(title: "套用首条的框", index: 0),
            optionRow(title: "每条各自自动检测", index: 1),
        ])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(
                equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(
                equalTo: card.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(
                equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(
                equalTo: card.trailingAnchor, constant: -16),
        ])
        return card
    }

    @objc private func engineChanged() {
        let index = engineControl.selectedSegmentIndex
        guard LASttnEngine.allCases.indices.contains(index) else { return }
        engine = LASttnEngine.allCases[index]
        LASttnEngine.remembered = engine
    }

    @objc private func batchOptionTapped(
        _ gesture: UITapGestureRecognizer) {
        batchPerItemDetect = gesture.view?.tag == 1
        updateBatchOptions()
    }

    /// Refresh the batch radio icons.
    private func updateBatchOptions() {
        for (index, icon) in batchOptionIcons.enumerated() {
            let selected = (index == 1) == batchPerItemDetect
            icon.image = UIImage(systemName: selected
                ? "largecircle.fill.circle" : "circle")
            icon.tintColor = selected ? .systemBlue : .tertiaryLabel
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutPreview()
        overlay.setNeedsDisplay()
    }

    /// Size the zoomable content to the scroll view and place the
    /// frame + overlay at the aspect-fit rect inside it.
    private func layoutPreview() {
        let size = scrollView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let aspect = info.displaySize.width
            / max(1, info.displaySize.height)
        var rect = CGRect(origin: .zero, size: size)
        if size.width / size.height > aspect {
            rect.size.width = size.height * aspect
            rect.origin.x = (size.width - rect.width) / 2
        } else {
            rect.size.height = size.width / aspect
            rect.origin.y = (size.height - rect.height) / 2
        }
        if size != lastPreviewSize {
            lastPreviewSize = size
            scrollView.zoomScale = 1
            scrollView.contentOffset = .zero
            scrollView.contentSize = size
            contentView.frame = CGRect(origin: .zero, size: size)
        }
        imageView.frame = rect
        overlay.frame = rect
    }

    @objc private func previewDoubleTapped(
        _ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: contentView)
            let w = scrollView.bounds.width / 2.5
            let h = scrollView.bounds.height / 2.5
            scrollView.zoom(
                to: CGRect(x: point.x - w / 2, y: point.y - h / 2,
                           width: w, height: h),
                animated: true)
        }
    }

    @objc private func reselect() {
        onFinish(0, [], true)
    }

    private func selectionsPx(for video: LASttnVideoInfo) -> [CGRect] {
        overlay.normalizedRects.map { n in
            CGRect(
                x: n.minX * video.displaySize.width,
                y: n.minY * video.displaySize.height,
                width: n.width * video.displaySize.width,
                height: n.height * video.displaySize.height)
        }
    }

    // MARK: Auto-detect / box editing

    @objc private func detectTapped() {
        guard !detecting else { return }
        detecting = true
        detectButton.setTitle("检测中…", for: .normal)
        detectButton.isEnabled = false
        addBoxButton.isEnabled = false
        clearBoxButton.isEnabled = false
        detectOverlay.isHidden = false
        let videoInfo = info
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let rects = try await LASttnTextDetector.detect(info: videoInfo)
                await MainActor.run {
                    self?.finishDetect(rects: rects)
                }
            } catch {
                await MainActor.run {
                    self?.finishDetect(rects: nil)
                    self?.showAlert(
                        title: "自动检测失败",
                        message: "\((error as? LASttnError)?.description ?? error.localizedDescription)\n可以手动框选或新增框。")
                }
            }
        }
    }

    private func finishDetect(rects: [CGRect]?) {
        detecting = false
        detectButton.setTitle("自动检测", for: .normal)
        detectButton.isEnabled = true
        addBoxButton.isEnabled = true
        clearBoxButton.isEnabled = true
        detectOverlay.isHidden = true
        guard let rects else { return }
        if rects.isEmpty {
            showAlert(
                title: "没检测到字幕区域",
                message: "画面里没识别到成片文字。可以手动拖动选框，或点「＋新增框」添加多个框。")
            return
        }
        overlay.normalizedRects = rects
        overlay.selectedIndex = rects.count - 1
        overlay.setNeedsDisplay()
    }

    @objc private func addBoxTapped() {
        overlay.brushMode = false
        refreshBrushButton()
        overlay.addBox()
    }

    @objc private func brushTapped() {
        overlay.brushMode.toggle()
        refreshBrushButton()
        overlay.setNeedsDisplay()
    }

    private func refreshBrushButton() {
        brushButton.setTitle(
            overlay.brushMode ? "涂抹中" : "涂抹", for: .normal)
        brushButton.setTitleColor(
            overlay.brushMode ? .systemRed : .label, for: .normal)
    }

    @objc private func undoStrokeTapped() {
        overlay.undoLastStroke()
    }

    @objc private func clearBoxTapped() {
        overlay.normalizedRects = []
        overlay.clearBrush()
        overlay.selectedIndex = -1
        overlay.setNeedsDisplay()
    }

    @objc private func sliderChanged() {
        currentTimeLabel.text = LASttnFormat.clock(Double(slider.value))
        requestFrame(at: Double(slider.value))
    }

    @objc private func sliderEnded() {
        // Settle exactly on the released frame.
        requestFrame(at: Double(slider.value))
    }

    /// Live scrub preview: one persistent generator with zero
    /// time tolerance so the frame shown is the frame at the
    /// playhead. Requests coalesce latest-wins: while a frame
    /// is generating, newer slider positions just replace the
    /// pending time, and the loop picks it up next — never
    /// cancelling in-flight work (cancelling on every slider
    /// tick was why dragging showed no frame movement).
    /// The initial load retries (direct-read iCloud files can
    /// fail intermittently right after download / on re-open)
    /// and alerts once with the real reason; scrub failures
    /// keep the last good frame silently.
    private func requestFrame(at seconds: Double,
                              initial: Bool = false) {
        currentTimeLabel.text = LASttnFormat.clock(seconds)
        pendingScrubTime = seconds
        guard scrubTask == nil else { return }
        scrubTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.scrubTask = nil }
            if self.scrubGenerator == nil {
                let asset = self.info.retainedAsset
                    ?? AVURLAsset(url: self.info.url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 1280, height: 1280)
                gen.requestedTimeToleranceBefore = .zero
                gen.requestedTimeToleranceAfter = .zero
                self.scrubGenerator = gen
            }
            guard let gen = self.scrubGenerator else { return }
            var isInitial = initial
            while let target = self.pendingScrubTime {
                self.pendingScrubTime = nil
                let time = CMTime(seconds: target,
                                  preferredTimescale: 600)
                var lastError: Error?
                let attempts = (isInitial
                    && self.imageView.image == nil) ? 3 : 1
                for attempt in 0..<attempts {
                    do {
                        let result = try await gen.image(at: time)
                        self.imageView.image =
                            UIImage(cgImage: result.image)
                        lastError = nil
                        break
                    } catch {
                        lastError = error
                        if attempt < attempts - 1 {
                            try? await Task.sleep(
                                nanoseconds: UInt64(attempt + 1)
                                    * 400_000_000)
                        }
                    }
                }
                if isInitial, self.imageView.image == nil,
                   !self.frameAlertShown {
                    self.frameAlertShown = true
                    self.showAlert(
                        title: "预览帧读取失败",
                        message: "「\(self.info.displayName)」重试 3 次仍读不出画面：\(lastError?.localizedDescription ?? "未知错误")。可能是 iCloud 原片还没下载完，返回等下载完成再重选。")
                }
                isInitial = false
            }
        }
    }

    @objc private func overwriteTapped() {
        saveCopy = false
        startTapped()
    }

    @objc private func saveCopyTapped() {
        saveCopy = true
        startTapped()
    }

    @objc private func startTapped() {
        guard !detecting else { return }
        let videos = isBatch ? batchInfos : [info]
        let perItem = isBatch && batchPerItemDetect
        if !perItem, overlay.normalizedRects.isEmpty,
           overlay.brushStrokes.isEmpty {
            showAlert(
                title: "还没有选区",
                message: "先点「自动检测」识别字幕区域，或点「＋新增框」框选、「涂抹」手动涂抹。")
            return
        }
        let requests = videos.map { video in
            LASttnRequest(
                info: video,
                selectionsPx: perItem ? [] : selectionsPx(for: video),
                quality: quality,
                engine: engine,
                autoDetect: perItem,
                brushStrokes: overlay.brushStrokes)
        }
        if videos.contains(where: { $0.isHDR }) {
            let alert = UIAlertController(
                title: "这是 HDR 视频",
                message: "v1 按 SDR 处理，成品会降为 SDR（亮度和色彩范围会变），音频不变。继续吗？",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(
                title: "继续处理", style: .default) { [weak self] _ in
                self?.pushProcessing(requests)
            })
            present(alert, animated: true)
        } else {
            pushProcessing(requests)
        }
    }

    private func pushProcessing(_ requests: [LASttnRequest]) {
        guard !pushedProcessing else { return }
        pushedProcessing = true
        let vc = LASttnProcessingViewController(
            requests: requests, importFailures: importFailures,
            saveCopy: saveCopy, onItemDone: onItemDone,
            onFinish: onFinish)
        navigationController?.pushViewController(vc, animated: true)
    }
}

@available(iOS 17.0, *)
extension LASttnCropViewController: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        contentView
    }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        overlay.zoomScale = scrollView.zoomScale
        overlay.setNeedsDisplay()
    }
}

/// Multi-box selection overlay: dim outside all boxes, white
/// border + label for unselected, blue border + corner handles +
/// red delete button for the selected box. Boxes stored
/// normalized to the displayed video rect, so pinch zoom never
/// changes the coordinates that reach the processor.
@available(iOS 17.0, *)
final class LASttnSelectionOverlayView: UIView {
    var videoAspect: CGFloat = 16.0 / 9.0 // width / height
    var normalizedRects: [CGRect] = [
        CGRect(x: 0.10, y: 0.76, width: 0.80, height: 0.14),
    ]
    var selectedIndex: Int = 0
    var onChange: (() -> Void)?
    /// v5.19 manual brush: strokes coexist with boxes.
    /// v5.21: brush paints via raw touches, so the box pan/tap
    /// recognizers must be off in brush mode -- they default to
    /// cancelsTouchesInView, and the pan recognizer beginning
    /// mid-drag sent touchesCancelled, wiping the stroke
    /// (painting appeared completely dead in v5.20).
    var brushMode = false {
        didSet {
            panRecognizer?.isEnabled = !brushMode
            tapRecognizer?.isEnabled = !brushMode
        }
    }
    private var panRecognizer: UIPanGestureRecognizer?
    private var tapRecognizer: UITapGestureRecognizer?
    var brushStrokes: [LASttnBrushStroke] = []
    var zoomScale: CGFloat = 1
    private var currentStroke: [CGPoint] = []
    // v5.20 incremental brush rendering: one CAShapeLayer per
    // touch batch (never a full redraw of every stroke), a
    // predicted-touch tip layer so the stroke keeps up with
    // the finger, undo removes the last stroke's layers.
    private var strokeLayerGroups: [[CAShapeLayer]] = []
    private var currentLayers: [CAShapeLayer] = []
    private var predictedLayer: CAShapeLayer?
    private var lastDisplayPoint: CGPoint?
    private var lastBoundsSize: CGSize = .zero

    private enum DragMode { case move, corner(Int) }
    private var dragMode: DragMode?
    private var dragStart: CGPoint = .zero
    private var rectAtDragStart: CGRect = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        let pan = UIPanGestureRecognizer(
            target: self, action: #selector(handlePan(_:)))
        pan.cancelsTouchesInView = false
        panRecognizer = pan
        addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(
            target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tapRecognizer = tap
        addGestureRecognizer(tap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    func addBox() {
        // New box centred, slightly offset per existing count so
        // repeated adds do not stack invisibly.
        let offset = CGFloat(normalizedRects.count % 5) * 0.03
        normalizedRects.append(CGRect(
            x: 0.20 + offset, y: 0.42 + offset,
            width: 0.60, height: 0.12))
        selectedIndex = normalizedRects.count - 1
        setNeedsDisplay()
        onChange?()
    }

    /// Displayed video rect inside this view (aspect-fit).
    var videoRect: CGRect {
        let boundsAspect = bounds.width / max(1, bounds.height)
        if boundsAspect > videoAspect {
            let w = bounds.height * videoAspect
            return CGRect(x: (bounds.width - w) / 2, y: 0,
                          width: w, height: bounds.height)
        }
        let h = bounds.width / videoAspect
        return CGRect(x: 0, y: (bounds.height - h) / 2,
                      width: bounds.width, height: h)
    }

    private func displayRect(_ normalized: CGRect) -> CGRect {
        let v = videoRect
        return CGRect(
            x: v.minX + normalized.minX * v.width,
            y: v.minY + normalized.minY * v.height,
            width: normalized.width * v.width,
            height: normalized.height * v.height)
    }

    private func corners(of rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.minX, y: rect.maxY),
         CGPoint(x: rect.maxX, y: rect.maxY)]
    }

    private func deleteCenter(of rect: CGRect) -> CGPoint {
        CGPoint(x: rect.maxX, y: rect.minY)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let displayRects = normalizedRects.map(displayRect)
        // Dim outside every box (even-odd fill).
        let dimPath = UIBezierPath(rect: videoRect)
        for sel in displayRects {
            dimPath.append(UIBezierPath(rect: sel))
        }
        dimPath.usesEvenOddFillRule = true
        UIColor.black.withAlphaComponent(0.28).setFill()
        dimPath.fill()
        for (index, sel) in displayRects.enumerated() {
            let selected = index == selectedIndex
            (selected ? UIColor.systemBlue : UIColor.white).setStroke()
            let border = UIBezierPath(rect: sel)
            border.lineWidth = selected ? 2.5 : 2
            border.stroke()
            // Label tag at top-left.
            let label = "区域 \(index + 1)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: UIColor.white,
            ]
            let textSize = label.size(withAttributes: attrs)
            let tag = CGRect(
                x: sel.minX, y: max(videoRect.minY, sel.minY - 20),
                width: textSize.width + 12, height: 20)
            (selected ? UIColor.systemBlue
                : UIColor.black.withAlphaComponent(0.55)).setFill()
            UIBezierPath(roundedRect: tag, cornerRadius: 6).fill()
            label.draw(
                at: CGPoint(x: tag.minX + 6,
                            y: tag.minY + (20 - textSize.height) / 2),
                withAttributes: attrs)
            guard selected else { continue }
            // Corner handles.
            for corner in corners(of: sel) {
                let handle = CGRect(x: corner.x - 9, y: corner.y - 9,
                                    width: 18, height: 18)
                UIColor.white.setFill()
                ctx.fillEllipse(in: handle)
                UIColor.systemBlue.setStroke()
                let ring = UIBezierPath(ovalIn: handle)
                ring.lineWidth = 3
                ring.stroke()
            }
            // Red delete button at top-right corner.
            let center = deleteCenter(of: sel)
            let button = CGRect(x: center.x - 13, y: center.y - 13,
                                width: 26, height: 26)
            UIColor.systemRed.setFill()
            ctx.fillEllipse(in: button)
            UIColor.white.setStroke()
            let cross = UIBezierPath()
            cross.move(to: CGPoint(x: center.x - 5, y: center.y - 5))
            cross.addLine(to: CGPoint(x: center.x + 5, y: center.y + 5))
            cross.move(to: CGPoint(x: center.x + 5, y: center.y - 5))
            cross.addLine(to: CGPoint(x: center.x - 5, y: center.y + 5))
            cross.lineWidth = 2.5
            cross.lineCapStyle = .round
            cross.stroke()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            rebuildStrokeLayers()
        }
    }

    private func makeStrokeLayer(widthNorm: CGFloat) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.frame = bounds
        layer.strokeColor = UIColor.systemRed
            .withAlphaComponent(0.45).cgColor
        layer.fillColor = nil
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.lineWidth = max(0.5, widthNorm * videoRect.width)
        layer.contentsScale = UIScreen.main.scale
            * min(4, max(1, zoomScale))
        self.layer.addSublayer(layer)
        return layer
    }

    private func displayPoint(_ n: CGPoint) -> CGPoint {
        let v = videoRect
        return CGPoint(x: v.minX + n.x * v.width,
                       y: v.minY + n.y * v.height)
    }

    private func rebuildStrokeLayers() {
        for group in strokeLayerGroups {
            group.forEach { $0.removeFromSuperlayer() }
        }
        strokeLayerGroups = brushStrokes.map { stroke in
            let layer = makeStrokeLayer(widthNorm: stroke.widthNorm)
            let path = CGMutablePath()
            for (i, pt) in stroke.points.enumerated() {
                let q = displayPoint(pt)
                if i == 0 { path.move(to: q) }
                else { path.addLine(to: q) }
            }
            if stroke.points.count == 1, let pt = stroke.points.first {
                let q = displayPoint(pt)
                path.addLine(to: CGPoint(x: q.x + 0.1, y: q.y))
            }
            layer.path = path
            return [layer]
        }
    }

    func clearBrush() {
        brushStrokes = []
        currentStroke = []
        for group in strokeLayerGroups {
            group.forEach { $0.removeFromSuperlayer() }
        }
        strokeLayerGroups = []
        currentLayers.forEach { $0.removeFromSuperlayer() }
        currentLayers = []
        predictedLayer?.removeFromSuperlayer()
        predictedLayer = nil
    }

    func undoLastStroke() {
        guard !brushStrokes.isEmpty else { return }
        brushStrokes.removeLast()
        if !strokeLayerGroups.isEmpty {
            strokeLayerGroups.removeLast()
                .forEach { $0.removeFromSuperlayer() }
        }
        onChange?()
    }

    private func normalizedPoint(_ point: CGPoint) -> CGPoint {
        let v = videoRect
        return CGPoint(
            x: min(1, max(0, (point.x - v.minX) / max(1, v.width))),
            y: min(1, max(0, (point.y - v.minY) / max(1, v.height))))
    }

    // Direct touches (not the pan recognizer, whose movement
    // threshold + the scroll view's touch delay made painting
    // lag): coalesced samples for accuracy, predicted samples
    // for a tip that tracks the finger. Sampling threshold is
    // in screen points, so zooming in keeps points dense.
    override func touchesBegan(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        guard brushMode, let touch = touches.first else {
            super.touchesBegan(touches, with: event); return
        }
        let point = touch.location(in: self)
        currentStroke = [normalizedPoint(point)]
        lastDisplayPoint = point
        let layer = makeStrokeLayer(widthNorm: currentBrushWidth())
        let path = CGMutablePath()
        path.move(to: point)
        path.addLine(to: CGPoint(x: point.x + 0.1, y: point.y))
        layer.path = path
        currentLayers = [layer]
    }

    override func touchesMoved(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        guard brushMode, let touch = touches.first,
              !currentStroke.isEmpty else {
            super.touchesMoved(touches, with: event); return
        }
        let samples = event?.coalescedTouches(for: touch) ?? [touch]
        let path = CGMutablePath()
        var started = false
        for sample in samples {
            let point = sample.location(in: self)
            if let last = lastDisplayPoint,
               hypot(point.x - last.x, point.y - last.y)
                   * max(1, zoomScale) < 1.5 { continue }
            if !started, let last = lastDisplayPoint {
                path.move(to: last); started = true
            }
            path.addLine(to: point)
            currentStroke.append(normalizedPoint(point))
            lastDisplayPoint = point
        }
        if started {
            let layer = makeStrokeLayer(widthNorm: currentBrushWidth())
            layer.path = path
            currentLayers.append(layer)
        }
        // Predicted tip: display only, never committed.
        if let predicted = event?.predictedTouches(for: touch),
           !predicted.isEmpty, let last = lastDisplayPoint {
            if predictedLayer == nil {
                predictedLayer = makeStrokeLayer(
                    widthNorm: currentBrushWidth())
            }
            let tip = CGMutablePath()
            tip.move(to: last)
            for sample in predicted {
                tip.addLine(to: sample.location(in: self))
            }
            predictedLayer?.path = tip
        } else {
            predictedLayer?.path = nil
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>,
                               with event: UIEvent?) {
        guard brushMode, !currentStroke.isEmpty else {
            super.touchesEnded(touches, with: event); return
        }
        predictedLayer?.removeFromSuperlayer()
        predictedLayer = nil
        brushStrokes.append(LASttnBrushStroke(
            points: currentStroke, widthNorm: currentBrushWidth()))
        strokeLayerGroups.append(currentLayers)
        currentLayers = []
        currentStroke = []
        lastDisplayPoint = nil
        onChange?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>,
                                   with event: UIEvent?) {
        currentLayers.forEach { $0.removeFromSuperlayer() }
        currentLayers = []
        predictedLayer?.removeFromSuperlayer()
        predictedLayer = nil
        currentStroke = []
        lastDisplayPoint = nil
        super.touchesCancelled(touches, with: event)
    }

    private func deleteSelected() {
        guard normalizedRects.indices.contains(selectedIndex) else {
            return
        }
        normalizedRects.remove(at: selectedIndex)
        selectedIndex = min(selectedIndex, normalizedRects.count - 1)
        setNeedsDisplay()
        onChange?()
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard !brushMode else { return }
        let point = gesture.location(in: self)
        if normalizedRects.indices.contains(selectedIndex) {
            let sel = displayRect(normalizedRects[selectedIndex])
            let center = deleteCenter(of: sel)
            if hypot(point.x - center.x, point.y - center.y) <= 22 {
                deleteSelected()
                return
            }
        }
        // Select topmost box under the tap.
        for index in normalizedRects.indices.reversed() {
            if displayRect(normalizedRects[index])
                .insetBy(dx: -8, dy: -8).contains(point) {
                selectedIndex = index
                setNeedsDisplay()
                return
            }
        }
    }

    private func currentBrushWidth() -> CGFloat {
        // Constant on-screen brush (~14pt) at any zoom:
        // zooming in paints finer in video coordinates.
        max(0.002, 0.035 / max(1, zoomScale))
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        let v = videoRect
        if brushMode { return } // touches paint directly
        switch gesture.state {
        case .began:
            dragStart = point
            dragMode = nil
            // Corners of the selected box first.
            if normalizedRects.indices.contains(selectedIndex) {
                let sel = displayRect(normalizedRects[selectedIndex])
                for (index, corner) in corners(of: sel).enumerated()
                where hypot(point.x - corner.x,
                            point.y - corner.y) <= 30 {
                    dragMode = .corner(index)
                    break
                }
            }
            if dragMode == nil {
                // Inside any box: select it and move it.
                for index in normalizedRects.indices.reversed() {
                    if displayRect(normalizedRects[index])
                        .insetBy(dx: -12, dy: -12).contains(point) {
                        selectedIndex = index
                        dragMode = .move
                        setNeedsDisplay()
                        break
                    }
                }
            }
            if normalizedRects.indices.contains(selectedIndex) {
                rectAtDragStart = normalizedRects[selectedIndex]
            }
        case .changed:
            guard let mode = dragMode, v.width > 0, v.height > 0,
                  normalizedRects.indices.contains(selectedIndex)
            else { return }
            let dx = (point.x - dragStart.x) / v.width
            let dy = (point.y - dragStart.y) / v.height
            var r = rectAtDragStart
            let minW: CGFloat = 0.05, minH: CGFloat = 0.02
            switch mode {
            case .move:
                r.origin.x = min(max(0, r.origin.x + dx), 1 - r.width)
                r.origin.y = min(max(0, r.origin.y + dy), 1 - r.height)
            case .corner(let index):
                // 0 TL, 1 TR, 2 BL, 3 BR
                if index == 0 || index == 2 {
                    let newX = min(max(0, r.minX + dx), r.maxX - minW)
                    r.size.width = r.maxX - newX
                    r.origin.x = newX
                } else {
                    r.size.width = min(max(minW, r.width + dx), 1 - r.minX)
                }
                if index == 0 || index == 1 {
                    let newY = min(max(0, r.minY + dy), r.maxY - minH)
                    r.size.height = r.maxY - newY
                    r.origin.y = newY
                } else {
                    r.size.height = min(max(minH, r.height + dy), 1 - r.minY)
                }
            }
            normalizedRects[selectedIndex] = r
            setNeedsDisplay()
            onChange?()
        default:
            dragMode = nil
        }
    }
}

// Ported from QuZimu v1.10 (~/workspace/quzimu-cloud),
// renamed LASttn* for LocalAlbum. Parity port: keep in
// sync with the standalone app when fixing the engine.
import AVFoundation
import UIKit

/// Crop screen (preview 02): video frame, draggable/resizable
/// selection, playhead slider, glass control panel with tier
/// segmented control, estimate and bold start button.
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
    private var isBatch: Bool { batchInfos.count > 1 }
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let imageView = UIImageView()
    private var lastPreviewSize: CGSize = .zero
    private let overlay = LASttnSelectionOverlayView()
    private let slider = UISlider()
    private let currentTimeLabel = UILabel()
    private let totalTimeLabel = UILabel()
    private let estimateLabel = UILabel()
    private let segmented = UISegmentedControl(
        items: [LASttnQuality.quality.title, LASttnQuality.fast.title])
    private var generator: AVAssetImageGenerator?
    private var frameTask: Task<Void, Never>?
    private var quality: LASttnQuality = .quality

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
            ? "框选水印（共 \(batchInfos.count) 条）" : "框选水印"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "取消", style: .plain, target: self,
            action: #selector(reselect))

        // Video frame area: takes all leftover height so the frame
        // is as large as possible (portrait video = tall preview).
        // Pinch / two-finger pan zooms for precise selection; the
        // selection is stored normalized, so zoom never changes
        // the coordinates that reach the processor.
        let frameContainer = UIView()
        frameContainer.backgroundColor = .secondarySystemBackground
        frameContainer.layer.cornerRadius = 20
        frameContainer.layer.cornerCurve = .continuous
        frameContainer.clipsToBounds = true
        frameContainer.setContentCompressionResistancePriority(
            .defaultLow, for: .vertical)
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.delegate = self
        scrollView.panGestureRecognizer.minimumNumberOfTouches = 2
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
        scrollView.addGestureRecognizer(doubleTap)
        overlay.onChange = { [weak self] in self?.updateEstimate() }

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
        let timeRow = UIStackView(arrangedSubviews: [
            currentTimeLabel, slider, totalTimeLabel,
        ])
        timeRow.axis = .horizontal
        timeRow.alignment = .center
        timeRow.spacing = 12
        timeRow.heightAnchor.constraint(equalToConstant: 40).isActive = true

        let hint = UILabel()
        hint.text = batchInfos.count > 1
            ? "在第一条上框住水印，同一位置会套用到全部 \(batchInfos.count) 条，逐条处理。点开始覆盖原视频，长按开始另存副本。"
            : "拖动选框框住水印，拖四角调整大小；双指缩放平移可精细框选。点开始覆盖原视频，长按开始另存副本。"
        hint.font = .preferredFont(forTextStyle: .subheadline)
        hint.textColor = .secondaryLabel
        hint.numberOfLines = 0
        hint.setContentCompressionResistancePriority(.required, for: .vertical)

        // LASttnGlass control panel (fixed heights throughout).
        let panel = LASttnGlass.makeView(cornerRadius: 28)
        panel.setContentCompressionResistancePriority(.required, for: .vertical)
        segmented.selectedSegmentIndex = 0
        segmented.addTarget(self, action: #selector(tierChanged),
                            for: .valueChanged)
        segmented.heightAnchor.constraint(equalToConstant: 44).isActive = true
        estimateLabel.font = .preferredFont(forTextStyle: .subheadline)
        estimateLabel.textColor = .secondaryLabel
        estimateLabel.adjustsFontSizeToFitWidth = true
        estimateLabel.minimumScaleFactor = 0.8
        estimateLabel.heightAnchor.constraint(
            equalToConstant: 22).isActive = true
        estimateLabel.setContentCompressionResistancePriority(
            .required, for: .vertical)
        let (startGlass, startButton) = LASttnGlass.pillButton(
            title: batchInfos.count > 1
                ? "开始处理 \(batchInfos.count) 条" : "开始处理")
        startButton.addTarget(self, action: #selector(startTapped),
                              for: .touchUpInside)
        let longPress = UILongPressGestureRecognizer(
            target: self, action: #selector(startLongPressed(_:)))
        longPress.minimumPressDuration = 0.45
        startButton.addGestureRecognizer(longPress)
        startGlass.heightAnchor.constraint(equalToConstant: 52).isActive = true

        let panelStack = UIStackView(arrangedSubviews: [
            segmented, estimateLabel, startGlass,
        ])
        panelStack.axis = .vertical
        panelStack.spacing = 10
        panelStack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(panelStack)
        NSLayoutConstraint.activate([
            panelStack.topAnchor.constraint(
                equalTo: panel.contentView.topAnchor, constant: 14),
            panelStack.bottomAnchor.constraint(
                equalTo: panel.contentView.bottomAnchor, constant: -14),
            panelStack.leadingAnchor.constraint(
                equalTo: panel.contentView.leadingAnchor, constant: 14),
            panelStack.trailingAnchor.constraint(
                equalTo: panel.contentView.trailingAnchor, constant: -14),
        ])

        let stack = UIStackView(arrangedSubviews: [
            frameContainer, timeRow, hint, panel,
        ])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(
                equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(
                equalTo: view.trailingAnchor, constant: -20),
            frameContainer.heightAnchor.constraint(
                greaterThanOrEqualToConstant: 200),
        ])

        overlay.videoAspect = info.displaySize.width
            / max(1, info.displaySize.height)
        updateEstimate()
        loadFrame(at: Double(slider.value))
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

    @objc private func tierChanged() {
        quality = segmented.selectedSegmentIndex == 0 ? .quality : .fast
        updateEstimate()
    }

    private func selectionPx() -> CGRect {
        selectionPx(for: info)
    }

    private func selectionPx(for video: LASttnVideoInfo) -> CGRect {
        let n = overlay.normalizedRect
        return CGRect(
            x: n.minX * video.displaySize.width,
            y: n.minY * video.displaySize.height,
            width: n.width * video.displaySize.width,
            height: n.height * video.displaySize.height)
    }

    private func updateEstimate() {
        let videos = isBatch ? batchInfos : [info]
        var seconds = 0.0
        var maxStrips = 1
        for video in videos {
            let geo = LASttnProcessor.geometry(
                displaySize: video.displaySize,
                selectionPx: selectionPx(for: video))
            let strips = max(1, geo.stripTops.count)
            maxStrips = max(maxStrips, strips)
            seconds += video.duration * quality.secondsPerVideoSecond
                * Double(strips) * 1.15 + 2
        }
        var text = "预计\(LASttnFormat.estimate(seconds)) · 音频原样保留"
        if isBatch { text = "共 \(videos.count) 条 · " + text }
        if maxStrips > 1 { text += " · 选框高，分 \(maxStrips) 条处理" }
        estimateLabel.text = text
    }

    @objc private func sliderChanged() {
        currentTimeLabel.text = LASttnFormat.clock(Double(slider.value))
        loadFrame(at: Double(slider.value))
    }

    private func loadFrame(at seconds: Double) {
        currentTimeLabel.text = LASttnFormat.clock(seconds)
        frameTask?.cancel()
        let asset = AVURLAsset(url: info.url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5,
                                                  preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5,
                                                 preferredTimescale: 600)
        generator = gen
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        frameTask = Task { [weak self] in
            do {
                let result = try await gen.image(at: time)
                if Task.isCancelled { return }
                await MainActor.run {
                    self?.imageView.image = UIImage(cgImage: result.image)
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self?.showAlert(
                        title: "预览帧读取失败",
                        message: error.localizedDescription)
                }
            }
        }
    }

    private var saveCopy = false
    private var pushedProcessing = false

    @objc private func startLongPressed(
        _ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        saveCopy = true
        startTapped()
    }

    @objc private func startTapped() {
        let videos = isBatch ? batchInfos : [info]
        let requests = videos.map {
            LASttnRequest(info: $0, selectionPx: selectionPx(for: $0),
                           quality: quality)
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
        // Long-press fires start, then touch-up would fire it
        // again; only the first push counts.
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
}

/// Selection overlay: dim outside, white border, blue-ring corner
/// handles. Selection stored normalized to the displayed video rect.
@available(iOS 17.0, *)
final class LASttnSelectionOverlayView: UIView {
    var videoAspect: CGFloat = 16.0 / 9.0 // width / height
    var normalizedRect = CGRect(x: 0.10, y: 0.76, width: 0.80, height: 0.14)
    var onChange: (() -> Void)?

    private enum DragMode { case move, corner(Int) }
    private var dragMode: DragMode?
    private var dragStart: CGPoint = .zero
    private var rectAtDragStart: CGRect = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        addGestureRecognizer(UIPanGestureRecognizer(
            target: self, action: #selector(handlePan(_:))))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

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

    private var selectionRect: CGRect {
        let v = videoRect
        return CGRect(
            x: v.minX + normalizedRect.minX * v.width,
            y: v.minY + normalizedRect.minY * v.height,
            width: normalizedRect.width * v.width,
            height: normalizedRect.height * v.height)
    }

    private var corners: [CGPoint] {
        let r = selectionRect
        return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let sel = selectionRect
        // Dim outside the selection (within the video rect).
        let dimPath = UIBezierPath(rect: videoRect)
        dimPath.append(UIBezierPath(rect: sel).reversing())
        UIColor.black.withAlphaComponent(0.28).setFill()
        dimPath.fill()
        // Border.
        UIColor.white.setStroke()
        let border = UIBezierPath(rect: sel)
        border.lineWidth = 2
        border.stroke()
        // Handles.
        for corner in corners {
            let handle = CGRect(x: corner.x - 9, y: corner.y - 9,
                                width: 18, height: 18)
            UIColor.white.setFill()
            ctx.fillEllipse(in: handle)
            UIColor.systemBlue.setStroke()
            let ring = UIBezierPath(ovalIn: handle)
            ring.lineWidth = 3
            ring.stroke()
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        let v = videoRect
        switch gesture.state {
        case .began:
            dragStart = point
            rectAtDragStart = normalizedRect
            dragMode = nil
            for (index, corner) in corners.enumerated()
            where hypot(point.x - corner.x, point.y - corner.y) <= 30 {
                dragMode = .corner(index)
                break
            }
            if dragMode == nil, selectionRect.insetBy(dx: -12, dy: -12)
                .contains(point) {
                dragMode = .move
            }
        case .changed:
            guard let mode = dragMode, v.width > 0, v.height > 0 else {
                return
            }
            let dx = (point.x - dragStart.x) / v.width
            let dy = (point.y - dragStart.y) / v.height
            var r = rectAtDragStart
            let minW: CGFloat = 0.08, minH: CGFloat = 0.03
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
            normalizedRect = r
            setNeedsDisplay()
            onChange?()
        default:
            dragMode = nil
        }
    }
}

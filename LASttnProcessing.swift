// Ported from QuZimu v1.15 (~/workspace/quzimu-cloud),
// renamed LASttn* for LocalAlbum. Parity port: keep in
// sync with the standalone app when fixing the engine.
import UIKit

/// Processing screen (preview 03): current-frame preview, big
/// percent + determinate progress + remaining time, frame counts,
/// thermal note, glass cancel; completion actions when done.
/// Percent/progress/status have required compression resistance and
/// fixed heights so they can never be squeezed out (bench v2 bug);
/// the preview image is the flexible element.
@available(iOS 17.0, *)
final class LASttnProcessingViewController: UIViewController {
    private var requests: [LASttnRequest]
    private let importFailures: [String]
    private let saveCopy: Bool
    private let onItemDone: (Int, URL, Bool, @escaping (Bool, String?) -> Void) -> Void
    private let onFinish: (Int, [String], Bool) -> Void
    private var modelsReady = false
    private var currentIndex = 0
    private var successCount = 0
    private var failures: [String] = []
    private var request: LASttnRequest { requests[currentIndex] }
    private var isBatch: Bool { requests.count > 1 }
    private var token = LASttnCancellationToken()
    private var processor: LASttnProcessor?
    private var task: Task<Void, Never>?
    private var started = false
    private var finished = false
    private var outputURL: URL?
    private var startDate = Date()
    private var lastPreview: UIImage?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    private let subtitleLabel = UILabel()
    private let previewView = UIImageView()
    private let percentLabel = UILabel()
    private let remainingLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let statusLabel = UILabel()
    private let thermalLabel = UILabel()
    private var cancelGlass: UIVisualEffectView!
    private var cancelButton: UIButton!
    private let doneCard = UIView()
    private let doneTitle = UILabel()
    private let doneDetail = UILabel()
    private var doneButtons: [UIButton] = []
    private var doneCardHeight: NSLayoutConstraint!

    init(requests: [LASttnRequest], importFailures: [String] = [],
         saveCopy: Bool, onItemDone: @escaping (Int, URL, Bool, @escaping (Bool, String?) -> Void) -> Void,
         onFinish: @escaping (Int, [String], Bool) -> Void) {
        self.requests = requests
        self.importFailures = importFailures
        self.saveCopy = saveCopy
        self.onItemDone = onItemDone
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    private func batchSubtitle() -> String {
        isBatch
            ? "第 \(currentIndex + 1)/\(requests.count) 条 · "
                + request.info.displayName
            : request.info.displayName
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "处理中"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.hidesBackButton = true
        view.backgroundColor = .systemBackground

        subtitleLabel.text = batchSubtitle()
        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.heightAnchor.constraint(
            equalToConstant: 22).isActive = true

        previewView.contentMode = .scaleAspectFit
        previewView.backgroundColor = .secondarySystemBackground
        previewView.layer.cornerRadius = 20
        previewView.layer.cornerCurve = .continuous
        previewView.clipsToBounds = true
        previewView.setContentCompressionResistancePriority(
            .defaultLow, for: .vertical)
        previewView.heightAnchor.constraint(
            greaterThanOrEqualToConstant: 80).isActive = true

        percentLabel.text = "0%"
        percentLabel.font = .monospacedDigitSystemFont(
            ofSize: 40, weight: .bold)
        percentLabel.setContentCompressionResistancePriority(
            .required, for: .vertical)
        remainingLabel.text = "估算中…"
        remainingLabel.font = .preferredFont(forTextStyle: .body)
        remainingLabel.textColor = .secondaryLabel
        remainingLabel.textAlignment = .right
        let percentRow = UIStackView(
            arrangedSubviews: [percentLabel, remainingLabel])
        percentRow.axis = .horizontal
        percentRow.alignment = .lastBaseline
        percentRow.heightAnchor.constraint(
            equalToConstant: 50).isActive = true

        progressView.progress = 0
        progressView.progressTintColor = .systemBlue
        progressView.heightAnchor.constraint(
            equalToConstant: 8).isActive = true
        progressView.setContentCompressionResistancePriority(
            .required, for: .vertical)

        statusLabel.text = "正在准备…"
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 2
        statusLabel.heightAnchor.constraint(
            equalToConstant: 40).isActive = true
        statusLabel.setContentCompressionResistancePriority(
            .required, for: .vertical)

        thermalLabel.text = ""
        thermalLabel.font = .preferredFont(forTextStyle: .footnote)
        thermalLabel.textColor = .systemOrange
        thermalLabel.numberOfLines = 0
        thermalLabel.heightAnchor.constraint(
            equalToConstant: 20).isActive = true
        thermalLabel.setContentCompressionResistancePriority(
            .required, for: .vertical)

        let (glass, button) = LASttnGlass.pillButton(title: "取消")
        cancelGlass = glass
        cancelButton = button
        button.setTitleColor(.systemRed, for: .normal)
        button.addTarget(self, action: #selector(cancelTapped),
                         for: .touchUpInside)
        glass.heightAnchor.constraint(equalToConstant: 54).isActive = true
        glass.widthAnchor.constraint(equalToConstant: 200).isActive = true
        let cancelRow = UIStackView(arrangedSubviews: [
            UIView(), glass, UIView(),
        ])
        cancelRow.axis = .horizontal

        // Completion card (preview bottom card; buttons appear when
        // done, replacing the "完成后" hint).
        doneCard.backgroundColor = .secondarySystemBackground
        doneCard.layer.cornerRadius = 20
        doneCard.layer.cornerCurve = .continuous
        doneCardHeight = doneCard.heightAnchor.constraint(
            equalToConstant: 84)
        doneCardHeight.isActive = true
        doneCard.setContentCompressionResistancePriority(
            .required, for: .vertical)
        let check = UIImageView(image: UIImage(
            systemName: "checkmark.circle.fill")?.withConfiguration(
                UIImage.SymbolConfiguration(pointSize: 30)))
        check.tintColor = .systemGreen
        check.contentMode = .center
        doneTitle.text = "完成后"
        doneTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        doneDetail.text = saveCopy ? "另存副本" : "覆盖原视频（可复原）"
        doneDetail.font = .preferredFont(forTextStyle: .subheadline)
        doneDetail.textColor = .secondaryLabel
        let doneText = UIStackView(arrangedSubviews: [doneTitle, doneDetail])
        doneText.axis = .vertical
        doneText.spacing = 2

        let closeButton = makeDoneButton("完成", #selector(closeTapped))
        doneButtons = [closeButton]
        doneButtons.forEach { $0.isHidden = true }
        let buttonRow = UIStackView(arrangedSubviews: doneButtons)
        buttonRow.axis = .horizontal
        buttonRow.spacing = 10
        buttonRow.distribution = .fillEqually

        let doneStack = UIStackView(arrangedSubviews: [doneText, buttonRow])
        doneStack.axis = .vertical
        doneStack.spacing = 8
        let doneRow = UIStackView(arrangedSubviews: [check, doneStack])
        doneRow.axis = .horizontal
        doneRow.alignment = .center
        doneRow.spacing = 14
        doneRow.translatesAutoresizingMaskIntoConstraints = false
        doneCard.addSubview(doneRow)
        NSLayoutConstraint.activate([
            doneRow.topAnchor.constraint(
                equalTo: doneCard.topAnchor, constant: 14),
            doneRow.bottomAnchor.constraint(
                equalTo: doneCard.bottomAnchor, constant: -14),
            doneRow.leadingAnchor.constraint(
                equalTo: doneCard.leadingAnchor, constant: 18),
            doneRow.trailingAnchor.constraint(
                equalTo: doneCard.trailingAnchor, constant: -18),
            check.widthAnchor.constraint(equalToConstant: 36),
        ])

        let stack = UIStackView(arrangedSubviews: [
            subtitleLabel, previewView, percentRow, progressView,
            statusLabel, thermalLabel, cancelRow, doneCard,
        ])
        stack.axis = .vertical
        stack.spacing = 14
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
        ])

        NotificationCenter.default.addObserver(
            self, selector: #selector(thermalChanged),
            name: ProcessInfo.thermalStateDidChangeNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil)
        updateThermalNote()
    }

    private func makeDoneButton(_ title: String,
                                _ action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(.label, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold)
        button.backgroundColor = .systemBackground
        button.layer.cornerRadius = 18
        button.layer.cornerCurve = .continuous
        button.heightAnchor.constraint(equalToConstant: 40).isActive = true
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !started {
            started = true
            startProcessing()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if finished {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    // MARK: Processing

    private func startProcessing() {
        currentIndex = 0
        successCount = 0
        failures = importFailures
        startDate = Date()
        if modelsReady {
            startCurrent()
            return
        }
        // First use: download the chosen engine's model
        // (STTN ~66 MB, also the alpha engine's repair model
        // since v5.56 / LaMa ~206 MB reusing the image
        // inpaint cache, sha256 verified), then offline
        // forever. Failure pops an alert, never silent.
        UIApplication.shared.isIdleTimerDisabled = true
        let engine = request.engine
        statusLabel.text = engine == .lama
            ? "首次使用下载模型约 206MB…"
            : "首次使用下载模型约 66MB…"
        let token = LASttnCancellationToken()
        self.token = token
        cancelButton.isEnabled = true
        cancelGlass.isHidden = false
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                if engine == .lama {
                    try await Self.ensureLamaModel(token: token) {
                        fraction, detail in
                        DispatchQueue.main.async {
                            guard let self, !self.finished else { return }
                            self.percentLabel.text =
                                "\(Int((fraction * 100).rounded()))%"
                            self.progressView.setProgress(
                                Float(fraction), animated: true)
                            self.statusLabel.text = detail
                        }
                    }
                } else {
                    try await LASttnModelStore.ensureModels(
                        token: token) { fraction, detail in
                        DispatchQueue.main.async {
                            guard let self, !self.finished else { return }
                            self.percentLabel.text =
                                "\(Int((fraction * 100).rounded()))%"
                            self.progressView.setProgress(
                                Float(fraction), animated: true)
                            self.statusLabel.text = detail
                        }
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.modelsReady = true
                    self.startDate = Date()
                    self.startCurrent()
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    UIApplication.shared.isIdleTimerDisabled = false
                    if token.isCancelled {
                        self.onFinish(0, [], true)
                        return
                    }
                    let reason = (error as? LASttnError)?.description
                        ?? error.localizedDescription
                    self.statusLabel.text = "模型下载失败。"
                    let alert = UIAlertController(
                        title: "模型下载失败",
                        message: reason + "\n检查网络后重试，下载只在首次进行。",
                        preferredStyle: .alert)
                    alert.addAction(UIAlertAction(
                        title: "重试", style: .default) { [weak self] _ in
                        self?.startProcessing()
                    })
                    alert.addAction(UIAlertAction(
                        title: "返回", style: .cancel) { [weak self] _ in
                        self?.onFinish(0, [reason], true)
                    })
                    self.present(alert, animated: true)
                }
            }
        }
    }

    /// Bridge LAInpaint's ObjC download/compile/cache (the
    /// same cache image inpaint uses) into async/throws.
    private static func ensureLamaModel(
        token: LASttnCancellationToken,
        progress: @escaping (Double, String) -> Void) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            LAInpaint.ensureModel(progress: { fraction, detail in
                if token.isCancelled { LAInpaint.cancelCurrent() }
                progress(fraction, detail)
            }, completion: { error in
                if let error {
                    continuation.resume(throwing:
                        token.isCancelled ? LASttnError.cancelled
                            : LASttnError.message(error))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func startCurrent() {
        finished = false
        outputURL = nil
        lastPreview = nil
        token = LASttnCancellationToken()
        subtitleLabel.text = batchSubtitle()
        UIApplication.shared.isIdleTimerDisabled = true
        beginBackgroundTaskIfNeeded()
        cancelButton.isEnabled = true
        cancelGlass.isHidden = false
        doneButtons.forEach { $0.isHidden = true }
        doneTitle.text = "完成后"
        doneDetail.text = saveCopy ? "另存副本" : "覆盖原视频（可复原）"
        percentLabel.text = "0%"
        progressView.progress = 0
        remainingLabel.text = "估算中…"
        statusLabel.text = "正在准备…"

        // Batch per-item mode: detect this video's regions
        // first; failure is recorded and the batch moves on.
        if request.autoDetect, request.selectionsPx.isEmpty {
            statusLabel.text = (isBatch
                ? "第 \(currentIndex + 1)/\(requests.count) 条 · " : "")
                + "正在自动检测字幕区域…"
            let info = request.info
            let detectToken = token
            task = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let rects = try await LASttnTextDetector.detect(info: info)
                    try detectToken.check()
                    guard !rects.isEmpty else {
                        throw LASttnError.message(
                            "自动检测没找到字幕区域，这条跳过。")
                    }
                    await MainActor.run {
                        guard let self else { return }
                        self.requests[self.currentIndex].selectionsPx =
                            rects.map { n in
                                CGRect(
                                    x: n.minX * info.displaySize.width,
                                    y: n.minY * info.displaySize.height,
                                    width: n.width
                                        * info.displaySize.width,
                                    height: n.height
                                        * info.displaySize.height)
                            }
                        self.startCurrent()
                    }
                } catch {
                    await MainActor.run { self?.handleFailure(error) }
                }
            }
            return
        }

        let processor = LASttnProcessor(
            request: request, token: token) { [weak self] progress in
            DispatchQueue.main.async {
                self?.apply(progress)
            }
        }
        self.processor = processor
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let url = try await processor.run()
                await MainActor.run { self?.handleSuccess(url) }
            } catch {
                await MainActor.run { self?.handleFailure(error) }
            }
        }
    }

    private func apply(_ progress: LASttnProgress) {
        guard !finished else { return }
        let overall = (Double(currentIndex) + progress.fraction)
            / Double(requests.count)
        let percent = Int((overall * 100).rounded())
        percentLabel.text = "\(percent)%"
        progressView.setProgress(Float(overall), animated: true)
        if let preview = progress.preview {
            previewView.image = preview
            lastPreview = preview
        }
        let prefix = isBatch
            ? "第 \(currentIndex + 1)/\(requests.count) 条 · " : ""
        statusLabel.text = prefix + (progress.encoding
            ? "正在合成编码第 \(LASttnFormat.grouped(progress.doneFrames)) / "
                + "\(LASttnFormat.grouped(progress.totalFrames)) 帧 · 请保持前台"
            : "正在修复第 \(LASttnFormat.grouped(progress.doneFrames)) / "
                + "\(LASttnFormat.grouped(progress.totalFrames)) 帧 · 请保持前台")
        // Rolling ETA from measured speed, with margin.
        let elapsed = Date().timeIntervalSince(startDate)
        if overall > 0.02, elapsed > 1 {
            let remaining = elapsed / overall - elapsed
            remainingLabel.text =
                "还剩余\(LASttnFormat.estimate(remaining * 1.1))"
        }
    }

    private func handleSuccess(_ url: URL) {
        LASttnLog.breadcrumb("编码完成，交给宿主保存")
        finished = true
        outputURL = url
        statusLabel.text = isBatch
            ? "第 \(currentIndex + 1)/\(requests.count) 条完成，正在保存…"
            : "处理完成，正在保存…"
        // Host saves: local overwrite (revertable) / system
        // PhotoKit overwrite / external copy / long-press copy.
        onItemDone(currentIndex, url, saveCopy) { [weak self] ok, error in
            DispatchQueue.main.async {
                guard let self else { return }
                try? FileManager.default.removeItem(at: url)
                self.outputURL = nil
                if ok {
                    self.successCount += 1
                } else {
                    self.failures.append(
                        "\(self.request.info.displayName)：保存失败"
                        + (error.map { "（\($0)）" } ?? ""))
                }
                if let warning = self.processor?.audioMuxWarning {
                    self.failures.append(
                        "\(self.request.info.displayName)：\(warning)")
                }
                self.advance()
            }
        }
    }

    /// Move to the next batch item, or finish the whole job.
    private func advance() {
        if currentIndex + 1 < requests.count {
            currentIndex += 1
            startCurrent()
        } else {
            finishAll(cancelled: false)
        }
    }

    private func finishAll(cancelled: Bool) {
        LASttnLog.clearBreadcrumb()
        endBackgroundTaskIfNeeded()
        finished = true
        UIApplication.shared.isIdleTimerDisabled = false
        thermalLabel.text = ""
        cancelGlass.isHidden = true
        navigationItem.hidesBackButton = false
        if isBatch {
            title = cancelled ? "已取消" : "批量处理完成"
            percentLabel.text = cancelled
                ? "\(Int((Double(successCount) / Double(requests.count) * 100).rounded()))%"
                : "100%"
            progressView.progress = cancelled
                ? Float(successCount) / Float(requests.count) : 1
            remainingLabel.text = cancelled ? "已取消" : "完成"
            statusLabel.text =
                "成功 \(successCount) 条，失败 \(failures.count) 条。"
            doneTitle.text = cancelled ? "已取消" : "批量已完成"
            doneDetail.text =
                "成功 \(successCount)/\(requests.count) 条"
            doneButtons.forEach { $0.isHidden = true }
            doneCardHeight.constant = 84
            var message = "成功 \(successCount) 条"
            if cancelled { message += "，已取消后续" }
            if !failures.isEmpty {
                message += "\n失败 \(failures.count) 条：\n"
                    + failures.joined(separator: "\n")
            }
            let alert = UIAlertController(
                title: cancelled ? "已取消" : "批量处理完成",
                message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(
                title: "好", style: .default) { [weak self] _ in
                guard let self else { return }
                self.onFinish(self.successCount, self.failures, cancelled)
            })
            present(alert, animated: true)
        } else {
            title = "处理完成"
            percentLabel.text = "100%"
            progressView.progress = 1
            remainingLabel.text = "完成"
            statusLabel.text = successCount > 0
                ? (saveCopy ? "处理完成，已另存副本。"
                            : "处理完成，已覆盖原视频。")
                : "处理完成，但保存失败。"
            doneTitle.text = "已完成"
            doneDetail.text = failures.first ?? ""
            doneButtons.forEach { $0.isHidden = false }
            doneCardHeight.constant = 136
            UIView.animate(withDuration: 0.35) {
                self.view.layoutIfNeeded()
            }
        }
    }

    private func handleFailure(_ error: Error) {
        finished = true
        if let appError = error as? LASttnError,
           case .cancelled = appError {
            if isBatch {
                finishAll(cancelled: true)
            } else {
                LASttnLog.clearBreadcrumb()
                endBackgroundTaskIfNeeded()
                UIApplication.shared.isIdleTimerDisabled = false
                onFinish(successCount, failures, true)
            }
            return
        }
        let done = processor?.repairedFrames ?? 0
        let total = processor?.totalFrames ?? 0
        var reason = (error as? LASttnError)?.description
            ?? error.localizedDescription
        if reason.contains("Operation Interrupted")
            || reason.contains("-11847") {
            reason = "处理被系统中断（切后台/锁屏/来电等）。"
                + "请保持 App 在前台、不要锁屏，再重试。\n"
                + "原始错误：\(reason)"
        }
        if isBatch {
            // One bad item never stops the batch.
            failures.append(
                "\(request.info.displayName)：\(reason)"
                + "（已修复 \(done)/\(total) 帧）")
            advance()
            return
        }
        LASttnLog.clearBreadcrumb()
        endBackgroundTaskIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = false
        statusLabel.text = "处理失败，已修复 \(done) / \(total) 帧。"
        remainingLabel.text = "失败"
        let alert = UIAlertController(
            title: "处理失败",
            message: "\(reason)\n已修复 \(done) / \(total) 帧，半成品已删除。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "重试", style: .default) {
            [weak self] _ in self?.startProcessing()
        })
        alert.addAction(UIAlertAction(title: "返回框选", style: .cancel) {
            [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        present(alert, animated: true)
    }

    // Keep processing alive briefly if the user switches away or
    // the screen locks: AVAssetWriter fails with "Operation
    // Interrupted" when the app is suspended mid-encode (v1.7,
    // frame 54 of pass 2). Background time is finite (~30s+), so
    // this covers interruptions, not full background processing;
    // the failure message tells the user to stay in foreground.
    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "lasttn-processing") { [weak self] in
            LASttnLog.breadcrumb("后台任务时间到期，处理可能被系统中断")
            self?.endBackgroundTaskIfNeeded()
        }
        LASttnLog.breadcrumb(
            "后台任务已开始 id=\(backgroundTaskID.rawValue)")
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    @objc private func appDidEnterBackground() {
        if !finished {
            LASttnLog.breadcrumb("处理中 App 进入后台")
        }
    }

    @objc private func appWillResignActive() {
        if !finished {
            LASttnLog.breadcrumb("处理中 App 即将失去前台")
        }
    }

    @objc private func cancelTapped() {
        cancelButton.isEnabled = false
        statusLabel.text = "正在取消…"
        token.cancel()
    }

    @objc private func thermalChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.updateThermalNote()
        }
    }

    private func updateThermalNote() {
        switch ProcessInfo.processInfo.thermalState {
        case .serious:
            thermalLabel.text = "手机有点热，速度会变慢，建议插电并取下手机壳散热。"
        case .critical:
            thermalLabel.text = "手机过热，系统可能降频。可以先取消，等降温后再处理。"
        default:
            thermalLabel.text = ""
        }
    }

    @objc private func closeTapped() {
        onFinish(successCount, failures, false)
    }
}

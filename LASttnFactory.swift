// Entry point for STTN video watermark removal (ported
// from QuZimu v1.10). The host passes source file URLs
// (single edit or a whole batch); the crop screen frames
// one selection, the processing screen repairs each video
// in turn and hands finished files back via onItemDone.
import UIKit

@objc(LASttnFactory)
public final class LASttnFactory: NSObject {
    // Explicit selector: Swift would otherwise export
    // makeViewControllerWithUrls:... (lowercase "rls") while
    // the ObjC header/call sites use WithURLs -- the mismatch
    // threw unrecognized-selector, swallowed by the editor's
    // tool-tap @catch, so 去水印 appeared dead (v5.09).
    @objc(makeViewControllerWithURLs:names:onItemDone:onFinish:)
    public static func makeViewController(
        urls: [URL], names: [String],
        onItemDone: @escaping (Int, URL, Bool,
            @escaping (Bool, String?) -> Void) -> Void,
        onFinish: @escaping (Int, [String], Bool) -> Void
    ) -> UIViewController {
        if #available(iOS 17.0, *) {
            return LASttnLoadingViewController(
                urls: urls, names: names,
                onItemDone: onItemDone, onFinish: onFinish)
        }
        let vc = UIViewController()
        vc.view.backgroundColor = .systemBackground
        let label = UILabel()
        label.text = "视频去水印需要 iOS 17 或更高"
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        vc.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(
                equalTo: vc.view.centerXAnchor),
            label.centerYAnchor.constraint(
                equalTo: vc.view.centerYAnchor),
        ])
        return vc
    }
}

/// Loads VideoInfo for every URL, then swaps itself for the
/// crop screen. Per-item load failures join the summary;
/// only a total failure aborts with an alert.
@available(iOS 17.0, *)
private final class LASttnLoadingViewController: UIViewController {
    private let urls: [URL]
    private let names: [String]
    private let onItemDone: (Int, URL, Bool, @escaping (Bool, String?) -> Void) -> Void
    private let onFinish: (Int, [String], Bool) -> Void
    private var started = false

    init(urls: [URL], names: [String],
         onItemDone: @escaping (Int, URL, Bool, @escaping (Bool, String?) -> Void) -> Void,
         onFinish: @escaping (Int, [String], Bool) -> Void) {
        self.urls = urls
        self.names = names
        self.onItemDone = onItemDone
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "框选水印"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        let label = UILabel()
        label.text = urls.count > 1
            ? "正在读取 \(urls.count) 条视频…" : "正在读取视频…"
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabel
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        view.addSubview(label)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(
                equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(
                equalTo: view.centerYAnchor, constant: -24),
            label.centerXAnchor.constraint(
                equalTo: view.centerXAnchor),
            label.topAnchor.constraint(
                equalTo: spinner.bottomAnchor, constant: 16),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { [weak self] in
            guard let self else { return }
            var infos: [LASttnVideoInfo] = []
            var indexMap: [Int] = []
            var failures: [String] = []
            for (index, url) in urls.enumerated() {
                let name = index < names.count
                    ? names[index] : url.lastPathComponent
                do {
                    let info = try await LASttnVideoInfo.load(
                        url: url, displayName: name)
                    infos.append(info)
                    indexMap.append(index)
                } catch {
                    let reason = (error as? LASttnError)?.description
                        ?? error.localizedDescription
                    failures.append("\(name)：\(reason)")
                }
            }
            await MainActor.run {
                guard let first = infos.first else {
                    let alert = UIAlertController(
                        title: "读不出视频",
                        message: failures.joined(separator: "\n"),
                        preferredStyle: .alert)
                    alert.addAction(UIAlertAction(
                        title: "好", style: .default) { [weak self] _ in
                        self?.onFinish(0, failures, true)
                    })
                    self.present(alert, animated: true)
                    return
                }
                // Remap item indices back to the host's list so
                // skipped/unreadable items never shift saving.
                let hostDone = self.onItemDone
                let crop = LASttnCropViewController(
                    info: first,
                    batchInfos: infos.count > 1 ? infos : [],
                    importFailures: failures,
                    onItemDone: { index, url, copy, completion in
                        let hostIndex = index < indexMap.count
                            ? indexMap[index] : index
                        hostDone(hostIndex, url, copy, completion)
                    },
                    onFinish: self.onFinish)
                self.navigationController?.setViewControllers(
                    [crop], animated: false)
            }
        }
    }
}

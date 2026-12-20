import UIKit
import VisionKit
import AVFoundation

func makeTestImage() -> UIImage {
    let size = CGSize(width: 1080, height: 1440)
    let r = UIGraphicsImageRenderer(size: size)
    return r.image { ctx in
        UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
        let lines = ["实时文本测试 Live Text Test",
                     "长按这行文字选择复制",
                     "电话 13800138000 地址 北京市朝阳区",
                     "The quick brown fox jumps over",
                     "the lazy dog 1234567890",
                     "最后一行 End of test"]
        for (i, s) in lines.enumerated() {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 56, weight: i == 0 ? .bold : .regular),
                .foregroundColor: UIColor.black]
            (s as NSString).draw(at: CGPoint(x: 60, y: 140 + i * 180), withAttributes: attrs)
        }
    }
}
let testImage = makeTestImage()

@MainActor
final class LTController: NSObject, ImageAnalysisInteractionDelegate {
    let analyzer = ImageAnalyzer()
    let interaction = ImageAnalysisInteraction()
    init(host: UIView, types: ImageAnalysisInteraction.InteractionTypes, contentsRect: Bool) {
        super.init()
        interaction.preferredInteractionTypes = types
        if contentsRect { interaction.delegate = self }
        host.isUserInteractionEnabled = true
        host.addInteraction(interaction)
        Task {
            let a = try? await analyzer.analyze(testImage,
                configuration: ImageAnalyzer.Configuration([.text]))
            interaction.analysis = a
        }
    }
    func contentsRect(for interaction: ImageAnalysisInteraction) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }
}

final class VariantVC: UIViewController, UIScrollViewDelegate,
                       UICollectionViewDataSource {
    let variant: Int
    var controller: LTController?
    init(_ v: Int) { variant = v; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        title = "变体 \(variant)"
        let b = view.bounds
        switch variant {
        case 1, 2:
            let iv = UIImageView(image: testImage)
            iv.contentMode = .scaleAspectFit
            iv.frame = b; iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(iv)
            controller = LTController(host: iv,
                types: variant == 1 ? .automaticTextOnly : [.textSelection],
                contentsRect: false)
        case 3:
            let sv = UIScrollView(frame: b)
            sv.delegate = self; sv.minimumZoomScale = 1; sv.maximumZoomScale = 4
            view.addSubview(sv)
            let iv = UIImageView(image: testImage)
            iv.contentMode = .scaleAspectFit; iv.frame = b; iv.tag = 1
            sv.addSubview(iv); sv.contentSize = b.size
            controller = LTController(host: iv, types: .automaticTextOnly,
                                      contentsRect: false)
        case 4:
            // 复刻本地相册: collection cell + zoom scrollView,
            // mediaRect bounds, inset 1200, 负 offset, fill zoom
            let layout = UICollectionViewFlowLayout()
            layout.itemSize = b.size; layout.minimumLineSpacing = 0
            layout.scrollDirection = .horizontal
            let cv = UICollectionView(frame: b, collectionViewLayout: layout)
            cv.isPagingEnabled = true; cv.dataSource = self
            cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "c")
            cv.backgroundColor = .white
            view.addSubview(cv)
        default: // 5 透明 host 兄弟层
            let iv = UIImageView(image: testImage)
            iv.contentMode = .scaleAspectFit
            iv.frame = b; iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(iv)
            let host = UIView(frame: AVMakeRect(aspectRatio: testImage.size,
                                                insideRect: b))
            host.backgroundColor = .clear
            view.addSubview(host)
            controller = LTController(host: host, types: .automaticTextOnly,
                                      contentsRect: true)
        }
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        scrollView.viewWithTag(1)
    }
    func collectionView(_ cv: UICollectionView,
                        numberOfItemsInSection s: Int) -> Int { 3 }
    func collectionView(_ cv: UICollectionView,
        cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: "c", for: ip)
        cell.contentView.subviews.forEach { $0.removeFromSuperview() }
        let b = cell.contentView.bounds
        let sv = UIScrollView(frame: b)
        sv.delegate = self; sv.minimumZoomScale = 0.5; sv.maximumZoomScale = 4
        sv.contentInsetAdjustmentBehavior = .never
        cell.contentView.addSubview(sv)
        // mediaRect: fit rect of 3:4 image in bounds
        let mr = AVMakeRect(aspectRatio: testImage.size, insideRect: b)
        let iv = UIImageView(image: testImage)
        iv.contentMode = .scaleAspectFit
        iv.frame = CGRect(x: 0, y: 0, width: mr.width, height: mr.height)
        iv.tag = 1
        sv.addSubview(iv)
        sv.contentSize = mr.size
        // fill: width-fill zoom + inset 1200 + offset (本地相册同款)
        let scale = b.width / mr.width
        sv.contentInset = UIEdgeInsets(top: 1200, left: 1200,
                                       bottom: 1200, right: 1200)
        sv.zoomScale = scale
        sv.contentOffset = CGPoint(x: 0, y: max(0, (mr.height * scale - b.height) / 2))
        if ip.item == 0 {
            controller = LTController(host: iv, types: .automaticTextOnly,
                                      contentsRect: false)
        }
        return cell
    }
}

final class ListVC: UITableViewController {
    let names = ["① plain VC + aspectFit + automaticTextOnly",
                 "② plain VC + [.textSelection]",
                 "③ scrollView zoom 标准几何",
                 "④ 本地相册几何 (cell+inset1200+负offset)",
                 "⑤ 透明 host 兄弟层 + contentsRect"]
    override func viewDidLoad() {
        super.viewDidLoad(); title = "LiveTextTest"
    }
    override func tableView(_ t: UITableView,
        numberOfRowsInSection s: Int) -> Int { names.count }
    override func tableView(_ t: UITableView,
        cellForRowAt ip: IndexPath) -> UITableViewCell {
        let c = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        c.textLabel?.text = names[ip.row]
        c.detailTextLabel?.text = "点进后长按文字，看是否变空白"
        c.accessoryType = .disclosureIndicator
        return c
    }
    override func tableView(_ t: UITableView,
                            didSelectRowAt ip: IndexPath) {
        navigationController?.pushViewController(VariantVC(ip.row + 1),
                                                 animated: true)
    }
}

final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ app: UIApplication,
        didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?)
        -> Bool {
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController =
            UINavigationController(rootViewController: ListVC())
        window?.makeKeyAndVisible()
        return true
    }
}
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil,
                  NSStringFromClass(AppDelegate.self))

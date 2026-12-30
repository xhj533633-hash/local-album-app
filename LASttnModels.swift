// Ported from QuZimu v1.15 (~/workspace/quzimu-cloud),
// renamed LASttn* for LocalAlbum. Parity port: keep in
// sync with the standalone app when fixing the engine.
import AVFoundation
import Foundation
import UIKit

/// Processing quality tier. Both tiers use stride 6 and 30-frame
/// segments; they differ only in the model window T.
@available(iOS 17.0, *)
enum LASttnQuality: String, Codable, CaseIterable {
    case quality
    case fast

    var title: String { self == .quality ? "质量档" : "快速档" }
    var windowFrames: Int { self == .quality ? 11 : 5 }
    var modelName: String { self == .quality ? "STTN_T11" : "STTN_T5" }
    /// Measured on iPhone 18 Pro Max (GPU, stride 6, 30 fps):
    /// seconds of processing per second of video, before decode /
    /// encode overhead and thermal drift margin.
    var secondsPerVideoSecond: Double { self == .quality ? 2.3 : 0.75 }
}

/// Video watermark-removal engine (v5.14): STTN (temporal,
/// default) or per-frame LaMa (reuses the image inpaint model
/// cache; sharper on fixed watermarks, may flicker, smoothed
/// temporally in the processor). Last choice persists.
@available(iOS 17.0, *)
enum LASttnEngine: String, CaseIterable {
    case sttn
    case lama
    case alpha
    var title: String {
        switch self {
        case .sttn: return "STTN"
        case .lama: return "逐帧LaMa"
        case .alpha: return "半透明抠除"
        }
    }
    static let defaultsKey = "la_video_watermark_engine"
    static var remembered: LASttnEngine {
        get {
            LASttnEngine(rawValue: UserDefaults.standard
                .string(forKey: defaultsKey) ?? "") ?? .sttn
        }
        set {
            UserDefaults.standard.set(newValue.rawValue,
                                      forKey: defaultsKey)
        }
    }
}

/// v5.19 manual brush stroke: normalized points, width
/// relative to frame width. Coexists with box selections;
/// processors union both into the repair mask.
@available(iOS 17.0, *)
struct LASttnBrushStroke {
    var points: [CGPoint]
    var widthNorm: CGFloat
}

@available(iOS 17.0, *)
struct LASttnVideoInfo {
    var url: URL
    var displayName: String
    var duration: Double
    var displaySize: CGSize
    var fps: Double
    var isHDR: Bool
    /// Strong reference to a Photos-handed AVAsset when present
    /// (standalone v1.14 second-open frame-read fix); host URLs
    /// leave this nil and rely on the crop retry path.
    var retainedAsset: AVAsset?

    /// Load and validate an imported video. Throws with a
    /// user-readable reason on any failure (never silent).
    static func load(url: URL, displayName: String,
                     retainedAsset: AVAsset? = nil) async throws -> LASttnVideoInfo {
        let asset = retainedAsset ?? AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        let duration: CMTime
        do {
            tracks = try await asset.loadTracks(withMediaType: .video)
            duration = try await asset.load(.duration)
        } catch {
            throw LASttnError.message("读不出这个视频：\(error.localizedDescription)")
        }
        guard let track = tracks.first else {
            throw LASttnError.message("这个文件里没有视频轨，换一个视频试试。")
        }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else {
            throw LASttnError.message("这个视频时长异常（\(seconds) 秒），无法处理。")
        }
        let naturalSize: CGSize
        let transform: CGAffineTransform
        let fps: Float
        let formats: [CMFormatDescription]
        do {
            naturalSize = try await track.load(.naturalSize)
            transform = try await track.load(.preferredTransform)
            fps = try await track.load(.nominalFrameRate)
            formats = try await track.load(.formatDescriptions)
        } catch {
            throw LASttnError.message("读取视频信息失败：\(error.localizedDescription)")
        }
        let rotated = naturalSize.applying(transform)
        let size = CGSize(width: abs(rotated.width), height: abs(rotated.height))
        guard size.width >= 16, size.height >= 16 else {
            throw LASttnError.message("视频尺寸太小（\(Int(size.width))×\(Int(size.height))），无法处理。")
        }
        return LASttnVideoInfo(
            url: url,
            displayName: displayName,
            duration: seconds,
            displaySize: size,
            fps: fps > 0 ? Double(fps) : 30,
            isHDR: Self.detectHDR(formats: formats),
            retainedAsset: retainedAsset)
    }

    /// HDR / Dolby Vision detection from the format description:
    /// BT.2020 primaries, PQ/HLG transfer, or a Dolby Vision codec.
    static func detectHDR(formats: [CMFormatDescription]) -> Bool {
        for format in formats {
            let subtype = CMFormatDescriptionGetMediaSubType(format)
            // 'dvh1' / 'dvhe' Dolby Vision codec types.
            if subtype == 0x64766831 || subtype == 0x64766865 { return true }
            guard let extCF = CMFormatDescriptionGetExtensions(format)
            else { continue }
            let ext = extCF as NSDictionary
            let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries] as? String
            let transfer = ext[kCMFormatDescriptionExtension_TransferFunction] as? String
            if primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String) {
                return true
            }
            if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                || transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                return true
            }
        }
        return false
    }
}

enum LASttnError: Error, CustomStringConvertible {
    case message(String)
    case cancelled

    var description: String {
        switch self {
        case .message(let text): return text
        case .cancelled: return "已取消"
        }
    }
}

/// Thread-safe cancellation flag shared between UI and processor.
final class LASttnCancellationToken {
    private let lock = NSLock()
    private var flag = false
    func cancel() { lock.lock(); flag = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func check() throws { if isCancelled { throw LASttnError.cancelled } }
}

// MARK: - Formatting

enum LASttnFormat {
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d",
                          total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// Human estimate: 「约 1 分 30 秒」/「约 45 秒」/「约 1 小时 5 分」.
    static func estimate(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total < 60 { return "约 \(total) 秒" }
        if total < 3600 {
            let m = total / 60, s = total % 60
            return s == 0 ? "约 \(m) 分钟" : "约 \(m) 分 \(s) 秒"
        }
        let h = total / 3600, m = (total % 3600) / 60
        return m == 0 ? "约 \(h) 小时" : "约 \(h) 小时 \(m) 分"
    }

    static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

extension UIViewController {
    func showAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}

/// Breadcrumb log (QuZimu CrashLog equivalent, NSLog only).
enum LASttnLog {
    static func breadcrumb(_ message: String) {
        NSLog("[LASttn] %@", message)
    }
    static func clearBreadcrumb() {}
}

// Host callbacks (explicit closure types at every site:
// @escaping does not propagate through a typealias):
// onItemDone saves one finished item (overwrite or copy,
// decided by the host library), onFinish reports the job.

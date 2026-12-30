// STTN model download + on-device assembly.
//
// LocalAlbum is a public repo/package, so the STTN weights
// never ship inside it. On first use the app downloads the
// upstream VSR 1.1.0 weights (infer_model.pth, ~66 MB) from
// the upstream public repo, verifies size + sha256, then
// reassembles the two Core ML packages locally: the model
// graphs (model.mlmodel, no weights) are bundled, and
// weight.bin is reconstructed tensor-by-tensor from the
// downloaded .pth via LASttnManifest (verified byte-exact
// against the QuZimu conversion, sha256 checked again on
// device). Both packages are compiled once and cached in
// Application Support; afterwards everything is offline.
import CoreML
import CryptoKit
import Foundation

@available(iOS 17.0, *)
enum LASttnModelStore {
    private static let weightsURL = URL(string:
        "https://raw.githubusercontent.com/YaoFANGUK/"
        + "video-subtitle-remover/1.1.0/backend/models/sttn/"
        + "infer_model.pth")!
    private static let weightsSize = 66_271_967
    private static let weightsSHA256 =
        "c8408c9dd1300bd7000ea3a81b8236db89d9c0f185837781e38283c1e464675b"

    private static var supportDir: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("STTN", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func compiledURL(for quality: LASttnQuality) -> URL? {
        let url = supportDir.appendingPathComponent(
            quality.modelName + ".mlmodelc", isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path)
            ? url : nil
    }

    private static var modelsReady: Bool {
        compiledURL(for: .quality) != nil
            && compiledURL(for: .fast) != nil
    }

    /// Download (first use only), assemble and compile both
    /// models. Progress fraction 0...1 with a status line.
    static func ensureModels(
        token: LASttnCancellationToken,
        progress: @escaping (Double, String) -> Void
    ) async throws {
        if modelsReady { return }
        progress(0.01, "首次使用下载模型约 66MB…")
        let pthURL = supportDir.appendingPathComponent("infer_model.pth")
        let fm = FileManager.default
        let cached = (try? fm.attributesOfItem(atPath: pthURL.path))?[.size]
            as? NSNumber
        if cached?.intValue != weightsSize
            || sha256(ofFile: pthURL) != weightsSHA256 {
            try? fm.removeItem(at: pthURL)
            try await download(token: token, to: pthURL,
                               progress: progress)
        }
        try token.check()
        progress(0.84, "正在校验模型…")
        guard sha256(ofFile: pthURL) == weightsSHA256 else {
            try? fm.removeItem(at: pthURL)
            throw LASttnError.message("模型校验失败，请重试。")
        }
        progress(0.87, "正在组装模型…")
        let weightBin = try reconstructWeightBin(pthURL: pthURL)
        guard sha256(ofData: weightBin)
            == LASttnManifest.weightBinSHA256 else {
            throw LASttnError.message("模型组装校验失败，请重试。")
        }
        for (index, quality) in [LASttnQuality.quality, .fast]
            .enumerated() {
            try token.check()
            progress(0.90 + 0.05 * Double(index),
                     "正在编译模型（\(quality.title)）…")
            try compilePackage(quality: quality, weightBin: weightBin)
        }
        // Compiled models are self-contained; drop the 66 MB
        // download and the packages so nothing is stored twice.
        try? fm.removeItem(at: pthURL)
        progress(1, "模型准备完成")
    }

    // MARK: Download

    private final class DownloadDelegate: NSObject,
        URLSessionDownloadDelegate {
        let token: LASttnCancellationToken
        let progress: (Double, String) -> Void
        var continuation: CheckedContinuation<URL, Error>?

        init(token: LASttnCancellationToken,
             progress: @escaping (Double, String) -> Void) {
            self.token = token
            self.progress = progress
        }

        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64,
                        totalBytesWritten total: Int64,
                        totalBytesExpectedToWrite expected: Int64) {
            if token.isCancelled {
                downloadTask.cancel()
                return
            }
            let fraction = expected > 0
                ? Double(total) / Double(expected) : 0
            progress(0.02 + 0.80 * fraction,
                     "下载模型 \(total / 1_048_576)/63MB · 仅首次")
        }

        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            // Move out of the temp location before returning.
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "lasttn-weights-\(UUID().uuidString).pth")
            do {
                try FileManager.default.moveItem(at: location, to: dest)
                continuation?.resume(returning: dest)
            } catch {
                continuation?.resume(throwing: error)
            }
            continuation = nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            guard let error else { return }
            if token.isCancelled {
                continuation?.resume(throwing: LASttnError.cancelled)
            } else {
                continuation?.resume(throwing: LASttnError.message(
                    "模型下载失败：\(error.localizedDescription)"))
            }
            continuation = nil
        }
    }

    private static func download(
        token: LASttnCancellationToken, to dest: URL,
        progress: @escaping (Double, String) -> Void
    ) async throws {
        let delegate = DownloadDelegate(token: token, progress: progress)
        let session = URLSession(
            configuration: .default, delegate: delegate,
            delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let tempURL: URL = try await withCheckedThrowingContinuation {
            continuation in
            delegate.continuation = continuation
            session.downloadTask(with: weightsURL).resume()
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
    }

    // MARK: Assembly

    /// Rebuild weight.bin from the .pth zip: every manifest
    /// tensor is stored FP32 in the zip, converted to FP16
    /// and written at its blob offset; header runs come from
    /// the manifest. Result is sha256-verified by the caller.
    private static func reconstructWeightBin(pthURL: URL) throws -> Data {
        let pth = try Data(contentsOf: pthURL, options: .mappedIfSafe)
        let entries = try zipEntries(pth)
        var out = Data(count: LASttnManifest.weightBinSize)
        for (offset, base64) in LASttnManifest.headers {
            guard let bytes = Data(base64Encoded: base64) else {
                throw LASttnError.message("模型清单损坏。")
            }
            out.replaceSubrange(offset..<(offset + bytes.count),
                                with: bytes)
        }
        for (name, count, offset) in LASttnManifest.tensors {
            guard let entry = entries[name],
                  entry.size == count * 4 else {
                throw LASttnError.message("模型文件不完整（\(name)）。")
            }
            var fp16 = Data(count: count * 2)
            fp16.withUnsafeMutableBytes { dstRaw in
                let dst = dstRaw.bindMemory(to: UInt16.self)
                pth.withUnsafeBytes { srcRaw in
                    // Zip entry data is not 4-byte aligned.
                    for i in 0..<count {
                        let value = srcRaw.loadUnaligned(
                            fromByteOffset: entry.dataOffset + i * 4,
                            as: Float.self)
                        dst[i] = Float16(value).bitPattern
                    }
                }
            }
            out.replaceSubrange(offset..<(offset + fp16.count),
                                with: fp16)
        }
        return out
    }

    private struct ZipEntry {
        var dataOffset: Int
        var size: Int
    }

    /// Stored (uncompressed) zip entries by file-name suffix.
    /// The .pth is a torch zip archive; tensor entries are
    /// raw FP32 with no compression.
    private static func zipEntries(_ data: Data) throws
        -> [String: ZipEntry] {
        func u16(_ offset: Int) -> Int {
            Int(data[offset]) | Int(data[offset + 1]) << 8
        }
        func u32(_ offset: Int) -> Int {
            Int(data[offset]) | Int(data[offset + 1]) << 8
                | Int(data[offset + 2]) << 16
                | Int(data[offset + 3]) << 24
        }
        // End of central directory: scan back for PK\x05\x06.
        var eocd = -1
        var i = data.count - 22
        while i >= 0 {
            if data[i] == 0x50, data[i + 1] == 0x4B,
               data[i + 2] == 0x05, data[i + 3] == 0x06 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0 else {
            throw LASttnError.message("模型文件格式异常。")
        }
        let total = u16(eocd + 10)
        var cursor = u32(eocd + 16)
        var entries: [String: ZipEntry] = [:]
        for _ in 0..<total {
            guard cursor + 46 <= data.count,
                  data[cursor] == 0x50, data[cursor + 1] == 0x4B,
                  data[cursor + 2] == 0x01, data[cursor + 3] == 0x02
            else { break }
            let method = u16(cursor + 10)
            let size = u32(cursor + 24)
            let nameLength = u16(cursor + 28)
            let extraLength = u16(cursor + 30)
            let commentLength = u16(cursor + 32)
            let localOffset = u32(cursor + 42)
            let nameStart = cursor + 46
            let name = String(
                bytes: Array(data[nameStart..<(nameStart + nameLength)]),
                encoding: .utf8) ?? ""
            if method == 0, localOffset + 30 <= data.count {
                let localName = u16(localOffset + 26)
                let localExtra = u16(localOffset + 28)
                let dataOffset = localOffset + 30 + localName + localExtra
                let suffix = name.split(separator: "/").last
                    .map(String.init) ?? name
                entries[suffix] = ZipEntry(
                    dataOffset: dataOffset, size: size)
            }
            cursor = nameStart + nameLength + extraLength + commentLength
        }
        guard !entries.isEmpty else {
            throw LASttnError.message("模型文件格式异常。")
        }
        return entries
    }

    private static func compilePackage(
        quality: LASttnQuality, weightBin: Data) throws {
        let fm = FileManager.default
        guard let graphURL = Bundle.main.url(
            forResource: quality.modelName, withExtension: "mlmodel")
        else {
            throw LASttnError.message(
                "包内缺少模型图 \(quality.modelName)，这个包不完整。")
        }
        let pkg = supportDir.appendingPathComponent(
            quality.modelName + ".mlpackage", isDirectory: true)
        let core = pkg.appendingPathComponent(
            "Data/com.apple.CoreML", isDirectory: true)
        let weightsDir = core.appendingPathComponent(
            "weights", isDirectory: true)
        try? fm.removeItem(at: pkg)
        try fm.createDirectory(at: weightsDir,
                               withIntermediateDirectories: true)
        try fm.copyItem(
            at: graphURL,
            to: core.appendingPathComponent("model.mlmodel"))
        try weightBin.write(
            to: weightsDir.appendingPathComponent("weight.bin"))
        try manifestJSON(for: quality).write(
            to: pkg.appendingPathComponent("Manifest.json"),
            atomically: true, encoding: .utf8)
        let compiled: URL
        do {
            compiled = try MLModel.compileModel(at: pkg)
        } catch {
            throw LASttnError.message(
                "模型编译失败：\(error.localizedDescription)")
        }
        let dest = supportDir.appendingPathComponent(
            quality.modelName + ".mlmodelc", isDirectory: true)
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: compiled, to: dest)
        try? fm.removeItem(at: pkg)
    }

    private static func manifestJSON(for quality: LASttnQuality)
        -> String {
        // Identical to the coremltools-generated Manifest.json
        // in the QuZimu conversion.
        if quality == .quality {
            return """
            {"fileFormatVersion":"1.0.0","itemInfoEntries":{\
            "3686b33a-a9c3-45e8-8a5e-174c8c84d691":{"author":\
            "com.apple.CoreML","description":"CoreML Model Weights",\
            "name":"weights","path":"com.apple.CoreML/weights"},\
            "e3701403-9835-45a0-b878-f17ee7149fa3":{"author":\
            "com.apple.CoreML","description":\
            "CoreML Model Specification","name":"model.mlmodel",\
            "path":"com.apple.CoreML/model.mlmodel"}},\
            "rootModelIdentifier":\
            "e3701403-9835-45a0-b878-f17ee7149fa3"}
            """
        }
        return """
        {"fileFormatVersion":"1.0.0","itemInfoEntries":{\
        "a507ca00-844d-4a89-a3ff-0c9bb402ec69":{"author":\
        "com.apple.CoreML","description":\
        "CoreML Model Specification","name":"model.mlmodel",\
        "path":"com.apple.CoreML/model.mlmodel"},\
        "c2247a0e-9ccd-45fe-8dc7-33cc3ab45d3e":{"author":\
        "com.apple.CoreML","description":"CoreML Model Weights",\
        "name":"weights","path":"com.apple.CoreML/weights"}},\
        "rootModelIdentifier":"a507ca00-844d-4a89-a3ff-0c9bb402ec69"}
        """
    }

    // MARK: Hashing

    private static func sha256(ofData data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(ofFile url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
    }
}

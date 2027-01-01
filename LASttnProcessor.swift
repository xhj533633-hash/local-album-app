// Ported from QuZimu v1.15 (~/workspace/quzimu-cloud),
// renamed LASttn* for LocalAlbum. Parity port: keep in
// sync with the standalone app when fixing the engine.
import AVFoundation
import CoreImage
import CoreML
import Foundation
import UIKit

@available(iOS 17.0, *)
struct LASttnRequest {
    var info: LASttnVideoInfo
    /// User selections in display-pixel coordinates (not yet
    /// expanded). One or more regions, repaired in a single pass.
    var selectionsPx: [CGRect]
    var quality: LASttnQuality
    var engine: LASttnEngine = .sttn
    /// Batch per-item mode: selections are filled by automatic
    /// detection right before this item is processed.
    var autoDetect: Bool = false
    /// v5.19 manual brush strokes (normalized), unioned
    /// with the box selections in every engine.
    var brushStrokes: [LASttnBrushStroke] = []
}

@available(iOS 17.0, *)
struct LASttnProgress {
    var fraction: Double
    var doneFrames: Int
    var totalFrames: Int
    var preview: UIImage?
    /// false = pass 1 repair, true = pass 2 composite + encode.
    var encoding: Bool = false
}

/// STTN repair pipeline, following VSR 1.1.0 manual mode
/// (validation report ~/workspace/goals/vsr-sttn-iphone):
/// selection expanded 24-48 px per side (scaled), full-width strip(s) of height
/// int(W*3/16) resized to 640x120, mask never enters the model,
/// RGB normalized to [-1,1] FP16, 30-frame segments, stride-6
/// sliding windows, overlap results averaged (0.5/0.5 for two),
/// output strip resized back and only the expanded selection
/// rectangle composited (the model redraws the whole strip, so
/// nothing outside the selection may come from the model). The
/// composite feathers a narrow band inside the selection edge,
/// cross-fades overlapping strips, and applies a clamped
/// per-channel colour-offset correction matched to the ring of
/// original pixels just outside the selection, so the repaired
/// block does not sit in the frame with a visible colour step.
///
/// Adaptation to the phone buckets: the model input is exactly
/// T=11 (quality) or T=5 (fast) consecutive frames, so a window is
/// T neighbours with no separate reference frames (the bench strip
/// test validated this configuration on device: 6.7% residual).
/// A selection taller than one strip is covered by several strips
/// processed in sequence, as upstream does per strip.
///
/// Two passes keep memory bounded: pass 1 decodes once and writes
/// repaired patches to a temp file; pass 2 decodes again,
/// composites patches, encodes video and copies the audio track
/// through untouched.
@available(iOS 17.0, *)
final class LASttnProcessor {
    static let stripWidth = 640
    static let stripHeight = 120
    static let segmentFrames = 30
    static let stride = 6
    /// Selection expansion per side, scaled with frame width so
    /// the feather band (below) stays inside the expansion even
    /// on 4K: 24 px up to ~1080 wide, up to 48 px at 2160+.
    static func expandPx(frameWidth: Int) -> CGFloat {
        min(48, max(24, CGFloat(frameWidth) * 0.022))
    }

    let request: LASttnRequest
    let token: LASttnCancellationToken
    private let onProgress: (LASttnProgress) -> Void
    let ciContext = CIContext(options: [.cacheIntermediates: false])
    let srgb = CGColorSpaceCreateDeviceRGB()

    /// EMA-smoothed colour offsets (RGB) per region, one per
    /// edge [top, bottom, left, right]: a single whole-perimeter
    /// average leaves a residual colour step on whichever edge's
    /// background differs from the average (sky above, ground
    /// below), which reads as a boundary line.
    private var smoothedOffsets: [Int: [[Float]]] = [:]
    var repairedFrames = 0
    /// Semi-transparent plans (v5.56, QuZimu v1.20 F pipeline);
    /// non-empty only while the alpha engine runs: pass 1
    /// frames are unblended + glyph-solidified before STTN,
    /// pass 2 composites glyph-weighted over the unblended
    /// original.
    var alphaPlans: [AlphaPlan] = []
    /// Set when the post-encode audio mux failed: the silent
    /// video is still delivered, UI alerts with this reason.
    var audioMuxWarning: String?
    var totalFrames = 0
    /// v5.17 Vision text line bands (frame px) constraining
    /// per-frame glyph segmentation; empty = segment the
    /// whole selection, still confidence-gated with
    /// whole-rectangle fallback on weak signal.
    var glyphBands: [CGRect] = []

    init(request: LASttnRequest, token: LASttnCancellationToken,
         onProgress: @escaping (LASttnProgress) -> Void) {
        self.request = request
        self.token = token
        self.onProgress = onProgress
    }

    // MARK: Geometry (shared with the crop screen estimate)

    struct Geometry {
        var width: Int
        var height: Int
        var expanded: CGRect
        /// Original user selection (v5.17 glyph mask area).
        var selection: CGRect = .zero
        var stripHeightPx: Int
        /// Strip top offsets (px) covering the expanded selection.
        var stripTops: [Int]
    }

    static func geometry(displaySize: CGSize,
                         selectionPx: CGRect) -> Geometry {
        let w = max(2, Int(displaySize.width.rounded()) & ~1)
        let h = max(2, Int(displaySize.height.rounded()) & ~1)
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let expand = expandPx(frameWidth: w)
        let expanded = selectionPx
            .insetBy(dx: -expand, dy: -expand)
            .intersection(bounds)
            .integral
        let baseStripH = max(8, min(Int(Double(w) * 3.0 / 16.0), h))
        // Tall selections (e.g. vertical text) repair far better in
        // a taller strip: the glyphs shrink in the model's 640x120
        // view and gain vertical context. Offline A/B on the user's
        // purple vertical-text clip: purple-pixel residual 6.2% at
        // base strip height, 0% at 2x. Grow the strip to cover the
        // selection, capped at 3x base so normal subtitles (height
        // under base) are unchanged and upscaling stays sane.
        var stripH = min(h, max(baseStripH,
            min(Int(expanded.height.rounded()), baseStripH * 3)))
        stripH = max(8, stripH)
        var tops: [Int] = []
        if expanded.height <= CGFloat(stripH) {
            // Centre the strip on the selection, clamped, then nudge
            // so the whole expanded rect stays inside.
            var top = Int((expanded.midY - CGFloat(stripH) / 2).rounded())
            top = max(0, min(top, h - stripH))
            if CGFloat(top) > expanded.minY {
                top = max(0, Int(expanded.minY.rounded(.down)))
            }
            if CGFloat(top + stripH) < expanded.maxY {
                top = min(h - stripH,
                          Int(expanded.maxY.rounded(.up)) - stripH)
            }
            tops = [max(0, top)]
        } else {
            // Overlap neighbouring strips so the composite can
            // cross-fade the seam instead of butt-joining two
            // independently repaired strips (visible horizontal
            // lines at every strip boundary).
            let overlap = min(max(8, min(32, stripH / 4)),
                              max(1, stripH - 1))
            var top = Int(expanded.minY.rounded(.down))
            while true {
                let clamped = max(0, min(top, h - stripH))
                if tops.last != clamped { tops.append(clamped) }
                if CGFloat(clamped + stripH) >= expanded.maxY { break }
                top = clamped + stripH - overlap
            }
        }
        return Geometry(width: w, height: h, expanded: expanded,
                        selection: selectionPx
                            .intersection(bounds).integral,
                        stripHeightPx: stripH, stripTops: tops)
    }

    // MARK: Entry

    /// One Geometry per region. Regions whose expanded rects
    /// overlap are merged (union) first so no area is repaired
    /// twice in the same pass.
    static func geometries(displaySize: CGSize,
                           selectionsPx: [CGRect]) -> [Geometry] {
        let expand = expandPx(
            frameWidth: Int(displaySize.width.rounded()))
        var merged: [CGRect] = []
        for rect in selectionsPx where rect.width >= 4 && rect.height >= 4 {
            let expanded = rect.insetBy(dx: -expand, dy: -expand)
            if let i = merged.firstIndex(where: {
                $0.insetBy(dx: -expand, dy: -expand)
                    .intersects(expanded)
            }) {
                merged[i] = merged[i].union(rect)
            } else {
                merged.append(rect)
            }
        }
        return merged.map {
            geometry(displaySize: displaySize, selectionPx: $0)
        }
    }

    /// Cached LaMa model shared across batch items (loaded
    /// once per app session, buffers reused per item).
    static var lamaModelCache: MLModel?

    /// Box selections plus one bbox per brush stroke, in
    /// frame pixels: the geometry every engine repairs.
    var effectiveSelectionsPx: [CGRect] {
        var rects = request.selectionsPx
        let size = request.info.displaySize
        for stroke in request.brushStrokes
        where !stroke.points.isEmpty {
            var box = CGRect.null
            for p in stroke.points {
                box = box.union(CGRect(
                    x: p.x * size.width, y: p.y * size.height,
                    width: 0.1, height: 0.1))
            }
            let r = stroke.widthNorm * size.width / 2
            rects.append(box.insetBy(dx: -r, dy: -r))
        }
        return rects
    }

    /// Brush alpha (0-255, feathered edge) over a frame-px
    /// rect, row-major. Static for the whole video.
    private var brushAlphaCache: [String: [UInt8]] = [:]
    func brushAlpha(in rect: CGRect) -> [UInt8] {
        let key = "\(rect.minX),\(rect.minY),\(rect.width),\(rect.height)"
        if let cached = brushAlphaCache[key] { return cached }
        let result = computeBrushAlpha(in: rect)
        brushAlphaCache[key] = result
        return result
    }
    private func computeBrushAlpha(in rect: CGRect) -> [UInt8] {
        let w = max(0, Int(rect.width.rounded()))
        let h = max(0, Int(rect.height.rounded()))
        var alpha = [UInt8](repeating: 0, count: w * h)
        guard w > 0, h > 0, !request.brushStrokes.isEmpty
        else { return alpha }
        let size = request.info.displaySize
        for stroke in request.brushStrokes
        where !stroke.points.isEmpty {
            let radius = stroke.widthNorm * size.width / 2
            let feather = max(2, radius * 0.35)
            let pts = stroke.points.map {
                CGPoint(x: $0.x * size.width,
                        y: $0.y * size.height)
            }
            var segments: [(CGPoint, CGPoint)] = []
            if pts.count == 1 {
                segments = [(pts[0], pts[0])]
            } else {
                for i in 0..<(pts.count - 1) {
                    segments.append((pts[i], pts[i + 1]))
                }
            }
            for (a, b) in segments {
                let reach = radius + feather
                let x0 = max(0, Int((min(a.x, b.x) - reach
                    - rect.minX).rounded(.down)))
                let x1 = min(w, Int((max(a.x, b.x) + reach
                    - rect.minX).rounded(.up)))
                let y0 = max(0, Int((min(a.y, b.y) - reach
                    - rect.minY).rounded(.down)))
                let y1 = min(h, Int((max(a.y, b.y) + reach
                    - rect.minY).rounded(.up)))
                guard x1 > x0, y1 > y0 else { continue }
                let dx = b.x - a.x, dy = b.y - a.y
                let len2 = max(0.0001, dx * dx + dy * dy)
                for row in y0..<y1 {
                    let py = rect.minY + CGFloat(row) + 0.5
                    for col in x0..<x1 {
                        let px = rect.minX + CGFloat(col) + 0.5
                        var t = ((px - a.x) * dx
                            + (py - a.y) * dy) / len2
                        t = min(1, max(0, t))
                        let dist = hypot(
                            px - (a.x + t * dx),
                            py - (a.y + t * dy))
                        let v: CGFloat
                        if dist <= radius { v = 1 }
                        else if dist >= radius + feather { continue }
                        else {
                            let u = 1 - (dist - radius) / feather
                            v = u * u * (3 - 2 * u)
                        }
                        let i = row * w + col
                        alpha[i] = max(alpha[i],
                                       UInt8((v * 255).rounded()))
                    }
                }
            }
        }
        return alpha
    }

    func run() async throws -> URL {
        if request.engine == .alpha {
            return try await runAlpha()
        }
        glyphBands = request.selectionsPx.isEmpty ? []
            : await LASttnTextDetector.glyphBands(
                info: request.info,
                selectionsPx: request.selectionsPx)
        if request.engine == .lama {
            return try await runLama()
        }
        let info = request.info
        let geos = Self.geometries(
            displaySize: info.displaySize,
            selectionsPx: effectiveSelectionsPx)
        guard !geos.isEmpty,
              geos.allSatisfy({
                  $0.expanded.width >= 4 && $0.expanded.height >= 4
              }) else {
            throw LASttnError.message("选框太小，框大一点再试。")
        }
        let geo = geos[0]
        totalFrames = max(1, Int((info.duration * info.fps).rounded()))
        LASttnLog.breadcrumb(
            "开始处理 \(geo.width)x\(geo.height) 区域\(geos.count)个 "
            + "选区\(geos.map(\.expanded)) "
            + "条带\(geos.reduce(0) { $0 + $1.stripTops.count }) "
            + "档位\(request.quality.title) 预计\(totalFrames)帧")
        defer { LASttnLog.clearBreadcrumb() }

        let model = try loadModel()
        LASttnLog.breadcrumb("模型已加载，第一遍修复")
        let patchURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lasttn-patches-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: patchURL) }

        let patchBytesPerFrame = try repairPass(
            model: model, geos: geos, patchURL: patchURL)
        try token.check()
        let outputURL = try await encodePass(
            geos: geos, patchURL: patchURL,
            patchBytesPerFrame: patchBytesPerFrame)
        report(fraction: 1, done: totalFrames, preview: nil)
        return outputURL
    }

    func loadModel() throws -> MLModel {
        // Models are downloaded + assembled on first use
        // (ModelStore), never bundled: LocalAlbum is a
        // public repo/package.
        guard let url = LASttnModelStore.compiledURL(
            for: request.quality) else {
            throw LASttnError.message(
                "模型还没下载好，请重试。")
        }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        do {
            return try MLModel(contentsOf: url, configuration: config)
        } catch {
            throw LASttnError.message("模型加载失败：\(error.localizedDescription)")
        }
    }

    func report(fraction: Double, done: Int, preview: UIImage?,
                        encoding: Bool = false) {
        onProgress(LASttnProgress(
            fraction: min(1, max(0, fraction)), doneFrames: done,
            totalFrames: totalFrames, preview: preview,
            encoding: encoding))
    }

    // MARK: Reader construction

    struct ReaderBundle {
        var reader: AVAssetReader
        var videoOutput: AVAssetReaderVideoCompositionOutput
        var audioOutput: AVAssetReaderTrackOutput?
        var audioTrack: AVAssetTrack?
        var videoTrack: AVAssetTrack
    }

    private func makeReader(geo: Geometry,
                            includeAudio: Bool) async throws -> ReaderBundle {
        let asset = request.info.retainedAsset ?? AVURLAsset(url: request.info.url)
        let videoTracks: [AVAssetTrack]
        let audioTracks: [AVAssetTrack]
        let duration: CMTime
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
            duration = try await asset.load(.duration)
        } catch {
            throw LASttnError.message("打开视频失败：\(error.localizedDescription)")
        }
        guard let videoTrack = videoTracks.first else {
            throw LASttnError.message("这个文件里没有视频轨。")
        }
        let naturalSize: CGSize
        let transform: CGAffineTransform
        do {
            naturalSize = try await videoTrack.load(.naturalSize)
            transform = try await videoTrack.load(.preferredTransform)
        } catch {
            throw LASttnError.message("读取视频方向失败：\(error.localizedDescription)")
        }

        // Video composition applies preferredTransform so frames come
        // out in display orientation at display size.
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: geo.width, height: geo.height)
        composition.frameDuration = CMTime(
            seconds: 1.0 / request.info.fps, preferredTimescale: 60000)
        composition.renderScale = 1
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(
            assetTrack: videoTrack)
        // Scale from natural to the (even-rounded) display size.
        let rotated = naturalSize.applying(transform)
        let sx = CGFloat(geo.width) / max(1, abs(rotated.width))
        let sy = CGFloat(geo.height) / max(1, abs(rotated.height))
        var full = transform
        full = full.concatenating(CGAffineTransform(scaleX: sx, y: sy))
        layer.setTransform(full, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw LASttnError.message("创建解码器失败：\(error.localizedDescription)")
        }
        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [videoTrack],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
            ])
        videoOutput.videoComposition = composition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw LASttnError.message("解码器无法添加视频输出。")
        }
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderTrackOutput?
        var audioTrack: AVAssetTrack?
        if includeAudio, let track = audioTracks.first {
            let output = AVAssetReaderTrackOutput(
                track: track, outputSettings: nil) // passthrough
            output.alwaysCopiesSampleData = false
            if reader.canAdd(output) {
                reader.add(output)
                audioOutput = output
                audioTrack = track
            }
        }
        guard reader.startReading() else {
            throw LASttnError.message(
                "开始解码失败：\(reader.error?.localizedDescription ?? "未知原因")")
        }
        return ReaderBundle(reader: reader, videoOutput: videoOutput,
                            audioOutput: audioOutput,
                            audioTrack: audioTrack, videoTrack: videoTrack)
    }

    // MARK: Pass 1 - repair

    /// Returns patch bytes written per frame.
    /// Flattened repair units: one per (region, strip).
    struct StripUnit {
        var geoIndex: Int
        var stripTop: Int
        var patchRect: CGRect
    }

    private func stripUnits(geos: [Geometry]) -> [StripUnit] {
        var units: [StripUnit] = []
        for (index, geo) in geos.enumerated() {
            for top in geo.stripTops {
                units.append(StripUnit(
                    geoIndex: index, stripTop: top,
                    patchRect: geo.expanded.intersection(
                        CGRect(x: 0, y: top, width: geo.width,
                               height: geo.stripHeightPx)).integral))
            }
        }
        return units
    }

    func repairPass(model: MLModel, geos: [Geometry],
                            patchURL: URL) throws -> Int {
        let geo = geos[0]
        let units = stripUnits(geos: geos)
        let patchRects = units.map(\.patchRect)
        let patchBytesPerFrame = patchRects.reduce(0) {
            $0 + Int($1.width) * Int($1.height) * 4
        }

        FileManager.default.createFile(atPath: patchURL.path, contents: nil)
        let patchHandle: FileHandle
        do {
            patchHandle = try FileHandle(forWritingTo: patchURL)
        } catch {
            throw LASttnError.message("创建临时文件失败：\(error.localizedDescription)")
        }
        defer { try? patchHandle.close() }

        let bundle = try awaitReader(geo: geo, includeAudio: false)
        let t = request.quality.windowFrames
        let input = try makeInputArray(frames: t)
        var frameIndex = 0
        var exhausted = false

        // Adaptive segment length: cap segment + repaired-strip
        // buffers at ~120 MB. Per frame: strip inputs (FP16
        // planar) + repaired RGBA per strip, one strip's Float
        // sums, and the upscaled patch bytes (huge at 4K).
        // Floor is T so window/stride logic stays valid.
        let plane = Self.stripWidth * Self.stripHeight
        let perFrameBytes = units.count * plane * (3 * 2 + 4)
            + plane * 3 * 4 + patchBytesPerFrame
        // 4K still died at 0% with a 120 MB cap (model GPU working
        // set ~536 MB + 4K decode buffers on top), so cap buffers
        // at 48 MB and allow segments shorter than the window
        // (repairSegment pads by repeating the last frame).
        let segmentLength = min(Self.segmentFrames,
            max(6, 48_000_000 / max(1, perFrameBytes)))
        LASttnLog.breadcrumb(
            "第一遍：段长\(segmentLength) 每帧缓冲\(perFrameBytes)字节")
        while !exhausted {
            try token.check()
            // Collect one segment of strip inputs.
            var segment: [[[Float16]]] = [] // [frame][strip][planar]
            var lastFrameImage: CGImage?
            while segment.count < segmentLength {
                guard let sample = bundle.videoOutput.copyNextSampleBuffer()
                else { exhausted = true; break }
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample)
                else { continue }
                autoreleasepool {
                    if !alphaPlans.isEmpty {
                        Self.applyAlpha(
                            pixelBuffer: pixelBuffer,
                            plans: alphaPlans, solidify: true,
                            frameSeed: frameIndex + segment.count)
                    }
                    var perStrip: [[Float16]] = []
                    for unit in units {
                        perStrip.append(extractStrip(
                            pixelBuffer: pixelBuffer,
                            geo: geos[unit.geoIndex],
                            stripTop: unit.stripTop))
                    }
                    segment.append(perStrip)
                    if segment.count == segmentLength || exhausted {
                        lastFrameImage = makeCGImage(pixelBuffer)
                    }
                }
            }
            if segment.isEmpty { break }
            if lastFrameImage == nil, exhausted {
                // Preview falls back to the repaired strip below.
            }

            // Repair each strip, accumulate averaged outputs.
            let count = segment.count
            var repairedStrips: [[[UInt8]]] = [] // [unit][frame][RGBA 640x120]
            for stripIndex in units.indices {
                let frames = segment.map { $0[stripIndex] }
                let averaged = try repairSegment(
                    model: model, input: input, frames: frames, window: t)
                repairedStrips.append(averaged.map { stripToRGBA($0) })
            }
            segment.removeAll() // free inputs before upscale/write

            // Upscale + crop patches, append frame-major to temp file.
            var previewPatches: [(CGRect, CGImage)] = []
            for f in 0..<count {
              try autoreleasepool {
                var frameData = Data()
                frameData.reserveCapacity(patchBytesPerFrame)
                for stripIndex in units.indices {
                    let patch = upscaleCrop(
                        rgba640: repairedStrips[stripIndex][f],
                        geo: geos[units[stripIndex].geoIndex],
                        stripTop: units[stripIndex].stripTop,
                        patchRect: patchRects[stripIndex])
                    frameData.append(patch.data)
                    if f == count - 1, let image = patch.image {
                        previewPatches.append((patchRects[stripIndex], image))
                    }
                }
                do {
                    try patchHandle.write(contentsOf: frameData)
                } catch {
                    throw LASttnError.message(
                        "写临时文件失败（存储空间可能不足）：\(error.localizedDescription)")
                }
              }
            }
            LASttnLog.breadcrumb(
                "第一遍已修复 \(frameIndex + count)/\(totalFrames) 帧")

            frameIndex += count
            repairedFrames = frameIndex
            if totalFrames < frameIndex { totalFrames = frameIndex }
            let preview = compositePreview(
                base: lastFrameImage, patches: previewPatches, geo: geo)
            // Pass 1 is ~90% of the work.
            report(fraction: 0.9 * Double(frameIndex) / Double(totalFrames),
                   done: frameIndex, preview: preview)
        }

        if bundle.reader.status == .failed {
            throw LASttnError.message(
                "解码失败（已修复 \(frameIndex) 帧）：\(bundle.reader.error?.localizedDescription ?? "未知原因")")
        }
        guard frameIndex > 0 else {
            throw LASttnError.message("一帧都没解出来，这个视频可能损坏或编码不支持。")
        }
        totalFrames = frameIndex
        return patchBytesPerFrame
    }

    /// makeReader is async (asset loading); bridge it for the
    /// synchronous pass running on a background task.
    func awaitReader(geo: Geometry,
                             includeAudio: Bool) throws -> ReaderBundle {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<ReaderBundle, Error>!
        Task {
            do {
                result = .success(try await makeReader(
                    geo: geo, includeAudio: includeAudio))
            } catch {
                result = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        guard let result else {
            throw LASttnError.message("创建解码器失败：内部状态异常。")
        }
        return try result.get()
    }

    /// Sliding windows over one segment; returns per-frame averaged
    /// planar output in [-1,1] (Float, [3*120*640]).
    private func repairSegment(model: MLModel, input: MLMultiArray,
                               frames: [[Float16]],
                               window t: Int) throws -> [[Float]] {
        let length = frames.count
        let plane = 3 * Self.stripHeight * Self.stripWidth
        var sums = [[Float]](repeating: [Float](repeating: 0, count: plane),
                             count: length)
        var counts = [Int](repeating: 0, count: length)

        // Reference-frame windows (upstream VSR feeds neighbours +
        // far reference frames; T consecutive frames see only a
        // narrow slice, and static text leaves a glyph-shaped
        // residual). Interleave the segment into `step` subsequences
        // so each window spans the whole segment. LASttnQuality runs a
        // second shifted set and averages, damping flicker between
        // neighbouring frames repaired in different windows.
        // Offline A/B (purple vertical text): residual fraction
        // 6.2% consecutive -> 3.8% spread, 0% spread + tall strip.
        var windows: [[Int]] = []
        if length <= t {
            windows = [Array(0..<length)]
        } else {
            let step = (length + t - 1) / t
            let shifts = request.quality == .quality ? [0, 1] : [0]
            for shift in shifts {
                for offset in 0..<step {
                    var indices: [Int] = []
                    var i = offset + shift
                    while i < length {
                        indices.append(i)
                        i += step
                    }
                    if !indices.isEmpty { windows.append(indices) }
                }
            }
        }

        for indices in windows {
            try token.check()
            autoreleasepool {
                // Fill window; pad by repeating the last frame.
                for i in 0..<t {
                    let src = frames[indices[min(i, indices.count - 1)]]
                    fillInput(input, frame: i, planar: src)
                }
            }
            let output = try predict(model: model, input: input)
            let values = flatValues(output) // [T,3,120,640]
            for i in 0..<min(t, indices.count) {
                let target = indices[i]
                let base = i * plane
                for j in 0..<plane {
                    sums[target][j] += values[base + j]
                }
                counts[target] += 1
            }
        }

        for f in 0..<length where counts[f] > 1 {
            let inv = 1.0 / Float(counts[f])
            for j in 0..<plane { sums[f][j] *= inv }
        }
        return sums
    }

    // MARK: Strip extraction / conversion

    /// Crop the strip from a BGRA frame, resize to 640x120, return
    /// planar RGB FP16 normalized to [-1,1].
    private func extractStrip(pixelBuffer: CVPixelBuffer, geo: Geometry,
                              stripTop: Int) -> [Float16] {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        // CIImage origin is bottom-left.
        let cropRect = CGRect(
            x: 0, y: geo.height - stripTop - geo.stripHeightPx,
            width: geo.width, height: geo.stripHeightPx)
        let cropped = image.cropped(to: cropRect)
        let scaled = cropped.transformed(by: CGAffineTransform(
            scaleX: CGFloat(Self.stripWidth) / CGFloat(geo.width),
            y: CGFloat(Self.stripHeight) / CGFloat(geo.stripHeightPx)))
        let moved = scaled.transformed(by: CGAffineTransform(
            translationX: -scaled.extent.origin.x,
            y: -scaled.extent.origin.y))
        var rgba = [UInt8](repeating: 0,
                           count: Self.stripWidth * Self.stripHeight * 4)
        rgba.withUnsafeMutableBytes { raw in
            guard let bitmapBase = raw.baseAddress else { return }
            ciContext.render(
                moved, toBitmap: bitmapBase,
                rowBytes: Self.stripWidth * 4,
                bounds: CGRect(x: 0, y: 0, width: Self.stripWidth,
                               height: Self.stripHeight),
                format: .RGBA8, colorSpace: srgb)
        }
        let pixels = Self.stripWidth * Self.stripHeight
        var planar = [Float16](repeating: 0, count: pixels * 3)
        for p in 0..<pixels {
            for c in 0..<3 {
                planar[c * pixels + p] =
                    Float16(Float(rgba[p * 4 + c]) / 255.0 * 2.0 - 1.0)
            }
        }
        return planar
    }

    /// Planar [-1,1] strip -> RGBA8 bytes at 640x120.
    private func stripToRGBA(_ planar: [Float]) -> [UInt8] {
        let pixels = Self.stripWidth * Self.stripHeight
        var rgba = [UInt8](repeating: 255, count: pixels * 4)
        guard planar.count >= pixels * 3 else { return rgba }
        for p in 0..<pixels {
            for c in 0..<3 {
                let v = (Double(planar[c * pixels + p]) + 1.0) / 2.0 * 255.0
                rgba[p * 4 + c] = UInt8(min(255, max(0, v.rounded())))
            }
        }
        return rgba
    }

    /// Upscale a repaired 640x120 strip to frame width, crop the
    /// patch rectangle, return RGBA bytes (+ image for preview).
    private func upscaleCrop(rgba640: [UInt8], geo: Geometry,
                             stripTop: Int,
                             patchRect: CGRect) -> (data: Data, image: CGImage?) {
        guard patchRect.width.isFinite, patchRect.height.isFinite,
              patchRect.width > 0, patchRect.height > 0,
              patchRect.width <= 100_000, patchRect.height <= 100_000
        else { return (Data(), nil) }
        let pw = Int(patchRect.width), ph = Int(patchRect.height)
        guard pw > 0, ph > 0,
              let stripImage = Self.cgImage(
                rgba: rgba640, width: Self.stripWidth,
                height: Self.stripHeight) else {
            return (Data(count: max(0, pw * ph * 4)), nil)
        }
        let image = CIImage(cgImage: stripImage)
        let scaled = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(geo.width) / CGFloat(Self.stripWidth),
            y: CGFloat(geo.stripHeightPx) / CGFloat(Self.stripHeight)))
        // Patch position inside the strip (frame coords -> CI coords).
        let localY = Int(patchRect.minY) - stripTop
        let cropRect = CGRect(
            x: Int(patchRect.minX),
            y: geo.stripHeightPx - localY - ph,
            width: pw, height: ph)
        let cropped = scaled.cropped(to: cropRect)
        let moved = cropped.transformed(by: CGAffineTransform(
            translationX: -cropped.extent.origin.x,
            y: -cropped.extent.origin.y))
        var bytes = [UInt8](repeating: 0, count: pw * ph * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let bitmapBase = raw.baseAddress else { return }
            ciContext.render(
                moved, toBitmap: bitmapBase, rowBytes: pw * 4,
                bounds: CGRect(x: 0, y: 0, width: pw, height: ph),
                format: .RGBA8, colorSpace: srgb)
        }
        return (Data(bytes), Self.cgImage(rgba: bytes, width: pw, height: ph))
    }

    private func makeCGImage(_ pixelBuffer: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(image, from: image.extent)
    }

    private func compositePreview(base: CGImage?,
                                  patches: [(CGRect, CGImage)],
                                  geo: Geometry) -> UIImage? {
        guard let base else {
            return patches.first.map { UIImage(cgImage: $0.1) }
        }
        let size = CGSize(width: geo.width, height: geo.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            UIImage(cgImage: base).draw(in: CGRect(origin: .zero, size: size))
            for (rect, patch) in patches {
                UIImage(cgImage: patch).draw(in: rect)
            }
        }
    }

    static func cgImage(rgba: [UInt8], width: Int,
                        height: Int) -> CGImage? {
        guard width > 0, height > 0, rgba.count >= width * height * 4
        else { return nil }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else {
            return nil
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent)
    }

    // MARK: Core ML plumbing

    private func makeInputArray(frames t: Int) throws -> MLMultiArray {
        do {
            return try MLMultiArray(
                shape: [1, NSNumber(value: t), 3,
                        NSNumber(value: Self.stripHeight),
                        NSNumber(value: Self.stripWidth)],
                dataType: .float16)
        } catch {
            throw LASttnError.message("创建模型输入失败：\(error.localizedDescription)")
        }
    }

    private func fillInput(_ array: MLMultiArray, frame: Int,
                           planar: [Float16]) {
        let dims = array.shape.map { $0.intValue }
        let strides = array.strides.map { $0.intValue }
        guard strides.count >= 5, dims.count >= 5,
              frame >= 0, frame < dims[1],
              planar.count >= Self.stripHeight * Self.stripWidth * 3
        else { return }
        let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
        // dims: [1,T,3,120,640]
        for c in 0..<3 {
            for y in 0..<Self.stripHeight {
                let rowBase = frame * strides[1] + c * strides[2]
                    + y * strides[3]
                let srcBase = (c * Self.stripHeight + y) * Self.stripWidth
                if strides[4] == 1 {
                    for x in 0..<Self.stripWidth {
                        ptr[rowBase + x] = planar[srcBase + x]
                    }
                } else {
                    for x in 0..<Self.stripWidth {
                        ptr[rowBase + x * strides[4]] = planar[srcBase + x]
                    }
                }
            }
        }
        _ = dims
    }

    private func predict(model: MLModel,
                         input: MLMultiArray) throws -> MLMultiArray {
        do {
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "frames": MLFeatureValue(multiArray: input),
            ])
            let result = try model.prediction(from: provider)
            guard let output = result.featureValue(for: "inpainted")?
                .multiArrayValue else {
                throw LASttnError.message("模型输出缺少 inpainted。")
            }
            return output
        } catch let error as LASttnError {
            throw error
        } catch {
            throw LASttnError.message("模型推理失败：\(error.localizedDescription)")
        }
    }

    private func flatValues(_ array: MLMultiArray) -> [Float] {
        let dims = array.shape.map { $0.intValue }
        let strides = array.strides.map { $0.intValue }
        guard dims.count == strides.count, !dims.isEmpty,
              dims.allSatisfy({ $0 > 0 }) else { return [] }
        let count = dims.reduce(1, *)
        var out = [Float](repeating: 0, count: count)
        if array.dataType == .float16 {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<count {
                out[i] = Float(ptr[Self.offset(
                    flat: i, dims: dims, strides: strides)])
            }
        } else {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                out[i] = ptr[Self.offset(flat: i, dims: dims, strides: strides)]
            }
        }
        return out
    }

    private static func offset(flat index: Int, dims: [Int],
                               strides: [Int]) -> Int {
        var remaining = index
        var result = 0
        var d = dims.count - 1
        while d >= 0 {
            result += (remaining % dims[d]) * strides[d]
            remaining /= dims[d]
            d -= 1
        }
        return result
    }

    // MARK: Pass 2 - composite + encode

    func encodePass(geos: [Geometry], patchURL: URL,
                            patchBytesPerFrame: Int) async throws -> URL {
        let info = request.info
        let geo = geos[0]
        let units = stripUnits(geos: geos)
        let patchRects = units.map(\.patchRect)
        let patchHandle: FileHandle
        do {
            patchHandle = try FileHandle(forReadingFrom: patchURL)
        } catch {
            throw LASttnError.message("打开临时文件失败：\(error.localizedDescription)")
        }
        defer { try? patchHandle.close() }
        let patchAttrs = try? FileManager.default.attributesOfItem(
            atPath: patchURL.path)
        let patchFileSize = (patchAttrs?[.size] as? NSNumber)?.intValue ?? 0
        let patchFrames = patchBytesPerFrame > 0
            ? patchFileSize / patchBytesPerFrame : 0

        LASttnLog.breadcrumb(
            "第二遍合成编码开始 patch每帧\(patchBytesPerFrame)字节 "
            + "patch帧数\(patchFrames) 画面\(geo.width)x\(geo.height) "
            + "区域\(geos.count)个 选区\(geos.map(\.expanded)) "
            + "条带\(units.map(\.stripTop))")
        // Video only in pass 2. Feeding audio and video into one
        // AVAssetWriter deadlocked on interleave (writer waits for
        // audio, audio input never ready: stuck at 97/105 frames,
        // 30s timeout, v1.8). Audio is muxed afterwards with a
        // passthrough export, so the writer has a single track
        // and can never wait on another one.
        let bundle = try awaitReader(geo: geo, includeAudio: false)
        LASttnLog.breadcrumb("第二遍 reader 就绪（仅视频）")

        // Bitrate: the source rate (100%), estimate when unknown.
        var sourceRate: Float = 0
        if let rate = try? await bundle.videoTrack.load(.estimatedDataRate) {
            sourceRate = rate
        }
        let safeFPS = info.fps.isFinite
            ? min(240, max(1, info.fps)) : 30
        let estimated = Double(geo.width * geo.height) * safeFPS * 0.10
        var bitrate = sourceRate > 0 && sourceRate.isFinite
            ? Double(sourceRate) : estimated
        bitrate = min(50_000_000, max(500_000, bitrate))

        let baseName = (info.displayName as NSString)
            .deletingPathExtension + "-去水印"
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "\(baseName)-\(UUID().uuidString).mp4")
        // Video-only intermediate; final file appears only after
        // the audio mux (or as the silent fallback).
        let videoOnlyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "lasttn-videoonly-\(UUID().uuidString).mp4")

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: videoOnlyURL,
                                       fileType: .mp4)
        } catch {
            throw LASttnError.message("创建输出文件失败：\(error.localizedDescription)")
        }
        writer.shouldOptimizeForNetworkUse = true

        func videoSettings(codec: AVVideoCodecType) -> [String: Any] {
            [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: geo.width,
                AVVideoHeightKey: geo.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(bitrate),
                    AVVideoExpectedSourceFrameRateKey: Int(safeFPS.rounded()),
                    AVVideoMaxKeyFrameIntervalKey:
                        max(1, Int(safeFPS.rounded()) * 2),
                ],
            ]
        }
        var settings = videoSettings(codec: .hevc)
        if !writer.canApply(outputSettings: settings, forMediaType: .video) {
            settings = videoSettings(codec: .h264)
        }
        guard writer.canApply(outputSettings: settings, forMediaType: .video)
        else {
            throw LASttnError.message("这台设备不支持所需的视频编码（HEVC/H.264）。")
        }
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: geo.width,
                kCVPixelBufferHeightKey as String: geo.height,
            ])
        guard writer.canAdd(videoInput) else {
            throw LASttnError.message("编码器无法添加视频轨。")
        }
        writer.add(videoInput)

        guard writer.startWriting() else {
            throw LASttnError.message(
                "开始编码失败：\(writer.error?.localizedDescription ?? "未知原因")")
        }
        LASttnLog.breadcrumb(
            "第二遍 writer 就绪 码率\(Int(bitrate)) 仅视频轨")

        var sessionStarted = false
        // First video PTS in the source timeline. Video is written
        // from zero; the audio mux shifts the original audio by
        // this offset so lip sync matches the source.
        var sessionOffset = CMTime.zero
        var frameIndex = 0
        var lastVideoPTS: CMTime?

        // Writer failures must carry domain/code: "Operation
        // Interrupted" (-11847) means the app was suspended
        // mid-encode; other codes point elsewhere.
        func writerFailure(_ what: String, pts: CMTime?) -> LASttnError {
            let err = writer.error as NSError?
            let detail = err.map {
                "\($0.domain) \($0.code) \($0.localizedDescription)"
            } ?? "未知原因"
            LASttnLog.breadcrumb(
                "写入失败 \(what) 第\(frameIndex + 1)帧 "
                + "writer.status=\(writer.status.rawValue) "
                + "error=\(detail) "
                + "pts=\(pts.map { CMTimeGetSeconds($0) } ?? -1)")
            if err?.code == -11847 {
                return LASttnError.message(
                    "\(what)失败（第 \(frameIndex + 1) 帧）："
                    + "Operation Interrupted (-11847)，"
                    + "处理被系统中断，请保持 App 在前台不要锁屏。")
            }
            return LASttnError.message(
                "\(what)失败（第 \(frameIndex + 1) 帧）：\(detail)")
        }

        do {
            while let sample = bundle.videoOutput.copyNextSampleBuffer() {
                try token.check()
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample)
                else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)

                if !sessionStarted {
                    sessionOffset = pts
                    writer.startSession(atSourceTime: .zero)
                    sessionStarted = true
                }

                // Composite into a copy from the writer's own pool,
                // never into the reader's buffer in place: the
                // reader (alwaysCopiesSampleData=false) may recycle
                // its 4K buffers while the writer still holds them
                // for encoding, which corrupts frames / traps.
                if frameIndex == 0 {
                    LASttnLog.breadcrumb("第二遍首帧合成前")
                }
                let outBuffer = copyToWriterPool(
                    pixelBuffer, adaptor: adaptor) ?? pixelBuffer
                autoreleasepool {
                    if alphaPlans.isEmpty {
                        composite(pixelBuffer: outBuffer, geos: geos,
                                  units: units,
                                  patchHandle: patchHandle,
                                  patchBytesPerFrame: patchBytesPerFrame,
                                  frameIndex: min(frameIndex,
                                                  max(0, patchFrames - 1)))
                    } else {
                        alphaComposite(
                            pixelBuffer: outBuffer, units: units,
                            patchHandle: patchHandle,
                            patchBytesPerFrame: patchBytesPerFrame,
                            frameIndex: min(frameIndex,
                                            max(0, patchFrames - 1)))
                    }
                }
                if frameIndex == 0 {
                    LASttnLog.breadcrumb("第二遍首帧合成后")
                }
                let waitStart = Date()
                while !videoInput.isReadyForMoreMediaData {
                    try token.check()
                    if writer.status == .failed {
                        throw writerFailure("编码", pts: pts)
                    }
                    if Date().timeIntervalSince(waitStart) > 30 {
                        LASttnLog.breadcrumb(
                            "等待编码器就绪超时30秒 第\(frameIndex + 1)帧 "
                            + "writer.status=\(writer.status.rawValue)")
                        throw LASttnError.message(
                            "编码器长时间无响应（第二遍合成编码第 "
                            + "\(frameIndex + 1) 帧等待视频轨就绪超时30秒），"
                            + "可能被系统中断，请保持 App 在前台重试。")
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
                // Clamp to strictly increasing PTS: duplicate or
                // backwards timestamps (VFR/edit lists) make
                // AVAssetWriter fail mid-stream.
                var adjusted = CMTimeSubtract(pts, sessionOffset)
                if adjusted < .zero { adjusted = .zero }
                if let last = lastVideoPTS, adjusted <= last {
                    adjusted = CMTimeAdd(last, CMTime(
                        seconds: 1.0 / safeFPS,
                        preferredTimescale: 600))
                    LASttnLog.breadcrumb(
                        "视频PTS非单调已钳制 第\(frameIndex + 1)帧")
                }
                if !adaptor.append(outBuffer,
                                   withPresentationTime: adjusted) {
                    throw writerFailure("写入视频帧", pts: adjusted)
                }
                lastVideoPTS = adjusted
                frameIndex += 1
                if frameIndex == 1 || frameIndex % 10 == 0 {
                    LASttnLog.breadcrumb(
                        "第二遍已写 \(frameIndex)/\(totalFrames) 帧")
                }
                // Report every frame in pass 2 so the UI text and
                // percent keep moving instead of freezing on the
                // last pass-1 label.
                let fraction = 0.9 + 0.1 * Double(frameIndex)
                    / Double(max(1, totalFrames))
                report(fraction: fraction,
                       done: min(frameIndex, totalFrames), preview: nil,
                       encoding: true)
            }

            if bundle.reader.status == .failed {
                throw LASttnError.message(
                    "第二遍解码失败：\(bundle.reader.error?.localizedDescription ?? "未知原因")")
            }
            guard frameIndex > 0 else {
                throw LASttnError.message("第二遍一帧都没解出来，编码中止。")
            }
            videoInput.markAsFinished()
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: videoOnlyURL)
            throw error
        }

        LASttnLog.breadcrumb("第二遍帧已写完，编码收尾")
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: videoOnlyURL)
            let err = writer.error as NSError?
            let detail = err.map {
                "\($0.domain) \($0.code) \($0.localizedDescription)"
            } ?? "未知原因"
            LASttnLog.breadcrumb(
                "编码收尾失败 status=\(writer.status.rawValue) \(detail)")
            throw LASttnError.message("编码收尾失败：\(detail)")
        }

        // Mux the original audio back in (passthrough, no
        // re-encode). No audio track: the silent file is the
        // result. Mux failure: keep the silent video as the
        // result and surface the reason, never fail the job.
        do {
            let muxed = try await muxAudio(
                videoOnlyURL: videoOnlyURL, finalURL: outputURL,
                sessionOffset: sessionOffset)
            if muxed {
                try? FileManager.default.removeItem(at: videoOnlyURL)
                LASttnLog.breadcrumb("音频合并完成")
                return outputURL
            }
            LASttnLog.breadcrumb("原视频无音频轨，成品无声")
        } catch {
            let err = error as NSError
            let detail = "\(err.domain) \(err.code) "
                + err.localizedDescription
            audioMuxWarning = "音频合并失败（\(detail)），"
                + "成品为无声版，已保留可存相册。"
            LASttnLog.breadcrumb("音频合并失败 \(detail)，保留无声成品")
            try? FileManager.default.removeItem(at: outputURL)
        }
        do {
            try FileManager.default.moveItem(
                at: videoOnlyURL, to: outputURL)
        } catch {
            throw LASttnError.message(
                "保存成品失败：\(error.localizedDescription)")
        }
        return outputURL
    }

    /// Mux the source audio track into the video-only file with
    /// a passthrough export (original format, no re-encode).
    /// Returns false when the source has no audio track.
    /// Throws with the export error (domain/code preserved by
    /// the caller) on failure.
    ///
    /// Sync: video was written from zero with
    /// sessionOffset = first video PTS in the source timeline.
    /// Audio before that point is trimmed; audio starting later
    /// is inserted at its offset, so relative timing is kept.
    func muxAudio(videoOnlyURL: URL, finalURL: URL,
                          sessionOffset: CMTime) async throws -> Bool {
        let source = request.info.retainedAsset ?? AVURLAsset(url: request.info.url)
        let audioTracks = try await source.loadTracks(
            withMediaType: .audio)
        guard let audioTrack = audioTracks.first else {
            return false
        }
        LASttnLog.breadcrumb(
            "音频合并开始 sessionOffset="
            + "\(CMTimeGetSeconds(sessionOffset))秒")
        let encoded = AVURLAsset(url: videoOnlyURL)
        let videoTracks = try await encoded.loadTracks(
            withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw LASttnError.message("合并音频时找不到成品视频轨。")
        }
        let videoRange = try await videoTrack.load(.timeRange)
        let audioRange = try await audioTrack.load(.timeRange)

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid),
            let compAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid)
        else {
            throw LASttnError.message("合并音频时创建合成轨失败。")
        }
        try compVideo.insertTimeRange(
            videoRange, of: videoTrack, at: .zero)

        // Trim audio that starts before the first video frame;
        // insert the rest at its offset from that frame.
        let audioStart = max(audioRange.start, sessionOffset)
        let insertAt = CMTimeSubtract(audioStart, sessionOffset)
        var audioDuration = CMTimeSubtract(audioRange.end, audioStart)
        // Do not extend past the video (freeze-frame tail).
        let room = CMTimeSubtract(videoRange.duration, insertAt)
        if audioDuration > room { audioDuration = room }
        guard audioDuration > .zero else {
            // Audio entirely outside the video span: treat as
            // no usable audio rather than failing the job.
            LASttnLog.breadcrumb(
                "音频不在视频时间范围内，成品无声")
            return false
        }
        try compAudio.insertTimeRange(
            CMTimeRange(start: audioStart, duration: audioDuration),
            of: audioTrack, at: insertAt)
        LASttnLog.breadcrumb(
            "音频插入 at=\(CMTimeGetSeconds(insertAt))秒 "
            + "时长\(CMTimeGetSeconds(audioDuration))秒 "
            + "源音频范围\(CMTimeGetSeconds(audioRange.start))"
            + "-\(CMTimeGetSeconds(audioRange.end))秒")

        try token.check()
        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough) else {
            throw LASttnError.message("创建音频合并导出失败。")
        }
        session.outputURL = finalURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { continuation in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: finalURL)
            if let err = session.error {
                throw err
            }
            throw LASttnError.message(
                "音频合并导出未完成 status=\(session.status.rawValue)")
        }
        return true
    }

    /// Copy a decoded BGRA frame into a buffer from the writer
    /// adaptor's pool. Returns nil (caller falls back to the
    /// reader buffer) if the pool is unavailable or sizes differ.
    func copyToWriterPool(
        _ source: CVPixelBuffer,
        adaptor: AVAssetWriterInputPixelBufferAdaptor) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
            let out else { return nil }
        let w = CVPixelBufferGetWidth(source)
        let h = CVPixelBufferGetHeight(source)
        guard CVPixelBufferGetWidth(out) == w,
              CVPixelBufferGetHeight(out) == h,
              CVPixelBufferGetPixelFormatType(out)
                == CVPixelBufferGetPixelFormatType(source) else {
            return nil
        }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            CVPixelBufferUnlockBaseAddress(out, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(source),
              let dstBase = CVPixelBufferGetBaseAddress(out) else {
            return nil
        }
        let srcRow = CVPixelBufferGetBytesPerRow(source)
        let dstRow = CVPixelBufferGetBytesPerRow(out)
        let copyBytes = min(srcRow, dstRow, w * 4)
        guard copyBytes > 0, w > 0, h > 0,
              srcRow >= copyBytes, dstRow >= copyBytes,
              !srcRow.multipliedReportingOverflow(by: h).overflow,
              !dstRow.multipliedReportingOverflow(by: h).overflow
        else { return nil }
        for y in 0..<h {
            memcpy(dstBase.advanced(by: y * dstRow),
                   srcBase.advanced(by: y * srcRow), copyBytes)
        }
        return out
    }

    /// Composite patches into a BGRA frame. Only the expanded
    /// selection rectangle comes from the model; a narrow band
    /// inside its edge feathers into the original, overlapping
    /// strips cross-fade, and a clamped colour offset matched to
    /// the original ring outside the selection removes the colour
    /// step between repaired and untouched pixels.
    ///
    /// Safe implementation (v1.5): the v1.4 crash trapped inside
    /// this function's unsafe-bytes closure on 4K with no
    /// identifiable out-of-bounds index, so the whole trap class
    /// is removed — patch and frame are copied into [UInt8]
    /// arrays, every subscript is bounds-checked (out-of-range
    /// pixels are skipped with a breadcrumb), all CGFloat->Int
    /// conversions are finite/range checked, and the result is
    /// copied back with a single bounded memcpy. No raw pointer
    /// arithmetic on src/dst.
    private func composite(pixelBuffer: CVPixelBuffer,
                           geos: [Geometry], units: [StripUnit],
                           patchHandle: FileHandle,
                           patchBytesPerFrame: Int, frameIndex: Int) {
        guard patchBytesPerFrame > 0 else { return }
        func safeInt(_ v: CGFloat) -> Int? {
            guard v.isFinite, v >= -100_000, v <= 100_000 else {
                return nil
            }
            return Int(v)
        }
        do {
            try patchHandle.seek(
                toOffset: UInt64(frameIndex * patchBytesPerFrame))
            guard let data = try patchHandle.read(
                upToCount: patchBytesPerFrame),
                data.count == patchBytesPerFrame else { return }
            let src = [UInt8](data)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)
            else { return }
            let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let frameW = CVPixelBufferGetWidth(pixelBuffer)
            let frameH = CVPixelBufferGetHeight(pixelBuffer)
            if frameIndex == 0 {
                LASttnLog.breadcrumb(
                    "首帧合成尺寸 帧\(frameW)x\(frameH) 行字节\(rowBytes) "
                    + "区域\(geos.count)个 选区\(geos.map(\.expanded)) "
                    + "patchRects\(units.map(\.patchRect)) "
                    + "每帧字节\(patchBytesPerFrame) data\(data.count)")
            }
            guard frameW > 0, frameH > 0, rowBytes >= frameW * 4 else {
                LASttnLog.breadcrumb(
                    "合成跳过：帧\(frameW)x\(frameH) 行字节\(rowBytes) 不匹配")
                return
            }
            let total = rowBytes.multipliedReportingOverflow(by: frameH)
            guard !total.overflow, total.partialValue > 0 else {
                LASttnLog.breadcrumb(
                    "合成跳过：帧字节溢出 行字节\(rowBytes) 高\(frameH)")
                return
            }
            var dst = [UInt8](UnsafeBufferPointer(
                start: base.assumingMemoryBound(to: UInt8.self),
                count: total.partialValue))
            // Feather band inside the expanded edge, scaled with
            // resolution (8 px was invisible on 720p and a hard
            // line on 4K) and smoothstepped so neither end of
            // the ramp has a derivative kink.
            let feather = min(28, max(12, Float(frameW) / 72))
            func smooth(_ t: Float) -> Float {
                let c = min(1, max(0, t))
                return c * c * (3 - 2 * c)
            }
            var skipped = 0

            // Byte offset of each unit's patch inside src.
            var unitOffsets: [Int] = []
            var running = 0
            for unit in units {
                unitOffsets.append(running)
                let pw = safeInt(unit.patchRect.width) ?? 0
                let ph = safeInt(unit.patchRect.height) ?? 0
                if pw > 0, ph > 0 { running += pw * ph * 4 }
            }

            // Regions never overlap (merged in geometries()), so
            // each composites independently into the same frame.
            for (geoIndex, geo) in geos.enumerated() {
                guard let ex0 = safeInt(geo.expanded.minX),
                      let ey0 = safeInt(geo.expanded.minY),
                      let ex1 = safeInt(geo.expanded.maxX),
                      let ey1 = safeInt(geo.expanded.maxY),
                      ex1 > ex0, ey1 > ey0,
                      ex0 >= 0, ey0 >= 0,
                      ex1 <= frameW, ey1 <= frameH else {
                    LASttnLog.breadcrumb(
                        "合成跳过区域\(geoIndex)：选区\(geo.expanded) "
                        + "帧\(frameW)x\(frameH) 不匹配")
                    continue
                }
                let geoUnits = units.indices.filter {
                    units[$0].geoIndex == geoIndex
                }

                // v5.17 text-pixel mask: segment glyph
                // strokes in the ORIGINAL frame inside the
                // Vision band (or the selection) and composite
                // only those pixels; the rest of the expanded
                // rectangle stays original, so no rectangle
                // edge can show. Weak signal (semi-transparent
                // watermark) returns nil -> whole-rectangle
                // composite as before. Computed before this
                // region is touched; regions never overlap.
                var glyphAlpha: [UInt8]?
                let brushA = brushAlpha(in: geo.expanded)
                let hasBox = request.selectionsPx.contains {
                    $0.intersects(geo.expanded)
                }
                if hasBox {
                do {
                    let ew = ex1 - ex0, eh = ey1 - ey0
                    var allowedLocal: [CGRect] = glyphBands
                        .filter { $0.intersects(geo.expanded) }
                        .map { $0.offsetBy(dx: -CGFloat(ex0),
                                           dy: -CGFloat(ey0)) }
                    if allowedLocal.isEmpty {
                        allowedLocal = [geo.selection.offsetBy(
                            dx: -CGFloat(ex0), dy: -CGFloat(ey0))]
                    }
                    var alpha = [UInt8](repeating: 0, count: ew * eh)
                    var coverage: Float = 0
                    let dilate = Int32(min(6, max(2, frameW / 360)))
                    let ok = dst.withUnsafeBufferPointer { srcPtr in
                        allowedLocal.withUnsafeBufferPointer { aPtr in
                            alpha.withUnsafeMutableBufferPointer { oPtr in
                                LAGlyphMaskCompute(
                                    srcPtr.baseAddress,
                                    Int32(rowBytes),
                                    Int32(ex0), Int32(ey0),
                                    Int32(ew), Int32(eh), true,
                                    aPtr.baseAddress,
                                    Int32(allowedLocal.count),
                                    dilate, oPtr.baseAddress,
                                    &coverage)
                            }
                        }
                    }
                    if ok {
                        glyphAlpha = alpha
                        if frameIndex == 0 {
                            LASttnLog.breadcrumb(
                                "文字像素掩膜 STTN区域\(geoIndex) "
                                + "覆盖\(coverage)")
                        }
                    } else if frameIndex == 0 {
                        LASttnLog.breadcrumb(
                            "文字像素掩膜弱信号 STTN区域\(geoIndex) "
                            + "覆盖\(coverage) 整框兜底")
                    }
                }
                }

                // Per-edge colour offsets [top, bottom, left,
                // right]: mean of the original strip just outside
                // each edge vs the repaired band just inside it.
                // Edges on the frame boundary have no outside
                // strip and inherit the average of the others.
                let ring = 6
                var outSum = [[Double]](repeating: [0, 0, 0], count: 4)
                var outCount = [Int](repeating: 0, count: 4)
                func sampleOut(_ edge: Int, _ x: Int, _ y: Int) {
                    let i = y * rowBytes + x * 4 // BGRA
                    guard i >= 0, i + 2 < dst.count else {
                        skipped += 1
                        return
                    }
                    outSum[edge][0] += Double(dst[i + 2])
                    outSum[edge][1] += Double(dst[i + 1])
                    outSum[edge][2] += Double(dst[i])
                    outCount[edge] += 1
                }
                for x in Swift.stride(from: ex0, to: ex1, by: 2) {
                    for d in 1...ring {
                        if ey0 - d >= 0 { sampleOut(0, x, ey0 - d) }
                        if ey1 + d - 1 < frameH {
                            sampleOut(1, x, ey1 + d - 1)
                        }
                    }
                }
                for y in Swift.stride(from: ey0, to: ey1, by: 2) {
                    for d in 1...ring {
                        if ex0 - d >= 0 { sampleOut(2, ex0 - d, y) }
                        if ex1 + d - 1 < frameW {
                            sampleOut(3, ex1 + d - 1, y)
                        }
                    }
                }
                var inSum = [[Double]](repeating: [0, 0, 0], count: 4)
                var inCount = [Int](repeating: 0, count: 4)
                for unitIndex in geoUnits {
                    let rect = units[unitIndex].patchRect
                    let bandOffset = unitOffsets[unitIndex]
                    guard let pw = safeInt(rect.width),
                          let ph = safeInt(rect.height),
                          let x0 = safeInt(rect.minX),
                          let y0 = safeInt(rect.minY),
                          pw > 0, ph > 0,
                          bandOffset + pw * ph * 4 <= src.count else {
                        skipped += 1
                        continue
                    }
                    for row in Swift.stride(from: 0, to: ph, by: 2) {
                        let gy = y0 + row
                        for x in Swift.stride(from: 0, to: pw, by: 2) {
                            let gx = x0 + x
                            let dists = [gy - ey0, ey1 - 1 - gy,
                                         gx - ex0, ex1 - 1 - gx]
                            guard let edge = dists.indices.min(by: {
                                dists[$0] < dists[$1]
                            }), dists[edge] < ring,
                            dists[edge] >= 0 else { continue }
                            let i = bandOffset + (row * pw + x) * 4
                            guard i >= 0, i + 2 < src.count else {
                                skipped += 1
                                continue
                            }
                            inSum[edge][0] += Double(src[i])
                            inSum[edge][1] += Double(src[i + 1])
                            inSum[edge][2] += Double(src[i + 2])
                            inCount[edge] += 1
                        }
                    }
                }
                func clampOffset(_ v: Double) -> Float {
                    Float(min(28, max(-28, v)))
                }
                var edgeOffsets: [[Float]?] = [nil, nil, nil, nil]
                for edge in 0..<4
                where outCount[edge] >= 30 && inCount[edge] >= 30 {
                    edgeOffsets[edge] = (0..<3).map { c in
                        clampOffset(outSum[edge][c]
                            / Double(outCount[edge])
                            - inSum[edge][c] / Double(inCount[edge]))
                    }
                }
                let known: [[Float]] = edgeOffsets.compactMap { $0 }
                var fallback: [Float] = [0, 0, 0]
                if !known.isEmpty {
                    for c in 0..<3 {
                        var sum: Float = 0
                        for k in known { sum += k[c] }
                        fallback[c] = sum / Float(known.count)
                    }
                }
                var offsets: [[Float]] = edgeOffsets.map {
                    $0 ?? fallback
                }
                if let prev = smoothedOffsets[geoIndex],
                   prev.count == 4 {
                    for e in 0..<4 {
                        for c in 0..<3 {
                            offsets[e][c] = prev[e][c] * 0.7
                                + offsets[e][c] * 0.3
                        }
                    }
                }
                let finite = offsets.allSatisfy { o in
                    o.allSatisfy { $0.isFinite }
                }
                if finite {
                    smoothedOffsets[geoIndex] = offsets
                } else {
                    offsets = [[0, 0, 0], [0, 0, 0],
                               [0, 0, 0], [0, 0, 0]]
                    smoothedOffsets[geoIndex] = nil
                }
                // Offset at a pixel: inverse-distance blend of
                // the four edge offsets, so each edge is matched
                // to its own background and the interior fades
                // between them instead of stepping.
                func offsetAt(gx: Int, gy: Int) -> [Float] {
                    let dists: [Float] = [
                        Float(max(0, gy - ey0)),
                        Float(max(0, ey1 - 1 - gy)),
                        Float(max(0, gx - ex0)),
                        Float(max(0, ex1 - 1 - gx)),
                    ]
                    var wSum: Float = 0
                    var acc: [Float] = [0, 0, 0]
                    for edge in 0..<4 {
                        let w = 1 / (dists[edge] + feather)
                        wSum += w
                        for c in 0..<3 {
                            acc[c] += offsets[edge][c] * w
                        }
                    }
                    guard wSum > 0 else { return [0, 0, 0] }
                    return acc.map { $0 / wSum }
                }

                func alphaX(at gx: Int) -> Float {
                    var d = Float.greatestFiniteMagnitude
                    if ex0 > 0 { d = min(d, Float(gx - ex0)) }
                    if ex1 < frameW { d = min(d, Float(ex1 - 1 - gx)) }
                    if d < feather {
                        return smooth((d + 0.5) / feather)
                    }
                    return 1
                }

                // 0, not Int.min: overlapRows subtracts y0 from
                // this, and Int.min - y0 underflows when y0 > 0.
                var prevMaxY = 0
                for unitIndex in geoUnits {
                    let rect = units[unitIndex].patchRect
                    let offsetBytes = unitOffsets[unitIndex]
                    guard let pw = safeInt(rect.width),
                          let ph = safeInt(rect.height),
                          let x0 = safeInt(rect.minX),
                          let y0 = safeInt(rect.minY),
                          pw > 0, ph > 0, x0 >= 0, y0 >= 0,
                          x0 + pw <= frameW, y0 + ph <= frameH,
                          offsetBytes + pw * ph * 4 <= src.count else {
                        LASttnLog.breadcrumb(
                            "合成跳过条带：rect\(rect) "
                            + "帧\(frameW)x\(frameH) "
                            + "patch偏移\(offsetBytes)/\(src.count)")
                        continue
                    }
                    let overlapRows = max(0, prevMaxY - y0)
                    for row in 0..<ph {
                        let gy = y0 + row
                        var rowAlpha: Float = 1
                        if row < overlapRows {
                            rowAlpha = smooth((Float(row) + 0.5)
                                / Float(overlapRows))
                        }
                        if ey0 > 0 {
                            rowAlpha = min(rowAlpha, smooth(
                                (Float(gy - ey0) + 0.5) / feather))
                        }
                        if ey1 < frameH {
                            rowAlpha = min(rowAlpha, smooth(
                                (Float(ey1 - 1 - gy) + 0.5) / feather))
                        }
                        let dstRow = gy * rowBytes + x0 * 4
                        let srcRow = offsetBytes + row * pw * 4
                        for x in 0..<pw {
                            let gx = x0 + x
                            var a = rowAlpha
                                * ((gx >= ex0 && gx < ex1)
                                    ? alphaX(at: gx) : 1)
                            do {
                                let gi = (gy - ey0) * (ex1 - ex0)
                                    + (gx - ex0)
                                var maskA: Float = hasBox ? 1 : 0
                                if let glyphAlpha,
                                   gi >= 0, gi < glyphAlpha.count {
                                    maskA = Float(glyphAlpha[gi]) / 255
                                }
                                if gi >= 0, gi < brushA.count {
                                    maskA = max(maskA,
                                        Float(brushA[gi]) / 255)
                                }
                                a *= maskA
                            }
                            let si = srcRow + x * 4
                            let di = dstRow + x * 4
                            guard si >= 0, si + 2 < src.count,
                                  di >= 0, di + 3 < dst.count else {
                                skipped += 1
                                continue
                            }
                            let off = offsetAt(gx: gx, gy: gy)
                            let r = min(255, max(0,
                                Float(src[si]) + off[0]))
                            let g = min(255, max(0,
                                Float(src[si + 1]) + off[1]))
                            let b = min(255, max(0,
                                Float(src[si + 2]) + off[2]))
                            if a >= 0.999 {
                                dst[di] = UInt8(b)
                                dst[di + 1] = UInt8(g)
                                dst[di + 2] = UInt8(r)
                            } else {
                                let ia = 1 - a
                                dst[di] = UInt8(min(255, max(0,
                                    b * a + Float(dst[di]) * ia)))
                                dst[di + 1] = UInt8(min(255, max(0,
                                    g * a + Float(dst[di + 1]) * ia)))
                                dst[di + 2] = UInt8(min(255, max(0,
                                    r * a + Float(dst[di + 2]) * ia)))
                            }
                            dst[di + 3] = 255
                        }
                    }
                    prevMaxY = max(prevMaxY, y0 + ph)
                }
            }
            if skipped > 0 {
                LASttnLog.breadcrumb(
                    "合成越界跳过\(skipped)处 帧\(frameIndex)")
            }
            dst.withUnsafeBytes { raw in
                if let srcBase = raw.baseAddress {
                    memcpy(base, srcBase,
                           min(dst.count, total.partialValue))
                }
            }
        } catch {
            // Patch read failure leaves the original frame.
        }
    }
}

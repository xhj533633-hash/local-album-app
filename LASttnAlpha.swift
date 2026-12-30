// Semi-transparent watermark alpha-unblend engine
// (v5.18), the third engine beside STTN / per-frame LaMa.
//
// A semi-transparent watermark is an overlay, not missing
// pixels: observed O = (1-a)*B + a*W per pixel, where W is
// the watermark colour and a(x) its fixed alpha pattern.
// Inpainting engines redraw the whole selection, which is
// why a rectangle edge shows; unblending inverts the
// overlay, so background pixels come back exactly and
// nothing outside the glyph pattern is touched.
//
// Parameter estimation: sample up to 10 frames across the
// video, repair each sample's selection with LaMa (the
// shared image-inpaint model cache) to get a background
// estimate B', then regress O-B' = a*W - a*B' over glyph
// pixels (robust, outlier-rejecting) for W and a global a,
// and accumulate a per-pixel alpha map by projecting
// O-B' onto W-B' across samples. The map is fixed for the
// whole video (fixed-position watermark), thresholded so
// background noise stays exactly original. Weak fits
// (moving watermark, opaque subtitle, too little signal)
// throw with a prompt to use per-frame LaMa instead of
// silently producing a smeared result.
//
// Application streams decode -> unblend bbox -> encode in
// one pass, reusing the STTN reader/writer/audio-mux
// scaffolding: original resolution/fps/bitrate, audio
// passthrough, progress, cancel, landing rules identical.
import AVFoundation
import CoreImage
import CoreML
import Foundation
import UIKit

@available(iOS 17.0, *)
extension LASttnProcessor {

    private struct AlphaParams {
        var color: [Float]      // W, RGB 0-255
        var alphaMap: [Float]   // per map pixel, 0 = untouched
        var mapW: Int
        var mapH: Int
        var stride: Int         // frame px per map px
        var globalAlpha: Float
    }

    func runAlpha() async throws -> URL {
        let info = request.info
        let width = max(2, Int(info.displaySize.width.rounded()) & ~1)
        let height = max(2, Int(info.displaySize.height.rounded()) & ~1)
        let frameBounds = CGRect(x: 0, y: 0, width: width, height: height)
        var bbox = CGRect.null
        for rect in effectiveSelectionsPx
        where rect.width >= 4 && rect.height >= 4 {
            bbox = bbox.union(rect)
        }
        bbox = bbox.intersection(frameBounds).integral
        guard !bbox.isNull, bbox.width >= 4, bbox.height >= 4 else {
            throw LASttnError.message("选框太小，框大一点再试。")
        }
        let dilate = max(4, CGFloat(width) * 0.004)
        let maskRects: [CGRect] = request.selectionsPx
            .filter { $0.width >= 4 && $0.height >= 4 }
            .map {
                $0.insetBy(dx: -dilate, dy: -dilate)
                    .intersection(frameBounds).integral
            }
            .filter { $0.width >= 2 && $0.height >= 2 }
        guard !maskRects.isEmpty
                || !request.brushStrokes.isEmpty else {
            throw LASttnError.message("选框太小，框大一点再试。")
        }

        totalFrames = max(1, Int((info.duration * info.fps).rounded()))
        LASttnLog.breadcrumb(
            "半透明抠除开始 \(width)x\(height) 选框\(maskRects.count)个 "
            + "预计\(totalFrames)帧")
        defer { LASttnLog.clearBreadcrumb() }

        let params = try estimateAlpha(
            width: width, height: height,
            bbox: bbox, maskRects: maskRects)
        LASttnLog.breadcrumb(
            "半透明抠除估参 a=\(params.globalAlpha) "
            + "W=\(params.color.map { Int($0.rounded()) })")
        try token.check()

        let geo = Geometry(width: width, height: height,
                           expanded: bbox, selection: bbox,
                           stripHeightPx: min(height, 120),
                           stripTops: [0])
        let bundle = try awaitReader(geo: geo, includeAudio: false)

        var sourceRate: Float = 0
        if let rate = try? await bundle.videoTrack
            .load(.estimatedDataRate) {
            sourceRate = rate
        }
        let safeFPS = info.fps.isFinite
            ? min(240, max(1, info.fps)) : 30
        let estimated = Double(width * height) * safeFPS * 0.10
        var bitrate = sourceRate > 0 && sourceRate.isFinite
            ? Double(sourceRate) : estimated
        bitrate = min(50_000_000, max(500_000, bitrate))

        let baseName = (info.displayName as NSString)
            .deletingPathExtension + "-去水印"
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "\(baseName)-\(UUID().uuidString).mp4")
        let videoOnlyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "laalpha-videoonly-\(UUID().uuidString).mp4")
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: videoOnlyURL,
                                       fileType: .mp4)
        } catch {
            throw LASttnError.message(
                "创建输出文件失败：\(error.localizedDescription)")
        }
        writer.shouldOptimizeForNetworkUse = true
        func videoSettings(codec: AVVideoCodecType) -> [String: Any] {
            [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(bitrate),
                    AVVideoExpectedSourceFrameRateKey:
                        Int(safeFPS.rounded()),
                    AVVideoMaxKeyFrameIntervalKey:
                        max(1, Int(safeFPS.rounded()) * 2),
                ],
            ]
        }
        var settings = videoSettings(codec: .hevc)
        if !writer.canApply(outputSettings: settings,
                            forMediaType: .video) {
            settings = videoSettings(codec: .h264)
        }
        guard writer.canApply(outputSettings: settings,
                              forMediaType: .video) else {
            throw LASttnError.message(
                "这台设备不支持所需的视频编码（HEVC/H.264）。")
        }
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        guard writer.canAdd(videoInput) else {
            throw LASttnError.message("编码器无法添加视频轨。")
        }
        writer.add(videoInput)
        guard writer.startWriting() else {
            throw LASttnError.message(
                "开始编码失败：\(writer.error?.localizedDescription ?? "未知原因")")
        }

        var sessionStarted = false
        var sessionOffset = CMTime.zero
        var frameIndex = 0
        var lastVideoPTS: CMTime?
        let bboxX = Int(bbox.minX), bboxY = Int(bbox.minY)
        let bboxW = Int(bbox.width), bboxH = Int(bbox.height)

        func writerFailure(_ what: String) -> LASttnError {
            let err = writer.error as NSError?
            let detail = err.map {
                "\($0.domain) \($0.code) \($0.localizedDescription)"
            } ?? "未知原因"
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
            while let sample = bundle.videoOutput
                .copyNextSampleBuffer() {
                try token.check()
                guard let pixelBuffer =
                    CMSampleBufferGetImageBuffer(sample)
                else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                if !sessionStarted {
                    sessionOffset = pts
                    writer.startSession(atSourceTime: .zero)
                    sessionStarted = true
                }
                let outBuffer = copyToWriterPool(
                    pixelBuffer, adaptor: adaptor) ?? pixelBuffer
                Self.unblend(outBuffer, params: params,
                             bboxX: bboxX, bboxY: bboxY,
                             bboxW: bboxW, bboxH: bboxH)

                let waitStart = Date()
                while !videoInput.isReadyForMoreMediaData {
                    try token.check()
                    if writer.status == .failed {
                        throw writerFailure("编码")
                    }
                    if Date().timeIntervalSince(waitStart) > 30 {
                        throw LASttnError.message(
                            "编码器长时间无响应（第 \(frameIndex + 1) "
                            + "帧等待视频轨就绪超时30秒），"
                            + "可能被系统中断，请保持 App 在前台重试。")
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
                var adjusted = CMTimeSubtract(pts, sessionOffset)
                if adjusted < .zero { adjusted = .zero }
                if let last = lastVideoPTS, adjusted <= last {
                    adjusted = CMTimeAdd(last, CMTime(
                        seconds: 1.0 / safeFPS,
                        preferredTimescale: 600))
                }
                if !adaptor.append(outBuffer,
                                   withPresentationTime: adjusted) {
                    throw writerFailure("写入视频帧")
                }
                lastVideoPTS = adjusted
                frameIndex += 1
                repairedFrames = frameIndex
                if totalFrames < frameIndex {
                    totalFrames = frameIndex
                }
                var preview: UIImage?
                if frameIndex == 1 || frameIndex % 20 == 0 {
                    let image = CIImage(cvPixelBuffer: outBuffer)
                    if let cg = ciContext.createCGImage(
                        image, from: image.extent) {
                        preview = UIImage(cgImage: cg)
                    }
                }
                report(
                    fraction: min(0.99, Double(frameIndex)
                        / Double(max(1, totalFrames))),
                    done: frameIndex, preview: preview)
            }
            if bundle.reader.status == .failed {
                throw LASttnError.message(
                    "解码失败（已处理 \(frameIndex) 帧）："
                    + "\(bundle.reader.error?.localizedDescription ?? "未知原因")")
            }
            guard frameIndex > 0 else {
                throw LASttnError.message(
                    "一帧都没解出来，这个视频可能损坏或编码不支持。")
            }
            totalFrames = frameIndex
            videoInput.markAsFinished()
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: videoOnlyURL)
            throw error
        }

        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: videoOnlyURL)
            let err = writer.error as NSError?
            let detail = err.map {
                "\($0.domain) \($0.code) \($0.localizedDescription)"
            } ?? "未知原因"
            throw LASttnError.message("编码收尾失败：\(detail)")
        }

        do {
            let muxed = try await muxAudio(
                videoOnlyURL: videoOnlyURL, finalURL: outputURL,
                sessionOffset: sessionOffset)
            if muxed {
                try? FileManager.default.removeItem(at: videoOnlyURL)
                report(fraction: 1, done: totalFrames, preview: nil)
                return outputURL
            }
        } catch {
            let err = error as NSError
            audioMuxWarning = "音频合并失败（\(err.domain) \(err.code) "
                + "\(err.localizedDescription)），"
                + "成品为无声版，已保留可存相册。"
            try? FileManager.default.removeItem(at: outputURL)
        }
        do {
            try FileManager.default.moveItem(
                at: videoOnlyURL, to: outputURL)
        } catch {
            throw LASttnError.message(
                "保存成品失败：\(error.localizedDescription)")
        }
        report(fraction: 1, done: totalFrames, preview: nil)
        return outputURL
    }

    // MARK: Estimation

    private func estimateAlpha(width: Int, height: Int,
                               bbox: CGRect,
                               maskRects: [CGRect]) throws
        -> AlphaParams {
        let info = request.info
        let bboxX = Int(bbox.minX), bboxY = Int(bbox.minY)
        let bboxW = Int(bbox.width), bboxH = Int(bbox.height)
        // Cap the estimation grid; the alpha map is stored
        // at this stride and nearest-sampled when applying.
        var stride = 1
        while (bboxW / stride) * (bboxH / stride) > 400_000 {
            stride += 1
        }
        let mapW = (bboxW + stride - 1) / stride
        let mapH = (bboxH + stride - 1) / stride

        // LaMa context region, same geometry as runLama.
        var side = max(bbox.width, bbox.height) * 1.9
        side = max(side, CGFloat(max(width, height)) * 0.35)
        side = min(side, CGFloat(max(width, height)))
        let regionW = min(Int(side.rounded()), width)
        let regionH = min(Int(side.rounded()), height)
        let regionX = max(0, min(width - regionW,
                                 Int((bbox.midX
                                      - CGFloat(regionW) / 2)
                                     .rounded())))
        let regionY = max(0, min(height - regionH,
                                 Int((bbox.midY
                                      - CGFloat(regionH) / 2)
                                     .rounded())))
        let region = CGRect(x: regionX, y: regionY,
                            width: regionW, height: regionH)

        let model = try lamaModel()
        guard let inputBuffer = Self.makeBuffer(
                width: 800, height: 800,
                format: kCVPixelFormatType_32BGRA),
              let maskBuffer = Self.makeBuffer(
                width: 800, height: 800,
                format: kCVPixelFormatType_OneComponent8) else {
            throw LASttnError.message("创建模型输入失败。")
        }
        Self.fillMask(maskBuffer, rects: maskRects, region: region,
                      brush: brushAlpha(in: region),
                      brushRect: region)
        let brushBBox = brushAlpha(in: bbox)

        // Sample frames spread across the video.
        let asset = info.retainedAsset ?? AVURLAsset(url: info.url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: height)
        generator.requestedTimeToleranceBefore =
            CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter =
            CMTime(seconds: 0.5, preferredTimescale: 600)
        let sampleCount = info.duration > 2 ? 10 : 4
        var times: [CMTime] = []
        for i in 0..<sampleCount {
            let t = info.duration
                * (Double(i) + 0.5) / Double(sampleCount)
            times.append(CMTime(seconds: t, preferredTimescale: 600))
        }

        // Per-sample original / LaMa-filled bbox pixels on
        // the estimation grid (RGB floats).
        var origSamples: [[Float]] = []
        var fillSamples: [[Float]] = []
        var regionBytes = [UInt8](
            repeating: 0, count: regionW * regionH * 4)
        for time in times {
            try token.check()
            guard let cg = try? generator.copyCGImage(
                at: time, actualTime: nil) else { continue }
            let frameImage = CIImage(cgImage: cg)
            // Original bbox pixels.
            var orig = [Float](repeating: 0, count: mapW * mapH * 3)
            let cropRect = CGRect(
                x: bbox.minX,
                y: CGFloat(height) - bbox.maxY,
                width: bbox.width, height: bbox.height)
            let cropped = frameImage.cropped(to: cropRect)
            let moved = cropped.transformed(by:
                CGAffineTransform(
                    translationX: -cropped.extent.origin.x,
                    y: -cropped.extent.origin.y))
            var bboxBytes = [UInt8](
                repeating: 0, count: bboxW * bboxH * 4)
            bboxBytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                ciContext.render(
                    moved, toBitmap: base, rowBytes: bboxW * 4,
                    bounds: CGRect(x: 0, y: 0,
                                   width: bboxW, height: bboxH),
                    format: .RGBA8, colorSpace: srgb)
            }
            // LaMa-filled region pixels.
            let regionCrop = CGRect(
                x: region.minX,
                y: CGFloat(height) - region.maxY,
                width: region.width, height: region.height)
            let regionImage = frameImage.cropped(to: regionCrop)
            let scaled = regionImage.transformed(by:
                CGAffineTransform(
                    scaleX: 800 / region.width,
                    y: 800 / region.height))
            let scaledMoved = scaled.transformed(by:
                CGAffineTransform(
                    translationX: -scaled.extent.origin.x,
                    y: -scaled.extent.origin.y))
            ciContext.render(scaledMoved, to: inputBuffer)
            let provider = try MLDictionaryFeatureProvider(
                dictionary: [
                    "image": MLFeatureValue(pixelBuffer: inputBuffer),
                    "mask": MLFeatureValue(pixelBuffer: maskBuffer),
                ])
            let result = try model.prediction(from: provider)
            guard let filled = result.featureValue(for: "output")?
                .imageBufferValue else { continue }
            let filledImage = CIImage(cvPixelBuffer: filled)
            let upscaled = filledImage.transformed(by:
                CGAffineTransform(
                    scaleX: region.width / 800,
                    y: region.height / 800))
            let upMoved = upscaled.transformed(by:
                CGAffineTransform(
                    translationX: -upscaled.extent.origin.x,
                    y: -upscaled.extent.origin.y))
            regionBytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                ciContext.render(
                    upMoved, toBitmap: base, rowBytes: regionW * 4,
                    bounds: CGRect(x: 0, y: 0,
                                   width: regionW, height: regionH),
                    format: .RGBA8, colorSpace: srgb)
            }
            var fill = [Float](repeating: 0, count: mapW * mapH * 3)
            for row in 0..<mapH {
                let fy = min(bboxH - 1, row * stride)
                for col in 0..<mapW {
                    let fx = min(bboxW - 1, col * stride)
                    let oi = (fy * bboxW + fx) * 4
                    let rx = bboxX + fx - regionX
                    let ry = bboxY + fy - regionY
                    let fi = (ry * regionW + rx) * 4
                    let di = (row * mapW + col) * 3
                    for c in 0..<3 {
                        orig[di + c] = Float(bboxBytes[oi + c])
                        fill[di + c] = Float(regionBytes[fi + c])
                    }
                }
            }
            origSamples.append(orig)
            fillSamples.append(fill)
        }
        guard origSamples.count >= 2 else {
            throw LASttnError.message(
                "采样帧读不出来，估不准水印透明度，"
                + "改用「逐帧LaMa」试试。")
        }

        // Candidate glyph pixels: inside a selection rect
        // and clearly different from the LaMa background.
        func insideSelection(mapCol: Int, mapRow: Int) -> Bool {
            let fx = CGFloat(bboxX + mapCol * stride)
            let fy = CGFloat(bboxY + mapRow * stride)
            if maskRects.contains(where: {
                fx >= $0.minX && fx < $0.maxX
                    && fy >= $0.minY && fy < $0.maxY
            }) { return true }
            let bw = Int(bbox.width.rounded())
            let bx = Int(fx - bbox.minX), by = Int(fy - bbox.minY)
            return bx >= 0 && by >= 0 && bx < bw
                && by * bw + bx < brushBBox.count
                && brushBBox[by * bw + bx] > 40
        }
        var candD: [[Double]] = []  // O - B'
        var candB: [[Double]] = []  // B'
        for s in origSamples.indices {
            let orig = origSamples[s], fill = fillSamples[s]
            for row in 0..<mapH {
                for col in 0..<mapW {
                    guard insideSelection(mapCol: col, mapRow: row)
                    else { continue }
                    let i = (row * mapW + col) * 3
                    let d0 = Double(orig[i]) - Double(fill[i])
                    let d1 = Double(orig[i + 1]) - Double(fill[i + 1])
                    let d2 = Double(orig[i + 2]) - Double(fill[i + 2])
                    if max(abs(d0), abs(d1), abs(d2)) > 8 {
                        candD.append([d0, d1, d2])
                        candB.append([Double(fill[i]),
                                      Double(fill[i + 1]),
                                      Double(fill[i + 2])])
                    }
                }
            }
        }
        guard candD.count >= 300 else {
            throw LASttnError.message(
                "选框里没估出半透明水印（信号太弱或不是固定水印），"
                + "改用「逐帧LaMa」试试。")
        }

        // Robust per-channel regression d = slope*B' + icept,
        // slope = -a, icept = a*W. Three rounds, rejecting
        // residuals beyond max(10, 3*MAD).
        var keep = [Bool](repeating: true, count: candD.count)
        var slopes = [Double](repeating: 0, count: 3)
        var icepts = [Double](repeating: 0, count: 3)
        for _ in 0..<3 {
            for c in 0..<3 {
                var n = 0.0, sx = 0.0, sy = 0.0
                var sxx = 0.0, sxy = 0.0
                for i in candD.indices where keep[i] {
                    let x = candB[i][c], y = candD[i][c]
                    n += 1; sx += x; sy += y
                    sxx += x * x; sxy += x * y
                }
                let denom = n * sxx - sx * sx
                if n > 10, abs(denom) > 1e-6 {
                    slopes[c] = (n * sxy - sx * sy) / denom
                    icepts[c] = (sy - slopes[c] * sx) / n
                }
            }
            var residuals = [Double](repeating: 0, count: candD.count)
            var keptResiduals: [Double] = []
            for i in candD.indices {
                var worst = 0.0
                for c in 0..<3 {
                    worst = max(worst, abs(
                        candD[i][c]
                            - (slopes[c] * candB[i][c] + icepts[c])))
                }
                residuals[i] = worst
                if keep[i] { keptResiduals.append(worst) }
            }
            keptResiduals.sort()
            let median = keptResiduals.isEmpty
                ? 0 : keptResiduals[keptResiduals.count / 2]
            let limit = max(10, 3 * 1.4826 * median)
            keep = residuals.map { $0 < limit }
        }
        let inliers = keep.filter { $0 }.count
        let channelAlphas = slopes.map { -$0 }.sorted()
        let globalAlpha = Float(channelAlphas[1])  // median
        guard inliers >= 300,
              globalAlpha >= 0.03, globalAlpha <= 0.85,
              channelAlphas[2] - channelAlphas[0] < 0.25 else {
            throw LASttnError.message(
                "水印透明度估不准（可能不是固定半透明水印），"
                + "改用「逐帧LaMa」试试。")
        }
        // W from inlier means: mean(d) = a*W - a*mean(B').
        var color = [Float](repeating: 0, count: 3)
        for c in 0..<3 {
            var sumD = 0.0, sumB = 0.0, n = 0.0
            for i in candD.indices where keep[i] {
                sumD += candD[i][c]; sumB += candB[i][c]; n += 1
            }
            let w = (sumD / n + Double(globalAlpha) * sumB / n)
                / Double(globalAlpha)
            color[c] = Float(min(275, max(-20, w)))
        }
        // Fit quality (pooled R^2 over inliers).
        var ssRes = 0.0, ssTot = 0.0
        var meanD = [Double](repeating: 0, count: 3)
        for c in 0..<3 {
            var sum = 0.0, n = 0.0
            for i in candD.indices where keep[i] {
                sum += candD[i][c]; n += 1
            }
            meanD[c] = sum / max(1, n)
        }
        for i in candD.indices where keep[i] {
            for c in 0..<3 {
                let pred = slopes[c] * candB[i][c] + icepts[c]
                ssRes += (candD[i][c] - pred)
                    * (candD[i][c] - pred)
                ssTot += (candD[i][c] - meanD[c])
                    * (candD[i][c] - meanD[c])
            }
        }
        let r2 = ssTot > 0 ? 1 - ssRes / ssTot : 0
        guard r2 > 0.05 else {
            throw LASttnError.message(
                "水印透明度估不准（拟合太差），"
                + "改用「逐帧LaMa」试试。")
        }

        // Per-pixel alpha map: project O-B' onto W-B'
        // across samples, weighted by |W-B'|^2.
        var num = [Double](repeating: 0, count: mapW * mapH)
        var den = [Double](repeating: 0, count: mapW * mapH)
        for s in origSamples.indices {
            let orig = origSamples[s], fill = fillSamples[s]
            for p in 0..<(mapW * mapH) {
                let i = p * 3
                var dot = 0.0, norm = 0.0
                for c in 0..<3 {
                    let v = Double(color[c]) - Double(fill[i + c])
                    dot += (Double(orig[i + c])
                            - Double(fill[i + c])) * v
                    norm += v * v
                }
                num[p] += dot
                den[p] += norm
            }
        }
        var alphaMap = [Float](repeating: 0, count: mapW * mapH)
        let floor = max(Float(0.02), globalAlpha * 0.18)
        var covered = 0, selected = 0
        for row in 0..<mapH {
            for col in 0..<mapW {
                let p = row * mapW + col
                guard insideSelection(mapCol: col, mapRow: row)
                else { continue }
                selected += 1
                guard den[p] > 900 else { continue }
                var a = Float(num[p] / den[p])
                a = min(0.9, max(0, a))
                if a < floor { a = 0 }
                alphaMap[p] = a
                if a > globalAlpha * 0.5 { covered += 1 }
            }
        }
        let coverage = selected > 0
            ? Double(covered) / Double(selected) : 0
        guard coverage > 0.001, coverage < 0.8 else {
            throw LASttnError.message(
                "水印形状估不准（覆盖率异常，可能是移动水印），"
                + "改用「逐帧LaMa」试试。")
        }
        LASttnLog.breadcrumb(
            "半透明抠除估参完成 样本\(origSamples.count) "
            + "内点\(inliers) R2=\(String(format: "%.2f", r2)) "
            + "覆盖\(String(format: "%.3f", coverage))")
        return AlphaParams(color: color, alphaMap: alphaMap,
                           mapW: mapW, mapH: mapH,
                           stride: stride,
                           globalAlpha: globalAlpha)
    }

    /// B = (O - a*W) / (1 - a) inside the bbox where the
    /// alpha map is non-zero; everything else untouched.
    private static func unblend(_ pixelBuffer: CVPixelBuffer,
                                params: AlphaParams,
                                bboxX: Int, bboxY: Int,
                                bboxW: Int, bboxH: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let frameW = CVPixelBufferGetWidth(pixelBuffer)
        let frameH = CVPixelBufferGetHeight(pixelBuffer)
        guard bboxX >= 0, bboxY >= 0,
              bboxX + bboxW <= frameW,
              bboxY + bboxH <= frameH else { return }
        let dst = base.assumingMemoryBound(to: UInt8.self)
        // Frame is BGRA; params.color is RGB.
        let wB = params.color[2], wG = params.color[1]
        let wR = params.color[0]
        for row in 0..<bboxH {
            let mapRow = min(params.mapH - 1, row / params.stride)
            let dstRow = (bboxY + row) * rowBytes + bboxX * 4
            for col in 0..<bboxW {
                let mapCol = min(params.mapW - 1,
                                 col / params.stride)
                let a = params.alphaMap[mapRow * params.mapW + mapCol]
                if a <= 0 { continue }
                let inv = 1 / (1 - a)
                let di = dstRow + col * 4
                dst[di] = UInt8(min(255, max(0,
                    (Float(dst[di]) - a * wB) * inv)))
                dst[di + 1] = UInt8(min(255, max(0,
                    (Float(dst[di + 1]) - a * wG) * inv)))
                dst[di + 2] = UInt8(min(255, max(0,
                    (Float(dst[di + 2]) - a * wR) * inv)))
                dst[di + 3] = 255
            }
        }
    }
}

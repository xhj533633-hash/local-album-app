// Per-frame LaMa video watermark removal (v5.14, edge
// composite reworked v5.15), the
// second engine beside STTN. Reuses the image-inpaint LaMa
// model download/compile/cache (LAInpaint) and the STTN
// pipeline's reader/writer/audio-mux, so landing rules,
// original resolution/fps, audio passthrough, progress,
// cancel and keep-alive behave identically.
//
// Geometry mirrors image inpaint: the union bbox of all
// selection boxes gets a square context region (1.9x the
// bbox, at least 35% of the frame), fixed for the whole
// video; every frame crops that region, resizes to the
// model's 800x800 with a fixed mask (all boxes in one
// inference), and only mask pixels are composited back.
// v5.15 edge fix: v5.14 feathered INSIDE the selection
// rect, so a 12-28px band inside the edge was only partly
// repaired -- a rectangular ghost frame the single-image
// path never shows (it hard-clips to a slightly dilated
// mask, transition outside the selection where the model
// output still matches the original). Now alpha is 255
// across the whole mask and the smoothstep feather falls
// OUTSIDE the rect (patch expanded by the feather), and a
// clamped, EMA-smoothed colour offset matched to the
// original ring in that outside band removes the colour/
// sharpness step, like the STTN composite. Streaming
// decode -> inference ->
// composite -> encode in one pass; nothing per-frame hits
// disk. The model loads once (cached across batch items)
// and the 800x800 input/mask buffers are reused.
//
// Temporal smoothing: Vision optical flow between the
// previous and current region estimates camera/background
// motion and adapts the EMA blend of the repaired patch
// (still scene = strong smoothing, fast motion = follow
// the new frame, so no ghosting). If flow fails or its
// output shape is unexpected, motion is estimated from
// the repaired-patch frame difference instead (same EMA).
// A scene cut (large whole-region difference) resets the
// EMA so the previous shot never bleeds into the next.
import AVFoundation
import CoreImage
import CoreML
import Foundation
import UIKit
import Vision

@available(iOS 17.0, *)
extension LASttnProcessor {

    func runLama() async throws -> URL {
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
        // Square context region, fixed for the whole video.
        var side = max(bbox.width, bbox.height) * 1.9
        side = max(side, CGFloat(max(width, height)) * 0.35)
        side = min(side, CGFloat(max(width, height)))
        var regionW = min(Int(side.rounded()), width)
        var regionH = min(Int(side.rounded()), height)
        var regionX = max(0, min(width - regionW,
                                 Int((bbox.midX - CGFloat(regionW) / 2)
                                     .rounded())))
        var regionY = max(0, min(height - regionH,
                                 Int((bbox.midY - CGFloat(regionH) / 2)
                                     .rounded())))

        // Mask rects: selections dilated a little so glyph
        // edges/halo are inside the repair, clipped to frame.
        let dilate = max(6, CGFloat(width) * 0.006)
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
        var maskBBox = CGRect.null
        for rect in maskRects { maskBBox = maskBBox.union(rect) }
        for rect in effectiveSelectionsPx
        where rect.width >= 2 && rect.height >= 2 {
            maskBBox = maskBBox.union(
                rect.intersection(frameBounds).integral)
        }
        maskBBox = maskBBox.intersection(frameBounds).integral
        // v5.15: feather falls outside the mask (see header),
        // so the patch is the mask bbox expanded by the
        // feather width, and the context region grows to
        // contain it (filled pixels must exist in the band).
        let feather = min(48, max(20, Float(width) / 45))
        let margin = CGFloat(feather.rounded(.up))
        let patchBBox = maskBBox
            .insetBy(dx: -margin, dy: -margin)
            .intersection(frameBounds).integral
        if patchBBox.minX < CGFloat(regionX) {
            regionW += regionX - Int(patchBBox.minX)
            regionX = Int(patchBBox.minX)
        }
        if patchBBox.minY < CGFloat(regionY) {
            regionH += regionY - Int(patchBBox.minY)
            regionY = Int(patchBBox.minY)
        }
        regionW = max(regionW,
                      Int(patchBBox.maxX) - regionX)
        regionH = max(regionH,
                      Int(patchBBox.maxY) - regionY)
        let region = CGRect(x: regionX, y: regionY,
                            width: regionW, height: regionH)
        let patchX = Int(patchBBox.minX), patchY = Int(patchBBox.minY)
        let patchW = Int(patchBBox.width), patchH = Int(patchBBox.height)

        totalFrames = max(1, Int((info.duration * info.fps).rounded()))
        LASttnLog.breadcrumb(
            "逐帧LaMa开始 \(width)x\(height) 区域\(region) "
            + "选框\(maskRects.count)个 预计\(totalFrames)帧")
        defer { LASttnLog.clearBreadcrumb() }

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
        let brushPatch = brushAlpha(in: patchBBox)
        let alphaMap = Self.makeAlphaMap(
            rects: maskRects, bbox: patchBBox, feather: feather)
            .enumerated().map { pair in
                pair.offset < brushPatch.count
                    ? max(pair.element, brushPatch[pair.offset])
                    : pair.element
            }

        let geo = Geometry(width: width, height: height,
                           expanded: maskBBox, selection: maskBBox,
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
                "lalama-videoonly-\(UUID().uuidString).mp4")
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

        // Temporal-smoothing state (reused buffers).
        var maskIsGlyph = false // v5.17 model mask mode
        var smoothedPatch: [UInt8]? // patchW*patchH*4 RGBA
        var colorOffset: [Float]? // v5.16 plane coeffs, EMA
        var regionBytes = [UInt8](
            repeating: 0, count: regionW * regionH * 4)
        var flowPrev = Self.makeBuffer(
            width: 256, height: 256,
            format: kCVPixelFormatType_32BGRA)
        var flowCurr = Self.makeBuffer(
            width: 256, height: 256,
            format: kCVPixelFormatType_32BGRA)
        var flowFailures = 0
        var haveFlowPrev = false

        var sessionStarted = false
        var sessionOffset = CMTime.zero
        var frameIndex = 0
        var lastVideoPTS: CMTime?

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

                try autoreleasepool {
                    // v5.17 text-pixel mask: segment glyph
                    // strokes in this frame inside the Vision
                    // band (or the selection rects). Confident
                    // -> model mask and composite both shrink
                    // to glyph pixels, everything else stays
                    // original and no rectangle edge shows.
                    // Weak signal (semi-transparent) -> whole
                    // rect as before.
                    var effectiveAlpha = alphaMap
                    if !maskRects.isEmpty {
                    do {
                        var allowedLocal: [CGRect] = glyphBands
                            .filter { $0.intersects(patchBBox) }
                            .map { $0.offsetBy(
                                dx: -CGFloat(patchX),
                                dy: -CGFloat(patchY)) }
                        if allowedLocal.isEmpty {
                            allowedLocal = maskRects.map {
                                $0.offsetBy(dx: -CGFloat(patchX),
                                            dy: -CGFloat(patchY))
                            }
                        }
                        var glyph = [UInt8](
                            repeating: 0, count: patchW * patchH)
                        var coverage: Float = 0
                        let dilate = Int32(min(6, max(2, width / 360)))
                        CVPixelBufferLockBaseAddress(
                            outBuffer, .readOnly)
                        let ok: Bool
                        if let base = CVPixelBufferGetBaseAddress(
                            outBuffer) {
                            let rowBytes = CVPixelBufferGetBytesPerRow(
                                outBuffer)
                            ok = allowedLocal
                                .withUnsafeBufferPointer { aPtr in
                                glyph.withUnsafeMutableBufferPointer {
                                    oPtr in
                                    LAGlyphMaskCompute(
                                        base.assumingMemoryBound(
                                            to: UInt8.self),
                                        Int32(rowBytes),
                                        Int32(patchX), Int32(patchY),
                                        Int32(patchW), Int32(patchH),
                                        true, aPtr.baseAddress,
                                        Int32(allowedLocal.count),
                                        dilate, oPtr.baseAddress,
                                        &coverage)
                                }
                            }
                        } else {
                            ok = false
                        }
                        CVPixelBufferUnlockBaseAddress(
                            outBuffer, .readOnly)
                        if ok {
                            Self.fillGlyphMask(
                                maskBuffer, glyph: glyph,
                                patchX: patchX, patchY: patchY,
                                patchW: patchW, patchH: patchH,
                                region: region)
                            Self.splatBrush(
                                maskBuffer,
                                brush: brushAlpha(in: region),
                                brushRect: region, region: region)
                            maskIsGlyph = true
                            effectiveAlpha = alphaMap.enumerated()
                                .map { pair in
                                    max(UInt8(
                                            Int(pair.element)
                                            * Int(glyph[pair.offset])
                                            / 255),
                                        pair.offset < brushPatch.count
                                            ? brushPatch[pair.offset]
                                            : 0)
                                }
                            if frameIndex == 0 {
                                LASttnLog.breadcrumb(
                                    "文字像素掩膜 逐帧LaMa "
                                    + "覆盖\(coverage)")
                            }
                        } else {
                            if maskIsGlyph {
                                Self.fillMask(
                                    maskBuffer, rects: maskRects,
                                    region: region,
                                    brush: brushAlpha(in: region),
                                    brushRect: region)
                                maskIsGlyph = false
                            }
                            if frameIndex == 0 {
                                LASttnLog.breadcrumb(
                                    "文字像素掩膜弱信号 逐帧LaMa "
                                    + "覆盖\(coverage) 整框兜底")
                            }
                        }
                    }
                    }
                    // Crop fixed region -> 800x800 model input.
                    let frameImage = CIImage(cvPixelBuffer: pixelBuffer)
                    let cropRect = CGRect(
                        x: region.minX,
                        y: CGFloat(height) - region.maxY,
                        width: region.width, height: region.height)
                    let cropped = frameImage.cropped(to: cropRect)
                    let scaled = cropped.transformed(by:
                        CGAffineTransform(
                            scaleX: 800 / region.width,
                            y: 800 / region.height))
                    let moved = scaled.transformed(by:
                        CGAffineTransform(
                            translationX: -scaled.extent.origin.x,
                            y: -scaled.extent.origin.y))
                    ciContext.render(moved, to: inputBuffer)

                    let provider = try MLDictionaryFeatureProvider(
                        dictionary: [
                            "image": MLFeatureValue(
                                pixelBuffer: inputBuffer),
                            "mask": MLFeatureValue(
                                pixelBuffer: maskBuffer),
                        ])
                    let result = try model.prediction(from: provider)
                    guard let filled = result
                        .featureValue(for: "output")?
                        .imageBufferValue else {
                        throw LASttnError.message("模型输出缺少 output。")
                    }
                    // Filled 800x800 -> region-size RGBA bytes.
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
                            upMoved, toBitmap: base,
                            rowBytes: regionW * 4,
                            bounds: CGRect(x: 0, y: 0,
                                           width: regionW,
                                           height: regionH),
                            format: .RGBA8, colorSpace: srgb)
                    }

                    // Current repaired patch (mask bbox area).
                    var patch = [UInt8](
                        repeating: 0, count: patchW * patchH * 4)
                    let srcX = patchX - regionX
                    let srcY = patchY - regionY
                    for row in 0..<patchH {
                        let s = ((srcY + row) * regionW + srcX) * 4
                        let d = row * patchW * 4
                        patch[d..<(d + patchW * 4)] =
                            regionBytes[s..<(s + patchW * 4)]
                    }

                    // v5.15 colour alignment: match the patch
                    // to the original ring in the outside
                    // feather band before temporal smoothing,
                    // so the smoothed patch is already aligned.
                    let corrected = Self.colorCorrectedPatch(
                        patch, alphaMap: alphaMap,
                        frame: outBuffer,
                        patchX: patchX, patchY: patchY,
                        patchW: patchW, patchH: patchH,
                        previousOffset: colorOffset)
                    patch = corrected.patch
                    colorOffset = corrected.offset

                    // Motion estimate for the EMA blend.
                    var alpha: Float = 1
                    if let prev = smoothedPatch {
                        var motion: Float?
                        var sceneCut = false
                        if flowFailures < 3,
                           let curr = flowCurr, let prevBuf = flowPrev {
                            let small = cropped.transformed(by:
                                CGAffineTransform(
                                    scaleX: 256 / region.width,
                                    y: 256 / region.height))
                            let smallMoved = small.transformed(by:
                                CGAffineTransform(
                                    translationX:
                                        -small.extent.origin.x,
                                    y: -small.extent.origin.y))
                            ciContext.render(smallMoved, to: curr)
                            if haveFlowPrev {
                                let estimate = Self.flowMotion(
                                    previous: prevBuf, current: curr)
                                if let estimate {
                                    motion = estimate.magnitude
                                    sceneCut = estimate.meanDiff > 30
                                } else {
                                    flowFailures += 1
                                }
                            }
                            flowPrev = curr
                            flowCurr = prevBuf
                            haveFlowPrev = true
                        }
                        if sceneCut {
                            alpha = 1
                        } else if let motion {
                            alpha = min(1, 0.4 + motion * 0.18)
                        } else {
                            // Fallback: repaired-patch difference.
                            var diffSum = 0
                            var sampled = 0
                            var i = 0
                            while i < patch.count {
                                diffSum += abs(Int(patch[i])
                                               - Int(prev[i]))
                                sampled += 1
                                i += 16
                            }
                            let meanDiff = sampled > 0
                                ? Float(diffSum) / Float(sampled) : 0
                            alpha = meanDiff > 60 ? 1
                                : min(1, 0.4 + meanDiff * 0.025)
                        }
                        if alpha < 0.999 {
                            let keep = 1 - alpha
                            for i in patch.indices where i % 4 != 3 {
                                patch[i] = UInt8(min(255, max(0,
                                    Float(patch[i]) * alpha
                                        + Float(prev[i]) * keep)))
                            }
                        }
                    }
                    smoothedPatch = patch

                    // Feathered composite, mask pixels only.
                    Self.compositePatch(
                        patch, alphaMap: effectiveAlpha,
                        into: outBuffer,
                        patchX: patchX, patchY: patchY,
                        patchW: patchW, patchH: patchH)
                }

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

    // MARK: Model / buffers

    func lamaModel() throws -> MLModel {
        if let cached = Self.lamaModelCache { return cached }
        let path = LAInpaint.compiledModelPath()
        guard FileManager.default.fileExists(atPath: path) else {
            throw LASttnError.message("模型还没下载好，请重试。")
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        do {
            let model = try MLModel(
                contentsOf: URL(fileURLWithPath: path),
                configuration: config)
            Self.lamaModelCache = model
            return model
        } catch {
            throw LASttnError.message(
                "模型加载失败：\(error.localizedDescription)")
        }
    }

    static func makeBuffer(width: Int, height: Int,
                                   format: OSType) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String:
                [String: Any](),
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, format,
            attrs as CFDictionary, &buffer) == kCVReturnSuccess
        else { return nil }
        return buffer
    }

    /// Fixed white-on-black mask at 800x800 (white = repair),
    /// all selection boxes in one mask.
    static func fillMask(_ buffer: CVPixelBuffer,
                                 rects: [CGRect], region: CGRect,
                                 brush: [UInt8] = [],
                                 brushRect: CGRect = .zero) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            return
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        memset(base, 0, rowBytes * 800)
        let sx = 800 / region.width
        let sy = 800 / region.height
        for rect in rects {
            let x0 = max(0, Int(((rect.minX - region.minX) * sx)
                                .rounded(.down)))
            let y0 = max(0, Int(((rect.minY - region.minY) * sy)
                                .rounded(.down)))
            let x1 = min(800, Int(((rect.maxX - region.minX) * sx)
                                  .rounded(.up)))
            let y1 = min(800, Int(((rect.maxY - region.minY) * sy)
                                  .rounded(.up)))
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                memset(base.advanced(by: y * rowBytes + x0),
                       255, x1 - x0)
            }
        }
        // v5.19 brush strokes union into the model mask.
        let bw = Int(brushRect.width.rounded())
        let bh = Int(brushRect.height.rounded())
        if bw > 0, bh > 0, brush.count >= bw * bh {
            for row in 0..<bh {
                let fy = brushRect.minY + CGFloat(row)
                let y0 = max(0, Int(((fy - region.minY) * sy)
                                    .rounded(.down)))
                let y1 = min(800, Int(((fy + 1 - region.minY) * sy)
                                      .rounded(.up)))
                guard y1 > y0 else { continue }
                for col in 0..<bw
                where brush[row * bw + col] > 40 {
                    let fx = brushRect.minX + CGFloat(col)
                    let x0 = max(0, Int(((fx - region.minX) * sx)
                                        .rounded(.down)))
                    let x1 = min(800, Int(((fx + 1 - region.minX) * sx)
                                          .rounded(.up)))
                    guard x1 > x0 else { continue }
                    for y in y0..<y1 {
                        memset(base.advanced(by: y * rowBytes + x0),
                               255, x1 - x0)
                    }
                }
            }
        }
    }

    /// Splat brush alpha into an existing 800x800 mask
    /// without clearing it (glyph-mask mode).
    static func splatBrush(_ buffer: CVPixelBuffer,
                           brush: [UInt8], brushRect: CGRect,
                           region: CGRect) {
        let bw = Int(brushRect.width.rounded())
        let bh = Int(brushRect.height.rounded())
        guard bw > 0, bh > 0, brush.count >= bw * bh else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)
        else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let sx = 800 / region.width
        let sy = 800 / region.height
        for row in 0..<bh {
            let fy = brushRect.minY + CGFloat(row)
            let y0 = max(0, Int(((fy - region.minY) * sy)
                                .rounded(.down)))
            let y1 = min(800, Int(((fy + 1 - region.minY) * sy)
                                  .rounded(.up)))
            guard y1 > y0 else { continue }
            for col in 0..<bw where brush[row * bw + col] > 40 {
                let fx = brushRect.minX + CGFloat(col)
                let x0 = max(0, Int(((fx - region.minX) * sx)
                                    .rounded(.down)))
                let x1 = min(800, Int(((fx + 1 - region.minX) * sx)
                                      .rounded(.up)))
                guard x1 > x0 else { continue }
                for y in y0..<y1 {
                    memset(base.advanced(by: y * rowBytes + x0),
                           255, x1 - x0)
                }
            }
        }
    }


    /// v5.17: model mask from per-frame glyph alpha (patch
    /// coordinates) splatted into the 800x800 region mask.
    /// Alpha > 40 counts (already dilated + feathered), so
    /// the model repairs glyph + halo only.
    private static func fillGlyphMask(
        _ buffer: CVPixelBuffer, glyph: [UInt8],
        patchX: Int, patchY: Int, patchW: Int, patchH: Int,
        region: CGRect) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            return
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        memset(base, 0, rowBytes * 800)
        let sx = 800 / region.width
        let sy = 800 / region.height
        for row in 0..<patchH {
            let fy = CGFloat(patchY + row)
            let y0 = max(0, Int(((fy - region.minY) * sy)
                                .rounded(.down)))
            let y1 = min(800, Int(((fy + 1 - region.minY) * sy)
                                  .rounded(.up)))
            guard y1 > y0 else { continue }
            for col in 0..<patchW
            where glyph[row * patchW + col] > 40 {
                let fx = CGFloat(patchX + col)
                let x0 = max(0, Int(((fx - region.minX) * sx)
                                    .rounded(.down)))
                let x1 = min(800, Int(((fx + 1 - region.minX) * sx)
                                      .rounded(.up)))
                guard x1 > x0 else { continue }
                for y in y0..<y1 {
                    memset(base.advanced(by: y * rowBytes + x0),
                           255, x1 - x0)
                }
            }
        }
    }

    /// Feather alpha (0-255) per patch pixel (v5.15): 255
    /// across the whole mask rect -- the repair is fully
    /// applied right up to the selection edge, like the
    /// single-image dilated clip -- and a smoothstep ramp
    /// falling to 0 OUTSIDE the rect over the feather width,
    /// where the model output still matches the original
    /// context. bbox is the mask bbox expanded by the
    /// feather. Fixed for the whole video.
    private static func makeAlphaMap(rects: [CGRect], bbox: CGRect,
                                     feather: Float) -> [UInt8] {
        let w = Int(bbox.width), h = Int(bbox.height)
        var map = [UInt8](repeating: 0, count: max(0, w * h))
        for row in 0..<h {
            let py = Float(bbox.minY) + Float(row) + 0.5
            for col in 0..<w {
                let px = Float(bbox.minX) + Float(col) + 0.5
                var best: Float = 0
                for rect in rects {
                    let dx = max(Float(rect.minX) - px,
                                 px - Float(rect.maxX), 0)
                    let dy = max(Float(rect.minY) - py,
                                 py - Float(rect.maxY), 0)
                    if dx == 0 && dy == 0 {
                        best = 1
                        break
                    }
                    let dist = (dx * dx + dy * dy).squareRoot()
                    let t = min(1, max(0, 1 - dist / feather))
                    best = max(best, t * t * (3 - 2 * t))
                }
                map[row * w + col] = UInt8((best * 255).rounded())
            }
        }
        return map
    }

    /// v5.16 colour/gradient alignment. A single mean
    /// offset (v5.15) still left a visible rectangle when
    /// the background differed top vs bottom or left vs
    /// right: the step was corrected on average, not per
    /// side. Now the offset is a plane per channel
    /// (a*x + b*y + c, x/y in -1...1 across the patch)
    /// least-squares fitted to original-minus-patch samples
    /// in the outside feather band, where the model output
    /// should equal the original. The plane follows the
    /// background gradient across the patch, so all four
    /// edges meet the original at once. Coefficients are
    /// EMA-smoothed across frames (0.7/0.3) and the applied
    /// offset is clamped per pixel. Falls back to the mean
    /// when the band is too small / degenerate.
    private static func colorCorrectedPatch(
        _ patch: [UInt8], alphaMap: [UInt8],
        frame: CVPixelBuffer,
        patchX: Int, patchY: Int, patchW: Int, patchH: Int,
        previousOffset: [Float]?
    ) -> (patch: [UInt8], offset: [Float]?) {
        guard patchW > 0, patchH > 0,
              patch.count >= patchW * patchH * 4,
              alphaMap.count >= patchW * patchH else {
            return (patch, previousOffset)
        }
        var coeffs = previousOffset
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        if let base = CVPixelBufferGetBaseAddress(frame) {
            let rowBytes = CVPixelBufferGetBytesPerRow(frame)
            let frameW = CVPixelBufferGetWidth(frame)
            let frameH = CVPixelBufferGetHeight(frame)
            let src = base.assumingMemoryBound(to: UInt8.self)
            // Normal-equation accumulators for [x, y, 1].
            var m = [Double](repeating: 0, count: 9)
            var rhs = [Double](repeating: 0, count: 9)
            var sampled = 0
            var row = 0
            while row < patchH {
                let gy = patchY + row
                if gy >= 0 && gy < frameH {
                    let ny = patchH > 1
                        ? Double(row) / Double(patchH - 1) * 2 - 1
                        : 0
                    var col = 0
                    while col < patchW {
                        let a = alphaMap[row * patchW + col]
                        let gx = patchX + col
                        if a > 0 && a < 255,
                           gx >= 0 && gx < frameW {
                            let nx = patchW > 1
                                ? Double(col)
                                    / Double(patchW - 1) * 2 - 1
                                : 0
                            let v = [nx, ny, 1.0]
                            for i in 0..<3 {
                                for j in 0..<3 {
                                    m[i * 3 + j] += v[i] * v[j]
                                }
                            }
                            let si = (row * patchW + col) * 4
                            let di = gy * rowBytes + gx * 4
                            // Patch RGBA vs frame BGRA.
                            let d = [
                                Double(src[di + 2])
                                    - Double(patch[si]),
                                Double(src[di + 1])
                                    - Double(patch[si + 1]),
                                Double(src[di])
                                    - Double(patch[si + 2]),
                            ]
                            for c in 0..<3 {
                                for i in 0..<3 {
                                    rhs[c * 3 + i] += v[i] * d[c]
                                }
                            }
                            sampled += 1
                        }
                        col += 2
                    }
                }
                row += 2
            }
            if sampled >= 30 {
                // Ridge keeps a one-sided band (selection at
                // the frame edge) from blowing up the plane.
                let ridge = Double(sampled) * 0.02
                m[0] += ridge; m[4] += ridge
                if let inv = Self.inverse3x3(m) {
                    var fresh = [Float](repeating: 0, count: 9)
                    var ok = true
                    for c in 0..<3 {
                        for i in 0..<3 {
                            var acc = 0.0
                            for j in 0..<3 {
                                acc += inv[i * 3 + j]
                                    * rhs[c * 3 + j]
                            }
                            // Slope clamp: at most ~28
                            // levels of tilt across the patch.
                            let limit = i < 2 ? 14.0 : 28.0
                            acc = min(limit, max(-limit, acc))
                            if !acc.isFinite { ok = false }
                            fresh[c * 3 + i] = Float(acc)
                        }
                    }
                    if ok {
                        if let prev = previousOffset,
                           prev.count == 9 {
                            for i in 0..<9 {
                                fresh[i] = prev[i] * 0.7
                                    + fresh[i] * 0.3
                            }
                        }
                        coeffs = fresh
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        guard let applied = coeffs, applied.count == 9,
              applied.contains(where: { abs($0) > 0.01 }) else {
            return (patch, coeffs)
        }
        var out = patch
        for row in 0..<patchH {
            let ny: Float = patchH > 1
                ? Float(row) / Float(patchH - 1) * 2 - 1 : 0
            var i = row * patchW * 4
            for col in 0..<patchW {
                let nx: Float = patchW > 1
                    ? Float(col) / Float(patchW - 1) * 2 - 1 : 0
                for c in 0..<3 {
                    let off = applied[c * 3] * nx
                        + applied[c * 3 + 1] * ny
                        + applied[c * 3 + 2]
                    let clamped = min(32, max(-32, off))
                    out[i + c] = UInt8(min(255, max(0,
                        Float(out[i + c]) + clamped)))
                }
                i += 4
            }
        }
        return (out, coeffs)
    }

    private static func inverse3x3(_ m: [Double]) -> [Double]? {
        guard m.count == 9 else { return nil }
        let a = m[0], b = m[1], c = m[2]
        let d = m[3], e = m[4], f = m[5]
        let g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h)
            - b * (d * i - f * g)
            + c * (d * h - e * g)
        guard det.isFinite, abs(det) > 1e-9 else { return nil }
        let s = 1.0 / det
        return [
            (e * i - f * h) * s, (c * h - b * i) * s,
            (b * f - c * e) * s,
            (f * g - d * i) * s, (a * i - c * g) * s,
            (c * d - a * f) * s,
            (d * h - e * g) * s, (b * g - a * h) * s,
            (a * e - b * d) * s,
        ]
    }

    /// Blend the RGBA patch into a BGRA frame by alphaMap.
    private static func compositePatch(
        _ patch: [UInt8], alphaMap: [UInt8],
        into pixelBuffer: CVPixelBuffer,
        patchX: Int, patchY: Int, patchW: Int, patchH: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let frameW = CVPixelBufferGetWidth(pixelBuffer)
        let frameH = CVPixelBufferGetHeight(pixelBuffer)
        guard patchX >= 0, patchY >= 0,
              patchX + patchW <= frameW,
              patchY + patchH <= frameH,
              patch.count >= patchW * patchH * 4,
              alphaMap.count >= patchW * patchH else { return }
        let dst = base.assumingMemoryBound(to: UInt8.self)
        for row in 0..<patchH {
            let dstRow = (patchY + row) * rowBytes + patchX * 4
            let srcRow = row * patchW * 4
            for col in 0..<patchW {
                let a = alphaMap[row * patchW + col]
                if a == 0 { continue }
                let si = srcRow + col * 4
                let di = dstRow + col * 4
                if a == 255 {
                    dst[di] = patch[si + 2]
                    dst[di + 1] = patch[si + 1]
                    dst[di + 2] = patch[si]
                } else {
                    let af = Float(a) / 255
                    let keep = 1 - af
                    dst[di] = UInt8(Float(patch[si + 2]) * af
                        + Float(dst[di]) * keep)
                    dst[di + 1] = UInt8(Float(patch[si + 1]) * af
                        + Float(dst[di + 1]) * keep)
                    dst[di + 2] = UInt8(Float(patch[si]) * af
                        + Float(dst[di + 2]) * keep)
                }
                dst[di + 3] = 255
            }
        }
    }

    // MARK: Optical flow motion estimate

    /// Mean flow magnitude (px at 256 scale) + mean absolute
    /// frame difference (scene-cut signal). nil on any
    /// failure/unexpected output -> caller falls back to
    /// patch-difference EMA.
    private static func flowMotion(
        previous: CVPixelBuffer, current: CVPixelBuffer
    ) -> (magnitude: Float, meanDiff: Float)? {
        let request = VNGenerateOpticalFlowRequest(
            targetedCVPixelBuffer: previous, options: [:])
        request.computationAccuracy = .medium
        let handler = VNImageRequestHandler(
            cvPixelBuffer: current, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first
            as? VNPixelBufferObservation else { return nil }
        let flow = observation.pixelBuffer
        let format = CVPixelBufferGetPixelFormatType(flow)
        guard format == kCVPixelFormatType_TwoComponent32Float
            || format == kCVPixelFormatType_TwoComponent16Half
        else { return nil }
        CVPixelBufferLockBaseAddress(flow, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(flow, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(flow) else {
            return nil
        }
        let w = CVPixelBufferGetWidth(flow)
        let h = CVPixelBufferGetHeight(flow)
        let rowBytes = CVPixelBufferGetBytesPerRow(flow)
        var sum: Float = 0
        var sampled = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let offset = y * rowBytes
                    + x * (format
                        == kCVPixelFormatType_TwoComponent32Float
                        ? 8 : 4)
                let fx: Float
                let fy: Float
                if format == kCVPixelFormatType_TwoComponent32Float {
                    fx = base.loadUnaligned(
                        fromByteOffset: offset, as: Float.self)
                    fy = base.loadUnaligned(
                        fromByteOffset: offset + 4, as: Float.self)
                } else {
                    fx = Float(base.loadUnaligned(
                        fromByteOffset: offset, as: Float16.self))
                    fy = Float(base.loadUnaligned(
                        fromByteOffset: offset + 2, as: Float16.self))
                }
                if fx.isFinite, fy.isFinite {
                    sum += (fx * fx + fy * fy).squareRoot()
                    sampled += 1
                }
                x += 4
            }
            y += 4
        }
        guard sampled > 0 else { return nil }
        // Whole-region difference for scene-cut detection.
        CVPixelBufferLockBaseAddress(previous, .readOnly)
        CVPixelBufferLockBaseAddress(current, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(current, .readOnly)
            CVPixelBufferUnlockBaseAddress(previous, .readOnly)
        }
        guard let prevBase = CVPixelBufferGetBaseAddress(previous),
              let currBase = CVPixelBufferGetBaseAddress(current)
        else { return nil }
        let prevRow = CVPixelBufferGetBytesPerRow(previous)
        let currRow = CVPixelBufferGetBytesPerRow(current)
        let prev = prevBase.assumingMemoryBound(to: UInt8.self)
        let curr = currBase.assumingMemoryBound(to: UInt8.self)
        var diffSum = 0
        var diffSampled = 0
        var row = 0
        while row < 256 {
            var col = 0
            while col < 256 {
                diffSum += abs(Int(curr[row * currRow + col * 4 + 1])
                               - Int(prev[row * prevRow + col * 4 + 1]))
                diffSampled += 1
                col += 4
            }
            row += 4
        }
        let meanDiff = diffSampled > 0
            ? Float(diffSum) / Float(diffSampled) : 0
        return (sum / Float(sampled), meanDiff)
    }
}

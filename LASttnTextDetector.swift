// Ported from QuZimu v1.15 (~/workspace/quzimu-cloud),
// renamed LASttn* for LocalAlbum. Parity port: keep in
// sync with the standalone app when fixing the engine.
import AVFoundation
import Foundation
import Vision

/// On-device subtitle/watermark region detection: sample ~12
/// frames evenly, run Vision text recognition (zh-Hans/zh-Hant/
/// en, no model download, nothing uploaded), cluster boxes that
/// recur at the same position across frames, drop one-off hits
/// (passing signage), pad each cluster into a selection.
/// Returns normalized rects (top-left origin), sorted top-down.
@available(iOS 17.0, *)
enum LASttnTextDetector {
    static func detect(info: LASttnVideoInfo) async throws -> [CGRect] {
        let asset = info.retainedAsset ?? AVURLAsset(url: info.url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        gen.requestedTimeToleranceBefore = CMTime(
            seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(
            seconds: 0.5, preferredTimescale: 600)

        let sampleCount = 12
        var times: [CMTime] = []
        for i in 0..<sampleCount {
            let fraction = (Double(i) + 0.5) / Double(sampleCount)
            times.append(CMTime(
                seconds: info.duration * fraction,
                preferredTimescale: 600))
        }

        // (rect, frameIndex) for every recognized text box.
        var hits: [(rect: CGRect, frame: Int)] = []
        var framesRead = 0
        for (index, time) in times.enumerated() {
            let image: CGImage
            do {
                image = try await gen.image(at: time).image
            } catch {
                continue // a bad sample frame is not fatal
            }
            framesRead += 1
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en"]
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(
                cgImage: image, orientation: .up)
            do {
                try handler.perform([request])
            } catch {
                continue
            }
            for observation in request.results ?? [] {
                // Vision boxes are normalized, origin bottom-left.
                let b = observation.boundingBox
                guard b.width > 0.02, b.height > 0.008,
                      b.width < 0.98, b.height < 0.6 else { continue }
                let rect = CGRect(
                    x: b.minX, y: 1 - b.maxY,
                    width: b.width, height: b.height)
                hits.append((rect, index))
            }
        }
        guard framesRead > 0 else {
            throw LASttnError.message("自动检测读不出画面帧，请手动框选。")
        }

        // Cluster by position: merge when boxes overlap heavily
        // relative to the smaller one (same subtitle line seen in
        // many frames, slight jitter).
        struct Cluster {
            var rect: CGRect
            var frames: Set<Int>
        }
        var clusters: [Cluster] = []
        for hit in hits {
            var merged = false
            for i in clusters.indices {
                let inter = clusters[i].rect.intersection(hit.rect)
                guard !inter.isNull, inter.width > 0, inter.height > 0
                else { continue }
                let smaller = min(
                    clusters[i].rect.width * clusters[i].rect.height,
                    hit.rect.width * hit.rect.height)
                if inter.width * inter.height > smaller * 0.4 {
                    clusters[i].rect = clusters[i].rect.union(hit.rect)
                    clusters[i].frames.insert(hit.frame)
                    merged = true
                    break
                }
            }
            if !merged {
                clusters.append(Cluster(
                    rect: hit.rect, frames: [hit.frame]))
            }
        }

        // Drop one-off hits (text that flashes by in a single
        // sampled frame) when we have enough samples to judge.
        let minFrames = framesRead >= 6 ? 2 : 1
        var kept = clusters.filter { $0.frames.count >= minFrames }
        if kept.isEmpty { kept = clusters }

        // Pad each cluster into a selection: text boxes hug the
        // glyphs, repair needs margin (LASttnProcessor expands further
        // by 20px). Merge selections that now overlap.
        var rects: [CGRect] = kept.map { cluster in
            let r = cluster.rect
            let dx = max(0.01, r.width * 0.05)
            let dy = max(0.008, r.height * 0.45)
            return r.insetBy(dx: -dx, dy: -dy)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        var mergedRects: [CGRect] = []
        for rect in rects.sorted(by: { $0.minY < $1.minY }) {
            if let last = mergedRects.last,
               last.insetBy(dx: -0.01, dy: -0.01).intersects(rect) {
                mergedRects[mergedRects.count - 1] = last.union(rect)
            } else {
                mergedRects.append(rect)
            }
        }
        rects = mergedRects.filter {
            $0.width >= 0.04 && $0.height >= 0.015
        }
        // Cap at 8 regions; keep the largest when over.
        if rects.count > 8 {
            rects = Array(rects.sorted {
                $0.width * $0.height > $1.width * $1.height
            }.prefix(8)).sorted { $0.minY < $1.minY }
        }
        return rects
    }
}

/// v5.17 text-pixel mask support: sample a few frames, run
/// Vision text recognition, and return the text line band
/// inside each selection (frame pixels, full selection
/// width so longer lines in other frames still segment,
/// padded height). Per-frame glyph segmentation
/// (LAGlyphMaskCompute) is then constrained to these bands.
/// Empty when Vision finds nothing: callers fall back to
/// segmenting the whole selection, still confidence-gated.
@available(iOS 17.0, *)
extension LASttnTextDetector {
    static func glyphBands(info: LASttnVideoInfo,
                           selectionsPx: [CGRect]) async -> [CGRect] {
        let asset = info.retainedAsset ?? AVURLAsset(url: info.url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        gen.requestedTimeToleranceBefore = CMTime(
            seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(
            seconds: 0.5, preferredTimescale: 600)
        let frameW = info.displaySize.width
        let frameH = info.displaySize.height
        var boxesPx: [CGRect] = []
        for fraction in [0.15, 0.35, 0.5, 0.65, 0.85] {
            let time = CMTime(seconds: info.duration * fraction,
                              preferredTimescale: 600)
            guard let image = try? await gen.image(at: time).image
            else { continue }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en"]
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(
                cgImage: image, orientation: .up)
            guard (try? handler.perform([request])) != nil
            else { continue }
            for observation in request.results ?? [] {
                let b = observation.boundingBox
                let rect = CGRect(
                    x: b.minX * frameW,
                    y: (1 - b.maxY) * frameH,
                    width: b.width * frameW,
                    height: b.height * frameH)
                if selectionsPx.contains(where: {
                    $0.insetBy(dx: -$0.width * 0.1,
                               dy: -$0.height * 0.25)
                        .intersects(rect)
                }) {
                    boxesPx.append(rect)
                }
            }
        }
        var bands: [CGRect] = []
        for selection in selectionsPx {
            var hit = CGRect.null
            for box in boxesPx
            where selection.insetBy(dx: -selection.width * 0.1,
                                    dy: -selection.height * 0.25)
                .intersects(box) {
                hit = hit.union(box)
            }
            guard !hit.isNull else { continue }
            let padY = hit.height * 0.35
            let y0 = max(selection.minY - selection.height * 0.15,
                         hit.minY - padY)
            let y1 = min(selection.maxY + selection.height * 0.15,
                         hit.maxY + padY)
            bands.append(CGRect(x: selection.minX, y: y0,
                                width: selection.width,
                                height: max(4, y1 - y0)))
        }
        LASttnLog.breadcrumb(
            "文字像素掩膜 Vision带\(bands.count)个 \(bands)")
        return bands
    }
}

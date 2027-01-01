// Ported from QuZimu v1.20 AlphaEngine.swift (F pipeline,
// offline-validated with real STTN weights on the user's
// two-line @-watermark clip: residual correlation
// -0.018/-0.036, skin patches gone), adapted to LocalAlbum:
// STTN repair/encode passes and model store are LocalAlbum's
// own, brush strokes union into the glyph mask, estimation
// failure prompts STTN / per-frame LaMa. Replaces the v5.18
// single-colour alpha engine (LaMa-background estimation,
// weak-signal pixels dropped), which left the dark outline
// of two-colour watermarks behind.
import AVFoundation
import CoreImage
import Foundation
import UIKit

/// Semi-transparent watermark engine (v1.19, fixed v1.20), third engine
/// beside STTN / per-frame LaMa.
///
/// Offline validation on the user's two-line @-watermark clip
/// (576x1024, grey-white fill + dark outline, fixed position)
/// showed pure dual-colour unblending (arm A) leaves a readable
/// ghost: the background under the glyphs cannot be estimated
/// well enough from spatial neighbours alone (fringe skirt,
/// flashing lights, compression halo), so the fitted alpha is
/// systematically low. Solidifying the glyph shape and letting
/// the repair model redraw it (arm B, the user's idea) removes
/// the text completely but loses the original pixels under the
/// strokes. The shipped pipeline is the hybrid (arm C):
///
///   1. Per selection box, estimate a dual-colour alpha map
///      from sampled frames: temporal-median high-pass gives
///      the exact glyph mask (fixed watermark stays sharp,
///      moving background blurs), a scalar two-component fit
///      (fill colour/alpha + outline colour/alpha, background
///      proxied by the nearest outside-mask pixel) plus a
///      per-pixel EM refinement give (alpha, W) per pixel.
///   2. Pass 1 frames are unblended, then the glyph mask
///      (dilated) is solidified with a harmonic diffusion fill
///      plus matched grain, so STTN sees a solid subtitle-like
///      shape instead of a faint watermark it would keep as
///      texture. (v1.19 used nearest-outside colours: the flat
///      Voronoi patches were copied back by STTN and showed as
///      glyph-shaped colour patches on skin; offline R/F arms
///      with the real STTN reproduced and fixed this.)
///   3. Pass 2 composites the STTN patch back with glyph-mask
///      weights over the unblended original: inside the strokes
///      the model result wins, outside them the original pixels
///      (unblended) are kept, so fringe/leg detail around the
///      text is not redrawn.
///
/// Estimation failure throws with a prompt to use STTN /
/// per-frame LaMa; it never silently ships a smeared result.
/// No extra model files: estimation is pure arithmetic.
@available(iOS 17.0, *)
struct AlphaPlan {
    /// Estimation crop in display pixels (box + margin).
    var cropX: Int
    var cropY: Int
    var cropW: Int
    var cropH: Int
    /// Display pixels per map pixel (1 unless the box is huge).
    var stride: Int
    var mapW: Int
    var mapH: Int
    /// Per map pixel unblend alpha (0 = untouched).
    var alpha: [Float]
    /// Per map pixel watermark grey value.
    var wGray: [Float]
    /// Per map pixel pass-2 composite weight for the model
    /// patch (1 inside glyph+dilate1, feathered to 0).
    var weight: [Float]
    /// Per map pixel: solidify in pass 1 input.
    var solidify: [Bool]
    /// Per map pixel: nearest outside-mask map index, used as
    /// the diffusion fill initialisation source.
    var nearest: [Int32]
    /// Grain sigma added to the diffusion fill so the solidified
    /// area matches the video's noise instead of looking flat.
    var grainSigma: Float
}

@available(iOS 17.0, *)
extension LASttnProcessor {

    // MARK: Entry

    /// LocalAlbum entry: box selections estimate one plan
    /// each (never merged, two watermark lines stay separate);
    /// brush strokes union into the glyph mask of the box they
    /// touch, and brush-only areas (no box) get a solidify-only
    /// plan (no unblend estimation: painted areas may be opaque,
    /// the v5.19 pure-brush semantics). Repair and encode reuse
    /// LocalAlbum's STTN passes; alphaPlans switch their frame
    /// preprocessing / composite to the glyph-weighted path.
    func runAlpha() async throws -> URL {
        let info = request.info
        let selections = request.selectionsPx.filter {
            $0.width >= 8 && $0.height >= 8
        }
        let brushOnly = brushOnlyRects(excluding: selections)
        guard !selections.isEmpty || !brushOnly.isEmpty else {
            throw LASttnError.message(
                "半透明抠除需要先框选水印区域，每行水印各框一个框，或涂抹水印笔画。")
        }
        let planRects = selections + brushOnly
        let geos = planRects.map {
            Self.geometry(displaySize: info.displaySize,
                          selectionPx: $0)
        }
        guard geos.allSatisfy({
            $0.expanded.width >= 4 && $0.expanded.height >= 4
        }) else {
            throw LASttnError.message("选框太小，框大一点再试。")
        }
        totalFrames = max(1, Int((info.duration * info.fps).rounded()))
        LASttnLog.breadcrumb(
            "半透明抠除开始 \(geos[0].width)x\(geos[0].height) "
            + "选框\(selections.count)个 纯涂抹区\(brushOnly.count)个 "
            + "预计\(totalFrames)帧")
        defer { LASttnLog.clearBreadcrumb() }
        let plans = try estimateAlphaPlans(
            selections: selections, brushOnly: brushOnly)
        alphaPlans = plans
        defer { alphaPlans = [] }
        LASttnLog.breadcrumb(
            "半透明抠除估参完成 区域\(plans.count)个")
        let model = try loadModel()
        let patchURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "lasttn-alpha-patches-\(UUID().uuidString).bin")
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

    /// Brush-stroke bounding boxes that touch no box selection
    /// (those strokes union into that box's glyph mask instead),
    /// overlapping ones merged so no area is repaired twice.
    private func brushOnlyRects(
        excluding selections: [CGRect]
    ) -> [CGRect] {
        let size = request.info.displaySize
        var rects: [CGRect] = []
        for stroke in request.brushStrokes
        where !stroke.points.isEmpty {
            var box = CGRect.null
            for p in stroke.points {
                box = box.union(CGRect(
                    x: p.x * size.width, y: p.y * size.height,
                    width: 0.1, height: 0.1))
            }
            let r = stroke.widthNorm * size.width / 2
            let rect = box.insetBy(dx: -r, dy: -r)
            if selections.contains(where: { $0.intersects(rect) }) {
                continue
            }
            if let i = rects.firstIndex(where: {
                $0.intersects(rect)
            }) {
                rects[i] = rects[i].union(rect)
            } else {
                rects.append(rect)
            }
        }
        return rects.filter { $0.width >= 4 && $0.height >= 4 }
    }

    // MARK: Estimation

    /// One plan per box selection, estimated separately (two
    /// watermark lines are never merged into one big box),
    /// then one solidify-only plan per brush-only rect. Plan
    /// order matches the geometry order in runAlpha.
    private func estimateAlphaPlans(
        selections: [CGRect], brushOnly: [CGRect]
    ) throws -> [AlphaPlan] {
        let info = request.info
        let frameW = max(2, Int(info.displaySize.width.rounded()) & ~1)
        let frameH = max(2, Int(info.displaySize.height.rounded()) & ~1)

        // Sample frames across the video (fixed watermark:
        // temporal median keeps glyphs sharp).
        let asset = info.retainedAsset ?? AVURLAsset(url: info.url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: frameW, height: frameH)
        // Exact sample times: a +-0.5s tolerance collapses all
        // samples of a sub-second clip onto the keyframe, which
        // breaks the temporal median and biases the fit (v1.19
        // device defect). Short clips sample densely.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let sampleCount = selections.isEmpty
            ? 0 : (info.duration > 2 ? 16 : 24)
        var sampleImages: [CGImage] = []
        for i in 0..<sampleCount {
            try token.check()
            let t = info.duration * (Double(i) + 0.5)
                / Double(sampleCount)
            let time = CMTime(seconds: t, preferredTimescale: 600)
            if let cg = try? generator.copyCGImage(
                at: time, actualTime: nil) {
                sampleImages.append(cg)
            }
        }
        guard selections.isEmpty || sampleImages.count >= 3 else {
            throw LASttnError.message(
                "半透明抠除采样帧读不出来，估不准水印，改用 STTN 或逐帧LaMa 试试。")
        }

        var plans: [AlphaPlan] = []
        for (index, selection) in selections.enumerated() {
            try token.check()
            let plan = try estimateAlphaPlan(
                selection: selection, samples: sampleImages,
                frameW: frameW, frameH: frameH)
            plans.append(plan)
            LASttnLog.breadcrumb(
                "半透明抠除区域\(index + 1)估参完成 "
                + "map\(plan.mapW)x\(plan.mapH) stride\(plan.stride)")
            report(
                fraction: 0.02 * Double(index + 1)
                    / Double(max(1, selections.count)),
                done: 0, preview: nil)
        }
        for rect in brushOnly {
            try token.check()
            plans.append(brushOnlyPlan(
                rect: rect, frameW: frameW, frameH: frameH))
        }
        return plans
    }

    /// Solidify-only plan for a brush-only area: mask is the
    /// painted strokes, no unblend (alpha 0), diffusion fill +
    /// STTN repair + glyph-weighted composite as usual.
    private func brushOnlyPlan(
        rect: CGRect, frameW: Int, frameH: Int
    ) -> AlphaPlan {
        let margin = 14
        let boxX = Int(rect.minX.rounded())
        let boxY = Int(rect.minY.rounded())
        let boxW = Int(rect.width.rounded())
        let boxH = Int(rect.height.rounded())
        let cropX = max(0, boxX - margin)
        let cropY = max(0, boxY - margin)
        let cropW = min(frameW - cropX, boxW + margin * 2)
        let cropH = min(frameH - cropY, boxH + margin * 2)
        var stride = 1
        while (cropW / stride) * (cropH / stride) > 140_000 {
            stride += 1
        }
        let mapW = (cropW + stride - 1) / stride
        let mapH = (cropH + stride - 1) / stride
        let pixels = mapW * mapH
        let brush = brushMask(
            cropX: cropX, cropY: cropY, cropW: cropW,
            cropH: cropH, stride: stride,
            mapW: mapW, mapH: mapH)
        let dilate2 = Self.dilate(
            brush, width: mapW, height: mapH, radius: 2)
        let dilate3 = Self.dilate(
            brush, width: mapW, height: mapH, radius: 3)
        let dilate4 = Self.dilate(
            brush, width: mapW, height: mapH, radius: 4)
        let dilate5 = Self.dilate(
            brush, width: mapW, height: mapH, radius: 5)
        var weight = [Float](repeating: 0, count: pixels)
        var solidify = [Bool](repeating: false, count: pixels)
        for p in 0..<pixels {
            if dilate2[p] {
                weight[p] = 1
            } else if dilate3[p] {
                weight[p] = 0.65
            } else if dilate4[p] {
                weight[p] = 0.35
            } else if dilate5[p] {
                weight[p] = 0.15
            }
            solidify[p] = dilate2[p]
        }
        return AlphaPlan(
            cropX: cropX, cropY: cropY, cropW: cropW,
            cropH: cropH, stride: stride, mapW: mapW,
            mapH: mapH,
            alpha: [Float](repeating: 0, count: pixels),
            wGray: [Float](repeating: 0, count: pixels),
            weight: weight, solidify: solidify,
            nearest: Self.nearestOutside(
                brush, width: mapW, height: mapH),
            grainSigma: 1.2)
    }

    /// Painted brush strokes as a boolean mask on the plan's
    /// estimation grid (brush alpha sampled at stride).
    private func brushMask(
        cropX: Int, cropY: Int, cropW: Int, cropH: Int,
        stride: Int, mapW: Int, mapH: Int
    ) -> [Bool] {
        var mask = [Bool](repeating: false, count: mapW * mapH)
        guard !request.brushStrokes.isEmpty else { return mask }
        let brush = brushAlpha(in: CGRect(
            x: cropX, y: cropY, width: cropW, height: cropH))
        guard brush.count == cropW * cropH else { return mask }
        for my in 0..<mapH {
            let fy = min(cropH - 1, my * stride + stride / 2)
            for mx in 0..<mapW {
                let fx = min(cropW - 1, mx * stride + stride / 2)
                if brush[fy * cropW + fx] > 40 {
                    mask[my * mapW + mx] = true
                }
            }
        }
        return mask
    }

    private func estimateAlphaPlan(
        selection: CGRect, samples: [CGImage],
        frameW: Int, frameH: Int
    ) throws -> AlphaPlan {
        let margin = 14
        let boxX = Int(selection.minX.rounded())
        let boxY = Int(selection.minY.rounded())
        let boxW = Int(selection.width.rounded())
        let boxH = Int(selection.height.rounded())
        let cropX = max(0, boxX - margin)
        let cropY = max(0, boxY - margin)
        let cropW = min(frameW - cropX, boxW + margin * 2)
        let cropH = min(frameH - cropY, boxH + margin * 2)
        guard cropW >= 16, cropH >= 16 else {
            throw LASttnError.message(
                "选框太小，半透明抠除估不准，框大一点或改用 STTN。")
        }
        // Cap estimation map at ~140k pixels.
        var stride = 1
        while (cropW / stride) * (cropH / stride) > 140_000 {
            stride += 1
        }
        let mapW = (cropW + stride - 1) / stride
        let mapH = (cropH + stride - 1) / stride
        let pixels = mapW * mapH
        let sampleCount = samples.count

        // Sample crops as Float RGB: [sample][pixel][3].
        var frames = [Float](
            repeating: 0, count: sampleCount * pixels * 3)
        for (s, cg) in samples.enumerated() {
            let rgba = renderCrop(
                cgImage: cg, cropX: cropX, cropY: cropY,
                cropW: cropW, cropH: cropH,
                frameH: frameH, mapW: mapW, mapH: mapH)
            guard rgba.count == pixels * 4 else { continue }
            for p in 0..<pixels {
                for c in 0..<3 {
                    frames[(s * pixels + p) * 3 + c] =
                        Float(rgba[p * 4 + c])
                }
            }
        }

        // Temporal median frame.
        var median = [Float](repeating: 0, count: pixels * 3)
        var column = [Float](repeating: 0, count: sampleCount)
        for p in 0..<pixels {
            for c in 0..<3 {
                for s in 0..<sampleCount {
                    column[s] = frames[(s * pixels + p) * 3 + c]
                }
                column.sort()
                median[p * 3 + c] = column[sampleCount / 2]
            }
        }

        // High-pass of the median: glyph edges stay, moving
        // background is already blurred away.
        let blurred = Self.boxBlurRGB(
            median, width: mapW, height: mapH, radius: 4)
        var hp = [Float](repeating: 0, count: pixels)
        for p in 0..<pixels {
            var m: Float = 0
            for c in 0..<3 {
                m = max(m, abs(median[p * 3 + c]
                    - blurred[p * 3 + c]))
            }
            hp[p] = m
        }

        // Glyph mask inside the user box (map coordinates).
        let innerX0 = max(0, (boxX - cropX) / stride - 1)
        let innerY0 = max(0, (boxY - cropY) / stride - 1)
        let innerX1 = min(mapW, (boxX - cropX + boxW) / stride + 2)
        let innerY1 = min(mapH, (boxY - cropY + boxH) / stride + 2)
        var mask = [Bool](repeating: false, count: pixels)
        for y in innerY0..<innerY1 {
            for x in innerX0..<innerX1 {
                if hp[y * mapW + x] > 11 {
                    mask[y * mapW + x] = true
                }
            }
        }
        mask = Self.cleanMask(mask, width: mapW, height: mapH)
        // Restrict to the box again after morphology.
        for y in 0..<mapH {
            for x in 0..<mapW {
                if x < innerX0 || x >= innerX1
                    || y < innerY0 || y >= innerY1 {
                    mask[y * mapW + x] = false
                }
            }
        }
        let maskCount = mask.filter { $0 }.count
        let innerCount = max(1, (innerX1 - innerX0)
            * (innerY1 - innerY0))
        let maskFraction = Double(maskCount) / Double(innerCount)
        guard maskCount >= 80, maskFraction > 0.02,
              maskFraction < 0.78 else {
            throw LASttnError.message(
                "半透明抠除没估出固定水印字形（可能是实心字幕或水印在动），改用 STTN 或逐帧LaMa 试试。")
        }

        // Distance inside/outside + nearest outside pixel (BFS).
        let distIn = Self.distanceInside(
            mask, width: mapW, height: mapH)
        let nearest = Self.nearestOutside(
            mask, width: mapW, height: mapH)

        // Fill / outline fractions from signed distance.
        // distIn: 1 = mask edge pixel, deeper = larger.
        var fFill = [Float](repeating: 0, count: pixels)
        var fStroke = [Float](repeating: 0, count: pixels)
        for p in 0..<pixels where mask[p] {
            let d = Float(distIn[p]) - 0.5
            var fs = max(0, min(1, 1.15 - abs(d - 0.5) / 1.76))
            var ff = max(0, min(1, (d - 0.5) / 2.0))
            let sum = fs + ff
            if sum > 1 {
                fs /= sum
                ff /= sum
            }
            fStroke[p] = fs
            fFill[p] = ff
        }

        // Background proxy per sample: nearest outside colour.
        // Only for selected pixels (mask dilated by 1).
        let maskDilated = Self.dilate(
            mask, width: mapW, height: mapH, radius: 1)
        var selected: [Int] = []
        selected.reserveCapacity(maskCount * 2)
        for p in 0..<pixels where maskDilated[p] {
            selected.append(p)
        }

        // Scalar two-component fit (alternating least squares,
        // robust weights, distance weighting).
        let scalar = Self.fitScalar(
            frames: frames, sampleCount: sampleCount,
            pixels: pixels, selected: selected,
            nearest: nearest, fFill: fFill, fStroke: fStroke,
            distIn: distIn)
        guard scalar.alphaFill > 0.04 || scalar.alphaStroke > 0.04,
              abs(scalar.wFill - scalar.wStroke) > 35 else {
            throw LASttnError.message(
                "半透明抠除估不准水印颜色（信号太弱或不是半透明水印），改用 STTN 或逐帧LaMa 试试。")
        }

        // Per-pixel EM refinement with the two colours.
        let refined = Self.refinePerPixel(
            frames: frames, sampleCount: sampleCount,
            pixels: pixels, mask: maskDilated,
            nearest: nearest,
            wFillInit: max(scalar.wFill, 150),
            wStrokeInit: min(scalar.wStroke, 60))

        // Blend scalar model and per-pixel map (offline arm C
        // used 50/50, alpha capped at 0.55: pure per-pixel
        // over-corrects textured backgrounds into neon fringes,
        // pure scalar under-corrects the outline).
        var alpha = [Float](repeating: 0, count: pixels)
        var wGray = [Float](repeating: 0, count: pixels)
        for p in 0..<pixels where maskDilated[p] {
            let modelA = scalar.alphaFill * fFill[p]
                + scalar.alphaStroke * fStroke[p]
            let modelW: Float = modelA > 0.0001
                ? (scalar.alphaFill * fFill[p] * scalar.wFill
                    + scalar.alphaStroke * fStroke[p]
                        * scalar.wStroke) / modelA
                : refined.wGray[p]
            alpha[p] = min(0.55, max(0,
                0.5 * refined.alpha[p] + 0.5 * modelA))
            wGray[p] = 0.5 * refined.wGray[p] + 0.5 * modelW
        }
        // Light smoothing, then re-mask.
        let alphaBlurred = Self.boxBlurScalar(
            alpha, width: mapW, height: mapH, radius: 1)
        for p in 0..<pixels {
            alpha[p] = maskDilated[p]
                ? 0.6 * alpha[p] + 0.4 * alphaBlurred[p] : 0
            if alpha[p] < 0.015 { alpha[p] = 0 }
        }
        let strongCount = alpha.filter { $0 > 0.08 }.count
        guard strongCount >= 60 else {
            throw LASttnError.message(
                "半透明抠除估出的水印太弱，擦了也看不出区别，改用 STTN 或逐帧LaMa 试试。")
        }

        // Complete the glyph mask: low-contrast strokes over
        // bright skin fall under the hp>11 threshold and fragment
        // (v1.19 device defect). Add near-glyph pixels with weak
        // high-pass or fitted alpha, close small gaps, fill
        // enclosed counters; extend alpha/W into added pixels.
        let completed = Self.completeMask(
            mask, hp: hp, alpha: alpha,
            innerX0: innerX0, innerY0: innerY0,
            innerX1: innerX1, innerY1: innerY1,
            width: mapW, height: mapH)
        var finalMask = mask
        var finalNearest = nearest
        if completed != mask {
            let alphaSource = Self.nearestOutside(
                alpha.map { $0 <= 0 }, width: mapW, height: mapH)
            for p in 0..<pixels where completed[p] && alpha[p] <= 0 {
                let near = Int(alphaSource[p])
                alpha[p] = alpha[near] * 0.85
                wGray[p] = wGray[near]
            }
            finalMask = completed
            finalNearest = Self.nearestOutside(
                finalMask, width: mapW, height: mapH)
        }

        // Brush strokes touching this box union into the glyph
        // mask (v5.19 mixed box+brush semantics): painted pixels
        // solidify and repair like glyph pixels, but keep
        // alpha 0 (no unblend: painted areas may be opaque).
        if !request.brushStrokes.isEmpty {
            let brush = brushMask(
                cropX: cropX, cropY: cropY, cropW: cropW,
                cropH: cropH, stride: stride,
                mapW: mapW, mapH: mapH)
            var changed = false
            for p in 0..<pixels where brush[p] && !finalMask[p] {
                finalMask[p] = true
                changed = true
            }
            if changed {
                finalNearest = Self.nearestOutside(
                    finalMask, width: mapW, height: mapH)
            }
        }

        // Grain sigma from the median frame's high-pass outside
        // the glyph (robust MAD-style estimate, capped: offline
        // sigma 3 read as a sandpaper band, ~1.2 matches).
        let outsideDilated = Self.dilate(
            finalMask, width: mapW, height: mapH, radius: 3)
        var hpOutside: [Float] = []
        hpOutside.reserveCapacity(pixels / 2)
        for p in 0..<pixels where !outsideDilated[p] {
            hpOutside.append(hp[p])
        }
        hpOutside.sort()
        let hpMedian = hpOutside.isEmpty
            ? 2 : hpOutside[hpOutside.count / 2]
        let grainSigma = min(1.4, max(0.8, hpMedian * 0.5))

        // Composite weights + solidify mask from dilations.
        // Full weight out to dilate2 so the unblend residual ring
        // is not blended back as an embossed edge (v1.19 used
        // 0.6/0.3 at dilate2/3); feather to dilate5.
        let dilate2 = Self.dilate(
            finalMask, width: mapW, height: mapH, radius: 2)
        let dilate3 = Self.dilate(
            finalMask, width: mapW, height: mapH, radius: 3)
        let dilate4 = Self.dilate(
            finalMask, width: mapW, height: mapH, radius: 4)
        let dilate5 = Self.dilate(
            finalMask, width: mapW, height: mapH, radius: 5)
        var weight = [Float](repeating: 0, count: pixels)
        var solidify = [Bool](repeating: false, count: pixels)
        for p in 0..<pixels {
            if dilate2[p] {
                weight[p] = 1
            } else if dilate3[p] {
                weight[p] = 0.65
            } else if dilate4[p] {
                weight[p] = 0.35
            } else if dilate5[p] {
                weight[p] = 0.15
            }
            solidify[p] = dilate2[p]
        }

        LASttnLog.breadcrumb(
            "半透明抠除参数 填充a\(scalar.alphaFill) "
            + "W\(scalar.wFill) 描边a\(scalar.alphaStroke) "
            + "W\(scalar.wStroke) 字形占比\(maskFraction)")
        return AlphaPlan(
            cropX: cropX, cropY: cropY, cropW: cropW,
            cropH: cropH, stride: stride, mapW: mapW,
            mapH: mapH, alpha: alpha, wGray: wGray,
            weight: weight, solidify: solidify,
            nearest: finalNearest, grainSigma: grainSigma)
    }

    /// Render one sample frame's crop to mapW x mapH RGBA.
    private func renderCrop(
        cgImage: CGImage, cropX: Int, cropY: Int,
        cropW: Int, cropH: Int, frameH: Int,
        mapW: Int, mapH: Int
    ) -> [UInt8] {
        let image = CIImage(cgImage: cgImage)
        // CIImage origin is bottom-left; selections are top-left.
        let cropRect = CGRect(
            x: cropX, y: frameH - cropY - cropH,
            width: cropW, height: cropH)
        let cropped = image.cropped(to: cropRect)
        let scaled = cropped.transformed(by: CGAffineTransform(
            scaleX: CGFloat(mapW) / CGFloat(cropW),
            y: CGFloat(mapH) / CGFloat(cropH)))
        let moved = scaled.transformed(by: CGAffineTransform(
            translationX: -scaled.extent.origin.x,
            y: -scaled.extent.origin.y))
        var rgba = [UInt8](repeating: 0, count: mapW * mapH * 4)
        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            ciContext.render(
                moved, toBitmap: base, rowBytes: mapW * 4,
                bounds: CGRect(x: 0, y: 0, width: mapW,
                               height: mapH),
                format: .RGBA8, colorSpace: srgb)
        }
        return rgba
    }
}

// MARK: - Mask / distance helpers

@available(iOS 17.0, *)
extension LASttnProcessor {

    static func dilate(
        _ mask: [Bool], width: Int, height: Int, radius: Int
    ) -> [Bool] {
        var current = mask
        for _ in 0..<radius {
            var next = current
            for y in 0..<height {
                for x in 0..<width where current[y * width + x] {
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let nx = x + dx
                            let ny = y + dy
                            if nx >= 0, nx < width,
                               ny >= 0, ny < height {
                                next[ny * width + nx] = true
                            }
                        }
                    }
                }
            }
            current = next
        }
        return current
    }

    static func erode(
        _ mask: [Bool], width: Int, height: Int, radius: Int
    ) -> [Bool] {
        var current = mask
        for _ in 0..<radius {
            var next = [Bool](
                repeating: false, count: width * height)
            for y in 0..<height {
                for x in 0..<width where current[y * width + x] {
                    var all = true
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let nx = x + dx
                            let ny = y + dy
                            if nx < 0 || nx >= width
                                || ny < 0 || ny >= height
                                || !current[ny * width + nx] {
                                all = false
                            }
                        }
                    }
                    next[y * width + x] = all
                }
            }
            current = next
        }
        return current
    }

    /// Opening + closing, fill small holes (letter counters),
    /// drop small specks. Mirrors the offline clean_mask.
    static func cleanMask(
        _ input: [Bool], width: Int, height: Int
    ) -> [Bool] {
        var mask = dilate(
            erode(input, width: width, height: height, radius: 1),
            width: width, height: height, radius: 1)
        mask = erode(
            dilate(mask, width: width, height: height, radius: 1),
            width: width, height: height, radius: 1)
        // Fill holes smaller than 160 map pixels that do not
        // touch the border.
        let holes = labelComponents(
            mask.map { !$0 }, width: width, height: height)
        for component in holes {
            let touchesBorder = component.contains { p in
                let x = p % width
                let y = p / width
                return x == 0 || y == 0
                    || x == width - 1 || y == height - 1
            }
            if !touchesBorder, component.count < 160 {
                for p in component { mask[p] = true }
            }
        }
        // Drop components smaller than 24 map pixels.
        let parts = labelComponents(
            mask, width: width, height: height)
        for component in parts where component.count < 24 {
            for p in component { mask[p] = false }
        }
        return mask
    }

    /// Grow the glyph mask into low-contrast fringe pixels near
    /// known strokes (weak high-pass or fitted alpha), close
    /// 1px gaps, fill enclosed holes up to 400px, and keep only
    /// components touching the original glyph. Mirrors the
    /// offline F-arm completion.
    static func completeMask(
        _ mask: [Bool], hp: [Float], alpha: [Float],
        innerX0: Int, innerY0: Int, innerX1: Int, innerY1: Int,
        width: Int, height: Int
    ) -> [Bool] {
        let near = dilate(mask, width: width, height: height,
                          radius: 2)
        var cand = [Bool](repeating: false, count: width * height)
        for y in innerY0..<innerY1 {
            for x in innerX0..<innerX1 {
                let p = y * width + x
                if near[p] && (hp[p] > 8 || alpha[p] > 0.05) {
                    cand[p] = true
                }
            }
        }
        cand = erode(
            dilate(cand, width: width, height: height, radius: 1),
            width: width, height: height, radius: 1)
        for p in cand.indices where mask[p] { cand[p] = true }
        cand = fillHoles(cand, width: width, height: height,
                         maxHole: 400)
        var keep = [Bool](repeating: false, count: width * height)
        for component in labelComponents(
            cand, width: width, height: height)
        where component.count >= 24
            && component.contains(where: { near[$0] }) {
            for p in component { keep[p] = true }
        }
        keep = fillHoles(keep, width: width, height: height,
                         maxHole: 400)
        for y in 0..<height {
            for x in 0..<width
            where x < innerX0 || x >= innerX1
                || y < innerY0 || y >= innerY1 {
                keep[y * width + x] = false
            }
        }
        return keep
    }

    static func fillHoles(
        _ mask: [Bool], width: Int, height: Int, maxHole: Int
    ) -> [Bool] {
        var out = mask
        let inverted = mask.map { !$0 }
        for component in labelComponents(
            inverted, width: width, height: height) {
            let touchesBorder = component.contains { p in
                let x = p % width
                let y = p / width
                return x == 0 || y == 0
                    || x == width - 1 || y == height - 1
            }
            if !touchesBorder && component.count < maxHole {
                for p in component { out[p] = true }
            }
        }
        return out
    }

    static func labelComponents(
        _ mask: [Bool], width: Int, height: Int
    ) -> [[Int]] {
        var seen = [Bool](repeating: false, count: width * height)
        var components: [[Int]] = []
        for start in 0..<(width * height)
        where mask[start] && !seen[start] {
            var component: [Int] = []
            var queue = [start]
            seen[start] = true
            var head = 0
            while head < queue.count {
                let p = queue[head]
                head += 1
                component.append(p)
                let x = p % width
                let y = p / width
                let neighbours = [
                    x > 0 ? p - 1 : -1,
                    x < width - 1 ? p + 1 : -1,
                    y > 0 ? p - width : -1,
                    y < height - 1 ? p + width : -1,
                ]
                for n in neighbours
                where n >= 0 && mask[n] && !seen[n] {
                    seen[n] = true
                    queue.append(n)
                }
            }
            components.append(component)
        }
        return components
    }

    /// BFS distance from outside: edge pixels = 1, deeper
    /// larger, outside = 0.
    static func distanceInside(
        _ mask: [Bool], width: Int, height: Int
    ) -> [Int] {
        var dist = [Int](repeating: 0, count: width * height)
        var queue: [Int] = []
        for p in 0..<(width * height) where !mask[p] {
            queue.append(p)
        }
        var head = 0
        while head < queue.count {
            let p = queue[head]
            head += 1
            let x = p % width
            let y = p / width
            let neighbours = [
                x > 0 ? p - 1 : -1,
                x < width - 1 ? p + 1 : -1,
                y > 0 ? p - width : -1,
                y < height - 1 ? p + width : -1,
            ]
            for n in neighbours
            where n >= 0 && mask[n] && dist[n] == 0 {
                dist[n] = dist[p] + 1
                queue.append(n)
            }
        }
        return dist
    }

    /// Nearest outside-mask pixel index for every pixel (BFS
    /// from outside into the mask).
    static func nearestOutside(
        _ mask: [Bool], width: Int, height: Int
    ) -> [Int32] {
        var nearest = [Int32](
            repeating: 0, count: width * height)
        var seen = [Bool](repeating: false, count: width * height)
        var queue: [Int] = []
        for p in 0..<(width * height) where !mask[p] {
            nearest[p] = Int32(p)
            seen[p] = true
            queue.append(p)
        }
        if queue.isEmpty {
            return nearest
        }
        var head = 0
        while head < queue.count {
            let p = queue[head]
            head += 1
            let x = p % width
            let y = p / width
            let neighbours = [
                x > 0 ? p - 1 : -1,
                x < width - 1 ? p + 1 : -1,
                y > 0 ? p - width : -1,
                y < height - 1 ? p + width : -1,
            ]
            for n in neighbours where n >= 0 && !seen[n] {
                seen[n] = true
                nearest[n] = nearest[p]
                queue.append(n)
            }
        }
        return nearest
    }

    static func boxBlurScalar(
        _ input: [Float], width: Int, height: Int, radius: Int
    ) -> [Float] {
        var tmp = [Float](repeating: 0, count: width * height)
        var out = [Float](repeating: 0, count: width * height)
        let window = Float(radius * 2 + 1)
        for y in 0..<height {
            var sum: Float = 0
            for x in -radius...radius {
                sum += input[y * width
                    + min(width - 1, max(0, x))]
            }
            for x in 0..<width {
                tmp[y * width + x] = sum / window
                let leave = input[y * width
                    + min(width - 1, max(0, x - radius))]
                let enter = input[y * width
                    + min(width - 1, max(0, x + radius + 1))]
                sum += enter - leave
            }
        }
        for x in 0..<width {
            var sum: Float = 0
            for y in -radius...radius {
                sum += tmp[min(height - 1, max(0, y)) * width + x]
            }
            for y in 0..<height {
                out[y * width + x] = sum / window
                let leave = tmp[
                    min(height - 1, max(0, y - radius)) * width + x]
                let enter = tmp[
                    min(height - 1, max(0, y + radius + 1))
                        * width + x]
                sum += enter - leave
            }
        }
        return out
    }

    static func boxBlurRGB(
        _ input: [Float], width: Int, height: Int, radius: Int
    ) -> [Float] {
        var out = [Float](repeating: 0, count: width * height * 3)
        for c in 0..<3 {
            var channel = [Float](
                repeating: 0, count: width * height)
            for p in 0..<(width * height) {
                channel[p] = input[p * 3 + c]
            }
            let blurred = boxBlurScalar(
                channel, width: width, height: height,
                radius: radius)
            for p in 0..<(width * height) {
                out[p * 3 + c] = blurred[p]
            }
        }
        return out
    }
}

// MARK: - Dual-colour fitting

@available(iOS 17.0, *)
extension LASttnProcessor {

    struct ScalarFit {
        var alphaFill: Float
        var alphaStroke: Float
        var wFill: Float
        var wStroke: Float
    }

    /// Alternating least squares for
    ///   O - B = af*ff*(Wf - B) + as*fs*(Ws - B)
    /// with B proxied by the nearest outside-mask colour,
    /// robust + distance weights. Grey colours (watermark
    /// fill/outline are neutral; colour fringes in earlier
    /// per-channel fits came from freeing the channels).
    static func fitScalar(
        frames: [Float], sampleCount: Int, pixels: Int,
        selected: [Int], nearest: [Int32],
        fFill: [Float], fStroke: [Float], distIn: [Int]
    ) -> ScalarFit {
        // Cap work: at most ~16k pixels x 9 samples.
        let pixelStep = max(1, selected.count / 16_000)
        var sel: [Int] = []
        var i = 0
        while i < selected.count {
            sel.append(selected[i])
            i += pixelStep
        }
        let sampleStep = max(1, sampleCount / 16)
        var sampleIdx: [Int] = []
        var s = 0
        while s < sampleCount {
            sampleIdx.append(s)
            s += sampleStep
        }

        var alphaFill: Float = 0.35
        var alphaStroke: Float = 0.3
        var wFill: Float = 210
        var wStroke: Float = 30
        var weights = [Float](repeating: 1, count: sel.count)
        for (j, p) in sel.enumerated() {
            weights[j] = 1.0 / (1.0 + Float(abs(distIn[p])) * 0.7)
        }
        let baseWeights = weights

        for _ in 0..<24 {
            // Solve alphas given colours.
            var a11: Double = 0
            var a12: Double = 0
            var a22: Double = 0
            var b1: Double = 0
            var b2: Double = 0
            for (j, p) in sel.enumerated() {
                let ff = Double(fFill[p])
                let fs = Double(fStroke[p])
                if ff + fs < 0.03 { continue }
                let w = Double(weights[j])
                let near = Int(nearest[p])
                for sample in sampleIdx {
                    for c in 0..<3 {
                        let bg = Double(
                            frames[(sample * pixels + near) * 3 + c])
                        let d = Double(
                            frames[(sample * pixels + p) * 3 + c])
                            - bg
                        let x1 = ff * (Double(wFill) - bg)
                        let x2 = fs * (Double(wStroke) - bg)
                        a11 += w * x1 * x1
                        a12 += w * x1 * x2
                        a22 += w * x2 * x2
                        b1 += w * x1 * d
                        b2 += w * x2 * d
                    }
                }
            }
            let det = (a11 + 0.001) * (a22 + 0.001) - a12 * a12
            if abs(det) > 1e-9 {
                let af = ((a22 + 0.001) * b1 - a12 * b2) / det
                let aStroke = ((a11 + 0.001) * b2 - a12 * b1) / det
                alphaFill = Float(min(0.9, max(0, af)))
                alphaStroke = Float(min(0.9, max(0, aStroke)))
            }
            // Solve colours given alphas.
            a11 = 0; a12 = 0; a22 = 0; b1 = 0; b2 = 0
            for (j, p) in sel.enumerated() {
                let ff = Double(fFill[p])
                let fs = Double(fStroke[p])
                if ff + fs < 0.03 { continue }
                let w = Double(weights[j])
                let near = Int(nearest[p])
                let x1 = Double(alphaFill) * ff
                let x2 = Double(alphaStroke) * fs
                for sample in sampleIdx {
                    for c in 0..<3 {
                        let bg = Double(
                            frames[(sample * pixels + near) * 3 + c])
                        let d = Double(
                            frames[(sample * pixels + p) * 3 + c])
                            - bg
                        let y = d + x1 * bg + x2 * bg
                        a11 += w * x1 * x1
                        a12 += w * x1 * x2
                        a22 += w * x2 * x2
                        b1 += w * x1 * y
                        b2 += w * x2 * y
                    }
                }
            }
            let det2 = (a11 + 0.001) * (a22 + 0.001) - a12 * a12
            if abs(det2) > 1e-9 {
                let wf = ((a22 + 0.001) * b1 - a12 * b2) / det2
                let ws = ((a11 + 0.001) * b2 - a12 * b1) / det2
                wFill = Float(min(255, max(80, wf)))
                wStroke = Float(min(190, max(0, ws)))
            }
            // Robust weights from per-pixel residual.
            var residuals = [Float](repeating: 0, count: sel.count)
            for (j, p) in sel.enumerated() {
                let ff = Double(fFill[p])
                let fs = Double(fStroke[p])
                let near = Int(nearest[p])
                var sum: Double = 0
                var count = 0
                for sample in sampleIdx {
                    for c in 0..<3 {
                        let bg = Double(
                            frames[(sample * pixels + near) * 3 + c])
                        let d = Double(
                            frames[(sample * pixels + p) * 3 + c])
                            - bg
                        let pred = Double(alphaFill) * ff
                            * (Double(wFill) - bg)
                            + Double(alphaStroke) * fs
                            * (Double(wStroke) - bg)
                        sum += (d - pred) * (d - pred)
                        count += 1
                    }
                }
                residuals[j] = Float(
                    (sum / Double(max(1, count))).squareRoot())
            }
            let sorted = residuals.sorted()
            let medianRes = sorted.isEmpty
                ? 1 : max(1, sorted[sorted.count / 2])
            for j in sel.indices {
                let ratio = residuals[j] / (2.0 * medianRes)
                weights[j] = baseWeights[j] / (1.0 + ratio * ratio)
            }
        }
        return ScalarFit(
            alphaFill: alphaFill, alphaStroke: alphaStroke,
            wFill: wFill, wStroke: wStroke)
    }

    /// Per-pixel EM: each pixel picks fill vs outline colour
    /// by residual, alpha by projection onto (W - B) with
    /// shrinkage so weak-signal pixels stay near untouched
    /// instead of being hard-dropped.
    static func refinePerPixel(
        frames: [Float], sampleCount: Int, pixels: Int,
        mask: [Bool], nearest: [Int32],
        wFillInit: Float, wStrokeInit: Float
    ) -> (alpha: [Float], wGray: [Float]) {
        var comps: [Float] = [wFillInit, wStrokeInit]
        var alpha = [Float](repeating: 0, count: pixels)
        var wGray = [Float](repeating: 0, count: pixels)
        let sampleStep = max(1, sampleCount / 16)
        var sampleIdx: [Int] = []
        var s = 0
        while s < sampleCount {
            sampleIdx.append(s)
            s += sampleStep
        }

        for _ in 0..<6 {
            var aComp = [[Float]](
                repeating: [Float](repeating: 0, count: pixels),
                count: 2)
            var resComp = [[Float]](
                repeating: [Float](repeating: 0, count: pixels),
                count: 2)
            for k in 0..<2 {
                for p in 0..<pixels where mask[p] {
                    let near = Int(nearest[p])
                    var num: Double = 0
                    var den: Double = 0
                    for sample in sampleIdx {
                        for c in 0..<3 {
                            let bg = Double(frames[
                                (sample * pixels + near) * 3 + c])
                            let d = Double(frames[
                                (sample * pixels + p) * 3 + c]) - bg
                            let diff = Double(comps[k]) - bg
                            num += d * diff
                            den += diff * diff
                        }
                    }
                    let a = min(0.8, max(0, num / (den + 6000)))
                    aComp[k][p] = Float(a)
                    var res: Double = 0
                    for sample in sampleIdx {
                        for c in 0..<3 {
                            let bg = Double(frames[
                                (sample * pixels + near) * 3 + c])
                            let d = Double(frames[
                                (sample * pixels + p) * 3 + c]) - bg
                            let pred = a * (Double(comps[k]) - bg)
                            res += (d - pred) * (d - pred)
                        }
                    }
                    resComp[k][p] = Float(res)
                }
            }
            // Soft assignment by residual.
            var maskedResiduals: [Float] = []
            maskedResiduals.reserveCapacity(pixels / 3)
            for p in 0..<pixels where mask[p] {
                maskedResiduals.append(
                    min(resComp[0][p], resComp[1][p]))
            }
            maskedResiduals.sort()
            let medianRes = maskedResiduals.isEmpty
                ? 1
                : max(1, maskedResiduals[maskedResiduals.count / 2])
            let scale = medianRes * 0.3 + 1
            var wgt = [[Float]](
                repeating: [Float](repeating: 0, count: pixels),
                count: 2)
            for p in 0..<pixels where mask[p] {
                let e0 = exp(-Double(resComp[0][p]) / Double(scale))
                let e1 = exp(-Double(resComp[1][p]) / Double(scale))
                let total = max(1e-12, e0 + e1)
                wgt[0][p] = Float(e0 / total)
                wgt[1][p] = Float(e1 / total)
                alpha[p] = wgt[0][p] * aComp[0][p]
                    + wgt[1][p] * aComp[1][p]
                wGray[p] = wgt[0][p] * comps[0]
                    + wgt[1][p] * comps[1]
            }
            // Update component colours (robust, quality-gated).
            var newComps = comps
            for k in 0..<2 {
                var num: Double = 0
                var den: Double = 0
                let resMedian = max(1, medianRes)
                for p in 0..<pixels where mask[p] {
                    let ak = aComp[k][p]
                    guard ak > 0.05, ak < 0.8 else { continue }
                    let quality = 1.0 / (1.0
                        + Double(resComp[k][p]) / Double(resMedian))
                    let wk = Double(wgt[k][p]) * quality
                    let near = Int(nearest[p])
                    for sample in sampleIdx {
                        for c in 0..<3 {
                            let bg = Double(frames[
                                (sample * pixels + near) * 3 + c])
                            let d = Double(frames[
                                (sample * pixels + p) * 3 + c]) - bg
                            num += wk * Double(ak)
                                * (d + Double(ak) * bg)
                        }
                    }
                    den += wk * Double(ak) * Double(ak)
                        * Double(sampleIdx.count) * 3
                }
                if den > 1e-6 {
                    newComps[k] = Float(num / den)
                }
            }
            comps[0] = min(240, max(120, newComps[0]))
            comps[1] = min(90, max(0, newComps[1]))
        }
        return (alpha, wGray)
    }
}

// MARK: - Frame application

@available(iOS 17.0, *)
extension LASttnProcessor {

    /// Unblend every plan's crop in a BGRA frame; optionally
    /// solidify the glyph mask afterwards (pass 1 input).
    static func applyAlpha(
        pixelBuffer: CVPixelBuffer, plans: [AlphaPlan],
        solidify: Bool, frameSeed: Int = 0
    ) {
        guard !plans.isEmpty else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let frameW = CVPixelBufferGetWidth(pixelBuffer)
        let frameH = CVPixelBufferGetHeight(pixelBuffer)
        let dst = base.assumingMemoryBound(to: UInt8.self)

        for plan in plans {
            let x0 = max(0, plan.cropX)
            let y0 = max(0, plan.cropY)
            let x1 = min(frameW, plan.cropX + plan.cropW)
            let y1 = min(frameH, plan.cropY + plan.cropH)
            guard x1 > x0, y1 > y0 else { continue }
            // Unblend.
            for y in y0..<y1 {
                let my = min(plan.mapH - 1,
                             max(0, (y - plan.cropY) / plan.stride))
                let rowBase = y * rowBytes
                for x in x0..<x1 {
                    let mx = min(plan.mapW - 1,
                                 max(0, (x - plan.cropX)
                                     / plan.stride))
                    let p = my * plan.mapW + mx
                    let a = plan.alpha[p]
                    if a <= 0 { continue }
                    let inv = 1.0 / (1.0 - a)
                    let w = plan.wGray[p]
                    let di = rowBase + x * 4
                    for c in 0..<3 {
                        let v = (Float(dst[di + c]) - a * w) * inv
                        dst[di + c] = UInt8(
                            min(255, max(0, v.rounded())))
                    }
                }
            }
            if !solidify { continue }
            Self.diffusionSolidify(
                dst: dst, rowBytes: rowBytes,
                frameW: frameW, frameH: frameH,
                plan: plan, x0: x0, y0: y0, x1: x1, y1: y1,
                frameSeed: frameSeed)
        }
    }

    /// Solidify the glyph mask with a harmonic diffusion fill
    /// (Laplace/Jacobi from the unblended boundary colours) plus
    /// matched luminance grain. Replaces v1.19's nearest-colour
    /// fill, whose flat Voronoi patches STTN copied back as
    /// glyph-shaped colour patches on skin.
    static func diffusionSolidify(
        dst: UnsafeMutablePointer<UInt8>, rowBytes: Int,
        frameW: Int, frameH: Int, plan: AlphaPlan,
        x0: Int, y0: Int, x1: Int, y1: Int, frameSeed: Int
    ) {
        let w = x1 - x0
        let h = y1 - y0
        guard w > 2, h > 2 else { return }
        var mask = [Bool](repeating: false, count: w * h)
        var buf = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            let fy = y0 + y
            let my = min(plan.mapH - 1,
                         max(0, (fy - plan.cropY) / plan.stride))
            for x in 0..<w {
                let fx = x0 + x
                let mx = min(plan.mapW - 1,
                             max(0, (fx - plan.cropX) / plan.stride))
                let p = my * plan.mapW + mx
                mask[y * w + x] = plan.solidify[p]
                let di = fy * rowBytes + fx * 4
                let bi = (y * w + x) * 3
                if plan.solidify[p] {
                    // Initialise from nearest outside colour so
                    // Jacobi converges in fewer iterations.
                    let near = Int(plan.nearest[p])
                    let nx = min(frameW - 1, max(0,
                        plan.cropX + (near % plan.mapW)
                            * plan.stride + plan.stride / 2))
                    let ny = min(frameH - 1, max(0,
                        plan.cropY + (near / plan.mapW)
                            * plan.stride + plan.stride / 2))
                    let si = ny * rowBytes + nx * 4
                    buf[bi] = Float(dst[si])
                    buf[bi + 1] = Float(dst[si + 1])
                    buf[bi + 2] = Float(dst[si + 2])
                } else {
                    buf[bi] = Float(dst[di])
                    buf[bi + 1] = Float(dst[di + 1])
                    buf[bi + 2] = Float(dst[di + 2])
                }
            }
        }
        // Jacobi iterations: glyph strokes are ~10px wide at
        // phone resolutions; 160 iterations diffuses boundary
        // colour across them (offline exact Laplace solve).
        var prev = buf
        for _ in 0..<160 {
            prev = buf
            for y in 0..<h {
                let yu = max(0, y - 1) * w
                let yd = min(h - 1, y + 1) * w
                let yc = y * w
                for x in 0..<w where mask[yc + x] {
                    let xl = max(0, x - 1)
                    let xr = min(w - 1, x + 1)
                    let bi = (yc + x) * 3
                    for c in 0..<3 {
                        buf[bi + c] = 0.25 * (
                            prev[(yu + x) * 3 + c]
                            + prev[(yd + x) * 3 + c]
                            + prev[(yc + xl) * 3 + c]
                            + prev[(yc + xr) * 3 + c])
                    }
                }
            }
        }
        // Write back with per-frame luminance grain.
        for y in 0..<h {
            let fy = y0 + y
            for x in 0..<w where mask[y * w + x] {
                let fx = x0 + x
                var hash = UInt32(truncatingIfNeeded: fx)
                    &* 374_761_393
                    &+ UInt32(truncatingIfNeeded: fy)
                    &* 668_265_263
                    &+ UInt32(truncatingIfNeeded: frameSeed)
                    &* 2_246_822_519
                var uniformSum: Float = 0
                for _ in 0..<3 {
                    hash ^= hash << 13
                    hash ^= hash >> 17
                    hash ^= hash << 5
                    uniformSum += Float(hash >> 8) / 16_777_216.0
                }
                let grain = (uniformSum - 1.5) * 2 * plan.grainSigma
                let di = fy * rowBytes + fx * 4
                let bi = (y * w + x) * 3
                for c in 0..<3 {
                    dst[di + c] = UInt8(min(255, max(0,
                        (buf[bi + c] + grain).rounded())))
                }
            }
        }
    }

    /// Blend one RGBA patch into a BGRA frame with glyph-mask
    /// weights from the plan belonging to this region.
    static func blendAlphaPatch(
        pixelBuffer: CVPixelBuffer, patch: [UInt8],
        patchRect: CGRect, plan: AlphaPlan
    ) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let frameW = CVPixelBufferGetWidth(pixelBuffer)
        let frameH = CVPixelBufferGetHeight(pixelBuffer)
        let dst = base.assumingMemoryBound(to: UInt8.self)
        let pw = Int(patchRect.width)
        let ph = Int(patchRect.height)
        let px0 = Int(patchRect.minX)
        let py0 = Int(patchRect.minY)
        guard pw > 0, ph > 0, patch.count >= pw * ph * 4
        else { return }
        for row in 0..<ph {
            let y = py0 + row
            if y < 0 || y >= frameH { continue }
            let my = (y - plan.cropY) / plan.stride
            if my < 0 || my >= plan.mapH { continue }
            for col in 0..<pw {
                let x = px0 + col
                if x < 0 || x >= frameW { continue }
                let mx = (x - plan.cropX) / plan.stride
                if mx < 0 || mx >= plan.mapW { continue }
                let w = plan.weight[my * plan.mapW + mx]
                if w <= 0 { continue }
                let si = (row * pw + col) * 4
                let di = y * rowBytes + x * 4
                // Patch is RGBA, frame is BGRA.
                let keep = 1.0 - w
                dst[di] = UInt8(min(255, max(0,
                    (Float(dst[di]) * keep
                        + Float(patch[si + 2]) * w).rounded())))
                dst[di + 1] = UInt8(min(255, max(0,
                    (Float(dst[di + 1]) * keep
                        + Float(patch[si + 1]) * w).rounded())))
                dst[di + 2] = UInt8(min(255, max(0,
                    (Float(dst[di + 2]) * keep
                        + Float(patch[si]) * w).rounded())))
            }
        }
    }
}

// MARK: - Pass 2 alpha composite (called from encodePass)

@available(iOS 17.0, *)
extension LASttnProcessor {

    /// Glyph-weighted composite for the alpha engine: unblend
    /// the original frame, then blend each strip's STTN patch
    /// back only inside the glyph-mask weight feather, so
    /// detail around the strokes stays original. Mirrors
    /// QuZimu v1.20 alphaEncodePass composite; writer/audio/
    /// progress stay LocalAlbum encodePass's.
    func alphaComposite(
        pixelBuffer: CVPixelBuffer, units: [StripUnit],
        patchHandle: FileHandle, patchBytesPerFrame: Int,
        frameIndex: Int
    ) {
        Self.applyAlpha(
            pixelBuffer: pixelBuffer,
            plans: alphaPlans, solidify: false)
        guard patchBytesPerFrame > 0 else { return }
        do {
            try patchHandle.seek(
                toOffset: UInt64(frameIndex * patchBytesPerFrame))
            guard let data = try patchHandle.read(
                upToCount: patchBytesPerFrame),
                data.count == patchBytesPerFrame else { return }
            let src = [UInt8](data)
            var offset = 0
            for unit in units {
                let rect = unit.patchRect
                let bytes = Int(rect.width)
                    * Int(rect.height) * 4
                if offset + bytes <= src.count,
                   unit.geoIndex < alphaPlans.count {
                    let patch = Array(
                        src[offset..<(offset + bytes)])
                    Self.blendAlphaPatch(
                        pixelBuffer: pixelBuffer,
                        patch: patch, patchRect: rect,
                        plan: alphaPlans[unit.geoIndex])
                }
                offset += bytes
            }
        } catch {
            // Patch read failure leaves the unblended frame.
        }
    }
}

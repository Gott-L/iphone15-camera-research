import CoreImage
import Foundation
import Vision

struct NativeExposureFrame: Sendable {
    let bias: Float
    let iso: Double
    let duration: Double
    let data: Data

    var relativeExposure: Double { iso * duration }
    var summary: [String: Any] { ["ev": bias, "iso": iso, "seconds": duration, "bytes": data.count] }
}

enum NativeHDRFusion {
    struct Result {
        let sdr: CIImage
        let hdr: CIImage
        let headroom: Float
        let shortScale: Float
        let longScale: Float
        let shortInlierRatio: Float
        let longInlierRatio: Float
        let shortContribution: Float
        let longContribution: Float
        let rejectedLongChromaFraction: Float
        let mergedHighlight: Float
        let highlightRendition: String
    }

    enum Failure: LocalizedError {
        case incomplete, mismatched, motion, insufficientContribution, insufficientRange, gainMapEncoding, kernel

        var errorDescription: String? {
            switch self {
            case .incomplete: return "未取得完整的三档曝光。"
            case .mismatched: return "三档曝光的尺寸或曝光量不一致。"
            case .motion: return "三档曝光的相同区域过少。"
            case .insufficientContribution: return "短曝光或长曝光没有提供可用的融合细节。"
            case .insufficientRange: return "此场景没有足够的高光可生成 HDR 增益图。"
            case .gainMapEncoding: return "融合图像的 HDR 增益图未通过写入校验。"
            case .kernel: return "无法渲染曝光融合。"
            }
        }
    }

    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let mergeKernel = CIColorKernel(source: """
        float luma(vec3 rgb) { return dot(rgb, vec3(0.2126, 0.7152, 0.0722)); }
        float peak(vec3 rgb) { return max(rgb.r, max(rgb.g, rgb.b)); }
        float chromaDelta(vec3 difference) {
            return peak(abs(difference - vec3(luma(difference))));
        }
        kernel vec4 merge(__sample s, __sample m, __sample l, float shortScale, float longScale,
                          float useShort, float useLong, float useLongChroma) {
            vec3 mid = max(m.rgb, vec3(0.0));
            vec3 shortRGB = max(s.rgb, vec3(0.0)) * shortScale;
            vec3 longRGB = max(l.rgb, vec3(0.0)) * longScale;
            float centerPeak = peak(mid);
            float y = luma(mid);
            // Compare against the range the middle exposure could have recorded.
            vec3 shortError = abs(min(shortRGB, vec3(1.0)) - mid);
            float shortAgreement = 1.0 - smoothstep(0.09, 0.24, peak(shortError));
            vec3 longDifference = longRGB - mid;
            float longAgreement = 1.0 - smoothstep(0.025, 0.11, abs(luma(longDifference)));
            // A moving edge can keep its luminance while changing color. Retain the reference
            // frame there, while continuing to use the longer exposure on stable dark pixels.
            longAgreement *= 1.0 - useLongChroma * smoothstep(0.018, 0.058, chromaDelta(longDifference));
            float bright = useShort * smoothstep(0.46, 0.94, centerPeak) * shortAgreement;
            float dark = useLong * 0.75 * (1.0 - smoothstep(0.035, 0.24, y)) * longAgreement;
            dark *= 1.0 - smoothstep(0.72, 0.98, max(l.r, max(l.g, l.b)));
            return vec4(mix(mix(mid, longRGB, dark), shortRGB, bright), 1.0);
        }
        """)
    private static let shoulderKernel = CIColorKernel(source: """
        float peak(vec3 rgb) { return max(rgb.r, max(rgb.g, rgb.b)); }
        kernel vec4 shoulder(__sample src, __sample reference) {
            float fusedPeak = peak(src.rgb);
            float centerPeak = clamp(peak(reference.rgb), 0.0, 1.0);
            // Keep the 0 EV footprint in the SDR layer. Carry the full recovered
            // intensity in HDR, and retain a monotonic shoulder for SDR texture.
            float lift = max(0.0, fusedPeak - centerPeak);
            float anchor = smoothstep(0.42, 0.85, fusedPeak);
            float peakForSDR = fusedPeak - anchor * 0.78 * lift;
            float excess = max(0.0, peakForSDR - 0.78);
            float sdrPeak = min(peakForSDR, 0.78) + 0.18 * excess / (0.18 + excess);
            return vec4(src.rgb * (sdrPeak / max(fusedPeak, 0.0001)), src.a);
        }
        """)
    private static let shadowKernel = CIKernel(source: """
        float luma(vec3 rgb) { return dot(rgb, vec3(0.2126, 0.7152, 0.0722)); }
        float edgeWeight(vec3 delta) {
            float y = luma(delta);
            vec3 chroma = abs(delta - vec3(y));
            float c = max(chroma.r, max(chroma.g, chroma.b));
            return (1.0 - smoothstep(0.013, 0.050, abs(y))) *
                   (1.0 - smoothstep(0.018, 0.070, c));
        }
        vec4 neighbor(vec3 rgb, vec3 center, float spatialWeight) {
            float weight = spatialWeight * edgeWeight(rgb - center);
            return vec4(rgb * weight, weight);
        }
        kernel vec4 cleanShadows(sampler src, float radius) {
            vec2 p = destCoord();
            vec4 center = sample(src, samplerTransform(src, p));
            float peak = max(center.r, max(center.g, center.b));
            float shadow = max(luma(center.rgb), 0.55 * peak);
            float strength = 0.95 * (1.0 - smoothstep(0.09, 0.31, shadow)) *
                             (1.0 - smoothstep(0.27, 0.48, peak));
            if (strength <= 0.0) { return center; }
            vec3 e = sample(src, samplerTransform(src, p + radius * vec2(1.0, 0.0))).rgb;
            vec3 w = sample(src, samplerTransform(src, p + radius * vec2(-1.0, 0.0))).rgb;
            vec3 n = sample(src, samplerTransform(src, p + radius * vec2(0.0, 1.0))).rgb;
            vec3 s = sample(src, samplerTransform(src, p + radius * vec2(0.0, -1.0))).rgb;
            vec3 ne = sample(src, samplerTransform(src, p + radius * vec2(1.0, 1.0))).rgb;
            vec3 nw = sample(src, samplerTransform(src, p + radius * vec2(-1.0, 1.0))).rgb;
            vec3 se = sample(src, samplerTransform(src, p + radius * vec2(1.0, -1.0))).rgb;
            vec3 sw = sample(src, samplerTransform(src, p + radius * vec2(-1.0, -1.0))).rgb;
            // Average across three rows/columns before estimating the edge normal.
            // Flat areas keep the full filter and coherent edges prefer neighbors along the edge.
            vec2 gradient = vec2(luma(ne + se - nw - sw + 2.0 * (e - w)),
                                 luma(ne + nw - se - sw + 2.0 * (n - s))) * 0.125;
            float magnitude = length(gradient);
            vec2 normal = gradient / max(magnitude, 0.000001);
            float confidence = smoothstep(0.0025, 0.012, magnitude);
            float ew = 0.72 * (1.0 - confidence * normal.x * normal.x);
            float ns = 0.72 * (1.0 - confidence * normal.y * normal.y);
            float diagonal = normal.x + normal.y;
            float crossDiagonal = normal.x - normal.y;
            float nesw = 0.40 * (1.0 - 0.5 * confidence * diagonal * diagonal);
            float nwse = 0.40 * (1.0 - 0.5 * confidence * crossDiagonal * crossDiagonal);
            vec4 sum = vec4(center.rgb, 1.0);
            sum += neighbor(e, center.rgb, ew) + neighbor(w, center.rgb, ew);
            sum += neighbor(n, center.rgb, ns) + neighbor(s, center.rgb, ns);
            sum += neighbor(ne, center.rgb, nesw) + neighbor(sw, center.rgb, nesw);
            sum += neighbor(nw, center.rgb, nwse) + neighbor(se, center.rgb, nwse);
            return vec4(mix(center.rgb, sum.rgb / sum.a, strength), center.a);
        }
        """)

    static func renderSDR(_ fused: CIImage, reference: CIImage) -> CIImage? {
        shoulderKernel?.apply(extent: fused.extent, arguments: [fused, reference])
    }

    static func cleanShadows(_ image: CIImage) -> CIImage? {
        guard let local = shadowKernel?.apply(extent: image.extent,
                                              roiCallback: { _, rect in rect.insetBy(dx: -1, dy: -1) },
                                              arguments: [image.clampedToExtent(), 1.0]) else { return nil }
        return shadowKernel?.apply(extent: image.extent, roiCallback: { _, rect in rect.insetBy(dx: -2, dy: -2) },
                                   arguments: [local.clampedToExtent(), 2.0])
    }
    private static let inheritedGainKernel = CIColorKernel(source: """
        float peak(vec3 rgb) { return max(rgb.r, max(rgb.g, rgb.b)); }
        kernel vec4 inheritGain(__sample fused, __sample center, __sample expanded) {
            float boost = max(1.0, peak(expanded.rgb) / max(0.02, peak(center.rgb)));
            return vec4(fused.rgb * boost, fused.a);
        }
        """)
    private static let highlightKernel = CIColorKernel(source: """
        kernel vec4 renderHighlights(__sample src, float diffuseWhite) {
            float peak = max(src.r, max(src.g, src.b));
            // Midtones keep their exposure. Lift the upper interval using a common RGB multiplier.
            float boost = mix(1.0, 1.0 / diffuseWhite, smoothstep(0.66 * diffuseWhite, diffuseWhite, peak));
            return vec4(src.rgb * boost, src.a);
        }
        """)

    static func meteredHighlight(_ peaks: [Float], width: Int, height: Int) -> (high: Float, median: Float) {
        let distribution = peaks.sorted()
        let globalHigh = distribution[Int(Float(distribution.count - 1) * 0.999)]
        var localHigh: Float = 0
        // Keep small, spatially supported highlights such as distant lamps. An isolated
        // hot pixel cannot set the tone curve for the entire photograph.
        for y in 0..<(height - 1) {
            for x in 0..<(width - 1) {
                let i = y * width + x
                let supported = min(min(peaks[i], peaks[i + 1]), min(peaks[i + width], peaks[i + width + 1]))
                localHigh = max(localHigh, supported)
            }
        }
        return (max(globalHigh, localHigh), distribution[distribution.count / 2])
    }

    static func render(_ frames: [NativeExposureFrame]) throws -> Result {
        guard frames.count == 3, let short = frames.first(where: { $0.bias == -1 }),
              let middle = frames.first(where: { $0.bias == 0 }), let long = frames.first(where: { $0.bias == 1 }) else {
            throw Failure.incomplete
        }
        let ratios = (middle.relativeExposure / short.relativeExposure, middle.relativeExposure / long.relativeExposure)
        guard (1.12...4).contains(ratios.0), (0.22...0.9).contains(ratios.1),
              let s = CIImage(data: short.data, options: [.applyOrientationProperty: true]),
              let m = CIImage(data: middle.data, options: [.applyOrientationProperty: true]),
              let l = CIImage(data: long.data, options: [.applyOrientationProperty: true]) else { throw Failure.mismatched }
        let centerHDR: CIImage?
        if #available(iOS 18, *),
           let expanded = CIImage(data: middle.data, options: [.applyOrientationProperty: true, .expandToHDR: true]),
           expanded.contentHeadroom > 1.025, expanded.extent == m.extent {
            centerHDR = expanded
        } else {
            centerHDR = nil
        }
        return try merge(short: s, middle: m, long: l, shortScale: Float(ratios.0), longScale: Float(ratios.1),
                         centerHDR: centerHDR)
    }

    static func merge(short: CIImage, middle: CIImage, long: CIImage, shortScale: Float, longScale: Float,
                      centerHDR: CIImage? = nil) throws -> Result {
        let extent = middle.extent
        guard extent.width > 0, extent.height > 0, extent == short.extent, extent == long.extent else { throw Failure.mismatched }
        let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        let scale = min(1, 192 / max(extent.width, extent.height))
        let bounds = CGRect(x: 0, y: 0, width: max(1, floor(extent.width * scale)), height: max(1, floor(extent.height * scale)))
        func thumbnail(_ image: CIImage) -> CIImage {
            image.transformed(by: .init(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: .init(scaleX: scale, y: scale)).cropped(to: bounds)
        }
        func pixels(_ image: CIImage) -> [Float] {
            let width = Int(bounds.width), height = Int(bounds.height)
            var data = [Float](repeating: 0, count: width * height * 4)
            data.withUnsafeMutableBytes { buffer in
                if let base = buffer.baseAddress {
                    context.render(image, toBitmap: base, rowBytes: width * 4 * MemoryLayout<Float>.stride,
                                   bounds: bounds, format: .RGBAf, colorSpace: linear)
                }
            }
            return data
        }
        func luminance(_ values: [Float], _ i: Int) -> Float {
            0.2126 * values[i] + 0.7152 * values[i + 1] + 0.0722 * values[i + 2]
        }
        let mid = thumbnail(middle)
        let midPixels = pixels(mid)
        let reference = context.createCGImage(mid, from: bounds)
        func align(_ source: CIImage, estimate: Float) -> (image: CIImage, scale: Float, inliers: Float) {
            let downsampled = thumbnail(source)
            var offsets = [CGPoint.zero]
            if let reference, let candidate = context.createCGImage(downsampled, from: bounds) {
                let request = VNTranslationalImageRegistrationRequest(targetedCGImage: reference)
                if (try? VNImageRequestHandler(cgImage: candidate).perform([request])) != nil,
                   let offset = request.results?.first?.alignmentTransform,
                   abs(offset.tx) < bounds.width * 0.12, abs(offset.ty) < bounds.height * 0.12 {
                    offsets.append(CGPoint(x: offset.tx, y: offset.ty))
                    offsets.append(CGPoint(x: offset.tx, y: -offset.ty))
                }
            }
            var best = (offset: CGPoint.zero, scale: estimate, inliers: Float(-1), residual: Float.infinity)
            for offset in offsets {
                let values = pixels(downsampled.clampedToExtent().transformed(by: .init(translationX: offset.x, y: offset.y)))
                var logRatios: [Float] = []
                for i in stride(from: 0, to: values.count, by: 4) {
                    let a = luminance(midPixels, i), b = luminance(values, i)
                    if (0.045...0.65).contains(a), (0.025...0.70).contains(b) { logRatios.append(log(a / b)) }
                }
                guard logRatios.count >= max(15, values.count / 200) else { continue }
                logRatios.sort()
                let median = logRatios[logRatios.count / 2]
                let gain = min(estimate * 1.45, max(estimate / 1.45, exp(median)))
                let deviation = logRatios.map { abs($0 - log(gain)) }.sorted()
                let inliers = Float(deviation.filter { $0 < 0.28 }.count) / Float(deviation.count)
                let residual = deviation[deviation.count / 2]
                if residual < best.residual { best = (offset, gain, inliers, residual) }
            }
            let translated = source.clampedToExtent().transformed(by: .init(translationX: best.offset.x / scale, y: best.offset.y / scale))
            return (translated.cropped(to: extent), best.scale, best.inliers)
        }
        let alignedShort = align(short, estimate: shortScale)
        let alignedLong = align(long, estimate: longScale)
        guard alignedShort.inliers >= 0.47, alignedLong.inliers >= 0.47 else { throw Failure.motion }
        let inputs: [Any] = [alignedShort.image, middle, alignedLong.image, alignedShort.scale, alignedLong.scale]
        guard let merged = mergeKernel?.apply(extent: extent, arguments: inputs + [Float(1), Float(1), Float(1)]),
              let fused = cleanShadows(merged),
              let sdr = renderSDR(fused, reference: middle) else { throw Failure.kernel }

        let reduced: [Any] = [thumbnail(alignedShort.image), mid, thumbnail(alignedLong.image), alignedShort.scale, alignedLong.scale]
        guard let full = mergeKernel?.apply(extent: bounds, arguments: reduced + [Float(1), Float(1), Float(1)]),
              let withoutShort = mergeKernel?.apply(extent: bounds, arguments: reduced + [Float(0), Float(1), Float(1)]),
              let withoutLong = mergeKernel?.apply(extent: bounds, arguments: reduced + [Float(1), Float(0), Float(1)]),
              let withoutLongChroma = mergeKernel?.apply(extent: bounds, arguments: reduced + [Float(1), Float(1), Float(0)]) else {
            throw Failure.kernel
        }
        let fusedPixels = pixels(full)
        func changedFraction(_ image: CIImage) -> Float {
            let comparison = pixels(image)
            let minimumDelta: Float = 1 / 1024
            var changed = 0
            for i in stride(from: 0, to: fusedPixels.count, by: 4) {
                let red = abs(fusedPixels[i] - comparison[i])
                let green = abs(fusedPixels[i + 1] - comparison[i + 1])
                let blue = abs(fusedPixels[i + 2] - comparison[i + 2])
                if max(red, green, blue) > minimumDelta { changed += 1 }
            }
            return Float(changed) / Float(fusedPixels.count / 4)
        }
        let shortContribution = changedFraction(withoutShort)
        let longContribution = changedFraction(withoutLong)
        guard shortContribution >= 0.002, longContribution >= 0.002 else { throw Failure.insufficientContribution }
        let rejectedLongChromaFraction = changedFraction(withoutLongChroma)

        func meter(_ values: [Float]) -> (high: Float, median: Float) {
            let peaks = stride(from: 0, to: values.count, by: 4).map { i in
                max(values[i], values[i + 1], values[i + 2])
            }
            return meteredHighlight(peaks, width: Int(bounds.width), height: Int(bounds.height))
        }
        let measured = meter(fusedPixels)
        let mergedHighlight = measured.high
        var hdr = fused
        var headroom = mergedHighlight
        var rendition = "recovered-exposures"
        if let centerHDR, let inherited = inheritedGainKernel?.apply(extent: extent, arguments: [fused, middle, centerHDR]) {
            let inheritedHeadroom = meter(pixels(thumbnail(inherited))).high
            if inheritedHeadroom > headroom {
                hdr = inherited
                headroom = inheritedHeadroom
                rendition = "center-hdr-gain"
            }
        }
        if headroom <= 1.025 {
            // Processed brackets may compress an entire highlight shoulder into SDR. Leave the fused
            // SDR rendition in place and anchor the HDR rendition to the scene's diffuse white.
            let diffuseWhite = max(0.25, measured.median * 1.15, mergedHighlight * 0.74)
            guard mergedHighlight > diffuseWhite,
                  let expanded = highlightKernel?.apply(extent: extent, arguments: [fused, diffuseWhite]) else {
                throw Failure.insufficientRange
            }
            hdr = expanded
            headroom = meter(pixels(thumbnail(expanded))).high
            rendition = "adaptive-highlight-shoulder"
        }
        guard headroom > 1.025 else { throw Failure.insufficientRange }
        return Result(sdr: sdr, hdr: hdr, headroom: min(4, headroom), shortScale: alignedShort.scale,
                      longScale: alignedLong.scale, shortInlierRatio: alignedShort.inliers, longInlierRatio: alignedLong.inliers,
                      shortContribution: shortContribution, longContribution: longContribution,
                      rejectedLongChromaFraction: rejectedLongChromaFraction,
                      mergedHighlight: mergedHighlight, highlightRendition: rendition)
    }
}

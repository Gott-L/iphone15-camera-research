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
    }

    enum Failure: LocalizedError {
        case incomplete, mismatched, motion, insufficientRange, kernel

        var errorDescription: String? {
            switch self {
            case .incomplete: return "未取得完整的三档曝光。"
            case .mismatched: return "三档曝光的尺寸或曝光量不一致。"
            case .motion: return "三档曝光的相同区域过少。"
            case .insufficientRange: return "此场景没有足够的高光可生成 HDR 增益图。"
            case .kernel: return "无法渲染曝光融合。"
            }
        }
    }

    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let mergeKernel = CIColorKernel(source: """
        float luma(vec3 rgb) { return dot(rgb, vec3(0.2126, 0.7152, 0.0722)); }
        kernel vec4 merge(__sample s, __sample m, __sample l, float shortScale, float longScale) {
            vec3 mid = max(m.rgb, vec3(0.0));
            vec3 shortRGB = max(s.rgb, vec3(0.0)) * shortScale;
            vec3 longRGB = max(l.rgb, vec3(0.0)) * longScale;
            float peak = max(mid.r, max(mid.g, mid.b));
            float y = luma(mid);
            // Compare against the range the middle exposure could have recorded.
            vec3 shortError = abs(min(shortRGB, vec3(1.0)) - mid);
            float shortAgreement = 1.0 - smoothstep(0.09, 0.24, max(shortError.r, max(shortError.g, shortError.b)));
            float longAgreement = 1.0 - smoothstep(0.025, 0.11, abs(luma(longRGB) - y));
            float bright = smoothstep(0.66, 0.98, peak) * shortAgreement;
            float dark = 0.75 * (1.0 - smoothstep(0.035, 0.24, y)) * longAgreement;
            dark *= 1.0 - smoothstep(0.72, 0.98, max(l.r, max(l.g, l.b)));
            return vec4(mix(mix(mid, longRGB, dark), shortRGB, bright), 1.0);
        }
        """)
    private static let shoulderKernel = CIColorKernel(source: """
        kernel vec4 shoulder(__sample src) {
            float peak = max(src.r, max(src.g, src.b));
            float excess = max(0.0, peak - 0.72);
            float sdrPeak = min(peak, 0.72) + 0.28 * excess / (0.28 + excess);
            return vec4(src.rgb * (sdrPeak / max(peak, 0.0001)), src.a);
        }
        """)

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
        return try merge(short: s, middle: m, long: l, shortScale: Float(ratios.0), longScale: Float(ratios.1))
    }

    static func merge(short: CIImage, middle: CIImage, long: CIImage, shortScale: Float, longScale: Float) throws -> Result {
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
        guard let hdr = mergeKernel?.apply(extent: extent, arguments: [alignedShort.image, middle, alignedLong.image,
                                                                       alignedShort.scale, alignedLong.scale]),
              let sdr = shoulderKernel?.apply(extent: extent, arguments: [hdr]) else { throw Failure.kernel }
        let values = pixels(thumbnail(hdr))
        let highlights = stride(from: 0, to: values.count, by: 4).map { max(values[$0], max(values[$0+1], values[$0+2])) }.sorted()
        let headroom = highlights[max(0, Int(Float(highlights.count - 1) * 0.999))]
        guard headroom > 1.025 else { throw Failure.insufficientRange }
        return Result(sdr: sdr, hdr: hdr, headroom: min(4, headroom), shortScale: alignedShort.scale,
                      longScale: alignedLong.scale, shortInlierRatio: alignedShort.inliers, longInlierRatio: alignedLong.inliers)
    }
}

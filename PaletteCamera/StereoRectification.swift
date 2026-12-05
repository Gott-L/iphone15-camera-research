import CoreGraphics
import Foundation
import ImageIO
import simd

/// Projects both physical camera frames onto a shared, centered pinhole camera.
enum StereoRectification {
    enum Failure: String, Error { case calibration, overlap, image }

    struct Result {
        let left: CGImage
        let right: CGImage
        let baseline: Double
        let intrinsics: [Double]
        let metrics: StereoAlignment.Metrics
    }

    private struct Projection {
        let lenses: [Lens]
        let canvas: Canvas
        let baseline: Double
        let leftIndex: Int
    }

    private struct Capture: Decodable {
        let pair: UUID
        let pairSkewMS: Double
        let wideToUltraColumnMajorMM: [Double]
        let frames: [Frame]
    }

    private struct Frame: Decodable {
        let lens: String
        let width, height, orientation: Int
        let ptsSeconds: Double
        let intrinsicsColumnMajor: [Double]
        let calibrationReferenceSize: [Double]
        let distortionCenterReference: [Double]
        let distortion: [Double]?
    }

    private struct Lens {
        let frame: Frame
        let projection: simd_double3x3
        let scale: SIMD2<Double>
        let center: SIMD2<Double>
        let distortion: [Double]
        let lastKnotPerPixel: Double
        let nativeFocal: Double

        init(frame: Frame, rays: simd_double3x3) throws {
            let size = frame.calibrationReferenceSize
            let k = frame.intrinsicsColumnMajor
            let center = frame.distortionCenterReference
            let distortion = frame.distortion ?? []
            guard frame.orientation == 1, frame.width >= 320, frame.height >= 240,
                  frame.width <= 5_000, frame.height <= 5_000,
                  size.count == 2, size.allSatisfy({ $0.isFinite && $0 > 0 }),
                  abs(Double(frame.width) / Double(frame.height) - size[0] / size[1]) <= 0.005,
                  k.count == 9, k.allSatisfy(\.isFinite), k[0] > 0, k[4] > 0, k[2] == 0, k[5] == 0, k[8] == 1,
                  center.count == 2, center[0] >= 0, center[0] <= size[0], center[1] >= 0, center[1] <= size[1],
                  StereoRectification.validDistortionTable(distortion) else {
                throw Failure.calibration
            }
            let scale = SIMD2(Double(frame.width) / size[0], Double(frame.height) / size[1])
            let intrinsics = simd_double3x3(columns: (
                SIMD3(k[0] * scale.x, k[1] * scale.y, 0),
                SIMD3(k[3] * scale.x, k[4] * scale.y, 0),
                SIMD3(k[6] * scale.x, k[7] * scale.y, 1)))
            let radius = hypot(max(center[0], size[0] - center[0]), max(center[1], size[1] - center[1]))
            self.frame = frame
            self.projection = intrinsics * rays
            self.scale = scale
            self.center = SIMD2(center[0], center[1])
            self.distortion = distortion
            self.lastKnotPerPixel = Double(max(0, distortion.count - 1)) / radius
            self.nativeFocal = min(intrinsics.columns.0.x, intrinsics.columns.1.y)
        }

        func sample(_ ray: SIMD3<Double>) -> SIMD2<Double>? {
            let p = projection * ray
            guard p.z > 0.000_001 else { return nil }
            var xy = SIMD2(p.x, p.y) / p.z
            guard xy.x.isFinite, xy.y.isFinite else { return nil }
            if !distortion.isEmpty {
                let offset = xy / scale - center
                let radiusIndex = min(simd_length(offset) * lastKnotPerPixel, Double(distortion.count - 1))
                let i = min(Int(radiusIndex), distortion.count - 2)
                let gain = distortion[i] + (radiusIndex - Double(i)) * (distortion[i + 1] - distortion[i])
                xy += offset * scale * gain
            }
            guard xy.x >= 0, xy.y >= 0, xy.x < Double(frame.width - 1), xy.y < Double(frame.height - 1)
            else { return nil }
            return xy
        }
    }

    private struct Canvas {
        let width, height: Int
        let focal: Double
        var center: SIMD2<Double> { SIMD2(Double(width - 1) / 2, Double(height - 1) / 2) }

        func ray(x: Double, y: Double) -> SIMD3<Double> {
            let point = (SIMD2(x, y) - center) / focal
            return SIMD3(point.x, point.y, 1)
        }

        func fits(_ lenses: [Lens]) -> Bool {
            for step in 0...16 {
                let x = Double(width - 1) * Double(step) / 16
                let y = Double(height - 1) * Double(step) / 16
                let edges = [ray(x: x, y: 0), ray(x: x, y: Double(height - 1)),
                             ray(x: 0, y: y), ray(x: Double(width - 1), y: y)]
                guard lenses.allSatisfy({ lens in edges.allSatisfy { lens.sample($0) != nil } }) else { return false }
            }
            return true
        }
    }

    static func validDistortionTable(_ gains: [Double]) -> Bool {
        // The radial multiplier is 1 + gain. Wide-angle lenses may have large positive
        // coefficients near the edge. The remap verifies each requested source pixel.
        gains.isEmpty || (gains.count >= 2 && gains.allSatisfy { $0.isFinite && $0 > -1 })
    }

    static func rectify(pair id: UUID, at folder: URL) throws -> Result {
        let projection = try prepare(pair: id, at: folder)
        let canvas = projection.canvas
        let left = try render(lens: projection.lenses[projection.leftIndex], canvas: canvas, in: folder)
        let right = try render(lens: projection.lenses[1 - projection.leftIndex], canvas: canvas, in: folder)
        let metrics = StereoAlignment.measure(left.gray, right.gray, width: canvas.width, height: canvas.height)
        let c = canvas.center
        return Result(left: left.image, right: right.image, baseline: projection.baseline,
                      intrinsics: [canvas.focal, 0, c.x, 0, canvas.focal, c.y, 0, 0, 1], metrics: metrics)
    }

    static func latestViewfinderGuide(extrinsics: [Float]) -> [CGPoint] {
        let stereo = URL.documentsDirectory.appending(path: "StereoPairs")
        let folders = (try? FileManager.default.contentsOfDirectory(at: stereo,
            includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles)) ?? []
        let ordered = folders.compactMap { folder -> (URL, Date)? in
            guard let date = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  FileManager.default.fileExists(atPath: folder.appending(path: "photos-native-identifier.txt").path)
            else { return nil }
            return (folder, date)
        }.sorted { $0.1 > $1.1 }
        for (folder, _) in ordered {
            guard let id = UUID(uuidString: folder.lastPathComponent),
                  let projection = try? prepare(pair: id, at: folder, expectedExtrinsics: extrinsics) else { continue }
            let canvas = projection.canvas
            let wide = projection.lenses[0]
            let x = Double(canvas.width - 1), y = Double(canvas.height - 1)
            let corners = [(0.0, 0.0), (x, 0.0), (x, y), (0.0, y)]
            let points = corners.compactMap { x, y in
                wide.sample(canvas.ray(x: x, y: y)).map {
                    CGPoint(x: $0.x / Double(wide.frame.width - 1), y: $0.y / Double(wide.frame.height - 1))
                }
            }
            if points.count == 4 { return points }
        }
        return []
    }

    private static func prepare(pair id: UUID, at folder: URL, expectedExtrinsics: [Float]? = nil) throws -> Projection {
        let capture = try JSONDecoder().decode(Capture.self, from: Data(contentsOf: folder.appending(path: "pair.json")))
        guard capture.pair == id, capture.frames.count == 2,
              let wide = capture.frames.first(where: { $0.lens == "wide" }),
              let ultra = capture.frames.first(where: { $0.lens == "ultra" }),
              capture.pairSkewMS >= 0, capture.pairSkewMS <= 1_000.0 / 60.0,
              abs(abs(wide.ptsSeconds - ultra.ptsSeconds) * 1_000 - capture.pairSkewMS) < 0.01,
              capture.wideToUltraColumnMajorMM.count == 12, capture.wideToUltraColumnMajorMM.allSatisfy(\.isFinite)
        else { throw Failure.calibration }
        let m = capture.wideToUltraColumnMajorMM
        if let expectedExtrinsics {
            guard expectedExtrinsics.count == m.count,
                  zip(m, expectedExtrinsics).allSatisfy({ abs($0.0 - Double($0.1)) < 0.001 })
            else { throw Failure.calibration }
        }
        let rotation = simd_double3x3(columns: (SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8])))
        let gram = rotation.transpose * rotation
        let unit = matrix_identity_double3x3
        let center = -(rotation.transpose * SIMD3(m[9], m[10], m[11]))
        let baseline = simd_length(center)
        guard abs(simd_determinant(rotation) - 1) <= 0.01,
              (0..<3).allSatisfy({ simd_length(gram[$0] - unit[$0]) <= 0.01 }),
              baseline > 1, baseline < 100 else { throw Failure.calibration }

        // Use a stable horizontal preference when the physical baseline is diagonal.
        let signedBaseline = abs(center.y) > abs(center.x) * 1.05 ? -center.y : center.x
        let right = (signedBaseline < 0 ? -center : center) / baseline
        let opticalAxis = SIMD3<Double>(0, 0, 1)
        let cross = simd_cross(opticalAxis + rotation.transpose * opticalAxis, right)
        guard simd_length(cross) > 0.001 else { throw Failure.calibration }
        let down = simd_normalize(cross)
        let rectifiedToWide = simd_double3x3(columns: (right, down, simd_cross(right, down)))
        let lenses = [try Lens(frame: wide, rays: rectifiedToWide), try Lens(frame: ultra, rays: rotation * rectifiedToWide)]
        let focal = min(lenses[0].nativeFocal, lenses[1].nativeFocal, 2_048)
        var low = 0
        var high = Int(focal / 4)
        while low < high {
            let mid = (low + high + 1) / 2
            if Canvas(width: 8 * mid, height: 6 * mid, focal: focal).fits(lenses) { low = mid }
            else { high = mid - 1 }
        }
        guard low >= 40 else { throw Failure.overlap }
        let canvas = Canvas(width: 8 * low, height: 6 * low, focal: focal)
        return Projection(lenses: lenses, canvas: canvas, baseline: baseline, leftIndex: signedBaseline < 0 ? 1 : 0)
    }

    private static func render(lens: Lens, canvas: Canvas, in folder: URL) throws -> (image: CGImage, gray: [UInt8]) {
        let url = folder.appending(path: lens.frame.lens + ".jpg")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == lens.frame.width, image.height == lens.frame.height,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure.image }
        let sourceStride = image.width * 4
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        var input = [UInt8](repeating: 0, count: sourceStride * image.height)
        let drawn = input.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: sourceStride, space: space, bitmapInfo: bitmapInfo.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { throw Failure.image }
        var output = [UInt8](repeating: 255, count: canvas.width * canvas.height * 4)
        var gray = [UInt8](repeating: 0, count: canvas.width * canvas.height)
        for y in 0..<canvas.height {
            for x in 0..<canvas.width {
                guard let src = lens.sample(canvas.ray(x: Double(x), y: Double(y))) else { throw Failure.overlap }
                let xx = Int(src.x), yy = Int(src.y)
                let dx = src.x - Double(xx), dy = src.y - Double(yy)
                let top = yy * sourceStride + xx * 4
                let pixel = y * canvas.width + x
                for channel in 0..<3 {
                    let i = top + channel
                    let a = Double(input[i]) * (1 - dx) + Double(input[i + 4]) * dx
                    let b = Double(input[i + sourceStride]) * (1 - dx) + Double(input[i + sourceStride + 4]) * dx
                    output[pixel * 4 + channel] = UInt8(clamping: Int((a * (1 - dy) + b * dy).rounded()))
                }
                let r = Int(output[pixel * 4]), g = Int(output[pixel * 4 + 1]), b = Int(output[pixel * 4 + 2])
                gray[pixel] = UInt8((77 * r + 150 * g + 29 * b) >> 8)
            }
        }
        guard let provider = CGDataProvider(data: Data(output) as CFData),
              let rectified = CGImage(width: canvas.width, height: canvas.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: canvas.width * 4, space: space, bitmapInfo: bitmapInfo, provider: provider,
                                      decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw Failure.image }
        return (rectified, gray)
    }
}

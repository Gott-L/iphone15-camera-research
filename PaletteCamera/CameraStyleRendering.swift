import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import StylePortCore
import Vision
import UIKit

struct CameraStyleSelection: Equatable, Sendable {
    var cast = "Standard"
    var tone = 0.0
    var color = 0.0
    var intensity = 1.0

    var isNeutral: Bool { intensity == 0 || (cast == "Standard" && tone == 0 && color == 0) }
    var isMonochrome: Bool { cast == "StarkBW" || cast == "LongGray" }
    var protectsSkin: Bool { !isNeutral && !isMonochrome }

    var rendererOptions: [String: String] {
        ["engine": "proxy", "cast": cast, "tone": String(tone), "color": String(color), "intensity": String(intensity)]
    }
}

struct LiveSkinProtection {
    let mask: CIImage
    let face: CGRect?
    let strength: Double

    func withStrength(_ value: Double) -> Self { .init(mask: mask, face: face, strength: value) }

    func aligned(to extent: CGRect) -> CIImage {
        mask.transformed(by: .init(translationX: -mask.extent.minX, y: -mask.extent.minY))
            .transformed(by: .init(scaleX: extent.width / mask.extent.width, y: extent.height / mask.extent.height))
            .transformed(by: .init(translationX: extent.minX, y: extent.minY))
    }

    func moved(to target: CGRect) -> CIImage? {
        guard let face, face.width > 0, face.height > 0 else { return nil }
        let sx = target.width / face.width, sy = target.height / face.height
        guard (0.67...1.5).contains(sx), (0.67...1.5).contains(sy),
              abs(target.midX - face.midX) < 0.18, abs(target.midY - face.midY) < 0.18 else { return nil }
        let extent = mask.extent
        let tx = (target.midX - face.midX * sx) * extent.width + (1 - sx) * extent.minX
        let ty = (target.midY - face.midY * sy) * extent.height + (1 - sy) * extent.minY
        return mask.transformed(by: .init(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty)).cropped(to: extent)
    }
}

/// One tracker per camera stream. Small masks are aligned to the detected face before
/// smoothing so recent samples do not leave a trail on the background.
final class LiveSkinTracker {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var latest: LiveSkinProtection?
    private var lastDetected = 0.0
    private var lastFrame: Double?

    func reset() { latest = nil; lastFrame = nil }

    func update(_ observation: PortraitSkinMask.VideoObservation?, at time: Double) -> LiveSkinProtection? {
        let prior = current(at: time)
        let step = lastFrame.map { max(0, min(time - $0, 0.12)) }
        lastFrame = time
        guard let observation else { return prior }
        let fresh = CIImage(cgImage: observation.mask)
        var mask = fresh
        if let prior, let face = observation.face, let aligned = prior.moved(to: face), aligned.extent == fresh.extent {
            let overlap = aligned.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: fresh])
            let mixed = overlap.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: fresh,
                                                                                   kCIInputTimeKey: 0.65])
            if let raster = context.createCGImage(mixed, from: fresh.extent) { mask = CIImage(cgImage: raster) }
        }
        let strength = step.map { min(1, (prior?.strength ?? 0) + $0 / 0.22) } ?? 1
        let result = LiveSkinProtection(mask: mask, face: observation.face, strength: strength)
        latest = result
        lastDetected = time
        return result
    }

    private func current(at time: Double) -> LiveSkinProtection? {
        guard let latest else { return nil }
        let fade = max(0, 1 - max(0, time - lastDetected - 0.14) / 0.25)
        return fade > 0 ? latest.withStrength(latest.strength * fade) : nil
    }
}

/// Keep the mask in camera coordinates even when the subject is sideways in those coordinates.
final class LiveSkinDetector {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private(set) var preferred: CGImagePropertyOrientation = .up
    private var misses = 0

    private var recentFace: LiveFaceReference?
    func reset() { preferred = .up; misses = 0; recentFace = nil }

    func observeStream(_ image: CGImage, at time: Double) -> PortraitSkinMask.VideoObservation? {
        if let observation = observe(image) {
            recentFace = observation.face.map { .init(image: image, box: $0, direction: preferred, seconds: time) }
            return observation
        }
        guard let recentFace, (0...0.85).contains(time - recentFace.seconds),
              let face = recentFace.follow(into: image) else { return nil }
        return analyze(image, facing: recentFace.direction, trackedFace: face)
    }

    func observe(_ image: CGImage) -> PortraitSkinMask.VideoObservation? {
        var directions = [preferred]
        if misses.isMultiple(of: 5) {
            directions += [CGImagePropertyOrientation.up, .left, .right, .down].filter { $0 != preferred }
        }
        for direction in directions {
            if let observation = analyze(image, facing: direction) {
                preferred = direction
                misses = 0
                return observation
            }
        }
        misses += 1
        return nil
    }

    func analyze(_ image: CGImage, facing direction: CGImagePropertyOrientation, trackedFace: CGRect? = nil) -> PortraitSkinMask.VideoObservation? {
        if direction == .up { return PortraitSkinMask.observeVideoFrame(image, trackedFace: trackedFace) }
        let unit = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        let hint = trackedFace?.applying(unit.orientationTransform(for: direction)).standardized
        let upright = CIImage(cgImage: image).oriented(direction)
        guard let raster = context.createCGImage(upright, from: upright.extent),
              let detected = PortraitSkinMask.observeVideoFrame(raster, trackedFace: hint) else { return nil }
        let inverse: CGImagePropertyOrientation = direction == .left ? .right : (direction == .right ? .left : .down)
        let mask = CIImage(cgImage: detected.mask)
        let restored = mask.oriented(inverse)
        guard let result = context.createCGImage(restored, from: restored.extent, format: .L8,
                                                  colorSpace: CGColorSpaceCreateDeviceGray()) else { return nil }
        let face = detected.face?.applying(unit.orientationTransform(for: inverse)).standardized
        return .init(mask: result, face: face)
    }
}

/// A saved Live clip can use a later clear view of a face to recover an earlier occluded view.
struct LiveFaceReference {
    static let maximumAdjacentSampleGap = 0.27
    let image: CGImage
    let box: CGRect
    let direction: CGImagePropertyOrientation
    let seconds: Double
    var isTracked = false

    static func collect(in url: URL) async -> [Self] {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), (0.01...8).contains(duration.seconds) else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.apertureMode = .cleanAperture
        generator.maximumSize = CGSize(width: 384, height: 384)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let detector = LiveSkinDetector()
        var frames: [(image: CGImage, time: Double)] = []
        var references: [Int: Self] = [:]
        for time in stride(from: 0.0, to: duration.seconds, by: 0.16) {
            guard !Task.isCancelled else { return [] }
            guard let frame = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)) else { continue }
            let seconds = frame.actualTime.seconds
            guard seconds.isFinite, seconds > (frames.last?.time ?? -.infinity) else { continue }
            let index = frames.count
            frames.append((frame.image, seconds))
            // These samples are sparse. Try every orientation on each miss.
            if let observation = detector.observe(frame.image), let face = observation.face {
                references[index] = .init(image: frame.image, box: face, direction: detector.preferred, seconds: seconds)
            } else { detector.reset() }
        }
        // Move one sample at a time from observed faces, in either direction.
        // A lost track cannot jump a gap or seed a new face after a scene cut.
        var frontier = references.keys.sorted()
        for _ in 0..<7 {
            guard !Task.isCancelled, !frontier.isEmpty else { break }
            var next: [Int] = []
            for index in frontier {
                guard let anchor = references[index] else { continue }
                for neighbor in [index - 1, index + 1] where frames.indices.contains(neighbor) && references[neighbor] == nil {
                    let frame = frames[neighbor]
                    guard abs(frame.time - anchor.seconds) < Self.maximumAdjacentSampleGap,
                          let candidate = anchor.confirmedTrack(into: frame.image, at: frame.time),
                          detector.analyze(frame.image, facing: anchor.direction, trackedFace: candidate.box) != nil
                    else { continue }
                    references[neighbor] = candidate
                    next.append(neighbor)
                }
            }
            frontier = next
        }
        return references.values.sorted { $0.seconds < $1.seconds }
    }

    func confirmedTrack(into target: CGImage, at time: Double) -> Self? {
        guard let currentBox = follow(into: target) else { return nil }
        let tracked = Self(image: target, box: currentBox, direction: direction, seconds: time, isTracked: true)
        guard let returned = tracked.follow(into: image), Self.overlap(box, returned) >= 0.65 else { return nil }
        return tracked
    }

    static func overlap(_ first: CGRect, _ second: CGRect) -> CGFloat {
        let intersection = first.intersection(second)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        let area = intersection.width * intersection.height
        let total = first.width * first.height + second.width * second.height - area
        return total > 0 ? area / total : 0
    }

    func follow(into target: CGImage) -> CGRect? {
        guard abs(Double(image.width) / Double(image.height) - Double(target.width) / Double(target.height)) < 0.02 else { return nil }
        let sequence = VNSequenceRequestHandler()
        let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: box))
        request.trackingLevel = .accurate
        guard (try? sequence.perform([request], on: image)) != nil, let first = request.results?.first as? VNDetectedObjectObservation else { return nil }
        request.inputObservation = first
        guard (try? sequence.perform([request], on: target)) != nil, let last = request.results?.first as? VNDetectedObjectObservation,
              last.confidence >= 0.65 else { return nil }
        let next = last.boundingBox
        guard (0.65...1.55).contains(next.width / box.width), (0.65...1.55).contains(next.height / box.height),
              hypot(next.midX - box.midX, next.midY - box.midY) < 0.20 else { return nil }
        return next
    }
}

/// Reuse the same color transform for the live view and full-resolution stills.
/// Sampling is done only when parameters change. Core Image applies the table on the GPU.
final class CameraStyleRendering {
    private let skinDetector = LiveSkinDetector()
    private let displaySpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let wideDisplaySpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                                   .cacheIntermediates: false])
    private var proxy: PaletteSoftwareRenderer?
    private var cachedSelection: CameraStyleSelection?
    private var cachedCube: Data?

    private static let captureGainKernel = CIColorKernel(source: """
        float peak(vec3 color) { return max(0.0, max(color.r, max(color.g, color.b))); }
        kernel vec4 inheritCaptureGain(__sample styled, __sample cameraBase, __sample cameraHDR) {
            float boost = (peak(cameraHDR.rgb) + 0.001) / (peak(cameraBase.rgb) + 0.001);
            return vec4(styled.rgb * boost, styled.a);
        }
        """)

    static func inheritCaptureGain(_ styled: CIImage, cameraBase: CIImage, cameraHDR: CIImage) -> CIImage? {
        guard styled.extent == cameraBase.extent, styled.extent == cameraHDR.extent else { return nil }
        return captureGainKernel?.apply(extent:styled.extent, arguments:[styled, cameraBase, cameraHDR])
    }

    func captureGainReadbackError(_ candidate: CIImage, expected: CIImage) -> Float? {
        let extent = expected.extent
        guard candidate.extent == extent, !extent.isEmpty, !extent.isInfinite,
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let scale = min(1, 256 / max(extent.width, extent.height))
        let scaled = CGAffineTransform(scaleX: scale, y: scale)
        let bounds = extent.applying(scaled).integral
        let width = Int(bounds.width), height = Int(bounds.height)
        func samples(_ image: CIImage) -> [Float]? {
            let filter = CIFilter.lanczosScaleTransform()
            filter.inputImage = image
            filter.scale = Float(scale)
            guard let resized = filter.outputImage else { return nil }
            var result = [Float](repeating: 0, count: width * height * 4)
            result.withUnsafeMutableBytes { buffer in
                context.render(resized, toBitmap: buffer.baseAddress!, rowBytes: width * 16,
                               bounds: bounds, format: .RGBAf, colorSpace: linear)
            }
            return result
        }
        guard let reference = samples(expected), let actual = samples(candidate) else { return nil }
        var worst: Float = 0
        for (index, values) in zip(reference, actual).enumerated() where index % 4 != 3 {
            let (target, saved) = values
            guard target.isFinite, saved.isFinite else { return nil }
            // Account for compressed RGB rounding while detecting localized loss of HDR expansion.
            let tolerance = 0.05 + 0.04 * max(abs(target), abs(saved))
            worst = max(worst, abs(target - saved) / tolerance)
        }
        return worst
    }

    func styled(_ image: CIImage, with selection: CameraStyleSelection, preserveHighlights: Bool = false) throws -> CIImage {
        if selection.isNeutral { return image }
        if selection.cast == "Standard" { return try Self.applyAxes(to: image, selection: selection) }
        var cubeSelection = selection
        if selection.cast == "Neutral" {
            // Keep the preset's color response at the center and apply both controls after it.
            cubeSelection.tone = 0
            cubeSelection.color = 0
        }
        if cubeSelection != cachedSelection {
            if proxy == nil { proxy = PaletteSoftwareRenderer(configuration: cubeSelection.rendererOptions) }
            cachedCube = proxy?.colorCube(options: cubeSelection.rendererOptions)
            cachedSelection = cubeSelection
        }
        guard let cachedCube else { throw StyleRenderError.renderFailed }
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = image
        filter.cubeDimension = 17
        filter.cubeData = cachedCube
        filter.colorSpace = linearSpace
        filter.extrapolate = preserveHighlights
        guard let output = filter.outputImage else { throw StyleRenderError.renderFailed }
        let adjusted = selection.cast == "Neutral" ? try Self.applyAxes(to: output, selection: selection) : output
        return try Self.finishColor(adjusted, with: selection)
    }

    private static func applyAxes(to image: CIImage, selection: CameraStyleSelection) throws -> CIImage {
        let strength = min(1, max(0, selection.intensity))
        let tone = min(1, max(-1, selection.tone)) * strength
        let color = min(1, max(-1, selection.color)) * strength
        var adjusted = image
        if tone != 0 {
            let gamma = CIFilter.gammaAdjust()
            gamma.inputImage = adjusted
            gamma.power = Float(pow(2.0, -tone * 0.75))
            guard let output = gamma.outputImage else { throw StyleRenderError.renderFailed }
            adjusted = output
        }
        if color != 0 {
            let saturation = CIFilter.colorControls()
            saturation.inputImage = adjusted
            saturation.saturation = Float(1 + color)
            guard let output = saturation.outputImage else { throw StyleRenderError.renderFailed }
            adjusted = output
        }
        return adjusted
    }

    // The proxy supplies tone and color mapping. Monochrome presets also need a saturation stage.
    static func finishColor(_ image: CIImage, with selection: CameraStyleSelection) throws -> CIImage {
        guard selection.isMonochrome, selection.intensity > 0 else { return image }
        let filter = CIFilter.colorControls()
        filter.inputImage = image
        filter.saturation = Float(1 - min(1, max(0, selection.intensity)))
        guard let output = filter.outputImage else { throw StyleRenderError.renderFailed }
        return output
    }

    func skinAnalysisImage(_ image: CIImage) -> CGImage? {
        let scale = min(1, 384 / max(image.extent.width, image.extent.height))
        let reduced = image.transformed(by: .init(scaleX: scale, y: scale))
        return context.createCGImage(reduced, from: reduced.extent.integral, format: .RGBA8, colorSpace: displaySpace)
    }

    func skinObservation(_ image: CIImage) -> PortraitSkinMask.VideoObservation? {
        skinAnalysisImage(image).flatMap(skinDetector.observe)
    }

    /// AV track matrices use top-left image coordinates. Core Image uses bottom-left coordinates.
    static func coreImageDisplayTransform(size: CGSize, track: CGAffineTransform) -> CGAffineTransform {
        let bounds = CGRect(origin: .zero, size: size).applying(track)
        let toTrack = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
        let toDisplay = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -bounds.minX, ty: bounds.maxY)
        return toTrack.concatenating(track).concatenating(toDisplay)
    }

    func movieSkin(_ image: CIImage, time: Double, references: [LiveFaceReference]) -> (PortraitSkinMask.VideoObservation?, Bool) {
        guard let frame = skinAnalysisImage(image) else { return (nil, false) }
        if let detected = skinDetector.observe(frame) { return (detected, false) }
        let nearby = references.filter { abs($0.seconds - time) <= ($0.isTracked ? 0.20 : 0.85) }
            .sorted { abs($0.seconds - time) < abs($1.seconds - time) }
        let closest = nearby.prefix(2)
        for reference in closest {
            if let face = reference.follow(into: frame),
               let observation = skinDetector.analyze(frame, facing: reference.direction, trackedFace: face) {
                return (observation, true)
            }
        }
        // The prepass already confirms adjacent sparse samples over this interval.
        // Apply that same round-trip check to a nearby sample just outside the fast pass.
        let propagated = references.filter {
            $0.isTracked && (0.20..<LiveFaceReference.maximumAdjacentSampleGap).contains(abs($0.seconds - time))
        }.min { abs($0.seconds - time) < abs($1.seconds - time) }
        let direct = nearby.first { reference in
            !reference.isTracked && !closest.contains(where: { $0.seconds == reference.seconds })
        }
        for anchor in [propagated, direct].compactMap({ $0 }) {
            if let tracked = anchor.confirmedTrack(into: frame, at: time),
               let observation = skinDetector.analyze(frame, facing: anchor.direction, trackedFace: tracked.box) {
                return (observation, true)
            }
        }
        return (nil, false)
    }

    func preview(_ buffer: CVPixelBuffer, selection: CameraStyleSelection, audit: Bool,
                 liveSkin: LiveSkinProtection? = nil) throws -> CGImage {
        let source = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 768 / max(source.extent.width, source.extent.height))
        let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let output = try grade(small, selection: selection, liveSkin: liveSkin)
        guard let picture = context.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: displaySpace) else {
            throw StyleRenderError.renderFailed
        }
        if audit {
            logComparison(stage: "camera_software_style_preview_pixels", source: small,
                          result: CIImage(cgImage: picture), selection: selection)
        }
        return picture
    }

    private static func cameraDepth(in source: CGImageSource, index: Int) throws -> AVDepthData? {
        for type in [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth] {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, type) as? [AnyHashable: Any] {
                return try AVDepthData(fromDictionaryRepresentation: info)
            }
        }
        return nil
    }

    func still(_ data: Data, selection: CameraStyleSelection, nativeCapture: Bool = false,
               mainCamera: Bool = false, skinMatte: CIImage? = nil, matchLiveMotion: Bool = false,
               liveSkin: LiveSkinProtection? = nil, fusion: NativeHDRFusion.Result? = nil,
               reuseNativeProcessing: Bool = false, tryCaptureGainMap: Bool = false,
               requireGainMapStrategy: Bool = false, didApplySkinProtection: ((Bool) -> Void)? = nil) throws -> Data {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw StyleRenderError.renderFailed
        }
        var metadata = image.properties
        var orientation = CGImagePropertyOrientation.up
        var portraitDepth: AVDepthData?
        let captureSource = nativeCapture ? CGImageSourceCreateWithData(data as CFData, nil) : nil
        if let source = captureSource {
            let index = CGImageSourceGetPrimaryImageIndex(source)
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            if let number = properties?[kCGImagePropertyOrientation] as? NSNumber {
                orientation = CGImagePropertyOrientation(rawValue: number.uint32Value) ?? .up
            }
            if fusion == nil, let depth = try Self.cameraDepth(in: source, index: index) {
                portraitDepth = depth.applyingExifOrientation(orientation)
            }
        }
        metadata[kCGImagePropertyOrientation as String] = 1
        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? 0
        // The bracket has a shared shadow filter before the SDR/HDR split.
        let noiseLevel = !reuseNativeProcessing && fusion == nil && nativeCapture && !matchLiveMotion && mainCamera && iso >= 320
            ? Float(min(0.035, 0.014 + (iso - 320) * 0.000024)) : 0
        if portraitDepth != nil, selection.isNeutral, noiseLevel == 0,
           StylePorter.eligibility(of: data, allowSDR: true, preservePhotoGraph: true) == .port {
            // Keep the camera's disparity calibration, simulated aperture, and rendering metadata together.
            NativeLabLog.write(["stage":"native_portrait_graph_preserved","iso":iso,"liveCover":matchLiveMotion])
            didApplySkinProtection?(false)
            return data
        }
        var skin: CIImage?
        var skinSource = "none"
        if matchLiveMotion, let liveSkin, liveSkin.strength > 0, selection.protectsSkin {
            // Reuse the key frame matte. Register it to the high-resolution face if the
            // capture and video have different framing near the shutter instant.
            if let observation = skinObservation(image) {
                skin = observation.face.flatMap(liveSkin.moved(to:)) ?? CIImage(cgImage: observation.mask)
            } else {
                skin = liveSkin.mask
            }
            skinSource = "live-key-frame"
        } else if nativeCapture, !matchLiveMotion, selection.protectsSkin {
            if let skinMatte {
                skin = skinMatte.oriented(orientation)
                skinSource = "camera"
            } else if let estimated = PortraitSkinMask.estimate(in: data) {
                skin = CIImage(cgImage: estimated)
                skinSource = "vision"
            }
        }
        func adjusted(_ input: CIImage, preserveHighlights: Bool) throws -> CIImage {
            let cleaned = Self.denoise(input, level: noiseLevel)
            let styledImage = try styled(cleaned, with: selection, preserveHighlights: preserveHighlights)
            return Self.protectSkin(styledImage, baseline: cleaned, mask: skin, strength: liveSkin?.strength ?? 1)
        }
        let output = try adjusted(fusion?.sdr ?? image, preserveHighlights: false).settingProperties(metadata)
        let destinationSpace = image.colorSpace?.isWideGamutRGB == true ? wideDisplaySpace : displaySpace
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        var options: [CIImageRepresentationOption: Any] = [quality: 0.98]
        if let portraitDepth { options[.avDepthData] = portraitDepth }
        if let captureSource, fusion == nil {
            let index = CGImageSourceGetPrimaryImageIndex(captureSource)
            func info(_ type: CFString) -> [AnyHashable: Any]? {
                CGImageSourceCopyAuxiliaryDataInfoAtIndex(captureSource, index, type) as? [AnyHashable: Any]
            }
            if let dictionary = info(kCGImageAuxiliaryDataTypePortraitEffectsMatte) {
                options[.avPortraitEffectsMatte] = try AVPortraitEffectsMatte(fromDictionaryRepresentation: dictionary)
                    .applyingExifOrientation(orientation)
            }
            let types = [kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte, kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
                         kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte, kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
                         kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte]
            let mattes = try types.compactMap { type -> AVSemanticSegmentationMatte? in
                guard let dictionary = info(type) else { return nil }
                return try AVSemanticSegmentationMatte(fromImageSourceAuxiliaryDataType: type, dictionaryRepresentation: dictionary)
                    .applyingExifOrientation(orientation)
            }
            if !mattes.isEmpty { options[.avSemanticSegmentationMattes] = mattes }
        }
        var originalHeadroom: Float = 1
        var hdrMethod = "sdr"
        var originalGain: CIImage?
        var encoded: Data?
        if #available(iOS 18, *), nativeCapture {
            let expanded = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true])
            originalHeadroom = expanded?.contentHeadroom ?? 1
            if originalHeadroom > 1.01 {
                originalGain = CIImage(data: data, options: [.applyOrientationProperty: true, .auxiliaryHDRGainMap: true])
                if selection.isNeutral, fusion == nil, let originalGain {
                    options[.hdrGainMapImage] = originalGain
                    hdrMethod = "capture-gain-map"
                }
                if tryCaptureGainMap, reuseNativeProcessing, fusion == nil, !selection.isNeutral, let originalGain,
                   let sdrRaster = context.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: destinationSpace) {
                    let taggedSDR = CIImage(cgImage: sdrRaster, options: [.contentHeadroom: 1, .properties: metadata])
                    var compactOptions = options
                    compactOptions[.hdrGainMapImage] = originalGain
                    let compact = context.heifRepresentation(of: taggedSDR, format: .RGBA8,
                                                             colorSpace: destinationSpace, options: compactOptions)
                    let compactHDR = compact.flatMap { CIImage(data: $0, options: [.applyOrientationProperty: true, .expandToHDR: true]) }
                    let compactHeadroom = compactHDR?.contentHeadroom ?? 0
                    var readbackError: Float?
                    if let compact, let compactHDR, let expanded, compactHeadroom >= originalHeadroom * 0.95,
                       StyleBatchConversion.hdrGainMap(compact) != nil,
                       let compactSDR = CIImage(data: compact, options: [.applyOrientationProperty: true]),
                       let expected = Self.inheritCaptureGain(compactSDR, cameraBase: image, cameraHDR: expanded) {
                        readbackError = captureGainReadbackError(compactHDR, expected: expected)
                    }
                    if let compact, let readbackError, readbackError <= 1 {
                        encoded = compact
                        hdrMethod = "styled-with-original-gain-map"
                    }
                    NativeLabLog.write(["stage":"a16_capture_gain_map_trial", "candidateBytes":compact?.count ?? 0,
                                        "sourceHeadroom":originalHeadroom,"candidateHeadroom":compactHeadroom,
                                        "readbackError":readbackError.map { $0 as Any } ?? NSNull(),
                                        "encodedWithOriginalMap":encoded != nil])
                }
            }
            if let source = fusion?.hdr ?? (originalHeadroom > 1.01 && hdrMethod == "sdr" ? expanded : nil) {
                let targetHeadroom = fusion?.headroom ?? originalHeadroom
                // The SDR cube has a bounded domain. Preserve the camera's expansion
                // across that boundary while retaining the selected grade and skin mask.
                let inherited = reuseNativeProcessing && fusion == nil
                    ? Self.inheritCaptureGain(output, cameraBase:image, cameraHDR:source) : nil
                let gradedHDR = try inherited ?? adjusted(source, preserveHighlights: true)
                let hdrSpace = CGColorSpace(name: destinationSpace == wideDisplaySpace
                    ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.extendedLinearSRGB)!
                guard let hdrRaster = context.createCGImage(gradedHDR, from: output.extent, format: .RGBAh, colorSpace: hdrSpace),
                      let sdrRaster = context.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: destinationSpace) else {
                    throw StyleRenderError.renderFailed
                }
                let taggedHDR = CIImage(cgImage: hdrRaster, options: [.contentHeadroom: targetHeadroom])
                let taggedSDR = CIImage(cgImage: sdrRaster, options: [.contentHeadroom: 1, .properties: metadata])
                var pairOptions = options
                pairOptions[.hdrImage] = taggedHDR
                let candidate = context.heifRepresentation(of: taggedSDR, format: .RGBA8, colorSpace: destinationSpace, options: pairOptions)
                let savedHeadroom = candidate.flatMap { CIImage(data: $0, options: [.expandToHDR: true]) }?.contentHeadroom ?? 0
                let savedGain = candidate.flatMap(StyleBatchConversion.hdrGainMap) != nil
                var diagnostic: [String: Any] = ["stage": "native_hdr_gain_encoding", "cast": selection.cast,
                    "fusion": fusion != nil, "inputHeadroom": source.contentHeadroom,
                    "inheritedCaptureGain": inherited != nil,
                    "headroomAfterFilters": gradedHDR.contentHeadroom, "headroomAtEncoder": taggedHDR.contentHeadroom,
                    "encodedHeadroom": savedHeadroom, "encodedGainMap": savedGain, "encoded": candidate != nil]
                if fusion == nil, !reuseNativeProcessing, !matchLiveMotion, !selection.isNeutral {
                    let scale = min(1, 512 / max(output.extent.width, output.extent.height))
                    let transform = CGAffineTransform(scaleX: scale, y: scale)
                    let smallSDR = taggedSDR.transformed(by: transform)
                    let legacyHDR = gradedHDR.transformed(by: transform)
                    let explicitHDR = taggedHDR.transformed(by: transform)
                    let legacy = context.heifRepresentation(of: output.transformed(by: transform), format: .RGBA8,
                                          colorSpace: destinationSpace, options: [quality: 0.98, .hdrImage: legacyHDR])
                    let explicit = context.heifRepresentation(of: smallSDR, format: .RGBA8,
                                          colorSpace: destinationSpace, options: [quality: 0.98, .hdrImage: explicitHDR])
                    let samePixelsUnknown = CIImage(cgImage: hdrRaster, options: [.contentHeadroom: 0]).transformed(by: transform)
                    let unknown = context.heifRepresentation(of: smallSDR, format: .RGBA8,
                                          colorSpace: destinationSpace, options: [quality: 0.98, .hdrImage: samePixelsUnknown])
                    diagnostic["legacyProbeHeadroom"] = legacy.flatMap { CIImage(data: $0, options: [.expandToHDR: true]) }?.contentHeadroom ?? 0
                    diagnostic["explicitProbeHeadroom"] = explicit.flatMap { CIImage(data: $0, options: [.expandToHDR: true]) }?.contentHeadroom ?? 0
                    diagnostic["legacyProbeGainMap"] = legacy.flatMap(StyleBatchConversion.hdrGainMap) != nil
                    diagnostic["explicitProbeGainMap"] = explicit.flatMap(StyleBatchConversion.hdrGainMap) != nil
                    diagnostic["samePixelsUnknownProbeGainMap"] = unknown.flatMap(StyleBatchConversion.hdrGainMap) != nil
                }
                NativeLabLog.write(diagnostic)
                if savedHeadroom > 1.01, savedGain {
                    encoded = candidate
                    if inherited != nil {
                        hdrMethod = "styled-with-capture-gain"
                    } else {
                        hdrMethod = fusion == nil ? "recomputed-gain-map" : "bracket-gain-map"
                    }
                } else if fusion != nil {
                    throw NativeHDRFusion.Failure.gainMapEncoding
                } else if let originalGain {
                    options[.hdrGainMapImage] = originalGain
                    hdrMethod = "capture-gain-map-fallback"
                } else {
                    throw StyleBatchError.invalidOutput
                }
            }
        }
        guard let heic = encoded ?? context.heifRepresentation(of: output, format: .RGBA8, colorSpace: destinationSpace, options: options) else {
            throw StyleRenderError.renderFailed
        }
        guard let decoded = CGImageSourceCreateWithData(heic as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == Int(image.extent.width),
              properties[kCGImagePropertyPixelHeight] as? Int == Int(image.extent.height) else {
            throw StyleRenderError.renderFailed
        }
        if let written = CIImage(data: heic, options: [.applyOrientationProperty: true]) {
            logComparison(stage: "camera_software_style_still_pixels", source: image,
                          result: written, selection: selection)
        }
        var final = nativeCapture ? try RasterImport.attachCameraExif(to: heic, from: data, captureDate: nil) : heic
        var retainedExactDisparity = false
        if let portraitDepth {
            func hasCompatibleDepth(_ data: Data) throws -> Bool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let saved = try Self.cameraDepth(in: source, index: CGImageSourceGetPrimaryImageIndex(source)) else { return false }
                return CVPixelBufferGetWidth(saved.depthDataMap) == CVPixelBufferGetWidth(portraitDepth.depthDataMap)
                    && CVPixelBufferGetHeight(saved.depthDataMap) == CVPixelBufferGetHeight(portraitDepth.depthDataMap)
            }
            if reuseNativeProcessing, orientation == .up,
               let restored = try? RasterImport.preservingCameraDisparity(in: final, from: data),
               (try? hasCompatibleDepth(restored)) == true {
                final = restored
                retainedExactDisparity = true
            } else if try !hasCompatibleDepth(final) {
                throw StyleBatchError.invalidOutput
            }
        }
        if nativeCapture {
            var outputHeadroom: Float = 1
            if #available(iOS 18, *) {
                outputHeadroom = CIImage(data: final, options: [.expandToHDR: true])?.contentHeadroom ?? 1
            }
            NativeLabLog.write(["stage":"native_still_quality","mainCamera":mainCamera,"iso":iso,
                                "noiseReductionLevel":noiseLevel,"skinMatteApplied":skin != nil,"skinMatteSource":skinSource,
                                "retainedCaptureDepth":portraitDepth != nil, "retainedExactCameraDisparity":retainedExactDisparity,
                                "liveSkinStrength":liveSkin?.strength ?? 0,
                                "originalHDRHeadroom":originalHeadroom,"renderedHDRHeadroom":outputHeadroom,
                                "hdrMethod":hdrMethod,"wideColorOutput":destinationSpace == wideDisplaySpace])
        }
        if requireGainMapStrategy {
            let expected = tryCaptureGainMap ? "styled-with-original-gain-map" : "styled-with-capture-gain"
            guard hdrMethod == expected else { throw StyleBatchError.invalidOutput }
        }
        didApplySkinProtection?(skin != nil)
        return final
    }

    func editableCameraStill(_ data: Data, selection: CameraStyleSelection, mainCamera: Bool,
                             skinMatte: CIImage? = nil, live: Bool = false, liveSkin: LiveSkinProtection? = nil,
                             reuseNativeProcessing: Bool = true, includeCaptureReversal: Bool = true,
                             tryCaptureGainMap: Bool, requireGainMapStrategy: Bool = false,
                             calibrateLightMap: Bool, preservePortraitLightMap: Bool, sample: String, fullResolution: Bool = false) throws -> StyleBatchOutput {
        var protectedSkin = false
        let rendered = reuseNativeProcessing && selection.isNeutral ? data : try still(
            data, selection: selection, nativeCapture: true, mainCamera: mainCamera, skinMatte: skinMatte,
            matchLiveMotion: live, liveSkin: liveSkin, reuseNativeProcessing: reuseNativeProcessing,
            tryCaptureGainMap: tryCaptureGainMap, requireGainMapStrategy: requireGainMapStrategy,
            didApplySkinProtection: { protectedSkin = $0 })
        let captureStyle = reuseNativeProcessing ? CapturedPhotoStyle(name: selection.cast, tone: selection.tone,
            color: selection.color, intensity: selection.intensity) : nil
        let output = try StyleBatchConversion.convert(rendered, date: nil, livePhoto: live, preservePhotoGraph: true,
            captureStyle: captureStyle, unstyledCapture: includeCaptureReversal && !selection.isNeutral ? data : nil,
            calibrateCaptureLightMap: calibrateLightMap, increaseLightMapHighlights: !preservePortraitLightMap && !protectedSkin,
            sample: sample, fullResolution: fullResolution)
        if calibrateLightMap && !selection.isNeutral {
            NativeLabLog.write(["stage":"a16_capture_light_map_policy", "sample":sample,
                                "outputSHA256":SystemPhotos.hash(output.data), "protectedSkin":protectedSkin,
                                "preservePortraitLightMap":preservePortraitLightMap])
        }
        return output
    }

    private func grade(_ image: CIImage, selection: CameraStyleSelection, liveSkin: LiveSkinProtection?,
                       preserveHighlights: Bool = false) throws -> CIImage {
        let result = try styled(image, with: selection, preserveHighlights: preserveHighlights)
        return Self.protectSkin(result, baseline: image, mask: liveSkin?.mask, strength: liveSkin?.strength ?? 0)
    }

    func renderMotionFrame(_ input: CVPixelBuffer, into output: CVPixelBuffer, selection: CameraStyleSelection,
                           displayTransform: CGAffineTransform, liveSkin: LiveSkinProtection?, exportSkin: Bool = false) throws -> CGImage? {
        let source = CIImage(cvPixelBuffer: input)
        let attachments = CVBufferCopyAttachments(input, .shouldPropagate)
        let space = attachments.flatMap { CVImageBufferCreateColorSpaceFromAttachments($0)?.takeRetainedValue() }
            ?? CGColorSpace(name: CGColorSpace.itur_709) ?? displaySpace
        let transfer = CVBufferCopyAttachment(input, kCVImageBufferTransferFunctionKey, nil) as? String
        let hdr = transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
            || transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        var rawSkin: LiveSkinProtection?
        if let liveSkin {
            let rawMask = liveSkin.aligned(to: source.extent.applying(displayTransform)).transformed(by: displayTransform.inverted())
            rawSkin = LiveSkinProtection(mask: rawMask, face: nil, strength: liveSkin.strength)
        }
        let styled = try grade(source, selection: selection, liveSkin: rawSkin, preserveHighlights: hdr)
        context.render(styled, to: output, bounds: source.extent, colorSpace: space)
        guard exportSkin, let rawSkin, rawSkin.strength > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: 256, height: 192)
        let matte = rawSkin.aligned(to: bounds).applyingFilter("CIExposureAdjust",
            parameters: [kCIInputEVKey: log2(min(1, rawSkin.strength))])
        guard let mask = context.createCGImage(matte, from: bounds, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray()) else {
            throw StyleRenderError.renderFailed
        }
        return mask
    }

    func auditSavedMotion(source: URL, result: URL, coverTime: CMTime, selection: CameraStyleSelection,
                          liveSkin: LiveSkinProtection?) async {
        let original = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        let graded = AVAssetImageGenerator(asset: AVURLAsset(url: result))
        for generator in [original, graded] {
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }
        do {
            let reference = CIImage(cgImage: try await original.image(at: coverTime).image)
            let exported = CIImage(cgImage: try await graded.image(at: coverTime).image)
            let expected = try grade(reference, selection: selection, liveSkin: liveSkin)
            NativeLabLog.write(["stage":"native_live_motion_pixels","cast":selection.cast,"tone":selection.tone,
                                "color":selection.color,"intensity":selection.intensity,
                                "frameTime":coverTime.seconds,
                                "skinStrength":liveSkin?.strength ?? 0,
                                "sourceToSavedRGBDifference":Self.distance(sample(reference), sample(exported)),
                                "styledReferenceToSavedRGBDifference":Self.distance(sample(expected), sample(exported))])
        } catch {
            NativeLabLog.write(["stage":"native_live_motion_audit_failed","error":error.localizedDescription])
        }
    }

    private static func distance(_ first: [UInt8], _ second: [UInt8]) -> Double {
        let count = first.count / 4
        var difference = 0
        for offset in stride(from: 0, to: first.count, by: 4) {
            for channel in 0..<3 {
                let index = offset + channel
                difference += abs(Int(first[index]) - Int(second[index]))
            }
        }
        return Double(difference) / Double(count * 3)
    }

    static func auditPortraitSample(_ data: Data) -> [String: Any] {
        let stage = "native_portrait_skin_audit"
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]),
              let mask = PortraitSkinMask.estimate(in: data) else {
            return ["stage":stage,"realPortrait":true,"detectedSkinMask":false]
        }
        let renderer = CameraStyleRendering()
        do {
            let look = CameraStyleSelection(cast: "WarmAuthentic", tone: -0.65, color: 0.75)
            let withoutProtection = try renderer.styled(image, with: look)
            let maskImage = CIImage(cgImage: mask)
            let protected = protectSkin(withoutProtection, baseline: image, mask: maskImage)
            let original = renderer.sample(image)
            let styled = renderer.sample(withoutProtection)
            let natural = renderer.sample(protected)
            let maskValues = renderer.sample(maskImage)
            var inside = 0
            var outside = 0
            var before = 0
            var after = 0
            var outsideDelta = 0
            for i in stride(from: 0, to: styled.count, by: 4) {
                if maskValues[i] >= 100 {
                    inside += 1
                    for c in i..<(i + 3) {
                        before += abs(Int(original[c]) - Int(styled[c]))
                        after += abs(Int(original[c]) - Int(natural[c]))
                    }
                } else if maskValues[i] == 0 {
                    outside += 1
                    for c in i..<(i + 3) { outsideDelta += abs(Int(styled[c]) - Int(natural[c])) }
                }
            }
            return ["stage":stage,"realPortrait":true,"detectedSkinMask":true,"skinSamplePixels":inside,
                    "backgroundSamplePixels":outside,"skinStyleShiftBefore":Double(before) / Double(max(1, inside * 3)),
                    "skinStyleShiftAfter":Double(after) / Double(max(1, inside * 3)),
                    "backgroundDifference":Double(outsideDelta) / Double(max(1, outside * 3))]
        } catch {
            return ["stage":stage,"error":error.localizedDescription]
        }
    }

    static func auditLiveMovie(_ url: URL, cover: Double) async throws -> [String: Any] {
        let renderer = CameraStyleRendering()
        let tracker = LiveSkinTracker()
        let look = CameraStyleSelection(cast: "Colorful", tone: -0.3, color: 0.33)
        var times: [Double] = [], strengths: [Double] = [], masks: [CGImage?] = []
        var keyMask: LiveSkinProtection?, offset = Double.infinity
        var detections = 0, recovered = 0
        let references = await LiveFaceReference.collect(in: url)
        _ = try await LinearThumbnailEncoder.renderMainVideo(videoURL: url) { input, output, pts, track in
            let source = CIImage(cvPixelBuffer: input)
            let transform = coreImageDisplayTransform(size: source.extent.size, track: track)
            let image = source.transformed(by: transform)
            let (observation, followed) = renderer.movieSkin(image, time: pts.seconds, references: references)
            if followed { recovered += 1 } else if observation != nil { detections += 1 }
            let skin = tracker.update(observation, at: pts.seconds)
            let distance = abs(pts.seconds - cover)
            if distance < offset { offset = distance; keyMask = skin }
            let export = times.count.isMultiple(of: 2)
            let mask = try renderer.renderMotionFrame(input, into: output, selection: look,
                displayTransform: transform, liveSkin: skin, exportSkin: export)
            if export { masks.append(mask) }
            times.append(pts.seconds)
            strengths.append(skin?.strength ?? 0)
        }
        guard let index = times.indices.min(by: { abs(times[$0] - cover) < abs(times[$1] - cover) }),
              abs(times[index] - cover) < 0.12 else { throw StyleBatchError.invalidOutput }
        let track = try PortraitSkinMask.encodeLiveTrack(masks)
        var keyMaskDigest = ""
        if let keyMask, let picture = renderer.context.createCGImage(keyMask.mask, from: keyMask.mask.extent),
           let bytes = UIImage(cgImage: picture).pngData() {
            try bytes.write(to: url.deletingLastPathComponent().appending(path: "LiveSkinReplay-key.png"), options: .atomic)
            keyMaskDigest = SystemPhotos.hash(bytes)
        }
        return ["stage":"native_live_skin_replay", "frames":times.count, "detected":detections,
                "keyMaskSHA256":keyMaskDigest, "references":references.count, "opticallyTracked":recovered, "protected":strengths.filter { $0 > 0 }.count, "keyIndex":index, "keyTime":times[index],
                "frameTimes":times, "directReferenceTimes":references.filter { !$0.isTracked }.map(\.seconds),
                "trackedReferenceTimes":references.filter(\.isTracked).map(\.seconds),
                "strengths":strengths, "matteSamples":track == nil ? 0 : masks.count]
    }

    static func auditLivePortraitSample(_ data: Data) -> [String: Any] {
        let stage = "native_live_portrait_audit"
        guard let original = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            return ["stage":stage,"error":"Portrait fixture unavailable"]
        }
        let renderer = CameraStyleRendering()
        let offsets: [CGFloat] = [0, 12, 24, 36, 48, 60]
        let frames = offsets.map { original.clampedToExtent().transformed(by: .init(translationX: $0, y: 0)).cropped(to: original.extent) }
        let observations = frames.map(renderer.skinObservation)
        let looks = [CameraStyleSelection(cast: "Colorful", tone: -0.30, color: 0.33),
                     CameraStyleSelection(cast: "WarmAuthentic", tone: -0.40, color: 0.60),
                     CameraStyleSelection(cast: "Cool", tone: 0.35, color: -0.40)]
        do {
            let audits = try looks.map { look -> [String: Any] in
                let tracker = LiveSkinTracker()
                var strength: [Double] = []
                var inside = 0, outside = 0, before = 0, after = 0, background = 0
                for (index, frame) in frames.enumerated() {
                    let skin = tracker.update(index == 2 ? nil : observations[index], at: Double(index) / 15)
                    strength.append(skin?.strength ?? 0)
                    guard let skin else { continue }
                    let base = renderer.sample(frame)
                    let styled = renderer.sample(try renderer.styled(frame, with: look))
                    let protected = renderer.sample(try renderer.grade(frame, selection: look, liveSkin: skin))
                    let mask = renderer.sample(skin.mask)
                    for i in stride(from: 0, to: styled.count, by: 4) {
                        if mask[i] >= 100 {
                            inside += 1
                            for c in i..<(i + 3) {
                                before += abs(Int(base[c]) - Int(styled[c]))
                                after += abs(Int(base[c]) - Int(protected[c]))
                            }
                        } else if mask[i] == 0 {
                            outside += 1
                            for c in i..<(i + 3) { background += abs(Int(styled[c]) - Int(protected[c])) }
                        }
                    }
                }
                return ["cast":look.cast,"strengthByFrame":strength,"skinSamplePixels":inside,
                        "skinStyleShiftBefore":Double(before) / Double(max(1, inside * 3)),
                        "skinStyleShiftAfter":Double(after) / Double(max(1, inside * 3)),
                        "backgroundDifference":Double(background) / Double(max(1, outside * 3))]
            }
            let centers = observations.compactMap { $0?.face?.midX }
            return ["stage":stage,"frameCount":frames.count,"faceDetectionFrames":observations.compactMap { $0 }.count,
                    "simulatedMissAtFrame":2,"faceHorizontalTravel":(centers.max() ?? 0) - (centers.min() ?? 0),"styles":audits]
        } catch {
            return ["stage":stage,"error":error.localizedDescription]
        }
    }

    static func denoise(_ image: CIImage, level: Float) -> CIImage {
        guard level > 0 else { return image }
        let filter = CIFilter.noiseReduction()
        filter.inputImage = image.clampedToExtent()
        filter.noiseLevel = level
        filter.sharpness = 0.22
        guard let smoothed = filter.outputImage else { return image }

        let shadowMask = CIFilter.colorMatrix()
        let weights = CIVector(x: -0.55276, y: -1.85952, z: -0.18772, w: 0)
        shadowMask.inputImage = image
        shadowMask.rVector = weights
        shadowMask.gVector = weights
        shadowMask.bVector = weights
        shadowMask.biasVector = CIVector(x: 1.05, y: 1.05, z: 1.05, w: 0)
        guard let mask = shadowMask.outputImage else { return image }
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = mask
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        let blend = CIFilter.blendWithMask()
        blend.inputImage = smoothed
        blend.backgroundImage = image
        blend.maskImage = clamp.outputImage
        return blend.outputImage?.cropped(to: image.extent) ?? image
    }

    static func protectSkin(_ styled: CIImage, baseline: CIImage, mask: CIImage?, strength: Double = 1) -> CIImage {
        guard let mask, mask.extent.width > 0, mask.extent.height > 0, strength > 0 else { return styled }
        let aligned = mask.transformed(by: .init(translationX: -mask.extent.minX, y: -mask.extent.minY))
            .transformed(by: .init(scaleX: styled.extent.width / mask.extent.width,
                                   y: styled.extent.height / mask.extent.height))
            .transformed(by: .init(translationX: styled.extent.minX, y: styled.extent.minY))
        let weight = CIFilter.colorMatrix()
        weight.inputImage = aligned
        let amount = CGFloat(0.28 * min(1, strength))
        weight.rVector = CIVector(x: amount, y: 0, z: 0, w: 0)
        weight.gVector = CIVector(x: 0, y: amount, z: 0, w: 0)
        weight.bVector = CIVector(x: 0, y: 0, z: amount, w: 0)
        let blend = CIFilter.blendWithMask()
        blend.inputImage = baseline
        blend.backgroundImage = styled
        blend.maskImage = weight.outputImage
        return blend.outputImage?.cropped(to: styled.extent) ?? styled
    }

    private func logComparison(stage: String, source: CIImage, result: CIImage, selection: CameraStyleSelection) {
        let baseline = sample(source)
        let styled = sample(result)
        var channelDifference = 0
        var maxChannelSpread = 0
        for i in stride(from: 0, to: styled.count, by: 4) {
            let red = Int(styled[i])
            let green = Int(styled[i + 1])
            let blue = Int(styled[i + 2])
            channelDifference += abs(Int(baseline[i]) - red) +
                abs(Int(baseline[i + 1]) - green) + abs(Int(baseline[i + 2]) - blue)
            maxChannelSpread = max(maxChannelSpread, max(red, green, blue) - min(red, green, blue))
        }
        NativeLabLog.write([
            "stage": stage, "cast": selection.cast, "tone": selection.tone, "color": selection.color,
            "intensity": selection.intensity, "width": Int(result.extent.width), "height": Int(result.extent.height),
            "meanAbsoluteRGBDifference": Double(channelDifference) / Double(styled.count / 4 * 3),
            "maxOutputRGBChannelSpread": maxChannelSpread
        ])
    }

    private func sample(_ image: CIImage) -> [UInt8] {
        let side = 32
        let size = CGFloat(side)
        let extent = image.extent
        let normalized = image.transformed(by: .init(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: .init(scaleX: size / extent.width, y: size / extent.height))
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.render(normalized, toBitmap: base, rowBytes: side * 4,
                           bounds: CGRect(x: 0, y: 0, width: size, height: size),
                           format: .RGBA8, colorSpace: displaySpace)
        }
        return bytes
    }

    static func verifyPixels() -> [String: Any] {
        let renderer = CameraStyleRendering()
        let source = CIImage(color: CIColor(red: 0.45, green: 0.34, blue: 0.28))
            .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        func pixels(_ look: CameraStyleSelection) throws -> [UInt8] {
            let image = try renderer.styled(source, with: look)
            var bytes = [UInt8](repeating: 0, count: 8 * 8 * 4)
            bytes.withUnsafeMutableBytes { buffer in
                if let base = buffer.baseAddress {
                    renderer.context.render(image, toBitmap: base, rowBytes: 32, bounds: source.extent,
                                            format: .RGBA8, colorSpace: renderer.displaySpace)
                }
            }
            return bytes
        }
        do {
            let control = try pixels(.init())
            let warm = try pixels(.init(cast: "WarmAuthentic", tone: -0.8, color: 0.8))
            let warmOtherTone = try pixels(.init(cast: "WarmAuthentic", tone: 0.8, color: 0.8))
            let warmOtherColor = try pixels(.init(cast: "WarmAuthentic", tone: -0.8, color: -0.8))
            let cool = try pixels(.init(cast: "Cool", tone: 0.8, color: -0.8))
            let stark = try pixels(.init(cast: "StarkBW"))
            let gray = try pixels(.init(cast: "LongGray"))
            let natural = try pixels(.init(cast: "Neutral"))
            let naturalTone = try pixels(.init(cast: "Neutral", tone: 0.8))
            let naturalColor = try pixels(.init(cast: "Neutral", color: -0.8))
            let repeated = try pixels(.init())
            return ["stage": "camera_software_style_cube_audit", "baselineStable": control == repeated,
                    "warmChanged": control != warm, "coolChanged": control != cool, "stylesDiffer": warm != cool,
                    "toneAxisChanged": warm != warmOtherTone, "colorAxisChanged": warm != warmOtherColor,
                    "neutralToneAxisChanged": natural != naturalTone, "neutralColorAxisChanged": natural != naturalColor,
                    "neutralRGB":Array(natural.prefix(3)), "neutralToneRGB":Array(naturalTone.prefix(3)),
                    "neutralColorRGB":Array(naturalColor.prefix(3)),
                    "standardRGB": Array(control.prefix(3)), "warmRGB": Array(warm.prefix(3)),
                    "coolRGB": Array(cool.prefix(3)), "starkRGB": Array(stark.prefix(3)),
                    "grayRGB": Array(gray.prefix(3))]
        } catch {
            return ["stage": "camera_software_style_cube_audit", "error": error.localizedDescription]
        }
    }
}

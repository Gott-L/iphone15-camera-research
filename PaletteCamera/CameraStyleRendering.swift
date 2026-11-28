import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import StylePortCore

struct CameraStyleSelection: Equatable, Sendable {
    var cast = "Standard"
    var tone = 0.0
    var color = 0.0
    var intensity = 1.0

    var isNeutral: Bool { intensity == 0 || (cast == "Standard" && tone == 0 && color == 0) }
    var isMonochrome: Bool { cast == "StarkBW" || cast == "LongGray" }

    var rendererOptions: [String: String] {
        ["engine": "proxy", "cast": cast, "tone": String(tone), "color": String(color), "intensity": String(intensity)]
    }
}

/// Reuse the same color transform for the live view and full-resolution stills.
/// Sampling is done only when parameters change. Core Image applies the table on the GPU.
final class CameraStyleRendering {
    private let displaySpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: linearSpace, .cacheIntermediates: false])
    private var proxy: PaletteSoftwareRenderer?
    private var cachedSelection: CameraStyleSelection?
    private var cachedCube: Data?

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

    func preview(_ buffer: CVPixelBuffer, selection: CameraStyleSelection, audit: Bool) throws -> CGImage {
        let source = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 768 / max(source.extent.width, source.extent.height))
        let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let output = try styled(small, with: selection)
        guard let picture = context.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: displaySpace) else {
            throw StyleRenderError.renderFailed
        }
        if audit {
            logComparison(stage: "camera_software_style_preview_pixels", source: small,
                          result: CIImage(cgImage: picture), selection: selection)
        }
        return picture
    }

    func still(_ data: Data, selection: CameraStyleSelection, nativeCapture: Bool = false,
               mainCamera: Bool = false, skinMatte: CIImage? = nil) throws -> Data {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw StyleRenderError.renderFailed
        }
        var metadata = image.properties
        let orientation = (metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.int32Value ?? 1
        metadata[kCGImagePropertyOrientation as String] = 1
        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? 0
        let noiseLevel = nativeCapture && mainCamera && iso >= 320 ? Float(min(0.035, 0.014 + (iso - 320) * 0.000024)) : 0
        var skin: CIImage?
        var skinSource = "none"
        if nativeCapture, !selection.isMonochrome, !selection.isNeutral {
            if let skinMatte {
                skin = skinMatte.oriented(forExifOrientation: orientation)
                skinSource = "camera"
            } else if let estimated = PortraitSkinMask.estimate(in: data) {
                skin = CIImage(cgImage: estimated)
                skinSource = "vision"
            }
        }
        func adjusted(_ input: CIImage, preserveHighlights: Bool) throws -> CIImage {
            let cleaned = Self.denoise(input, level: noiseLevel)
            let styledImage = try styled(cleaned, with: selection, preserveHighlights: preserveHighlights)
            return Self.protectSkin(styledImage, baseline: cleaned, mask: skin)
        }
        let output = try adjusted(image, preserveHighlights: false).settingProperties(metadata)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        var options: [CIImageRepresentationOption: Any] = [quality: 0.98]
        var originalHeadroom: Float = 1
        if #available(iOS 18, *), nativeCapture,
           let expanded = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]),
           expanded.contentHeadroom > 1.01 {
            originalHeadroom = expanded.contentHeadroom
            options[.hdrImage] = try adjusted(expanded, preserveHighlights: true)
        }
        guard let heic = context.heifRepresentation(of: output, format: .RGBA8, colorSpace: displaySpace,
                                                     options: options) else {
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
        if nativeCapture {
            var outputHeadroom: Float = 1
            if #available(iOS 18, *) {
                outputHeadroom = CIImage(data: heic, options: [.expandToHDR: true])?.contentHeadroom ?? 1
            }
            NativeLabLog.write(["stage":"native_still_quality","mainCamera":mainCamera,"iso":iso,
                                "noiseReductionLevel":noiseLevel,"skinMatteApplied":skin != nil,"skinMatteSource":skinSource,
                                "originalHDRHeadroom":originalHeadroom,"renderedHDRHeadroom":outputHeadroom])
        }
        return nativeCapture ? try RasterImport.attachCameraExif(to: heic, from: data, captureDate: nil) : heic
    }

    static func denoise(_ image: CIImage, level: Float) -> CIImage {
        guard level > 0 else { return image }
        let filter = CIFilter.noiseReduction()
        filter.inputImage = image.clampedToExtent()
        filter.noiseLevel = level
        filter.sharpness = 0.22
        return filter.outputImage?.cropped(to: image.extent) ?? image
    }

    static func protectSkin(_ styled: CIImage, baseline: CIImage, mask: CIImage?) -> CIImage {
        guard let mask, mask.extent.width > 0, mask.extent.height > 0 else { return styled }
        let aligned = mask.transformed(by: .init(translationX: -mask.extent.minX, y: -mask.extent.minY))
            .transformed(by: .init(scaleX: styled.extent.width / mask.extent.width,
                                   y: styled.extent.height / mask.extent.height))
            .transformed(by: .init(translationX: styled.extent.minX, y: styled.extent.minY))
        let weight = CIFilter.colorMatrix()
        weight.inputImage = aligned
        weight.rVector = CIVector(x: 0.28, y: 0, z: 0, w: 0)
        weight.gVector = CIVector(x: 0, y: 0.28, z: 0, w: 0)
        weight.bVector = CIVector(x: 0, y: 0, z: 0.28, w: 0)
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

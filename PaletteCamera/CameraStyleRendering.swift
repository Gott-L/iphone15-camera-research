import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

struct CameraStyleSelection: Equatable, Sendable {
    var cast = "Standard"
    var tone = 0.0
    var color = 0.0
    var intensity = 1.0

    var isNeutral: Bool { intensity == 0 || (cast == "Standard" && tone == 0 && color == 0) }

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

    func styled(_ image: CIImage, with selection: CameraStyleSelection) throws -> CIImage {
        if selection.isNeutral { return image }
        if selection != cachedSelection {
            if proxy == nil { proxy = PaletteSoftwareRenderer(configuration: selection.rendererOptions) }
            cachedCube = proxy?.colorCube(options: selection.rendererOptions)
            cachedSelection = selection
        }
        guard let cachedCube else { throw StyleRenderError.renderFailed }
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = image
        filter.cubeDimension = 17
        filter.cubeData = cachedCube
        filter.colorSpace = linearSpace
        filter.extrapolate = false
        guard let output = filter.outputImage else { throw StyleRenderError.renderFailed }
        return output
    }

    func preview(_ buffer: CVPixelBuffer, selection: CameraStyleSelection) throws -> CGImage {
        let source = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 768 / max(source.extent.width, source.extent.height))
        let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let output = try styled(small, with: selection)
        guard let picture = context.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: displaySpace) else {
            throw StyleRenderError.renderFailed
        }
        return picture
    }

    func still(_ data: Data, selection: CameraStyleSelection) throws -> Data {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw StyleRenderError.renderFailed
        }
        var metadata = image.properties
        metadata[kCGImagePropertyOrientation as String] = 1
        let output = try styled(image, with: selection).settingProperties(metadata)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let heic = context.heifRepresentation(of: output, format: .RGBA8, colorSpace: displaySpace,
                                                     options: [quality: 0.98]) else {
            throw StyleRenderError.renderFailed
        }
        guard let decoded = CGImageSourceCreateWithData(heic as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == Int(image.extent.width),
              properties[kCGImagePropertyPixelHeight] as? Int == Int(image.extent.height) else {
            throw StyleRenderError.renderFailed
        }
        return heic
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
            let cool = try pixels(.init(cast: "Cool", tone: 0.8, color: -0.8))
            let repeated = try pixels(.init())
            return ["stage": "camera_software_style_cube_audit", "baselineStable": control == repeated,
                    "warmChanged": control != warm, "coolChanged": control != cool, "stylesDiffer": warm != cool,
                    "standardRGB": Array(control.prefix(3)), "warmRGB": Array(warm.prefix(3)),
                    "coolRGB": Array(cool.prefix(3))]
        } catch {
            return ["stage": "camera_software_style_cube_audit", "error": error.localizedDescription]
        }
    }
}

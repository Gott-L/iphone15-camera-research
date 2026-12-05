import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

enum SceneStatisticsMode: Equatable {
    case donor
    case target
    case toneOnly
    case neutral
}

enum StyleMaps {
    static let lightMapSize = 32
    static let lightMapFloor = 0.040741
    static let linearImageScale = 0.166
    static let cMapSlope = 0.7774
    static let cMapIntercept = 0.0294
    static let dMapSlope = 0.6542
    static let dMapIntercept = -0.0128
    static let sceneStatisticFields = [
        "blackPoint", "highKey", "p02", "p10", "p25",
        "p50", "p75", "p98", "whitePoint"
    ]

    static func sRGBToLinear(_ component: Double) -> Double {
        component <= 0.04045
            ? component / 12.92
            : pow((component + 0.055) / 1.055, 2.4)
    }

    static func percentile(_ sorted: [Double], _ quantile: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let position = quantile * Double(sorted.count - 1)
        let lower = Int(floor(position))
        let upper = min(lower + 1, sorted.count - 1)
        let fraction = position - Double(lower)
        return sorted[lower] * (1 - fraction) + sorted[upper] * fraction
    }

    static func statisticsBlock(
        sorted: [Double],
        highKey: Double
    ) -> [(String, BinaryPlistValue)] {
        [
            ("blackPoint", .real(percentile(sorted, 0.001))),
            ("highKey", .real(highKey)),
            ("p02", .real(percentile(sorted, 0.02))),
            ("p10", .real(percentile(sorted, 0.10))),
            ("p25", .real(percentile(sorted, 0.25))),
            ("p50", .real(percentile(sorted, 0.50))),
            ("p75", .real(percentile(sorted, 0.75))),
            ("p98", .real(percentile(sorted, 0.98))),
            ("whitePoint", .real(percentile(sorted, 0.999)))
        ]
    }

    static func linearLuma(fromRGB rgb: Bytes) -> [Double] {
        var lookup = [Double](repeating: 0, count: 256)
        for value in 0..<256 { lookup[value] = sRGBToLinear(Double(value) / 255) }
        var output = [Double](repeating: 0, count: rgb.count / 3)
        var source = 0
        for index in output.indices {
            output[index] = 0.2126 * lookup[Int(rgb[source])]
                + 0.7152 * lookup[Int(rgb[source + 1])]
                + 0.0722 * lookup[Int(rgb[source + 2])]
            source += 3
        }
        return output
    }

    private static func halfBits(_ value: Double) -> UInt16 {
        let float = Float(value)
        let bits = float.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exponent = Int((bits >> 23) & 0xff) - 127 + 15
        let mantissa = UInt16((bits & 0x7fffff) >> 13)
        if exponent <= 0 { return sign }
        if exponent >= 0x1f { return sign | 0x7c00 }
        return sign | UInt16(exponent << 10) | mantissa
    }

    static func packFloat16LittleEndian(_ values: [Double]) -> Bytes {
        var output = Bytes()
        output.reserveCapacity(values.count * 2)
        for value in values {
            let bits = halfBits(value)
            output.append(UInt8(bits & 0xff))
            output.append(UInt8(bits >> 8))
        }
        return output
    }

    /// The 32x32 FP16 c/d maps from a linear-luma grid. Native maps use the stored
    /// orientation as is (v0.6.2; earlier builds turned the grid 180 degrees).
    static func buildLightMaps(from linearGrid: [Double]) -> (Bytes, Bytes) {
        func make(slope: Double, intercept: Double) -> Bytes {
            packFloat16LittleEndian(linearGrid.map {
                max(lightMapFloor, min(1, slope * $0 + intercept))
            })
        }
        return (
            make(slope: cMapSlope, intercept: cMapIntercept),
            make(slope: dMapSlope, intercept: dMapIntercept)
        )
    }

    /// Lab estimate from perceptual luma at the centers of 32 equal-width bins.
    /// Measured from four paired iPhone 15 captures with the Photos editor set to Standard.
    static func calibratedCaptureMap(fromRGB rgb: Bytes, increaseHighlights: Bool) -> Bytes {
        let knots = [0.040741, 0.040741, 0.040741, 0.040741, 0.044418, 0.073456, 0.093750, 0.122437,
                     0.152100, 0.173340, 0.203369, 0.241577, 0.285400, 0.331055, 0.381592, 0.431274,
                     0.478027, 0.500000]
        let values = stride(from: 0, to: rgb.count, by: 3).map { pixel in
            let luma = (0.2126 * Double(rgb[pixel]) + 0.7152 * Double(rgb[pixel + 1])
                        + 0.0722 * Double(rgb[pixel + 2])) / 255.0
            let position = min(Double(knots.count - 1), max(0, 32 * luma - 0.5))
            let low = Int(position)
            let high = min(low + 1, knots.count - 1)
            let calibrated = knots[low] + (position - Double(low)) * (knots[high] - knots[low])
            guard increaseHighlights else { return calibrated }
            // Use the measured correction above the bright midtones. The portrait path
            // keeps the earlier map because its replays already had darker highlights.
            let highlightWeight = min(1, max(0, (luma - 0.55) / 0.30))
            return min(1, calibrated + 0.50 * highlightWeight)
        }
        return packFloat16LittleEndian(values)
    }
}

enum NativeImageAnalyzer {
    static func captureLightMap(from original: Bytes, matching target: Bytes,
                                renderedPreview: Bytes?, increaseHighlights: Bool) throws -> (map: Bytes, reusedPreview: Bool) {
        let source = try HEIF.discover(original)
        let destination = try HEIF.discover(target)
        let sourceSize = HEIF.dimensions(source.properties, itemID: source.primary)
        let destinationSize = HEIF.dimensions(destination.properties, itemID: destination.primary)
        func orientation(_ data: Bytes, _ graph: HEIF.Discovery) throws -> (turns: Int, mirror: Int?) {
            let rotation = try HEIF.propertyBytes(data, table: graph.properties, itemID: graph.primary, type: "irot")
            let mirror = try HEIF.propertyBytes(data, table: graph.properties, itemID: graph.primary, type: "imir")
            return (Int(rotation?.last ?? 0) & 3, (mirror?.last).map { Int($0) & 1 })
        }
        let sourceOrientation = try orientation(original, source)
        let destinationOrientation = try orientation(target, destination)
        let sourceDisplay = sourceOrientation.turns.isMultiple(of: 2) ? sourceSize : (sourceSize.1, sourceSize.0)
        let destinationDisplay = destinationOrientation.turns.isMultiple(of: 2) ? destinationSize : (destinationSize.1, destinationSize.0)
        guard sourceDisplay.0 != nil, sourceDisplay.1 != nil, sourceDisplay == destinationDisplay else {
            throw StylePortError.invalidData("The native and styled captures have different display dimensions.")
        }
        let size = StyleMaps.lightMapSize
        let last = size - 1
        typealias Point = (x: Int, y: Int)
        func rotate(_ position: Point, by quarterTurns: Int) -> Point {
            switch quarterTurns & 3 {
            case 1: return (position.y, last - position.x)
            case 2: return (last - position.x, last - position.y)
            case 3: return (last - position.y, position.x)
            default: return position
            }
        }
        func mirror(_ position: Point, axis: Int?) -> Point {
            switch axis {
            case 0: return (last - position.x, position.y)
            case 1: return (position.x, last - position.y)
            default: return position
            }
        }
        let previewGrid = renderedPreview.flatMap { try? rgb(from: $0, width: size, height: size) }
        let grid = try previewGrid ?? rgb(from: original, width: size, height: size)
        let storedRows = (0 ..< size * size).flatMap { cell -> ArraySlice<UInt8> in
            let destinationCell = (x: cell % size, y: cell / size)
            let displayCell = rotate(mirror(destinationCell, axis: destinationOrientation.mirror), by: destinationOrientation.turns)
            let sourceCell = previewGrid != nil ? displayCell :
                mirror(rotate(displayCell, by: -sourceOrientation.turns), axis: sourceOrientation.mirror)
            // The bitmap decode returns the bottom row first. HEIF light maps use stored image row order.
            let offset = ((last - sourceCell.y) * size + sourceCell.x) * 3
            return grid[offset ..< offset + 3]
        }
        return (StyleMaps.calibratedCaptureMap(fromRGB: storedRows, increaseHighlights: increaseHighlights), previewGrid != nil)
    }

    /// The photo's embedded thumbnail as a one-item HEIC, or nil without one. Its irot/imir
    /// are left out, so it decodes in the stored orientation the statistics and light maps
    /// are measured in. Port of thumbnailHeic in web/src/decode.js.
    static func thumbnailHEIC(_ data: Bytes) throws -> Bytes? {
        let discovery = try HEIF.discover(data)
        guard let thumbnail = discovery.thumbnail else { return nil }
        let properties = try HEIF.associatedProperties(
            data,
            table: discovery.properties,
            itemID: thumbnail
        ).filter { $0.property.type != "irot" && $0.property.type != "imir" }
        guard properties.contains(where: { $0.property.type == "hvcC" }) else { return nil }
        let payload = try HEIF.extractItem(data, locations: discovery.locations, itemID: thumbnail)
        func full(_ version: UInt8) -> Bytes { [version, 0, 0, 0] }
        let ipco = makeBox("ipco", payload: concatenated(properties.map(\.bytes)))
        let ipma = makeBox("ipma", payload: concatenated([
            full(0), bigEndianBytes(1, count: 4), bigEndianBytes(1, count: 2),
            [UInt8(properties.count)],
            properties.enumerated().map {
                UInt8(($0.element.association.essential ? 0x80 : 0) | ($0.offset + 1))
            }
        ]))
        let infe = makeBox("infe", payload: concatenated([
            full(2), bigEndianBytes(1, count: 2), bigEndianBytes(0, count: 2),
            Bytes("hvc1".utf8), [0]
        ]))
        func parts(_ offset: Int) -> Bytes {
            concatenated([
                makeBox("hdlr", payload: full(0) + bigEndianBytes(0, count: 4)
                    + Bytes("pict".utf8) + Bytes(repeating: 0, count: 13)),
                makeBox("pitm", payload: full(0) + bigEndianBytes(1, count: 2)),
                makeBox("iinf", payload: full(0) + bigEndianBytes(1, count: 2) + infe),
                makeBox("iprp", payload: ipco + ipma),
                makeBox("iloc", payload: concatenated([
                    full(1), [0x44, 0x00], bigEndianBytes(1, count: 2), bigEndianBytes(1, count: 2),
                    bigEndianBytes(0, count: 2), bigEndianBytes(0, count: 2),
                    bigEndianBytes(1, count: 2), bigEndianBytes(offset, count: 4),
                    bigEndianBytes(payload.count, count: 4)
                ]))
            ])
        }
        let ftyp = makeBox("ftyp", payload: Bytes("heic".utf8) + bigEndianBytes(0, count: 4)
            + Bytes("mif1".utf8) + Bytes("heic".utf8))
        let metaLength = makeBox("meta", payload: full(0) + parts(0)).count
        let meta = makeBox("meta", payload: full(0) + parts(ftyp.count + metaLength + 8))
        return concatenated([ftyp, meta, makeBox("mdat", payload: payload)])
    }

    /// Decode and resample to width x height in stored orientation; packed RGB bytes.
    static func rgb(from data: Bytes, width: Int, height: Int) throws -> Bytes {
        #if canImport(ImageIO)
        guard width > 0, height > 0,
              let source = CGImageSourceCreateWithData(Data(data) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            throw StylePortError.invalidData("ImageIO could not decode the HEIC primary image.")
        }

        let bytesPerRow = width * 4
        var rgba = Bytes(repeating: 0, count: bytesPerRow * height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw StylePortError.invalidData("Core Graphics could not create an sRGB space.")
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drewImage = rgba.withUnsafeMutableBytes { storage -> Bool in
            guard let base = storage.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return false }
            context.interpolationQuality = .high
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drewImage else {
            throw StylePortError.invalidData("Core Graphics could not create a decode buffer.")
        }

        var rgb = Bytes(repeating: 0, count: width * height * 3)
        var destination = 0
        for source in stride(from: 0, to: rgba.count, by: 4) {
            rgb[destination] = rgba[source]
            rgb[destination + 1] = rgba[source + 1]
            rgb[destination + 2] = rgba[source + 2]
            destination += 3
        }
        return rgb
        #else
        throw StylePortError.invalidData("No image decoder on this platform.")
        #endif
    }
}

import Foundation
import ImageIO

enum CaptureEvidence {
    /// Inspects the delivered HEIC itself, without re-encoding or exporting scene data.
    static func inspect(_ data: Data) -> [String: Any] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return ["stage":"native_capture_container", "decodable":false]
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any] ?? [:]
        let types: [(String, CFString)] = [
            ("hdrGainMap", kCGImageAuxiliaryDataTypeHDRGainMap),
            ("depth", kCGImageAuxiliaryDataTypeDepth), ("disparity", kCGImageAuxiliaryDataTypeDisparity),
            ("portraitMatte", kCGImageAuxiliaryDataTypePortraitEffectsMatte),
            ("skinMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte),
            ("hairMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte),
            ("teethMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte),
            ("glassesMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte)
        ]
        var auxiliaries: [String:Any] = [:]
        for (name, type) in types {
            let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [CFString:Any]
            let description = info?[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString:Any] ?? [:]
            var entry: [String:Any] = ["present":info != nil]
            if let bytes = info?[kCGImageAuxiliaryDataInfoData] as? Data { entry["bytes"] = bytes.count }
            // Description scalar dimensions only; metadata values stay on the device.
            for key in ["Width", "Height", "BytesPerRow", "PixelFormat"] {
                if let number = description[key as CFString] as? NSNumber { entry[key] = number }
            }
            auxiliaries[name] = entry
        }
        return ["stage":"native_capture_container", "decodable":true, "bytes":data.count,
            "width":properties[kCGImagePropertyPixelWidth] ?? 0, "height":properties[kCGImagePropertyPixelHeight] ?? 0,
            "auxiliaries":auxiliaries,
            "limitation":"Gain-map/matte presence is not proof of iPhone 16 HDR, skin rendering or noise reduction equivalence"]
    }
}

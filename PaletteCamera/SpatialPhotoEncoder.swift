import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@available(iOS 18.0, *)
enum SpatialPhotoEncoder {
    enum Failure: Error { case invalidGeometry, encode, verification }

    static func encodeLabCapture(_ id: UUID) throws -> URL {
        let folder = URL.documentsDirectory.appending(path: "StereoPairs").appending(path: id.uuidString)
        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "pair.json"))) as? [String: Any]
        let geometry = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "rectification.json"))) as? [String: Any]
        guard original?["pair"] as? String == id.uuidString,
              let transform = original?["wideToUltraColumnMajorMM"] as? [Double], transform.count == 12,
              let geometry, let baseline = geometry["baselineMM"] as? Double,
              let k = geometry["rectifiedIntrinsicsRowMajor"] as? [Double],
              let median = geometry["medianVerticalErrorPx"] as? Double, median < 1,
              let p90 = geometry["p90VerticalErrorPx"] as? Double, p90 <= 2,
              let matches = geometry["mutualMatches"] as? Int, matches >= 30 else { throw Failure.invalidGeometry }
        let measuredBaseline = sqrt(transform.suffix(3).reduce(0) { $0 + $1 * $1 })
        guard abs(baseline - measuredBaseline) < 0.001 else { throw Failure.invalidGeometry }
        func eye(_ name: String) throws -> CGImage {
            let file = folder.appending(path: name + "-rectified.png")
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(source) == 1,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure.encode }
            return image
        }
        let encoded = try encode(left: eye("left"), right: eye("right"), baselineMM: measuredBaseline, intrinsics: k)
        let output = folder.appending(path: "spatial.heic")
        try encoded.write(to: output, options: .atomic)
        return output
    }

    /// Images must already share rectified intrinsics with horizontal, correctly ordered disparity.
    static func encode(left: CGImage, right: CGImage, baselineMM: Double, intrinsics: [Double]) throws -> Data {
        guard left.width == right.width, left.height == right.height, baselineMM.isFinite, baselineMM > 0,
              intrinsics.count == 9, intrinsics.allSatisfy({ $0.isFinite }),
              intrinsics[0] > 0, intrinsics[4] > 0, intrinsics[8] == 1,
              intrinsics[1] == 0, intrinsics[3] == 0, intrinsics[6] == 0, intrinsics[7] == 0 else {
            throw Failure.invalidGeometry
        }
        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(encoded, UTType.heic.identifier as CFString, 2,
                       [kCGImagePropertyPrimaryImage: 0] as CFDictionary) else { throw Failure.encode }
        for (image, isLeft) in [(left, true), (right, false)] {
            let eyeKey = isLeft ? kCGImagePropertyGroupImageIsLeftImage : kCGImagePropertyGroupImageIsRightImage
            let group: [CFString: Any] = [kCGImagePropertyGroupIndex: 0,
                kCGImagePropertyGroupType: kCGImagePropertyGroupTypeStereoPair, eyeKey: true,
                kCGImagePropertyGroupImageDisparityAdjustment: 0]
            let extrinsics: [CFString: Any] = [
                kIIOCameraExtrinsics_Position: [isLeft ? 0.0 : baselineMM / 1000.0, 0.0, 0.0],
                kIIOCameraExtrinsics_Rotation: [1.0,0,0,0,1,0,0,0,1]]
            let model: [CFString: Any] = [kIIOCameraModel_Intrinsics: intrinsics,
                kIIOCameraModel_ModelType: kIIOCameraModelType_SimplifiedPinhole]
            let heif: [CFString: Any] = [kIIOMetadata_CameraExtrinsicsKey: extrinsics,
                                         kIIOMetadata_CameraModelKey: model]
            let props: [CFString: Any] = [kCGImagePropertyGroups: group, kCGImagePropertyHEIFDictionary: heif,
                                          kCGImagePropertyHasAlpha: false, kCGImageDestinationLossyCompressionQuality: 0.95]
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw Failure.encode }
        let data = encoded as Data
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 2,
              let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
              let groups = properties[kCGImagePropertyGroups] as? [[CFString: Any]],
              groups.contains(where: { ($0[kCGImagePropertyGroupType] as? String) == (kCGImagePropertyGroupTypeStereoPair as String) })
        else { throw Failure.verification }
        return data
    }
}

import CoreGraphics
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

@available(iOS 18.0, *)
enum SpatialPhotoEncoder {
    enum Failure: Error { case invalidGeometry, encode, verification }

    static func rectifyLabCapture(_ pair: UUID) throws -> [String: Any] {
        let folder = URL.documentsDirectory.appending(path: "StereoPairs").appending(path: pair.uuidString)
        let start = Date()
        let result = try StereoRectification.rectify(pair: pair, at: folder)
        var record: [String: Any] = [
            "stage": "native_spatial_rectification", "pair": pair.uuidString, "alignment": result.metrics.receipt,
            "baselineMM": result.baseline, "rectifiedIntrinsicsRowMajor": result.intrinsics,
            "width": result.left.width, "height": result.left.height, "rectificationSeconds": Date().timeIntervalSince(start)]
        if result.metrics.accepted {
            let data = try encode(left: result.left, right: result.right, baselineMM: result.baseline, intrinsics: result.intrinsics)
            let file = "spatial-native.heic"
            try data.write(to: folder.appending(path: file), options: .atomic)
            record["file"] = file
            record["sha256"] = SystemPhotos.hash(data)
        }
        return record
    }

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

@available(iOS 18, *)
actor SpatialPhotoLibrary {
    static let shared = SpatialPhotoLibrary()
    private var saving = Set<UUID>()

    func saveAndVerify(_ pair: UUID) async throws -> [String: Any] {
        guard saving.insert(pair).inserted else { throw PhotoStoreError.invalidRecord }
        defer { saving.remove(pair) }
        let folder = URL.documentsDirectory.appending(path: "StereoPairs").appending(path: pair.uuidString)
        let url = folder.appending(path: "spatial.heic")
        let encoded = try Data(contentsOf: url)
        let receipt = folder.appending(path: "photos-identifier.txt")
        let identifier: String
        if FileManager.default.fileExists(atPath: receipt.path) {
            identifier = try String(contentsOf: receipt, encoding: .utf8)
        } else {
            identifier = try await SystemPhotos.savePhoto(encoded, filename: "Spatial-" + pair.uuidString + ".heic")
            try identifier.write(to: receipt, atomically: true, encoding: .utf8)
        }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
            throw PhotoStoreError.photosAccessDenied
        }
        let copy = try await SystemPhotos.original(asset)
        defer { try? FileManager.default.removeItem(at: copy.fileURL.deletingLastPathComponent()) }
        guard encoded == copy.data, let source = CGImageSourceCreateWithData(copy.data as CFData, nil),
              CGImageSourceGetCount(source) == 2 else { throw SpatialPhotoEncoder.Failure.verification }
        return ["stage":"spatial_library_readback", "pair":pair.uuidString, "sameOriginalBytes":true,
                "imageCount":CGImageSourceGetCount(source), "spatialSubtype":asset.mediaSubtypes.contains(.spatialMedia),
                "assetToken":SystemPhotos.token(identifier)]
    }
}

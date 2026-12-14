import AVFoundation
import ImageIO
import Photos
import StylePortCore
import UIKit

/// A foreground interruption alone (Control Center, an alert) is not a round trip.
/// The time window is only a suggestion filter. It is never proof of Night Mode.
struct AppleCameraVisit {
    let started: Date
    var departed = false
    func valid(at end:Date) -> Bool {
        let elapsed = end.timeIntervalSince(started)
        return departed && elapsed >= 0 && elapsed <= 600
    }
    func contains(_ date:Date?, until end:Date) -> Bool {
        guard valid(at:end), let date else {return false}
        return started <= date && date <= end
    }
    static func eligible(_ kind: PHAssetMediaSubtype) -> Bool {
        kind.intersection([.photoLive,.photoScreenshot,.photoPanorama]).isEmpty
    }
    func suggestedAsset(until end:Date) -> PHAsset? {
        guard valid(at:end), PHPhotoLibrary.authorizationStatus(for:.readWrite) == .authorized else {return nil}
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format:"creationDate >= %@ AND creationDate <= %@",started as NSDate,end as NSDate)
        options.includeHiddenAssets = false
        options.includeAssetSourceTypes = [.typeUserLibrary]
        options.fetchLimit = 2
        let assets = PHAsset.fetchAssets(with:.image,options:options)
        guard assets.count == 1, let asset = assets.firstObject, !asset.isHidden,
              contains(asset.creationDate,until:end), Self.eligible(asset.mediaSubtypes),
              let photo = PHAssetResource.assetResources(for:asset).first(where:{$0.type == .photo}),
              photo.originalFilename.hasPrefix("IMG_"),
              ["heic","jpg","jpeg"].contains((photo.originalFilename as NSString).pathExtension.lowercased())
        else {return nil}
        return asset
    }
}

enum SystemStillMode: String, CaseIterable {
    case photo, night, panorama
    var title: String {
        switch self {
        case .photo: return "照片"
        case .night: return "低光 · 自动慢快门"
        case .panorama: return "全景"
        }
    }
    var icon: String {
        switch self {
        case .photo: return "camera"
        case .night: return "moon.stars"
        case .panorama: return "pano"
        }
    }

    static func supportsNight(_ state: [String:Any]) -> Bool {
        state["isBackNightModeSupported"] as? Bool == true && state["isNightModeSupported"] as? Bool == true
    }

    func isReady(_ state: [String:Any]) -> Bool {
        guard let mode = state["captureMode"] as? Int else { return false }
        return mode == (self == .panorama ? 3 : 0)
    }
}

// Keep the original resource supplied by CameraUI. A thumbnail, a screenshot
// or the latest library item is never a substitute for this capture.
final class SystemStillReceiver: NSObject {
    var received: ((Data?, [String:Any]) -> Void)?
    static func resource(_ value: Any) -> Data? {
        if let photo = value as? AVCapturePhoto { return photo.fileDataRepresentation() }
        if let data = value as? Data, data.count > 1024, data.count < 128*1024*1024,
           let src = CGImageSourceCreateWithData(data as CFData,nil),
           CGImageSourceGetCount(src) > 0 { return data }
        if let url = value as? URL, url.isFileURL {
            let path = url.standardizedFileURL.resolvingSymlinksInPath()
            let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
            guard path.path.hasPrefix(home.path + "/"),
                  ["jpg","jpeg","heic","heif","tmp",""].contains(path.pathExtension.lowercased()),
                  let bytes = try? path.resourceValues(forKeys:[.fileSizeKey]).fileSize,
                  bytes < 128*1024*1024 else { return nil }
            guard let content = try? Data(contentsOf:path) else { return nil }
            return resource(content)
        }
        return nil
    }

    @objc(paletteDidFinishPanoramaAtURL:error:)
    func panorama(_ url: URL?, error: NSError?) {
        let image = url.flatMap { Self.resource($0) }
        let details: [String:Any] = ["callbackPhoto":"panorama-local","errorCode":error?.code ?? 0,
                                     "returnedFile":url != nil]
        DispatchQueue.main.async { [weak self] in self?.received?(image,details) }
    }

    @objc(cameraViewController:didCapturePhoto:withProperties:error:)
    func captured(_ camera: AnyObject, photo: AnyObject?, properties: AnyObject?, error: NSError?) {
        let props = properties as? [String:Any] ?? [:]
        let report: [String:Any] = [
            "callbackPhoto":photo.map { NSStringFromClass(type(of:$0)) } ?? "none",
            "callbackProperties":properties.map { NSStringFromClass(type(of:$0)) } ?? "none",
            "propertyNames":props.keys.filter { $0.count < 90 && !$0.contains("/") }.sorted(),
            "errorCode":error?.code ?? 0]
        var data = error == nil ? photo.flatMap { Self.resource($0) } : nil
        if data == nil, error == nil {
            for key in props.keys.sorted() where key.lowercased().contains("url") && !key.lowercased().contains("preview") {
                if let value = props[key], let input = Self.resource(value) { data = input; break }
            }
        }
        let details = report
        let original = data
        DispatchQueue.main.async { [weak self] in self?.received?(original, details) }
    }
}

enum SystemStillRenderer {
    static func dimensions(_ data: Data) throws -> [Int] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source,CGImageSourceGetPrimaryImageIndex(source),nil) as? [CFString:Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { throw StyleBatchError.invalidOutput }
        return [w,h].sorted()
    }

    static func render(_ original: Data, look: CameraStyleSelection) throws -> StyleBatchOutput {
        let dims = try dimensions(original)
        let sourceHDR = StyleBatchConversion.hdrGainMap(original) != nil
        let result: StyleBatchOutput
        if look.isNeutral {
            do {
                result = try StyleBatchConversion.convert(original,date:nil,preservePhotoGraph:true,fullResolution:true)
            } catch StyleBatchError.alreadyCompatible {
                result = StyleBatchOutput(data:original,rasterConverted:false,hdrPreserved:sourceHDR,warnings:[])
            }
        } else {
            let renderer = CameraStyleRendering()
            result = try renderer.editableCameraStill(original, selection:look,mainCamera:true,
                reuseNativeProcessing:true,includeCaptureReversal:true,tryCaptureGainMap:sourceHDR,
                calibrateLightMap:sourceHDR,preservePortraitLightMap:false,sample:"system-panorama",fullResolution:true)
        }
        guard try dimensions(result.data) == dims else {throw StyleBatchError.sizeMismatch}
        guard !sourceHDR || StyleBatchConversion.hdrGainMap(result.data) != nil else {throw StyleBatchError.hdrGainMapChanged}
        return result
    }
}

enum LowLightExposure {
    static func limit(current: CMTime, minTime: CMTime, maxTime: CMTime) -> CMTime? {
        guard current.isNumeric, minTime.isNumeric, maxTime.isNumeric,
              current.seconds > 0, minTime.seconds > 0, minTime <= maxTime else {return nil}
        let target = min(maxTime,CMTime(value:1,timescale:2))
        return target >= minTime && target > current ? target : nil
    }
}

/// Explicit sweep provenance only. Never infer a panorama from an arbitrary wide image.
@MainActor enum SweepLibrary {
    static let albumKey = "palette.sweep.album.v1"
    static let title = "Palette · 全景"
    static func asset(_ id:String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers:[id],options:nil).firstObject
    }
    static func contains(_ id:String, in album:PHAssetCollection) -> Bool {
        guard let photo = asset(id) else {return false}
        return PHAsset.fetchAssets(in:album,options:nil).contains(photo)
    }
    static func file(_ id:String) async -> [String:Any] {
        var receipt:[String:Any] = ["stage":"system_still_album","assetToken":SystemPhotos.token(id),"filed":false]
        defer { NativeLabLog.write(receipt) }
        guard PHPhotoLibrary.authorizationStatus(for:.readWrite) == .authorized, let image = asset(id),
              image.mediaType == .image, !image.isHidden else {return receipt}
        receipt["photoPanorama"] = image.mediaSubtypes.contains(.photoPanorama)
        if let smart = PHAssetCollection.fetchAssetCollections(with:.smartAlbum,subtype:.smartAlbumPanoramas,options:nil).firstObject {
            receipt["smartAlbum"] = contains(id,in:smart)
        }
        let defaults = UserDefaults.standard
        let existing = defaults.string(forKey:albumKey).flatMap {
            PHAssetCollection.fetchAssetCollections(withLocalIdentifiers:[$0],options:nil).firstObject
        }
        if let existing, contains(id,in:existing) {
            receipt["filed"] = true
            receipt["existing"] = true
            return receipt
        }
        do {
            var key = existing?.localIdentifier
            try await PHPhotoLibrary.shared().performChanges {
                if let existing {
                    PHAssetCollectionChangeRequest(for:existing)?.addAssets([image] as NSArray)
                } else {
                    let create = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle:title)
                    key = create.placeholderForCreatedAssetCollection.localIdentifier
                    create.addAssets([image] as NSArray)
                }
            }
            if let key, let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers:[key],options:nil).firstObject {
                defaults.set(key,forKey:albumKey)
                receipt["filed"] = contains(id,in:album)
                receipt["count"] = PHAsset.fetchAssets(in:album,options:nil).count
            }
        } catch {receipt["albumError"] = error.localizedDescription}
        return receipt
    }

    static func repair(_ photo:PHAsset, expected:String? = nil) async throws -> String {
        guard photo.mediaType == .image, !photo.isHidden, photo.pixelWidth > photo.pixelHeight,
              photo.mediaSubtypes.intersection([.photoLive,.photoScreenshot]).isEmpty else {throw StyleBatchError.invalidOutput}
        let original = try await SystemPhotos.original(photo)
        defer {try? FileManager.default.removeItem(at:original.fileURL.deletingLastPathComponent())}
        let input = original.data
        let hash = SystemPhotos.hash(input)
        guard expected == nil || hash == expected else {throw StyleBatchError.readbackMismatch}
        let marker = "palette.sweep.repaired." + hash
        if let saved = UserDefaults.standard.string(forKey:marker), asset(saved) != nil {return saved}
        let output = try await Task.detached(priority:.userInitiated) {
            let repaired = try StylePorter.repairingPanoramaField(input)
            guard repaired.count == input.count,
                  try SystemStillRenderer.dimensions(repaired) == SystemStillRenderer.dimensions(input)
            else {throw StyleBatchError.sizeMismatch}
            return repaired
        }.value
        let id = try await SystemPhotos.savePhoto(output,filename:"PaletteSweep-\(UUID()).heic")
        UserDefaults.standard.set(id,forKey:marker)
        return id
    }
}

import AVFoundation
import ImageIO
import Photos
import StylePortCore
import UIKit

enum SystemStillMode: String, CaseIterable {
    case photo, night, panorama
    var title: String {
        switch self {
        case .photo: return "照片"
        case .night: return "低光 · 系统优先"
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
                calibrateLightMap:sourceHDR,preservePortraitLightMap:false,sample:"system-special",fullResolution:true)
        }
        guard try dimensions(result.data) == dims else {throw StyleBatchError.sizeMismatch}
        guard !sourceHDR || StyleBatchConversion.hdrGainMap(result.data) != nil else {throw StyleBatchError.hdrGainMapChanged}
        return result
    }
}

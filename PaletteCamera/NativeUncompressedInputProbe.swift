import AVFoundation
import Foundation

/// One real uncompressed capture, inspected in memory without creating a file
/// or exporting image bytes. Its actual buffer may retain inputs not present
/// in a compressed HEIF delivery; absence is only a result for this capture.
final class NativeUncompressedInputProbe: NSObject, AVCapturePhotoCaptureDelegate {
    let token=UUID()
    private let finish:(String?)->Void
    init(finish:@escaping (String?)->Void) { self.finish=finish }
    func photoOutput(_ output:AVCapturePhotoOutput,didFinishProcessingPhoto photo:AVCapturePhoto,error:Error?) {
        var report=PaletteStyleDiagnostics.inspect(photo:photo)
        report["stage"]="native_uncompressed_photo_input"
        report["probeID"]=token.uuidString
        report["error"]=error?.localizedDescription ?? "none"
        if let pixel=photo.pixelBuffer {
            report["pixelWidth"]=CVPixelBufferGetWidth(pixel)
            report["pixelHeight"]=CVPixelBufferGetHeight(pixel)
            report["pixelFormat"]=CVPixelBufferGetPixelFormatType(pixel)
        }
        NativeLabLog.write(report)
    }
    func photoOutput(_ output:AVCapturePhotoOutput,didFinishCaptureFor settings:AVCaptureResolvedPhotoSettings,error:Error?) {
        NativeLabLog.write(["stage":"native_uncompressed_photo_finished","probeID":token.uuidString,"error":error?.localizedDescription ?? "none"])
        finish(error?.localizedDescription)
    }
}

import AVFoundation
import Foundation

enum CaptureMode: String, CaseIterable, Identifiable {
    case photo, video
    var id: String { rawValue }
    var label: String { self == .photo ? "照片" : "视频" }
}

enum FlashChoice: String, CaseIterable, Identifiable {
    case off, auto, on
    var id: String { rawValue }
    var label: String {
        switch self { case .off: return "关闭"; case .auto: return "自动"; case .on: return "打开" }
    }
    var mode: AVCaptureDevice.FlashMode {
        switch self { case .off: return .off; case .auto: return .auto; case .on: return .on }
    }
}

enum VideoResolution: String, CaseIterable, Identifiable {
    case hd, uhd
    var id: String { rawValue }
    var label: String { self == .hd ? "HD" : "4K" }
    var preset: AVCaptureSession.Preset { self == .hd ? .hd1920x1080 : .hd4K3840x2160 }
}

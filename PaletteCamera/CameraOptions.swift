import AVFoundation
import Foundation

enum CaptureMode: String, CaseIterable, Identifiable {
    case timeLapse, slowMotion, photo, video, cinematic, stabilized
    var id: String { rawValue }
    var isMovie: Bool { self != .photo }
    var label: String {
        switch self {
        case .photo: "照片"
        case .video: "视频"
        case .slowMotion: "慢动作"
        case .timeLapse: "延时摄影"
        case .cinematic: "电影效果"
        case .stabilized: "运动防抖"
        }
    }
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

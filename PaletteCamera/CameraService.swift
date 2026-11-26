import AVFoundation
import Combine
import CoreGraphics
import Foundation

enum CameraLens: String, CaseIterable, Identifiable {
    case ultraWide
    case wide
    case telephoto2x
    case front

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ultraWide: return "0.5×"
        case .wide: return "1×"
        case .telephoto2x: return "2×"
        case .front: return "前置"
        }
    }
}

/// Uses the device's public photo capture pipeline; it does not transplant another
/// iPhone's processing. The 2× option is a crop/zoom of the physical main camera,
/// not a separate optical telephoto lens. A requested resolution is an upper bound.
final class CameraService: NSObject, ObservableObject {
    let session = AVCaptureSession()

    @Published private(set) var isRunning = false
    @Published private(set) var isCapturing = false
    @Published private(set) var currentLens: CameraLens = .wide
    @Published private(set) var resolutionSummary = "正在准备相机"
    @Published private(set) var authorizationGranted = false
    @Published private(set) var exposureBias: Double = 0
    @Published var errorMessage: String?

    /// Called on the main queue, once, only after the entire capture succeeds.
    /// Data is AVCapturePhoto's original file representation, without re-encoding.
    var onCapture: ((Data) -> Void)?

    private let sessionQueue = DispatchQueue(label: "PaletteCamera.capture", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var isConfigured = false
    private var wantsToRun = false
    private var selectedLens: CameraLens = .wide
    private var requestedExposure: Float = 0
    private var captureState: CaptureState?

    private struct CaptureState {
        let id: Int64
        let formatName: String
        var data: Data?
        var error: String?
        var dimensions: CMVideoDimensions?
    }

    private enum CameraError: LocalizedError {
        case unavailable
        case inputUnavailable
        case outputUnavailable
        case resolutionUnavailable

        var errorDescription: String? {
            switch self {
            case .unavailable: return "此设备上没有可用的所选摄像头。"
            case .inputUnavailable: return "无法连接摄像头，请稍后重试。"
            case .outputUnavailable: return "无法配置照片输出。"
            case .resolutionUnavailable: return "当前摄像头没有适用的静态照片分辨率。"
            }
        }
    }

    func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wantsToRun = true
            self.checkAuthorizationAndStart()
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wantsToRun = false
            if self.session.isRunning { self.session.stopRunning() }
            self.publish { $0.isRunning = false }
        }
    }

    func setLens(_ lens: CameraLens) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.captureState == nil else { return }
            // Keep the selection if the user changes it before granting access.
            guard self.isConfigured else {
                self.selectedLens = lens
                self.publish { $0.currentLens = lens }
                return
            }
            do {
                try self.changeInput(to: lens)
                self.selectedLens = lens
                self.publish { $0.currentLens = lens }
            } catch {
                self.report(error.localizedDescription)
            }
        }
    }

    func setExposure(_ value: Double) {
        guard value.isFinite else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.requestedExposure = Float(min(max(value, -8), 8))
            guard let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                self.applyExposure(to: device)
            } catch {
                self.report(error.localizedDescription)
            }
        }
    }

    /// Point is already converted by AVCaptureVideoPreviewLayer to device space.
    func focus(at point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        let normalizedPoint = CGPoint(x: min(max(point.x, 0), 1),
                                      y: min(max(point.y, 0), 1))
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = normalizedPoint
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = normalizedPoint
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                self.applyExposure(to: device)
            } catch {
                self.report(error.localizedDescription)
            }
        }
    }

    func capture() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured, self.session.isRunning else {
                self.report("相机尚未就绪，请先允许相机访问并稍后重试。")
                return
            }
            guard self.captureState == nil else { return }

            // A fresh settings instance is required for every capture.
            let supportsHEVC = self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
            let codec: AVVideoCodecType = supportsHEVC ? .hevc : .jpeg
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
            settings.photoQualityPrioritization = .quality
            let dimensions = self.photoOutput.maxPhotoDimensions
            if dimensions.width > 0, dimensions.height > 0 {
                settings.maxPhotoDimensions = dimensions
            }
            settings.flashMode = .off

            // Explicitly request an embedded HEVC thumbnail for HEIF output.
            // A JPEG fallback is used only if the active configuration lacks HEVC.
            let thumbnailCodecs = settings.availableEmbeddedThumbnailPhotoCodecTypes
            if thumbnailCodecs.contains(codec) {
                settings.embeddedThumbnailPhotoFormat = [
                    AVVideoCodecKey: codec,
                    AVVideoWidthKey: 512,
                    AVVideoHeightKey: 384
                ]
            }

            if let connection = self.photoOutput.connection(with: .video) {
                let angle = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
                if connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
            }

            self.captureState = CaptureState(id: settings.uniqueID,
                                             formatName: supportsHEVC ? "HEIF" : "JPEG")
            self.publish {
                $0.errorMessage = nil
                $0.isCapturing = true
            }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    private func checkAuthorizationAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            publish { $0.authorizationGranted = true }
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                self.sessionQueue.async {
                    self.publish { $0.authorizationGranted = granted }
                    guard self.wantsToRun else { return }
                    if granted {
                        self.configureAndStart()
                    } else {
                        self.report("需要相机权限。请在系统设置中允许访问相机。")
                    }
                }
            }
        case .denied, .restricted:
            publish { $0.authorizationGranted = false }
            report("无法访问相机。请在系统设置中检查相机权限。")
        @unknown default:
            report("无法确定相机权限状态。")
        }
    }

    private func configureAndStart() {
        guard wantsToRun else { return }
        do {
            if !isConfigured { try configureSession() }
            if !session.isRunning { session.startRunning() }
            let running = session.isRunning
            publish {
                $0.isRunning = running
                if running { $0.errorMessage = nil }
            }
            if !running { report("相机启动失败，请稍后重新打开。") }
        } catch {
            report(error.localizedDescription)
        }
    }

    private func configureSession() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }

        let input = try makeInput(for: selectedLens)
        guard session.canAddInput(input) else { throw CameraError.inputUnavailable }
        session.addInput(input)
        guard session.canAddOutput(photoOutput) else {
            session.removeInput(input)
            throw CameraError.outputUnavailable
        }
        session.addOutput(photoOutput)
        do {
            try configureDevice(input.device, lens: selectedLens)
            try configurePhotoOutput(for: input.device)
        } catch {
            session.removeOutput(photoOutput)
            session.removeInput(input)
            throw error
        }
        videoInput = input
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: input.device, previewLayer: nil)
        isConfigured = true
        let lens = selectedLens
        publish { $0.currentLens = lens }
    }

    private func changeInput(to lens: CameraLens) throws {
        guard let previous = videoInput else { throw CameraError.inputUnavailable }
        // 1× and 2× share the same physical main camera.
        if (selectedLens == .wide || selectedLens == .telephoto2x),
           (lens == .wide || lens == .telephoto2x) {
            try configureDevice(previous.device, lens: lens)
            return
        }
        let replacement = try makeInput(for: lens)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.removeInput(previous)
        guard session.canAddInput(replacement) else {
            session.addInput(previous)
            throw CameraError.inputUnavailable
        }
        session.addInput(replacement)
        do {
            try configureDevice(replacement.device, lens: lens)
            try configurePhotoOutput(for: replacement.device)
        } catch {
            session.removeInput(replacement)
            session.addInput(previous)
            throw error
        }
        videoInput = replacement
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: replacement.device, previewLayer: nil)
    }

    private func makeInput(for lens: CameraLens) throws -> AVCaptureDeviceInput {
        let device: AVCaptureDevice?
        switch lens {
        case .ultraWide:
            device = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .wide, .telephoto2x:
            device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .front:
            device = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
        guard let device else { throw CameraError.unavailable }
        return try AVCaptureDeviceInput(device: device)
    }

    private func configureDevice(_ device: AVCaptureDevice, lens: CameraLens) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        let requestedZoom: CGFloat = lens == .telephoto2x ? 2 : 1
        device.videoZoomFactor = min(max(requestedZoom, device.minAvailableVideoZoomFactor),
                                     device.maxAvailableVideoZoomFactor)
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }
        applyExposure(to: device)
    }

    private func applyExposure(to device: AVCaptureDevice) {
        let bias = min(max(requestedExposure, device.minExposureTargetBias), device.maxExposureTargetBias)
        device.setExposureTargetBias(bias, completionHandler: nil)
        publish { $0.exposureBias = Double(bias) }
    }

    private func configurePhotoOutput(for device: AVCaptureDevice) throws {
        guard let dimensions = preferredDimensions(device.activeFormat.supportedMaxPhotoDimensions) else {
            throw CameraError.resolutionUnavailable
        }
        photoOutput.maxPhotoQualityPrioritization = .quality
        photoOutput.isLivePhotoCaptureEnabled = false
        // No proxy delivery: all callbacks below handle final still images only.
        photoOutput.isAutoDeferredPhotoDeliveryEnabled = false
        photoOutput.maxPhotoDimensions = dimensions
        publish { $0.resolutionSummary = "最高请求 \(Self.dimensionDescription(dimensions))" }
    }

    private func preferredDimensions(_ supported: [CMVideoDimensions]) -> CMVideoDimensions? {
        // Apple's marketed 48 MP photos contain about 48.8 million pixels.
        // Do not synthesize unsupported dimensions. 24 MP fusion/deferred delivery
        // is deliberately not requested here; final 24 MP output is not promised.
        let candidates = supported.filter { dimensions in
            let pixels = Int64(dimensions.width) * Int64(dimensions.height)
            return pixels > 0 && pixels <= 49_000_000 && !(23_000_000...26_000_000).contains(pixels)
        }
        return candidates.max {
            Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
        }
    }

    private static func dimensionDescription(_ dimensions: CMVideoDimensions) -> String {
        "\(dimensions.width) × \(dimensions.height)"
    }

    private func report(_ message: String) {
        publish { $0.errorMessage = message }
    }

    private func publish(_ change: @escaping (CameraService) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            change(self)
        }
    }
}

extension CameraService: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let data = error == nil ? photo.fileDataRepresentation() : nil
        let dimensions = photo.resolvedSettings.photoDimensions
        let message = error?.localizedDescription
        sessionQueue.async { [weak self] in
            guard let self, var state = self.captureState, state.id == id else { return }
            state.data = data
            state.dimensions = dimensions
            state.error = message ?? (data == nil ? "无法取得照片文件数据。" : nil)
            self.captureState = state
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = resolvedSettings.uniqueID
        let finalError = error?.localizedDescription
        sessionQueue.async { [weak self] in
            guard let self, let state = self.captureState, state.id == id else { return }
            self.captureState = nil
            let message = finalError ?? state.error
            self.publish { service in
                service.isCapturing = false
                if let message {
                    service.errorMessage = message
                    return
                }
                guard let data = state.data else {
                    service.errorMessage = "拍摄未返回照片，请重试。"
                    return
                }
                if let dimensions = state.dimensions {
                    service.resolutionSummary = "\(Self.dimensionDescription(dimensions)) · \(state.formatName)"
                }
                // Deliberately do not assert that every HDR/auxiliary attachment
                // is present. Preserve the delivered container bytes as-is.
                service.onCapture?(data)
            }
        }
    }
}

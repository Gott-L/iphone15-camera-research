import AVFoundation
import Combine
import CoreGraphics
import Foundation
import QuartzCore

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
    @Published private(set) var mode: CaptureMode = .photo
    @Published private(set) var flash: FlashChoice = .off
    @Published private(set) var flashAvailable = false
    @Published private(set) var livePhotoAvailable = false
    @Published private(set) var livePhotoEnabled = false
    @Published private(set) var livePhotoRecording = false
    @Published private(set) var zoomFactor: Double = 1
    @Published private(set) var focusLocked = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordsAudio = false
    @Published private(set) var videoResolution: VideoResolution = .hd
    @Published private(set) var videoFPS = 30
    @Published private(set) var recordingStarted: Date?
    @Published private(set) var isPreparingRecording = false
    @Published private(set) var torchOn = false
    @Published private(set) var torchAvailable = false
    @Published private(set) var supportedVideoFPS: [Int] = [24, 30, 60]
    @Published private(set) var stabilization: StabilizationChoice = .standard
    @Published private(set) var stabilizationSummary = "标准防抖"
    @Published private(set) var timeLapseInterval: Double = 1
    private var selectedStabilization: StabilizationChoice = .standard
    private var selectedTimeLapseInterval: Double = 1
    private var timeLapseFinishing = false
    @Published private(set) var semanticInputsEnabled = false
    private var selectedSemanticInputs = false
    @Published private(set) var deviceStyleEnabled = false
    @Published private(set) var deviceStyleTone: Double = 0
    @Published private(set) var deviceStyleWarmth: Double = 0
    @Published private(set) var deviceStyleStatus = "旧版原生输入实验未启用"
    @Published private(set) var deviceStylePreviewAccepted = false
    private var selectedDeviceStyle = false
    private var selectedStyleTone: Double = 0
    private var selectedStyleWarmth: Double = 0
    private let styleRequestLock=NSLock()
    private var pendingStyleRequest:(enabled:Bool,tone:Double,warmth:Double)?
    private var styleRequestScheduled=false
    private var validationContinuation: CheckedContinuation<Data, Error>?
    private var validationToken: UUID?
    private var nativeInputProbe: NativeUncompressedInputProbe?
    private var auditPhase = "normal"
    private let frameOutput = AVCaptureVideoDataOutput()
    private let stylePreviewOutput = AVCaptureVideoDataOutput()
    private let frameQueue = DispatchQueue(label: "PaletteCamera.frames", qos: .userInitiated)
    private var softwareSelection: CameraStyleSelection?
    private var frameSelection: CameraStyleSelection?
    private var softwareRenderer: CameraStyleRendering?
    private var lastStyleFrame = 0.0
    private var lastStyleAudit = 0.0
    private var lastAuditedStyle: CameraStyleSelection?
    private var lastStyleFailure: CameraStyleSelection?
    private let stylePreviewDelivery = DispatchSemaphore(value: 1)
    var onStyledPreview: ((CGImage?) -> Void)?
    private let timeLapse = TimeLapseRecorder()
    private var auditedFrames = 0

    /// Called on the main queue, once, only after the entire capture succeeds.
    /// Data is AVCapturePhoto's original file representation, without re-encoding.
    var onCapture: ((Data, URL?, CameraStyleSelection?) -> Void)?
    var onMovie: ((URL) -> Void)?

    private let sessionQueue = DispatchQueue(label: "PaletteCamera.capture", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var audioInput: AVCaptureDeviceInput?
    private var videoInput: AVCaptureDeviceInput?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var isConfigured = false
    private var wantsToRun = false
    private var selectedLens: CameraLens = .wide
    private var requestedExposure: Float = 0
    private var captureState: CaptureState?
    private var selectedMode: CaptureMode = .photo
    private var selectedFlash: FlashChoice = .off
    private var selectedLivePhoto = false
    private var selectedVideoResolution: VideoResolution = .hd
    private var selectedVideoFPS = 30
    private var recordingRequested = false

    private struct CaptureState {
        let id: Int64
        let formatName: String
        var data: Data?
        var error: String?
        var dimensions: CMVideoDimensions?
        var liveMovieURL: URL?
        var liveMovieProcessed = false
        var liveMovieError: String?
        var requestedLiveMovieURL: URL?
        var softwareSelection: CameraStyleSelection?
    }

    private enum CameraError: LocalizedError {
        case unavailable
        case inputUnavailable
        case outputUnavailable
        case resolutionUnavailable
        case videoFormatUnavailable
        case cinematicUnavailable
        case enhancedStabilizationUnavailable

        var errorDescription: String? {
            switch self {
            case .unavailable: return "此设备上没有可用的所选摄像头。"
            case .inputUnavailable: return "无法连接摄像头，请稍后重试。"
            case .outputUnavailable: return "无法配置照片输出。"
            case .resolutionUnavailable: return "当前摄像头没有适用的静态照片分辨率。"
            case .videoFormatUnavailable: return "当前摄像头不支持所选视频分辨率与帧率组合。"
            case .cinematicUnavailable: return "当前系统或镜头未开放电影效果录制。请试用后置 1× 或前置镜头。"
            case .enhancedStabilizationUnavailable: return "当前镜头和帧率不支持系统增强防抖。"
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
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
            self.finishTimeLapseIfNeeded()
            if let device = self.videoInput?.device, device.hasTorch {
                do {
                    try device.lockForConfiguration()
                    if device.isTorchModeSupported(.off) { device.torchMode = .off }
                    device.unlockForConfiguration()
                    self.publish { $0.torchOn = false }
                } catch { }
            }
            if self.session.isRunning { self.session.stopRunning() }
            self.publish { $0.isRunning = false; $0.onStyledPreview?(nil) }
        }
    }

    func setLens(_ lens: CameraLens) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.captureState == nil, self.nativeInputProbe == nil, !self.movieOutput.isRecording, !self.recordingRequested else { return }
            // Keep the selection if the user changes it before granting access.
            guard self.isConfigured else {
                self.selectedLens = lens
                self.publish {
                    $0.currentLens = lens
                    $0.zoomFactor = lens == .ultraWide ? 0.5 : (lens == .telephoto2x ? 2 : 1)
                    $0.focusLocked = false
                }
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

    func setMode(_ mode: CaptureMode) {
        sessionQueue.async { [weak self] in
            guard let self, self.captureState == nil, self.nativeInputProbe == nil, !self.movieOutput.isRecording, !self.recordingRequested else { return }
            guard self.selectedMode != mode else { return }
            let previous = self.selectedMode
            self.selectedMode = mode
            let oldRate = self.selectedVideoFPS
            let oldResolution = self.selectedVideoResolution
            if mode == .cinematic { self.selectedVideoFPS = 30; self.selectedVideoResolution = .hd }
            else if mode == .stabilized { self.selectedVideoFPS = 60; self.selectedVideoResolution = .hd }
            else if mode == .slowMotion { self.selectedVideoFPS = 120; self.selectedVideoResolution = .hd }
            else if oldRate > 60 { self.selectedVideoFPS = 30 }
            do {
                if self.isConfigured { try self.reconfigureOutput() }
                self.publish { $0.mode = mode; $0.focusLocked = false; $0.videoFPS = self.selectedVideoFPS; $0.videoResolution = self.selectedVideoResolution }
            } catch {
                self.selectedMode = previous
                self.selectedVideoFPS = oldRate
                self.selectedVideoResolution = oldResolution
                try? self.reconfigureOutput()
                self.report(error.localizedDescription)
            }
        }
    }

    func setLivePhoto(_ enabled: Bool) {
        Task {
            var audioAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            if enabled, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                audioAllowed = await AVCaptureDevice.requestAccess(for: .audio)
            }
            sessionQueue.async {
                guard self.captureState == nil, self.nativeInputProbe == nil, !self.movieOutput.isRecording, !self.recordingRequested, self.selectedMode == .photo,
                      let device = self.videoInput?.device else { return }
                if enabled,self.selectedDeviceStyle {
                    self.report("当前摄影风格未支持 Live Photo，请先在“更多”中关闭摄影风格。")
                    return
                }
                self.session.beginConfiguration()
                defer { self.session.commitConfiguration() }
                do {
                    if enabled, audioAllowed, self.audioInput == nil, let microphone = AVCaptureDevice.default(for: .audio) {
                        self.audioInput = try AVCaptureDeviceInput(device: microphone)
                    }
                    if enabled, audioAllowed, let audio = self.audioInput, !self.session.inputs.contains(audio), self.session.canAddInput(audio) {
                        self.session.addInput(audio)
                    }
                    self.selectedLivePhoto = enabled
                    try self.configurePhotoOutput(for: device)
                } catch { self.report(error.localizedDescription) }
            }
        }
    }

    func setDeviceStyle(enabled:Bool,tone:Double,warmth:Double) {
        guard tone.isFinite,warmth.isFinite,(-1...1).contains(tone),(-1...1).contains(warmth) else{return}
        styleRequestLock.lock()
        pendingStyleRequest=(enabled,tone,warmth)
        let schedule = !styleRequestScheduled
        styleRequestScheduled=true
        styleRequestLock.unlock()
        guard schedule else{return}
        // Keep only the newest drag position; never queue one configuration per touch event.
        sessionQueue.asyncAfter(deadline: .now() + .milliseconds(50)) { self.applyPendingDeviceStyle() }
    }

    // Called on sessionQueue. The shutter flushes the last drag before making settings.
    private func applyPendingDeviceStyle(clearScheduled:Bool=true) {
        self.styleRequestLock.lock()
        let request=self.pendingStyleRequest
        self.pendingStyleRequest=nil;if clearScheduled {self.styleRequestScheduled=false}
        self.styleRequestLock.unlock()
        guard let request else{return}
        let (enabled,tone,warmth)=(request.enabled,request.tone,request.warmth)
        guard self.captureState == nil, self.nativeInputProbe == nil,self.selectedMode == .photo,let device=self.videoInput?.device else{return}
        if enabled,self.selectedLivePhoto {self.report("请先关闭 Live Photo，再验证旧版原生风格输入。");return}
        let previous=(self.selectedDeviceStyle,self.selectedStyleTone,self.selectedStyleWarmth)
        if previous.0==enabled,previous.1==tone,previous.2==warmth{return}
        if enabled,!previous.0 {
            let factory=PaletteDeviceStyleBridge.inspectFactory(tone:Float(tone),warmth:Float(warmth))
            NativeLabLog.write(factory)
            guard factory["accepted"] as? Bool == true else {self.report("本机原生风格对象未能创建。");return}
        }
        self.selectedDeviceStyle=enabled;self.selectedStyleTone=tone;self.selectedStyleWarmth=warmth
        do {
            if previous.0 != enabled {
                self.session.beginConfiguration();defer{self.session.commitConfiguration()}
                try self.configurePhotoOutput(for:device)
            }
            self.publish {
                $0.deviceStyleEnabled=enabled;$0.deviceStyleTone=tone;$0.deviceStyleWarmth=warmth
                $0.deviceStyleStatus=enabled ? "照片原生风格已启用，正在核对取景参数" : "旧版原生风格已关闭"
            }
        } catch {
            self.selectedDeviceStyle=previous.0;self.selectedStyleTone=previous.1;self.selectedStyleWarmth=previous.2
            self.session.beginConfiguration();try? self.configurePhotoOutput(for:device);self.session.commitConfiguration()
            self.report("当前配置未接受旧版原生摄影风格："+error.localizedDescription)
        }
    }

    func receivedDeviceStylePreview(_ report:[String:Any]) {
        publish {
            guard $0.deviceStyleEnabled else{return}
            let accepted=report["accepted"] as? Bool == true
            if $0.deviceStylePreviewAccepted != accepted {$0.deviceStylePreviewAccepted=accepted}
            let status=accepted ? "旧版色调冷暖参数已接收" : "取景原生参数未被接受，不能宣称预览生效"
            if $0.deviceStyleStatus != status {$0.deviceStyleStatus=status}
        }
    }

    func setSemanticInputs(_ enabled: Bool) {
        sessionQueue.async {
            guard self.selectedMode == .photo, self.captureState == nil, self.nativeInputProbe == nil, self.isConfigured else { return }
            let old = self.selectedSemanticInputs
            self.selectedSemanticInputs = enabled
            do {
                self.session.beginConfiguration()
                defer { self.session.commitConfiguration() }
                try self.changeInput(to: self.selectedLens)
                if let device = self.videoInput?.device { try self.configurePhotoOutput(for:device) }
                if enabled {self.installFrameOutput()}
                else if self.session.outputs.contains(self.frameOutput) {self.session.removeOutput(self.frameOutput)}
                self.publish { $0.semanticInputsEnabled = enabled }
            } catch {
                self.selectedSemanticInputs = old
                try? self.changeInput(to:self.selectedLens)
                self.report(error.localizedDescription)
            }
        }
    }

    func setFlash(_ value: FlashChoice) {
        sessionQueue.async { [weak self] in
            self?.selectedFlash = value
            self?.publish { $0.flash = value }
        }
    }

    func setTorch(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device, device.hasTorch,
                  device.isTorchModeSupported(enabled ? .on : .off) else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.torchMode = enabled ? .on : .off
                self.publish { $0.torchOn = enabled }
            } catch { self.report(error.localizedDescription) }
        }
    }

    func setVideo(resolution: VideoResolution, fps: Int) {
        guard [24, 30, 60, 120, 240].contains(fps) else { return }
        sessionQueue.async { [weak self] in
            guard let self, !self.movieOutput.isRecording, !self.recordingRequested,
                  self.selectedMode == .video || self.selectedMode == .slowMotion else { return }
            let previous = (self.selectedVideoResolution, self.selectedVideoFPS)
            self.selectedVideoResolution = resolution
            self.selectedVideoFPS = fps
            do {
                if self.selectedMode.isMovie, self.isConfigured { try self.reconfigureOutput() }
                self.publish { $0.videoResolution = resolution; $0.videoFPS = fps }
            } catch {
                (self.selectedVideoResolution, self.selectedVideoFPS) = previous
                try? self.reconfigureOutput()
                self.report(error.localizedDescription)
            }
        }
    }

    func setZoom(_ value: Double) {
        guard value.isFinite else { return }
        sessionQueue.async { [weak self] in
            guard let self, self.captureState == nil, self.nativeInputProbe == nil, !self.recordingRequested else { return }
            let zoom = min(max(value, self.selectedLens == .front ? 1 : 0.5), 10)
            do {
                if !self.movieOutput.isRecording, self.selectedLens != .front {
                    let lens: CameraLens = zoom < 1 ? .ultraWide : .wide
                    if lens != self.selectedLens { try self.changeInput(to: lens); self.selectedLens = lens }
                }
                guard let device = self.videoInput?.device else { return }
                try device.lockForConfiguration()
                let base = self.selectedLens == .ultraWide ? 0.5 : (device.deviceType == .builtInDualWideCamera ?
                    1 / (device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 2) : 1.0)
                let actual = min(max(CGFloat(zoom / base), device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
                device.videoZoomFactor = actual
                device.unlockForConfiguration()
                let lens = self.selectedLens
                self.publish { $0.zoomFactor = Double(actual) * base; $0.currentLens = lens }
            } catch { self.report(error.localizedDescription) }
        }
    }

    func lockFocus(at point: CGPoint) {
        if mode != .cinematic { focus(at: point) }
        sessionQueue.async { [weak self] in
            guard let self, let input = self.videoInput, point.x.isFinite, point.y.isFinite else { return }
            let device = input.device
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if PaletteCinematicEnabled(input) {
                    let location = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
                    PaletteSetCinematicFocus(device, location, true)
                    self.publish { $0.focusLocked = true }
                    return
                }
                if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                self.publish { $0.focusLocked = true }
            } catch { self.report(error.localizedDescription) }
        }
    }

    func toggleRecording() {
        sessionQueue.async { [weak self] in
            guard let self, self.selectedMode.isMovie, self.isConfigured, self.session.isRunning else { return }
            if self.selectedMode == .timeLapse { self.toggleTimeLapse(); return }
            if self.movieOutput.isRecording { self.movieOutput.stopRecording(); return }
            guard !self.recordingRequested else { return }
            self.recordingRequested = true
            self.publish { $0.isPreparingRecording = true }
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    self?.sessionQueue.async { self?.beginMovie(withAudio: granted) }
                }
            } else {
                self.beginMovie(withAudio: status == .authorized)
            }
        }
    }

    private func beginMovie(withAudio: Bool) {
        guard recordingRequested, wantsToRun, selectedMode.isMovie, selectedMode != .timeLapse, session.isRunning else {
            recordingRequested = false
            publish { $0.isPreparingRecording = false }
            return
        }
        do {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            if withAudio, audioInput == nil, let device = AVCaptureDevice.default(for: .audio) {
                audioInput = try AVCaptureDeviceInput(device: device)
            }
            if withAudio, let audioInput, !session.inputs.contains(audioInput), session.canAddInput(audioInput) {
                session.addInput(audioInput)
            }
        } catch {
            recordingRequested = false
            publish { $0.isPreparingRecording = false }
            report(error.localizedDescription)
            return
        }
        guard let connection = movieOutput.connection(with: .video) else {
            recordingRequested = false
            publish { $0.isPreparingRecording = false }
            report("视频输出尚未就绪。")
            return
        }
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = selectedLens == .front
        }
        if selectedMode == .stabilized, #available(iOS 18, *) {
            guard connection.isVideoStabilizationSupported,
                  videoInput?.device.activeFormat.isVideoStabilizationModeSupported(.cinematicExtendedEnhanced) == true else {
                recordingRequested = false
                publish { $0.isPreparingRecording = false }
                report(CameraError.enhancedStabilizationUnavailable.localizedDescription)
                return
            }
            connection.preferredVideoStabilizationMode = .cinematicExtendedEnhanced
            publish { $0.stabilizationSummary = "系统增强防抖" }
        } else if connection.isVideoStabilizationSupported {
            let requested = selectedStabilization.mode
            let mode: AVCaptureVideoStabilizationMode
            if selectedMode == .cinematic, #available(iOS 18, *),
               videoInput?.device.activeFormat.isVideoStabilizationModeSupported(.cinematicExtendedEnhanced) == true {
                mode = .cinematicExtendedEnhanced
            } else { mode = requested }
            let supported = videoInput?.device.activeFormat.isVideoStabilizationModeSupported(mode) == true
            let fallback: AVCaptureVideoStabilizationMode = videoInput?.device.activeFormat.isVideoStabilizationModeSupported(.standard) == true ? .standard : .off
            connection.preferredVideoStabilizationMode = supported ? mode : fallback
            let label = mode == requested ? selectedStabilization.label : "系统增强防抖"
            publish { $0.stabilizationSummary = supported ? label : "所选防抖不支持，使用当前格式支持的模式" }
            NativeLabLog.write(["stage":"native_video_stabilization", "requested":selectedStabilization.rawValue,
                "requestedSupported":supported,"chosenMode":connection.preferredVideoStabilizationMode.rawValue])
        } else {
            publish { $0.stabilizationSummary = "当前格式不支持视频防抖" }
            NativeLabLog.write(["stage":"native_video_stabilization","supported":false])
        }
        if #available(iOS 18.0, *) {
        let playback = AVMutableMetadataItem()
        playback.keySpace = .quickTimeMetadata
        playback.key = AVMetadataKey.quickTimeMetadataKeyFullFrameRatePlaybackIntent as NSString
        playback.value = NSNumber(value: selectedMode == .slowMotion ? 0 : 1)
        movieOutput.metadata = [playback]
        }
        if selectedMode == .cinematic {
            movieOutput.setOutputSettings(nil, for: connection)
        } else if movieOutput.availableVideoCodecTypes.contains(.hevc),
                  movieOutput.supportedOutputSettingsKeys(for: connection).contains(AVVideoCodecKey) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
        }
        do {
            let directory = URL.documentsDirectory.appendingPathComponent("Movies", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
            let audio = withAudio && audioInput.map { session.inputs.contains($0) } == true
            publish { $0.recordsAudio = audio }
            movieOutput.startRecording(to: url, recordingDelegate: self)
        } catch {
            recordingRequested = false
            publish { $0.isPreparingRecording = false }
            report(error.localizedDescription)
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
                self.publish { $0.focusLocked = false }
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
            guard let self, let input = self.videoInput else { return }
            let device = input.device
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if PaletteCinematicEnabled(input) {
                    PaletteSetCinematicFocus(device, normalizedPoint, false)
                    self.publish { $0.focusLocked = false }
                    return
                }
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

    func capture() { sessionQueue.async { [weak self] in self?.captureNow() } }

    func setSoftwareStyle(_ selection: CameraStyleSelection?) {
        sessionQueue.async {
            let hadEffect = self.softwareSelection.map { !$0.isNeutral } ?? false
            let hasEffect = selection.map { !$0.isNeutral } ?? false
            self.softwareSelection = selection
            self.frameQueue.async { self.frameSelection = selection }
            if !hasEffect { self.publish { $0.onStyledPreview?(nil) } }
            if self.isConfigured, self.selectedMode == .photo, hadEffect != hasEffect {
                self.session.beginConfiguration()
                self.updateSoftwarePreviewOutput()
                self.session.commitConfiguration()
            }
        }
    }

    private func captureNow() {
        guard self.selectedMode == .photo, self.isConfigured, self.session.isRunning else {
            self.report("相机尚未就绪，请先允许相机访问并稍后重试。")
            return
        }
        guard self.captureState == nil, self.nativeInputProbe == nil else { return }
        applyPendingDeviceStyle(clearScheduled:false)

        // A fresh settings instance is required for every capture.
        let supportsHEVC = self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
        let codec: AVVideoCodecType = supportsHEVC ? .hevc : .jpeg
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
        settings.photoQualityPrioritization = .quality
        let software = self.selectedLivePhoto ? nil : self.softwareSelection
        if self.selectedDeviceStyle, software == nil {
            let native=PaletteDeviceStyleBridge.apply(photo:settings,tone:Float(self.selectedStyleTone),warmth:Float(self.selectedStyleWarmth))
            NativeLabLog.write(native)
            guard native["accepted"] as? Bool == true else { self.report("原生风格照片请求未被接受，未把普通成片当作成功。"); return }
        }
        settings.isDepthDataDeliveryEnabled = self.photoOutput.isDepthDataDeliveryEnabled
        settings.embedsDepthDataInPhoto = settings.isDepthDataDeliveryEnabled
        settings.isPortraitEffectsMatteDeliveryEnabled = self.photoOutput.isPortraitEffectsMatteDeliveryEnabled
        settings.embedsPortraitEffectsMatteInPhoto = settings.isPortraitEffectsMatteDeliveryEnabled
        settings.enabledSemanticSegmentationMatteTypes = self.photoOutput.enabledSemanticSegmentationMatteTypes
        settings.embedsSemanticSegmentationMattesInPhoto = !settings.enabledSemanticSegmentationMatteTypes.isEmpty
        let dimensions = self.photoOutput.maxPhotoDimensions
        if dimensions.width > 0, dimensions.height > 0 {
            settings.maxPhotoDimensions = dimensions
        }
        settings.flashMode = Self.supportsFlash(self.photoOutput.supportedFlashModes, self.selectedFlash.mode) ? self.selectedFlash.mode : .off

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

        var liveURL: URL?
        if self.selectedLivePhoto && self.photoOutput.isLivePhotoCaptureEnabled {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PaletteLiveCapture", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
                settings.livePhotoMovieFileURL = url
                liveURL = url
            } catch { self.report(error.localizedDescription); return }
        }
        self.captureState = CaptureState(id: settings.uniqueID, formatName: supportsHEVC ? "HEIF" : "JPEG",
                                         requestedLiveMovieURL: liveURL, softwareSelection: software)
        self.publish { $0.livePhotoRecording = liveURL != nil }
        self.publish {
            $0.errorMessage = nil
            $0.isCapturing = true
        }
        self.photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func probeUncompressedInputs() {
        sessionQueue.async {
            guard self.selectedMode == .photo,self.isConfigured,self.session.isRunning,
                  self.captureState == nil,self.nativeInputProbe == nil else{return}
            guard !self.selectedLivePhoto else{self.report("请先关闭 Live Photo 再读取未压缩输入。");return}
            let formats=self.photoOutput.availablePhotoPixelFormatTypes
            let preferred:[OSType]=[kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,kCVPixelFormatType_32BGRA]
            guard let format=preferred.first(where:formats.contains) ?? formats.first else{
                self.report("当前配置没有可交付的未压缩照片格式。");return
            }
            let settings=AVCapturePhotoSettings(format:[kCVPixelBufferPixelFormatTypeKey as String:format])
            settings.photoQualityPrioritization = .quality
            if let device=self.videoInput?.device,
               let size=self.preferredDimensions(device.activeFormat.supportedMaxPhotoDimensions.filter{Int64($0.width)*Int64($0.height)<=13_000_000}) {
                settings.maxPhotoDimensions=size
            }
            if self.selectedDeviceStyle {
                let report=PaletteDeviceStyleBridge.apply(photo:settings,tone:Float(self.selectedStyleTone),warmth:Float(self.selectedStyleWarmth))
                NativeLabLog.write(report)
                guard report["accepted"] as? Bool == true else{self.report("未压缩输入未接受原生风格参数。");return}
            }
            let probe=NativeUncompressedInputProbe { [weak self] error in
                guard let self else{return}
                self.sessionQueue.async {
                    self.nativeInputProbe=nil
                    self.publish {
                        $0.isCapturing=false
                        $0.errorMessage=error ?? "未压缩输入读取完成，结果已写入实验记录。"
                    }
                }
            }
            self.nativeInputProbe=probe
            NativeLabLog.write(["stage":"native_uncompressed_photo_request","probeID":probe.token.uuidString,
                "pixelFormat":format,"styleEnabled":self.selectedDeviceStyle,
                "requestedWidth":settings.maxPhotoDimensions.width,"requestedHeight":settings.maxPhotoDimensions.height])
            self.publish {$0.isCapturing=true;$0.errorMessage=nil}
            self.photoOutput.capturePhoto(with:settings,delegate:probe)
        }
    }

    func captureForDeviceStyleValidation() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                guard self.isConfigured, self.session.isRunning, self.selectedMode == .photo,
                      self.captureState == nil, self.nativeInputProbe == nil, self.validationContinuation == nil else {
                    continuation.resume(throwing:CameraError.outputUnavailable);return
                }
                let token=UUID()
                self.validationToken=token;self.validationContinuation=continuation
                self.captureNow()
                self.sessionQueue.asyncAfter(deadline:.now()+15) {
                    guard self.validationToken == token, let pending=self.validationContinuation else {return}
                    self.validationContinuation=nil;self.validationToken=nil
                    pending.resume(throwing:CameraError.outputUnavailable)
                }
            }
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
        videoInput = input
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: input.device, previewLayer: nil)
        do {
            try configureDevice(input.device, lens: selectedLens)
            try configureOutputWithinConfiguration()
            isConfigured = true
        } catch {
            for output in session.outputs { session.removeOutput(output) }
            session.removeInput(input)
            videoInput = nil
            throw error
        }
        let lens = selectedLens
        publish { $0.currentLens = lens }
    }

    private func changeInput(to lens: CameraLens, configureOutput: Bool = true) throws {
        guard let previous = videoInput else { throw CameraError.inputUnavailable }
        // 1× and 2× share the same physical main camera.
        if (selectedLens == .wide || selectedLens == .telephoto2x),
           (lens == .wide || lens == .telephoto2x), previous.device.isVirtualDevice == wantsDualWide {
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
            if configureOutput {
                if selectedMode == .photo {
                    if session.outputs.contains(photoOutput) { try configurePhotoOutput(for: replacement.device) }
                } else { try configureVideoInput(replacement) }
            }
        } catch {
            session.removeInput(replacement)
            session.addInput(previous)
            throw error
        }
        videoInput = replacement
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: replacement.device, previewLayer: nil)
    }

    private var wantsDualWide: Bool {
        (selectedMode == .cinematic || (selectedSemanticInputs && selectedMode == .photo)) &&
            AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) != nil
    }

    private func makeInput(for lens: CameraLens) throws -> AVCaptureDeviceInput {
        let device: AVCaptureDevice?
        switch lens {
        case .ultraWide:
            device = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .wide, .telephoto2x:
            if wantsDualWide {
                device = AVCaptureDevice.default(.builtInDualWideCamera, for:.video, position:.back)
                    ?? AVCaptureDevice.default(.builtInWideAngleCamera, for:.video, position:.back)
            } else { device = AVCaptureDevice.default(.builtInWideAngleCamera, for:.video, position:.back) }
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
        let wideBase = device.deviceType == .builtInDualWideCamera ?
            (device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 2) : 1
        let requestedZoom = CGFloat((lens == .telephoto2x ? 2.0 : 1.0) * wideBase)
        device.videoZoomFactor = min(max(requestedZoom, device.minAvailableVideoZoomFactor),
                                     device.maxAvailableVideoZoomFactor)
        let usesCinematicFocus = videoInput.map { $0.device === device && PaletteCinematicEnabled($0) } ?? false
        if !usesCinematicFocus, device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }
        applyExposure(to: device)
        let hasTorch = device.hasTorch
        publish { $0.torchAvailable = hasTorch; $0.torchOn = false }
    }

    private func applyExposure(to device: AVCaptureDevice) {
        let bias = min(max(requestedExposure, device.minExposureTargetBias), device.maxExposureTargetBias)
        device.setExposureTargetBias(bias, completionHandler: nil)
        publish { $0.exposureBias = Double(bias) }
    }

    private func configurePhotoOutput(for device: AVCaptureDevice) throws {
        let live = selectedLivePhoto && photoOutput.isLivePhotoCaptureSupported
        let choices = device.activeFormat.supportedMaxPhotoDimensions.filter { !(live || selectedSemanticInputs || selectedDeviceStyle) || Int64($0.width) * Int64($0.height) <= 13_000_000 }
        guard let dimensions = preferredDimensions(choices) else {
            throw CameraError.resolutionUnavailable
        }
        photoOutput.maxPhotoQualityPrioritization = .quality
        photoOutput.isLivePhotoCaptureEnabled = live
        publish { $0.livePhotoAvailable = self.photoOutput.isLivePhotoCaptureSupported; $0.livePhotoEnabled = live }
        // No proxy delivery: all callbacks below handle final still images only.
        photoOutput.isAutoDeferredPhotoDeliveryEnabled = false
        photoOutput.maxPhotoDimensions = dimensions
        let nativeStyle=PaletteDeviceStyleBridge.configure(output:photoOutput,enabled:selectedDeviceStyle)
        NativeLabLog.write(nativeStyle)
        if selectedDeviceStyle, nativeStyle["accepted"] as? Bool != true { throw CameraError.outputUnavailable }
        if photoOutput.isDepthDataDeliverySupported { photoOutput.isDepthDataDeliveryEnabled = selectedSemanticInputs }
        if photoOutput.isPortraitEffectsMatteDeliverySupported {
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = selectedSemanticInputs && photoOutput.isDepthDataDeliveryEnabled
        }
        photoOutput.enabledSemanticSegmentationMatteTypes = selectedSemanticInputs ? photoOutput.availableSemanticSegmentationMatteTypes : []
        NativeLabLog.write(["stage":"native_photo_output_configuration", "deviceType":device.deviceType.rawValue,"virtual":device.isVirtualDevice,"deviceZoom":device.videoZoomFactor, "depthSupported":photoOutput.isDepthDataDeliverySupported,
            "portraitMatteSupported":photoOutput.isPortraitEffectsMatteDeliverySupported,
            "availableSemanticMattes":photoOutput.availableSemanticSegmentationMatteTypes.map(\.rawValue),
            "enabledSemanticMattes":photoOutput.enabledSemanticSegmentationMatteTypes.map(\.rawValue),
            "liveSupported":photoOutput.isLivePhotoCaptureSupported,"liveEnabled":live,
            "width":dimensions.width,"height":dimensions.height])
        let available = Self.supportsFlash(photoOutput.supportedFlashModes, .on)
        publish { $0.resolutionSummary = "最高请求 \(Self.dimensionDescription(dimensions))"; $0.flashAvailable = available }
    }

    private func installFrameOutput() {
        frameOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        frameOutput.alwaysDiscardsLateVideoFrames = true
        frameOutput.setSampleBufferDelegate(self, queue: frameQueue)
        if !session.outputs.contains(frameOutput), session.canAddOutput(frameOutput) { session.addOutput(frameOutput) }
        frameQueue.async { self.auditedFrames = 0 }
    }

    private func updateSoftwarePreviewOutput() {
        let enabled = selectedMode == .photo && (softwareSelection.map { !$0.isNeutral } ?? false)
        if !enabled {
            if session.outputs.contains(stylePreviewOutput) { session.removeOutput(stylePreviewOutput) }
            frameQueue.async {
                self.lastAuditedStyle = nil
                self.lastStyleAudit = 0
            }
            publish { $0.onStyledPreview?(nil) }
            return
        }
        if !session.outputs.contains(stylePreviewOutput) {
            guard session.canAddOutput(stylePreviewOutput) else {
                report("当前相机配置无法开启新版风格预览。")
                return
            }
            stylePreviewOutput.alwaysDiscardsLateVideoFrames = true
            session.addOutput(stylePreviewOutput)
            let preferredFormats = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA]
            let supported = stylePreviewOutput.availableVideoPixelFormatTypes
            let pixelFormat = preferredFormats.first(where: supported.contains)
            if let format = pixelFormat {
                stylePreviewOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
            } else {
                stylePreviewOutput.videoSettings = [:]
            }
            stylePreviewOutput.setSampleBufferDelegate(self, queue: frameQueue)
            NativeLabLog.write(["stage": "camera_software_style_preview_configured",
                                "pixelFormat": pixelFormat.map { String($0) } ?? "automatic"])
        }
        if let connection = stylePreviewOutput.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = selectedLens == .front
            }
        }
    }

    func setStabilization(_ choice: StabilizationChoice) {
        sessionQueue.async {
            guard !self.movieOutput.isRecording, !self.recordingRequested else { return }
            self.selectedStabilization = choice
            self.publish { $0.stabilization = choice; $0.stabilizationSummary = choice.label }
        }
    }

    func setTimeLapseInterval(_ seconds: Double) {
        guard [0.5, 1, 2, 5].contains(seconds) else { return }
        sessionQueue.async {
            guard !self.recordingRequested else { return }
            self.selectedTimeLapseInterval = seconds
            self.publish { $0.timeLapseInterval = seconds }
        }
    }

    private func toggleTimeLapse() {
        if recordingRequested { finishTimeLapseIfNeeded(); return }
        recordingRequested = true
        let interval = selectedTimeLapseInterval
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        let mirrored = selectedLens == .front
        publish { $0.isPreparingRecording = true }
        frameQueue.async {
            do {
                try self.timeLapse.start(interval: interval, rotationDegrees: angle, mirrored: mirrored)
                self.publish { $0.isPreparingRecording = false; $0.isRecording = true; $0.recordsAudio = false; $0.recordingStarted = Date() }
            } catch {
                self.sessionQueue.async { self.recordingRequested = false }
                self.publish { $0.isPreparingRecording = false; $0.errorMessage = error.localizedDescription }
            }
        }
    }

    private func finishTimeLapseIfNeeded() {
        guard selectedMode == .timeLapse, recordingRequested, !timeLapseFinishing else { return }
        timeLapseFinishing = true
        // Keep recordingRequested true until writer completion so a mode switch cannot race finalization.
        publish { $0.isPreparingRecording = true; $0.isRecording = false }
        frameQueue.async {
            self.timeLapse.finish(on: self.frameQueue) { result in
                self.sessionQueue.async { self.recordingRequested = false; self.timeLapseFinishing = false }
                self.publish {
                    $0.isPreparingRecording = false; $0.recordingStarted = nil
                    switch result { case .success(let url): $0.onMovie?(url); case .failure(let error): $0.errorMessage = error.localizedDescription }
                }
            }
        }
    }

    static func supportsFlash(_ values: [NSNumber], _ mode: AVCaptureDevice.FlashMode) -> Bool {
        values.contains(NSNumber(value: mode.rawValue))
    }

    static func supportsFlash(_ values: [AVCaptureDevice.FlashMode], _ mode: AVCaptureDevice.FlashMode) -> Bool {
        values.contains(mode)
    }

    private func reconfigureOutput() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        // A depth/semantic photo session may use the device's own dual-wide input.
        // Cinematic needs the same dual-wide input. Ordinary movies can use the physical camera.
        if let videoInput, PaletteCinematicEnabled(videoInput) {
            _ = PaletteSetCinematicEnabled(videoInput, false)
        }
        if let device = videoInput?.device, selectedLens == .wide || selectedLens == .telephoto2x {
            if device.isVirtualDevice != wantsDualWide {
                for output in session.outputs { session.removeOutput(output) }
                try changeInput(to: selectedLens, configureOutput: false)
            }
        }
        try configureOutputWithinConfiguration()
    }

    private func configureOutputWithinConfiguration() throws {
        guard let videoInput else { throw CameraError.inputUnavailable }
        let device = videoInput.device
        if selectedMode == .photo {
            if session.outputs.contains(frameOutput) { session.removeOutput(frameOutput) }
            if session.outputs.contains(movieOutput) { session.removeOutput(movieOutput) }
            if let audioInput, session.inputs.contains(audioInput) { session.removeInput(audioInput) }
            guard session.canSetSessionPreset(.photo) else { throw CameraError.outputUnavailable }
            session.sessionPreset = .photo
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = .invalid
            device.activeVideoMaxFrameDuration = .invalid
            device.unlockForConfiguration()
            if !session.outputs.contains(photoOutput) {
                guard session.canAddOutput(photoOutput) else { throw CameraError.outputUnavailable }
                session.addOutput(photoOutput)
            }
            try configurePhotoOutput(for: device)
            // PreviewLayer needs no CPU video output. Research input capture is explicit.
            if selectedSemanticInputs {installFrameOutput()}
            updateSoftwarePreviewOutput()
        } else {
            updateSoftwarePreviewOutput()
            if session.outputs.contains(frameOutput) { session.removeOutput(frameOutput) }
            if session.outputs.contains(photoOutput) { session.removeOutput(photoOutput) }
            guard session.canSetSessionPreset(selectedVideoResolution.preset) else { throw CameraError.videoFormatUnavailable }
            session.sessionPreset = selectedVideoResolution.preset
            if selectedMode != .timeLapse, !session.outputs.contains(movieOutput) {
                guard session.canAddOutput(movieOutput) else { throw CameraError.outputUnavailable }
                session.addOutput(movieOutput)
            }
            if selectedMode == .timeLapse, session.outputs.contains(movieOutput) { session.removeOutput(movieOutput) }
            try configureVideoInput(videoInput)
            if selectedMode == .timeLapse { installFrameOutput() }
        }
    }

    private func configureVideoInput(_ input: AVCaptureDeviceInput) throws {
        let device = input.device
        let mode = selectedMode
        let targetWidth: Int32 = selectedMode == .video && selectedVideoResolution == .uhd ? 3840 : 1920
        let targetHeight: Int32 = selectedMode == .video && selectedVideoResolution == .uhd ? 2160 : 1080
        let requestedFPS = mode == .timeLapse ? 30 : selectedVideoFPS
        func supports(_ format: AVCaptureDevice.Format, fps: Int) -> Bool {
            let rate = Double(fps)
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dimensions.width == targetWidth && dimensions.height == targetHeight,
                  format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= rate && $0.maxFrameRate >= rate })
            else { return false }
            if mode == .cinematic { return PaletteCinematicFormatSupported(format) }
            if mode == .stabilized {
                if #available(iOS 18, *) { return format.isVideoStabilizationModeSupported(.cinematicExtendedEnhanced) }
                return false
            }
            return true
        }
        let rates = mode == .stabilized && requestedFPS == 60 ? [60, 30] : [requestedFPS]
        var selected: (AVCaptureDevice.Format, Int)?
        for fps in rates {
            let format = supports(device.activeFormat, fps: fps) ? device.activeFormat :
                device.formats.first(where: { supports($0, fps: fps) })
            if let format { selected = (format, fps); break }
        }
        guard let (format, fps) = selected else {
            if mode == .cinematic { throw CameraError.cinematicUnavailable }
            if mode == .stabilized { throw CameraError.enhancedStabilizationUnavailable }
            throw CameraError.videoFormatUnavailable
        }
        try device.lockForConfiguration()
        if device.activeFormat !== format { device.activeFormat = format }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
        if mode == .cinematic, !PaletteSetCinematicEnabled(input, true) {
            throw CameraError.cinematicUnavailable
        }
        if mode == .stabilized { selectedVideoFPS = fps }
        let label = "\(selectedVideoResolution.label) · \(selectedVideoFPS)"
        let available = (selectedMode == .slowMotion ? [120, 240] : [24, 30, 60]).filter { fps in
            device.formats.contains { format in
                let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return d.width == targetWidth && d.height == targetHeight &&
                    format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }
            }
        }
        publish { $0.resolutionSummary = label; $0.flashAvailable = false; $0.supportedVideoFPS = available }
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

extension CameraService: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.recordingRequested = false
            if self.selectedMode == .cinematic || self.selectedMode == .stabilized,
               let connection = self.movieOutput.connection(with: .video) {
                var receipt: [String: Any] = ["stage": "special_video_recording",
                    "mode": self.selectedMode.rawValue,
                    "file": fileURL.lastPathComponent,
                    "activeStabilization": connection.activeVideoStabilizationMode.rawValue]
                receipt["cinematicEnabled"] = self.videoInput.map { PaletteCinematicEnabled($0) } ?? false
                if #available(iOS 18, *) {
                    receipt["enhancedStabilizationActive"] = connection.activeVideoStabilizationMode == .cinematicExtendedEnhanced
                }
                NativeLabLog.write(receipt)
            }
            self.publish { $0.isPreparingRecording = false; $0.isRecording = true; $0.recordingStarted = Date() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.recordingRequested = false
            let nsError = error as NSError?
            let finished = error == nil || (nsError?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true)
            if self.selectedMode == .cinematic || self.selectedMode == .stabilized {
                var outcome: [String: Any] = ["stage": "special_video_recording_finished",
                    "mode": self.selectedMode.rawValue, "file": fileURL.lastPathComponent,
                    "finished": finished]
                let duration = output.recordedDuration.seconds
                if duration.isFinite { outcome["reportedDuration"] = duration }
                if let nsError {
                    outcome["errorDomain"] = nsError.domain
                    outcome["errorCode"] = nsError.code
                    outcome["error"] = nsError.localizedDescription
                }
                NativeLabLog.write(outcome)
            }
            self.publish {
                $0.isPreparingRecording = false; $0.isRecording = false; $0.recordingStarted = nil
                if finished {
                    try? MovieLibrary.annotate(fileURL, mode: self.selectedMode, fps: self.selectedVideoFPS)
                    $0.onMovie?(fileURL)
                    Task { await MovieLibrary.audit(fileURL) }
                }
                else { $0.errorMessage = error?.localizedDescription ?? "录像未完成。原始文件保留在 App。" }
            }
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
        NativeLabLog.write(PaletteStyleDiagnostics.inspect(photo: photo))
        sessionQueue.async { [weak self] in
            guard let self, var state = self.captureState, state.id == id else { return }
            state.data = data
            state.dimensions = dimensions
            state.error = message ?? (data == nil ? "无法取得照片文件数据。" : nil)
            self.captureState = state
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = resolvedSettings.uniqueID
        let message = error?.localizedDescription
        sessionQueue.async {
            guard var state = self.captureState, state.id == id else { return }
            state.liveMovieProcessed = true
            state.liveMovieError = message
            if message == nil, outputFileURL == state.requestedLiveMovieURL,
               FileManager.default.fileExists(atPath: outputFileURL.path) { state.liveMovieURL = outputFileURL }
            self.captureState = state
            NativeLabLog.write(["stage":"native_live_movie_result", "captureID":String(id),
                "movieDelivered":state.liveMovieURL != nil, "seconds":duration.seconds,
                "photoDisplaySeconds":photoDisplayTime.seconds, "error":message ?? "none"])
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
            var message = finalError ?? state.error
            if state.requestedLiveMovieURL != nil, !state.liveMovieProcessed || state.liveMovieURL == nil {
                message = message ?? state.liveMovieError ?? "Live Photo 视频未完成，未把不完整的结果标成 Live Photo。"
            }
            if let pending=self.validationContinuation {
                self.validationContinuation=nil;self.validationToken=nil
                if let message {pending.resume(throwing:NSError(domain:"PaletteNativeCapture",code:1,userInfo:[NSLocalizedDescriptionKey:message]))}
                else if let data=state.data {pending.resume(returning:data)}
                else {pending.resume(throwing:CameraError.outputUnavailable)}
            }
            self.publish { service in
                service.isCapturing = false
                service.livePhotoRecording = false
                if let message {
                    // Preserve a valid still even if its paired movie failed. Never label it Live.
                    if let data = state.data { service.onCapture?(data, nil, state.softwareSelection) }
                    service.errorMessage = message + (state.data == nil ? "" : " 静态原片已保留。")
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
                service.onCapture?(data, state.liveMovieURL, state.softwareSelection)
                NativeLabLog.write(["stage":"native_photo_delivery", "captureID":String(id),
                    "photoBytes":data.count, "pairedVideo":state.liveMovieURL != nil,
                    "source":"AVCapturePhotoOutput original photo and paired movie; no donor video"])

            }
        }
    }
}

extension CameraService: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === stylePreviewOutput {
            let now = CACurrentMediaTime()
            guard let selection = frameSelection, !selection.isNeutral, now - lastStyleFrame >= 0.03,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            lastStyleFrame = now
            let renderer = softwareRenderer ?? CameraStyleRendering()
            softwareRenderer = renderer
            guard stylePreviewDelivery.wait(timeout: .now()) == .success else { return }
            do {
                let audit = lastAuditedStyle != selection && now - lastStyleAudit >= 1
                let picture = try renderer.preview(pixelBuffer, selection: selection, audit: audit)
                if audit {
                    lastStyleAudit = now
                    lastAuditedStyle = selection
                }
                lastStyleFailure = nil
                DispatchQueue.main.async { [weak self, stylePreviewDelivery] in
                    defer { stylePreviewDelivery.signal() }
                    self?.onStyledPreview?(picture)
                }
            } catch {
                stylePreviewDelivery.signal()
                if lastStyleFailure != selection {
                    lastStyleFailure = selection
                    report("新版风格引擎未返回可用画面，已恢复普通预览。")
                    publish { $0.onStyledPreview?(nil) }
                }
            }
            return
        }
        auditedFrames += 1
        if [30, 60].contains(auditedFrames) {
            var report=PaletteStyleDiagnostics.inspect(sample:sampleBuffer)
            report["phase"]=auditPhase
            NativeLabLog.write(report)
        }
        timeLapse.append(sampleBuffer)
    }
}

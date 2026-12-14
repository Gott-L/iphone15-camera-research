import AVFoundation
import Combine
import CoreImage
import ImageIO
import Photos
import PhotosUI
import StylePortCore
import SwiftUI
import UIKit

struct NativeCameraLab: View {
    private struct CaptureNotice: Identifiable {
        let id = UUID()
        let message: String
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var requestStyles = false
    @State private var report = "尚未读取"
    @State private var showNative = false
    @State private var lastCommandID: String?
    @State private var host: NativeCameraHost?
    @State private var nativeCaptureStatus: CaptureNotice?
    @State private var nativeThumbnail: (image: UIImage, identifier: String)?
    private struct Review: Identifiable {
        let id = UUID()
        let identifier: String?
        let thumbnail: UIImage?
        let systemViewer: UIViewController?
        let library: PHFetchResult<PHAsset>
        let index: Int?
    }
    @State private var review: Review?
    @State private var libraryOpenFailed = false
    @State private var nativeLiveEnabled = false
    @State private var stillMode = SystemStillMode.photo
    @State private var pendingMovie: CaptureMode?
    @State private var activeMovie: CaptureMode?
    @State private var pendingSpatial = false
    private struct NightCandidate: Identifiable {
        let id: String
        let image: UIImage
    }
    @State private var cameraVisit: AppleCameraVisit?
    @State private var suggestion: NightCandidate?
    @State private var checkingNight = false
    @State private var showAppleHint = false
    @State private var fixingSweep = false
    @State private var pickReturnedStill = false
    @State private var chosenStill: PhotosPickerItem?
    @State private var importingStill = false
    @State private var spatialPhotoRunning = false
    @State private var spatialPhotoStatus: String?
    @State private var spatialVideoRecording = false
    @State private var spatialVideoStatus: String?
    @State private var specialVideoRecording = false
    @State private var specialVideoCamera: CameraService?
    @State private var showSpatialViewfinder = false
    @State private var spatialViewfinderCommand: String?
    @StateObject private var nativeLibrary = SystemPhotosModel()
    @State private var showSoftware = false
    @StateObject private var software = SoftwareStyleModel()
    @StateObject private var metadataAudit = NativeMetadataAudit()
    @StateObject private var nativeProcessor = NativeProcessorProbeModel()
    private let automaticOpen: Bool
    private let expandStylesOnOpen: Bool
    private let onCameraExit: (() -> Void)?

    private func takeNativeStylePhoto() {
        host?.takeStylePhoto(status: showCaptureNotice)
    }

    private func showCaptureNotice(_ message: String) {
        guard showNative else { return }
        nativeCaptureStatus = CaptureNotice(message: message)
    }

    private var supportsSpatialExperiment: Bool {
        let bundle = Bundle.main.bundleIdentifier ?? ""
        return bundle == "local.palettecamera.a16lab" || bundle.hasPrefix("local.palettecamera.a16lab.")
    }

    @MainActor private func recordSpecialVideo(_ mode: CaptureMode, command: String, save: Bool) async {
        var result: [String: Any] = ["stage": "special_video_result", "commandID": command, "mode": mode.rawValue]
        guard !showNative, !showSoftware, !showSpatialViewfinder, !metadataAudit.running,
              !nativeProcessor.running, !spatialPhotoRunning, !spatialVideoRecording, !specialVideoRecording,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              AVCaptureDevice.authorizationStatus(for: .audio) != .notDetermined else {
            result["error"] = "相机会话忙碌或尚未确认拍摄权限。"
            log(result)
            return
        }
        specialVideoRecording = true
        let camera = CameraService()
        specialVideoCamera = camera
        var file: URL?
        camera.onMovie = { file = $0 }
        defer {
            camera.stop()
            specialVideoCamera = nil
            specialVideoRecording = false
            log(result)
        }
        do {
            camera.setMode(mode)
            camera.start()
            let clock = ContinuousClock()
            var deadline = clock.now + .seconds(6)
            while (!camera.isRunning || camera.mode != mode), camera.errorMessage == nil, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard camera.isRunning, camera.mode == mode else { throw MovieCaptureError.unavailable }
            if mode == .cinematic { try await Task.sleep(for: .milliseconds(700)) }
            camera.toggleRecording()
            deadline = clock.now + .seconds(6)
            while !camera.isRecording, camera.errorMessage == nil, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard camera.isRecording else { throw MovieCaptureError.unavailable }
            let captureSeconds = mode == .cinematic ? 4 : 2
            try await Task.sleep(for: .seconds(captureSeconds))
            camera.toggleRecording()
            deadline = clock.now + .seconds(mode == .cinematic ? 24 : 10)
            while file == nil, camera.errorMessage == nil, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let file else { throw MovieCaptureError.writerFailed }
            result["file"] = file.lastPathComponent
            result.merge(try await MovieLibrary.formatReceipt(file)) { _, new in new }
            if save {
                let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                guard status == .authorized || status == .limited else { throw PhotoStoreError.photosAccessDenied }
                let identifier = try await MovieLibrary.saveToPhotos(file)
                let expires = clock.now + .seconds(6)
                while clock.now < expires {
                    if let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject {
                        let cinematic = asset.mediaSubtypes.contains(.videoCinematic)
                        result["photosCinematic"] = cinematic
                        result["assetToken"] = SystemPhotos.token(identifier)
                        if mode != .cinematic || cinematic { break }
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        } catch {
            result["error"] = camera.errorMessage ?? error.localizedDescription
        }
    }

    private func recordSpatialClip(id: UUID = UUID(), mayPrompt: Bool = false, saveToPhotos: Bool = false,
                                   length: SpatialClipLength = .one) {
        guard supportsSpatialExperiment, !showNative, !showSoftware, !showSpatialViewfinder,
              !metadataAudit.running, !nativeProcessor.running, !spatialPhotoRunning,
              !spatialVideoRecording, !specialVideoRecording else { return }
        spatialVideoRecording = true
        spatialVideoStatus = nil
        Task {
            if saveToPhotos {
                let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                let permission = mayPrompt && status == .notDetermined ? await PHPhotoLibrary.requestAuthorization(for: .readWrite) : status
                guard permission == .authorized || permission == .limited else {
                    spatialVideoRecording = false
                    spatialVideoStatus = "请允许保存和校验相册原件"
                    log(["stage": "native_spatial_clip", "commandID": id.uuidString, "failure": "photosAccessDenied"])
                    return
                }
            }
            for media in [AVMediaType.video, .audio] {
                let permission = AVCaptureDevice.authorizationStatus(for: media)
                let allowed = mayPrompt && permission == .notDetermined
                    ? await AVCaptureDevice.requestAccess(for: media) : permission == .authorized
                guard allowed else {
                    spatialVideoRecording = false
                    let message = media == .audio ? "请允许访问麦克风" : "请允许访问相机"
                    spatialVideoStatus = message
                    log(["stage": "stereo_video_clip_failed", "commandID": id.uuidString, "reason": message])
                    return
                }
            }
            StereoPairCapture.shared.capture(mode: .clipWithAudio, id: id, length: length) { success in
                Task { @MainActor in
                    if success, saveToPhotos, #available(iOS 18, *) {
                        spatialVideoStatus = "正在校正双摄并写入空间视频"
                        let result = await Task.detached(priority: .userInitiated) {
                            await SpatialVideoProbe.assemble(recording: id, command: id, saveToPhotos: true)
                        }.value
                        log(result)
                        spatialVideoRecording = false
                        if result["spatialSubtype"] as? Bool == true && result["libraryAudioPCMUnchanged"] as? Bool == true {
                            spatialVideoStatus = "空间视频和原声已保存到相册"
                        } else {
                            switch result["failure"] as? String {
                            case "insufficientLight":
                                spatialVideoStatus = "画面太暗，双摄无法对齐。请检查镜头有无遮挡，或在亮处重拍。"
                            case "insufficientTexture":
                                spatialVideoStatus = "两颗镜头找不到足够的共同细节。请对准有纹理的物体重拍。"
                            case "sceneAlignment":
                                spatialVideoStatus = "左右画面有错位。请保持手机平稳，让主体稍微离远一些。"
                            default:
                                spatialVideoStatus = "空间视频未通过校验，录制数据已保留"
                            }
                        }
                        return
                    }
                    spatialVideoRecording = false
                    spatialVideoStatus = success ? "已采集两路画面和原声，等待校正与合成" : "录制未通过检查"
                }
            }
        }
    }

    @available(iOS 18, *)
    private func runSpatialPhoto(archive: UUID? = nil, commandID: String = "") {
        guard supportsSpatialExperiment, !showNative, !showSoftware, !showSpatialViewfinder, !metadataAudit.running,
              !nativeProcessor.running, !spatialPhotoRunning, !spatialVideoRecording else { return }
        spatialPhotoRunning = true
        spatialPhotoStatus = nil
        Task {
            defer { spatialPhotoRunning = false }
            if archive == nil {
                let authorization = AVCaptureDevice.authorizationStatus(for: .video)
                let allowed = authorization == .notDetermined
                    ? await AVCaptureDevice.requestAccess(for: .video) : authorization == .authorized
                guard allowed else {
                    spatialPhotoStatus = "请允许相机访问"
                    log(["stage": "spatial_capture_result", "commandID": commandID, "reason": "cameraAccessDenied"])
                    return
                }
            }
            do {
                let receipt = try await SpatialPhotoLibrary.shared.captureAndSave(archive: archive, commandID: commandID)
                log(receipt)
                spatialPhotoStatus = "空间照片已保存到系统「照片」"
            } catch {
                log(["stage": "spatial_capture_result", "commandID": commandID, "reason": error.localizedDescription])
                spatialPhotoStatus = error.localizedDescription
            }
        }
    }

    init(automaticOpen: Bool = false, requestStyles: Bool = false, expandStylesOnOpen: Bool = true,
         onCameraExit: (() -> Void)? = nil) {
        self.automaticOpen = automaticOpen
        self.expandStylesOnOpen = expandStylesOnOpen
        self.onCameraExit = onCameraExit
        _requestStyles = State(initialValue: requestStyles)
    }

    var body: some View {
        NavigationStack {
            Group {
                if onCameraExit != nil {
                    Color.black.ignoresSafeArea().toolbar(.hidden, for: .navigationBar)
                } else {
                    experimentForm
                }
            }
            .task {
                if let onCameraExit {
                    let authorization = AVCaptureDevice.authorizationStatus(for: .video)
                    let allowed = authorization == .notDetermined
                        ? await AVCaptureDevice.requestAccess(for: .video) : authorization == .authorized
                    guard !Task.isCancelled else { return }
                    guard allowed else { onCameraExit(); return }
                }
                UIApplication.shared.isIdleTimerDisabled = true
                // Ignore commands left over from a prior lab visit or process.
                if let data = try? Data(contentsOf: URL.documentsDirectory.appendingPathComponent("NativeCameraLab/command.json")),
                   let old = try? JSONSerialization.jsonObject(with: data) as? [String: String] { lastCommandID = old["id"] }
                refresh()
                if automaticOpen {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    log(["stage": "before_native_controller", "requestedStyles": requestStyles,
                         "defaultCameraEntry": onCameraExit != nil])
                    showNative = true
                }
                // The research page accepts only the fixed diagnostic actions below.
                while onCameraExit == nil && !Task.isCancelled {
                    if UIApplication.shared.applicationState == .active { pollCommand() }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
                }
            }
            .fullScreenCover(isPresented: $showNative, onDismiss: {
                PaletteNativeBridge.restoreCapabilities()
                PaletteStyleDiagnostics.stopTracing()
                host = nil
                nativeCaptureStatus = nil
                nativeLiveEnabled = false
                log(["stage": "native_controller_dismissed_and_flags_restored"])
                stillMode = .photo
                cameraVisit = nil
                suggestion = nil
                if let target = pendingMovie {
                    pendingMovie = nil
                    activeMovie = target
                } else if pendingSpatial {
                    pendingSpatial = false
                    showSpatialViewfinder = true
                } else {
                    onCameraExit?()
                }
            }) {
                nativeCameraScreen
            }
            .fullScreenCover(item: $activeMovie, onDismiss: { reopenStillCamera() }) { mode in
                CameraHomeView(initialMovie: mode, returnToStill: { activeMovie = nil })
                    .interactiveDismissDisabled()
            }
            .fullScreenCover(isPresented: $showSpatialViewfinder, onDismiss: {
                spatialViewfinderCommand = nil
                if onCameraExit != nil { reopenStillCamera() }
            }) {
                if #available(iOS 18, *) { SpatialCaptureScreen(command: $spatialViewfinderCommand) }
            }
            .sheet(isPresented: $showSoftware, onDismiss: { software.stop() }) { SoftwareStyleLab(model: software) }
            .overlay {
                if let camera = specialVideoCamera {
                    VStack(spacing: 12) {
                        CameraPreview(session: camera.session)
                        Text("正在验证系统视频录制").padding(.bottom, 12)
                    }
                    .background(.black)
                    .allowsHitTesting(false)
                }
            }
        }
        .onDisappear {
            metadataAudit.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
            if !showNative { PaletteNativeBridge.restoreCapabilities() }
            if !showSoftware { software.stop() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { metadataAudit.cancel() }
            if phase == .background { cameraVisit?.departed = true }
            if phase == .active, let visit = cameraVisit, visit.departed {
                cameraVisit = nil
                guard showNative, visit.valid(at: Date()) else {return}
                Task { await checkAppleReturn(visit, end: Date()) }
            }
        }
    }

    private var experimentForm: some View {
        Form {
            Section("拍前原生摄影风格适配") {
                Text("原生相机可切换新版摄影风格并预览成片。此页用于检查系统接口和拍摄处理。")
                Toggle("请求原生 Smart Styles（进程内实验）", isOn: $requestStyles)
                    .onChange(of: requestStyles) { _, _ in refresh() }
                Button("打开原生相机实验") {
                    refresh()
                    log(["stage": "before_native_controller", "requestedStyles": requestStyles])
                    showNative = true
                }
                .disabled(metadataAudit.running || nativeProcessor.running || spatialPhotoRunning || spatialVideoRecording || specialVideoRecording)
                Text("双指长按取景画面可退出实验。现有原片保留；能力请求仅作用于本 App 的内存，关闭实验后恢复，不修改系统设置或系统文件。出现控件不代表预览、拍摄和保存都成功。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if #available(iOS 18, *), supportsSpatialExperiment {
                Section("空间照片实验") {
                    Button("打开空间照片取景") { showSpatialViewfinder = true }
                        .disabled(spatialPhotoRunning || spatialVideoRecording || metadataAudit.running || nativeProcessor.running)
                    if spatialPhotoRunning { ProgressView("正在拍摄和校正") }
                    if let spatialPhotoStatus { Text(spatialPhotoStatus).font(.caption) }
                }
                Section("空间视频实验") {
                    ForEach(SpatialClipLength.allCases, id: \.rawValue) { length in
                        Button("录制并保存 \(length.rawValue) 秒含原声的空间视频") {
                            recordSpatialClip(mayPrompt: true, saveToPhotos: true, length: length)
                        }
                        .disabled(spatialPhotoRunning || spatialVideoRecording || metadataAudit.running
                                  || nativeProcessor.running || specialVideoRecording)
                    }
                    if spatialVideoRecording { ProgressView("正在录制双摄和原声") }
                    if let spatialVideoStatus { Text(spatialVideoStatus).font(.caption) }
                }
            }
            if specialVideoRecording { ProgressView("正在录制系统视频样片") }
            Section("本次运行证据") {
                Button("读取物理主摄 1× 原生帧元数据") { metadataAudit.start(zoom: 1) }
                    .disabled(metadataAudit.running || showNative || showSoftware || nativeProcessor.running)
                Button("读取物理主摄 2× 原生帧元数据") { metadataAudit.start(zoom: 2) }
                    .disabled(metadataAudit.running || showNative || showSoftware || nativeProcessor.running)
                Text(metadataAudit.status).font(.caption).foregroundStyle(.secondary)
                if nativeProcessor.running { ProgressView("正在验证原生引擎…") }
                Text(nativeProcessor.status).font(.callout)
                    .accessibilityIdentifier("nativeProcessorProbeStatus")
                Button(nativeProcessor.running ? "验证中，请稍候…" : "验证苹果原生 Smart Styles 引擎初始化（无 ISP 会话）") { probeNativeProcessor() }
                    .disabled(metadataAudit.running || showNative || showSoftware || nativeProcessor.running)
                Text("仅加载系统自身的处理器、配置和 GPU 资源，记录真实初始化结果；此实验不处理图像。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("继续验证原生处理准备（类型 13）") { probeNativeProcessor(preparing: true) }
                    .disabled(metadataAudit.running || showNative || showSoftware || nativeProcessor.running)
                Text("继续调用苹果原生 prepareToProcess:13，检查渲染器及风格引擎准备结果；尚不输入图像。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("验证真实样片输入解码") { probeNativeInputs() }
                    .disabled(metadataAudit.running || showNative || showSoftware || nativeProcessor.running)
                Text("只读取 USB 放入本 App 的固定参考样片，解码原生线性缩略图与语义辅助图；不访问系统照片。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("验证原生目标与风格学习输出") { probeNativeInputs(rendering: true) }
                    .disabled(metadataAudit.running || showNative || showSoftware || nativeProcessor.running)
                Text("离线调用苹果拍后风格引擎，追踪原生处理调用并对比真实像素。尚不代表实时相机或 HDR 已适配。")
                    .font(.caption).foregroundStyle(.secondary)
                if !nativeProcessor.report.isEmpty {
                    DisclosureGroup("查看原生引擎详细日志") {
                        Text(nativeProcessor.report).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                ForEach(Array(nativeProcessor.previewImages.enumerated()), id: \.offset) { index, image in
                    VStack(alignment: .leading) {
                        Text(["固定参考图", "原生输出：标准", "原生输出：暖色参数"][index]).font(.caption)
                        Image(uiImage: image).resizable().scaledToFit()
                    }
                }
                Button("独立原生软件风格验证") { showSoftware = true }
                    .disabled(metadataAudit.running || nativeProcessor.running)
                Button("重新读取能力与接口") { refresh() }
                Button("本批功能与镜头能力总览") { log(PaletteStyleDiagnostics.inventory()); log(PaletteNativeBridge.inspectHardware()) }
                Button("读取镜头及空间视频接口能力") { log(PaletteNativeBridge.inspectHardware()) }
                Text("保持此页打开时，可通过 USB 执行限定的原生界面诊断；命令和日志只保存在本 App 内。退出此页后停止接收命令。")
                    .font(.caption).foregroundStyle(.secondary)
                Text(report).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle("原生相机适配")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }

    private func reopenStillCamera() {
        Task { @MainActor in
            try? await Task.sleep(for:.milliseconds(450))
            guard !showNative, activeMovie == nil, !showSpatialViewfinder else {return}
            nativeThumbnail = nil
            refresh()
            showNative = true
        }
    }

    private func openAppleNight() {
        guard !importingStill, !checkingNight, review == nil else { return }
        cameraVisit = AppleCameraVisit(started:Date())
        showAppleHint = true
        log(["stage":"system_apple_camera_wait"])
    }

    @MainActor private func checkAppleReturn(_ visit: AppleCameraVisit, end: Date) async {
        guard !checkingNight, !importingStill, showNative, review == nil else {return}
        checkingNight = true
        defer {checkingNight = false}
        showAppleHint = false
        // Allow PhotoKit to publish the completed asset. Do not guess if the user took several.
        try? await Task.sleep(for:.milliseconds(850))
        guard !Task.isCancelled, showNative, scenePhase == .active, review == nil else {return}
        if let asset = visit.suggestedAsset(until:end),
           let photo = await SystemPhotos.thumbnail(asset,size:CGSize(width:900,height:900),fullPreview:true),
           showNative, scenePhase == .active, review == nil {
            log(["stage":"system_apple_camera_return","suggested":true,
                 "sourceToken":SystemPhotos.token(asset.localIdentifier)])
            suggestion = NightCandidate(id:asset.localIdentifier,image:photo)
        } else if showNative, scenePhase == .active, review == nil {
            log(["stage":"system_apple_camera_return","suggested":false])
            pickReturnedStill = true
        }
    }

    @ViewBuilder private func nightConfirmation(_ candidate: NightCandidate) -> some View {
        VStack(spacing:18) {
            Text("给这张照片添加摄影风格？").font(.headline)
            Image(uiImage:candidate.image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius:12))
            Text("保留原片，另存一张可在「照片」中调色的副本。").font(.footnote)
            Button("添加风格并查看") {
                suggestion = nil
                Task { await convertStill(identifier:candidate.id) }
            }.buttonStyle(.borderedProminent)
            Button("选其他照片") {
                suggestion = nil
                Task { @MainActor in
                    try? await Task.sleep(for:.milliseconds(450))
                    if showNative { pickReturnedStill = true }
                }
            }
            Button("取消", role:.cancel) { suggestion = nil }
        }.padding(24).presentationDetents([.large])
    }

    private func chooseStillMode(_ mode: SystemStillMode, command: String = "") {
        host?.selectSpecial(mode,command:command) { selected in
            stillMode = selected
            if selected != .photo { nativeLiveEnabled = false }
        }
    }

    @MainActor private func convertStill(identifier: String?) async {
        guard !importingStill else { return }
        importingStill = true
        defer { importingStill = false; chosenStill = nil }
        guard let id = identifier,
              let source = PHAsset.fetchAssets(withLocalIdentifiers:[id],options:nil).firstObject else {
            showCaptureNotice("请允许读取所选照片")
            return
        }
        do {
            showCaptureNotice("正在准备原尺寸可调色副本")
            if fixingSweep {
                fixingSweep = false
                let copy = try await SweepLibrary.repair(source)
                _ = await SweepLibrary.file(copy)
                guard let result = SweepLibrary.asset(copy),
                      let thumb = await SystemPhotos.thumbnail(result,size:CGSize(width:320,height:320))
                else {showCaptureNotice("请在系统照片中查看修复副本");return}
                nativeThumbnail = (thumb,copy)
                showCaptureNotice("已保留原片，请在照片中检查修复副本")
                return
            }
            let receipt = try await SystemPhotosStyleBatch.shared.prepareSystemStill(source,saveCopy:true)
            let ready = receipt["alreadyCompatible"] as? Bool == true
            let identifier = ready ? id : (receipt["assetToken"] as? String).flatMap {
                SystemPhotosStyleBatch.shared.savedIdentifier(token:$0)
            }
            var event = receipt
            event["stage"] = "system_apple_import"
            log(event)
            guard let resultID = identifier,
                  let result = PHAsset.fetchAssets(withLocalIdentifiers:[resultID],options:nil).firstObject,
                  let preview = await SystemPhotos.thumbnail(result,size:CGSize(width:320,height:320))
            else { showCaptureNotice("请在系统照片中查看成片");return }
            if source.mediaSubtypes.contains(.photoPanorama) { _ = await SweepLibrary.file(resultID) }
            nativeThumbnail = (preview,resultID)
            if showNative, scenePhase == .active, review == nil {
                try? await Task.sleep(for:.milliseconds(400))
                if showNative, scenePhase == .active {openCaptureReview()}
            }
        } catch { showCaptureNotice(error.localizedDescription) }
    }

    private var modeMenu: some View {
        Menu {
            ForEach(SystemStillMode.allCases,id:\.rawValue) { mode in
                Button { chooseStillMode(mode) } label: {
                    Label(mode.title,systemImage:stillMode == mode ? "checkmark" : mode.icon)
                }
            }
            Section {
                ForEach(CaptureMode.allCases.filter { $0.isMovie }) { mode in
                    Button(mode.label) { pendingMovie = mode; showNative = false }
                }
                if #available(iOS 18,*), supportsSpatialExperiment {
                    Button("空间照片") { pendingSpatial = true; showNative = false }
                }
            }
            Section {
                Button { fixingSweep = false; openAppleNight() } label: { Label("完整夜景 · 苹果相机",systemImage:"moon.fill") }
                Button { cameraVisit = nil; fixingSweep = true; pickReturnedStill = true } label: {
                    Label("修复旧全景绿格 · 存副本",systemImage:"wand.and.stars")
                }
                Button { cameraVisit = nil; fixingSweep = false; pickReturnedStill = true } label: {
                    Label("选取夜景或全景原片调色",systemImage:"photo.on.rectangle")
                }
                Button("更多设置与工具") { showNative = false }
            }
        } label: {
            toolIcon(stillMode == .photo ? "ellipsis.circle" : stillMode.icon)
                .foregroundStyle(stillMode == .photo ? Color.white : .yellow)
        }
        .accessibilityLabel("拍摄模式")
        .accessibilityValue(stillMode.title)
        .disabled(importingStill || checkingNight)
        .sheet(item:$suggestion) { candidate in nightConfirmation(candidate) }
        .alert("用苹果相机拍夜景",isPresented:$showAppleHint) {
            Button("准备好了") { showCaptureNotice("请打开苹果相机，拍好后返回") }
            Button("已拍好，选原片") { cameraVisit = nil; pickReturnedStill = true }
            Button("取消",role:.cancel) { cameraVisit = nil }
        } message: {
            Text("从控制中心或主屏幕打开苹果「相机」，选照片和 1×。等月亮变黄再拍，倒计时结束后回到这里。10 分钟内返回可确认新照片。")
        }
        .photosPicker(isPresented:$pickReturnedStill,selection:$chosenStill,
                      matching:.all(of:[.images,.not(.livePhotos)]),preferredItemEncoding:.current,photoLibrary:.shared())
        .onChange(of:chosenStill) { _, item in
            if let item { cameraVisit = nil; Task { await convertStill(identifier:item.itemIdentifier) } }
        }
    }

    private var nativeCameraScreen: some View {
        NativeCameraSurface(hostReady: { controller in
            host = controller
            controller.syncMode = { mode in stillMode = mode; nativeLiveEnabled = false }
        }, close: { showNative = false },
                            captureStatus: showCaptureNotice,
                            captureThumbnail: { nativeThumbnail = ($0, $1) })
            .overlay(alignment: .topLeading) {
                HStack(spacing: 0) {
                    Button {
                        guard let host else { return }
                        let enabled = !nativeLiveEnabled
                        Task {
                            if enabled, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                                _ = await AVCaptureDevice.requestAccess(for: .audio)
                            }
                            guard self.host === host else { return }
                            nativeLiveEnabled = host.selectLivePhoto(enabled)
                        }
                    } label: {
                        toolIcon(nativeLiveEnabled ? "livephoto" : "livephoto.slash")
                            .foregroundStyle(nativeLiveEnabled ? Color.yellow : .white)
                    }
                    .disabled(stillMode != .photo)
                    .accessibilityLabel("原生模式实况照片")
                    .accessibilityValue(nativeLiveEnabled ? "开启" : "关闭")
                    Button { host?.focusCloseOnMainCamera() } label: { toolIcon("viewfinder") }
                        .disabled(stillMode != .photo)
                        .accessibilityLabel("主摄近摄")
                    Button { takeNativeStylePhoto() } label: { toolIcon("camera.aperture") }
                        .disabled(stillMode == .panorama)
                        .accessibilityLabel("按当前原生风格拍照")
                    Button { host?.showStylePicker() } label: { toolIcon("paintpalette") }
                        .accessibilityLabel("显示原生二维风格盘")
                    .disabled(stillMode == .panorama)
                    modeMenu
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(.horizontal, 3)
                .padding(.top, 35).padding(.leading, 8)
            }
            .overlay(alignment: .bottomLeading) {
                Button {
                    openCaptureReview()
                } label: {
                    Group {
                        if let image = nativeThumbnail?.image ?? nativeLibrary.thumbnail {
                            Image(uiImage: image).resizable().scaledToFill()
                        } else {
                            Image(systemName: "photo.on.rectangle").font(.title3)
                        }
                    }
                    .frame(width: 50, height: 50)
                    .background(.black.opacity(0.75))
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("原生相机相册")
                .accessibilityValue(nativeThumbnail != nil || nativeLibrary.thumbnail != nil ? "有最近照片" : "")
                .padding(.leading, 22).padding(.bottom, 30)
            }
            .fullScreenCover(item: $review, onDismiss: { log(["stage":"native_review_returned"]) }) { item in
                Group {
                    if let viewer = item.systemViewer, let identifier = item.identifier {
                        ApplePhotoReview(viewer: viewer, library: item.library, returnToCamera: { review = nil },
                                         openLibrary: { Task { await openSystemLibrary() } },
                                         appeared: {
                            log(["stage":"native_review_system_viewer_visible","assetToken":SystemPhotos.token(identifier),
                                 "controller":NSStringFromClass(type(of: viewer))])
                        })
                        .ignoresSafeArea()
                    } else {
                        NavigationStack {
                            Group {
                                if let index = item.index {
                                    CameraRollPages(library: item.library, start: index, thumbnail: item.thumbnail)
                                } else {
                                    NativeGalleryPhoto(identifier: item.identifier, thumbnail: item.thumbnail)
                                }
                            }
                                .toolbar {
                                    ToolbarItem(placement: .topBarLeading) {
                                        Button { review = nil } label: { Image(systemName: "chevron.backward") }
                                            .accessibilityLabel("返回相机")
                                    }
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Button("所有照片") { Task { await openSystemLibrary() } }
                                    }
                                }
                        }
                    }
                }
                .preferredColorScheme(.dark)
                .alert("无法打开系统相册", isPresented: $libraryOpenFailed) { Button("好") {} }
            }
            .overlay(alignment: .topLeading) {
                if let notice = nativeCaptureStatus {
                    Text(notice.message)
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.8).frame(height: 14)
                        .padding(.horizontal, 12).padding(.top, 104)
                        .allowsHitTesting(false)
                        .task(id: notice.id) {
                            do { try await Task.sleep(for: .seconds(3)) } catch { return }
                            guard nativeCaptureStatus?.id == notice.id else { return }
                            nativeCaptureStatus = nil
                        }
                }
            }
            .task {
                await nativeLibrary.refresh(requestAccess: false)
                guard expandStylesOnOpen, requestStyles else { return }
                try? await Task.sleep(for: .seconds(2))
                host?.showStylePicker()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
        .onDisappear { log(["stage": "native_controller_dismissed"]) }
    }

    private func toolIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 16, weight: .medium))
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func openSystemLibrary() async {
        guard let url = URL(string: "photos-redirect://") else { return }
        if await UIApplication.shared.open(url) {
            log(["stage":"native_review_opened_system_library"])
        } else { libraryOpenFailed = true }
    }

    @MainActor
    private func openCaptureReview() {
        guard review == nil else { return }
        let identifier = nativeThumbnail?.identifier ?? nativeLibrary.thumbnailIdentifier
        let image = nativeThumbnail?.image ?? nativeLibrary.thumbnail
        var viewer: UIViewController?
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let library = PHAsset.fetchAssets(with: options)
        var index: Int?
        if let identifier, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject {
            let position = library.index(of: asset)
            if position != NSNotFound {
                index = position
                viewer = PaletteNativeBridge.photoBrowser(for: asset, library: library, index: UInt(position)) { state in
                    log(["stage":"native_review_system_selection","result":state,"assetToken":SystemPhotos.token(identifier),
                         "index":position, "count":library.count, "isLive":asset.mediaSubtypes.contains(.photoLive)])
                }
            }
        }
        review = Review(identifier: identifier, thumbnail: image, systemViewer: viewer, library: library, index: index)
    }

    private func refresh() {
        log(["stage": "before_capability_probe", "requestedStyles": requestStyles])
        let value = PaletteNativeBridge.inspect(requestingStyles: requestStyles)
        do {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            report = String(decoding: data, as: UTF8.self)
            log(value)
        } catch { report = error.localizedDescription }
    }

    private func log(_ value: [String: Any]) {
        NativeLabLog.write(value)
    }

    private func verifyA16LiveStyle(_ sample: UUID, command: [String: String], id: String) async {
        let context: [String: Any] = ["commandID": id, "sample": sample.uuidString]
        do {
            let directory = URL.documentsDirectory.appending(path: "NativeCameraLab/A16Samples")
                .appending(path: sample.uuidString, directoryHint: .isDirectory)
            let still = directory.appending(path: "C.image")
            let source = directory.appending(path: "C.mov")
            let photo = try Data(contentsOf: still, options: .mappedIfSafe)
            let movie = try Data(contentsOf: source, options: .mappedIfSafe)
            guard SystemPhotos.hash(photo) == command["photoSHA256"],
                  SystemPhotos.hash(movie) == command["movieSHA256"],
                  let name = command["cast"], let tone = command["tone"].flatMap(Double.init),
                  let color = command["color"].flatMap(Double.init),
                  let intensity = command["intensity"].flatMap(Double.init),
                  let style = CapturedPhotoStyle(name: name, tone: tone, color: color, intensity: intensity) else {
                throw StyleBatchError.invalidOutput
            }
            let pairDirectory = directory.appending(path: "LiveStyleTest", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: pairDirectory, withIntermediateDirectories: true)
            let cover = pairDirectory.appending(path: "cover.heic")
            try photo.write(to: cover, options: .atomic)
            let variants: [(name: String, data: Data)] = [
                ("baseline", movie),
                ("bypass-on", try LivePhotoVideo.settingCaptureStyle(style, bypassed: true, in: movie)),
                ("bypass-off", try LivePhotoVideo.settingCaptureStyle(style, bypassed: false, in: movie))
            ]
            for variant in variants {
                let output = pairDirectory.appending(path: variant.name + ".mov")
                guard try LivePhotoVideo.preservesOriginalMedia(movie, in: variant.data),
                      try LivePhotoVideo.preservesLivePairTracks(movie, in: variant.data) else {
                    throw StyleBatchError.invalidOutput
                }
                try variant.data.write(to: output, options: .atomic)
                let accepted = await SystemPhotos.acceptsLivePair(still: cover, movie: output)
                var result = context.merging(["stage": "a16_live_style_variant", "variant": variant.name,
                    "movieSHA256": SystemPhotos.hash(variant.data), "pairAccepted": accepted]) { old, _ in old }
                if accepted, command["saveVariant"] == variant.name {
                    let filename = "PaletteLiveStyle-\(sample.uuidString)-\(variant.name).heic"
                    let identifier = try await SystemPhotos.savePhoto(photo, filename: filename, pairedVideo: output)
                    result["filename"] = filename
                    if let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject {
                        result["assetToken"] = SystemPhotos.token(identifier)
                        if let created = asset.creationDate {
                            result["assetCreatedAt"] = ISO8601DateFormatter().string(from: created)
                        }
                        result["isLiveInPhotos"] = asset.mediaSubtypes.contains(.photoLive)
                        result["playableFromPhotos"] = await SystemPhotos.livePhoto(asset) != nil
                    }
                }
                log(result)
            }
            log(context.merging(["stage": "a16_live_style_complete"]) { old, _ in old })
        } catch {
            log(context.merging(["stage": "a16_live_style_failed", "reason": error.localizedDescription]) { old, _ in old })
        }
    }

    private func probeNativeProcessor(preparing: Bool = false) {
        guard !metadataAudit.running, !showNative, !showSoftware, !nativeProcessor.running else { return }
        nativeProcessor.start(preparing: preparing)
    }

    private func exportEditedA16Live(_ sample: UUID, command: [String: String], id: String) async {
        let context: [String:Any] = ["stage":"a16_photos_edit_export", "sample":sample.uuidString, "commandID":id]
        let replay = command["replay"]
        do {
            guard let stamp = command["capturedAt"].flatMap(ISO8601DateFormatter().date(from:)),
                  let token = command["assetToken"], let capture = command["filename"],
                  URL(fileURLWithPath:capture).lastPathComponent == capture
            else { throw StyleBatchError.invalidOutput }
            if let trial = command["liveTrialSource"] {
                guard let source = UUID(uuidString: trial), let variant = command["liveTrialVariant"],
                      ["baseline", "bypass-on", "bypass-off"].contains(variant),
                      capture == "PaletteLiveStyle-\(source.uuidString)-\(variant).heic"
                else { throw StyleBatchError.invalidOutput }
            } else if !capture.hasPrefix("PaletteStyleCapture-") {
                throw StyleBatchError.invalidOutput
            }
            let query = PHFetchOptions()
            query.predicate = NSPredicate(format:"creationDate >= %@ AND creationDate <= %@",
                stamp.addingTimeInterval(-180) as NSDate, stamp.addingTimeInterval(180) as NSDate)
            let matches = PHAsset.fetchAssets(with:.image, options:query)
            var asset: PHAsset?
            matches.enumerateObjects { candidate, _, stop in
                if SystemPhotos.token(candidate.localIdentifier) == token {
                    asset = candidate
                    stop.pointee = true
                }
            }
            guard let asset, asset.mediaSubtypes.contains(.photoLive) else { throw StyleBatchError.missingPhoto }
            let resources = PHAssetResource.assetResources(for:asset)
            guard let original = resources.first(where: { $0.type == .photo && $0.originalFilename == capture }),
                  let video = resources.first(where: { $0.type == .pairedVideo })
            else { throw StyleBatchError.missingPhoto }
            let root = URL.documentsDirectory.appending(path:"NativeCameraLab/EditedA16Live")
                .appending(path:sample.uuidString, directoryHint:.isDirectory)
            guard !FileManager.default.fileExists(atPath:root.path) else { throw StyleBatchError.invalidOutput }
            try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true)
            do {
                var digests: [String:String] = [:]
                let adjustment = resources.first { $0.type == .adjustmentData }
                var files: [(String,PHAssetResource?)] = [
                    ("original.image", original), ("original.mov", video),
                    ("edited.image", resources.first { $0.type == .fullSizePhoto }),
                    ("edited.mov", resources.first { $0.type == .fullSizePairedVideo })
                ]
                if command["includeAdjustment"] == "1" || replay != nil {
                    files.append(("adjustment.data", adjustment))
                }
                for (name, resource) in files {
                    guard let resource else { continue }
                    let path = root.appending(path:name)
                    try await SystemPhotos.writeResource(resource,to:path,allowNetwork:false)
                    let digest = SystemPhotos.hash(try Data(contentsOf:path, options:.mappedIfSafe))
                    if name.hasPrefix("original."), digest != command[name] { throw StyleBatchError.invalidOutput }
                    digests[name] = digest
                }
                var details: [String:Any] = ["files":digests, "hasAdjustment":adjustment != nil]
                if files.contains(where: { $0.0 == "adjustment.data" }), let adjustment {
                    details["adjustmentType"] = adjustment.uniformTypeIdentifier
                }
                if let replay {
                    let semanticIdentity = command["semanticIdentity"] == "1"
                    guard ["still-sdr", "still-hdr", "live-sdr", "live-hdr"].contains(replay),
                          !semanticIdentity || (replay.hasPrefix("still-") && command["candidate.heic"] == nil),
                          let adjustmentDigest = digests["adjustment.data"], adjustmentDigest == command["adjustment.data"],
                          let editedDigest = digests["edited.image"], editedDigest == command["edited.image"]
                    else { throw StyleBatchError.invalidOutput }
                    let originalCover = root.appending(path:"original.image")
                    let cover: URL
                    if let expected = command["candidate.heic"] {
                        guard replay.hasPrefix("still-") else { throw StyleBatchError.invalidOutput }
                        let incoming = URL.documentsDirectory.appending(path:"NativeCameraLab/Replay-\(sample.uuidString).heic")
                        defer { try? FileManager.default.removeItem(at:incoming) }
                        guard let size = try? incoming.resourceValues(forKeys:[.fileSizeKey]).fileSize,
                              size > 0, size < 64 * 1024 * 1024,
                              let data = try? Data(contentsOf:incoming, options:.mappedIfSafe),
                              SystemPhotos.hash(data) == expected,
                              let source = CGImageSourceCreateWithData(data as CFData, nil),
                              CGImageSourceGetType(source) as String? == "public.heic"
                        else { throw StyleBatchError.invalidOutput }
                        cover = root.appending(path:"candidate.heic")
                        try data.write(to:cover, options:.atomic)
                        digests["candidate.heic"] = expected
                    } else {
                        cover = originalCover
                    }
                    log(["stage":"a16_photos_edit_replay_started", "sample":sample.uuidString,
                         "commandID":id, "configuration":replay])
                    var result = await Task.detached(priority: .utility) {
                        PaletteNativeInputProbe.replayPhotosEdit(directory:root, cover:cover,
                            live:replay.hasPrefix("live-"), hdr:replay.hasSuffix("-hdr"), semanticIdentity:semanticIdentity)
                    }.value
                    let renders = [("preview.png", result["previewWritten"] as? Bool == true),
                                   ("replayed.heic", result["exportResult"] is String)]
                    let trace = result["reverseTrace"] as? [String:Any]
                    let written = trace?["images"] as? [String] ?? []
                    let stages = ["reverse", "reverse-last", "semantic", "tone-map", "gain-map", "tone-transfer"]
                    let traceNames = stages.flatMap { ["\($0)-input.png", "\($0)-output.png"] } +
                        ["reverse-thumbnail.png", "reverse-delta.png", "reverse-last-thumbnail.png", "reverse-last-delta.png"]
                    let renderedNames = renders.compactMap { name, finished in finished ? name : nil }
                    for name in renderedNames + traceNames.filter({ written.contains($0) }) {
                        let location = root.appending(path:name)
                        if let size = try? location.resourceValues(forKeys:[.fileSizeKey]).fileSize,
                           size > 0, size < 64 * 1024 * 1024, let data = try? Data(contentsOf:location, options:.mappedIfSafe) {
                            digests[name] = SystemPhotos.hash(data)
                        }
                    }
                    result["configuration"] = replay
                    details["files"] = digests
                    details["replay"] = result
                }
                log(context.merging(details) { first, _ in first })
            } catch {
                try? FileManager.default.removeItem(at:root)
                throw error
            }
        } catch {
            log(context.merging(["reason":error.localizedDescription]) { first, _ in first })
        }
    }

    private func probeNativeInputs(rendering: Bool = false) {
        guard !metadataAudit.running, !showNative, !showSoftware, !nativeProcessor.running else { return }
        nativeProcessor.startInputs(rendering: rendering)
    }

    private func replaySystemStill(key: String, test: UUID, cast: String, save: Bool) async {
        var logItem: [String:Any] = ["stage":"system_pano_replay","commandID":test.uuidString,
                                     "sourceToken":key,"cast":cast]
        defer { log(logItem) }
        do {
            guard let album = PHAssetCollection.fetchAssetCollections(with:.smartAlbum,subtype:.smartAlbumPanoramas,
                options:nil).firstObject else { throw StyleBatchError.missingPhoto }
            let assets = PHAsset.fetchAssets(in:album,options:nil)
            var match: PHAsset?
            for i in 0..<assets.count {
                let candidate = assets.object(at:i)
                if !candidate.isHidden, candidate.mediaSubtypes.contains(.photoPanorama),
                   SystemPhotos.token(candidate.localIdentifier) == key { match = candidate;break }
            }
            guard let match else { throw StyleBatchError.missingPhoto }
            let original = try await SystemPhotos.original(match)
            defer { try? FileManager.default.removeItem(at:original.fileURL.deletingLastPathComponent()) }
            let bytes = original.data
            let look = cast == "Standard" ? CameraStyleSelection() : CameraStyleSelection(cast:cast,tone:-0.3,color:0.33)
            let output = try await Task.detached(priority:.userInitiated) {
                try SystemStillRenderer.render(bytes,look:look)
            }.value
            let root = URL.documentsDirectory.appending(path:"SystemStillProbe").appending(path:test.uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            try output.data.write(to:root.appending(path:"result.heic"),options:.atomic)
            logItem["thumbnailSource"] = false
            logItem["dimensions"] = try SystemStillRenderer.dimensions(output.data)
            logItem["outputSHA256"] = SystemPhotos.hash(output.data)
            logItem["sourceSHA256"] = SystemPhotos.hash(bytes)
            logItem["hdr"] = output.hdrPreserved
            if save, cast == "Colorful", onCameraExit == nil, ProcessInfo.processInfo.arguments.contains("--native-camera-lab") {
                let marker = "panorama-check-"+SystemPhotos.hash(output.data)
                if UserDefaults.standard.bool(forKey:marker) { return }
                let identifier = try await SystemPhotos.savePhoto(output.data,filename:"PalettePanoTest-"+test.uuidString+".heic",pairedVideo:nil)
                UserDefaults.standard.set(true,forKey:marker)
                logItem["assetToken"] = SystemPhotos.token(identifier)
                logItem["panorama"] = PHAsset.fetchAssets(withLocalIdentifiers:[identifier],options:nil)
                    .firstObject?.mediaSubtypes.contains(.photoPanorama) == true
            }
        } catch { logItem["error"] = error.localizedDescription }
    }

    @MainActor private func testSweep(_ key:String, hash:String, repair:Bool, test:String) async {
        var event:[String:Any] = ["stage":"system_still_migration","commandID":test,"sourceToken":key,"repair":repair]
        defer {log(event)}
        guard !importingStill else {return}
        importingStill = true
        defer {importingStill = false}
        do {
            let options = PHFetchOptions()
            options.includeHiddenAssets = false
            options.sortDescriptors = [NSSortDescriptor(key:"creationDate",ascending:false)]
            options.fetchLimit = 250
            let images = PHAsset.fetchAssets(with:.image,options:options)
            guard let photo = (0..<images.count).lazy.map({images.object(at:$0)}).first(where:{
                SystemPhotos.token($0.localIdentifier) == key
            }), !photo.isHidden, photo.pixelWidth > photo.pixelHeight,
                  !photo.mediaSubtypes.contains(.photoLive) else { throw StyleBatchError.missingPhoto }
            let id:String
            if repair { id = try await SweepLibrary.repair(photo,expected:hash) }
            else {
                let original = try await SystemPhotos.original(photo)
                defer {try? FileManager.default.removeItem(at:original.fileURL.deletingLastPathComponent())}
                guard SystemPhotos.hash(original.data) == hash else {throw StyleBatchError.readbackMismatch}
                id = photo.localIdentifier
            }
            let receipt = await SweepLibrary.file(id)
            event["filing"] = receipt
            guard let output = SweepLibrary.asset(id) else {throw StyleBatchError.missingPhoto}
            if repair {
                let check = try await SystemPhotos.original(output)
                defer {try? FileManager.default.removeItem(at:check.fileURL.deletingLastPathComponent())}
                event["readback"] = SystemPhotos.hash(check.data)
                event["dimensions"] = try SystemStillRenderer.dimensions(check.data)
            }
        } catch {event["error"] = error.localizedDescription}
    }

    private func pollCommand() {
        let file = URL.documentsDirectory.appendingPathComponent("NativeCameraLab/command.json")
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8192,
              let data = try? Data(contentsOf: file),
              let command = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let id = command["id"], id.count <= 80, id != lastCommandID,
              id != UserDefaults.standard.string(forKey: "nativeLabLastCommandID"),
              let action = command["action"] else { return }
        lastCommandID = id
        UserDefaults.standard.set(id, forKey: "nativeLabLastCommandID")
        switch action {
        case "testOpenCaptureReview":
            if showNative { openCaptureReview() }
        case "testCloseCaptureReview":
            if review != nil { review = nil }
        case "batchStylesAudit":SystemPhotosStyleBatch.shared.audit()
        case "batchStylesPilot":SystemPhotosStyleBatch.shared.start(limit:3)
        case "batchStylesStart":SystemPhotosStyleBatch.shared.start()
        case "batchStylesStop":SystemPhotosStyleBatch.shared.stop()
        case "batchStylesStatus":log(SystemPhotosStyleBatch.shared.report)
        case "batchSampleAudio":
            if let key = command["assetKey"] { SystemPhotosStyleBatch.shared.auditAudio(copyKey: key) }
        case "batchStylesPlacePilot": SystemPhotosStyleBatch.shared.organize(limit: 3)
        case "batchStylesPlaceAll": SystemPhotosStyleBatch.shared.organize()
        case "batchLivePilot14":SystemPhotosStyleBatch.shared.start(limit:1,livePilotSchema:14)
        case "batchLivePilot16":SystemPhotosStyleBatch.shared.start(limit:1,livePilotSchema:16)
        case "batchLiveVerified14":SystemPhotosStyleBatch.shared.confirmLivePilot(schema:14)
        case "batchLiveVerified16":SystemPhotosStyleBatch.shared.confirmLivePilot(schema:16)
        case "inspect": refresh()
        case "openBaseline", "openStyles":
            guard !showNative, !metadataAudit.running, !nativeProcessor.running else { log(["commandID": id, "result": "close active capture or wait for active diagnostic"]); return }
            requestStyles = action == "openStyles"
            refresh()
            showNative = true
        case "close": showNative = false
        case "systemVideoMode":
            if showNative, let mode = command["mode"].flatMap(CaptureMode.init(rawValue:)),mode.isMovie {
                pendingMovie = mode; showNative = false
            } else if activeMovie != nil, command["mode"] == "photo" { activeMovie = nil }
        case "systemMode":
            if let name = command["mode"], let mode = SystemStillMode(rawValue:name) {
                chooseStillMode(mode,command:id)
            } else {host?.inspectSpecial(command:id)}
        case "migrateSweep":
            if ProcessInfo.processInfo.arguments.contains("--native-camera-lab"), supportsSpatialExperiment,
               !showNative, !showSoftware, let key = command["sourceToken"], key.count == 64,
               let hash = command["sha256"], hash.count == 64 {
                Task { await testSweep(key,hash:hash,repair:command["repair"] == "true",test:id) }
            }
        case "replaySystemStill":
            if !showNative, !showSoftware, !specialVideoRecording, !showSpatialViewfinder, !spatialVideoRecording,
               supportsSpatialExperiment, let key = command["sourceToken"], key.count == 64, let test = UUID(uuidString:id),
               let cast = command["cast"], ["Standard","Colorful"].contains(cast) {
                Task { await replaySystemStill(key:key, test:test, cast:cast, save:command["save"] == "true") }
            }
        case "systemShutter": host?.triggerSpecial()
        case "testLocalDelivery": host?.testLocalCameraDelivery()
        case "appleNightCamera": if showNative { openAppleNight() }
        case "testNightReturn":
            if showNative, onCameraExit == nil, let seconds = command["since"].flatMap(Double.init),
               seconds.isFinite, (0...600).contains(Date().timeIntervalSince1970 - seconds) {
                let visit = AppleCameraVisit(started:Date(timeIntervalSince1970:seconds),departed:true)
                Task { await checkAppleReturn(visit,end:Date()) }
            }
        case "snapshot": host?.snapshot(stage: "usb_requested_snapshot")
        case "sessionOn", "sessionOff": host?.setAutomaticSession(action == "sessionOn")
        case "showStylePicker": host?.showStylePicker()
        case "nativeStylePhoto": takeNativeStylePhoto()
        case "compareA16Capture":
            if let host, let key = command["assetKey"], let id = UUID(uuidString: key),
               let mode = command["engine"], ["native-first", "build71", "standalone-native"].contains(mode),
               let cast = command["cast"], ["Standard", "Colorful", "Neutral", "Dreamy", "DreamyHues"].contains(cast),
               let tone = command["tone"].flatMap(Double.init), (-1...1).contains(tone),
               let color = command["color"].flatMap(Double.init), (-1...1).contains(color),
               let intensity = command["intensity"].flatMap(Double.init), (0...1).contains(intensity) {
                let live = command["live"] == "1"
                if live, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                    nativeLiveEnabled = host.selectLivePhoto(true)
                }
                host.compareA16Capture(id: id, mode: mode,
                    look: CameraStyleSelection(cast: cast == "Dreamy" ? "DreamyHues" : cast, tone: tone, color: color, intensity: intensity),
                    live: live, saveStyled: command["save"] == "1",
                    tryCaptureGainMap: command["tryCaptureGainMap"].map { $0 == "1" },
                    tryCalibratedLightMap: command["tryCalibratedLightMap"] == "1",
                    compareGainMaps: command["compareGainMaps"] == "1")
            }
        case "verifyA16LiveStyle":
            let bundle = Bundle.main.bundleIdentifier ?? ""
            if onCameraExit == nil,
               bundle == "local.palettecamera.a16lab" || bundle.hasPrefix("local.palettecamera.a16lab."),
               let key = command["assetKey"], let sample = UUID(uuidString: key) {
                Task { await verifyA16LiveStyle(sample, command: command, id: id) }
            }
        case "exportEditedA16Live":
            let bundle = Bundle.main.bundleIdentifier ?? ""
            if onCameraExit == nil,
               command["replay"] == nil || (!showNative && !showSoftware),
               bundle == "local.palettecamera.a16lab" || bundle.hasPrefix("local.palettecamera.a16lab."),
               let key = command["assetKey"], let sample = UUID(uuidString:key) {
                Task { await exportEditedA16Live(sample, command:command, id:id) }
            }
        case "replayA16CameraStill":
            let bundle = Bundle.main.bundleIdentifier ?? ""
            if onCameraExit == nil, !showNative, !showSoftware,
               bundle == "local.palettecamera.a16lab" || bundle.hasPrefix("local.palettecamera.a16lab."),
               let sample = command["assetKey"].flatMap(UUID.init(uuidString:)),
               let cast = command["cast"], ["Colorful", "Neutral", "DreamyHues"].contains(cast),
               let tone = command["tone"].flatMap(Double.init), (-1...1).contains(tone),
               let color = command["color"].flatMap(Double.init), (-1...1).contains(color) {
                let look = CameraStyleSelection(cast: cast, tone: tone, color: color, intensity: 1)
                let protect = command["preservePortraitLightMap"] == "1"
                Task.detached(priority: .utility) {
                    let context: [String:Any] = ["stage":"a16_camera_still_replay", "commandID":id, "sample":sample.uuidString]
                    let root = URL.documentsDirectory.appending(path:"NativeCameraLab")
                        .appending(path:"CameraStill-\(sample.uuidString)")
                    let input = root.appendingPathExtension("heic")
                    defer { try? FileManager.default.removeItem(at: input) }
                    do {
                        guard let size = try input.resourceValues(forKeys:[.fileSizeKey]).fileSize,
                              size > 0, size < 64 * 1024 * 1024,
                              let data = try? Data(contentsOf:input, options:.mappedIfSafe),
                              SystemPhotos.hash(data) == command["sha256"], RasterImport.isHEIF(data) else {
                            throw StyleBatchError.invalidOutput
                        }
                        let result = try CameraStyleRendering().editableCameraStill(data, selection:look, mainCamera:true,
                            tryCaptureGainMap:true, calibrateLightMap:true, preservePortraitLightMap:protect, sample:sample.uuidString)
                        try result.data.write(to:root.appendingPathExtension("result.heic"), options:.atomic)
                        NativeLabLog.write(context.merging(["inputSHA256": SystemPhotos.hash(data),
                            "outputSHA256": SystemPhotos.hash(result.data), "hdrPreserved": result.hdrPreserved]) { _, new in new })
                    } catch {
                        NativeLabLog.write(context.merging(["reason":error.localizedDescription]) { _, new in new })
                    }
                }
            }
        case "verifyA16StyleDelta":
            let bundle = Bundle.main.bundleIdentifier ?? ""
            if onCameraExit == nil,
               bundle == "local.palettecamera.a16lab" || bundle.hasPrefix("local.palettecamera.a16lab."),
               let key = command["assetKey"], let sample = UUID(uuidString: key) {
                Task.detached(priority: .utility) {
                    let fixtureURL = URL.documentsDirectory.appending(path: "NativeInputLab")
                        .appending(path: "StyleDelta-\(sample.uuidString).plist")
                    let context = ["stage": "a16_style_delta_probe", "commandID": id, "sample": sample.uuidString]
                    guard let size = try? fixtureURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 * 1024 * 1024,
                          let fixture = try? Data(contentsOf: fixtureURL), SystemPhotos.hash(fixture) == command["sha256"] else {
                        NativeLabLog.write(context.merging(["reason": "Missing or changed fixture"]) { current, _ in current })
                        return
                    }
                    var result = PaletteNativeInputProbe.verifyStyleDelta(fixture: fixture)
                    do {
                        for (field, suffix) in [("exportImage", "png"), ("exportCoefficients", "bin")] {
                            if let data = result.removeValue(forKey: field) as? Data {
                                try data.write(to: fixtureURL.deletingPathExtension().appendingPathExtension(suffix), options: .atomic)
                            }
                        }
                    } catch {
                        result["reason"] = error.localizedDescription
                    }
                    NativeLabLog.write(result.merging(context) { _, current in current })
                }
            }
        case "nativeBracketAudit": host?.auditExposureBracket()
        case "nativeBracketTestLook":
            if let host, let cast = command["cast"], ["Standard", "Colorful"].contains(cast) {
                host.setBracketTestLook(cast == "Colorful"
                    ? CameraStyleSelection(cast: cast, tone: -0.3, color: 0.33, intensity: 1)
                    : CameraStyleSelection())
            }
        case "hardware": log(PaletteNativeBridge.inspectHardware())
        case "stereoPair":
            if onCameraExit == nil && !showNative && !showSoftware && !metadataAudit.running {
                StereoPairCapture.shared.capture()
            }
        case "stereoVideoSequence", "stereoVideoClip":
            if onCameraExit == nil, supportsSpatialExperiment, !showNative, !showSoftware, !showSpatialViewfinder,
               !metadataAudit.running, !spatialPhotoRunning, !spatialVideoRecording, let token = UUID(uuidString: id) {
                StereoPairCapture.shared.capture(mode: action == "stereoVideoClip" ? .clip : .timing, id: token)
            }
        case "stereoVideoClipWithAudio":
            if onCameraExit == nil, let token = UUID(uuidString: id) { recordSpatialClip(id: token) }
        case "recordSpecialVideo":
            if onCameraExit == nil, let mode = command["mode"].flatMap(CaptureMode.init(rawValue:)),
               [.cinematic, .stabilized, .video].contains(mode) {
                Task { await recordSpecialVideo(mode, command: id, save: command["save"] == "true") }
            }
        case "verifyPanoramaStyle", "verifyRecentStillStyle":
            if onCameraExit == nil {
                Task {
                    let panorama = action == "verifyPanoramaStyle"
                    let since = command["since"].flatMap(Double.init).flatMap {
                        $0.isFinite ? Date(timeIntervalSince1970: $0) : nil
                    }
                    var receipt: [String: Any] = ["stage": panorama ? "panorama_style_result" : "recent_still_style_result",
                                                  "commandID": id]
                    do {
                        receipt.merge(try await SystemPhotosStyleBatch.shared.verifyNativeStill(
                            panorama: panorama, since: since, filename: command["filename"], saveCopy: command["save"] == "true")) { _, new in new }
                    } catch { receipt["error"] = error.localizedDescription }
                    log(receipt)
                }
            }
        case "recordAndSaveSpatialClip":
            if #available(iOS 18, *), onCameraExit == nil, let token = UUID(uuidString: id) {
                let length = command["seconds"].flatMap(Int.init).flatMap(SpatialClipLength.init(rawValue:)) ?? .one
                recordSpatialClip(id: token, saveToPhotos: true, length: length)
            }
        case "assembleSpatialClip":
            if #available(iOS 18, *), onCameraExit == nil, supportsSpatialExperiment, !showNative, !showSoftware,
               !showSpatialViewfinder, !spatialPhotoRunning, !spatialVideoRecording,
               let token = UUID(uuidString: id), let recording = command["recording"].flatMap(UUID.init(uuidString:)) {
                Task.detached(priority: .utility) {
                    NativeLabLog.write(await SpatialVideoProbe.assemble(recording: recording, command: token,
                                                                        saveToPhotos: command["save"] == "true"))
                }
            }
        case "probeSpatialVideoCodec":
            if #available(iOS 18, *), onCameraExit == nil, supportsSpatialExperiment,
               let key = command["assetKey"], let pair = UUID(uuidString: key), let token = UUID(uuidString: id) {
                Task.detached(priority: .utility) {
                    NativeLabLog.write(await SpatialVideoProbe.run(pair: pair, command: token))
                }
            }
        case "verifyComputerSpatialVideo", "saveSpatialVideoToPhotos":
            if #available(iOS 18, *), onCameraExit == nil, supportsSpatialExperiment,
               let token = UUID(uuidString: id), let hash = command["sha256"], hash.count == 64,
               let samples = Int(command["samples"] ?? "18"), (1...300).contains(samples) {
                Task.detached(priority: .utility) {
                    let result = await SpatialVideoProbe.verifyComputerMovie(command: token, hash: hash, samples: samples,
                                                                            saveToPhotos: action == "saveSpatialVideoToPhotos")
                    NativeLabLog.write(result)
                }
            }
        case "stereoStill":
            if onCameraExit == nil && !showNative && !showSoftware && !metadataAudit.running {
                StereoStillCapture.shared.capture()
            }
        case "captureSpatialPhoto":
            if #available(iOS 18, *), onCameraExit == nil { runSpatialPhoto(commandID: id) }
        case "openSpatialViewfinder":
            if #available(iOS 18, *), onCameraExit == nil, supportsSpatialExperiment,
               !showNative, !showSoftware, !spatialPhotoRunning, !spatialVideoRecording, !metadataAudit.running, !nativeProcessor.running {
                showSpatialViewfinder = true
            }
        case "captureFromSpatialViewfinder":
            if showSpatialViewfinder { spatialViewfinderCommand = id }
        case "closeSpatialViewfinder":
            showSpatialViewfinder = false
        case "saveNativeStereoPairForVerification":
            if #available(iOS 18, *), onCameraExit == nil,
               let key = command["assetKey"], let pair = UUID(uuidString: key) {
                runSpatialPhoto(archive: pair, commandID: id)
            }
        case "rectifyStereoPair":
            if #available(iOS 18, *), onCameraExit == nil, !showNative, !showSoftware, supportsSpatialExperiment,
               let key = command["assetKey"], let pair = UUID(uuidString: key) {
                Task.detached(priority: .utility) {
                    do { NativeLabLog.write(try SpatialPhotoEncoder.rectifyLabCapture(pair)) }
                    catch {
                        NativeLabLog.write(["stage": "native_spatial_rectification_failed", "pair": pair.uuidString,
                                            "reason": String(describing: error)])
                    }
                }
            }
        case "encodeStereoPair":
            if #available(iOS 18, *), onCameraExit == nil, !showNative,
               let key = command["assetKey"], let id = UUID(uuidString: key) {
                Task.detached(priority: .userInitiated) {
                    do {
                        let file = try SpatialPhotoEncoder.encodeLabCapture(id)
                        NativeLabLog.write(["stage": "spatial_heic_encoded", "pair": id.uuidString, "file": file.lastPathComponent])
                    } catch {
                        NativeLabLog.write(["stage": "spatial_heic_failed", "pair": id.uuidString, "reason": String(describing: error)])
                    }
                }
            }
        case "saveStereoPair":
            if #available(iOS 18, *), onCameraExit == nil, !showNative,
               let key = command["assetKey"], let pair = UUID(uuidString: key) {
                Task {
                    do { NativeLabLog.write(try await SpatialPhotoLibrary.shared.saveAndVerify(pair)) }
                    catch { NativeLabLog.write(["stage":"spatial_library_failed","pair":pair.uuidString,
                                                "reason":String(describing: error)]) }
                }
            }
        case "styleState": host?.inspectStyles()
        case "styleFormats": log(PaletteStyleDiagnostics.inventory())
        case "syncStyles": host?.syncStyles()
        case "traceStylesOn": host?.traceStyles(true)
        case "traceStylesOff": host?.traceStyles(false)
        case "nativeProcessorProbe": probeNativeProcessor()
        case "nativeProcessorPrepare": probeNativeProcessor(preparing: true)
        case "nativeInputProbe": probeNativeInputs()
        case "nativeRenderProbe": probeNativeInputs(rendering: true)
        case "softwareInspect": software.inspect()
        case "softwareProbe": software.probe(command)
        case "cameraStyleCubeAudit":
            Task.detached(priority: .userInitiated) { NativeLabLog.write(CameraStyleRendering.verifyPixels()) }
        case "liveSkinReplay":
            if let value = command["coverSeconds"], let key = Double(value), key.isFinite, key >= 0 {
                let movie = URL.documentsDirectory.appending(path: "NativeCameraLab/LiveSkinReplay.mov")
                Task.detached(priority: .userInitiated) {
                    do { NativeLabLog.write(try await CameraStyleRendering.auditLiveMovie(movie, cover: key)) }
                    catch { NativeLabLog.write(["stage":"native_live_skin_replay","error":String(describing: error)]) }
                }
            }
        case "portraitSkinAudit", "livePortraitAudit":
            Task.detached(priority: .userInitiated) {
                let live = action == "livePortraitAudit"
                let file = URL.documentsDirectory.appending(path: "NativeCameraLab/PortraitAudit.png")
                guard let bytes = try? Data(contentsOf: file), bytes.count == 791555,
                      SystemPhotos.hash(bytes) == "88431cd9653ccd539741b555fb0a46b61558b301d4110412b5bc28b5e3ea6cb5" else {
                    NativeLabLog.write(["stage":live ? "native_live_portrait_audit" : "native_portrait_skin_audit",
                                        "error":"Portrait fixture unavailable"])
                    return
                }
                NativeLabLog.write(live ? CameraStyleRendering.auditLivePortraitSample(bytes) : CameraStyleRendering.auditPortraitSample(bytes))
            }
        case "softwareOpen", "softwareLive":
            guard !showNative, !metadataAudit.running, !nativeProcessor.running else { log(["commandID": id, "result": "close active capture or wait for active diagnostic"]); return }
            showSoftware = true
            software.configure(command)
            if action == "softwareLive" { software.start() }
        case "softwareStyle": software.configure(command)
        case "softwareStop": software.stop()
        default: log(["commandID": id, "result": "unsupported action"]); return
        }
        log(["commandID": id, "action": action, "result": "dispatched; inspect subsequent logs for outcome"])
    }
}

// Keep native setup off the UI thread and show the outcome beside its button.
// Every published change is delivered on the main queue; native work is serial.
private final class NativeProcessorProbeModel: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status = "尚未验证原生引擎初始化。"
    @Published private(set) var report = ""
    @Published private(set) var previewImages: [UIImage] = []
    private let queue = DispatchQueue(label: "PaletteCamera.native-processor-probe")

    func startInputs(rendering: Bool) {
        guard !running else { return }
        running = true
        status = "正在核对固定参考样片…"
        report = ""
        previewImages = []
        queue.async {
            let logger: ([String: Any]) -> Void = { event in
                NativeLabLog.write(event)
                if let step = event["step"] as? String {
                    let text = step.hasPrefix("render_") ? "正在执行原生风格像素实验：\(step.dropFirst(7))…"
                        : (step.hasPrefix("decode_") ? "正在解码原生辅助图：\(step.dropFirst(7))…" : "正在检查真实样片和原生元数据…")
                    DispatchQueue.main.async { self.status = text }
                }
            }
            let value = rendering ? PaletteNativeInputProbe.render(log: logger) : PaletteNativeInputProbe.run(log: logger)
            NativeLabLog.write(value)
            let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            let details = data.map { String(decoding: $0, as: UTF8.self) } ?? "请通过 USB 读取详细日志。"
            let success = (value[rendering ? "nativeRenderVerified" : "inputDecodingVerified"] as? NSNumber)?.boolValue == true && value["exception"] == nil
            let passed = rendering ? "观察到原生风格引擎、Metal 处理和实际像素变化。实时相机、HDR 与输入解释仍待验证。"
                : "4 项真实辅助图已完成原生解码，曲线结构已验证。线性数据含义及风格渲染尚待验证。"
            let message = success ? passed : "\(rendering ? "原生像素实验" : "输入验证")未通过：\(value["reason"] as? String ?? "请查看详细日志")"
            var previews: [UIImage] = []
            if rendering, let run = value["runID"] as? String, UUID(uuidString: run) != nil,
               let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let directory = documents.appendingPathComponent("NativeRenderLab").appendingPathComponent(run)
                let files = ["original.png", "appleLogInverse-engine-0.png", "appleLogInverse-engine-1.png"]
                let loaded = files.compactMap { UIImage(contentsOfFile: directory.appendingPathComponent($0).path) }
                if loaded.count == 3 { previews = loaded }
            }
            DispatchQueue.main.async {
                self.report = details
                self.previewImages = previews
                self.status = message
                self.running = false
            }
        }
    }

    func start(preparing: Bool) {
        guard !running else { return }
        running = true
        status = "正在加载系统原生处理器…"
        report = ""
        queue.async {
            let value = PaletteSoftwareRenderer.probeNativeProcessor(preparing: preparing, log: { event in
                NativeLabLog.write(event)
                if let step = event["step"] as? String {
                    let text = Self.stepDescription(step)
                    DispatchQueue.main.async { self.status = text }
                }
            })
            NativeLabLog.write(value)
            let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            let details = data.map { String(decoding: $0, as: UTF8.self) } ?? "日志序列化失败，请通过 USB 读取阶段记录。"
            let verified = (value["setupResourcesVerified"] as? NSNumber)?.boolValue == true
            let released = (value["released"] as? NSNumber)?.boolValue == true
            let prepared = (value["prepareResourcesVerified"] as? NSNumber)?.boolValue == true
            let success = verified && released && value["exception"] == nil && (!preparing || prepared)
            let passed = preparing ? "原生处理准备成功：类型 13 已通过，必要资源已就绪。尚未输入或处理图像。"
                : "初始化成功：4 项原生资源已就绪并正常释放。尚未处理图像，取景画面不会改变。"
            let failed = preparing ? "原生处理准备未通过" : "初始化未通过"
            let message = success ? passed : "\(failed)：\(value["reason"] as? String ?? "请查看详细日志")"
            DispatchQueue.main.async {
                self.report = details
                self.status = message
                self.running = false
            }
        }
    }

    private static func stepDescription(_ step: String) -> String {
        switch step {
        case "load_system_bundle": return "正在加载系统原生处理器…"
        case "validate_runtime_ABI": return "正在核对原生接口…"
        case "create_metal_queue": return "正在创建 GPU 队列…"
        case "initialize_without_isp_session": return "正在初始化原生处理器…"
        case "get_native_streaming_configuration", "assign_configuration": return "正在设置原生流式配置…"
        case "native_setup": return "正在建立原生处理资源…"
        case "verify_setup_resources": return "正在检查 4 项必要资源…"
        case "native_prepare_type_13": return "正在执行原生处理准备（类型 13）…"
        case "verify_prepare_resources": return "正在检查渲染器及处理准备资源…"
        case "release_processor": return "正在释放原生处理器…"
        default: return "正在验证原生引擎…"
        }
    }
}

// This probe only examines metadata supplied by the target's own public
// capture graph. No synthetic fields, renderer, photos or pixel data are saved.
private final class NativeMetadataAudit: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published private(set) var running = false
    @Published private(set) var status = "只记录原生帧元数据键、类型与长度，不保存图像。"
    private let queue = DispatchQueue(label: "PaletteCamera.native-metadata-audit")
    private var session: AVCaptureSession?
    private var device: AVCaptureDevice?
    private var frame = 0
    private var runID = UUID()
    private static let fieldNames = ["GlobalToneCurveLookUpTable", "LTMRelativeBrightness", "HRGainDownRatio",
        "LTMDigitalGain", "ispDGain", "ispDGainRangeExpansionFactor", "BrightnessValue", "FaceBasedGlobalExposureBoostRatio",
        "TransferFunction", "ColorPrimaries", "YCbCrMatrix", "SmartStyle", "SemanticStyle", "LinearMetadata", "PersonMask", "SkinMask", "SkyMask"]

    func start(zoom: CGFloat) {
        guard !running else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            status = "请先授予相机权限。"; return
        }
        running = true
        status = "正在采样物理主摄 \(Int(zoom))×"
        queue.async { self.begin(zoom: zoom) }
    }

    private func begin(zoom: CGFloat) {
        let id = UUID()
        runID = id
        frame = 0
        do {
            guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  !camera.isVirtualDevice else { finish("物理主摄不可用"); return }
            let graph = AVCaptureSession()
            let input = try AVCaptureDeviceInput(device: camera)
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [:] // Ask for the native output format.
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            graph.beginConfiguration()
            if graph.canSetSessionPreset(.high) { graph.sessionPreset = .high }
            guard graph.canAddInput(input), graph.canAddOutput(output) else {
                graph.commitConfiguration(); finish("采集接口不可用"); return
            }
            graph.addInput(input)
            graph.addOutput(output)
            graph.commitConfiguration()
            session = graph
            device = camera
            try camera.lockForConfiguration()
            camera.videoZoomFactor = min(camera.maxAvailableVideoZoomFactor, max(camera.minAvailableVideoZoomFactor, zoom))
            camera.unlockForConfiguration()
            graph.startRunning()
            NativeLabLog.write(["stage": "native_metadata_audit_start", "runID": id.uuidString,
                "requestedZoom": Double(zoom), "actualZoom": Double(camera.videoZoomFactor),
                "deviceType": camera.deviceType.rawValue, "virtual": camera.isVirtualDevice,
                "running": graph.isRunning])
            guard graph.isRunning else { finish("采集会话启动失败"); return }
            queue.asyncAfter(deadline: .now() + 10) {
                if self.runID == id, self.session != nil { self.finish("采样超时，检查已记录的帧") }
            }
        } catch { finish(error.localizedDescription) }
    }

    func cancel() { queue.async { if self.session != nil { self.finish("已停止采样") } } }

    private func finish(_ message: String) {
        if session?.isRunning == true { session?.stopRunning() }
        session = nil; device = nil
        NativeLabLog.write(["stage": "native_metadata_audit_end", "runID": runID.uuidString,
                           "receivedFrames": frame, "result": message])
        DispatchQueue.main.async { self.running = false; self.status = message }
    }

    private static func summarize(_ value: Any?) -> [String: Any] {
        guard let dictionary = value as? [String: Any] else { return ["present": false] }
        var found: [[String: Any]] = []
        var visited = 0
        func scan(_ dict: [String: Any], _ prefix: String, _ depth: Int) {
            guard depth <= 4 else { return }
            for key in dict.keys.sorted() {
                guard visited < 2048, let item = dict[key] else { return }
                visited += 1
                let path = prefix + key
                if Self.fieldNames.contains(where: { key.localizedCaseInsensitiveContains($0) }) {
                    var entry: [String: Any] = ["path": path, "type": String(describing: type(of: item))]
                    if let data = item as? Data { entry["bytes"] = data.count }
                    else if let array = item as? [Any] { entry["count"] = array.count }
                    else if let nested = item as? [String: Any] { entry["count"] = nested.count }
                    found.append(entry)
                }
                if let child = item as? [String: Any] { scan(child, path + "/", depth + 1) }
            }
        }
        scan(dictionary, "", 0)
        return ["present": true, "topLevelKeys": dictionary.keys.sorted(), "candidates": found,
                "visitedKeys": visited, "scanLimit": 2048, "candidateMatch": "case-insensitive symbol-name fragment; absence is not proof of absence in the ISP"]
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard session != nil, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frame += 1
        // Record three frames after initial exposure/white-balance settling.
        guard [30, 45, 60].contains(frame) else { return }
        NativeLabLog.write(PaletteStyleDiagnostics.inspect(sample: sampleBuffer))
        let samplePropagated = CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault, target: sampleBuffer,
                                                             attachmentMode: kCMAttachmentMode_ShouldPropagate)
        let sampleLocal = CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault, target: sampleBuffer,
                                                        attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
        let perSample = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[String: Any]]) ?? []
        let formatExtensions = CMSampleBufferGetFormatDescription(sampleBuffer).map { CMFormatDescriptionGetExtensions($0) }
        NativeLabLog.write(["stage": "native_metadata_audit_frame", "runID": runID.uuidString, "frame": frame,
            "zoom": Double(device?.videoZoomFactor ?? 0), "width": CVPixelBufferGetWidth(pixel), "height": CVPixelBufferGetHeight(pixel),
            "pixelFormat": String(format: "%08X", CVPixelBufferGetPixelFormatType(pixel)),
            "samplePropagated": Self.summarize(samplePropagated), "sampleLocal": Self.summarize(sampleLocal),
            "pixelPropagated": Self.summarize(CVBufferCopyAttachments(pixel, .shouldPropagate)),
            "pixelLocal": Self.summarize(CVBufferCopyAttachments(pixel, .shouldNotPropagate)),
            "perSample": perSample.prefix(8).map { Self.summarize($0) },
            "formatExtensions": Self.summarize(formatExtensions)])
        if frame == 60 { queue.async { if self.session != nil { self.finish("已采集 3 帧元数据记录，未保存画面") } } }
    }
}

enum NativeLabLog {
    static func write(_ value: [String: Any]) {
        do {
            let directory = URL.documentsDirectory.appendingPathComponent("NativeCameraLab", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var event = value
            event["timestamp"] = ISO8601DateFormatter().string(from: Date())
            event["appBuild"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            let data = try JSONSerialization.data(withJSONObject: event, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json"), options: .atomic)
        } catch { NSLog("NativeLab log write failed: %@", error.localizedDescription) }
    }
}

private struct NativeCameraSurface: UIViewControllerRepresentable {
    let hostReady: (NativeCameraHost) -> Void
    let close: () -> Void
    let captureStatus: (String) -> Void
    let captureThumbnail: (UIImage, String) -> Void
    func makeUIViewController(context: Context) -> UIViewController {
        let host = NativeCameraHost()
        host.close = close
        host.captureStatus = captureStatus
        host.captureThumbnail = captureThumbnail
        DispatchQueue.main.async { hostReady(host) }
        return host
    }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) { }
}

private struct ApplePhotoReview: UIViewControllerRepresentable {
    let viewer: UIViewController
    let library: PHFetchResult<PHAsset>
    let returnToCamera: () -> Void
    let openLibrary: () -> Void
    let appeared: () -> Void

    // Photos rewrites the navigation items itself as its controls change.
    // Keep the camera-roll controls in the surrounding navigation view.
    final class Navigation: UINavigationController {
        weak var photo: UIViewController?
        let album = UIButton(type: .system)
        var roll: CameraRollStrip?
        private var timer: Timer?
        func installControls(library: PHFetchResult<PHAsset>, viewer: UIViewController, openLibrary: @escaping () -> Void) {
            photo = viewer
            album.setImage(UIImage(systemName: "photo.on.rectangle"), for: .normal)
            album.accessibilityLabel = "所有照片"
            album.addAction(UIAction { _ in openLibrary() }, for: .touchUpInside)
            let strip = CameraRollStrip(library: library, viewer: viewer)
            roll = strip
            for control in [album as UIView, strip] {
                control.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(control)
            }
            NSLayoutConstraint.activate([
                album.trailingAnchor.constraint(equalTo: navigationBar.trailingAnchor, constant: -102),
                album.centerYAnchor.constraint(equalTo: navigationBar.centerYAnchor),
                album.widthAnchor.constraint(equalToConstant: 40), album.heightAnchor.constraint(equalToConstant: 44),
                strip.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
                strip.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -2),
                strip.heightAnchor.constraint(equalToConstant: 36)
            ])
        }
        private func refreshControls() {
            guard let photo, let roll else { return }
            let hidden = topViewController !== photo || presentedViewController != nil ||
                         photo.presentedViewController != nil || isNavigationBarHidden
            album.isHidden = hidden
            roll.isHidden = hidden
            guard !hidden else { return }
            if !view.subviews.suffix(2).elementsEqual([album as UIView, roll], by: { $0 === $1 }) {
                view.bringSubviewToFront(album)
                view.bringSubviewToFront(roll)
            }
            if let current = PaletteNativeBridge.visiblePhotoIdentifier(in: photo) { roll.display(current) }
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            refreshControls()
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshControls() }
            }
        }
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            timer?.invalidate()
            timer = nil
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            refreshControls()
        }
    }

    final class Coordinator: NSObject, UINavigationControllerDelegate {
        let parent: ApplePhotoReview
        let camera = UIViewController()
        private var shown = false
        init(_ parent: ApplePhotoReview) { self.parent = parent }
        func navigationController(_ navigationController: UINavigationController,
                                  didShow viewController: UIViewController, animated: Bool) {
            if viewController === parent.viewer {
                if !shown { shown = true; parent.appeared() }
            } else if shown && viewController === camera { parent.returnToCamera() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let coordinator = context.coordinator
        coordinator.camera.navigationItem.backButtonTitle = "相机"
        let navigation = Navigation(rootViewController: coordinator.camera)
        navigation.overrideUserInterfaceStyle = .dark
        navigation.delegate = coordinator
        navigation.pushViewController(viewer, animated: false)
        navigation.installControls(library: library, viewer: viewer, openLibrary: openLibrary)
        return navigation
    }
    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}
}

private final class CameraRollStrip: UIStackView {
    let library: PHFetchResult<PHAsset>
    weak var viewer: UIViewController?
    private var selectedID: String?
    private var index = 0
    private var requests: [PHImageRequestID] = []

    init(library: PHFetchResult<PHAsset>, viewer: UIViewController) {
        self.library = library
        self.viewer = viewer
        super.init(frame: .zero)
        axis = .horizontal
        alignment = .center
        spacing = 3
        isAccessibilityElement = true
        accessibilityLabel = "照片选取器"
        accessibilityTraits = .adjustable
    }
    required init(coder: NSCoder) { fatalError("Use init(library:viewer:)") }

    func display(_ identifier: String) {
        guard identifier != selectedID,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else { return }
        let position = library.index(of: asset)
        guard position != NSNotFound else { return }
        index = position
        selectedID = identifier
        accessibilityValue = "照片\(position + 1) / \(library.count)"
        NativeLabLog.write(["stage":"native_review_current_photo","assetToken":SystemPhotos.token(identifier),
                            "index":position,"count":library.count])
        requests.forEach { PHImageManager.default().cancelImageRequest($0) }
        requests.removeAll()
        for child in arrangedSubviews { child.removeFromSuperview() }
        let start = max(0, min(position - 3, library.count - 7))
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .opportunistic
        for i in start..<min(start + 7, library.count) {
            let item = UIButton(type: .custom)
            item.clipsToBounds = true
            item.layer.cornerRadius = 4
            item.backgroundColor = .secondarySystemFill
            item.imageView?.contentMode = .scaleAspectFill
            item.contentHorizontalAlignment = .fill
            item.contentVerticalAlignment = .fill
            item.layer.borderColor = UIColor.white.cgColor
            item.layer.borderWidth = i == position ? 2 : 0
            item.addAction(UIAction { [weak self] _ in self?.select(i) }, for: .touchUpInside)
            addArrangedSubview(item)
            let size: CGFloat = i == position ? 35 : 27
            NSLayoutConstraint.activate([item.widthAnchor.constraint(equalToConstant: size),
                                         item.heightAnchor.constraint(equalToConstant: size)])
            requests.append(PHImageManager.default().requestImage(for: library.object(at: i),
                targetSize: CGSize(width: 110, height: 110), contentMode: .aspectFill, options: options) { [weak item] image, _ in
                    guard let image else { return }
                    DispatchQueue.main.async { item?.setImage(image.withRenderingMode(.alwaysOriginal), for: .normal) }
                })
        }
    }
    private func select(_ position: Int) {
        guard let viewer, position >= 0, position < library.count else { return }
        PaletteNativeBridge.showPhoto(at: UInt(position), expected: library.object(at: position), in: viewer)
    }
    override func accessibilityIncrement() { select(index + 1) }
    override func accessibilityDecrement() { select(index - 1) }
}

// Keep the same paging and return behavior when this system version cannot
// construct the native viewer. Resolve only visible pages and their neighbors.
private struct CameraRollPages: UIViewControllerRepresentable {
    let library: PHFetchResult<PHAsset>
    let start: Int
    let thumbnail: UIImage?

    final class Page: UIHostingController<NativeGalleryPhoto> {
        let index: Int
        init(index: Int, asset: PHAsset, thumbnail: UIImage?) {
            self.index = index
            super.init(rootView: NativeGalleryPhoto(identifier: asset.localIdentifier, thumbnail: thumbnail))
        }
        @MainActor required dynamic init?(coder: NSCoder) { return nil }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource {
        let source: CameraRollPages
        init(_ source: CameraRollPages) { self.source = source }
        func page(at index: Int) -> Page? {
            guard index >= 0, index < source.library.count else { return nil }
            return Page(index: index, asset: source.library.object(at: index),
                        thumbnail: index == source.start ? source.thumbnail : nil)
        }
        func pageViewController(_ controller: UIPageViewController, viewControllerBefore current: UIViewController) -> UIViewController? {
            (current as? Page).flatMap { page(at: $0.index - 1) }
        }
        func pageViewController(_ controller: UIPageViewController, viewControllerAfter current: UIViewController) -> UIViewController? {
            (current as? Page).flatMap { page(at: $0.index + 1) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        controller.dataSource = context.coordinator
        if let first = context.coordinator.page(at: start) {
            controller.setViewControllers([first], direction: .forward, animated: false)
        }
        return controller
    }
    func updateUIViewController(_ controller: UIPageViewController, context: Context) {}
}

private struct NativeGalleryPhoto: View {
    @Environment(\.scenePhase) private var scenePhase
    let identifier: String?
    let thumbnail: UIImage?
    @State private var video: PHAsset?
    @State private var image: UIImage?
    @State private var livePhoto: PHLivePhoto?
    @State private var loaded = false

    var body: some View {
        Group {
            if let video {
                SystemVideoDetail(asset: video)
            } else if let livePhoto {
                LivePhotoSurface(photo: livePhoto).accessibilityLabel("实况照片预览")
            } else if let image = image ?? thumbnail {
                Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("系统照片预览")
            } else if loaded {
                ContentUnavailableView(identifier == nil ? "暂无照片" : "无法读取照片", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .navigationTitle(video != nil ? "视频" : (livePhoto == nil ? "照片" : "实况照片"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            guard let identifier, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
                image = nil; livePhoto = nil; video = nil; loaded = true; return
            }
            if asset.mediaType == .video { video = asset; loaded = true; return }
            let current = await SystemPhotos.thumbnail(asset, size: CGSize(width: 1800, height: 1800), fullPreview: true)
            guard !Task.isCancelled else { return }
            image = current
            let motion = asset.mediaSubtypes.contains(.photoLive) ? await SystemPhotos.livePhoto(asset) : nil
            guard !Task.isCancelled else { return }
            livePhoto = motion
            loaded = true
            NativeLabLog.write(["stage":"native_review_loaded","assetToken":SystemPhotos.token(identifier),
                                "imageLoaded":image != nil,"liveLoaded":livePhoto != nil])
        }
    }
}

// A UIKit container supplies explicit containment, edge constraints and an exit
// gesture independently of private control layout. No overlay steals native buttons.
final class NativeCameraHost: UIViewController, UIGestureRecognizerDelegate {
    var close: (() -> Void)?
    var captureStatus: ((String) -> Void)?
    var captureThumbnail: ((UIImage, String) -> Void)?
    private var native: UIViewController?
    private var installed = false
    private var styleTimer: Timer?
    private var lastStyleData: Data?
    private let styledViewfinder = NativeStyleViewfinder()
    private var previewTimer: Timer?
    private var bottomShutterConnected = false
    private let receiver = SystemStillReceiver()
    private var systemMode: SystemStillMode = .photo
    private var systemLook = CameraStyleSelection()
    private var systemNight = false
    private var ownedNightOutput: AVCapturePhotoOutput?
    private var directNight = false
    private var savedExposure: (AVCaptureDevice, AVCaptureDevice.Format, CMTime, CMTime)?
    private var savedLowLightBoost: (AVCaptureDevice, Bool)?
    var syncMode: ((SystemStillMode) -> Void)?
    private var lastModeCheck: TimeInterval = 0
    private var pendingCameraTest = false
    private func restoreLowLight() {
        if let output = ownedNightOutput { PaletteStyleDiagnostics.endNightOutput(output) }
        ownedNightOutput = nil
        directNight = false
        if let (camera,format,old,ours) = savedExposure, (try? camera.lockForConfiguration()) != nil {
            if camera.activeFormat === format, camera.activeMaxExposureDuration == ours {
                camera.activeMaxExposureDuration = old
                NativeLabLog.write(["stage":"system_lowlight_restored","seconds":camera.activeMaxExposureDuration.seconds])
            }
            camera.unlockForConfiguration()
            savedExposure = nil
        }
        guard let (device, before) = savedLowLightBoost else {return}
        if (try? device.lockForConfiguration()) != nil {
            device.automaticallyEnablesLowLightBoostWhenAvailable = before
            device.unlockForConfiguration()
            savedLowLightBoost = nil
        }
    }

    private func configureLowLight(_ enabled: Bool) {
        restoreLowLight()
        guard enabled, let native,
              let session = PaletteStyleDiagnostics.preview(for:native)?.session,
              let device = session.inputs.compactMap({ ($0 as? AVCaptureDeviceInput)?.device })
                .first(where:{$0.hasMediaType(.video)}) else {return}
        if device.position == .back, let output = session.outputs.compactMap({$0 as? AVCapturePhotoOutput}).first {
            var probe = PaletteStyleDiagnostics.nightOutput(output,device:device,enable:true)
            probe["stage"] = "system_lowlight_output"
            NativeLabLog.write(probe)
            if probe["enabled"] as? Bool == true && probe["previous"] as? Bool == false {
                ownedNightOutput = output
            }
            directNight = probe["ready"] as? Bool == true
            if directNight {return}
        }
        if device.isLowLightBoostSupported, (try? device.lockForConfiguration()) != nil {
            savedLowLightBoost = (device,device.automaticallyEnablesLowLightBoostWhenAvailable)
            device.automaticallyEnablesLowLightBoostWhenAvailable = true
            device.unlockForConfiguration()
        }
        // Let iOS meter the scene. Do not force ISO, override AE lock, or extend exposure in video.
        let before = device.activeMaxExposureDuration
        if savedExposure == nil, device.position == .back, (try? device.lockForConfiguration()) != nil {
            let format = device.activeFormat
            let old = device.activeMaxExposureDuration
            if device.exposureMode == .continuousAutoExposure,
               let limit = LowLightExposure.limit(current:old,minTime:format.minExposureDuration,maxTime:format.maxExposureDuration) {
                device.activeMaxExposureDuration = limit
                savedExposure = (device,format,old,device.activeMaxExposureDuration)
            }
            device.unlockForConfiguration()
        }
        NativeLabLog.write(["stage":"system_lowlight_policy","boostSupported":device.isLowLightBoostSupported,
            "originalLimit":before.seconds,"currentLimit":device.activeMaxExposureDuration.seconds,
            "formatLimit":device.activeFormat.maxExposureDuration.seconds,"extended":savedExposure != nil,
            "autoBoost":device.automaticallyEnablesLowLightBoostWhenAvailable,"nativeNightSupported":systemNight])
    }

    // Test local CameraUI delivery without claiming a night exposure.
    func testLocalCameraDelivery() {
        guard ProcessInfo.processInfo.arguments.contains("--native-camera-lab"), let native,
              systemMode == .photo, !pendingCameraTest, !finishingStill, pendingPhoto == nil,
              PaletteStyleDiagnostics.setSpecialDelegate(receiver,in:native) else {return}
        systemLook = selectedLook(native) ?? .init()
        pendingCameraTest = true
        inspectSpecial()
        let triggered = PaletteStyleDiagnostics.triggerSystemPhoto(native)
        NativeLabLog.write(["stage":"system_shutter_result","triggered":triggered,"mode":"local-test"])
        Task { @MainActor [weak self] in
            try? await Task.sleep(for:.seconds(15))
            guard let self, pendingCameraTest else {return}
            pendingCameraTest = false
            _ = PaletteStyleDiagnostics.setSpecialDelegate(nil,in:native)
            NativeLabLog.write(["stage":"system_still_timeout"])
        }
    }
    private var finishingStill = false
    private var lastPanoramaHash: String?
    private var lastPanoramaTime: TimeInterval = 0
    private var switching = false

    func inspectSpecial(command: String = "") {
        guard let native else { return }
        var state = PaletteStyleDiagnostics.specialState(native)
        state["stage"] = "system_mode_state"
        state["commandID"] = command
        state["requestedMode"] = systemMode.rawValue
        state["ready"] = systemMode.isReady(state)
        state["nightRouteAvailable"] = systemNight
        state["usingSystemNight"] = systemMode == .night && systemNight &&
            state["_isNightModeActiveForCurrentSettings"] as? Bool == true
        state["lowLightOnly"] = systemMode == .night && !systemNight
        state["previewRunning"] = PaletteStyleDiagnostics.preview(for:native)?.session?.isRunning == true
        NativeLabLog.write(state)
    }

    func selectSpecial(_ mode: SystemStillMode, command: String, completion: @escaping (SystemStillMode) -> Void) {
        guard let native, !switching, !pendingCameraTest, !finishingStill, pendingPhoto == nil, pendingBracket == nil else {
            captureStatus?("请等当前拍摄结束")
            return
        }
        let state = PaletteStyleDiagnostics.specialState(native)
        guard state["isCapturingPhoto"] as? Bool != true else { captureStatus?("请先结束拍摄"); return }
        let useNight = mode == .night && SystemStillMode.supportsNight(state)
        if mode == .panorama || useNight {
            guard PaletteStyleDiagnostics.setSpecialDelegate(receiver,in:native) else {
                captureStatus?("系统拍摄回调不可用，可从菜单选取原片")
                inspectSpecial(command:command)
                return
            }
            if systemMode != .panorama { systemLook = selectedLook(native) ?? .init() }
            requestedLivePhoto = false
        }
        let panorama = mode == .panorama
        if !mode.isReady(state) && !PaletteStyleDiagnostics.switchPanorama(panorama,in:native) {
            captureStatus?("此镜头未开放该模式，可从菜单选取原片")
            inspectSpecial(command:command)
            return
        }
        switching = true
        if panorama { styledViewfinder.stop() }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<20 {
                try? await Task.sleep(for:.milliseconds(140))
                if mode.isReady(PaletteStyleDiagnostics.specialState(native)) { break }
            }
            switching = false
            let updated = PaletteStyleDiagnostics.specialState(native)
            if mode.isReady(updated) {
                systemMode = mode
                systemNight = useNight
                configureLowLight(mode == .night && !useNight)
                if mode != .photo { requestedLivePhoto = false }
                completion(mode)
                if mode == .photo || (mode == .night && !useNight) {
                    if updated["receiver"] as? String == NSStringFromClass(SystemStillReceiver.self) {
                        _ = PaletteStyleDiagnostics.setSpecialDelegate(nil,in:native)
                    }
                    captureStatus?(mode == .photo ? "照片" : (directNight ? "系统夜景请求 · 请拿稳手机" : "低光自动曝光 · 请拿稳手机，已关闭闪光和实况"))
                } else if panorama { captureStatus?("沿箭头扫宽一些，短幅也会收进 Palette 全景相簿") }
                else { captureStatus?("光线不足时由系统自动决定夜间曝光") }
            } else { captureStatus?("模式切换失败，请先切回后置主摄") }
            inspectSpecial(command:command)
        }
    }

    private func receiveSystemStill(_ input: Data?, details: [String:Any]) {
        var event = details
        event["stage"] = "system_still_callback"
        event["mode"] = systemMode.rawValue
        event["bytes"] = input?.count ?? 0
        NativeLabLog.write(event)
        guard (pendingCameraTest || systemMode != .photo), !finishingStill else { return }
        if pendingCameraTest, let native {
            pendingCameraTest = false
            _ = PaletteStyleDiagnostics.setSpecialDelegate(nil,in:native)
        }
        guard let input else {
            if ProcessInfo.processInfo.systemUptime - lastPanoramaTime > 5 {
                captureStatus?("未收到完整原片，请检查系统照片")
            }
            return
        }
        if systemMode == .panorama {
            let hash = SystemPhotos.hash(input)
            let now = ProcessInfo.processInfo.systemUptime
            guard lastPanoramaHash != hash || now - lastPanoramaTime > 15 else { return }
            lastPanoramaHash = hash
            lastPanoramaTime = now
        }
        let mode = systemMode
        let look = systemLook
        finishingStill = true
        captureStatus?("正在保存可调色照片")
        Task { @MainActor in
            defer { finishingStill = false }
            do {
                let (image,applied) = try await Task.detached(priority:.userInitiated) {
                    do { return (try SystemStillRenderer.render(input,look:look),look) }
                    catch where !look.isNeutral {
                        return (try SystemStillRenderer.render(input,look:.init()),CameraStyleSelection())
                    }
                }.value
                try await saveNativeCapture(image.data,hdr:image.hdrPreserved,bakedLook:applied == look,
                    look:applied,source:"system-"+mode.rawValue,method:"CameraUI",status:{ self.captureStatus?($0) })
                if applied != look { captureStatus?("已保留原尺寸，请在照片中选择风格") }
            } catch {
                // Preserve a recoverable original if the style pipeline rejects the capture.
                let url = URL.documentsDirectory.appendingPathComponent("Unprocessed-\(UUID()).image")
                let kept = (try? input.write(to:url,options:.atomic)) != nil
                NativeLabLog.write(["stage":"system_still_failed","error":error.localizedDescription,"kept":kept])
                captureStatus?(kept ? "调色未完成，原片已保留在 App 文件中" : "未能保存原片")
            }
        }
    }

    func triggerSpecial() {
        guard let native, !switching, !finishingStill, systemMode != .photo else { return }
        if systemMode == .night, !systemNight {
            guard let look = captureSelection(native) else { captureStatus?("请等待取景稳定"); return }
            captureStyledPhoto(look,source:"low-light",allowsHDRBracket:false) { [weak self] in self?.captureStatus?($0) }
            return
        }
        if systemMode == .night { systemLook = selectedLook(native) ?? .init() }
        let triggered = PaletteStyleDiagnostics.triggerSystemPhoto(native)
        NativeLabLog.write(["stage":"system_shutter_result","triggered":triggered,"mode":systemMode.rawValue])
        if !triggered { captureStatus?("请使用系统底部快门") }
    }
    private var requestedLivePhoto: Bool?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let root = native?.viewIfLoaded, let well = NSClassFromString("CAMImageWell") else { return }
        func hideSystemWell(in view: UIView) {
            if view.isKind(of: well) {
                view.isHidden = true
                view.accessibilityElementsHidden = true
                return
            }
            for child in view.subviews { hideSystemWell(in: child) }
        }
        hideSystemWell(in: root)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(exitGesture(_:)))
        gesture.numberOfTouchesRequired = 2
        gesture.minimumPressDuration = 0.8
        gesture.cancelsTouchesInView = false
        gesture.delegate = self
        view.addGestureRecognizer(gesture)
        view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "关闭原生相机实验", target: self, selector: #selector(accessibleExit))]
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
        if installed { connectAfterReturn(); configureLowLight(systemMode == .night && !systemNight); startPreviewUpdates(); return }
        installed = true
        snapshot(stage: "host_visible_before_native_init")
        DispatchQueue.main.async { [weak self] in self?.installNative() }
    }

    private func connectAfterReturn() {
        if let native, systemMode == .panorama || systemNight {
            _ = PaletteStyleDiagnostics.setSpecialDelegate(receiver,in:native)
        }
    }

    private func installNative() {
        NativeLabLog.write(["stage": "native_init_started"])
        let child = PaletteNativeBridge.makeController()
        native = child
        receiver.received = { [weak self] data, details in self?.receiveSystemStill(data,details:details) }
        NativeLabLog.write(["stage": "native_init_returned", "class": String(describing: type(of: child))])
        addChild(child)
        child.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(child.view)
        NSLayoutConstraint.activate([
            child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            child.view.topAnchor.constraint(equalTo: view.topAnchor), child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        child.didMove(toParent: self)
        startPreviewUpdates()
        view.layoutIfNeeded()
        NativeLabLog.write(PaletteStyleDiagnostics.inventory())
        inspectStyles()
        snapshot(stage: "native_embedded")
        for seconds in [1.0, 3.0, 8.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.snapshot(stage: "native_after_\(Int(seconds))s") }
        }
    }

    private func startPreviewUpdates() {
        guard previewTimer == nil else { return }
        previewTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self, let native = self.native,
                  let layer = PaletteStyleDiagnostics.preview(for: native) else {
                self?.styledViewfinder.stop()
                return
            }
            self.connectBottomShutter(native)
            let now = ProcessInfo.processInfo.systemUptime
            if !self.switching && now - self.lastModeCheck > 0.65 {
                self.lastModeCheck = now
                let actual = PaletteStyleDiagnostics.currentPhotoMode(native)
                if (actual == 3 && self.systemMode != .panorama) || (actual == 0 && self.systemMode == .panorama) {
                    self.selectSpecial(actual == 3 ? .panorama : .photo, command:"swipe") { [weak self] in self?.syncMode?($0) }
                }
            }
            if self.switching || self.systemMode == .panorama {
                self.styledViewfinder.stop()
                return
            }
            self.openRequestedStylePicker()
            guard let look = self.selectedLook(native) else {
                self.styledViewfinder.stop()
                return
            }
            let live = self.requestedLivePhoto ?? (PaletteStyleDiagnostics.resolvedLivePhotoMode(in: native) > 0)
            self.styledViewfinder.update(layer, selection: look, live: live)
        }
    }

    private var pendingPhoto: NativeStylePhoto?
    private var pendingBracket: NativeBracketAudit?
    private var bracketTestLook: CameraStyleSelection?

    func setBracketTestLook(_ look: CameraStyleSelection) {
        guard pendingPhoto == nil, pendingBracket == nil else { return }
        bracketTestLook = look
        NativeLabLog.write(["stage": "native_bracket_test_look", "cast": look.cast,
                            "tone": look.tone, "color": look.color])
    }

    func selectLivePhoto(_ enabled: Bool) -> Bool {
        guard pendingPhoto == nil, pendingBracket == nil else { return requestedLivePhoto == true }
        guard enabled else {
            requestedLivePhoto = false
            captureStatus?("实况照片已关闭")
            return false
        }
        guard let native, let session = PaletteStyleDiagnostics.preview(for: native)?.session,
              let output = session.outputs.compactMap({ $0 as? AVCapturePhotoOutput }).first,
              output.isLivePhotoCaptureSupported else {
            captureStatus?("当前相机模式不支持实况照片")
            return false
        }
        let hasAudio = session.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }
        if hasAudio, output.isLivePhotoCaptureEnabled, !output.isLivePhotoCaptureSuspended {
            requestedLivePhoto = true
            return true
        }
        session.beginConfiguration()
        if !hasAudio,
           AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let microphone = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(input) {
            session.addInput(input)
        }
        if !output.isLivePhotoCaptureEnabled { output.isLivePhotoCaptureEnabled = true }
        if output.isLivePhotoCaptureSuspended { output.isLivePhotoCaptureSuspended = false }
        session.commitConfiguration()
        requestedLivePhoto = output.isLivePhotoCaptureEnabled && !output.isLivePhotoCaptureSuspended
        captureStatus?(requestedLivePhoto == true ? "实况照片已开启" : "当前相机模式不支持实况照片")
        NativeLabLog.write(["stage":"native_live_mode","enabled":requestedLivePhoto == true,
                            "audioInput":session.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }])
        return requestedLivePhoto == true
    }

    func focusCloseOnMainCamera() {
        guard pendingPhoto == nil, pendingBracket == nil, let native, let preview = PaletteStyleDiagnostics.preview(for: native),
              let device = preview.session?.inputs.compactMap({ ($0 as? AVCaptureDeviceInput)?.device })
                .first(where: { $0.hasMediaType(.video) && $0.position == .back }),
              let main = ([device] + device.constituentDevices).first(where: {
                  $0.deviceType == .builtInWideAngleCamera && $0.isFocusModeSupported(.continuousAutoFocus)
              }) else {
            captureStatus?("请切换到可对焦的后置主摄")
            return
        }
        guard device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) else {
            captureStatus?("当前后摄配置无法连续对焦")
            return
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.deviceType == .builtInDualWideCamera,
               let threshold = device.virtualDeviceSwitchOverVideoZoomFactors.first {
                let firstWide = CGFloat(threshold.doubleValue)
                device.videoZoomFactor = min(device.maxAvailableVideoZoomFactor,
                                             max(device.minAvailableVideoZoomFactor, firstWide))
            }
            let point = preview.captureDevicePointConverted(fromLayerPoint: CGPoint(x: preview.bounds.midX, y: preview.bounds.midY))
            device.focusPointOfInterest = point
            device.focusMode = .continuousAutoFocus
            captureStatus?(main.minimumFocusDistance > 0 ? "主摄近摄 · 最近约 \(main.minimumFocusDistance) 毫米" : "主摄近摄 · 已请求连续对焦")
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [weak device] in
                guard let device else { return }
                NativeLabLog.write(["stage":"native_close_focus","camera":(device.activePrimaryConstituent ?? device).deviceType.rawValue,
                                    "minimumFocusDistanceMM":main.minimumFocusDistance,
                                    "zoomFactor":device.videoZoomFactor,"continuousFocus":device.focusMode == .continuousAutoFocus,
                                    "adjustingFocus":device.isAdjustingFocus])
            }
        } catch { captureStatus?(error.localizedDescription) }
    }

    private func connectBottomShutter(_ native: UIViewController) {
        guard !bottomShutterConnected else { return }
        bottomShutterConnected = PaletteStyleDiagnostics.setStillShutterHandler({ [weak self] in
            guard let self, let native = self.native else { return false }
            if self.switching || self.finishingStill { return true }
            if self.pendingCameraTest { return false }
            if self.systemMode == .panorama || self.systemNight {
                if self.systemMode == .night { self.systemLook = self.selectedLook(native) ?? .init() }
                self.inspectSpecial()
                return false
            }
            guard let look = self.captureSelection(native) else {
                self.captureStatus?("摄影风格尚未就绪")
                return true
            }
            self.captureStyledPhoto(look, source: "bottom") { [weak self] message in self?.captureStatus?(message) }
            return true
        }, in: native)
        if bottomShutterConnected { NativeLabLog.write(["stage":"native_bottom_shutter_connected"]) }
    }

    private func selectedLook(_ controller: UIViewController) -> CameraStyleSelection? {
        if let bracketTestLook { return bracketTestLook }
        guard let values = PaletteStyleDiagnostics.selectedLook(in: controller),
              let cast = values["name"] as? String, let tone = values["toneBias"] as? Double,
              let color = values["colorBias"] as? Double, let intensity = values["castIntensity"] as? Double else { return nil }
        return CameraStyleSelection(cast: cast, tone: tone, color: color, intensity: intensity)
    }

    private func captureSelection(_ controller: UIViewController) -> CameraStyleSelection? {
        guard let selection = selectedLook(controller) else { return nil }
        if bracketTestLook != nil, !selection.isNeutral, styledViewfinder.presentedSelection != selection { return nil }
        if !selection.isNeutral, let shown = styledViewfinder.presentedSelection, shown != selection { return nil }
        return selection
    }

    func takeStylePhoto(status: @escaping (String) -> Void) {
        if systemMode != .photo { triggerSpecial(); return }
        guard let native, let look = captureSelection(native) else {
            status("摄影风格尚未就绪")
            return
        }
        captureStyledPhoto(look, source: "styleButton", status: status)
    }

    private struct A16Sample: Sendable {
        let directory: URL
        let mode: String
        let live: Bool
        let saveStyled: Bool
        let tryCaptureGainMap: Bool?
        let tryCalibratedLightMap: Bool
        let compareGainMaps: Bool
        var useBuild71: Bool { mode == "build71" }
        var nativeOnly: Bool { mode == "standalone-native" }
        func store(_ data: Data, movie: URL?, as variant: String) throws {
            let photoURL = directory.appending(path: variant + ".image")
            try data.write(to: photoURL, options: .atomic)
            if let movie {
                let movieURL = directory.appending(path: variant + ".mov")
                try FileManager.default.copyItem(at: movie, to: movieURL)
            }
            var audit = CaptureEvidence.inspect(data)
            audit["stage"] = "a16_sample"
            audit["sample"] = directory.lastPathComponent
            audit["variant"] = variant
            audit["mode"] = mode
            audit["photoSHA256"] = SystemPhotos.hash(data)
            if let movie { audit.merge(try SystemPhotos.fingerprint(movie), uniquingKeysWith: { _, new in new }) }
            if #available(iOS 18, *) {
                audit["hdrHeadroom"] = CIImage(data: data, options: [.expandToHDR: true])?.contentHeadroom ?? 0
            }
            NativeLabLog.write(audit)
        }
    }

    func compareA16Capture(id: UUID, mode: String, look: CameraStyleSelection, live: Bool, saveStyled: Bool,
                           tryCaptureGainMap: Bool?, tryCalibratedLightMap: Bool, compareGainMaps: Bool) {
        guard pendingPhoto == nil, pendingBracket == nil else { return }
        do {
            if compareGainMaps {
                let bundle = Bundle.main.bundleIdentifier ?? ""
                guard bundle == "local.palettecamera.a16lab" || bundle.hasPrefix("local.palettecamera.a16lab."),
                      mode == "native-first", !live, !saveStyled, !look.isNeutral, tryCaptureGainMap == nil else {
                    throw StyleBatchError.invalidOutput
                }
            }
            let folder = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: false)
                .appending(path: "NativeCameraLab/A16Samples", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let directory = folder.appending(path: id.uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let sample = A16Sample(directory: directory, mode: mode, live: live, saveStyled: saveStyled,
                                   tryCaptureGainMap: mode == "native-first" ? tryCaptureGainMap : false,
                                   tryCalibratedLightMap: mode == "native-first" && tryCalibratedLightMap,
                                   compareGainMaps: compareGainMaps)
            NativeLabLog.write(["stage":"a16_requested","sample":id.uuidString, "mode":mode,
                                "live":live, "cast":look.cast, "tone":look.tone, "color":look.color])
            captureStyledPhoto(look, source: "bottom", sample: sample) { [weak self] message in
                self?.captureStatus?(message)
            }
        } catch {
            NativeLabLog.write(["stage":"a16_failed","sample":id.uuidString,"reason":error.localizedDescription])
        }
    }

    private func captureStyledPhoto(_ look: CameraStyleSelection, source: String, allowsHDRBracket: Bool = true,
                                    sample: A16Sample? = nil,
                                    status: @escaping (String) -> Void) {
        guard pendingPhoto == nil, pendingBracket == nil else { return }
        guard let native, let preview = PaletteStyleDiagnostics.preview(for: native),
              let session = preview.session, session.isRunning,
              let output = session.outputs.compactMap({ $0 as? AVCapturePhotoOutput }).first,
              let connection = output.connection(with: .video), connection.isActive else {
            status("当前模式未提供照片输出")
            NativeLabLog.write(["stage":"native_style_shutter_unavailable","source":source,
                                "sample":sample?.directory.lastPathComponent ?? ""])
            return
        }
        let device = session.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device }
            .first(where: { $0.hasMediaType(.video) })
        let physical = device?.activePrimaryConstituent ?? device
        let mainCamera = physical?.deviceType == .builtInWideAngleCamera && physical?.position == .back
        let resolvedFlash = PaletteStyleDiagnostics.resolvedCaptureFlashMode(in: native)
        let lowLight = systemMode == .night && !systemNight && sample == nil
        let requestedFlash: AVCaptureDevice.FlashMode = lowLight ? .off : (AVCaptureDevice.FlashMode(rawValue: resolvedFlash) ?? .off)
        let flash: AVCaptureDevice.FlashMode = CameraService.supportsFlash(output.supportedFlashModes, requestedFlash) ? requestedFlash : .off
        let flashScene = output.isFlashScene
        let sceneMonitoringOff = output.photoSettingsForSceneMonitoring?.flashMode == .off
        let needsFlash = flash == .on || (flash == .auto && (flashScene || sceneMonitoringOff))
        let liveMode = PaletteStyleDiagnostics.resolvedLivePhotoMode(in: native)
        let wantsLive = !lowLight && (sample?.live ?? requestedLivePhoto ?? (liveMode > 0))
        let live = wantsLive && output.isLivePhotoCaptureEnabled && !output.isLivePhotoCaptureSuspended
        let bundle = Bundle.main.bundleIdentifier ?? ""
        let lab = bundle == "local.palettecamera.a16lab" || bundle.hasPrefix("local.palettecamera.a16lab.")
        let nativeFirst = lowLight || (sample.map { !$0.useBuild71 } ?? lab)
        let prefersCaptureGainMap = lab && (sample?.tryCaptureGainMap ?? true) && !look.isNeutral
        let auditCapture = sample != nil || ProcessInfo.processInfo.arguments.contains("--native-camera-lab")
        if lowLight, let device {
            NativeLabLog.write(["stage":"system_lowlight_meter","seconds":device.exposureDuration.seconds,
                                "limit":device.activeMaxExposureDuration.seconds,"iso":device.iso,
                                "device":device.deviceType.rawValue,"adjusting":device.isAdjustingExposure])
        }
        if !lowLight, (sample?.live ?? requestedLivePhoto) == true && !live {
            status("当前实况拍摄暂不可用")
            if let sample { NativeLabLog.write(["stage":"a16_failed","sample":sample.directory.lastPathComponent,
                                               "reason":"live capture unavailable"]) }
            return
        }
        if let previewConnection = preview.connection {
            let rotation = previewConnection.videoRotationAngle
            if connection.videoRotationAngle != rotation, connection.isVideoRotationAngleSupported(rotation) {
                connection.videoRotationAngle = rotation
            }
            if connection.isVideoMirroringSupported, connection.isVideoMirrored != previewConnection.isVideoMirrored {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = previewConnection.isVideoMirrored
            }
        }
        let portrait = PaletteStyleDiagnostics.portraitEffectSelected(in: native)
        if #available(iOS 18, *), allowsHDRBracket, !nativeFirst, source == "bottom", mainCamera, !portrait, !live, !needsFlash, device?.isTorchActive != true,
           output.maxBracketedCapturePhotoCount >= 3, output.availablePhotoCodecTypes.contains(.jpeg) {
            captureHDRBracket(with: output, look: look, sample: sample, status: status)
            return
        }
        let root = live ? URL.temporaryDirectory.appending(path: "PaletteNativeCapture-\(UUID())", directoryHint: .isDirectory) : nil
        if let root {
            do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
            catch { status(error.localizedDescription); return }
        }
        let job = NativeStylePhoto { [weak self] data, skin, movie, error in
            Task { @MainActor in
                defer {
                    self?.pendingPhoto = nil
                    if let root { try? FileManager.default.removeItem(at: root) }
                }
                do {
                    if let error { throw error }
                    guard let data else { throw StyleRenderError.renderFailed }
                    guard !live || movie != nil else { throw StyleBatchError.missingPhoto }
                    let editable = try await Task.detached(priority: .userInitiated) {
                        if lowLight, let src = CGImageSourceCreateWithData(data as CFData,nil),
                           let properties = CGImageSourceCopyPropertiesAtIndex(src,CGImageSourceGetPrimaryImageIndex(src),nil) as? [CFString:Any],
                           let exif = properties[kCGImagePropertyExifDictionary] as? [CFString:Any] {
                            NativeLabLog.write(["stage":"system_lowlight_result","seconds":exif[kCGImagePropertyExifExposureTime] ?? 0,
                                                "iso":exif[kCGImagePropertyExifISOSpeedRatings] ?? [],"nativeNightConfirmed":false])
                        }
                        if auditCapture { NativeLabLog.write(CaptureEvidence.inspect(data)) }
                        if let sample, nativeFirst {
                            try sample.store(data, movie: movie?.url, as: "A")
                            if sample.nativeOnly { return (data, movie?.url, false, false) }
                        }
                        let renderer = CameraStyleRendering()
                        let captureStyle = nativeFirst ? CapturedPhotoStyle(name: look.cast, tone: look.tone,
                            color: look.color, intensity: look.intensity) : nil
                        func prepareStill(forLive: Bool, keySkin: LiveSkinProtection? = nil, hasLiveFaces: Bool = false,
                                          useCaptureGainMap: Bool) throws -> StyleBatchOutput {
                            try renderer.editableCameraStill(data, selection: look, mainCamera: mainCamera,
                                skinMatte: skin, live: forLive, liveSkin: keySkin, reuseNativeProcessing: nativeFirst,
                                includeCaptureReversal: lab && nativeFirst,
                                tryCaptureGainMap: useCaptureGainMap, requireGainMapStrategy: sample?.compareGainMaps == true,
                                calibrateLightMap: lab && nativeFirst && (sample?.tryCalibratedLightMap ?? true),
                                preservePortraitLightMap: portrait || hasLiveFaces, sample: sample?.directory.lastPathComponent ?? "")
                        }
                        guard let movie, let root else {
                            if let sample, sample.compareGainMaps {
                                let compact = try prepareStill(forLive: false, useCaptureGainMap: true)
                                let full = try prepareStill(forLive: false, useCaptureGainMap: false)
                                guard compact.hdrPreserved, full.hdrPreserved else { throw StyleBatchError.invalidOutput }
                                try sample.store(full.data, movie: nil, as: "D")
                                return (compact.data, nil as URL?, compact.hdrPreserved, true)
                            }
                            let image: StyleBatchOutput
                            do {
                                image = try prepareStill(forLive: false, useCaptureGainMap: prefersCaptureGainMap)
                            } catch where prefersCaptureGainMap {
                                image = try prepareStill(forLive: false, useCaptureGainMap: false)
                            }
                            return (image.data, nil as URL?, image.hdrPreserved, true)
                        }
                        let target = root.appending(path: "styled.mov")
                        let motionSource: URL
                        var keySkin: LiveSkinProtection?
                        var hasLiveFaces = false
                        var skinMasks: [CGImage?] = []
                        var frameCoefficients: [Data]? = lab && nativeFirst && !look.isNeutral ? [] : nil
                        if look.isNeutral {
                            motionSource = movie.url
                        } else {
                            motionSource = root.appending(path: "rendered.mov")
                            let tracker = LiveSkinTracker()
                            var nearestDistance = Double.infinity
                            let references = look.protectsSkin ? await LiveFaceReference.collect(in: movie.url) : []
                            hasLiveFaces = !references.isEmpty
                            var protectedFrames = 0, detectedFrames = 0, trackedFrames = 0
                            var lastStrength: Double?
                            var maxStrengthStep = 0.0
                            var frameIndex = 0
                            let motionStarted = ProcessInfo.processInfo.systemUptime
                            let renderedMovie = try await LinearThumbnailEncoder.renderMainVideo(videoURL: movie.url) {
                                input, output, pts, track in
                                let source = CIImage(cvPixelBuffer: input)
                                let transform = CameraStyleRendering.coreImageDisplayTransform(size: source.extent.size, track: track)
                                let time = pts.seconds
                                var liveSkin: LiveSkinProtection?
                                if look.protectsSkin, time.isFinite {
                                    let displayed = CIImage(cvPixelBuffer: input).transformed(by: transform)
                                    let (observation, followed) = renderer.movieSkin(displayed, time: time, references: references)
                                    liveSkin = tracker.update(observation, at: time)
                                    if followed { trackedFrames += 1 } else if observation != nil { detectedFrames += 1 }
                                    let strength = liveSkin?.strength ?? 0
                                    if strength > 0 { protectedFrames += 1 }
                                    if let lastStrength { maxStrengthStep = max(maxStrengthStep, abs(strength - lastStrength)) }
                                    lastStrength = strength
                                    let distance = abs(time - movie.coverTime.seconds)
                                    if distance < nearestDistance {
                                        nearestDistance = distance
                                        keySkin = liveSkin
                                    }
                                }
                                let storeMask = look.protectsSkin && frameIndex.isMultiple(of: 2)
                                let mask = try renderer.renderMotionFrame(input, into: output, selection: look,
                                    displayTransform: transform, liveSkin: liveSkin, exportSkin: storeMask)
                                if frameCoefficients != nil {
                                    let learned = PaletteNativeInputProbe.learnMovieFrame(original:input, styled:output)
                                    if let data = learned["exportCoefficients"] as? Data {
                                        frameCoefficients?.append(data)
                                    } else {
                                        frameCoefficients = nil
                                        NativeLabLog.write(["stage":"a16_live_reversal_unavailable","frame":frameIndex,
                                                            "reason":learned["reason"] ?? "No video coefficients"])
                                    }
                                }
                                if storeMask { skinMasks.append(mask) }
                                frameIndex += 1
                            }
                            NativeLabLog.write(["stage":"native_live_skin_motion","cast":look.cast,
                                                "opticallyTracked":trackedFrames,"faceDetectionFrames":detectedFrames,"protectedFrames":protectedFrames,
                                                "maxStrengthStep":maxStrengthStep,"coverStrength":keySkin?.strength ?? 0,
                                                "motionSeconds":ProcessInfo.processInfo.systemUptime-motionStarted,
                                                "coverFrameOffsetSeconds":nearestDistance.isFinite ? nearestDistance : -1])
                            try renderedMovie.write(to: motionSource, options: .atomic)
                        }
                        let packagingStarted = ProcessInfo.processInfo.systemUptime
                        try await SystemPhotos.prepareStyledLiveMovie(source: motionSource, target: target,
                            ungradedSource: look.isNeutral ? nil : movie.url, skinMasks: skinMasks,
                            captureStyle:captureStyle, bypassed:look.isNeutral, frameCoefficients:frameCoefficients)
                        if let frameCoefficients {
                            NativeLabLog.write(["stage":"a16_live_reversal_written","sample":sample?.directory.lastPathComponent ?? "",
                                                "frames":frameCoefficients.count,"componentBytes":2304,
                                                "moviePackagingSeconds":ProcessInfo.processInfo.systemUptime-packagingStarted])
                        }
                        let raw = try Data(contentsOf: movie.url, options: .mappedIfSafe)
                        let finalMovie = try Data(contentsOf: target, options: .mappedIfSafe)
                        guard try LivePhotoVideo.preservesLivePairTracks(raw, in: finalMovie) else {
                            throw StyleBatchError.invalidOutput
                        }
                        NativeLabLog.write(["stage":"native_live_tracks_validated","pictureGradesApplied":!look.isNeutral,
                                            "frameCount":try LivePhotoVideo.frameCount(of:finalMovie),"originalTracksPreserved":true])
                        let still = root.appending(path: "styled.heic")
                        let gainMapAttempts = prefersCaptureGainMap ? [true, false] : [false]
                        for useCaptureGainMap in gainMapAttempts {
                            guard let image = try? prepareStill(forLive: true, keySkin: keySkin, hasLiveFaces: hasLiveFaces,
                                useCaptureGainMap: useCaptureGainMap) else { continue }
                            try image.data.write(to: still, options: .atomic)
                            if await SystemPhotos.acceptsLivePair(still: still, movie: target) {
                                if auditCapture, !look.isNeutral, movie.coverTime.isNumeric {
                                    await renderer.auditSavedMotion(source: movie.url, result: target, coverTime: movie.coverTime,
                                                                    selection: look, liveSkin: keySkin)
                                }
                                return (image.data, target, image.hdrPreserved, true)
                            }
                        }
                        guard look.isNeutral else { throw StyleBatchError.invalidOutput }
                        let compatible = try StyleBatchConversion.convert(data, date: nil, livePhoto: true, preservePhotoGraph: true, captureStyle: captureStyle)
                        try compatible.data.write(to: still, options: .atomic)
                        guard await SystemPhotos.acceptsLivePair(still: still, movie: target) else {
                            throw StyleBatchError.invalidOutput
                        }
                        return (compatible.data, target, compatible.hdrPreserved, false)
                    }.value
                    if let sample {
                        if !sample.nativeOnly {
                            try sample.store(editable.0, movie: editable.1, as: sample.useBuild71 ? "B" : "C")
                            NativeLabLog.write(["stage":"a16_complete","sample":sample.directory.lastPathComponent,
                                                "method":live ? "live" : "single","mode":sample.mode])
                        }
                        if !sample.saveStyled || sample.nativeOnly { return }
                    }
                    try await self?.saveNativeCapture(editable.0, pair: editable.1, hdr: editable.2, bakedLook: editable.3,
                                                    look: look, source: source, method: live ? "live" : "single", status: status)
                } catch {
                    status(error.localizedDescription)
                    NativeLabLog.write(["stage":"native_style_shutter_failed","error":error.localizedDescription,
                                        "sample":sample?.directory.lastPathComponent ?? ""])
                }
            }
        }
        let settings = output.availablePhotoCodecTypes.contains(.hevc)
            ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc]) : AVCapturePhotoSettings()
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        let maximumQuality = output.maxPhotoQualityPrioritization
        settings.flashMode = flash
        if lowLight, output.isVirtualDeviceFusionSupported { settings.isAutoVirtualDeviceFusionEnabled = true }
        settings.photoQualityPrioritization = live && maximumQuality == .quality ? .balanced : maximumQuality
        settings.isDepthDataDeliveryEnabled = output.isDepthDataDeliveryEnabled
        settings.embedsDepthDataInPhoto = settings.isDepthDataDeliveryEnabled
        settings.isPortraitEffectsMatteDeliveryEnabled = output.isPortraitEffectsMatteDeliveryEnabled
        settings.embedsPortraitEffectsMatteInPhoto = settings.isPortraitEffectsMatteDeliveryEnabled
        if portrait {
            settings.enabledSemanticSegmentationMatteTypes = output.enabledSemanticSegmentationMatteTypes
        } else if output.enabledSemanticSegmentationMatteTypes.contains(.skin) {
            settings.enabledSemanticSegmentationMatteTypes = [.skin]
        }
        settings.embedsSemanticSegmentationMattesInPhoto = !settings.enabledSemanticSegmentationMatteTypes.isEmpty
        if let root {
            settings.livePhotoMovieFileURL = root.appending(path: "capture.mov")
            if !look.isNeutral, output.availableLivePhotoVideoCodecTypes.contains(.hevc) {
                settings.livePhotoVideoCodecType = .hevc
            }
        }
        NativeLabLog.write(["stage":"native_capture_quality_settings","lowLight":lowLight,
                            "boostActive":device?.isLowLightBoostEnabled ?? false,
                            "autoFusion":settings.isAutoVirtualDeviceFusionEnabled,"liveMode":liveMode,"liveRequested":live,
                            "nativeFirst":nativeFirst,"source":source,
                            "resolvedFlashMode":resolvedFlash,"requestedFlashMode":settings.flashMode.rawValue,
                            "flashScene":flashScene,"portraitEffectSelected":portrait,
                            "depthRequested":settings.isDepthDataDeliveryEnabled,
                            "portraitMatteRequested":settings.isPortraitEffectsMatteDeliveryEnabled,
                            "deviceType":device?.deviceType.rawValue ?? "",
                            "primaryCamera":physical?.deviceType.rawValue ?? "",
                            "maxPhotoQuality":output.maxPhotoQualityPrioritization.rawValue,
                            "requestedQuality":settings.photoQualityPrioritization.rawValue,
                            "sample":sample?.directory.lastPathComponent ?? "",
                            "skinAvailable":output.availableSemanticSegmentationMatteTypes.contains(.skin),
                            "skinRequested":settings.enabledSemanticSegmentationMatteTypes.contains(.skin)])
        if lowLight, directNight, let device, device.position == .back {
            var info = PaletteStyleDiagnostics.nightOutput(output,device:device,enable:false)
            info["stage"] = "system_lowlight_submission"
            if info["ready"] as? Bool == true {
                // A separate request leaves our regular settings untouched on synchronous rejection.
                let night = AVCapturePhotoSettings(from:settings)
                job.nightRequest = true
                pendingPhoto = job
                if PaletteStyleDiagnostics.submitNight(night,output:output,delegate:job) {
                    info["accepted"] = true
                    info["captureID"] = night.uniqueID
                    NativeLabLog.write(info)
                    status("正在拍摄 · 请保持稳定")
                    return
                }
                job.nightRequest = false
                info["accepted"] = false
            }
            NativeLabLog.write(info)
        }
        pendingPhoto = job
        status("正在拍摄")
        output.capturePhoto(with: settings, delegate: job)
    }

    private func saveNativeCapture(_ data: Data, pair: URL? = nil, hdr: Bool, bakedLook: Bool,
                                   look: CameraStyleSelection, source: String, method: String,
                                   status: (String) -> Void) async throws {
        let filename = "PaletteStyleCapture-\(UUID()).heic"
        let identifier = try await SystemPhotos.savePhoto(data, filename: filename, pairedVideo: pair)
        if let thumbnail = CaptureModel.makeThumbnail(data) { captureThumbnail?(thumbnail, identifier) }
        if source == "system-panorama" {
            let receipt = await SweepLibrary.file(identifier)
            status(receipt["smartAlbum"] as? Bool == true ? "已存入系统全景" :
                    (receipt["filed"] as? Bool == true ? "已存入 Palette · 全景" : "已保存全景，请在照片中查看"))
        } else {
            status(pair != nil ? (bakedLook ? "已保存可调色 Live Photo" : "已保存可调色 Live Photo · 可在照片中选风格")
                           : (method == "exposure-bracket" ? "已保存可调色 HDR 照片" : "已保存可调色照片"))
        }
        NativeLabLog.write(["stage":"native_style_shutter_saved","source":source,"cast":look.cast,
                            "tone":look.tone,"color":look.color,"intensity":look.intensity,
                            "live":pair != nil,"hdrPreserved":hdr,"captureLookBakedIntoStill":bakedLook,
                            "captureMethod":method,"assetToken":SystemPhotos.token(identifier),"filename":filename,"assetsWritten":1])
    }

    private func captureHDRBracket(with output: AVCapturePhotoOutput, look: CameraStyleSelection,
                                   sample: A16Sample? = nil,
                                   status: @escaping (String) -> Void) {
        let job = NativeBracketAudit { [weak self] frames, failure in
            Task { @MainActor in
                guard let self else { return }
                let editable: Data
                do {
                    let captured = try await Task.detached(priority: .userInitiated) {
                        guard failure == nil, let center = frames.first(where: { $0.bias == 0 }) else {
                            throw NativeHDRFusion.Failure.incomplete
                        }
                        let fusion = try NativeHDRFusion.render(frames)
                        let fused = try CameraStyleRendering().still(center.data, selection: look, nativeCapture: true,
                                                                    mainCamera: true, fusion: fusion)
                        let styled = try StyleBatchConversion.convert(fused, date: nil, preservePhotoGraph: true)
                        guard styled.hdrPreserved else { throw NativeHDRFusion.Failure.gainMapEncoding }
                        NativeLabLog.write(["stage": "native_hdr_bracket_fusion", "cast": look.cast,
                            "frames": frames.map(\.summary), "result": "fused", "headroom": fusion.headroom,
                            "shortScale": fusion.shortScale, "longScale": fusion.longScale,
                            "shortInlierRatio": fusion.shortInlierRatio, "longInlierRatio": fusion.longInlierRatio,
                            "shortContribution": fusion.shortContribution, "longContribution": fusion.longContribution,
                            "rejectedLongChromaFraction": fusion.rejectedLongChromaFraction,
                            "mergedHighlight": fusion.mergedHighlight, "highlightRendition": fusion.highlightRendition])
                        return styled.data
                    }.value
                    editable = captured
                } catch {
                    self.pendingBracket = nil
                    NativeLabLog.write(["stage": "native_hdr_bracket_fusion", "cast": look.cast,
                        "frames": frames.map(\.summary), "result": "single-capture-fallback", "reason": failure ?? error.localizedDescription])
                    self.captureStyledPhoto(look, source: "bottom", allowsHDRBracket: false, sample: sample, status: status)
                    return
                }
                defer { self.pendingBracket = nil }
                do {
                    if let sample {
                        try sample.store(editable, movie: nil, as: "B")
                        NativeLabLog.write(["stage":"a16_complete","sample":sample.directory.lastPathComponent,
                                            "method":"exposure-bracket","mode":sample.mode])
                        if !sample.saveStyled { return }
                    }
                    try await self.saveNativeCapture(editable, hdr: true, bakedLook: true, look: look,
                                                     source: "bottom", method: "exposure-bracket", status: status)
                } catch {
                    status(error.localizedDescription)
                    NativeLabLog.write(["stage": "native_style_shutter_failed", "error": error.localizedDescription])
                }
            }
        }
        pendingBracket = job
        status("正在拍摄 HDR 三档曝光")
        output.capturePhoto(with: NativeBracketAudit.settings(biases: [-1, 0, 1]), delegate: job)
    }

    func auditExposureBracket() {
        guard pendingPhoto == nil, pendingBracket == nil,
              let native, let session = PaletteStyleDiagnostics.preview(for: native)?.session, session.isRunning,
              let output = session.outputs.compactMap({ $0 as? AVCapturePhotoOutput }).first,
              output.connection(with: .video)?.isActive == true else {
            NativeLabLog.write(["stage": "native_bracket_audit", "result": "photo output unavailable"])
            return
        }
        let limit = output.maxBracketedCapturePhotoCount
        let count = min(limit, 3)
        let capabilities: [String: Any] = ["maxBracketCount": limit,
            "availableRawFormats": output.availableRawPhotoPixelFormatTypes.count,
            "liveEnabled": output.isLivePhotoCaptureEnabled]
        guard count >= 2, output.availablePhotoCodecTypes.contains(.jpeg) else {
            NativeLabLog.write(capabilities.merging(["stage": "native_bracket_audit", "result": "bracket unavailable"], uniquingKeysWith: { _, new in new }))
            return
        }
        let biases: [Float] = count == 3 ? [-1, 0, 1] : [-1, 1]
        let job = NativeBracketAudit { [weak self] readings, failure in
            NativeLabLog.write(capabilities.merging(["stage": "native_bracket_audit", "requestedEV": biases,
                "frames": readings.map(\.summary), "result": failure ?? "completed"], uniquingKeysWith: { _, new in new }))
            Task { @MainActor in self?.pendingBracket = nil }
        }
        pendingBracket = job
        output.capturePhoto(with: NativeBracketAudit.settings(biases: biases), delegate: job)
    }

    func snapshot(stage: String) {
        var event = PaletteNativeBridge.diagnose(controller: native ?? self)
        event["stage"] = stage
        event["hostFrame"] = NSCoder.string(for: view.frame)
        NativeLabLog.write(event)
    }

    func setAutomaticSession(_ enabled: Bool) {
        guard let native else { return }
        NativeLabLog.write(PaletteNativeBridge.setAutomaticSession(enabled, controller: native))
        snapshot(stage: "after_automatic_session_request")
    }

    private var stylePickerRequested = false

    func showStylePicker() {
        stylePickerRequested = true
        openRequestedStylePicker()
    }

    private func openRequestedStylePicker() {
        guard stylePickerRequested, let native, PaletteStyleDiagnostics.stylePickerReady(for: native),
              PaletteStyleDiagnostics.preview(for: native)?.session?.isRunning == true else { return }
        stylePickerRequested = false
        NativeLabLog.write(PaletteNativeBridge.requestStylePicker(controller: native))
        snapshot(stage: "after_style_picker_request")
    }

    func inspectStyles(onlyChanges: Bool = false) {
        guard let native else { return }
        let report = PaletteStyleDiagnostics.inspect(controller: native)
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        if !onlyChanges || data != lastStyleData { NativeLabLog.write(report); lastStyleData = data }
    }

    func syncStyles() {
        guard let native else { return }
        inspectStyles()
        NativeLabLog.write(PaletteStyleDiagnostics.refresh(controller: native))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.inspectStyles() }
    }

    func traceStyles(_ enabled: Bool) {
        styleTimer?.invalidate();styleTimer=nil
        if enabled, let native {
            PaletteStyleDiagnostics.startTracing(controller: native)
            styleTimer = Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] _ in
                guard UIApplication.shared.applicationState == .active else{return}
                self?.inspectStyles(onlyChanges:true)
            }
        } else { PaletteStyleDiagnostics.stopTracing() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        restoreLowLight()
        previewTimer?.invalidate()
        previewTimer = nil
        if let native, systemMode == .panorama || systemNight {
            _ = PaletteStyleDiagnostics.setSpecialDelegate(nil,in:native)
        }
        if let native, bottomShutterConnected {
            _ = PaletteStyleDiagnostics.setStillShutterHandler(nil, in: native)
            bottomShutterConnected = false
        }
        styledViewfinder.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        styleTimer?.invalidate()
        styleTimer = nil
        PaletteStyleDiagnostics.stopTracing()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    @objc private func exitGesture(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began { close?() }
    }

    @objc private func accessibleExit() -> Bool { close?(); return true }
}

// Mirrors the native picker's selection onto frames from its own capture session.
private final class NativeStyleViewfinder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private struct SkinGeometry: Equatable {
        let angle: CGFloat
        let mirrored: Bool
        let device: String?
    }

    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "Palette.native.viewfinder", qos: .userInitiated)
    private let skinQueue = DispatchQueue(label: "Palette.native.viewfinder.skin", qos: .userInitiated)
    private let lock = NSLock()
    private let delivery = DispatchSemaphore(value: 1)
    private let skinDelivery = DispatchSemaphore(value: 1)
    private let renderer = CameraStyleRendering()
    private let skinTracker = LiveSkinTracker()
    private let previewSkinDetector = LiveSkinDetector()
    private let overlay = CALayer()
    private weak var session: AVCaptureSession?
    private var style: CameraStyleSelection?
    private var skinGeometry: SkinGeometry?
    private var skinGeneration = 0
    private var skinResult: (time: Double, protection: LiveSkinProtection?)?
    private var analyzedGeneration = -1
    private var lastSkinAnalysis = 0.0
    private var skinAuditCast: String?
    private var skinAuditGeneration = -1
    private var skinAuditLevel = 0
    private var audited: CameraStyleSelection?
    private var lastAudit = 0.0
    private(set) var presentedSelection: CameraStyleSelection?
    private var lastFrame = 0.0
    private var lastAttempt = 0.0

    func update(_ layer: AVCaptureVideoPreviewLayer, selection: CameraStyleSelection, live: Bool) {
        guard let active = layer.session, active.isRunning, let parent = layer.superlayer else {
            stop()
            return
        }
        if session !== active { stop() }
        guard !selection.isNeutral else {
            if session != nil { stop() }
            return
        }
        if session == nil {
            let now = CACurrentMediaTime()
            guard now - lastAttempt > 2 else { return }
            lastAttempt = now
            guard active.canAddOutput(output) else { return }
            output.alwaysDiscardsLateVideoFrames = true
            active.addOutput(output)
            if let format = output.availableVideoPixelFormatTypes.first(where: {
                $0 == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || $0 == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            }) { output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format] }
            output.setSampleBufferDelegate(self, queue: queue)
            session = active
            NativeLabLog.write(["stage":"native_viewfinder_attached"])
        }
        if let source = layer.connection, let target = output.connection(with: .video) {
            let angle = source.videoRotationAngle
            if target.videoRotationAngle != angle, target.isVideoRotationAngleSupported(angle) {
                target.videoRotationAngle = angle
            }
            if target.isVideoMirroringSupported, target.isVideoMirrored != source.isVideoMirrored {
                target.automaticallyAdjustsVideoMirroring = false
                target.isVideoMirrored = source.isVideoMirrored
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if overlay.superlayer !== parent { parent.insertSublayer(overlay, above: layer) }
        overlay.bounds = layer.bounds
        overlay.position = layer.position
        overlay.anchorPoint = layer.anchorPoint
        overlay.transform = layer.transform
        overlay.masksToBounds = true
        overlay.contentsGravity = layer.videoGravity == .resizeAspect ? .resizeAspect : .resizeAspectFill
        CATransaction.commit()
        var geometry: SkinGeometry?
        if live, selection.protectsSkin, let connection = output.connection(with: .video) {
            let device = active.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device }
                .first(where: { $0.hasMediaType(.video) })
            geometry = SkinGeometry(angle: connection.videoRotationAngle, mirrored: connection.isVideoMirrored,
                                    device: (device?.activePrimaryConstituent ?? device)?.uniqueID)
        }
        lock.withLock {
            style = selection
            if skinGeometry != geometry {
                skinGeometry = geometry
                skinGeneration += 1
                skinResult = nil
            }
        }
    }

    func stop() {
        lock.withLock {
            style = nil
            skinGeometry = nil
            skinGeneration += 1
            skinResult = nil
        }
        overlay.removeFromSuperlayer()
        overlay.contents = nil
        presentedSelection = nil
        if let session, session.outputs.contains(output) { session.removeOutput(output) }
        session = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        let (selection, skinEnabled, generation, result) = lock.withLock { (style, skinGeometry != nil, skinGeneration, skinResult) }
        guard now - lastFrame > 0.03, let selection,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              delivery.wait(timeout: .now()) == .success else { return }
        lastFrame = now
        if skinEnabled, now - lastSkinAnalysis >= 0.12 { scheduleSkinAnalysis(buffer, time: now, generation: generation) }
        let skin = result.flatMap { sample in
            let fade = max(0, 1 - max(0, now - sample.time - 0.20) / 0.20)
            return sample.protection?.withStrength((sample.protection?.strength ?? 0) * fade)
        }
        let strength = skin?.strength ?? 0
        let level = strength >= 0.95 ? 2 : (strength > 0 ? 1 : 0)
        let auditSkin = skinEnabled && (level != skinAuditLevel || generation != skinAuditGeneration || selection.cast != skinAuditCast)
        do {
            let audit = audited?.cast != selection.cast || (audited != selection && now - lastAudit >= 0.6)
            let image = try renderer.preview(buffer, selection: selection, audit: audit, liveSkin: skin)
            if auditSkin {
                skinAuditCast = selection.cast
                skinAuditGeneration = generation
                skinAuditLevel = level
            }
            if audit {
                audited = selection
                lastAudit = now
            }
            DispatchQueue.main.async { [weak self, delivery] in
                defer { delivery.signal() }
                guard let self, self.lock.withLock({ self.style == selection && self.skinGeneration == generation }),
                      self.overlay.superlayer != nil else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.overlay.contents = image
                CATransaction.commit()
                self.presentedSelection = selection
                if auditSkin {
                    NativeLabLog.write(["stage":"native_live_skin_preview","cast":selection.cast,
                                        "strength":strength,"displayed":true])
                }
                if audit {
                    NativeLabLog.write(["stage":"native_viewfinder_presented","cast":selection.cast,
                                        "tone":selection.tone,"color":selection.color,"intensity":selection.intensity])
                }
            }
        } catch {
            delivery.signal()
            if audited != selection {
                NativeLabLog.write(["stage":"native_viewfinder_render_failed","cast":selection.cast])
                audited = selection
            }
        }
    }

    private func scheduleSkinAnalysis(_ buffer: CVPixelBuffer, time: Double, generation: Int) {
        guard skinDelivery.wait(timeout: .now()) == .success else { return }
        guard let image = renderer.skinAnalysisImage(CIImage(cvPixelBuffer: buffer)) else {
            skinDelivery.signal()
            return
        }
        lastSkinAnalysis = time
        skinQueue.async { [weak self, skinDelivery] in
            defer { skinDelivery.signal() }
            guard let self, self.lock.withLock({ self.skinGeneration == generation }) else { return }
            if self.analyzedGeneration != generation {
                self.skinTracker.reset()
                self.previewSkinDetector.reset()
                self.analyzedGeneration = generation
            }
            let observation = self.previewSkinDetector.observeStream(image, at: time)
            let protection = self.skinTracker.update(observation, at: time)
            self.lock.withLock {
                if self.skinGeneration == generation { self.skinResult = (time, protection) }
            }
        }
    }
}

private final class NativeStylePhoto: NSObject, AVCapturePhotoCaptureDelegate {
    struct Motion {
        let url: URL
        let coverTime: CMTime
    }
    private let finish: (Data?, CIImage?, Motion?, Error?) -> Void
    var nightRequest = false
    func photoOutput(_ output:AVCapturePhotoOutput, willBeginCaptureFor resolvedSettings:AVCaptureResolvedPhotoSettings) {
        guard nightRequest else {return}
        var info = PaletteStyleDiagnostics.nightHints(resolvedSettings)
        info["stage"] = "system_lowlight_resolved"
        info["captureID"] = resolvedSettings.uniqueID
        let duration = resolvedSettings.photoProcessingTimeRange.duration
        if duration.isNumeric {info["processingDuration"] = duration.seconds}
        NativeLabLog.write(info)
    }
    private var photoData: Data?
    private var skin: CIImage?
    private var movie: Motion?
    private var processingError: Error?

    init(finish: @escaping (Data?, CIImage?, Motion?, Error?) -> Void) { self.finish = finish }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        photoData = photo.fileDataRepresentation()
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        NativeLabLog.write(["stage":"native_flash_result","captureID":photo.resolvedSettings.uniqueID,
                            "flashFired":photo.resolvedSettings.isFlashEnabled,
                            "exifFlash":(exif?[kCGImagePropertyExifFlash as String] as? NSNumber)?.intValue ?? -1])
        if let matte = photo.semanticSegmentationMatte(for: .skin) { skin = CIImage(cvPixelBuffer: matte.mattingImage) }
        if let error { processingError = error }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { processingError = error }
        else { movie = Motion(url: outputFileURL, coverTime: photoDisplayTime) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        finish(photoData, skin, movie, error ?? processingError)
    }
}

private final class NativeBracketAudit: NSObject, AVCapturePhotoCaptureDelegate {
    private let finish: ([NativeExposureFrame], String?) -> Void
    private var frames: [NativeExposureFrame] = []
    private var failure: String?

    init(finish: @escaping ([NativeExposureFrame], String?) -> Void) { self.finish = finish }

    static func settings(biases: [Float]) -> AVCapturePhotoBracketSettings {
        let bracket = biases.map { AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0) }
        let settings = AVCapturePhotoBracketSettings(rawPixelFormatType: 0,
            processedFormat: [AVVideoCodecKey: AVVideoCodecType.jpeg], bracketedSettings: bracket)
        settings.flashMode = .off
        settings.photoQualityPrioritization = .speed
        return settings
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { failure = error.localizedDescription; return }
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue
        let duration = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        let bias = (photo.bracketSettings as? AVCaptureAutoExposureBracketedStillImageSettings)?.exposureTargetBias
        guard let iso, let duration, let bias, iso > 0, duration > 0, let data = photo.fileDataRepresentation() else {
            failure = NativeHDRFusion.Failure.incomplete.localizedDescription
            return
        }
        frames.append(NativeExposureFrame(bias: bias, iso: iso, duration: duration, data: data))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        finish(frames, error?.localizedDescription ?? failure)
    }
}

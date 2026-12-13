import PhotosUI
import Photos
import SwiftUI
import UniformTypeIdentifiers

struct CameraHomeView: View {
    var initialMovie: CaptureMode? = nil
    var returnToStill: (() -> Void)? = nil
    @State private var appliedMovie = false
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = CameraService()
    @StateObject private var model = CaptureModel()
    @StateObject private var systemPhotos = SystemPhotosModel()
    @State private var showSystemPhotos = true
    @State private var pendingSystemAsset:PHAsset?
    @State private var exposure: Double = 0
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFileImporter = false
    @State private var showLibrary = false
    @State private var pendingRecord: CaptureRecord?
    @State private var showExposure = false
    @State private var showControls = false
    @State private var showZoom = false
    @State private var timerSeconds = 0
    @State private var countdown: Int?
    @State private var countdownTask: Task<Void, Never>?
    @State private var movies: [MovieRecord] = []
    @State private var showNativeLab = false
    @State private var showNativeThumbnails = false
    @State private var openNativeStyles = false
    @State private var showFeatureBatch = false
    @State private var showStyleBatch=false
    @StateObject private var styleBatch=SystemPhotosStyleBatch.shared
    @State private var showDeviceStyles = false
    @State private var showCameraStyle = false
    @State private var cameraStyle: CameraStyleSelection?
    @State private var testingNativeStyle = false
    @State private var nativeComparisonTask: Task<Void,Never>?
    @AppStorage("camera.grid") private var showGrid = false

    private var layoutPreview: Bool {
#if targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["PALETTE_LAYOUT_PREVIEW"] == "1"
#else
        false
#endif
    }

    var body: some View {
        cameraInputFlows
        .sheet(isPresented: $showNativeLab, onDismiss: { camera.start() }) {
            NativeCameraLab(automaticOpen: openNativeStyles, requestStyles: openNativeStyles)
        }
        .sheet(isPresented:$showNativeThumbnails,onDismiss:{
            Task {try? await Task.sleep(for:.milliseconds(700));camera.start()}
        }) {NativeThumbnailLab()}
        .onChange(of:showNativeThumbnails) {_,showing in if showing {camera.stop()}}
        .sheet(isPresented: $showFeatureBatch) { CameraFeatureBatchView() }
        .sheet(isPresented:$showStyleBatch,onDismiss:{camera.start()}) {SystemPhotosStyleBatchView(model:styleBatch)}
        .onChange(of:showStyleBatch) {_,showing in if showing {camera.stop()}}
        .onChange(of:styleBatch.running) {_,running in systemPhotos.setBatchRefreshSuspended(running)}
        .onChange(of: showNativeLab) { _, showing in if showing { camera.stop() } }
        .sheet(isPresented: $showLibrary, onDismiss: {
            if let asset=pendingSystemAsset {
                pendingSystemAsset=nil
                Task {await model.openSystemAsset(asset);if model.editor == nil {camera.start()}}
            } else if let record=pendingRecord {
                pendingRecord=nil
                Task {await model.open(record)}
            }
        }) {
            library
        }
        .alert("提示", isPresented: Binding(
            get: { model.message != nil || camera.errorMessage != nil },
            set: { if !$0 { model.message = nil; camera.errorMessage = nil } }
        )) {
            Button("知道了") { model.message = nil; camera.errorMessage = nil }
        } message: {
            Text(model.message ?? camera.errorMessage ?? "")
        }
    }

    private var cameraScreen: some View {
        NavigationStack {
            ZStack {
                viewfinder.ignoresSafeArea()
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.65), location: 0),
                    .init(color: .clear, location: 0.22),
                    .init(color: .clear, location: 0.62),
                    .init(color: .black.opacity(0.8), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                VStack(spacing: 18) {
                    header
                    if camera.livePhotoRecording {
                        Text("LIVE").font(.caption.bold()).foregroundStyle(.yellow)
                    }
                    if camera.isRecording {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(recordingTime(at: context.date))
                                .font(.system(.title2, design: .monospaced).weight(.semibold))
                                .padding(.horizontal, 14).padding(.vertical, 5)
                                .background(.red, in: Capsule())
                        }
                        if !camera.recordsAudio { Text("无声录像").font(.caption).foregroundStyle(.white) }
                    }
                    if camera.focusLocked { Text("自动曝光 / 自动对焦锁定").font(.caption).foregroundStyle(.yellow) }
                    Spacer(minLength: 20)
                    if cameraStyle != nil, showCameraStyle, camera.mode == .photo {
                        CameraStyleControls(selection: Binding(
                            get: { cameraStyle ?? CameraStyleSelection() },
                            set: { cameraStyle = $0 }
                        ), close: { showCameraStyle = false },
                           reset: { cameraStyle = CameraStyleSelection() },
                           disable: { cameraStyle = nil; showCameraStyle = false })
                    }
                    if camera.deviceStyleEnabled, cameraStyle == nil, showDeviceStyles, camera.mode == .photo {
                        DeviceStyleControls(camera:camera,testing:testingNativeStyle,close:{ showDeviceStyles=false })
                    }
                    if showControls { controlsPanel }
                    if camera.mode == .timeLapse {
                        Menu("每 \(camera.timeLapseInterval.formatted()) 秒采一帧 · 30 fps 回放") {
                            ForEach([0.5, 1.0, 2.0, 5.0], id: \.self) { interval in
                                Button("每 \(interval.formatted()) 秒") { camera.setTimeLapseInterval(interval) }
                            }
                        }.font(.caption).tint(.yellow).disabled(camera.isRecording || camera.isPreparingRecording)
                    }
                    if showExposure {
                        exposureControl
                            .padding(12)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                    if showZoom {
                        Slider(value: Binding(get: { camera.zoomFactor }, set: camera.setZoom),
                               in: (camera.currentLens == .front ? 1 : 0.5)...10)
                            .tint(.yellow).accessibilityLabel("连续变焦")
                    }
                    lensPicker
                    modePicker
                    shutterRow
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .background(Color.black)
            .allowsHitTesting(!testingNativeStyle)
            .overlay {
                if testingNativeStyle { VStack(spacing:12) {
                    ProgressView("正在拍摄标准 / 暖色 / 标准原生对照…")
                    Button("取消") {nativeComparisonTask?.cancel()}
                }.padding(22).background(.regularMaterial,in:RoundedRectangle(cornerRadius:16)) }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var cameraLifecycle: some View {
        cameraScreen
        .task {
            camera.onCapture = { [weak camera, weak model] data, pairedVideo, look in
                guard let model else { return }
                let source = "相机 · \(camera?.resolutionSummary ?? "实际尺寸见诊断")"
                Task { await model.ingest(data, source: source, openEditor: false, pairedVideoURL: pairedVideo,
                                          saveToSystemPhotos: true, cameraStyle: look) }
            }
            camera.onMovie = { url in
                refreshMovies()
                Task {
                    do {try await MovieLibrary.saveToPhotos(url);await systemPhotos.refresh(requestAccess:false)}
                    catch {model.message="视频保存到系统照片失败："+error.localizedDescription+" 本地原片已保留。"}
                }
            }
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !layoutPreview {
                if let initialMovie, !appliedMovie {
                    appliedMovie = true
                    camera.setMode(initialMovie)
                }
                camera.start()
            }
            await model.reloadRecords()
            await systemPhotos.refresh(requestAccess:false)
            refreshMovies()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {Task {await systemPhotos.refresh(requestAccess:false)}}
            if phase == .active, model.editor == nil, !showNativeLab, !showNativeThumbnails, !showLibrary, !showStyleBatch,
               ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
               !layoutPreview { camera.start() }
            else { camera.stop() }
        }
        .onChange(of: model.editor?.id) { _, id in
            if id != nil { camera.stop() }
        }
        .onChange(of: exposure) { _, value in camera.setExposure(value) }
        .onChange(of: cameraStyle) { _, selection in camera.setSoftwareStyle(selection) }
        .onChange(of: camera.isRunning) { _, running in UIApplication.shared.isIdleTimerDisabled = running }
        .onChange(of: camera.mode) { _, _ in cancelCountdown() }
        .onChange(of: showLibrary) { _, showing in
            if showing { camera.stop() }
            else if pendingRecord == nil, pendingSystemAsset == nil, model.editor == nil { camera.start() }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { cancelCountdown() } }
        .onDisappear { if initialMovie != nil { camera.stop() }; nativeComparisonTask?.cancel(); cancelCountdown(); UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        model.message = "所选照片没有可导入的静态图像数据。"
                        return
                    }
                    await model.ingest(data, source: "照片选择器 · 当前编码的单张静态照片")
                } catch { model.message = error.localizedDescription }
                pickerItem = nil
            }
        }
    }

    private var cameraInputFlows: some View {
        cameraLifecycle
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.heic, .heif, .jpeg, .png, .tiff],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { Task { await model.importFile(url) } }
            case .failure(let error): model.message = error.localizedDescription
            }
        }
        .sheet(item: $model.editor, onDismiss: { camera.start() }) { document in
            PhotoEditorView(document: document, store: model.store,
                            renderer: model.renderer, transfer: model.transfer)
        }
    }

    private var header: some View {
        HStack {
            if camera.mode == .photo {
                Menu {
                    ForEach(FlashChoice.allCases) { choice in
                        Button(choice.label) { camera.setFlash(choice) }
                    }
                } label: {
                    Image(systemName: camera.flash == .off ? "bolt.slash.fill" : "bolt.fill")
                        .foregroundStyle(camera.flash == .off ? .white : .yellow)
                        .frame(width: 44, height: 44).background(.black.opacity(0.3), in: Circle())
                }
                .disabled(!camera.flashAvailable || camera.isCapturing)
                .accessibilityLabel("闪光灯：\(camera.flash.label)")
            } else {
                Button { camera.setTorch(!camera.torchOn) } label: {
                    Image(systemName: camera.torchOn ? "bolt.fill" : "bolt.slash.fill")
                        .foregroundStyle(camera.torchOn ? .yellow : .white)
                        .frame(width: 44, height: 44).background(.black.opacity(0.3), in: Circle())
                }
                .disabled(!camera.torchAvailable)
                .accessibilityLabel("视频补光灯")
            }
            Spacer()
            if camera.mode == .photo {
                Button { camera.setLivePhoto(!camera.livePhotoEnabled) } label: {
                    Image(systemName: camera.livePhotoEnabled ? "livephoto" : "livephoto.slash")
                        .foregroundStyle(camera.livePhotoEnabled ? .yellow : .white)
                        .frame(width: 44, height: 44).background(.black.opacity(0.3), in: Circle())
                }
                .disabled(!camera.livePhotoAvailable || camera.isCapturing || cameraStyle != nil)
                .accessibilityLabel(camera.livePhotoEnabled ? "Live Photo 已开启" : "Live Photo 已关闭")
            }
            Button {
                if cameraStyle != nil { withAnimation { showCameraStyle.toggle() } }
                else {
                    camera.setDeviceStyle(enabled: false, tone: 0, warmth: 0)
                    showDeviceStyles = false
                    cameraStyle = CameraStyleSelection()
                    showCameraStyle = true
                }
            } label: {
                Image(systemName: "paintpalette")
                    .foregroundStyle(cameraStyle != nil ? .yellow : .white)
                    .frame(width: 36, height: 44)
            }
            .accessibilityLabel("拍前摄影风格调色板")
            .accessibilityValue(cameraStyle != nil ? "已启用" : "未启用")
            .accessibilityHint(camera.livePhotoEnabled ? "关闭实况拍摄后可使用软件风格" : "选择风格并调整色调和颜色")
            .disabled(camera.mode != .photo || camera.livePhotoEnabled || camera.isCapturing || camera.isRecording || camera.isPreparingRecording)
            Button { withAnimation { showControls.toggle() } } label: {
                Image(systemName: showControls ? "chevron.down" : "chevron.up")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 32, height: 32).background(.black.opacity(0.35), in: Circle())
            }
            .accessibilityLabel("拍摄控制")
            Spacer()
            if camera.mode == .video || camera.mode == .slowMotion {
                HStack(spacing: 10) {
                    Menu(camera.videoResolution.label) {
                        ForEach(camera.mode == .slowMotion ? [VideoResolution.hd] : VideoResolution.allCases) { value in
                            Button(value.label) { camera.setVideo(resolution: value, fps: camera.videoFPS) }
                        }
                    }
                    Menu(String(camera.videoFPS)) {
                        ForEach(camera.supportedVideoFPS, id: \.self) { fps in
                            Button(String(fps)) { camera.setVideo(resolution: camera.videoResolution, fps: fps) }
                        }
                    }
                }
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .disabled(camera.isRecording || camera.isPreparingRecording)
            } else {
                Menu {
                    Button { showFileImporter = true } label: { Label("导入原始文件", systemImage: "doc.badge.plus") }
                    Button("批量启用系统相册摄影风格") {showStyleBatch=true}
                    if cameraStyle != nil {
                        Button("关闭新版软件摄影风格") { cameraStyle = nil; showCameraStyle = false }
                    } else if !camera.deviceStyleEnabled {
                        Button("旧版拍前色调与冷暖") {
                            camera.setDeviceStyle(enabled: true, tone: 0, warmth: 0)
                            showDeviceStyles = true
                        }
                    }
                    if camera.deviceStyleEnabled {
                        Button("关闭摄影风格") { camera.setDeviceStyle(enabled:false,tone:0,warmth:0);showDeviceStyles=false }
                        Button("自动验证拍前风格") { runNativeStyleComparison() }
                    }
                    Button("验证原生新风格缩略图（实验）") {showNativeThumbnails=true}
                    Button("读取未压缩原生输入（实验）") { camera.probeUncompressedInputs() }
                    Button("iPhone 16 原生风格实验") { openNativeStyles=true;showNativeLab=true }
                    Button(camera.semanticInputsEnabled ? "关闭风格原生输入采集" : "采集风格原生输入（12MP，支持时嵌入语义图）") {
                        camera.setSemanticInputs(!camera.semanticInputsEnabled)
                    }
                    Button { showFeatureBatch = true } label: { Label("本批功能验证清单", systemImage:"checklist") }
                    Button { openNativeStyles = false; showNativeLab = true } label: { Label("原生拍前风格适配（研究）", systemImage: "camera.aperture") }
                    PhotosPicker(selection: $pickerItem, matching: .all(of: [.images, .not(.livePhotos)]), preferredItemEncoding: .current) {
                        Label("导入照片", systemImage: "photo")
                    }
                    Text("全屏预览会裁切显示，原片保留相机输出比例。")
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                        .background(.black.opacity(0.3), in: Circle())
                }
                .accessibilityLabel("更多")
            }
        }
        .font(.system(size: 18))
        .foregroundStyle(.white)
        .tint(.white)
    }

    private var viewfinder: some View {
        ZStack {
            CameraPreview(session: camera.session, onFocus: camera.focus,
                          onLock: camera.lockFocus, onZoom: camera.setZoom, zoomFactor: camera.zoomFactor,
                          cinematicFocus: camera.mode == .cinematic,
                          deviceStyleEnabled:cameraStyle == nil && camera.deviceStyleEnabled && camera.mode == .photo,
                          deviceStyleTone:camera.deviceStyleTone,deviceStyleWarmth:camera.deviceStyleWarmth,
                          cameraRunning:camera.isRunning,
                          cameraConfiguration:camera.currentLens.rawValue + "-" + String(camera.semanticInputsEnabled),
                          onDeviceStyleReport:camera.receivedDeviceStylePreview,
                          showSoftwareStyle: camera.isRunning && camera.mode == .photo && (cameraStyle.map { !$0.isNeutral } ?? false),
                          setStyledPreviewSink: { sink in camera.onStyledPreview = sink })
            if showGrid {
                CameraGrid().stroke(.white.opacity(0.45), lineWidth: 0.5).allowsHitTesting(false)
            }
            if let countdown { Text(String(countdown)).font(.system(size: 92, weight: .light)).foregroundStyle(.white) }
            if !camera.isRunning {
                VStack(spacing: 10) {
                    Image(systemName: "camera").font(.largeTitle)
                    Text(camera.authorizationGranted ? "正在准备相机" : "允许相机访问后开始拍摄")
                    Text("也可从右上角导入照片").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(layoutPreview ? Color(white: 0.16) : .black.opacity(0.75))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var lensPicker: some View {
        HStack(spacing: 10) {
            ForEach(camera.currentLens == .front ? [.front] : [CameraLens.ultraWide, .wide, .telephoto2x]) { lens in
                Button { camera.setLens(lens) } label: {
                    Text(lens == camera.currentLens ? String(format: "%g×", camera.zoomFactor) : (lens == .front ? "1×" : lens.label))
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 43, height: 43)
                        .background(.black.opacity(0.4), in: Circle())
                }
                .tint(camera.currentLens == lens ? .yellow : .white)
                .onLongPressGesture { withAnimation { showZoom.toggle() } }
            }
        }
        .disabled(camera.isCapturing || model.isBusy || camera.isRecording || camera.isPreparingRecording || countdown != nil)
        .accessibilityHint("2倍为主摄裁切变焦，不是独立长焦镜头")
    }

    private var controlsPanel: some View {
        HStack(spacing: 18) {
            Button { withAnimation { showExposure.toggle() } } label: { Image(systemName: "plusminus.circle") }
                .accessibilityLabel("曝光补偿")
            Menu {
                ForEach([0, 3, 5, 10], id: \.self) { value in
                    Button(value == 0 ? "关闭定时器" : "\(value) 秒") { timerSeconds = value }
                }
            } label: {
                Label(timerSeconds == 0 ? "" : "\(timerSeconds)s", systemImage: "timer")
            }
            .disabled(camera.mode != .photo)
            Menu {
                ForEach(StabilizationChoice.allCases) { value in
                    Button(value.label) { camera.setStabilization(value) }
                }
            } label: { Image(systemName: "hand.raised") }
            .accessibilityLabel(camera.stabilizationSummary)
            .disabled(camera.mode == .photo || camera.mode == .timeLapse || camera.mode == .stabilized || camera.isRecording)
            Button { showFeatureBatch = true } label: { Image(systemName: "checklist") }
                .accessibilityLabel("本批功能验证清单")
                .disabled(camera.isRecording)
            Button { showGrid.toggle() } label: { Image(systemName: "grid") }
                .tint(showGrid ? .yellow : .white).accessibilityLabel("网格")
            Button { if let latest = model.records.first { Task { await model.open(latest) } } } label: {
                Image(systemName: "square.3.layers.3d")
            }
            .disabled(model.records.isEmpty || camera.isRecording)
            .accessibilityLabel("编辑最近照片的风格")
        }
        .font(.title3).foregroundStyle(.white)
        .padding(16).background(.black.opacity(0.65), in: Capsule())
    }

    private var modePicker: some View {
        HStack(spacing: 13) {
            ForEach(CaptureMode.allCases) { mode in
                Button {
                    if mode == .photo, let returnToStill { camera.stop(); returnToStill() }
                    else { camera.setMode(mode) }
                } label: {
                    Text(mode.label).font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(camera.mode == mode ? .yellow : .white)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
            }
        }
        .padding(.vertical, 6)
        .disabled(camera.isRecording || camera.isPreparingRecording || camera.isCapturing || countdown != nil)
    }

    private var exposureControl: some View {
        HStack(spacing: 10) {
            Image(systemName: "plusminus.circle")
            Slider(value: $exposure, in: -2...2, step: 0.1)
                .accessibilityLabel("曝光补偿")
            Text(String(format: "%+.1f EV", camera.exposureBias))
                .font(.caption.monospacedDigit()).frame(width: 65)
        }
        .disabled(camera.isCapturing)
    }

    private var shutterRow: some View {
        HStack {
            Button { showLibrary = true } label: {
                ZStack {
                    if let image = systemPhotos.thumbnail ?? model.thumbnail { Image(uiImage: image).resizable().scaledToFill() }
                    else { Image(systemName: "photo").font(.title2) }
                    if model.isBusy { ProgressView() }
                }
                .frame(width: 48, height: 48).background(.black.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
            .accessibilityLabel("照片与视频")
            .disabled(model.isBusy || camera.isCapturing || camera.isRecording)
            Spacer()
            Button { shutterPressed() } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 3).frame(width: 78, height: 78)
                    if camera.isRecording {
                        RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 32, height: 32)
                    } else {
                        Circle().fill(camera.mode == .photo ? .white : .red).frame(width: 65, height: 65)
                    }
                    if camera.isCapturing || camera.isPreparingRecording { ProgressView().tint(.gray) }
                }
            }
            .disabled(!camera.isRunning || camera.isCapturing || model.isBusy || camera.isPreparingRecording)
            .accessibilityLabel(camera.mode == .photo ? "拍摄照片" : (camera.isRecording ? "停止录像" : "开始录像"))
            Spacer()
            Button { camera.setLens(camera.currentLens == .front ? .wide : .front) } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 23, weight: .medium)).frame(width: 48, height: 48)
                    .background(.black.opacity(0.4), in: Circle())
            }
            .accessibilityLabel("切换前后摄像头")
            .disabled(camera.isCapturing || camera.isRecording || camera.isPreparingRecording || countdown != nil)
        }
        .tint(.white)
        .padding(.bottom, 20)
    }

    private var library: some View {
        NavigationStack {
            VStack(spacing:0) {
                Picker("照片来源",selection:$showSystemPhotos) {
                    Text("系统照片").tag(true)
                    Text("本地恢复副本").tag(false)
                }.pickerStyle(.segmented).padding(.horizontal).padding(.bottom,8)
                if showSystemPhotos {
                    SystemPhotosBrowser(library:systemPhotos) {asset in pendingSystemAsset=asset;showLibrary=false}
                } else {
                List {
                if !movies.isEmpty {
                    Section("视频") {
                        ForEach(movies) { record in
                            NavigationLink { MovieDetailView(record: record) } label: {
                                Label(record.modeLabel + " · " + record.date.formatted(date: .abbreviated, time: .shortened), systemImage: "play.rectangle")
                            }
                        }
                    }
                }
                if model.records.isEmpty {
                    Text("还没有本地原片。拍摄或导入后会出现在这里。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.records) { record in
                    Button {
                        pendingRecord = record
                        showLibrary = false
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                            Text(String(record.id.uuidString.prefix(8)) + " · " + record.originalFilename)
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
                }
            }
            .navigationTitle(showSystemPhotos ? "照片与视频" : "本地恢复副本")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showLibrary = false } } }
            .task { await model.reloadRecords(); refreshMovies() }
        }
    }

    @MainActor private func runNativeStyleComparison() {
        guard !testingNativeStyle,camera.deviceStyleEnabled,!camera.livePhotoEnabled else{return}
        let previous=(camera.deviceStyleTone,camera.deviceStyleWarmth)
        testingNativeStyle=true
        nativeComparisonTask=Task { @MainActor in
            defer {
                testingNativeStyle=false
                camera.setDeviceStyle(enabled:true,tone:previous.0,warmth:previous.1)
            }
            let id=UUID()
            do {
                let directory=URL.documentsDirectory.appendingPathComponent("NativeStyleInputLab",isDirectory:true).appendingPathComponent(id.uuidString,isDirectory:true)
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                var captures:[Data]=[]
                for (index,value) in [(0,(0.0,0.0)),(1,(0.65,0.7)),(2,(0.0,0.0))] {
                    try Task.checkCancellation()
                    camera.setDeviceStyle(enabled:true,tone:value.0,warmth:value.1)
                    try await Task.sleep(for:.milliseconds(1600))
                    guard camera.deviceStyleEnabled else{throw StyleRenderError.renderFailed}
                    let data=try await camera.captureForDeviceStyleValidation()
                    try data.write(to:directory.appendingPathComponent("capture-\(index).heic"),options:.atomic)
                    captures.append(data)
                    try await Task.sleep(for:.milliseconds(500))
                    while model.isBusy {try await Task.sleep(for:.milliseconds(100))}
                }
                let result=try await Task.detached(priority:.userInitiated) {try DeviceStylePixelAudit.summary(captures,runID:id)}.value
                NativeLabLog.write(result)
                try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys,.prettyPrinted]).write(to:directory.appendingPathComponent("report.json"),options:.atomic)
                let changed=result["meanAbsoluteRGBDifference"] as? Double ?? 0
                let control=result["repeatedControlDifference"] as? Double ?? 0
                model.message=String(format:"原生成片对照完成：参数变化差异 %.3f，重复标准差异 %.3f。相机移动或光线变化会影响结果；这仍是旧版原生管线验证。原片已保留。",changed,control)
            } catch {
                NativeLabLog.write(["stage":"device_native_style_comparison_failed","runID":id.uuidString,"error":error.localizedDescription])
                model.message="原生对照未完成："+error.localizedDescription
            }
        }
    }

    private func shutterPressed() {
        if camera.mode.isMovie { camera.toggleRecording(); return }
        if countdown != nil { cancelCountdown(); return }
        guard timerSeconds > 0 else { camera.capture(); return }
        let seconds = timerSeconds
        countdownTask = Task { @MainActor in
            for value in stride(from: seconds, through: 1, by: -1) {
                countdown = value
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            countdown = nil
            camera.capture()
        }
    }

    private func cancelCountdown() { countdownTask?.cancel(); countdownTask = nil; countdown = nil }

    private func recordingTime(at date: Date) -> String {
        let elapsed = max(0, Int(date.timeIntervalSince(camera.recordingStarted ?? date)))
        return String(format: "%02d:%02d:%02d", elapsed / 3600, elapsed / 60 % 60, elapsed % 60)
    }

    private func refreshMovies() {
        Task {
            do { movies = try await Task.detached(priority: .utility) { try MovieLibrary.records() }.value }
            catch { model.message = error.localizedDescription }
        }
    }
}

private struct CameraGrid: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            for fraction in [CGFloat(1) / 3, CGFloat(2) / 3] {
                path.move(to: CGPoint(x: rect.width * fraction, y: 0)); path.addLine(to: CGPoint(x: rect.width * fraction, y: rect.height))
                path.move(to: CGPoint(x: 0, y: rect.height * fraction)); path.addLine(to: CGPoint(x: rect.width, y: rect.height * fraction))
            }
        }
    }
}

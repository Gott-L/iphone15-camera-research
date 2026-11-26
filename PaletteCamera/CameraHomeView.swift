import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct CameraHomeView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = CameraService()
    @StateObject private var model = CaptureModel()
    @State private var exposure: Double = 0
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFileImporter = false
    @State private var showLibrary = false
    @State private var pendingRecord: CaptureRecord?
    @State private var showExposure = false

    private var layoutPreview: Bool {
#if targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["PALETTE_LAYOUT_PREVIEW"] == "1"
#else
        false
#endif
    }

    var body: some View {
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
                    Spacer(minLength: 20)
                    if showExposure {
                        exposureControl
                            .padding(12)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                    lensPicker
                    shutterRow
                    Text("照片").font(.caption.weight(.semibold)).foregroundStyle(.yellow)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .background(Color.black)
            .toolbar(.hidden, for: .navigationBar)
        }
        .task {
            camera.onCapture = { [weak camera, weak model] data in
                guard let model else { return }
                let source = "相机 · \(camera?.resolutionSummary ?? "实际尺寸见诊断")"
                Task { await model.ingest(data, source: source) }
            }
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !layoutPreview {
                camera.start()
            }
            await model.reloadRecords()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, model.editor == nil,
               ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
               !layoutPreview { camera.start() }
            else { camera.stop() }
        }
        .onChange(of: model.editor?.id) { _, id in
            if id != nil { camera.stop() }
        }
        .onChange(of: exposure) { _, value in camera.setExposure(value) }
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
        .sheet(isPresented: $showLibrary, onDismiss: {
            guard let record = pendingRecord else { return }
            pendingRecord = nil
            Task { await model.open(record) }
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

    private var header: some View {
        HStack(spacing: 16) {
            Menu {
                Button { showFileImporter = true } label: {
                    Label("导入原始文件", systemImage: "doc.badge.plus")
                }
                Text("全屏预览会裁切显示；原片保留相机输出比例。")
                Text("拍摄先存入 App，编辑页可另存到系统照片。")
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel("更多选项")
            Spacer()
            VStack(spacing: 3) {
                Text("PALETTE").font(.system(size: 15, weight: .semibold, design: .rounded)).tracking(3)
                Text("全屏取景").font(.caption2).foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            Button { withAnimation { showExposure.toggle() } } label: {
                Image(systemName: "plusminus.circle")
                    .font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel("曝光补偿")
            .tint(showExposure ? .yellow : .white)
            .disabled(model.isBusy)
        }
        .foregroundStyle(.white)
    }

    private var viewfinder: some View {
        ZStack {
            CameraPreview(session: camera.session, onFocus: camera.focus)
            if !camera.isRunning {
                VStack(spacing: 10) {
                    Image(systemName: "camera").font(.largeTitle)
                    Text(camera.authorizationGranted ? "正在准备相机" : "允许相机访问后开始拍摄")
                    Text("也可使用左下角的照片按钮导入").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(layoutPreview ? Color(white: 0.16) : .black.opacity(0.75))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var lensPicker: some View {
        HStack(spacing: 12) {
            ForEach(CameraLens.allCases) { lens in
                Button { camera.setLens(lens) } label: {
                    Text(lens.label)
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 42)
                        .padding(.vertical, 8)
                        .background(camera.currentLens == lens ? Color.accentColor.opacity(0.2) : .white.opacity(0.07),
                                    in: Capsule())
                }
                .tint(camera.currentLens == lens ? .accentColor : .white)
            }
        }
        .disabled(camera.isCapturing || model.isBusy)
        .accessibilityHint("2倍为主摄裁切变焦，不是独立长焦镜头")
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
            PhotosPicker(selection: $pickerItem,
                         matching: .all(of: [.images, .not(.livePhotos)]),
                         preferredItemEncoding: .current) {
                Image(systemName: "photo.on.rectangle")
                    .font(.title2).frame(width: 52, height: 52)
                    .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))
            }
            .accessibilityLabel("导入照片")
            .disabled(model.isBusy || camera.isCapturing)
            Spacer()
            Button { camera.capture() } label: {
                Circle().fill(.white)
                    .frame(width: 66, height: 66)
                    .padding(5)
                    .overlay(Circle().stroke(.white, lineWidth: 2))
                    .overlay { if camera.isCapturing { ProgressView().tint(.black) } }
            }
            .disabled(!camera.isRunning || camera.isCapturing || model.isBusy)
            .accessibilityLabel("拍摄照片")
            Spacer()
            Button { showLibrary = true } label: {
                ZStack {
                    Image(systemName: "square.stack").font(.title2)
                    if model.isBusy { ProgressView().tint(.white) }
                }
                .frame(width: 52, height: 52)
                .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))
            }
            .accessibilityLabel("App 内原片")
            .disabled(model.isBusy)
        }
        .tint(.white)
    }

    private var library: some View {
        NavigationStack {
            List {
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
            .navigationTitle("App 内原片")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showLibrary = false } } }
            .task { await model.reloadRecords() }
        }
    }
}

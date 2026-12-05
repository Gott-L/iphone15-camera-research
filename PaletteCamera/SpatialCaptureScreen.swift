import AVFoundation
import SwiftUI

@available(iOS 18, *)
struct SpatialCaptureScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Binding var command: String?
    @State private var owner: UUID?
    @State private var viewfinder: StereoStillCapture.Viewfinder?
    @State private var guide: [CGPoint] = []
    @State private var showingFrames = false
    @State private var capturing = false
    @State private var status: String?

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Button("返回") { dismiss() }
                    .disabled(capturing)
                Spacer()
                Text("空间照片").font(.headline)
                Spacer()
                Image(systemName: "photo.on.rectangle.angled").hidden()
            }
            .padding(.horizontal)
            Spacer(minLength: 0)
            if let viewfinder, let owner {
                SpatialViewfinderSurface(session: viewfinder.session, onFocus: { point in
                    StereoStillCapture.shared.focus(at: point, viewfinder: owner)
                }, onFrames: { visible in
                    guard self.owner == owner else { return }
                    showingFrames = visible
                    if visible {
                        Task { await refreshGuide(owner, reportReady: true) }
                    } else {
                        status = "取景尚未就绪，可返回后重试"
                        NativeLabLog.write(["stage": "spatial_viewfinder_frames_unavailable", "owner": owner.uuidString])
                    }
                })
                .id(owner)
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .overlay {
                    if showingFrames, guide.count == 4 {
                        let outline = SpatialCompositionGuide(corners: guide)
                        outline.stroke(.black.opacity(0.85), style: StrokeStyle(lineWidth: 3, dash: [6, 5]))
                        outline.stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    }
                }
                .clipped()
                .accessibilityLabel("空间照片实时取景")
            } else if status == nil {
                ProgressView("正在启动双摄")
                    .frame(maxHeight: .infinity)
            }
            Spacer(minLength: 0)
            Text(status ?? (guide.isEmpty ? "轻点主体对焦。首张成片保存后显示构图参考。" : "虚线内是双摄重合区域的构图参考。"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button { takePhoto() } label: {
                ZStack {
                    Circle().strokeBorder(.white, lineWidth: 3).frame(width: 66, height: 66)
                    if capturing { ProgressView().tint(.white) }
                    else { Circle().fill(.white).frame(width: 54, height: 54) }
                }
            }
            .buttonStyle(.plain)
            .disabled(!showingFrames || capturing)
            .opacity(showingFrames ? 1 : 0.4)
            .accessibilityLabel("拍摄空间照片")
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .foregroundStyle(.white)
        .interactiveDismissDisabled(capturing)
        .task(id: scenePhase) {
            if scenePhase == .active { await startViewfinder() }
            else if scenePhase == .background { stopViewfinder() }
        }
        .onDisappear(perform: stopViewfinder)
        .onChange(of: command) { _, command in
            if let command { takePhoto(commandID: command) }
        }
    }

    private func startViewfinder() async {
        guard owner == nil else { return }
        status = nil
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        let allowed = authorization == .notDetermined
            ? await AVCaptureDevice.requestAccess(for: .video) : authorization == .authorized
        guard !Task.isCancelled else { return }
        guard allowed else { status = "请在系统设置中允许相机访问"; return }
        let token = UUID()
        owner = token
        do {
            let ready = try await StereoStillCapture.shared.openViewfinder(token)
            guard owner == token, !Task.isCancelled else {
                StereoStillCapture.shared.closeViewfinder(token)
                if owner == token { owner = nil }
                return
            }
            guide = ready.guide
            viewfinder = ready
        } catch {
            guard owner == token else { return }
            owner = nil
            status = error.localizedDescription
        }
    }

    private func stopViewfinder() {
        if let owner { StereoStillCapture.shared.closeViewfinder(owner) }
        owner = nil
        showingFrames = false
        viewfinder = nil
        guide = []
    }

    private func refreshGuide(_ owner: UUID, reportReady: Bool = false) async {
        let reference = await StereoStillCapture.shared.refreshGuide(owner)
        guard self.owner == owner else { return }
        guide = reference
        if reportReady {
            NativeLabLog.write(["stage": "spatial_viewfinder_frames_visible", "owner": owner.uuidString,
                                "guidePoints": guide.count])
        }
    }

    private func takePhoto(commandID: String = "") {
        guard let owner, showingFrames, !capturing else {
            if !commandID.isEmpty {
                NativeLabLog.write(["stage": "spatial_capture_result", "commandID": commandID, "reason": "viewfinderNotReady"])
            }
            return
        }
        capturing = true
        status = "正在拍摄和校正"
        Task {
            defer { capturing = false }
            do {
                let photo = try await SpatialPhotoLibrary.shared.captureAndSave(viewfinder: owner, commandID: commandID)
                NativeLabLog.write(photo)
                status = "空间照片已保存"
                await refreshGuide(owner)
            } catch {
                NativeLabLog.write(["stage": "spatial_capture_result", "commandID": commandID, "reason": error.localizedDescription])
                status = error.localizedDescription
            }
        }
    }
}

private struct SpatialCompositionGuide: Shape {
    let corners: [CGPoint]

    func path(in rect: CGRect) -> Path {
        // The app's viewfinder is portrait, with the full 4:3 sensor frame rotated 90 degrees.
        let points = corners.map { CGPoint(x: rect.minX + (1 - $0.y) * rect.width, y: rect.minY + $0.x * rect.height) }
        var path = Path()
        path.addLines(points)
        path.closeSubpath()
        return path
    }
}

private struct SpatialViewfinderSurface: UIViewRepresentable {
    let session: AVCaptureSession
    let onFocus: (CGPoint) -> Void
    let onFrames: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(focus: onFocus) }

    func makeUIView(context: Context) -> CameraPreview.PreviewView {
        let view = CameraPreview.PreviewView(frame: .zero)
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        context.coordinator.firstFrame = Task { @MainActor [weak view] in
            for _ in 0..<50 {
                guard let view, !Task.isCancelled else { return }
                if view.window != nil, view.previewLayer.isPreviewing {
                    onFrames(true)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            onFrames(false)
        }
        return view
    }

    func updateUIView(_ view: CameraPreview.PreviewView, context: Context) {
        context.coordinator.focus = onFocus
    }

    static func dismantleUIView(_ view: CameraPreview.PreviewView, coordinator: Coordinator) {
        coordinator.firstFrame?.cancel()
        view.previewLayer.session = nil
    }

    final class Coordinator: NSObject {
        var focus: (CGPoint) -> Void
        var firstFrame: Task<Void, Never>?

        init(focus: @escaping (CGPoint) -> Void) { self.focus = focus }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? CameraPreview.PreviewView, view.previewLayer.isPreviewing else { return }
            let point = gesture.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: point)
            guard (0...1).contains(devicePoint.x), (0...1).contains(devicePoint.y) else { return }
            focus(devicePoint)
            view.showFocus(at: point, locked: false)
        }
    }
}

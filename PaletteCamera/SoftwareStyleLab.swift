import AVFoundation
import Combine
import SwiftUI
import UIKit

final class SoftwareStyleModel: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var engine = "proxy"
    @Published var cast = "WarmAuthentic"
    @Published var tone = 0.0
    @Published var color = 0.0
    @Published var intensity = 1.0
    @Published private(set) var image: UIImage?
    @Published private(set) var isLive = false
    @Published private(set) var report = "尚未运行"
    @Published private(set) var frameSummary = ""
    private let queue = DispatchQueue(label: "PaletteCamera.software-render", qos: .userInitiated)
    private let session = AVCaptureSession()
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?
    private var renderer: PaletteSoftwareRenderer?
    private var options: [String: String] = ["engine": "proxy", "cast": "WarmAuthentic", "tone": "0", "color": "0", "intensity": "1"]
    private var lastFrame = 0.0
    private var delivered = 0
    private var startedAt = 0.0

    private func currentOptions() -> [String: String] {
        ["engine": engine, "cast": cast, "tone": String(tone), "color": String(color), "intensity": String(intensity)]
    }

    func configure(_ command: [String: String]? = nil) {
        if let command {
            if ["proxy", "prior"].contains(command["engine"] ?? "") { engine = command["engine"]! }
            if Self.casts.contains(command["cast"] ?? "") { cast = command["cast"]! }
            if let number = Double(command["tone"] ?? ""), number.isFinite { tone = min(1, max(-1, number)) }
            if let number = Double(command["color"] ?? ""), number.isFinite { color = min(1, max(-1, number)) }
            if let number = Double(command["intensity"] ?? ""), number.isFinite { intensity = min(1, max(0, number)) }
        }
        let settings = currentOptions()
        queue.async {
            if self.options["engine"] != settings["engine"] { self.renderer = nil }
            self.options = settings
        }
    }

    func inspect() {
        queue.async { self.publish(PaletteSoftwareRenderer.inspect()) }
    }

    func probe(_ command: [String: String]? = nil) {
        guard !isLive else { publish(["stage": "software_synthetic_probe", "result": "stop live preview before a synthetic probe"]); return }
        configure(command)
        queue.async {
            let result = PaletteSoftwareRenderer.syntheticProbe(options: self.options)
            self.publish(result)
        }
    }

    func start() {
        configure()
        Task {
            let authorization = AVCaptureDevice.authorizationStatus(for: .video)
            let granted: Bool
            if authorization == .authorized { granted = true }
            else if authorization == .notDetermined { granted = await AVCaptureDevice.requestAccess(for: .video) }
            else { granted = false }
            guard granted else { publish(["stage": "software_camera", "result": "camera permission unavailable"]); return }
            queue.async { self.startOnQueue() }
        }
    }

    private func startOnQueue() {
        guard !session.isRunning else { return }
        if renderer == nil { renderer = PaletteSoftwareRenderer(configuration: options) }
        guard let renderer, renderer.status["ready"] as? Bool == true else {
            publish(["stage": "software_camera", "result": "renderer not ready", "initialization": renderer?.status ?? [:]])
            return
        }
        do {
            if input == nil {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                    publish(["stage": "software_camera", "result": "physical main camera unavailable"]); return
                }
                let captureInput = try AVCaptureDeviceInput(device: device)
                let captureOutput = AVCaptureVideoDataOutput()
                captureOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                captureOutput.alwaysDiscardsLateVideoFrames = true
                captureOutput.setSampleBufferDelegate(self, queue: queue)
                session.beginConfiguration()
                if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
                guard session.canAddInput(captureInput), session.canAddOutput(captureOutput) else {
                    session.commitConfiguration()
                    publish(["stage": "software_camera", "result": "capture graph unavailable"]); return
                }
                session.addInput(captureInput); session.addOutput(captureOutput)
                if let connection = captureOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
                session.commitConfiguration()
                input = captureInput; output = captureOutput
            }
            delivered = 0; startedAt = CACurrentMediaTime(); lastFrame = 0
            session.startRunning()
            DispatchQueue.main.async { self.isLive = self.session.isRunning }
            publish(["stage": "software_camera", "running": session.isRunning, "deviceType": input?.device.deviceType.rawValue ?? "unknown",
                     "virtual": input?.device.isVirtualDevice ?? false, "scope": "physical iPhone 15 main camera; no photos or video saved"])
        } catch { publish(["stage": "software_camera", "error": error.localizedDescription]) }
    }

    func stop() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
            self.renderer = nil
            DispatchQueue.main.async { self.isLive = false }
        }
    }

    func zoom(_ value: Double) {
        queue.async {
            guard let device = self.input?.device else { return }
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = CGFloat(min(2, max(1, value)))
                device.unlockForConfiguration()
            } catch { self.publish(["stage": "software_camera_zoom", "error": error.localizedDescription]) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastFrame >= 0.15, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrame = now
        autoreleasepool {
            if renderer == nil { renderer = PaletteSoftwareRenderer(configuration: options) }
            guard let renderer else { return }
            let result = renderer.render(pixelBuffer: buffer, options: options)
            let record = result["report"] as? [String: Any] ?? [:]
            guard let frame = result["image"] as? UIImage else {
                if delivered == 0 { publish(record); delivered = -1 }
                return
            }
            delivered = max(0, delivered) + 1
            let elapsed = max(0.01, CACurrentMediaTime() - startedAt)
            let summary = String(format: "%.1f 帧/秒 · %.1f 毫秒/帧 · 物理主摄", Double(delivered) / elapsed,
                                 (record["processingSeconds"] as? Double ?? 0) * 1000)
            DispatchQueue.main.async { self.image = frame; self.frameSummary = summary }
            if delivered == 1 || delivered % 30 == 0 { publish(record, showText: delivered == 1) }
        }
    }

    private func publish(_ record: [String: Any], showText: Bool = true) {
        NativeLabLog.write(record)
        guard showText, let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) else { return }
        let text = String(decoding: data, as: UTF8.self)
        DispatchQueue.main.async { self.report = text }
    }

    static let casts = ["Standard", "WarmAuthentic", "GoldWarm", "Cool", "Colorful", "StarkBW", "LongGray", "Earthy", "Neutral", "BlushWarm", "BrightPop", "CloudCover", "DreamyHues", "TanWarm", "UrbanCool"]
}

struct SoftwareStyleLab: View {
    @ObservedObject var model: SoftwareStyleModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let image = model.image {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 420)
                    } else {
                        RoundedRectangle(cornerRadius: 18).fill(.gray.opacity(0.2)).frame(height: 180)
                            .overlay(Text("先运行合成色卡测试，再开启主摄预览").padding())
                    }
                    Text(model.frameSummary).font(.caption.monospaced())
                    Picker("渲染路径", selection: $model.engine) {
                        Text("原生代理渲染").tag("proxy")
                        Text("原生矩阵兼容").tag("prior")
                    }.pickerStyle(.segmented)
                    Text(model.engine == "proxy"
                         ? "调用本机 CMI 代理渲染器的色彩先验分支，先验证像素变化；尚未验证完整场景与肤色处理。"
                         : "使用苹果原生色彩矩阵生成器并由 Core Image 应用；仅属于部分色彩映射，不是完整第二代摄影风格。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("风格", selection: $model.cast) {
                        ForEach(SoftwareStyleModel.casts, id: \.self) { Text($0).tag($0) }
                    }
                    GeometryReader {geometry in
                        let size=geometry.size
                        ZStack {
                            RoundedRectangle(cornerRadius:16).fill(LinearGradient(colors:[.gray,.orange,.pink],startPoint:.leading,endPoint:.trailing))
                            RoundedRectangle(cornerRadius:16).fill(LinearGradient(colors:[.white.opacity(0.5),.clear,.black.opacity(0.7)],startPoint:.top,endPoint:.bottom))
                            Circle().stroke(.white,lineWidth:2).frame(width:22,height:22)
                                .position(x:12+CGFloat((model.color+1)/2)*(size.width-24),y:12+CGFloat((1-model.tone)/2)*(size.height-24))
                        }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0).onChanged {value in
                            model.color=Double(min(1,max(0,(value.location.x-12)/max(1,size.width-24))))*2-1
                            model.tone=1-Double(min(1,max(0,(value.location.y-12)/max(1,size.height-24))))*2
                        }).accessibilityLabel("原生软件风格色调色彩二维盘")
                    }.frame(height:160)
                    control("色调", value: $model.tone, range: -1...1)
                    control("颜色", value: $model.color, range: -1...1)
                    control("强度", value: $model.intensity, range: 0...1)
                    HStack {
                        Button("合成色卡对照") { model.probe() }.disabled(model.isLive)
                        Spacer()
                        Button(model.isLive ? "停止预览" : "开启主摄预览") { model.isLive ? model.stop() : model.start() }
                    }.buttonStyle(.bordered)
                    HStack {
                        Button("1× 主摄") { model.zoom(1) }
                        Button("2× 主摄裁切") { model.zoom(2) }
                    }.buttonStyle(.bordered)
                    Text("此页不拍摄或保存相机画面。合成色卡、运行结果和日志保存在 App 内；画面变化不代表已达到 iPhone 16 的完整效果。")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("实验记录") { Text(model.report).font(.caption.monospaced()).textSelection(.enabled) }
                }.padding()
            }
            .navigationTitle("原生软件风格验证")
            .toolbar { Button("完成") { model.stop(); dismiss() } }
            .onChange(of: model.engine) { _, _ in model.configure() }
            .onChange(of: model.cast) { _, _ in model.configure() }
            .onChange(of: model.tone) { _, _ in model.configure() }
            .onChange(of: model.color) { _, _ in model.configure() }
            .onChange(of: model.intensity) { _, _ in model.configure() }
            .onDisappear { model.stop() }
        }
    }
    private func control(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 40)
            Slider(value: value, in: range)
            Text(String(format: "%+.0f", value.wrappedValue * 100)).monospacedDigit().frame(width: 44)
        }
    }
}

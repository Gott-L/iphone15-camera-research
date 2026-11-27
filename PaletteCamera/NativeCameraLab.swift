import SwiftUI
import UIKit

struct NativeCameraLab: View {
    @Environment(\.dismiss) private var dismiss
    @State private var requestStyles = false
    @State private var report = "尚未读取"
    @State private var showNative = false
    @State private var lastCommandID: String?
    @State private var host: NativeCameraHost?
    @State private var showSoftware = false
    @StateObject private var software = SoftwareStyleModel()
    private let automaticOpen: Bool

    init(automaticOpen: Bool = false, requestStyles: Bool = false) {
        self.automaticOpen = automaticOpen
        _requestStyles = State(initialValue: requestStyles)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("拍前原生摄影风格适配") {
                    Text("调用这台 iPhone 系统内的 CameraUI。先验证原生相机能否运行，再测试拍摄前的风格选择与二维调色盘。")
                    Toggle("请求原生 Smart Styles（进程内实验）", isOn: $requestStyles)
                        .onChange(of: requestStyles) { _, _ in refresh() }
                    Button("打开原生相机实验") {
                        refresh()
                        log(["stage": "before_native_controller", "requestedStyles": requestStyles])
                        showNative = true
                    }
                    Text("双指长按取景画面可退出实验。现有原片保留；能力请求仅作用于本 App 的内存，关闭实验后恢复，不修改系统设置或系统文件。出现控件不代表预览、拍摄和保存都成功。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("本次运行证据") {
                    Button("独立原生软件风格验证") { showSoftware = true }
                    Button("重新读取能力与接口") { refresh() }
                    Button("读取镜头及空间视频接口能力") { log(PaletteNativeBridge.inspectHardware()) }
                    Text("保持此页打开时，可通过 USB 执行限定的原生界面诊断；命令和日志只保存在本 App 内。退出此页后停止接收命令。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(report).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            .navigationTitle("原生相机适配")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task {
                // Ignore commands left over from a prior lab visit or process.
                if let data = try? Data(contentsOf: URL.documentsDirectory.appendingPathComponent("NativeCameraLab/command.json")),
                   let old = try? JSONSerialization.jsonObject(with: data) as? [String: String] { lastCommandID = old["id"] }
                refresh()
                if automaticOpen {
                    try? await Task.sleep(for: .milliseconds(400))
                    log(["stage": "before_native_controller", "requestedStyles": requestStyles, "launchArgumentTest": true])
                    showNative = true
                }
                // Opt-in diagnostic channel: only this lab, only while the app is
                // foreground active, only the fixed actions below. No arbitrary selectors.
                while !Task.isCancelled {
                    if UIApplication.shared.applicationState == .active { pollCommand() }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
                }
            }
            .fullScreenCover(isPresented: $showNative, onDismiss: {
                PaletteNativeBridge.restoreCapabilities()
                PaletteStyleDiagnostics.stopTracing()
                host = nil
                log(["stage": "native_controller_dismissed_and_flags_restored"])
            }) {
                NativeCameraSurface(hostReady: { host = $0 }, close: { showNative = false })
                    .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
                .onDisappear { log(["stage": "native_controller_dismissed"]) }
            }
            .sheet(isPresented: $showSoftware, onDismiss: { software.stop() }) { SoftwareStyleLab(model: software) }
        }
        .onDisappear {
            if !showNative { PaletteNativeBridge.restoreCapabilities() }
            if !showSoftware { software.stop() }
        }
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

    private func pollCommand() {
        let file = URL.documentsDirectory.appendingPathComponent("NativeCameraLab/command.json")
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8192,
              let data = try? Data(contentsOf: file),
              let command = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let id = command["id"], id.count <= 80, id != lastCommandID,
              let action = command["action"] else { return }
        lastCommandID = id
        switch action {
        case "inspect": refresh()
        case "openBaseline", "openStyles":
            guard !showNative else { log(["commandID": id, "result": "close existing native host first"]); return }
            requestStyles = action == "openStyles"
            refresh()
            showNative = true
        case "close": showNative = false
        case "snapshot": host?.snapshot(stage: "usb_requested_snapshot")
        case "sessionOn", "sessionOff": host?.setAutomaticSession(action == "sessionOn")
        case "showStylePicker": host?.showStylePicker()
        case "hardware": log(PaletteNativeBridge.inspectHardware())
        case "styleState": host?.inspectStyles()
        case "styleFormats": log(PaletteStyleDiagnostics.inventory())
        case "syncStyles": host?.syncStyles()
        case "traceStylesOn": host?.traceStyles(true)
        case "traceStylesOff": host?.traceStyles(false)
        case "softwareInspect": software.inspect()
        case "softwareProbe": software.probe(command)
        case "softwareOpen", "softwareLive":
            guard !showNative else { log(["commandID": id, "result": "close native camera before software live preview"]); return }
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
    func makeUIViewController(context: Context) -> UIViewController {
        let host = NativeCameraHost()
        host.close = close
        DispatchQueue.main.async { hostReady(host) }
        return host
    }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) { }
}

// A UIKit container supplies explicit containment, edge constraints and an exit
// gesture independently of private control layout. No overlay steals native buttons.
final class NativeCameraHost: UIViewController, UIGestureRecognizerDelegate {
    var close: (() -> Void)?
    private var native: UIViewController?
    private var installed = false
    private var styleTimer: Timer?
    private var lastStyleData: Data?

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
        guard !installed else { return }
        installed = true
        snapshot(stage: "host_visible_before_native_init")
        DispatchQueue.main.async { [weak self] in self?.installNative() }
    }

    private func installNative() {
        NativeLabLog.write(["stage": "native_init_started"])
        let child = PaletteNativeBridge.makeController()
        native = child
        NativeLabLog.write(["stage": "native_init_returned", "class": String(describing: type(of: child))])
        addChild(child)
        child.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(child.view)
        NSLayoutConstraint.activate([
            child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            child.view.topAnchor.constraint(equalTo: view.topAnchor), child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        child.didMove(toParent: self)
        view.layoutIfNeeded()
        PaletteStyleDiagnostics.startTracing(controller: child)
        NativeLabLog.write(PaletteStyleDiagnostics.inventory())
        inspectStyles()
        styleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard UIApplication.shared.applicationState == .active else { return }
            self?.inspectStyles(onlyChanges: true)
        }
        snapshot(stage: "native_embedded")
        for seconds in [1.0, 3.0, 8.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.snapshot(stage: "native_after_\(Int(seconds))s") }
        }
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

    func showStylePicker() {
        guard let native else { return }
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
        if enabled, let native { PaletteStyleDiagnostics.startTracing(controller: native) }
        else { PaletteStyleDiagnostics.stopTracing() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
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

import SwiftUI
import UIKit

struct NativeCameraLab: View {
    @Environment(\.dismiss) private var dismiss
    @State private var requestStyles = false
    @State private var report = "尚未读取"
    @State private var showNative = false
    @State private var lastCommandID: String?
    @State private var host: NativeCameraHost?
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
                    Text("实验可能退出 App。现有原片保留；能力请求仅作用于本 App 的内存，关闭实验后恢复，不修改系统设置或系统文件。出现控件不代表预览、拍摄和保存都成功。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("本次运行证据") {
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
                host = nil
                log(["stage": "native_controller_dismissed_and_flags_restored"])
            }) {
                ZStack(alignment: .topTrailing) {
                    NativeCameraSurface(hostReady: { host = $0 }, close: { showNative = false })
                        .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
                    Button { showNative = false } label: {
                        Image(systemName: "xmark").font(.headline).foregroundStyle(.white)
                            .padding(14).background(.black.opacity(0.7), in: Circle())
                    }
                    .padding(.trailing, 16).padding(.top, 6).accessibilityLabel("关闭原生相机实验")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onDisappear { log(["stage": "native_controller_dismissed"]) }
            }
        }
        .onDisappear { if !showNative { PaletteNativeBridge.restoreCapabilities() } }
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
// button independently of the private controller's sizing and SwiftUI overlays.
final class NativeCameraHost: UIViewController {
    var close: (() -> Void)?
    private var native: UIViewController?
    private var installed = false
    private let exitButton = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        exitButton.setTitle("关闭实验", for: .normal)
        exitButton.setTitleColor(.white, for: .normal)
        exitButton.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        exitButton.layer.cornerRadius = 16
        exitButton.translatesAutoresizingMaskIntoConstraints = false
        exitButton.addTarget(self, action: #selector(exit), for: .touchUpInside)
        view.addSubview(exitButton)
        NSLayoutConstraint.activate([
            exitButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            exitButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            exitButton.widthAnchor.constraint(equalToConstant: 100), exitButton.heightAnchor.constraint(equalToConstant: 40)
        ])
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
        view.insertSubview(child.view, belowSubview: exitButton)
        NSLayoutConstraint.activate([
            child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            child.view.topAnchor.constraint(equalTo: view.topAnchor), child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        child.didMove(toParent: self)
        view.layoutIfNeeded()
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

    @objc private func exit() { close?() }
}

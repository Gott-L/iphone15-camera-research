import SwiftUI
import UIKit

struct NativeCameraLab: View {
    @Environment(\.dismiss) private var dismiss
    @State private var requestStyles = false
    @State private var report = "尚未读取"
    @State private var showNative = false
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
                    Text(report).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            .navigationTitle("原生相机适配")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task {
                refresh()
                if automaticOpen {
                    try? await Task.sleep(for: .milliseconds(400))
                    log(["stage": "before_native_controller", "requestedStyles": requestStyles, "launchArgumentTest": true])
                    showNative = true
                }
            }
            .fullScreenCover(isPresented: $showNative, onDismiss: {
                PaletteNativeBridge.restoreCapabilities()
                log(["stage": "native_controller_dismissed_and_flags_restored"])
            }) {
                ZStack(alignment: .topTrailing) {
                    NativeCameraSurface().ignoresSafeArea()
                    Button { showNative = false } label: {
                        Image(systemName: "xmark").font(.headline).foregroundStyle(.white)
                            .padding(14).background(.black.opacity(0.7), in: Circle())
                    }
                    .padding(.trailing, 16).padding(.top, 6).accessibilityLabel("关闭原生相机实验")
                }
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
        do {
            let directory = URL.documentsDirectory.appendingPathComponent("NativeCameraLab", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json"), options: .atomic)
        } catch { report = error.localizedDescription }
    }
}

private struct NativeCameraSurface: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { PaletteNativeBridge.makeController() }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) { }
}

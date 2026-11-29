import SwiftUI

/// Checkmarks record the user's observation, never inferred API success.
struct CameraFeatureBatchView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("build18.checkedFeatures") private var checkedText = ""
    private var checked: Set<String> { Set(checkedText.components(separatedBy:"\n")) }
    @State private var inventory = ""
    private let checks = [
        "照片：0.5× / 1× / 2× / 前置切换，原片可重新打开",
        "Live Photo：开启 LIVE 拍摄，App 相册内长按能播放",
        "Live Photo：保存原片后，系统照片仍显示 LIVE 并能播放",
        "慢动作：HD 120 fps；支持时再选 240 fps，保存并播放慢速副本",
        "延时摄影：每 0.5 秒采一帧，录 15 秒，检查约 1 秒的无声回放",
        "视频：HD / 4K，24 / 30 / 60 fps 和声音",
        "防抖：标准 / 电影级 / 增强；检查不支持组合的提示",
        "拍摄控制：闪光、定时器、曝光、网格、点按对焦与长按锁定",
        "HDR：App 相册切换原片 HDR / 自定义 SDR，比较逆光高亮并保存原片",
        "原生二维盘：拖动多个位置，分别观察取景变化和拍摄结果",
        "原生相机：逐项试人像、电影效果、夜间和全景；检查保存结果"
    ]
    var body: some View {
        NavigationStack {
            List {
                Section("同一批逐项验证") {
                    Text("勾选表示你实际观察通过。外层相机的拍摄结果自动存入系统照片，并保留本地恢复副本。")
                        .font(.caption)
                    ForEach(checks, id: \.self) { item in
                        Button {
                            var next = checked
                            if next.contains(item) { next.remove(item) } else { next.insert(item) }
                            checkedText = next.sorted().joined(separator:"\n")
                        } label: {
                            Label(item, systemImage: checked.contains(item) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(checked.contains(item) ? .green : .primary)
                        }
                    }
                }
                Section("已实现并实测") {
                    Text("新版摄影风格：拍前切换预设、拖动二维盘、实时预览，应用到照片和 Live 视频。底部快门已接通。")
                    Text("系统照片调色：用二维盘继续调已转换的照片和 Live。Live 的原音与时间轴保留。")
                    Text("人像肤色保护：静态拍照和 Live 均已实测。Live 取景与动态画面跟随肤色区域，封面复用关键帧的保护量。")
                }
                Section("部分实现") {
                    Text("色彩映射：取景、封面与 Live 视频使用相同的风格计算，完整的 iPhone 16 成像管线尚未复现。")
                    Text("后置主摄的底部快门支持 −1、0、+1 EV 三帧融合。窗边实拍中，标准与鲜明成片都保留了 HDR 增益图，可在系统照片继续调色。")
                    Text("静态照片可用软件降噪，三帧融合会额外处理暗部。Live 使用独立的视频和封面处理流程。")
                    Text("主摄近摄：可切到主摄并启用连续对焦。真机记录的最近对焦距离约 15 厘米。")
                }
                Section("未实现") {
                    Text("超广角自动对焦、触点对焦和光学微距。本机超广角实测为固定焦点。")
                    Text("空间照片、空间视频、录制空间音频、音频混合与 iPhone 16 的实体相机控制键。")
                }
                Section("本机能力（不拍摄）") {
                    Button("一并读取所有镜头、风格与空间格式能力") {
                        let reports = [PaletteNativeBridge.inspectHardware(), PaletteStyleDiagnostics.inventory()]
                        reports.forEach { NativeLabLog.write($0) }
                        if let data = try? JSONSerialization.data(withJSONObject: reports, options: [.sortedKeys, .prettyPrinted]) {
                            inventory = String(decoding: data, as: UTF8.self)
                        }
                    }
                    if !inventory.isEmpty { Text(inventory).font(.caption.monospaced()).textSelection(.enabled) }
                }
            }.navigationTitle("本批功能验证")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

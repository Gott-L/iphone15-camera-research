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
                    Text("勾选表示你实际观察通过。照片和视频先保存在 App 相册，需手动选择保存到系统照片。")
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
                Section("你指定的八项目标") {
                    Text("新一代摄影风格 / 新版相册调色盘 / 人像肤色优化 / 色彩映射 / 主摄降噪 / HDR 效果优化 / 超广角自动对焦 / 微距摄影")
                    Text("本批新增本机原生输入采集：更多 → 采集风格原生输入，再拍摄。只请求系统实际支持的深度和语义图，记录有无；取得输入不等于移植完成。")
                }
                Section("仍在移植") {
                    Text("原生二维盘已接入入口；iPhone 15 的 Smart Styles 实时渲染、HDR、原始风格撤销仍在适配，控件可见不表示这些效果已生效。")
                    Text("电影级防抖是视频稳定功能。电影效果模式的人物虚化需在原生相机内另测。此前本机超广角实测：自动对焦、连续自动对焦、触点对焦均不支持，最近对焦距离未提供。微距及空间拍摄尚未成功。")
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

import SwiftUI
import UIKit

struct PhotoEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: PhotoEditorModel
    @State private var showOriginalHDR = true

    init(document: PhotoDocument, store: PhotoStore,
         renderer: StyleRenderer, transfer: StyleTransferService) {
        _model = StateObject(wrappedValue: PhotoEditorModel(
            document: document, store: store, renderer: renderer, transfer: transfer
        ))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Picker("显示", selection: $showOriginalHDR) {
                        Text("原片 · 原生 HDR").tag(true)
                        Text("自定义调色 · SDR").tag(false)
                    }.pickerStyle(.segmented)
                    if showOriginalHDR {
                        NativeHDRPreview(original:model.document.original)
                        Text("按原文件请求系统 HDR 解码与显示。是否有 HDR 取决于原片；不是 iPhone 16 新算法已移植的声明。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else { preview }
                    if let photo = model.document.originalFileURL, let movie = model.document.pairedVideoURL {
                        LivePhotoPreview(photoURL: photo, movieURL: movie).frame(height: 320)
                        Text("长按播放 Live Photo；“保存原片”会保留照片与配对视频。自定义调色副本为单张静态图片。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    StyleControls(recipe: $model.recipe).disabled(model.isWorking)
                    customSaveActions
                    appleStyles
                    diagnostics
                    Button {
                        Task { await model.exportResearchFiles() }
                    } label: {
                        Label("导出原片与配方供研究", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isWorking)
                    Text("拍摄结果自动保存到系统照片。导入文件可使用“保存原片”加入图库。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("照片与风格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .disabled(model.isWorking)
                }
            }
            .overlay { if model.isWorking { ProgressView("正在处理").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18)) } }
        }
        .interactiveDismissDisabled(model.isWorking)
        .task { await model.prepare() }
        .onChange(of: model.recipe) { _, _ in showOriginalHDR = false; model.schedulePreview() }
        .onDisappear { model.finishEditing() }
        .alert("处理结果", isPresented: Binding(
            get: { model.message != nil }, set: { if !$0 { model.message = nil } }
        )) { Button("知道了") { model.message = nil } }
        message: { Text(model.message ?? "") }
        .sheet(item: $model.researchFiles) { files in ShareFilesView(urls: files.urls) }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 18).fill(.black)
                if let image = model.preview {
                    Image(uiImage: image).resizable().scaledToFit()
                }
                if model.isRendering { ProgressView().padding(10).background(.ultraThinMaterial, in: Circle()) }
            }
            .frame(minHeight: 180, maxHeight: 420)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            Label("自定义风格预览 · SDR", systemImage: "paintpalette")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var customSaveActions: some View {
        VStack(spacing: 10) {
            Button { Task { await model.saveCustomCopy() } } label: {
                Label("保存自定义风格副本", systemImage: "photo.badge.checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button { Task { await model.saveOriginal() } } label: {
                Label("保存原片到系统照片", systemImage: "photo")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .disabled(model.isWorking)
    }

    private var appleStyles: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("苹果风格（实验）", systemImage: "wand.and.stars").font(.headline)
            if model.hasSystemStill {
                Button { Task { await model.enableSystemStillStyles() } } label: {
                    Label("让这张系统照片支持调色盘", systemImage: "paintpalette")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isWorking)
            }
            Text("向原始 HEIC 的副本添加风格辅助数据，再交给系统“照片”编辑。此处的预览属于上方自定义风格，不代表苹果的原生成像效果。")
                .font(.subheadline).foregroundStyle(.secondary)
            Toggle("允许 SDR 照片（实验）", isOn: $model.allowSDR)
                .disabled(model.isWorking)
            Text("SDR 模式不会生成 HDR 数据。照片结构或系统版本不兼容时会显示原因，App 内原片不变。")
                .font(.caption).foregroundStyle(.secondary)
            if let value = model.diagnostics {
                Text(model.allowSDR ? value.sdrEligibility : value.eligibility)
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            Button { Task { await model.saveAppleStyleCopy() } } label: {
                Label("添加苹果风格副本到照片", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(model.isWorking)
        }
        .padding(16)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 18))
    }

    private var diagnostics: some View {
        DisclosureGroup("研究信息与实际结果") {
            VStack(alignment: .leading, spacing: 8) {
                if let value = model.diagnostics {
                    Text("运行系统：\(value.operatingSystem)")
                    Text("来源：\(value.source)")
                    Text("实际编码尺寸：\(value.encodedWidth) × \(value.encodedHeight)")
                    Text("EXIF 方向：\(value.exifOrientation.map(String.init) ?? "未提供")")
                    Text("原片大小：\(value.originalByteCount) 字节")
                    Text("标准 eligibility：\(value.eligibility)")
                    Text("SDR eligibility：\(value.sdrEligibility)")
                    Text("StylePortCore：\(value.stylePortVersion)")
                } else { ProgressView("分析原片") }
            }
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }
}

private struct ShareFilesView: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

import Combine
import Foundation
import ImageIO
import Photos
import StylePortCore
import UIKit

struct ResearchFiles: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct PhotoDiagnostics: Codable {
    let operatingSystem: String
    let source: String
    let encodedWidth: Int
    let encodedHeight: Int
    let exifOrientation: Int?
    let originalByteCount: Int
    let eligibility: String
    let sdrEligibility: String
    let stylePortVersion: String

    static func inspect(_ data: Data, source: String) -> PhotoDiagnostics {
        let imageSource = CGImageSourceCreateWithData(data as CFData, nil)
        let properties = imageSource.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] } ?? [:]
        return PhotoDiagnostics(
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            source: source,
            encodedWidth: (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0,
            encodedHeight: (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0,
            exifOrientation: (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
            originalByteCount: data.count,
            eligibility: eligibilityName(StylePorter.eligibility(of: data)),
            sdrEligibility: eligibilityName(StylePorter.eligibility(of: data, allowSDR: true)),
            stylePortVersion: StylePorter.version
        )
    }

    private static func eligibilityName(_ result: StylePorter.Eligibility) -> String {
        switch result {
        case .port: return "port：可尝试添加"
        case .addTexture: return "addTexture：已有苹果风格（不添加纹理）"
        case .alreadyStyled: return "alreadyStyled：已包含风格"
        case .unsupported: return "unsupported：当前结构不支持"
        }
    }
}

@MainActor
final class PhotoEditorModel: ObservableObject {
    let document: PhotoDocument
    private let store: PhotoStore
    private let renderer: StyleRenderer
    private let transfer: StyleTransferService
    private var previewTask: Task<Void, Never>?
    private var revision = 0
    private var prepared = false

    @Published var recipe: StyleRecipe
    @Published var preview: UIImage?
    @Published var diagnostics: PhotoDiagnostics?
    @Published var isRendering = false
    @Published var isWorking = false
    @Published var allowSDR = false
    @Published private(set) var hasSystemStill = false
    @Published var message: String?
    @Published var researchFiles: ResearchFiles?

    init(document: PhotoDocument, store: PhotoStore,
         renderer: StyleRenderer, transfer: StyleTransferService) {
        self.document = document
        self.recipe = document.recipe
        self.store = store
        self.renderer = renderer
        self.transfer = transfer
    }

    func prepare() async {
        guard !prepared else { return }
        prepared = true
        schedulePreview()
        let data = document.original
        let source = document.source
        if document.pairedVideoURL == nil {
            hasSystemStill = (try? await store.systemAssetIdentifier(for: document.record)) != nil
        }
        diagnostics = await Task.detached(priority: .utility) {
            PhotoDiagnostics.inspect(data, source: source)
        }.value
    }

    func schedulePreview() {
        previewTask?.cancel()
        revision += 1
        let requestedRevision = revision
        let currentRecipe = recipe.normalized
        let data = document.original
        isRendering = true
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(140))
                try Task.checkCancellation()
                let image = try await renderer.preview(data: data, recipe: currentRecipe)
                guard !Task.isCancelled, requestedRevision == revision else { return }
                preview = image
                isRendering = false
                try await store.updateRecipe(JSONEncoder().encode(currentRecipe), for: document.record)
            } catch is CancellationError {
                // A newer recipe owns the preview and loading state now.
            } catch {
                guard !Task.isCancelled, requestedRevision == revision else { return }
                isRendering = false
                message = error.localizedDescription
            }
        }
    }

    func finishEditing() {
        previewTask?.cancel()
        let value = recipe.normalized
        let record = document.record
        Task {
            do { try await store.updateRecipe(JSONEncoder().encode(value), for: record) }
            catch { message = error.localizedDescription }
        }
    }

    func saveOriginal() async {
        await perform {
            if try await self.store.systemAssetIdentifier(for:self.document.record) != nil {
                return "原片已在系统照片中，无需重复保存。"
            }
            let identifier=try await PhotoStore.saveToPhotos(data:self.document.original,pairedVideoURL:self.document.pairedVideoURL)
            try await self.store.linkSystemAsset(identifier,to:self.document.record)
            return self.document.pairedVideoURL == nil ? "原片已添加到系统“照片”。App 内的原始文件保留。"
                : "Live Photo 照片与配对视频已一起添加到系统“照片”，原始文件保留。"
        }
    }

    func saveCustomCopy() async {
        let value = recipe.normalized
        await perform {
            let output = try await self.renderer.export(data: self.document.original, recipe: value)
            try await PhotoStore.saveToPhotos(data: output.data,
                                             filename: "Palette-custom.\(output.fileExtension)")
            return "自定义风格副本已添加到“照片”（SDR）；原片保留，副本不保证保留 HDR、深度或完整元数据。"
        }
    }

    func saveAppleStyleCopy() async {
        let sdr = allowSDR
        await perform {
            let start = ContinuousClock.now
            let output = try await self.transfer.addAppleStyles(to: self.document.original, allowSDR: sdr)
            let elapsed = start.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            try await self.store.saveStyleExperiment(data: output.data, original: self.document.original,
                record: self.document.record, allowSDR: sdr, seconds: seconds, warnings: output.warnings)
            try await PhotoStore.saveToPhotos(data: output.data, filename: "Palette-apple-styles.heic")
            return (["已添加实验副本。请到系统“照片”→编辑→风格检查；此 App 不渲染苹果风格，能否编辑以实机结果为准。"] + output.warnings)
                .joined(separator: "\n\n")
        }
    }

    func enableSystemStillStyles() async {
        await perform {
            guard let identifier = try await self.store.systemAssetIdentifier(for: self.document.record),
                  let source = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
            else { throw PhotoStoreError.invalidRecord }
            let result = try await SystemPhotosStyleBatch.shared.prepareSystemStill(source, saveCopy: true)
            if result["alreadyCompatible"] as? Bool == true { return "这张照片已经有摄影风格。" }
            if result["panorama"] as? Bool == true && result["photosPanorama"] as? Bool != true {
                return "已保存可调色副本。原来的全景照片可在「全景」中查看。"
            }
            return "副本已存到「Palette · 可调摄影风格」。在苹果「照片」中打开它，点编辑，再选摄影风格。"
        }
    }

    func exportResearchFiles() async {
        await perform {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let recipe = try encoder.encode(self.recipe.normalized)
            try await self.store.updateRecipe(recipe, for: self.document.record)
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("PaletteResearch", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let originalURL = directory.appendingPathComponent(self.document.record.originalFilename)
            let recipeURL = directory.appendingPathComponent("recipe.json")
            try self.document.original.write(to: originalURL, options: .atomic)
            try recipe.write(to: recipeURL, options: .atomic)
            var urls = [originalURL, recipeURL]
            if let diagnostics = self.diagnostics {
                let url = directory.appendingPathComponent("diagnostics.json")
                try encoder.encode(diagnostics).write(to: url, options: .atomic)
                urls.append(url)
            }
            self.researchFiles = ResearchFiles(urls: urls)
            return nil
        }
    }

    private func perform(_ operation: () async throws -> String?) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do { message = try await operation() }
        catch { message = "\(error.localizedDescription)\n\nApp 内的原片仍然保留。" }
    }
}

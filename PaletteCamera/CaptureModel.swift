import Combine
import Foundation
import ImageIO
import UIKit

struct PhotoDocument: Identifiable {
    let record: CaptureRecord
    let original: Data
    let recipe: StyleRecipe
    let source: String
    var id: UUID { record.id }
}

@MainActor
final class CaptureModel: ObservableObject {
    let store = PhotoStore()
    let renderer = StyleRenderer()
    let transfer = StyleTransferService()

    @Published var editor: PhotoDocument?
    @Published var records: [CaptureRecord] = []
    @Published var isBusy = false
    @Published var message: String?
    @Published var thumbnail: UIImage?

    func ingest(_ data: Data, source: String, openEditor: Bool = true) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let recipe = StyleRecipe()
            let record = try await store.create(original: data, recipe: JSONEncoder().encode(recipe))
            if openEditor {
                editor = PhotoDocument(record: record, original: data, recipe: recipe, source: source)
            }
            thumbnail = await Task.detached(priority: .utility) { Self.makeThumbnail(data) }.value
            await reloadRecords()
        } catch {
            message = error.localizedDescription
        }
    }

    func importFile(_ url: URL) async {
        do {
            let data = try await Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
            await ingest(data, source: "文件导入 · 原始文件字节")
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }

    func open(_ record: CaptureRecord) async {
        isBusy = true
        defer { isBusy = false }
        do {
            let data = try await store.originalData(for: record)
            let recipeData = try await store.recipeData(for: record)
            let recipe = try JSONDecoder().decode(StyleRecipe.self, from: recipeData)
            editor = PhotoDocument(record: record, original: data, recipe: recipe, source: "App 内原片")
        } catch {
            message = error.localizedDescription
        }
    }

    func reloadRecords() async {
        do {
            records = try await store.records()
            if thumbnail == nil, let latest = records.first {
                let data = try await store.originalData(for: latest)
                thumbnail = await Task.detached(priority: .utility) { Self.makeThumbnail(data) }.value
            }
        }
        catch { message = error.localizedDescription }
    }

    nonisolated private static func makeThumbnail(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

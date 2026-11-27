import Foundation
import CryptoKit
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Stores relative names, so records survive changes to the app container's absolute path.
struct CaptureRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let createdAt: Date
    let originalFilename: String
}

enum PhotoStoreError: LocalizedError, Sendable {
    case invalidImage
    case invalidRecipe
    case invalidRecord
    case localStorageFailed
    case photosAccessDenied
    case photosSaveFailed

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            return "无法识别照片格式，原始数据未被转换。"
        case .invalidRecipe:
            return "调色配方不是有效的 JSON，未保存这次配方修改。"
        case .invalidRecord:
            return "找不到这张照片的本地记录。"
        case .localStorageFailed:
            return "无法读写 App 内的照片记录，请检查可用存储空间后重试。"
        case .photosAccessDenied:
            return "请在系统设置中允许此 App 向“照片”添加图片。App 不需要读取整个图库。"
        case .photosSaveFailed:
            return "无法把这张图片添加到系统“照片”，App 内的原片仍然保留。"
        }
    }
}

/// Originals and recipes stay in Documents/Captures. A new capture never overwrites one.
actor PhotoStore {
    private let baseDirectory: URL

    init(baseDirectory: URL = URL.documentsDirectory.appendingPathComponent("Captures", isDirectory: true)) {
        self.baseDirectory = baseDirectory
    }

    func create(original: Data, recipe: Data) throws -> CaptureRecord {
        try saveOriginal(data: original, recipe: recipe)
    }

    func loadOriginal(_ record: CaptureRecord) throws -> Data {
        try originalData(for: record)
    }

    func list() throws -> [CaptureRecord] {
        try records()
    }

    /// The extension comes from the image bytes. Data is written verbatim, without re-encoding.
    func saveOriginal(data: Data, recipe: Data) throws -> CaptureRecord {
        let format = try Self.imageFormat(data)
        try Self.validateRecipe(recipe)
        let record = CaptureRecord(
            id: UUID(),
            createdAt: Date(),
            originalFilename: "original.\(format.fileExtension)"
        )
        let directory = directoryURL(for: record)
        do {
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try data.write(to: directory.appendingPathComponent(record.originalFilename), options: .atomic)
            try recipe.write(to: directory.appendingPathComponent("recipe.json"), options: .atomic)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            // Write the manifest last. Incomplete writes do not appear in records().
            try encoder.encode(record).write(to: directory.appendingPathComponent("record.json"), options: .atomic)
            return record
        } catch {
            // Keep any original bytes already written, even if saving the recipe failed.
            throw PhotoStoreError.localStorageFailed
        }
    }

    func records() throws -> [CaptureRecord] {
        guard FileManager.default.fileExists(atPath: baseDirectory.path) else { return [] }
        do {
            let directories = try FileManager.default.contentsOfDirectory(
                at: baseDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return directories.compactMap { directory -> CaptureRecord? in
                guard let id = UUID(uuidString: directory.lastPathComponent),
                      (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                      let data = try? Data(contentsOf: directory.appendingPathComponent("record.json")),
                      let record = try? decoder.decode(CaptureRecord.self, from: data),
                      record.id == id,
                      Self.isOriginalFilename(record.originalFilename),
                      FileManager.default.fileExists(
                        atPath: directory.appendingPathComponent(record.originalFilename).path
                      ) else { return nil }
                return record
            }.sorted { $0.createdAt > $1.createdAt }
        } catch {
            throw PhotoStoreError.localStorageFailed
        }
    }

    func originalData(for record: CaptureRecord) throws -> Data {
        let directory = try checkedDirectory(for: record)
        do {
            return try Data(contentsOf: directory.appendingPathComponent(record.originalFilename))
        } catch {
            throw PhotoStoreError.localStorageFailed
        }
    }

    func originalFileURL(for record: CaptureRecord) throws -> URL {
        try checkedDirectory(for: record).appendingPathComponent(record.originalFilename)
    }

    func pairedVideoURL(for record: CaptureRecord) throws -> URL? {
        let url = try checkedDirectory(for: record).appendingPathComponent("paired.mov")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func attachPairedVideo(_ source: URL, to record: CaptureRecord) throws {
        guard source.isFileURL, source.pathExtension.lowercased() == "mov",
              let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 256 * 1024 * 1024 else { throw PhotoStoreError.invalidRecord }
        let directory = try checkedDirectory(for: record)
        let pending = directory.appendingPathComponent("paired.pending.mov")
        let destination = directory.appendingPathComponent("paired.mov")
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw PhotoStoreError.invalidRecord }
        do {
            try FileManager.default.copyItem(at: source, to: pending)
            try FileManager.default.moveItem(at: pending, to: destination)
        } catch { throw PhotoStoreError.localStorageFailed }
    }

    func recipeData(for record: CaptureRecord) throws -> Data {
        let directory = try checkedDirectory(for: record)
        do {
            return try Data(contentsOf: directory.appendingPathComponent("recipe.json"))
        } catch {
            throw PhotoStoreError.localStorageFailed
        }
    }

    func updateRecipe(_ recipe: Data, for record: CaptureRecord) throws {
        try Self.validateRecipe(recipe)
        let directory = try checkedDirectory(for: record)
        do {
            try recipe.write(to: directory.appendingPathComponent("recipe.json"), options: .atomic)
        } catch {
            throw PhotoStoreError.localStorageFailed
        }
    }

    func directoryURL(for record: CaptureRecord) -> URL {
        baseDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
    }

    /// Preserve the exact generated container for repeatable local research.
    func saveStyleExperiment(data: Data, original: Data, record: CaptureRecord,
                             allowSDR: Bool, seconds: Double, warnings: [String]) throws {
        let captureDirectory = try checkedDirectory(for: record)
        let directory = captureDirectory.appendingPathComponent("Experiments", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("apple-styles.heic"), options: .atomic)
        let hash: (Data) -> String = { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        let report: [String: Any] = [
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "originalSHA256": hash(original), "outputSHA256": hash(data),
            "originalBytes": original.count, "outputBytes": data.count,
            "allowSDR": allowSDR, "conversionSeconds": seconds,
            "warnings": warnings, "operatingSystem": ProcessInfo.processInfo.operatingSystemVersionString,
            "appBuild": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "scope": "Generated container before Photos import; does not prove Photos rendering equivalence"
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("report.json"), options: .atomic)
    }

    /// Adds exactly the caller's chosen bytes as a new asset; never reads, replaces or deletes assets.
    static func saveToPhotos(data: Data, filename: String, pairedVideoURL: URL? = nil) async throws {
        let format = try imageFormat(data)
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard status == .authorized || status == .limited else {
            throw PhotoStoreError.photosAccessDenied
        }
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let safeFilename = (stem.isEmpty ? "PaletteCamera" : stem) + "." + format.fileExtension
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = safeFilename
                options.uniformTypeIdentifier = format.identifier
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: options)
                if let pairedVideoURL {
                    let movie = PHAssetResourceCreationOptions()
                    movie.originalFilename = "Palette-Live.mov"
                    movie.shouldMoveFile = false // Keep the original pair in app storage.
                    request.addResource(with: .pairedVideo, fileURL: pairedVideoURL, options: movie)
                }
            }
        } catch {
            throw PhotoStoreError.photosSaveFailed
        }
    }

    private func checkedDirectory(for record: CaptureRecord) throws -> URL {
        guard Self.isOriginalFilename(record.originalFilename) else {
            throw PhotoStoreError.invalidRecord
        }
        let directory = directoryURL(for: record)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("record.json").path) else {
            throw PhotoStoreError.invalidRecord
        }
        return directory
    }

    private static func isOriginalFilename(_ name: String) -> Bool {
        ["original.heic", "original.heif", "original.jpg", "original.png", "original.tiff"].contains(name)
    }

    private static func validateRecipe(_ data: Data) throws {
        guard !data.isEmpty,
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else {
            throw PhotoStoreError.invalidRecipe
        }
    }

    private static func imageFormat(_ data: Data) throws -> (identifier: String, fileExtension: String) {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier) else { throw PhotoStoreError.invalidImage }
        if type.conforms(to: .heic) { return (identifier, "heic") }
        if type.conforms(to: .heif) { return (identifier, "heif") }
        if type.conforms(to: .jpeg) { return (identifier, "jpg") }
        if type.conforms(to: .png) { return (identifier, "png") }
        if type.conforms(to: .tiff) { return (identifier, "tiff") }
        throw PhotoStoreError.invalidImage
    }
}

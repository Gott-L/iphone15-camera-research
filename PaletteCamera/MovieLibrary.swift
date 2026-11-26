import AVFoundation
import AVKit
import Foundation
import Photos
import SwiftUI

struct MovieRecord: Identifiable {
    let url: URL
    let date: Date
    var id: String { url.lastPathComponent }
}

enum MovieLibrary {
    static func records() throws -> [MovieRecord] {
        let root = URL.documentsDirectory.appendingPathComponent("Movies", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "mov" }
            .compactMap { url in
                guard let attributes = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]),
                      (attributes.fileSize ?? 0) > 0 else { return nil }
                return MovieRecord(url: url, date: attributes.creationDate ?? .distantPast)
            }.sorted { $0.date > $1.date }
    }

    static func saveToPhotos(_ url: URL) async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        guard status == .authorized || status == .limited else { throw PhotoStoreError.photosAccessDenied }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
        }
    }
}

struct MovieDetailView: View {
    let record: MovieRecord
    @State private var player: AVPlayer?
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        VStack(spacing: 20) {
            VideoPlayer(player: player).frame(maxHeight: .infinity)
            Button {
                saving = true
                Task {
                    do { try await MovieLibrary.saveToPhotos(record.url); message = "视频已添加到系统照片。" }
                    catch { message = error.localizedDescription }
                    saving = false
                }
            } label: { Label("保存视频到照片", systemImage: "square.and.arrow.down") }
            .buttonStyle(.borderedProminent).disabled(saving)
            ShareLink(item: record.url) { Label("分享原始视频", systemImage: "square.and.arrow.up") }
            if saving { ProgressView() }
        }
        .padding(.bottom, 20)
        .navigationTitle("视频")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { player = AVPlayer(url: record.url) }
        .onDisappear { player?.pause(); player = nil }
        .alert("保存结果", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("知道了") { message = nil }
        } message: { Text(message ?? "") }
    }
}

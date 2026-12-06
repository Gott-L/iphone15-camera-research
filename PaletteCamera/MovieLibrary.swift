import AVFoundation
import AVKit
#if canImport(Cinematic)
import Cinematic
#endif
import Foundation
import Photos
import SwiftUI

struct MovieRecord: Identifiable {
    let url: URL
    let date: Date
    var id: String { url.lastPathComponent }
    var captureInfo: [String: Any] {
        guard let data = try? Data(contentsOf: url.appendingPathExtension("json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return info
    }
    var isSlowMotion: Bool { captureInfo["mode"] as? String == CaptureMode.slowMotion.rawValue }
    var captureFPS: Int { captureInfo["fps"] as? Int ?? 30 }
    var modeLabel: String { (captureInfo["mode"] as? String).flatMap { CaptureMode(rawValue: $0)?.label } ?? "视频" }
}

enum MovieLibrary {
    static func formatReceipt(_ url: URL) async throws -> [String: Any] {
        let asset = AVURLAsset(url: url)
        let times = try await asset.load(.duration)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard let track = video.first else { throw MovieCaptureError.unavailable }
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)
        var result: [String: Any] = ["seconds": times.seconds, "actualFPS": fps,
            "width": size.width, "height": size.height, "hasAudio": !audio.isEmpty]
        #if canImport(Cinematic)
        if #available(iOS 17, *) {
            let cinematic = try? await CNAssetInfo(asset: asset)
            result["cinematic"] = cinematic != nil
            if let cinematic {
                result["cinematicTrackCount"] = cinematic.allCinematicTracks.count
            }
        }
        #endif
        return result
    }

    static func annotate(_ url: URL, mode: CaptureMode, fps: Int) throws {
        try JSONSerialization.data(withJSONObject: ["mode":mode.rawValue,"fps":fps], options:.sortedKeys)
            .write(to: url.appendingPathExtension("json"), options:.atomic)
    }

    static func audit(_ url: URL) async {
        do {
            var result = try await formatReceipt(url)
            result["stage"] = "native_movie_file_result"
            NativeLabLog.write(result)
        } catch { NativeLabLog.write(["stage":"native_movie_file_result","error":error.localizedDescription]) }
    }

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

    @discardableResult static func saveToPhotos(_ url:URL) async throws -> String {
        let link=url.appendingPathExtension("photos.json")
        if FileManager.default.fileExists(atPath:link.path),
           let data=try? Data(contentsOf:link),let existing=try? JSONDecoder().decode(String.self,from:data),!existing.isEmpty {return existing}
        let identifier=try await SystemPhotos.saveMovie(url)
        try JSONEncoder().encode(identifier).write(to:link,options:.atomic)
        return identifier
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
            Text(record.modeLabel + (record.isSlowMotion ? " · \(record.captureFPS) fps 原片" : "")).font(.caption)
            if record.isSlowMotion {
                HStack {
                    Button("原速播放") { player?.playImmediately(atRate: 1) }
                    Button("慢速播放") { player?.playImmediately(atRate: Float(30.0 / Double(record.captureFPS))) }
                }
                Button("生成慢速副本并保存到照片") {
                    saving = true
                    Task {
                        do {
                            let copy = try await SlowMotionExport.makeCopy(from:record.url, sourceFPS:record.captureFPS)
                            try await MovieLibrary.saveToPhotos(copy)
                            await MovieLibrary.audit(copy)
                            message = "慢速副本已保存，原始高帧率视频保留在 App。副本为全程慢速、无声；系统照片内调整慢速区间尚未适配。"
                        } catch { message = error.localizedDescription }
                        saving = false
                    }
                }.buttonStyle(.borderedProminent).disabled(saving)
            }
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

import AVFoundation
import Foundation

enum StabilizationChoice: String, CaseIterable, Identifiable {
    case off, standard, cinematic, extended
    var id: String { rawValue }
    var label: String {
        switch self { case .off: return "关闭防抖"; case .standard: return "标准防抖"; case .cinematic: return "电影级防抖"; case .extended: return "增强电影级防抖（支持时）" }
    }
    var mode: AVCaptureVideoStabilizationMode {
        switch self { case .off: return .off; case .standard: return .standard; case .cinematic: return .cinematic; case .extended: return .cinematicExtended }
    }
}

enum MovieCaptureError: LocalizedError {
    case tooShort, writerFailed, unavailable
    var errorDescription: String? {
        switch self {
        case .tooShort: return "采集时间太短，请至少采集两帧后停止。"
        case .writerFailed: return "视频编码未完成；已有原始文件保留在 App。"
        case .unavailable: return "当前配置不支持此视频输出。"
        }
    }
}

/// Confined to CameraService.frameQueue. Keeps sampled native frames only;
/// it does not record a full-size intermediate movie or synthesize scene frames.
final class TimeLapseRecorder {
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var destination: URL?
    private var interval: Double = 1
    private var rotation: CGFloat = 90
    private var mirrored = false
    private var nextSample: Double?
    private var lastSample: Double?
    private var frames: Int64 = 0
    private var missed = 0
    private var armed = false
    private var finishing = false
    private var failure: Error?

    func start(interval: Double, rotationDegrees: CGFloat, mirrored: Bool) throws {
        guard !armed, !finishing, [0.5, 1, 2, 5].contains(interval) else { throw MovieCaptureError.unavailable }
        let directory = URL.documentsDirectory.appendingPathComponent("Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        destination = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        self.interval = interval; rotation = rotationDegrees; self.mirrored = mirrored
        frames = 0; missed = 0; nextSample = nil; lastSample = nil; failure = nil
        armed = true
    }

    func append(_ sample: CMSampleBuffer) {
        guard armed, !finishing, failure == nil, let pixel = CMSampleBufferGetImageBuffer(sample) else { return }
        let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard seconds.isFinite else { return }
        if let lastSample, seconds <= lastSample { return }
        lastSample = seconds
        guard nextSample == nil || seconds >= nextSample! else { return }
        do {
            if writer == nil { try prepare(pixel) }
            guard let writer, let input, let adaptor, writer.status == .writing else { throw self.writer?.error ?? MovieCaptureError.writerFailed }
            // Never label a back-pressure drop as a successfully captured frame.
            guard input.isReadyForMoreMediaData else { missed += 1; return }
            guard adaptor.append(pixel, withPresentationTime: CMTime(value: frames, timescale: 30)) else {
                throw writer.error ?? MovieCaptureError.writerFailed
            }
            frames += 1
            nextSample = seconds + interval
        } catch { failure = error }
    }

    private func prepare(_ pixel: CVPixelBuffer) throws {
        guard let destination else { throw MovieCaptureError.unavailable }
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 10_000_000, AVVideoExpectedSourceFrameRateKey: 30]
        ])
        input.expectsMediaDataInRealTime = true
        var transform = CGAffineTransform(rotationAngle: rotation * .pi / 180)
        if mirrored { transform = transform.scaledBy(x: -1, y: 1) }
        input.transform = transform
        guard writer.canAdd(input) else { throw MovieCaptureError.unavailable }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: CVPixelBufferGetPixelFormatType(pixel),
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        guard writer.startWriting() else { throw writer.error ?? MovieCaptureError.writerFailed }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer; self.input = input; self.adaptor = adaptor
    }

    func finish(on queue: DispatchQueue, completion: @escaping (Result<URL, Error>) -> Void) {
        guard armed, !finishing else { return }
        armed = false; finishing = true
        let resultURL = destination
        let frameCount = frames, dropped = missed, captureInterval = interval
        let reset: () -> Void = { self.writer = nil; self.input = nil; self.adaptor = nil; self.finishing = false }
        guard let writer, let input, let resultURL, frames >= 2, failure == nil else {
            writer?.cancelWriting()
            let error = failure ?? MovieCaptureError.tooShort
            reset(); completion(.failure(error)); return
        }
        writer.endSession(atSourceTime: CMTime(value: frames, timescale: 30))
        input.markAsFinished()
        writer.finishWriting { queue.async {
            // The caller routes completion back onto the capture queue. Subsequent
            // start/append calls are barred until the writer completes.
            let success = writer.status == .completed
            NativeLabLog.write(["stage":"time_lapse_file_result", "completed":success,
                "sampledFrames":frameCount, "backPressureSkips":dropped, "intervalSeconds":captureInterval,
                "encodedSeconds":Double(frameCount) / 30, "audio":false])
            reset()
            if success {
                try? MovieLibrary.annotate(resultURL, mode: .timeLapse, fps: 30)
                completion(.success(resultURL))
            } else { completion(.failure(writer.error ?? MovieCaptureError.writerFailed)) }
        } }
    }
}

enum SlowMotionExport {
    /// Keep the high-frame-rate original and export an additional, fixed-speed
    /// silent 30 fps movie. Photos' adjustable slow-range editor is a separate feature.
    static func makeCopy(from url: URL, sourceFPS: Int) async throws -> URL {
        guard [120, 240].contains(sourceFPS) else { throw MovieCaptureError.unavailable }
        let asset = AVURLAsset(url: url)
        guard let source = try await asset.loadTracks(withMediaType: .video).first else { throw MovieCaptureError.unavailable }
        let duration = try await asset.load(.duration)
        let actualFPS = try await source.load(.nominalFrameRate)
        guard duration.isNumeric, duration.seconds > 0, actualFPS >= Float(sourceFPS) * 0.95 else { throw MovieCaptureError.unavailable }
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw MovieCaptureError.unavailable }
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: .zero)
        track.preferredTransform = try await source.load(.preferredTransform)
        composition.scaleTimeRange(CMTimeRange(start: .zero, duration: duration), toDuration: CMTimeMultiplyByFloat64(duration, multiplier: Double(sourceFPS) / 30))
        let output = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + "-slow.mov")
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else { throw MovieCaptureError.unavailable }
        exporter.outputURL = output; exporter.outputFileType = .mov
        await exporter.export()
        guard exporter.status == .completed else { throw exporter.error ?? MovieCaptureError.writerFailed }
        NativeLabLog.write(["stage":"slow_motion_copy_result", "sourceFPS":sourceFPS,
            "actualSourceFPS":actualFPS, "sourceSeconds":duration.seconds,
            "expectedCopySeconds":duration.seconds * Double(sourceFPS) / 30, "completed":true])
        return output
    }
}

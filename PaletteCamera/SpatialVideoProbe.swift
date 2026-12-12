import AVFoundation
import CoreImage
import Photos
import VideoToolbox

/// Verifies both views of an MV-HEVC movie and the original kept by Photos.
@available(iOS 18, *)
enum SpatialVideoProbe {
    private enum Failure: String, Error {
        case rejectedPair, writerSettings, writerInput, writerStart, bufferPool, bufferAllocation
        case writerBackpressure, append, writerFinish, stereoTrack, reader, eyeTags, frameTimes, frameCount, changedInput
        case libraryBusy, libraryAsset, libraryOriginal, sceneAlignment
    }

    private typealias Eyes = (left: CIImage, right: CIImage)
    private typealias DecodedClip = (first: Eyes, last: Eyes)
    @MainActor private static var saving = Set<String>()

    private struct RecordedClip: Decodable {
        let pair: UUID
        let frames: [[StereoRectification.VideoFrame]]
        let wideToUltraColumnMajorMM: [Double]
        let audio: SpatialVideoPCM.Capture
    }

    static func assemble(recording: UUID, command: UUID, saveToPhotos: Bool) async -> [String: Any] {
        var report: [String: Any] = ["stage": "native_spatial_clip", "commandID": command.uuidString,
                                     "recording": recording.uuidString]
        do {
            let start = Date()
            let source = URL.documentsDirectory.appending(path: "StereoVideoClips").appending(path: recording.uuidString)
            let manifest = try JSONDecoder().decode(RecordedClip.self, from: Data(contentsOf: source.appending(path: "clip.json")))
            guard manifest.pair == recording else { throw Failure.changedInput }
            let pcm = try SpatialVideoPCM(manifest.audio, bytes: Data(contentsOf: source.appending(path: "microphone.pcm")),
                                          videoFrames: manifest.frames.count)
            let video = try StereoRectification.rectifyVideo(manifest.frames, extrinsics: manifest.wideToUltraColumnMajorMM, at: source)
            report["alignment"] = video.alignment.map(\.receipt)
            report["rectificationSeconds"] = Date().timeIntervalSince(start)
            // Integer-pixel patch matches can round a subpixel error up to one pixel.
            guard video.alignment.allSatisfy({ $0.matches >= 30 && $0.medianVertical <= 1 && $0.p90Vertical <= 2
                && min($0.horizontalCoverage, $0.verticalCoverage) > 0.35 && $0.correctlyOrderedFraction >= 0.9 })
            else { throw Failure.sceneAlignment }
            let directory = URL.documentsDirectory.appending(path: "SpatialVideoProbes").appending(path: command.uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let movie = directory.appending(path: "Palette-Spatial-" + String(recording.uuidString.prefix(8)) + ".mov")
            let context = CIContext()
            let field = UInt32((2 * atan(Double(video.width) / (2 * video.focal)) * 180_000 / .pi).rounded())
            try await encode(video.frames, baseline: video.baseline, field: field, audio: pcm, at: movie, context: context)
            let decoded = try await decode(movie, samples: video.frames.count)
            try await pcm.verify(in: movie)
            let content = try Data(contentsOf: movie)
            let hash = SystemPhotos.hash(content)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            for (name, image) in [("left-decoded", decoded.first.left), ("right-decoded", decoded.first.right),
                                  ("left-last-decoded", decoded.last.left), ("right-last-decoded", decoded.last.right)] {
                try context.writePNGRepresentation(of: image, to: directory.appending(path: name + ".png"), format: .RGBA8, colorSpace: space)
            }
            report.merge(["movie": movie.lastPathComponent, "videoSHA256": hash, "decodedStereoFrames": video.frames.count,
                          "width": video.width, "height": video.height, "fieldOfViewMillidegrees": field,
                          "audioPCMUnchanged": true, "audioSHA256": SystemPhotos.hash(pcm.data)]) { _, next in next }
            if saveToPhotos {
                report.merge(try await saveAndVerify(movie, source: content, hash: hash, samples: video.frames.count, directory: directory)) {
                    _, next in next
                }
                try await pcm.verify(in: directory.appending(path: "photos-original.mov"))
                report["libraryAudioPCMUnchanged"] = true
            }
        } catch {
            report["failure"] = String(describing: error)
        }
        return report
    }

    static func run(pair: UUID, command: UUID) async -> [String: Any] {
        var report: [String: Any] = [
            "stage": "native_spatial_video_codec", "pair": pair.uuidString, "commandID": command.uuidString,
            "codecAdvertised": VTIsStereoMVHEVCEncodeSupported(),
            "decoderAdvertised": VTIsStereoMVHEVCDecodeSupported(),
            "input": "rectifiedStillRepeatedAt30FPS"
        ]
        do {
            let sources = URL.documentsDirectory.appending(path: "StereoPairs").appending(path: pair.uuidString)
            let images = try StereoRectification.rectify(pair: pair, at: sources)
            guard images.metrics.accepted else { throw Failure.rejectedPair }
            let directory = URL.documentsDirectory.appending(path: "SpatialVideoProbes").appending(path: command.uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let movie = directory.appending(path: "stereo.mov")
            let samples = 18
            let context = CIContext()
            try await encode(Array(repeating: (images.left, images.right), count: samples), baseline: images.baseline,
                             field: fieldOfView(images), audio: nil, at: movie, context: context)
            report["encoded"] = true
            report["videoSHA256"] = SystemPhotos.hash(try Data(contentsOf: movie))
            let readback = try await decode(movie, samples: samples)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            for (label, original, decoded) in [("left", images.left, readback.first.left), ("right", images.right, readback.first.right)] {
                try context.writePNGRepresentation(of: CIImage(cgImage: original), to: directory.appending(path: label + "-source.png"),
                                                   format: .RGBA8, colorSpace: space)
                try context.writePNGRepresentation(of: decoded, to: directory.appending(path: label + "-decoded.png"),
                                                   format: .RGBA8, colorSpace: space)
            }
            report["decodedStereoFrames"] = samples
            report["width"] = images.left.width
            report["height"] = images.left.height
            report["baselineMicrometers"] = Int((images.baseline * 1_000).rounded())
            report["fieldOfViewMillidegrees"] = fieldOfView(images)
        } catch {
            report["failure"] = String(describing: error)
        }
        return report
    }

    static func verifyComputerMovie(command: UUID, hash: String, samples: Int, saveToPhotos: Bool) async -> [String: Any] {
        var report: [String: Any] = ["stage": saveToPhotos ? "spatial_video_library_readback" : "computer_spatial_video_readback",
                                     "commandID": command.uuidString]
        do {
            let directory = URL.documentsDirectory.appending(path: "SpatialVideoProbes").appending(path: command.uuidString)
            let movie = directory.appending(path: "computer.mov")
            let size = try movie.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 8 * 1024 * 1024 else { throw Failure.changedInput }
            let source = try Data(contentsOf: movie)
            guard source.count == size, SystemPhotos.hash(source) == hash else { throw Failure.changedInput }
            let input = directory.appending(path: "Palette-Spatial-" + String(hash.prefix(12)) + ".mov")
            try source.write(to: input, options: .atomic)
            defer { try? FileManager.default.removeItem(at: input) }
            let decoded = try await decode(input, samples: samples)
            let context = CIContext()
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            for (name, image) in [("left-decoded", decoded.first.left), ("right-decoded", decoded.first.right),
                                  ("left-last-decoded", decoded.last.left), ("right-last-decoded", decoded.last.right)] {
                let output = directory.appending(path: name + ".png")
                try context.writePNGRepresentation(of: image, to: output, format: .RGBA8, colorSpace: space)
            }
            report["videoSHA256"] = hash
            report["decodedStereoFrames"] = samples
            report["width"] = Int(decoded.first.left.extent.width)
            report["height"] = Int(decoded.first.left.extent.height)
            if saveToPhotos {
                let evidence = try await saveAndVerify(input, source: source, hash: hash, samples: samples, directory: directory)
                report.merge(evidence) { _, verified in verified }
            }
        } catch {
            report["failure"] = String(describing: error)
        }
        return report
    }

    @MainActor
    private static func saveAndVerify(_ movie: URL, source: Data, hash: String, samples: Int,
                                      directory: URL) async throws -> [String: Any] {
        guard saving.insert(hash).inserted else { throw Failure.libraryBusy }
        defer { saving.remove(hash) }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw PhotoStoreError.photosAccessDenied }
        let receipts = URL.documentsDirectory.appending(path: "SpatialVideoLibrary")
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        let receipt = receipts.appending(path: hash + ".txt")
        let reuse = FileManager.default.fileExists(atPath: receipt.path)
        let identifier: String
        if reuse {
            identifier = try String(contentsOf: receipt, encoding: .utf8)
        } else {
            identifier = try await SystemPhotos.saveMovie(movie)
            try identifier.write(to: receipt, atomically: true, encoding: .utf8)
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        while asset?.mediaSubtypes.contains(.spatialMedia) != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(400))
            asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        }
        guard let asset, asset.mediaType == .video,
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }) else {
            throw Failure.libraryAsset
        }
        let original = directory.appending(path: "photos-original.mov")
        try await SystemPhotos.writeResource(resource, to: original, allowNetwork: false)
        guard try Data(contentsOf: original) == source else { throw Failure.libraryOriginal }
        _ = try await decode(original, samples: samples)

        let playback = await SystemPhotos.video(asset)
        let ready = (try? await playback?.load(.isPlayable)) == true
        let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumSpatial, options: nil).firstObject
        let inSpatialAlbum = album.map { PHAsset.fetchAssets(in: $0, options: nil).index(of: asset) != NSNotFound }
        var report: [String: Any] = ["assetToken": SystemPhotos.token(identifier), "reusedExistingAsset": reuse,
                                     "sameOriginalBytes": true, "libraryDecodedStereoFrames": samples,
                                     "spatialSubtype": asset.mediaSubtypes.contains(.spatialMedia),
                                     "libraryAssetPlayable": ready, "durationSeconds": asset.duration]
        if let inSpatialAlbum { report["inSpatialAlbum"] = inSpatialAlbum }
        return report
    }

    private static func fieldOfView(_ images: StereoRectification.Result) -> UInt32 {
        UInt32((2 * atan(Double(images.left.width) / (2 * images.intrinsics[0])) * 180_000 / .pi).rounded())
    }

    private static func encode(_ frames: [(left: CGImage, right: CGImage)], baseline: Double, field: UInt32,
                               audio: SpatialVideoPCM?, at movie: URL, context: CIContext) async throws {
        guard let first = frames.first else { throw Failure.frameCount }
        let width = first.left.width, height = first.left.height
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let compression: [String: Any] = [
            kVTCompressionPropertyKey_MVHEVCVideoLayerIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCViewIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs as String: [0, 1],
            kVTCompressionPropertyKey_HasLeftStereoEyeView as String: true,
            kVTCompressionPropertyKey_HasRightStereoEyeView as String: true,
            kVTCompressionPropertyKey_ProjectionKind as String: kCMFormatDescriptionProjectionKind_Rectilinear,
            kVTCompressionPropertyKey_StereoCameraBaseline as String: UInt32((baseline * 1_000).rounded()),
            kVTCompressionPropertyKey_HorizontalFieldOfView as String: field,
            kVTCompressionPropertyKey_HorizontalDisparityAdjustment as String: Int32(0)
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression
        ]
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw Failure.writerSettings }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        guard writer.canAdd(input) else { throw Failure.writerInput }
        let adaptor = AVAssetWriterInputTaggedPixelBufferGroupAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
        writer.add(input)
        let audioInput: AVAssetWriterInput?
        if let audio {
            let track = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audio.format)
            guard writer.canAdd(track) else { throw Failure.writerInput }
            writer.add(track)
            audioInput = track
        } else { audioInput = nil }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        guard writer.startWriting() else { throw writer.error ?? Failure.writerStart }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw Failure.bufferPool }

        func pixels(_ image: CGImage) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
                  let buffer else { throw Failure.bufferAllocation }
            let source = CIImage(cgImage: image)
            context.render(source, to: buffer, bounds: source.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return buffer
        }
        // A compressor may buffer more than one audio queue of frames before
        // returning its first picture. Never wait on one input while the other
        // can advance. Each track keeps its own timestamp and completion.
        var cursor = SpatialWriterCursor(count: frames.count, sound: audio != nil)
        var lastProgress = ContinuousClock.now
        while !cursor.finished {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? Failure.append }
            let work = cursor.ready(video: cursor.video < frames.count && input.isReadyForMoreMediaData,
                                    audio: cursor.audio < frames.count && audioInput?.isReadyForMoreMediaData == true)
            if !work.video && !work.audio {
                guard ContinuousClock.now < lastProgress.advanced(by: .seconds(4)) else {
                    NativeLabLog.write(["stage": "spatial_writer_stall", "videoFrames": cursor.video,
                                        "audioPackets": cursor.audio, "total": frames.count])
                    throw Failure.writerBackpressure
                }
                try await Task.sleep(for: .milliseconds(5))
                continue
            }
            var progressed = false
            if work.video {
                let pair = frames[cursor.video]
                let views = try autoreleasepool {
                    [CMTaggedBuffer(tags: [.videoLayerID(0), .stereoView(.leftEye)], buffer: .pixelBuffer(try pixels(pair.left))),
                     CMTaggedBuffer(tags: [.videoLayerID(1), .stereoView(.rightEye)], buffer: .pixelBuffer(try pixels(pair.right)))]
                }
                let pts = CMTime(value: Int64(cursor.video), timescale: 30)
                guard adaptor.appendTaggedBuffers(views, withPresentationTime: pts) else { throw writer.error ?? Failure.append }
                progressed = true
                if cursor.advanceVideo() { input.markAsFinished() }
            }
            if work.audio, let audio, let audioInput, audioInput.isReadyForMoreMediaData {
                guard try audioInput.append(audio.sampleBuffer(forVideoFrame: cursor.audio)) else { throw writer.error ?? Failure.append }
                progressed = true
                if cursor.advanceAudio() { audioInput.markAsFinished() }
            }
            if progressed { lastProgress = ContinuousClock.now }
        }
        if audio != nil { writer.endSession(atSourceTime: CMTime(value: Int64(frames.count), timescale: 30)) }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.writerFinish }
    }

    private static func decode(_ movie: URL, samples: Int) async throws -> DecodedClip {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaCharacteristic: .containsStereoMultiviewVideo).first
        else { throw Failure.stereoTrack }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVVideoDecompressionPropertiesKey: [kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0, 1]]
        ])
        guard reader.canAdd(output) else { throw Failure.reader }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.reader }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var first: Eyes?
        var last: Eyes?
        var frames = 0
        while let sample = output.copyNextSampleBuffer() {
            guard frames < samples else { throw Failure.frameCount }
            guard CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: Int64(frames), timescale: 30)) == 0
            else { throw Failure.frameTimes }
            guard let buffers = sample.taggedBuffers, buffers.count == 2,
                  let left = buffers.first(where: { $0.tags.contains(.stereoView(.leftEye)) && $0.tags.contains(.videoLayerID(0)) }),
                  let right = buffers.first(where: { $0.tags.contains(.stereoView(.rightEye)) && $0.tags.contains(.videoLayerID(1)) }),
                  case let .pixelBuffer(l) = left.buffer, case let .pixelBuffer(r) = right.buffer,
                  CVPixelBufferGetWidth(l) == CVPixelBufferGetWidth(r),
                  CVPixelBufferGetHeight(l) == CVPixelBufferGetHeight(r) else { throw Failure.eyeTags }
            if frames == 0 { first = (CIImage(cvPixelBuffer: l), CIImage(cvPixelBuffer: r)) }
            if frames == samples - 1 { last = (CIImage(cvPixelBuffer: l), CIImage(cvPixelBuffer: r)) }
            frames += 1
        }
        guard reader.status == .completed, frames == samples, let first, let last else { throw reader.error ?? Failure.frameCount }
        return (first, last)
    }
}

/// Audio packet i covers the same time interval as picture i, even if written later.
struct SpatialWriterCursor {
    let count: Int
    private(set) var audio: Int
    private(set) var video = 0
    init(count: Int, sound: Bool) {
        self.count = count
        self.audio = sound ? 0 : count
    }
    var finished: Bool { video == count && audio == count }
    func ready(video videoReady: Bool, audio audioReady: Bool) -> (video: Bool, audio: Bool) {
        (video < count && videoReady, audio < count && audioReady)
    }
    mutating func advanceVideo() -> Bool { video += 1; return video == count }
    mutating func advanceAudio() -> Bool { audio += 1; return audio == count }
}

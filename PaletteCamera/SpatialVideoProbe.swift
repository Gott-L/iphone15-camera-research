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
        case libraryBusy, libraryAsset, libraryOriginal
    }

    private typealias Eyes = (left: CIImage, right: CIImage)
    private typealias DecodedClip = (first: Eyes, last: Eyes)
    @MainActor private static var saving = Set<String>()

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
            try await encode(images, at: movie, samples: samples, context: context)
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

    private static func encode(_ images: StereoRectification.Result, at movie: URL, samples: Int, context: CIContext) async throws {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: images.left.width,
            kCVPixelBufferHeightKey as String: images.left.height
        ]
        let compression: [String: Any] = [
            kVTCompressionPropertyKey_MVHEVCVideoLayerIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCViewIDs as String: [0, 1],
            kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs as String: [0, 1],
            kVTCompressionPropertyKey_HasLeftStereoEyeView as String: true,
            kVTCompressionPropertyKey_HasRightStereoEyeView as String: true,
            kVTCompressionPropertyKey_ProjectionKind as String: kCMFormatDescriptionProjectionKind_Rectilinear,
            kVTCompressionPropertyKey_StereoCameraBaseline as String: UInt32((images.baseline * 1_000).rounded()),
            kVTCompressionPropertyKey_HorizontalFieldOfView as String: fieldOfView(images),
            kVTCompressionPropertyKey_HorizontalDisparityAdjustment as String: Int32(0)
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: images.left.width, AVVideoHeightKey: images.left.height,
            AVVideoCompressionPropertiesKey: compression
        ]
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw Failure.writerSettings }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        guard writer.canAdd(input) else { throw Failure.writerInput }
        let adaptor = AVAssetWriterInputTaggedPixelBufferGroupAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
        writer.add(input)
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
        let left = try pixels(images.left)
        let right = try pixels(images.right)
        let views = [
            CMTaggedBuffer(tags: [.videoLayerID(0), .stereoView(.leftEye)], buffer: .pixelBuffer(left)),
            CMTaggedBuffer(tags: [.videoLayerID(1), .stereoView(.rightEye)], buffer: .pixelBuffer(right))
        ]
        for frame in 0..<samples {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? Failure.append }
                guard ContinuousClock.now < deadline else { throw Failure.writerBackpressure }
                try await Task.sleep(for: .milliseconds(5))
            }
            let pts = CMTime(value: Int64(frame), timescale: 30)
            guard adaptor.appendTaggedBuffers(views, withPresentationTime: pts) else { throw writer.error ?? Failure.append }
        }
        input.markAsFinished()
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

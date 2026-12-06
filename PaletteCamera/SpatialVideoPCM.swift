import AVFoundation

/// Packetizes the captured PCM without changing its bytes or sample clock.
struct SpatialVideoPCM {
    struct Capture: Decodable {
        let pcmFormat: String
        let sampleRate, channels, samplesPerChannel: Int
        let sha256: String
    }

    enum Failure: LocalizedError {
        case format, buffer, changedSamples
        case readback(String)

        var errorDescription: String? {
            switch self {
            case .format: return "原声数据格式不匹配"
            case .buffer: return "无法封装原声采样"
            case .changedSamples: return "视频原声回读校验未通过"
            case .readback(let reason): return "视频原声回读校验未通过（" + reason + "）"
            }
        }
    }

    let data: Data
    let format: CMAudioFormatDescription
    private let capture: Capture
    private let bytesPerFrame: Int

    init(_ capture: Capture, bytes: Data, videoFrames: Int) throws {
        guard let length = SpatialClipLength.allCases.first(where: { $0.frameCount == videoFrames }),
              (8_000...192_000).contains(capture.sampleRate), (1...8).contains(capture.channels),
              capture.samplesPerChannel == capture.sampleRate * length.rawValue else { throw Failure.format }
        let bits: UInt32
        let flags: AudioFormatFlags
        switch capture.pcmFormat {
        case "s16le": bits = 16; flags = kAudioFormatFlagIsSignedInteger
        case "s32le": bits = 32; flags = kAudioFormatFlagIsSignedInteger
        case "f32le": bits = 32; flags = kAudioFormatFlagIsFloat
        default: throw Failure.format
        }
        let stride = UInt32(capture.channels) * bits / 8
        guard bytes.count == capture.samplesPerChannel * Int(stride),
              SystemPhotos.hash(bytes) == capture.sha256 else { throw Failure.changedSamples }
        var stream = AudioStreamBasicDescription(mSampleRate: Double(capture.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags | kAudioFormatFlagIsPacked, mBytesPerPacket: stride, mFramesPerPacket: 1,
            mBytesPerFrame: stride, mChannelsPerFrame: UInt32(capture.channels), mBitsPerChannel: bits, mReserved: 0)
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &stream,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &description)
        guard status == noErr, let description else { throw Failure.format }
        self.capture = capture
        data = bytes
        format = description
        bytesPerFrame = Int(stride)
    }

    func sampleBuffer(forVideoFrame frame: Int) throws -> CMSampleBuffer {
        let begin = frame * capture.sampleRate / 30
        let end = (frame + 1) * capture.sampleRate / 30
        let count = end - begin
        let length = count * bytesPerFrame
        var storage: CMBlockBuffer?
        guard end <= capture.samplesPerChannel, CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
            memoryBlock: nil, blockLength: length, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &storage) == noErr, let storage else { throw Failure.buffer }
        let status = data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!.advanced(by: begin * bytesPerFrame),
                                          blockBuffer: storage, offsetIntoDestination: 0, dataLength: length)
        }
        var sample: CMSampleBuffer?
        let pts = CMTime(value: Int64(begin), timescale: Int32(capture.sampleRate))
        guard status == noErr, CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault,
            dataBuffer: storage, formatDescription: format, sampleCount: count, presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sample) == noErr, let sample else { throw Failure.buffer }
        return sample
    }

    func verify(in movie: URL) async throws {
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first else { throw Failure.readback("audioTrackCount") }
        let sampleClock = CMTimeScale(capture.sampleRate)
        let timeRange = try await track.load(.timeRange)
        let expectedDuration = CMTime(value: Int64(capture.samplesPerChannel), timescale: sampleClock)
        guard CMTimeCompare(timeRange.start, .zero) == 0, CMTimeCompare(timeRange.duration, expectedDuration) == 0
        else { throw Failure.readback("trackTimeRange") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: capture.sampleRate,
            AVNumberOfChannelsKey: capture.channels,
            AVLinearPCMBitDepthKey: 8 * bytesPerFrame / capture.channels,
            AVLinearPCMIsFloatKey: capture.pcmFormat == "f32le",
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Failure.readback("output") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.readback("readerStart") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var recovered = Data()
        var frames = 0
        while let sample = output.copyNextSampleBuffer() {
            let pts = sample.presentationTimeStamp.convertScale(sampleClock, method: .roundHalfAwayFromZero)
            let count = sample.numSamples
            guard pts.isNumeric, pts.value == Int64(frames) else {
                throw Failure.readback("packetTime expected=" + String(frames) + " decoded=" + String(pts.value))
            }
            guard count > 0, frames + count <= capture.samplesPerChannel, let block = sample.dataBuffer,
                  CMBlockBufferGetDataLength(block) == count * bytesPerFrame else { throw Failure.readback("packetSize") }
            var chunk = Data(count: count * bytesPerFrame)
            let status = chunk.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
            }
            guard status == noErr else { throw Failure.readback("packetCopy") }
            recovered.append(chunk)
            frames += count
        }
        guard reader.status == .completed, frames == capture.samplesPerChannel
        else { throw reader.error ?? Failure.readback("decodedFrameCount=" + String(frames)) }
        guard recovered == data else { throw Failure.readback("decodedPCMBytes") }
    }
}

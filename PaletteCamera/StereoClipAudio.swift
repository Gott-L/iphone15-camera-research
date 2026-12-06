import AVFoundation

/// Keeps original interleaved PCM and anchors the exported excerpt to the camera timestamps.
struct StereoClipAudio {
    enum Failure: LocalizedError {
        case format, timestamp, coverage

        var errorDescription: String? {
            switch self {
            case .format: return "麦克风未返回可保存的原始 PCM 音频"
            case .timestamp: return "麦克风录音的时间戳不连续"
            case .coverage: return "麦克风录音没有覆盖完整的双摄片段"
            }
        }
    }

    private struct Format: Equatable {
        let sampleRate, channels, bytesPerFrame: Int
        let ffmpegPCM: String

        init(_ sample: CMSampleBuffer) throws {
            guard let description = CMSampleBufferGetFormatDescription(sample),
                  let format = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { throw Failure.format }
            let asbd = format.pointee
            let channels = Int(asbd.mChannelsPerFrame)
            let bits = Int(asbd.mBitsPerChannel)
            let rawFlags = asbd.mFormatFlags
            guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate.isFinite, (8_000...192_000).contains(asbd.mSampleRate),
                  asbd.mSampleRate.rounded() == asbd.mSampleRate, (1...8).contains(channels),
                  rawFlags & kAudioFormatFlagIsBigEndian == 0,
                  channels == 1 || rawFlags & kAudioFormatFlagIsNonInterleaved == 0,
                  Int(asbd.mBytesPerFrame) == channels * (bits / 8) else { throw Failure.format }
            switch (rawFlags & kAudioFormatFlagIsFloat != 0, bits) {
            case (true, 32): ffmpegPCM = "f32le"
            case (false, 16) where rawFlags & kAudioFormatFlagIsSignedInteger != 0: ffmpegPCM = "s16le"
            case (false, 32) where rawFlags & kAudioFormatFlagIsSignedInteger != 0: ffmpegPCM = "s32le"
            default: throw Failure.format
            }
            self.sampleRate = Int(asbd.mSampleRate)
            self.channels = channels
            bytesPerFrame = Int(asbd.mBytesPerFrame)
        }
    }

    private struct Packet {
        let start: Double
        let frames: Int
        let bytes: Data

        func end(rate: Int) -> Double { start + Double(frames) / Double(rate) }
    }

    private var format: Format?
    private var packets: [Packet] = []
    private let historySeconds: Double

    init(historySeconds: Double) {
        self.historySeconds = historySeconds
    }

    mutating func append(_ sample: CMSampleBuffer) throws {
        let format = try Format(sample)
        guard self.format == nil || format == self.format else { throw Failure.format }
        let frames = CMSampleBufferGetNumSamples(sample)
        let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard start.isFinite, frames > 0, frames <= format.sampleRate / 2,
              packets.last.map({ start > $0.start }) ?? true else { throw Failure.timestamp }
        var bytes = Data(count: frames * format.bytesPerFrame)
        guard let buffer = CMSampleBufferGetDataBuffer(sample),
              CMBlockBufferGetDataLength(buffer) == bytes.count else { throw Failure.format }
        let copied = bytes.withUnsafeMutableBytes { dest -> OSStatus in
            guard let address = dest.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: dest.count, destination: address)
        }
        guard copied == noErr else { throw Failure.format }
        packets.append(Packet(start: start, frames: frames, bytes: bytes))
        packets.removeAll { $0.end(rate: format.sampleRate) < start - historySeconds }
        self.format = format
    }

    func covers(end: Double) -> Bool {
        guard let format, let last = packets.last else { return false }
        return last.end(rate: format.sampleRate) >= end
    }

    func export(start: Double, end: Double, to url: URL) throws -> [String: Any] {
        guard let format, covers(end: end) else { throw Failure.coverage }
        let relevant = packets.filter { $0.end(rate: format.sampleRate) > start && $0.start < end }
        guard let first = relevant.first else { throw Failure.coverage }
        let rate = Double(format.sampleRate)
        let offset = Int(((start - first.start) * rate).rounded())
        let frameCount = Int(((end - start) * rate).rounded())
        guard offset >= 0, frameCount > 0 else { throw Failure.coverage }
        var continuous = Data()
        var frames = 0
        var maxTimestampError = 0.0
        for packet in relevant {
            let error = abs((packet.start - first.start) * rate - Double(frames))
            maxTimestampError = max(maxTimestampError, error)
            guard error <= 2 else { throw Failure.timestamp }
            continuous.append(packet.bytes)
            frames += packet.frames
        }
        guard offset + frameCount <= frames else { throw Failure.coverage }
        let from = offset * format.bytesPerFrame
        let audio = continuous.subdata(in: from..<(from + frameCount * format.bytesPerFrame))
        try audio.write(to: url, options: .atomic)
        return ["file": url.lastPathComponent, "pcmFormat": format.ffmpegPCM, "sampleRate": format.sampleRate,
                "channels": format.channels, "samplesPerChannel": frameCount, "sha256": SystemPhotos.hash(audio),
                "videoStartSeconds": start, "firstAudioSampleSeconds": first.start + Double(offset) / rate,
                "maximumPacketTimestampErrorSamples": maxTimestampError]
    }
}

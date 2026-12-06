import AVFoundation
import CoreImage
import simd

enum SpatialClipLength: Int, CaseIterable {
    case one = 1
    case three = 3

    var frameCount: Int { rawValue * 30 }
}

/// Captures one synchronized rear pair for rectification. Files stay in the app's lab directory.
final class StereoPairCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum Mode {
        case single, timing, clip, clipWithAudio

        var writesClip: Bool { self == .clip || self == .clipWithAudio }
    }

    static let shared = StereoPairCapture()
    private let queue = DispatchQueue(label: "local.palette.stereopair")
    private var session: AVCaptureMultiCamSession?
    private var buffers = [[CMSampleBuffer](), [CMSampleBuffer]()]
    private var received = [0, 0]
    private var closestSkew = Double.infinity
    private var outputs: [AVCaptureVideoDataOutput] = []
    private var audioOutput: AVCaptureAudioDataOutput?
    private var clipAudio: StereoClipAudio?
    private var audioWindow: (start: Double, end: Double)?
    private var devices: [AVCaptureDevice] = []
    private var extrinsic = [Float]()
    private var requestID: UUID?
    private var didFinish: (@Sendable (Bool) -> Void)?
    private var mode = Mode.single
    private var discardedFrames = [0, 0]
    private var sequenceTimes: [[Double]] = []
    private var firstFrames: [CMSampleBuffer]?
    private var clipFrames: [[ClipFrame]] = []
    private var phaseAttempts: [[String: Any]] = []
    private var phaseMisses = 0
    private var ultraRate = 30
    private static let maxClipSkew = 0.004
    private var clipLength = SpatialClipLength.one
    private var previous: [(AVCaptureDevice, AVCaptureDevice.Format, CMTime, CMTime)] = []
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    func capture(mode: Mode = .single, id: UUID = UUID(), length: SpatialClipLength = .one,
                 didFinish: (@Sendable (Bool) -> Void)? = nil) {
        queue.async {
            guard self.requestID == nil else { didFinish?(false); return }
            self.requestID = id
            self.mode = mode
            self.clipLength = length
            self.didFinish = didFinish
            do { try self.start() } catch { self.fail(error.localizedDescription); return }
            let seconds = mode.writesClip ? (length == .three ? 20 : 10) : 10
            self.queue.asyncAfter(deadline: .now() + .seconds(seconds)) {
                if self.requestID == id { self.fail("双摄未及时返回可用的同步帧") }
            }
        }
    }

    private func start(maximumUltraFPS: Int = 30) throws {
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera],
                                                         mediaType: .video, position: .back)
        guard let wide = discovery.devices.first(where: { $0.deviceType == .builtInWideAngleCamera }),
              let ultra = discovery.devices.first(where: { $0.deviceType == .builtInUltraWideCamera }),
              discovery.supportedMultiCamDeviceSets.contains(where: { $0.contains(wide) && $0.contains(ultra) }) else {
            throw Failure("当前系统未开放后置主摄和超广角同时采样")
        }
        devices = [wide, ultra]
        if let data = AVCaptureDevice.extrinsicMatrix(from: wide, to: ultra),
           data.count == MemoryLayout<simd_float4x3>.size {
            let matrix = data.withUnsafeBytes { $0.loadUnaligned(as: simd_float4x3.self) }
            extrinsic = (0..<4).flatMap { c in (0..<3).map { r in matrix[c][r] } }
        }
        let capture = AVCaptureMultiCamSession()
        ultraRate = 30
        session = capture
        capture.beginConfiguration()
        do {
            for device in devices {
                func formats(at rate: Double) -> [AVCaptureDevice.Format] {
                    device.formats.filter {
                        let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                        return $0.isMultiCamSupported && d.width >= 1280 && d.width <= 1920 && d.width * 9 == d.height * 16 &&
                            $0.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= rate && $0.maxFrameRate >= rate }
                    }
                }
                let rates = device === ultra ? [120, 60, 30].filter { $0 <= maximumUltraFPS } : [30]
                var selected: (AVCaptureDevice.Format, Int)?
                for rate in rates {
                    if let format = formats(at: Double(rate)).min(by: {
                        CMVideoFormatDescriptionGetDimensions($0.formatDescription).width <
                            CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
                    }) {
                        selected = (format, rate)
                        break
                    }
                }
                guard let (format, rate) = selected else { throw Failure("镜头未提供适用的双摄视频格式") }
                if device === ultra { ultraRate = rate }
                let input = try AVCaptureDeviceInput(device: device)
                guard capture.canAddInput(input) else { throw Failure("无法添加双摄输入") }
                capture.addInputWithNoConnections(input)
                try device.lockForConfiguration()
                previous.append((device, device.activeFormat, device.activeVideoMinFrameDuration, device.activeVideoMaxFrameDuration))
                device.activeFormat = format
                let duration = CMTime(value: 1, timescale: Int32(rate))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
                device.unlockForConfiguration()
                input.videoMinFrameDurationOverride = duration
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                guard capture.canAddOutput(output), let port = input.ports.first(where: { $0.mediaType == .video })
                else { throw Failure("无法添加双摄帧输出") }
                capture.addOutputWithNoConnections(output)
                let connection = AVCaptureConnection(inputPorts: [port], output: output)
                guard capture.canAddConnection(connection) else { throw Failure("无法同时连接两枚镜头") }
                capture.addConnection(connection)
                if mode.writesClip {
                    let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    guard output.availableVideoPixelFormatTypes.contains(format) else { throw Failure("双摄无法输出录像像素格式") }
                    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
                }
                if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
                if connection.isCameraIntrinsicMatrixDeliverySupported { connection.isCameraIntrinsicMatrixDeliveryEnabled = true }
                outputs.append(output)
                output.setSampleBufferDelegate(self, queue: queue)
            }
            if mode == .clipWithAudio { try attachMicrophone(to: capture) }
        } catch { capture.commitConfiguration(); throw error }
        capture.commitConfiguration()
        if ultraRate > 30, capture.hardwareCost > 1 {
            let fallback = ultraRate == 120 ? 60 : 30
            releaseSession()
            try start(maximumUltraFPS: fallback)
            return
        }
        guard capture.hardwareCost <= 1 else { throw Failure("所选双摄格式超出硬件预算") }
        capture.startRunning()
        guard capture.isRunning else { throw Failure("双摄会话未启动") }
    }

    private func attachMicrophone(to capture: AVCaptureMultiCamSession) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw Failure("麦克风权限尚未开启") }
        guard let microphone = AVCaptureDevice.default(for: .audio) else { throw Failure("没有可用的麦克风") }
        let input = try AVCaptureDeviceInput(device: microphone)
        let output = AVCaptureAudioDataOutput()
        guard capture.canAddInput(input), let port = input.ports.first(where: { $0.mediaType == .audio }) else {
            throw Failure("双摄会话无法添加麦克风")
        }
        capture.addInputWithNoConnections(input)
        guard capture.canAddOutput(output) else { throw Failure("双摄会话无法输出麦克风音频") }
        capture.addOutputWithNoConnections(output)
        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard capture.canAddConnection(connection) else { throw Failure("双摄会话无法连接麦克风") }
        capture.addConnection(connection)
        clipAudio = StereoClipAudio(historySeconds: Double(clipLength.rawValue + 1))
        audioOutput = output
        output.setSampleBufferDelegate(self, queue: queue)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let id = requestID else { return }
        if output === audioOutput {
            do {
                try clipAudio?.append(sampleBuffer)
                if let audioWindow, clipAudio?.covers(end: audioWindow.end) == true { finishClip(id: id) }
            } catch { fail(error.localizedDescription) }
            return
        }
        guard audioWindow == nil, let index = outputs.firstIndex(where: { $0 === output }),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard time.isFinite else { return }
        received[index] += 1
        buffers[index].append(sampleBuffer)
        if buffers[index].count > 3 {
            buffers[index].removeFirst()
            discardedFrames[index] += 1
        }
        if mode.writesClip {
            pairClipFrames(id: id)
            return
        }
        func skew(_ other: CMSampleBuffer) -> Double { abs(CMSampleBufferGetPresentationTimeStamp(other).seconds - time) }
        guard let nearest = buffers[1-index].min(by: { skew($0) < skew($1) }) else { return }
        closestSkew = min(closestSkew, skew(nearest))
        guard received.min() ?? 0 >= 10, skew(nearest) <= 1.0 / 60 else { return }
        let frames = index == 0 ? [sampleBuffer, nearest] : [nearest, sampleBuffer]
        if mode != .single {
            appendSequence(frames, id: id)
            return
        }
        let folder = URL.documentsDirectory.appending(path: "StereoPairs").appending(path: id.uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var report = try saveFrames(frames, at: folder, context: CIContext())
            report["stage"] = "stereo_pair_capture"
            report["pair"] = id.uuidString
            try JSONSerialization.data(withJSONObject: report).write(to: folder.appending(path: "pair.json"), options: .atomic)
            NativeLabLog.write(report)
            stop()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            fail(error.localizedDescription)
        }
    }

    private func pairClipFrames(id: UUID) {
        guard (received.min() ?? 0) >= 10 else { return }
        func pts(_ sample: CMSampleBuffer) -> Double { CMSampleBufferGetPresentationTimeStamp(sample).seconds }
        while audioWindow == nil, let anchor = buffers[0].first, let lastUltra = buffers[1].last,
              pts(lastUltra) >= pts(anchor) {
            let anchorTime = pts(anchor)
            // Wait for the next ultra-wide frame so the match can use either side of the main-camera timestamp.
            let nearest = buffers[1].min { abs(pts($0) - anchorTime) < abs(pts($1) - anchorTime) }!
            let delta = abs(pts(nearest) - anchorTime)
            closestSkew = min(closestSkew, delta)
            if delta <= Self.maxClipSkew {
                appendSequence([anchor, nearest], id: id)
                return
            }
            buffers[0].removeFirst()
            discardedFrames[0] += 1
            phaseMisses += 1
            if phaseMisses >= 6 || !sequenceTimes.isEmpty {
                retryClipPhase()
                return
            }
        }
    }

    private func appendSequence(_ frames: [CMSampleBuffer], id: UUID) {
        let times = frames.map { CMSampleBufferGetPresentationTimeStamp($0).seconds }
        guard sequenceTimes.last.map({ times[0] > $0[0] && times[1] > $0[1] }) ?? true else { return }
        if mode.writesClip, let previous = sequenceTimes.last,
           zip(times, previous).contains(where: { $0.0 - $0.1 > 0.05 }) {
            retryClipPhase()
            return
        }
        for lens in buffers.indices {
            let count = buffers[lens].count
            buffers[lens].removeAll { CMSampleBufferGetPresentationTimeStamp($0).seconds <= times[lens] }
            discardedFrames[lens] += count - buffers[lens].count - 1
        }
        sequenceTimes.append(times)
        if mode.writesClip {
            appendClipPixels(frames, id: id)
            return
        }
        if firstFrames == nil { firstFrames = frames }
        guard sequenceTimes.count == 30, let firstFrames else { return }
        let folder = URL.documentsDirectory.appending(path: "StereoVideoSequences").appending(path: id.uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let context = CIContext()
            let endpoints = try [("first", firstFrames), ("last", frames)].map { label, pair in
                let directory = folder.appending(path: label)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                return try saveFrames(pair, at: directory, context: context)
            }
            let report: [String: Any] = ["stage": "stereo_video_sequence", "pair": id.uuidString,
                                         "ptsSeconds": sequenceTimes, "discardedFrames": discardedFrames,
                                         "receivedFrames": received,
                                         "endpoints": endpoints]
            try JSONSerialization.data(withJSONObject: report).write(to: folder.appending(path: "sequence.json"), options: .atomic)
            NativeLabLog.write(report)
            stop()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            fail(error.localizedDescription)
        }
    }

    private func retryClipPhase() {
        rememberPhase()
        let count = phaseAttempts.count
        let isLong = clipLength == .three
        guard count < (isLong ? 9 : 5), let id = requestID else {
            fail("多次启动后，双摄仍未达到空间视频的时间差要求")
            return
        }
        releaseSession()
        resetSamples()
        if isLong {
            // Avoid repeating the same restart phase. Alternate normal and faster
            // ultra-wide sampling while retaining the 4 ms bound on every pair.
            let offset = [11, 23, 7, 31][(count - 1) % 4]
            let maximumRate = count.isMultiple(of: 2) ? 120 : 30
            queue.asyncAfter(deadline: .now() + .milliseconds(offset)) {
                guard self.requestID == id else { return }
                self.restartClipPhase(maximumUltraFPS: maximumRate)
            }
        } else {
            restartClipPhase(maximumUltraFPS: count >= 2 ? 60 : 30)
        }
    }

    private func restartClipPhase(maximumUltraFPS: Int) {
        do {
            try start(maximumUltraFPS: maximumUltraFPS)
        } catch {
            guard ultraRate > 30 else { fail(error.localizedDescription); return }
            let fallback = ultraRate == 120 ? 60 : 30
            releaseSession()
            restartClipPhase(maximumUltraFPS: fallback)
        }
    }

    private func rememberPhase() {
        var summary: [String: Any] = ["acceptedPairs": sequenceTimes.count, "phaseMisses": phaseMisses,
                                     "wideSamplingFPS": 30, "ultraSamplingFPS": ultraRate]
        if closestSkew.isFinite { summary["closestSkewMS"] = closestSkew * 1_000 }
        phaseAttempts.append(summary)
    }

    private func appendClipPixels(_ frames: [CMSampleBuffer], id: UUID) {
        do {
            clipFrames.append(try frames.map { try ClipFrame(sample: $0) })
        } catch { fail(error.localizedDescription); return }
        guard clipFrames.count == clipLength.frameCount else { return }
        if mode == .clipWithAudio, let start = sequenceTimes.first {
            let midpoint = (start[0] + start[1]) / 2
            let deadline = midpoint + Double(clipLength.rawValue)
            audioWindow = (midpoint, deadline)
            guard clipAudio?.covers(end: deadline) == true else { return }
        }
        finishClip(id: id)
    }

    private func finishClip(id: UUID) {
        let folder = URL.documentsDirectory.appending(path: "StereoVideoClips").appending(path: id.uuidString)
        do {
            rememberPhase()
            let calibration = extrinsic
            let staged = clipFrames
            releaseSession()
            let context = CIContext(options: [.cacheIntermediates: false])
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let pixels: [[[String: Any]]] = try staged.enumerated().map { index, pair in
                let directory = folder.appending(path: String(format: "%02d", index))
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                return try autoreleasepool {
                    try pair.enumerated().map { lens, frame in
                        let name = lens == 0 ? "wide" : "ultra"
                        try context.writeJPEGRepresentation(of: CIImage(cvPixelBuffer: frame.pixels),
                            to: directory.appending(path: name + ".jpg"), colorSpace: space)
                        return ["lens": name, "width": CVPixelBufferGetWidth(frame.pixels), "height": CVPixelBufferGetHeight(frame.pixels),
                                "ptsSeconds": frame.seconds, "intrinsicsColumnMajor": frame.intrinsics]
                    }
                }
            }
            var report: [String: Any] = ["stage": "stereo_video_clip", "commandID": id.uuidString, "pair": id.uuidString,
                                         "ptsSeconds": sequenceTimes, "frames": pixels, "phaseAttempts": phaseAttempts,
                                         "wideToUltraColumnMajorMM": calibration]
            if let audioWindow, let clipAudio {
                report["audio"] = try clipAudio.export(start: audioWindow.start, end: audioWindow.end,
                                                       to: folder.appending(path: "microphone.pcm"))
            }
            try JSONSerialization.data(withJSONObject: report).write(to: folder.appending(path: "clip.json"), options: .atomic)
            NativeLabLog.write(report)
            stop()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            fail(error.localizedDescription)
        }
    }

    private struct ClipFrame {
        let pixels: CVPixelBuffer
        let seconds: Double
        let intrinsics: [Float]

        init(sample: CMSampleBuffer) throws {
            guard let source = CMSampleBufferGetImageBuffer(sample) else { throw Failure("缺少镜头像素") }
            let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
            var copy: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, CVPixelBufferGetPixelFormatType(source),
                                      attributes, &copy) == kCVReturnSuccess, let copy else { throw Failure("无法复制双摄画面") }
            guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { throw Failure("无法读取双摄画面") }
            defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
            guard CVPixelBufferLockBaseAddress(copy, []) == kCVReturnSuccess else { throw Failure("无法写入双摄画面") }
            defer { CVPixelBufferUnlockBaseAddress(copy, []) }
            let planes = CVPixelBufferGetPlaneCount(source)
            for plane in 0..<max(1, planes) {
                let src = planes == 0 ? CVPixelBufferGetBaseAddress(source) : CVPixelBufferGetBaseAddressOfPlane(source, plane)
                let dst = planes == 0 ? CVPixelBufferGetBaseAddress(copy) : CVPixelBufferGetBaseAddressOfPlane(copy, plane)
                let srcStride = planes == 0 ? CVPixelBufferGetBytesPerRow(source) : CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let dstStride = planes == 0 ? CVPixelBufferGetBytesPerRow(copy) : CVPixelBufferGetBytesPerRowOfPlane(copy, plane)
                let rows = planes == 0 ? height : CVPixelBufferGetHeightOfPlane(source, plane)
                guard let src, let dst else { throw Failure("双摄画面的存储不完整") }
                for row in 0..<rows {
                    dst.advanced(by: row * dstStride).copyMemory(from: src.advanced(by: row * srcStride), byteCount: min(srcStride, dstStride))
                }
            }
            CVBufferPropagateAttachments(source, copy)
            self.pixels = copy
            self.seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            self.intrinsics = StereoPairCapture.intrinsics(of: sample)
        }
    }

    private static func intrinsics(of sample: CMSampleBuffer) -> [Float] {
        guard let data = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                        attachmentModeOut: nil) as? Data, data.count == MemoryLayout<simd_float3x3>.size else { return [] }
        let matrix = data.withUnsafeBytes { $0.loadUnaligned(as: simd_float3x3.self) }
        return (0..<3).flatMap { c in (0..<3).map { r in matrix[c][r] } }
    }

    private func saveFrames(_ frames: [CMSampleBuffer], at folder: URL, context: CIContext) throws -> [String: Any] {
        let times = frames.map { CMSampleBufferGetPresentationTimeStamp($0).seconds }
        let records = try frames.enumerated().map { index, sample -> [String: Any] in
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { throw Failure("缺少镜头像素") }
            let name = index == 0 ? "wide" : "ultra"
            try context.writeJPEGRepresentation(of: CIImage(cvPixelBuffer: buffer), to: folder.appending(path: name + ".jpg"),
                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return ["lens": name, "width": CVPixelBufferGetWidth(buffer), "height": CVPixelBufferGetHeight(buffer),
                    "ptsSeconds": times[index], "intrinsicsColumnMajor": Self.intrinsics(of: sample)]
        }
        return ["frames": records, "wideToUltraColumnMajorMM": extrinsic, "pairSkewMS": abs(times[0] - times[1]) * 1_000]
    }

    private func fail(_ message: String) {
        var diagnostics: [String: Any] = ["stage": "stereo_pair_failed", "reason": message, "framesPerLens": received,
                                         "running": session?.isRunning == true, "interrupted": session?.isInterrupted == true]
        if closestSkew.isFinite { diagnostics["closestSkewMS"] = closestSkew * 1000 }
        if mode != .single {
            diagnostics["stage"] = "stereo_video_sequence_failed"
            diagnostics["acceptedPairs"] = sequenceTimes.count
            diagnostics["discardedFrames"] = discardedFrames
        }
        if mode.writesClip {
            diagnostics["stage"] = "stereo_video_clip_failed"
            diagnostics["commandID"] = requestID?.uuidString
            diagnostics["phaseAttempts"] = phaseAttempts
        }
        NativeLabLog.write(diagnostics)
        stop(success: false)
    }

    private func stop(success: Bool = true) {
        let completion = didFinish
        didFinish = nil
        releaseSession()
        resetSamples()
        requestID = nil
        mode = .single
        phaseAttempts = []
        completion?(success)
    }

    private func releaseSession() {
        for output in outputs { output.setSampleBufferDelegate(nil, queue: nil) }
        audioOutput?.setSampleBufferDelegate(nil, queue: nil)
        session?.stopRunning()
        session = nil
        audioOutput = nil
        for (device, format, minDuration, maxDuration) in previous {
            if (try? device.lockForConfiguration()) != nil {
                device.activeFormat = format
                if minDuration.isNumeric && maxDuration.isNumeric {
                    device.activeVideoMinFrameDuration = minDuration
                    device.activeVideoMaxFrameDuration = maxDuration
                }
                device.unlockForConfiguration()
            }
        }
        outputs = []; devices = []; extrinsic = []; previous = []
    }

    private func resetSamples() {
        buffers = [[], []]; received = [0, 0]; closestSkew = .infinity
        discardedFrames = [0, 0]; sequenceTimes = []; firstFrames = nil
        phaseMisses = 0; clipFrames = []; clipAudio = nil; audioWindow = nil
    }
}

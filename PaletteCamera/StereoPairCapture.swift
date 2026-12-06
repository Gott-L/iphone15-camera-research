import AVFoundation
import CoreImage
import simd

/// Captures one synchronized rear pair for rectification. Files stay in the app's lab directory.
final class StereoPairCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDataOutputSynchronizerDelegate {
    static let shared = StereoPairCapture()
    private let queue = DispatchQueue(label: "local.palette.stereopair")
    private var session: AVCaptureMultiCamSession?
    private var buffers = [[CMSampleBuffer](), [CMSampleBuffer]()]
    private var received = [0, 0]
    private var closestSkew = Double.infinity
    private var outputs: [AVCaptureVideoDataOutput] = []
    private var devices: [AVCaptureDevice] = []
    private var extrinsic = [Float]()
    private var requestID: UUID?
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var wantsSequence = false
    private var syncGroups = 0
    private var rejectedGroups = 0
    private var sequenceTimes: [[Double]] = []
    private var firstFrames: [CMSampleBuffer]?
    private var previous: [(AVCaptureDevice, AVCaptureDevice.Format, CMTime, CMTime)] = []
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    func capture(sequence: Bool = false) {
        queue.async {
            guard self.requestID == nil else { return }
            let id = UUID()
            self.requestID = id
            self.wantsSequence = sequence
            do { try self.start() } catch { self.fail(error.localizedDescription); return }
            self.queue.asyncAfter(deadline: .now() + 10) {
                if self.requestID == id { self.fail("双摄未及时返回可用的同步帧") }
            }
        }
    }

    private func start() throws {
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
        session = capture
        capture.beginConfiguration()
        do {
            for device in devices {
                let candidates = device.formats.filter {
                    let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                    return $0.isMultiCamSupported && d.width >= 1280 && d.width <= 1920 && d.width * 9 == d.height * 16 &&
                        $0.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
                }
                guard let format = candidates.min(by: {
                    CMVideoFormatDescriptionGetDimensions($0.formatDescription).width <
                        CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
                }) else { throw Failure("镜头未提供适用的双摄视频格式") }
                let input = try AVCaptureDeviceInput(device: device)
                guard capture.canAddInput(input) else { throw Failure("无法添加双摄输入") }
                capture.addInputWithNoConnections(input)
                try device.lockForConfiguration()
                previous.append((device, device.activeFormat, device.activeVideoMinFrameDuration, device.activeVideoMaxFrameDuration))
                device.activeFormat = format
                let duration = CMTime(value: 1, timescale: 30)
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
                if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
                if connection.isCameraIntrinsicMatrixDeliverySupported { connection.isCameraIntrinsicMatrixDeliveryEnabled = true }
                outputs.append(output)
                if !wantsSequence { output.setSampleBufferDelegate(self, queue: queue) }
            }
        } catch { capture.commitConfiguration(); throw error }
        capture.commitConfiguration()
        guard capture.hardwareCost <= 1 else { throw Failure("所选双摄格式超出硬件预算") }
        if wantsSequence {
            let synchronizer = AVCaptureDataOutputSynchronizer(dataOutputs: outputs)
            synchronizer.setDelegate(self, queue: queue)
            self.synchronizer = synchronizer
        }
        capture.startRunning()
        guard capture.isRunning else { throw Failure("双摄会话未启动") }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let id = requestID, let index = outputs.firstIndex(where: { $0 === output }),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard time.isFinite else { return }
        received[index] += 1
        buffers[index].append(sampleBuffer)
        if buffers[index].count > 3 { buffers[index].removeFirst() }
        func skew(_ other: CMSampleBuffer) -> Double { abs(CMSampleBufferGetPresentationTimeStamp(other).seconds - time) }
        guard let nearest = buffers[1-index].min(by: { skew($0) < skew($1) }) else { return }
        closestSkew = min(closestSkew, skew(nearest))
        guard received.min() ?? 0 >= 10, skew(nearest) <= 1.0 / 60 else { return }
        let frames = index == 0 ? [sampleBuffer, nearest] : [nearest, sampleBuffer]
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

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        guard self.synchronizer === synchronizer, let id = requestID else { return }
        syncGroups += 1
        if syncGroups <= 10 { return }
        let frames = outputs.compactMap { output -> CMSampleBuffer? in
            guard let sample = collection.synchronizedData(for: output) as? AVCaptureSynchronizedSampleBufferData,
                  !sample.sampleBufferWasDropped, CMSampleBufferGetImageBuffer(sample.sampleBuffer) != nil else { return nil }
            return sample.sampleBuffer
        }
        guard frames.count == 2 else { rejectedGroups += 1; return }
        let times = frames.map { CMSampleBufferGetPresentationTimeStamp($0).seconds }
        guard times.allSatisfy(\.isFinite), abs(times[0] - times[1]) <= 1.0 / 60,
              sequenceTimes.last.map({ times[0] > $0[0] && times[1] > $0[1] }) ?? true
        else { rejectedGroups += 1; return }
        sequenceTimes.append(times)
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
                                         "ptsSeconds": sequenceTimes, "rejectedGroups": rejectedGroups,
                                         "endpoints": endpoints]
            try JSONSerialization.data(withJSONObject: report).write(to: folder.appending(path: "sequence.json"), options: .atomic)
            NativeLabLog.write(report)
            stop()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            fail(error.localizedDescription)
        }
    }

    private func saveFrames(_ frames: [CMSampleBuffer], at folder: URL, context: CIContext) throws -> [String: Any] {
        let times = frames.map { CMSampleBufferGetPresentationTimeStamp($0).seconds }
        let records = try frames.enumerated().map { index, sample -> [String: Any] in
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { throw Failure("缺少镜头像素") }
            let name = index == 0 ? "wide" : "ultra"
            try context.writeJPEGRepresentation(of: CIImage(cvPixelBuffer: buffer), to: folder.appending(path: name + ".jpg"),
                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            var intrinsic = [Float]()
            if let data = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                          attachmentModeOut: nil) as? Data, data.count == MemoryLayout<simd_float3x3>.size {
                let m = data.withUnsafeBytes { $0.loadUnaligned(as: simd_float3x3.self) }
                intrinsic = (0..<3).flatMap { c in (0..<3).map { r in m[c][r] } }
            }
            return ["lens": name, "width": CVPixelBufferGetWidth(buffer), "height": CVPixelBufferGetHeight(buffer),
                    "ptsSeconds": times[index], "intrinsicsColumnMajor": intrinsic]
        }
        return ["frames": records, "wideToUltraColumnMajorMM": extrinsic, "pairSkewMS": abs(times[0] - times[1]) * 1_000]
    }

    private func fail(_ message: String) {
        var diagnostics: [String: Any] = ["stage": "stereo_pair_failed", "reason": message, "framesPerLens": received,
                                         "running": session?.isRunning == true, "interrupted": session?.isInterrupted == true]
        if closestSkew.isFinite { diagnostics["closestSkewMS"] = closestSkew * 1000 }
        if wantsSequence {
            diagnostics["stage"] = "stereo_video_sequence_failed"
            diagnostics["syncGroups"] = syncGroups
            diagnostics["acceptedPairs"] = sequenceTimes.count
            diagnostics["rejectedGroups"] = rejectedGroups
        }
        NativeLabLog.write(diagnostics)
        stop()
    }

    private func stop() {
        synchronizer?.setDelegate(nil, queue: nil)
        synchronizer = nil
        for output in outputs { output.setSampleBufferDelegate(nil, queue: nil) }
        session?.stopRunning()
        session = nil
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
        outputs = []; devices = []; extrinsic = []; previous = []; requestID = nil
        buffers = [[], []]; received = [0, 0]; closestSkew = .infinity
        wantsSequence = false; syncGroups = 0; rejectedGroups = 0; sequenceTimes = []; firstFrames = nil
    }
}

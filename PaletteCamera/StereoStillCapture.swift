import AVFoundation
import ImageIO
import simd

/// One shutter request on the virtual rear camera, with a separate still per physical lens.
final class StereoStillCapture: NSObject, AVCapturePhotoCaptureDelegate {
    static let shared = StereoStillCapture()
    private let queue = DispatchQueue(label: "local.palette.stereostill")
    private var session: AVCaptureSession?
    private var output: AVCapturePhotoOutput?
    private var device: AVCaptureDevice?
    private var oldCorrection: Bool?
    private var oldZoom: CGFloat?
    private var viewfinderOwner: UUID?
    private var request: Int64?
    private var completion: ((Result<UUID, Error>) -> Void)?
    private var pictures = [String: AVCapturePhoto]()
    private var diagnostics = [String: Any]()
    private var extrinsic = [Float]()
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Viewfinder {
        let session: AVCaptureSession
        let guide: [CGPoint]
    }

    func openViewfinder(_ owner: UUID) async throws -> Viewfinder {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.session == nil else {
                    continuation.resume(throwing: Failure("双摄正在使用"))
                    return
                }
                self.viewfinderOwner = owner
                do {
                    let session = try self.start(viewfinder: true)
                    let lens = self.device?.activePrimaryConstituent?.deviceType
                    let guide = lens == .builtInWideAngleCamera
                        ? StereoRectification.latestViewfinderGuide(extrinsics: self.extrinsic) : []
                    NativeLabLog.write(["stage": "spatial_viewfinder_session_started", "owner": owner.uuidString,
                                        "primaryLens": lens?.rawValue ?? "", "guidePoints": guide.count])
                    continuation.resume(returning: Viewfinder(session: session, guide: guide))
                } catch {
                    self.stop()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func closeViewfinder(_ owner: UUID) {
        queue.async {
            guard self.viewfinderOwner == owner else { return }
            self.viewfinderOwner = nil
            if self.request == nil { self.stop() }
            NativeLabLog.write(["stage": "spatial_viewfinder_session_closed", "owner": owner.uuidString,
                                "stopped": self.session == nil])
        }
    }

    func focus(at point: CGPoint, viewfinder owner: UUID) {
        queue.async {
            guard self.viewfinderOwner == owner, self.request == nil, let device = self.device,
                  (0...1).contains(point.x), (0...1).contains(point.y),
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let focus = device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus)
            let exposure = device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.continuousAutoExposure)
            if focus {
                device.focusPointOfInterest = point
                device.focusMode = .continuousAutoFocus
            }
            if exposure {
                device.exposurePointOfInterest = point
                device.exposureMode = .continuousAutoExposure
            }
            NativeLabLog.write(["stage": "spatial_viewfinder_metered", "owner": owner.uuidString,
                                "focus": focus, "exposure": exposure])
        }
    }

    func capture(viewfinder owner: UUID? = nil, completion: ((Result<UUID, Error>) -> Void)? = nil) {
        queue.async {
            guard self.request == nil, owner == self.viewfinderOwner, owner != nil || self.session == nil else {
                completion?(.failure(Failure("另一张双摄照片正在拍摄")))
                return
            }
            self.completion = completion
            do {
                if owner == nil { _ = try self.start(viewfinder: false) }
                try self.scheduleShutter()
            } catch { self.fail(error.localizedDescription) }
        }
    }

    private func start(viewfinder: Bool) throws -> AVCaptureSession {
        let capture = AVCaptureSession()
        session = capture
        guard let dual = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back),
              let wide = dual.constituentDevices.first(where: { $0.deviceType == .builtInWideAngleCamera }),
              let ultra = dual.constituentDevices.first(where: { $0.deviceType == .builtInUltraWideCamera }) else {
            throw Failure("未找到后置主摄和超广角的组合输入")
        }
        device = dual
        let input = try AVCaptureDeviceInput(device: dual)
        let output = AVCapturePhotoOutput()
        self.output = output
        capture.beginConfiguration()
        capture.sessionPreset = .photo
        guard capture.canAddInput(input) else { capture.commitConfiguration(); throw Failure("未能添加后置组合相机") }
        capture.addInput(input)
        guard capture.canAddOutput(output) else { capture.commitConfiguration(); throw Failure("未能添加静态照片输出") }
        capture.addOutput(output)
        capture.commitConfiguration()
        guard output.isVirtualDeviceConstituentPhotoDeliverySupported else { throw Failure("当前照片格式不提供独立镜头照片") }
        output.isVirtualDeviceConstituentPhotoDeliveryEnabled = true
        if output.isContentAwareDistortionCorrectionEnabled { output.isContentAwareDistortionCorrectionEnabled = false }
        try dual.lockForConfiguration()
        if viewfinder, let switchOver = dual.virtualDeviceSwitchOverVideoZoomFactors.first {
            oldZoom = dual.videoZoomFactor
            dual.videoZoomFactor = min(max(CGFloat(switchOver.doubleValue), dual.minAvailableVideoZoomFactor), dual.maxAvailableVideoZoomFactor)
        }
        if dual.isGeometricDistortionCorrectionEnabled {
            oldCorrection = true
            dual.isGeometricDistortionCorrectionEnabled = false
        }
        dual.unlockForConfiguration()
        guard let connection = output.connection(with: .video) else { throw Failure("缺少拍照连接") }
        if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
        let dims = dual.activeFormat.supportedMaxPhotoDimensions
        if let chosen = dims.filter({ Int64($0.width)*Int64($0.height) <= 13_000_000 }).max(by: {
            Int64($0.width)*Int64($0.height) < Int64($1.width)*Int64($1.height)
        }) { output.maxPhotoDimensions = chosen }
        if let data = AVCaptureDevice.extrinsicMatrix(from: wide, to: ultra),
           data.count == MemoryLayout<simd_float4x3>.size {
            let m = data.withUnsafeBytes { $0.loadUnaligned(as: simd_float4x3.self) }
            extrinsic = (0..<4).flatMap { c in (0..<3).map { r in m[c][r] } }
        }
        capture.startRunning()
        guard capture.isRunning, output.availablePhotoCodecTypes.contains(.jpeg) else { throw Failure("静态双摄未就绪") }
        return capture
    }

    private func scheduleShutter() throws {
        guard session?.isRunning == true, let output, let device,
              let wide = device.constituentDevices.first(where: { $0.deviceType == .builtInWideAngleCamera }),
              let ultra = device.constituentDevices.first(where: { $0.deviceType == .builtInUltraWideCamera })
        else { throw Failure("静态双摄未就绪") }
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        settings.virtualDeviceConstituentPhotoDeliveryEnabledDevices = [wide, ultra]
        settings.isCameraCalibrationDataDeliveryEnabled = output.isCameraCalibrationDataDeliverySupported
        diagnostics = ["calibrationRequested": settings.isCameraCalibrationDataDeliveryEnabled,
                       "geometricCorrection": device.isGeometricDistortionCorrectionEnabled,
                       "contentAwareCorrection": output.isContentAwareDistortionCorrectionEnabled]
        let id = settings.uniqueID
        request = id
        if let owner = viewfinderOwner {
            diagnostics["viewfinderOwner"] = owner.uuidString
            waitForMetering(settings, deadline: .now() + .seconds(2))
        } else {
            queue.asyncAfter(deadline: .now() + 0.45) {
                guard self.request == id else { return }
                output.capturePhoto(with: settings, delegate: self)
            }
        }
        queue.asyncAfter(deadline: .now() + 15) {
            if self.request == id { self.fail("独立镜头照片回调超时") }
        }
    }

    func refreshGuide(_ owner: UUID) async -> [CGPoint] {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.viewfinderOwner == owner,
                      self.device?.activePrimaryConstituent?.deviceType == .builtInWideAngleCamera else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: StereoRectification.latestViewfinderGuide(extrinsics: self.extrinsic))
            }
        }
    }

    private func waitForMetering(_ settings: AVCapturePhotoSettings, deadline: DispatchTime, stable: Bool = false) {
        guard request == settings.uniqueID, let output, let device else { return }
        let settled = !device.isAdjustingFocus && !device.isAdjustingExposure
        if settled && stable || DispatchTime.now() >= deadline {
            diagnostics["viewfinderMeteringSettled"] = settled && stable
            output.capturePhoto(with: settings, delegate: self)
        } else {
            queue.asyncAfter(deadline: .now() + .milliseconds(100)) {
                self.waitForMetering(settings, deadline: deadline, stable: settled)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            guard self.request == photo.resolvedSettings.uniqueID else { return }
            if let error { self.fail(error.localizedDescription); return }
            switch photo.sourceDeviceType {
            case .builtInWideAngleCamera: self.pictures["wide"] = photo
            case .builtInUltraWideCamera: self.pictures["ultra"] = photo
            default: self.diagnostics["unexpectedSource"] = photo.sourceDeviceType?.rawValue ?? "nil"
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        queue.async {
            guard self.request == resolvedSettings.uniqueID else { return }
            if let error { self.fail(error.localizedDescription); return }
            do { self.finish(.success(try self.store())) } catch { self.fail(error.localizedDescription) }
        }
    }

    private func store() throws -> UUID {
        let id = UUID()
        let folder = URL.documentsDirectory.appending(path: "StereoPairs").appending(path: id.uuidString)
        guard pictures.count == 2 else { throw Failure("未收到两枚物理镜头各自的照片") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: folder) } }
        var records = [[String: Any]](), times = [Double]()
        for name in ["wide", "ultra"] {
            guard let photo = pictures[name], let data = photo.fileDataRepresentation(),
                  let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
            else { throw Failure("镜头照片解码失败") }
            let t = photo.timestamp.seconds
            guard t.isFinite else { throw Failure("缺少拍摄时间") }
            times.append(t)
            var frame: [String: Any] = ["lens": name, "ptsSeconds": t, "width": w, "height": h,
                                        "orientation": props[kCGImagePropertyOrientation] ?? 1]
            if let c = photo.cameraCalibrationData {
                let m = c.intrinsicMatrix, ref = c.intrinsicMatrixReferenceDimensions
                frame["intrinsicsColumnMajor"] = (0..<3).flatMap { col in (0..<3).map { row in m[col][row] } }
                frame["calibrationReferenceSize"] = [ref.width, ref.height]
                frame["distortionCenterReference"] = [c.lensDistortionCenter.x, c.lensDistortionCenter.y]
                for (key,table) in [("distortion", c.lensDistortionLookupTable), ("inverseDistortion", c.inverseLensDistortionLookupTable)] {
                    if let table, table.count.isMultiple(of: 4) {
                        frame[key] = table.withUnsafeBytes { bytes in
                            stride(from: 0, to: bytes.count, by: 4).map { bytes.loadUnaligned(fromByteOffset: $0, as: Float.self) }
                        }
                    }
                }
            }
            try data.write(to: folder.appending(path: name + ".jpg"), options: .atomic)
            records.append(frame)
        }
        let result: [String: Any] = ["stage": "stereo_still_capture", "pair": id.uuidString, "frames": records,
                                     "wideToUltraColumnMajorMM": extrinsic, "pairSkewMS": abs(times[1]-times[0])*1000,
                                     "settings": diagnostics, "timestampSource": "AVCapturePhoto.timestamp"]
        try JSONSerialization.data(withJSONObject: result).write(to: folder.appending(path: "pair.json"), options: .atomic)
        committed = true
        NativeLabLog.write(result)
        return id
    }

    private func fail(_ message: String) {
        NativeLabLog.write(["stage": "stereo_still_failed", "reason": message,
                            "received": Array(pictures.keys), "settings": diagnostics])
        finish(.failure(Failure(message)))
    }

    private func finish(_ result: Result<UUID, Error>) {
        let completion = self.completion
        self.completion = nil
        request = nil
        pictures = [:]
        diagnostics = [:]
        if viewfinderOwner == nil { stop() }
        completion?(result)
    }

    private func stop() {
        session?.stopRunning()
        session = nil
        if let device, oldCorrection != nil || oldZoom != nil, (try? device.lockForConfiguration()) != nil {
            if oldCorrection == true { device.isGeometricDistortionCorrectionEnabled = true }
            if let oldZoom { device.videoZoomFactor = min(max(oldZoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor) }
            device.unlockForConfiguration()
        }
        output = nil; device = nil; oldCorrection = nil; oldZoom = nil; viewfinderOwner = nil
        request = nil; pictures = [:]; diagnostics = [:]; extrinsic = []
    }
}

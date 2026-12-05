import AVFoundation
import ImageIO
import simd

/// One shutter request on the virtual rear camera, with a separate still per physical lens.
final class StereoStillCapture: NSObject, AVCapturePhotoCaptureDelegate {
    static let shared = StereoStillCapture()
    private let queue = DispatchQueue(label: "local.palette.stereostill")
    private var session: AVCaptureSession?
    private var device: AVCaptureDevice?
    private var oldCorrection: Bool?
    private var request: Int64?
    private var completion: ((Result<UUID, Error>) -> Void)?
    private var pictures = [String: AVCapturePhoto]()
    private var diagnostics = [String: Any]()
    private var extrinsic = [Float]()
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    func capture(completion: ((Result<UUID, Error>) -> Void)? = nil) {
        queue.async {
            guard self.session == nil else {
                completion?(.failure(Failure("另一张双摄照片正在拍摄")))
                return
            }
            self.completion = completion
            do { try self.start() } catch { self.fail(error.localizedDescription) }
        }
    }

    private func start() throws {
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
        if dual.isGeometricDistortionCorrectionEnabled {
            try dual.lockForConfiguration()
            oldCorrection = true
            dual.isGeometricDistortionCorrectionEnabled = false
            dual.unlockForConfiguration()
        }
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
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        settings.virtualDeviceConstituentPhotoDeliveryEnabledDevices = [wide, ultra]
        settings.isCameraCalibrationDataDeliveryEnabled = output.isCameraCalibrationDataDeliverySupported
        diagnostics = ["calibrationRequested": settings.isCameraCalibrationDataDeliveryEnabled,
                       "geometricCorrection": dual.isGeometricDistortionCorrectionEnabled,
                       "contentAwareCorrection": output.isContentAwareDistortionCorrectionEnabled]
        let id = settings.uniqueID
        request = id
        queue.asyncAfter(deadline: .now() + 0.45) {
            guard self.request == id else { return }
            output.capturePhoto(with: settings, delegate: self)
        }
        queue.asyncAfter(deadline: .now() + 15) {
            if self.request == id { self.fail("独立镜头照片回调超时") }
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
        stop()
        completion?(result)
    }

    private func stop() {
        session?.stopRunning()
        session = nil
        if let device, oldCorrection == true, (try? device.lockForConfiguration()) != nil {
            device.isGeometricDistortionCorrectionEnabled = true
            device.unlockForConfiguration()
        }
        device = nil; oldCorrection = nil; request = nil; pictures = [:]; diagnostics = [:]; extrinsic = []
    }
}

import AVFoundation
import SwiftUI
import UIKit

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onFocus: ((CGPoint) -> Void)? = nil
    var onLock: ((CGPoint) -> Void)? = nil
    var onZoom: ((Double) -> Void)? = nil
    var zoomFactor: Double = 1
    var deviceStyleEnabled = false
    var deviceStyleTone: Double = 0
    var deviceStyleWarmth: Double = 0
    var cameraRunning = false
    var cameraConfiguration = ""
    var onDeviceStyleReport: (([String:Any])->Void)? = nil
    var showSoftwareStyle = false
    var setStyledPreviewSink: ((@escaping (CGImage?) -> Void) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onFocus: onFocus, onLock: onLock, onZoom: onZoom, zoomFactor: zoomFactor)
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView(frame: .zero)
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = session
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                        action: #selector(Coordinator.didTap(_:)))
        view.addGestureRecognizer(tap)
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.didHold(_:)))
        view.addGestureRecognizer(hold)
        tap.require(toFail: hold)
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.didPinch(_:))))
        view.isUserInteractionEnabled = true
        view.accessibilityLabel = "相机取景器"
        view.accessibilityHint = "轻点画面以对焦和测光"
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.showSoftwareStyle = showSoftwareStyle
        if !showSoftwareStyle { uiView.showStyledFrame(nil) }
        setStyledPreviewSink? { [weak uiView] picture in
            uiView?.showStyledFrame(picture)
        }
        context.coordinator.onFocus = onFocus
        context.coordinator.onLock = onLock
        context.coordinator.onZoom = onZoom
        context.coordinator.zoomFactor = zoomFactor
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
            uiView.setNeedsLayout()
        }
        let key="\(cameraConfiguration):\(deviceStyleEnabled):\(deviceStyleTone):\(deviceStyleWarmth):\(cameraRunning):\(uiView.previewLayer.connection != nil)"
        if key != context.coordinator.styleKey {
            context.coordinator.styleKey=key
            let report=PaletteDeviceStyleBridge.apply(preview:uiView.previewLayer,enabled:deviceStyleEnabled,
                tone:Float(deviceStyleTone),warmth:Float(deviceStyleWarmth))
            context.coordinator.reportWork?.cancel()
            let work=DispatchWorkItem {NativeLabLog.write(report)}
            context.coordinator.reportWork=work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350),execute:work)
            if let callback=onDeviceStyleReport { DispatchQueue.main.async { callback(report) } }
        }
    }

    final class Coordinator: NSObject {
        var onFocus: ((CGPoint) -> Void)?
        var onLock: ((CGPoint) -> Void)?
        var onZoom: ((Double) -> Void)?
        var zoomFactor: Double
        var initialZoom: Double = 1
        var styleKey = ""
        var reportWork:DispatchWorkItem?
        deinit {reportWork?.cancel()}

        init(onFocus: ((CGPoint) -> Void)?, onLock: ((CGPoint) -> Void)?, onZoom: ((Double) -> Void)?, zoomFactor: Double) {
            self.onFocus = onFocus
            self.onLock = onLock
            self.onZoom = onZoom
            self.zoomFactor = zoomFactor
        }

        @objc func didTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended,
                  let view = gesture.view as? PreviewView else { return }
            let layerPoint = gesture.location(in: view)
            // This accounts for aspect-fill cropping, rotation and mirroring.
            let normalizedPoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
            view.showFocus(at: layerPoint, locked: false)
            onFocus?(normalizedPoint)
        }

        @objc func didHold(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let view = gesture.view as? PreviewView else { return }
            let point = gesture.location(in: view)
            view.showFocus(at: point, locked: true)
            onLock?(view.previewLayer.captureDevicePointConverted(fromLayerPoint: point))
        }

        @objc func didPinch(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { initialZoom = zoomFactor }
            if gesture.state == .changed { onZoom?(initialZoom * Double(gesture.scale)) }
        }
    }

    final class PreviewView: UIView {
        let previewLayer = AVCaptureVideoPreviewLayer()
        private let focusBox = CALayer()
        private let styledFrame = CALayer()
        private let guideLayer = CAShapeLayer()
        var framingGuide: [CGPoint] = [] {
            didSet { if oldValue != framingGuide { setNeedsLayout() } }
        }
        var showSoftwareStyle = false
        private var focusRevision = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.addSublayer(previewLayer)
            styledFrame.contentsGravity = .resizeAspectFill
            styledFrame.masksToBounds = true
            styledFrame.isHidden = true
            layer.addSublayer(styledFrame)
            guideLayer.strokeColor = UIColor.white.cgColor
            guideLayer.fillColor = UIColor.clear.cgColor
            guideLayer.lineWidth = 1.5
            guideLayer.lineDashPattern = [5, 5]
            guideLayer.shadowOpacity = 0.8
            guideLayer.shadowRadius = 2
            guideLayer.shadowOffset = .zero
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        func showStyledFrame(_ picture: CGImage?) {
            let visiblePicture = showSoftwareStyle ? picture : nil
            let wasHidden = styledFrame.isHidden
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            styledFrame.contents = visiblePicture
            styledFrame.isHidden = visiblePicture == nil
            CATransaction.commit()
            if wasHidden, let visiblePicture, window != nil {
                NativeLabLog.write(["stage": "camera_software_style_preview_presented",
                                    "width": visiblePicture.width, "height": visiblePicture.height])
            }
        }

        func showFocus(at point: CGPoint, locked: Bool) {
            focusRevision += 1
            let revision = focusRevision
            if focusBox.superlayer == nil { layer.addSublayer(focusBox) }
            focusBox.borderColor = UIColor.systemYellow.cgColor
            focusBox.borderWidth = 1.5
            focusBox.frame = CGRect(x: min(max(point.x - 35, 0), max(bounds.width - 70, 0)),
                                    y: min(max(point.y - 35, 0), max(bounds.height - 70, 0)), width: 70, height: 70)
            focusBox.opacity = 1
            if !locked {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
                    guard let self, self.focusRevision == revision else { return }
                    self.focusBox.opacity = 0
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.frame = bounds
            styledFrame.frame = bounds
            updateRotation()
            guideLayer.frame = bounds
            if previewLayer.connection != nil, framingGuide.count == 4 {
                if guideLayer.superlayer == nil { layer.insertSublayer(guideLayer, above: styledFrame) }
                let points = framingGuide.map { previewLayer.layerPointConverted(fromCaptureDevicePoint: $0) }
                let path = UIBezierPath()
                path.move(to: points[0])
                points.dropFirst().forEach { path.addLine(to: $0) }
                path.close()
                guideLayer.path = path.cgPath
            } else {
                guideLayer.path = nil
                guideLayer.removeFromSuperlayer()
            }
            CATransaction.commit()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateRotation()
        }

        private func updateRotation() {
            guard let connection = previewLayer.connection else { return }
            // iOS 17 replaces AVCaptureConnection.videoOrientation with angles.
            let angle: CGFloat
            switch window?.windowScene?.interfaceOrientation {
            case .landscapeLeft: angle = 0
            case .landscapeRight: angle = 180
            case .portraitUpsideDown: angle = 270
            default: angle = 90
            }
            if connection.videoRotationAngle != angle,connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }
}

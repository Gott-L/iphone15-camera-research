import AVFoundation
import SwiftUI
import UIKit

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onFocus: ((CGPoint) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onFocus: onFocus)
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = session
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                        action: #selector(Coordinator.didTap(_:)))
        view.addGestureRecognizer(tap)
        view.isUserInteractionEnabled = true
        view.accessibilityLabel = "相机取景器"
        view.accessibilityHint = "轻点画面以对焦和测光"
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.onFocus = onFocus
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.setNeedsLayout()
    }

    final class Coordinator: NSObject {
        var onFocus: ((CGPoint) -> Void)?

        init(onFocus: ((CGPoint) -> Void)?) {
            self.onFocus = onFocus
        }

        @objc func didTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended,
                  let view = gesture.view as? PreviewView else { return }
            let layerPoint = gesture.location(in: view)
            // This accounts for aspect-fill cropping, rotation and mirroring.
            let normalizedPoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
            onFocus?(normalizedPoint)
        }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updateRotation()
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
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }
}

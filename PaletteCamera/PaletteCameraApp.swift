import SwiftUI
import UIKit

@main
struct PaletteCameraApp: App {
#if targetEnvironment(simulator)
    @State private var opensNativeCamera = false
#else
    @State private var opensNativeCamera = true
#endif

    var body: some Scene {
        WindowGroup {
            Group {
                if ProcessInfo.processInfo.arguments.contains("--native-camera-lab") {
                    NativeCameraLab(automaticOpen: ProcessInfo.processInfo.arguments.contains("--native-open"),
                                    requestStyles: ProcessInfo.processInfo.arguments.contains("--native-request-styles"))
                } else if opensNativeCamera {
                    NativeCameraLab(automaticOpen: true, requestStyles: true, expandStylesOnOpen: false) {
                        opensNativeCamera = false
                    }
                } else {
                    CameraHomeView()
                }
            }
                .tint(Color(red: 0.76, green: 0.91, blue: 0.61))
                .preferredColorScheme(.dark)
                .task {
                    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
                    for delay in [1, 4] {
                        try? await Task.sleep(for: .seconds(delay))
                        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                            for window in scene.windows where window.isKeyWindow {
                                if let root = window.rootViewController {
                                    var report = PaletteNativeBridge.diagnose(controller: root)
                                    report["stage"] = "app_root_window"
                                    report["applicationState"] = UIApplication.shared.applicationState.rawValue
                                    report["nativeLabArgument"] = ProcessInfo.processInfo.arguments.contains("--native-camera-lab")
                                    NativeLabLog.write(report)
                                }
                            }
                        }
                    }
                }
        }
    }
}

import SwiftUI

@main
struct PaletteCameraApp: App {
    var body: some Scene {
        WindowGroup {
            Group {
                if ProcessInfo.processInfo.arguments.contains("--native-camera-lab") {
                    NativeCameraLab(automaticOpen: ProcessInfo.processInfo.arguments.contains("--native-open"),
                                    requestStyles: ProcessInfo.processInfo.arguments.contains("--native-request-styles"))
                } else {
                    CameraHomeView()
                }
            }
                .tint(Color(red: 0.76, green: 0.91, blue: 0.61))
                .preferredColorScheme(.dark)
        }
    }
}

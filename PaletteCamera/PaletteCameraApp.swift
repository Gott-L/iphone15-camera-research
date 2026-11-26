import SwiftUI

@main
struct PaletteCameraApp: App {
    var body: some Scene {
        WindowGroup {
            CameraHomeView()
                .tint(Color(red: 0.76, green: 0.91, blue: 0.61))
                .preferredColorScheme(.dark)
        }
    }
}

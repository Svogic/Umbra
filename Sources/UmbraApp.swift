import SwiftUI

@main
struct UmbraApp: App {
    init() {
        DebugLog.installCrashHandler()
        DebugLog.log("Umbra launch")
    }

    var body: some Scene {
        WindowGroup {
            BlackCamView()
                .toolAccent(CU.Palette.stealth)
                .preferredColorScheme(.dark)
        }
    }
}

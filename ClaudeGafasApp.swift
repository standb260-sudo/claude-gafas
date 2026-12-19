import SwiftUI

@main
struct ClaudeGafasApp: App {
    @StateObject private var assistant = VoiceAssistant.shared

    init() {
        GlassesCamera.shared.configure()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(assistant)
                .onOpenURL { url in GlassesCamera.shared.handleURL(url) }
        }
    }
}

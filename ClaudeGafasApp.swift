import SwiftUI

@main
struct ClaudeGafasApp: App {
    @StateObject private var assistant = VoiceAssistant.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(assistant)
        }
    }
}

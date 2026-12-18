import AppIntents

/// Atajo para Siri y el botón de Acción: abre la app y empieza a escuchar.
struct PreguntarAClaudeIntent: AppIntent {
    static var title: LocalizedStringResource = "Preguntar a Claude"
    static var description = IntentDescription("Abre ClaudeGafas y empieza a escuchar tu pregunta.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        VoiceAssistant.shared.listenWhenActive = true
        return .result()
    }
}

struct ClaudeGafasShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PreguntarAClaudeIntent(),
            phrases: [
                "Preguntar a \(.applicationName)",
                "Hablar con \(.applicationName)"
            ],
            shortTitle: "Preguntar a Claude",
            systemImageName: "eyeglasses"
        )
    }
}

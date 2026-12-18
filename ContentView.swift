import SwiftUI

struct ContentView: View {
    @EnvironmentObject var assistant: VoiceAssistant
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Label(
                    assistant.routeName.isEmpty ? "Conecta tus gafas por Bluetooth" : "Audio: \(assistant.routeName)",
                    systemImage: "eyeglasses"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !assistant.transcript.isEmpty {
                            Text("Tú: \(assistant.transcript)")
                                .foregroundStyle(.secondary)
                        }
                        if !assistant.reply.isEmpty {
                            Text(assistant.reply)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }

                if let error = assistant.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button {
                    assistant.toggle()
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: buttonIcon)
                            .font(.system(size: 44))
                        Text(buttonLabel)
                            .font(.headline)
                    }
                    .frame(width: 180, height: 180)
                    .background(Circle().fill(buttonColor))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button("Nueva conversación") {
                    assistant.resetConversation()
                }
                .font(.footnote)
            }
            .padding()
            .navigationTitle("Claude Gafas")
            .toolbar {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .task {
                await assistant.requestPermissions()
                if KeychainStore.load() == nil {
                    showSettings = true
                }
                assistant.consumePendingListen()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    assistant.consumePendingListen()
                }
            }
            .onChange(of: assistant.listenWhenActive) { _, pending in
                if pending && scenePhase == .active {
                    assistant.consumePendingListen()
                }
            }
        }
    }

    private var buttonIcon: String {
        switch assistant.state {
        case .idle: return "mic.fill"
        case .listening: return "waveform"
        case .thinking: return "ellipsis"
        case .speaking: return "speaker.wave.2.fill"
        }
    }

    private var buttonLabel: String {
        switch assistant.state {
        case .idle: return "Hablar"
        case .listening: return "Escuchando…"
        case .thinking: return "Pensando…"
        case .speaking: return "Detener"
        }
    }

    private var buttonColor: Color {
        switch assistant.state {
        case .idle: return .orange
        case .listening: return .red
        case .thinking: return .gray
        case .speaking: return .blue
        }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey: String = KeychainStore.load() ?? ""
    @AppStorage("model") private var model: String = ClaudeClient.defaultModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("sk-ant-…", text: $apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("API key de Claude")
                } footer: {
                    Text("Créala en console.anthropic.com. Se guarda solo en el llavero de este iPhone.")
                }

                Section("Modelo") {
                    Picker("Modelo", selection: $model) {
                        Text("Haiku (más rápido)").tag("claude-haiku-5-5")
                        Text("Sonnet (más listo)").tag("claude-sonnet-5-5")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }

                Section("Cómo usarla") {
                    Text("1. Empareja tus gafas con la app Meta AI y deja el Bluetooth encendido.")
                    Text("2. Toca Hablar y haz tu pregunta. Cuando te calles, se envía sola.")
                    Text("3. Para usarla sin tocar la pantalla, añade el atajo \"Preguntar a Claude\" al botón de Acción o díselo a Siri.")
                }
                .font(.footnote)
            }
            .navigationTitle("Ajustes")
            .toolbar {
                Button("Guardar") {
                    KeychainStore.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
            }
        }
    }
}

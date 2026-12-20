import AVFoundation
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var assistant: VoiceAssistant
    @ObservedObject private var glasses = GlassesCamera.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("cameraMode") private var mainCameraMode = "auto"
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Label(
                    assistant.routeName.isEmpty ? "Conecta tus gafas por Bluetooth" : "Audio: \(assistant.routeName)",
                    systemImage: "eyeglasses"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)

                Toggle(isOn: Binding(
                    get: { mainCameraMode != "off" },
                    set: { mainCameraMode = $0 ? "auto" : "off" }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cámara").font(.headline)
                        Text(mainCameraMode == "off"
                             ? "Apagada: Claude no toma fotos y la luz de las gafas no se enciende."
                             : "Claude toma una foto solo cuando lo pides («¿qué es esto?») o con 2 toques.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.purple)
                .padding(.horizontal)

                if glasses.buttonReady {
                    Label("Botón de las gafas: 1 toque = hablar · 2 toques = con foto", systemImage: "hand.tap")
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                Toggle(isOn: Binding(
                    get: { assistant.handsFree },
                    set: { assistant.setHandsFree($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Manos libres").font(.headline)
                        Text("Di «Claude, …» y tu pregunta. Funciona con la pantalla apagada.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.green)
                .padding(.horizontal)

                if assistant.handsFree && !assistant.recognizesOffline {
                    Text("⚠️ Tu iPhone no tiene el reconocimiento de voz en español descargado, así que no podrá escucharte con la app cerrada. Ve a Ajustes → General → Teclado → Dictado y activa el español (México o EE. UU.).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !assistant.transcript.isEmpty {
                            Text("Tú: \(assistant.transcript)")
                                .foregroundStyle(.secondary)
                        }
                        if let photo = glasses.lastPhoto, assistant.state != .idle || !assistant.reply.isEmpty {
                            Image(uiImage: photo)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 160)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        if !assistant.reply.isEmpty {
                            Text(assistant.reply)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }

                if assistant.state == .waiting && !assistant.heard.isEmpty {
                    Text("Oigo: «\(assistant.heard)»")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal)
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
                            .multilineTextAlignment(.center)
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
                    .environmentObject(assistant)
            }
            .sheet(isPresented: Binding(
                get: { glasses.wifiAwarePairing != nil && !showSettings },
                set: { if !$0 { glasses.wifiAwarePairing?.cancel() } }
            )) {
                WiFiAwarePairingSheet()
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
                    Task { await glasses.connectButton() }
                }
            }
            .onChange(of: glasses.buttonReady) { _, ready in
                if ready && scenePhase == .active { assistant.prepareMic() }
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
        case .waiting: return "ear"
        case .listening: return "waveform"
        case .looking: return "camera.fill"
        case .thinking: return "ellipsis"
        case .speaking: return "speaker.wave.2.fill"
        }
    }

    private var buttonLabel: String {
        switch assistant.state {
        case .idle: return "Hablar"
        case .waiting: return "Di «Claude…»"
        case .listening: return "Escuchando…"
        case .looking: return "Mirando…"
        case .thinking: return "Pensando…"
        case .speaking: return "Detener"
        }
    }

    private var buttonColor: Color {
        switch assistant.state {
        case .idle: return .orange
        case .waiting: return .green
        case .listening: return .red
        case .looking: return .purple
        case .thinking: return .gray
        case .speaking: return .blue
        }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var assistant: VoiceAssistant
    @State private var apiKey: String = KeychainStore.load() ?? ""
    @AppStorage("model") private var model: String = ClaudeClient.defaultModel
    @AppStorage("continuous") private var continuous = true
    @AppStorage("thinkingSound") private var thinkingSound = true
    @AppStorage("webSearch") private var webSearch = true
    @AppStorage("naturalVoice") private var naturalVoice = false
    @AppStorage("elevenVoiceId") private var elevenVoiceId = ""
    @AppStorage("elevenModel") private var elevenModel = "eleven_multilingual_v2"
    @State private var elevenKey: String = KeychainStore.load(account: NaturalVoice.keychainAccount) ?? ""
    @ObservedObject private var debug = DebugLog.shared
    @AppStorage("voiceId") private var voiceId = ""
    @AppStorage("rate") private var rate = 0.52
    @AppStorage("hqAudio") private var hqAudio = true
    @AppStorage("cameraMode") private var cameraMode = "auto"
    @AppStorage("keepCameraWarm") private var keepCameraWarm = false
    @AppStorage("photoEveryQuestion") private var alwaysCamera = false
    @AppStorage("silencePause") private var silencePause = 1.0
    @ObservedObject private var glasses = GlassesCamera.shared
    @State private var voices: [AVSpeechSynthesisVoice] = []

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

                Section {
                    Toggle("Conversación continua", isOn: $continuous)
                    Toggle("Sonido mientras piensa", isOn: $thinkingSound)
                    VStack(alignment: .leading) {
                        Text("Enviar tras \(silencePause, specifier: "%.1f") s de silencio")
                        Slider(value: $silencePause, in: 0.6...2.0, step: 0.1)
                    }
                } footer: {
                    Text("Después de cada respuesta vuelve a escuchar, para que sigas hablando sin tocar nada. Si te quedas callado unos segundos, la conversación termina.")
                }

                Section {
                    LabeledContent("Conexión con Meta AI", value: glasses.isRegistered ? "Conectada ✓" : "Sin conectar")
                    if !glasses.isRegistered {
                        Button("1. Conectar con mis gafas") {
                            Task { await glasses.register() }
                        }
                    } else {
                        LabeledContent("Permiso de cámara", value: glasses.cameraPermissionGranted ? "Dado ✓" : "Falta")
                        if !glasses.cameraPermissionGranted {
                            Button("2. Dar permiso de cámara") {
                                Task { await glasses.requestCameraPermission() }
                            }
                        }
                        LabeledContent("Botón de las gafas", value: glasses.buttonStatus)
                        Picker("Cámara", selection: $cameraMode) {
                            Text("Cuando la pido o con 2 toques").tag("auto")
                            Text("Solo con 2 toques en las gafas").tag("button")
                            Text("Apagada").tag("off")
                        }
                        Toggle("Dejar la cámara lista 1 minuto", isOn: $keepCameraWarm)
                        Toggle("Foto en todas las preguntas", isOn: $alwaysCamera)
                        Button("Probar: tomar una foto") {
                            Task {
                                do { _ = try await glasses.capturePhoto() } catch { glasses.lastError = error.localizedDescription }
                            }
                        }
                        if let photo = glasses.lastPhoto {
                            Image(uiImage: photo).resizable().scaledToFit().frame(maxHeight: 180)
                        }
                    }
                    if let error = glasses.lastError {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                } header: {
                    Text("Cámara de las gafas")
                } footer: {
                    Text("La luz blanca de las gafas se enciende siempre que la cámara está activa: es un aviso de privacidad de Meta y no se puede apagar. Con «Solo con 2 toques» la cámara solo se usa cuando tú la pides; «Dejar la cámara lista» hace las fotos más rápidas, pero la luz queda encendida un minuto. Antes de conectar: en la app Meta AI activa el Modo desarrollador (Ajustes → Información de la app → toca 5 veces el número de versión). Al conectar y dar permiso se abre Meta AI; acepta y vuelve aquí. Luego pregunta cosas como «Claude, ¿qué es esto?» o «Claude, léeme este cartel».")
                }

                Section {
                    Toggle("Voz natural (ElevenLabs)", isOn: $naturalVoice)
                    if naturalVoice {
                        SecureField("Clave de ElevenLabs (sk_…)", text: $elevenKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Voice ID", text: $elevenVoiceId)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Picker("Calidad", selection: $elevenModel) {
                            Text("Natural (más fiel a la voz)").tag("eleven_multilingual_v2")
                            Text("Rápida (Flash)").tag("eleven_flash_v2_5")
                        }
                    }
                    Picker(naturalVoice ? "Voz del iPhone (si falla)" : "Voz", selection: $voiceId) {
                        Text("Automática (la mejor instalada)").tag("")
                        ForEach(voices, id: \.identifier) { voice in
                            Text(VoiceCatalog.label(voice)).tag(voice.identifier)
                        }
                    }
                    VStack(alignment: .leading) {
                        Text("Velocidad")
                        Slider(value: $rate, in: 0.42...0.62)
                    }
                    if !voices.contains(where: { $0.quality != .default }) {
                        Text("⚠️ No tienes ninguna voz Premium instalada: por eso suena robótica. Descárgala gratis (instrucciones abajo).")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Toggle("Audio de alta calidad", isOn: $hqAudio)
                    Button("Probar voz") {
                        // Guarda primero lo que acabas de pegar, para probar esa voz.
                        KeychainStore.save(elevenKey.trimmingCharacters(in: .whitespacesAndNewlines),
                                           account: NaturalVoice.keychainAccount)
                        elevenVoiceId = elevenVoiceId.trimmingCharacters(in: .whitespacesAndNewlines)
                        assistant.previewVoice()
                    }
                    if let error = assistant.errorMessage, error.hasPrefix("Voz natural") {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("Voz")
                } footer: {
                    Text("Voz natural: pega tu clave y el Voice ID de ElevenLabs, toca Guardar y luego Probar voz. Si falla (clave mala o sin créditos), la app usa la voz del iPhone. Para la voz del iPhone, descarga una voz Premium: Ajustes del iPhone → Accesibilidad → Contenido leído → Voces → Español → elige una que diga «Premium» o «Mejorada» y descárgala. Luego vuelve aquí. «Audio de alta calidad» hace que la voz suene como música en vez de como una llamada. En Manos libres no se usa, porque el micrófono tiene que quedarse encendido para escucharte con la app cerrada.")
                }

                Section {
                    ScrollView {
                        Text(debug.text.isEmpty ? "Todavía no hay nada." : debug.text)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 220)
                    Button("Copiar registro") { UIPasteboard.general.string = debug.text }
                } header: {
                    Text("Registro")
                } footer: {
                    Text("Lo que hizo la app, paso a paso. «[fondo]» = con la app cerrada o el iPhone bloqueado.")
                }

                Section {
                    Toggle("Buscar en internet", isOn: $webSearch)
                } footer: {
                    Text("Claude busca en internet cuando no sabe algo o necesita datos actuales (noticias, precios, clima, horarios…). Cada búsqueda cuesta alrededor de 1 centavo de dólar de tu saldo de la API.")
                }

                Section {
                    ForEach(Usage.Kind.allCases, id: \.self) { kind in
                        LabeledContent(kind.rawValue, value: "\(Usage.count(kind))")
                    }
                    LabeledContent("Costo de búsquedas", value: String(format: "≈ $%.2f", Usage.searchCostDollars))
                } header: {
                    Text("Consumo del mes")
                } footer: {
                    Text("El gasto exacto de Claude y ElevenLabs lo ves en console.anthropic.com y elevenlabs.io. Con Haiku, cada pregunta normal cuesta una fracción de centavo; las fotos y las búsquedas cuestan más.")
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
                    Text("2. Activa Manos libres y di «Claude, ¿…?». También puedes tocar Hablar.")
                    Text("3. Para abrirla sin tocar la pantalla: botón de Acción → atajo «Preguntar a Claude», o «Oye Siri, preguntar a Claude Gafas».")
                }
                .font(.footnote)
            }
            .navigationTitle("Ajustes")
            .onAppear { voices = VoiceCatalog.spanishVoices() }
            .toolbar {
                Button("Guardar") {
                    KeychainStore.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
                    KeychainStore.save(elevenKey.trimmingCharacters(in: .whitespacesAndNewlines),
                                       account: NaturalVoice.keychainAccount)
                    elevenVoiceId = elevenVoiceId.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismiss()
                }
            }
        }
    }
}


/// Solo la primera vez: empareja el iPhone con las gafas por Wi-Fi Aware,
/// para que la cámara no tenga que pedirte conectarte al Wi-Fi de las gafas cada vez.
struct WiFiAwarePairingSheet: View {
    @ObservedObject private var glasses = GlassesCamera.shared

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "wifi").font(.system(size: 44)).foregroundStyle(.green)
            Text("Emparejar cámara de las gafas").font(.title2.bold())
            Text("Comprueba que este código coincide con el que te muestra el iPhone o las gafas, y toca Continuar. Solo se hace una vez.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if let handle = glasses.wifiAwarePairing {
                Text(handle.pairingCode)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                Button("Continuar") { handle.confirm() }
                    .buttonStyle(.borderedProminent)
                Button("Ahora no") { handle.cancel() }
            }
        }
        .padding(30)
        .presentationDetents([.medium])
    }
}

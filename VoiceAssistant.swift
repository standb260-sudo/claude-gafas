import AVFoundation
import AudioToolbox
import Speech
import SwiftUI

/// Escucha por el micrófono de las gafas, manda el texto a Claude
/// y lee la respuesta en voz alta por los altavoces de las gafas.
///
/// Modos:
/// - Manual: tocas Hablar.
/// - Manos libres: la app espera a que digas "Claude…" (también con la pantalla apagada).
/// - Conversación continua: después de cada respuesta vuelve a escuchar sola.
@MainActor
final class VoiceAssistant: NSObject, ObservableObject {
    static let shared = VoiceAssistant()

    enum State { case idle, waiting, listening, looking, thinking, speaking }
    enum ListenMode { case question, wakeWord }

    @Published var state: State = .idle
    @Published var transcript = ""
    @Published var reply = ""
    @Published var errorMessage: String?
    @Published var routeName = ""
    /// Lo último que oyó mientras espera "Claude" (para comprobar que te entiende).
    @Published var heard = ""
    /// Lo activa el atajo de Siri / botón de Acción para empezar a escuchar al abrir la app.
    @Published var listenWhenActive = false
    /// Manos libres: siempre esperando la palabra "Claude".
    @Published private(set) var handsFree = UserDefaults.standard.bool(forKey: "handsFree")

    /// Reconocedor de voz en español que funcione DENTRO del iPhone (sin internet).
    /// Es necesario para escuchar con la app en segundo plano: el reconocimiento por internet se corta.
    private let recognizer: SFSpeechRecognizer? = {
        let candidates = [Locale.current.identifier, "es-US", "es-MX", "es-ES"]
            .filter { $0.hasPrefix("es") }
        let recognizers = candidates.compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }
        return recognizers.first(where: { $0.supportsOnDeviceRecognition }) ?? recognizers.first
    }()

    /// ¿El reconocimiento funciona sin internet (y por tanto en segundo plano)?
    var recognizesOffline: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    private var audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var restartTimer: Timer?
    private let synthesizer = AVSpeechSynthesizer()

    private var listenMode: ListenMode = .question
    /// Lo que dijiste justo después de "Claude", antes de empezar la escucha de la pregunta.
    private var questionPrefix = ""
    private var history: [ClaudeClient.Message] = []
    private var currentTask: Task<Void, Never>?
    private var pendingSpeech = ""
    private var utterancesInFlight = 0
    private var streamFinished = true
    private var recentRestarts: [Date] = []

    private var continuousConversation: Bool {
        UserDefaults.standard.object(forKey: "continuous") as? Bool ?? true
    }

    override init() {
        super.init()
        synthesizer.delegate = self
        observeAudioInterruptions()
        GlassesCamera.shared.onTalkPressed = { [weak self] in self?.glassesButton(withPhoto: false) }
        GlassesCamera.shared.onLookPressed = { [weak self] in self?.glassesButton(withPhoto: true) }
    }

    // MARK: - Botón de las gafas (como VisionClaude)

    /// La siguiente pregunta lleva foto aunque no diga "esto" (doble pulsación).
    private var forcePhoto = false

    func glassesButton(withPhoto: Bool) {
        switch state {
        case .listening:
            // Segunda pulsación mientras escucha: enviar ya.
            if withPhoto { forcePhoto = true }
            finishListening()
        case .looking, .thinking, .speaking:
            // Interrumpe la respuesta y escucha otra vez.
            stopEverything()
            forcePhoto = withPhoto
            startListening(.question)
        case .idle, .waiting:
            forcePhoto = withPhoto
            startListening(.question)
        }
    }

    // MARK: - Permisos y arranque

    func requestPermissions() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
        }
        _ = await AVAudioApplication.requestRecordPermission()
    }

    func consumePendingListen() {
        if listenWhenActive {
            listenWhenActive = false
            if state == .idle || state == .waiting {
                startListening(.question)
            }
        } else if handsFree && state == .idle {
            micRetries = 0
            recentRestarts.removeAll()
            startListening(.wakeWord)
        } else {
            prepareMic()
        }
    }

    /// Deja el micrófono listo (con la app delante) para que el botón de las gafas
    /// funcione después con el iPhone bloqueado o en otra app.
    func prepareMic() {
        guard keepMicOn, state == .idle else { return }
        do {
            try startEngineIfNeeded()
        } catch {
            // Se volverá a intentar al pulsar el botón o al volver a la app.
        }
    }

    func setHandsFree(_ on: Bool) {
        handsFree = on
        UserDefaults.standard.set(on, forKey: "handsFree")
        if on {
            if state == .idle { startListening(.wakeWord) }
        } else {
            if state == .waiting {
                stopAudio(keepEngine: false)
                state = .idle
            } else if state == .idle && !keepMicOn {
                stopEngine()
            }
        }
    }

    // MARK: - Botón principal

    func toggle() {
        switch state {
        case .idle, .waiting: startListening(.question)
        case .listening: finishListening()
        case .looking, .thinking, .speaking:
            stopEverything()
            if handsFree { startListening(.wakeWord) }
        }
    }

    func resetConversation() {
        stopEverything()
        history.removeAll()
        transcript = ""
        reply = ""
        errorMessage = nil
        if handsFree { startListening(.wakeWord) }
    }

    // MARK: - Audio

    private var inPlaybackMode = false

    /// Para hablar usa el perfil de música del Bluetooth (A2DP): suena mucho mejor que el de llamada.
    private func switchToPlaybackIfNeeded() {
        guard !inPlaybackMode,
              UserDefaults.standard.object(forKey: "hqAudio") as? Bool ?? true,
              !audioEngine.isRunning
        else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
            inPlaybackMode = true
        } catch {
            // Si falla, sigue hablando por el perfil de llamada.
        }
    }

    /// Recibe el audio del micrófono (desde el hilo de audio) y lo pasa a la escucha actual.
    private final class MicBox: @unchecked Sendable {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?
        func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request = r; lock.unlock() }
        func append(_ buffer: AVAudioPCMBuffer) {
            lock.lock(); let r = request; lock.unlock()
            r?.append(buffer)
        }
    }
    private let micBox = MicBox()
    private var tonePlayer: AVAudioPlayerNode?
    private var speechPlayer: AVAudioPlayerNode?
    private let naturalVoice = NaturalVoice()
    /// Si ElevenLabs falla (clave mala, sin créditos), se usa la voz del iPhone hasta que reinicies la app.
    private var naturalVoiceFailed = false
    private var thinkingPulse: Task<Void, Never>?

    enum Tone { case listen, sent, cancel, pulse }

    /// Sonidos cortos por las gafas: empieza a escuchar (sube), enviado (dos toques),
    /// no se envió nada (baja) y un pulso suave mientras piensa.
    func play(_ tone: Tone) {
        guard audioEngine.isRunning, let player = tonePlayer, player.engine === audioEngine else { return }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let notes: [(Double, Double, Float)]  // (frecuencia, duración, volumen)
        switch tone {
        case .listen: notes = [(660, 0.07, 0.25), (990, 0.09, 0.25)]
        case .sent: notes = [(880, 0.05, 0.22), (0, 0.04, 0), (880, 0.05, 0.22)]
        case .cancel: notes = [(700, 0.08, 0.22), (440, 0.1, 0.22)]
        case .pulse: notes = [(520, 0.12, 0.08)]
        }
        let total = notes.reduce(0) { $0 + $1.1 }
        let frames = AVAudioFrameCount(total * format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let data = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = frames
        var i = 0
        for (freq, duration, volume) in notes {
            let n = Int(duration * format.sampleRate)
            for k in 0..<n where i < Int(frames) {
                let t = Double(k) / format.sampleRate
                let fade = min(1, min(Double(k), Double(n - k)) / 300)  // sin chasquidos
                data[i] = freq == 0 ? 0 : Float(sin(2 * .pi * freq * t) * fade) * volume
                i += 1
            }
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    private func startThinkingPulse() {
        thinkingPulse?.cancel()
        guard UserDefaults.standard.object(forKey: "thinkingSound") as? Bool ?? true else { return }
        thinkingPulse = Task { @MainActor in
            while !Task.isCancelled && (self.state == .thinking || self.state == .looking) {
                self.play(.pulse)
                try? await Task.sleep(nanoseconds: 1_400_000_000)
            }
        }
    }
    private var engineObserver: NSObjectProtocol?

    /// ¿Hay que mantener el micrófono encendido entre una pregunta y otra?
    private var keepMicOn: Bool { handsFree || continuousConversation || GlassesCamera.shared.buttonReady }

    private var engineBuilt = false

    private func installMicTap() {
        let box = micBox
        let input = audioEngine.inputNode
        input.removeTap(onBus: 0)
        // format: nil = el formato real del micrófono en este momento.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            box.append(buffer)
        }
    }

    private func startEngineIfNeeded() throws {
        if audioEngine.isRunning { return }
        try configureSession()

        // Primero intenta reutilizar el mismo micrófono: con la app cerrada,
        // iOS no deja crear uno nuevo, pero sí volver a arrancar el que ya existe.
        if engineBuilt {
            do {
                installMicTap()
                audioEngine.prepare()
                try audioEngine.start()
                log("Micrófono reanudado")
                return
            } catch {
                log("No se pudo reanudar el micrófono: \(error.localizedDescription)")
                if UIApplication.shared.applicationState == .background { throw error }
            }
        }

        audioEngine = AVAudioEngine()
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              input.inputFormat(forBus: 0).sampleRate > 0 else {
            throw NSError(domain: "ClaudeGafas", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "El micrófono de las gafas no está listo. Prueba otra vez."])
        }
        installMicTap()
        let player = AVAudioPlayerNode()
        audioEngine.attach(player)
        audioEngine.connect(player, to: audioEngine.mainMixerNode,
                            format: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        tonePlayer = player
        let voicePlayer = AVAudioPlayerNode()
        audioEngine.attach(voicePlayer)
        audioEngine.connect(voicePlayer, to: audioEngine.mainMixerNode, format: NaturalVoice.format)
        speechPlayer = voicePlayer
        audioEngine.prepare()
        try audioEngine.start()
        engineBuilt = true
        log("Micrófono encendido (\(routeName))")

        // Si cambia el audio (Bluetooth, Meta AI…), iOS para el micrófono: se vuelve a arrancar el mismo.
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                log("Cambió el audio de las gafas")
                guard self.keepMicOn || self.state == .listening || self.state == .waiting else { return }
                do {
                    try self.startEngineIfNeeded()
                } catch {
                    if self.handsFree { self.scheduleMicRetry() }
                }
            }
        }
    }

    private func stopEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
    }

    private func configureSession() throws {
        inPlaybackMode = false
        let session = AVAudioSession.sharedInstance()
        // .allowBluetooth = perfil HFP: usa el micrófono y los altavoces de las gafas.
        // Solo se cambia si hace falta: cambiarla en cada reinicio hace saltar el audio de las gafas.
        // .mixWithOthers: convive con otras apps de audio (música, Meta AI) y es menos fácil que iOS nos quite el micrófono.
        let options: AVAudioSession.CategoryOptions = [.allowBluetooth, .defaultToSpeaker, .mixWithOthers]
        if session.category != .playAndRecord || session.categoryOptions != options {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
        }
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        if let glasses = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
            try? session.setPreferredInput(glasses)
        }
        routeName = session.currentRoute.inputs.first?.portName ?? "Micrófono del iPhone"
    }

    func startListening(_ mode: ListenMode) {
        // Si iOS abrió la app en segundo plano antes de que tú la abrieras, no se puede encender
        // el micrófono todavía: se hará al abrir la app (evita los "Micrófono falló" del arranque).
        if !engineBuilt && UIApplication.shared.applicationState == .background {
            log("Esperando a que abras la app para encender el micrófono")
            state = .idle
            return
        }
        guard let key = KeychainStore.load(), !key.isEmpty else {
            errorMessage = "Primero pega tu API key en Ajustes (rueda de arriba)."
            state = .idle
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "El reconocimiento de voz no está disponible ahora."
            state = .idle
            return
        }
        // Evita un bucle si el reconocimiento falla una y otra vez.
        let now = Date()
        recentRestarts = recentRestarts.filter { now.timeIntervalSince($0) < 10 } + [now]
        if recentRestarts.count > 6 {
            recentRestarts.removeAll()
            errorMessage = "El micrófono se reinició demasiadas veces. Toca Hablar para probar otra vez."
            stopAudio()
            state = .idle
            return
        }

        silenceTimer?.invalidate()
        restartTimer?.invalidate()
        stopSpeaking()
        stopAudio()
        errorMessage = nil
        if mode == .wakeWord { questionPrefix = "" }
        transcript = questionPrefix
        listenMode = mode

        do {
            let newRequest = SFSpeechAudioBufferRecognitionRequest()
            newRequest.shouldReportPartialResults = true
            newRequest.taskHint = mode == .wakeWord ? .search : .dictation
            // Palabras que el reconocedor debe esperar (mejora nombres propios).
            newRequest.contextualStrings = ["Claude", "Oye Claude", "Santo Domingo", "República Dominicana",
                                            "Meta", "Ray-Ban", "ElevenLabs", "Anthropic", "iPhone", "WhatsApp"]
            // Reconocimiento dentro del iPhone: más rápido y funciona con mala señal.
            if recognizer.supportsOnDeviceRecognition {
                newRequest.requiresOnDeviceRecognition = true
            }
            request = newRequest

            // El micrófono se enciende una vez y queda encendido mientras haga falta:
            // iOS no deja volver a encenderlo con la app en segundo plano.
            try startEngineIfNeeded()
            micBox.set(newRequest)

            recognitionTask = recognizer.recognitionTask(with: newRequest) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                let failed = error != nil
                Task { @MainActor in
                    self?.handleRecognition(text: text, isFinal: isFinal, failed: failed, request: newRequest)
                }
            }

            micRetries = 0
            if errorMessage?.contains("micrófono") == true { errorMessage = nil }
            if mode == .question {
                state = .listening
                play(.listen)
                resetSilenceTimer(initial: questionPrefix.isEmpty)
            } else {
                state = .waiting
                // El reconocimiento de Apple dura ~1 minuto: se reinicia antes.
                restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.state == .waiting else { return }
                        self.recentRestarts.removeAll()
                        self.startListening(.wakeWord)
                    }
                }
            }
        } catch {
            log("Micrófono falló: \(error.localizedDescription)")
            stopAudio(keepEngine: false)
            state = .idle
            if handsFree {
                errorMessage = "El micrófono está ocupado (¿Meta AI o una llamada?). Lo intento de nuevo…"
                scheduleMicRetry()
            } else {
                errorMessage = "No pude usar el micrófono: \(error.localizedDescription)"
            }
        }
    }

    private var micRetries = 0

    /// Reintenta encender el micrófono unas cuantas veces (por ejemplo, cuando Meta AI lo suelta).
    private func scheduleMicRetry() {
        guard micRetries < 6 else {
            errorMessage = "No pude recuperar el micrófono. Abre la app para que vuelva a escucharte."
            return
        }
        micRetries += 1
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(micRetries) * 2_000_000_000)
            guard self.handsFree, self.state == .idle else { return }
            self.recentRestarts.removeAll()
            self.startListening(.wakeWord)
        }
    }

    /// Llamadas, Siri, Meta AI… iOS avisa cuando otra app toma o suelta el audio.
    private func observeAudioInterruptions() {
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    log("Otra app tomó el audio")
                    self.silenceTimer?.invalidate()
                    self.restartTimer?.invalidate()
                    self.stopAudio(keepEngine: false)
                    if self.state == .waiting || self.state == .listening { self.state = .idle }
                case .ended:
                    log("El audio volvió")
                    if self.handsFree && self.state == .idle {
                        self.micRetries = 0
                        self.recentRestarts.removeAll()
                        self.startListening(.wakeWord)
                    } else {
                        self.prepareMic()
                    }
                default:
                    break
                }
            }
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.audioEngine = AVAudioEngine()
                self.engineBuilt = false
                self.tonePlayer = nil
                self.speechPlayer = nil
                if self.handsFree { self.state = .idle; self.startListening(.wakeWord) }
            }
        }
    }

    private func handleRecognition(text: String?, isFinal: Bool, failed: Bool,
                                   request handledRequest: SFSpeechAudioBufferRecognitionRequest) {
        guard handledRequest === request else { return }  // ignora resultados de una escucha anterior

        switch state {
        case .waiting:
            if let text { heard = String(text.suffix(60)) }
            if let text, let question = Self.questionAfterWakeWord(in: text) {
                // ¡Dijo "Claude"!
                log("Oí «Claude». Pregunta hasta ahora: «\(question)»")
                restartTimer?.invalidate()
                // Escucha nueva y limpia para la pregunta (el modo "buscar palabra" deja de transcribir).
                questionPrefix = question
                startListening(.question)
            } else if isFinal || failed {
                restartWaiting()
            }

        case .listening:
            if let text {
                if listenMode == .wakeWord {
                    transcript = Self.questionAfterWakeWord(in: text) ?? transcript
                } else {
                    // Por si repites "Claude" al empezar la pregunta.
                    let cleaned = Self.questionAfterWakeWord(in: text).map { $0.isEmpty ? text : $0 } ?? text
                    transcript = questionPrefix.isEmpty ? cleaned : questionPrefix + " " + cleaned
                }
                resetSilenceTimer()
            }
            if isFinal || (failed && text == nil) {
                finishListening()
            }

        default:
            break
        }
    }

    private func restartWaiting() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if self.state == .waiting && self.handsFree {
                self.startListening(.wakeWord)
            }
        }
    }

    /// Devuelve lo que dijiste después de "Claude" (o nil si no lo dijiste).
    /// Incluye variantes porque el reconocedor en español a veces escribe "Clod" o "Cloud".
    static func questionAfterWakeWord(in text: String) -> String? {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "es"))
        // "Claude" y lo que suele entender el reconocedor en español: Claudia, Claudio, Clod, Cloud, Glod, Klaus…
        let pattern = #"\b(?:oye\s+|hola\s+|hey\s+)?(?:[ckg]l(?:a|o|ou|au|ao)u?[dt](?:e|i|io|ia|y)?s?|claus|klaus|cloe|clow|clau|cloude|claudette)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)),
              let range = Range(match.range, in: folded)
        else { return nil }
        // Los índices de 'folded' coinciden con 'text' en la práctica (mismo número de caracteres).
        let offset = folded.distance(from: folded.startIndex, to: range.upperBound)
        guard offset <= text.count else { return "" }
        let rest = text[text.index(text.startIndex, offsetBy: offset)...]
        return rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:¡!¿?").union(.whitespacesAndNewlines))
    }

    /// Se envía sola cuando dejas de hablar ~1 s (o a los 6 s si no dices nada).
    private func resetSilenceTimer(initial: Bool = false) {
        silenceTimer?.invalidate()
        let pause = UserDefaults.standard.object(forKey: "silencePause") as? Double ?? 1.0
        silenceTimer = Timer.scheduledTimer(withTimeInterval: initial ? 6 : pause, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishListening() }
        }
    }

    /// Momento en que terminaste de hablar (para medir cuánto tarda cada paso).
    private var questionEndedAt = Date()
    private func elapsed() -> String { String(format: "+%.1f s", Date().timeIntervalSince(questionEndedAt)) }
    private var lastQuestion = ""
    private var lastQuestionAt = Date.distantPast

    /// ¿Vale la pena mandar esto a Claude? Evita ruido, frases sueltas y repeticiones.
    static func isValidQuestion(_ text: String) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 3 else { return false }
        let words = clean.split(separator: " ")
        // Una sola palabra solo vale si es una pregunta corta conocida ("¿por qué?", "repite"…).
        if words.count == 1 {
            let w = clean.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            return ["porque", "por que", "repite", "otra", "gracias", "continua", "sigue", "explicame"].contains { w.hasPrefix($0) }
        }
        return true
    }

    func finishListening() {
        guard state == .listening else { return }
        log("Fin de escucha. Texto: «\(transcript)»")
        questionPrefix = ""
        silenceTimer?.invalidate()
        stopAudio()
        var text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        // Si solo dijiste "Claude" (o "Cloud"…), no es una pregunta.
        if Self.questionAfterWakeWord(in: text) == "" && text.split(separator: " ").count <= 2 { text = "" }
        if !text.isEmpty && !Self.isValidQuestion(text) {
            log("Descarto «\(text)»: no parece una pregunta")
            text = ""
        }
        if !text.isEmpty && text == lastQuestion && Date().timeIntervalSince(lastQuestionAt) < 4 {
            log("Descarto pregunta repetida")
            text = ""
        }
        if !text.isEmpty {
            lastQuestion = text
            lastQuestionAt = Date()
            questionEndedAt = Date()
            Usage.add(.questions)
        }
        play(text.isEmpty ? .cancel : .sent)
        guard !text.isEmpty else {
            forcePhoto = false
            // No dijo nada: fin de la conversación.
            if handsFree {
                startListening(.wakeWord)
            } else {
                if !keepMicOn { stopEngine() }
                state = .idle
            }
            return
        }
        currentTask = Task { await ask(text) }
    }

    /// Termina la escucha actual. El micrófono sigue encendido en Manos libres / conversación continua.
    private func stopAudio(keepEngine: Bool? = nil) {
        micBox.set(nil)
        if !(keepEngine ?? keepMicOn) {
            stopEngine()
        }
        request?.endAudio()
        request = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    func stopEverything() {
        silenceTimer?.invalidate()
        restartTimer?.invalidate()
        currentTask?.cancel()
        currentTask = nil
        stopAudio()
        stopSpeaking()
        streamFinished = true
        state = .idle
    }

    // MARK: - Claude

    /// Corta una tarea si tarda demasiado (la cámara puede colgarse con el iPhone bloqueado).
    static func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "ClaudeGafas", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "la cámara tardó demasiado"])
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    /// ¿La pregunta necesita ver lo que tienes delante?
    static func needsVision(_ text: String) -> Bool {
        // Solo frases que claramente piden mirar. («está», «qué es la masa»… ya no encienden la cámara.)
        let folded = " " + text.lowercased() + " "
        let triggers = [
            " esto", "qué es eso", "mira ", "mira,", "mira.", "qué ves", "que ves", "lo que veo",
            "estoy viendo", "estoy mirando", "tengo delante", "tengo enfrente", "frente a mí",
            "léeme", "leeme", "lee esto", "lee el", "lee la", "letrero", "cartel", "etiqueta",
            "este menú", "traduce", "tradúce", "toma una foto", "tómale una foto", "qué color es esto",
            " eso ", " eso?", " eso.", "pantalla", "qué dice", "qué pone", "lo que tengo"
        ]
        return triggers.contains { folded.contains($0) }
    }

    private func ask(_ text: String) async {
        reply = ""
        pendingSpeech = ""
        streamFinished = false

        var message = ClaudeClient.Message(role: "user", content: text)
        let camera = GlassesCamera.shared
        log("Enviando a Claude…")
        // Modo de cámara: "auto" (cuando lo pides o con 2 toques), "button" (solo con 2 toques), "off".
        let mode = UserDefaults.standard.string(forKey: "cameraMode") ?? "auto"
        let wantsPhoto = mode != "off" && (forcePhoto
            || UserDefaults.standard.bool(forKey: "photoEveryQuestion")
            || (mode == "auto" && Self.needsVision(text)))
        forcePhoto = false
        if camera.isRegistered && wantsPhoto {
            state = .looking
            startThinkingPulse()
            log("Tomando foto…")
            do {
                message.imageJPEG = try await Self.withTimeout(seconds: 15) { try await camera.capturePhoto() }
                log("Foto lista (\(elapsed()))")
                Usage.add(.photos)
            } catch {
                log("Foto falló: \(error.localizedDescription)")
                if error.localizedDescription.contains("Local Network") {
                    errorMessage = "La cámara necesita el permiso de Red local: Ajustes del iPhone → Privacidad y seguridad → Red local → activa Claude Gafas."
                }
                if Task.isCancelled { return }
                message = ClaudeClient.Message(
                    role: "user",
                    content: text + "\n\n(Nota: no se pudo tomar la foto con las gafas: \(error.localizedDescription))"
                )
            }
            if Task.isCancelled { return }
        }

        state = .thinking
        startThinkingPulse()
        history.append(message)
        // Mantiene la conversación corta para que responda rápido.
        if history.count > 20 { history.removeFirst(history.count - 20) }

        let model = UserDefaults.standard.string(forKey: "model") ?? ClaudeClient.defaultModel
        var client = ClaudeClient(apiKey: KeychainStore.load() ?? "", model: model)
        client.onSearch = {
            Task { @MainActor in
                log("Buscando en internet…")
                Usage.add(.searches)
            }
        }

        do {
            var first = true
            do {
                for try await chunk in client.stream(messages: history) {
                    if first { log("Llegó la respuesta (\(elapsed()))"); first = false }
                    reply += chunk
                    pendingSpeech += chunk
                    speakCompleteSentences()
                }
            } catch ClaudeClient.ClientError.searchUnavailable(let detail) {
                // La búsqueda falló: se responde igual, sin buscar.
                log("Búsqueda no disponible, respondo sin buscar (\(detail.prefix(80)))")
                client.useWebSearch = false
                for try await chunk in client.stream(messages: history) {
                    if first { log("Llegó la respuesta (\(elapsed()))"); first = false }
                    reply += chunk
                    pendingSpeech += chunk
                    speakCompleteSentences()
                }
            }
            history.append(ClaudeClient.Message(role: "assistant", content: reply))
            streamFinished = true
            flushSpeech()
        } catch {
            if history.last?.role == "user" {
                history.removeLast()
            }
            streamFinished = true
            log("Error con Claude: \(error.localizedDescription)")
            if !(error is CancellationError) && !Task.isCancelled {
                errorMessage = "Error con Claude: \(error.localizedDescription)"
                state = .idle
                if handsFree { startListening(.wakeWord) }
            }
        }
    }

    /// Qué hacer cuando termina de hablar.
    private func afterReply() {
        log("Terminó de hablar")
        Task { @MainActor in
            // Pequeña pausa para no grabar el final de su propia voz.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard self.state == .speaking || self.state == .thinking || self.state == .looking else { return }
            if self.continuousConversation {
                self.recentRestarts.removeAll()
                self.startListening(.question)
            } else if self.handsFree {
                self.startListening(.wakeWord)
            } else {
                if !self.keepMicOn { self.stopEngine() }
                self.state = .idle
            }
        }
    }

    // MARK: - Voz

    /// Empieza a hablar en cuanto llega la primera frase completa.
    private func speakCompleteSentences() {
        let enders: Set<Character> = [".", "!", "?", "\n", ":", ";"]
        guard let index = pendingSpeech.lastIndex(where: { enders.contains($0) }) else { return }
        let sentence = String(pendingSpeech[...index])
        pendingSpeech = String(pendingSpeech[pendingSpeech.index(after: index)...])
        speak(sentence)
    }

    private func flushSpeech() {
        let rest = pendingSpeech
        pendingSpeech = ""
        speak(rest)
        if utterancesInFlight == 0 {
            afterReply()
        }
    }

    private func speak(_ text: String) {
        let clean = text
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "#", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if utterancesInFlight == 0 { log("Hablando… (\(elapsed()))") }
        if useNaturalVoiceSetting { Usage.add(.voiceChars, clean.count) }
        utterancesInFlight += 1
        state = .speaking
        if useNaturalVoice(), let player = speechPlayer {
            naturalVoice.enqueue(clean, player: player) { [weak self] error in
                guard let self else { return }
                if let error {
                    log("Voz natural falló: \(error.localizedDescription). Uso la voz del iPhone.")
                    // Solo se desactiva si el error es permanente (clave, plan…); si no, la próxima frase lo reintenta.
                    if NaturalVoice.isPermanent(error) { self.naturalVoiceFailed = true }
                    self.errorMessage = "Voz natural: \(error.localizedDescription)"
                    self.synthesizer.speak(Self.makeUtterance(clean))  // termina con utteranceEnded
                } else {
                    self.utteranceEnded()
                }
            }
            return
        }
        switchToPlaybackIfNeeded()
        synthesizer.speak(Self.makeUtterance(clean))
    }

    private var useNaturalVoiceSetting: Bool { NaturalVoice.isEnabled && !naturalVoiceFailed }

    /// ¿Usar la voz de ElevenLabs? Necesita el micrófono/altavoz de la app encendido.
    private func useNaturalVoice() -> Bool {
        guard NaturalVoice.isEnabled, !naturalVoiceFailed else { return false }
        if !audioEngine.isRunning { try? startEngineIfNeeded() }
        return audioEngine.isRunning && speechPlayer?.engine === audioEngine
    }

    static func makeUtterance(_ text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = VoiceCatalog.selectedVoice()
        let rate = UserDefaults.standard.object(forKey: "rate") as? Double ?? 0.52
        utterance.rate = Float(rate)
        return utterance
    }

    /// Para el botón "Probar voz" de Ajustes.
    func previewVoice() {
        guard state == .idle else { return }
        synthesizer.stopSpeaking(at: .immediate)
        naturalVoice.stop(player: speechPlayer)
        naturalVoiceFailed = false
        let sample = "Hola, soy Claude. Así sueno en tus gafas."
        if useNaturalVoice(), let player = speechPlayer {
            naturalVoice.enqueue(sample, player: player) { [weak self] error in
                if let error {
                    self?.errorMessage = "Voz natural: \(error.localizedDescription)"
                    self?.synthesizer.speak(Self.makeUtterance(sample))
                }
            }
            return
        }
        switchToPlaybackIfNeeded()
        synthesizer.speak(Self.makeUtterance(sample))
    }

    private func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        naturalVoice.stop(player: speechPlayer)
        utterancesInFlight = 0
    }

    fileprivate func utteranceEnded() {
        guard utterancesInFlight > 0 else { return }
        utterancesInFlight -= 1
        if utterancesInFlight == 0 && streamFinished && state == .speaking {
            afterReply()
        }
    }
}

extension VoiceAssistant: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in VoiceAssistant.shared.utteranceEnded() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in VoiceAssistant.shared.utteranceEnded() }
    }
}

/// Voces en español instaladas en el iPhone, de mejor a peor calidad.
enum VoiceCatalog {
    static func spanishVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("es") }
            .sorted { score($0) > score($1) }
    }

    private static func score(_ voice: AVSpeechSynthesisVoice) -> Int {
        // Calidad primero (Premium > Mejorada > Normal); a igualdad, acento latino.
        voice.quality.rawValue * 10 + (voice.language == "es-ES" ? 0 : 1)
    }

    static func selectedVoice() -> AVSpeechSynthesisVoice? {
        if let id = UserDefaults.standard.string(forKey: "voiceId"),
           let voice = AVSpeechSynthesisVoice(identifier: id) {
            return voice
        }
        return spanishVoices().first ?? AVSpeechSynthesisVoice(language: "es-MX")
    }

    static func label(_ voice: AVSpeechSynthesisVoice) -> String {
        let quality: String
        switch voice.quality {
        case .premium: quality = " · Premium"
        case .enhanced: quality = " · Mejorada"
        default: quality = ""
        }
        return "\(voice.name) (\(voice.language))\(quality)"
    }
}

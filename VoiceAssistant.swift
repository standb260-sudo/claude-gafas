import AVFoundation
import Speech
import SwiftUI

/// Escucha por el micrófono de las gafas, manda el texto a Claude
/// y lee la respuesta en voz alta por los altavoces de las gafas.
@MainActor
final class VoiceAssistant: NSObject, ObservableObject {
    static let shared = VoiceAssistant()

    enum State { case idle, listening, thinking, speaking }

    @Published var state: State = .idle
    @Published var transcript = ""
    @Published var reply = ""
    @Published var errorMessage: String?
    @Published var routeName = ""
    /// Lo activa el atajo de Siri / botón de Acción para empezar a escuchar al abrir la app.
    @Published var listenWhenActive = false

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "es-ES"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private let synthesizer = AVSpeechSynthesizer()

    private var history: [ClaudeClient.Message] = []
    private var currentTask: Task<Void, Never>?
    private var pendingSpeech = ""
    private var utterancesInFlight = 0
    private var streamFinished = true

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - Permisos

    func requestPermissions() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
        }
        _ = await AVAudioApplication.requestRecordPermission()
    }

    func consumePendingListen() {
        guard listenWhenActive else { return }
        listenWhenActive = false
        if state == .idle {
            startListening()
        }
    }

    // MARK: - Botón principal

    func toggle() {
        switch state {
        case .idle: startListening()
        case .listening: finishListening()
        case .thinking, .speaking: stopEverything()
        }
    }

    func resetConversation() {
        stopEverything()
        history.removeAll()
        transcript = ""
        reply = ""
        errorMessage = nil
    }

    // MARK: - Audio

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // .allowBluetooth = perfil HFP: usa el micrófono y los altavoces de las gafas.
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        if let glasses = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
            try? session.setPreferredInput(glasses)
        }
        routeName = session.currentRoute.inputs.first?.portName ?? "Micrófono del iPhone"
    }

    func startListening() {
        guard let key = KeychainStore.load(), !key.isEmpty else {
            errorMessage = "Primero pega tu API key en Ajustes (rueda de arriba)."
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "El reconocimiento de voz no está disponible ahora."
            return
        }

        stopSpeaking()
        errorMessage = nil
        transcript = ""

        do {
            try configureSession()

            let newRequest = SFSpeechAudioBufferRecognitionRequest()
            newRequest.shouldReportPartialResults = true
            request = newRequest

            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                newRequest.append(buffer)
            }
            audioEngine.prepare()
            try audioEngine.start()

            recognitionTask = recognizer.recognitionTask(with: newRequest) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                let failed = error != nil
                Task { @MainActor in
                    guard let self, self.state == .listening else { return }
                    if let text {
                        self.transcript = text
                        self.resetSilenceTimer()
                    }
                    if isFinal || (failed && text == nil) {
                        self.finishListening()
                    }
                }
            }

            state = .listening
            resetSilenceTimer(initial: true)
        } catch {
            errorMessage = "No pude usar el micrófono: \(error.localizedDescription)"
            stopAudio()
            state = .idle
        }
    }

    /// Se envía sola cuando dejas de hablar ~1,5 s (o a los 6 s si no dices nada).
    private func resetSilenceTimer(initial: Bool = false) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: initial ? 6 : 1.5, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishListening() }
        }
    }

    func finishListening() {
        guard state == .listening else { return }
        silenceTimer?.invalidate()
        stopAudio()
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            state = .idle
            return
        }
        currentTask = Task { await ask(text) }
    }

    private func stopAudio() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        request = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    func stopEverything() {
        silenceTimer?.invalidate()
        currentTask?.cancel()
        currentTask = nil
        stopAudio()
        stopSpeaking()
        streamFinished = true
        state = .idle
    }

    // MARK: - Claude

    private func ask(_ text: String) async {
        state = .thinking
        reply = ""
        pendingSpeech = ""
        streamFinished = false
        history.append(ClaudeClient.Message(role: "user", content: text))

        let model = UserDefaults.standard.string(forKey: "model") ?? ClaudeClient.defaultModel
        let client = ClaudeClient(apiKey: KeychainStore.load() ?? "", model: model)

        do {
            for try await chunk in client.stream(messages: history) {
                reply += chunk
                pendingSpeech += chunk
                speakCompleteSentences()
            }
            history.append(ClaudeClient.Message(role: "assistant", content: reply))
            streamFinished = true
            flushSpeech()
        } catch {
            if history.last?.role == "user" {
                history.removeLast()
            }
            streamFinished = true
            if !(error is CancellationError) && !Task.isCancelled {
                errorMessage = "Error con Claude: \(error.localizedDescription)"
                state = .idle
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
            state = .idle
        }
    }

    private func speak(_ text: String) {
        let clean = text
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "#", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = AVSpeechSynthesisVoice(language: "es-MX")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterancesInFlight += 1
        state = .speaking
        synthesizer.speak(utterance)
    }

    private func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        utterancesInFlight = 0
    }

    fileprivate func utteranceEnded() {
        utterancesInFlight = max(0, utterancesInFlight - 1)
        if utterancesInFlight == 0 && streamFinished && state == .speaking {
            state = .idle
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

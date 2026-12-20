import AVFoundation
import Foundation

/// Voz natural de ElevenLabs: manda cada frase a ElevenLabs y reproduce el audio en orden.
/// Mientras suena una frase, ya se está pidiendo la siguiente, para que no haya pausas.
@MainActor
final class NaturalVoice {
    static let keychainAccount = "elevenlabs-api-key"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "naturalVoice")
            && !(UserDefaults.standard.string(forKey: "elevenVoiceId") ?? "").isEmpty
            && KeychainStore.load(account: keychainAccount) != nil
    }

    enum VoiceError: LocalizedError {
        case http(Int, String)
        var errorDescription: String? {
            switch self {
            case .http(401, _): return "La clave de ElevenLabs no es válida."
            case .http(let code, let body): return "ElevenLabs HTTP \(code): \(body.prefix(150))"
            }
        }
    }

    /// 16 kHz, 16 bits, mono: llega rápido y suena bien por las gafas.
    static let sampleRate = 16_000.0
    static let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

    private var chain: Task<Void, Never>?
    private var lastFetch: Task<Data, Error>?
    private var generation = 0

    /// Pone una frase en la cola. `onDone` se llama cuando termina de sonar (o si falla, con el error).
    func enqueue(_ text: String, player: AVAudioPlayerNode, onDone: @escaping (Error?) -> Void) {
        let myGeneration = generation
        // Las frases se piden de una en una (como mucho una por adelantado mientras suena la anterior):
        // el plan de ElevenLabs limita cuántas peticiones simultáneas se pueden hacer.
        let previousFetch = lastFetch
        let fetch = Task { () throws -> Data in
            _ = try? await previousFetch?.value
            return try await Self.synthesizeWithRetry(text)
        }
        lastFetch = fetch
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            guard let self, self.generation == myGeneration else { return }
            do {
                let pcm = try await fetch.value
                guard self.generation == myGeneration, let buffer = Self.buffer(from: pcm) else {
                    onDone(nil)
                    return
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                        continuation.resume()
                    }
                    if !player.isPlaying { player.play() }
                }
                onDone(nil)
            } catch {
                onDone(error)
            }
        }
    }

    /// Corta todo lo que esté sonando o en cola.
    func stop(player: AVAudioPlayerNode?) {
        generation += 1
        chain?.cancel()
        chain = nil
        lastFetch?.cancel()
        lastFetch = nil
        player?.stop()
    }

    /// Si ElevenLabs dice "demasiadas peticiones" (429), espera un momento y reintenta.
    private static func synthesizeWithRetry(_ text: String) async throws -> Data {
        for attempt in 0..<3 {
            do {
                return try await synthesize(text)
            } catch VoiceError.http(429, _) where attempt < 2 {
                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 600_000_000)
            }
        }
        return try await synthesize(text)
    }

    /// Errores que no se arreglan reintentando (clave mala, sin plan, voz inexistente).
    static func isPermanent(_ error: Error) -> Bool {
        if case VoiceError.http(let code, _) = error { return [401, 402, 403, 404].contains(code) }
        return false
    }

    private static func synthesize(_ text: String) async throws -> Data {
        let voiceId = UserDefaults.standard.string(forKey: "elevenVoiceId") ?? ""
        // "eleven_flash_v2_5" = rápida; "eleven_multilingual_v2" = más fiel a la voz, un poco más lenta.
        let model = UserDefaults.standard.string(forKey: "elevenModel") ?? "eleven_multilingual_v2"
        let key = KeychainStore.load(account: keychainAccount) ?? ""
        var components = URLComponents(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)")!
        components.queryItems = [URLQueryItem(name: "output_format", value: "pcm_16000")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.timeoutInterval = 15
        let body: [String: Any] = [
            "text": text,
            "model_id": model,
            // Más parecida a la voz original (similarity_boost alto).
            "voice_settings": ["stability": 0.5, "similarity_boost": 0.85, "use_speaker_boost": true]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw VoiceError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    /// PCM de 16 bits → buffer de audio que entiende el iPhone.
    private static func buffer(from pcm: Data) -> AVAudioPCMBuffer? {
        let count = pcm.count / 2
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let out = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(count)
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                out[i] = Float(Int16(littleEndian: samples[i])) / 32768
            }
        }
        return buffer
    }
}

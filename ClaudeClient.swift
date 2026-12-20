import Foundation

/// Cliente mínimo de la API de Claude (Messages API) con respuestas en streaming.
struct ClaudeClient {
    struct Message {
        let role: String
        let content: String
        /// Foto de la cámara de las gafas (JPEG), si la pregunta la necesitaba.
        var imageJPEG: Data? = nil
    }

    enum ClientError: LocalizedError {
        case http(Int, String)

        var errorDescription: String? {
            switch self {
            case .http(let code, let body):
                if code == 401 { return "La API key no es válida. Revísala en Ajustes." }
                if code == 0 { return body }
                return "HTTP \(code): \(body.prefix(200))"
            }
        }
    }

    static let defaultModel = "claude-haiku-5-5"

    static let systemPrompt = """
    Eres Claude y hablas con el usuario a través de sus gafas inteligentes. \
    Tu respuesta se leerá en voz alta, así que responde en español, de forma breve y natural \
    (normalmente de 1 a 3 frases), sin listas, sin markdown, sin emojis y sin enlaces. \
    Si el mensaje trae una foto, es lo que el usuario está viendo ahora mismo con sus gafas: \
    descríbela o úsala para responder como si lo estuvieras viendo con él. \
    El usuario te llama diciendo «Claude»; el reconocimiento de voz a veces lo escribe como \
    «cloud», «clod» o «nube»: no lo menciones ni preguntes por eso, responde directamente.
    """

    /// Fecha, hora y zona horaria del iPhone, para que Claude pueda decir la hora o el día.
    static func currentContext() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es")
        formatter.dateFormat = "EEEE d 'de' MMMM 'de' yyyy, h:mm a"
        let zone = TimeZone.current
        return "\n\nAhora mismo es \(formatter.string(from: Date())) (hora local del usuario, zona \(zone.identifier))."
    }

    let apiKey: String
    var model: String = ClaudeClient.defaultModel

    /// Solo se envía la foto más reciente, para que cada pregunta sea rápida y barata.
    static func encode(_ messages: [Message]) -> [[String: Any]] {
        let lastImageIndex = messages.lastIndex(where: { $0.imageJPEG != nil })
        return messages.enumerated().map { index, message in
            if index == lastImageIndex, let jpeg = message.imageJPEG {
                return [
                    "role": message.role,
                    "content": [
                        [
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": "image/jpeg",
                                "data": jpeg.base64EncodedString()
                            ]
                        ],
                        ["type": "text", "text": message.content]
                    ]
                ]
            }
            return ["role": message.role, "content": message.content]
        }
    }

    func stream(messages: [Message]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
                    request.httpMethod = "POST"
                    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                    request.setValue("application/json", forHTTPHeaderField: "content-type")

                    let body: [String: Any] = [
                        "model": model,
                        "max_tokens": 300,
                        "stream": true,
                        "system": Self.systemPrompt + Self.currentContext(),
                        "messages": Self.encode(messages)
                    ]
                    request.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status != 200 {
                        var text = ""
                        for try await line in bytes.lines { text += line }
                        throw ClientError.http(status, text)
                    }

                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard let data = json.data(using: .utf8),
                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }

                        let type = event["type"] as? String
                        if type == "content_block_delta",
                           let delta = event["delta"] as? [String: Any],
                           let text = delta["text"] as? String {
                            continuation.yield(text)
                        } else if type == "message_stop" {
                            break
                        } else if type == "error" {
                            let message = (event["error"] as? [String: Any])?["message"] as? String ?? "Error desconocido"
                            throw ClientError.http(0, message)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

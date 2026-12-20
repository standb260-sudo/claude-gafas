import Foundation

/// Cuenta lo que se usa cada mes, para saber cuánto cuesta la app (se ve en Ajustes → Consumo del mes).
enum Usage {
    enum Kind: String, CaseIterable {
        case questions = "Preguntas a Claude"
        case searches = "Búsquedas en internet"
        case photos = "Fotos enviadas"
        case voiceChars = "Caracteres de voz natural"
    }

    private static var monthKey: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        return "usage-" + f.string(from: Date())
    }

    static func add(_ kind: Kind, _ amount: Int = 1) {
        var counts = UserDefaults.standard.dictionary(forKey: monthKey) as? [String: Int] ?? [:]
        counts[kind.rawValue, default: 0] += amount
        UserDefaults.standard.set(counts, forKey: monthKey)
    }

    static func count(_ kind: Kind) -> Int {
        (UserDefaults.standard.dictionary(forKey: monthKey) as? [String: Int])?[kind.rawValue] ?? 0
    }

    /// Solo lo que tiene precio fijo conocido: búsquedas (~1 centavo cada una).
    static var searchCostDollars: Double { Double(count(.searches)) * 0.01 }
}

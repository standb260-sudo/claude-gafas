import Foundation
import SwiftUI

/// Registro de lo que hace la app (se ve en Ajustes → Registro), para saber dónde se corta.
@MainActor
final class DebugLog: ObservableObject {
    static let shared = DebugLog()
    @Published private(set) var lines: [String] = []

    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ message: String) {
        let background = UIApplication.shared.applicationState == .background ? " [fondo]" : ""
        lines.append("\(formatter.string(from: Date()))\(background) \(message)")
        if lines.count > 60 { lines.removeFirst(lines.count - 60) }
    }

    var text: String { lines.joined(separator: "\n") }
}

/// Atajo: log("…")
@MainActor func log(_ message: String) { DebugLog.shared.add(message) }

import Foundation
import MWDATCamera
import MWDATCore
import SwiftUI
import UIKit

/// Toma fotos con la cámara de las Ray-Ban Meta usando el kit oficial de Meta
/// (Meta Wearables Device Access Toolkit). La app Meta AI hace de puente.
@MainActor
final class GlassesCamera: ObservableObject {
    static let shared = GlassesCamera()

    enum CameraError: LocalizedError {
        case sdkNotReady, notRegistered, noPermission, noGlasses, timeout, noFrame

        var errorDescription: String? {
            switch self {
            case .sdkNotReady: return "El kit de las gafas no se pudo iniciar."
            case .notRegistered: return "Conecta la app con tus gafas en Ajustes → Cámara de las gafas."
            case .noPermission: return "Falta el permiso de cámara. Dalo en Ajustes → Cámara de las gafas."
            case .noGlasses: return "No encuentro las gafas. Póntelas y revisa que estén conectadas."
            case .timeout: return "Las gafas tardaron demasiado en abrir la cámara."
            case .noFrame: return "No llegó ninguna imagen de las gafas."
            }
        }
    }

    @Published private(set) var registrationState: RegistrationState = .unavailable
    @Published private(set) var hasActiveDevice = false
    @Published private(set) var cameraPermissionGranted = false
    @Published var lastPhoto: UIImage?
    @Published var lastError: String?

    private var configured = false
    private var deviceSelector: AutoDeviceSelector?
    private var session: DeviceSession?
    private var observers: [Task<Void, Never>] = []

    var isRegistered: Bool { registrationState == .registered }

    /// Se llama una vez al abrir la app.
    func configure() {
        guard !configured else { return }
        do {
            try Wearables.configure()
        } catch {
            lastError = "No pude iniciar el kit de Meta: \(error.localizedDescription)"
            return
        }
        configured = true
        let wearables = Wearables.shared
        registrationState = wearables.registrationState
        let selector = AutoDeviceSelector(wearables: wearables)
        deviceSelector = selector

        observers.append(Task { [weak self] in
            for await state in wearables.registrationStateStream() {
                self?.registrationState = state
                if state == .registered { await self?.refreshPermission() }
            }
        })
        observers.append(Task { [weak self] in
            for await device in selector.activeDeviceStream() {
                self?.hasActiveDevice = device != nil
            }
        })
        Task { await refreshPermission() }
    }

    // MARK: - Registro y permisos (se hacen una vez, desde Ajustes)

    /// Abre la app Meta AI para aprobar ClaudeGafas.
    func register() async {
        lastError = nil
        do {
            try await Wearables.shared.startRegistration()
        } catch {
            lastError = "No se pudo conectar con Meta AI: \(error.localizedDescription)"
        }
    }

    /// Abre la app Meta AI para dar permiso de cámara.
    func requestCameraPermission() async {
        lastError = nil
        do {
            cameraPermissionGranted = try await Wearables.shared.requestPermission(.camera) == .granted
            if !cameraPermissionGranted { lastError = "Permiso de cámara denegado." }
        } catch {
            lastError = "No se pudo pedir el permiso: \(error.localizedDescription)"
        }
    }

    func refreshPermission() async {
        guard configured, isRegistered else { return }
        cameraPermissionGranted = (try? await Wearables.shared.checkPermissionStatus(.camera)) == .granted
    }

    /// Meta AI vuelve a nuestra app con un enlace claudegafas://…
    func handleURL(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
        else { return }
        Task {
            do {
                _ = try await Wearables.shared.handleUrl(url)
                await refreshPermission()
            } catch {
                lastError = "Error al volver de Meta AI: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Foto

    /// Abre la cámara de las gafas, espera una imagen nítida, la devuelve como JPEG y apaga la cámara.
    func capturePhoto() async throws -> Data {
        guard configured, let selector = deviceSelector else { throw CameraError.sdkNotReady }
        guard isRegistered else { throw CameraError.notRegistered }
        if !cameraPermissionGranted { await refreshPermission() }
        guard cameraPermissionGranted else { throw CameraError.noPermission }

        let session = try await startedSession(selector: selector)

        // .raw = imágenes ya decodificadas; .high = 720x1280, suficiente para leer carteles.
        let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 7)
        guard let camera = try session.addCamera(config: config) else { throw CameraError.noGlasses }
        defer { camera.stop() }

        let tokens = ListenerTokenBag()
        defer { tokens.clear() }
        let collector = FrameCollector()

        camera.stream.videoFramePublisher.listen { frame in
            guard let image = frame.makeUIImage() else { return }
            collector.add(image)
        }.store(in: tokens)
        camera.stream.errorPublisher.listen { error in
            collector.fail(error.localizedDescription)
        }.store(in: tokens)

        camera.stream.start()

        // Espera unos fotogramas para que la cámara ajuste la luz (máx. 15 s, incluye conectar el Wi-Fi).
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let message = collector.errorMessage {
                throw NSError(domain: "GlassesCamera", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            if collector.count >= 4 { break }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        guard let image = collector.latest else {
            throw collector.count == 0 ? CameraError.timeout : CameraError.noFrame
        }
        lastPhoto = image
        guard let jpeg = image.jpegData(compressionQuality: 0.7) else { throw CameraError.noFrame }
        return jpeg
    }

    private func startedSession(selector: AutoDeviceSelector) async throws -> DeviceSession {
        if let session, session.state == .started { return session }
        session?.stop()
        session = nil

        let newSession = try Wearables.shared.createSession(deviceSelector: selector)
        session = newSession
        try newSession.start()

        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            switch newSession.state {
            case .started:
                return newSession
            case .stopped:
                session = nil
                throw CameraError.noGlasses
            default:
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        newSession.stop()
        session = nil
        throw CameraError.timeout
    }
}

/// Guarda las imágenes que llegan desde el hilo del kit de Meta.
private final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _latest: UIImage?
    private var _count = 0
    private var _error: String?

    func add(_ image: UIImage) {
        lock.lock(); _latest = image; _count += 1; lock.unlock()
    }

    func fail(_ message: String) {
        lock.lock(); _error = message; lock.unlock()
    }

    var latest: UIImage? { lock.lock(); defer { lock.unlock() }; return _latest }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    var errorMessage: String? { lock.lock(); defer { lock.unlock() }; return _error }
}

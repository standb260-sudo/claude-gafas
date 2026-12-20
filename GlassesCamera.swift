import Foundation
import MWDATCamera
import MWDATCore
import MWDATInputs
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
    /// Código que se muestra la primera vez que el iPhone se empareja con las gafas por Wi-Fi Aware.
    @Published var wifiAwarePairing: WiFiAwarePairingHandle?

    // Cámara "caliente": se deja abierta un rato para que las siguientes fotos sean instantáneas
    // y no vuelva a pedir conectarse al Wi-Fi de las gafas.
    private var camera: MWDATCamera.Camera?
    private var cameraTokens = ListenerTokenBag()
    private let collector = FrameCollector()
    private var idleTask: Task<Void, Never>?

    /// Botón de las gafas: una pulsación = hablar; doble pulsación = hablar con foto.
    var onTalkPressed: (() -> Void)?
    var onLookPressed: (() -> Void)?
    @Published private(set) var buttonReady = false
    /// Por qué el botón no está disponible (se muestra en Ajustes).
    @Published private(set) var buttonStatus = "Buscando las gafas…"
    private var inputs: Inputs?
    private var inputsTask: Task<Void, Never>?
    private var inputTokens = ListenerTokenBag()
    private var photoWaiter: CheckedContinuation<Data?, Never>?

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
                if state == .registered {
                    await self?.refreshPermission()
                    await self?.connectButton()
                }
            }
        })
        observers.append(Task { [weak self] in
            for await state in wearables.wiFiAwarePairingUpdates {
                switch state {
                case let .awaitingConfirmation(handle):
                    self?.wifiAwarePairing = handle
                case .finished:
                    self?.wifiAwarePairing = nil
                @unknown default:
                    break
                }
            }
        })
        observers.append(Task { [weak self] in
            for await device in selector.activeDeviceStream() {
                self?.hasActiveDevice = device != nil
                if device != nil { await self?.connectButton() } else { self?.buttonReady = false }
            }
        })
        Task { await refreshPermission() }
    }

    // MARK: - Botón de las gafas

    /// Abre una sesión con las gafas y escucha su botón de captura.
    func connectButton() async {
        guard configured, let selector = deviceSelector else { buttonStatus = "El kit de Meta no se inició."; return }
        guard isRegistered else { buttonStatus = "Conecta la app con tus gafas (abajo)."; return }
        guard hasActiveDevice else { buttonStatus = "No veo las gafas: póntelas y ábrelas."; return }
        guard inputs == nil else { return }
        do {
            buttonStatus = "Conectando con las gafas…"
            let session = try await startedSession(selector: selector)
            let config = InputsConfiguration(sources: [.captureButton], consumeBack: false)
            guard let newInputs = try session.addInputs(configuration: config) else {
                buttonStatus = "Las gafas no dejaron usar el botón (sesión no iniciada)."
                return
            }
            inputs = newInputs
            newInputs.errorPublisher.listen { [weak self] error in
                Task { @MainActor in
                    self?.buttonStatus = "Error del botón: \(error)"
                    self?.buttonReady = false
                }
            }.store(in: inputTokens)
            buttonReady = true
            buttonStatus = "Listo ✓"
            inputsTask?.cancel()
            inputsTask = Task { [weak self] in
                for await event in newInputs.events {
                    if case .capture(let press, _, _) = event {
                        switch press {
                        case .doublePress: self?.onLookPressed?()
                        case .shortPress: self?.onTalkPressed?()
                        default: break
                        }
                    }
                }
                // El flujo terminó (gafas apagadas, error): se volverá a conectar cuando vuelvan.
                self?.inputs = nil
                self?.buttonReady = false
            }
        } catch {
            buttonReady = false
            buttonStatus = "No se pudo usar el botón: \(error.localizedDescription)"
        }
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

    /// Toma una foto con las gafas. La primera vez abre la cámara (unos segundos);
    /// si preguntas otra vez en menos de 1 minuto, la foto es casi instantánea.
    func capturePhoto() async throws -> Data {
        guard configured, let selector = deviceSelector else { throw CameraError.sdkNotReady }
        guard isRegistered else { throw CameraError.notRegistered }
        if !cameraPermissionGranted { await refreshPermission() }
        guard cameraPermissionGranted else { throw CameraError.noPermission }

        idleTask?.cancel()
        let startCount: Int
        if camera == nil {
            let session = try await startedSession(selector: selector)
            // Video por Bluetooth (504x896, 15 fps): funciona con la app cerrada y sin pedir Wi-Fi.
            // La foto que se manda a Claude es una foto de verdad (nítida), no este video.
            let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
            guard let newCamera = try session.addCamera(config: config) else {
                throw CameraError.noGlasses
            }
            collector.reset()
            let tokens = ListenerTokenBag()
            let collector = self.collector
            newCamera.stream.videoFramePublisher.listen { frame in
                guard let image = frame.makeUIImage() else { return }
                collector.add(image)
            }.store(in: tokens)
            newCamera.stream.photoDataPublisher.listen { [weak self] photo in
                Task { @MainActor in self?.finishPhoto(photo.data) }
            }.store(in: tokens)
            newCamera.stream.errorPublisher.listen { [weak self] error in
                if error == .photoCaptureFailed {
                    Task { @MainActor in self?.finishPhoto(nil) }
                    return
                }
                let text = "\(error)"
                if text.localizedCaseInsensitiveContains("local network") || error.localizedDescription.contains("Local Network") {
                    collector.fail("Falta el permiso de Red local: Ajustes del iPhone → Privacidad y seguridad → Red local → activa Claude Gafas.")
                } else {
                    collector.fail(error.localizedDescription)
                }
            }.store(in: tokens)
            cameraTokens = tokens
            camera = newCamera
            newCamera.stream.start()
            startCount = 0
        } else {
            startCount = collector.count
        }

        // Cámara recién abierta: espera unos fotogramas para que ajuste la luz.
        // Cámara ya abierta: basta con el siguiente fotograma.
        let needed = startCount == 0 ? 8 : startCount + 2
        let deadline = Date().addingTimeInterval(startCount == 0 ? 20 : 5)
        while Date() < deadline {
            if let message = collector.errorMessage {
                closeCamera()
                throw NSError(domain: "GlassesCamera", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            if collector.count >= needed { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let frame = collector.latest else {
            closeCamera()
            throw CameraError.timeout
        }
        // Foto de verdad (nítida); si tarda o falla, se usa el fotograma del video.
        if let photo = await stillPhoto(), let image = UIImage(data: photo) {
            lastPhoto = image
            scheduleIdleClose()
            return Self.resizedJPEG(image) ?? photo
        }
        lastPhoto = frame
        scheduleIdleClose()
        guard let jpeg = frame.jpegData(compressionQuality: 0.8) else { throw CameraError.noFrame }
        return jpeg
    }

    private func stillPhoto(timeout: TimeInterval = 6) async -> Data? {
        guard let stream = camera?.stream, photoWaiter == nil else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            photoWaiter = continuation
            guard stream.capturePhoto(format: .jpeg) else {
                finishPhoto(nil)
                return
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finishPhoto(nil)
            }
        }
    }

    private func finishPhoto(_ data: Data?) {
        let waiter = photoWaiter
        photoWaiter = nil
        waiter?.resume(returning: data)
    }

    /// Reduce la foto a 1568 px como máximo: Claude la ve igual de bien y llega antes.
    private static func resizedJPEG(_ image: UIImage) -> Data? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        let scale = min(1, 1568 / max(w, h))
        guard scale < 1 else { return image.jpegData(compressionQuality: 0.85) }
        let size = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.jpegData(compressionQuality: 0.85)
    }

    private func scheduleIdleClose() {
        idleTask?.cancel()
        // Por defecto la cámara (y su luz) se apaga en cuanto tiene la foto.
        guard UserDefaults.standard.bool(forKey: "keepCameraWarm") else {
            closeCamera()
            return
        }
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled else { return }
            self?.closeCamera()
        }
    }

    /// Apaga la cámara (ahorra batería y el iPhone vuelve a su Wi-Fi).
    func closeCamera() {
        idleTask?.cancel()
        finishPhoto(nil)
        camera?.stop()
        camera = nil
        cameraTokens.clear()
        cameraTokens = ListenerTokenBag()
    }

    private func startedSession(selector: AutoDeviceSelector) async throws -> DeviceSession {
        if let session, session.state == .started { return session }
        session?.stop()
        session = nil
        inputsTask?.cancel()
        inputs = nil
        buttonReady = false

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

    func reset() {
        lock.lock(); _latest = nil; _count = 0; _error = nil; lock.unlock()
    }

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

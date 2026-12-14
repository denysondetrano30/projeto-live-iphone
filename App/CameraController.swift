import AVFoundation
import Combine
import UIKit

/// Cuida da câmera: pede permissão, liga a câmera traseira e aplica zoom, foco e exposição.
/// Também entrega cada quadro de vídeo para quem for mandar ao PC (o `PCLink`).
/// Toda mexida na câmera acontece numa fila própria, para a tela não travar.
final class CameraController: NSObject, ObservableObject {
    enum Status {
        case starting
        case running
        case denied
        case failed(String)
    }

    @Published private(set) var status: Status = .starting
    /// Uma lente para o botão (0,5 / 1× / 2 / 3): o rótulo e o zoom da câmera que corresponde a ela.
    struct Lens: Hashable {
        let label: String
        let factor: CGFloat
    }

    /// Zoom da câmera (o 1.0 é a lente mais aberta do aparelho; com ultra-angular, ela é o "0,5").
    @Published private(set) var zoomFactor: CGFloat = 1.0
    @Published private(set) var maxZoom: CGFloat = 1.0
    /// Quanto vale o "1×" no zoom da câmera (2.0 quando o aparelho tem ultra-angular).
    @Published private(set) var baseZoom: CGFloat = 1.0
    @Published private(set) var lenses: [Lens] = []
    /// Travas (14/12): cor = balanço de branco; luz = exposição; foco = toque longo na imagem.
    @Published private(set) var colorLocked = false
    @Published private(set) var lightLocked = false
    @Published private(set) var focusLocked = false

    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "projetolive.camera")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoOutputQueue = DispatchQueue(label: "projetolive.video")
    private let metadataOutput = AVCaptureMetadataOutput()
    /// Chamado com o texto de cada QR code lido (só na fila principal, e só no modo Parear).
    private var onCode: ((String) -> Void)?
    /// Lido e trocado só na `videoOutputQueue`.
    private var frameSink: ((CMSampleBuffer) -> Void)?
    private var device: AVCaptureDevice?
    private var maxZoomOnQueue: CGFloat = 1.0
    private var colorLockedOnQueue = false
    private var lightLockedOnQueue = false
    private var pinchStartZoom: CGFloat = 1.0

    /// Zoom máximo que oferecemos (em "×", a partir da lente normal), mesmo que a câmera aceite mais
    /// (acima disso a imagem fica ruim).
    private let zoomLimit: CGFloat = 6.0

    // MARK: - Ligar a câmera

    /// Liga a câmera aos envios para o PC (Wi-Fi e cabo). Cada quadro passa também por `sink`.
    func attach(_ sink: @escaping (CMSampleBuffer) -> Void) {
        videoOutputQueue.async {
            self.frameSink = sink
        }
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.configureAndRun()
                } else {
                    self.publishStatus(.denied)
                }
            }
        default:
            publishStatus(.denied)
        }
    }

    /// Saiu da conta: desliga a câmera (nada sai para o live sem login).
    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.publishStatus(.starting)
        }
    }

    private func configureAndRun() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.device == nil {
                do {
                    try self.configureSession()
                } catch {
                    self.publishStatus(.failed(error.localizedDescription))
                    return
                }
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            self.publishStatus(.running)
        }
    }

    private func configureSession() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        }

        // A câmera "virtual" do aparelho troca sozinha de lente conforme o zoom: ultra-angular
        // (0,5), normal (1×) e tele (2 ou 3), quando o celular tem. No 8 Plus: normal + tele.
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        guard let camera = types.lazy.compactMap({ AVCaptureDevice.default($0, for: .video, position: .back) }).first else {
            throw CameraError.noCamera
        }
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else {
            throw CameraError.cannotUseCamera
        }
        session.addInput(input)
        device = camera

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
        guard session.canAddOutput(videoOutput) else {
            throw CameraError.cannotUseCamera
        }
        session.addOutput(videoOutput)
        if let connection = videoOutput.connection(with: .video), connection.isVideoOrientationSupported {
            connection.videoOrientation = .landscapeRight
        }

        // Leitor de QR code para conectar ao live. Só liga na tela de conectar.
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
            metadataOutput.metadataObjectTypes = []
        }

        try camera.lockForConfiguration()
        if camera.isFocusModeSupported(.continuousAutoFocus) {
            camera.focusMode = .continuousAutoFocus
        }
        if camera.isExposureModeSupported(.continuousAutoExposure) {
            camera.exposureMode = .continuousAutoExposure
        }
        if camera.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            camera.whiteBalanceMode = .continuousAutoWhiteBalance
        }
        // Lentes: o zoom em que a câmera troca de lente diz onde fica cada uma.
        let switches = camera.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
        let hasUltraWide = camera.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        let hasTele = camera.constituentDevices.contains { $0.deviceType == .builtInTelephotoCamera }
        let base: CGFloat = hasUltraWide ? (switches.first ?? 2.0) : 1.0
        let maxZoom = min(camera.activeFormat.videoMaxZoomFactor, zoomLimit * base)
        var lenses: [Lens] = []
        if hasUltraWide {
            lenses.append(Lens(label: "0,5", factor: 1.0))
        }
        lenses.append(Lens(label: "1×", factor: base))
        if hasTele, let tele = switches.last, tele > base {
            lenses.append(Lens(label: Self.label(tele / base), factor: tele))
        } else if base * 2 <= maxZoom {
            lenses.append(Lens(label: "2", factor: base * 2))
        }
        maxZoomOnQueue = maxZoom
        camera.videoZoomFactor = base
        DispatchQueue.main.async {
            self.maxZoom = maxZoom
            self.baseZoom = base
            self.lenses = lenses
            self.zoomFactor = base
        }
        camera.unlockForConfiguration()
    }

    private func publishStatus(_ newStatus: Status) {
        DispatchQueue.main.async {
            self.status = newStatus
        }
    }

    /// Gira os quadros enviados ao PC junto com o celular, para a imagem nunca chegar de cabeça para baixo.
    func setVideoOrientation(_ orientation: AVCaptureVideoOrientation) {
        sessionQueue.async { [weak self] in
            guard let self,
                  let connection = self.videoOutput.connection(with: .video),
                  connection.isVideoOrientationSupported,
                  connection.videoOrientation != orientation else {
                return
            }
            connection.videoOrientation = orientation
        }
    }

    // MARK: - QR code

    func startScanning(onCode: @escaping (String) -> Void) {
        self.onCode = onCode
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.metadataOutput.availableMetadataObjectTypes.contains(.qr) {
                self.metadataOutput.metadataObjectTypes = [.qr]
            }
        }
    }

    func stopScanning() {
        onCode = nil
        sessionQueue.async { [weak self] in
            self?.metadataOutput.metadataObjectTypes = []
        }
    }

    // MARK: - Zoom

    /// `smooth` faz o zoom andar devagar (bom para os botões); sem ele, o zoom segue o dedo.
    func setZoom(_ factor: CGFloat, smooth: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.device else { return }
            let target = max(1.0, min(factor, self.maxZoomOnQueue))
            do {
                try device.lockForConfiguration()
                if smooth {
                    device.ramp(toVideoZoomFactor: target, withRate: 6.0)
                } else {
                    device.videoZoomFactor = target
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.zoomFactor = target
                }
            } catch {
                // Se a câmera estiver ocupada, simplesmente ignoramos este ajuste.
            }
        }
    }

    /// Chamado pelo gesto de pinça na tela (sempre na fila principal).
    func pinch(scale: CGFloat, state: UIGestureRecognizer.State) {
        if state == .began {
            pinchStartZoom = zoomFactor
        }
        if state == .began || state == .changed {
            setZoom(pinchStartZoom * scale, smooth: false)
        }
    }

    /// "2" para 2.0, "2,5" para 2.5.
    private static func label(_ value: CGFloat) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return String(Int(rounded))
        }
        return String(format: "%.1f", Double(rounded)).replacingOccurrences(of: ".", with: ",")
    }

    // MARK: - Foco, luz e cor

    /// Toque na imagem: foca naquele ponto (e mede a luz ali, se a luz não estiver travada).
    /// Solta a trava de foco do toque longo.
    func focus(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if !self.lightLockedOnQueue {
                    if device.isExposurePointOfInterestSupported {
                        device.exposurePointOfInterest = devicePoint
                    }
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.focusLocked = false
                }
            } catch {
                // Ignorado: o próximo toque tenta de novo.
            }
        }
    }

    /// Toque longo: foca naquele ponto e trava o foco (como no app Câmera do iPhone).
    func lockFocus(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                // .autoFocus foca uma vez e depois fica parado.
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.focusLocked = true
                }
            } catch {
                // Ignorado.
            }
        }
    }

    /// Trava (ou solta) a cor: o balanço de branco para de mudar sozinho.
    func toggleColorLock() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.device else { return }
            let lock = !self.colorLockedOnQueue
            do {
                try device.lockForConfiguration()
                if lock, device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                } else if !lock, device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.unlockForConfiguration()
                self.colorLockedOnQueue = lock
                DispatchQueue.main.async {
                    self.colorLocked = lock
                }
            } catch {
                // Ignorado: o usuário pode tocar de novo.
            }
        }
    }

    /// Trava (ou solta) a luz: a exposição para de mudar sozinha.
    func toggleLightLock() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.device else { return }
            let lock = !self.lightLockedOnQueue
            do {
                try device.lockForConfiguration()
                if lock, device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                } else if !lock, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
                self.lightLockedOnQueue = lock
                DispatchQueue.main.async {
                    self.lightLocked = lock
                }
            } catch {
                // Ignorado: o usuário pode tocar de novo.
            }
        }
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        frameSink?(sampleBuffer)
    }
}

extension CameraController: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let onCode else { return }
        for object in metadataObjects {
            if let code = object as? AVMetadataMachineReadableCodeObject, let text = code.stringValue {
                onCode(text)
                return
            }
        }
    }
}

enum CameraError: LocalizedError {
    case noCamera
    case cannotUseCamera

    var errorDescription: String? {
        switch self {
        case .noCamera:
            return "Não encontrei a câmera traseira deste aparelho."
        case .cannotUseCamera:
            return "Não consegui usar a câmera. Feche outros apps que usam a câmera e abra de novo."
        }
    }
}

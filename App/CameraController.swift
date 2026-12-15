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
    /// Uma lente de verdade do aparelho (0,5 / 1× / 2 / 3). `ratio` = quanto ela aproxima em relação à normal.
    /// (15/12) Cada lente é usada sozinha: a câmera "virtual" que troca de lente pelo zoom não aceita ISO,
    /// obturador, branco nem foco manuais.
    struct Lens: Hashable {
        let label: String
        let ratio: CGFloat
        let uniqueID: String
    }

    /// Zoom digital dentro da lente escolhida (1.0 = sem zoom).
    @Published private(set) var zoomFactor: CGFloat = 1.0
    @Published private(set) var maxZoom: CGFloat = 1.0
    /// 1 / ratio da lente atual: o zoom "de verdade" mostrado é zoomFactor / baseZoom.
    @Published private(set) var baseZoom: CGFloat = 1.0
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var currentLens: Lens?
    /// Controles Pro (14/12, estilo Blackmagic): o que está valendo agora (em A, o que a câmera escolheu).
    @Published private(set) var pro = ProState()
    /// Ferramentas de imagem (zebra, realce de foco, histograma), calculadas dos quadros.
    let analyzer = FrameAnalyzer()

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
    private var pinchStartZoom: CGFloat = 1.0
    /// O que o operador escolheu (A ou manual e os valores). Lido e trocado só na `sessionQueue`.
    private var wanted = ProWanted.load()
    private var lensDevices: [String: AVCaptureDevice] = [:]
    private var lensRatioOnQueue: CGFloat = 1.0
    private var videoInput: AVCaptureDeviceInput?
    private var outputOrientation: AVCaptureVideoOrientation = .landscapeRight
    private var proTimer: DispatchSourceTimer?

    /// Zoom máximo que oferecemos (em "×", a partir da lente normal), mesmo que a câmera aceite mais
    /// (acima disso a imagem fica ruim).
    private let zoomLimit: CGFloat = 6.0
    var zoomLimitValue: CGFloat { zoomLimit }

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

        // As lentes de verdade (15/12): ultra-angular (0,5), normal (1×) e tele (2 ou 3), quando o celular tem.
        let lenses = discoverLenses()
        guard let first = lenses.first(where: { $0.ratio == 1 }) ?? lenses.first,
              let camera = lensDevices[first.uniqueID] else {
            throw CameraError.noCamera
        }
        let chosen = lenses.first(where: { $0.label == wanted.lensLabel }) ?? first
        let input = try AVCaptureDeviceInput(device: lensDevices[chosen.uniqueID] ?? camera)
        guard session.canAddInput(input) else {
            throw CameraError.cannotUseCamera
        }
        session.addInput(input)
        videoInput = input
        device = input.device
        lensRatioOnQueue = chosen.ratio
        DispatchQueue.main.async {
            self.lenses = lenses
            self.currentLens = chosen
        }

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

        prepareDeviceOnQueue()

        startProTimer()
    }

    /// Acha as lentes traseiras e quanto cada uma aproxima (pela câmera virtual, que sabe onde troca).
    private func discoverLenses() -> [Lens] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .back)
        var ultra: AVCaptureDevice?
        var wide: AVCaptureDevice?
        var tele: AVCaptureDevice?
        for candidate in discovery.devices {
            switch candidate.deviceType {
            case .builtInUltraWideCamera: ultra = ultra ?? candidate
            case .builtInWideAngleCamera: wide = wide ?? candidate
            case .builtInTelephotoCamera: tele = tele ?? candidate
            default: break
            }
        }
        // Quanto a tele aproxima: a virtual diz em que zoom troca de lente.
        var teleRatio: CGFloat = 2
        let virtuals: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualCamera]
        if let virtual = virtuals.lazy.compactMap({ AVCaptureDevice.default($0, for: .video, position: .back) }).first {
            let switches = virtual.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            let hasUltra = virtual.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
            let base: CGFloat = hasUltra ? (switches.first ?? 2) : 1
            if let last = switches.last, last / base > 1.2 {
                teleRatio = last / base
            }
        }
        var lenses: [Lens] = []
        lensDevices = [:]
        if let ultra {
            lenses.append(Lens(label: "0,5", ratio: 0.5, uniqueID: ultra.uniqueID))
            lensDevices[ultra.uniqueID] = ultra
        }
        if let wide {
            lenses.append(Lens(label: "1×", ratio: 1, uniqueID: wide.uniqueID))
            lensDevices[wide.uniqueID] = wide
        }
        if let tele {
            lenses.append(Lens(label: Self.label(teleRatio), ratio: teleRatio, uniqueID: tele.uniqueID))
            lensDevices[tele.uniqueID] = tele
        }
        return lenses
    }

    /// Depois de ligar uma lente: formato, o que estava em manual, zoom sem digital, orientação.
    private func prepareDeviceOnQueue() {
        guard let camera = device else { return }
        if let connection = videoOutput.connection(with: .video), connection.isVideoOrientationSupported {
            connection.videoOrientation = outputOrientation
        }
        applyFormatOnQueue()
        do {
            try camera.lockForConfiguration()
            camera.videoZoomFactor = 1
            camera.unlockForConfiguration()
        } catch {
        }
        let maxZoom = maxZoomOnQueue
        let base = 1 / lensRatioOnQueue
        DispatchQueue.main.async {
            self.maxZoom = maxZoom
            self.baseZoom = base
            self.zoomFactor = 1
        }
        applyExposureOnQueue()
        applyWhiteBalanceOnQueue()
        applyFocusOnQueue()
        applyStabilizationOnQueue()
        readProOnQueue()
    }

    /// Botão de lente: troca a câmera ligada (a imagem para um instante).
    func selectLens(_ lens: Lens) {
        sessionQueue.async { [weak self] in
            guard let self, let newDevice = self.lensDevices[lens.uniqueID],
                  newDevice.uniqueID != self.device?.uniqueID else { return }
            guard let newInput = try? AVCaptureDeviceInput(device: newDevice) else { return }
            self.session.beginConfiguration()
            if let old = self.videoInput {
                self.session.removeInput(old)
            }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoInput = newInput
                self.device = newDevice
                self.lensRatioOnQueue = lens.ratio
            } else if let old = self.videoInput {
                self.session.addInput(old)
            }
            self.session.commitConfiguration()
            self.wanted.lensLabel = lens.label
            self.wanted.save()
            self.prepareDeviceOnQueue()
            DispatchQueue.main.async {
                self.currentLens = lens
            }
        }
    }

    private func publishStatus(_ newStatus: Status) {
        DispatchQueue.main.async {
            self.status = newStatus
        }
    }

    /// Gira os quadros enviados ao PC junto com o celular, para a imagem nunca chegar de cabeça para baixo.
    func setVideoOrientation(_ orientation: AVCaptureVideoOrientation) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.outputOrientation = orientation
            guard let connection = self.videoOutput.connection(with: .video),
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
                // Toque = foco automático naquele ponto (sai do foco manual, como no app Câmera).
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                self.wanted.focusAuto = true
                self.wanted.save()
                // A luz é medida ali só com ISO e obturador em A.
                if self.wanted.isoAuto && self.wanted.shutterAuto {
                    if device.isExposurePointOfInterestSupported {
                        device.exposurePointOfInterest = devicePoint
                    }
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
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
                // Depois de focar, o Foco fica em manual na posição em que parou (o relógio lê).
                self.wanted.focusAuto = false
                self.wanted.focusFromLens = true
                self.wanted.save()
            } catch {
                // Ignorado.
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
        analyzer.offer(sampleBuffer)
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

// MARK: - Controles Pro (14/12)

/// O que a barra de cima mostra. Em A, o valor é o que a câmera está usando naquele instante.
struct ProState: Equatable {
    var isoAuto = true
    var iso: Float = 100
    var isoStops: [Float] = []
    var shutterAuto = true
    /// Em segundos (1/50 = 0,02).
    var shutter: Double = 1.0 / 50.0
    var shutterStops: [Double] = []
    var whiteAuto = true
    var kelvin: Float = 5600
    var tint: Float = 0
    var focusAuto = true
    /// 0 = perto, 1 = longe.
    var lens: Float = 0.5
    /// Abertura da lente (só mostra: no celular ela é fixa).
    var aperture: Float = 0
    var canExposure = true
    var canWhite = true
    var canFocus = true
    var height = 1080
    var fps = 30
    var fpsOptions: [Int] = [30]
    var stabilize = false
}

/// O que o operador escolheu. Fica guardado no celular (abre como estava).
struct ProWanted: Codable {
    var isoAuto = true
    var iso: Float = 400
    var shutterAuto = true
    var shutter: Double = 1.0 / 60.0
    var whiteAuto = true
    var kelvin: Float = 5600
    var tint: Float = 0
    var focusAuto = true
    var lens: Float = 0.5
    /// Toque longo: o foco manual pega a posição em que o automático parou.
    var focusFromLens = false
    var height = 1080
    var fps = 30
    var stabilize = false
    var lensLabel = "1×"

    private static let key = "somun.pro"

    init() {}

    /// Lê o que estiver guardado; o que faltar (versão antiga) fica no padrão.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ProWanted()
        isoAuto = (try? c.decodeIfPresent(Bool.self, forKey: .isoAuto)) ?? d.isoAuto
        iso = (try? c.decodeIfPresent(Float.self, forKey: .iso)) ?? d.iso
        shutterAuto = (try? c.decodeIfPresent(Bool.self, forKey: .shutterAuto)) ?? d.shutterAuto
        shutter = (try? c.decodeIfPresent(Double.self, forKey: .shutter)) ?? d.shutter
        whiteAuto = (try? c.decodeIfPresent(Bool.self, forKey: .whiteAuto)) ?? d.whiteAuto
        kelvin = (try? c.decodeIfPresent(Float.self, forKey: .kelvin)) ?? d.kelvin
        tint = (try? c.decodeIfPresent(Float.self, forKey: .tint)) ?? d.tint
        focusAuto = (try? c.decodeIfPresent(Bool.self, forKey: .focusAuto)) ?? d.focusAuto
        lens = (try? c.decodeIfPresent(Float.self, forKey: .lens)) ?? d.lens
        focusFromLens = false
        height = (try? c.decodeIfPresent(Int.self, forKey: .height)) ?? d.height
        fps = (try? c.decodeIfPresent(Int.self, forKey: .fps)) ?? d.fps
        stabilize = (try? c.decodeIfPresent(Bool.self, forKey: .stabilize)) ?? d.stabilize
        lensLabel = (try? c.decodeIfPresent(String.self, forKey: .lensLabel)) ?? d.lensLabel
    }

    static func load() -> ProWanted {
        guard let data = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(ProWanted.self, from: data) else {
            return ProWanted()
        }
        return value
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

extension CameraController {
    /// Os ISO e obturadores "de câmera" (o deslizante anda por eles).
    static let isoList: [Float] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000,
                                   1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400]
    static let shutterList: [Double] = [24, 25, 30, 48, 50, 60, 90, 100, 120, 125, 180, 200, 250, 360, 500, 750,
                                        1000, 1500, 2000, 3000, 4000, 8000].map { 1.0 / $0 }
    static let fpsList = [24, 25, 30, 50, 60]

    // MARK: Escolhas do operador (chamadas pela tela)

    func setISO(auto: Bool, value: Float? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wanted.isoAuto = auto
            if let value { self.wanted.iso = value }
            if !auto && value == nil, let device = self.device { self.wanted.iso = device.iso }
            self.wanted.save()
            self.applyExposureOnQueue()
            self.readProOnQueue()
        }
    }

    func setShutter(auto: Bool, value: Double? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wanted.shutterAuto = auto
            if let value { self.wanted.shutter = value }
            if !auto && value == nil, let device = self.device {
                self.wanted.shutter = CMTimeGetSeconds(device.exposureDuration)
            }
            self.wanted.save()
            self.applyExposureOnQueue()
            self.readProOnQueue()
        }
    }

    /// Branco e matiz andam juntos: os dois em A, ou os dois fixos (o que não foi mexido fica onde estava).
    func setWhite(auto: Bool, kelvin: Float? = nil, tint: Float? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !auto && self.wanted.whiteAuto, let device = self.device {
                let now = device.temperatureAndTintValues(for: device.deviceWhiteBalanceGains)
                self.wanted.kelvin = now.temperature
                self.wanted.tint = now.tint
            }
            self.wanted.whiteAuto = auto
            if let kelvin { self.wanted.kelvin = kelvin }
            if let tint { self.wanted.tint = tint }
            self.wanted.save()
            self.applyWhiteBalanceOnQueue()
            self.readProOnQueue()
        }
    }

    func setFocus(auto: Bool, lens: Float? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !auto && self.wanted.focusAuto, let device = self.device {
                self.wanted.lens = device.lensPosition
            }
            self.wanted.focusAuto = auto
            self.wanted.focusFromLens = false
            if let lens { self.wanted.lens = lens }
            self.wanted.save()
            self.applyFocusOnQueue()
            self.readProOnQueue()
        }
    }

    func setFormat(height: Int? = nil, fps: Int? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let height { self.wanted.height = height }
            if let fps { self.wanted.fps = fps }
            self.wanted.save()
            self.applyFormatOnQueue()
            self.applyExposureOnQueue()
            self.readProOnQueue()
        }
    }

    func setStabilize(_ on: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wanted.stabilize = on
            self.wanted.save()
            self.applyStabilizationOnQueue()
            self.readProOnQueue()
        }
    }

    // MARK: Aplicar na câmera (na sessionQueue)

    func applyExposureOnQueue() {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if wanted.isoAuto && wanted.shutterAuto || !device.isExposureModeSupported(.custom) {
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                return
            }
            // Um em A e outro em manual: o relógio (proTick) acerta o que está em A pela medição da luz.
            let iso = wanted.isoAuto ? device.iso : wanted.iso
            let duration = wanted.shutterAuto ? CMTimeGetSeconds(device.exposureDuration) : wanted.shutter
            device.setExposureModeCustom(duration: clampDuration(duration, device), iso: clampISO(iso, device),
                                         completionHandler: nil)
        } catch {
            // A câmera ocupada: o próximo ajuste tenta de novo.
        }
    }

    func applyWhiteBalanceOnQueue() {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if wanted.whiteAuto || !device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                return
            }
            let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: wanted.kelvin,
                                                                               tint: wanted.tint)
            var gains = device.deviceWhiteBalanceGains(for: values)
            let top = device.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), top)
            gains.greenGain = min(max(gains.greenGain, 1), top)
            gains.blueGain = min(max(gains.blueGain, 1), top)
            device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        } catch {
        }
    }

    func applyFocusOnQueue() {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if wanted.focusAuto || !device.isLockingFocusWithCustomLensPositionSupported {
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                return
            }
            if wanted.focusFromLens {
                return /* ainda focando sozinho (toque longo) */
            }
            device.setFocusModeLocked(lensPosition: min(max(wanted.lens, 0), 1), completionHandler: nil)
        } catch {
        }
    }

    /// Resolução e quadros por segundo: o formato da câmera com esse tamanho que aceita esses quadros.
    func applyFormatOnQueue() {
        guard let device else { return }
        let width: Int32 = wanted.height == 720 ? 1280 : 1920
        let height: Int32 = wanted.height == 720 ? 720 : 1080
        let fps = Double(wanted.fps)
        let candidates = device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let type = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return size.width == width && size.height == height &&
                (type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                    type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) &&
                format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if let format = candidates.first(where: { $0 == device.activeFormat }) ?? candidates.first {
                if format != device.activeFormat {
                    device.activeFormat = format
                }
                let frame = CMTime(value: 1, timescale: CMTimeScale(wanted.fps))
                device.activeVideoMinFrameDuration = frame
                device.activeVideoMaxFrameDuration = frame
            }
            maxZoomOnQueue = min(device.activeFormat.videoMaxZoomFactor, max(zoomLimitValue / lensRatioOnQueue, 1))
            if device.videoZoomFactor > maxZoomOnQueue {
                device.videoZoomFactor = maxZoomOnQueue
            }
        } catch {
        }
        applyStabilizationOnQueue()
    }

    func applyStabilizationOnQueue() {
        guard let device, let connection = videoOutput.connection(with: .video),
              connection.isVideoStabilizationSupported else { return }
        let mode: AVCaptureVideoStabilizationMode =
            wanted.stabilize && device.activeFormat.isVideoStabilizationModeSupported(.standard) ? .standard : .off
        if connection.preferredVideoStabilizationMode != mode {
            connection.preferredVideoStabilizationMode = mode
        }
    }

    // MARK: O relógio: lê o que a câmera está usando e acerta o que está em A

    func startProTimer() {
        guard proTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.proTick() }
        timer.resume()
        proTimer = timer
    }

    private func proTick() {
        guard let device else { return }
        // Toque longo terminou de focar: o manual fica nesse ponto.
        if wanted.focusFromLens && !device.isAdjustingFocus {
            wanted.lens = device.lensPosition
            wanted.focusFromLens = false
            wanted.save()
            applyFocusOnQueue()
        }
        // Só um dos dois em manual: o outro anda devagar até a luz medida ficar no ponto.
        if device.exposureMode == .custom && wanted.isoAuto != wanted.shutterAuto && !device.isAdjustingExposure {
            let offset = Double(device.exposureTargetOffset)
            if abs(offset) > 0.08 {
                let step = pow(2.0, -offset * 0.6)
                var iso = device.iso
                var duration = CMTimeGetSeconds(device.exposureDuration)
                if wanted.isoAuto {
                    iso = clampISO(Float(Double(iso) * step), device)
                } else {
                    duration = CMTimeGetSeconds(clampDuration(duration * step, device))
                }
                do {
                    try device.lockForConfiguration()
                    device.setExposureModeCustom(duration: clampDuration(duration, device),
                                                 iso: clampISO(iso, device), completionHandler: nil)
                    device.unlockForConfiguration()
                } catch {
                }
            }
        }
        readProOnQueue()
    }

    func readProOnQueue() {
        guard let device else { return }
        var state = ProState()
        let format = device.activeFormat
        state.canExposure = device.isExposureModeSupported(.custom)
        state.canWhite = device.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        state.canFocus = device.isLockingFocusWithCustomLensPositionSupported
        state.isoAuto = wanted.isoAuto || !state.canExposure
        state.shutterAuto = wanted.shutterAuto || !state.canExposure
        state.iso = device.iso
        state.shutter = CMTimeGetSeconds(device.exposureDuration)
        state.isoStops = Self.isoList.filter { $0 >= format.minISO && $0 <= format.maxISO }
        let longest = min(CMTimeGetSeconds(format.maxExposureDuration), 1.0 / Double(max(wanted.fps, 1)))
        let shortest = CMTimeGetSeconds(format.minExposureDuration)
        state.shutterStops = Self.shutterList.filter { $0 >= shortest && $0 <= longest + 0.0001 }
        state.whiteAuto = wanted.whiteAuto || !state.canWhite
        if state.whiteAuto {
            let now = device.temperatureAndTintValues(for: device.deviceWhiteBalanceGains)
            state.kelvin = now.temperature
            state.tint = now.tint
        } else {
            state.kelvin = wanted.kelvin
            state.tint = wanted.tint
        }
        state.focusAuto = wanted.focusAuto || !state.canFocus
        state.lens = device.lensPosition
        state.aperture = device.lensAperture
        state.height = Int(CMVideoFormatDescriptionGetDimensions(format.formatDescription).height)
        let duration = CMTimeGetSeconds(device.activeVideoMinFrameDuration)
        state.fps = duration > 0 ? Int((1.0 / duration).rounded()) : wanted.fps
        state.fpsOptions = Self.fpsList.filter { fps in
            device.formats.contains { candidate in
                let size = CMVideoFormatDescriptionGetDimensions(candidate.formatDescription)
                return Int(size.height) == wanted.height && size.width == (wanted.height == 720 ? 1280 : 1920) &&
                    candidate.videoSupportedFrameRateRanges.contains {
                        $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate
                    }
            }
        }
        state.stabilize = wanted.stabilize
        DispatchQueue.main.async {
            if self.pro != state {
                self.pro = state
            }
        }
    }

    private func clampISO(_ value: Float, _ device: AVCaptureDevice) -> Float {
        min(max(value, device.activeFormat.minISO), device.activeFormat.maxISO)
    }

    /// Nunca mais longo que um quadro (senão a imagem fica lenta).
    private func clampDuration(_ seconds: Double, _ device: AVCaptureDevice) -> CMTime {
        let format = device.activeFormat
        let longest = min(CMTimeGetSeconds(format.maxExposureDuration), 1.0 / Double(max(wanted.fps, 1)))
        let shortest = CMTimeGetSeconds(format.minExposureDuration)
        let value = min(max(seconds.isFinite ? seconds : longest, shortest), longest)
        return CMTime(seconds: value, preferredTimescale: 1_000_000)
    }
}

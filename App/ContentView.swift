import AudioToolbox
import SwiftUI
import UIKit

/// somun cam (14/12): entrar com Google (só quem está na equipe) → ler o QR do live → câmera.
struct ContentView: View {
    @StateObject private var account = Account()
    @StateObject private var camera = CameraController()
    @StateObject private var link = PCLink()
    @StateObject private var usb = USBLink()
    @StateObject private var inbox = DirectorInbox()
    @StateObject private var intercom = IntercomLink()
    @State private var audioEncoder = AACEncoder()
    @State private var started = false

    var body: some View {
        ZStack {
            Theme.black.ignoresSafeArea()
            if account.volunteer == nil {
                LoginView(account: account)
            } else {
                CameraScreen(
                    account: account,
                    camera: camera,
                    link: link,
                    usb: usb,
                    inbox: inbox,
                    intercom: intercom
                )
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            startIfSignedIn()
            account.verify()
        }
        .onChange(of: account.volunteer) { person in
            if person == nil {
                // Saiu da conta: a câmera para e a conexão com o live é esquecida.
                camera.stop()
                link.setPairing(nil)
            } else {
                startIfSignedIn()
            }
        }
    }

    /// Sem login, a câmera não liga (decidido 10/12).
    private func startIfSignedIn() {
        guard account.volunteer != nil else { return }
        if started {
            camera.start()
            return
        }
        started = true
        link.inbox = inbox
        usb.inbox = inbox
        link.intercom = intercom
        usb.intercom = intercom
        intercom.start()
        let wifi = link
        let cable = usb
        camera.attach { buffer in
            wifi.send(buffer)
            cable.send(buffer)
        }
        // Som do microfone junto com a imagem (o mesmo microfone do intercom).
        audioEncoder.output = { adts, pts in
            wifi.sendAudio(adts, pts: pts)
            cable.sendAudio(adts, pts: pts)
        }
        let encoder = audioEncoder
        intercom.cameraAudio = { buffer, time, silent in
            encoder.encode(buffer, time: time, silent: silent)
        }
        camera.start()
        link.start()
        usb.start(cameraName: link.cameraName)
    }
}

// MARK: - Entrar

struct LoginView: View {
    @ObservedObject var account: Account

    var body: some View {
        HStack(spacing: 48) {
            CamIcon(size: 132)
            VStack(alignment: .leading, spacing: 14) {
                SomunName(size: 34, suffix: "cam")
                Text("para a equipe de câmeras")
                    .font(Theme.font(17))
                    .foregroundColor(Theme.gray2)
                Button {
                    account.signIn()
                } label: {
                    HStack(spacing: 10) {
                        if account.busy {
                            ProgressView().tint(Theme.black)
                        }
                        Text("Entrar com Google")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(account.busy)
                .padding(.top, 6)
                if let message = account.message {
                    Text(message)
                        .font(Theme.font(14))
                        .foregroundColor(Theme.red)
                } else {
                    Text("Só entra quem está na equipe da igreja.")
                        .font(Theme.font(14))
                        .foregroundColor(Theme.gray)
                }
            }
            .frame(maxWidth: 340, alignment: .leading)
        }
        .padding(32)
    }
}

// MARK: - Câmera (e a tela de conectar, por cima dela)

struct CameraScreen: View {
    @ObservedObject var account: Account
    @ObservedObject var camera: CameraController
    @ObservedObject var link: PCLink
    @ObservedObject var usb: USBLink
    @ObservedObject var inbox: DirectorInbox
    @ObservedObject var intercom: IntercomLink

    @AppStorage("somun.grid") private var showGrid = false
    @AppStorage("somun.vertical") private var showVertical = false
    @State private var talkPressed = false
    @State private var rescan = false
    @State private var scanHint: String?
    @State private var notice: String?
    @State private var showSettings = false
    @State private var battery: Float = -1
    @State private var hasWifi = true
    /// A janelinha aberta da barra Pro (ISO, Obturador…), ou nenhuma.
    @State private var openControl: ProControl?

    private let clock = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { geometry in
                let landscape = geometry.size.width > geometry.size.height
                ZStack {
                    CameraPreview(
                        session: camera.session,
                        onTap: { point in
                            if openControl != nil {
                                openControl = nil
                            } else {
                                camera.focus(at: point)
                            }
                        },
                        onLongPress: { point in camera.lockFocus(at: point) },
                        onPinch: { scale, state in camera.pinch(scale: scale, state: state) },
                        onOrientation: { orientation in camera.setVideoOrientation(orientation) }
                    )
                    if !connecting {
                        ProOverlay(analyzer: camera.analyzer)
                    }
                    if !connecting && (showGrid || showVertical) {
                        GridOverlay(landscape: landscape, thirds: showGrid, vertical: showVertical)
                            .allowsHitTesting(false)
                    }
                }
            }
            .ignoresSafeArea()

            if connecting {
                ConnectOverlay(
                    account: account,
                    hint: scanHint,
                    canCancel: rescan && (link.pairing != nil || usb.isConnected),
                    onCancel: { stopScanning() },
                    onSettings: { showSettings = true }
                )
                .onAppear { startScanning() }
            } else {
                tallyBorder
                statusMessage
                VStack(spacing: 8) {
                    topBar
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(cameraTitle)
                                .font(Theme.font(13, .semibold))
                                .foregroundColor(Theme.gray2)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Theme.black.opacity(0.5))
                                .clipShape(Capsule())
                            if let notice {
                                chip(notice, icon: "checkmark")
                            }
                            if let speaking = intercom.speaking {
                                chip(speaking, icon: "speaker.wave.2.fill")
                            }
                        }
                        Spacer()
                        if let control = openControl {
                            ProPanel(control: control, camera: camera)
                                .transition(.opacity)
                        }
                        Spacer()
                    }
                    Spacer()
                    bottomBar
                }
                .padding(12)

                // Aviso do diretor por cima de tudo, até o operador tocar em "Entendi".
                if let command = inbox.current {
                    directorMessage(command)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .animation(.easeInOut(duration: 0.15), value: tally)
        .animation(.easeOut(duration: 0.2), value: inbox.current?.id)
        .animation(.easeOut(duration: 0.12), value: openControl)
        .onChange(of: inbox.current?.id) { newValue in
            // Vibra só fora do ar: no ar, a vibração poderia tremer a imagem que está saindo na live.
            if newValue != nil && !isOnAir {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
        }
        .onChange(of: connecting) { value in
            if !value {
                camera.stopScanning()
            }
        }
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            refreshDevice()
        }
        .onReceive(clock) { _ in refreshDevice() }
        .sheet(isPresented: $showSettings) {
            SettingsView(
                account: account,
                camera: camera,
                showGrid: $showGrid,
                showVertical: $showVertical,
                connectedTo: link.pairing?.sourceName,
                onReconnect: {
                    showSettings = false
                    rescan = true
                },
                onSignOut: {
                    showSettings = false
                    rescan = false
                    account.signOut()
                }
            )
        }
    }

    // MARK: - Estado

    /// Tela de conectar: sem live pareado (e sem cabo), ou quando pediu para conectar a outro.
    private var connecting: Bool {
        if rescan { return true }
        if usb.isConnected { return false }
        if case .sending = link.state { return false }
        return link.pairing == nil
    }

    private var isOnAir: Bool { link.onAir || usb.onAir }
    private var isInPreview: Bool { link.inPreview || usb.inPreview }

    private enum Tally { case off, preview, onAir }

    /// No ar e na prévia ao mesmo tempo (transição): vale o no ar.
    private var tally: Tally {
        if isOnAir { return .onAir }
        if isInPreview { return .preview }
        return .off
    }

    private var cameraTitle: String {
        let source = link.pairing?.sourceName ?? (usb.isConnected ? "Cabo USB" : "cam")
        let name = account.firstName
        return name.isEmpty ? source : "\(source) · \(name)"
    }

    private func refreshDevice() {
        battery = UIDevice.current.batteryLevel
        hasWifi = NetworkInfo.wifiIPv4() != nil
    }

    // MARK: - Partes da tela

    @ViewBuilder
    private var tallyBorder: some View {
        switch tally {
        case .onAir:
            Rectangle()
                .strokeBorder(Theme.red, lineWidth: 12)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
        case .preview:
            Rectangle()
                .strokeBorder(Theme.green, lineWidth: 5)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
        case .off:
            EmptyView()
        }
    }

    /// Barra de cima (14/12, controles Pro): "cam." + estado · ISO · Obturador · Branco · Matiz · Foco · Lente ·
    /// Wi-Fi, bateria e formato · ajustes.
    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                CamMark(size: 17)
                stateLabel
                    .frame(maxWidth: 100, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(Theme.black.opacity(0.6))
            .clipShape(Capsule())

            ProBar(camera: camera, open: $openControl)

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Image(systemName: usb.isConnected ? "cable.connector" : hasWifi ? "wifi" : "wifi.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(usb.isConnected || hasWifi ? Theme.gray2 : Theme.red)
                if battery >= 0 {
                    HStack(spacing: 3) {
                        Image(systemName: batteryIcon)
                            .font(.system(size: 13, weight: .semibold))
                        Text(verbatim: "\(Int((battery * 100).rounded()))%")
                            .font(Theme.font(13, .semibold).monospacedDigit())
                    }
                    .foregroundColor(battery < 0.15 ? Theme.red : Theme.gray2)
                }
                Text(verbatim: "\(camera.pro.height)p\(camera.pro.fps)")
                    .font(Theme.font(13, .semibold).monospacedDigit())
                    .foregroundColor(Theme.gray2)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 40)
            .background(Theme.black.opacity(0.6))
            .clipShape(Capsule())

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Theme.black.opacity(0.6))
                    .clipShape(Circle())
            }
        }
    }

    @ViewBuilder
    private var stateLabel: some View {
        switch tally {
        case .onAir:
            Text("● no ar").font(Theme.font(15, .heavy)).foregroundColor(Theme.red)
        case .preview:
            Text("● na prévia").font(Theme.font(15, .semibold)).foregroundColor(Theme.green)
        case .off:
            Text(linkText.text)
                .font(Theme.font(14))
                .foregroundColor(linkText.problem ? Theme.red : Theme.gray2)
                .lineLimit(1)
        }
    }

    private var batteryIcon: String {
        if UIDevice.current.batteryState == .charging { return "battery.100.bolt" }
        if battery > 0.75 { return "battery.100" }
        if battery > 0.5 { return "battery.75" }
        if battery > 0.25 { return "battery.50" }
        if battery > 0.1 { return "battery.25" }
        return "battery.0"
    }

    /// Embaixo: histograma à esquerda; ferramentas e "falar" à direita.
    private var bottomBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ProHistogram(analyzer: camera.analyzer)

            Spacer()

            ProTools(camera: camera)

            if intercom.isAvailable {
                talkButton
            }
        }
    }

    // MARK: - Intercom

    /// "falar": fala enquanto o dedo estiver no botão.
    private var talkButton: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if intercom.micDenied {
                hint("Microfone bloqueado: libere em Ajustes")
            } else if !intercom.hasHeadset {
                hint("Ligue um fone para ouvir")
            }
            HStack(spacing: 8) {
                Image(systemName: talkPressed ? "mic.fill" : "mic")
                Text(talkPressed ? "falando" : "falar")
            }
            .font(Theme.font(17, .semibold))
            .foregroundColor(talkPressed ? .white : Theme.black)
            .padding(.horizontal, 20)
            .frame(minHeight: 48)
            .background(talkPressed ? Theme.red : Color.white)
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !talkPressed {
                            talkPressed = true
                            intercom.setTalking(true)
                        }
                    }
                    .onEnded { _ in
                        talkPressed = false
                        intercom.setTalking(false)
                    }
            )
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(Theme.font(12, .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.black.opacity(0.7))
            .clipShape(Capsule())
    }

    private func chip(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(Theme.font(14, .semibold))
            .foregroundColor(.white)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.black.opacity(0.7))
            .clipShape(Capsule())
    }

    // MARK: - Aviso do diretor

    /// Fica no alto da tela, para o operador continuar vendo o enquadramento enquanto obedece.
    private func directorMessage(_ command: DirectorCommand) -> some View {
        VStack {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("diretor")
                        .font(Theme.font(13, .semibold))
                        .foregroundColor(Theme.gray)
                    Text(command.text)
                        .font(Theme.font(38, .heavy))
                        .foregroundColor(Theme.black)
                        .lineLimit(2)
                        .minimumScaleFactor(0.5)
                }
                Spacer(minLength: 8)
                Button {
                    inbox.acknowledge()
                } label: {
                    Text("Entendi")
                        .font(Theme.font(19, .semibold))
                        .foregroundColor(.white)
                        .frame(minWidth: 130, minHeight: 50)
                        .background(Theme.black)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: 640)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(radius: 10)
            .padding(.top, 58)
            .padding(.horizontal, 24)
            Spacer()
        }
    }

    // MARK: - Conectar (QR do live)

    private func startScanning() {
        scanHint = nil
        camera.startScanning { text in
            guard let pairing = Pairing.parse(text) else {
                scanHint = "Este QR não é do somun live"
                return
            }
            link.setPairing(pairing)
            camera.stopScanning()
            rescan = false
            showNotice("Conectado a \(pairing.sourceName)")
        }
    }

    private func stopScanning() {
        camera.stopScanning()
        rescan = false
    }

    private func showNotice(_ text: String) {
        notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if notice == text {
                notice = nil
            }
        }
    }

    private var linkText: (text: String, problem: Bool) {
        if usb.isConnected {
            return ("pronta", false)
        }
        switch link.state {
        case .starting:
            return ("preparando…", false)
        case .noWifi:
            return ("sem Wi-Fi", true)
        case .waiting:
            return ("sem conexão", true)
        case .connecting:
            return ("procurando o live…", false)
        case .sending:
            return ("pronta", false)
        case .failed(let message):
            return (message, true)
        }
    }

    @ViewBuilder
    private var statusMessage: some View {
        switch camera.status {
        case .starting:
            ProgressView()
                .tint(.white)
        case .running:
            EmptyView()
        case .denied:
            messageBox("Sem acesso à câmera. Abra Ajustes › somun cam e ative a Câmera.")
        case .failed(let reason):
            messageBox(reason)
        }
    }

    private func messageBox(_ text: String) -> some View {
        Text(text)
            .font(Theme.font(16))
            .multilineTextAlignment(.center)
            .foregroundColor(.white)
            .padding(16)
            .background(Theme.black.opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(24)
    }
}

// MARK: - Tela de conectar

/// Por cima da imagem da câmera: quem é, o visor do QR e onde achar o QR no live.
struct ConnectOverlay: View {
    @ObservedObject var account: Account
    var hint: String?
    var canCancel: Bool
    var onCancel: () -> Void
    var onSettings: () -> Void

    var body: some View {
        ZStack {
            Theme.black.opacity(0.55).ignoresSafeArea().allowsHitTesting(false)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Avatar(name: account.volunteer?.name ?? "", photo: account.volunteer?.photo ?? "", size: 34)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(account.volunteer?.name ?? "")
                            .font(Theme.font(16, .semibold))
                            .foregroundColor(Theme.text)
                        Text(account.volunteer?.email ?? "")
                            .font(Theme.font(12))
                            .foregroundColor(Theme.gray2)
                    }
                    Spacer()
                    if canCancel {
                        Button("Cancelar", action: onCancel)
                            .buttonStyle(ChipButtonStyle(active: false))
                    }
                    Button(action: onSettings) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(Theme.black.opacity(0.6))
                            .clipShape(Circle())
                    }
                }
                Spacer()
                HStack(spacing: 36) {
                    Viewfinder()
                        .frame(width: 200, height: 200)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Aponte para o QR do live")
                            .font(Theme.font(24, .semibold))
                            .foregroundColor(.white)
                        Text("No somun live: + › Câmeras › cam.")
                            .font(Theme.font(15))
                            .foregroundColor(Theme.gray2)
                        Text("Você vai aparecer como \"\(account.firstName)\" na mesa.")
                            .font(Theme.font(15))
                            .foregroundColor(Theme.gray2)
                        if let hint {
                            Text(hint)
                                .font(Theme.font(15, .semibold))
                                .foregroundColor(Theme.red)
                        }
                    }
                    .frame(maxWidth: 340, alignment: .leading)
                }
                Spacer()
            }
            .padding(16)
        }
    }
}

/// Os quatro cantos brancos do visor do QR.
struct Viewfinder: View {
    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            let arm = side * 0.18
            Path { path in
                let r = CGRect(x: 0, y: 0, width: side, height: side)
                path.move(to: CGPoint(x: r.minX, y: r.minY + arm)); path.addLine(to: CGPoint(x: r.minX, y: r.minY)); path.addLine(to: CGPoint(x: r.minX + arm, y: r.minY))
                path.move(to: CGPoint(x: r.maxX - arm, y: r.minY)); path.addLine(to: CGPoint(x: r.maxX, y: r.minY)); path.addLine(to: CGPoint(x: r.maxX, y: r.minY + arm))
                path.move(to: CGPoint(x: r.maxX, y: r.maxY - arm)); path.addLine(to: CGPoint(x: r.maxX, y: r.maxY)); path.addLine(to: CGPoint(x: r.maxX - arm, y: r.maxY))
                path.move(to: CGPoint(x: r.minX + arm, y: r.maxY)); path.addLine(to: CGPoint(x: r.minX, y: r.maxY)); path.addLine(to: CGPoint(x: r.minX, y: r.maxY - arm))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - Ajustes

struct SettingsView: View {
    @ObservedObject var account: Account
    @ObservedObject var camera: CameraController
    @Binding var showGrid: Bool
    @Binding var showVertical: Bool
    var connectedTo: String?
    var onReconnect: () -> Void
    var onSignOut: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Theme.panel.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text("Ajustes")
                            .font(Theme.font(22, .semibold))
                            .foregroundColor(Theme.text)
                        Spacer()
                        Button("OK") { dismiss() }
                            .buttonStyle(PrimaryButtonStyle())
                    }

                    HStack(spacing: 12) {
                        Avatar(name: account.volunteer?.name ?? "", photo: account.volunteer?.photo ?? "", size: 40)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(account.volunteer?.name ?? "")
                                .font(Theme.font(17, .semibold))
                            Text(account.volunteer?.email ?? "")
                                .font(Theme.font(13))
                                .foregroundColor(Theme.gray2)
                        }
                        Spacer()
                        Button("Sair da conta", action: onSignOut)
                            .buttonStyle(ChipButtonStyle(active: false))
                    }
                    .foregroundColor(Theme.text)

                    group {
                        HStack {
                            Text("Resolução")
                            Spacer()
                            ForEach([1080, 720], id: \.self) { height in
                                Button(String(height) + "p") { camera.setFormat(height: height) }
                                    .buttonStyle(ChipButtonStyle(active: camera.pro.height == height))
                            }
                        }
                        Divider().background(Theme.line2)
                        HStack {
                            Text("Quadros por segundo")
                            Spacer()
                            ForEach(camera.pro.fpsOptions, id: \.self) { fps in
                                Button(String(fps)) { camera.setFormat(fps: fps) }
                                    .buttonStyle(ChipButtonStyle(active: camera.pro.fps == fps))
                            }
                        }
                    }

                    group {
                        Toggle("Grade", isOn: $showGrid)
                        Divider().background(Theme.line2)
                        Toggle("Guia vertical 9:16", isOn: $showVertical)
                    }

                    group {
                        HStack {
                            VStack(alignment: .leading, spacing: 0) {
                                Text("Live")
                                Text(connectedTo ?? "não conectado")
                                    .font(Theme.font(13))
                                    .foregroundColor(Theme.gray2)
                            }
                            Spacer()
                            Button("Conectar a outro live", action: onReconnect)
                                .buttonStyle(ChipButtonStyle(active: false))
                        }
                    }

                    Text("somun cam v\(PCLink.appVersion)")
                        .font(Theme.font(12))
                        .foregroundColor(Theme.gray)
                }
                .font(Theme.font(17))
                .foregroundColor(Theme.text)
                .tint(Theme.gray)
                .padding(24)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(16)
        .background(Theme.panel2)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }
}

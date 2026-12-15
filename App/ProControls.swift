import SwiftUI

/// Os controles Pro da tela da câmera (14/12, estilo Blackmagic Camera): na barra de cima ISO · Obturador ·
/// Branco · Matiz · Foco · Lente; um toque abre a janelinha "A | manual" com o deslizante.
enum ProControl: Hashable {
    case iso, shutter, white, tint, focus, lens
}

// MARK: - Textos dos valores

enum ProText {
    static func iso(_ value: Float) -> String {
        String(Int(value.rounded()))
    }

    static func shutter(_ seconds: Double) -> String {
        guard seconds > 0 else { return "–" }
        if seconds >= 0.5 {
            return String(format: "%.1f\"", seconds).replacingOccurrences(of: ".", with: ",")
        }
        return "1/\(Int((1.0 / seconds).rounded()))"
    }

    static func kelvin(_ value: Float) -> String {
        "\(Int((value / 100).rounded()) * 100)K"
    }

    static func tint(_ value: Float) -> String {
        let rounded = Int(value.rounded())
        if rounded > 0 { return "+\(rounded)" }
        if rounded < 0 { return "−\(-rounded)" }
        return "0"
    }

    static func focus(_ lens: Float) -> String {
        String(Int((lens * 100).rounded()))
    }

    static func zoom(_ factor: CGFloat, base: CGFloat) -> String {
        String(format: "%.1f×", Double(factor / max(base, 0.1))).replacingOccurrences(of: ".", with: ",")
    }

    static func aperture(_ value: Float) -> String {
        value > 0 ? String(format: "f/%.1f", value).replacingOccurrences(of: ".", with: ",") : ""
    }
}

// MARK: - Uma casa da barra de cima

struct ProCell: View {
    let caption: String
    let value: String
    let auto: Bool
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                Text(caption)
                    .font(Theme.font(10, .semibold))
                    .foregroundColor(Theme.gray)
                    .lineLimit(1)
                    .fixedSize()
                HStack(spacing: 3) {
                    Text(verbatim: value)
                        .font(Theme.font(14, .semibold).monospacedDigit())
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if auto {
                        Text("A")
                            .font(Theme.font(10, .heavy))
                            .foregroundColor(Theme.gray2)
                    }
                }
            }
            .fixedSize()
            .padding(.horizontal, 5)
            .frame(minWidth: 44, minHeight: 40)
            .background(selected ? Theme.panel2 : Color.clear)
            .overlay(alignment: .bottom) {
                if selected {
                    Rectangle().fill(Color.white).frame(height: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// ISO · Obturador · Branco · Matiz · Foco · Lente, numa cápsula escura.
struct ProBar: View {
    @ObservedObject var camera: CameraController
    @Binding var open: ProControl?

    var body: some View {
        let pro = camera.pro
        HStack(spacing: 2) {
            cell(.iso, "ISO", ProText.iso(pro.iso), pro.isoAuto)
            cell(.shutter, "Obturador", ProText.shutter(pro.shutter), pro.shutterAuto)
            cell(.white, "Branco", ProText.kelvin(pro.kelvin), pro.whiteAuto)
            cell(.tint, "Matiz", ProText.tint(pro.tint), pro.whiteAuto)
            cell(.focus, "Foco", ProText.focus(pro.lens), pro.focusAuto)
            cell(.lens, "Lente", ProText.zoom(camera.zoomFactor, base: camera.baseZoom), false)
        }
        .padding(.horizontal, 4)
        .fixedSize()
        .background(Theme.black.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func cell(_ control: ProControl, _ caption: String, _ value: String, _ auto: Bool) -> some View {
        ProCell(caption: caption, value: value, auto: auto, selected: open == control) {
            open = open == control ? nil : control
        }
    }
}

// MARK: - A janelinha de cada controle

struct ProPanel: View {
    let control: ProControl
    @ObservedObject var camera: CameraController
    /// Enquanto o dedo está no deslizante, ele manda (a câmera responde um instante depois).
    @State private var draft: Double?

    var body: some View {
        let pro = camera.pro
        VStack(alignment: .leading, spacing: 10) {
            switch control {
            case .iso:
                modeRow(auto: pro.isoAuto, can: pro.canExposure,
                        setAuto: { camera.setISO(auto: true) }, setManual: { camera.setISO(auto: false) })
                stopsSlider(count: pro.isoStops.count,
                            current: nearest(pro.iso, in: pro.isoStops),
                            label: { ProText.iso(pro.isoStops[$0]) }) { index in
                    camera.setISO(auto: false, value: pro.isoStops[index])
                }
                .disabled(!pro.canExposure)
            case .shutter:
                modeRow(auto: pro.shutterAuto, can: pro.canExposure,
                        setAuto: { camera.setShutter(auto: true) }, setManual: { camera.setShutter(auto: false) })
                stopsSlider(count: pro.shutterStops.count,
                            current: nearest(pro.shutter, in: pro.shutterStops),
                            label: { ProText.shutter(pro.shutterStops[$0]) }) { index in
                    camera.setShutter(auto: false, value: pro.shutterStops[index])
                }
                .disabled(!pro.canExposure)
            case .white:
                modeRow(auto: pro.whiteAuto, can: pro.canWhite,
                        setAuto: { camera.setWhite(auto: true) }, setManual: { camera.setWhite(auto: false) })
                rangeSlider(value: Double(pro.kelvin), range: 2500...10000, step: 100,
                            left: "2500K", right: "10000K", text: { ProText.kelvin(Float($0)) }) { value in
                    camera.setWhite(auto: false, kelvin: Float(value))
                }
                .disabled(!pro.canWhite)
            case .tint:
                modeRow(auto: pro.whiteAuto, can: pro.canWhite,
                        setAuto: { camera.setWhite(auto: true) }, setManual: { camera.setWhite(auto: false) })
                rangeSlider(value: Double(pro.tint), range: -60...60, step: 1,
                            left: "verde", right: "rosa", text: { ProText.tint(Float($0)) }) { value in
                    camera.setWhite(auto: false, tint: Float(value))
                }
                .disabled(!pro.canWhite)
            case .focus:
                modeRow(auto: pro.focusAuto, can: pro.canFocus,
                        setAuto: { camera.setFocus(auto: true) }, setManual: { camera.setFocus(auto: false) })
                rangeSlider(value: Double(pro.lens), range: 0...1, step: 0.01,
                            left: "perto", right: "longe", text: { ProText.focus(Float($0)) }) { value in
                    camera.setFocus(auto: false, lens: Float(value))
                }
                .disabled(!pro.canFocus)
            case .lens:
                HStack(spacing: 6) {
                    ForEach(camera.lenses, id: \.self) { lens in
                        Button(lens.label) {
                            camera.selectLens(lens)
                        }
                        .buttonStyle(ChipButtonStyle(active: camera.currentLens == lens))
                    }
                    Spacer()
                    Text(ProText.aperture(pro.aperture))
                        .font(Theme.font(14, .semibold).monospacedDigit())
                        .foregroundColor(Theme.gray2)
                }
                rangeSlider(value: Double(camera.zoomFactor), range: 1...Double(max(camera.maxZoom, 1.01)), step: 0.01,
                            left: "", right: "",
                            text: { ProText.zoom(CGFloat($0), base: camera.baseZoom) }) { value in
                    camera.setZoom(CGFloat(value), smooth: false)
                }
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(Theme.black.opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line2, lineWidth: 1))
    }

    // MARK: Partes

    private func modeRow(auto: Bool, can: Bool, setAuto: @escaping () -> Void,
                         setManual: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Button("A", action: setAuto)
                .buttonStyle(ChipButtonStyle(active: auto))
            Button("manual", action: setManual)
                .buttonStyle(ChipButtonStyle(active: !auto))
                .disabled(!can)
            Spacer()
        }
    }

    /// Deslizante que anda pelos valores de câmera (ISO 100, 125, 160…; 1/50, 1/60…).
    private func stopsSlider(count: Int, current: Int, label: @escaping (Int) -> String,
                             set: @escaping (Int) -> Void) -> some View {
        let top = max(count - 1, 1)
        let shown = draft.map { Int($0.rounded()) } ?? current
        return HStack(spacing: 10) {
            Slider(
                value: Binding(
                    get: { draft ?? Double(current) },
                    set: { value in
                        draft = value
                        let index = min(max(Int(value.rounded()), 0), count - 1)
                        if count > 0 { set(index) }
                    }
                ),
                in: 0...Double(top),
                step: 1,
                onEditingChanged: { editing in if !editing { draft = nil } }
            )
            .tint(.white)
            Text(count > 0 ? label(min(max(shown, 0), count - 1)) : "–")
                .font(Theme.font(15, .semibold).monospacedDigit())
                .foregroundColor(.white)
                .frame(minWidth: 62, alignment: .trailing)
        }
    }

    /// Deslizante com palavras nas pontas (verde | rosa, perto | longe) e o valor do lado.
    private func rangeSlider(value: Double, range: ClosedRange<Double>, step: Double, left: String, right: String,
                             text: @escaping (Double) -> String, set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            if !left.isEmpty {
                Text(left).font(Theme.font(12)).foregroundColor(Theme.gray2)
            }
            Slider(
                value: Binding(
                    get: { draft ?? min(max(value, range.lowerBound), range.upperBound) },
                    set: { newValue in
                        draft = newValue
                        set(newValue)
                    }
                ),
                in: range,
                step: step,
                onEditingChanged: { editing in if !editing { draft = nil } }
            )
            .tint(.white)
            if !right.isEmpty {
                Text(right).font(Theme.font(12)).foregroundColor(Theme.gray2)
            }
            Text(text(draft ?? value))
                .font(Theme.font(15, .semibold).monospacedDigit())
                .foregroundColor(.white)
                .frame(minWidth: 56, alignment: .trailing)
        }
    }

    private func nearest(_ value: Float, in list: [Float]) -> Int {
        guard !list.isEmpty else { return 0 }
        return list.indices.min { abs(log2(list[$0] / max(value, 1))) < abs(log2(list[$1] / max(value, 1))) } ?? 0
    }

    private func nearest(_ value: Double, in list: [Double]) -> Int {
        guard !list.isEmpty, value > 0 else { return 0 }
        return list.indices.min { abs(log2(list[$0] / value)) < abs(log2(list[$1] / value)) } ?? 0
    }
}

// MARK: - Histograma

struct HistogramView: View {
    let bars: [Float]

    var body: some View {
        GeometryReader { geometry in
            Path { path in
                guard bars.count > 1 else { return }
                let w = geometry.size.width
                let h = geometry.size.height
                path.move(to: CGPoint(x: 0, y: h))
                for (index, bar) in bars.enumerated() {
                    let x = w * CGFloat(index) / CGFloat(bars.count - 1)
                    path.addLine(to: CGPoint(x: x, y: h - h * CGFloat(bar)))
                }
                path.addLine(to: CGPoint(x: w, y: h))
                path.closeSubpath()
            }
            .fill(Color.white.opacity(0.75))
        }
        .padding(6)
        .frame(width: 150, height: 58)
        .background(Theme.black.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Ferramentas (embaixo, à direita)

struct ProTools: View {
    @ObservedObject var camera: CameraController
    @AppStorage("somun.zebra") private var zebra = false
    @AppStorage("somun.peaking") private var peaking = false
    @AppStorage("somun.histogram") private var histogram = false

    var body: some View {
        HStack(spacing: 6) {
            toggle("zebra", $zebra)
            toggle("realce", $peaking)
            toggle("histograma", $histogram)
            Button("estabilizar") {
                camera.setStabilize(!camera.pro.stabilize)
            }
            .buttonStyle(ChipButtonStyle(active: camera.pro.stabilize))
        }
        .onAppear { apply() }
        .onChange(of: zebra) { _ in apply() }
        .onChange(of: peaking) { _ in apply() }
        .onChange(of: histogram) { _ in apply() }
    }

    private func toggle(_ title: String, _ value: Binding<Bool>) -> some View {
        Button(title) { value.wrappedValue.toggle() }
            .buttonStyle(ChipButtonStyle(active: value.wrappedValue))
    }

    private func apply() {
        camera.analyzer.configure(zebra: zebra, peaking: peaking, histogram: histogram)
    }
}

/// A zebra e o realce por cima da imagem, encaixados no 16:9 da imagem (como a prévia).
struct ProOverlay: View {
    @ObservedObject var analyzer: FrameAnalyzer

    var body: some View {
        if let image = analyzer.overlay {
            Image(uiImage: image)
                .resizable()
                .interpolation(.none)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        }
    }
}

struct ProHistogram: View {
    @ObservedObject var analyzer: FrameAnalyzer

    var body: some View {
        if !analyzer.histogram.isEmpty {
            HistogramView(bars: analyzer.histogram)
        }
    }
}

import SwiftUI

/// Identidade do somun (14/12): cores, fonte Outfit e a marca "cam.".
enum Theme {
    static let black = Color(hex: 0x141414)
    static let panel = Color(hex: 0x1C1C1C)
    static let panel2 = Color(hex: 0x232323)
    static let line = Color(hex: 0x2A2A2A)
    static let line2 = Color(hex: 0x3A3A3A)
    static let text = Color(hex: 0xF2F2F2)
    static let gray = Color(hex: 0x8C8C8C)
    static let gray2 = Color(hex: 0xA8A8A8)
    /// Só para o que está no ar, atrasado ou com erro.
    static let red = Color(hex: 0xE5483B)
    /// Só para "na prévia" (decidido 10/12: verde, o padrão das transmissões).
    static let green = Color(hex: 0x2FBF71)

    /// Outfit (fontes dentro do app). Pesos: 200, 400, 600, 800.
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .ultraLight, .thin, .light:
            name = "Outfit-ExtraLight"
        case .semibold, .bold:
            name = "Outfit-SemiBold"
        case .heavy, .black:
            name = "Outfit-ExtraBold"
        default:
            name = "Outfit-Regular"
        }
        return .custom(name, size: size)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}

/// A palavra "cam" grossa com o ponto vermelho.
struct CamMark: View {
    var size: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Text("cam").foregroundColor(.white)
            Text(".").foregroundColor(Theme.red)
        }
        .font(Theme.font(size, .heavy))
    }
}

/// O ícone do app: quadrado escuro de cantos arredondados com "cam.".
struct CamIcon: View {
    var size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
            .fill(Theme.panel2)
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                    .strokeBorder(Theme.line2, lineWidth: 1)
            )
            .overlay(CamMark(size: size * 0.31))
            .frame(width: size, height: size)
    }
}

/// "somun" com "som" fino e "un" grosso, e um complemento ("cam").
struct SomunName: View {
    var size: CGFloat
    var suffix: String = ""

    var body: some View {
        HStack(spacing: 0) {
            Text("som").font(Theme.font(size, .ultraLight))
            Text("un").font(Theme.font(size, .heavy))
            if !suffix.isEmpty {
                Text(" " + suffix).font(Theme.font(size, .regular))
            }
        }
        .foregroundColor(Theme.text)
    }
}

/// Botão principal: branco com letra preta.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(17, .semibold))
            .foregroundColor(Theme.black)
            .padding(.horizontal, 22)
            .frame(minHeight: 48)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Botão de cima da imagem (lentes, travas): escuro; ligado = branco.
struct ChipButtonStyle: ButtonStyle {
    var active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(15, .semibold))
            .foregroundColor(active ? Theme.black : .white)
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 40)
            .background(active ? Color.white : Theme.black.opacity(0.6))
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(active ? Color.clear : Color.white.opacity(0.15), lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Foto (ou inicial) da pessoa.
struct Avatar: View {
    var name: String
    var photo: String
    var size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(Theme.line2)
            Text(String(name.prefix(1)).uppercased())
                .font(Theme.font(size * 0.45, .semibold))
                .foregroundColor(Theme.text)
            if let url = URL(string: photo), !photo.isEmpty {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
                .clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
    }
}

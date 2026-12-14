import AuthenticationServices
import Foundation
import Security
import UIKit

/// Quem está usando o somun cam (14/12): só entra quem está na equipe da igreja.
///
/// "Entrar com Google" abre a página `entrar-cam.html` do site do Diretor num navegador seguro do
/// sistema (`ASWebAuthenticationSession`). A página entra com o Google, confere se a conta está
/// ligada a alguém da equipe e volta para o app por `somuncam://entrou?...` com o nome da pessoa e o
/// refresh token da conta (nunca a senha). O token fica no Keychain; o nome, no aparelho.
/// Ao abrir o app, com internet, confere de novo se a pessoa continua na equipe.
final class Account: NSObject, ObservableObject {
    struct Volunteer: Codable, Equatable {
        var name: String
        var email: String
        var photo: String
        var team: String
    }

    @Published private(set) var volunteer: Volunteer?
    @Published private(set) var busy = false
    @Published var message: String?

    static let site = "https://denysondetrano30.github.io/projeto-live-diretor/entrar-cam.html"
    private static let apiKey = "AIzaSyBubqovhUfM_HFrlGfFhBygVg2FjMi5DD0"
    private static let projectId = "projeto-live-e7ccb"
    private static let storeKey = "somun.volunteer"
    private static let tokenKey = "somun.refreshToken"

    private var session: ASWebAuthenticationSession?

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let saved = try? JSONDecoder().decode(Volunteer.self, from: data),
           Keychain.read(Self.tokenKey) != nil
        {
            volunteer = saved
        }
    }

    /// Nome que vai para o somun live (`WHO <nome>`), lido de qualquer fila.
    static func linkName() -> String? {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let saved = try? JSONDecoder().decode(Volunteer.self, from: data) else { return nil }
        let name = saved.name.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : String(name.prefix(60))
    }

    var firstName: String {
        volunteer?.name.split(separator: " ").first.map(String.init) ?? ""
    }

    // MARK: - Entrar e sair

    func signIn() {
        guard !busy else { return }
        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        guard var components = URLComponents(string: Self.site) else { return }
        components.queryItems = [URLQueryItem(name: "s", value: state)]
        guard let url = components.url else { return }
        message = nil
        busy = true
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "somuncam") { [weak self] callback, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.session = nil
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    return
                }
                guard let callback else {
                    self.message = "Não deu para entrar. Tente de novo."
                    return
                }
                self.finish(callback, state: state)
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        if !session.start() {
            busy = false
            message = "Não deu para abrir o login."
        }
    }

    private func finish(_ url: URL, state: String) {
        var values: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            values[item.name] = item.value ?? ""
        }
        guard url.host == "entrou", values["s"] == state,
              let token = values["t"], !token.isEmpty,
              let team = values["e"], !team.isEmpty else {
            message = "Não deu para entrar. Tente de novo."
            return
        }
        let person = Volunteer(
            name: values["n"] ?? "",
            email: values["m"] ?? "",
            photo: values["f"] ?? "",
            team: team
        )
        Keychain.save(Self.tokenKey, token)
        save(person)
    }

    func signOut(_ reason: String? = nil) {
        Keychain.delete(Self.tokenKey)
        UserDefaults.standard.removeObject(forKey: Self.storeKey)
        volunteer = nil
        message = reason
    }

    private func save(_ person: Volunteer) {
        if let data = try? JSONEncoder().encode(person) {
            UserDefaults.standard.set(data, forKey: Self.storeKey)
        }
        volunteer = person
    }

    // MARK: - Conferir se continua na equipe

    /// Sem internet (ou o Google fora do ar), não faz nada: a câmera nunca para por causa disso.
    func verify() {
        guard let person = volunteer, let token = Keychain.read(Self.tokenKey) else { return }
        Task {
            guard let tokens = await Self.refresh(token) else { return }
            if tokens.invalid {
                await MainActor.run { self.signOut("Entre de novo.") }
                return
            }
            if let newToken = tokens.refresh {
                Keychain.save(Self.tokenKey, newToken)
            }
            guard let idToken = tokens.id else { return }
            let result = await Self.teamMember(person.team, idToken: idToken)
            await MainActor.run {
                switch result {
                case .some(.some(let name)):
                    if !name.isEmpty && name != person.name {
                        var updated = person
                        updated.name = name
                        self.save(updated)
                    }
                case .some(.none):
                    self.signOut("Esta conta não está na equipe. Peça um convite.")
                case .none:
                    break
                }
            }
        }
    }

    private struct Tokens {
        var id: String?
        var refresh: String?
        var invalid = false
    }

    private static func refresh(_ token: String) async -> Tokens? {
        guard let url = URL(string: "https://securetoken.googleapis.com/v1/token?key=\(apiKey)") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: token),
        ]
        request.httpBody = body.percentEncodedQuery?.data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if http.statusCode == 400 {
            return Tokens(invalid: true)
        }
        guard http.statusCode == 200, let json else { return nil }
        return Tokens(id: json["id_token"] as? String, refresh: json["refresh_token"] as? String)
    }

    /// nil = não deu para saber; .some(nil) = não está na equipe; .some(nome) = está.
    private static func teamMember(_ team: String, idToken: String) async -> String?? {
        let path = team.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? team
        guard let url = URL(string: "https://firestore.googleapis.com/v1/projects/\(projectId)/databases/(default)/documents/equipe/\(path)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(idToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 403 || http.statusCode == 404 {
            return .some(nil)
        }
        guard http.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let fields = json["fields"] as? [String: Any]
        let name = (fields?["nome"] as? [String: Any])?["stringValue"] as? String
        return .some(name ?? "")
    }
}

extension Account: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}

/// Guarda o refresh token no Keychain (só neste aparelho).
enum Keychain {
    private static let service = "somun.cam"

    static func save(_ key: String, _ value: String) {
        delete(key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(value.utf8),
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func read(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

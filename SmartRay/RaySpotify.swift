import Foundation
import SwiftUI
import AuthenticationServices
import CryptoKit
import Security

@MainActor final class RaySpotify: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = RaySpotify()
    static let redirect = "smartray://spotify-callback"
    @Published var clientID = UserDefaults.standard.string(forKey: "spotifyClientID") ?? ""
    @Published private(set) var connected = false
    @Published private(set) var status = ""
    @Published private(set) var authorizing = false
    private struct Token: Codable { var access: String; var refresh: String; var expires: Date; var client: String }
    private var token: Token?
    private var authSession: ASWebAuthenticationSession?
    private let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "SmartRay.Spotify", kSecAttrAccount as String: "oauth"]
    private override init() {
        super.init()
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let bytes = result as? Data {
            token = try? JSONDecoder().decode(Token.self, from: bytes)
        }
        connected = token?.client == clientID && token != nil
    }
    private func save(_ value: Token) throws {
        let data = try JSONEncoder().encode(value)
        let result = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if result == errSecItemNotFound {
            var query = key
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw RayError.failure("Не вдалося зберегти Spotify у Keychain.") }
        } else if result != errSecSuccess { throw RayError.failure("Не вдалося оновити Spotify у Keychain.") }
        token = value; connected = true
    }
    func disconnect() {
        authSession?.cancel(); authSession = nil
        SecItemDelete(key as CFDictionary); token = nil; connected = false; status = "Відключено"
    }
    private func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw RayError.failure("Помилка генерації OAuth.") }
        return Self.base64(Data(bytes))
    }
    private static func base64(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    func authorize() {
        guard !authorizing else { return }
        let client = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard client.range(of: "^[a-fA-F0-9]{32}$", options: .regularExpression) != nil else { status = "Вкажи Client ID із Spotify Developer Dashboard."; return }
        disconnect()
        clientID = client; UserDefaults.standard.set(client, forKey: "spotifyClientID")
        do {
            let verifier = try random(), state = try random()
            var url = URLComponents(string: "https://accounts.spotify.com/authorize")!
            url.queryItems = [
                .init(name: "client_id", value: client), .init(name: "response_type", value: "code"),
                .init(name: "redirect_uri", value: Self.redirect), .init(name: "state", value: state),
                .init(name: "code_challenge_method", value: "S256"), .init(name: "code_challenge", value: Self.base64(Data(SHA256.hash(data: Data(verifier.utf8))))),
                .init(name: "scope", value: "user-read-playback-state user-modify-playback-state user-read-currently-playing")
            ]
            authorizing = true; status = "Авторизація…"
            let session = ASWebAuthenticationSession(url: url.url!, callbackURLScheme: "smartray") { [weak self] callback, error in
                Task { @MainActor in
                    guard let self else { return }
                    defer { self.authorizing = false; self.authSession = nil }
                    guard let callback, callback.host == "spotify-callback",
                          let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
                          items.first(where: { $0.name == "state" })?.value == state,
                          let code = items.first(where: { $0.name == "code" })?.value else {
                        self.status = error == nil ? "Spotify не підтвердив авторизацію." : "Авторизацію перервано."; return
                    }
                    do {
                        let next = try await self.exchange(["grant_type": "authorization_code", "code": code, "redirect_uri": Self.redirect, "code_verifier": verifier, "client_id": client], client: client, previous: nil)
                        guard self.clientID == client else { return }
                        try self.save(next); self.status = "Spotify підключено"
                    } catch { self.status = error.localizedDescription }
                }
            }
            session.presentationContextProvider = self; authSession = session
            if !session.start() { authorizing = false; authSession = nil; status = "Не вдалося відкрити авторизацію." }
        } catch { status = error.localizedDescription }
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
    private func exchange(_ params: [String: String], client: String, previous: String?) async throws -> Token {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"; req.timeoutInterval = 20
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        req.httpBody = Data(params.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String,
              let refresh = (json["refresh_token"] as? String) ?? previous else { throw RayError.failure("Spotify: авторизація не вдалася. Перевір Client ID і redirect URI.") }
        return Token(access: access, refresh: refresh, expires: Date().addingTimeInterval((json["expires_in"] as? Double ?? 3600) - 60), client: client)
    }
    private func access(force: Bool = false) async throws -> String {
        guard let token, token.client == clientID else { throw RayError.failure("Спочатку підключи Spotify у параметрах SmartRay.") }
        if !force && token.expires > Date() { return token.access }
        let next = try await exchange(["grant_type": "refresh_token", "refresh_token": token.refresh, "client_id": token.client], client: token.client, previous: token.refresh)
        guard self.token?.client == token.client, clientID == token.client else { throw CancellationError() }
        try save(next); return next.access
    }
    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: [String: Any]? = nil) async throws -> Data {
        for attempt in 0...1 {
            var url = URLComponents(string: "https://api.spotify.com/v1/" + path)!
            if !query.isEmpty { url.queryItems = query }
            var req = URLRequest(url: url.url!); req.httpMethod = method; req.timeoutInterval = 15
            req.setValue("Bearer " + (try await access(force: attempt == 1)), forHTTPHeaderField: "Authorization")
            if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) { return data }
            if code == 401 && attempt == 0 { continue }
            if code == 404 { throw RayError.failure("Spotify не бачить активного програвача. Відкрий Spotify та увімкни будь-яку пісню.") }
            if code == 403 { throw RayError.failure("Spotify не дозволив дію. Потрібен Premium та доступ застосунку.") }
            if code == 429 { throw RayError.failure("Spotify тимчасово обмежив запити.") }
            throw RayError.failure("Spotify: HTTP \(code).")
        }
        throw RayError.failure("Підключи Spotify повторно.")
    }
    func execute(_ action: String, query: String = "") async throws -> String {
        switch action {
        case "pause": _ = try await request("me/player/pause", method: "PUT"); return "Музику поставлено на паузу."
        case "resume": _ = try await request("me/player/play", method: "PUT"); return "Відтворення продовжено."
        case "next": _ = try await request("me/player/next", method: "POST"); return "Наступна пісня."
        case "previous": _ = try await request("me/player/previous", method: "POST"); return "Попередня пісня."
        case "current":
            let data = try await request("me/player/currently-playing")
            guard !data.isEmpty, let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let item = root["item"] as? [String: Any], let name = item["name"] as? String else { return "Зараз нічого не грає." }
            let artists = (item["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.joined(separator: ", ")
            return "Зараз грає \(name)" + (artists.isEmpty ? "." : " — \(artists).")
        case "play":
            let type = query.lowercased().hasPrefix("плейлист ") ? "playlist" : "track"
            let term = type == "playlist" ? String(query.dropFirst("плейлист ".count)) : query
            let data = try await request("search", query: [.init(name: "q", value: term), .init(name: "type", value: type), .init(name: "limit", value: "5")])
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let results = root[type + "s"] as? [String: Any], let items = results["items"] as? [[String: Any]], let item = items.first, let uri = item["uri"] as? String else { return "Не знайшла \(term) у Spotify." }
            let body: [String: Any] = type == "playlist" ? ["context_uri": uri] : ["uris": [uri]]
            _ = try await request("me/player/play", method: "PUT", body: body)
            return "Вмикаю \(item["name"] as? String ?? term)."
        default: return "Ця команда Spotify не підтримується."
        }
    }
}

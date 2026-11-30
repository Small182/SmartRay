import Foundation
import Security
#if canImport(Supertonic)
import Supertonic
#endif

enum RayAzureVoice {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "SmartRay.AzureSpeech", kSecAttrAccount as String: "apiKey"]
    static func key() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func store(_ value: String) -> Bool {
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }


    static func audio(_ text: String) async throws -> Data {
        let d = UserDefaults.standard
        guard let key = key(), !key.isEmpty else { throw RayError.failure("Збережіть ключ Azure Speech.") }
        let region = (d.string(forKey: "azureSpeechRegion") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard region.range(of: #"^[a-z0-9]{2,40}$"#, options: .regularExpression) != nil,
              let url = URL(string: "https://\(region).tts.speech.microsoft.com/cognitiveservices/v1") else {
            throw RayError.failure("Вкажіть регіон Azure Speech.")
        }
        let english = RaySpeech.language == "en-US"
        let male = d.string(forKey: "azureSpeechVoice") == "male"
        let voice = english ? (male ? "en-US-GuyNeural" : "en-US-JennyNeural") : (male ? "uk-UA-OstapNeural" : "uk-UA-PolinaNeural")
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
        request.setValue("riff-24khz-16bit-mono-pcm", forHTTPHeaderField: "X-Microsoft-OutputFormat")
        request.setValue("SmartRay", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='\(RaySpeech.language)'><voice name='\(voice)'>\(escaped)</voice></speak>".utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, data.count > 44, data.starts(with: Data("RIFF".utf8)) else {
            throw RayError.failure(status == 429 ? "Ліміт Azure Speech вичерпано або сервіс зайнятий." : "Azure Speech: HTTP \(status)")
        }
        return data
    }
}

#if canImport(Supertonic)
actor RaySupertonic {
    nonisolated static let available = true
    static let shared = RaySupertonic()
    private var engine: Supertonic?
    nonisolated static var assets: ModelAssets {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? ModelAssets.defaultDirectory
        return ModelAssets(directory: base.appendingPathComponent("Supertonic/3/\(ModelAssets.revision)", isDirectory: true))
    }
    func download() async throws {
        let directory = Self.assets.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        _ = try await ModelAssets.download(to: directory)
        if let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let file as URL in files { try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path) }
        }
    }
    func audio(_ text: String) async throws -> Data {
        guard Self.assets.isComplete else { throw RayError.failure("Завантажте модель Supertonic у параметрах.") }
        if engine == nil { engine = try Supertonic(assets: Self.assets, threads: 2) }
        guard let engine else { throw RayError.failure("Supertonic недоступний.") }
        let voice = Voice(rawValue: UserDefaults.standard.string(forKey: "supertonicVoice") ?? "F1") ?? .female1
        let lang: SynthesisLanguage = RaySpeech.language == "en-US" ? .english : .ukrainian
        let spokenText = RaySpeech.language == "uk-UA" ? RayUkrainianStress.apply(text) : text
        let audio = try await engine.synthesize(spokenText, in: lang, with: voice, options: SynthesisOptions(quality: .balanced))
        try Task.checkCancellation()
        guard !audio.samples.isEmpty else { throw RayError.failure("Supertonic не повернув звук.") }
        return audio.wavData
    }
}

#else
actor RaySupertonic {
    static let shared = RaySupertonic()
    nonisolated static let available = false
    struct UnavailableAssets { let isComplete = false }
    nonisolated static var assets: UnavailableAssets { UnavailableAssets() }
    func download() async throws { throw RayError.failure("Supertonic недоступний у цій збірці.") }
    func audio(_ text: String) async throws -> Data { throw RayError.failure("Supertonic недоступний у цій збірці.") }
}
#endif

enum RaySpeech {
    static var language: String { UserDefaults.standard.string(forKey: "voiceLanguage") == "en-US" ? "en-US" : "uk-UA" }
    static var provider: String {
        let stored = UserDefaults.standard.string(forKey: "ttsProvider") ?? "supertonic"
        if stored == "supertonic" && !RaySupertonic.available { return "system" }
        return ["system","azure","supertonic"].contains(stored) ? stored : "supertonic"
    }
    static func audio(text: String) async throws -> Data? {
        let clean = RaySpokenNumbers.normalize(text, language: language).replacingOccurrences(of: #"\[([^\]]+)\]\(https?://[^)]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[*_#~]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        switch provider {
        case "azure":
            do { return try await RayAzureVoice.audio(clean) }
            catch {
                try Task.checkCancellation()
                if RaySupertonic.assets.isComplete { return try await RaySupertonic.shared.audio(clean) }
                throw error
            }
        case "supertonic":
            return try await RaySupertonic.shared.audio(clean)
        default:
            return nil
        }
    }
}

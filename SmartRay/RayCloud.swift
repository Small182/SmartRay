import Foundation
import Security

@MainActor enum RayCloud {
    static let chatModel = "gemini-2.5-flash-lite"
    static let visionModel = chatModel
        private static func query(_ account: String) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"SmartRay.CloudAI",kSecAttrAccount as String:account]
    }
    static func key(_ account: String) -> String? {
        var q = query(account); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data:data,encoding:.utf8)
    }
    static func save(_ name: String, _ value: String) -> Bool {
        let value = value.trimmingCharacters(in:.whitespacesAndNewlines)
        let q = query(name)
        if value.isEmpty { let s = SecItemDelete(q as CFDictionary); return s == errSecSuccess || s == errSecItemNotFound }
        let data = Data(value.utf8)
        let status = SecItemUpdate(q as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var entry = q; entry[kSecValueData as String] = data; entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(entry as CFDictionary,nil) == errSecSuccess
    }
    static var ready: Bool { !(key("gemini") ?? "").isEmpty }

    // Count attempts, not responses. A failed or cancelled HTTP call may consume quota.
    // This is a conservative, device-local rolling window, not an account balance.
    static let budgetOptions = [20, 35, 45, 50, 100, 500, 1000]
    static var dailyBudget: Int {
        let value = UserDefaults.standard.integer(forKey:"rayRequestBudget")
        return budgetOptions.contains(value) ? value : 45
    }
    private static let attemptsKey = "rayGeminiAttempts24h"
    private static let cooldownKey = "rayGeminiCooldownUntil"
    private static func attempts(at now: Double = Date().timeIntervalSince1970) -> [Double] {
        let saved = UserDefaults.standard.array(forKey:attemptsKey) as? [Double] ?? []
        return saved.filter { $0 > now - 86400 }.sorted()
    }
    static var used24h: Int { attempts().count }
    static var cooldownSeconds: Int {
        Int(max(0,ceil(UserDefaults.standard.double(forKey:cooldownKey) - Date().timeIntervalSince1970)))
    }
    private static func checkBudget() throws {
        let now = Date().timeIntervalSince1970
        let recent = attempts(at:now)
        guard cooldownSeconds == 0 else { throw RayError.failure("Gemini тимчасово обмежив запити. Спробуй через \(cooldownSeconds) с.") }
        guard recent.count < dailyBudget else { throw RayError.failure("Вичерпано локальний бюджет \(dailyBudget) запитів за 24 години. Зачекай або зміни бюджет у параметрах.") }
        guard recent.filter({ $0 > now - 60 }).count < 20 else { throw RayError.failure("Досягнуто локального ліміту 20 запитів за хвилину. Зачекай трохи.") }
    }
    private static func recordAttempt() throws {
        try Task.checkCancellation()
        try checkBudget()
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(attempts(at:now) + [now],forKey:attemptsKey)
    }
    private static func setCooldown(_ response: HTTPURLResponse?) {
        let now = Date().timeIntervalSince1970
        let header = response?.value(forHTTPHeaderField:"Retry-After") ?? ""
        let seconds = min(86400,max(60,Double(header) ?? 60))
        UserDefaults.standard.set(max(now + seconds,UserDefaults.standard.double(forKey:cooldownKey)),forKey:cooldownKey)
    }
    static func selected(vision: Bool) -> String { chatModel }
    static func title(_ id: String) -> String { "Gemini 2.5 Flash-Lite" }
    static func complete(messages:[[String:Any]], routing:Bool = false, vision:Bool = false, allowReserve:Bool = false, search:Bool = false, maxOutputTokens:Int = 256, onFirst:(@Sendable(String)->Void)? = nil, onProvider:((String)->Void)? = nil) async throws -> String {
        guard let token = key("gemini"), !token.isEmpty else { throw RayError.failure("Додай API-ключ Gemini у Параметри → Асистент.") }
        onProvider?(title(chatModel))
        var contents = [[String:Any]]()
        var system = ""
        for message in messages {
            let role = message["role"] as? String ?? "user"
            if role == "system" { system = message["content"] as? String ?? ""; continue }
            var parts = [[String:Any]]()
            if let value = message["content"] as? String { parts.append(["text":value]) }
            if let items = message["content"] as? [[String:Any]] {
                for item in items {
                    if let value = item["text"] as? String { parts.append(["text":value]) }
                    if let image = item["image_url"] as? [String:Any], let url = image["url"] as? String, let data = url.split(separator:",",maxSplits:1).last {
                        parts.append(["inline_data":["mime_type":"image/jpeg","data":String(data)]])
                    }
                }
            }
            if !parts.isEmpty { contents.append(["role":role == "assistant" ? "model" : "user","parts":parts]) }
        }
        var payload:[String:Any] = ["contents":contents,"generationConfig":["temperature":routing ? 0.1 : 0.4,"maxOutputTokens":routing ? 32 : maxOutputTokens,"thinkingConfig":["thinkingBudget":0]]]
        if !system.isEmpty { payload["systemInstruction"] = ["parts":[["text":system]]] }
        if search && !routing { payload["tools"] = [["google_search":[String:Any]()]] }
        var req = URLRequest(url:URL(string:"https://generativelanguage.googleapis.com/v1beta/models/\(chatModel):generateContent")!)
        req.httpMethod = "POST"; req.timeoutInterval = 60
        req.setValue(token,forHTTPHeaderField:"x-goog-api-key")
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject:payload)
        try recordAttempt()
        let (data,response) = try await URLSession.shared.data(for:req)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 429 { setCooldown(http) }
        guard status == 200 else { throw RayError.failure("Gemini: HTTP \(status). " + (status == 429 ? "Ліміт запитів вичерпано." : "Перевір API-ключ та доступ до моделі.")) }
        let obj = try JSONSerialization.jsonObject(with:data) as? [String:Any]
        if let usage = obj?["usageMetadata"] as? [String:Any], let total = usage["totalTokenCount"] as? Int {
            UserDefaults.standard.set(total,forKey:"rayGeminiLastTokens")
        }
        let candidate = (obj?["candidates"] as? [[String:Any]])?.first
        let content = candidate?["content"] as? [String:Any]
        let parts = content?["parts"] as? [[String:Any]] ?? []
        let answer = RayReply.finalText(parts.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined())
        guard !answer.isEmpty else { throw RayError.failure("Gemini: порожня відповідь.") }
        let grounding = candidate?["groundingMetadata"] as? [String:Any]
        let chunks = grounding?["groundingChunks"] as? [[String:Any]] ?? []
        let links = chunks.compactMap { chunk -> String? in
            guard let web = chunk["web"] as? [String:Any], let uri = web["uri"] as? String else { return nil }
            return (web["title"] as? String ?? "Джерело") + "\n" + uri
        }
        return answer + (links.isEmpty ? "" : "\n\nДжерела:\n" + links.prefix(5).joined(separator:"\n"))
    }
}

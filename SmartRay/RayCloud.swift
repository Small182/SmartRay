import Foundation
import Security

@MainActor enum RayCloud {
    static let chatModel = "baidu/ernie-5.5-flash-preview:free"
    static let visionModel = "particle-ai/particle-1:free"
    static let reserve = "openrouter/free"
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
    static var ready: Bool { !(key("openrouter") ?? "").isEmpty }
    static var fallbackEnabled: Bool { UserDefaults.standard.bool(forKey:"rayRouterFallback") }

    // Count attempts, not responses. A failed or cancelled HTTP call may consume quota.
    // This is a conservative, device-local rolling window, not an account balance.
    static let budgetOptions = [20, 35, 45, 50, 100, 500, 1000]
    static var dailyBudget: Int {
        let value = UserDefaults.standard.integer(forKey:"rayRequestBudget")
        return budgetOptions.contains(value) ? value : 45
    }
    private static let attemptsKey = "rayRouterAttempts24h"
    private static let cooldownKey = "rayRouterCooldownUntil"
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
        guard cooldownSeconds == 0 else { throw RayError.failure("OpenRouter тимчасово обмежив запити. Спробуй через \(cooldownSeconds) с.") }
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
    static let chatChoices = [chatModel, visionModel, reserve]
    static let visionChoices = [visionModel, reserve]
    static func selected(vision: Bool) -> String {
        let choices = vision ? visionChoices : chatChoices
        let saved = UserDefaults.standard.string(forKey:vision ? "rayRouterVisionModel" : "rayRouterChatModel")
        return saved.flatMap { choices.contains($0) ? $0 : nil } ?? choices[0]
    }
    static func title(_ id: String) -> String {
        switch id {
        case chatModel: return "ERNIE 5.5 Flash"
        case visionModel: return "Particle-1"
        default: return "OpenRouter Free"
        }
    }
    private struct Failure: LocalizedError {
        let provider: String
        let status: Int
        let code: String
        let partial: Bool
        var retryable: Bool { !partial && [404,500,502,503,504].contains(status) }
        var errorDescription: String? {
            let reason: String
            switch status {
            case 401: reason = "Перевір API-токен."
            case 402,403: reason = "Немає доступу або вичерпано квоту. Перевір API-ключ."
            case 429: reason = "Ліміт або перевантаження сервісу. Автоматичний повтор вимкнено, щоб не витрачати квоту."
            default: reason = "Запит не виконано."
            }
            return "\(provider): \(reason) (HTTP \(status)\(code.isEmpty ? "" : ", код " + code))."
        }
    }
    static func complete(messages:[[String:Any]], routing:Bool = false, vision:Bool = false, allowReserve:Bool = true, onFirst:(@Sendable(String)->Void)? = nil, onProvider:((String)->Void)? = nil) async throws -> String {
        guard let token = key("openrouter"), !token.isEmpty else { throw RayError.failure("Додай API-ключ OpenRouter у Параметри → Асистент.") }
        let id = selected(vision:vision)
        let url = URL(string:"https://openrouter.ai/api/v1/chat/completions")!
        onProvider?("OpenRouter · " + title(id))
        do {
            return try await request(url:url,token:token,model:id,provider:"OpenRouter · " + title(id),messages:messages,routing:routing,vision:vision,onFirst:onFirst)
        } catch let error as Failure where allowReserve && fallbackEnabled && id != reserve && error.retryable {
            try Task.checkCancellation()
            onProvider?("OpenRouter · Free")
            return try await request(url:url,token:token,model:reserve,provider:"OpenRouter · Free",messages:messages,routing:routing,vision:vision,onFirst:onFirst)
        }
    }
    private static func request(url:URL,token:String,model:String,provider:String,messages:[[String:Any]],routing:Bool,vision:Bool,onFirst:(@Sendable(String)->Void)?) async throws -> String {
        guard model == Self.reserve || model.hasSuffix(":free") else { throw RayError.failure("Платні моделі заблоковані.") }
        var req = URLRequest(url:url); req.httpMethod = "POST"; req.timeoutInterval = 20
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.setValue("text/event-stream",forHTTPHeaderField:"Accept")
        var payload:[String:Any] = ["model":model,"messages":messages,"stream":true,"temperature":routing ? 0.1 : 0.4,"max_tokens":routing ? 32 : (vision ? 384 : 512)]
        payload["reasoning"] = ["enabled":false]
        payload["provider"] = ["allow_fallbacks":true,"max_price":["prompt":0,"completion":0,"image":0,"request":0]]
        req.setValue("SmartRay",forHTTPHeaderField:"X-OpenRouter-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject:payload)
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest = 20; config.timeoutIntervalForResource = 45
        let session = URLSession(configuration:config); defer { session.invalidateAndCancel() }
        try recordAttempt()
        let (bytes,response) = try await session.bytes(for:req)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 429 { setCooldown(http) }
        func errorCode(_ obj:[String:Any]?) -> String {
            let error = obj?["error"] as? [String:Any] ?? (obj?["errors"] as? [[String:Any]])?.first
            return error?["code"].map { String(describing:$0) } ?? ""
        }
        guard status == 200 else {
            var data = Data(); for try await byte in bytes { data.append(byte); if data.count >= 8192 { break } }
            throw Failure(provider:provider,status:status,code:errorCode((try? JSONSerialization.jsonObject(with:data)) as? [String:Any]),partial:false)
        }
        var output = "", emitted = false, finished = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let data = String(line.dropFirst(5)).trimmingCharacters(in:.whitespaces)
            if data == "[DONE]" { finished = true; break }
            guard let obj = (try? JSONSerialization.jsonObject(with:Data(data.utf8))) as? [String:Any] else { continue }
            if obj["error"] != nil || obj["success"] as? Bool == false {
                let code = errorCode(obj)
                let errorStatus = Int(code) ?? 500
                if errorStatus == 429 { setCooldown(http) }
                throw Failure(provider:provider,status:errorStatus,code:code,partial:!output.isEmpty)
            }
            if let choice = (obj["choices"] as? [[String:Any]])?.first {
                if let delta = choice["delta"] as? [String:Any], let chunk = delta["content"] as? String { output += chunk }
                if let reason = choice["finish_reason"] as? String, reason == "stop" || reason == "length" { finished = true }
            } else if let chunk = obj["response"] as? String { output += chunk }
            if !emitted, let onFirst {
                let clean = output.trimmingCharacters(in:.whitespacesAndNewlines)
                if !clean.contains("<"), !clean.hasPrefix("#"), !clean.contains("https://"),
                   let end = clean.indices.first(where:{ i in
                       guard ".!?".contains(clean[i]), clean.distance(from:clean.startIndex,to:i) >= 16 else { return false }
                       let next = clean.index(after:i); return next < clean.endIndex && clean[next].isWhitespace
                   }) {
                    let first = String(clean[...end])
                    if RayReply.spoken(first) == first { emitted = true; onFirst(first) }
                }
            }
        }
        try Task.checkCancellation()
        let answer = RayReply.finalText(output)
        guard finished, !answer.isEmpty else { throw RayError.failure("\(provider): відповідь порожня або перервана. Повтори запит.") }
        return answer
    }
}

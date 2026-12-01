import Foundation
import Security

// Fixed allowlist: no paid-model fallback, no built-in web search tools.
enum RayZAI {
    static let textModel = "glm-4.7-flash"
    static let visionModel = "glm-4.6v-flash"
    static let fallbackModel = "glm-4.5-flash"
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "SmartRay.ZAI", kSecAttrAccount as String: "apiKey"]
    static func key() -> String? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func store(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var q = query; q[kSecValueData as String] = data; q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    private struct APIError: LocalizedError {
        let status: Int
        let code: String
        let model: String
        let partial: Bool
        var retryable: Bool {
            !partial && (["1113", "1211", "1221", "1222", "1302", "1305", "1311"].contains(code)
                || (code.isEmpty && [429, 500, 502, 503, 504].contains(status)))
        }
        var errorDescription: String? {
            let reason: String
            switch code {
            case "1113": reason = "Сервіс вимагає баланс або пакет. Безкоштовний доступ не підтверджено для цього акаунта."
            case "1302": reason = "Ліміт частоти або одночасних запитів."
            case "1305": reason = "Сервер тимчасово перевантажений."
            case "1308", "1310", "1316", "1317", "1318", "1319", "1320", "1321": reason = "Вичерпано квоту акаунта."
            case "1311", "1211", "1221", "1222", "1220": reason = "Модель недоступна для цього ключа."
            case "1315": reason = "Потрібен ключ Standard API, а не Coding Plan."
            case "1000", "1001", "1003", "1005": reason = "Перевір API-ключ і авторизацію."
            case "1210", "1212", "1213", "1214", "1215": reason = "API відхилив параметри запиту."
            case "1313": reason = "Акаунт обмежено політикою використання Z.ai."
            case "1301": reason = "Запит відхилено фільтром сервісу."
            default:
                switch status {
                case 401: reason = "Перевір API-ключ."
                case 402, 403: reason = "Немає доступу до моделі."
                case 429: reason = "Сервіс обмежив запит; точний код не отримано."
                default: reason = "Помилка сервісу."
                }
            }
            return "Z.ai · \(model): \(reason) (HTTP \(status)\(code.isEmpty ? "" : ", код " + code))."
        }
    }
    static func complete(messages: [[String: Any]], vision: Bool = false, routing: Bool = false, onFirst: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let primary = vision ? visionModel : textModel
        do {
            return try await request(messages: messages, model: primary, routing: routing, onFirst: onFirst)
        } catch let first as APIError where !vision && first.retryable {
            try Task.checkCancellation()
            do {
                return try await request(messages: messages, model: fallbackModel, routing: routing, onFirst: onFirst)
            } catch let second as APIError {
                throw RayError.failure((first.errorDescription ?? "") + "\n" + (second.errorDescription ?? ""))
            }
        }
    }
    private static func request(messages: [[String: Any]], model: String, routing: Bool = false, onFirst: (@Sendable (String) -> Void)? = nil) async throws -> String {
        guard let key = key(), !key.isEmpty else { throw RayError.failure("Додай API-ключ Z.ai у Налаштування → Асистент.") }
        var req = URLRequest(url: URL(string: "https://api.z.ai/api/paas/v4/chat/completions")!)
        req.httpMethod = "POST"; req.timeoutInterval = 25
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        var payload: [String: Any] = ["model": model, "messages": messages, "stream": true, "temperature": routing ? 0.1 : 0.55, "max_tokens": routing ? 16 : 768]
        if model != fallbackModel { payload["thinking"] = ["type": "disabled"] }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25; config.timeoutIntervalForResource = 70
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = Data()
            for try await byte in bytes { body.append(byte); if body.count >= 4096 { break } }
            let root = (try? JSONSerialization.jsonObject(with: body)) as? [String:Any]
            let error = root?["error"] as? [String:Any]
            let code = error?["code"].map { String(describing: $0) } ?? ""
            throw APIError(status: status, code: code, model: model, partial: false)
        }
        var output = "", emitted = false
        var finished = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let data = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if data == "[DONE]" { finished = true; break }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { continue }
            if let error = obj["error"] as? [String: Any] {
                let code = error["code"].map { String(describing: $0) } ?? ""
                throw APIError(status: ["1113","1302","1305","1308","1310","1311","1313","1315"].contains(code) ? 429 : 400, code: code, model: model, partial: !output.isEmpty || emitted)
            }
            guard let choice = (obj["choices"] as? [[String: Any]])?.first else { continue }
            if let delta = choice["delta"] as? [String: Any], let chunk = delta["content"] as? String {
                output += chunk
                // Do not emit reasoning_content. Only speak a complete visible sentence.
                if !emitted, let onFirst {
                    let clean = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.contains("<"), !clean.hasPrefix("#"), !clean.contains("https://"),
                       let end = clean.indices.first(where: { i in
                           guard ".!?".contains(clean[i]), clean.distance(from: clean.startIndex, to: i) >= 16 else { return false }
                           let next = clean.index(after: i)
                           return next < clean.endIndex && clean[next].isWhitespace
                       }) {
                        let first = String(clean[...end])
                        if RayReply.spoken(first) == first { emitted = true; onFirst(first) }
                    }
                }
            }
            if let reason = choice["finish_reason"] as? String, reason != "null" {
                if reason == "stop" || reason == "length" { finished = true }
                else { throw RayError.failure("Z.ai не завершив відповідь (\(reason)).") }
            }
        }
        try Task.checkCancellation()
        let answer = RayReply.finalText(output)
        guard finished, !answer.isEmpty else { throw RayError.failure("Z.ai не повернув повну відповідь. Перевір інтернет і повтори.") }
        return answer
    }
}

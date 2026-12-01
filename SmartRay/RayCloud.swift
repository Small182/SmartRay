import Foundation
import Security

@MainActor enum RayCloud {
    static let model = "@cf/google/gemma-4-26b-a4b-it"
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
    static var account: String { UserDefaults.standard.string(forKey:"rayCloudflareAccount") ?? "" }
    static func validAccount(_ id: String) -> Bool { id.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) } }
    static var cloudReady: Bool { validAccount(account) && !(key("cloudflare") ?? "").isEmpty }
    static var reserveReady: Bool { UserDefaults.standard.bool(forKey:"rayOpenRouterEnabled") && !(key("openrouter") ?? "").isEmpty }
    static var ready: Bool { cloudReady || reserveReady }

    private struct Failure: LocalizedError {
        let provider: String
        let status: Int
        let code: String
        let partial: Bool
        var retryable: Bool { !partial && ([401,402,403,404,408,429,500,502,503,504].contains(status) || ["3036","3040","4005","5007"].contains(code)) }
        var errorDescription: String? {
            let reason: String
            switch status {
            case 401: reason = "Перевір API-токен."
            case 402,403: reason = "Немає доступу або вичерпано квоту. Перевір тариф Free і дозволи токена."
            case 429: reason = "Ліміт або перевантаження сервісу."
            default: reason = "Запит не виконано."
            }
            return "\(provider): \(reason) (HTTP \(status)\(code.isEmpty ? "" : ", код " + code))."
        }
    }
    static func complete(messages:[[String:Any]], routing:Bool = false, onFirst:(@Sendable(String)->Void)? = nil, onProvider:((String)->Void)? = nil) async throws -> String {
        if cloudReady, let token = key("cloudflare"), let url = URL(string:"https://api.cloudflare.com/client/v4/accounts/\(account)/ai/v1/chat/completions") {
            do {
                onProvider?("Cloudflare · Gemma 4 26B")
                return try await request(url:url,token:token,model:model,provider:"Cloudflare",messages:messages,routing:routing,onFirst:onFirst)
            } catch let error as Failure where reserveReady && error.retryable {
                try Task.checkCancellation()
            }
        }
        guard reserveReady, let token = key("openrouter") else { throw RayError.failure("Налаштуй Cloudflare у Параметри → Асистент.") }
        onProvider?("OpenRouter · Free")
        return try await request(url:URL(string:"https://openrouter.ai/api/v1/chat/completions")!,token:token,model:reserve,provider:"OpenRouter",messages:messages,routing:routing,onFirst:onFirst)
    }
    private static func request(url:URL,token:String,model:String,provider:String,messages:[[String:Any]],routing:Bool,onFirst:(@Sendable(String)->Void)?) async throws -> String {
        var req = URLRequest(url:url); req.httpMethod = "POST"; req.timeoutInterval = 30
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.setValue("text/event-stream",forHTTPHeaderField:"Accept")
        var payload:[String:Any] = ["model":model,"messages":messages,"stream":true,"temperature":routing ? 0.1 : 0.55,"max_tokens":routing ? 32 : 640]
        if provider == "Cloudflare" { payload["chat_template_kwargs"] = ["enable_thinking":false] }
        else { payload["provider"] = ["allow_fallbacks":true,"max_price":["prompt":0,"completion":0]] }
        req.httpBody = try JSONSerialization.data(withJSONObject:payload)
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 80
        let session = URLSession(configuration:config); defer { session.invalidateAndCancel() }
        let (bytes,response) = try await session.bytes(for:req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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
                throw Failure(provider:provider,status:429,code:errorCode(obj),partial:!output.isEmpty)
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

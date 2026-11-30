import Foundation
import UIKit
import Security

enum RayGemini {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "SmartRay.Gemini", kSecAttrAccount as String: "apiKey"]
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
    static func ask(model: String, prompt: String, image: UIImage?) async throws -> String {
        guard let key = key(), !key.isEmpty else { throw failure("Введіть та збережіть Gemini API-ключ у параметрах.") }
        guard !model.isEmpty, model.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_" }),
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else { throw failure("Некоректна назва моделі.") }
        var parts: [[String: Any]] = [["text": prompt]]
        if let image, let jpeg = image.jpegData(compressionQuality: 0.75) {
            parts.append(["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["system_instruction": ["parts": [["text": "Ти Рей, помічниця користувача. Відповідай українською, стисло й точно."]]], "contents": [["parts": parts]]])
        let (data, response) = try await URLSession.shared.data(for: request)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw failure((object?["error"] as? [String: Any])?["message"] as? String ?? "Помилка Gemini")
        }
        let candidates = object?["candidates"] as? [[String: Any]]
        let content = candidates?.first?["content"] as? [String: Any]
        let result = (content?["parts"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
        guard !result.isEmpty else { throw failure("Gemini не повернув відповіді.") }
        return result
    }
    static func failure(_ text: String) -> NSError { NSError(domain: "SmartRay", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
}

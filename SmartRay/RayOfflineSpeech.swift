import Foundation
import SherpaOnnx

// All inference and model access run on one dedicated serial queue.
final class RayOfflineSpeech: @unchecked Sendable {
    static let shared = RayOfflineSpeech()
    private let queue = DispatchQueue(label: "SmartRay.Piper", qos: .userInitiated)
    private var engine: SherpaOnnxOfflineTtsWrapper?

    func audio(text: String, speaker: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try self.generate(text, speaker: speaker)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func generate(_ text: String, speaker: Int) throws -> Data {
        let root = Bundle.main.bundleURL.appendingPathComponent("PiperUK", isDirectory: true)
        let model = root.appendingPathComponent("uk_UA-ukrainian_tts-medium.onnx").path
        let tokens = root.appendingPathComponent("tokens.txt").path
        let espeak = root.appendingPathComponent("espeak-ng-data").path
        guard FileManager.default.fileExists(atPath: model),
              FileManager.default.fileExists(atPath: tokens) else {
            throw RayGemini.failure("Українська модель Piper відсутня.")
        }
        if engine == nil {
            let vits = sherpaOnnxOfflineTtsVitsModelConfig(model: model, tokens: tokens, dataDir: espeak)
            let modelConfig = sherpaOnnxOfflineTtsModelConfig(vits: vits, numThreads: 2)
            var config = sherpaOnnxOfflineTtsConfig(model: modelConfig, maxNumSentences: 1, silenceScale: 0.85)
            let candidate = SherpaOnnxOfflineTtsWrapper(config: &config)
            guard candidate.tts != nil else { throw RayGemini.failure("Не вдалося запустити Piper.") }
            engine = candidate
        }
        guard let engine else { throw RayGemini.failure("Piper недоступний.") }
        let normalized = normalize(text)
        guard !normalized.isEmpty else { throw RayGemini.failure("Немає тексту для озвучення.") }
        let config = SherpaOnnxGenerationConfigSwift(silenceScale: 0.85, speed: 0.88, sid: max(0, min(speaker, 2)))
        let audio = engine.generateWithConfig(text: normalized, config: config, callback: nil, arg: nil)
        guard audio.audio != nil, audio.n > 0 else { throw RayGemini.failure("Piper не повернув аудіо.") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        guard audio.save(filename: url.path) == 1 else { throw RayGemini.failure("Не вдалося записати звук Piper.") }
        return try Data(contentsOf: url)
    }

    private func normalize(_ input: String) -> String {
        var text = input.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: #"\[([^\]]+)\]\(https?://[^)]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\s*(?:[-*•]+|\d+[.)])\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[*_#`~]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "ʼ", with: "'")
            .replacingOccurrences(of: "—", with: ", ").replacingOccurrences(of: "–", with: ", ")
            .replacingOccurrences(of: "%", with: " відсотків")
            .replacingOccurrences(of: #"\n+"#, with: ". ", options: .regularExpression)
            .lowercased()
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.numberStyle = .spellOut
        if let regex = try? NSRegularExpression(pattern: "[0-9]+") {
            let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: text), let value = Int64(text[range]),
                      let words = formatter.string(from: NSNumber(value: value)) else { continue }
                text.replaceSubrange(range, with: words)
            }
        }
        text = text.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[.!?]\s*\."#, with: ".", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum RaySpeech {
    static var provider: String { UserDefaults.standard.string(forKey: "ttsProvider") ?? "piper" }
    static func audio(text: String, geminiVoice: String) async throws -> Data? {
        switch provider {
        case "piper":
            return try await RayOfflineSpeech.shared.audio(text: text, speaker: UserDefaults.standard.integer(forKey: "piperSpeaker"))
        case "gemini":
            return try await RayGemini.speech(text: text, voice: geminiVoice)
        default:
            return nil
        }
    }
}

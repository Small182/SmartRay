import AVFoundation
import Speech
import NaturalLanguage
import SwiftUI
import AudioToolbox

struct RayChatMessage: Identifiable, Equatable, Codable {
    var id = UUID()
    let user: Bool
    var text: String
}

@MainActor final class RayLive: ObservableObject {
    static let voices = ["Zephyr","Puck","Charon","Kore","Fenrir","Leda","Orus","Aoede","Callirrhoe","Autonoe","Enceladus","Iapetus","Umbriel","Algieba","Despina","Erinome","Algenib","Rasalgethi","Laomedeia","Achernar","Alnilam","Schedar","Gacrux","Pulcherrima","Achird","Zubenelgenubi","Vindemiatrix","Sadachbia","Sadaltager","Sulafat"]
    @Published var active = false
    @Published private(set) var starting = false
    var isReady: Bool { active && ready && !previewOnly }
    var canSendText: Bool { (isReady && (!usingGroq || !groqBusy)) || (armed && !active && !starting && engine != nil) }
    @Published var armed = false
    @Published var status = "Вимкнено"
    @Published var transcript = ""
    private static var chatURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SmartRayChat.json")
    }
    private static func loadChat() -> [RayChatMessage] {
        guard let data = try? Data(contentsOf: chatURL) else { return [] }
        return (try? JSONDecoder().decode([RayChatMessage].self, from: data)) ?? []
    }
    @Published private(set) var messages: [RayChatMessage] = RayLive.loadChat() {
        didSet { scheduleChatSave() }
    }
    private var saveTask: Task<Void, Never>?
    private func scheduleChatSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.persistChat()
        }
    }
    func persistChat() {
        saveTask?.cancel(); saveTask = nil
        do {
            let url = Self.chatURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(messages).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { NSLog("SmartRay chat save: %@", error.localizedDescription) }
    }
    func deleteMessage(_ id: UUID) {
        messages.removeAll { $0.id == id }
        if inputID == id { inputID = nil }
        if outputID == id { outputID = nil }
        persistChat()
    }
    @Published private(set) var ready = false
    @Published private(set) var heardWake = false
    private var inputID: UUID?
    private var outputID: UUID?
    private var inputText = ""
    private var mutedUntil = Date.distantPast
    private func appendChunk(_ text: String, user: Bool) {
        guard !text.isEmpty, !previewOnly else { return }
        let id = user ? inputID : outputID
        if let id, let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index].text += text
        } else {
            let message = RayChatMessage(user: user, text: text)
            messages.append(message)
            if user { inputID = message.id } else { outputID = message.id }
        }
    }
    func clearChat() {
        messages.removeAll(); inputID = nil; outputID = nil; inputText = ""
        transcript = ""
        persistChat()
    }
    private func cue(ready: Bool) {
        let rate = 24000.0
        let duration = ready ? 0.24 : 0.13
        let count = Int(rate * duration)
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / rate
            let f = ready ? (t < duration/2 ? 660.0 : 880.0) : 440.0
            let envelope = min(1, min(t / 0.018, (duration - t) / 0.035))
            samples[i] = Int16(sin(2 * .pi * f * t) * max(0, envelope) * 7000)
        }
        mutedUntil = Date().addingTimeInterval(duration + 0.08)
        play(samples.withUnsafeBytes { Data($0) })
    }
    var isConversation: Bool { active && !previewOnly }
    var onPhotoCommand: (() -> Void)?
    var onVideoCommand: (() -> Void)?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var framesTask: Task<Void, Never>?
    private var liveToolTask: Task<Void, Never>?
    private var liveToolID = UUID()
    private var recognition: SFSpeechRecognitionTask?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var lastActivity = Date()
    private var lastVideo = Date.distantPast
    private var liveModel = "gemini-3.8-live"
    private var voice = "Kore"
    private var useWake = false
    private var pendingWakeText: String?
    private var wakeLanguage = "uk-UA"
    private var previewOnly = false
    @Published private(set) var speaking = false
    @Published private(set) var speechPaused = false
    private var liveSpeechBuffers = 0
    private var liveSpeechEpoch = UUID()
    private var discardLiveAudio = false

    func toggleSpeechPause() {
        guard speaking else { return }
        speechPaused.toggle()
        if speechPaused {
            groqWAVPlayer?.pause()
            if groqSpeaker.isSpeaking { groqSpeaker.pauseSpeaking(at: .immediate) }
            player?.pause()
        } else {
            if let audio = groqWAVPlayer { audio.play() }
            if groqSpeaker.isPaused { groqSpeaker.continueSpeaking() }
            player?.play()
        }
    }
    func stopSpeech() {
        guard speaking else { return }
        if usingGroq {
            groqTask?.cancel()
            groqWAVPlayer?.stop()
            groqSpeaker.stopSpeaking(at: .immediate)
        } else {
            discardLiveAudio = true
        }
        resetSpeechPlayback()
        status = "Рей слухає"
    }
    private func resetSpeechPlayback() {
        liveSpeechEpoch = UUID()
        liveSpeechBuffers = 0
        speaking = false
        speechPaused = false
        player?.stop()
        player?.play()
    }
    private func waitWhileSpeechPaused() async throws {
        while speechPaused {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
    }
    private var pendingAudio = 0
    private var frameProvider: (() async throws -> UIImage?)?
    private var generation = UUID()
    private var usingGroq = false
    private var allowGroqFallback = false
    private var groqTask: Task<Void, Never>?
    private let groqSpeaker = AVSpeechSynthesizer()
    private var groqPlaybackID: UUID?
    private var groqPCM = Data()
    private var groqPreRoll = Data()
    private var groqSilentBytes = 0
    private var groqVoicedBytes = 0
    @Published private var groqBusy = false
    @Published private(set) var serviceName = ""

    func startConversation(model: String, voice: String, frame: @escaping () async throws -> UIImage?) async {
        guard !starting else { return }
        if active && !previewOnly { return }
        if armed && engine != nil { await activateWake(heard: false); return }
        if engine != nil { shutdown() }
        await enable(wake: false, model: model, voice: voice, frame: frame)
    }

    func sendText(_ prompt: String) async {
        if armed && !active && engine != nil {
            pendingWakeText = prompt
            await activateWake(heard: false)
            return
        }
        guard isReady else { return }
        if usingGroq { startGroqTurn(prompt: prompt); return }
        guard let socket else { return }
        inputID = nil; outputID = nil; inputText = ""
        messages.append(RayChatMessage(user: true, text: prompt))
        lastActivity = Date()
        do { try await send(["realtimeInput": ["text": prompt]], socket) }
        catch { status = error.localizedDescription }
    }

    func enable(wake: Bool, model: String, voice: String, frame: @escaping () async throws -> UIImage?, preview: Bool = false) async {
        guard engine == nil, !starting, !Task.isCancelled else { return }
        starting = true
        let startID = UUID(); generation = startID
        defer { if generation == startID || engine != nil { starting = false } }
        status = "Підключення…"
        heardWake = false
        let provider = UserDefaults.standard.string(forKey: "liveProvider") ?? "auto"
        let hasGemini = RayGemini.key()?.isEmpty == false
        let hasGroq = RayGroq.key()?.isEmpty == false
        usingGroq = provider == "groq" || (provider == "auto" && !hasGemini && hasGroq)
        allowGroqFallback = provider == "auto" && hasGroq && !preview
        guard usingGroq ? hasGroq : hasGemini else {
            status = usingGroq ? "Збережіть Groq API-ключ." : "Збережіть Gemini або Groq API-ключ."; return
        }
        liveModel = model; self.voice = voice; useWake = wake; frameProvider = frame; previewOnly = preview
        if !preview {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard generation == startID, !Task.isCancelled else { return }
            guard granted else { status = "Немає дозволу на мікрофон."; return }
        }
        if wake {
            let permission = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard generation == startID, !Task.isCancelled else { return }
            guard permission == .authorized else { status = "Немає дозволу на розпізнавання мовлення."; return }
            let candidates = ["uk-UA", "en-US"].compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }
            guard let r = candidates.first(where: { $0.supportsOnDeviceRecognition && $0.isAvailable }) else {
                status = "Локальне розпізнавання недоступне. Вимкніть активацію фразою та запустіть вручну."; return
            }
            recognizer = r
            wakeLanguage = r.locale.identifier
        }
        do {
            let session = AVAudioSession.sharedInstance()
            if preview {
                try session.setCategory(.playback, options: [.mixWithOthers])
            } else {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .mixWithOthers])
            }
            try session.setActive(true)
            if !preview {
                guard let port = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) else { throw RayGemini.failure("Bluetooth-мікрофон окулярів недоступний.") }
                try session.setPreferredInput(port)
                for _ in 0..<20 {
                    if session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) { break }
                    try await Task.sleep(for: .milliseconds(100))
                    guard generation == startID else { return }
                }
                guard session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else { throw RayGemini.failure("Не вдалося вибрати Bluetooth-мікрофон.") }
            }
            let audio = AVAudioEngine()
            let output = AVAudioPlayerNode()
            audio.attach(output)
            let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
            audio.connect(output, to: audio.mainMixerNode, format: format)
            if !preview {
                let node = audio.inputNode
                let input = node.outputFormat(forBus: 0)
                guard input.sampleRate > 0, input.channelCount > 0 else { throw RayGemini.failure("Мікрофон не готовий.") }
                let id = startID
                node.installTap(onBus: 0, bufferSize: 1024, format: input) { [weak self] buffer, _ in
                    guard let samples = buffer.floatChannelData?[0] else { return }
                    let count = Int(buffer.frameLength)
                    let target = Int(Double(count) * 16000 / input.sampleRate)
                    guard count > 0, target > 0 else { return }
                    var pcm = [Int16](repeating: 0, count: target)
                    var power: Float = 0
                    for i in 0..<target {
                        let v = samples[min(count-1, Int(Double(i) * input.sampleRate / 16000))]
                        power += v*v
                        pcm[i] = Int16(max(-32768, min(32767, v * 32767)))
                    }
                    let data = pcm.withUnsafeBytes { Data($0) }
                    // Copy the PCM before leaving the audio callback; never retain its reusable buffer.
                    let copy = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: buffer.frameLength)
                    copy?.frameLength = buffer.frameLength
                    if let copy, let dst = copy.floatChannelData, let src = buffer.floatChannelData {
                        for ch in 0..<Int(input.channelCount) { dst[ch].update(from: src[ch], count: count) }
                    }
                    let voiced = power / Float(target) > 0.0005
                    Task { @MainActor in
                        guard let self, self.generation == id else { return }
                        self.accept(data, local: copy, voiced: voiced)
                    }
                }
            }
            guard generation == startID, !Task.isCancelled else { return }
            engine = audio; player = output
            try audio.start()
            output.play()
            if wake { armed = true; startRecognition() } else { await open() }
        } catch { shutdown(); status = error.localizedDescription }
    }

    private var recognitionGeneration = 0

    private func activateWake(heard: Bool) async {
        guard armed, !active, engine != nil else { return }
        recognitionGeneration += 1
        speechRequest?.endAudio(); speechRequest = nil
        recognition?.cancel(); recognition = nil
        heardWake = heard
        status = heard ? "Фразу розпізнано · підключення…" : "Підключення…"
        if heard { cue(ready: false) }
        await open()
    }

    func returnToStandby() {
        if armed && active { endSession() }
    }

    private func startRecognition() {
        guard armed, !active, let recognizer else { return }
        recognitionGeneration += 1
        let generation = recognitionGeneration
        speechRequest = nil
        recognition?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        req.taskHint = .search
        req.contextualStrings = ["Привіт Рей", "Привіт, Рей", "Hey Ray", "Hi Ray", "Privit Ray"]
        speechRequest = req
        status = wakeLanguage.lowercased().hasPrefix("uk") ? "Очікую «Привіт, Рей»" : "Очікую «Hey Ray» · українська локально недоступна"
        recognition = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.armed, !self.active, self.speechRequest === req else { return }
                let alternatives = result?.transcriptions.prefix(3).map(\.formattedString) ?? []
                let matches = alternatives.contains { phrase in
                    let words = phrase.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
                    let normalized = " " + words.joined(separator: " ") + " "
                    let allowed = ["привіт рей", "привіт рейі", "привіт рэй", "привіт рею", "hey ray", "hey rey", "hi ray", "privit ray", "privet ray", "pre vet ray"]
                    return allowed.contains { normalized.contains(" " + $0 + " ") }
                }
                if matches {
                    await self.activateWake(heard: true)
                } else if error != nil || result?.isFinal == true {
                    self.speechRequest = nil
                    try? await Task.sleep(for: .milliseconds(350))
                    if self.armed && !self.active && self.recognitionGeneration == generation && self.speechRequest == nil { self.startRecognition() }
                }
            }
        }
    }
    private func accept(_ pcm: Data, local: AVAudioPCMBuffer?, voiced: Bool) {
        if armed && !active {
            guard AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else { shutdown(); status = "Bluetooth-мікрофон відключено."; return }
            if let local { speechRequest?.append(local) }; return
        }
        guard active, ready, !previewOnly, !speechPaused, Date() >= mutedUntil else { return }
        guard AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else {
            shutdown(); status = "Bluetooth-мікрофон відключено."; return
        }
        if voiced { lastActivity = Date() }
        if usingGroq { acceptGroq(pcm, voiced: voiced); return }
        guard pendingAudio < 8, let socket else { return }
        pendingAudio += 1
        Task {
            defer { pendingAudio -= 1 }
            try? await send(["realtimeInput": ["audio": ["mimeType":"audio/pcm;rate=16000","data":pcm.base64EncodedString()]]], socket)
        }
    }
    private func open() async {
        guard !active else { return }
        if usingGroq { openGroq(); return }
        guard let key = RayGemini.key() else { return }
        serviceName = "Gemini Live"
        ready = false; status = heardWake ? "Фразу розпізнано · підключення…" : "Підключення до Gemini…"; inputID = nil; outputID = nil; inputText = ""; lastActivity = Date(); active = true
        var url = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
        url.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let address = url.url else { endSession(); return }
        let ws = URLSession.shared.webSocketTask(with: address)
        socket = ws; ws.resume()
        do {
            var setup: [String: Any] = [
                "model": "models/" + liveModel,
                "generationConfig": ["responseModalities": ["AUDIO"], "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]],
                "systemInstruction": ["parts": [["text": RayReply.style + " Для явного запиту про те, що користувач бачить, обов’язково викликай inspect_scene перед відповіддю. Не вигадуй, що камера вже показала. Для інших запитів не викликай камеру. Якщо доступний search_web, використовуй його для актуальних фактів. " + RayContext.instruction(search: false)]]],
                "inputAudioTranscription": [:], "outputAudioTranscription": [:]
            ]
            if !previewOnly {
                let declaration: [String: Any] = [
                    "name": "inspect_scene",
                    "description": "Only when the user explicitly asks to look at, identify, read or search what they see. Take one current photo from their glasses. Never take pictures for unrelated questions.",
                    "parameters": ["type": "OBJECT", "properties": ["question": ["type": "STRING", "description": "The actual user's visual question"]], "required": ["question"]]
                ]
                var declarations = [declaration]
                if RayContext.searchEnabled {
                    declarations.append([
                        "name": "search_web",
                        "description": "Search current facts, news, weather, prices and other information requested by the user. Do not use for ordinary conversation.",
                        "parameters": ["type": "OBJECT", "properties": ["question": ["type": "STRING"]], "required": ["question"]]
                    ])
                }
                setup["tools"] = [["functionDeclarations": declarations]]
            }
            try await send(["setup": setup], ws)
        } catch { endSession(); status = "Не вдалося відкрити Gemini Live."; return }
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    guard let self, self.socket === ws else { return }
                    let data: Data
                    switch message {
                    case .data(let bytes): data = bytes
                    case .string(let str): data = Data(str.utf8)
                    @unknown default: continue
                    }
                    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    if let apiError = json["error"] as? [String: Any] {
                        let message = apiError["message"] as? String ?? "Помилка Gemini Live"
                        let code = apiError["code"] as? Int ?? 0
                        let detail = RayGemini.apiFailure(code: code, message: message, model: self.liveModel).localizedDescription
                        if self.switchToGroqIfNeeded(detail) { return }
                        self.shutdown()
                        self.status = detail
                        return
                    }
                    if json["setupComplete"] != nil {
                        self.ready = true; self.status = "Рей слухає"
                        if !self.previewOnly {
                            self.cue(ready: true)
                            if let prompt = self.pendingWakeText {
                                self.pendingWakeText = nil
                                await self.sendText(prompt)
                            } else if self.heardWake {
                                self.heardWake = false
                                self.messages.append(RayChatMessage(user: true, text: "Привіт, Рей"))
                                try await self.send(["realtimeInput": ["text": "Користувач щойно активував тебе фразою «Привіт, Рей». Скажи коротко українською: «Привіт! Я слухаю.»"]], ws)
                            }
                        }
                        if self.previewOnly {
                            try await self.send(["realtimeInput": ["text": "Скажи: Привіт! Я Рей, твоя голосова помічниця."]], ws)
                        }
                    }
                    if let cancellation = json["toolCallCancellation"] as? [String: Any], cancellation["ids"] != nil {
                        self.liveToolID = UUID()
                        self.liveToolTask?.cancel()
                        self.liveToolTask = nil
                    }
                    if let tool = json["toolCall"] as? [String: Any], let calls = tool["functionCalls"] as? [[String: Any]] {
                        self.handleLiveTools(calls, socket: ws)
                    }
                    if let server = json["serverContent"] as? [String: Any] {
                        if server["interrupted"] as? Bool == true {
                            self.resetSpeechPlayback()
                            self.discardLiveAudio = false
                            self.outputID = nil
                        }
                        if let tr = server["inputTranscription"] as? [String: Any], let str = tr["text"] as? String {
                            self.appendChunk(str, user: true)
                            self.inputText += str
                            if tr["finished"] as? Bool == true {
                                let words = self.inputText.lowercased().split(whereSeparator: { !$0.isLetter }).filter { $0 != "рей" }
                                let command = words.joined(separator: " ")
                                self.inputText = ""; self.inputID = nil
                                if ["завершити розмову","закінчити розмову","заверши розмову"].contains(command) { self.endSession(); return }
                                if ["зроби фото","сфотографуй","зроби знімок"].contains(command) { self.onPhotoCommand?() }
                                if ["почни запис відео","запиши відео"].contains(command) { self.onVideoCommand?(); return }
                            }
                        }
                        if let tr = server["outputTranscription"] as? [String: Any], let str = tr["text"] as? String {
                            self.appendChunk(str, user: false)
                            self.lastActivity = Date()
                            if tr["finished"] as? Bool == true { self.outputID = nil }
                        }
                        if server["turnComplete"] as? Bool == true {
                            self.inputID = nil; self.outputID = nil; self.inputText = ""
                            self.status = "Рей слухає"
                        }
                        let turn = server["modelTurn"] as? [String: Any]
                        for part in turn?["parts"] as? [[String: Any]] ?? [] {
                            if let inline = part["inlineData"] as? [String: Any], let mime = inline["mimeType"] as? String, mime.hasPrefix("audio/pcm"), let raw = inline["data"] as? String, let pcm = Data(base64Encoded: raw) { if !self.discardLiveAudio { self.play(pcm, speech: true); self.lastActivity = Date(); self.status = "Рей відповідає" } }
                        }
                        if server["turnComplete"] as? Bool == true { self.discardLiveAudio = false }
                    }
                } catch {
                    guard let self, self.socket === ws else { return }
                    let reason = ws.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? error.localizedDescription
                    let detail = RayGemini.apiFailure(code: 0, message: reason, model: self.liveModel).localizedDescription
                    if self.switchToGroqIfNeeded(detail) { return }
                    self.shutdown()
                    self.status = detail
                    return
                }
            }
        }
        framesTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.socket === ws, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastActivity) > (self.ready ? 90 : 30) && !self.speaking && self.liveToolTask == nil && (self.armed || self.previewOnly || !self.ready) { self.endSession(); return }

            }
        }
    }
    private func handleLiveTools(_ calls: [[String: Any]], socket ws: URLSessionWebSocketTask) {
        liveToolTask?.cancel()
        let id = UUID()
        liveToolID = id
        liveToolTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.liveToolID == id { self.liveToolTask = nil } }
            var responses: [[String: Any]] = []
            for call in calls {
                guard let callID = call["id"] as? String, let name = call["name"] as? String else { continue }
                var result = "Невідома дія."
                if name == "inspect_scene" {
                    let args = call["args"] as? [String: Any]
                    let question = args?["question"] as? String ?? ""
                    if RayGroq.refersToImage(question) {
                        do {
                            self.status = "Рей робить знімок…"
                            if let image = try await self.frameProvider?() {
                                self.status = "Рей аналізує знімок…"
                                result = try await RayGemini.inspectScene(question: question, image: image)
                            } else { result = "Камера в чаті вимкнена." }
                        } catch is CancellationError { return }
                        catch { result = "Не вдалося отримати або проаналізувати знімок: " + error.localizedDescription }
                    } else { result = "Знімок дозволений лише для явного запиту користувача про те, що він бачить." }
                }
                if name == "search_web" && RayContext.searchEnabled {
                    let args = call["args"] as? [String: Any]
                    let question = args?["question"] as? String ?? ""
                    if !question.isEmpty {
                        self.status = "Рей шукає…"
                        let news = question.lowercased().contains("новин") || question.lowercased().contains("news")
                        if let hits = try? await RayTavily.search(question, news: news), !hits.isEmpty {
                            result = hits.map { "\($0.title): \($0.content)" }.joined(separator: "\n")
                        } else {
                            result = await RayWebSearch.search(question)
                            if result.isEmpty { result = "Актуальний пошук недоступний. Не вигадуй дані." }
                        }
                    }
                }
                responses.append(["id": callID, "name": name, "response": ["result": result]])
            }
            guard !Task.isCancelled, self.liveToolID == id, self.socket === ws else { return }
            try? await self.send(["toolResponse": ["functionResponses": responses]], ws)
        }
    }
    private func switchToGroqIfNeeded(_ detail: String) -> Bool {
        let text = detail.lowercased()
        guard allowGroqFallback, text.contains("quota") || text.contains("квоту") || text.contains("resource_exhausted") || text.contains("429") || text.contains("overload") || text.contains("unavailable") else { return false }
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        framesTask?.cancel(); framesTask = nil
        liveToolID = UUID(); liveToolTask?.cancel(); liveToolTask = nil
        receiveTask = nil
        resetSpeechPlayback(); discardLiveAudio = false
        usingGroq = true
        allowGroqFallback = false
        openGroq()
        return true
    }
    private func openGroq() {
        active = true; ready = true
        serviceName = "SmartRay Live · Groq"
        status = "Рей слухає · Groq"
        inputID = nil; outputID = nil; inputText = ""
        groqPCM.removeAll(); groqPreRoll.removeAll(); groqSilentBytes = 0; groqVoicedBytes = 0
        if previewOnly {
            startGroqTurn(prompt: nil, preview: true)
        } else {
            cue(ready: true)
            if let prompt = pendingWakeText {
                pendingWakeText = nil
                startGroqTurn(prompt: prompt)
            } else if heardWake {
                heardWake = false
                startGroqTurn(wakeAcknowledgement: true)
            }
        }
    }
    private func acceptGroq(_ pcm: Data, voiced: Bool) {
        guard !groqBusy else { return }
        if groqPCM.isEmpty {
            if !voiced {
                groqPreRoll.append(pcm)
                if groqPreRoll.count > 9600 { groqPreRoll = Data(groqPreRoll.suffix(9600)) }
                return
            }
            groqPCM = groqPreRoll; groqPreRoll.removeAll()
            groqSilentBytes = 0; groqVoicedBytes = 0
        }
        groqPCM.append(pcm)
        if voiced { groqSilentBytes = 0; groqVoicedBytes += pcm.count }
        else { groqSilentBytes += pcm.count }
        if groqSilentBytes >= 25600 || groqPCM.count >= 640000 {
            let data = groqPCM
            let enoughSpeech = groqVoicedBytes >= 6400
            groqPCM.removeAll(); groqSilentBytes = 0; groqVoicedBytes = 0
            if enoughSpeech { startGroqTurn(pcm: data) }
        }
    }
    private func startGroqTurn(prompt: String? = nil, pcm: Data? = nil, preview: Bool = false, wakeAcknowledgement: Bool = false) {
        guard !groqBusy else { return }
        groqBusy = true
        let id = generation
        groqPCM.removeAll(); groqPreRoll.removeAll()
        groqTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == id {
                    self.groqBusy = false
                    self.groqTask = nil
                    if self.active { self.status = "Рей слухає · Groq" }
                }
            }
            do {
                var answer = "Привіт! Я Рей, твоя голосова помічниця."
                if wakeAcknowledgement {
                    self.messages.append(RayChatMessage(user: true, text: "Привіт, Рей"))
                    answer = "Привіт! Я слухаю."
                    self.messages.append(RayChatMessage(user: false, text: answer))
                } else if !preview {
                    self.status = "Розпізнавання мовлення…"
                    var question = prompt ?? ""
                    if let pcm { question = try await RayGroq.transcribe(pcm) }
                    try Task.checkCancellation()
                    guard self.generation == id, !question.isEmpty else { return }
                    let history = self.messages
                    self.messages.append(RayChatMessage(user: true, text: question))
                    let command = question.lowercased().split(whereSeparator: { !$0.isLetter }).filter { $0 != "рей" }.joined(separator: " ")
                    if ["завершити розмову", "закінчити розмову", "заверши розмову"].contains(command) { self.endSession(); return }
                    if ["зроби фото", "сфотографуй", "зроби знімок"].contains(command) { self.onPhotoCommand?(); answer = "Роблю фото." }
                    else if ["почни запис відео", "запиши відео"].contains(command) { self.onVideoCommand?(); return }
                    else {
                        self.status = "Рей думає · Groq"
                        var image: UIImage?
                        if RayGroq.refersToImage(question) {
                            self.status = "Рей робить знімок…"
                            do {
                                if let captured = try await self.frameProvider?() {
                                    image = captured
                                    self.status = "Рей аналізує знімок…"
                                } else {
                                    answer = "Камера в чаті вимкнена. Натисни значок камери, щоб я могла подивитися."
                                }
                            } catch is CancellationError { throw CancellationError() }
                            catch {
                                answer = "Не вдалося зробити знімок з окулярів. " + error.localizedDescription
                            }
                        }
                        if image != nil || !RayGroq.refersToImage(question) {
                            answer = try await RayGroq.answer(prompt: question, image: image, history: history)
                        }
                    }
                    try Task.checkCancellation()
                    guard self.generation == id else { return }
                    self.messages.append(RayChatMessage(user: false, text: answer))
                }
                self.status = "Рей відповідає · Groq"
                self.speaking = true
                self.speechPaused = false
                defer { if self.generation == id { self.speaking = false; self.speechPaused = false } }
                if wakeAcknowledgement { try await Task.sleep(for: .milliseconds(280)) }
                try await self.speakGroqReply(RayReply.spoken(answer), generation: id)
                if preview { self.shutdown() }
            } catch is CancellationError {} catch {
                guard self.generation == id else { return }
                self.messages.append(RayChatMessage(user: false, text: error.localizedDescription))
                self.status = error.localizedDescription
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
    // Keep Piper synthesis one sentence ahead of playback. The audio engine stays active.
    // Architecture inspired by OpenVision's ordered speech queue; Ukrainian Piper is retained.
    private func speakGroqReply(_ original: String, generation id: UUID) async throws {
        let text = RaySpokenNumbers.normalize(original, language: RaySpeech.language)
        guard !text.isEmpty else { return }
        let provider = RaySpeech.provider
        var chunks: [String] = []
        if provider == "supertonic" || provider == "azure" {
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            tokenizer.setLanguage(RaySpeech.language == "en-US" ? .english : .ukrainian)
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                let part = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !part.isEmpty { chunks.append(part) }
                return true
            }
        }
        if chunks.isEmpty { chunks = [text] }
        let selectedVoice = voice
        var pending = Task { try await RaySpeech.audio(text: chunks[0], geminiVoice: selectedVoice) }
        defer { pending.cancel() }
        for index in chunks.indices {
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            let data: Data?
            do {
                data = try await pending.value
            } catch is CancellationError { throw CancellationError() }
            catch { data = nil }
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            if index + 1 < chunks.count {
                let next = chunks[index + 1]
                pending = Task { try await RaySpeech.audio(text: next, geminiVoice: selectedVoice) }
            }
            try await waitWhileSpeechPaused()
            if let data {
                do {
                    try await playGroqAudio(data)
                    continue
                } catch is CancellationError { throw CancellationError() }
                catch { /* fall back for this sentence only */ }
            }
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            status = "Резервний голос iOS"
            let utterance = AVSpeechUtterance(string: chunks[index])
            utterance.voice = AVSpeechSynthesisVoice(language: RaySpeech.language)
            groqSpeaker.speak(utterance)
            try await Task.sleep(for: .milliseconds(250))
            while groqSpeaker.isSpeaking || speechPaused { try await Task.sleep(for: .milliseconds(50)) }
            status = "Рей відповідає · Groq"
        }
    }

    // Use the original WAV and system resampling rather than manually rebuilding PCM.
    private var groqWAVPlayer: AVAudioPlayer?
    private func playGroqAudio(_ data: Data) async throws {
        let audio = try AVAudioPlayer(data: data)
        groqWAVPlayer = audio
        defer {
            audio.stop()
            if groqWAVPlayer === audio { groqWAVPlayer = nil }
        }
        guard audio.prepareToPlay(), audio.play() else {
            throw RayGemini.failure("Не вдалося відтворити WAV.")
        }
        var deadline = Date().addingTimeInterval(audio.duration + 5)
        while audio.isPlaying || speechPaused {
            try Task.checkCancellation()
            if speechPaused { deadline = Date().addingTimeInterval(audio.duration + 5) }
            guard Date() < deadline else { throw RayGemini.failure("Відтворення перервано.") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
    private func send(_ object: [String: Any], _ socket: URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }
    private func play(_ data: Data, speech: Bool = false) {
        let count = data.count / 2
        guard count > 0, let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)), let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { raw in
            for i in 0..<count { let value = raw.loadUnaligned(fromByteOffset: i*2, as: Int16.self); channel[i] = Float(Int16(littleEndian: value)) / 32768 }
        }
        guard let player else { return }
        if speech {
            speaking = true
            liveSpeechBuffers += 1
            let epoch = liveSpeechEpoch
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.liveSpeechEpoch == epoch else { return }
                    self.liveSpeechBuffers = max(0, self.liveSpeechBuffers - 1)
                    if self.liveSpeechBuffers == 0 && !self.speechPaused { self.speaking = false }
                }
            }
        } else { player.scheduleBuffer(buffer) }
        if !speechPaused && !player.isPlaying { player.play() }
    }
    private func endSession() {
        groqTask?.cancel(); groqTask = nil; groqBusy = false
        groqSpeaker.stopSpeaking(at: .immediate)
        groqWAVPlayer?.stop(); groqWAVPlayer = nil
        resetSpeechPlayback(); discardLiveAudio = false
        groqPlaybackID = nil
        groqPCM.removeAll(); groqPreRoll.removeAll()
        pendingWakeText = nil
        ready = false; active = false
        receiveTask?.cancel(); receiveTask = nil; framesTask?.cancel(); framesTask = nil
        liveToolID = UUID(); liveToolTask?.cancel(); liveToolTask = nil
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        player?.stop(); player?.play()
        heardWake = false
        if armed { startRecognition() } else { shutdown() }
    }
    func shutdown() {
        persistChat()
        groqTask?.cancel(); groqTask = nil; groqBusy = false
        groqSpeaker.stopSpeaking(at: .immediate)
        groqWAVPlayer?.stop(); groqWAVPlayer = nil
        resetSpeechPlayback(); discardLiveAudio = false
        groqPlaybackID = nil
        groqPCM.removeAll(); groqPreRoll.removeAll()
        serviceName = ""
        generation = UUID()
        recognitionGeneration += 1; pendingWakeText = nil
        starting = false; armed = false; active = false; ready = false; heardWake = false
        speechRequest?.endAudio(); speechRequest = nil; recognition?.cancel(); recognition = nil
        receiveTask?.cancel(); receiveTask = nil; framesTask?.cancel(); framesTask = nil
        liveToolID = UUID(); liveToolTask?.cancel(); liveToolTask = nil
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        player?.stop()
        if let engine { if !previewOnly { engine.inputNode.removeTap(onBus: 0) }; engine.stop() }
        engine = nil; player = nil; frameProvider = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = "Вимкнено"
    }
}

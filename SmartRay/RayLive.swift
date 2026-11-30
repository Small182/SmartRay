import AVFoundation
import Speech
import SwiftUI
import AudioToolbox

@MainActor final class RayLive: ObservableObject {
    static let voices = ["Zephyr","Puck","Charon","Kore","Fenrir","Leda","Orus","Aoede","Callirrhoe","Autonoe","Enceladus","Iapetus","Umbriel","Algieba","Despina","Erinome","Algenib","Rasalgethi","Laomedeia","Achernar","Alnilam","Schedar","Gacrux","Pulcherrima","Achird","Zubenelgenubi","Vindemiatrix","Sadachbia","Sadaltager","Sulafat"]
    @Published var active = false
    @Published private(set) var starting = false
    var isReady: Bool { active && ready && !previewOnly }
    @Published var armed = false
    @Published var status = "Вимкнено"
    @Published var transcript = ""
    var isConversation: Bool { active && !previewOnly }
    var onPhotoCommand: (() -> Void)?
    var onVideoCommand: (() -> Void)?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var framesTask: Task<Void, Never>?
    private var recognition: SFSpeechRecognitionTask?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var ready = false
    private var lastActivity = Date()
    private var lastVideo = Date.distantPast
    private var liveModel = "gemini-3.8-live"
    private var voice = "Kore"
    private var useWake = false
    private var previewOnly = false
    private var pendingAudio = 0
    private var frameProvider: (() -> UIImage?)?
    private var generation = UUID()

    func startConversation(model: String, voice: String, frame: @escaping () -> UIImage?) async {
        guard !starting else { return }
        if active && !previewOnly { return }
        if engine != nil { shutdown() }
        await enable(wake: false, model: model, voice: voice, frame: frame)
    }

    func sendText(_ prompt: String) async {
        guard isReady, let socket else { return }
        transcript += "\n\nВи: " + prompt + "\nРей: "
        lastActivity = Date()
        do { try await send(["realtimeInput": ["text": prompt]], socket) }
        catch { status = error.localizedDescription }
    }

    func enable(wake: Bool, model: String, voice: String, frame: @escaping () -> UIImage?, preview: Bool = false) async {
        guard engine == nil, !starting, !Task.isCancelled else { return }
        starting = true
        let startID = UUID(); generation = startID
        defer { if generation == startID || engine != nil { starting = false } }
        status = "Підключення…"
        guard RayGemini.key()?.isEmpty == false else { status = "Збережіть Gemini API-ключ."; return }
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

    private func startRecognition() {
        guard armed, !active, let recognizer else { return }
        recognition?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        req.contextualStrings = ["Рей", "Привіт Рей", "Ray", "Hey Ray"]
        speechRequest = req
        status = "Очікую «Привіт, Рей»"
        recognition = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.armed, !self.active, self.speechRequest === req else { return }
                let words = result?.bestTranscription.formattedString.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init) ?? []
                if words.contains("рей") || words.contains("ray") {
                    self.speechRequest?.endAudio(); self.speechRequest = nil
                    self.recognition?.cancel(); self.recognition = nil
                    await self.open()
                } else if error != nil || result?.isFinal == true {
                    self.speechRequest = nil
                    try? await Task.sleep(for: .seconds(1))
                    if self.armed && !self.active { self.startRecognition() }
                }
            }
        }
    }
    private func accept(_ pcm: Data, local: AVAudioPCMBuffer?, voiced: Bool) {
        if armed && !active {
            guard AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else { shutdown(); status = "Bluetooth-мікрофон відключено."; return }
            if let local { speechRequest?.append(local) }; return
        }
        guard active, ready, !previewOnly, pendingAudio < 8, let socket else { return }
        guard AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else {
            shutdown(); status = "Bluetooth-мікрофон відключено."; return
        }
        if voiced { lastActivity = Date() }
        pendingAudio += 1
        Task {
            defer { pendingAudio -= 1 }
            try? await send(["realtimeInput": ["audio": ["mimeType":"audio/pcm;rate=16000","data":pcm.base64EncodedString()]]], socket)
        }
    }
    private func open() async {
        guard !active, let key = RayGemini.key() else { return }
        ready = false; status = "Підключення до Gemini…"; transcript = ""; lastActivity = Date(); active = true
        var url = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
        url.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let address = url.url else { endSession(); return }
        let ws = URLSession.shared.webSocketTask(with: address)
        socket = ws; ws.resume()
        do {
            var setup: [String: Any] = [
                "model": "models/" + liveModel,
                "generationConfig": ["responseModalities": ["AUDIO"], "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]],
                "systemInstruction": ["parts": [["text": "Ти Рей, українськомовна помічниця. Відповідай стисло. Аналізуй кадри лише у контексті запиту. " + RayContext.instruction()]]],
                "inputAudioTranscription": [:], "outputAudioTranscription": [:]
            ]
            if RayContext.searchEnabled && !previewOnly { setup["tools"] = [["googleSearch": [String: Any]()]] }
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
                    if json["setupComplete"] != nil {
                        self.ready = true; self.status = "Рей слухає"
                        if !self.previewOnly { AudioServicesPlaySystemSound(1104) }
                        if self.previewOnly {
                            try await self.send(["realtimeInput": ["text": "Скажи: Привіт! Я Рей, твоя голосова помічниця."]], ws)
                        }
                    }
                    if let server = json["serverContent"] as? [String: Any] {
                        if server["interrupted"] as? Bool == true { self.player?.stop(); self.player?.play() }
                        if let tr = server["inputTranscription"] as? [String: Any], let str = tr["text"] as? String {
                            let words = str.lowercased().split(whereSeparator: { !$0.isLetter }).filter { $0 != "рей" }
                            let command = words.joined(separator: " ")
                            if ["завершити розмову","закінчити розмову","заверши розмову"].contains(command) { self.endSession(); return }
                            if ["зроби фото","сфотографуй","зроби знімок"].contains(command) { self.onPhotoCommand?() }
                            if ["почни запис відео","запиши відео"].contains(command) { self.onVideoCommand?(); return }
                        }
                        if let tr = server["outputTranscription"] as? [String: Any], let str = tr["text"] as? String { self.transcript += str; self.lastActivity = Date() }
                        let turn = server["modelTurn"] as? [String: Any]
                        for part in turn?["parts"] as? [[String: Any]] ?? [] {
                            if let inline = part["inlineData"] as? [String: Any], let mime = inline["mimeType"] as? String, mime.hasPrefix("audio/pcm"), let raw = inline["data"] as? String, let pcm = Data(base64Encoded: raw) { self.play(pcm); self.lastActivity = Date() }
                        }
                    }
                } catch {
                    guard let self, self.socket === ws else { return }
                    self.endSession()
                    self.status = "Gemini Live: з’єднання завершено. Перевірте модель, доступ API та підтримку Google Search. Можна вимкнути пошук у параметрах і повторити."
                    return
                }
            }
        }
        framesTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.socket === ws, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastActivity) > 30 && (self.armed || self.previewOnly || !self.ready) { self.endSession(); return }
                if self.ready && !self.previewOnly, let frame = self.frameProvider?(), let jpeg = frame.jpegData(compressionQuality: 0.45) {
                    try? await self.send(["realtimeInput": ["video": ["mimeType":"image/jpeg","data":jpeg.base64EncodedString()]]], ws)
                }
            }
        }
    }
    private func send(_ object: [String: Any], _ socket: URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }
    private func play(_ data: Data) {
        let count = data.count / 2
        guard count > 0, let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)), let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { raw in
            for i in 0..<count { let value = raw.loadUnaligned(fromByteOffset: i*2, as: Int16.self); channel[i] = Float(Int16(littleEndian: value)) / 32768 }
        }
        player?.scheduleBuffer(buffer)
        if player?.isPlaying == false { player?.play() }
    }
    private func endSession() {
        ready = false; active = false
        receiveTask?.cancel(); receiveTask = nil; framesTask?.cancel(); framesTask = nil
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        player?.stop(); player?.play()
        if armed { startRecognition() } else { shutdown() }
    }
    func shutdown() {
        generation = UUID()
        starting = false; armed = false; active = false; ready = false
        speechRequest?.endAudio(); speechRequest = nil; recognition?.cancel(); recognition = nil
        receiveTask?.cancel(); receiveTask = nil; framesTask?.cancel(); framesTask = nil
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        player?.stop()
        if let engine { if !previewOnly { engine.inputNode.removeTap(onBus: 0) }; engine.stop() }
        engine = nil; player = nil; frameProvider = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = "Вимкнено"
    }
}

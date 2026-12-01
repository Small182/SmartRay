import AVFoundation
import Speech
import NaturalLanguage
import SwiftUI
import UIKit
import AudioToolbox

struct RayChatMessage: Identifiable, Equatable, Codable {
    var id = UUID()
    let user: Bool
    var text: String
}

@MainActor final class RayLive: ObservableObject {
    @Published var active = false
    @Published private(set) var starting = false
    var isReady: Bool { active && ready && !previewOnly }
    var isProcessing: Bool { localBusy }
    var canSendText: Bool {
        !localBusy && !starting && RayLocalAI.shared.configured && !RayLocalAI.shared.generating &&
        (isReady || (armed && !active && engine != nil) || (engine == nil && !active))
    }
    @Published var armed = false
    @Published var status = "Вимкнено"
    @Published var transcript = ""
    @Published private(set) var timing = "—"
    @Published private(set) var microphoneLevel: Double = 0
    private var lastMeterUpdate = Date.distantPast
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
    private var lastSpokenEcho: (text: String, at: Date)?
    private static func voiceWords(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator:" ")
    }
    private func discardVoice(_ text: String) -> Bool {
        let clean = Self.voiceWords(text)
        guard !clean.isEmpty else { return true }
        if ["субтитри створив dima torzok","субтитри додав dima torzok","субтитри зробив dima torzok","субтитри підготував dima torzok","subtitles by the amara org community","thanks for watching","thank you for watching","дякую за перегляд","продовження слідує"].contains(clean) { return true }
        if let echo = lastSpokenEcho, Date().timeIntervalSince(echo.at) < 4, clean.split(separator:" ").count >= 3, clean == echo.text { return true }
        return false
    }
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
    private var recognition: SFSpeechRecognitionTask?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var lastActivity = Date()
    private var useWake = false
    private var pendingWakeText: String?
    private var wakeLanguage = "uk-UA"
    private var previewOnly = false
    @Published private(set) var speaking = false
    @Published private(set) var speechPaused = false
    private var liveSpeechBuffers = 0
    private var liveSpeechEpoch = UUID()

    func toggleSpeechPause() {
        guard speaking else { return }
        speechPaused.toggle()
        if speechPaused {
            localWAVPlayer?.pause()
            if localSpeaker.isSpeaking { localSpeaker.pauseSpeaking(at: .immediate) }
            player?.pause()
        } else {
            if let audio = localWAVPlayer { audio.play() }
            if localSpeaker.isPaused { localSpeaker.continueSpeaking() }
            player?.play()
        }
    }
    func stopSpeech() {
        guard speaking else { return }
        localTask?.cancel()
        localWAVPlayer?.stop()
        localSpeaker.stopSpeaking(at: .immediate)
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
    private var frameProvider: ((String) async throws -> UIImage?)?
    private var generation = UUID()
    private var localTask: Task<Void, Never>?
    private let localSpeaker = AVSpeechSynthesizer()
    private var localPlaybackID: UUID?
    private var localPCM = Data()
    private var localPreRoll = Data()
    private var localSilentBytes = 0
    private var localVoicedBytes = 0
    @Published private var localBusy = false
    @Published private(set) var serviceName = ""

    func activateFromTemple(frame: @escaping (String) async throws -> UIImage?) async {
        guard !starting, !localBusy else { return }
        if active { if armed { returnToStandby() } else { shutdown() }; return }
        if armed && engine != nil {
            guard !localBusy else { return }
            await activateWake(heard: true)
        } else { await enable(wake: false, frame: frame) }
    }
    func startConversation(frame: @escaping (String) async throws -> UIImage?) async {
        guard !starting, !localBusy else { return }
        if active && !previewOnly { return }
        if armed && engine != nil { await activateWake(heard: false); return }
        if engine != nil { shutdown() }
        await enable(wake: false, frame: frame)
    }

    func sendText(_ prompt: String, forceImage: Bool = false, frame: ((String) async throws -> UIImage?)? = nil) async {
        guard canSendText, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let frame { frameProvider = frame }
        // A typed request must also work without a Bluetooth audio session.
        if armed && !active && engine != nil {
            pendingWakeText = prompt
            pendingForceImage = forceImage
            await activateWake(heard: false)
            return
        }
        if isReady {
            startLocalTurn(prompt: prompt, forceImage: forceImage)
        } else if engine == nil {
            previewOnly = false
            startLocalTurn(prompt: prompt, forceImage: forceImage, textOnly: true)
        }
    }

    private var pendingForceImage = false

    func cancelTurn() {
        guard localBusy else { return }
        localTask?.cancel()
        localWAVPlayer?.stop()
        localSpeaker.stopSpeaking(at: .immediate)
        resetSpeechPlayback()
        status = "Скасування…"
    }

    func enable(wake: Bool, frame: @escaping (String) async throws -> UIImage?, preview: Bool = false) async {
        guard engine == nil, !starting, !localBusy, !Task.isCancelled else { return }
        starting = true
        let startID = UUID(); generation = startID
        defer { if generation == startID || engine != nil { starting = false } }
        status = "Підключення…"
        heardWake = false
        guard RayLocalAI.shared.ready, !RayLocalAI.shared.preparing else {
            status = "Налаштуй AI та завантаж Whisper у Налаштування → Асистент."; return
        }
        useWake = wake; frameProvider = frame; previewOnly = preview
        if !preview {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard generation == startID, !Task.isCancelled else { return }
            guard granted else { status = "Немає дозволу на мікрофон."; return }
        }
        // Prefer the native Ukrainian recognizer when available; otherwise use local Whisper
        // on voice-activity-delimited utterances (no network or English-only fallback).
        recognizer = nil
        if wake {
            let permission = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard generation == startID, !Task.isCancelled else { return }
            if permission == .authorized,
               let r = SFSpeechRecognizer(locale: Locale(identifier: "uk-UA")),
               r.supportsOnDeviceRecognition && r.isAvailable {
                recognizer = r
            }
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
                guard let port = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) else { throw RayError.failure("Bluetooth-мікрофон окулярів недоступний.") }
                try session.setPreferredInput(port)
                for _ in 0..<20 {
                    if session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) { break }
                    try await Task.sleep(for: .milliseconds(100))
                    guard generation == startID else { return }
                }
                guard session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else { throw RayError.failure("Не вдалося вибрати Bluetooth-мікрофон.") }
            }
            let audio = AVAudioEngine()
            let output = AVAudioPlayerNode()
            audio.attach(output)
            let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
            audio.connect(output, to: audio.mainMixerNode, format: format)
            if !preview {
                let node = audio.inputNode
                let input = node.outputFormat(forBus: 0)
                guard input.sampleRate > 0, input.channelCount > 0 else { throw RayError.failure("Мікрофон не готовий.") }
                let id = startID
                node.installTap(onBus: 0, bufferSize: 1024, format: input) { [weak self] buffer, _ in
                    guard let samples = buffer.floatChannelData?[0] else { return }
                    let count = Int(buffer.frameLength)
                    let target = Int(Double(count) * 16000 / input.sampleRate)
                    guard count > 0, target > 0 else { return }
                    var pcm = [Int16](repeating: 0, count: target)
                    var power: Float = 0
                    for i in 0..<target {
                        let position = Double(i) * input.sampleRate / 16000
                        let left = min(count - 1, Int(position))
                        let right = min(count - 1, left + 1)
                        let fraction = Float(position - Double(left))
                        let v = samples[left] * (1 - fraction) + samples[right] * fraction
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
                    let voiced = power / Float(target) > 0.00015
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
    private var wakeTask: Task<Void, Never>?
    private var lastWakeAttempt = Date.distantPast
    private var idleTask: Task<Void, Never>?
    private static func matchesWake(_ phrase: String) -> Bool {
        let words = phrase.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        let normalized = " " + words.joined(separator: " ") + " "
        return ["привіт рей", "привіт рею", "привіт рэй", "привіт рейі", "hey ray", "hi ray"].contains { normalized.contains(" " + $0 + " ") }
    }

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
        guard armed, !active else { return }
        guard let recognizer else { status = "Очікую «Привіт, Рей» · локально"; return }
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
        guard !previewOnly, !speechPaused, Date() >= mutedUntil else { return }
        guard AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else {
            shutdown(); status = "Bluetooth-мікрофон відключено."; return
        }
        if armed && !active {
            if let request = speechRequest, let local { request.append(local) }
            else if recognizer == nil { acceptLocal(pcm, voiced: voiced) }
            return
        }
        guard active, ready else { return }
        if Date().timeIntervalSince(lastMeterUpdate) >= 0.085 {
            lastMeterUpdate = Date()
            let rms = pcm.withUnsafeBytes { raw -> Double in
                let n = raw.count / 2
                guard n > 0 else { return 0 }
                var sum = 0.0
                for i in stride(from: 0, to: n, by: 4) {
                    let v = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                    sum += v * v
                }
                return sqrt(sum / Double(max(1, (n + 3) / 4)))
            }
            microphoneLevel = localBusy ? 0 : min(1, rms * 12)
        }
        if voiced { lastActivity = Date() }
        acceptLocal(pcm, voiced: voiced)
    }
    private func open() async {
        guard !active else { return }
        openLocal()
    }
    private func openLocal() {
        active = true; ready = true
        lastActivity = Date()
        serviceName = "SmartRay · AI"
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.active else { return }
                if (self.armed || UserDefaults.standard.bool(forKey: "rayTouchActivation")) && !self.localBusy && Date().timeIntervalSince(self.lastActivity) > 30 { self.endSession(); return }
            }
        }
        status = "Рей слухає · локально"
        inputID = nil; outputID = nil; inputText = ""
        localPCM.removeAll(); localPreRoll.removeAll(); localSilentBytes = 0; localVoicedBytes = 0
        if previewOnly {
            startLocalTurn(prompt: nil, preview: true)
        } else {
            cue(ready: true)
            if let prompt = pendingWakeText {
                pendingWakeText = nil
                let forceImage = pendingForceImage
                pendingForceImage = false
                startLocalTurn(prompt: prompt, forceImage: forceImage)
            } else if heardWake {
                heardWake = false
                startLocalTurn(wakeAcknowledgement: true)
            }
        }
    }
    private func acceptLocal(_ pcm: Data, voiced: Bool) {
        guard !localBusy else { return }
        if localPCM.isEmpty {
            if !voiced {
                localPreRoll.append(pcm)
                if localPreRoll.count > 16000 { localPreRoll = Data(localPreRoll.suffix(16000)) }
                return
            }
            localPCM = localPreRoll; localPreRoll.removeAll()
            localSilentBytes = 0; localVoicedBytes = 0
        }
        localPCM.append(pcm)
        if voiced { localSilentBytes = 0; localVoicedBytes += pcm.count }
        else { localSilentBytes += pcm.count }
        let waiting = armed && !active
        if localSilentBytes >= (waiting ? 19200 : 25600) || localPCM.count >= (waiting ? 128000 : 640000) {
            let data = localPCM
            let enoughSpeech = localVoicedBytes >= 6400
            localPCM.removeAll(); localSilentBytes = 0; localVoicedBytes = 0
            if enoughSpeech {
                if armed && !active {
                    guard Date().timeIntervalSince(lastWakeAttempt) >= 1.5 else { return }
                    lastWakeAttempt = Date()
                    let id = generation
                    localBusy = true
                    wakeTask = Task { [weak self] in
                        guard let self else { return }
                        defer {
                            if self.generation == id { self.wakeTask = nil; if !self.active { self.localBusy = false } }
                        }
                        if let phrase = try? await RayLocalAI.shared.transcribe(data, wake: true),
                           !Task.isCancelled, self.generation == id, self.armed, !self.active,
                           Self.matchesWake(phrase) {
                            self.localBusy = false
                            await self.activateWake(heard: true)
                        }
                    }
                } else { startLocalTurn(pcm: data) }
            }
        }
    }
    private func startLocalTurn(prompt: String? = nil, pcm: Data? = nil, preview: Bool = false, wakeAcknowledgement: Bool = false, forceImage: Bool = false, textOnly: Bool = false) {
        guard !localBusy else { return }
        localBusy = true
        let id = generation
        localPCM.removeAll(); localPreRoll.removeAll()
        localTask = Task { [weak self] in
            guard let self else { return }
            let began = Date()
            var speechTime: Double = 0, routeTime: Double = 0, photoTime: Double = 0, answerTime: Double = 0
            var earlyTask: Task<Void, Error>?
            var earlyText = ""
            let (sentences, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let earlyListener = Task { @MainActor in
                for await sentence in sentences {
                    guard !textOnly, !Task.isCancelled, self.generation == id else { return }
                    earlyText = sentence
                    self.speaking = true; self.speechPaused = false
                    self.status = "Рей відповідає…"
                    earlyTask = Task { try await self.speakLocalReply(sentence, generation: id) }
                    return
                }
            }
            defer { continuation.finish(); earlyListener.cancel(); earlyTask?.cancel() }
            let backgroundID = UIApplication.shared.beginBackgroundTask(withName: "SmartRay voice turn") { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == id else { return }
                    self.localTask?.cancel()
                }
            }
            defer { if backgroundID != .invalid { UIApplication.shared.endBackgroundTask(backgroundID) } }
            defer {
                if self.generation == id {
                    self.speaking = false; self.speechPaused = false
                    self.localBusy = false
                    self.localTask = nil
                    self.lastActivity = Date()
                    if self.active { self.status = "Рей слухає · локально" }
                    else if textOnly { self.status = "Готова до запитань" }
                }
            }
            do {
                var answer = "Привіт! Я Рей, твоя голосова помічниця."
                if wakeAcknowledgement {
                    self.messages.append(RayChatMessage(user: true, text: "Привіт, Рей"))
                    answer = "Привіт! Я слухаю."
                    self.messages.append(RayChatMessage(user: false, text: answer))
                } else if !preview {
                    self.status = pcm == nil ? "Рей думає · AI" : "Розпізнавання мовлення…"
                    var question = prompt ?? ""
                    if let pcm { question = try await RayLocalAI.shared.transcribe(pcm) }
                    speechTime = Date().timeIntervalSince(began)
                    try Task.checkCancellation()
                    question = question.trimmingCharacters(in:.whitespacesAndNewlines)
                    guard self.generation == id, !question.isEmpty else { return }
                    if pcm != nil && self.discardVoice(question) { return }
                    let history = self.messages
                    self.messages.append(RayChatMessage(user: true, text: question))
                    let command = question.lowercased().split(whereSeparator: { !$0.isLetter }).filter { $0 != "рей" }.joined(separator: " ")
                    if ["завершити розмову", "закінчити розмову", "заверши розмову"].contains(command) { self.endSession(); return }
                    if ["зроби фото", "сфотографуй", "зроби знімок"].contains(command) { self.onPhotoCommand?(); answer = "Роблю фото." }
                    else if ["почни запис відео", "запиши відео"].contains(command) { self.onVideoCommand?(); return }
                    else if let response = try await RayActions.shared.handle(question) { answer = response }
                    else {
                        self.status = "Рей думає · AI"
                        var image: UIImage?
                        let routeStart = Date()
                        let needsImage: Bool
                        if forceImage { needsImage = true }
                        else { needsImage = try await RayLocalAI.shared.requiresNewImage(question, history: history) }
                        routeTime = Date().timeIntervalSince(routeStart)
                        try Task.checkCancellation()
                        if needsImage {
                            self.status = "Рей робить знімок…"
                            do {
                                let photoStart = Date()
                                if let captured = try await self.frameProvider?(question) {
                                    photoTime = Date().timeIntervalSince(photoStart)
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
                        if image != nil || !needsImage {
                            let answerStart = Date()
                            answer = try await RayLocalAI.shared.answer(question, image: image, history: history, onFirst: { sentence in continuation.yield(sentence) })
                            answerTime = Date().timeIntervalSince(answerStart)
                        }
                    }
                    try Task.checkCancellation()
                    guard self.generation == id else { return }
                    self.messages.append(RayChatMessage(user: false, text: answer))
                }
                continuation.finish()
                await earlyListener.value
                self.timing = String(format: "Голос %.1f с · маршрут %.1f с · фото %.1f с · AI/пошук %.1f с", speechTime, routeTime, photoTime, answerTime)
                if textOnly { return }
                self.status = "Рей відповідає · AI"
                self.speaking = true
                if earlyTask == nil { self.speechPaused = false }
                defer { if self.generation == id { self.speaking = false; self.speechPaused = false } }
                if wakeAcknowledgement { try await Task.sleep(for: .milliseconds(280)) }
                var remaining = RayReply.spoken(answer)
                if let earlyTask {
                    try await earlyTask.value
                    if remaining.hasPrefix(earlyText) { remaining = String(remaining.dropFirst(earlyText.count)).trimmingCharacters(in: .whitespacesAndNewlines) }
                }
                try await self.speakLocalReply(remaining, generation: id)
                self.lastSpokenEcho = (Self.voiceWords(RayReply.spoken(answer)),Date())
                self.mutedUntil = max(self.mutedUntil,Date().addingTimeInterval(0.35))
                if preview { self.shutdown() }
            } catch is CancellationError {} catch {
                guard self.generation == id else { return }
                self.messages.append(RayChatMessage(user: false, text: error.localizedDescription))
                self.status = error.localizedDescription
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
    // Prepare the next sentence while the current sentence is played.
    private func speakLocalReply(_ original: String, generation id: UUID) async throws {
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
        var pending = Task { try await RaySpeech.audio(text: chunks[0]) }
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
                pending = Task { try await RaySpeech.audio(text: next) }
            }
            try await waitWhileSpeechPaused()
            if let data {
                do {
                    try await playLocalAudio(data)
                    continue
                } catch is CancellationError { throw CancellationError() }
                catch { /* fall back for this sentence only */ }
            }
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            status = "Резервний голос iOS"
            let utterance = AVSpeechUtterance(string: chunks[index])
            utterance.voice = AVSpeechSynthesisVoice(language: RaySpeech.language)
            localSpeaker.speak(utterance)
            try await Task.sleep(for: .milliseconds(250))
            while localSpeaker.isSpeaking || speechPaused { try await Task.sleep(for: .milliseconds(50)) }
            status = "Рей відповідає · AI"
        }
    }

    // Use the original WAV and system resampling rather than manually rebuilding PCM.
    private var localWAVPlayer: AVAudioPlayer?
    private func playLocalAudio(_ data: Data) async throws {
        let audio = try AVAudioPlayer(data: data)
        localWAVPlayer = audio
        defer {
            audio.stop()
            if localWAVPlayer === audio { localWAVPlayer = nil }
        }
        guard audio.prepareToPlay(), audio.play() else {
            throw RayError.failure("Не вдалося відтворити WAV.")
        }
        var deadline = Date().addingTimeInterval(audio.duration + 5)
        while audio.isPlaying || speechPaused {
            try Task.checkCancellation()
            if speechPaused { deadline = Date().addingTimeInterval(audio.duration + 5) }
            guard Date() < deadline else { throw RayError.failure("Відтворення перервано.") }
            try await Task.sleep(for: .milliseconds(30))
        }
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
        microphoneLevel = 0
        localTask?.cancel(); localTask = nil; localBusy = false
        localSpeaker.stopSpeaking(at: .immediate)
        localWAVPlayer?.stop(); localWAVPlayer = nil
        resetSpeechPlayback()
        localPlaybackID = nil
        localPCM.removeAll(); localPreRoll.removeAll()
        localSilentBytes = 0; localVoicedBytes = 0
        pendingWakeText = nil; pendingForceImage = false
        ready = false; active = false
        idleTask?.cancel(); idleTask = nil
        wakeTask?.cancel(); wakeTask = nil
        player?.stop(); player?.play()
        heardWake = false
        if armed { startRecognition() } else { shutdown() }
    }
    func shutdown() {
        microphoneLevel = 0
        lastSpokenEcho = nil
        RayLocalAI.shared.releaseCache()
        if !RayActions.shared.needsOpen { RayActions.shared.cancelPending() }
        persistChat()
        localTask?.cancel(); localTask = nil; localBusy = false
        localSpeaker.stopSpeaking(at: .immediate)
        localWAVPlayer?.stop(); localWAVPlayer = nil
        resetSpeechPlayback()
        localPlaybackID = nil
        localPCM.removeAll(); localPreRoll.removeAll()
        serviceName = ""
        generation = UUID()
        recognitionGeneration += 1; pendingWakeText = nil; pendingForceImage = false
        starting = false; armed = false; active = false; ready = false; heardWake = false
        speechRequest?.endAudio(); speechRequest = nil; recognition?.cancel(); recognition = nil
        idleTask?.cancel(); idleTask = nil
        wakeTask?.cancel(); wakeTask = nil
        player?.stop()
        if let engine { if !previewOnly { engine.inputNode.removeTap(onBus: 0) }; engine.stop() }
        engine = nil; player = nil; frameProvider = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = "Вимкнено"
    }
}

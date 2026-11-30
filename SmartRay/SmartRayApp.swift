import SwiftUI
import MWDATCore
import MWDATCamera
import MWDATInputs
import AudioToolbox
import UIKit
import Photos
import Vision
import AVFoundation

@main
struct SmartRayApp: App {
    var body: some Scene {
        WindowGroup { Dashboard() }
    }
}

@MainActor
final class GlassesModel: ObservableObject {
    @AppStorage("captureButtons") var captureButtons = true
    @AppStorage("rayTouchActivation") var touchActivation = false
    var onTempleTouch: (() -> Void)?
    private var lastTempleTouch = Date.distantPast
    @AppStorage("captureSounds") var captureSounds = true
    @Published var inputStatus = "Не підключено"
    @Published var recordingSince: Date?
    @Published var finishingVideo = false
    private var inputs: Inputs?
    private var inputTask: Task<Void, Never>?
    private let recorder = RayVideoRecorder()
    var onBeforeRecording: (() -> Void)?
    @AppStorage("recordAudio") var recordAudio = true
    @Published var recordingAudio = false
    @Published var audioStatus = ""
    private var recordingID = UUID()
    private var pendingButtonCapture = false
    @Published var cameraAuthorized = false
    @Published var previewEnabled = false
    @Published var lastPhotoSize = ""
    @Published var captureStatus = ""
    @Published var captureProgress: Double?
    @Published var captureTransferDetails = ""
    @Published var lastCaptureTime = ""
    @Published var lastTransferSpeed = "—"
    @AppStorage("photoPreset") var photoPreset = "balanced"
    @AppStorage("rayAIPhotoPreset") var aiPhotoPreset = "auto"
    private var sharedCamera: MWDATCamera.Camera?
    private var stillCamera: MWDATCamera.Camera?
    private var photoNeedsStop = false
    private var stillID = UUID()
    private var stillResult: Result<Data, Error>?
    private let stillTokens = ListenerTokenBag()
    private var speechPlayer: AVAudioPlayer?
    private let captureCue = RayCaptureCue()
    private var voiceTask: Task<Void, Never>?
    @Published var registered = false
    @Published var available = false
    @Published private(set) var deviceLinkConnected: Bool?
    @Published var glassesBattery: Int?
    @Published var sessionState: DeviceSessionState = .idle
    @Published var streamState: StreamState = .stopped
    @Published var frame: UIImage?
    @Published var message = ""
    @Published var analysis = ""
    @Published var analyzing = false
    @Published var photoPending = false
    @Published var requestingCamera = false
    @Published var history: [RayEntry] = RayLibrary.load()
    @AppStorage("speakResults") var speakResults = true
    @AppStorage("ttsProvider") var ttsProvider = "supertonic"
    @AppStorage("piperSpeaker") var piperSpeaker = 0
    @AppStorage("voiceLanguage") var voiceLanguage = "uk-UA"
    func remember(_ image: UIImage, result: String = "") {
        do {
            let item = try RayLibrary.save(image, result: result)
            history.insert(item, at: 0)
            RayLibrary.persist(history)
        } catch { message = "Не вдалося зберегти в галерею: " + error.localizedDescription }
    }
    func remove(_ item: RayEntry) {
        RayLibrary.remove(item)
        history.removeAll { $0.id == item.id }
        RayLibrary.persist(history)
    }
    func removeRequest(_ item: RayEntry) {
        guard let index = history.firstIndex(where: { $0.id == item.id }), !history[index].result.isEmpty else { return }
        history[index] = RayEntry(id: item.id, date: item.date, result: "")
        if analysis == item.result { analysis = "" }
        RayLibrary.persist(history)
    }
    func clearRequestHistory() {
        history = history.map { RayEntry(id: $0.id, date: $0.date, result: "") }
        analysis = ""
        RayLibrary.persist(history)
    }
    func speak(_ original: String) {
        let text = RaySpokenNumbers.normalize(RayReply.spoken(original), language: RaySpeech.language)
        guard !text.isEmpty else { return }
        voiceTask?.cancel()
        speechPlayer?.stop()
        speaker.stopSpeaking(at: .immediate)
        if ttsProvider != "system" {
            voiceTask = Task {
                do {
                    guard let audio = try await RaySpeech.audio(text: text) else { speakLocally(text); return }
                    try Task.checkCancellation()
                    let player = try AVAudioPlayer(data: audio)
                    // Keep an already active Bluetooth recording/voice session intact.
                    if recordingSince == nil {
                        let session = AVAudioSession.sharedInstance()
                        if !session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) {
                            try session.setCategory(.playback, options: [.mixWithOthers])
                            try session.setActive(true)
                        }
                    }
                    speechPlayer = player
                    guard player.play() else { throw RayError.failure("Не вдалося відтворити голос.") }
                } catch is CancellationError {} catch {
                    guard !Task.isCancelled else { return }
                    speakLocally(text)
                    audioStatus = "Вибраний голос недоступний · голос iOS"
                }
            }
            return
        }
        speakLocally(text)
    }
    private func speakLocally(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: voiceLanguage)
        speaker.speak(utterance)
    }
    @Published private(set) var sdkReady = false
    @Published private(set) var sdkError: String?
    private var wearables: WearablesInterface?
    private var selector: AutoDeviceSelector?

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--screenshot") { return }
        #endif
        if ttsProvider == "piper" || ttsProvider == "gemini" { ttsProvider = "supertonic" }
        if ttsProvider == "supertonic" && !RaySupertonic.available { ttsProvider = "system" }
        configureSDK()
    }

    func configureSDK() {
        guard !sdkReady else { return }
        do {
            try Wearables.configure()
            let instance = Wearables.shared
            wearables = instance
            selector = AutoDeviceSelector(wearables: instance)
            sdkError = nil
            sdkReady = true
        } catch {
            sdkError = "\(error.localizedDescription) — \(String(reflecting: error))"
            NSLog("SmartRay DAT initialization: %@", sdkError ?? "")
        }
    }
    private var session: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private let sessionTokens = ListenerTokenBag()
    private let cameraTokens = ListenerTokenBag()
    private let speaker = AVSpeechSynthesizer()
    private var sessionID = UUID()
    private var cameraID = UUID()
    private var photoID = UUID()

    #if DEBUG
    func prepareScreenshot(_ state: String) {
        registered = state != "home"
        available = registered
        sessionState = registered ? .started : .idle
        if ["camera", "analysis", "assistant", "gallery", "detail"].contains(state) {
            streamState = .streaming
            frame = UIGraphicsImageRenderer(size: CGSize(width: 504, height: 896)).image { ctx in
                UIColor(red: 0.10, green: 0.19, blue: 0.25, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 504, height: 896))
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 30, weight: .semibold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph
                ]
                ("ТЕСТОВИЙ КАДР\nSmartRay" as NSString).draw(in: CGRect(x: 30, y: 365, width: 444, height: 140), withAttributes: attributes)
            }
        }
        if state == "analysis" || state == "assistant" || state == "gallery" || state == "detail" {
            analysis = "Текст: SmartRay — тестовий кадр\nОб’єкти (EN): test image"
            if let frame, history.isEmpty, state == "gallery" || state == "detail" { remember(frame, result: analysis) }
            frame = nil
            streamState = .stopped
        }
    }
    #endif

    func monitorRegistration() async {
        guard let wearables else { return }
        for await state in wearables.registrationStateStream() {
            registered = state == .registered
        }
    }
    func monitorBattery() async {
        guard let wearables else { return }
        while !Task.isCancelled {
            let device = wearables.devices.compactMap { wearables.deviceForIdentifier($0) }.first { $0.linkState == .connected }
            deviceLinkConnected = device != nil
            glassesBattery = device?.batteryLevel.flatMap { $0 > 0 && $0 <= 100 ? Int($0) : nil }
            try? await Task.sleep(for: .seconds(5))
        }
    }
    func monitorDevices() async {
        guard let selector else { return }
        for await id in selector.activeDeviceStream() {
            available = id != nil
            if id == nil, sessionState == .started {
                disconnect()
            }
        }
    }
    func register() async {
        if !sdkReady { configureSDK() }
        guard let wearables else { message = sdkError ?? "Meta SDK недоступний."; return }
        do { try await wearables.startRegistration() }
        catch { message = error.localizedDescription }
    }
    func handle(_ url: URL) async {
        guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
        guard let wearables else { return }
        do { _ = try await wearables.handleUrl(url) }
        catch { message = error.localizedDescription }
    }
    func connect() {
        guard let wearables, let selector, registered, available, session == nil else { return }
        let id = UUID(); sessionID = id
        do {
            let newSession = try wearables.createSession(deviceSelector: selector)
            session = newSession
            newSession.statePublisher.listen { [weak self] state in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.sessionState = state
                    if state == .started { self.attachInputs(newSession); await self.refreshCameraPermission() }
                    if state == .stopped {
                        self.previewEnabled = false
                        self.stillResult = .failure(RayError.failure("Окуляри відключено."))
                        self.cameraAuthorized = false
                        self.resetCamera()
                        self.sharedCamera = nil
                        self.stillCamera = nil
                        self.photoNeedsStop = false
                        self.inputTask?.cancel(); self.inputTask = nil
                        self.inputs = nil; self.inputStatus = "Не підключено"
                        self.sessionTokens.clear()
                        self.session = nil
                    }
                }
            }.store(in: sessionTokens)
            newSession.errorPublisher.listen { [weak self] error in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.message = error.localizedDescription
                    if self.isDisconnectedError(error.localizedDescription) {
                        self.invalidateDisconnectedSession()
                    }
                }
            }.store(in: sessionTokens)
            sessionState = .starting
            try newSession.start()
        } catch {
            sessionTokens.clear(); session = nil; sessionState = .idle
            if isDisconnectedError(error.localizedDescription) {
                invalidateDisconnectedSession()
            } else { message = error.localizedDescription }
        }
    }
    private func isDisconnectedError(_ detail: String) -> Bool {
        let value = detail.lowercased()
        return value.contains("device is not connected") || value.contains("device not connected")
    }
    // An SDK session can be stale even while the Bluetooth link reports connected.
    private func invalidateDisconnectedSession() {
        let old = session
        sessionID = UUID()
        sessionTokens.clear()
        session = nil
        sessionState = .idle
        previewEnabled = false
        stillResult = .failure(RayError.failure("Сесію окулярів втрачено."))
        cameraAuthorized = false
        photoPending = false
        resetCamera()
        sharedCamera = nil; stillCamera = nil; photoNeedsStop = false
        inputTask?.cancel(); inputTask = nil
        inputs = nil; inputStatus = "Не підключено"
        old?.stop()
        message = "З'єднання з камерою втрачено. Натисніть «Підключити», щоб відновити сесію."
    }
    func disconnect() {
        guard let session else { return }
        sessionState = .stopping
        session.stop()
    }
    func resume() { session?.resume() }
    func refreshCameraPermission() async {
        guard let wearables else { return }
        cameraAuthorized = (try? await wearables.checkPermissionStatus(.camera)) == .granted
    }
    func authorizeCamera() async {
        guard let wearables, sessionState == .started, !requestingCamera else { return }
        requestingCamera = true
        defer { requestingCamera = false }
        do {
            if try await wearables.checkPermissionStatus(.camera) == .granted { cameraAuthorized = true; return }
            cameraAuthorized = try await wearables.requestPermission(.camera) == .granted
            if !cameraAuthorized { message = "Доступ до камери відхилено." }
        } catch { message = error.localizedDescription }
    }
    func setPreview(_ enabled: Bool) {
        previewEnabled = enabled
        if enabled {
            Task {
                await startCamera()
                if streamState == .stopped { previewEnabled = false }
            }
        } else if recordingSince == nil { stopCamera() }
    }
    private func cameraCapability(_ session: DeviceSession) throws -> MWDATCamera.Camera {
        if let sharedCamera { return sharedCamera }
        guard let value = try session.addCamera(config: StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)) else {
            throw RayError.failure("Камера недоступна.")
        }
        sharedCamera = value
        return value
    }
    private func waitForPhotoStop() async throws {
        for _ in 0..<50 {
            if !photoNeedsStop { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw RayError.failure("Камера ще завершує фотозйомку. Перепідключіть окуляри.")
    }
    func startCamera(askPermission: Bool = true) async {
        guard let wearables, let session, available, sessionState == .started, camera == nil, stillCamera == nil, !requestingCamera, !photoPending else { return }
        requestingCamera = true
        defer { requestingCamera = false }
        let id = sessionID
        do {
            if try await wearables.checkPermissionStatus(.camera) != .granted {
                guard askPermission else { return }
                guard try await wearables.requestPermission(.camera) == .granted else {
                    message = "Доступ до камери відхилено."; return
                }
            }
            cameraAuthorized = true
            guard sessionID == id, sessionState == .started, camera == nil else { return }
            try await waitForPhotoStop()
            guard sessionID == id, sessionState == .started else { return }
            let newCamera = try cameraCapability(session)
            camera = newCamera
            let token = UUID(); cameraID = token
            let stream = newCamera.stream
            stream.videoFramePublisher.listen { [weak self] value in
                guard let image = value.makeUIImage() else { return }
                Task { @MainActor in
                    guard let self, self.cameraID == token else { return }
                    self.frame = image
                    if self.recordingSince != nil {
                        self.recorder.append(image)
                        if self.recordingAudio && !AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) {
                            self.recorder.stopAudio(); self.recordingAudio = false
                            self.audioStatus = "Bluetooth-мікрофон відключено"
                        }
                    }
                }
            }.store(in: cameraTokens)
            stream.statePublisher.listen { [weak self] state in
                Task { @MainActor in
                    guard let self, self.cameraID == token else { return }
                    self.streamState = state
                    if state == .stopped { self.resetCamera() }
                }
            }.store(in: cameraTokens)
            stream.errorPublisher.listen { [weak self] error in
                Task { @MainActor in
                    guard let self, self.cameraID == token else { return }
                    self.photoPending = false
                    if self.isDisconnectedError(error.localizedDescription) {
                        self.invalidateDisconnectedSession()
                    } else {
                        self.previewEnabled = false
                        self.stopCamera()
                        self.message = error.localizedDescription
                    }
                }
            }.store(in: cameraTokens)
            stream.photoDataPublisher.listen { [weak self] photo in
                let data = photo.data
                Task { @MainActor in
                    guard let self, self.cameraID == token else { return }
                    self.photoPending = false
                    await self.savePhoto(data)
                }
            }.store(in: cameraTokens)
            streamState = .starting
            stream.start()
        } catch {
            previewEnabled = false
            if isDisconnectedError(error.localizedDescription) { invalidateDisconnectedSession() }
            else { message = error.localizedDescription }
        }
    }
    private func attachInputs(_ session: DeviceSession) {
        guard inputs == nil, captureButtons || touchActivation else { return }
        var sources = Set<InputSource>()
        if captureButtons { sources.insert(.captureButton) }
        if touchActivation { sources.insert(.captouch) }
        do {
            guard let attached = try session.addInputs(configuration: InputsConfiguration(sources: sources, consumeBack: false)) else {
                inputStatus = "Недоступно"; return
            }
            inputs = attached
            inputStatus = "Очікування кнопки"
            inputTask = Task { [weak self] in
                for await event in attached.events {
                    guard let self, !Task.isCancelled else { return }
                    if case .select(source: .captouch, timestampMs: _) = event, self.touchActivation {
                        guard Date().timeIntervalSince(self.lastTempleTouch) > 0.8 else { continue }
                        self.lastTempleTouch = Date()
                        self.inputStatus = "Дотик до дужки"
                        self.onTempleTouch?()
                        continue
                    }
                    if case let .capture(press, source, _) = event, source == .captureButton {
                        self.inputStatus = String(describing: press)
                        guard self.captureButtons else { continue }
                        if press == .shortPress {
                            if self.recordingSince != nil { self.stopVideo() } else { await self.captureFromButton(video: false) }
                        } else if press == .hold, self.recordingSince == nil { await self.captureFromButton(video: true) }
                    }
                }
                if !Task.isCancelled { self?.inputStatus = "Потік подій завершено" }
            }
        } catch { inputStatus = error.localizedDescription }
    }
    func updateCaptureButtons() {
        inputTask?.cancel(); inputTask = nil
        if inputs != nil { try? session?.removeInputs() }
        inputs = nil; inputStatus = "Вимкнено"
        if captureButtons || touchActivation, let session, sessionState == .started { attachInputs(session) }
    }
    private func captureFromButton(video: Bool) async {
        guard !pendingButtonCapture, !finishingVideo, sessionState == .started else { return }
        pendingButtonCapture = true
        defer { pendingButtonCapture = false }
        let id = sessionID
        if !video { takePhoto(); return }
        if streamState == .stopped { await startCamera() }
        for _ in 0..<60 {
            guard !Task.isCancelled, sessionID == id, sessionState == .started else { return }
            if streamState == .streaming, frame != nil { break }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard streamState == .streaming, frame != nil else { inputStatus = "Камера не готова"; return }
        startVideo()
    }
    func toggleVideo() {
        if recordingSince != nil { stopVideo(); return }
        Task { await captureFromButton(video: true) }
    }
    func startVideo() {
        guard streamState == .streaming, recordingSince == nil, !finishingVideo, frame != nil else { return }
        onBeforeRecording?()
        recorder.begin()
        recordingSince = Date()
        recordingAudio = false; audioStatus = recordAudio ? "Підключення мікрофона…" : "Без звуку"
        let id = UUID(); recordingID = id
        if captureSounds { captureCue.play(.videoStart) }
        if recordAudio {
            Task {
                if captureSounds { try? await Task.sleep(for: .milliseconds(260)) }
                let allowed = await AVAudioApplication.requestRecordPermission()
                guard recordingID == id, recordingSince != nil else { return }
                if allowed {
                    do { try recorder.startAudio(); recordingAudio = true; audioStatus = "Мікрофон Bluetooth" }
                    catch { audioStatus = "Без звуку: " + error.localizedDescription }
                } else { audioStatus = "Без звуку: немає дозволу" }
            }
        }
    }
    func stopVideo() {
        guard recordingSince != nil else { return }
        recordingID = UUID(); recordingSince = nil; finishingVideo = true
        let hadAudio = recordingAudio
        recorder.stopAudio(); recordingAudio = false
        if !previewEnabled && camera != nil && streamState == .streaming { stopCamera() }
        if captureSounds { captureCue.play(.videoStop) }
        Task {
            defer { finishingVideo = false }
            do {
                let url = try await recorder.finish()
                let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard status == .authorized || status == .limited else {
                    message = "Відео збережено локально: " + url.lastPathComponent; return
                }
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
                }
                try? FileManager.default.removeItem(at: url)
                message = "Відео збережено у Фото." + (hadAudio && !recorder.audioMerged ? " Аудіодоріжку не вдалося додати." : "")
            } catch { message = error.localizedDescription }
        }
    }
    func stopCamera() {
        guard let camera else { return }
        streamState = .stopping
        camera.stream.stop()
    }
    private func resetCamera() {
        stopVideo()
        cameraID = UUID(); cameraTokens.clear()
        camera = nil; frame = nil; streamState = .stopped
    }
    func takePhoto() {
        guard !photoPending, !analyzing, recordingSince == nil, sessionState == .started else { return }
        Task {
            do {
                let data = try await captureStill()
                await savePhoto(data)
            } catch { message = error.localizedDescription }
        }
    }
    func analyzeCamera() async {
        guard !photoPending, !analyzing, recordingSince == nil else { return }
        do {
            let data = try await captureStill(forAnalysis: true)
            guard let image = UIImage(data: data) else { throw RayError.failure("Не вдалося відкрити фото.") }
            await recognize(image)
        } catch { message = error.localizedDescription }
    }
    // Chat capture is transient: no Photo Library or local gallery write.
    func captureForChat(prompt: String = "") async throws -> UIImage {
        if sessionState != .started {
            if session == nil { connect() }
            for _ in 0..<40 {
                try Task.checkCancellation()
                if sessionState == .started { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard sessionState == .started else { throw RayError.failure("Не вдалося підключити окуляри. Перевірте з’єднання.") }
        // A chat request owns a single still capture, never a persistent preview.
        previewEnabled = false
        let detail = ["прочитай","текст","напис","серій","номер","етикет","маркуван","дрібн","штрихкод","read","label"].contains { prompt.lowercased().contains($0) }
        let selected = aiPhotoPreset == "auto" ? (detail ? "detail" : "fast") : aiPhotoPreset
        let data = try await captureStill(forAnalysis: true, analysisPreset: selected)
        try await waitForPhotoStop()
        try Task.checkCancellation()
        defer { stillResult = nil }
        guard let image = UIImage(data: data) else { throw RayError.failure("Не вдалося прочитати знімок.") }
        return image
    }
    private func captureStill(forAnalysis: Bool = false, analysisPreset: String? = nil) async throws -> Data {
        guard let wearables, let session, sessionState == .started, !photoPending, !requestingCamera, recordingSince == nil else {
            throw RayError.failure("Камера зайнята або окуляри не підключені.")
        }
        photoPending = true
        captureStatus = "Підготовка камери…"; captureProgress = nil; captureTransferDetails = ""
        let requestedAt = Date()
        var shutterAt: Date?
        var firstTransferAt: Date?
        var firstTransferBytes: Double = 0
        var lastTransferAt: Date?
        var lastTransferBytes: Double = 0
        var expectedTransferBytes: Double = 0
        let selection = analysisPreset ?? aiPhotoPreset
        let preset = forAnalysis ? (selection == "detail" ? "balanced" : selection == "fast" ? "aiFast" : "aiMedium") : photoPreset
        let id = sessionID
        let token = UUID(); stillID = token; stillResult = nil
        let resumePreview = previewEnabled
        defer {
            stillID = UUID()
            stillResult = nil
            if let stillCamera, sessionID == id && sessionState == .started {
                stillCamera.photo.stop()
            } else {
                photoNeedsStop = false
                stillTokens.clear()
            }
            stillCamera = nil
            photoPending = false; captureProgress = nil; captureStatus = ""; captureTransferDetails = ""
            if resumePreview && previewEnabled && sessionID == id && sessionState == .started {
                Task { try? await Task.sleep(for: .milliseconds(350)); if previewEnabled { await startCamera(askPermission: false) } }
            }
        }
        if try await wearables.checkPermissionStatus(.camera) != .granted {
            guard try await wearables.requestPermission(.camera) == .granted else { throw RayError.failure("Доступ до камери відхилено.") }
        }
        cameraAuthorized = true
        if camera != nil {
            stopCamera()
            for _ in 0..<50 {
                if camera == nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard camera == nil, available, sessionID == id, sessionState == .started else { throw RayError.failure("Не вдалося звільнити камеру.") }
        try await waitForPhotoStop()
        guard sessionID == id, sessionState == .started else { throw RayError.failure("Окуляри відключено.") }
        stillTokens.clear()
        let standalone = try cameraCapability(session)
        stillCamera = standalone
        let photo = standalone.photo
        photo.photoDataPublisher.listen { [weak self] capture in
            let data = capture.imageData
            Task { @MainActor in
                guard let self, self.stillID == token, self.stillResult == nil else { return }
                self.stillResult = .success(data)
            }
        }.store(in: stillTokens)
        photo.errorPublisher.listen { [weak self] error in
            Task { @MainActor in
                guard let self, self.stillID == token, self.stillResult == nil else { return }
                self.stillResult = .failure(error)
            }
        }.store(in: stillTokens)
        photo.transferProgressPublisher.listen { [weak self] progress in
            let received = Double(progress.bytesReceived)
            let total = Double(progress.totalBytes)
            Task { @MainActor in
                guard let self, self.stillID == token, self.stillResult == nil else { return }
                self.captureStatus = "Передавання фото…"
                let now = Date()
                if total > 0 { expectedTransferBytes = total }
                if received > lastTransferBytes {
                    if firstTransferAt == nil { firstTransferAt = now; firstTransferBytes = received }
                    lastTransferAt = now; lastTransferBytes = received
                }
                let seconds = firstTransferAt.map { now.timeIntervalSince($0) } ?? 0
                let size = expectedTransferBytes > 0
                    ? String(format: "%.2f / %.2f МБ", received / 1_000_000, expectedTransferBytes / 1_000_000)
                    : String(format: "%.2f МБ", received / 1_000_000)
                let speed = seconds > 0.2 ? String(format: " · %.2f МБ/с", max(0, received - firstTransferBytes) / seconds / 1_000_000) : ""
                self.captureTransferDetails = size + speed
                if expectedTransferBytes > 0 { self.captureProgress = min(1, max(0, received / expectedTransferBytes)) }
            }
        }.store(in: stillTokens)
        photo.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self, self.sessionID == id else { return }
                if state == .stopped { self.photoNeedsStop = false }
                guard self.stillID == token, self.stillResult == nil else { return }
                if state == .started, shutterAt == nil {
                    shutterAt = Date()
                    self.captureStatus = "Отримання фото…"
                    switch preset {
                    case "full": photo.capturePhoto(resolution: .full, quality: .high)
                    case "fast": photo.capturePhoto(resolution: .medium, quality: .low)
                    case "aiFast": photo.capturePhoto(resolution: .small, quality: .medium)
                    case "aiMedium": photo.capturePhoto(resolution: .medium, quality: .medium)
                    default: photo.capturePhoto(resolution: .large, quality: .medium)
                    }
                    if self.captureSounds { self.captureCue.play(.photo) }
                }
            }
        }.store(in: stillTokens)
        photoNeedsStop = true
        photo.start()
        let waitStarted = Date()
        while true {
            try Task.checkCancellation()
            guard sessionID == id, sessionState == .started else { throw RayError.failure("Окуляри відключено.") }
            if let result = stillResult {
                let data = try result.get()
                if let image = UIImage(data: data), let cg = image.cgImage { lastPhotoSize = "\(cg.width) × \(cg.height)" }
                let elapsed = Date().timeIntervalSince(requestedAt)
                let setup = shutterAt?.timeIntervalSince(requestedAt) ?? 0
                lastCaptureTime = String(format: "%.1f с · підготовка %.1f с · %.2f МБ", elapsed, setup, Double(data.count) / 1_000_000)
                if let first = firstTransferAt, let last = lastTransferAt, last.timeIntervalSince(first) > 0, lastTransferBytes > firstTransferBytes {
                    let seconds = last.timeIntervalSince(first)
                    let speed = (lastTransferBytes - firstTransferBytes) / seconds / 1_000_000
                    lastTransferSpeed = String(format: "%.2f МБ/с · %.1f с", speed, seconds)
                } else { lastTransferSpeed = "Недостатньо даних" }
                return data
            }
            let now = Date()
            if let last = lastTransferAt {
                if now.timeIntervalSince(last) >= 30 {
                    lastTransferSpeed = "Передавання зупинилось"
                    throw RayError.failure(String(format: "Передавання фото зупинилося на 30 с. Отримано %.2f МБ із %.2f МБ.", lastTransferBytes / 1_000_000, expectedTransferBytes / 1_000_000))
                }
            } else if now.timeIntervalSince(shutterAt ?? waitStarted) >= 60 {
                lastTransferSpeed = "Дані не надійшли"
                throw RayError.failure("Фото не почало передаватися протягом 60 с. Перевірте підключення окулярів.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    private func savePhoto(_ data: Data) async {
        do {
            let item = try RayLibrary.saveOriginal(data)
            history.insert(item, at: 0); RayLibrary.persist(history)
        } catch { message = error.localizedDescription }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }

        } catch { message = error.localizedDescription }
    }
    func recognize(_ image: UIImage) async {
        if RayLocalAI.shared.ready {
            guard !analyzing else { return }
            analyzing = true
            defer { analyzing = false }
            do {
                analysis = try await RayLocalAI.shared.answer("Опиши, що видно. Прочитай написи.", image: image)
                remember(image, result: analysis)
                if speakResults { speak(analysis) }
            } catch { message = error.localizedDescription }
            return
        }
        guard !analyzing, let cg = image.cgImage else { return }
        analyzing = true
        defer { analyzing = false }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let text = VNRecognizeTextRequest()
                text.recognitionLevel = .accurate
                let supported = try text.supportedRecognitionLanguages()
                let languages = ["uk-UA", "en-US"].filter { supported.contains($0) }
                if !languages.isEmpty { text.recognitionLanguages = languages }
                let objects = VNClassifyImageRequest()
                try VNImageRequestHandler(cgImage: cg).perform([text, objects])
                let lines = (text.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                let labels = (objects.results ?? []).filter { $0.confidence > 0.2 }.prefix(3).map { $0.identifier }
                return (Array(lines.prefix(12)), Array(labels))
            }.value
            analysis = (result.0.isEmpty ? "Текст не знайдено." : "Текст: " + result.0.joined(separator: "\n")) +
                "\n" + (result.1.isEmpty ? "Об’єкти не визначено." : "Об’єкти (EN): " + result.1.joined(separator: ", "))
            remember(image, result: analysis)
            if speakResults { speak(result.0.isEmpty ? "Текст не знайдено." : result.0.joined(separator: ". ")) }
        } catch { message = error.localizedDescription }
    }
}

import PhotosUI
struct PhotoTestPicker: UIViewControllerRepresentable {
    let completion: (UIImage?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(); config.filter = .images; config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config); picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let completion: (UIImage?) -> Void
        init(_ completion: @escaping (UIImage?) -> Void) { self.completion = completion }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { completion(nil); return }
            provider.loadObject(ofClass: UIImage.self) { [completion] object, _ in
                DispatchQueue.main.async { completion(object as? UIImage) }
            }
        }
    }
}

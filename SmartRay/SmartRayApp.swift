import SwiftUI
import MWDATCore
import MWDATCamera
import UIKit
import Photos
import Vision
import AVFoundation

@main
struct SmartRayApp: App {
    private let setupError: String?
    init() {
        do { try Wearables.configure(); setupError = nil }
        catch { setupError = error.localizedDescription }
    }
    var body: some Scene {
        WindowGroup {
            if let setupError {
                ContentUnavailableView("Помилка SDK", systemImage: "exclamationmark.triangle", description: Text(setupError))
            } else {
                Dashboard()
            }
        }
    }
}

@MainActor
final class GlassesModel: ObservableObject {
    @Published var registered = false
    @Published var available = false
    @Published var sessionState: DeviceSessionState = .idle
    @Published var streamState: StreamState = .stopped
    @Published var frame: UIImage?
    @Published var message = ""
    @Published var analysis = ""
    @Published var analyzing = false
    @Published var photoPending = false
    @Published var requestingCamera = false
    private let wearables = Wearables.shared
    private lazy var selector = AutoDeviceSelector(wearables: wearables)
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
        if state == "camera" || state == "analysis" {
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
        if state == "analysis" {
            frame = nil
            streamState = .stopped
            analysis = "Текст: SmartRay — тестовий кадр\nОб’єкти (EN): test image"
        }
    }
    #endif

    func monitorRegistration() async {
        for await state in wearables.registrationStateStream() {
            registered = state == .registered
        }
    }
    func monitorDevices() async {
        for await id in selector.activeDeviceStream() { available = id != nil }
    }
    func register() async {
        do { try await wearables.startRegistration() }
        catch { message = error.localizedDescription }
    }
    func handle(_ url: URL) async {
        guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else { return }
        do { _ = try await wearables.handleUrl(url) }
        catch { message = error.localizedDescription }
    }
    func connect() {
        guard registered, session == nil else { return }
        let id = UUID(); sessionID = id
        do {
            let newSession = try wearables.createSession(deviceSelector: selector)
            session = newSession
            newSession.statePublisher.listen { [weak self] state in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.sessionState = state
                    if state == .stopped {
                        self.resetCamera()
                        self.sessionTokens.clear()
                        self.session = nil
                    }
                }
            }.store(in: sessionTokens)
            newSession.errorPublisher.listen { [weak self] error in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.message = error.localizedDescription
                }
            }.store(in: sessionTokens)
            sessionState = .starting
            try newSession.start()
        } catch {
            sessionTokens.clear(); session = nil; sessionState = .idle
            message = error.localizedDescription
        }
    }
    func disconnect() {
        guard let session else { return }
        sessionState = .stopping
        session.stop()
    }
    func resume() { session?.resume() }
    func startCamera() async {
        guard let session, sessionState == .started, camera == nil, !requestingCamera else { return }
        requestingCamera = true
        defer { requestingCamera = false }
        let id = sessionID
        do {
            if try await wearables.checkPermissionStatus(.camera) != .granted {
                guard try await wearables.requestPermission(.camera) == .granted else {
                    message = "Доступ до камери відхилено."; return
                }
            }
            guard sessionID == id, sessionState == .started, camera == nil else { return }
            let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
            guard let newCamera = try session.addCamera(config: config) else {
                message = "Камера недоступна."; return
            }
            camera = newCamera
            let token = UUID(); cameraID = token
            let stream = newCamera.stream
            stream.videoFramePublisher.listen { [weak self] value in
                guard let image = value.makeUIImage() else { return }
                Task { @MainActor in
                    guard let self, self.cameraID == token else { return }
                    self.frame = image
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
                    self.message = error.localizedDescription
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
        } catch { message = error.localizedDescription }
    }
    func stopCamera() {
        guard let camera else { return }
        streamState = .stopping
        camera.stop()
    }
    private func resetCamera() {
        cameraID = UUID(); cameraTokens.clear()
        camera = nil; frame = nil; photoPending = false; streamState = .stopped
    }
    func takePhoto() {
        guard let camera, streamState == .streaming, !photoPending else { return }
        photoPending = camera.stream.capturePhoto(format: .jpeg)
        if !photoPending { message = "Не вдалося розпочати зйомку."; return }
        let id = UUID(); photoID = id
        Task {
            try? await Task.sleep(for: .seconds(15))
            if photoID == id && photoPending {
                photoPending = false
                message = "Фото не надійшло. Спробуйте ще раз."
            }
        }
    }
    private func savePhoto(_ data: Data) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            message = "Немає дозволу зберігати фото."; return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            message = "Фото збережено."
        } catch { message = error.localizedDescription }
    }
    func recognize(_ image: UIImage) async {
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
            let utterance = AVSpeechUtterance(string: result.0.isEmpty ? "Текст не знайдено." : result.0.joined(separator: ". "))
            utterance.voice = AVSpeechSynthesisVoice(language: "uk-UA")
            speaker.stopSpeaking(at: .immediate)
            speaker.speak(utterance)
        } catch { message = error.localizedDescription }
    }
}

struct Dashboard: View {
    @StateObject private var model = GlassesModel()
    @State private var showPermission = false
    @State private var testImage: UIImage?
    @State private var showPicker = false
    private var screenshotMode: String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--screenshot"), args.indices.contains(i + 1) { return args[i + 1] }
        #endif
        return nil
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Image(systemName: "eyeglasses").font(.system(size: 40))
                        VStack(alignment: .leading) {
                            Text("Ray-Ban Meta").font(.title2.bold())
                            Text(model.available ? "Окуляри доступні" : "Очікування окулярів").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Circle().fill(model.available ? Color.green : Color.gray).frame(width: 10, height: 10)
                    }
                    GroupBox("Підключення") {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(model.registered ? "Зареєстровано в Meta AI" : "Потрібна реєстрація в Meta AI")
                            Text("Сесія: " + String(describing: model.sessionState)).font(.caption)
                            if !model.registered {
                                Button("Зареєструвати") { Task { await model.register() } }
                            }
                            if model.sessionState == .idle || model.sessionState == .stopped {
                                Button("Підключити окуляри") { model.connect() }.disabled(!model.registered || !model.available)
                            } else {
                                Button("Відключити") { model.disconnect() }.disabled(model.sessionState == .stopping)
                            }
                            if model.sessionState == .paused { Button("Відновити") { model.resume() } }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GroupBox("Камера") {
                        VStack(spacing: 12) {
                            if let frame = model.frame {
                                Image(uiImage: frame).resizable().scaledToFit().frame(maxHeight: 380).clipShape(RoundedRectangle(cornerRadius: 12))
                            } else {
                                Image(systemName: "video.slash").font(.largeTitle).frame(height: 130)
                            }
                            Text(String(describing: model.streamState)).font(.caption).foregroundStyle(.secondary)
                            if model.streamState == .stopped {
                                Button("Увімкнути камеру") { showPermission = true }
                                    .disabled(model.sessionState != .started || model.requestingCamera)
                            } else {
                                Button("Вимкнути камеру") { model.stopCamera() }.disabled(model.streamState == .stopping)
                            }
                            HStack {
                                Button("Фото", systemImage: "camera") { model.takePhoto() }
                                    .disabled(model.streamState != .streaming || model.photoPending)
                                Spacer()
                                Button("Що я бачу?", systemImage: "sparkle.magnifyingglass") {
                                    if let frame = model.frame { Task { await model.recognize(frame) } }
                                }.disabled(model.streamState != .streaming || model.frame == nil || model.analyzing)
                            }
                        }.frame(maxWidth: .infinity)
                    }
                    GroupBox("Локальний аналіз") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Apple Vision · без API-ключа").font(.caption).foregroundStyle(.secondary)
                            Button("Перевірити на фото з iPhone") { showPicker = true }
                            if model.analyzing { ProgressView() }
                            if !model.analysis.isEmpty { Text(model.analysis).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !model.message.isEmpty { Text(model.message).font(.footnote).textSelection(.enabled) }
                }.padding()
            }
            .navigationTitle("SmartRay")
            .buttonStyle(.bordered)
            .task { if screenshotMode == nil { await model.monitorRegistration() } }
            .task { if screenshotMode == nil { await model.monitorDevices() } }
            .onAppear {
                #if DEBUG
                if let state = screenshotMode {
                    model.prepareScreenshot(state)
                    if state == "permission" { showPermission = true }
                    if state == "picker" { showPicker = true }
                }
                #endif
            }
            .onOpenURL { url in Task { await model.handle(url) } }
            .confirmationDialog("Доступ до камери може відкрити Meta AI", isPresented: $showPermission) {
                Button("Продовжити") { Task { await model.startCamera() } }
                Button("Скасувати", role: .cancel) {}
            }
            .sheet(isPresented: $showPicker) {
                PhotoTestPicker { image in
                    if let image { Task { await model.recognize(image) } }
                    showPicker = false
                }
            }
        }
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

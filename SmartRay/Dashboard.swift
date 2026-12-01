import SwiftUI
import UIKit
import MessageUI
import AVFoundation
import ImageIO
import MWDATCore
import MWDATCamera

struct RayEntry: Identifiable, Codable, Hashable {
    let id: UUID
    let date: Date
    let result: String
    var image: UIImage? { UIImage(contentsOfFile: RayLibrary.folder.appendingPathComponent(id.uuidString + ".jpg").path) }
    var thumbnail: UIImage? {
        let url = RayLibrary.folder.appendingPathComponent(id.uuidString + ".jpg")
        if let cached = RayLibrary.thumbnails.object(forKey: id.uuidString as NSString) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 400
              ] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        RayLibrary.thumbnails.setObject(image, forKey: id.uuidString as NSString)
        return image
    }
}
enum RayLibrary {
    static let thumbnails = NSCache<NSString, UIImage>()
    static var folder: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SmartRayLibrary", isDirectory: true) }
    static var index: URL { folder.appendingPathComponent("index.json") }
    static func load() -> [RayEntry] {
        guard let data = try? Data(contentsOf: index) else { return [] }
        return (try? JSONDecoder().decode([RayEntry].self, from: data)) ?? []
    }
    static func save(_ image: UIImage, result: String) throws -> RayEntry {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let item = RayEntry(id: UUID(), date: Date(), result: result)
        guard let data = image.jpegData(compressionQuality: 0.9) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: folder.appendingPathComponent(item.id.uuidString + ".jpg"), options: .atomic)
        return item
    }
    static func saveOriginal(_ data: Data) throws -> RayEntry {
        guard UIImage(data: data) != nil else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let item = RayEntry(id: UUID(), date: Date(), result: "")
        try data.write(to: folder.appendingPathComponent(item.id.uuidString + ".jpg"), options: .atomic)
        return item
    }
    static func persist(_ entries: [RayEntry]) {
        do { try JSONEncoder().encode(entries).write(to: index, options: .atomic) }
        catch { NSLog("SmartRay gallery index: %@", error.localizedDescription) }
    }
    static func remove(_ item: RayEntry) {
        thumbnails.removeObject(forKey: item.id.uuidString as NSString)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(item.id.uuidString + ".jpg"))
    }
}

private let rayBlue = Color(red: 0.12, green: 0.43, blue: 0.96)

struct Dashboard: View {
    @StateObject private var model = GlassesModel()
    @StateObject private var live = RayLive()
    @ObservedObject private var localAI = RayLocalAI.shared
    @ObservedObject private var actions = RayActions.shared
    @ObservedObject private var spotify = RaySpotify.shared
    @State private var systemCommandStatus = ""
    @State private var shortcutName = ""
    @State private var contactAlias = ""
    @State private var contactName = ""
    @State private var confirmRemoveModels = false
    @StateObject private var location = RayLocation()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("rayUseGPU") private var useGPU = true
    @AppStorage("webSearch") private var webSearch = true
    @AppStorage("shareCity") private var shareCity = false
    @State private var azureKey = ""
    @State private var azureStatus = ""
    @AppStorage("azureSpeechRegion") private var azureRegion = ""
    @AppStorage("azureSpeechVoice") private var azureVoice = "female"
    @AppStorage("supertonicVoice") private var supertonicVoice = "F1"
    @State private var downloadingVoice = false
    @State private var voiceDownloadStatus = ""
    @State private var tavilyKey = ""
    @State private var tavilyStatus = ""
    @AppStorage("liveWake") private var liveWake = true
    @AppStorage("liveVision") private var liveVision = true
    @AppStorage("raySpeechStress") private var speechStress = true
    @AppStorage("liveConsent") private var liveConsent = false
    @State private var confirmLive = false
    @State private var wakeAfterConsent = false
    @State private var chatStartTask: Task<Void, Never>?
    @State private var didStartAssistant = false
    @State private var showSettings = false
    @State private var showTranscript = false
    @State private var showChatActions = false
    @State private var confirmClearHistory = false
    @State private var confirmClearChat = false
    @State private var requestToDelete: RayEntry?
    @FocusState private var keyboardFocused: Bool
    @State private var showPicker = false
    @State private var question = ""
    @State private var fullScreenCamera = false
    @State private var selected: RayEntry?
    private var screenshotMode: String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--screenshot"), args.indices.contains(i + 1) { return args[i + 1] }
        #endif
        return nil
    }
    var body: some View {
        dashboardDialogs
    }
    private var dashboardTabs: some View {
        chat
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                settings.navigationTitle("Налаштування")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") { showSettings = false }
                        }
                    }
            }
            .preferredColorScheme(.light)
        }
        .onChange(of: model.available) { _, available in
            if available && model.registered && model.touchActivation && model.sessionState == .idle { model.connect() }
        }
        .onChange(of: model.registered) { _, registered in
            if registered && model.available && model.touchActivation && model.sessionState == .idle { model.connect() }
        }
        .onChange(of: liveWake) { _, enabled in
            guard screenshotMode == nil else { return }
            if enabled {
                if live.active && !live.armed { live.shutdown() }
                if !live.armed { startChat(waitForWake: true) }
            } else if live.armed {
                chatStartTask?.cancel(); chatStartTask = nil
                live.shutdown()
            }
        }
        .tint(rayBlue)
        .preferredColorScheme(.light)
        .task(id: model.sdkReady) { if screenshotMode == nil && model.sdkReady { await model.monitorRegistration() } }
        .task(id: model.sdkReady) { if screenshotMode == nil && model.sdkReady { await model.monitorDevices() } }
        .task(id: model.sdkReady) { if screenshotMode == nil && model.sdkReady { await model.monitorBattery() } }
        .onOpenURL { url in Task { await model.handle(url) } }
        .onChange(of: scenePhase) { _, phase in
            localAI.foregroundChanged(phase == .active)
            if phase != .active { live.persistChat() }
            if phase == .active && shareCity && screenshotMode == nil { location.refresh() }
        }
        .onChange(of: shareCity) { _, enabled in
            if enabled { location.refresh() } else { location.clear() }
        }
        .onAppear {
            azureKey = RayAzureVoice.key() ?? ""
            tavilyKey = RayTavily.key() ?? ""
            if shareCity && screenshotMode == nil { location.refresh() }
            model.onBeforeRecording = { if live.active || live.armed { live.shutdown() } }
            live.onPhotoCommand = { model.takePhoto() }
            live.onVideoCommand = { model.toggleVideo() }
            model.onTempleTouch = {
                guard model.touchActivation, liveConsent, localAI.ready, model.recordingSince == nil, !model.finishingVideo else { return }
                Task { await live.activateFromTemple(frame: { prompt in guard liveVision else { return nil }; return try await model.captureForChat(prompt: prompt) }) }
            }
            if screenshotMode == nil && !didStartAssistant {
                didStartAssistant = true
                if model.available && model.registered && model.touchActivation && model.sessionState == .idle { model.connect() }
                if liveConsent && localAI.ready { startChat(waitForWake: liveWake) }
            }
            #if DEBUG
            if let state = screenshotMode {
                model.prepareScreenshot(state)
                showTranscript = state == "chat"
                showSettings = state == "settings"
            }
            #endif
        }
    }
    private var dashboardDialogs: some View {
        dashboardTabs
        .confirmationDialog("Увімкнути голосового асистента?", isPresented: $confirmLive, titleVisibility: .visible) {
            Button("Увімкнути") {
                liveConsent = true
                startChat(waitForWake: wakeAfterConsent)
            }
            Button("Скасувати", role: .cancel) {}
        } message: { Text("Голос і фотографії обробляються локально на iPhone. Якщо ввімкнено пошук, пошукові слова та розпізнані ознаки предмета передаються пошуковому сервісу.") }
        .confirmationDialog("Видалити локальні моделі?", isPresented: $confirmRemoveModels, titleVisibility: .visible) {
            Button("Видалити", role: .destructive) { localAI.removeModels() }
            Button("Скасувати", role: .cancel) {}
        } message: { Text("Історія чату залишиться. Для наступних запитів потрібно буде завантажити моделі знову.") }
        .confirmationDialog("Очистити чат?", isPresented: $confirmClearChat, titleVisibility: .visible) {
            Button("Очистити", role: .destructive) { live.shutdown(); live.clearChat() }
            Button("Скасувати", role: .cancel) {}
        } message: { Text("Поточну голосову сесію буде завершено, локальні репліки видалено.") }
        .confirmationDialog("Очистити історію запитів?", isPresented: $confirmClearHistory, titleVisibility: .visible) {
            Button("Очистити всю історію", role: .destructive) { model.clearRequestHistory() }
            Button("Скасувати", role: .cancel) {}
        } message: { Text("Результати аналізу буде видалено. Фотографії залишаться в галереї.") }
        .confirmationDialog("Видалити цей запит?", isPresented: Binding(get: { requestToDelete != nil }, set: { if !$0 { requestToDelete = nil } }), titleVisibility: .visible, presenting: requestToDelete) { item in
            Button("Видалити запит", role: .destructive) {
                model.removeRequest(item)
                requestToDelete = nil
            }
            Button("Скасувати", role: .cancel) { requestToDelete = nil }
        } message: { _ in Text("Фото залишиться в галереї.") }
        .sheet(isPresented: $showPicker) {
            PhotoTestPicker { image in
                showPicker = false
                if let image { Task { await model.recognize(image) } }
            }
        }
        .sheet(item: $selected) { item in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let image = item.image {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 440)
                                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                                .frame(maxWidth: .infinity)
                        }
                        Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.subheadline).foregroundStyle(.secondary)
                        if !item.result.isEmpty {
                            Text(item.result).textSelection(.enabled)
                            Button("Озвучити", systemImage: "speaker.wave.2") { model.speak(item.result) }
                                .buttonStyle(.bordered)
                        } else {
                            Button("Аналізувати", systemImage: "sparkles") {
                                if let image = item.image { selected = nil; Task { await model.recognize(image) } }
                            }.buttonStyle(.borderedProminent)
                        }
                    }.padding(20)
                }.navigationTitle("Знімок").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Закрити") { selected = nil } }
                        ToolbarItem(placement: .primaryAction) { Button(role: .destructive) { model.remove(item); selected = nil } label: { Image(systemName: "trash") } }
                    }
            }
        }
        .onChange(of: model.captureButtons) { _, _ in model.updateCaptureButtons() }
        .onChange(of: model.touchActivation) { _, enabled in
            model.updateCaptureButtons()
            if enabled {
                if !liveConsent { wakeAfterConsent = liveWake; confirmLive = true }
                else { Task { _ = await AVAudioApplication.requestRecordPermission() } }
                if model.available && model.sessionState == .idle { model.connect() }
            }
        }
        .sheet(item: $actions.messageDraft) { draft in
            RayMessageComposer(draft: draft) { result in
                actions.messageDraft = nil
                systemCommandStatus = result == .sent ? "Повідомлення надіслано" : result == .failed ? "Помилка надсилання" : "Надсилання скасовано"
            }
        }
        .fullScreenCover(isPresented: $fullScreenCamera) { cameraFullscreen }
        .alert("SmartRay", isPresented: Binding(get: { !model.message.isEmpty }, set: { if !$0 { model.message = "" } })) {
            Button("OK") { model.message = "" }
        } message: { Text(model.message) }
    }

    private var cameraFullscreen: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let frame = model.frame {
                Image(uiImage: frame).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Label("Очікування відеопотоку", systemImage: "video.slash")
                    .foregroundStyle(.white)
            }
            VStack {
                HStack {
                    if streaming {
                        Label("LIVE", systemImage: "circle.fill").font(.caption.bold()).foregroundStyle(.red)
                            .padding(10).background(.black.opacity(0.6), in: Capsule())
                    }
                    Spacer()
                    Button { fullScreenCamera = false } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 48, height: 48)
                            .background(.black.opacity(0.6), in: Circle())
                    }.accessibilityLabel("Вийти з повноекранного режиму")
                }
                Spacer()
                if let start = model.recordingSince { Text(start, style: .timer).monospacedDigit().foregroundStyle(.red) }
                HStack(spacing: 30) {
                Button { model.takePhoto() } label: {
                    ZStack {
                        Circle().strokeBorder(.white, lineWidth: 3).frame(width: 70, height: 70)
                        Circle().fill(.white).frame(width: 56, height: 56)
                        if model.photoPending { ProgressView().tint(.black) }
                    }
                }.disabled(!streaming || model.photoPending || model.recordingSince != nil).accessibilityLabel("Зробити фото")
                Button { model.toggleVideo() } label: {
                    Image(systemName: model.recordingSince == nil ? "record.circle" : "stop.circle.fill").font(.system(size: 60)).foregroundStyle(.red)
                }.disabled(!streaming || model.finishingVideo).accessibilityLabel("Запис відео")
                }
            }.padding(16).foregroundStyle(.white).buttonStyle(.plain)
        }
        .persistentSystemOverlays(.hidden)
        .onChange(of: model.streamState) { _, state in
            if state == .stopped { fullScreenCamera = false }
        }
    }

    private var connected: Bool { model.sessionState == .started }
    private var streaming: Bool { model.streamState == .streaming }
    private var status: String {
        if connected { return "Підключено" }
        if model.sessionState == .paused { return "На паузі" }
        if model.sessionState == .starting { return "Підключення…" }
        if model.sessionState == .stopping { return "Відключення…" }
        if model.sdkError != nil { return "SDK недоступний" }
        return model.available ? "Готові до підключення" : "Окуляри не підключені"
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 15) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Ray-Ban Meta").font(.title2.weight(.semibold))
                            Text("Wayfarer · Gen 2").font(.subheadline).foregroundStyle(.secondary)
                            HStack(spacing: 5) {
                                Image(systemName: model.glassesBattery.map { $0 <= 20 ? "battery.25percent" : $0 <= 50 ? "battery.50percent" : $0 <= 75 ? "battery.75percent" : "battery.100percent" } ?? "battery.0percent")
                                Text(model.glassesBattery.map { "\($0)%" } ?? "—")
                                    .monospacedDigit()
                            }.font(.caption.weight(.medium))
                             .foregroundStyle(model.glassesBattery.map { $0 <= 20 ? Color.red : Color.green } ?? Color.secondary)
                             .accessibilityLabel("Заряд окулярів")
                            HStack(spacing: 6) {
                                Circle().fill(connected ? Color.green : Color.secondary).frame(width: 8, height: 8)
                                Text(status).font(.caption.weight(.medium))
                            }.padding(.horizontal, 10).padding(.vertical, 7).background(.thinMaterial, in: Capsule())
                        }
                        Spacer()
                        Image("WayfarerGen2")
                            .resizable().scaledToFit()
                            .frame(width: 116, height: 76)
                            .background(.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .accessibilityLabel("Ray-Ban Meta Wayfarer Gen 2")
                    }
                    if let error = model.sdkError {
                        Label("Локальний режим доступний. Підключення окулярів тимчасово недоступне.", systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.secondary)
                        primary("Повторити ініціалізацію", icon: "arrow.clockwise") { model.configureSDK() }
                        Button("Деталі помилки") { model.message = error }.font(.footnote)
                    } else if !model.registered {
                        primary("Налаштувати окуляри", icon: "link") { Task { await model.register() } }
                    } else if connected {
                        Button("Відключити", systemImage: "link.badge.minus") { model.disconnect() }.buttonStyle(.bordered)
                    } else if model.sessionState == .paused {
                        primary("Відновити", icon: "play.fill") { model.resume() }
                    } else {
                        primary("Підключити", icon: "link") { model.connect() }
                            .disabled(!model.available || model.sessionState == .starting || model.sessionState == .stopping)
                    }
                }.rayCard()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Мій погляд").font(.headline)
                        Spacer()
                        if streaming { Label("LIVE", systemImage: "circle.fill").font(.caption2.bold()).foregroundStyle(.red) }
                        else { Text("Камера").font(.caption).foregroundStyle(.secondary) }
                    }
                    ZStack {
                        RoundedRectangle(cornerRadius: 22).fill(Color(red: 0.10, green: 0.13, blue: 0.19))
                        if let frame = model.frame {
                            Image(uiImage: frame).resizable().scaledToFit().frame(maxHeight: 320)
                                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        } else {
                            VStack(spacing: 10) {
                                Image(systemName: "viewfinder").font(.system(size: 42, weight: .ultraLight))
                                Text("Світ твоїми очима").font(.headline)
                                Text("Зображення з камери окулярів").font(.caption).foregroundStyle(.white.opacity(0.7))
                            }.foregroundStyle(.white).padding(24)
                        }
                    }.frame(minHeight: 186).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            if streaming {
                                Button { fullScreenCamera = true } label: {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(.white).frame(width: 44, height: 44)
                                        .background(.black.opacity(0.5), in: Circle())
                                }.buttonStyle(.plain).padding(10)
                                    .accessibilityLabel("На весь екран")
                            }
                        }
                    if !model.cameraAuthorized {
                        primary("Надати доступ до камери", icon: "camera.badge.ellipsis") {
                            Task { await model.authorizeCamera() }
                        }.disabled(!connected || model.requestingCamera)
                    } else {
                        Label("Доступ до камери надано", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    primary(model.previewEnabled ? "Призупинити трансляцію" : "Почати трансляцію", icon: model.previewEnabled ? "pause.fill" : "play.fill") {
                        model.setPreview(!model.previewEnabled)
                    }
                        .disabled(!connected || model.requestingCamera || model.photoPending || model.recordingSince != nil)
                    if model.photoPending {
                        if let progress = model.captureProgress {
                            ProgressView(value: progress) {
                                HStack { Text(model.captureStatus); Spacer(); Text(progress.formatted(.percent.precision(.fractionLength(0)))) }
                                if !model.captureTransferDetails.isEmpty { Text(model.captureTransferDetails).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                            }.font(.caption)
                        } else { ProgressView(model.captureStatus).font(.caption) }
                    }

                    if let start = model.recordingSince { HStack { Text(start, style: .timer).monospacedDigit().foregroundStyle(.red); Text(model.audioStatus).font(.caption).foregroundStyle(.secondary) } }
                    HStack(spacing: 8) {
                        quick("Фото", icon: "camera") { model.takePhoto() }.disabled(!connected || model.photoPending || model.requestingCamera || model.recordingSince != nil || model.analyzing)
                        quick("Аналіз", icon: "viewfinder") { analyzeFrame() }.disabled(!connected || model.photoPending || model.requestingCamera || model.analyzing || model.recordingSince != nil)
                        quick(model.recordingSince == nil ? "Відео" : "Стоп", icon: model.recordingSince == nil ? "record.circle" : "stop.circle") { model.toggleVideo() }.disabled(!connected || model.finishingVideo || model.photoPending || model.requestingCamera || model.analyzing)
                    }
                }.rayCard()
                recentGallery
            }.padding(20)
        }.background(Color(uiColor: .systemGroupedBackground))
    }

    private var recentGallery: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Галерея").font(.headline)
                Spacer()
                Button("Більше") { selected = model.history.first }.font(.subheadline)
            }
            if model.history.isEmpty {
                Text("Тут з’являться останні фото").font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 76)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(Array(model.history.prefix(3))) { item in
                        Button { selected = item } label: {
                            GeometryReader { geo in
                                if let image = item.thumbnail {
                                    Image(uiImage: image).resizable().scaledToFill()
                                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                                } else {
                                    Color.secondary.opacity(0.15).overlay(Image(systemName: "photo"))
                                }
                            }.aspectRatio(1, contentMode: .fit)
                             .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }.rayCard()
    }

    private var vision: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 15) {
                    Button { if connected { analyzeFrame() } else { showPicker = true } } label: {
                        ZStack {
                            Circle().fill(rayBlue.opacity(0.10)).frame(width: 150, height: 150)
                            Circle().fill(rayBlue.opacity(0.15)).frame(width: 128, height: 128)
                            Circle().fill(LinearGradient(colors: [Color.cyan, rayBlue, Color.indigo], startPoint: .topLeading, endPoint: .bottomTrailing)).frame(width: 104, height: 104)
                                .shadow(color: rayBlue.opacity(0.35), radius: 20, y: 8)
                            if model.analyzing { ProgressView().tint(.white) }
                            else { Image(systemName: "sparkles").font(.system(size: 42, weight: .light)).foregroundStyle(.white) }
                        }
                    }.buttonStyle(.plain).disabled(model.analyzing).accessibilityLabel("Почати аналіз")
                    Text("Що я бачу?").font(.title2.bold())
                    Text(connected ? "Торкнись, щоб зробити фото й проаналізувати його без трансляції." : "Підключи окуляри або вибери фото для аналізу.").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Label("Локальний AI · CPU", systemImage: "cpu").font(.caption).foregroundStyle(.secondary)
                    Button("Вибрати фото", systemImage: "photo") { showPicker = true }.buttonStyle(.bordered)
                }.frame(maxWidth: .infinity).rayCard()
                if !model.analysis.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Label("Результат", systemImage: "sparkles").font(.headline)
                        Text(model.analysis).textSelection(.enabled)
                        Button("Озвучити відповідь", systemImage: "speaker.wave.2") { model.speak(model.analysis) }.buttonStyle(.bordered)
                    }.frame(maxWidth: .infinity, alignment: .leading).rayCard()
                }
                if model.history.contains(where: { !$0.result.isEmpty }) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Історія запитів").font(.headline)
                            Spacer()
                            Button(role: .destructive) { confirmClearHistory = true } label: {
                                Text("Очистити").font(.subheadline)
                            }.disabled(model.analyzing || model.photoPending)
                        }
                        ForEach(model.history.filter { !$0.result.isEmpty }) { item in
                            HStack(spacing: 10) {
                            Button { selected = item } label: {
                                HStack {
                                    Image(systemName: "text.viewfinder").foregroundStyle(rayBlue)
                                    VStack(alignment: .leading) {
                                        Text(item.result).lineLimit(2).foregroundStyle(.primary)
                                        Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.plain)
                            Button(role: .destructive) { requestToDelete = item } label: {
                                Image(systemName: "trash").font(.body)
                                    .foregroundStyle(.red).frame(width: 40, height: 44)
                            }.buttonStyle(.plain)
                                .accessibilityLabel("Видалити запит")
                                .disabled(model.analyzing || model.photoPending)
                            }
                            if item.id != model.history.last(where: { !$0.result.isEmpty })?.id { Divider() }
                        }
                    }.rayCard()
                }
            }.padding(20)
        }.background(Color(uiColor: .systemGroupedBackground))
    }

    private func startChat(waitForWake: Bool = false) {
        guard model.recordingSince == nil, !model.finishingVideo, !live.isProcessing else { return }
        guard liveConsent else { wakeAfterConsent = waitForWake; confirmLive = true; return }
        guard !live.active && !live.starting, !(waitForWake && live.armed) else { return }
        chatStartTask?.cancel()
        chatStartTask = Task {
            if waitForWake {
                await live.enable(wake: true, frame: { prompt in guard liveVision else { return nil }; return try await model.captureForChat(prompt: prompt) })
            } else {
                await live.startConversation(frame: { prompt in guard liveVision else { return nil }; return try await model.captureForChat(prompt: prompt) })
            }
        }
    }

    private var chat: some View {
        VStack(spacing: 0) {
            chatHeader
            if !actions.pendingLabel.isEmpty {
                HStack {
                    Text(actions.pendingLabel).font(.caption).lineLimit(3)
                    Spacer()
                    Button("Підтвердити") { Task { systemCommandStatus = await actions.openPending() } }
                        .buttonStyle(.borderedProminent)
                    Button { actions.cancelPending() } label: { Image(systemName: "xmark.circle") }
                }.padding(12)
            }
            if !systemCommandStatus.isEmpty {
                Text(systemCommandStatus).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            }
            if showTranscript {
                chatTranscript
                chatComposer
            } else {
                voiceStage
            }
            if !keyboardFocused { chatControls }
        }
        .background(Color.white.ignoresSafeArea())
        .foregroundStyle(Color.black)
        .animation(.easeInOut(duration: 0.25), value: showTranscript)
    }

    private var chatHeader: some View {
        HStack(spacing: 12) {
            Menu {
                if !model.sdkReady {
                    Button("Повторити ініціалізацію") { model.configureSDK() }
                } else if !model.registered {
                    Button("Зареєструвати окуляри") { Task { await model.register() } }
                } else if connected {
                    Button("Відключити", role: .destructive) { model.disconnect() }
                } else if model.sessionState == .paused {
                    Button("Відновити") { model.resume() }
                } else {
                    Button("Підключити окуляри") { model.connect() }
                        .disabled(!model.available || model.sessionState == .starting || model.sessionState == .stopping)
                }
                Text(status)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "eyeglasses").font(.system(size: 21, weight: .medium))
                    Circle().fill(connected ? Color.green : Color.gray).frame(width: 6, height: 6)
                    if let battery = model.glassesBattery {
                        Text("\(battery)%").font(.caption.monospacedDigit())
                    }
                }.padding(.horizontal, 10).frame(height: 44)
                    .background(Color.black.opacity(0.045), in: Capsule())
            }.accessibilityLabel("Окуляри: " + status)
            Spacer(minLength: 4)
            Text("SmartRay").font(.system(size: 19, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Button {
                keyboardFocused = false
                showSettings = true
            } label: {
                Image(systemName: "gearshape").font(.system(size: 20, weight: .medium))
                    .frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("Налаштування")
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
    }

    private var voiceStage: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 16) {
                    Spacer(minLength: 0)
                    RayWaveOrb(
                        mode: live.speechPaused ? .idle : live.speaking ? .speaking : live.isProcessing || live.starting ? .thinking : live.active ? .listening : live.armed ? .standby : .idle,
                        level: live.microphoneLevel
                    )
                    .frame(width: min(geo.size.width * 0.69, 280), height: min(geo.size.width * 0.69, 280))
                    .accessibilityHidden(true)
                    Text(live.speaking ? (live.speechPaused ? "Пауза" : "Рей відповідає") : live.isProcessing || live.starting ? "Рей працює" : live.active ? "Рей слухає" : live.armed ? "Привіт, Рей" : "Чим можу допомогти?")
                        .font(.system(.title2, design: .rounded, weight: .semibold))
                        .multilineTextAlignment(.center)
                    Text(live.status)
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if !localAI.ready {
                        Button {
                            showSettings = true
                        } label: {
                            Label("Налаштувати локальний AI", systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.medium))
                        }.buttonStyle(.bordered)
                    }
                    if let last = live.messages.last {
                        Text(last.text.components(separatedBy: "\n\nДжерела:\n").first ?? last.text)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: max(0, geo.size.height))
                .padding(.horizontal, 18)
            }.scrollIndicators(.hidden)
        }
    }

    private var chatTranscript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if live.messages.isEmpty {
                        Text("Говори або напиши запитання.").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                    ForEach(live.messages) { message in
                        HStack(alignment: .top) {
                            if message.user { Spacer(minLength: 40) }
                            VStack(alignment: .leading, spacing: 8) {
                                if message.user {
                                    Text(message.text).foregroundStyle(.white).textSelection(.enabled)
                                } else {
                                    chatReply(message.text)
                                }
                            }
                            .padding(.horizontal, 14).padding(.vertical, 11)
                            .background(message.user ? rayBlue : Color.black.opacity(0.045), in: RoundedRectangle(cornerRadius: 20))
                            if !message.user { Spacer(minLength: 40) }
                        }.id(message.id)
                            .contextMenu {
                                Button("Копіювати", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
                                Button("Видалити", systemImage: "trash", role: .destructive) { live.deleteMessage(message.id) }
                            }
                    }
                    if live.isProcessing && !live.speaking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(live.status).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }.padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: live.messages) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
            .onChange(of: keyboardFocused) { _, focused in
                if focused { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .onAppear { proxy.scrollTo("chat-bottom", anchor: .bottom) }
        }
    }

    private var chatComposer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Запитай Рей…", text: $question, axis: .vertical)
                .lineLimit(1...5)
                .focused($keyboardFocused)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(Color.black.opacity(0.045), in: RoundedRectangle(cornerRadius: 24))
            Button { sendChatText() } label: {
                Image(systemName: "arrow.up").font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 44, height: 44)
                    .background(canSendPrompt ? Color.black : Color.gray.opacity(0.45), in: Circle())
            }.buttonStyle(.plain).disabled(!canSendPrompt).accessibilityLabel("Надіслати")
        }.padding(.horizontal, 16).padding(.vertical, 6)
    }

    private var canSendPrompt: Bool {
        live.canSendText && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && model.recordingSince == nil && !model.finishingVideo
    }

    private func control(_ icon: String, label: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: prominent ? 24 : 19, weight: .medium))
                .foregroundStyle(prominent ? Color.white : Color.black)
                .frame(width: prominent ? 66 : 52, height: prominent ? 66 : 52)
                .background(prominent ? Color.black : Color.black.opacity(0.055), in: Circle())
        }.buttonStyle(.plain).accessibilityLabel(label)
    }

    private var chatControls: some View {
        HStack(spacing: 17) {
            control(showTranscript ? "waveform" : "text.bubble", label: showTranscript ? "Голосовий вигляд" : "Текстовий чат") {
                keyboardFocused = false
                showTranscript.toggle()
            }
            control(live.speaking ? (live.speechPaused ? "play.fill" : "pause.fill") : "camera.viewfinder",
                    label: live.speaking ? (live.speechPaused ? "Продовжити" : "Пауза") : "Знімок для аналізу") {
                if live.speaking { live.toggleSpeechPause() }
                else {
                    liveVision = true
                    let prompt = question.trimmingCharacters(in: .whitespacesAndNewlines)
                    question = ""
                    submitPrompt(prompt.isEmpty ? "Подивись, що я бачу." : "Подивись на знімок і відповідай: " + prompt, forceImage: true)
                }
            }.disabled(!live.speaking && (!live.canSendText || model.photoPending || model.recordingSince != nil || model.finishingVideo))
            control(live.active || live.starting || live.armed ? "mic.slash.fill" : "mic.fill",
                    label: live.active || live.starting || live.armed ? "Вимкнути мікрофон" : "Почати розмову", prominent: true) {
                keyboardFocused = false
                if live.active || live.starting || live.armed {
                    chatStartTask?.cancel(); chatStartTask = nil; live.shutdown()
                } else { startChat() }
            }.disabled(model.recordingSince != nil || model.finishingVideo || (live.isProcessing && !live.active && !live.armed))
            if live.speaking || live.isProcessing {
                control("stop.fill", label: live.speaking ? "Зупинити голос" : "Скасувати відповідь") {
                    if live.speaking { live.stopSpeech() } else { live.cancelTurn() }
                }
            } else {
                control("ellipsis", label: "Дії чату") {
                    keyboardFocused = false
                    showChatActions = true
                }
            }
        }
        .padding(.vertical, 12).padding(.horizontal, 16)
        .confirmationDialog("Чат", isPresented: $showChatActions, titleVisibility: .visible) {
            Button("Очистити чат", role: .destructive) { confirmClearChat = true }.disabled(live.messages.isEmpty)
            Button("Скасувати", role: .cancel) {}
        }
    }

    @ViewBuilder private func chatReply(_ value: String) -> some View {
        let parts = value.components(separatedBy: "\n\nДжерела:\n")
        let answer = parts.first ?? value
        Text((try? AttributedString(markdown: answer, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(answer))
            .textSelection(.enabled)
        if parts.count > 1 {
            DisclosureGroup("Джерела") {
                let lines = parts[1].components(separatedBy: "\n")
                ForEach(Array(lines.indices.filter { lines[$0].hasPrefix("https://") || lines[$0].hasPrefix("http://") }), id: \.self) { index in
                    if let url = URL(string: lines[index]) {
                        Link(index > 0 ? lines[index-1] : (url.host ?? "Джерело"), destination: url)
                            .font(.caption).padding(.vertical, 4)
                    }
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    private func sendChatText() {
        let prompt = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSendPrompt else { return }
        question = ""
        submitPrompt(prompt)
    }

    private func submitPrompt(_ prompt: String, forceImage: Bool = false) {
        Task {
            await live.sendText(prompt, forceImage: forceImage, frame: { request in
                guard liveVision else { return nil }
                return try await model.captureForChat(prompt: request)
            })
        }
    }

    private var gallery: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Фото та результати аналізу").font(.subheadline).foregroundStyle(.secondary)
                if model.history.isEmpty {
                    ContentUnavailableView("Поки немає знімків", systemImage: "photo.stack", description: Text("Зроби фото з окулярів або проаналізуй зображення з iPhone."))
                    primary("Вибрати фото", icon: "photo") { showPicker = true }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)], spacing: 6) {
                        ForEach(model.history) { item in
                            Button { selected = item } label: {
                                ZStack(alignment: .bottomTrailing) {
                                    GeometryReader { geo in
                                        if let image = item.thumbnail {
                                            Image(uiImage: image).resizable().scaledToFill().frame(width: geo.size.width, height: geo.size.height).clipped()
                                        } else {
                                            Color.secondary.opacity(0.15).overlay(Image(systemName: "photo"))
                                        }
                                    }
                                    if !item.result.isEmpty {
                                        Image(systemName: "sparkles").font(.caption.bold()).foregroundStyle(.white).padding(7).background(.black.opacity(0.5), in: Circle()).padding(6)
                                    }
                                }.aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(20)
        }.background(Color(uiColor: .systemGroupedBackground))
    }

    private var settings: some View {
        Form {
            NavigationLink { generalSettings.navigationTitle("Загальні") } label: { Label("Загальні", systemImage: "gearshape") }
            NavigationLink { assistantSettings.navigationTitle("Асистент") } label: { Label("Асистент", systemImage: "waveform") }
            NavigationLink { commandSettings.navigationTitle("Команди") } label: { Label("Команди", systemImage: "command") }
            NavigationLink { spotifySettings.navigationTitle("Spotify") } label: { Label("Spotify", systemImage: "music.note") }
            NavigationLink { mediaSettings.navigationTitle("Медіа") } label: { Label("Медіа", systemImage: "camera") }
            NavigationLink { searchSettings.navigationTitle("Пошук") } label: { Label("Пошук", systemImage: "magnifyingglass") }
            NavigationLink { RayNetworkSettings(model: model).navigationTitle("Мережа") } label: { Label("Мережа", systemImage: "wifi") }
        }
    }
    private var generalSettings: some View {
        Form {
            Section("Окуляри") {
                LabeledContent("Модель", value: "Wayfarer Gen 2")
                LabeledContent("Стан", value: status)
                LabeledContent("Meta AI", value: model.registered ? "Підключено" : "Не зареєстровано")
                if let error = model.sdkError {
                    LabeledContent("Meta SDK", value: "Недоступний")
                    Text(error).font(.footnote).textSelection(.enabled)
                    Button("Повторити ініціалізацію") { model.configureSDK() }
                }
                if !model.registered { Button("Зареєструвати в Meta AI") { Task { await model.register() } } }
            }
            Section("Про SmartRay") {
                LabeledContent("Версія", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0")
                LabeledContent("Meta DAT SDK", value: "1.1.0")
                Link("Репозиторій", destination: URL(string: "https://github.com/Small182/SmartRay")!)
                Button("Тест локального AI") { showPicker = true }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
    private var assistantSettings: some View {
        Form {
            Section("Асистент") {
                LabeledContent("Чат і камера", value: localAI.largeSelected ? "Qwen3-VL 4B" : "Qwen3-VL 2B")
                Toggle("Прискорення Metal на екрані", isOn: $useGPU)
                    .disabled(!localAI.gpuAvailable)
                LabeledContent("Останній рушій", value: localAI.backend)
                Text("У фоні — CPU. Якщо Metal недоступний або повертає помилку, використовується CPU.").font(.footnote).foregroundStyle(.secondary)
                Toggle("Українські наголоси (озвучення)", isOn: $speechStress)
                LabeledContent("Розпізнавання", value: localAI.enhancedSpeech ? "Whisper Tiny / Small" : "Whisper Tiny / Base")
                LabeledContent("Моделі", value: localAI.ready ? "Готові" : "Потрібно завантажити")
                if localAI.preparing { ProgressView() }
                if !localAI.status.isEmpty { Text(localAI.status).font(.caption) }
                Button(localAI.ready ? "Перевірити моделі" : "Завантажити локальні моделі (~2 ГБ)") {
                    Task { await localAI.prepare() }
                }.disabled(localAI.preparing || localAI.generating || live.active || live.armed)
                if localAI.ready {
                    if ProcessInfo.processInfo.physicalMemory >= 7_000_000_000 {
                        if localAI.largeReady {
                            Toggle("Потужніша Qwen 4B", isOn: Binding(get: { localAI.largeSelected }, set: { localAI.selectLarge($0) }))
                                .disabled(localAI.preparing || localAI.generating || live.active || live.armed)
                        } else {
                            Button("Завантажити Qwen 4B (~3 ГБ)") { Task { await localAI.installLargeModel() } }
                                .disabled(localAI.preparing || localAI.generating || live.active || live.armed)
                        }
                        Text("4B — експериментальний режим. Більше пам’яті й часу на відповідь; 2B залишається доступною.").font(.footnote).foregroundStyle(.secondary)
                    }
                    if !localAI.enhancedSpeech {
                        Button("Покращити розпізнавання · Whisper Small") { Task { await localAI.upgradeSpeech() } }
                            .disabled(localAI.preparing || localAI.generating || live.active || live.armed)
                    }
                    Button("Видалити моделі", role: .destructive) { confirmRemoveModels = true }
                        .disabled(localAI.preparing || localAI.generating || live.active || live.armed)
                }
                Text("Одноразове завантаження через Wi-Fi. Після цього чат, розпізнавання голосу та фото не потребують API. CPU-режим розрахований на роботу із заблокованим екраном. Пошук обробляється локальним AI.").font(.footnote).foregroundStyle(.secondary)
                Toggle("Озвучувати результати", isOn: $model.speakResults)
                Picker("Мова озвучення", selection: $model.voiceLanguage) {
                    Text("Українська").tag("uk-UA")
                    Text("English").tag("en-US")
                }

            }
            ttsSettingsSection
            Section("Рей · голосовий діалог") {
                if live.active || live.armed { Button("Зупинити Рей") { live.shutdown() } }
                Toggle("Активація «Привіт, Рей»", isOn: $liveWake)
                Toggle("Активація дотиком до дужки", isOn: $model.touchActivation)
                LabeledContent("Подія окулярів", value: model.inputStatus)
                Text("Для економії батареї вимкни голосову активацію та залиш дотик. Спочатку підключи окуляри й надай дозвіл на мікрофон. Події у фоні залежать від SDK та прошивки.").font(.footnote).foregroundStyle(.secondary)
                LabeledContent("Стан асистента", value: live.status)
                Text(live.timing).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("Почати очікування фрази") {
                    startChat(waitForWake: true)
                }.disabled(!liveWake || live.active || live.armed || live.starting || model.recordingSince != nil || model.finishingVideo)
                Toggle("Знімок за запитом у чаті", isOn: $liveVision)
                Picker("Якість AI-камери", selection: $model.aiPhotoPreset) {
                    Text("Автоматично за запитом").tag("auto")
                    Text("Збалансована").tag("balanced")
                    Text("Швидка").tag("fast")
                    Text("Детальна").tag("detail")
                }
                Text("Розмір знімка змінюється безпосередньо на окулярах до передавання. Якість звичайних фото не змінюється.").font(.footnote).foregroundStyle(.secondary)
                Text("Очікування фрази працює локально, поки Рей увімкнена та Bluetooth-мікрофон доступний. Якщо українське розпізнавання iOS недоступне, використовується локальний Whisper. Кнопка мікрофона повністю вимикає асистента. Через 30 секунд тиші Рей повертається до очікування. У режимі очікування Whisper Tiny запускається лише після виявлення мовлення, якщо локальне розпізнавання iOS недоступне. Фонова робота залежить від iOS.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
    private var ttsSettingsSection: some View {
        Section("Озвучення") {
            Picker("Синтезатор", selection: $model.ttsProvider) {
                Text("Microsoft Neural · онлайн").tag("azure")
                if RaySupertonic.available { Text("Supertonic 3 · офлайн").tag("supertonic") }
                Text("Системний iOS").tag("system")
            }
            Picker("Мова озвучення", selection: $model.voiceLanguage) {
                Text("Українська").tag("uk-UA")
                Text("English").tag("en-US")
            }
            if model.ttsProvider == "azure" {
                Picker("Голос", selection: $azureVoice) {
                    Text(model.voiceLanguage == "en-US" ? "Jenny" : "Поліна").tag("female")
                    Text(model.voiceLanguage == "en-US" ? "Guy" : "Остап").tag("male")
                }
                TextField("Регіон Azure (наприклад westeurope)", text: $azureRegion)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Ключ Azure Speech", text: $azureKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Зберегти ключ Azure") {
                    azureStatus = RayAzureVoice.store(azureKey.trimmingCharacters(in: .whitespacesAndNewlines)) ? "Ключ збережено" : "Помилка Keychain"
                }
                if !azureStatus.isEmpty { Text(azureStatus).font(.caption) }
                Text("Використовуйте тариф F0. Текст озвучення надсилається Microsoft.").font(.footnote).foregroundStyle(.secondary)
            }
            if RaySupertonic.available && (model.ttsProvider == "supertonic" || model.ttsProvider == "azure") {
                if RaySupertonic.assets.isComplete {
                    Picker("Офлайн-голос", selection: $supertonicVoice) {
                        ForEach(["F1","F2","F3","F4","F5","M1","M2","M3","M4","M5"], id: \.self) { voice in
                            Text(voice).tag(voice)
                        }
                    }
                } else {
                    Link("Ліцензія моделі Supertonic", destination: URL(string: "https://github.com/onethreeeseven/supertonic.swift/blob/0.6.1/MODEL-LICENSE")!)
                    Button(downloadingVoice ? "Завантаження…" : "Завантажити офлайн-модель (~400 МБ)") {
                        downloadingVoice = true
                        Task {
                            defer { downloadingVoice = false }
                            do { try await RaySupertonic.shared.download(); voiceDownloadStatus = "Модель готова" }
                            catch { voiceDownloadStatus = error.localizedDescription }
                        }
                    }.disabled(downloadingVoice)
                    if downloadingVoice { ProgressView() }
                }
                if !voiceDownloadStatus.isEmpty { Text(voiceDownloadStatus).font(.caption) }
            }
            Button("Прослухати голос", systemImage: "speaker.wave.2") {
                model.speak(model.voiceLanguage == "en-US" ? "Hello! I am Ray, your voice assistant. How can I help?" : "Привіт! Я Рей, твоя голосова помічниця. Чим можу допомогти?")
            }.disabled(live.active || live.armed || model.recordingSince != nil || model.finishingVideo || downloadingVoice)
            Text("Озвучення чату та результатів аналізу. Supertonic та системний голос працюють без інтернету.").font(.footnote).foregroundStyle(.secondary)
        }
    }
    
    private var commandSettings: some View {
        Form {
            Section("Системні дії") {
                Toggle("Голосові команди", isOn: Binding(get: { actions.enabled }, set: { actions.setEnabled($0) }))
                Button("Надати доступ до контактів, календаря та нагадувань") { Task { await actions.authorize() } }
                if !actions.permissionStatus.isEmpty { Text(actions.permissionStatus).font(.caption) }
                if !actions.pendingLabel.isEmpty {
                    Text(actions.pendingLabel)
                    Button("Виконати команду") { Task { systemCommandStatus = await actions.openPending() } }
                    Button("Скасувати", role: .cancel) { actions.cancelPending() }
                }
                if !systemCommandStatus.isEmpty { Text(systemCommandStatus).font(.caption) }
                Text("Подзвони Олегу; напиши Олегу: я вдома; нагадай завтра о 8:00 купити хліб; додай зустріч завтра о 14:00 нарада. Дзвінки й повідомлення потребують підтвердження.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Імена контактів") {
                TextField("Як називаєш контакт, наприклад мамі", text: $contactAlias)
                TextField("Точне ім’я в контактах", text: $contactName)
                Button("Зберегти відповідність") {
                    let alias = contactAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let name = contactName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !alias.isEmpty, !name.isEmpty else { return }
                    var map = UserDefaults.standard.dictionary(forKey: "rayContactAliases") as? [String: String] ?? [:]
                    map[alias] = name; UserDefaults.standard.set(map, forKey: "rayContactAliases")
                    contactAlias = ""; contactName = ""; systemCommandStatus = "Відповідність збережено"
                }
                Button("Очистити відповідності", role: .destructive) { UserDefaults.standard.removeObject(forKey: "rayContactAliases") }
            }
            Section("Нотатки SmartRay") {
                if actions.notes.isEmpty { Text("Немає нотаток").foregroundStyle(.secondary) }
                ForEach(actions.notes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(note.text).textSelection(.enabled)
                        Text(note.date, style: .date).font(.caption).foregroundStyle(.secondary)
                    }
                }.onDelete(perform: actions.delete)
                Text("Скажи «Створи нотатку купити каву». Нотатки зберігаються на iPhone.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Швидкі команди iOS") {
                TextField("Назва наявної команди", text: $shortcutName)
                Button("Передати тестову команду") {
                    Task { do { systemCommandStatus = try await actions.handle("Запусти команду " + shortcutName) ?? "Команди вимкнені" } catch { systemCommandStatus = error.localizedDescription } }
                }.disabled(shortcutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text("Створи команду в застосунку «Команди», потім скажи «Запусти команду [назва]: [текст]». Для Apple Notes створи Ray Note із дією «Створити нотатку» та вхідними даними швидкої команди. iOS може вимагати розблокування.").font(.footnote).foregroundStyle(.secondary)
                Link("Інструкція Apple", destination: URL(string: "https://support.apple.com/guide/shortcuts/apd624386f42/ios")!)
            }
        }
    }
    private var spotifySettings: some View {
        Form {
            Section("Spotify") {
                TextField("Client ID", text: $spotify.clientID).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(spotify.authorizing)
                LabeledContent("Стан", value: spotify.connected ? "Підключено" : "Не підключено")
                Button(spotify.authorizing ? "Авторизація…" : "Підключити Spotify") { spotify.authorize() }.disabled(spotify.authorizing)
                if spotify.connected { Button("Відключити Spotify", role: .destructive) { spotify.disconnect() }.disabled(spotify.authorizing) }
                if !spotify.status.isEmpty { Text(spotify.status).font(.caption) }
                Link("Spotify Developer Dashboard", destination: URL(string: "https://developer.spotify.com/dashboard")!)
                Text("У Spotify Dashboard створи застосунок Web API, додай redirect URI smartray://spotify-callback і встав Client ID. Client Secret не потрібен. Для керування відтворенням потрібен Premium і активний програвач Spotify.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Приклади") {
                Text("Постав музику на паузу")
                Text("Наступна пісня")
                Text("Що зараз грає?")
                Text("Увімкни пісню Обійми Океан Ельзи")
                Text("Увімкни плейлист український рок")
            }
        }
    }

    private var mediaSettings: some View {
        Form {
            Section("Камера") {
                Picker("Якість фото", selection: $model.photoPreset) {
                    Text("Швидка · 720p").tag("fast")
                    Text("Збалансована · 1080p").tag("balanced")
                    Text("Максимальна · Full").tag("full")
                }
                Text("Роздільна здатність залежить від окулярів. Для аналізу використовується збалансований режим.").font(.footnote).foregroundStyle(.secondary)
                if !model.lastPhotoSize.isEmpty { LabeledContent("Останнє фото", value: model.lastPhotoSize) }
                if !model.lastCaptureTime.isEmpty { Text(model.lastCaptureTime).font(.caption).foregroundStyle(.secondary) }
                Toggle("Кнопка окулярів", isOn: $model.captureButtons)
                Toggle("Звуки зйомки", isOn: $model.captureSounds)
                LabeledContent("Події кнопки", value: model.inputStatus)
                Toggle("Запис звуку з окулярів", isOn: $model.recordAudio)
                Text("Керування кнопкою та мікрофон Bluetooth потребують перевірки на окулярах.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
    private var searchSettings: some View {
        Form {
            Section("Інтернет та місцезнаходження") {
                Toggle("Пошук в інтернеті", isOn: $webSearch)
                if webSearch {
                    SecureField("Ключ Tavily (необов’язково)", text: $tavilyKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Зберегти ключ Tavily") {
                        tavilyStatus = RayTavily.store(tavilyKey.trimmingCharacters(in: .whitespacesAndNewlines)) ? "Збережено" : "Помилка Keychain"
                    }
                    if !tavilyStatus.isEmpty { Text(tavilyStatus).font(.caption) }
                    Link("Отримати безкоштовний ключ", destination: URL(string: "https://app.tavily.com")!)
                    Text("Tavily: 1000 безкоштовних кредитів щомісяця. Пошуковий запит передається Tavily, відповіді формуються на iPhone. Без ключа працює DuckDuckGo.").font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("Дозволити визначення міста", isOn: $shareCity)
                if shareCity {
                    LabeledContent("Місто", value: location.status)
                    Button("Оновити місто", systemImage: "location") { location.refresh() }
                }
                Text("Для актуальних запитів використовується Tavily або DuckDuckGo. AI аналізує результати локально. Зовнішній пошук може мати обмеження. До AI передається лише назва міста за згодою, без координат.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
    private func analyzeFrame() {
        guard connected, !model.photoPending, !model.analyzing, model.recordingSince == nil else { return }
        keyboardFocused = false
        Task { await model.analyzeCamera() }
    }
    private func primary(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 8)
        }.buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 15))
    }
    private func quick(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.title2)
                Text(title).font(.caption.weight(.medium))
            }.frame(maxWidth: .infinity).padding(.vertical, 10)
        }.buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 14))
    }
}
private extension View {
    func rayCard() -> some View {
        self.padding(16)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26))
            .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(Color.primary.opacity(0.05), lineWidth: 1))
    }
}

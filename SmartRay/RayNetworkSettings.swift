import SwiftUI
import Network
import NetworkExtension
import AVFoundation
import MWDATCore
import MWDATCamera

@MainActor
struct RayNetworkSettings: View {
    @ObservedObject var model: GlassesModel
    @State private var pathStatus = "Перевірка…"
    @State private var wifiStatus = "Перевірка…"
    @State private var ssid = "Не визначено"
    @State private var internetStatus = "Не перевірено"
    @State private var audioStatus = "Не визначено"
    @State private var checking = false

    private var bluetoothStatus: String {
        guard let connected = model.deviceLinkConnected else { return "Не визначено" }
        return connected ? "Підключено" : "Не підключено"
    }

    private var frameResolution: String {
        guard let image = model.frame, let cg = image.cgImage else { return "—" }
        return "\(cg.width) × \(cg.height)"
    }

    private var cameraStatus: String {
        if model.streamState == .streaming { return model.frame == nil ? "Очікування кадру" : "Потік активний" }
        if model.streamState == .starting { return "Запуск…" }
        if model.sessionState != .started { return "Окуляри не підключені" }
        return model.cameraAuthorized ? "Готова, потік вимкнено" : "Немає дозволу"
    }

    var body: some View {
        Form {
            Section("Окуляри") {
                LabeledContent("Bluetooth / Meta SDK", value: bluetoothStatus)
                LabeledContent("Сесія Meta", value: model.sessionState == .started ? "Активна" : "Не активна")
                LabeledContent("Wi-Fi окулярів", value: "Не підтверджено SDK")
                LabeledContent("Камера", value: cameraStatus)
                LabeledContent("Роздільна здатність кадру", value: frameResolution)
                LabeledContent("Швидкість передачі", value: model.lastTransferSpeed)
                LabeledContent("Останнє фото", value: model.lastCaptureTime.isEmpty ? "—" : model.lastCaptureTime)
                Text("Активний відеопотік підтверджує отримання кадрів, але не визначає транспорт передачі. Окремий стан Wi-Fi окулярів не доступний у поточній інтеграції SDK.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Експериментальний імпорт") {
                NavigationLink("Діагностика прямого підключення") { RayDirectImportView().navigationTitle("Прямий імпорт") }
                Text("Перевірка Bluetooth без зміни власника окулярів. Пряме отримання файлів ще не підключено.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Мережа iPhone") {
                LabeledContent("Wi-Fi (маршрут)", value: wifiStatus)
                LabeledContent("Назва мережі", value: ssid)
                LabeledContent("Маршрут", value: pathStatus)
                LabeledContent("Доступ до Google API", value: internetStatus)
                LabeledContent("Bluetooth-аудіо", value: audioStatus)
                Button("Перевірити підключення", systemImage: "arrow.clockwise") {
                    Task { await refresh() }
                }.disabled(checking)
                Text("Назва мережі може бути прихована iOS через дозволи або підпис застосунку. Перевірка Google не витрачає квоту Gemini.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let route = AVAudioSession.sharedInstance().currentRoute
        let ports = route.inputs + route.outputs
        audioStatus = ports.contains { [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains($0.portType) } ? "Активне" : "Не активне"
        let monitor = NWPathMonitor()
        let path = await withCheckedContinuation { (continuation: CheckedContinuation<Network.NWPath, Never>) in
            monitor.pathUpdateHandler = { path in
                monitor.pathUpdateHandler = nil
                monitor.cancel()
                continuation.resume(returning: path)
            }
            monitor.start(queue: DispatchQueue(label: "SmartRay.NetworkDiagnostic"))
        }
        wifiStatus = path.usesInterfaceType(.wifi) ? "Активний" : "Не використовується"
        pathStatus = path.status != .satisfied ? "Недоступний" : path.usesInterfaceType(.wifi) ? "Wi-Fi" : path.usesInterfaceType(.cellular) ? "Мобільна мережа" : "Інший"
        let network: NEHotspotNetwork? = await withCheckedContinuation { continuation in
            NEHotspotNetwork.fetchCurrent { network in continuation.resume(returning: network) }
        }
        ssid = network?.ssid ?? "Не доступно"
        internetStatus = "Перевірка…"
        do {
            var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!)
            request.timeoutInterval = 8
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                internetStatus = "Доступний (HTTP \(http.statusCode))"
            } else { internetStatus = "Не підтверджено" }
        } catch { internetStatus = "Недоступний" }
    }
}

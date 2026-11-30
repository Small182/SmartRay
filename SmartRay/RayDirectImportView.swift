import SwiftUI
import CoreBluetooth
import NetworkExtension

// Passive discovery only: no pairing, writes, L2CAP session or ownership changes.
final class RayDirectDiscovery: NSObject, ObservableObject, CBCentralManagerDelegate {
    struct Device: Identifiable {
        let id: UUID
        let name: String
        let signal: Int?
        let origin: String
    }
    @Published private(set) var devices: [Device] = []
    @Published private(set) var status = "Не перевірено"
    @Published private(set) var scanning = false
    private var central: CBCentralManager?
    private var timeout: Task<Void, Never>?
    private let service = CBUUID(string: "FD5F")

    func start() {
        stop()
        devices = []
        scanning = true
        status = "Очікування Bluetooth…"
        if let central { beginIfReady(central) }
        else { central = CBCentralManager(delegate: self, queue: .main) }
    }
    func stop() {
        timeout?.cancel()
        timeout = nil
        central?.stopScan()
        if scanning { status = devices.isEmpty ? "Окуляри не виявлені" : "Перевірку завершено" }
        scanning = false
    }
    private func beginIfReady(_ central: CBCentralManager) {
        guard scanning else { return }
        switch central.state {
        case .poweredOn:
            for peripheral in central.retrieveConnectedPeripherals(withServices: [service]) {
                update(peripheral, name: peripheral.name, signal: nil, origin: "Системне BLE-з’єднання")
            }
            status = "Пошук Meta BLE…"
            central.scanForPeripherals(withServices: [service], options: nil)
            timeout?.cancel()
            timeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                self?.stop()
            }
        case .unknown, .resetting: status = "Очікування Bluetooth…"
        default:
            scanning = false
            status = "Bluetooth недоступний: перевірте дозвіл і налаштування iPhone."
        }
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        beginIfReady(central)
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanning else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        update(peripheral, name: name, signal: RSSI.intValue == 127 ? nil : RSSI.intValue, origin: "BLE-реклама")
    }
    private func update(_ peripheral: CBPeripheral, name: String?, signal: Int?, origin: String) {
        let entry = Device(id: peripheral.identifier, name: name ?? "Meta BLE", signal: signal, origin: origin)
        if let index = devices.firstIndex(where: { $0.id == entry.id }) { devices[index] = entry }
        else { devices.append(entry) }
    }
}

struct RayDirectImportView: View {
    @StateObject private var discovery = RayDirectDiscovery()
    @State private var wifi = "Не перевірено"
    var body: some View {
        Form {
            Section("Прямий протокол · діагностика") {
                Text("Цей тест не змінює прив’язку окулярів, не читає приватні ключі та не відключає Meta AI.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Перевірити BLE-канал", systemImage: "antenna.radiowaves.left.and.right") { discovery.start() }
                    .disabled(discovery.scanning)
                Text(discovery.status)
                ForEach(discovery.devices) { device in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(device.name)
                        Text(device.origin + (device.signal.map { " · \($0) dBm" } ?? "")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if discovery.scanning { Button("Зупинити") { discovery.stop() } }
            }
            Section("Wi-Fi") {
                LabeledContent("Поточна мережа", value: wifi)
                Button("Перевірити мережу") {
                    NEHotspotNetwork.fetchCurrent { network in
                        let name = network?.ssid ?? "iOS не надала SSID"
                        DispatchQueue.main.async { wifi = name }
                    }
                }
                Text("Для імпорту потрібні авторизована сесія власника та дозвіл Hotspot Configuration. Сам факт BLE-з’єднання не підтверджує доступ до файлів.").font(.footnote).foregroundStyle(.secondary)
            }
            Section("Стан імпорту") {
                LabeledContent("Список файлів", value: "Не реалізовано")
                LabeledContent("Передавання оригіналів", value: "Не реалізовано")
                Text("Поточне фотографування через Meta SDK залишається доступним.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onDisappear { discovery.stop() }
    }
}

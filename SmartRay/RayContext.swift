import Foundation
import CoreLocation
import SwiftUI

enum RayContext {
    static var searchEnabled: Bool { UserDefaults.standard.object(forKey: "webSearch") as? Bool ?? true }
    static func instruction(search: Bool? = nil, searchTool: String = "Google Search") -> String {
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.timeZone = .current
        formatter.dateFormat = "EEEE, yyyy-MM-dd HH:mm:ss ZZZZ"
        var text = "Поточна місцева дата і час: \(formatter.string(from: now)); часовий пояс: \(TimeZone.current.identifier)."
        if UserDefaults.standard.bool(forKey: "shareCity"),
           let city = UserDefaults.standard.string(forKey: "rayCity"), !city.isEmpty,
           let stamp = UserDefaults.standard.object(forKey: "rayCityDate") as? Date,
           now.timeIntervalSince(stamp) < 1800 {
            text += " Приблизне місце користувача на момент оновлення: \(city). Використовуй для локальних запитів, якщо користувач не вказав інше місто."
        } else { text += " Місцезнаходження не надано. Для локальних запитів уточни місто, якщо його не названо." }
        if search ?? searchEnabled {
            text += " Використовуй \(searchTool) для актуальної погоди, прогнозів, новин, цін, розкладів та перевірки невідомих предметів або фактів. Не вигадуй свіжі дані; якщо пошук недоступний, повідом про це. Назви джерело та час актуальності, якщо відомі."
        } else { text += " Пошук в інтернеті вимкнено. Не стверджуй, що маєш актуальні дані, якщо не можеш їх перевірити." }
        return text
    }
}

@MainActor final class RayLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var status = "Місто не визначено"
    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var generation = UUID()
    private var pending = false
    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
    }
    func refresh() {
        guard UserDefaults.standard.bool(forKey: "shareCity"), !pending else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            pending = true
            status = "Визначення міста…"
            manager.requestLocation()
        default:
            clear()
            status = "Немає дозволу на геолокацію"
        }
    }
    func clear() {
        generation = UUID()
        pending = false
        manager.stopUpdatingLocation()
        geocoder.cancelGeocode()
        UserDefaults.standard.removeObject(forKey: "rayCity")
        UserDefaults.standard.removeObject(forKey: "rayCityDate")
        status = "Місто не визначено"
    }
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            if UserDefaults.standard.bool(forKey: "shareCity") { self.refresh() }
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            guard UserDefaults.standard.bool(forKey: "shareCity"), self.pending else { return }
            guard let location = locations.last else { self.pending = false; return }
            let id = self.generation
            defer { if self.generation == id { self.pending = false } }
            do {
                let places = try await self.geocoder.reverseGeocodeLocation(location, preferredLocale: Locale(identifier: "uk_UA"))
                guard self.generation == id, UserDefaults.standard.bool(forKey: "shareCity") else { return }
                guard let place = places.first, let city = place.locality ?? place.subAdministrativeArea else {
                    self.status = "Не вдалося визначити місто"; return
                }
                let label = [city, place.country].compactMap { $0 }.joined(separator: ", ")
                UserDefaults.standard.set(label, forKey: "rayCity")
                UserDefaults.standard.set(Date(), forKey: "rayCityDate")
                self.status = label
            } catch {
                if self.generation == id { self.status = "Не вдалося визначити місто" }
            }
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.pending = false
            if UserDefaults.standard.bool(forKey: "shareCity") { self.status = "Геолокація недоступна" }
        }
    }
}

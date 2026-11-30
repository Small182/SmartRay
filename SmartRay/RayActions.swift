import Foundation
import SwiftUI
import Contacts
import EventKit
import MessageUI

@MainActor final class RayActions: ObservableObject {
    static let shared = RayActions()
    struct Note: Identifiable, Codable { var id = UUID(); var text: String; var date = Date() }
    struct MessageDraft: Identifiable {
        let id = UUID()
        let number: String
        let text: String
    }
    @Published var messageDraft: MessageDraft?
    private struct Pending {
        let url: URL?
        var draft: MessageDraft? = nil
        let label: String
        let date: Date
    }
    @Published var enabled = UserDefaults.standard.object(forKey: "rayActionsEnabled") as? Bool ?? true
    @Published private(set) var notes: [Note] = []
    @Published private(set) var pendingLabel = ""
    @Published private(set) var needsOpen = false
    @Published private(set) var permissionStatus = ""
    private var pending: Pending?
    private let contacts = CNContactStore()
    private let calendar = EKEventStore()
    private static var notesURL: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("RayNotes.json") }
    private init() {
        if let data = try? Data(contentsOf: Self.notesURL), let saved = try? JSONDecoder().decode([Note].self, from: data) { notes = saved }
    }
    func setEnabled(_ value: Bool) { enabled = value; UserDefaults.standard.set(value, forKey: "rayActionsEnabled"); if !value { cancelPending() } }
    func authorize() async {
        var results: [String] = []
        do { if try await contacts.requestAccess(for: .contacts) { results.append("Контакти") } } catch {}
        do { if try await calendar.requestFullAccessToReminders() { results.append("Нагадування") } } catch {}
        do { if try await calendar.requestWriteOnlyAccessToEvents() { results.append("Календар") } } catch {}
        permissionStatus = results.isEmpty ? "Дозволи не надано. Перевір Параметри iOS." : "Доступ: " + results.joined(separator: ", ")
    }
    private func saveNotes(_ next: [Note]) throws {
        let url = Self.notesURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        notes = next
    }
    func delete(_ offsets: IndexSet) { var next = notes; next.remove(atOffsets: offsets); do { try saveNotes(next) } catch { permissionStatus = error.localizedDescription } }
    func cancelPending() { pending = nil; pendingLabel = ""; needsOpen = false }
    private func stage(_ url: URL, label: String) -> String {
        pending = Pending(url: url, label: label, date: Date())
        pendingLabel = label; needsOpen = false
        return label + "? Скажи «так» або «скасуй»."
    }
    func openPending() async -> String {
        guard let item = pending, Date().timeIntervalSince(item.date) < 120 else { cancelPending(); return "Команда застаріла. Повтори запит." }
        if let draft = item.draft {
            guard UIApplication.shared.applicationState == .active else {
                needsOpen = true
                return "Розблокуй iPhone та натисни «Виконати команду» у SmartRay, щоб відкрити повідомлення."
            }
            guard MFMessageComposeViewController.canSendText() else { cancelPending(); return "Надсилання SMS недоступне на цьому пристрої." }
            cancelPending(); messageDraft = draft
            return "Підготувала повідомлення. Підтвердь надсилання на екрані."
        }
        guard let url = item.url else { cancelPending(); return "Команда недоступна." }
        let opened = await UIApplication.shared.open(url)
        if opened { cancelPending(); return "Передаю команду iOS. Завершення дії залежить від системи." }
        needsOpen = true
        return "iOS не дозволила відкрити дію. Розблокуй iPhone та натисни «Виконати команду» у SmartRay."
    }
    private func shortcut(_ name: String, text: String) -> URL? {
        var parts = URLComponents(string: "shortcuts://run-shortcut")!
        parts.queryItems = [.init(name: "name", value: name), .init(name: "input", value: "text"), .init(name: "text", value: text)]
        return parts.url
    }
    private func phone(_ name: String) throws -> (String, String) {
        let access = CNContactStore.authorizationStatus(for: .contacts)
        guard access == .authorized || access == .limited else { throw RayError.failure("Надай доступ до контактів у Параметри → Команди.") }
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let alias = UserDefaults.standard.dictionary(forKey: "rayContactAliases") as? [String: String] ?? [:]
        let lookup = alias[query.lowercased()] ?? query
        let keys: [CNKeyDescriptor] = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactPhoneNumbersKey].map { $0 as CNKeyDescriptor }
        let found = try contacts.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: lookup), keysToFetch: keys)
        let matches = found.filter { !$0.phoneNumbers.isEmpty }
        guard matches.count == 1, let contact = matches.first else {
            throw RayError.failure(matches.isEmpty ? "Не знайшла контакт «\(query)». Назви ім’я так, як воно записано в контактах." : "Є кілька контактів «\(query)». Назви також прізвище.")
        }
        let phones = Set(contact.phoneNumbers.map { $0.value.stringValue.filter { $0.isNumber || $0 == "+" } }.filter { !$0.isEmpty })
        guard phones.count == 1, let number = phones.first else { throw RayError.failure("У контакта кілька номерів. Вибери номер через системний застосунок.") }
        return ([contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " "), number)
    }
    private func suffix(_ value: String, prefixes: [String]) -> String? {
        for prefix in prefixes where value.lowercased().hasPrefix(prefix + " ") {
            let rest = value.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return rest }
        }
        return nil
    }
    // Deterministic date parser. Never invent a missing date or time.
    private func scheduled(_ text: String) -> (String, Date)? {
        let pattern = #"(?i)\b(сьогодні|завтра|післязавтра)\s+(?:о|в|об)\s+([0-9]{1,2})(?::([0-9]{2}))?\b"#
        let words = ["першій":1,"другій":2,"третій":3,"четвертій":4,"п’ятій":5,"п'ятій":5,"шостій":6,"сьомій":7,"восьмій":8,"дев’ятій":9,"дев'ятій":9,"десятій":10,"одинадцятій":11,"дванадцятій":12]
        var value = text
        for (word, hour) in words {
            value = value.replacingOccurrences(of: "\\b" + word + "\\b", with: String(hour), options: [.regularExpression, .caseInsensitive])
        }
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let dayRange = Range(m.range(at: 1), in: value), let hr = Range(m.range(at: 2), in: value),
              let hour = Int(value[hr]), (0...23).contains(hour), let whole = Range(m.range, in: value) else { return nil }
        let minute = Range(m.range(at: 3), in: value).flatMap { Int(value[$0]) } ?? 0
        guard (0...59).contains(minute) else { return nil }
        let offset = value[dayRange].lowercased() == "сьогодні" ? 0 : value[dayRange].lowercased() == "завтра" ? 1 : 2
        let cal = Calendar.current
        guard let day = cal.date(byAdding: .day, value: offset, to: Date()), let date = cal.date(bySettingHour: hour, minute: minute, second: 0, of: day), date > Date() else { return nil }
        value.removeSubrange(whole)
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !title.isEmpty else { return nil }
        return (title, date)
    }
    func handle(_ prompt: String) async throws -> String? {
        guard enabled else { return nil }
        var text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("рей,") || text.lowercased().hasPrefix("рей ") { text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let lower = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        if pending != nil {
            if ["так", "підтверджую", "виконуй", "надсилай", "дзвони"].contains(lower) { return await openPending() }
            if ["ні", "скасуй", "скасувати", "відміна"].contains(lower) { cancelPending(); return "Скасовано." }
            // No unrelated follow-up can accidentally execute an old action.
            cancelPending()
        }
        if let content = suffix(text, prefixes: ["створи нотатку apple", "додай в apple notes"]) {
            guard let url = shortcut("Ray Note", text: content) else { return "Не вдалося підготувати Apple Notes." }
            return stage(url, label: "Передати нотатку в Apple Notes")
        }
        if let content = suffix(text, prefixes: ["створи нотатку", "запиши нотатку", "запиши мою думку"]) {
            try saveNotes([Note(text: content)] + notes)
            return "Зберегла нотатку у SmartRay."
        }
        if lower == "прочитай нотатки" || lower == "мої нотатки" {
            return notes.isEmpty ? "Поки немає нотаток." : notes.prefix(3).map(\.text).joined(separator: ". ")
        }
        if let name = suffix(text, prefixes: ["подзвони", "зателефонуй", "набери"]) {
            let (contact, number) = try phone(name.trimmingCharacters(in: .punctuationCharacters))
            guard let url = URL(string: "tel:" + number) else { throw RayError.failure("Номер некоректний.") }
            return stage(url, label: "Зателефонувати контакту «\(contact)»")
        }
        if let message = suffix(text, prefixes: ["напиши", "надішли повідомлення", "відправ повідомлення"]) {
            let separators = [", що ", " що ", ": ", ", "]
            for separator in separators {
                if let split = message.range(of: separator, options: .caseInsensitive) {
                    let name = String(message[..<split.lowerBound])
                    let body = String(message[split.upperBound...])
                    let (contact, number) = try phone(name)
                    let label = "Підготувати повідомлення для «\(contact)»: \(body)"
                    pending = Pending(url: nil, draft: MessageDraft(number: number, text: body), label: label, date: Date())
                    pendingLabel = label; needsOpen = false
                    return label + "? Скажи «так» або «скасуй»."
                }
            }
            return "Скажи, наприклад: «Напиши Олегу: я буду через 20 хвилин»."
        }
        if let content = suffix(text, prefixes: ["нагадай", "створи нагадування"]) {
            guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return "Надай доступ до нагадувань у Параметри → Команди." }
            guard let (title, date) = scheduled(content) else { return "Вкажи час, наприклад: «Нагадай завтра о 8:00 купити хліб»." }
            guard let list = calendar.defaultCalendarForNewReminders() else { return "Немає доступного списку нагадувань." }
            let reminder = EKReminder(eventStore: calendar)
            reminder.title = title; reminder.calendar = list
            reminder.dueDateComponents = Calendar.current.dateComponents([.year,.month,.day,.hour,.minute], from: date)
            reminder.addAlarm(EKAlarm(absoluteDate: date))
            try calendar.save(reminder, commit: true)
            return "Створила нагадування: \(title)."
        }
        if let content = suffix(text, prefixes: ["додай зустріч", "створи подію", "заплануй зустріч"]) {
            let access = EKEventStore.authorizationStatus(for: .event)
            guard access == .writeOnly || access == .fullAccess else { return "Надай доступ до календаря у Параметри → Команди." }
            guard let (title, date) = scheduled(content) else { return "Вкажи час, наприклад: «Додай зустріч завтра о 14:00 нарада»." }
            guard let list = calendar.defaultCalendarForNewEvents else { return "Немає доступного календаря." }
            let event = EKEvent(eventStore: calendar); event.title = title
            event.startDate = date; event.endDate = date.addingTimeInterval(3600); event.calendar = list
            try calendar.save(event, span: .thisEvent)
            return "Додала подію «\(title)» тривалістю одну годину."
        }
        if let name = suffix(text, prefixes: ["запусти команду", "виконай команду"]) {
            let split = name.split(separator: ":", maxSplits: 1).map(String.init)
            guard !split.isEmpty else { return "Назви швидку команду." }
            guard let url = shortcut(split[0].trimmingCharacters(in: .whitespacesAndNewlines), text: split.count > 1 ? split[1].trimmingCharacters(in: .whitespacesAndNewlines) : "") else { return "Не вдалося підготувати швидку команду." }
            return stage(url, label: "Запустити команду «\(split[0])»")
        }
        switch lower {
        case "пауза", "постав музику на паузу", "зупини музику", "постав на паузу": return try await RaySpotify.shared.execute("pause")
        case "увімкни музику", "продовж музику", "продовж відтворення": return try await RaySpotify.shared.execute("resume")
        case "наступна пісня", "наступний трек", "перемкни пісню": return try await RaySpotify.shared.execute("next")
        case "попередня пісня", "попередній трек": return try await RaySpotify.shared.execute("previous")
        case "яка зараз грає пісня", "що зараз грає", "яка це пісня": return try await RaySpotify.shared.execute("current")
        default: break
        }
        if let query = suffix(text, prefixes: ["увімкни в spotify", "увімкни пісню", "увімкни трек", "увімкни плейлист", "увімкни музику", "включи пісню", "постав пісню"]) {
            return try await RaySpotify.shared.execute("play", query: lower.hasPrefix("увімкни плейлист ") ? "плейлист " + query : query)
        }
        return nil
    }
}

struct RayMessageComposer: UIViewControllerRepresentable {
    let draft: RayActions.MessageDraft
    let completed: (MessageComposeResult) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completed) }
    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let view = MFMessageComposeViewController()
        view.recipients = [draft.number]; view.body = draft.text
        view.messageComposeDelegate = context.coordinator
        return view
    }
    func updateUIViewController(_ uiViewController: MFMessageComposeViewController, context: Context) {}
    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let completed: (MessageComposeResult) -> Void
        init(_ completed: @escaping (MessageComposeResult) -> Void) { self.completed = completed }
        func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
            completed(result)
        }
    }
}

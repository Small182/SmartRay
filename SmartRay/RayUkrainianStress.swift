import Foundation
import SQLite3

// Used only for TTS, never for stored or displayed chat messages.
enum RayUkrainianStress {
    private static let regex = try! NSRegularExpression(pattern: #"[А-Яа-яІіЇїЄєҐґ]+(?:['’ʼ-][А-Яа-яІіЇїЄєҐґ]+)*"#)
    static func apply(_ text: String) -> String {
        guard UserDefaults.standard.object(forKey: "raySpeechStress") as? Bool ?? true,
              let url = Bundle.main.url(forResource: "uk-stress", withExtension: "sqlite") else { return text }
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = database else {
            if let database { sqlite3_close(database) }
            return text
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT pos FROM stress WHERE word = ?", -1, &statement, nil) == SQLITE_OK, let stmt = statement else { return text }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let source = Range(match.range, in: text), let target = Range(match.range, in: result) else { continue }
            let word = String(text[source])
            // Do not touch words already marked by the caller.
            if source.upperBound < text.endIndex && text[source.upperBound...].unicodeScalars.first?.value == 0x301 { continue }
            let key = word.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "ʼ", with: "'")
            sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, key, -1, transient)
            guard sqlite3_step(stmt) == SQLITE_ROW else { continue }
            let pos = Int(sqlite3_column_int(stmt, 0))
            let letters = Array(word)
            guard pos > 0, pos <= letters.count, "аеєиіїоуюяАЕЄИІЇОУЮЯ".contains(letters[pos-1]) else { continue }
            result.replaceSubrange(target, with: String(letters.prefix(pos)) + "\u{0301}" + String(letters.dropFirst(pos)))
        }
        return result
    }
}

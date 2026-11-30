import Foundation
import FoundationXML

// Direct providers for time-sensitive queries. No LLM guesses or API keys.
enum RayCurrentData {
    static func isWeather(_ prompt: String) -> Bool {
        let lower = prompt.lowercased()
        return ["погод","пого до","пого да","прогноз погоди","температур","weather","forecast"].contains { lower.contains($0) }
    }
    static func isNews(_ prompt: String) -> Bool {
        let lower = prompt.lowercased()
        return ["новин","news"].contains { lower.contains($0) }
    }
    private static func data(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("SmartRay/0.4.3 (iOS; personal assistant)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RayError.failure("Сервіс актуальних даних недоступний.") }
        return bytes
    }
    private static func json(_ url: URL) async throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: await data(url)) as? [String: Any] else { throw RayError.failure("Неправильний формат відповіді сервісу.") }
        return result
    }
    private static func weatherCity(_ prompt: String) -> String? {
        let lower = prompt.lowercased()
        let forms = [("черкас","Черкаси"),("києв","Київ"),("київ","Київ"),("львов","Львів"),("львів","Львів"),("харков","Харків"),("харків","Харків"),("одес","Одеса"),("дніпр","Дніпро"),("запоріж","Запоріжжя"),("вінниц","Вінниця"),("полтав","Полтава"),("житомир","Житомир"),("чернігов","Чернігів"),("чернігів","Чернігів"),("терноп","Тернопіль"),("рівн","Рівне"),("луцьк","Луцьк"),("ужгород","Ужгород"),("хмельниц","Хмельницький"),("сумах","Суми"),("миколаєв","Миколаїв"),("херсон","Херсон"),("кропивниць","Кропивницький"),("чернівц","Чернівці"),("івано-франків","Івано-Франківськ")]
        if let match = forms.first(where: { lower.contains($0.0) }) { return match.1 }
        if let range = prompt.range(of: #"(?i)\b(?:в|у|для)\s+([\p{L}’'-]+(?:\s+[\p{L}’'-]+)?)\s*[?!.]*$"#, options: .regularExpression) {
            let phrase = String(prompt[range]).split(separator: " ").dropFirst().joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
            if !phrase.isEmpty && !["мене","нас","інтернеті","інтернету","місті"].contains(phrase.lowercased()) { return phrase }
        }
        if UserDefaults.standard.bool(forKey: "shareCity"),
           let city = UserDefaults.standard.string(forKey: "rayCity"), !city.isEmpty,
           let stamp = UserDefaults.standard.object(forKey: "rayCityDate") as? Date,
           Date().timeIntervalSince(stamp) < 1800 { return String(city.split(separator: ",").first ?? "") }
        return nil
    }
    private static func degrees(_ value: Double) -> String { "\(Int(value.rounded())) градусів Цельсія" }
    private static func condition(_ code: Int) -> String {
        switch code {
        case 0: return "ясно"
        case 1...2: return "мінлива хмарність"
        case 3: return "хмарно"
        case 45,48: return "туман"
        case 51...57: return "мряка"
        case 61...67,80...82: return "дощ"
        case 71...77,85...86: return "сніг"
        case 95...99: return "гроза"
        default: return "стан опадів не визначено"
        }
    }
    static func answer(_ prompt: String) async throws -> String? {
        if isWeather(prompt) {
            guard let city = weatherCity(prompt), !city.isEmpty else { return "Для якого міста подивитися погоду?" }
            var geo = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
            geo.queryItems = [.init(name:"name",value:city),.init(name:"count",value:"5"),.init(name:"language",value:"uk")]
            let places = try await json(geo.url!)
            guard let results = places["results"] as? [[String: Any]], let first = results.first,
                  let lat = first["latitude"] as? Double, let lon = first["longitude"] as? Double else { return "Не вдалося знайти місто «\(city)». Назви його в називному відмінку." }
            let label = first["name"] as? String ?? city
            var forecast = URLComponents(string:"https://api.open-meteo.com/v1/forecast")!
            forecast.queryItems = [.init(name:"latitude",value:String(lat)),.init(name:"longitude",value:String(lon)),.init(name:"current",value:"temperature_2m,weather_code,wind_speed_10m"),.init(name:"daily",value:"weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"),.init(name:"timezone",value:"auto"),.init(name:"wind_speed_unit",value:"ms"),.init(name:"forecast_days",value:"3")]
            let weather = try await json(forecast.url!)
            let lower = prompt.lowercased()
            let day = lower.contains("післязавтра") ? 2 : lower.contains("завтра") ? 1 : 0
            let reply: String
            if day > 0 || lower.contains("прогноз"), let daily = weather["daily"] as? [String:Any],
               let lows = daily["temperature_2m_min"] as? [Double], let highs = daily["temperature_2m_max"] as? [Double],
               let codes = daily["weather_code"] as? [Int], lows.indices.contains(day), highs.indices.contains(day), codes.indices.contains(day) {
                let name = day == 2 ? "Післязавтра" : day == 1 ? "Завтра" : "Сьогодні"
                reply = "\(name), \(label): від \(degrees(lows[day])) до \(degrees(highs[day])), \(condition(codes[day]))."
            } else if let current = weather["current"] as? [String:Any], let temp = current["temperature_2m"] as? Double, let code = current["weather_code"] as? Int {
                let wind = (current["wind_speed_10m"] as? Double).map { " Вітер приблизно \(Int($0.rounded())) метрів за секунду." } ?? ""
                reply = "Зараз, \(label): \(degrees(temp)), \(condition(code))." + wind
            } else { return "Не вдалося отримати прогноз для міста \(label)." }
            return reply + "\n\nДжерела:\nOpen-Meteo\nhttps://open-meteo.com/"
        }
        return nil
    }
    struct Headline { let title: String; let link: String; let date: Date }
    private final class RSS: NSObject, XMLParserDelegate {
        var items: [Headline] = []
        var field = "", value = "", title = "", link = "", pub = ""
        var inItem = false
        let formatter: DateFormatter = {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"; return f
        }()
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String:String]) {
            if name == "item" { inItem = true; title = ""; link = ""; pub = "" }
            if inItem && ["title","link","pubDate"].contains(name) { field = name; value = "" }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { if !field.isEmpty { value += string } }
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { if !field.isEmpty, let str = String(data: CDATABlock, encoding:.utf8) { value += str } }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if inItem && name == field {
                let clean = value.trimmingCharacters(in:.whitespacesAndNewlines)
                switch name { case "title": title = clean; case "link": link = clean; case "pubDate": pub = clean; default: break }
                field = ""
            }
            if name == "item" {
                if let date = formatter.date(from: pub), let url = URL(string: link), url.scheme == "https", !title.isEmpty { items.append(Headline(title:title,link:link,date:date)) }
                inItem = false; field = ""
            }
        }
    }
    static func headlines(_ prompt: String) async throws -> [Headline] {
        let lower = prompt.lowercased()
        let broad = ["які новини","що нового","останні новини","новини україни","новини в україні","новини сьогодні"].contains { lower.contains($0) }
        let url: URL
        if broad {
            url = URL(string:"https://www.pravda.com.ua/rss/view_news/")!
        } else {
            var c = URLComponents(string:"https://news.google.com/rss/search")!
            c.queryItems = [.init(name:"q",value:String(prompt.prefix(180))+" when:1d"),.init(name:"hl",value:"uk"),.init(name:"gl",value:"UA"),.init(name:"ceid",value:"UA:uk")]
            url = c.url!
        }
        let bytes = try await data(url)
        let parser = XMLParser(data: bytes), handler = RSS()
        parser.shouldResolveExternalEntities = false; parser.delegate = handler
        guard parser.parse() else { throw RayError.failure("Не вдалося прочитати новинну стрічку.") }
        let now = Date()
        return Array(handler.items.filter { now.timeIntervalSince($0.date) >= -300 && now.timeIntervalSince($0.date) < 86400 }.sorted { $0.date > $1.date }.prefix(4))
    }
}

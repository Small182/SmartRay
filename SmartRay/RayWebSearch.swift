import Foundation

// Independent implementation inspired by OpenVision's web-search fallback.
// HTML search is unofficial and may be unavailable or rate limited.
enum RayWebSearch {
    static func search(_ query: String) async -> String {
        var components = URLComponents(string: "https://html.duckduckgo.com/html/")!
        components.queryItems = [URLQueryItem(name: "q", value: String(query.prefix(600))), URLQueryItem(name: "kl", value: "ua-uk")]
        guard let url = components.url else { return "" }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Version/18.0 Mobile Safari/604.1", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8),
              let regex = try? NSRegularExpression(pattern: #"class=["'][^"']*\bresult__snippet\b[^"']*["'][^>]*>(.*?)</a>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return "" }
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        let snippets = matches.prefix(5).compactMap { match -> String? in
            guard let range = Range(match.range(at: 1), in: html) else { return nil }
            var value = String(html[range]).replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            for (entity, decoded) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">")] {
                value = value.replacingOccurrences(of: entity, with: decoded)
            }
            value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.count > 20 ? String(value.prefix(500)) : nil
        }
        return snippets.joined(separator: "\n")
    }
}

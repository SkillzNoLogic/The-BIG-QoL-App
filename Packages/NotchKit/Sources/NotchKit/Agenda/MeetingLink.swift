import Foundation
import AppKit

/// Finds the link that joins a video call in an event's fields.
enum MeetingLink {
    enum Service: String, CaseIterable {
        case zoom = "Zoom", meet = "Google Meet", teams = "Teams", webex = "Webex", facetime = "FaceTime", slack = "Slack", whereby = "Whereby", around = "Jitsi", discord = "Discord"
        var pattern: String {
            switch self {
            case .zoom: #"https?://(?:[\w-]+\.)*zoom(?:gov)?\.(?:us|com)/(?:j|my|w|s|wc/join)/[^\s<>"')\]]+"#
            case .meet: #"https?://meet\.google\.com/(?:[a-z]{3}-[a-z]{4}-[a-z]{3}|lookup/[\w-]+)[^\s<>"')\]]*"#
            case .teams: #"https?://(?:teams\.microsoft\.com/(?:l/meetup-join|meet)/|teams\.live\.com/meet/)[^\s<>"')\]]+"#
            case .webex: #"https?://(?:[\w-]+\.)*webex\.com/(?:meet|join|[\w.-]+/j\.php|[\w-]+/(?:meet|j\.php))[^\s<>"')\]]*"#
            case .facetime: #"https?://facetime\.apple\.com/join[^\s<>"')\]]*"#
            case .slack: #"https?://app\.slack\.com/huddle/[^\s<>"')\]]+"#
            case .whereby: #"https?://(?:[\w-]+\.)*whereby\.com/[^\s<>"')\]]+"#
            case .around: #"https?://meet\.jit\.si/[^\s<>"')\]]+"#
            case .discord: #"https?://(?:discord\.gg|discord\.com/(?:invite|channels))/[^\s<>"')\]]+"#
            }
        }
    }
    static func find(in fields: [String?]) -> (url: URL, service: Service)? {
        for f in fields.compactMap({ $0 }) where !f.isEmpty {
            let text = unwrap(f.replacingOccurrences(of: "&amp;", with: "&"))
            for s in Service.allCases {
                guard let r = text.range(of: s.pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
                let raw = String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;>"))
                if let u = URL(string: raw) { return (u, s) }
            }
        }
        return nil
    }
    /// Outlook "safe links" and Google redirects hide the real address in a parameter.
    private static func unwrap(_ s: String) -> String {
        guard s.contains("safelinks.protection.outlook.com") || s.contains("google.com/url?") else { return s }
        return s + " " + (s.removingPercentEncoding ?? "")
    }
    /// Opens the desktop app directly where the link format is documented.
    static func appURL(_ u: URL, _ s: Service) -> URL {
        guard s == .zoom, let c = URLComponents(url: u, resolvingAgainstBaseURL: false), c.path.hasPrefix("/j/"), let host = c.host else { return u }
        let id = c.path.dropFirst(3).filter(\.isNumber)
        guard !id.isEmpty else { return u }
        var z = URLComponents(); z.scheme = "zoommtg"; z.host = host; z.path = "/join"
        z.queryItems = [.init(name: "confno", value: String(id))] + (c.queryItems?.filter { $0.name == "pwd" } ?? [])
        return z.url ?? u
    }
    @MainActor static func open(_ u: URL, _ s: Service) {
        let app = appURL(u, s)
        NSWorkspace.shared.open(app != u && NSWorkspace.shared.urlForApplication(toOpen: app) != nil ? app : u)
    }
}

/// Splits "Call Anna tomorrow at 3pm" into a title and a date.
enum NaturalDate {
    static func parse(_ s: String, now: Date = .now, calendar: Calendar = .current) -> (title: String, date: Date?, hasTime: Bool) {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // NSDataDetector does not know "in 20 minutes".
        if let r = trimmed.range(of: #"(?i)\bin\s+(\d{1,4}|an?)\s*(minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|w)\b"#, options: .regularExpression) {
            let words = trimmed[r].lowercased().dropFirst(2).trimmingCharacters(in: .whitespaces)
            let n = Int(words.prefix { $0.isNumber }) ?? 1
            let unit = words.drop { $0.isNumber }.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: #"^an?\s+"#, with: "", options: .regularExpression)
            let comp: Calendar.Component = unit.hasPrefix("h") ? .hour : unit.hasPrefix("d") ? .day : unit.hasPrefix("w") ? .weekOfYear : .minute
            let d = calendar.date(byAdding: comp, value: n, to: now)
            return (tidy(trimmed.replacingCharacters(in: r, with: " ")), d, comp == .minute || comp == .hour)
        }
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
              let m = det.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)), let date = m.date, let r = Range(m.range, in: trimmed) else { return (tidy(trimmed), nil, false) }
        let words = trimmed[r].lowercased()
        let timed = words.range(of: #"\d\s*(am|pm|a\.m|p\.m|h\b|o'clock)|\d{1,2}[:.]\d{2}|\bat\s+\d|noon|midnight|tonight|morning|afternoon|evening"#, options: .regularExpression) != nil
        var result = date
        // "3pm" when it is already 5 means tomorrow.
        if timed, date < now, calendar.isDate(date, inSameDayAs: now), words.range(of: "today", options: .caseInsensitive) == nil { result = calendar.date(byAdding: .day, value: 1, to: date) ?? date }
        return (tidy(trimmed.replacingCharacters(in: r, with: " ")), timed ? result : calendar.startOfDay(for: result), timed)
    }
    private static func tidy(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"(?i)\s+(at|on|by|due)$"#, with: "", options: .regularExpression)
    }
}

extension Date {
    /// "now", "in 5 min", "in 2 h", "Tue 14:00"
    func relativeShort(from now: Date = .now) -> String {
        let s = timeIntervalSince(now)
        if s <= 30 { return "now" }
        if s < 3600 { return "in \(Int((s / 60).rounded(.up))) min" }
        if s < 6 * 3600 { let m = Int(s / 60); return m % 60 == 0 ? "in \(m / 60) h" : "in \(m / 60) h \(m % 60) m" }
        return Calendar.current.isDate(self, inSameDayAs: now) ? formatted(.dateTime.hour().minute()) : formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

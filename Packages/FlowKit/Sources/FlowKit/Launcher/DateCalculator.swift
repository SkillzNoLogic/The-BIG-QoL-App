import Foundation

/// "today + 3 weeks", "days until 25 dec", "2026-12-25 - today", "time in tokyo", "90 min from now".
enum DateCalculator {
    struct Answer: Equatable { let text: String; let detail: String }
    private static let units: [String: Calendar.Component] = ["second": .second, "sec": .second, "minute": .minute, "min": .minute, "hour": .hour, "hr": .hour, "h": .hour, "day": .day,
        "week": .weekOfYear, "month": .month, "year": .year, "workday": .weekday, "business day": .weekday]

    static func evaluate(_ s: String, now: Date = Date(), calendar cal: Calendar = .current) -> Answer? {
        let t = s.lowercased().trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "?="))
        guard t.count > 3, t.count < 80 else { return nil }
        if let m = t.firstMatch(of: /^(?:what )?time (?:in|at) (.+)$/) { return worldTime(String(m.1), now) }
        if let m = t.firstMatch(of: /^(?:how many )?(days|weeks|hours)? ?(until|till|to|since) (.+)$/), m.1 != nil || m.2 != "to" {
            let past = m.2 == "since"
            guard let d = date(String(m.3), now: now, cal, prefer: past ? .past : .future) else { return nil }
            return span(past ? d : now, past ? now : d, unit: m.1.map(String.init) ?? "days", named: d, cal)
        }
        if let m = t.firstMatch(of: /^(?:days )?between (.+?) and (.+)$/), let a = date(String(m.1), now: now, cal), let b = date(String(m.2), now: now, cal) { return span(a, b, unit: "days", named: b, cal) }
        if let m = t.firstMatch(of: /^(?:in )?(\d{1,6}) ?([a-z ]+?)s?(?: from (now|today)| (ago))?$/), t.hasPrefix("in ") || m.3 != nil || m.4 != nil {
            return shifted(now, Int(m.1)! * (m.4 != nil ? -1 : 1), String(m.2), cal)
        }
        if let m = t.firstMatch(of: /^(.+?) ?([+-]) ?(\d{1,6}) ?([a-z ]+?)s?$/), let d = date(String(m.1), now: now, cal) {
            return shifted(d, Int(m.3)! * (m.2 == "-" ? -1 : 1), String(m.4), cal)
        }
        if let m = t.firstMatch(of: /^(.+?) - (.+)$/), let a = date(String(m.1), now: now, cal), let b = date(String(m.2), now: now, cal) { return span(b, a, unit: "days", named: a, cal) }
        if t != "now", let d = date(t, now: now, cal), !t.allSatisfy({ $0.isNumber || $0 == " " }) {
            return Answer(text: d.formatted(date: .complete, time: .omitted), detail: "Week \(cal.component(.weekOfYear, from: d))")
        }
        return nil
    }

    private static func shifted(_ d: Date, _ n: Int, _ unit: String, _ cal: Calendar) -> Answer? {
        var u = unit.trimmed; if u.hasSuffix("s") { u.removeLast() }
        guard let c = units[u] else { return nil }
        let r: Date?
        if c == .weekday {
            guard abs(n) <= 5000 else { return nil }
            var x = d, left = abs(n)
            while left > 0 { x = cal.date(byAdding: .day, value: n < 0 ? -1 : 1, to: x) ?? x; if !cal.isDateInWeekend(x) { left -= 1 } }
            r = x
        } else { r = cal.date(byAdding: c, value: n, to: d) }
        guard let r else { return nil }
        let timed = [.second, .minute, .hour].contains(c)
        return Answer(text: r.formatted(date: timed ? .abbreviated : .complete, time: timed ? .shortened : .omitted), detail: "\(n > 0 ? "+" : "")\(n) \(u)\(abs(n) == 1 ? "" : "s")")
    }
    private static func span(_ a: Date, _ b: Date, unit: String, named d: Date, _ cal: Calendar) -> Answer? {
        let label = d.formatted(date: .complete, time: .omitted)
        if unit == "hours" { return Answer(text: "\(cal.dateComponents([.hour], from: a, to: b).hour ?? 0) hours", detail: label) }
        let n = cal.dateComponents([.day], from: cal.startOfDay(for: a), to: cal.startOfDay(for: b)).day ?? 0
        if unit == "weeks" { return Answer(text: "\(n / 7) weeks \(n % 7) days", detail: label) }
        return Answer(text: "\(n) day\(abs(n) == 1 ? "" : "s")", detail: label)
    }

    enum Preference { case past, future, nearest }
    static func date(_ s: String, now: Date = Date(), _ cal: Calendar = .current, prefer: Preference = .nearest) -> Date? {
        let t = s.trimmed.lowercased()
        let today = cal.startOfDay(for: now)
        switch t {
        case "now": return now
        case "today": return today
        case "tomorrow": return cal.date(byAdding: .day, value: 1, to: today)
        case "yesterday": return cal.date(byAdding: .day, value: -1, to: today)
        case "christmas": return date("25 dec", now: now, cal, prefer: prefer)
        case "new year", "new years": return date("1 jan", now: now, cal, prefer: .future)
        default: break
        }
        var word = t, offset = 0
        for (p, o) in [("next ", 0), ("last ", -7), ("this ", 0)] where t.hasPrefix(p) { word = String(t.dropFirst(p.count)); offset = o }
        let names = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        if word.count >= 3, let i = names.firstIndex(where: { $0 == word || $0.prefix(3) == word }) {
            var delta = (i + 1 - cal.component(.weekday, from: today) + 7) % 7
            if delta == 0 && offset == 0 && t.hasPrefix("next") { delta = 7 }
            if offset < 0 && delta == 0 { delta = 0 }
            return cal.date(byAdding: .day, value: delta + (offset < 0 || (prefer == .past && delta > 0) ? -7 : 0), to: today)
        }
        func make(_ y: Int?, _ m: Int, _ d: Int) -> Date? {
            guard (1...12).contains(m), (1...31).contains(d) else { return nil }
            let year = y ?? cal.component(.year, from: now)
            func at(_ y: Int) -> Date? {
                guard let r = cal.date(from: DateComponents(year: y, month: m, day: d)), cal.component(.day, from: r) == d else { return nil }
                return r
            }
            guard let r = at(year) else { return nil }
            guard y == nil else { return r }
            if prefer == .future, r < today { return at(year + 1) }
            if prefer == .past, r > today { return at(year - 1) }
            return r
        }
        if let m = t.firstMatch(of: /^(\d{4})-(\d{1,2})-(\d{1,2})$/) { return make(Int(m.1), Int(m.2)!, Int(m.3)!) }
        if let m = t.firstMatch(of: /^(\d{1,2})[.\/](\d{1,2})(?:[.\/](\d{4}))?\.?$/) {
            let dayFirst = t.contains(".") || DateFormatter.dateFormat(fromTemplate: "dM", options: 0, locale: cal.locale ?? .current)?.hasPrefix("d") ?? true
            let a = Int(m.1)!, b = Int(m.2)!
            return make(m.3.flatMap { Int($0) }, dayFirst ? b : a, dayFirst ? a : b)
        }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        let full = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        func month(_ s: Substring) -> Int? { months.firstIndex(of: String(s)).map { $0 + 1 } ?? full.firstIndex(of: String(s)).map { $0 + 1 } ?? (s == "sept" ? 9 : nil) }
        if let m = t.firstMatch(of: /^(\d{1,2})(?:st|nd|rd|th|\.)? (?:of )?([a-z]+)(?:,? (\d{4}))?$/), let mo = month(m.2) { return make(m.3.flatMap { Int($0) }, mo, Int(m.1)!) }
        if let m = t.firstMatch(of: /^([a-z]+) (\d{1,2})(?:st|nd|rd|th)?(?:,? (\d{4}))?$/), let mo = month(m.1) { return make(m.3.flatMap { Int($0) }, mo, Int(m.2)!) }
        return nil
    }

    private static func worldTime(_ city: String, _ now: Date) -> Answer? {
        let q = FuzzyMatcher.fold(city).replacingOccurrences(of: " ", with: "_")
        let aliases = ["san_francisco": "America/Los_Angeles", "sf": "America/Los_Angeles", "la": "America/Los_Angeles", "seattle": "America/Los_Angeles", "nyc": "America/New_York", "boston": "America/New_York",
                       "washington": "America/New_York", "miami": "America/New_York", "beijing": "Asia/Shanghai", "delhi": "Asia/Kolkata", "mumbai": "Asia/Kolkata", "bangalore": "Asia/Kolkata", "utc": "UTC", "gmt": "GMT",
                       "munich": "Europe/Berlin", "hamburg": "Europe/Berlin", "barcelona": "Europe/Madrid", "milan": "Europe/Rome", "geneva": "Europe/Zurich", "india": "Asia/Kolkata", "japan": "Asia/Tokyo", "uk": "Europe/London", "austin": "America/Chicago"]
        let ids = TimeZone.knownTimeZoneIdentifiers
        guard let id = aliases[q] ?? ids.first(where: { FuzzyMatcher.fold($0.split(separator: "/").last.map(String.init) ?? "") == q }), let z = TimeZone(identifier: id) else { return nil }
        var f = Date.FormatStyle(date: .omitted, time: .shortened); f.timeZone = z
        var day = Date.FormatStyle(date: .abbreviated, time: .omitted); day.timeZone = z
        let h = Double(z.secondsFromGMT(for: now) - TimeZone.current.secondsFromGMT(for: now)) / 3600
        return Answer(text: now.formatted(f), detail: "\(now.formatted(day)), \(h == 0 ? "same time as here" : "\(h > 0 ? "+" : "")\(h.formatted()) h from here") · \(id)")
    }
}

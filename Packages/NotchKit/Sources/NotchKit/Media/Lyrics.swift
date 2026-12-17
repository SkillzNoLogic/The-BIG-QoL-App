import Foundation

struct LyricLine: Equatable, Codable {
    var time: Double
    var text: String
}

enum LRC {
    /// Handles several time stamps per line, `[offset:ms]`, word-level `<mm:ss.xx>` tags, CRLF and unordered lines.
    static func parse(_ s: String) -> [LyricLine] {
        var out: [LyricLine] = [], offset = 0.0
        for raw in s.components(separatedBy: .newlines) {
            var rest = Substring(raw.trimmingCharacters(in: .whitespaces)), times: [Double] = []
            while rest.first == "[", let end = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<end]
                if let t = seconds(tag) { times.append(t) }
                else if times.isEmpty, tag.lowercased().hasPrefix("offset:"), let ms = Double(tag.dropFirst(7).trimmingCharacters(in: .whitespaces)) { offset = ms / 1000 }
                else { break }
                rest = rest[rest.index(after: end)...].drop { $0 == " " }
            }
            guard !times.isEmpty else { continue }
            let text = rest.replacingOccurrences(of: "<\\d+:\\d+(?:[.:]\\d+)?>\\s?", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            out += times.map { LyricLine(time: $0, text: text) }
        }
        // A positive offset means: show earlier.
        return out.map { LyricLine(time: max(0, $0.time - offset), text: $0.text) }.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }
    /// "01:02.50", "1:02:50", "01:02"
    static func seconds(_ s: some StringProtocol) -> Double? {
        let p = s.split(separator: ":", omittingEmptySubsequences: false)
        guard p.count == 2 || p.count == 3, let m = Int(p[0]), m >= 0, p[1].first?.isNumber == true, let sec = Double(p[1]), sec < 60 else { return nil }
        var t = Double(m) * 60 + sec
        if p.count == 3 { guard let f = Double("0." + p[2]) else { return nil }; t += f }
        return t
    }
    /// Index of the line being sung, nil before the first.
    static func index(_ lines: [LyricLine], at t: Double) -> Int? {
        var lo = 0, hi = lines.count
        while lo < hi { let m = (lo + hi) / 2; if lines[m].time <= t { lo = m + 1 } else { hi = m } }
        return lo == 0 ? nil : lo - 1
    }
}

struct LRCLibTrack: Decodable {
    var trackName: String?, artistName: String?, duration: Double?, instrumental: Bool?, plainLyrics: String?, syncedLyrics: String?
    /// Best of several search results: synced first, then the closest length; anything too different is another recording.
    static func best(_ r: [LRCLibTrack], duration: Double) -> LRCLibTrack? {
        r.filter { ($0.syncedLyrics ?? $0.plainLyrics) != nil && (duration <= 0 || abs(($0.duration ?? duration) - duration) <= 8) }
            .min { a, b in
                func rank(_ t: LRCLibTrack) -> Double { (t.syncedLyrics == nil ? 1000 : 0) + abs((t.duration ?? duration) - duration) }
                return rank(a) < rank(b)
            }
    }
    /// "Song (Official Video) [4K]" → "Song"
    static func clean(_ title: String) -> String {
        let t = title.replacingOccurrences(of: "\\s*[\\(\\[][^\\)\\]]*(official|video|audio|lyric|remaster|feat|ft\\.|visuali[sz]er|4k|hd)[^\\)\\]]*[\\)\\]]", with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? title : t
    }
}

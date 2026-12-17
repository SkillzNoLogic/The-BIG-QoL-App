import Foundation

/// Ranks candidates the way people type: prefix, then word starts and initials, then anything in order.
enum FuzzyMatcher {
    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }

    /// 0…1000, or nil when `query` does not match. Every word of the query must match.
    static func score(_ query: String, _ candidate: String) -> Double? { score(prepared: Array(fold(query.trimmed)), Candidate(candidate)) }

    /// Pre-folded candidate; building it once keeps typing fast with thousands of entries.
    struct Candidate {
        let chars: [Character]
        let starts: [Int]
        init(_ s: String) {
            // Find word starts before folding, as camel case would be lost.
            var out: [Character] = [], starts: [Int] = [], prev: Character?
            for c in s {
                let isStart: Bool
                if let p = prev {
                    isStart = (c.isLetter || c.isNumber) && (!(p.isLetter || p.isNumber) || (c.isUppercase && !p.isUppercase) || (c.isNumber != p.isNumber))
                } else { isStart = true }
                if isStart { starts.append(out.count) }
                out.append(contentsOf: FuzzyMatcher.fold(String(c))); prev = c
            }
            chars = out; self.starts = starts
        }
    }

    static func score(prepared q: [Character], _ c: Candidate) -> Double? {
        guard !q.isEmpty else { return 0 }
        if let s = single(q, c) { return s }
        let words = q.split(separator: " ")
        guard words.count > 1 else { return nil }
        var sum = 0.0
        for w in words { guard let s = single(Array(w), c) else { return nil }; sum += s }
        return sum / Double(words.count) * 0.9
    }

    private static func single(_ q: [Character], _ c: Candidate) -> Double? {
        let t = c.chars, n = q.count
        guard n <= t.count else { return nil }
        let brevity = 60 * Double(n) / Double(t.count)
        if t.starts(with: q) { return n == t.count ? 1000 : 880 + brevity }
        var best: Double?
        for s in c.starts.dropFirst() where s + n <= t.count && t[s..<(s + n)].elementsEqual(q) { best = 760 + brevity; break }
        if n >= 2, let skipped = initials(q, c) { best = max(best ?? 0, (skipped == 0 ? 790 : 700) + brevity) }
        if best == nil, n >= 2, let i = firstIndex(of: q, in: t) { best = 560 + brevity - min(Double(i), 40) }
        return best ?? subsequence(q, c).map { $0 + brevity }
    }

    /// "vsc" → Visual Studio Code; also "vstc": each word may contribute several leading letters.
    /// Returns how many words were passed over, at most one.
    private static func initials(_ q: [Character], _ c: Candidate) -> Int? {
        func go(_ qi: Int, _ si: Int, _ skipped: Int) -> Int? {
            if qi == q.count { return skipped }
            for s in si..<max(si, min(c.starts.count, si + 2 - skipped)) where c.chars[c.starts[s]] == q[qi] {
                var n = 1
                while true {
                    if let r = go(qi + n, s + 1, skipped + s - si) { return r }
                    let p = c.starts[s] + n
                    guard qi + n < q.count, p < c.chars.count, c.chars[p] == q[qi + n], n < 4 else { break }
                    n += 1
                }
            }
            return nil
        }
        guard q.count <= 12, c.starts.count <= 24 else { return nil }
        return go(0, 0, 0)
    }

    private static func firstIndex(of q: [Character], in t: [Character]) -> Int? {
        (0...(t.count - q.count)).first { i in t[i] == q[0] && t[i..<(i + q.count)].elementsEqual(q) }
    }

    /// Letters in order. Rejected when they are scattered, which only produces noise.
    private static func subsequence(_ q: [Character], _ c: Candidate) -> Double? {
        guard q.count >= 2 else { return nil }
        let starts = Set(c.starts)
        var i = 0, gaps = 0, last = -1, bonus = 0.0
        for (j, ch) in c.chars.enumerated() where i < q.count && ch == q[i] {
            if last >= 0 { gaps += j - last - 1 }
            if starts.contains(j) { bonus += 25 }
            last = j; i += 1
        }
        guard i == q.count, gaps <= q.count * 3 else { return nil }
        return max(60, 360 - Double(gaps) * 18 + min(bonus, 120))
    }
}

/// Learns what the user picks. Recent and frequent choices rise; picks made for the same typed text rise most.
struct UsageLearning: Codable, Equatable {
    struct Entry: Codable, Equatable { var weight: Double; var last: Date }
    private(set) var items: [String: Entry] = [:]
    private(set) var queries: [String: [String: Int]] = [:]
    static let halfLife: TimeInterval = 7 * 86400

    mutating func record(_ id: String, query: String, now: Date = Date()) {
        items[id] = Entry(weight: current(id, now) + 1, last: now)
        let q = String(FuzzyMatcher.fold(query.trimmed).prefix(24))
        if !q.isEmpty { queries[q, default: [:]][id, default: 0] += 1 }
        if items.count > 2000 { items = items.filter { current($0.key, now) > 0.05 } }
        if queries.count > 1000 { queries = queries.filter { $0.value.values.reduce(0, +) > 1 } }
    }
    mutating func forget(_ id: String) { items[id] = nil; for k in queries.keys { queries[k]?[id] = nil } }
    private func current(_ id: String, _ now: Date) -> Double {
        guard let e = items[id] else { return 0 }
        return e.weight * pow(0.5, max(0, now.timeIntervalSince(e.last)) / Self.halfLife)
    }
    /// Never large enough to lift a scattered match over a prefix match by frequency alone.
    func boost(_ id: String, query: String, now: Date = Date()) -> Double {
        let f = 140 * (1 - exp(-current(id, now) / 4))
        let q = String(FuzzyMatcher.fold(query.trimmed).prefix(24))
        let learned = q.isEmpty ? 0 : min(220, Double(queries[q]?[id] ?? 0) * 110)
        return f + learned
    }
    func frequent(_ n: Int, now: Date = Date()) -> [String] {
        let weighted: [(id: String, weight: Double)] = items.keys.map { (id: $0, weight: current($0, now)) }.filter { $0.weight > 0.05 }
        return weighted.sorted { a, b in a.weight == b.weight ? a.id < b.id : a.weight > b.weight }.prefix(n).map { $0.id }
    }
}

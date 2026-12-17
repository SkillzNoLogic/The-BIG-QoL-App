import Foundation
import AppKit
import QoLCore

/// Understands "pdf budget", "kind:image in:downloads", "ext:swift content:parser modified:week".
struct FileQuery: Equatable {
    var terms: [String] = []
    var kind: String?
    var ext: String?
    var folder: String?
    var content: String?
    var since: Date?

    static let kinds: [String: [String]] = [
        "pdf": ["com.adobe.pdf"], "image": ["public.image"], "video": ["public.movie"], "audio": ["public.audio"], "folder": ["public.folder"],
        "document": ["public.composite-content", "com.apple.iwork.pages.sffpages", "org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc", "public.rtf", "net.daringfireball.markdown"],
        "spreadsheet": ["public.spreadsheet"], "presentation": ["public.presentation"], "archive": ["public.archive"], "code": ["public.source-code"], "text": ["public.text"], "app": ["com.apple.application"],
    ]
    private static let words: [String: String] = ["pdf": "pdf", "pdfs": "pdf", "image": "image", "images": "image", "photo": "image", "photos": "image", "picture": "image", "pictures": "image", "video": "video", "videos": "video",
        "movie": "video", "movies": "video", "audio": "audio", "music": "audio", "song": "audio", "songs": "audio", "folder": "folder", "folders": "folder", "doc": "document", "docs": "document", "document": "document", "documents": "document",
        "sheet": "spreadsheet", "spreadsheet": "spreadsheet", "spreadsheets": "spreadsheet", "excel": "spreadsheet", "slides": "presentation", "presentation": "presentation", "presentations": "presentation",
        "zip": "archive", "archive": "archive", "archives": "archive", "code": "code", "text": "text", "app": "app", "apps": "app"]

    init() {}
    init(_ s: String, now: Date = Date(), calendar: Calendar = .current) {
        for t in Self.tokens(s) {
            if let c = t.firstIndex(of: ":"), c != t.startIndex {
                let v = String(t[t.index(after: c)...])
                switch t[..<c].lowercased() {
                case "kind", "type": kind = Self.words[v.lowercased()] ?? kind; continue
                case "ext": ext = v.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")); continue
                case "in": folder = v; continue
                case "content", "contains": content = v; continue
                case "modified", "date", "since":
                    let day = calendar.startOfDay(for: now)
                    switch v.lowercased() {
                    case "today": since = day
                    case "yesterday": since = calendar.date(byAdding: .day, value: -1, to: day)
                    case "week": since = calendar.date(byAdding: .day, value: -7, to: day)
                    case "month": since = calendar.date(byAdding: .month, value: -1, to: day)
                    case "year": since = calendar.date(byAdding: .year, value: -1, to: day)
                    default: since = Dates.day(v, calendar)
                    }
                    continue
                default: break
                }
            }
            if t.hasPrefix("."), t.count > 1, t.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber }), ext == nil { ext = t.dropFirst().lowercased(); continue }
            terms.append(t)
        }
        // "pdf budget" or "budget pdf": a kind word next to something to look for.
        if kind == nil, terms.count > 1 {
            if let k = Self.words[terms[0].lowercased()] { kind = k; terms.removeFirst() }
            else if let k = Self.words[terms[terms.count - 1].lowercased()] { kind = k; terms.removeLast() }
        }
    }
    var isEmpty: Bool { terms.isEmpty && kind == nil && ext == nil && content == nil && since == nil }

    private static func tokens(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false
        for c in s {
            if c == "\"" || c == "“" || c == "”" { quoted.toggle() }
            else if c.isWhitespace && !quoted { if !cur.isEmpty { out.append(cur); cur = "" } }
            else { cur.append(c) }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// `*`, `?` and `\` in typed text are literals, not wildcards.
    static func likeEscape(_ s: String) -> String { s.reduce(into: "") { if "*?\\".contains($1) { $0.append("\\") }; $0.append($1) } }

    func predicate(searchContents: Bool) -> NSPredicate? {
        guard !isEmpty else { return nil }
        var all: [NSPredicate] = []
        for t in terms {
            let p = "*\(Self.likeEscape(t))*"
            let byName = NSPredicate(format: "kMDItemFSName LIKE[cd] %@ OR kMDItemDisplayName LIKE[cd] %@", p, p)
            all.append(searchContents && t.count > 2
                ? NSCompoundPredicate(orPredicateWithSubpredicates: [byName, NSPredicate(format: "kMDItemTextContent LIKE[cd] %@", "\(Self.likeEscape(t))*")]) : byName)
        }
        if let content { for w in content.split(separator: " ") { all.append(NSPredicate(format: "kMDItemTextContent LIKE[cd] %@", "\(Self.likeEscape(String(w)))*")) } }
        if let k = kind.flatMap({ Self.kinds[$0] }) {
            // NSMetadataQuery raises an exception for a compound predicate with a single part.
            let p = k.map { NSPredicate(format: "kMDItemContentTypeTree == %@", $0) }; all.append(p.count == 1 ? p[0] : NSCompoundPredicate(orPredicateWithSubpredicates: p))
        }
        if let ext { all.append(NSPredicate(format: "kMDItemFSName LIKE[cd] %@", "*.\(Self.likeEscape(ext))")) }
        if let since { all.append(NSPredicate(format: "kMDItemFSContentChangeDate >= %@", since as NSDate)) }
        return all.count == 1 ? all[0] : NSCompoundPredicate(andPredicateWithSubpredicates: all)
    }

    func scope(default roots: [String], home: String = NSHomeDirectory()) -> [String] {
        guard let folder else { return roots }
        let p = (folder as NSString).expandingTildeInPath
        if p.hasPrefix("/") { return [p] }
        // ~/Downloads, or the name of a folder directly under a search root.
        return ([home] + roots).map { "\($0)/\(folder)" }.first { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && d.boolValue }.map { [$0] } ?? roots
    }

    static func excluded(_ path: String, _ rules: [String], home: String = NSHomeDirectory()) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        return rules.contains { r in
            let x = r.trimmed
            if x.isEmpty { return false }
            if x.hasPrefix("~") || x.hasPrefix("/") { let f = x.hasPrefix("~") ? home + x.dropFirst() : x; return path == f || path.hasPrefix(f.hasSuffix("/") ? f : f + "/") }
            return parts.contains(x)
        }
    }
}

struct FileHit: Equatable, Sendable { let path: String; let name: String; let modified: Date?; let used: Date? }

/// Live Spotlight query with our own filtering and ranking.
@MainActor final class FileSearch {
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var deadline: DispatchWorkItem?

    func run(_ q: FileQuery, roots: [String], exclusions: [String], contents: Bool, limit: Int, learning: UsageLearning, _ done: @escaping @MainActor ([FileHit]) -> Void) {
        cancel()
        guard let p = q.predicate(searchContents: contents) else { done([]); return }
        let m = NSMetadataQuery()
        m.predicate = p
        m.searchScopes = q.scope(default: roots).map { URL(fileURLWithPath: $0) }
        m.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSContentChangeDateKey, ascending: false)]
        m.notificationBatchingInterval = 0.15
        query = m
        let deliver: @MainActor (Bool) -> Void = { [weak self, weak m] finished in
            guard let self, let m, self.query === m else { return }
            m.disableUpdates()
            var hits: [FileHit] = []
            for i in 0..<min(m.resultCount, 1500) {
                guard let r = m.result(at: i) as? NSMetadataItem, let path = r.value(forAttribute: NSMetadataItemPathKey) as? String,
                      !FileQuery.excluded(path, exclusions) else { continue }
                hits.append(FileHit(path: path, name: (path as NSString).lastPathComponent, modified: r.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date,
                                    used: r.value(forAttribute: "kMDItemLastUsedDate") as? Date))
            }
            if finished { self.cancel() } else { m.enableUpdates() }
            done(Self.rank(hits, q, learning, limit: limit))
        }
        for (n, last) in [(NSNotification.Name.NSMetadataQueryGatheringProgress, false), (.NSMetadataQueryDidFinishGathering, true)] {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: m, queue: .main) { _ in MainActor.assumeIsolated { deliver(last) } })
        }
        m.start()
        let w = DispatchWorkItem { deliver(true) }
        deadline = w; DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }
    func cancel() {
        deadline?.cancel(); deadline = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        query?.stop(); query = nil
    }

    nonisolated static func rank(_ hits: [FileHit], _ q: FileQuery, _ learning: UsageLearning, limit: Int, now: Date = Date()) -> [FileHit] {
        let term = Array(FuzzyMatcher.fold(q.terms.joined(separator: " ")))
        let text = q.terms.joined(separator: " ")
        func value(_ h: FileHit) -> Double {
            // A name match beats a content-only match.
            var s: Double = term.isEmpty ? 300 : FuzzyMatcher.score(prepared: term, .init((h.name as NSString).deletingPathExtension)) ?? 120
            if let d = [h.used, h.modified].compactMap({ $0 }).max() { let age: Double = max(0, now.timeIntervalSince(d)); s += 160 * exp(-age / (30 * 86400)) }
            let depth = h.path.split(separator: "/").count
            return s - Double(depth) * 4 + learning.boost("file:" + h.path, query: text, now: now)
        }
        let scored: [(FileHit, Double)] = hits.map { ($0, value($0)) }
        return scored.sorted { a, b in a.1 == b.1 ? a.0.path < b.0.path : a.1 > b.1 }.prefix(limit).map(\.0)
    }
}

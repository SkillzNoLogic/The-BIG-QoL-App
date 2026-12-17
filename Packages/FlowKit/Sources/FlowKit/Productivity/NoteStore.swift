import Foundation
import QoLCore

struct NoteFile: Identifiable, Equatable, Sendable {
    let url: URL; var title: String; var preview: String; var modified: Date
    var id: String { url.path }
}

/// Plain Markdown files in one folder. The file name is the title.
enum NoteStore {
    static func safeName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|#^[]").union(.controlCharacters).union(.newlines)
        var t = s.components(separatedBy: bad).joined(separator: " ").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmed
        while let c = t.first, c == "." || c == " " { t.removeFirst() }
        return String(t.prefix(80)).trimmed.nilIfEmpty ?? "Untitled"
    }
    static func unique(_ name: String, in dir: URL, ext: String = "md", except: URL? = nil) -> URL {
        var u = dir.appendingPathComponent("\(name).\(ext)"), n = 2
        while FileManager.default.fileExists(atPath: u.path), u.standardizedFileURL.path.lowercased() != except?.standardizedFileURL.path.lowercased() { u = dir.appendingPathComponent("\(name) \(n).\(ext)"); n += 1 }
        return u
    }
    static func title(of text: String) -> String {
        let l = text.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init) ?? ""
        return safeName(l.replacingOccurrences(of: "^\\s*(#{1,6}|[-*+]|\\d+\\.)\\s+", with: "", options: .regularExpression).replacingOccurrences(of: "*", with: ""))
    }
    static func list(_ dir: URL) -> [NoteFile] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []).compactMap { u in
            guard ["md", "markdown", "txt"].contains(u.pathExtension.lowercased()), let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
            var head = ""
            if let h = try? FileHandle(forReadingFrom: u) { head = String(decoding: (try? h.read(upToCount: 600)) ?? Data(), as: UTF8.self); try? h.close() }
            let lines = head.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return NoteFile(url: u, title: u.deletingPathExtension().lastPathComponent, preview: String(lines.dropFirst().first ?? lines.first ?? "").replacingOccurrences(of: "#", with: "").trimmed, modified: v.contentModificationDate ?? .distantPast)
        }.sorted { $0.modified > $1.modified }
    }
    static func modified(_ u: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date }

    enum SaveResult: Equatable { case saved(URL), conflict(copy: URL) }
    /// `known` is the file's date when the text was loaded. If another app wrote in between, our text goes to a copy and nothing is lost.
    static func save(_ text: String, to url: URL, known: Date?) throws -> SaveResult {
        if let known, let now = modified(url), now.timeIntervalSince(known) > 0.01, (try? String(contentsOf: url, encoding: .utf8)) != text {
            let c = unique("\(url.deletingPathExtension().lastPathComponent) (conflict)", in: url.deletingLastPathComponent())
            try text.write(to: c, atomically: true, encoding: .utf8)
            return .conflict(copy: c)
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return .saved(url)
    }
    static func search(_ dir: URL, _ q: String, recursive: Bool, limit: Int = 60) -> [NoteFile] {
        let words = FuzzyMatcher.fold(q.trimmed).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return recursive ? [] : list(dir) }
        var files: [URL] = []
        if recursive {
            let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let u = en?.nextObject() as? URL, files.count < 20000 { if u.pathExtension.lowercased() == "md" { files.append(u) } }
        } else { files = list(dir).map(\.url) }
        var hits: [(NoteFile, Int)] = []
        for u in files {
            if Task.isCancelled { return [] }
            guard let t = try? String(contentsOf: u, encoding: .utf8) else { continue }
            let name = u.deletingPathExtension().lastPathComponent, fn = FuzzyMatcher.fold(name), ft = FuzzyMatcher.fold(t)
            guard words.allSatisfy({ fn.contains($0) || ft.contains($0) }) else { continue }
            let line = t.split(separator: "\n").first { l in words.contains { FuzzyMatcher.fold(String(l)).contains($0) } }.map { String($0.prefix(160)).trimmed } ?? ""
            hits.append((NoteFile(url: u, title: name, preview: line, modified: modified(u) ?? .distantPast), words.filter { fn.contains($0) }.count))
        }
        return hits.sorted { $0.1 == $1.1 ? $0.0.modified > $1.0.modified : $0.1 > $1.1 }.prefix(limit).map(\.0)
    }
}

/// Decides what to do with each note of a folder pair. Nothing is ever deleted on either side.
enum NoteSync {
    struct Local: Equatable { let file: String; let text: String }
    struct Remote: Codable, Equatable { let id: String; let name: String; let body: String; let modified: Double }
    struct Link: Codable, Equatable { var id: String; var localHash: Int; var remoteModified: Double }
    enum Step: Equatable { case createRemote(String), updateRemote(String, String), createLocal(String), updateLocal(String, String), conflict(String, String), unlink(String) }

    static func plan(local: [Local], remote: [Remote], links: [String: Link]) -> [Step] {
        let byID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Step] = [], used = Set<String>()
        for l in local.sorted(by: { $0.file < $1.file }) {
            guard let k = links[l.file] else { out.append(.createRemote(l.file)); continue }
            used.insert(k.id)
            guard let r = byID[k.id] else { out.append(.unlink(l.file)); continue }   // deleted in Notes: keep the file, stop syncing it
            let mine = hash(l.text) != k.localHash, theirs = abs(r.modified - k.remoteModified) > 0.5
            if mine && theirs { out.append(.conflict(l.file, r.id)) } else if mine { out.append(.updateRemote(l.file, r.id)) } else if theirs { out.append(.updateLocal(l.file, r.id)) }
        }
        let files = Set(local.map(\.file))
        for (f, k) in links where !files.contains(f) { used.insert(k.id) }   // deleted here: do not bring it back
        for r in remote where !used.contains(r.id) { out.append(.createLocal(r.id)) }
        return out
    }
    /// Stable across launches, unlike Hasher.
    static func hash(_ s: String) -> Int { s.utf8.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) } }
}

enum AppleNotes {
    static let folder = "BigQoL"
    /// JavaScript for Automation: values travel as JSON, so note text can never become code.
    static func script(_ body: String, _ args: JSONValue) -> String {
        // U+2028/9 end a line in old JavaScript string literals.
        let j = args.text.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return """
        const args = \(j);
        const N = Application("Notes");
        function folder() { const f = N.defaultAccount.folders.whose({name: args.folder})(); if (f.length) return f[0]; const n = N.Folder({name: args.folder}); N.defaultAccount.folders.push(n); return N.defaultAccount.folders.whose({name: args.folder})()[0]; }
        \(body)
        """
    }
    static func run(_ body: String, _ args: JSONValue) async throws -> JSONValue {
        guard !Settings.isTesting else { throw FeatureError("disabled in tests") }
        let r = await Shell.run("/usr/bin/osascript", ["-l", "JavaScript", "-"], input: script(body, args), timeout: 120)
        guard r.ok else { throw FeatureError(r.stderr.contains("-1743") ? "Allow control of Notes in System Settings → Privacy & Security → Automation" : "Notes: \(r.stderr.trimmed.prefix(200))") }
        guard let v = JSONValue(text: r.stdout.trimmed) else { throw FeatureError("Notes gave an unexpected answer") }
        return v
    }
    static func fetch() async throws -> [NoteSync.Remote] {
        let v = try await run("JSON.stringify(folder().notes().filter(n => !n.passwordProtected()).map(n => ({id: n.id(), name: n.name(), body: n.body(), modified: n.modificationDate().getTime() / 1000})))", ["folder": .string(folder)])
        return try JSONDecoder().decode([NoteSync.Remote].self, from: v.data)
    }
    static func create(_ html: String) async throws -> NoteSync.Remote { try await decode(run("const n = N.Note({body: args.body}); folder().notes.push(n); JSON.stringify({id: n.id(), name: n.name(), body: \"\", modified: n.modificationDate().getTime() / 1000})", ["folder": .string(folder), "body": .string(html)])) }
    static func update(_ id: String, _ html: String) async throws -> NoteSync.Remote { try await decode(run("const n = N.notes.byId(args.id); n.body = args.body; JSON.stringify({id: n.id(), name: n.name(), body: \"\", modified: n.modificationDate().getTime() / 1000})", ["folder": .string(folder), "id": .string(id), "body": .string(html)])) }
    private static func decode(_ v: JSONValue) throws -> NoteSync.Remote { try JSONDecoder().decode(NoteSync.Remote.self, from: v.data) }
}

enum Obsidian {
    /// Moment.js date format, as used by the daily-notes plugin.
    static func format(_ f: String, _ d: Date, locale: Locale = .current, calendar: Calendar = .current) -> String {
        let map = ["YYYY": "yyyy", "YY": "yy", "MMMM": "MMMM", "MMM": "MMM", "MM": "MM", "M": "M", "DDDD": "DDD", "DD": "dd", "D": "d", "dddd": "EEEE", "ddd": "EEE", "HH": "HH", "H": "H", "hh": "hh", "h": "h", "mm": "mm", "ss": "ss", "A": "a", "a": "a", "WW": "ww", "ww": "ww", "W": "w", "w": "w", "gggg": "YYYY", "GGGG": "YYYY", "Q": "Q"]
        let df = DateFormatter(); df.locale = locale; df.calendar = calendar; df.timeZone = calendar.timeZone
        var out = "", c = Array(f)[...]
        while let ch = c.first {
            if ch == "[", let e = c.firstIndex(of: "]") { out += String(c[c.index(after: c.startIndex)..<e]); c = c[(e + 1)...]; continue }
            let run = c.prefix { $0 == ch }
            var n = run.count
            while n > 0, map[String(run.prefix(n))] == nil { n -= 1 }
            if n > 0 { df.dateFormat = map[String(run.prefix(n))]; out += df.string(from: d); c = c.dropFirst(n) } else { out.append(ch); c = c.dropFirst() }
        }
        return out
    }
    static func dailyNote(_ vault: URL, _ d: Date = Date(), locale: Locale = .current, calendar: Calendar = .current) -> (url: URL, template: URL?) {
        let cfg = (try? Data(contentsOf: vault.appendingPathComponent(".obsidian/daily-notes.json"))).flatMap { try? JSONValue(data: $0) }
        let name = format(cfg?["format"]?.string?.nilIfEmpty ?? "YYYY-MM-DD", d, locale: locale, calendar: calendar)
        let folder = (cfg?["folder"]?.string ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rel = (folder.isEmpty ? name : folder + "/" + name).split(separator: "/").filter { $0 != ".." && $0 != "." }.joined(separator: "/")
        let t = cfg?["template"]?.string?.nilIfEmpty.map { vault.appendingPathComponent($0.hasSuffix(".md") ? $0 : $0 + ".md") }
        return (vault.appendingPathComponent(rel + ".md"), t)
    }
    static func append(_ text: String, to url: URL, template: URL?, date: Date = Date()) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            var t = template.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            t = t.replacingOccurrences(of: "{{title}}", with: url.deletingPathExtension().lastPathComponent).replacingOccurrences(of: "{{date}}", with: format("YYYY-MM-DD", date)).replacingOccurrences(of: "{{time}}", with: format("HH:mm", date))
            try t.write(to: url, atomically: true, encoding: .utf8)
        }
        guard !text.isEmpty else { return }
        // Appending keeps whatever Obsidian or iCloud wrote a moment ago.
        let h = try FileHandle(forUpdating: url); defer { try? h.close() }
        let end = try h.seekToEnd(); var lead = ""
        if end > 0 { try h.seek(toOffset: end - 1); if try h.read(upToCount: 1) != Data("\n".utf8) { lead = "\n" } }
        try h.seekToEnd(); try h.write(contentsOf: Data((lead + text + "\n").utf8))
    }
    static func link(_ vault: URL, _ file: URL) -> URL? {
        let root = vault.standardizedFileURL.path + "/", p = file.standardizedFileURL.path
        guard p.hasPrefix(root) else { return nil }
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
        guard let v = vault.lastPathComponent.addingPercentEncoding(withAllowedCharacters: ok), let f = String(p.dropFirst(root.count)).addingPercentEncoding(withAllowedCharacters: ok) else { return nil }
        return URL(string: "obsidian://open?vault=\(v)&file=\(f)")
    }
}

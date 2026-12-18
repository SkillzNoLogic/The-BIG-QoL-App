import Foundation
import SQLite3
import UserNotifications
import QoLCore

/// A coding-agent session found in the tool's own local log. Only structure is decoded (event types, times,
/// tool names, folder, model): message text is never decoded or kept.
struct AgentSession: Identifiable, Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case working, waiting
        /// The log does not say; activity is judged by when the file last changed.
        case unknown
    }
    let id: String
    let tool: String
    var folder: String?
    var phase: Phase
    /// Start of the current task (the last prompt) when the log records it.
    var started: Date?
    var lastActivity: Date
    /// Name of the tool the agent is running, e.g. "bash".
    var activity: String?
    var model: String?

    /// A session the log calls working is believed until it has been silent this long (a crashed agent stays "working" in its log).
    static let stale: TimeInterval = 15 * 60
    /// Without a status in the log, a session counts as working while its file changed this recently.
    static let window: TimeInterval = 30
    /// A finished turn is only believed after this much silence, as agents end a turn before starting the next one.
    static let grace: TimeInterval = 8

    func isWorking(_ now: Date) -> Bool {
        let quiet = now.timeIntervalSince(lastActivity)
        switch phase {
        case .working: return quiet < Self.stale
        case .waiting: return quiet < Self.grace
        case .unknown: return quiet < Self.window
        }
    }
}

/// Turns snapshots into "this long task just finished" events.
struct AgentTaskTracker: Equatable {
    struct Finished: Equatable { let session: AgentSession; let duration: TimeInterval }
    private(set) var running: [String: Date] = [:]

    mutating func update(_ sessions: [AgentSession], now: Date, threshold: TimeInterval) -> [Finished] {
        var out: [Finished] = []
        for s in sessions {
            if s.isWorking(now) {
                if running[s.id] == nil { running[s.id] = min(s.started ?? s.lastActivity, s.lastActivity) }
            } else if let start = running.removeValue(forKey: s.id) {
                let d = max(0, s.lastActivity.timeIntervalSince(start))
                if d >= threshold { out.append(Finished(session: s, duration: d)) }
            }
        }
        let ids = Set(sessions.map(\.id)); running = running.filter { ids.contains($0.key) }
        return out
    }
}

/// GitHub Copilot CLI: ~/.copilot/session-state/<id>/events.jsonl (plus workspace.yaml with the folder).
enum CopilotTranscript {
    private struct Event: Decodable {
        struct D: Decodable { struct C: Decodable { let cwd: String? }; let toolName: String?, selectedModel: String?, newModel: String?, model: String?, context: C? }
        let type: String?, timestamp: String?, data: D?
    }
    static func parse(_ d: Data, id: String, folder: String?, modified: Date) -> AgentSession {
        var s = AgentSession(id: "copilot:\(id)", tool: "Copilot CLI", folder: folder, phase: .waiting, lastActivity: modified)
        var last: Date?
        let dec = JSONDecoder()
        UsageLogs.lines(d, containing: ["\"type\""]) { l in
            guard let e = try? dec.decode(Event.self, from: l), let t = e.type else { return }
            let at = Dates.iso(e.timestamp); if let at { last = max(last ?? at, at) }
            switch t {
            case "session.start", "session.resume":
                s.model = e.data?.selectedModel ?? s.model; if s.folder == nil { s.folder = e.data?.context?.cwd }
            case "session.model_change": s.model = e.data?.newModel ?? e.data?.model ?? s.model
            case "user.message": s.phase = .working; s.started = at; s.activity = nil
            case "assistant.turn_start": s.phase = .working
            case "tool.execution_start": s.phase = .working; s.activity = e.data?.toolName
            case "tool.execution_complete": s.activity = nil
            case "assistant.turn_end", "session.idle": s.phase = .waiting; s.activity = nil
            case "session.shutdown", "session.error", "abort": s.phase = .waiting; s.activity = nil
            default: break
            }
        }
        s.lastActivity = max(last ?? modified, modified)
        return s
    }
    /// Just the `cwd:` line of workspace.yaml.
    static func folder(_ yaml: String) -> String? {
        for l in yaml.split(separator: "\n") where l.hasPrefix("cwd:") {
            var v = l.dropFirst(4).trimmingCharacters(in: .whitespaces)
            if v.count >= 2, let f = v.first, f == "\"" || f == "'", v.last == f { v = String(v.dropFirst().dropLast()) }
            return v.nilIfEmpty
        }
        return nil
    }
}

/// Cursor: ~/.cursor/projects/<encoded folder>/agent-transcripts/<id>.jsonl, <id>/<id>.jsonl or legacy <id>.txt.
/// The transcripts carry no times and no status, so activity comes from when the files change.
enum CursorTranscript {
    private struct Line: Decodable { struct M: Decodable { struct C: Decodable { let type: String?, name: String? }; let content: [C]? }; let role: String?, message: M? }
    static func parse(_ d: Data, id: String, folder: String?, modified: Date) -> AgentSession {
        var s = AgentSession(id: "cursor:\(id)", tool: "Cursor", folder: folder, phase: .unknown, lastActivity: modified)
        let dec = JSONDecoder()
        UsageLogs.lines(d, containing: ["\"role\""]) { l in
            guard let x = try? dec.decode(Line.self, from: l) else { return }
            if x.role == "user" { s.activity = nil; return }
            if let t = x.message?.content?.last(where: { $0.type == "tool_use" }) { s.activity = t.name } else if x.role == "assistant" { s.activity = nil }
        }
        return s
    }
    /// Cursor names the project folder after its path with "/" (and spaces, dots) turned into "-". Rebuilds the path by
    /// trying which folders exist; nil when it cannot be found.
    static func decodeProject(_ slug: String, exists: (String) -> Bool) -> String? {
        let parts = slug.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        var budget = 400
        func go(_ dir: String, _ i: Int) -> String? {
            if i == parts.count { return dir }
            for j in (i + 1)...parts.count {
                let words = parts[i..<j]
                for sep in ["-", " ", ".", "_"] {
                    budget -= 1; if budget < 0 { return nil }
                    let name = words.joined(separator: sep), p = (dir == "/" ? "" : dir) + "/" + name
                    if !name.isEmpty, exists(p), let r = go(p, j) { return r }
                    if j == i + 1 { break }
                }
            }
            return nil
        }
        return go("/", 0).flatMap { $0 == "/" ? nil : $0 }
    }
}

/// OpenCode 1.2+ keeps sessions in a SQLite database (opencode.db). Opened read-only.
enum OpenCodeStore {
    struct Message: Decodable {
        struct T: Decodable { let created: Double?, completed: Double? }
        struct Tok: Decodable { struct C: Decodable { let read: Int?, write: Int? }; let input: Int?, output: Int?, reasoning: Int?, cache: C? }
        let role: String?, time: T?, modelID: String?, tokens: Tok?
    }
    struct Part: Decodable { struct S: Decodable { let status: String? }; let type: String?, tool: String?, state: S? }

    /// OPENCODE_DATA_DIR, else $XDG_DATA_HOME/opencode, else ~/.local/share/opencode.
    static func dataDirectory(home: URL, env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let d = env["OPENCODE_DATA_DIR"]?.nilIfEmpty { return URL(fileURLWithPath: d) }
        if let x = env["XDG_DATA_HOME"]?.nilIfEmpty { return URL(fileURLWithPath: x).appendingPathComponent("opencode") }
        return home.appendingPathComponent(".local/share/opencode")
    }
    static func databases(_ dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("opencode") && $0.hasSuffix(".db") }.sorted().map { dir.appendingPathComponent($0) }
    }

    /// Session state from its newest message and part.
    static func session(id: String, folder: String?, updated: Date, message: Data?, part: Data?, lastPrompt: Date?) -> AgentSession {
        var s = AgentSession(id: "opencode:\(id)", tool: "OpenCode", folder: folder, phase: .waiting, started: lastPrompt, lastActivity: updated)
        let dec = JSONDecoder()
        if let m = message.flatMap({ try? dec.decode(Message.self, from: $0) }) {
            s.model = m.modelID
            if m.role == "user" || (m.role == "assistant" && m.time?.completed == nil) { s.phase = .working }
            if let c = m.time?.completed ?? m.time?.created { s.lastActivity = max(updated, Date(timeIntervalSince1970: c / 1000)) }
        }
        if s.phase == .working, let p = part.flatMap({ try? dec.decode(Part.self, from: $0) }), p.type == "tool", ["running", "pending"].contains(p.state?.status ?? "") { s.activity = p.tool }
        return s
    }
    static func usage(id: String, data: Data) -> UsageRecord? {
        guard let m = try? JSONDecoder().decode(Message.self, from: data), m.role == "assistant", let t = m.tokens, let c = m.time?.created else { return nil }
        let u = TokenUse(input: t.input ?? 0, cacheRead: t.cache?.read ?? 0, cacheWrite5m: t.cache?.write ?? 0, output: (t.output ?? 0) + (t.reasoning ?? 0))
        guard u.total > 0 else { return nil }
        return UsageRecord(key: "opencode:\(id)", tool: "OpenCode", model: m.modelID ?? "unknown", date: Date(timeIntervalSince1970: c / 1000), use: u)
    }

    /// Minimal read-only SQLite access. Missing tables or columns (other OpenCode versions) give empty results.
    final class DB {
        private var db: OpaquePointer?
        init?(_ url: URL) {
            guard FileManager.default.isReadableFile(atPath: url.path),
                  sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
            sqlite3_busy_timeout(db, 300)
        }
        deinit { sqlite3_close(db) }
        enum Value { case int(Int64), text(String), null }
        func rows(_ sql: String, _ args: [Value] = []) -> [[Value]] {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { sqlite3_finalize(st); return [] }
            defer { sqlite3_finalize(st) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (i, a) in args.enumerated() {
                switch a { case .int(let v): sqlite3_bind_int64(st, Int32(i + 1), v); case .text(let v): sqlite3_bind_text(st, Int32(i + 1), v, -1, transient); case .null: sqlite3_bind_null(st, Int32(i + 1)) }
            }
            var out: [[Value]] = []
            while sqlite3_step(st) == SQLITE_ROW, out.count < 100_000 {
                out.append((0..<sqlite3_column_count(st)).map { c in
                    switch sqlite3_column_type(st, c) {
                    case SQLITE_INTEGER, SQLITE_FLOAT: return .int(sqlite3_column_int64(st, c))
                    case SQLITE_NULL: return .null
                    default: return sqlite3_column_text(st, c).map { .text(String(cString: $0)) } ?? .null
                    }
                })
            }
            return out
        }
    }
    static func sessions(_ url: URL, since: Date) -> [AgentSession] {
        guard let db = DB(url) else { return [] }
        let ms = Int64(since.timeIntervalSince1970 * 1000)
        return db.rows("SELECT id, directory, time_updated FROM session WHERE parent_id IS NULL AND time_updated >= ? ORDER BY time_updated DESC LIMIT 20", [.int(ms)]).compactMap { r in
            guard case .text(let id)? = r.first else { return nil }
            var folder: String?; if case .text(let f) = r[1] { folder = f }
            var updated = since; if case .int(let t) = r[2] { updated = Date(timeIntervalSince1970: Double(t) / 1000) }
            // Subagents run in child sessions; their activity counts for the parent.
            if case .int(let t)? = db.rows("SELECT max(time_updated) FROM session WHERE parent_id = ?", [.text(id)]).first?.first { updated = max(updated, Date(timeIntervalSince1970: Double(t) / 1000)) }
            func text(_ sql: String) -> Data? { if case .text(let s)? = db.rows(sql, [.text(id)]).first?.first { return Data(s.utf8) }; return nil }
            let msg = text("SELECT data FROM message WHERE session_id = ? ORDER BY time_created DESC LIMIT 1")
            let part = text("SELECT data FROM part WHERE session_id = ? ORDER BY time_created DESC LIMIT 1")
            var prompt: Date?
            if case .int(let t)? = db.rows("SELECT time_created FROM message WHERE session_id = ? AND json_extract(data, '$.role') = 'user' ORDER BY time_created DESC LIMIT 1", [.text(id)]).first?.first { prompt = Date(timeIntervalSince1970: Double(t) / 1000) }
            return session(id: id, folder: folder, updated: updated, message: msg, part: part, lastPrompt: prompt)
        }
    }
    static func usage(_ url: URL, since: Date) -> [UsageRecord] {
        guard let db = DB(url) else { return [] }
        return db.rows("SELECT id, data FROM message WHERE time_created >= ?", [.int(Int64(since.timeIntervalSince1970 * 1000))]).compactMap { r in
            guard r.count == 2, case .text(let id) = r[0], case .text(let d) = r[1] else { return nil }
            return usage(id: id, data: Data(d.utf8))
        }
    }
}

/// Finds recent sessions of Copilot CLI, Cursor and OpenCode. Off the main thread; files that did not change are not read again.
actor TranscriptScanner {
    private var cache: [String: (Date, Int, AgentSession)] = [:]
    /// Only the end of a long log is read; that is where the current state is.
    static let tail = 512 * 1024

    func scan(home: URL, env: [String: String] = ProcessInfo.processInfo.environment, now: Date = Date(), within: TimeInterval = 6 * 3600) -> [AgentSession] {
        let since = now.addingTimeInterval(-within), fm = FileManager.default
        var out: [AgentSession] = [], alive = Set<String>()
        func stat(_ u: URL) -> (Date, Int)? {
            guard let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]), let m = v.contentModificationDate else { return nil }
            return (m, v.fileSize ?? 0)
        }
        func cached(_ u: URL, _ m: Date, _ size: Int, _ make: (Data) -> AgentSession) -> AgentSession {
            alive.insert(u.path)
            if let c = cache[u.path], c.0 == m, c.1 == size { return c.2 }
            let s = make(Self.readTail(u))
            cache[u.path] = (m, size, s); return s
        }

        // Copilot CLI
        let copilot = home.appendingPathComponent(".copilot/session-state")
        for id in (try? fm.contentsOfDirectory(atPath: copilot.path)) ?? [] {
            if Task.isCancelled { return [] }
            let dir = copilot.appendingPathComponent(id), ev = dir.appendingPathComponent("events.jsonl")
            guard let (m, size) = stat(ev), m >= since else { continue }
            out.append(cached(ev, m, size) { d in
                let folder = (try? String(contentsOf: dir.appendingPathComponent("workspace.yaml"), encoding: .utf8)).flatMap(CopilotTranscript.folder)
                return CopilotTranscript.parse(d, id: id, folder: folder, modified: m)
            })
        }

        // Cursor
        let projects = home.appendingPathComponent(".cursor/projects")
        for slug in (try? fm.contentsOfDirectory(atPath: projects.path)) ?? [] {
            if Task.isCancelled { return [] }
            let tdir = projects.appendingPathComponent(slug).appendingPathComponent("agent-transcripts")
            var folder: String?, resolved = false
            for name in (try? fm.contentsOfDirectory(atPath: tdir.path)) ?? [] where !name.hasPrefix(".") {
                let u = tdir.appendingPathComponent(name)
                var isDir: ObjCBool = false; fm.fileExists(atPath: u.path, isDirectory: &isDir)
                let id = isDir.boolValue ? name : (name as NSString).deletingPathExtension
                let main = isDir.boolValue ? u.appendingPathComponent("\(name).jsonl") : u
                guard isDir.boolValue || ["jsonl", "txt"].contains(u.pathExtension) else { continue }
                // Subagent transcripts change while the main one is silent.
                var newest = stat(main)?.0 ?? .distantPast
                if isDir.boolValue, let en = fm.enumerator(at: u, includingPropertiesForKeys: [.contentModificationDateKey]) {
                    while let f = en.nextObject() as? URL { if let m = stat(f)?.0 { newest = max(newest, m) } }
                }
                guard newest >= since else { continue }
                if !resolved { resolved = true; folder = CursorTranscript.decodeProject(slug) { p in var d: ObjCBool = false; return fm.fileExists(atPath: p, isDirectory: &d) && d.boolValue } }
                let size = stat(main)?.1 ?? 0, f = folder ?? slug
                var s = cached(main, newest, size) { d in main.pathExtension == "jsonl" ? CursorTranscript.parse(d, id: id, folder: f, modified: newest) : AgentSession(id: "cursor:\(id)", tool: "Cursor", folder: f, phase: .unknown, lastActivity: newest) }
                s.lastActivity = newest; out.append(s)
            }
        }

        // OpenCode
        for db in OpenCodeStore.databases(OpenCodeStore.dataDirectory(home: home, env: env)) {
            if Task.isCancelled { return [] }
            out += OpenCodeStore.sessions(db, since: since)
        }
        cache = cache.filter { alive.contains($0.key) }
        return out.sorted { $0.lastActivity > $1.lastActivity }
    }

    static func readTail(_ u: URL) -> Data {
        guard let h = try? FileHandle(forReadingFrom: u) else { return Data() }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        let start = end > UInt64(tail) ? end - UInt64(tail) : 0
        try? h.seek(toOffset: start)
        var d = (try? h.readToEnd()) ?? Data()
        // Drop the partial first line.
        if start > 0, let nl = d.firstIndex(of: 10) { d = d[d.index(after: nl)...] }
        return Data(d)
    }
}

/// macOS notifications. Only inside an app bundle (UserNotifications traps without one) and never under tests.
@MainActor enum SystemNotice {
    private static var usable: Bool { !Settings.isTesting && Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }
    /// Asks once; call in response to a click.
    static func requestAccess() {
        guard usable else { Toast.show("Notifications are only available in the BigQoL app", icon: "bell.slash"); return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            if !ok { Task { @MainActor in Toast.show("Allow notifications for BigQoL in System Settings → Notifications", icon: "bell.slash") } }
        }
    }
    static func post(title: String, body: String) {
        guard usable else { return }
        let c = UNMutableNotificationContent(); c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)) { e in if let e { Log.error("notice: \(e.localizedDescription)") } }
    }
}

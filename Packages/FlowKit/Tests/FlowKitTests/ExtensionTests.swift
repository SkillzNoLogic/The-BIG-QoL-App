import XCTest
import AppKit
import SQLite3
import QoLCore
@testable import FlowKit

// MARK: clipboard auto-clear and images as files

@MainActor final class ClipboardAutoClearTests: XCTestCase {
    private var dir: URL!, pb: NSPasteboard!, f: ClipboardFeature!
    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("clipclear-\(UUID())"); pb = NSPasteboard(name: .init("flowkit.test.\(UUID())"))   // never the user's clipboard
        f = ClipboardFeature(directory: dir, pasteboard: pb); f.ocr = false; f.autoClearAfter = 0; f.autoClearOnSleep = false; f.autoClearOnLock = false; f.autoClearScope = .everything; try f.start()
    }
    override func tearDown() async throws { f.stop(); pb.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }
    private func put(_ s: String, _ extra: [NSPasteboard.PasteboardType] = []) { pb.clearContents(); let i = NSPasteboardItem(); i.setString(s, forType: .string); extra.forEach { i.setData(Data(), forType: $0) }; pb.writeObjects([i]) }

    func testRule() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var r = ClipboardAutoClear(); r.copied(changeCount: 5, sensitive: false, at: t0); XCTAssertNil(r.armed, "nothing armed while every trigger is off")
        r.delay = 30; r.copied(changeCount: 5, sensitive: false, at: t0)
        XCTAssertNil(r.due(.timer, changeCount: 5, now: t0.addingTimeInterval(29)))
        XCTAssertEqual(r.due(.timer, changeCount: 5, now: t0.addingTimeInterval(30))?.changeCount, 5)
        XCTAssertNil(r.due(.timer, changeCount: 6, now: t0.addingTimeInterval(60)), "the clipboard changed since: never cleared")
        XCTAssertNil(r.due(.sleep, changeCount: 5, now: t0), "sleep is off"); r.onSleep = true; XCTAssertNotNil(r.due(.sleep, changeCount: 5, now: t0)); XCTAssertNil(r.due(.lock, changeCount: 5, now: t0))
        r.onLock = true; XCTAssertNotNil(r.due(.lock, changeCount: 5, now: t0))
        r.scope = .sensitive; r.copied(changeCount: 7, sensitive: false, at: t0); XCTAssertNil(r.armed)
        r.copied(changeCount: 8, sensitive: true, at: t0); XCTAssertEqual(r.armed?.sensitive, true)
        let id = UUID(); r.attach(id, changeCount: 9); XCTAssertNil(r.armed?.entry, "only for the same content"); r.attach(id, changeCount: 8); XCTAssertEqual(r.armed?.entry, id)
        r.disarm(); XCTAssertNil(r.due(.lock, changeCount: 8, now: t0))
    }

    func testTimerClearsClipboardButKeepsHistory() {
        let t0 = Date()
        f.autoClearAfter = 30; put("hello"); f.tick(now: t0)
        f.tick(now: t0.addingTimeInterval(10)); XCTAssertEqual(pb.string(forType: .string), "hello")
        f.tick(now: t0.addingTimeInterval(31)); XCTAssertNil(pb.string(forType: .string), "cleared"); XCTAssertEqual(f.entries.map(\.text), ["hello"], "history stays")
        f.tick(now: t0.addingTimeInterval(40)); XCTAssertEqual(f.entries.count, 1, "clearing is not a new entry")
    }

    func testNewCopyIsNeverCleared() {
        let t0 = Date()
        f.autoClearAfter = 30; put("first"); f.tick(now: t0)
        put("second")   // copied, not seen yet
        f.tick(now: t0.addingTimeInterval(31)); XCTAssertEqual(pb.string(forType: .string), "second")
        f.tick(now: t0.addingTimeInterval(50)); XCTAssertEqual(pb.string(forType: .string), "second", "its own timer started at 31 s")
        f.tick(now: t0.addingTimeInterval(62)); XCTAssertNil(pb.string(forType: .string))
    }

    func testSensitiveEntriesAndPasswords() {
        f.autoClearOnSleep = true; f.autoClearScope = .sensitive
        put("plain"); f.tick(); f.autoClearNow(.sleep); XCTAssertEqual(pb.string(forType: .string), "plain", "not sensitive")
        f.toggleSensitive(f.entries[0]); XCTAssertEqual(f.entries[0].sensitive, true)
        f.autoClearNow(.sleep); XCTAssertNil(pb.string(forType: .string)); XCTAssertEqual(f.entries, [], "a sensitive entry leaves history too")
        put("pw", [.concealed]); f.tick(); XCTAssertEqual(f.entries, []); XCTAssertEqual(f.autoClear.armed?.sensitive, true)
        f.autoClearNow(.lock); XCTAssertEqual(pb.string(forType: .string), "pw", "lock is off"); f.autoClearOnLock = true; f.autoClearNow(.lock); XCTAssertNil(pb.string(forType: .string))
        f.autoClearScope = .everything; put("kept"); f.tick(); f.autoClearNow(.sleep); XCTAssertEqual(f.entries.map(\.text), ["kept"])
    }

    func testOldHistoryWithoutSensitiveFlagLoads() throws {
        let json = #"[{"id":"\#(UUID())","kind":"Text","text":"old","files":[],"date":0,"pinned":false,"hash":"x"}]"#
        let e = try JSONDecoder().decode([ClipEntry].self, from: Data(json.utf8)); XCTAssertNil(e[0].sensitive)
    }

    func testUniqueNamesNeverOverwrite() throws {
        XCTAssertEqual(ImageFiles.uniqueName("Shot") { _ in false }, "Shot.png")
        let taken: Set = ["shot.png", "shot 2.png"]
        XCTAssertEqual(ImageFiles.uniqueName("Shot") { taken.contains($0.lowercased()) }, "Shot 3.png")
        XCTAssertEqual(ImageFiles.uniqueName("a/b:c") { _ in false }, "a-b-c.png"); XCTAssertEqual(ImageFiles.uniqueName("  ") { _ in false }, "Pasted Image.png")
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(ImageFiles.baseName(Date(timeIntervalSince1970: 1_800_000_000), calendar: cal), "Pasted Image 2027-01-15 at 08.00.00")

        let d = FileManager.default.temporaryDirectory.appendingPathComponent("png-\(UUID())"); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        try Data("existing".utf8).write(to: d.appendingPathComponent("Img.png"))
        let a = try ImageFiles.save(Data([1, 2, 3]), in: d, base: "Img"), b = try ImageFiles.save(Data([4]), in: d, base: "Img")
        XCTAssertEqual([a.lastPathComponent, b.lastPathComponent], ["Img 2.png", "Img 3.png"])
        XCTAssertEqual(try Data(contentsOf: d.appendingPathComponent("Img.png")), Data("existing".utf8), "untouched")
        XCTAssertEqual(try Data(contentsOf: a), Data([1, 2, 3]))
        XCTAssertThrowsError(try ImageFiles.save(Data(), in: d.appendingPathComponent("missing"), base: "x"))
    }

    func testImageOnlyDetectionAndSaving() async throws {
        XCTAssertTrue(ImageFiles.holdsImageOnly([.png])); XCTAssertTrue(ImageFiles.holdsImageOnly([.tiff, .string])); XCTAssertFalse(ImageFiles.holdsImageOnly([.tiff, .string], allowText: false))
        XCTAssertFalse(ImageFiles.holdsImageOnly([.fileURL, .tiff]), "copied files in Finder carry icons"); XCTAssertFalse(ImageFiles.holdsImageOnly([.string]))
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        pb.clearContents(); pb.setData(rep.tiffRepresentation!, forType: .tiff)
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("png-\(UUID())"); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        let saved = await f.saveImageAsFile(into: d); let u = try XCTUnwrap(saved)
        XCTAssertEqual(NSBitmapImageRep(data: try Data(contentsOf: u))?.pixelsWide, 3); XCTAssertEqual(u.pathExtension, "png")
        put("text"); let none = await f.saveImageAsFile(into: d); XCTAssertNil(none)
    }
}

// MARK: coding agents from session logs

@MainActor final class AgentTranscriptTests: XCTestCase {
    private var home: URL!
    override func setUp() async throws { home = FileManager.default.temporaryDirectory.appendingPathComponent("agents-\(UUID())") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }
    private func write(_ s: String, _ path: String) throws { let u = home.appendingPathComponent(path); try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try Data(s.utf8).write(to: u) }

    static let copilot = """
    {"type":"session.start","data":{"sessionId":"s1","selectedModel":"claude-sonnet-4.5","context":{"cwd":"/Users/x/proj"}},"id":"1","timestamp":"2026-12-18T10:00:00.000Z"}
    {"type":"user.message","data":{"content":"SECRET PROMPT"},"id":"2","timestamp":"2026-12-18T10:00:01.000Z"}
    {"type":"assistant.turn_start","data":{"turnId":"0"},"id":"3","timestamp":"2026-12-18T10:00:02.000Z"}
    {"type":"tool.execution_start","data":{"toolCallId":"t","toolName":"bash","arguments":{"command":"SECRET"}},"id":"4","timestamp":"2026-12-18T10:00:03.000Z"}
    not json
    """
    static let cursor = """
    {"role":"user","message":{"content":[{"type":"text","text":"SECRET PROMPT"}]}}
    {"role":"assistant","message":{"content":[{"type":"text","text":"ok"},{"type":"tool_use","name":"Shell","input":{"command":"SECRET"}}]}}
    """

    func testCopilotParsing() {
        let m = Date(timeIntervalSince1970: 0)
        var s = CopilotTranscript.parse(Data(Self.copilot.utf8), id: "s1", folder: nil, modified: m)
        XCTAssertEqual(s.phase, .working); XCTAssertEqual(s.activity, "bash"); XCTAssertEqual(s.folder, "/Users/x/proj"); XCTAssertEqual(s.model, "claude-sonnet-4.5")
        XCTAssertEqual(s.started, Dates.iso("2026-12-18T10:00:01.000Z")); XCTAssertEqual(s.lastActivity, Dates.iso("2026-12-18T10:00:03.000Z"))
        let done = Self.copilot + "\n" + #"{"type":"tool.execution_complete","data":{"toolCallId":"t"},"timestamp":"2026-12-18T10:05:00.000Z"}"# + "\n" + #"{"type":"assistant.turn_end","data":{"turnId":"0"},"timestamp":"2026-12-18T10:05:01.000Z"}"#
        s = CopilotTranscript.parse(Data(done.utf8), id: "s1", folder: "/given", modified: m)
        XCTAssertEqual(s.phase, .waiting); XCTAssertNil(s.activity); XCTAssertEqual(s.folder, "/given")
        XCTAssertEqual(CopilotTranscript.folder("id: a\ncwd: /Users/x/My Proj\nname: SECRET\n"), "/Users/x/My Proj"); XCTAssertEqual(CopilotTranscript.folder("cwd: \"/q\""), "/q"); XCTAssertNil(CopilotTranscript.folder("name: x"))
        XCTAssertEqual(CopilotTranscript.parse(Data(), id: "e", folder: nil, modified: m).phase, .waiting)
    }

    func testCursorParsing() {
        let s = CursorTranscript.parse(Data(Self.cursor.utf8), id: "c1", folder: "/p", modified: Date(timeIntervalSince1970: 5))
        XCTAssertEqual(s.phase, .unknown); XCTAssertEqual(s.activity, "Shell"); XCTAssertEqual(s.tool, "Cursor"); XCTAssertEqual(s.lastActivity, Date(timeIntervalSince1970: 5))
        let dirs: Set = ["/Users", "/Users/x", "/Users/x/The Big QoL App", "/Users/x/my-app", "/Users/x/my-app/web.site"]
        XCTAssertEqual(CursorTranscript.decodeProject("Users-x-The-Big-QoL-App") { dirs.contains($0) }, "/Users/x/The Big QoL App")
        XCTAssertEqual(CursorTranscript.decodeProject("Users-x-my-app-web-site") { dirs.contains($0) }, "/Users/x/my-app/web.site")
        XCTAssertNil(CursorTranscript.decodeProject("Users-y-gone") { dirs.contains($0) })
    }

    func testTrackerAnnouncesOnlyLongTasks() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        func s(_ phase: AgentSession.Phase, last: TimeInterval, started: TimeInterval? = nil, id: String = "a") -> AgentSession {
            AgentSession(id: id, tool: "T", phase: phase, started: started.map { t0.addingTimeInterval($0) }, lastActivity: t0.addingTimeInterval(last))
        }
        var tr = AgentTaskTracker()
        XCTAssertEqual(tr.update([s(.working, last: 0, started: 0)], now: t0, threshold: 120), [])
        XCTAssertEqual(tr.update([s(.working, last: 200, started: 0)], now: t0.addingTimeInterval(200), threshold: 120), [])
        XCTAssertEqual(tr.update([s(.waiting, last: 300, started: 0)], now: t0.addingTimeInterval(303), threshold: 120), [], "within the grace period")
        let done = tr.update([s(.waiting, last: 300, started: 0)], now: t0.addingTimeInterval(320), threshold: 120)
        XCTAssertEqual(done.count, 1); XCTAssertEqual(done.first?.duration, 300)
        XCTAssertEqual(tr.update([s(.waiting, last: 300, started: 0)], now: t0.addingTimeInterval(400), threshold: 120), [], "reported once")
        // A short task, a Cursor-style session without status, and a crashed session that stays "working" in its log.
        XCTAssertEqual(tr.update([s(.working, last: 500, started: 480)], now: t0.addingTimeInterval(500), threshold: 120), [])
        XCTAssertEqual(tr.update([s(.waiting, last: 520, started: 480)], now: t0.addingTimeInterval(600), threshold: 120), [])
        _ = tr.update([s(.unknown, last: 1000, id: "c")], now: t0.addingTimeInterval(1000), threshold: 120)
        _ = tr.update([s(.unknown, last: 1200, id: "c")], now: t0.addingTimeInterval(1200), threshold: 120)
        XCTAssertEqual(tr.update([s(.unknown, last: 1200, id: "c")], now: t0.addingTimeInterval(1231), threshold: 120).map(\.duration), [200])
        XCTAssertFalse(s(.working, last: 0).isWorking(t0.addingTimeInterval(AgentSession.stale + 1)))
        _ = tr.update([s(.working, last: 0, id: "gone")], now: t0, threshold: 0); _ = tr.update([], now: t0, threshold: 0); XCTAssertEqual(tr.running, [:])
    }

    func testOpenCodeDatabase() throws {
        let dir = home.appendingPathComponent("oc"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("opencode.db"), now = Date(), ms = Int64(now.timeIntervalSince1970 * 1000)
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER);
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
        CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
        INSERT INTO session VALUES ('ses_a', 'p', NULL, '/Users/x/api', 'SECRET', \(ms - 600_000), \(ms - 5000));
        INSERT INTO session VALUES ('ses_child', 'p', 'ses_a', '/Users/x/api', 'sub', \(ms - 500_000), \(ms - 1000));
        INSERT INTO session VALUES ('ses_old', 'p', NULL, '/Users/x/old', 'old', 0, 1000);
        INSERT INTO message VALUES ('msg_1', 'ses_a', \(ms - 600_000), 0, '{"role":"user","time":{"created":\(ms - 600_000)},"content":"SECRET"}');
        INSERT INTO message VALUES ('msg_2', 'ses_a', \(ms - 590_000), 0, '{"role":"assistant","time":{"created":\(ms - 590_000)},"modelID":"claude-sonnet-4-6","providerID":"anthropic","tokens":{"input":100,"output":20,"reasoning":5,"cache":{"read":1000,"write":50}}}');
        INSERT INTO part VALUES ('prt_1', 'msg_2', 'ses_a', \(ms - 5000), 0, '{"type":"tool","tool":"bash","state":{"status":"running","input":{"command":"SECRET"}}}');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(db)

        let s = OpenCodeStore.sessions(url, since: now.addingTimeInterval(-3600))
        XCTAssertEqual(s.map(\.id), ["opencode:ses_a"]); XCTAssertEqual(s[0].phase, .working); XCTAssertEqual(s[0].activity, "bash"); XCTAssertEqual(s[0].folder, "/Users/x/api")
        XCTAssertEqual(s[0].model, "claude-sonnet-4-6"); XCTAssertEqual(s[0].lastActivity.timeIntervalSince1970, Double(ms - 1000) / 1000, accuracy: 0.01, "child sessions count")
        XCTAssertEqual(s[0].started!.timeIntervalSince1970, Double(ms - 600_000) / 1000, accuracy: 0.01)
        let u = OpenCodeStore.usage(url, since: now.addingTimeInterval(-3600))
        XCTAssertEqual(u.map(\.use), [TokenUse(input: 100, cacheRead: 1000, cacheWrite5m: 50, output: 25)]); XCTAssertEqual(u.first?.tool, "OpenCode")
        let done = OpenCodeStore.session(id: "x", folder: nil, updated: now, message: Data(#"{"role":"assistant","time":{"created":1,"completed":2}}"#.utf8), part: nil, lastPrompt: nil)
        XCTAssertEqual(done.phase, .waiting)
        XCTAssertEqual(OpenCodeStore.sessions(dir.appendingPathComponent("missing.db"), since: .distantPast), [])
        XCTAssertEqual(OpenCodeStore.dataDirectory(home: home, env: ["XDG_DATA_HOME": "/d"]).path, "/d/opencode"); XCTAssertEqual(OpenCodeStore.dataDirectory(home: home, env: ["OPENCODE_DATA_DIR": "/o", "XDG_DATA_HOME": "/d"]).path, "/o")
        XCTAssertEqual(OpenCodeStore.dataDirectory(home: home, env: [:]).path, home.appendingPathComponent(".local/share/opencode").path)
        // A database of another shape gives nothing instead of failing.
        var other: OpaquePointer?; let ou = dir.appendingPathComponent("opencode-v2.db"); sqlite3_open(ou.path, &other); sqlite3_exec(other, "CREATE TABLE session_v2 (id TEXT);", nil, nil, nil); sqlite3_close(other)
        XCTAssertEqual(OpenCodeStore.sessions(ou, since: .distantPast), []); XCTAssertEqual(OpenCodeStore.usage(ou, since: .distantPast), [])
    }

    func testScannerFindsLayoutsAndHandlesAbsence() async throws {
        let none = await TranscriptScanner().scan(home: home, env: [:]); XCTAssertEqual(none, [], "no tools installed")
        try write(Self.copilot, ".copilot/session-state/s1/events.jsonl"); try write("cwd: /Users/x/proj\n", ".copilot/session-state/s1/workspace.yaml")
        try write("ignored", ".copilot/config.json")
        try write(Self.cursor, ".cursor/projects/Users-x-p/agent-transcripts/flat.jsonl")
        try write(Self.cursor, ".cursor/projects/Users-x-p/agent-transcripts/nested/nested.jsonl")
        try write("user:\nhello\n", ".cursor/projects/Users-x-p/agent-transcripts/legacy.txt")
        try write(Self.cursor, ".cursor/projects/Users-x-p/agent-transcripts/nested/subagents/sub.jsonl")
        let scanner = TranscriptScanner()
        let s = await scanner.scan(home: home, env: [:])
        XCTAssertEqual(Set(s.map(\.id)), ["copilot:s1", "cursor:flat", "cursor:nested", "cursor:legacy"])
        XCTAssertEqual(s.first { $0.id == "copilot:s1" }?.folder, "/Users/x/proj"); XCTAssertEqual(s.first { $0.id == "cursor:flat" }?.folder, "Users-x-p", "unresolvable folder shows the project name")
        let again = await scanner.scan(home: home, env: [:]); XCTAssertEqual(Set(again.map(\.id)), Set(s.map(\.id)))
        let old = await scanner.scan(home: home, env: [:], now: Date().addingTimeInterval(86400 * 2)); XCTAssertEqual(old, [], "old sessions are left out")
    }

    func testFeatureAnnouncesFinishedTask() {
        let f = CodingAgentsFeature(home: home); f.longTask = 1; f.notify = true
        let t0 = Date()
        f.absorb([AgentSession(id: "x", tool: "OpenCode", phase: .working, started: t0, lastActivity: t0)], now: t0)
        XCTAssertEqual(f.sessions.count, 1)
        let d = f.absorb([AgentSession(id: "x", tool: "OpenCode", phase: .waiting, started: t0, lastActivity: t0.addingTimeInterval(90))], now: t0.addingTimeInterval(100))
        XCTAssertEqual(d.map(\.duration), [90])
    }

    func testTailSkipsPartialLine() throws {
        let line = String(repeating: "x", count: 100) + "\n"
        try write(String(repeating: line, count: TranscriptScanner.tail / 100 + 50) + "{\"type\":\"end\"}\n", "big.jsonl")
        let d = TranscriptScanner.readTail(home.appendingPathComponent("big.jsonl"))
        XCTAssertLessThanOrEqual(d.count, TranscriptScanner.tail); XCTAssertEqual(d.first, UInt8(ascii: "x")); XCTAssertTrue(String(decoding: d, as: UTF8.self).hasSuffix("{\"type\":\"end\"}\n"))
    }
}

// MARK: launcher windows and menu commands

@MainActor final class LauncherWindowMenuTests: XCTestCase {
    func testFlattenSkipsSeparatorsDisabledAndContainers() {
        let roots = [
            MenuNode(title: "File", children: [MenuNode(title: "New", shortcut: "⌘N"), MenuNode(title: ""), MenuNode(title: "Export", children: [MenuNode(title: "PDF…"), MenuNode(title: "PNG", enabled: false)]), MenuNode(title: "Close", enabled: false)]),
            MenuNode(title: "Edit", children: [MenuNode(title: "Copy", shortcut: "⌘C"), MenuNode(title: "Paste"), MenuNode(title: "Copy")]),
            MenuNode(title: "Finder", children: [MenuNode(title: "Services", children: [MenuNode(title: "Svc")]), MenuNode(title: "Services"), MenuNode(title: "Empty Bin…"), MenuNode(title: "Empty Bin", shortcut: "⌥⇧⌘⌫")]),
            MenuNode(title: "Disabled", enabled: false, children: [MenuNode(title: "Hidden")]),
            MenuNode(title: "Empty"),
        ]
        let f = MenuCommands.flatten(roots).map(\.0)
        XCTAssertEqual(f.map(\.path), [["File", "New"], ["File", "Export", "PDF…"], ["Edit", "Copy"], ["Edit", "Paste"], ["Finder", "Empty Bin…"]], "no separators, disabled items, duplicates, Services or hidden alternates")
        XCTAssertEqual(f[0].shortcut, "⌘N"); XCTAssertEqual(f[1].location, "File › Export"); XCTAssertEqual(f[1].title, "PDF…")
        let deep = (0..<10).reversed().reduce(MenuNode(title: "Leaf")) { n, i in MenuNode(title: "L\(i)", children: [n]) }
        XCTAssertEqual(MenuCommands.flatten([deep]).count, 0, "depth is limited")
    }

    func testRanking() {
        let c = [MenuCommand(path: ["File", "Export", "Export as PDF…"], shortcut: ""), MenuCommand(path: ["File", "Export…"], shortcut: ""), MenuCommand(path: ["View", "Show Sidebar"], shortcut: "⌃⌘S"),
                 MenuCommand(path: ["Format", "Font", "Bold"], shortcut: "⌘B"), MenuCommand(path: ["Window", "Bring All to Front"], shortcut: "")]
        XCTAssertEqual(MenuCommands.rank(c, query: "export").map(\.title), ["Export…", "Export as PDF…"])
        XCTAssertEqual(MenuCommands.rank(c, query: "sidebar").first?.title, "Show Sidebar")
        XCTAssertEqual(MenuCommands.rank(c, query: "font bold").first?.title, "Bold", "words of the menu path count")
        XCTAssertEqual(MenuCommands.rank(c, query: "zzz"), [])
        XCTAssertEqual(MenuCommands.shortcut(char: "s", glyph: nil, modifiers: 0), "⌘S"); XCTAssertEqual(MenuCommands.shortcut(char: "S", glyph: nil, modifiers: 1 | 2 | 4), "⌃⌥⇧⌘S")
        XCTAssertEqual(MenuCommands.shortcut(char: nil, glyph: 0x17, modifiers: 8), "⌫"); XCTAssertEqual(MenuCommands.shortcut(char: nil, glyph: nil, modifiers: 0), "")
    }

    func testWindowMerge() {
        let cg = [WindowList.CGWin(id: 1, pid: 10, owner: "Safari", title: "Apple", frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
                  WindowList.CGWin(id: 2, pid: 10, owner: "Safari", title: nil, frame: CGRect(x: 50, y: 50, width: 500, height: 400)),
                  WindowList.CGWin(id: 3, pid: 10, owner: "Safari", title: "Other Space", frame: CGRect(x: 0, y: 0, width: 900, height: 700)),
                  WindowList.CGWin(id: 4, pid: 20, owner: "Notes", title: nil, frame: CGRect(x: 0, y: 0, width: 500, height: 500)),
                  WindowList.CGWin(id: 5, pid: 20, owner: "Notes", title: nil, frame: CGRect(x: 9, y: 9, width: 500, height: 500))]
        let ax = [WindowList.AXWin(pid: 10, index: 0, title: "Apple", frame: nil), WindowList.AXWin(pid: 10, index: 1, title: "Downloads", frame: CGRect(x: 50.5, y: 50, width: 500, height: 400))]
        let m = WindowList.merge(cg: cg, ax: ax, appNames: [10: "Safari"])
        XCTAssertEqual(m.map(\.title), ["Apple", "Downloads", "Other Space", "Notes"])
        XCTAssertEqual(m.map(\.axIndex), [0, 1, nil, nil]); XCTAssertEqual(m.last?.count, 2, "untitled windows of an app without Accessibility data are one entry")
        XCTAssertEqual(WindowList.merge(cg: [], ax: []), [])
        // Read-only check of the real window list: it must not crash and only lists the processes asked for.
        XCTAssertTrue(WindowList.windowServer(pids: [getpid()]).allSatisfy { $0.pid == getpid() })
    }
}

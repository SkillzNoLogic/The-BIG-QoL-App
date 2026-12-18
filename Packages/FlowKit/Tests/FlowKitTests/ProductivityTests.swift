import XCTest
import AppKit
import QoLCore
@testable import FlowKit

func tempDir() -> URL { let u = FileManager.default.temporaryDirectory.appendingPathComponent("flow-\(UUID())", isDirectory: true); try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u.resolvingSymlinksInPath() }

final class NotesTests: XCTestCase {
    private var dir: URL!
    override func setUp() { dir = tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    func testNames() {
        XCTAssertEqual(NoteStore.safeName("../../etc/passwd"), "etc passwd"); XCTAssertEqual(NoteStore.safeName("a/b:c\nd"), "a b c d"); XCTAssertEqual(NoteStore.safeName("..."), "Untitled"); XCTAssertEqual(NoteStore.title(of: "\n## **Plan** for today\nx"), "Plan for today"); XCTAssertEqual(NoteStore.title(of: ""), "Untitled"); XCTAssertLessThanOrEqual(NoteStore.safeName(String(repeating: "x", count: 500)).count, 80)
        try! "".write(to: dir.appendingPathComponent("A.md"), atomically: true, encoding: .utf8); XCTAssertEqual(NoteStore.unique("A", in: dir).lastPathComponent, "A 2.md")
    }
    func testConflictKeepsBoth() throws {
        let u = dir.appendingPathComponent("n.md"); try "one".write(to: u, atomically: true, encoding: .utf8); let known = NoteStore.modified(u); XCTAssertEqual(try NoteStore.save("two", to: u, known: known), .saved(u))
        try "other app".write(to: u, atomically: true, encoding: .utf8); try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: u.path)
        guard case .conflict(let c) = try NoteStore.save("mine", to: u, known: known) else { return XCTFail() }; XCTAssertEqual(try String(contentsOf: u, encoding: .utf8), "other app"); XCTAssertEqual(try String(contentsOf: c, encoding: .utf8), "mine")
    }
    func testListAndSearch() throws {
        try "# Shopping\nmilk and Bread".write(to: dir.appendingPathComponent("Shopping.md"), atomically: true, encoding: .utf8); try "bread recipe".write(to: dir.appendingPathComponent("Cook.md"), atomically: true, encoding: .utf8); try "x".write(to: dir.appendingPathComponent("a.png"), atomically: true, encoding: .utf8)
        let sub = dir.appendingPathComponent("sub"); try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true); try "deep bread".write(to: sub.appendingPathComponent("Deep.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Set(NoteStore.list(dir).map(\.title)), ["Shopping", "Cook"]); XCTAssertEqual(NoteStore.search(dir, "BREAD milk", recursive: false).map(\.title), ["Shopping"]); XCTAssertEqual(NoteStore.search(dir, "bread", recursive: true).count, 3); XCTAssertEqual(NoteStore.search(dir, "cook bread", recursive: true).first?.title, "Cook")
    }
    /// Regression: code blocks came back from Apple Notes as one line without fences ("a\nb" → "ab"), and sync wrote that over the note.
    func testMarkdownCodeBlockRoundTrip() {
        let md = "Intro\n```\nlet a = 1 < 2\nprint(a)\n```\nAfter"
        XCTAssertEqual(MarkdownHTML.markdown(MarkdownHTML.html(md)), md)
    }
    func testMarkdownRoundTrip() {
        let md = "# Title\n\nSome **bold**, *it* and `code` & <tags>\n- one\n- two\n\n1. first\n2. second\n\n[site](https://x.com/?a=1&b=2)"
        let h = MarkdownHTML.html(md); XCTAssertTrue(h.contains("<ul><li>one</li><li>two</li></ul>")); XCTAssertTrue(h.contains("&lt;tags&gt;")); XCTAssertEqual(MarkdownHTML.markdown(h), md)
        XCTAssertEqual(MarkdownHTML.html("[x](javascript:alert(1))"), "<div>[x](javascript:alert(1))</div>"); XCTAssertEqual(MarkdownHTML.markdown("<div><h1>Hi</h1></div>\n<div><br></div>\n<div>a&nbsp;&amp;lt;</div><script>bad()</script>"), "# Hi\n\n\na &lt;"); XCTAssertEqual(MarkdownHTML.markdown(""), ""); _ = MarkdownHTML.markdown("<ol><li>a"); _ = MarkdownHTML.html("```\nunclosed")
    }
    func testSyncPlan() {
        func L(_ f: String, _ t: String) -> NoteSync.Local { .init(file: f, text: t) }; func R(_ i: String, _ m: Double) -> NoteSync.Remote { .init(id: i, name: i, body: "", modified: m) }; func K(_ i: String, _ t: String, _ m: Double) -> NoteSync.Link { .init(id: i, localHash: NoteSync.hash(t), remoteModified: m) }
        let p = NoteSync.plan(local: [L("new.md", "x"), L("same.md", "s"), L("mine.md", "m2"), L("theirs.md", "t"), L("both.md", "b2"), L("gone.md", "g")], remote: [R("1", 10), R("2", 10), R("3", 20), R("4", 20), R("5", 5), R("7", 1)],
                              links: ["same.md": K("1", "s", 10), "mine.md": K("2", "m", 10), "theirs.md": K("3", "t", 10), "both.md": K("4", "b", 10), "gone.md": K("6", "g", 1), "deleted.md": K("7", "d", 1)])
        XCTAssertEqual(p, [.conflict("both.md", "4"), .unlink("gone.md"), .updateRemote("mine.md", "2"), .createRemote("new.md"), .updateLocal("theirs.md", "3"), .createLocal("5")])
    }
    func testScriptCannotBeInjected() { let s = AppleNotes.script("x", ["body": .string("\"); evil(); (\"\u{2028}\\")]); XCTAssertTrue(s.contains(#""\"); evil(); (\"\u2028\\""#), s) }
    func testObsidian() throws {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; let d = Date(timeIntervalSince1970: 1_766_000_000), l = Locale(identifier: "en_US_POSIX")
        XCTAssertEqual(Obsidian.format("YYYY-MM-DD", d, locale: l, calendar: c), "2025-12-17"); XCTAssertEqual(Obsidian.format("YYYY/MM-MMMM/dddd [the] D", d, locale: l, calendar: c), "2025/12-December/Wednesday the 17")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".obsidian"), withIntermediateDirectories: true); try #"{"folder":"Daily/../..","format":"YYYY-MM-DD","template":"T/day"}"#.write(to: dir.appendingPathComponent(".obsidian/daily-notes.json"), atomically: true, encoding: .utf8)
        let n = Obsidian.dailyNote(dir, d, locale: l, calendar: c); XCTAssertEqual(n.url.path, dir.path + "/Daily/2025-12-17.md", "never outside the vault"); XCTAssertEqual(n.template?.lastPathComponent, "day.md")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("T"), withIntermediateDirectories: true); try "# {{title}}".write(to: n.template!, atomically: true, encoding: .utf8)
        try Obsidian.append("- a", to: n.url, template: n.template); try Obsidian.append("- b", to: n.url, template: n.template); XCTAssertEqual(try String(contentsOf: n.url, encoding: .utf8), "# 2025-12-17\n- a\n- b\n")
        XCTAssertTrue(Obsidian.link(dir, n.url)!.absoluteString.hasSuffix("file=Daily%2F2025-12-17.md")); XCTAssertNil(Obsidian.link(dir, URL(fileURLWithPath: "/etc/hosts")))
    }
    @MainActor func testFeatureSaves() async throws {
        let f = NotesFeature(); f.folder = dir.path; try f.start(); f.new(); f.text = "Hello note\nbody"; f.saveNow(); XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("Hello note.md"), encoding: .utf8), "Hello note\nbody")
        f.text += "!"; f.stop(); XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("Hello note.md"), encoding: .utf8).hasSuffix("!"), "stop() saves"); f.folder = ""
    }
    /// Regression: "Move to Trash" on a note trashed it without asking (rule 4). Under tests confirm() answers No, so the file must stay.
    @MainActor func testTrashAsksFirst() throws {
        let f = NotesFeature(); f.folder = dir.path; try f.start(); defer { f.stop(); f.folder = "" }
        let u = dir.appendingPathComponent("Keep me.md"); try "text".write(to: u, atomically: true, encoding: .utf8)
        f.trash(NoteFile(url: u, title: "Keep me", preview: "", modified: Date()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: u.path))
    }
}

final class TaskTests: XCTestCase {
    var cal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; c.locale = Locale(identifier: "en_GB"); return c }
    func testQuickTask() {
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 15))!; func q(_ s: String) -> QuickTask { QuickTask(s, now: now, calendar: cal) }; func at(_ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, y: Int = 2026) -> Date { cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi))! }
        var t = q("Call Ana tomorrow at 5pm #work !high"); XCTAssertEqual(t.title, "Call Ana"); XCTAssertEqual(t.due, at(12, 18, 17)); XCTAssertTrue(t.hasTime); XCTAssertEqual(t.tags, ["work"]); XCTAssertEqual(t.priority, "high")
        t = q("Pay rent on 1 feb"); XCTAssertEqual(t.title, "Pay rent"); XCTAssertEqual(t.due, at(2, 1, y: 2027)); XCTAssertFalse(t.hasTime)
        t = q("Standup at 9:30"); XCTAssertEqual(t.due, at(12, 18, 9, 30), "already past today"); t = q("Buy 3 apples"); XCTAssertNil(t.due); XCTAssertEqual(t.title, "Buy 3 apples"); t = q("Review chapter 5"); XCTAssertNil(t.due); t = q("Enjoy the sun"); XCTAssertNil(t.due); t = q("Report in 2 weeks"); XCTAssertEqual(t.due, at(12, 31)); XCTAssertEqual(t.title, "Report")
        t = q("tomorrow"); XCTAssertEqual(t.title, "tomorrow", "a task needs a title"); t = q(""); XCTAssertEqual(t.title, ""); t = q("Fix #123"); XCTAssertEqual(t.title, "Fix #123"); t = q("Lunch friday 12:15"); XCTAssertEqual(t.due, at(12, 18, 12, 15))
    }
    func testThingsURL() { let n = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9))!; let u = Things.addURL(QuickTask("Tea & cake + milk tomorrow at 5pm #home", now: n, calendar: cal), calendar: cal)!.absoluteString; XCTAssertEqual(u, "things:///add?title=Tea%20%26%20cake%20%2B%20milk&when=2026-12-18@17:00&tags=home") }
    func testPlane() {
        let v = JSONValue(text: #"{"results":[{"id":"a","name":"N","sequence_id":7,"priority":"high","state":{"id":"s","group":"started"}},{"id":"b","name":"M","state":"t"},{"bad":1}],"next_page_results":false}"#)!
        XCTAssertEqual(PlaneAPI.items(v).map(\.state), ["s", "t"]); XCTAssertEqual(PlaneAPI.items(v)[0].number, 7); XCTAssertEqual(PlaneAPI.items(.null), [])
        XCTAssertTrue(PlaneAPI.validBase("https://plane.example.com")); XCTAssertFalse(PlaneAPI.validBase("http://plane.example.com"), "no keys over plain http"); XCTAssertTrue(PlaneAPI.validBase("http://localhost:8000")); XCTAssertFalse(PlaneAPI.validBase("x"))
    }
    func testGitHub() throws {
        let v = JSONValue(text: #"{"data":{"mine":{"nodes":[{"id":"1","title":"T","number":4,"url":"https://github.com/a/b/pull/4","isDraft":true,"repository":{"nameWithOwner":"a/b"},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE"}}}]}}]},"review":{"nodes":[{}, {"id":"2","title":"R","commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}}]}}}"#)!
        let p = try GitHubAPI.prs(v); XCTAssertEqual(p.map(\.checks), ["FAILURE", nil]); XCTAssertEqual(p.map(\.mine), [true, false]); XCTAssertThrowsError(try GitHubAPI.prs(JSONValue(text: #"{"data":null,"errors":[{"message":"Bad"}]}"#)!))
        let n = GitHubAPI.notes(JSONValue(text: #"[{"id":"9","reason":"review_requested","updated_at":"2026-01-02T03:04:05Z","subject":{"title":"S","type":"PullRequest","url":"https://api.github.com/repos/a/b/pulls/12"},"repository":{"full_name":"a/b"}}]"#)!); XCTAssertEqual(n[0].url?.absoluteString, "https://github.com/a/b/pull/12"); XCTAssertEqual(n[0].reason, "review requested"); XCTAssertNotNil(n[0].date)
        XCTAssertEqual(GitHubAPI.runs(JSONValue(text: #"{"workflow_runs":[{"id":5,"name":"CI","status":"in_progress","conclusion":null,"html_url":"https://x"}]}"#)!, repo: "a/b")[0].status, "in_progress"); XCTAssertTrue(GitHubAPI.validRepo("a-b/c.d")); XCTAssertFalse(GitHubAPI.validRepo("a/b/../c")); XCTAssertFalse(GitHubAPI.validRepo("a"))
    }
    func testLinear() throws {
        let v = JSONValue(text: #"{"data":{"viewer":{"assignedIssues":{"nodes":[{"id":"i","identifier":"ENG-1","title":"T","url":"https://linear.app/x","state":{"name":"Todo"}}]}},"notifications":{"nodes":[{"id":"n","readAt":null,"issue":{"identifier":"ENG-2","title":"U"}},{"id":"m","readAt":"2026","issue":{}},{"id":"p","readAt":null}]},"teams":{"nodes":[{"id":"t","name":"Eng","key":"ENG","states":{"nodes":[{"id":"z","type":"completed","position":5},{"id":"y","type":"completed","position":2},{"id":"w","type":"started","position":1}]}}]}}}"#)!
        XCTAssertEqual(LinearAPI.issues(v)[0].detail, "ENG-1 · Todo"); XCTAssertEqual(LinearAPI.unread(v).map(\.id), ["n"]); XCTAssertEqual(LinearAPI.teams(v)[0].done, "y"); XCTAssertThrowsError(try LinearAPI.check(JSONValue(text: #"{"errors":[{"message":"x"}]}"#)!))
    }
    func testXcode() throws {
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }; let b = d.appendingPathComponent("My-App-abcdefghijklmnopqrstuvwxyzab/Logs/Build"); try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let p: [String: Any] = ["logs": ["A": ["timeStartedRecording": 100.0, "timeStoppedRecording": 112.5, "schemeIdentifier-schemeName": "S", "primaryObservable": ["highLevelStatus": "E", "totalNumberOfErrors": 3, "totalNumberOfWarnings": 1]], "B": ["timeStartedRecording": 200.0, "timeStoppedRecording": 201.0, "primaryObservable": ["highLevelStatus": "W"]], "C": ["title": "no times"]]]
        try PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0).write(to: b.appendingPathComponent("LogStoreManifest.plist")); let r = XcodeBuild.scan(d)
        XCTAssertEqual(r.map(\.status), [.warnings, .failed]); XCTAssertEqual(r[1].errors, 3); XCTAssertEqual(r[1].duration, 12.5); XCTAssertEqual(r[0].project, "My-App"); XCTAssertEqual(XcodeBuild.parse(Data("x".utf8), project: ""), []); XCTAssertEqual(XcodeBuild.scan(URL(fileURLWithPath: "/nope")), [])
    }
}

final class SalesTests: XCTestCase {
    func testFormats() {
        let s = SalesAPI.stripe(JSONValue(text: #"{"data":[{"id":"a","type":"charge","amount":1000,"currency":"usd","created":1000},{"type":"refund","amount":-400,"currency":"usd","created":1001},{"type":"payout","amount":-600,"currency":"usd","created":1002},{"type":"payment","amount":500,"currency":"jpy","created":1003},{"type":"adjustment","reporting_category":"dispute","amount":-100,"currency":"usd","created":1}]}"#)!)
        XCTAssertEqual(s.map(\.amount), [1000, -400, 500, -100]); XCTAssertEqual(s.filter(\.isOrder).count, 2); XCTAssertEqual(SalesAPI.major(500, "JPY"), 500); XCTAssertEqual(SalesAPI.major(500, "USD"), 5)
        let g = SalesAPI.gumroad(JSONValue(text: #"{"success":true,"sales":[{"price":1500,"created_at":"2026-01-02T03:04:05Z","refunded":false},{"price":900,"created_at":"2026-01-02T03:04:05Z","refunded":true}]}"#)!); XCTAssertEqual(g.map(\.amount), [1500])
        let l = SalesAPI.lemon(JSONValue(text: #"{"data":[{"attributes":{"status":"paid","total_usd":1199,"created_at":"2026-08-17T09:45:53.000000Z"}},{"attributes":{"status":"partial_refund","total_usd":1000,"refunded_amount_usd":300,"created_at":"2026-08-17T09:45:53.000000Z"}},{"attributes":{"status":"pending","total_usd":5,"created_at":"2026-08-17T09:45:53.000000Z"}},{"attributes":{"status":"paid","test_mode":true,"total_usd":5,"created_at":"2026-08-17T09:45:53.000000Z"}}]}"#)!); XCTAssertEqual(l.map(\.amount), [1199, 700])
    }
    func testSummary() {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; let n = Date(timeIntervalSince1970: 1_766_000_000); func S(_ a: Int, _ d: Double, _ cur: String = "USD", _ o: Bool = true) -> Sale { Sale(source: "", amount: a, currency: cur, date: n.addingTimeInterval(-d * 86400), isOrder: o) }
        let s = SalesSummary([S(1000, 0), S(-200, 0, "USD", false), S(500, 3), S(700, 20), S(999, 45), S(100, 0, "EUR")], now: n, calendar: c); XCTAssertEqual(s.today, ["USD": 800, "EUR": 100]); XCTAssertEqual(s.week["USD"], 1300); XCTAssertEqual(s.month["USD"], 2000); XCTAssertEqual(s.orders, 2); XCTAssertEqual(s.days[29], 8); XCTAssertEqual(s.days[9], 7); XCTAssertEqual(SalesSummary([], now: n).month, [:])
    }
}

@MainActor final class FocusHabitTests: XCTestCase {
    func testPlan() {
        let t = Date(timeIntervalSince1970: 0); var p = FocusPlan(focus: 1500, rest: 300, rounds: 2, start: t); func s(_ x: Double) -> FocusPlan.Phase { p.state(t.addingTimeInterval(x)).phase }
        XCTAssertEqual(s(0), .focus); XCTAssertEqual(s(1499), .focus); XCTAssertEqual(s(1500), .rest); XCTAssertEqual(s(1800), .focus); XCTAssertEqual(p.state(t.addingTimeInterval(1800)).round, 2); XCTAssertEqual(s(3300), .done); XCTAssertEqual(s(99999), .done); XCTAssertEqual(s(-5), .focus)
        p.pause(t.addingTimeInterval(100)); XCTAssertEqual(p.state(t.addingTimeInterval(5000)).left, 1400); p.resume(t.addingTimeInterval(1100)); XCTAssertEqual(p.state(t.addingTimeInterval(1200)).left, 1300); XCTAssertEqual(FocusPlan.clock(65), "01:05"); XCTAssertEqual(FocusPlan.clock(3661), "1:01:01")
        XCTAssertEqual(FocusPlan(focus: 60, rest: 0, rounds: 1, start: t).state(t.addingTimeInterval(60)).phase, .done)
    }
    /// Regression: with no break between rounds only the last round was added to the day's focus minutes.
    func testFocusRoundsWithoutBreakAreCounted() {
        let t = Date(timeIntervalSince1970: 0), p = FocusPlan(focus: 600, rest: 0, rounds: 3, start: t)
        var last: (phase: FocusPlan.Phase, round: Int)? = (.focus, 1), ended = 0
        for x in stride(from: 0.0, through: 1900, by: 1) {
            let s = p.state(t.addingTimeInterval(x))
            if FocusPlan.focusEnded(from: last, to: (s.phase, s.round)) { ended += 1 }
            last = (s.phase, s.round)
        }
        XCTAssertEqual(ended, 3)
        XCTAssertFalse(FocusPlan.focusEnded(from: (.rest, 1), to: (.focus, 2)))
        XCTAssertTrue(FocusPlan.focusEnded(from: (.focus, 1), to: (.rest, 1)))
    }
    func testSites() { let s = ["example.com", "https://www.reddit.com/r/all"]; XCTAssertTrue(FocusPlan.blocked("https://www.example.com/x", s)); XCTAssertTrue(FocusPlan.blocked("https://old.reddit.com", s)); XCTAssertFalse(FocusPlan.blocked("https://notexample.com", s)); XCTAssertFalse(FocusPlan.blocked("https://a.com/?u=example.com", s)); XCTAssertFalse(FocusPlan.blocked("", s)); XCTAssertFalse(FocusPlan.blocked("https://a.com", [""])) }
    func testStreak() {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; let n = Date(timeIntervalSince1970: 1_766_000_000); func k(_ d: Int) -> String { Dates.dayKey(n.addingTimeInterval(Double(-d) * 86400), c) }
        var h = Habit(name: "x"); XCTAssertEqual(h.streak(n, c), 0); h.days = [k(1), k(2), k(4)]; XCTAssertEqual(h.streak(n, c), 2, "today is still open"); h.days.insert(k(0)); XCTAssertEqual(h.streak(n, c), 3)
        h.weekdays = [2, 4, 6]; h.days = [k(0), k(2), k(5)]; XCTAssertEqual(h.streak(n, c), 3, "only planned days count"); h.weekdays = []; XCTAssertEqual(h.streak(n, c), 0)
    }
    func testUsageLog() {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; let m = Date(timeIntervalSince1970: 86400 * 20000); var l = UsageLog()
        l.add("a", name: "A \"x\"", from: m.addingTimeInterval(-60), to: m.addingTimeInterval(30), c); l.add("a", name: "A \"x\"", from: m, to: m.addingTimeInterval(-5), c); l.add("b", name: "B", from: m, to: m.addingTimeInterval(10), c)
        XCTAssertEqual(l.days.count, 2); XCTAssertEqual(l.top(Array(l.days.keys)).map(\.seconds), [90, 10]); XCTAssertTrue(UsageLog.csv(l).contains("\"A \"\"x\"\"\"")); l.prune(keep: 0, now: m, c); XCTAssertEqual(l.days.count, 1)
    }
    func testBookmarks() {
        XCTAssertEqual(PageTitle.parse("<html><TITLE lang=en>\n A &amp; B &#39;c&#39; </TITLE>"), "A & B 'c'"); XCTAssertNil(PageTitle.parse("<p>x")); let f = BookmarksFeature(); f.links = []
        f.add("example.com #work #x", later: false); f.add("https://example.com #y", later: true); f.add("javascript:alert(1)", later: false); f.add("hello", later: false); f.add("", later: false); XCTAssertEqual(f.links.count, 1); XCTAssertEqual(f.links[0].tags, ["work", "x", "y"]); XCTAssertTrue(f.links[0].readLater); f.query = "#work"; XCTAssertEqual(f.filtered(later: true).count, 1); f.links = []
    }
}

final class ImageTests: XCTestCase {
    private func picture() -> CGImage {
        let c = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(srgbRed: 0.75, green: 0.85, blue: 0.95, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 800, height: 600)); c.setFillColor(CGColor(srgbRed: 0.8, green: 0.2, blue: 0.1, alpha: 1)); c.fillEllipse(in: CGRect(x: 250, y: 130, width: 300, height: 340)); c.setFillColor(CGColor(srgbRed: 0.1, green: 0.5, blue: 0.1, alpha: 1)); c.fill(CGRect(x: 385, y: 460, width: 30, height: 70)); return c.makeImage()!
    }
    func testBasics() throws {
        XCTAssertTrue(ImageTools.fit(4000, 2000, longest: 1000) == (1000, 500)); XCTAssertTrue(ImageTools.fit(100, 50, longest: 1000) == (100, 50)); XCTAssertTrue(ImageTools.fit(10000, 1, longest: 100) == (100, 1))
        for f in ImageTools.Format.allCases { let d = try ImageTools.encode(ImageTools.resize(picture(), longest: 200), f), i = ImageTools.load(d); XCTAssertEqual(i?.width, 200, f.rawValue); XCTAssertEqual(i?.height, 150) }; XCTAssertNil(ImageTools.load(Data("no".utf8)))
    }
    func testBackground() throws {
        let o: CGImage
        do { o = try ImageTools.removeBackground(picture(), crop: false) } catch { throw XCTSkip("Vision: \(error.localizedDescription)") }
        XCTAssertEqual(o.width, 800); let r = NSBitmapImageRep(cgImage: o); XCTAssertLessThan(r.colorAt(x: 5, y: 5)!.alphaComponent, 0.1); XCTAssertGreaterThan(r.colorAt(x: 400, y: 300)!.alphaComponent, 0.9); print("NOTE background removal ran for real")
    }
}

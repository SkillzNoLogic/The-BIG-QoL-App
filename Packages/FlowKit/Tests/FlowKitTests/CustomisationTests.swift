import XCTest
import AppKit
import QoLCore
@testable import FlowKit

/// The options every feature offers: keys, defaults and the logic behind them.
@MainActor final class CustomisationTests: XCTestCase {
    private let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()

    // MARK: every feature

    /// Reads the keys of all @Setting properties, including private ones.
    private func settingKeys(_ f: Feature) -> [String] {
        var out: [String] = [], m: Mirror? = Mirror(reflecting: f)
        while let x = m {
            for c in x.children where String(describing: type(of: c.value)).hasPrefix("Setting<") {
                if let k = Mirror(reflecting: c.value).children.first(where: { $0.label == "key" })?.value as? String { out.append(k) }
            }
            m = x.superclassMirror
        }
        return out
    }
    func testEveryFeatureHasAPageAndPrefixedKeys() {
        for f in FlowKit.features() {
            XCTAssertNotNil(f.settingsView, "\(f.id) has no settings page")
            let keys = settingKeys(f)
            XCTAssertGreaterThanOrEqual(keys.count, 3, "\(f.id) offers fewer than three options")
            for k in keys { XCTAssertTrue(k.hasPrefix(f.id + "."), "\(f.id): \(k) is not reset with the feature") }
            XCTAssertEqual(Set(keys).count, keys.count, "\(f.id) uses a key twice")
        }
    }
    func testKeptKeysAreRealSettings() {
        for f in FlowKit.features() { let keys = Set(settingKeys(f)); XCTAssertTrue(f.keysKeptOnReset.isSubset(of: keys), "\(f.id): \(f.keysKeptOnReset.subtracting(keys)) is not one of its settings") }
    }
    func testResetKeepsUserContent() {
        let l = LauncherFeature(); l.aliases = ["br": "app:/Applications/Safari.app"]; l.quicklinks = [Quicklink(name: "Mine", url: "https://x.org/{query}")]
        XCTAssertFalse(l.hasCustomSettings, "user content is not a changed option")
        l.compact = true; l.resetSettings()
        XCTAssertFalse(l.compact); XCTAssertEqual(l.aliases, ["br": "app:/Applications/Safari.app"]); XCTAssertEqual(l.quicklinks.map(\.name), ["Mine"])
        let n = NotesFeature(); n.tabs = NoteTabs(); n.folder = "/tmp/notes-x"; n.fontSize = 20; n.resetSettings(); XCTAssertEqual(n.folder, "/tmp/notes-x"); XCTAssertEqual(n.fontSize, 13)
        let fo = FocusFeature(); fo.log = ["2026-01-01": 25]; fo.minutes = 50; fo.resetSettings(); XCTAssertEqual(fo.log, ["2026-01-01": 25]); XCTAssertEqual(fo.minutes, 25)
        let ls = LocalSendFeature(), id = ls.fingerprint; ls.notify = false; ls.resetSettings(); XCTAssertEqual(ls.fingerprint, id, "paired devices still know this Mac")
        for x in ["launcher.", "notes.", "focus-session.", "localsend."] { Settings.reset(prefix: x) }
    }
    func testResetRestoresDefaults() {
        let l = LauncherFeature(); l.width = 900; l.hiddenKinds = [.app]; l.kindOrder = [.running]; l.decimals = 2
        XCTAssertTrue(l.hasCustomSettings)
        l.resetSettings()
        XCTAssertEqual(l.width, 720); XCTAssertEqual(l.hiddenKinds, []); XCTAssertEqual(l.kindOrder, []); XCTAssertEqual(l.decimals, 10)
        let t = TextToolsFeature(); t.defaultTool = .hash; t.resetSettings(); XCTAssertEqual(t.tool, .jsonFormat, "the cached tool follows the reset")
        let m = MediaToolsFeature(); m.defaultTab = .archive; m.resetSettings(); XCTAssertEqual(m.tab, .video)
    }

    // MARK: launcher

    func testLauncherWindowPlacement() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800), size = CGSize(width: 600, height: 400)
        XCTAssertEqual(LauncherFeature.origin(size: size, in: screen, .upper), CGPoint(x: 200, y: 272), "the original place")
        XCTAssertEqual(LauncherFeature.origin(size: size, in: screen, .center), CGPoint(x: 200, y: 200))
        XCTAssertEqual(LauncherFeature.origin(size: size, in: screen, .top), CGPoint(x: 200, y: 376))
        let l = LauncherFeature(); l.width = 100; l.height = 5000; XCTAssertEqual(l.windowSize, CGSize(width: 480, height: 1000)); Settings.reset(prefix: "launcher.")
    }
    func testRankingOrder() {
        for k in LauncherItem.Kind.allCases { XCTAssertEqual(LauncherModel.weight(k, order: []), LauncherModel.weight(k), "empty order is the built-in one") }
        let o: [LauncherItem.Kind] = [.running, .app]
        XCTAssertGreaterThan(LauncherModel.weight(.running, order: o), LauncherModel.weight(.app, order: o))
        XCTAssertGreaterThan(LauncherModel.weight(.app, order: o), LauncherModel.weight(.command, order: o), "kinds left out rank below the listed ones")
    }
    func testCalculatorFormats() {
        XCTAssertEqual(Calculator.format(1234.5678), Calculator.format(1234.5678, decimals: 10, grouping: true), "defaults unchanged")
        XCTAssertFalse(Calculator.format(1234.5, grouping: false).contains(where: { !$0.isNumber && $0 != "." && $0 != "," }))
        XCTAssertEqual(Calculator.format(1234.5678, decimals: 2, grouping: false).filter(\.isNumber), "123457")
        XCTAssertEqual(Calculator.format(2.0 / 3, decimals: 0), "1")
    }
    /// Regression: ↑ recalled only the newest search; the recalled text made the field non-empty, so the next ↑ moved the selection instead.
    func testLauncherHistoryRecallStepsBack() throws {
        let f = LauncherFeature(); try f.start(); defer { f.stop(); Settings.reset(prefix: "launcher.") }
        let item = LauncherSources.answer("t", "t", "", icon: "equal.circle", copy: "")
        f.record(item, query: "older"); f.record(item, query: "newer")
        f.model.prepare(); f.model.query = ""; f.model.selection = 0
        f.model.move(-1); XCTAssertEqual(f.model.query, "newer")
        f.model.move(-1); XCTAssertEqual(f.model.query, "older")
        f.model.move(-1); XCTAssertEqual(f.model.query, "older", "stays at the oldest")
    }
    func testLauncherSourcesAndLimits() throws {
        let f = LauncherFeature(); try f.start(); defer { f.stop(); Settings.reset(prefix: "launcher.") }
        f.model.setApps([.init(path: "/Applications/Safari.app", name: "Safari", alternate: "Safari"), .init(path: "/Applications/Slack.app", name: "Slack", alternate: "Slack")]); f.model.prepare()
        f.model.query = "s"; XCTAssertTrue(f.model.results.contains { $0.kind == .app })
        f.maxResults = 5; f.model.refresh(); XCTAssertLessThanOrEqual(f.model.results.count, 5)
        f.hiddenKinds = [.app]; f.model.refresh(); XCTAssertFalse(f.model.results.contains { $0.kind == .app })
        f.calculator = false; f.model.query = "2+2"; XCTAssertNotEqual(f.model.results.first?.kind, .answer)
        f.calculator = true; f.copyFormatted = true; f.model.query = "1000*3"; XCTAssertEqual(f.model.results.first?.copyText, Calculator.format(3000))
        f.copyFormatted = false; f.model.refresh(); XCTAssertEqual(f.model.results.first?.copyText, "3000")
    }
    func testScriptPath() {
        XCTAssertEqual(UserScript.path(extra: ""), UserScript.basePath)
        XCTAssertEqual(UserScript.path(extra: "~/bin, relative:/opt/x"), NSHomeDirectory() + "/bin:/opt/x:" + UserScript.basePath)
        let s = UserScript(path: "/x/a.sh", source: "#!/bin/sh\n# @title A\n")!
        XCTAssertTrue(s.commandLine([], extraPath: "/opt/y").contains("PATH=/opt/y:" + UserScript.basePath))
    }

    // MARK: clipboard and text

    func testClipboardFilters() {
        XCTAssertTrue(ClipboardFeature.keeps(ClipContent(kind: .text, text: "a"), skip: [], minLength: 1), "default keeps everything")
        XCTAssertFalse(ClipboardFeature.keeps(ClipContent(kind: .text, text: " ab "), skip: [], minLength: 3))
        XCTAssertFalse(ClipboardFeature.keeps(ClipContent(kind: .link, text: "https://a.b"), skip: [.link], minLength: 1))
        XCTAssertTrue(ClipboardFeature.keeps(ClipContent(kind: .color, text: "#fff"), skip: [], minLength: 10), "the length only applies to text")
        let a = ClipEntry(kind: .text, text: "a", hash: "a"), b = ClipEntry(kind: .text, text: "b", pinned: true, hash: "b")
        XCTAssertEqual(ClipboardStore.search([a, b], "").map(\.text), ["b", "a"]); XCTAssertEqual(ClipboardStore.search([a, b], "", pinnedFirst: false).map(\.text), ["a", "b"])
    }
    func testCleanURLOptions() {
        let u = "http://example.com/page?utm_source=x&id=2#top"
        XCTAssertEqual(URLCleaner.clean(u), "http://example.com/page?id=2#top", "defaults as before")
        XCTAssertEqual(URLCleaner.clean(u, options: .init(stripFragment: true, upgradeHTTPS: true)), "https://example.com/page?id=2")
        XCTAssertEqual(URLCleaner.clean("http://plain.org/a", rules: [], options: .init(upgradeHTTPS: true)), "https://plain.org/a", "works without rules")
        XCTAssertEqual(URLCleaner.clean("http://plain.org/a", rules: []), "http://plain.org/a")
        let f = CleanURLFeature(); XCTAssertNotNil(f.launcherAnswer("https://a.com/?utm_source=x")); f.inLauncher = false; XCTAssertNil(f.launcherAnswer("https://a.com/?utm_source=x")); Settings.reset(prefix: "clean-url.")
    }
    func testSnippetOptions() {
        var m = SnippetMatcher(), s = [Snippet(name: "x", trigger: ";hi", text: "Hello")]
        XCTAssertNil(";HI".map { m.type(String($0), s, wordBoundary: true) }.last!, "case-sensitive by default")
        m.reset(); XCTAssertEqual(";HI".map { m.type(String($0), s, wordBoundary: true, caseSensitive: false) }.last!?.text, "Hello")
        s = []
        let now = cal.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 5, minute: 6))!
        XCTAssertEqual(SnippetTemplate.expand("{date} {time}", now: now, clipboard: { "" }, locale: Locale(identifier: "en_US_POSIX"), calendar: cal, dateFormat: "dd.MM.yyyy", timeFormat: "HH:mm").text, "04.03.2026 05:06")
        XCTAssertEqual(SnippetTemplate.expand("{date:yyyy}", now: now, clipboard: { "" }, calendar: cal, dateFormat: "dd").text, "2026", "an explicit format wins")
        XCTAssertEqual(SnippetTemplate.expand("{date}", now: now, clipboard: { "" }, locale: Locale(identifier: "en_US"), calendar: cal).text, SnippetTemplate.expand("{date}", now: now, clipboard: { "" }, locale: Locale(identifier: "en_US"), calendar: cal, dateFormat: "").text)
    }
    func testTextOptions() throws {
        XCTAssertEqual(try TextTool.jsonFormat.run(#"{"a":[1]}"#), "{\n  \"a\": [\n    1\n  ]\n}")
        XCTAssertEqual(try TextTool.jsonFormat.run(#"{"a":1}"#, options: .init(indent: "\t")), "{\n\t\"a\": 1\n}")
        XCTAssertTrue(try TextTool.count.run(String(repeating: "word ", count: 460)).contains("2 min"))
        XCTAssertTrue(try TextTool.count.run(String(repeating: "word ", count: 460), options: .init(wordsPerMinute: 460)).contains("1 min"))
        XCTAssertEqual(try TextTool.lorem.run("", options: .init(loremParagraphs: 3)).components(separatedBy: "\n\n").count, 3)
        let s = "  “Hi”,   there\nfriend  "
        XCTAssertEqual(PastePlainFeature.clean(s, .init()), s, "nothing changes by default")
        XCTAssertEqual(PastePlainFeature.clean(s, .init(trim: true, singleLine: true, straightQuotes: true, collapseSpaces: true)), "\"Hi\", there friend")
        XCTAssertEqual(EmojiFeature.remember("a", in: ["b", "a", "c"], limit: 2), ["a", "b"]); XCTAssertEqual(EmojiFeature.remember("a", in: ["b"], limit: 0), [])
    }

    // MARK: productivity

    func testNotesAndObsidian() {
        let d = Date(), n = [NoteFile(url: URL(fileURLWithPath: "/b.md"), title: "b", preview: "", modified: d), NoteFile(url: URL(fileURLWithPath: "/A.md"), title: "A", preview: "", modified: d.addingTimeInterval(-9))]
        XCTAssertEqual(NotesFeature.ordered(n, byTitle: false).map(\.title), ["b", "A"]); XCTAssertEqual(NotesFeature.ordered(n, byTitle: true).map(\.title), ["A", "b"])
        let t = cal.date(from: DateComponents(year: 2026, month: 1, day: 2, hour: 14, minute: 5))!
        XCTAssertEqual(ObsidianFeature.line("x", prefix: "- ", time: "HH:mm", date: t).count, "- 00:00 x".count, "the old default shape")
        XCTAssertEqual(ObsidianFeature.line("x", prefix: "- [ ] ", time: nil), "- [ ] x"); XCTAssertEqual(ObsidianFeature.line("x", prefix: "", time: "  "), "x")
    }
    func testFinderCutExpiry() {
        var c = FinderCut(); let t = Date(); c.copied(changeCount: 4, holdsFiles: true, at: t)
        c.expire(after: 0, now: t.addingTimeInterval(9999)); XCTAssertEqual(c.armed, 4, "0 never expires")
        c.expire(after: 60, now: t.addingTimeInterval(30)); XCTAssertEqual(c.armed, 4); c.expire(after: 60, now: t.addingTimeInterval(61)); XCTAssertNil(c.armed)
    }
    func testBookmarkOrder() {
        let n = Date(), l = [SavedLink(url: "https://b.org", title: "Zed", added: n, read: true), SavedLink(url: "https://a.org", title: "Alpha", added: n.addingTimeInterval(-60)), SavedLink(url: "https://c.org", title: "Mid", added: n.addingTimeInterval(-30))]
        XCTAssertEqual(BookmarksFeature.sorted(l, by: .unreadNewest).map(\.title), ["Mid", "Alpha", "Zed"])
        XCTAssertEqual(BookmarksFeature.sorted(l, by: .newest).map(\.title), ["Zed", "Mid", "Alpha"]); XCTAssertEqual(BookmarksFeature.sorted(l, by: .oldest).map(\.title), ["Alpha", "Mid", "Zed"])
        XCTAssertEqual(BookmarksFeature.sorted(l, by: .title).map(\.title), ["Alpha", "Mid", "Zed"]); XCTAssertEqual(BookmarksFeature.sorted(l, by: .site).map(\.url), ["https://a.org", "https://b.org", "https://c.org"])
        let f = BookmarksFeature(); let saved = f.links; f.links = l.map { var x = $0; x.readLater = true; return x }; f.hideRead = true
        XCTAssertEqual(f.filtered(later: true).map(\.title), ["Mid", "Alpha"]); f.links = saved; Settings.reset(prefix: "bookmarks.")
    }
    func testFocusHabitsAndTime() {
        XCTAssertEqual(FocusFeature.goalText(30, goal: 0), "Today 30 min"); XCTAssertEqual(FocusFeature.goalText(30, goal: 120), "Today 30 of 120 min")
        let at = { (h: Int, m: Int) in self.cal.date(from: DateComponents(year: 2026, month: 5, day: 6, hour: h, minute: m))! }
        XCTAssertFalse(HabitsFeature.reminderDue(at: at(19, 59), minutes: 1200, lastDay: nil, cal)); XCTAssertTrue(HabitsFeature.reminderDue(at: at(20, 0), minutes: 1200, lastDay: nil, cal))
        XCTAssertFalse(HabitsFeature.reminderDue(at: at(21, 0), minutes: 1200, lastDay: "2026-05-06", cal), "once a day")
        let h = HabitsFeature(), saved = h.habits, wd = cal.component(.weekday, from: at(9, 0))
        h.habits = [Habit(name: "Due", weekdays: [wd]), Habit(name: "Done", days: ["2026-05-06"], weekdays: [wd]), Habit(name: "Other day", weekdays: [wd % 7 + 1])]
        XCTAssertEqual(h.open(on: at(9, 0), cal).map(\.name), ["Due"]); h.habits = saved
        var log = UsageLog(); log.add("a", name: "A", from: at(9, 0), to: at(10, 0), cal)
        XCTAssertFalse(TimeTrackerFeature.overLimit(log, day: "2026-05-06", minutes: 0)); XCTAssertTrue(TimeTrackerFeature.overLimit(log, day: "2026-05-06", minutes: 60)); XCTAssertFalse(TimeTrackerFeature.overLimit(log, day: "2026-05-06", minutes: 61))
    }
    func testImageOptions() throws {
        let c = CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let clear = c.makeImage()!
        XCTAssertTrue(ImageTools.flatten(clear, on: nil) === clear, "transparent stays as it is")
        let white = ImageTools.flatten(clear, on: CutoutFill.white.rgb), rep = NSBitmapImageRep(cgImage: white)
        XCTAssertEqual(rep.colorAt(x: 0, y: 0)?.alphaComponent, 1); XCTAssertEqual(rep.colorAt(x: 1, y: 0)?.redComponent ?? 0, 1, accuracy: 0.01)
        let u = URL(fileURLWithPath: "/a/b/c.png")
        XCTAssertEqual(BackgroundRemoverFeature.destination(for: u, folder: "").path, "/a/b"); XCTAssertEqual(BackgroundRemoverFeature.destination(for: u, folder: "/out").path, "/out")
    }

    // MARK: AI

    func testAIOptions() throws {
        XCTAssertNil(AIOptions().maxTokens); XCTAssertNil(AIOptions().temperature); XCTAssertEqual(AIOptions(maxTokens: 4096, temperature: 3).temperature, 2)
        let msgs = [OpenAIWire.user("hi")]
        XCTAssertNil(OpenAIWire.body(model: "m", system: "", messages: msgs, tools: [])["max_tokens"], "nothing extra by default")
        let b = OpenAIWire.body(model: "m", system: "", messages: msgs, tools: [], maxTokens: 100, temperature: 0.3)
        XCTAssertEqual(b["max_tokens"]?.int, 100); XCTAssertEqual(b["temperature"]?.double, 0.3)
        var a = AIClient(provider: .anthropic, model: "claude-opus-5-5", key: "k", base: "", effort: .medium)
        XCTAssertEqual(try JSONValue(data: a.request(system: "", messages: [a.user("x")], tools: []).httpBody!)["max_tokens"]?.int, 32000, "the old default")
        a.options = AIOptions(maxTokens: 2048, temperature: 0.5)
        let body = try JSONValue(data: a.request(system: "", messages: [a.user("x")], tools: []).httpBody!)
        XCTAssertEqual(body["max_tokens"]?.int, 2048); XCTAssertNil(body["temperature"], "Claude rejects sampling settings")
        var o = AIClient(provider: .custom, model: "llama", key: nil, base: "http://localhost:11434/v1", effort: .medium); o.options = AIOptions(temperature: 0.2)
        XCTAssertEqual(try JSONValue(data: o.request(system: "", messages: [o.user("x")], tools: []).httpBody!)["temperature"]?.double, 0.2)
        XCTAssertFalse(AIClient(provider: .openrouter, model: "anthropic/claude-opus-5.5", key: nil, base: "", effort: .medium).sendsTemperature)
        XCTAssertTrue(AIClient(provider: .openrouter, model: "openai/gpt-5", key: nil, base: "", effort: .medium).sendsTemperature)
        let act = AIActionsFeature.defaults[0]
        XCTAssertEqual(AIActionsFeature.prompt(act, "t"), AIActionsFeature.prompt(act, "t", style: " "), "no style, no change")
        XCTAssertTrue(AIActionsFeature.prompt(act, "t", style: "Use British spelling").contains("Also: Use British spelling\n\nThe text"))
        XCTAssertEqual(AIPreset.builtIn.first?.prompt, AIChatFeature().system, "the first preset is the default instructions")
    }
    func testAgentsStatsAndMCP() {
        let busy = CodingAgent(pid: 1, tool: "Codex", cpu: 6, elapsed: "1", folder: nil), quiet = CodingAgent(pid: 1, tool: "Codex", cpu: 0, elapsed: "1", folder: nil)
        var a = AgentActivity(); _ = a.update([busy]); XCTAssertTrue(a.busy.contains(1))
        var b = AgentActivity(); _ = b.update([busy], threshold: 10); XCTAssertFalse(b.busy.contains(1), "below a higher threshold it is quiet")
        for _ in 0..<3 { _ = a.update([quiet]) }; XCTAssertFalse(a.busy.contains(1))
        XCTAssertTrue(MCPFeature.allowed("notes.show", blocked: [])); XCTAssertFalse(MCPFeature.allowed("notes.show", blocked: ["notes"])); XCTAssertTrue(MCPFeature.allowed("notes-x.show", blocked: ["notes"]))
        let r = [UsageRecord(key: "1", tool: "Codex", model: "m", date: Date(), use: .init(output: 1)), UsageRecord(key: "2", tool: "OpenCode", model: "m", date: Date(), use: .init(output: 1))]
        XCTAssertEqual(AIStatsFeature.counted(r, ignoring: []).count, 2); XCTAssertEqual(AIStatsFeature.counted(r, ignoring: ["Codex"]).map(\.tool), ["OpenCode"])
        XCTAssertFalse(AIStatsFeature.shouldAlert(cost: 50, limit: 0, day: "d", last: nil)); XCTAssertTrue(AIStatsFeature.shouldAlert(cost: 50, limit: 10, day: "d", last: nil)); XCTAssertFalse(AIStatsFeature.shouldAlert(cost: 50, limit: 10, day: "d", last: "d"))
    }

    // MARK: sharing and integrations

    func testSharingAndIntegrations() {
        XCTAssertFalse(LocalSendFeature.tooLarge(5_000_000_000, limitMB: 0)); XCTAssertTrue(LocalSendFeature.tooLarge(2_000_001, limitMB: 2)); XCTAssertFalse(LocalSendFeature.tooLarge(2_000_000, limitMB: 2))
        let t = QuickTask("Buy milk #home", now: Date(), calendar: cal)
        XCTAssertEqual(Things.addURL(t, calendar: cal)?.absoluteString, "things:///add?title=Buy%20milk&tags=home")
        XCTAssertEqual(Things.addURL(t, calendar: cal, when: "today", tags: ["home", "q"], reveal: true)?.absoluteString, "things:///add?title=Buy%20milk&when=today&tags=home,q&reveal=true")
        let items = [PlaneAPI.Item(id: "1", name: "a", number: 1, priority: "low", state: nil), PlaneAPI.Item(id: "2", name: "b", number: 2, priority: "urgent", state: nil), PlaneAPI.Item(id: "3", name: "c", number: 3, priority: "none", state: nil)]
        XCTAssertEqual(PlaneFeature.arrange(items, min: "none", byPriority: false).map(\.id), ["1", "2", "3"], "unchanged by default")
        XCTAssertEqual(PlaneFeature.arrange(items, min: "low", byPriority: true).map(\.id), ["2", "1"])
        XCTAssertEqual(LinearAPI.query(first: 50), LinearAPI.query); XCTAssertTrue(LinearAPI.query(first: 120).contains("assignedIssues(first: 120,"))
        let s = Date(), ok = XcodeBuild(id: "a", project: "p", scheme: "s", status: .succeeded, errors: 0, warnings: 0, start: s, end: s.addingTimeInterval(30))
        XCTAssertTrue(XcodeBuildsFeature.announces(ok, onlyFailures: false, minDuration: 0)); XCTAssertFalse(XcodeBuildsFeature.announces(ok, onlyFailures: true, minDuration: 0)); XCTAssertFalse(XcodeBuildsFeature.announces(ok, onlyFailures: false, minDuration: 60))
        let pr = { (id: String, mine: Bool) in GitHubAPI.PR(id: id, title: id, repo: "o/r", number: 1, url: nil, checks: nil, mine: mine, draft: false) }
        XCTAssertEqual(GitHubFeature.newReviews([pr("a", false)], seen: nil), [], "nothing on the first load")
        XCTAssertEqual(GitHubFeature.newReviews([pr("a", false), pr("b", false), pr("c", true)], seen: ["a"]).map(\.id), ["b"])
        XCTAssertEqual(SalesFeature.newOrders(5, day: "d", last: nil), 0); XCTAssertEqual(SalesFeature.newOrders(5, day: "d", last: ("d", 3)), 2); XCTAssertEqual(SalesFeature.newOrders(1, day: "e", last: ("d", 3)), 0)
    }
}

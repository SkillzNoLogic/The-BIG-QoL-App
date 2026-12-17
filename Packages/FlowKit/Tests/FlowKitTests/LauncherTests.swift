import XCTest
import AppKit
import Carbon.HIToolbox
import QoLCore
@testable import FlowKit

final class FuzzyTests: XCTestCase {
    private func best(_ q: String, _ c: [String]) -> String? { c.compactMap { x in FuzzyMatcher.score(q, x).map { (x, $0) } }.max { $0.1 < $1.1 }?.0 }
    func testOrder() {
        XCTAssertEqual(best("saf", ["Unsafe", "Safari", "System Audio File"]), "Safari")
        XCTAssertEqual(best("vsc", ["Visual Studio Code", "Services", "Advanced Vscale"]), "Visual Studio Code")
        XCTAssertEqual(best("code", ["Xcode", "Visual Studio Code", "Decoder"]), "Visual Studio Code")
        XCTAssertEqual(best("xcode", ["Xcode", "Xcode Beta"]), "Xcode")
        XCTAssertGreaterThan(FuzzyMatcher.score("note", "Notes")!, FuzzyMatcher.score("note", "Quick Notes")!)
    }
    func testDetails() {
        XCTAssertEqual(FuzzyMatcher.score("cafe", "Café"), 1000)
        XCTAssertNotNil(FuzzyMatcher.score("vstc", "Visual Studio Code"))
        XCTAssertNotNil(FuzzyMatcher.score("book face", "FaceTime Book"), "word order does not matter")
        XCTAssertNil(FuzzyMatcher.score("zzz", "Safari")); XCTAssertNil(FuzzyMatcher.score("longer than it", "long"))
        XCTAssertNil(FuzzyMatcher.score("abc", "a very long line where b comes and at last a c"), "scattered letters are noise")
        XCTAssertEqual(FuzzyMatcher.score("", "x"), 0)
        XCTAssertNotNil(FuzzyMatcher.score("ß", "Straße")); XCTAssertNotNil(FuzzyMatcher.score("日本", "日本語"))
    }
    func testLearning() {
        var l = UsageLearning(); let t = Date(timeIntervalSince1970: 1e9)
        XCTAssertEqual(l.boost("a", query: "s", now: t), 0)
        for _ in 0..<3 { l.record("a", query: "S", now: t) }; l.record("b", query: "x", now: t)
        XCTAssertGreaterThan(l.boost("a", query: "s", now: t), l.boost("a", query: "q", now: t))
        XCTAssertLessThan(l.boost("a", query: "q", now: t.addingTimeInterval(60 * 86400)), l.boost("b", query: "q", now: t), "old habits fade")
        XCTAssertEqual(l.frequent(5, now: t), ["a", "b"]); l.forget("a"); XCTAssertEqual(l.boost("a", query: "s", now: t), 0)
        XCTAssertLessThanOrEqual((0..<500).reduce(into: UsageLearning()) { x, _ in x.record("z", query: "z", now: t) }.boost("z", query: "z", now: t), 360)
    }
}

final class CalculatorTests: XCTestCase {
    func testValues() {
        let ok: [(String, Double)] = [("1+2*3", 7), ("(1+2)*3", 9), ("2^3^2", 512), ("-2^2", -4), ("2(3+4)", 14), ("10/4", 2.5), ("0.1+0.2", 0.3), ("1,250+1", 1251), ("max(1,250)", 250), ("max(1, 250, 3)", 250),
            ("200+10%", 220), ("200-10%", 180), ("20% of 50", 10), ("20% off 50", 40), ("30 is what % of 120", 25), ("10%+5%", 0.15), ("5!", 120), ("sqrt(16)+1", 5), ("√9*2", 6), ("2pi", 2 * .pi), ("0xff + 1", 256), ("0b101*2", 10), ("1e3*2", 2000),
            ("10 % 3", 1), ("10 mod 4", 2), ("3 x 4", 12), ("6÷2×3", 9), ("what is 2 plus 2?", 4), ("=7*6", 42), ("(2+3", 5), ("2**3", 8), ("log(1000)", 3), ("ln(e)", 1), ("pow(2,10)", 1024), ("--5+1", 6), ("5-3", 2), ("round(2.6)*1", 3), ("2e*1", 2 * M_E)]
        for (s, v) in ok { guard let r = Calculator.evaluate(s) else { XCTFail("\(s) gave nothing"); continue }; XCTAssertEqual(r, v, accuracy: 1e-9, s) }
    }
    func testRejects() {
        for s in ["", "5", "-5", "safari", "1/0", "5 mod 0", "2+", "*3", "1..2+3", "171!", "(-1)!", "FUNCTION(1,'x')", "foo(2)", "1 2", "2)", "3 apples", "@#1", "0xZZ+1", String(repeating: "(", count: 200) + "1+1", "sqrt(-1)", "9^9^9", "2024-01-", "pi", "max()"] { XCTAssertNil(Calculator.evaluate(s), s) }
    }
    func testFormat() { XCTAssertEqual(Calculator.raw(1234567), "1234567"); XCTAssertEqual(Calculator.raw(0.5), "0.5"); XCTAssertEqual(Calculator.raw(-3), "-3"); XCTAssertFalse(Calculator.format(1e300).isEmpty) }
}

final class UnitTests: XCTestCase {
    func testUnits() {
        let ok: [(String, Double, String)] = [("10 km in miles", 6.2137119223733, "mi"), ("72f to c", 22.2222222222, "°C"), ("-40 c in f", -40, "°F"), ("0 celsius to kelvin", 273.15, "K"), ("10 in to cm", 25.4, "cm"), ("10 cm in in", 3.93700787402, "in"), ("5 ft 3 in to cm", 160.02, "cm"),
            ("5'3\" in cm", 160.02, "cm"), ("1 GiB to MB", 1073.741824, "MB"), ("3*4 kg as lb", 26.4554714622, "lb"), ("100 km/h in mph", 62.1371192237, "mph"), ("2 h in min", 120, "min"), ("1 acre to m2", 4046.8564224, "m²"), ("8 mbit to mb", 1, "MB"), ("2 fl oz in ml", 59.147059125, "ml"), ("5 pounds in kg", 2.26796185, "kg"), ("180 deg to rad", .pi, "rad")]
        for (s, v, u) in ok { guard let r = UnitConverter.convert(s) else { XCTFail(s); continue }; XCTAssertEqual(r.value, v, accuracy: 1e-6, s); XCTAssertEqual(r.unit.symbol, u, s) }
        for s in ["10 km in kg", "km in miles", "10 foo in bar", "in", "10 in", "to to to", "5 apples in kg"] { XCTAssertNil(UnitConverter.convert(s), s) }
    }
    func testCurrency() {
        XCTAssertEqual(UnitConverter.currencyRequest("100 usd in eur"), .init(amount: 100, from: "USD", to: "EUR")); XCTAssertEqual(UnitConverter.currencyRequest("$50 to gbp"), .init(amount: 50, from: "USD", to: "GBP"))
        XCTAssertEqual(UnitConverter.currencyRequest("€1,200.50 in $"), .init(amount: 1200.5, from: "EUR", to: "USD")); XCTAssertEqual(UnitConverter.currencyRequest("20 dollars to yen"), .init(amount: 20, from: "USD", to: "JPY"))
        XCTAssertNil(UnitConverter.currencyRequest("100 km in miles")); XCTAssertNil(UnitConverter.currencyRequest("usd"))
        let t = CurrencyRates.Table(base: "EUR", date: "2026-01-01", rates: ["USD": 1.25, "GBP": 0.8])
        XCTAssertEqual(t.convert(.init(amount: 100, from: "USD", to: "GBP"))!, 64, accuracy: 1e-9); XCTAssertEqual(t.convert(.init(amount: 10, from: "EUR", to: "USD")), 12.5); XCTAssertNil(t.convert(.init(amount: 1, from: "USD", to: "XXX")))
    }
}

final class DateCalcTests: XCTestCase {
    var cal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Europe/Berlin")!; c.locale = Locale(identifier: "en_GB"); return c }
    func d(_ s: String) -> Date { let p = s.split(separator: "-").map { Int($0)! }; return cal.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))! }
    func testDates() {
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 15))!   // a Thursday
        func x(_ s: String, _ p: DateCalculator.Preference = .nearest) -> Date? { DateCalculator.date(s, now: now, cal, prefer: p) }
        XCTAssertEqual(x("tomorrow"), d("2026-12-18")); XCTAssertEqual(x("2026-02-28"), d("2026-02-28")); XCTAssertEqual(x("25 dec"), d("2026-12-25")); XCTAssertEqual(x("jan 5", .future), d("2027-01-05")); XCTAssertEqual(x("3rd of march 2027"), d("2027-03-03"))
        XCTAssertEqual(x("friday"), d("2026-12-18")); XCTAssertEqual(x("next thursday"), d("2026-12-24")); XCTAssertEqual(x("last monday"), d("2026-12-14")); XCTAssertEqual(x("24.12.2026"), d("2026-12-24"))
        XCTAssertNil(x("31 feb")); XCTAssertNil(x("2026-13-01")); XCTAssertNil(x("hello")); XCTAssertNil(x("2026-02-29"))
    }
    func testQuestions() {
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 15))!
        func a(_ s: String) -> String? { DateCalculator.evaluate(s, now: now, calendar: cal)?.text }
        XCTAssertEqual(a("days until 25 dec"), "8 days"); XCTAssertEqual(a("days until 1 jan"), "15 days"); XCTAssertEqual(a("2026-12-25 - today"), "8 days"); XCTAssertEqual(a("days since 2026-12-01"), "16 days"); XCTAssertEqual(a("weeks until 2026-12-31"), "2 weeks 0 days")
        XCTAssertEqual(a("between 2026-01-01 and 2026-01-02"), "1 day"); XCTAssertNotNil(a("today + 3 weeks")); XCTAssertNotNil(a("in 90 min")); XCTAssertNotNil(a("time in tokyo")); XCTAssertNotNil(a("time in san francisco"))
        for s in ["safari", "notes", "2026", "in 5 foos", "time in atlantis", "a - b", "until"] { XCTAssertNil(a(s), s) }
    }
}

final class FileQueryTests: XCTestCase {
    func testParsing() {
        var q = FileQuery("pdf budget"); XCTAssertEqual(q.kind, "pdf"); XCTAssertEqual(q.terms, ["budget"])
        q = FileQuery("holiday photos"); XCTAssertEqual(q.kind, "image"); XCTAssertEqual(q.terms, ["holiday"])
        q = FileQuery("pdf"); XCTAssertNil(q.kind, "a single word is a name"); XCTAssertEqual(q.terms, ["pdf"])
        q = FileQuery("\"annual report\" ext:.xlsx in:Downloads content:profit"); XCTAssertEqual(q.terms, ["annual report"]); XCTAssertEqual(q.ext, "xlsx"); XCTAssertEqual(q.folder, "Downloads"); XCTAssertEqual(q.content, "profit")
        q = FileQuery("notes modified:week"); XCTAssertNotNil(q.since)
        q = FileQuery(".swift parser"); XCTAssertEqual(q.ext, "swift"); XCTAssertEqual(q.terms, ["parser"])
        XCTAssertTrue(FileQuery("").isEmpty); XCTAssertNil(FileQuery("").predicate(searchContents: true)); XCTAssertEqual(FileQuery("12:30").terms, ["12:30"])
    }
    func testPredicateIsSafe() {
        XCTAssertEqual(FileQuery.likeEscape("a*b?c\\"), "a\\*b\\?c\\\\")
        for s in ["it's \"odd\" %@ || 1==1", "a*b", "')) OR (", "%K %d", "🎉", "kind:nonsense x", ":", "in:", "modified:soon"] { _ = FileQuery(s).predicate(searchContents: true) }
        XCTAssertTrue(FileQuery("pdf tax").predicate(searchContents: true)!.predicateFormat.contains("com.adobe.pdf"))
    }
    func testExclusions() {
        let r = ["~/Library", "node_modules", "/opt/x"]
        XCTAssertTrue(FileQuery.excluded("/Users/a/Library/Foo", r, home: "/Users/a")); XCTAssertFalse(FileQuery.excluded("/Users/a/Library2/Foo", r, home: "/Users/a"))
        XCTAssertTrue(FileQuery.excluded("/Users/a/p/node_modules/x.js", r, home: "/Users/a")); XCTAssertFalse(FileQuery.excluded("/Users/a/my_node_modules.txt", r, home: "/Users/a")); XCTAssertTrue(FileQuery.excluded("/opt/x", r)); XCTAssertFalse(FileQuery.excluded("/opt/xy", r))
    }
    func testRanking() {
        let n = Date(), h = [FileHit(path: "/a/zzz.pdf", name: "zzz.pdf", modified: n, used: nil), FileHit(path: "/a/budget.pdf", name: "budget.pdf", modified: n.addingTimeInterval(-86400 * 200), used: nil), FileHit(path: "/a/budget 2026.pdf", name: "budget 2026.pdf", modified: n, used: n)]
        XCTAssertEqual(FileSearch.rank(h, FileQuery("budget"), UsageLearning(), limit: 9).map(\.name), ["budget 2026.pdf", "budget.pdf", "zzz.pdf"]); XCTAssertEqual(FileSearch.rank(h, FileQuery("budget"), UsageLearning(), limit: 1).count, 1)
    }
    /// Read-only look at the real Spotlight index.
    @MainActor func testLiveSpotlight() throws {
        let s = FileSearch(), e = expectation(description: "done"); e.assertForOverFulfill = false; var hits: [FileHit] = []
        s.run(FileQuery("kind:app safari"), roots: ["/Applications", "/System/Applications", "/System/Cryptexes/App"], exclusions: [], contents: false, limit: 10, learning: UsageLearning()) { hits = $0; if !$0.isEmpty { e.fulfill() } }
        let r = XCTWaiter.wait(for: [e], timeout: 5); s.cancel(); if r != .completed { throw XCTSkip("Spotlight gave no answer") }
        XCTAssertTrue(hits.contains { $0.name.contains("Safari") }, "\(hits)")
    }
}

@MainActor final class LauncherModelTests: XCTestCase {
    private var f: LauncherFeature!
    override func setUp() async throws {
        f = LauncherFeature(); try f.start(); f.clearMemory(); f.aliases = [:]; f.webSearch = false
        f.model.setApps([.init(path: "/Applications/Safari.app", name: "Safari", alternate: "Safari"), .init(path: "/Applications/Xcode.app", name: "Xcode", alternate: "Xcode"), .init(path: "/Applications/Slack.app", name: "Slack", alternate: "Slack")]); f.model.prepare()
    }
    override func tearDown() async throws { f.stop() }
    private func top(_ q: String) -> LauncherItem? { f.model.query = q; return f.model.results.first }
    func testResults() {
        XCTAssertEqual(top("saf")?.title, "Safari"); XCTAssertEqual(top("2+2")?.title, "4"); XCTAssertEqual(top("bluetooth")?.kind, .setting); XCTAssertEqual(top("10 km in m")?.copyText, "10000"); XCTAssertEqual(top("lock")?.title.hasPrefix("Lock"), true)
        XCTAssertEqual(top(":pizza")?.copyText, "🍕"); XCTAssertTrue((f.model.query = "qqqqzzzz", f.model.results.isEmpty).1)
    }
    func testWebOnlyWhenAsked() {
        f.model.query = "weather"; XCTAssertFalse(f.model.results.contains { $0.kind == .web })
        f.webSearch = true; f.model.query = "weather berlin"; XCTAssertEqual(f.model.results.last?.kind, .web)
    }
    func testLearningAndAliases() {
        XCTAssertEqual(top("s")?.title.first, "S"); let slack = f.model.results.first { $0.title == "Slack" }!
        for _ in 0..<3 { f.record(slack, query: "s") }; _ = top(""); XCTAssertEqual(top("s")?.title, "Slack")
        f.setAlias("br", for: "app:/Applications/Safari.app"); XCTAssertEqual(top("br")?.title, "Safari"); f.setAlias("", for: "app:/Applications/Safari.app"); XCTAssertTrue(f.aliases.isEmpty)
    }
    func testQuicklinks() {
        XCTAssertEqual(top("youtube cats & dogs")?.copyText, "https://www.youtube.com/results?search_query=cats%20%26%20dogs")
        XCTAssertNil(Quicklink(name: "", url: "javascript:alert(1)").resolved("")); XCTAssertEqual(Quicklink(name: "", url: "example.com/{query}").resolved("a/b")?.absoluteString, "https://example.com/a%2Fb")
    }
    func testDestructiveAsk() {
        for i in LauncherSources.system() where ["system:empty-trash", "system:restart", "system:shutdown", "system:logout"].contains(i.id) { XCTAssertNotNil(i.actions[0].confirmation, i.id) }
        XCTAssertTrue(LauncherSources.file(.init(path: "/tmp/x", name: "x", modified: nil, used: nil)).actions.first { $0.title == "Move to Trash" }!.confirmation != nil)
    }
    func testKeyboard() {
        let m = f.model; m.query = "s"; XCTAssertTrue(f.handle(.down)); XCTAssertEqual(m.selection, 1); f.handle(.up); f.handle(.up); XCTAssertEqual(m.selection, m.results.count - 1)
        f.handle(.actions); XCTAssertEqual(m.mode, .actions); XCTAssertFalse(m.currentActions.isEmpty); f.handle(.back); XCTAssertEqual(m.mode, .search); f.handle(.back); XCTAssertEqual(m.query, "")
        f.record(m.results.first ?? LauncherItem(id: "x", title: "x", icon: .symbol("x"), kind: .app, actions: []), query: "earlier"); f.handle(.up); XCTAssertEqual(m.query, "earlier")
        func k(_ c: Int, _ s: String, _ f: NSEvent.ModifierFlags, sel: Bool = false) -> LauncherKey? { .map(code: c, chars: s, mods: f, hasTextSelection: sel) }
        XCTAssertEqual(k(kVK_Return, "\r", .command), .reveal); XCTAssertEqual(k(kVK_ANSI_3, "3", .command), .pick(2)); XCTAssertEqual(k(kVK_ANSI_C, "c", .command), .copy); XCTAssertNil(k(kVK_ANSI_C, "c", .command, sel: true)); XCTAssertEqual(k(kVK_Tab, "\t", []), .ask); XCTAssertNil(k(kVK_ANSI_A, "a", [])); XCTAssertEqual(k(kVK_DownArrow, "", [.numericPad, .function]), .down)
    }
    func testSpeed() {
        let many = (0..<1500).map { AppIndex.App(path: "/x/\($0).app", name: "Application Number \($0)", alternate: "app\($0)") }; f.model.setApps(many)
        let t = Date(); for q in ["a", "ap", "app", "appl", "num 7", "xyz"] { f.model.query = q }
        XCTAssertLessThan(Date().timeIntervalSince(t) / 6, 0.15, "a key press must feel instant, even in a debug build")
        let o = Date(); f.model.query = ""; f.model.prepare(); print("launcher prepare: \(Int(Date().timeIntervalSince(o) * 1000)) ms"); XCTAssertLessThan(Date().timeIntervalSince(o), 0.1)
    }
    func testSettingsPanesExist() {
        let dir = "/System/Library/ExtensionKit/Extensions", ids = Set(((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).compactMap { Bundle(path: "\(dir)/\($0)")?.bundleIdentifier })
        XCTAssertEqual(SettingsPane.all.filter { !ids.contains($0.id) }.map(\.name), []); XCTAssertEqual(Set(SettingsPane.all.map(\.id)).count, SettingsPane.all.count)
    }
    func testSpotlightShortcut() {
        func k(_ on: Bool, _ code: Int, _ m: Int) -> [String: Any] { ["64": ["enabled": NSNumber(value: on), "value": ["parameters": [NSNumber(value: 32), NSNumber(value: code), NSNumber(value: m)]]]] }
        XCTAssertTrue(LauncherFeature.spotlightUsesCommandSpace([:])); XCTAssertTrue(LauncherFeature.spotlightUsesCommandSpace(k(true, 49, 1048576))); XCTAssertFalse(LauncherFeature.spotlightUsesCommandSpace(k(false, 49, 1048576))); XCTAssertFalse(LauncherFeature.spotlightUsesCommandSpace(k(true, 49, 524288)))
    }
    func testAppIndex() throws {
        let a = AppIndex.scan(); XCTAssertTrue(a.contains { $0.path.hasSuffix("Finder.app") }); XCTAssertGreaterThan(a.count, 20); XCTAssertFalse(a.contains { $0.name.hasSuffix(".app") })
    }
}

final class ScriptTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws { dir = FileManager.default.temporaryDirectory.appendingPathComponent("scripts-\(UUID())"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    func testHeader() {
        let s = UserScript(path: "/x/a.sh", source: "#!/usr/bin/env bash\n# @raycast.schemaVersion 1\n# @raycast.title Say Hi\n# @raycast.mode compact\n# @raycast.icon 👋\n# @raycast.argument1 { \"type\": \"text\", \"placeholder\": \"Name\" }\n# @argument2 {\"type\":\"password\",\"placeholder\":\"Key\",\"optional\":true}\n# @needsConfirmation true\necho")!
        XCTAssertEqual(s.title, "Say Hi"); XCTAssertEqual(s.mode, .compact); XCTAssertEqual(s.emoji, "👋"); XCTAssertEqual(s.interpreter, ["/usr/bin/env", "bash"]); XCTAssertEqual(s.arguments.map(\.placeholder), ["Name", "Key"]); XCTAssertTrue(s.arguments[1].secure); XCTAssertTrue(s.arguments[1].optional); XCTAssertTrue(s.needsConfirmation)
        XCTAssertNil(UserScript(path: "/x", source: "echo hi")); XCTAssertNil(UserScript(path: "/x", source: "#!/bin/sh\necho hi"), "no title, no command"); XCTAssertNil(UserScript(path: "/x", source: "#!bash\n# @title X"))
        XCTAssertEqual(UserScript(path: "/x", source: "#!/usr/bin/osascript\n-- @title Apple\n")?.title, "Apple"); XCTAssertEqual(UserScript(path: "/x", source: "#!/usr/bin/env node\n// @title JS\n")?.title, "JS")
    }
    func testRunDoesNotInterpretArguments() async throws {
        let u = dir.appendingPathComponent("my script.sh"); try "#!/bin/sh\n# @title T\n# @argument1 {\"placeholder\":\"a\"}\nprintf '%s|' \"$1\"; pwd".write(to: u, atomically: true, encoding: .utf8)
        let s = UserScript.scan(dir); XCTAssertEqual(s.count, 1)
        let nasty = "$(touch \(dir.path)/pwn); `id` \"'", r = await s[0].run([nasty])
        XCTAssertTrue(r.ok, r.stderr); XCTAssertTrue(r.stdout.hasPrefix(nasty + "|"), r.stdout); XCTAssertTrue(r.stdout.trimmed.hasSuffix(dir.lastPathComponent)); XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path + "/pwn"))
    }
    func testBookmarkFiles() {
        let c = #"{"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","name":"A","url":"https://a.com"},{"type":"folder","children":[{"type":"url","name":"","url":"https://b.com"}]}]},"sync":1}}"#
        XCTAssertEqual(BrowserBookmarks.parseChromium(Data(c.utf8)).map(\.title), ["A", "https://b.com"]); XCTAssertEqual(BrowserBookmarks.parseChromium(Data("x".utf8)), [])
        let p = try! PropertyListSerialization.data(fromPropertyList: ["Children": [["URLString": "https://s.com", "URIDictionary": ["title": "S"]]]], format: .binary, options: 0); XCTAssertEqual(BrowserBookmarks.parseSafari(p), [.init(title: "S", url: "https://s.com")])
    }
}

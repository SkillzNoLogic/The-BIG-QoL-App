import XCTest
import CoreGraphics
import QoLCore
@testable import NotchKit

@MainActor final class LogicTests: XCTestCase {
    // MARK: Media
    func testHelperLine() throws {
        let r = try XCTUnwrap(MediaInfo.parse(helperLine: #"{"title":"A","artist":"B","album":null,"duration":200,"elapsed":10,"stamp":1000,"rate":1,"playing":true,"bundle":"x","shuffle":3,"art":"aGk="}"#))
        XCTAssertEqual(r.info.title, "A"); XCTAssertEqual(r.info.album, ""); XCTAssertEqual(r.info.shuffled, true); XCTAssertEqual(r.artwork, Data("hi".utf8))
        XCTAssertEqual(r.info.position(at: Date(timeIntervalSince1970: 1030)), 40); XCTAssertEqual(r.info.position(at: Date(timeIntervalSince1970: 9999)), 200)
        XCTAssertEqual(MediaInfo.parse(helperLine: "{}")?.info.title, ""); XCTAssertNil(MediaInfo.parse(helperLine: "garbage")); XCTAssertNil(MediaInfo.parse(helperLine: "[1]"))
    }
    func testPlayerNotifications() {
        let s = MediaInfo.parse(notification: ["Player State": "Playing", "Name": "S", "Duration": 180000, "Playback Position": 12.5], bundleID: "com.spotify.client"); XCTAssertEqual(s?.duration, 180); XCTAssertEqual(s?.elapsed, 12.5); XCTAssertEqual(s?.playing, true)
        XCTAssertEqual(MediaInfo.parse(notification: ["Player State": "Stopped"], bundleID: "m")?.title, ""); XCTAssertNil(MediaInfo.parse(notification: [:], bundleID: "m"))
    }
    func testScripts() {
        XCTAssertEqual(MediaAction.seek(-3).script(for: "com.apple.Music"), "if application id \"com.apple.Music\" is running then tell application id \"com.apple.Music\" to set player position to 0")
        XCTAssertTrue(MediaAction.shuffle(true).script(for: "com.spotify.client")!.hasSuffix("set shuffling to true")); XCTAssertTrue(MediaAction.volume(2).script(for: "com.apple.Music")!.hasSuffix("to 100")); XCTAssertNil(MediaAction.next.script(for: "com.google.Chrome"))
    }
    func testAccent() { let c = AccentColor.pick([(0.1, 0.1, 0.1), (0.2, 0.2, 0.9)])!; XCTAssertEqual(c.0, 2.0 / 3, accuracy: 0.01); XCTAssertGreaterThanOrEqual(c.2, 0.88); XCTAssertNil(AccentColor.pick([])) }

    // MARK: Lyrics
    func testLRC() {
        let l = LRC.parse("[ar:X]\r\n[offset:500]\r\n[00:10.50]One\r\n[00:20.00][01:00.00] Chorus\r\n[00:15]<00:15.0>Two <00:16.2>words\n[bad]no\n[00:30.00]\nplain")
        XCTAssertEqual(l.map(\.time), [10, 14.5, 19.5, 29.5, 59.5]); XCTAssertEqual(l.map(\.text), ["One", "Two words", "Chorus", "", "Chorus"]); XCTAssertEqual(LRC.parse(""), [])
        XCTAssertEqual(LRC.seconds("01:02.5"), 62.5); XCTAssertEqual(LRC.seconds("01:02:50"), 62.5); for x in ["1", "a:b", "01:75", "-1:00", "1:2:3:4", ":"] { XCTAssertNil(LRC.seconds(x), x) }
        XCTAssertNil(LRC.index(l, at: 3)); XCTAssertEqual(LRC.index(l, at: 10), 0); XCTAssertEqual(LRC.index(l, at: 1e5), 4); XCTAssertNil(LRC.index([], at: 1))
    }
    func testLyricsChoiceAndURL() {
        let a = LRCLibTrack(duration: 201, plainLyrics: "p"), b = LRCLibTrack(duration: 205, plainLyrics: "p", syncedLyrics: "[00:01]x"), c = LRCLibTrack(duration: 300, syncedLyrics: "[00:01]y")
        XCTAssertEqual(LRCLibTrack.best([a, b, c], duration: 200)?.duration, 205); XCTAssertNil(LRCLibTrack.best([c], duration: 200))
        XCTAssertEqual(LRCLibTrack.clean("Song (Official Video) [4K]"), "Song"); XCTAssertEqual(LRCLibTrack.clean("Song (Part 2)"), "Song (Part 2)"); XCTAssertEqual(LRCLibTrack.clean("(Official Video)"), "(Official Video)")
        XCTAssertEqual(LyricsFeature.url("search", [("q", "a+b & c")])?.absoluteString, "https://lrclib.net/api/search?q=a%2Bb%20%26%20c")
    }

    // MARK: HUD and power
    func testSystemKeys() {
        let k = SystemKey(subtype: 8, data1: 1 << 16 | 0xA << 8 | 1); XCTAssertEqual(k?.key, .soundDown); XCTAssertEqual(k?.down, true); XCTAssertEqual(k?.isRepeat, true)
        XCTAssertEqual(SystemKey(subtype: 8, data1: 7 << 16 | 0xB << 8)?.down, false); XCTAssertNil(SystemKey(subtype: 8, data1: 16 << 16 | 0xA << 8), "play key is not ours"); XCTAssertNil(SystemKey(subtype: 7, data1: 0xA << 8))
    }
    func testLevelSteps() {
        XCTAssertEqual(LevelStep.next(0.5, up: true, fine: false), 0.5625); XCTAssertEqual(LevelStep.next(0.51, up: true, fine: false), 0.5625); XCTAssertEqual(LevelStep.next(0.51, up: false, fine: false), 0.5)
        XCTAssertEqual(LevelStep.next(0.5, up: true, fine: true), 0.515625); XCTAssertEqual(LevelStep.next(1, up: true, fine: false), 1); XCTAssertEqual(LevelStep.next(0, up: false, fine: false), 0)
    }
    func testHUDDoesNotBreakKeysWhenOff() throws {
        let f = NotchHUDFeature(); f.showVolume = false; try f.start(); defer { f.stop(); f.showVolume = true }
        let e = try XCTUnwrap(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: 0 << 16 | 0xA << 8, data2: -1)?.cgEvent)
        XCTAssertTrue(EventHub.shared.dispatch(e.type, e), "volume key passes through when volume is not handled")
    }
    func testPower() {
        func p(_ l: Int, _ plug: Bool) -> PowerState { PowerState(level: l, plugged: plug, charging: plug) }
        let t = [20, 10, 5]
        XCTAssertNil(PowerState.event(from: nil, to: p(5, false), thresholds: t)); XCTAssertEqual(PowerState.event(from: p(50, false), to: p(50, true), thresholds: t), .plugged); XCTAssertEqual(PowerState.event(from: p(50, true), to: p(50, false), thresholds: t), .unplugged)
        XCTAssertEqual(PowerState.event(from: p(21, false), to: p(20, false), thresholds: t), .low(20)); XCTAssertNil(PowerState.event(from: p(20, false), to: p(19, false), thresholds: t)); XCTAssertEqual(PowerState.event(from: p(25, false), to: p(4, false), thresholds: t), .low(5)); XCTAssertEqual(PowerState.event(from: p(99, true), to: p(100, true), thresholds: t), .full)
        XCTAssertEqual(PowerState.parse(["Type": "InternalBattery", "Current Capacity": 40, "Max Capacity": 80, "Power Source State": "AC Power", "Is Charging": true, "Time to Full Charge": -1]), PowerState(level: 50, plugged: true, charging: true)); XCTAssertNil(PowerState.parse(["Type": "UPS"]))
    }

    // MARK: Meetings
    func testMeetingLinks() {
        func f(_ s: String...) -> String? { MeetingLink.find(in: s)?.url.absoluteString }
        XCTAssertEqual(f("", "Join: https://acme.zoom.us/j/123456789?pwd=abc&amp;x=1."), "https://acme.zoom.us/j/123456789?pwd=abc&x=1"); XCTAssertEqual(f("<a href=\"https://meet.google.com/abc-defg-hij\">x</a>"), "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(MeetingLink.find(in: ["https://teams.microsoft.com/l/meetup-join/19%3ameeting_x/0?context=%7b%7d"])?.service, .teams); XCTAssertEqual(MeetingLink.find(in: ["https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fteams.microsoft.com%2Fl%2Fmeetup-join%2Fabc&data=1"])?.service, .teams)
        XCTAssertNil(f("https://zoom.us/pricing")); XCTAssertNil(f("https://notzoom.us.evil.com/j/1")); XCTAssertNil(f("https://meet.google.com/landing")); XCTAssertNil(MeetingLink.find(in: [nil, ""]))
        XCTAssertEqual(MeetingLink.appURL(URL(string: "https://acme.zoom.us/j/123?pwd=a%2Bb")!, .zoom).absoluteString, "zoommtg://acme.zoom.us/join?confno=123&pwd=a+b"); XCTAssertEqual(MeetingLink.appURL(URL(string: "https://acme.zoom.us/my/anna")!, .zoom).scheme, "https")
    }
    func testMeetingApps() { XCTAssertEqual(MeetingApp.match(["x", "com.google.Chrome.helper"])?.bundle, "com.google.Chrome"); XCTAssertEqual(MeetingApp.match(["com.google.Chrome", "us.zoom.xos"])?.app.name, "Zoom", "a call app beats a browser"); XCTAssertNil(MeetingApp.match(["com.google.ChromeX", "com.apple.VoiceMemos"])) }
    func testNaturalDates() {
        let c = Calendar.current, now = c.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 17))!
        var r = NaturalDate.parse("Stretch in 20 minutes", now: now); XCTAssertEqual(r.title, "Stretch"); XCTAssertEqual(r.date, now.addingTimeInterval(1200)); XCTAssertTrue(r.hasTime)
        r = NaturalDate.parse("in an hour call Bo", now: now); XCTAssertEqual(r.title, "call Bo"); XCTAssertEqual(r.date, now.addingTimeInterval(3600)); r = NaturalDate.parse("Pack in 2 days", now: now); XCTAssertFalse(r.hasTime)
        r = NaturalDate.parse("Buy milk", now: now); XCTAssertEqual(r.title, "Buy milk"); XCTAssertNil(r.date)
        r = NaturalDate.parse("Call Anna tomorrow at 3pm"); XCTAssertEqual(r.title, "Call Anna"); XCTAssertTrue(r.hasTime); XCTAssertEqual(r.date.map { c.component(.hour, from: $0) }, 15); XCTAssertTrue(r.date.map(c.isDateInTomorrow) ?? false)
        r = NaturalDate.parse("Dentist tomorrow"); XCTAssertEqual(r.title, "Dentist"); XCTAssertFalse(r.hasTime); XCTAssertEqual(NaturalDate.parse("   ").title, "")
        XCTAssertEqual(NaturalDate.parse("Live in 4K", now: now).title, "Live in 4K")
    }
    func testNextEvent() {
        let n = Date(); func e(_ id: String, _ s: Double, _ d: Double = 60, all: Bool = false) -> AgendaEvent { AgendaEvent(id: id, title: id, start: n.addingTimeInterval(s * 60), end: n.addingTimeInterval((s + d) * 60), allDay: all) }
        XCTAssertEqual(AgendaEvent.next([e("later", 90), e("running", -20), e("day", -60, 999, all: true)], now: n)?.id, "running"); XCTAssertEqual(AgendaEvent.next([e("running", -50), e("soon", 5)], now: n)?.id, "soon"); XCTAssertNil(AgendaEvent.next([e("past", -90)], now: n))
        XCTAssertEqual(n.addingTimeInterval(290).relativeShort(from: n), "in 5 min"); XCTAssertEqual(n.relativeShort(from: n), "now"); XCTAssertEqual(n.addingTimeInterval(5400).relativeShort(from: n), "in 1 h 30 m")
    }

    // MARK: Banners
    struct N: BannerNode { var role = "AXGroup", subrole = "", identifier = "", value = "", label = ""; var children: [BannerNode] = [] }
    func testBanner() {
        func t(_ i: String, _ v: String) -> N { N(role: "AXStaticText", identifier: i, value: v) }
        let b = N(subrole: "AXNotificationCenterBanner", label: "Messages, Anna, Hi there", children: [N(children: [t("title", "Anna"), t("body", "Hi there")])]), w = N(role: "AXWindow", children: [N(children: [N(children: [b])])])
        XCTAssertEqual(BannerContent.find(w).count, 1); XCTAssertEqual(BannerContent.read(b), BannerContent(app: "Messages", title: "Anna", subtitle: "", body: "Hi there"))
        XCTAssertEqual(BannerContent.read(N(children: [t("", "One"), t("", "Two")])), BannerContent(title: "One", body: "Two")); XCTAssertNil(BannerContent.read(N())); XCTAssertTrue(BannerContent.find(N()).isEmpty)
        XCTAssertEqual(BannerContent.closeAction(["AXPress", "Name:Show Details\nTarget:0x0", "Name:Close\nTarget:0x0\nSelector:(null)"])?.hasPrefix("Name:Close"), true); XCTAssertNil(BannerContent.closeAction(["AXPress", "Name:Closed caption\nx"]))
    }

    // MARK: Time
    func testPomodoro() {
        let p = PomodoroMachine.Plan(focus: 25, short: 5, long: 15, rounds: 2), t = Date(timeIntervalSince1970: 1e6); var m = PomodoroMachine()
        m.start(t, p); XCTAssertEqual(m.left(t.addingTimeInterval(60), p), 1440); m.pause(t.addingTimeInterval(60)); XCTAssertEqual(m.left(t.addingTimeInterval(999), p), 1440); m.extend(60); XCTAssertEqual(m.left(t, p), 1500)
        m.start(t, p); XCTAssertNil(m.tick(t.addingTimeInterval(1499), p)); XCTAssertEqual(m.tick(t.addingTimeInterval(1500), p), .focus); XCTAssertEqual(m.phase, .short); XCTAssertEqual(m.round, 1); XCTAssertFalse(m.running)
        m.advance(completed: true, t, p); m.start(t, p); _ = m.tick(t.addingTimeInterval(1500), p); XCTAssertEqual(m.phase, .long); m.advance(completed: true, t, p); XCTAssertEqual(m.round, 0)
        var s = PomodoroMachine(); s.advance(completed: false, t, p); XCTAssertEqual(s.round, 0, "skipping is not finishing")
        var a = PomodoroMachine(), q = p; q.autoStart = true; a.start(t, q); _ = a.tick(t.addingTimeInterval(1501), q); XCTAssertTrue(a.running); var z = PomodoroMachine(); z.start(t, q); _ = z.tick(t.addingTimeInterval(9000), q); XCTAssertFalse(z.running, "woke up long after the end")
    }
    func testDurations() {
        for (s, v) in [("5", 300.0), ("90s", 90), ("1h 20m", 4800), ("1:30", 90), ("1:00:00", 3600), ("1.5h", 5400), ("2 hours 5 minutes", 7500), ("1h20m", 4800)] { XCTAssertEqual(DurationParser.seconds(s), v, s) }
        for s in ["", "abc", "-5", "0", "5 apples", "1:xx", "999h", "::"] { XCTAssertNil(DurationParser.seconds(s), s) }
    }
    func testTimersText() throws {
        let f = TimersFeature(); XCTAssertTrue(f.add(text: "10m green tea")); XCTAssertEqual(f.timers.last?.label, "green tea"); XCTAssertEqual(f.timers.last?.length, 600); XCTAssertTrue(f.add(text: "eggs 7 min")); XCTAssertEqual(f.timers.last?.label, "eggs"); XCTAssertFalse(f.add(text: "nonsense"))
        f.stop(); XCTAssertTrue(f.timers.allSatisfy { $0.end == nil }); XCTAssertFalse(LiveActivities.shared.contains("timer")); f.timers.forEach(f.remove)
        var w = Stopwatch(); let t = Date(); w.toggle(t); w.lap(t.addingTimeInterval(2)); w.toggle(t.addingTimeInterval(5)); XCTAssertEqual(w.elapsed(t.addingTimeInterval(50)), 5, accuracy: 0.001); XCTAssertEqual(w.laps.first ?? 0, 2, accuracy: 0.001); XCTAssertEqual(Stopwatch.format(65.257), "1:05.25")
    }
    func testBreathing() { let b = BreathPattern.all[1]; XCTAssertEqual(b.at(0).step, .inhale); XCTAssertEqual(b.at(5).step, .holdIn); XCTAssertEqual(b.at(9).step, .exhale); XCTAssertEqual(b.at(13).step, .holdOut); XCTAssertEqual(b.at(16).step, .inhale); XCTAssertEqual(b.at(2).size, 0.5, accuracy: 0.01); XCTAssertEqual(BreathPattern(id: "", title: "", times: []).at(1).size, 0) }
    func testBreaks() {
        var p = BreakPlan(minutes: [.eyes: 1, .water: 2]); XCTAssertEqual(p.advance(active: 30, idle: 0), []); XCTAssertEqual(p.advance(active: 30, idle: 90), [], "away does not count"); XCTAssertEqual(p.advance(active: 30, idle: 0), [.eyes]); XCTAssertEqual(p.advance(active: 60, idle: 5), [.eyes, .water])
        _ = p.advance(active: 30, idle: 0); _ = p.advance(active: 30, idle: 400); XCTAssertEqual(p.used[.eyes], 0); XCTAssertEqual(p.used[.water], 30)
    }
    func testCountdowns() {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Europe/Amsterdam")!; func d(_ y: Int, _ m: Int, _ x: Int, _ h: Int = 12) -> Date { c.date(from: DateComponents(year: y, month: m, day: x, hour: h))! }
        let now = d(2026, 12, 17); XCTAssertEqual(Countdown(title: "", date: d(2026, 12, 25)).days(now, c), 8); XCTAssertEqual(Countdown(title: "", date: d(2026, 12, 10)).days(now, c), -7); XCTAssertEqual(Countdown(title: "", date: d(1990, 12, 17), yearly: true).days(now, c), 0); XCTAssertEqual(Countdown(title: "", date: d(1990, 12, 16), yearly: true).days(now, c), 364)
        XCTAssertEqual(Countdown(title: "", date: d(2027, 4, 1)).days(d(2027, 3, 1, 23), c), 31, "crosses daylight saving"); XCTAssertEqual(Countdown(title: "", date: d(2024, 2, 29), yearly: true).target(d(2027, 2, 1), c), c.startOfDay(for: d(2027, 3, 1)))
    }
    func testWorldClock() {
        let d = Date(timeIntervalSince1970: 1_797_518_000), utc = TimeZone(identifier: "UTC")!  // 2026-12-17 14:33 UTC
        XCTAssertEqual(WorldCity.offset(utc, from: utc, at: d), "Same time"); XCTAssertEqual(WorldCity.offset(TimeZone(identifier: "Asia/Kolkata")!, from: utc, at: d), "+5:30 h"); XCTAssertTrue(WorldCity.offset(TimeZone(identifier: "Pacific/Auckland")!, from: utc, at: d).hasSuffix("tomorrow"))
        XCTAssertTrue(WorldCity.search("sao", WorldCity.all()).contains { $0.zone == "America/Sao_Paulo" }); XCTAssertEqual(PeriodProgress.of(.day, Calendar.current.startOfDay(for: .now)), 0)
    }

    // MARK: Web data
    func testForecast() throws {
        let f = try Forecast.decode(Data(#"{"timezone":"Asia/Tokyo","current":{"temperature_2m":9.2,"is_day":0,"weather_code":61},"hourly":{"time":["2026-12-17T00:00","bad"],"temperature_2m":[1,null],"weather_code":[0,null]},"daily":{"time":["2026-12-17"],"weather_code":[3],"temperature_2m_max":[10],"temperature_2m_min":[4]}}"#.utf8))
        XCTAssertFalse(f.isDay); XCTAssertEqual(f.hours.count, 1); XCTAssertEqual(f.hours[0].time.timeIntervalSince1970, 1_797_433_200); XCTAssertEqual(f.days[0].high, 10); XCTAssertNil(f.days[0].rain); XCTAssertThrowsError(try Forecast.decode(Data("{}".utf8))); XCTAssertEqual(Forecast.describe(0, day: false).icon, "moon.stars.fill")
    }
    func testQuotes() throws {
        let q = try Quote.yahoo(Data(#"{"chart":{"result":[{"meta":{"currency":"GBp","symbol":"VOD.L","regularMarketPrice":110,"previousClose":100,"regularMarketTime":1},"indicators":{"quote":[{"close":[100,null,110]}]}}],"error":null}}"#.utf8))
        XCTAssertEqual(q.currency, "GBP"); XCTAssertEqual(q.price, 1.1, accuracy: 1e-9); XCTAssertEqual(q.change, 10, accuracy: 1e-9); XCTAssertEqual(q.points.count, 2); XCTAssertThrowsError(try Quote.yahoo(Data(#"{"chart":{"result":null,"error":{"description":"No data found"}}}"#.utf8))) { XCTAssertEqual($0.localizedDescription, "No data found") }
        let c = try Quote.coinGecko(Data(#"[{"id":"bitcoin","symbol":"btc","current_price":110,"price_change_percentage_24h":10,"sparkline_in_7d":{"price":[1,2,3]}},{"id":"dead","symbol":"d","current_price":null}]"#.utf8), currency: "usd"); XCTAssertEqual(c["bitcoin"]?.previous ?? 0, 100, accuracy: 1e-9); XCTAssertNil(c["dead"])
        XCTAssertEqual(StocksFeature.yahooURL("^GSPC")?.path(percentEncoded: true), "/v8/finance/chart/%5EGSPC"); XCTAssertEqual(StocksFeature.yahooURL("../x?y")?.host, "query1.finance.yahoo.com"); XCTAssertNil(StocksFeature.yahooURL("../x?y")?.query?.contains("y&") == true ? 1 : nil)
    }

    // MARK: Tools
    func testScrollClock() { let t = Date(); var c = ScrollClock(speed: 10); c.play(t); XCTAssertEqual(c.offset(t.addingTimeInterval(2)), 20, accuracy: 1e-6); c.set(speed: 20, t.addingTimeInterval(2)); XCTAssertEqual(c.offset(t.addingTimeInterval(3)), 40, accuracy: 1e-6); c.pause(t.addingTimeInterval(3)); c.jump(-1e9, t); XCTAssertEqual(c.offset(t.addingTimeInterval(9)), 0) }
    func testPet() {
        var p = PetState(food: 0.8, joy: 0.8, last: Date(timeIntervalSince1970: 0)); p.age(to: Date(timeIntervalSince1970: 1e7)); XCTAssertEqual(p.food, 0.08, accuracy: 1e-6, "a long absence counts at most 12 h"); XCTAssertEqual(p.mood(.init()), .hungry); XCTAssertEqual(p.mood(.init(idle: 999)), .sleeping); XCTAssertEqual(p.mood(.init(music: true)), .dancing); for _ in 0..<9 { p.feed() }; XCTAssertEqual(p.food, 1)
        for m in [PetState.Mood.sleeping, .dancing, .typing, .hot, .hungry, .sad, .happy, .idle] { for f in 0..<18 { let r = PetSprite.rows(m, frame: f); XCTAssertEqual(r.count, 12); XCTAssertTrue(r.allSatisfy { $0.count == 14 }) } }
    }
    func testLaunchLinks() { XCTAssertEqual(LaunchItem.link("www.example.com/a")?.title, "example.com"); XCTAssertNotNil(LaunchItem.link("things://show")); for s in ["", "hello", "javascript://x.com/%0aalert(1)", "file:///etc", "a b.com"] { XCTAssertNil(LaunchItem.link(s), s) } }
    func testToggles() { XCTAssertTrue(QuickTogglesFeature.truth("", fallback: true)); XCTAssertFalse(QuickTogglesFeature.truth("0\n", fallback: true)); XCTAssertEqual(QuickTogglesFeature.revertArguments(["B": "unset", "A": "1"]), [["write", "com.apple.finder", "A", "-bool", "true"], ["delete", "com.apple.finder", "B"]]) }
    func testNotesPersist() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID())"); defer { try? FileManager.default.removeItem(at: d) }
        let f = QuickNoteFeature(folder: d); f.current = 1; f.notes[1] = "héllo"; f.stop(); XCTAssertEqual(QuickNoteFeature(folder: d).notes, ["", "héllo", ""]); f.clear(); XCTAssertEqual(f.notes[1], ""); f.undo(); XCTAssertEqual(f.notes[1], "héllo"); f.current = 0; f.save()
    }
}

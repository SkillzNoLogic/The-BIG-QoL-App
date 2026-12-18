import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

/// The options added to every feature: keys, defaults and the logic behind them.
@MainActor final class CustomisationTests: XCTestCase {
    override func tearDown() {
        for f in NotchKit.features() { Settings.reset(prefix: f.id + ".") }
        super.tearDown()
    }

    // MARK: Every feature

    /// "Reset to defaults" removes keys by prefix, so every setting must carry its feature's id.
    func testEverySettingKeyHasTheFeaturePrefix() {
        for f in NotchKit.features() {
            var keys: [String] = []
            for c in Mirror(reflecting: f).children where String(describing: type(of: c.value)).hasPrefix("Setting<") {
                if let k = Mirror(reflecting: c.value).children.first(where: { $0.label == "key" })?.value as? String { keys.append(k) }
            }
            XCTAssertFalse(keys.isEmpty, "\(f.id) has settings")
            for k in keys { XCTAssertTrue(k.hasPrefix(f.id + "."), "\(k) of \(f.id)") }
            XCTAssertEqual(Set(keys).count, keys.count, "\(f.id) uses a key twice")
        }
    }
    func testEveryFeatureHasASettingsPage() {
        for f in NotchKit.features() { XCTAssertNotNil(f.settingsView, f.id) }
    }
    func testResetPutsNewOptionsBack() {
        let n = NotchFeature(); n.speed = 2; n.clickOpens = false; n.background = .glass
        XCTAssertTrue(n.hasCustomSettings)
        n.resetSettings()
        XCTAssertEqual(n.speed, 1); XCTAssertTrue(n.clickOpens); XCTAssertEqual(n.background, .solid); XCTAssertFalse(n.hasCustomSettings)
        let w = WeatherFeature(); w.inject(Forecast(), WeatherPlace(name: "A", region: "", latitude: 1, longitude: 2)); w.setWind(.kn)
        w.resetSettings(); XCTAssertNil(w.forecast, "a forecast in the old units is dropped"); XCTAssertEqual(w.wind, .automatic)
        let t = TeleprompterFeature(); t.setSpeed(90); t.resetSettings(); XCTAssertEqual(t.clock.speed, 35)
    }

    // MARK: Shared choices

    func testClockFormats() {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!
        let d = c.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 15, minute: 5))!, utc = TimeZone(identifier: "UTC")!
        for id in ["en_US", "en_GB", "de_DE"] {
            let l = Locale(identifier: id)
            let h24 = ClockFormat.twentyFour.time(d, zone: utc, base: l), h12 = ClockFormat.twelve.time(d, zone: utc, base: l)
            XCTAssertTrue(h24.contains("15"), "\(id): \(h24)"); XCTAssertFalse(h12.contains("15"), "\(id): \(h12)"); XCTAssertTrue(h12.contains("3"), "\(id): \(h12)")
        }
        var s = Date.FormatStyle.dateTime.hour().minute(); s.timeZone = utc
        XCTAssertEqual(ClockFormat.system.time(d, zone: utc), d.formatted(s), "system keeps today's format")
        XCTAssertEqual(ClockFormat.system.locale(Locale(identifier: "fr_FR")), Locale(identifier: "fr_FR"))
    }
    func testAccent() {
        XCTAssertEqual(Accent.automatic.color(.purple), .purple)
        XCTAssertEqual(Accent.orange.color(.purple), Ink.orange)
        XCTAssertEqual(5.clamped(1...3), 3); XCTAssertEqual(0.2.clamped(0.5...1), 0.5)
    }

    // MARK: Notch

    func testShellDefaultsMatchTheOriginal() {
        let n = NotchFeature()
        XCTAssertEqual(n.machineConfig, NotchMachine.Config()); XCTAssertEqual(n.defaultTab, ""); XCTAssertEqual(n.shadow, 0.45)
        XCTAssertEqual(Motion.response(opening: true, speed: n.speed), 0.40, accuracy: 1e-9)
    }
    func testOpenTriggers() {
        var m = NotchMachine()
        XCTAssertEqual(m.handle(.click, .init(openOnClick: false)), []); XCTAssertEqual(m.phase, .closed)
        XCTAssertEqual(m.handle(.swipeDown, .init(openOnSwipe: false)), []); XCTAssertEqual(m.phase, .closed)
        _ = m.handle(.swipeDown, .init(openOnClick: false)); XCTAssertEqual(m.phase, .expanded, "turning off clicks keeps swipes")
        var k = NotchMachine(); _ = k.handle(.toggle, .init(openOnClick: false, openOnSwipe: false)); XCTAssertEqual(k.phase, .expanded, "the shortcut always works")
    }
    func testAnimationSpeed() {
        XCTAssertEqual(Motion.response(opening: true, speed: 2), 0.20, accuracy: 1e-9)
        XCTAssertEqual(Motion.response(opening: false, speed: 0.5), 0.68, accuracy: 1e-9)
        XCTAssertEqual(Motion.response(opening: true, speed: 0), 1.6, accuracy: 1e-9, "never divides by zero")
    }
    func testDefaultTab() {
        XCTAssertNil(NotchDisplay.openingTab("", pages: ["a"]), "keeps the last tab")
        XCTAssertEqual(NotchDisplay.openingTab("home", pages: ["a"]), "home")
        XCTAssertEqual(NotchDisplay.openingTab("a", pages: ["a"]), "a")
        XCTAssertEqual(NotchDisplay.openingTab("gone", pages: ["a"]), "home", "a tab of a feature that is off")
        let f = NotchFeature(); f.defaultTab = "p"
        let d = NotchDisplay(feature: f, layout: NotchLayout(screen: Fake.external))
        d.widgetSource = { [NotchWidget(id: "p", title: "P", icon: "star", size: .page) { EmptyView() }] }
        XCTAssertEqual(d.openingTab, "p")
    }
    func testDefaultTabAppliesWhenOpened() throws {
        let f = NotchFeature(); f.screenProvider = { [Fake.external] }; f.defaultTab = "home"
        try f.start(); defer { f.stop() }
        let c = try XCTUnwrap(f.controllers[2]); c.display.tab = "elsewhere"
        c.send(.open); XCTAssertEqual(c.display.tab, "home"); c.send(.close)
        f.open(tab: "x"); XCTAssertEqual(c.display.tab, "x", "an explicit tab wins")
    }
    func testBackground() {
        XCTAssertEqual(NotchBackground.glass.resolved(phase: .closed, hardwareNotch: true), .solid, "blends in with the camera housing")
        XCTAssertEqual(NotchBackground.glass.resolved(phase: .expanded, hardwareNotch: true), .glass)
        XCTAssertEqual(NotchBackground.tinted.resolved(phase: .closed, hardwareNotch: false), .tinted)
    }

    // MARK: Media and system

    func testNowPlayingOptions() {
        let f = NowPlayingFeature(); XCTAssertEqual(f.accent, f.coverColor); f.accentChoice = .pink; XCTAssertEqual(f.accent, Ink.pink)
        XCTAssertEqual(ArtShape.circle.radius, 0.5); XCTAssertEqual(ArtShape.rounded.radius, 0.2, "the original corners")
        XCTAssertEqual(f.pauseLinger, 8)
    }
    func testHUD() {
        XCTAssertFalse(NotchHUDFeature.fine(held: false, always: false)); XCTAssertTrue(NotchHUDFeature.fine(held: false, always: true)); XCTAssertTrue(NotchHUDFeature.fine(held: true, always: false))
        let full = NotchHUDFeature.activity(icon: "x", value: 0.5, title: "V", tint: .white), num = NotchHUDFeature.activity(icon: "x", value: 0.5, title: "V", tint: .white, style: .number)
        XCTAssertEqual(full.leadingWidth, 72); XCTAssertLessThan(num.trailingWidth, full.trailingWidth)
    }
    func testFringeKinds() {
        XCTAssertTrue(FringeFeature.pulses(.music, music: true, charging: false, notifications: false, timers: false, calls: false, calendar: false))
        XCTAssertFalse(FringeFeature.pulses(.timer, music: true, charging: true, notifications: true, timers: false, calls: true, calendar: true))
        XCTAssertTrue(FringeFeature.pulses(.meeting, music: false, charging: false, notifications: false, timers: false, calls: true, calendar: false))
        XCTAssertFalse(FringeFeature.pulses(.hud, music: true, charging: true, notifications: true, timers: true, calls: true, calendar: true))
    }
    func testBatteryEvents() {
        XCTAssertFalse(BatteryLiveFeature.shows(.plugged, plug: false, unplug: true, full: true, low: true))
        XCTAssertTrue(BatteryLiveFeature.shows(.low(20), plug: false, unplug: false, full: false, low: true))
        let p = PowerState(level: 50, plugged: false, charging: false, minutesLeft: 90)
        XCTAssertEqual(BatteryLiveFeature.activity(p, .unplugged).subtitle, "1h 30m left"); XCTAssertEqual(BatteryLiveFeature.activity(p, .unplugged, showTime: false).subtitle, "")
    }
    func testDeviceDisconnects() {
        let a = BluetoothAudioDevice(address: "A", name: "Buds"), b = BluetoothAudioDevice(address: "B", name: "Cans")
        XCTAssertEqual(DeviceBatteryParser.disconnected(before: nil, now: []), [], "the first look is a baseline")
        XCTAssertEqual(DeviceBatteryParser.disconnected(before: [a, b], now: [b]), [a])
        XCTAssertEqual(DeviceConnectFeature.activity(a, nil, gone: true).title, "Buds disconnected")
    }

    // MARK: Shelf

    func testShelfOrder() {
        func item(_ n: String) -> ShelfItem { ShelfItem(bookmark: Data(), name: n) }
        let i = [item("b.txt"), item("a.png"), item("c.txt")]
        XCTAssertEqual(ShelfSort.oldest.apply(i).map(\.name), ["b.txt", "a.png", "c.txt"])
        XCTAssertEqual(ShelfSort.newest.apply(i).map(\.name), ["c.txt", "a.png", "b.txt"])
        XCTAssertEqual(ShelfSort.name.apply(i).map(\.name), ["a.png", "b.txt", "c.txt"])
        XCTAssertEqual(ShelfSort.kind.apply(i).map(\.name), ["a.png", "b.txt", "c.txt"], "same kind keeps arrival order")
    }
    func testShakeSensitivity() {
        XCTAssertEqual(ShakeSensitivity.normal.detector().turns, ShakeDetector().turns)
        // The same steady shake: a lighter setting notices it sooner.
        func firstHit(_ k: ShakeSensitivity) -> Double? {
            var d = k.detector()
            for i in 0..<240 {
                let t = Double(i) / 120, phase = (t / 0.2).truncatingRemainder(dividingBy: 1)
                if d.move(x: CGFloat(phase < 0.5 ? phase * 2 : 2 - phase * 2) * 60, at: t) { return t }
            }
            return nil
        }
        let light = try? XCTUnwrap(firstHit(.light)), normal = try? XCTUnwrap(firstHit(.normal)), firm = try? XCTUnwrap(firstHit(.firm))
        XCTAssertLessThan(light ?? 9, normal ?? 0); XCTAssertLessThan(normal ?? 9, firm ?? 0)
    }

    // MARK: Agenda

    func testCalendarWidget() {
        let now = Date()
        func ev(_ t: String, _ m: Double, allDay: Bool = false) -> AgendaEvent { AgendaEvent(id: t, title: t, start: now.addingTimeInterval(m * 60), end: now.addingTimeInterval(m * 60 + 1800), allDay: allDay) }
        var day = ev("day", -60, allDay: true); day.end = now.addingTimeInterval(86400)
        let e = [ev("b", 30), ev("a", 10), day, ev("c", 90)]
        XCTAssertEqual(CalendarFeature.upcoming(e, now: now, allDay: false).map(\.id), ["a", "b"])
        XCTAssertEqual(CalendarFeature.upcoming(e, now: now, allDay: true).map(\.id), ["day", "a"])
        XCTAssertEqual(CalendarFeature.stripDays(past: 3), -3..<11, "the original strip")
        XCTAssertEqual(CalendarFeature.stripDays(past: 0).count, 14); XCTAssertEqual(CalendarFeature.stripDays(past: 99).lowerBound, -7)
        let n = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(n.addingTimeInterval(7 * 3600).relativeShort(from: n, clock: .twentyFour), ClockFormat.twentyFour.time(n.addingTimeInterval(7 * 3600), weekday: !Calendar.current.isDate(n.addingTimeInterval(7 * 3600), inSameDayAs: n)))
    }
    func testReminderOrder() {
        let now = Date()
        let r = [AgendaReminder(id: "1", title: "Zeta", due: now.addingTimeInterval(60), priority: 9), AgendaReminder(id: "2", title: "alpha", priority: 1), AgendaReminder(id: "3", title: "Mid", due: now.addingTimeInterval(30))]
        XCTAssertEqual(AgendaReminder.sorted(r, by: .due).map(\.id), ["3", "1", "2"])
        XCTAssertEqual(AgendaReminder.sorted(r, by: .priority).map(\.id), ["2", "1", "3"])
        XCTAssertEqual(AgendaReminder.sorted(r, by: .title).map(\.id), ["2", "3", "1"])
        let f = RemindersFeature(); f.inject(r); XCTAssertEqual(f.shown.map(\.id), ["1", "2", "3"], "due order is what EventKit's list already has")
        f.sort = .title; XCTAssertEqual(f.shown.map(\.id), ["2", "3", "1"])
    }
    func testMeetingOptions() {
        XCTAssertTrue(MeetingControlsFeature.shouldUnmute(after: true, muted: true, mutedHere: true)); XCTAssertFalse(MeetingControlsFeature.shouldUnmute(after: false, muted: true, mutedHere: true)); XCTAssertFalse(MeetingControlsFeature.shouldUnmute(after: true, muted: false, mutedHere: false))
        // Regression: a microphone the user muted elsewhere must not be switched on when the call ends.
        XCTAssertFalse(MeetingControlsFeature.shouldUnmute(after: true, muted: true, mutedHere: false))
        XCTAssertFalse(MeetingControlsFeature().mutedHere, "nothing is muted here to begin with")
        XCTAssertEqual(MeetingControlsFeature().cameraPoll, 5)
    }
    func testIgnoredNotifications() {
        let c = BannerContent(app: "Mail", title: "Hi")
        XCTAssertTrue(NotchNotificationsFeature.allowed(c, ignoring: []))
        XCTAssertFalse(NotchNotificationsFeature.allowed(c, ignoring: [" mail "]))
        XCTAssertTrue(NotchNotificationsFeature.allowed(BannerContent(title: "No app"), ignoring: ["Mail"]))
        // Regression: closing the macOS banner must skip ignored apps, or their notifications would vanish unseen.
        XCTAssertFalse(NotchNotificationsFeature.shouldClose(c, dismiss: true, ignoring: ["mail"]))
        XCTAssertTrue(NotchNotificationsFeature.shouldClose(c, dismiss: true, ignoring: ["Notes"]))
        XCTAssertFalse(NotchNotificationsFeature.shouldClose(c, dismiss: false, ignoring: []))
        let f = NotchNotificationsFeature(); f.ignored = ["Mail"]; f.show(c); XCTAssertTrue(f.recent.isEmpty)
        f.limit = 10; for i in 0..<15 { f.show(BannerContent(app: "Finder", title: "\(i)")) }; XCTAssertEqual(f.recent.count, 10)
        f.stop(); Fake.clear()
    }

    // MARK: Time

    func testPomodoroOptions() {
        XCTAssertEqual(PomodoroFeature.progressText(3, goal: 0), "3"); XCTAssertEqual(PomodoroFeature.progressText(3, goal: 8), "3 of 8")
        let f = PomodoroFeature(); XCTAssertEqual(f.tint(.focus), Ink.orange); f.breakColor = .pink; XCTAssertEqual(f.tint(.short), Ink.pink)
    }
    func testTimerPresets() {
        XCTAssertEqual(TimersFeature.parsePresets("1, 5 10;90"), [1, 5, 10, 90]); XCTAssertEqual(TimersFeature.parsePresets("5,5"), [5])
        XCTAssertNil(TimersFeature.parsePresets("")); XCTAssertNil(TimersFeature.parsePresets("5, x")); XCTAssertNil(TimersFeature.parsePresets("0")); XCTAssertNil(TimersFeature.parsePresets("601"))
        XCTAssertEqual(TimersFeature.parsePresets("1 2 3 4 5 6 7 8 9")?.count, 8)
        XCTAssertEqual([1, 5, 60, 90, 120].map(TimersFeature.presetLabel), ["1 m", "5 m", "1 h", "1 h 30", "2 h"])
        XCTAssertEqual(TimersFeature.stopwatchText(65.25, hundredths: true), "1:05.25"); XCTAssertEqual(TimersFeature.stopwatchText(65.25, hundredths: false), "1:05")
        XCTAssertEqual(TimersFeature().presets, [1, 5, 10, 15, 30, 60])
    }
    func testOwnBreathingPattern() {
        let p = BreathPattern.custom([4, 7, 8, 0]); XCTAssertEqual(p.cycle, 19); XCTAssertEqual(p.title, "Own 4-7-8"); XCTAssertEqual(p.at(5).step, .holdIn)
        XCTAssertEqual(BreathPattern.custom([99, -3]).times, [20, 0, 0, 0])
        let f = MeditationFeature(); f.custom = [0, 0, 0, 0]; f.patternID = "custom"; XCTAssertEqual(f.pattern.id, "coherent", "an empty pattern falls back")
        f.custom = [3, 0, 3, 0]; XCTAssertEqual(f.pattern.id, "custom")
    }
    func testBreakAfterIdle() {
        var p = BreakPlan(); _ = p.advance(active: 600, idle: 0); XCTAssertEqual(p.used[.eyes], 600)
        _ = p.advance(active: 30, idle: 130, breakAfter: 120); XCTAssertEqual(p.used[.eyes], 0, "a shorter break counts")
        var q = BreakPlan(); _ = q.advance(active: 600, idle: 0); _ = q.advance(active: 30, idle: 130); XCTAssertEqual(q.used[.eyes], 600, "two minutes away is not a break by default")
    }
    func testCountdownUnits() {
        XCTAssertEqual(Countdown.figure(0, unit: .weeks).number, "Today")
        XCTAssertEqual(Countdown.figure(43, unit: .days).number, "43"); XCTAssertEqual(Countdown.figure(43, unit: .days).label, "days to go")
        XCTAssertEqual(Countdown.figure(43, unit: .weeks).number, "6 w 1 d"); XCTAssertEqual(Countdown.figure(14, unit: .weeks).number, "2 w")
        XCTAssertEqual(Countdown.figure(5, unit: .weeks).number, "5", "short ones stay in days")
        XCTAssertEqual(Countdown.figure(-120, unit: .months).number, "4"); XCTAssertEqual(Countdown.figure(-120, unit: .months).label, "months ago")
        let now = Date()
        let items = [Countdown(title: "past", date: now.addingTimeInterval(-86400 * 3)), Countdown(title: "soon", date: now.addingTimeInterval(86400 * 2))]
        XCTAssertEqual(CountdownsFeature.order(items, now: now, hidePast: false).map(\.title), ["soon", "past"])
        XCTAssertEqual(CountdownsFeature.order(items, now: now, hidePast: true).map(\.title), ["soon"])
    }
    func testWorldClockList() {
        let c = [WorldCity(zone: "Europe/London", name: "London"), WorldCity(zone: "Asia/Tokyo", name: "Tokyo")]
        XCTAssertEqual(WorldClockFeature.shown(c, count: 4, local: false).map(\.name), ["London", "Tokyo"])
        XCTAssertEqual(WorldClockFeature.shown(c, count: 2, local: true, here: TimeZone(identifier: "Europe/Paris")!).map(\.zone), ["Europe/Paris", "Europe/London"])
    }
    func testProgressPeriods() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = .current; cal.firstWeekday = 2
        let d = cal.date(from: DateComponents(year: 2028, month: 2, day: 10, hour: 9, minute: 30))!
        XCTAssertEqual(ProgressPeriod.year.cells(d, cal).total, 366); XCTAssertEqual(ProgressPeriod.year.cells(d, cal).current, 41)
        XCTAssertEqual(ProgressPeriod.month.cells(d, cal).total, 29); XCTAssertEqual(ProgressPeriod.day.cells(d, cal).current, 10)
        XCTAssertEqual(ProgressPeriod.week.cells(d, cal).total, 7); XCTAssertEqual(ProgressPeriod.week.cells(d, cal).current, 4, "Thursday with weeks from Monday")
        XCTAssertEqual(ProgressPeriod.day.left(d, cal), "14 hours left"); XCTAssertEqual(ProgressPeriod.month.left(d, cal), "19 days left")
    }

    // MARK: Info

    func testWeatherUnits() throws {
        let p = WeatherPlace(name: "X", region: "", latitude: 1, longitude: 2)
        func q(_ f: Bool, _ w: WindUnit) throws -> String { try XCTUnwrap(WeatherFeature.url(p, fahrenheit: f, wind: w)?.query) }
        XCTAssertFalse(try q(false, .automatic).contains("wind_speed_unit")); XCTAssertTrue(try q(true, .automatic).contains("wind_speed_unit=mph"), "as before")
        XCTAssertTrue(try q(false, .kn).contains("wind_speed_unit=kn")); XCTAssertFalse(try q(true, .kmh).contains("wind_speed_unit"))
        XCTAssertTrue(try q(true, .ms).contains("temperature_unit=fahrenheit"))
    }
    func testMarketColours() {
        XCTAssertEqual(ChangeColors.greenUp.color(1), Ink.green); XCTAssertEqual(ChangeColors.greenUp.color(-1), Ink.red)
        XCTAssertEqual(ChangeColors.redUp.color(1), Ink.red); XCTAssertEqual(ChangeColors.redUp.color(0), Ink.red, "unchanged counts as up")
    }

    // MARK: Tools

    func testPetReactions() {
        let s = PetState.Signals(idle: 0, keysPerMinute: 200, cpu: 0.95, music: true), p = PetState()
        XCTAssertEqual(p.mood(s), .dancing)
        XCTAssertEqual(p.mood(s.only(music: false, typing: true, cpu: true)), .hot)
        XCTAssertEqual(p.mood(s.only(music: false, typing: true, cpu: false)), .typing)
        XCTAssertEqual(p.mood(PetState.Signals(idle: 100), sleepAfter: 60), .sleeping)
        var a = PetState(), b = PetState(); let later = a.last.addingTimeInterval(3600 * 4)
        a.age(to: later); b.age(to: later, rate: 0.5); XCTAssertLessThan(a.food, b.food)
    }
    func testLaunchAndToggles() {
        XCTAssertEqual(QuickLaunchFeature.capacity(columns: 6, titles: false), 12, "the original twelve")
        XCTAssertEqual(QuickLaunchFeature.capacity(columns: 8, titles: true), 8)
        let t = QuickTogglesFeature(); XCTAssertEqual(t.orderedButtons, [.dark, .desktop, .hiddenFiles], "Do Not Disturb needs a shortcut")
        t.shown = [.hiddenFiles, .dark]; XCTAssertEqual(t.orderedButtons, [.hiddenFiles, .dark]); t.moveUp(.dark); XCTAssertEqual(t.shown, [.dark, .hiddenFiles])
    }
    func testTerminalPrompt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zdot-\(UUID())"); defer { try? FileManager.default.removeItem(at: dir) }
        try NotchTerminalFeature.startupFiles(in: dir, loadRC: false, prompt: .full)
        let rc = try String(contentsOf: dir.appendingPathComponent(".zshrc"), encoding: .utf8)
        XCTAssertTrue(rc.contains("%F{cyan}%~%f")); XCTAssertEqual(PromptPath.folder.escape, "%1~")
        let cells = "ab".map { TerminalBuffer.Cell(char: $0, style: .init()) }
        XCTAssertEqual(NotchTerminalFeature.attributed(cells, base: .red).runs.first?.foregroundColor, .red)
    }
    func testCameraRing() {
        XCTAssertEqual(CameraMirrorFeature.ring(0), Color(red: 1, green: 1, blue: 1))
        XCTAssertEqual(CameraMirrorFeature.ring(5), CameraMirrorFeature.ring(1), "warmth is capped")
    }
}

@MainActor final class ResetKeepsContentTests: XCTestCase {
    /// Content and internal state survive "Reset to defaults"; options do not.
    func testResetKeepsContentAndState() {
        var checked = 0
        for f in NotchKit.features() {
            var keys: [String] = []
            for c in Mirror(reflecting: f).children where String(describing: type(of: c.value)).hasPrefix("Setting<") {
                if let k = Mirror(reflecting: c.value).children.first(where: { $0.label == "key" })?.value as? String { keys.append(k) }
            }
            for k in f.keysKeptOnReset { XCTAssertTrue(keys.contains(k), "\(k) is a setting of \(f.id)") }
            guard let option = keys.first(where: { !f.keysKeptOnReset.contains($0) }) else { continue }
            for k in f.keysKeptOnReset { Settings.defaults.set(Data("x".utf8), forKey: k) }
            Settings.defaults.set(Data("x".utf8), forKey: option)
            f.resetSettings()
            for k in f.keysKeptOnReset { XCTAssertNotNil(Settings.defaults.object(forKey: k), "\(k) survives"); checked += 1 }
            XCTAssertNil(Settings.defaults.object(forKey: option), "\(option) is reset")
            XCTAssertFalse(f.hasCustomSettings, "\(f.id): kept content does not count as customised")
            for k in f.keysKeptOnReset { Settings.defaults.removeObject(forKey: k) }
        }
        XCTAssertGreaterThanOrEqual(checked, 25)
        let n = QuickNoteFeature(folder: FileManager.default.temporaryDirectory.appendingPathComponent("n-\(UUID())")); n.current = 2; n.size = 20; n.resetSettings()
        XCTAssertEqual(n.current, 2); XCTAssertEqual(n.size, 13)
        Settings.reset(prefix: "quick-note.")
    }
}

import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

/// Draws every widget inside the real shell. Weather, stocks and lyrics use real requests.
@MainActor final class RenderWidgetTests: XCTestCase {
    func testLiveServices() async throws {
        guard ProcessInfo.processInfo.environment["NOTCH_NET"] != nil else { throw XCTSkip("set NOTCH_NET") }
        let places = try await WeatherFeature.search("Amsterdam"); let p = try XCTUnwrap(places.first)
        for f in [false, true] { let w = try Forecast.decode(await HTTP.data(XCTUnwrap(WeatherFeature.url(p, fahrenheit: f)))); XCTAssertEqual(w.days.count, 6); XCTAssertEqual(w.upcoming(8, .now).count, 8) }
        for s in ["^GSPC", "AAPL", "VOD.L", "EURUSD=X"] { let q = try Quote.yahoo(await HTTP.data(XCTUnwrap(StocksFeature.yahooURL(s)))); XCTAssertGreaterThan(q.price, 0, s) }
        let c = try Quote.coinGecko(await HTTP.data(XCTUnwrap(StocksFeature.coinURL(["bitcoin", "ethereum"], "eur"))), currency: "eur"); XCTAssertEqual(c.count, 2)
        let hits = try await StocksFeature.search("apple"); XCTAssertTrue(hits.contains { $0.code == "AAPL" })
        var m = MediaInfo(); m.title = "Yellow"; m.artist = "Coldplay"; m.duration = 267
        let found = try await LyricsFeature.fetch(m); XCTAssertGreaterThan(LRC.parse(found?.syncedLyrics ?? "").count, 10)
    }

    func testEveryWidget() async throws {
        guard Render.folder != nil else { throw XCTSkip("set NOTCH_RENDER") }
        Fake.clear()
        let all = NotchKit.features(); func get<T>(_ t: T.Type) -> T { all.compactMap { $0 as? T }.first! }
        let now = Date()
        func ev(_ t: String, _ m: Double, _ len: Double, _ c: Color, join: Bool = false, loc: String = "") -> AgendaEvent { AgendaEvent(id: t, title: t, start: now.addingTimeInterval(m * 60), end: now.addingTimeInterval((m + len) * 60), color: c, location: loc, join: join ? URL(string: "https://meet.google.com/abc-defg-hij") : nil, service: join ? .meet : nil) }
        get(CalendarFeature.self).inject([ev("Design review", 8, 45, Ink.blue, join: true), ev("Lunch with Sam", 20, 60, Ink.orange, loc: "Canteen"), ev("Dentist", 1500, 30, Ink.green)])
        get(RemindersFeature.self).inject([AgendaReminder(id: "1", title: "Send the invoice", due: now.addingTimeInterval(-90000), color: Ink.red), AgendaReminder(id: "2", title: "Water the plants", due: now.addingTimeInterval(3600), hasTime: true, color: Ink.orange), AgendaReminder(id: "3", title: "Book train tickets", color: Ink.blue)])
        get(MeetingControlsFeature.self).inject(.init(name: "Zoom", bundle: "us.zoom.xos", since: now.addingTimeInterval(-754), camera: true, app: MeetingApp.all[0]))
        let n = get(NotchNotificationsFeature.self); n.show(BannerContent(app: "Finder", title: "Anna", body: "Are we still on for lunch?")); n.show(BannerContent(app: "Mail", title: "Build finished", subtitle: "Pipeline", body: "All checks passed"))
        let pomo = get(PomodoroFeature.self); pomo.change { $0.start(now.addingTimeInterval(-500), pomo.plan) }
        let tm = get(TimersFeature.self); tm.add(600, label: "Tea"); tm.add(2700, label: "Laundry")
        get(NowPlayingFeature.self).stop(); try RenderShellTests.playing(get(NowPlayingFeature.self))
        let ly = get(LyricsFeature.self); ly.apply(LRCLibTrack(syncedLyrics: (0..<20).map { String(format: "[00:%02d.00]", $0 * 2) + ["Lanterns on the water", "Drifting out of sight", "We count the quiet hours", "Till the morning light"][$0 % 4] }.joined(separator: "\n")))
        get(CountdownsFeature.self).items = [Countdown(title: "Summer holiday", date: now.addingTimeInterval(86400 * 43), hue: 0.5)]
        get(QuickNoteFeature.self).notes[0] = "Groceries: oats, lemons, coffee\nAsk Priya about the keys"
        get(QuickLaunchFeature.self).items = ["Safari", "Music", "Notes", "Calendar", "Maps"].map { LaunchItem(target: "/System/Applications/\($0).app", title: $0) } + [LaunchItem.link("github.com")!]
        get(TeleprompterFeature.self).text = "Hello everyone, and welcome. Today I want to show you three small things that save time every single day."
        get(NotchPetFeature.self).inject(.happy); get(BreakRemindersFeature.self).drink(5)
        if ProcessInfo.processInfo.environment["NOTCH_NET"] != nil {
            let p = try await WeatherFeature.search("Amsterdam")[0]; get(WeatherFeature.self).inject(try Forecast.decode(await HTTP.data(WeatherFeature.url(p, fahrenheit: false)!)), p)
            let s = get(StocksFeature.self); var q = try Quote.coinGecko(await HTTP.data(StocksFeature.coinURL(["bitcoin"], "usd")!), currency: "usd").reduce(into: [String: Quote]()) { $0["crypto:" + $1.key] = $1.value }
            for c in ["^GSPC", "AAPL"] { q["stock:" + c] = try Quote.yahoo(await HTTP.data(StocksFeature.yahooURL(c)!)) }; s.inject(q)
        }
        let term = get(NotchTerminalFeature.self); term.folder = "/tmp"
        let shell = get(NotchFeature.self), widgets = all.flatMap(\.notchWidgets)
        for w in widgets where w.size == .page {
            let d = NotchDisplay(feature: shell, layout: NotchLayout(screen: Fake.external)); d.widgetSource = { widgets }; d.tab = w.id; _ = d.handle(.open)
            if w.id == "notch-terminal.page" { term.launch(); try await Task.sleep(for: .milliseconds(700)); term.submit("ls -G /System/Library | head -5; print -P '%F{yellow}warning%f %F{red}error%f'"); try await Task.sleep(for: .milliseconds(700)) }
            try Render.png(Desktop(screen: Fake.external, height: 330) { NotchRootView(display: d, feature: shell) }, CGSize(width: 760, height: 330), "page-\(w.id)")
        }
        term.stop()
        let tiles = widgets.filter { $0.size != .page }
        for (i, start) in stride(from: 0, to: tiles.count, by: 5).enumerated() {
            let part = Array(tiles[start..<min(start + 5, tiles.count)]), d = NotchDisplay(feature: shell, layout: NotchLayout(screen: Fake.external)); d.widgetSource = { part }; _ = d.handle(.open)
            try Render.png(Desktop(screen: Fake.external, height: 360) { NotchRootView(display: d, feature: shell) }, CGSize(width: 760, height: 360), "tiles-\(i)")
        }
        for dark in [true, false] { for f in all { if let v = f.settingsView { try Render.png(ScrollView { VStack(alignment: .leading, spacing: 18) { v }.padding(20) }.background(Color(nsColor: .windowBackgroundColor)), CGSize(width: 560, height: 560), "settings-\(dark ? "dark" : "light")-\(f.id)", dark: dark, settle: 0.1) } } }
        pomo.stop(); tm.stop(); Fake.clear()
    }
}

import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

/// Draws a few of the appearance options next to their defaults. Only with NOTCH_RENDER.
@MainActor final class RenderOptionsTests: XCTestCase {
    override func tearDown() {
        for f in NotchKit.features() { Settings.reset(prefix: f.id + ".") }
        Fake.clear(); super.tearDown()
    }

    func testOptions() throws {
        guard Render.folder != nil else { throw XCTSkip("set NOTCH_RENDER") }
        Fake.clear()
        let all = NotchKit.features(); func get<T>(_ t: T.Type) -> T { all.compactMap { $0 as? T }.first! }
        let shell = get(NotchFeature.self), music = get(NowPlayingFeature.self)
        try RenderShellTests.playing(music)
        get(CountdownsFeature.self).items = [Countdown(title: "Summer holiday", date: Date().addingTimeInterval(86400 * 43), hue: 0.5)]
        get(QuickLaunchFeature.self).items = ["Safari", "Music", "Notes", "Calendar"].map { LaunchItem(target: "/System/Applications/\($0).app", title: $0) }
        get(QuickNoteFeature.self).notes[0] = "Groceries: oats, lemons, coffee\nAsk Priya about the keys"
        let ids = ["now-playing.tile", "year-progress.tile", "world-clock.tile", "countdowns.tile", "quick-launch.tile", "quick-note.tile", "quick-toggles.tile"]
        func home(_ name: String, _ screen: ScreenInfo? = nil) throws {
            let screen = screen ?? Fake.external
            let widgets = all.flatMap(\.notchWidgets).filter { ids.contains($0.id) }
            let d = NotchDisplay(feature: shell, layout: NotchLayout(screen: screen, cornerRadius: shell.radius)); d.widgetSource = { widgets }; _ = d.handle(.open)
            try Render.png(Desktop(screen: screen, height: 440) { NotchRootView(display: d, feature: shell) }, CGSize(width: 900, height: 440), "o-\(name)")
        }
        try home("default")
        // Every option on the other side of its default.
        shell.background = .tinted; shell.tint = .purple; shell.tintStrength = 0.35; shell.shadow = 0; shell.edgeHighlight = false; shell.clockFormat = .twelve; shell.radius = 14
        music.artShape = .circle; music.accentChoice = .pink
        let y = get(YearProgressFeature.self); y.period = .month; y.style = .bar; y.color = .teal
        let w = get(WorldClockFeature.self); w.face = .digital; w.clock = .twentyFour; w.showLocal = true; w.showOffset = false
        let c = get(CountdownsFeature.self); c.unit = .weeks; c.size = .large
        let l = get(QuickLaunchFeature.self); l.titles = true; l.iconSize = .large; l.columns = 5
        let n = get(QuickNoteFeature.self); n.font = .serif; n.tileLines = 3
        let t = get(QuickTogglesFeature.self); t.labels = false; t.columns = 5; t.onColor = .green
        try home("changed")
        shell.background = .glass; try home("glass-notched", Fake.notched)
        // Closed with a level, in the two other styles.
        LiveActivities.shared.post(NotchHUDFeature.activity(icon: "speaker.wave.2.fill", value: 0.62, title: "Volume", tint: Ink.blue, style: .number))
        let d = NotchDisplay(feature: shell, layout: NotchLayout(screen: Fake.external))
        try Render.png(Desktop(screen: Fake.external, height: 90) { NotchRootView(display: d, feature: shell) }, CGSize(width: 700, height: 90), "o-hud-number")
        LiveActivities.shared.end("hud")
        // Lyrics centred and large, and the markets in the other colours.
        let ly = get(LyricsFeature.self); ly.apply(LRCLibTrack(syncedLyrics: (0..<8).map { String(format: "[00:%02d.00]", $0 * 2) + ["Lanterns on the water", "Drifting out of sight"][$0 % 2] }.joined(separator: "\n")))
        ly.alignment = .center; ly.pageSize = 22
        try Render.png(LyricsPage(f: ly).frame(width: 600, height: 230).background(.black), CGSize(width: 600, height: 230), "o-lyrics-centre")
        let s = get(StocksFeature.self); s.colors = .redUp; s.columns = 2
        s.inject(["stock:AAPL": Quote(symbol: "AAPL", price: 231.4, previous: 225, currency: "USD", points: [225, 226, 229, 228, 231.4], time: .now)])
        try Render.png(StocksPage(f: s).frame(width: 600, height: 230).background(.black), CGSize(width: 600, height: 230), "o-stocks-red-up")
    }
}

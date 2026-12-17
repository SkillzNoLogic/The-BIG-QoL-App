import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

@MainActor final class RenderShellTests: XCTestCase {
    static func cover() -> Data {
        let i = NSImage(size: CGSize(width: 300, height: 300), flipped: false) { r in
            NSGradient(colors: [.systemIndigo, .systemPink, .systemOrange])!.draw(in: r, angle: 60)
            NSColor.white.withAlphaComponent(0.85).setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 95, dy: 95)).fill(); return true
        }
        return NSBitmapImageRep(data: i.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    }
    static func playing(_ f: NowPlayingFeature) throws {
        let o: [String: Any] = ["title": "Paper Lanterns", "artist": "The Quiet Hours", "album": "Low Tide", "duration": 214, "elapsed": 83, "stamp": Date().timeIntervalSince1970,
                                "rate": 1, "playing": true, "bundle": "test.player", "shuffle": 3, "art": cover().base64EncodedString()]
        f.receive(String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self))
    }

    func testShellStates() throws {
        guard Render.folder != nil else { throw XCTSkip("set NOTCH_RENDER") }
        Fake.clear()
        let notch = NotchFeature(), music = NowPlayingFeature()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID())")
        let shelf = FileShelfFeature(store: ShelfStore(folder: tmp)); defer { try? FileManager.default.removeItem(at: tmp) }
        for n in ["Quarterly plan.pdf", "Screenshot.png", "notes.txt", "Budget 2027.numbers"] {
            let u = tmp.appendingPathComponent(n); try Data("x".utf8).write(to: u); shelf.store.add([u])
        }
        shelf.store.selection = [shelf.store.items[1].id]
        for (name, s) in [("notched", Fake.notched), ("external", Fake.external), ("second", Fake.second)] {
            func shot(_ label: String, _ events: [NotchMachine.Event], tab: String = "home", edit: Bool = false, style: NotchStyle = .notch) throws {
                var l = NotchLayout(screen: s); l.style = style
                let d = NotchDisplay(feature: notch, layout: l)
                d.widgetSource = { music.notchWidgets + shelf.notchWidgets }
                d.tab = tab; events.forEach { _ = d.handle($0) }; d.editing = edit
                let h: CGFloat = events.contains(.open) ? 420 : 130
                try Render.png(Desktop(screen: s, height: h) { NotchRootView(display: d, feature: notch) }, CGSize(width: 900, height: h), "\(name)-\(label)")
            }
            try shot("closed", []); try shot("peek", [.hoverIn])
            try shot("home-edit", [.open], edit: true)
            try Self.playing(music); music.refreshActivity()
            try shot("music-closed", []); try shot("music-peek", [.hoverIn])
            try shot("music-home", [.open]); try shot("music-page", [.open], tab: "now-playing.page"); try shot("shelf-page", [.open], tab: "file-shelf.page")
            if s.notch == nil { try shot("music-island", [], style: .island); try shot("music-bar", [], style: .bar) }
            LiveActivities.shared.post(NotchHUDFeature.activity(icon: "speaker.wave.2.fill", value: 0.62, title: "Volume", tint: .white))
            try shot("hud", [])
            LiveActivities.shared.post(ToastActivity.make("Copied Quarterly plan.pdf", "doc.on.doc"))
            try shot("toast", [])
            LiveActivities.shared.end("hud"); LiveActivities.shared.end("toast")
            LiveActivities.shared.post(BatteryLiveFeature.activity(PowerState(level: 64, plugged: true, charging: true, minutesLeft: 72), .plugged))
            try shot("battery", [])
            Fake.clear()
        }
    }
}

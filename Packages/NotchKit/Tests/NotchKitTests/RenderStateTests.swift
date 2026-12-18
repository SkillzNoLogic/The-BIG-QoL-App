import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

@MainActor final class RenderStateTests: XCTestCase {
    func testStates() throws {
        guard Render.folder != nil else { throw XCTSkip("set NOTCH_RENDER") }
        Fake.clear(); let shell = NotchFeature(), l = LiveActivities.shared
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID())"); defer { try? FileManager.default.removeItem(at: tmp) }
        let pomo = PomodoroFeature(), shelf = FileShelfFeature(store: ShelfStore(folder: tmp)), note = QuickNoteFeature(folder: tmp), all = NotchKit.features().flatMap(\.notchWidgets)
        func shot(_ n: String, _ e: [NotchMachine.Event] = [], tab: String = "home", size: NotchSize = .regular, source: [NotchWidget]? = nil) throws { for (k, s) in [("notched", Fake.notched), ("external", Fake.external)] {
            let d = NotchDisplay(feature: shell, layout: NotchLayout(screen: s, size: size)); d.widgetSource = { source ?? (pomo.notchWidgets + shelf.notchWidgets + note.notchWidgets) }; d.tab = tab; e.forEach { _ = d.handle($0) }
            let h: CGFloat = e.isEmpty || e == [.hoverIn] ? 120 : 340
            try Render.png(Desktop(screen: s, height: h) { NotchRootView(display: d, feature: shell) }, CGSize(width: 940, height: h), "z-\(n)-\(k)")
        } }
        func act(_ n: String, _ a: LiveActivity) throws { l.post(a); try shot(n); try shot(n + "-peek", [.hoverIn]); l.end(a.id) }
        try shot("default", [.open]); try shot("many-tabs", [.open], tab: "quick-note.page", source: all); try shot("compact", [.open], size: .compact, source: all); try shot("wide", [.open], size: .wide, source: all)
        try act("note", NotchNotificationsFeature.activity(BannerContent(app: "Finder", title: "Anna", body: "Are we still on for lunch?"), showText: true))
        try act("cal", CalendarFeature.activity(AgendaEvent(id: "1", title: "Design review", start: Date().addingTimeInterval(400), end: Date().addingTimeInterval(4000), color: Ink.blue, join: URL(string: "https://x.y"), service: .meet)))
        try act("eyes", BreakRemindersFeature.activity(.eyes, Date().addingTimeInterval(20)))
        try act("call", MeetingControlsFeature.activity(.init(name: "Zoom", bundle: "", since: Date().addingTimeInterval(-700), camera: true, app: nil), muted: false))
        var m = PomodoroMachine(); m.start(Date().addingTimeInterval(-600), .init()); try act("pomo", PomodoroFeature.activity(m, .init()))
        NotchGlow.shared.color = Ink.pink; NotchGlow.shared.strength = 0.7
        let music = NowPlayingFeature(); music.detail = { (CGSize(width: 260, height: 26), AnyView(Text("We count the quiet hours").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Ink.orange).padding(.bottom, 6))) }
        try RenderShellTests.playing(music); music.refreshActivity(); try shot("lyrics-glow"); NotchGlow.shared.color = nil; NotchGlow.shared.strength = 0; Fake.clear()
        l.post(ToastActivity.make("Could not receive the file because the disk it lives on was disconnected while copying", "exclamationmark.triangle")); try shot("long-toast"); try shot("toast-open", [.open]); Fake.clear()
        try act("device", DeviceConnectFeature.activity(BluetoothAudioDevice(address: "A", name: "Aarav’s AirPods Pro"), DeviceBattery(left: 100, right: 18, caseLevel: 64)))
        try act("device-plain", DeviceConnectFeature.activity(BluetoothAudioDevice(address: "B", name: "WH-1000XM6"), nil))
        shell.folders = Folders(); shell.home = Arrangement(); shell.stack(note.notchWidgets[0].id, onto: pomo.notchWidgets[0].id); try shot("folder", [.open])
        shell.folders = Folders(); shell.home = Arrangement()
        let t = TeleprompterFeature(); t.text = "Hello everyone, and welcome. Today I want to show you three small things that save time every single day. First, the shelf."; try Render.png(PrompterView(f: t), CGSize(width: 560, height: 210), "z-prompter")
        try Render.png(BasketView(f: shelf, store: shelf.store), CGSize(width: 190, height: 170), "z-basket")
    }
}

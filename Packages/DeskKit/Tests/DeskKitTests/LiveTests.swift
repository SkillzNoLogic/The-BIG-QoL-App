import XCTest
import SwiftUI
import QoLCore
@testable import DeskKit

/// Start/stop of everything that neither shows a window nor talks to hardware under test.
@MainActor final class LifecycleTests: XCTestCase {
    func testStartStop() throws {
        let skip: Set = ["dock-widgets", "display-control", "app-brightness", "display-modes", "xdr-brightness"]
        for f in DeskKit.features() where !skip.contains(f.id) {
            XCTAssertNoThrow(try f.start(), f.id); f.stop(); XCTAssertNoThrow(try f.start(), f.id); f.stop(); f.stop()
            _ = f.commands; _ = f.settingsView
        }
    }
    func testHotkeysDoNotClash() {
        let k = DeskKit.features().flatMap(\.commands).compactMap(\.defaultHotkey)
        XCTAssertEqual(Set(k).count, k.count); XCTAssertEqual(k.count, 20)
    }
}

/// Read-only checks against the real machine. Run with QOL_LIVE=1.
@MainActor final class LiveTests: XCTestCase {
    override func setUp() async throws { try XCTSkipUnless(ProcessInfo.processInfo.environment["QOL_LIVE"] == "1") }
    func testDisplays() async throws {
        let hub = DisplayHub.shared; hub.retain(); defer { hub.release() }
        try await Task.sleep(for: .seconds(4))
        for d in hub.displays { print("LIVE display", d.name, d.backend.rawValue, d.brightness, d.contrast ?? -1, d.volume ?? -1, d.input ?? 0, "rotate", Rotation.canRotate(d.id), "groups", ModeCatalog.groups(DisplayConfig.modes(d.id).map(\.0)).count) }
        XCTAssertFalse(hub.displays.isEmpty)
    }
    func testWindows() {
        let apps = WindowCatalog.apps(); var t = Date(); _ = WindowCatalog.load(apps); print("LIVE first load", Date().timeIntervalSince(t)); t = Date(); let w = WindowCatalog.load(apps)
        print("LIVE windows", w.count, "other space", w.filter(\.otherSpace).count, "minimized", w.filter(\.minimized).count, "seconds", Date().timeIntervalSince(t))
        let d = DockAX.read(); print("LIVE dock", d?.items.count ?? 0, d?.items.filter(\.running).count ?? 0, d?.list ?? .null)
        if let i = w.first { print("LIVE observe", RedQuitsFeature.observe(i.pid, clicked: 0, hidden: false)) }
        print("LIVE capture other space", w.first(where: \.otherSpace).flatMap { WindowList.privateCapture($0.id) }?.width ?? -1)
        print("LIVE power", PowerInfo.current(), PowerInfo.lidClosed as Any, "lid angle", LidSensor()?.read() as Any, "players", AudioActivity.players().count, "output ready", OutputProbe.defaultOutput.map(OutputProbe.isReady) as Any)
    }
}

/// Renders the pages to PNG. Run with QOL_SNAP=<folder>.
@MainActor final class SnapshotTests: XCTestCase {
    func render(_ v: some View, _ name: String, _ size: CGSize, _ dir: String) throws {
        for dark in [false, true] {
            let h = NSHostingView(rootView: v.frame(width: size.width, height: size.height, alignment: .top).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light))
            h.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); h.frame = CGRect(origin: .zero, size: size)
            let w = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: true); w.isReleasedWhenClosed = false; w.appearance = h.appearance; w.contentView = h
            h.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date() + 0.15); h.layoutSubtreeIfNeeded()
            let r = try XCTUnwrap(h.bitmapImageRepForCachingDisplay(in: h.bounds)); h.cacheDisplay(in: h.bounds, to: r)
            try XCTUnwrap(r.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }
    func testRender() throws {
        guard let dir = ProcessInfo.processInfo.environment["QOL_SNAP"] else { throw XCTSkip("QOL_SNAP not set") }
        for f in DeskKit.features() {
            if let v = f.settingsView { try render(v.padding(20), f.id, CGSize(width: 620, height: 640), dir) }
        }
        if ProcessInfo.processInfo.environment["QOL_LIVE"] == "1" {
            let c = DisplayControlFeature(), m = DisplayModesFeature(), reg = FeatureRegistry()
            c.handleKeys = false; reg.register([c, m]); reg.activate(c); reg.activate(m)
            RunLoop.main.run(until: Date() + 4)
            try render(c.settingsView!.padding(20), "y-control", CGSize(width: 620, height: 760), dir)
            try render(DisplaySlidersWidget(f: c, hub: c.hub), "y-sliders", CGSize(width: 310, height: 120), dir)
            if let d = m.displays.first, let g = d.groups.first { m.toggleFavourite(g.modes[0], d.uuid) }
            try render(m.settingsView!.padding(20), "y-modes", CGSize(width: 620, height: 640), dir)
            reg.stopAll()
        }
        try render(LidAngleView(f: FoldAnimationFeature()), "x-lid", CGSize(width: 150, height: 120), dir)
        try render(AwakeWidget(f: StayAwakeFeature()), "x-awake", CGSize(width: 150, height: 120), dir)
        let fs = FoldState(); fs.progress = 0.5
        if let img = ImageRenderer(content: FoldView(s: fs, image: nil).frame(width: 600, height: 400)).cgImage {
            try NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("y-fold.png"))
        }
        let items: [WindowItem] = (1...7).map { (n: Int) -> WindowItem in
            let title = "Window number \(n) with a title"
            return WindowItem(id: UInt32(n), pid: 1, app: "Safari", bundleID: "com.apple.Safari", title: title, minimized: n == 3, otherSpace: n == 4)
        }
        let s = WindowSwitcherFeature(); s.model = SwitcherModel(items: items, frontID: 1)
        try render(SwitcherView(f: s, thumbs: s.thumbs), "x-switcher", CGSize(width: 860, height: 440), dir)
        try render(FoldView(s: { let x = FoldState(); x.progress = 0.5; return x }(), image: nil), "x-fold", CGSize(width: 600, height: 400), dir)
        try render(DockWidgetBar(f: DockWidgetsFeature()), "x-widgets", CGSize(width: 240, height: 34), dir)
        try render(SnapPreview(), "x-snap", CGSize(width: 300, height: 200), dir)
        let radial = RadialMenuFeature(), slices = RadialConfig.starter.defaultProfile.slices
        try render(RadialWheel(slices: slices, selected: 2, title: "Default", depth: 1, radius: radial.radius, icons: radial.icons).padding(14), "x-radial", CGSize(width: 264, height: 264), dir)
        try render(RadialWheel(slices: Array(slices.prefix(3)), selected: nil, title: "Apps", depth: 2, radius: radial.radius, icons: radial.icons).padding(14), "x-radial-sub", CGSize(width: 264, height: 264), dir)
        try render(RadialWheel(slices: (1...12).map { RadialSlice("Item \($0)", .url("x.com")) }, selected: 11, title: "Twelve", depth: 1, radius: radial.radius, icons: radial.icons).padding(14), "x-radial-12", CGSize(width: 264, height: 264), dir)
    }
}

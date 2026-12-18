import XCTest
import AppKit
import QoLCore
@testable import DeskKit

/// Every option is stored under its feature's prefix, so "Reset to defaults" finds it, and defaults keep today's behaviour.
@MainActor final class SettingKeyTests: XCTestCase {
    /// Keys of every `@Setting` of a feature, read through reflection.
    private func keys(_ f: Feature) -> [String] {
        var out: [String] = [], m: Mirror? = Mirror(reflecting: f)
        while let mirror = m {
            for c in mirror.children where String(describing: type(of: c.value)).hasPrefix("Setting<") {
                if let k = Mirror(reflecting: c.value).children.first(where: { $0.label == "key" })?.value as? String { out.append(k) }
            }
            m = mirror.superclassMirror
        }
        return out
    }
    func testEverySettingUsesTheFeaturePrefix() {
        var all: [String] = []
        for f in DeskKit.features() {
            let k = keys(f)
            XCTAssertGreaterThanOrEqual(k.count, 3, "\(f.id) should offer several options")
            for key in k { XCTAssertTrue(key.hasPrefix(f.id + "."), "\(key) is not under \(f.id).") }
            all += k
        }
        XCTAssertEqual(Set(all).count, all.count, "a settings key is used twice")
    }
    func testEveryFeatureHasASettingsPage() {
        for f in DeskKit.features() { XCTAssertNotNil(f.settingsView, f.id) }
    }
    func testResetBringsBackDefaults() {
        let f = WindowSnapFeature()
        f.gap = 12; f.topEdge = .topHalf; f.previewColor = RGBA(1, 0, 0)
        XCTAssertTrue(f.hasCustomSettings)
        Settings.reset(prefix: "window-snap.")
        XCTAssertEqual(f.gap, 0); XCTAssertEqual(f.topEdge, .maximize); XCTAssertEqual(f.previewColor, .accent)
    }
    func testNewDefaultsMatchOldBehaviour() {
        Settings.reset(prefix: "window-snap."); Settings.reset(prefix: "window-switcher."); Settings.reset(prefix: "quit-guard.")
        let snap = WindowSnapFeature()
        XCTAssertEqual(snap.engine, SnapEngine(gap: 0, almostFraction: 0.9), "same layout as before")
        XCTAssertEqual(snap.dragModifier, .none); XCTAssertTrue(snap.showPreview); XCTAssertEqual(snap.sound, .none)
        let sw = WindowSwitcherFeature()
        XCTAssertEqual(sw.order, .recent); XCTAssertEqual(sw.display, .mouse); XCTAssertEqual(sw.maxWidth, 0.85)
        let q = QuitGuardFeature()
        XCTAssertTrue(q.isGuarded("com.example")); XCTAssertEqual(q.hudPosition, .bottom)
        XCTAssertEqual(DockWidgetsFeature.arranged([]), ["clock", "battery", "cpu"])
    }
}

final class SharedOptionTests: XCTestCase {
    func testAppScope() {
        XCTAssertTrue(AppScope.allExcept.includes("a", list: ["b"])); XCTAssertFalse(AppScope.allExcept.includes("b", list: ["b"]))
        XCTAssertTrue(AppScope.only.includes("b", list: ["b"])); XCTAssertFalse(AppScope.only.includes("a", list: ["b"]))
        XCTAssertFalse(AppScope.only.includes(nil, list: [])); XCTAssertTrue(AppScope.allExcept.includes(nil, list: []))
    }
    func testHoldKey() {
        XCTAssertTrue(HoldKey.none.isHeld(CGEventFlags()))
        XCTAssertTrue(HoldKey.option.isHeld(CGEventFlags([.maskAlternate, .maskShift])))
        XCTAssertFalse(HoldKey.option.isHeld(CGEventFlags.maskCommand))
        XCTAssertTrue(HoldKey.command.isHeld(NSEvent.ModifierFlags.command)); XCTAssertFalse(HoldKey.shift.isHeld(NSEvent.ModifierFlags.control))
    }
    func testPanelPosition() {
        let v = CGRect(x: 0, y: 40, width: 1000, height: 600), s = CGSize(width: 200, height: 100)
        XCTAssertEqual(PanelPosition.topRight.origin(for: s, in: v, margin: 20), CGPoint(x: 780, y: 520))
        XCTAssertEqual(PanelPosition.bottom.origin(for: s, in: v, margin: 90), CGPoint(x: 400, y: 130))
        XCTAssertEqual(PanelPosition.center.origin(for: s, in: v), CGPoint(x: 400, y: 290))
        XCTAssertEqual(PanelPosition.bottomLeft.origin(for: s, in: v, margin: 0), CGPoint(x: 0, y: 40))
    }
    func testColourStorage() throws {
        let c = RGBA(0.2, 0.4, 0.6, 0.5)
        XCTAssertEqual(try JSONDecoder().decode(RGBA.self, from: JSONEncoder().encode(c)), c)
        XCTAssertTrue(RGBA.accent.isAccent); XCTAssertFalse(c.isAccent)
        XCTAssertEqual(c.with(alpha: 1).a, 1); XCTAssertTrue(RGBA.accent.with(alpha: 0.3).isAccent)
    }
}

final class WindowOptionTests: XCTestCase {
    let v = CGRect(x: 0, y: 30, width: 1920, height: 1000)
    let screen = ScreenInfo(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), visible: CGRect(x: 0, y: 30, width: 1920, height: 1000))

    func testOuterMarginDiffersFromGap() {
        let e = SnapEngine(gap: 10, outer: 30)
        let l = e.rect(.left, in: v)!, r = e.rect(.right, in: v)!
        XCTAssertEqual(l.minX, 30); XCTAssertEqual(r.maxX, 1890); XCTAssertEqual(l.minY, 60)
        XCTAssertEqual(r.minX - l.maxX, 10, accuracy: 1)
        XCTAssertEqual(SnapEngine(gap: 10, outer: nil).rect(.left, in: v), SnapEngine(gap: 10).rect(.left, in: v))
    }
    func testCycleOrders() {
        let e = SnapEngine(sizes: SnapCycle.halfThirdTwoThirds.sizes)
        XCTAssertEqual((0..<3).map { e.rect(.left, in: v, step: $0)!.width }, [960, 640, 1280])
        var m = SnapMemory()
        m.record(1, .left, step: 0, before: .zero, result: CGRect(x: 0, y: 30, width: 960, height: 1000), screen: 1)
        XCTAssertEqual(m.step(1, .left, current: CGRect(x: 0, y: 30, width: 960, height: 1000), screen: 1, count: 1), 0, "½ only never cycles")
        XCTAssertEqual(m.step(1, .left, current: CGRect(x: 0, y: 30, width: 960, height: 1000), screen: 1, count: 3), 1)
    }
    func testDropZoneChoices() {
        let all = [screen]
        func z(_ x: CGFloat, _ y: CGFloat, top: SnapTopEdge = .maximize, bottom: SnapBottomEdge = .thirds, corners: Bool = true) -> SnapAction? {
            SnapEngine.dropZone(CGPoint(x: x, y: y), screens: all, top: top, bottom: bottom, corners: corners)?.0
        }
        XCTAssertEqual(z(960, 1), .maximize); XCTAssertEqual(z(960, 1, top: .topHalf), .top); XCTAssertEqual(z(960, 1, top: .almostMaximize), .almostMaximize)
        XCTAssertNil(z(960, 1, top: .nothing)); XCTAssertEqual(z(10, 1, top: .nothing), .topLeft, "corners still work")
        XCTAssertEqual(z(300, 1078), .firstThird); XCTAssertEqual(z(300, 1078, bottom: .bottomHalf), .bottom); XCTAssertNil(z(300, 1078, bottom: .nothing))
        XCTAssertEqual(z(1, 50, corners: false), .left, "no quarters without corners"); XCTAssertEqual(z(1, 50), .topLeft)
        XCTAssertNil(SnapEngine.dropZone(CGPoint(x: 10, y: 500), screens: all, edge: 6)); XCTAssertEqual(SnapEngine.dropZone(CGPoint(x: 10, y: 500), screens: all, edge: 20)?.0, .left)
    }
    func testGrabMagnetAndTuning() {
        let area = [v]
        XCTAssertEqual(GrabMath.magnet(CGRect(x: 8, y: 40, width: 400, height: 300), to: area, threshold: 12).origin, CGPoint(x: 0, y: 30))
        XCTAssertEqual(GrabMath.magnet(CGRect(x: 1515, y: 500, width: 400, height: 300), to: area, threshold: 12).origin, CGPoint(x: 1520, y: 500))
        XCTAssertEqual(GrabMath.magnet(CGRect(x: 8, y: 40, width: 400, height: 300), to: area, threshold: 0).origin, CGPoint(x: 8, y: 40), "off")
        let w = WindowInfo(id: 1, pid: 1, bounds: CGRect(x: 100, y: 100, width: 400, height: 300))
        let s = WindowGrabFeature.Session(w, CGPoint(x: 120, y: 120), resizing: true,
                                          tuning: .init(anchor: .bottomRight, minSize: CGSize(width: 300, height: 200), speed: 2))
        s.latest = CGPoint(x: 70, y: 70) // dragged up-left by 50: the bottom right corner moves 100 in, then stops at the minimum
        XCTAssertEqual(s.target, CGRect(x: 100, y: 100, width: 300, height: 200))
    }
    func testHoverReach() {
        XCTAssertTrue(HoverReach.allWindows.allows(samePID: false)); XCTAssertFalse(HoverReach.sameApp.allows(samePID: false)); XCTAssertFalse(HoverReach.otherApps.allows(samePID: true))
    }
    private func item(_ id: CGWindowID, _ pid: pid_t, _ app: String, _ title: String) -> WindowItem { WindowItem(id: id, pid: pid, app: app, bundleID: app, title: title) }
    func testSwitcherOrders() {
        let i = [item(1, 1, "Safari", "b"), item(2, 2, "Notes", "z"), item(3, 1, "Safari", "a"), item(4, 3, "Mail", "")]
        XCTAssertEqual(SwitcherOrder.recent.apply(i).map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(SwitcherOrder.groupedByApp.apply(i).map(\.id), [1, 3, 2, 4])
        XCTAssertEqual(SwitcherOrder.appName.apply(i).map(\.id), [4, 2, 1, 3])
        XCTAssertEqual(SwitcherOrder.title.apply(i).map(\.id), [3, 1, 4, 2], "an untitled window sorts by its app name")
        XCTAssertEqual(SwitcherModel(items: i, frontID: 1, startOnCurrent: true).selected?.id, 1)
        XCTAssertEqual(SwitcherModel(items: i, frontID: 1).selected?.id, 2)
    }
    func testTileOptions() {
        XCTAssertEqual(TileLayout.grid.rects(5, in: v, gap: 8, margin: 8), TileLayout.grid.rects(5, in: v, gap: 8), "same margin, same result")
        let m = TileLayout.columns.rects(2, in: v, gap: 10, margin: 40)
        XCTAssertEqual(m[0].minX, 40); XCTAssertEqual(m[1].maxX, 1880); XCTAssertEqual(m[1].minX - m[0].maxX, 10, accuracy: 1)
        XCTAssertEqual(Set(TileLayout.columns.rects(6, in: v, maxColumns: 3).map(\.minY)).count, 2, "six columns wrap into two rows of three")
        XCTAssertEqual(Set(TileLayout.grid.rects(9, in: v, maxColumns: 2).map(\.minX)).count, 2)
        let c = TileLayout.cascade.rects(3, in: v, cascadeStep: 50)
        XCTAssertEqual(c[1].minX - c[0].minX, 50)
        XCTAssertTrue(TidyScope.isMostlyOn(CGRect(x: 1800, y: 100, width: 200, height: 200), CGRect(x: 0, y: 0, width: 1920, height: 1080)))
        XCTAssertFalse(TidyScope.isMostlyOn(CGRect(x: 1900, y: 100, width: 200, height: 200), CGRect(x: 0, y: 0, width: 1920, height: 1080)))
    }
    func testIdleDefaultActionAndAudio() {
        var l = IdleLogic()
        let a = IdleLogic.App(pid: 1, bundleID: "a", hidden: false, playing: false), b = IdleLogic.App(pid: 2, bundleID: "b", hidden: false, playing: true)
        _ = l.due([a, b], front: nil, now: 0, rules: [], defaultMinutes: 1)
        XCTAssertEqual(l.due([a, b], front: nil, now: 61, rules: [], defaultMinutes: 1, defaultAction: .quit).map(\.1), [.quit], "the playing app is not quit")
        var l2 = IdleLogic()
        _ = l2.due([b], front: nil, now: 0, rules: [], defaultMinutes: 1)
        XCTAssertTrue(l2.due([b], front: nil, now: 61, rules: [], defaultMinutes: 1, spareAudio: true).isEmpty)
        var l3 = IdleLogic()
        _ = l3.due([b], front: nil, now: 0, rules: [], defaultMinutes: 1)
        XCTAssertEqual(l3.due([b], front: nil, now: 61, rules: [], defaultMinutes: 1).count, 1, "hidden by default, as before")
    }
    func testGreenFillArea() {
        XCTAssertEqual(GreenFillLogic.area(v), v)
        XCTAssertEqual(GreenFillLogic.area(v, fraction: 0.5), CGRect(x: 480, y: 280, width: 960, height: 500))
        XCTAssertEqual(GreenFillLogic.area(v, margin: 20), v.insetBy(dx: 20, dy: 20))
    }
    func testQuitGuardOnlyClose() {
        XCTAssertNil(QuitGuard.classify(chars: "q", flags: .maskCommand, guardClose: true, mode: .hold, guardQuit: false))
        XCTAssertEqual(QuitGuard.classify(chars: "w", flags: .maskCommand, guardClose: true, mode: .hold, guardQuit: false)?.key, .close)
    }
    func testGraceScale() {
        var j = ActivationJudge(); j.note(.click, at: 10)
        XCTAssertFalse(j.isSolicited(at: 11.5)); j.scale = 2; XCTAssertTrue(j.isSolicited(at: 11.5))
    }
    func testDockClickOptions() {
        XCTAssertNil(DockClickLogic.decide(.hide, clicked: "a", front: "a", frontHidden: false, visibleWindows: 0, excluded: []))
        XCTAssertEqual(DockClickLogic.decide(.hide, clicked: "a", front: "a", frontHidden: false, visibleWindows: 0, excluded: [], hideWithoutWindows: true), .hide)
        XCTAssertNil(DockClickLogic.decide(.minimize, clicked: "a", front: "a", frontHidden: false, visibleWindows: 0, excluded: [], hideWithoutWindows: true))
        XCTAssertFalse(DockClickLogic.isClick(down: .zero, up: .zero, duration: 0.5, longest: 0.3)); XCTAssertTrue(DockClickLogic.isClick(down: .zero, up: .zero, duration: 0.5))
    }
    func testRadialOptions() {
        XCTAssertTrue(RadialLabels.automatic.shows(segments: 8, radius: 100)); XCTAssertFalse(RadialLabels.automatic.shows(segments: 12, radius: 100))
        XCTAssertTrue(RadialLabels.always.shows(segments: 12, radius: 100)); XCTAssertFalse(RadialLabels.never.shows(segments: 4, radius: 200))
        XCTAssertEqual(RadialHold.release(heldFor: 0.4, selected: 2, moved: false), .activate(2))
        XCTAssertEqual(RadialHold.release(heldFor: 0.4, selected: 2, moved: false, tapTime: 0.6), .stayOpen, "a longer tap time keeps it open")
    }
}

final class DockOptionTests: XCTestCase {
    final class Store: PrefStore { var d: [PrefKey: Any] = [:]; func read(_ k: PrefKey) -> Any? { d[k] }; func write(_ k: PrefKey, _ v: Any?) { d[k] = v } }
    func testNewDockKeys() throws {
        let s = Store(), p = PrefRecorder("test.\(UUID())", store: s)
        var o = DockOptions(); o.tileSize = 40; o.position = .left; o.minimizeEffect = .scale; o.bounceForAttention = false
        XCTAssertTrue(o.apply(p))
        XCTAssertEqual(s.d[PrefKey("com.apple.dock", "tilesize")] as? Double, 40)
        XCTAssertEqual(s.d[PrefKey("com.apple.dock", "orientation")] as? String, "left")
        XCTAssertEqual(s.d[PrefKey("com.apple.dock", "mineffect")] as? String, "scale")
        XCTAssertEqual(s.d[PrefKey("com.apple.dock", "no-bouncing")] as? Bool, true)
        XCTAssertTrue(DockOptions().apply(p)); XCTAssertTrue(s.d.isEmpty, "everything put back")
        // Options saved before the new keys existed still load.
        let old = try JSONDecoder().decode(DockOptions.self, from: Data(#"{"autohide":true}"#.utf8))
        XCTAssertEqual(old.autohide, true); XCTAssertNil(old.tileSize)
        XCTAssertEqual((DockSpacers.addingWide(to: [])[0] as? [String: Any])?["tile-type"] as? String, "spacer-tile")
    }
    func testMenuBarZones() {
        let s = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertTrue(MenuBarLogic.inRevealZone(CGPoint(x: 700, y: 790), screen: s, barHeight: 24, zone: .rightHalf))
        XCTAssertFalse(MenuBarLogic.inRevealZone(CGPoint(x: 300, y: 790), screen: s, barHeight: 24, zone: .rightHalf))
        XCTAssertTrue(MenuBarLogic.inRevealZone(CGPoint(x: 300, y: 790), screen: s, barHeight: 24, zone: .wholeBar))
        XCTAssertFalse(MenuBarLogic.inRevealZone(CGPoint(x: 700, y: 700), screen: s, barHeight: 24, zone: .wholeBar))
        XCTAssertEqual(Set(MenuBarArrow.allCases.map { $0.symbol(collapsed: true) }).count, MenuBarArrow.allCases.count)
        for a in MenuBarArrow.allCases { XCTAssertNotNil(NSImage(systemSymbolName: a.symbol(collapsed: false), accessibilityDescription: nil), a.rawValue) }
    }
    func testWidgetsOrderAndClock() {
        XCTAssertEqual(DockWidgetsFeature.arranged(["cpu", "junk", "clock"]), ["cpu", "clock", "battery"])
        var c = DateComponents(); c.year = 2026; c.month = 1; c.day = 2; c.hour = 15; c.minute = 4; c.second = 9
        let d = Calendar.current.date(from: c)!
        XCTAssertEqual(ClockStyle.twentyFour.string(d, seconds: true, date: false), "15:04:09")
        XCTAssertEqual(ClockStyle.twelve.string(d, seconds: false, date: false), "3:04 PM")
    }
    func testQuickBarMargin() {
        let v = CGRect(x: 0, y: 70, width: 1920, height: 980), b = CGSize(width: 200, height: 60)
        XCTAssertEqual(BarPlacement.edge(.left, bar: b, visible: v, cursor: .zero, margin: 30).x, 30)
        XCTAssertEqual(BarPlacement.edge(.left, bar: b, visible: v, cursor: .zero).x, 6, "the old margin by default")
    }
    func testLidProgressRange() {
        XCTAssertEqual(FoldMath.progress(angle: 100, start: 100, end: 40), 0); XCTAssertEqual(FoldMath.progress(angle: 40, start: 100, end: 40), 1)
        XCTAssertNil([Int]().nilIfEmpty); XCTAssertEqual([1].nilIfEmpty, [1])
    }
}

final class DisplayPowerOptionTests: XCTestCase {
    func testBrightnessFloor() {
        XCTAssertEqual(BrightnessScale.step(brightness: 0.25, dim: 0, up: false, allowDim: true, floor: 0.2).brightness, 0.2)
        let at = BrightnessScale.step(brightness: 0.2, dim: 0, up: false, allowDim: true, floor: 0.2)
        XCTAssertEqual(at.brightness, 0.2); XCTAssertEqual(at.dim, 1 / 16, "dimming starts from the floor")
        XCTAssertEqual(BrightnessScale.step(brightness: 0, dim: 0, up: true, allowDim: true, floor: 0.2).brightness, 0.2)
        XCTAssertEqual(BrightnessScale.step(brightness: 0, dim: 0, up: false, allowDim: false).brightness, 0, "no floor: as before")
        XCTAssertTrue(SyncScope.all.includes(builtin: true)); XCTAssertFalse(SyncScope.externalOnly.includes(builtin: true))
        XCTAssertTrue(DisplaySet.builtIn.includes(builtin: true)); XCTAssertFalse(DisplaySet.external.includes(builtin: true)); XCTAssertTrue(DisplaySet.external.includes(builtin: false))
    }
    func testModeFilters() {
        func m(_ w: Int, _ hz: Double) -> ModeInfo { ModeInfo(id: Int32(w) + Int32(hz), width: w, height: w * 9 / 16, pixelWidth: w, pixelHeight: w * 9 / 16, hz: hz) }
        let modes = [m(1920, 60), m(1920, 30), m(1280, 60), m(800, 60)]
        XCTAssertEqual(ModeCatalog.groups(modes, minHz: 50).first?.modes.count, 1)
        XCTAssertEqual(ModeCatalog.groups(modes, minWidth: 1000).count, 2)
        XCTAssertEqual(ModeCatalog.groups(modes, smallestFirst: true).first?.width, 800)
        XCTAssertEqual(ModeCatalog.groups(modes).first?.width, 1920)
    }
    func testTextClarityPerDisplay() {
        XCTAssertEqual(TextClarityFeature.wanted(base: .medium, external: .strong, hasExternal: true), .strong)
        XCTAssertEqual(TextClarityFeature.wanted(base: .medium, external: .strong, hasExternal: false), .medium)
        XCTAssertEqual(TextClarityFeature.wanted(base: .light, external: nil, hasExternal: true), .light)
    }
    func testXDRPause() {
        XCTAssertTrue(XDRBrightnessFeature.paused(onBattery: true, level: 90, offOnBattery: true, below: 100))
        XCTAssertFalse(XDRBrightnessFeature.paused(onBattery: true, level: 90, offOnBattery: true, below: 50))
        XCTAssertTrue(XDRBrightnessFeature.paused(onBattery: true, level: 40, offOnBattery: true, below: 50))
        XCTAssertFalse(XDRBrightnessFeature.paused(onBattery: false, level: 10, offOnBattery: true, below: 100))
        XCTAssertFalse(XDRBrightnessFeature.paused(onBattery: true, level: 10, offOnBattery: false, below: 100))
    }
    func testTintFade() {
        XCTAssertEqual(TintSchedule.strength(now: 20 * 60, from: 20 * 60, to: 7 * 60, fade: 0), 1)
        XCTAssertEqual(TintSchedule.strength(now: 20 * 60 + 29, from: 20 * 60, to: 7 * 60, fade: 30), 1)
        XCTAssertEqual(TintSchedule.strength(now: 20 * 60 + 14, from: 20 * 60, to: 7 * 60, fade: 30), 0.5)
        XCTAssertEqual(TintSchedule.strength(now: 7 * 60 - 15, from: 20 * 60, to: 7 * 60, fade: 30), 0.5, "fades out before the end, across midnight")
        XCTAssertEqual(TintSchedule.strength(now: 12 * 60, from: 20 * 60, to: 7 * 60, fade: 30), 0)
        let t = NightTintFeature.tint(.red, kelvin: 3400, red: 1, darken: 0, strength: 0.5)
        XCTAssertEqual(t, RGB(r: 1, g: 0.5, b: 0.5))
        XCTAssertEqual(NightTintFeature.tint(.grey, kelvin: 3400, red: 0, darken: 0.5, strength: 1), RGB(r: 0.5, g: 0.5, b: 0.5))
        XCTAssertEqual(NightTintFeature.tint(.warm, kelvin: 3400, red: 0, darken: 0, strength: 1), NightTintFeature.multiplier(.warm, kelvin: 3400, red: 0), "defaults: as before")
    }
    func testAwakePresets() {
        XCTAssertEqual(AwakeLogic.presets("30, 15 15; 90, 0, 5000, x"), [15, 30, 90])
        XCTAssertEqual(AwakeLogic.presetTitle(90), "90 minutes"); XCTAssertEqual(AwakeLogic.presetTitle(120), "2 hours"); XCTAssertEqual(AwakeLogic.presetTitle(60), "1 hour")
    }
    func testWakeLimitAndNaps() {
        var f = WakeFlow(); f.limit = 3
        _ = f.willSleep(players: ["p"], ignored: []); XCTAssertTrue(f.didWake(at: 0))
        XCTAssertEqual(f.poll(deviceReady: false, audioFlowing: false, at: 2), .none); XCTAssertEqual(f.poll(deviceReady: false, audioFlowing: false, at: 3.5), .resume)
        let now = Date()
        XCTAssertTrue(VideoWakeFixFeature.isShortNap(sleptAt: now - 60, now: now, minimum: 5))
        XCTAssertFalse(VideoWakeFixFeature.isShortNap(sleptAt: now - 600, now: now, minimum: 5))
        XCTAssertFalse(VideoWakeFixFeature.isShortNap(sleptAt: now - 60, now: now, minimum: 0), "off by default")
    }
    func testHookConditionsAndOldData() throws {
        var h = PowerHook(shortcut: "x")
        XCTAssertTrue(h.applies(onBattery: true)); h.power = .adapter; XCTAssertFalse(h.applies(onBattery: true)); XCTAssertTrue(h.applies(onBattery: false))
        h.paused = true; XCTAssertFalse(h.applies(onBattery: false))
        let old = try JSONDecoder().decode(PowerHook.self, from: Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","event":"wake","shortcut":"Morning"}"#.utf8))
        XCTAssertEqual(old.shortcut, "Morning"); XCTAssertTrue(old.applies(onBattery: true))
    }
}

/// "Reset to defaults" must not forget what a feature changed on the system or still has to undo.
@MainActor final class ResetKeepsStateTests: XCTestCase {
    func testInternalStateSurvivesReset() {
        let cases: [(id: String, kept: String, option: String)] = [
            ("window-snap", "window-snap.originals", "window-snap.gap"),
            ("focus-guard", "focus-guard.originals", "focus-guard.grace"),
            ("fixed-space-order", "fixed-space-order.originals", "fixed-space-order.toasts"),
            ("menu-bar-manager", "menu-bar-manager.originals", "menu-bar-manager.delay"),
            ("dock-tweaks", "dock-tweaks.originals", "dock-tweaks.wideSpacers"),
            ("text-clarity", "text-clarity.originals", "text-clarity.level"),
            ("display-disconnect", "display-disconnect.off", "display-disconnect.trialSeconds"),
            ("night-tint", "night-tint.greyOn", "night-tint.kelvin"),
            ("stay-awake", "stay-awake.lidOurs", "stay-awake.minBattery"),
            ("bluetooth-sleep", "bluetooth-sleep.flow", "bluetooth-sleep.wakeDelay"),
            // Things the user made.
            ("display-control", "display-control.names", "display-control.floor"),
            ("workspaces", "workspaces.layouts", "workspaces.settle"),
            ("display-modes", "display-modes.favourites", "display-modes.minHz"),
        ]
        let features = Dictionary(uniqueKeysWithValues: DeskKit.features().map { ($0.id, $0) })
        let d = Settings.defaults
        for c in cases {
            guard let f = features[c.id] else { XCTFail("no feature \(c.id)"); continue }
            XCTAssertEqual(f.keysKeptOnReset, [c.kept], c.id)
            d.set(Data("state".utf8), forKey: c.kept); d.set(Data("1".utf8), forKey: c.option)
            XCTAssertTrue(f.hasCustomSettings, c.id)
            f.resetSettings()
            XCTAssertNotNil(d.object(forKey: c.kept), "\(c.kept) was lost")
            XCTAssertNil(d.object(forKey: c.option), "\(c.option) was not reset")
            XCTAssertFalse(f.hasCustomSettings, "internal state does not count as a customised option: \(c.id)")
            d.removeObject(forKey: c.kept)
        }
        // Everything else has no internal state to keep.
        for f in features.values where !cases.contains(where: { $0.id == f.id }) { XCTAssertTrue(f.keysKeptOnReset.isEmpty, f.id) }
    }
}

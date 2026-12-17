import XCTest
import CoreGraphics
import QoLCore
@testable import DeskKit

final class SnapTests: XCTestCase {
    // Built-in at the origin, one display above-left with negative coordinates, a portrait one to the right.
    let main = ScreenInfo(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), visible: CGRect(x: 0, y: 30, width: 1920, height: 1000))
    let upper = ScreenInfo(id: 2, frame: CGRect(x: -2560, y: -360, width: 2560, height: 1440), visible: CGRect(x: -2560, y: -330, width: 2560, height: 1410))
    let tall = ScreenInfo(id: 3, frame: CGRect(x: 1920, y: -200, width: 1080, height: 1920), visible: CGRect(x: 1920, y: -200, width: 1080, height: 1920))
    var all: [ScreenInfo] { [main, upper, tall] }

    func testFlipRoundTripsWithNegativeOrigins() {
        // Cocoa frame of a 2560x1440 display sitting 360 below the bottom of a 1080-high primary.
        let cocoa = CGRect(x: 1920, y: -360, width: 2560, height: 1440)
        let ax = SnapMath.flip(cocoa, primaryHeight: 1080)
        XCTAssertEqual(ax, CGRect(x: 1920, y: 0, width: 2560, height: 1440)) // what CGDisplayBounds reports for it
        XCTAssertEqual(SnapMath.flip(ax, primaryHeight: 1080), cocoa)
    }
    func testHalvesTileWithoutGapOrOverlap() {
        for s in all { for gap in [0, 10, 13] as [CGFloat] {
            let e = SnapEngine(gap: gap)
            let l = e.rect(.left, in: s.visible)!, r = e.rect(.right, in: s.visible)!
            XCTAssertEqual(r.minX - l.maxX, gap, accuracy: 1)
            XCTAssertEqual(l.minX, s.visible.minX + gap); XCTAssertEqual(r.maxX, s.visible.maxX - gap)
            XCTAssertEqual(l.minY, s.visible.minY + gap); XCTAssertEqual(l.maxY, s.visible.maxY - gap)
        } }
    }
    func testQuartersAndThirdsStayInside() {
        let e = SnapEngine(gap: 8)
        for s in all { for a in SnapAction.allCases { for step in 0..<3 {
            guard let r = e.rect(a, in: s.visible, step: step, current: CGRect(x: 0, y: 0, width: 5000, height: 5000)) else { continue }
            XCTAssertTrue(s.visible.contains(r), "\(a) \(step) \(r) not in \(s.visible)")
        } } }
        XCTAssertEqual(SnapEngine().rect(.bottomRight, in: upper.visible), CGRect(x: -1280, y: 375, width: 1280, height: 705))
    }
    func testThirdsStackOnPortraitDisplays() {
        let r = SnapEngine().rect(.firstThird, in: tall.visible)!
        XCTAssertEqual(r, CGRect(x: 1920, y: -200, width: 1080, height: 640))
        let w = SnapEngine().rect(.lastTwoThirds, in: main.visible)!
        XCTAssertEqual(w, CGRect(x: 640, y: 30, width: 1280, height: 1000))
    }
    func testCycleSizes() {
        let w = (0..<4).map { SnapEngine().rect(.left, in: main.visible, step: $0)!.width }
        XCTAssertEqual(w, [960, 1280, 640, 960])
        XCTAssertEqual(SnapEngine().rect(.right, in: main.visible, step: 1)!.maxX, 1920)
    }
    func testScreenForWindow() {
        XCTAssertEqual(SnapMath.screen(for: CGRect(x: -300, y: 0, width: 400, height: 300), in: all)?.id, 2)
        XCTAssertEqual(SnapMath.screen(for: CGRect(x: 9000, y: 0, width: 10, height: 10), in: all)?.id, 3, "off-screen windows go to the nearest display")
        XCTAssertNil(SnapMath.screen(for: .zero, in: []))
    }
    func testNeighbourWraps() {
        XCTAssertEqual(SnapMath.neighbour(of: main, in: all, offset: 1)?.id, 3)
        XCTAssertEqual(SnapMath.neighbour(of: tall, in: all, offset: 1)?.id, 2)
        XCTAssertEqual(SnapMath.neighbour(of: upper, in: all, offset: -1)?.id, 3)
        XCTAssertNil(SnapMath.neighbour(of: main, in: [main], offset: 1))
    }
    func testTransferKeepsProportionsAndFits() {
        let r = SnapMath.transfer(CGRect(x: 960, y: 30, width: 960, height: 1000), from: main.visible, to: upper.visible)
        XCTAssertEqual(r, CGRect(x: -1280, y: -330, width: 1280, height: 1410))
        XCTAssertTrue(tall.visible.contains(SnapMath.transfer(CGRect(x: -50, y: -50, width: 3000, height: 3000), from: main.visible, to: tall.visible)))
    }
    func testCorrectionForMinimumSizes() {
        let v = main.visible
        let want = CGRect(x: 1280, y: 30, width: 640, height: 1000), got = CGRect(x: 1280, y: 30, width: 800, height: 1000)
        XCTAssertEqual(SnapMath.corrected(actual: got, wanted: want, visible: v), CGPoint(x: 1120, y: 30))
        XCTAssertNil(SnapMath.corrected(actual: want, wanted: want, visible: v))
        let left = CGRect(x: 0, y: 30, width: 640, height: 1000)
        XCTAssertNil(SnapMath.corrected(actual: CGRect(x: 0, y: 30, width: 800, height: 1000), wanted: left, visible: v))
    }
    func testDropZones() {
        func z(_ x: CGFloat, _ y: CGFloat) -> SnapAction? { SnapEngine.dropZone(CGPoint(x: x, y: y), screens: all)?.0 }
        XCTAssertEqual(z(0, 500), .left); XCTAssertEqual(z(0, 10), .topLeft); XCTAssertEqual(z(1, 1075), .bottomLeft)
        XCTAssertEqual(z(1919, 500), .right); XCTAssertEqual(z(960, 0), .maximize); XCTAssertEqual(z(960, 1079), .centerThird)
        XCTAssertEqual(z(300, 1079), .firstThird); XCTAssertEqual(z(1600, 1079), .lastThird)
        XCTAssertNil(z(960, 500)); XCTAssertNil(z(99999, 0))
        XCTAssertEqual(SnapEngine.dropZone(CGPoint(x: -2560, y: 300), screens: all)?.1.id, 2)
    }
    func testMemory() {
        var m = SnapMemory()
        let start = CGRect(x: 100, y: 100, width: 500, height: 400), half = CGRect(x: 0, y: 30, width: 960, height: 1000)
        XCTAssertEqual(m.step(7, .left, current: start, screen: 1), 0)
        m.record(7, .left, step: 0, before: start, result: half, screen: 1)
        XCTAssertEqual(m.step(7, .left, current: half.offsetBy(dx: 3, dy: 0), screen: 1), 1)
        XCTAssertEqual(m.step(7, .left, current: half, screen: 2), 0)
        XCTAssertEqual(m.step(7, .right, current: half, screen: 1), 0)
        XCTAssertEqual(m.step(7, .maximize, current: half, screen: 1), 0)
        m.record(7, .right, step: 0, before: half, result: half.offsetBy(dx: 960, dy: 0), screen: 1)
        XCTAssertEqual(m.original(7), start, "snapping twice keeps the first size")
        let moved = CGRect(x: 300, y: 300, width: 700, height: 500)
        m.record(7, .left, step: 0, before: moved, result: half, screen: 1)
        XCTAssertEqual(m.original(7), moved, "a hand-moved window restores to where it was moved")
    }
    func testTileLayouts() {
        for l in TileLayout.allCases { for n in 1...13 { for s in all {
            let r = l.rects(n, in: s.visible, gap: 8)
            XCTAssertEqual(r.count, n)
            for x in r { XCTAssertTrue(s.visible.insetBy(dx: -1, dy: -1).contains(x), "\(l) \(n)") }
            guard l != .cascade else { continue }
            for i in r.indices { for j in r.indices where j > i { let o = r[i].intersection(r[j]); XCTAssertTrue(o.isNull || o.width <= 1 || o.height <= 1) } }
        } } }
        XCTAssertEqual(TileLayout.grid.rects(0, in: main.visible), [])
    }
    func testGrabResize() {
        let r = CGRect(x: -500, y: 100, width: 400, height: 300)
        let c = GrabMath.corner(CGPoint(x: -490, y: 110), in: r)
        XCTAssertEqual(c, .init(left: true, top: true))
        XCTAssertEqual(GrabMath.resize(r, corner: c, by: CGSize(width: -50, height: 20)), CGRect(x: -550, y: 120, width: 450, height: 280))
        let small = GrabMath.resize(r, corner: c, by: CGSize(width: 5000, height: 5000))
        XCTAssertEqual(small, CGRect(x: -260, y: 300, width: 160, height: 100), "opposite corner stays put")
    }
    func testModifiersMatchExactly() {
        XCTAssertTrue(ModifierChoice.controlOption.matches([.maskControl, .maskAlternate, .maskShift]))
        XCTAssertFalse(ModifierChoice.controlOption.matches([.maskControl, .maskAlternate, .maskCommand]))
        XCTAssertFalse(ModifierChoice.controlOption.matches(.maskControl))
    }
    func testBorderless() {
        let f = BorderlessMath.frame(display: main.frame, menuBar: 30, titleBar: 28)
        XCTAssertEqual(f, CGRect(x: 0, y: 2, width: 1920, height: 1078))
        XCTAssertEqual(BorderlessMath.visibleTitleBar(actual: f, display: main.frame, menuBar: 30, titleBar: 28), 0)
        XCTAssertEqual(BorderlessMath.visibleTitleBar(actual: f.offsetBy(dx: 0, dy: 28), display: main.frame, menuBar: 30, titleBar: 28), 28)
        XCTAssertEqual(BorderlessMath.frame(display: main.frame, menuBar: 0, titleBar: 28).minY, -28)
    }
}

final class SwitcherTests: XCTestCase {
    func item(_ id: UInt32, _ app: String, _ title: String, pid: pid_t = 1) -> WindowItem { WindowItem(id: id, pid: pid, app: app, bundleID: app, title: title) }
    var items: [WindowItem] { [item(1, "Safari", "News"), item(2, "Mail", "Inbox", pid: 2), item(3, "Notes", "Wishlist", pid: 3), item(4, "Safari", "Maps")] }

    func testStartsOnPreviousWindow() {
        XCTAssertEqual(SwitcherModel(items: items, frontID: 1).selected?.id, 2)
        XCTAssertEqual(SwitcherModel(items: items, frontID: 9).selected?.id, 1, "front window is not listed")
        XCTAssertEqual(SwitcherModel(items: items, backwards: true).selected?.id, 4)
        XCTAssertNil(SwitcherModel(items: []).selected)
    }
    func testMoveWraps() {
        var m = SwitcherModel(items: items, frontID: 1); m.columns = 2
        for _ in 0..<3 { _ = m.handle(.next) }
        XCTAssertEqual(m.selected?.id, 1)
        _ = m.handle(.previous); XCTAssertEqual(m.selected?.id, 4)
        _ = m.handle(.up); XCTAssertEqual(m.selected?.id, 2)
        _ = m.handle(.up); XCTAssertEqual(m.selected?.id, 2)
    }
    func testActionKeysVersusFilter() {
        var m = SwitcherModel(items: items, frontID: 1)
        XCTAssertEqual(m.handle(.character("w"), held: true), .close(2))
        XCTAssertEqual(m.handle(.character("Q"), held: true), .quit(2))
        XCTAssertEqual(m.handle(.character("m"), held: true), .minimize(2))
        XCTAssertEqual(m.handle(.character("/"), held: true), .none)
        XCTAssertEqual(m.handle(.character("m"), held: true), .none)
        XCTAssertEqual(m.visible.map(\.id), [2, 4], "app name first, then title")
        _ = m.handle(.escape); XCTAssertEqual(m.visible.count, 4)
        XCTAssertEqual(m.handle(.escape), .cancel)
        var s = SwitcherModel(items: items, sticky: true)
        XCTAssertEqual(s.handle(.character("w")), .none); XCTAssertEqual(s.visible.map(\.id), [1, 3])
        XCTAssertEqual(s.handle(.character("w"), command: true), .close(1))
    }
    func testFilterWordsAndDiacritics() {
        XCTAssertEqual(SwitcherModel.filter(items, "saf map").map(\.id), [4])
        XCTAssertEqual(SwitcherModel.filter([item(1, "Café", "x")], "cafe").count, 1)
        var m = SwitcherModel(items: items); _ = m.handle(.character("z"), held: true)
        XCTAssertNil(m.selected); XCTAssertEqual(m.handle(.enter), .cancel)
    }
    func testRemoval() {
        var m = SwitcherModel(items: items, frontID: 1)
        m.remove(window: 2); XCTAssertEqual(m.selected?.id, 3)
        m.remove(app: 1); XCTAssertEqual(m.items.map(\.id), [3])
        m.remove(app: 3); XCTAssertNil(m.selected)
    }
    func testCatalogMerge() {
        let apps = [WindowCatalog.AppRef(pid: 1, name: "A", bundleID: "a", hidden: false)]
        let big = CGRect(x: 0, y: 0, width: 500, height: 500)
        let cg = [WindowInfo(id: 1, pid: 1, bounds: big), WindowInfo(id: 2, pid: 1, title: "Other Space", bounds: big, onScreen: false),
                  WindowInfo(id: 3, pid: 1, title: "Closed", bounds: big, onScreen: false), WindowInfo(id: 4, pid: 1, bounds: big, onScreen: false),
                  WindowInfo(id: 5, pid: 1, title: "Palette", bounds: big), WindowInfo(id: 6, pid: 9, title: "Foreign", bounds: big)]
        let ax: [pid_t: [WindowCatalog.AXInfo]] = [1: [.init(id: 1, title: "Doc", minimized: false, standard: true, frame: big), .init(id: 4, title: "Mini", minimized: true, standard: true, frame: big),
                                                        .init(id: 5, title: "Palette", minimized: false, standard: false, frame: big)]]
        let r = WindowCatalog.merge(apps: apps, cg: cg, ax: ax) { $0 != 3 }
        XCTAssertEqual(r.map(\.id), [1, 2, 4])
        XCTAssertEqual(r[0].title, "Doc"); XCTAssertTrue(r[1].otherSpace); XCTAssertTrue(r[2].minimized)
    }
    func testWindowInfoParsing() {
        XCTAssertNil(WindowInfo([:])); XCTAssertNil(WindowInfo(["kCGWindowNumber": 4]))
        let w = WindowInfo(["kCGWindowNumber": 4, "kCGWindowOwnerPID": 7, "kCGWindowBounds": ["X": -5, "Y": 6, "Width": 7, "Height": 8]])
        XCTAssertEqual(w?.bounds, CGRect(x: -5, y: 6, width: 7, height: 8)); XCTAssertEqual(w?.onScreen, false)
    }
    func testTopmost() {
        let a = WindowInfo(id: 1, pid: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100)), b = WindowInfo(id: 2, pid: 2, bounds: CGRect(x: 0, y: 0, width: 500, height: 500))
        let menu = WindowInfo(id: 3, pid: 3, bounds: CGRect(x: 0, y: 0, width: 50, height: 50), layer: 101), overlay = WindowInfo(id: 4, pid: 4, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), layer: 20)
        let l = [overlay, menu, a, b]
        XCTAssertNil(WindowList.topmost(at: CGPoint(x: 10, y: 10), in: l, excluding: 0), "a menu covers it")
        XCTAssertEqual(WindowList.topmost(at: CGPoint(x: 80, y: 80), in: l, excluding: 0)?.id, 1)
        XCTAssertNil(WindowList.topmost(at: CGPoint(x: 80, y: 80), in: l, excluding: 1), "our own window is never a target")
        XCTAssertTrue(WindowList.coversDisplay(pid: 2, windows: [b], displays: [CGRect(x: 0, y: 0, width: 500, height: 500)]))
    }
}

final class WindowLogicTests: XCTestCase {
    func testRedButton() {
        func d(_ exists: Bool = false, sheet: Bool = false, others: Int = 0, hidden: Bool = false, responded: Bool = true, at t: Double = 1.2) -> CloseDecision {
            RedQuitLogic.decide(.init(clickedWindowExists: exists, hasSheet: sheet, otherWindows: others, appHidden: hidden, responded: responded), elapsed: t, delay: 1)
        }
        XCTAssertEqual(d(), .quit); XCTAssertEqual(d(at: 0.4), .wait)
        XCTAssertEqual(d(others: 1), .leave); XCTAssertEqual(d(hidden: true), .leave)
        XCTAssertEqual(d(true, sheet: true, at: 30), .wait); XCTAssertEqual(d(true, sheet: true, at: 500), .leave)
        XCTAssertEqual(d(true, at: 2), .wait); XCTAssertEqual(d(true, at: 4), .leave)
        XCTAssertEqual(d(responded: false), .wait, "a hung app is never quit"); XCTAssertEqual(d(responded: false, at: 500), .leave)
    }
    func testActivationJudge() {
        var j = ActivationJudge()
        XCTAssertFalse(j.isSolicited(at: 100))
        j.note(.click, at: 100); XCTAssertTrue(j.isSolicited(at: 100.5)); XCTAssertFalse(j.isSolicited(at: 102))
        j.note(.confirmKey, at: 200); XCTAssertFalse(j.isSolicited(at: 200.5), "Return in a chat is not a launch")
        j.note(.shortcut, at: 300); j.note(.confirmKey, at: 305); XCTAssertTrue(j.isSolicited(at: 306)); XCTAssertFalse(j.isSolicited(at: 309))
        XCTAssertEqual(ActivationJudge.input(keyCode: 48, flags: .maskCommand), .switcherKey)
        XCTAssertNil(ActivationJudge.input(keyCode: 48, flags: [])); XCTAssertNil(ActivationJudge.input(keyCode: 13, flags: .maskShift))
        XCTAssertEqual(ActivationJudge.input(keyCode: 49, flags: .maskCommand), .shortcut)
        XCTAssertEqual(ActivationJudge.input(keyCode: 124, flags: .maskControl), .switcherKey)
    }
    func testDockHover() {
        var h = DockHover(openDelay: 0.3, closeDelay: 0.3)
        XCTAssertEqual(h.update(icon: "a", inPanel: false, now: 0), .none)
        XCTAssertEqual(h.update(icon: "a", inPanel: false, now: 0.31), .show("a"))
        XCTAssertEqual(h.update(icon: nil, inPanel: false, now: 0.4), .none)
        XCTAssertEqual(h.update(icon: nil, inPanel: true, now: 0.6), .none)
        XCTAssertEqual(h.update(icon: nil, inPanel: false, now: 5), .none)
        XCTAssertEqual(h.update(icon: "b", inPanel: false, now: 5.1), .none)
        XCTAssertEqual(h.update(icon: "b", inPanel: false, now: 5.25), .show("b"))
        XCTAssertEqual(h.update(icon: nil, inPanel: false, now: 6), .none)
        XCTAssertEqual(h.update(icon: nil, inPanel: false, now: 6.4), .hide)
        XCTAssertEqual(h, DockHover(openDelay: 0.3, closeDelay: 0.3), "back to idle") 
    }
    func testDockPlacement() {
        let s = CGRect(x: -1000, y: -500, width: 1000, height: 800), p = CGSize(width: 300, height: 200)
        XCTAssertEqual(DockPlacement.origin(panel: p, icon: CGRect(x: -520, y: -495, width: 40, height: 40), screen: s), CGPoint(x: -650, y: -445))
        XCTAssertEqual(DockPlacement.origin(panel: p, icon: CGRect(x: -995, y: -100, width: 40, height: 40), screen: s), CGPoint(x: -945, y: -180))
        XCTAssertEqual(DockPlacement.origin(panel: p, icon: CGRect(x: -45, y: -100, width: 40, height: 40), screen: s).x, -355)
        XCTAssertEqual(DockPlacement.origin(panel: p, icon: CGRect(x: -990, y: -495, width: 40, height: 40), screen: s).x, -996, "stays on the display")
    }
    func testHoverFocus() {
        var h = HoverFocus(delay: 0.3)
        XCTAssertFalse(h.due(10)); h.mouseMoved(10); XCTAssertFalse(h.due(10.2)); h.mouseMoved(10.2)
        XCTAssertFalse(h.due(10.4)); XCTAssertTrue(h.due(10.5)); XCTAssertFalse(h.due(20))
    }
    func testIdle() {
        var l = IdleLogic()
        let a = IdleLogic.App(pid: 1, bundleID: "a", hidden: false, playing: false), b = IdleLogic.App(pid: 2, bundleID: "b", hidden: false, playing: true)
        let rules = [IdleRule(bundleID: "b", minutes: 1, action: .quit)]
        func due(_ apps: [IdleLogic.App], _ t: Double, front: pid_t? = 9) -> [pid_t] { l.due(apps, front: front, now: t, rules: rules, defaultMinutes: 2).map(\.0.pid) }
        XCTAssertEqual(due([a, b], 0), []); XCTAssertEqual(due([a, b], 100), [], "b plays sound")
        XCTAssertEqual(due([a, b], 121), [1]); XCTAssertEqual(due([a, b], 500), [], "once per idle spell")
        var quiet = b; quiet.playing = false
        XCTAssertEqual(due([a, quiet], 501), [2])
        l.used(1, 600); XCTAssertEqual(due([a], 700), []); XCTAssertEqual(due([a], 721), [1])
        l.used(1, 800); XCTAssertEqual(due([a], 5000, front: 1), [])
        XCTAssertTrue(l.due([a], front: nil, now: 99999, rules: [IdleRule(bundleID: "a", action: .never)], defaultMinutes: 1).isEmpty)
    }
    func testLayoutMatching() {
        func s(_ b: String, _ t: String) -> SavedWindow { SavedWindow(bundleID: b, title: t, display: "d", unit: .zero) }
        func c(_ id: UInt32, _ b: String, _ t: String) -> LayoutMatch.Candidate { .init(id: id, bundleID: b, title: t) }
        let p = LayoutMatch.pair([s("x", "Budget.numbers"), s("x", "Plan"), s("y", "Chat")], [c(1, "x", "Plan — Edited"), c(2, "x", "Budget.numbers"), c(3, "x", "Extra"), c(4, "z", "Chat")])
        XCTAssertEqual(p.map(\.0), [0, 1]); XCTAssertEqual(p.map(\.1.id), [2, 1])
        let v = CGRect(x: -2560, y: -330, width: 2560, height: 1410), r = CGRect(x: -1280, y: -330, width: 1280, height: 705)
        XCTAssertEqual(LayoutMatch.rect(LayoutMatch.unit(r, in: v), in: v), r)
        let l = [SavedLayout(name: "1", displays: ["a", "b"], windows: []), SavedLayout(name: "2", displays: ["a", "b"], windows: []), SavedLayout(name: "3", displays: ["a", "b"], windows: [], automatic: false)]
        XCTAssertEqual(LayoutMatch.automatic(l, displays: ["b", "a"])?.name, "2"); XCTAssertNil(LayoutMatch.automatic(l, displays: ["a"]))
    }
}

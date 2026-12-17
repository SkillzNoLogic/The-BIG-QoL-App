import XCTest
import QoLCore
@testable import NotchKit

@MainActor final class ShellTests: XCTestCase {
    override func setUp() { super.setUp(); Fake.clear() }

    // MARK: Machine
    func run(_ e: [NotchMachine.Event], _ c: NotchMachine.Config = .init()) -> NotchMachine { var m = NotchMachine(); e.forEach { _ = m.handle($0, c) }; return m }

    func testHoverPeeksThenExpandsThenCloses() {
        var m = NotchMachine(); let c = NotchMachine.Config()
        XCTAssertEqual(m.handle(.hoverIn, c), [.cancelTimers, .haptic, .startDwell(0.35)]); XCTAssertEqual(m.phase, .peek)
        XCTAssertEqual(m.handle(.hoverIn, c), [], "repeated enter is ignored")
        XCTAssertEqual(m.handle(.dwell, c), [.haptic]); XCTAssertEqual(m.phase, .expanded)
        XCTAssertEqual(m.handle(.hoverOut, c), [.cancelTimers, .startGrace(0.25)])
        _ = m.handle(.grace, c); XCTAssertEqual(m.phase, .closed)
    }
    func testComingBackCancelsClosing() {
        var m = run([.hoverIn, .dwell, .hoverOut])
        XCTAssertEqual(m.handle(.hoverIn), [.cancelTimers]); _ = m.handle(.grace); XCTAssertEqual(m.phase, .expanded, "a late timer must not close it")
    }
    func testDwellAfterLeavingDoesNothing() { XCTAssertEqual(run([.hoverIn, .hoverOut, .dwell]).phase, .peek) }
    func testHoverOptions() {
        XCTAssertEqual(run([.hoverIn], .init(peekOnHover: false)).phase, .closed)
        XCTAssertEqual(run([.hoverIn, .dwell], .init(peekOnHover: false)).phase, .expanded)
        XCTAssertEqual(run([.hoverIn, .dwell], .init(expandOnHover: false)).phase, .peek)
        XCTAssertEqual(run([.hoverIn, .click], .init(expandOnHover: false)).phase, .expanded)
    }
    func testHotkeyPinsUntilVisited() {
        var m = run([.toggle]); XCTAssertTrue(m.pinned); _ = m.handle(.grace); XCTAssertEqual(m.phase, .expanded)
        _ = m.handle(.hoverIn); _ = m.handle(.hoverOut); _ = m.handle(.grace); XCTAssertEqual(m.phase, .closed)
        XCTAssertEqual(run([.toggle, .toggle]).phase, .closed); XCTAssertEqual(run([.toggle, .clickOutside]).phase, .closed)
        XCTAssertFalse(run([.toggle, .clickOutside]).pinned)
    }
    func testDragging() {
        var m = run([.dragIn]); XCTAssertEqual(m.phase, .expanded); XCTAssertEqual(m.handle(.dragIn), [])
        _ = m.handle(.grace); XCTAssertEqual(m.phase, .expanded, "never closes under a drag")
        XCTAssertEqual(m.handle(.dropped), [.haptic, .startGrace(1.4)]); _ = m.handle(.grace); XCTAssertEqual(m.phase, .closed)
        // Moving between the two windows: out may come after in.
        var n = run([.dragIn, .dragIn, .dragOut]); _ = n.handle(.dragIn); _ = n.handle(.grace); XCTAssertEqual(n.phase, .expanded)
    }
    func testSwipes() { XCTAssertEqual(run([.swipeDown]).phase, .expanded); XCTAssertEqual(run([.swipeDown, .swipeUp]).phase, .closed) }

    // MARK: Geometry
    func testClosedMatchesHousing() {
        let l = NotchLayout(screen: Fake.notched); XCTAssertEqual(l.idleSize(), CGSize(width: 185, height: 32))
        let a = l.activitySize(leading: 24, trailing: 70, detail: nil)
        XCTAssertEqual(a.width, 185 + 2 * 88, "wings are symmetrical"); XCTAssertEqual(l.frame(of: a).midX, Fake.notched.centerX)
        var i = l; i.style = .island; XCTAssertEqual(i.resolvedStyle, .notch)
    }
    func testDisplaysWithoutHousing() {
        XCTAssertEqual(NotchLayout(screen: Fake.external).idleSize().height, 30)
        let s = NotchLayout(screen: Fake.second); XCTAssertEqual(s.idleSize().height, 5)
        XCTAssertEqual(s.canvasFrame.midX, 3200, accuracy: 1); XCTAssertEqual(s.canvasFrame.maxY, 1080)
        XCTAssertTrue(s.contains(CGPoint(x: 3200, y: 1080), size: s.idleSize())); XCTAssertFalse(s.contains(CGPoint(x: 3200, y: 1060), size: s.idleSize()))
        XCTAssertFalse(s.contains(CGPoint(x: 960, y: 1080), size: s.idleSize()), "other display")
        XCTAssertGreaterThanOrEqual(s.sensorFrame(for: CGSize(width: 100, height: 0)).height, 6)
    }
    func testCanvasHoldsEverything() {
        for s in [Fake.notched, Fake.external, Fake.second, ScreenInfo(id: 9, name: "Small", frame: CGRect(x: -800, y: -600, width: 800, height: 600))] { for size in NotchSize.allCases { for st in NotchStyle.allCases {
            let l = NotchLayout(screen: s, style: st, size: size), c = l.canvasFrame
            for e in [l.expandedSize(contentHeight: NotchLayout.pageHeight, width: l.pageWidth), l.expandedSize(contentHeight: 2 * 120 + 10 + 46, width: l.homeWidth(units: 10))] {
                XCTAssertTrue(c.contains(l.frame(of: e)), "\(s.name) \(size) \(st)")
            }
            XCTAssertGreaterThanOrEqual(c.minX, s.frame.minX)
        } } }
    }
    func testShapeStaysInRectAndIsClosed() {
        for sz in [CGSize(width: 200, height: 32), CGSize(width: 132, height: 5), CGSize(width: 660, height: 280), CGSize(width: 3, height: 1)] {
            let r = CGRect(origin: .zero, size: sz), p = NotchShape(shoulder: 12, radius: 30).path(in: r)
            XCTAssertTrue(r.insetBy(dx: -0.01, dy: -0.01).contains(p.boundingRect)); if sz.width > 100 { XCTAssertTrue(p.contains(CGPoint(x: r.midX, y: r.midY))) }
        }
        XCTAssertTrue(NotchShape(shoulder: 5, radius: 5).path(in: .zero).isEmpty)
    }
    func testFullScreenDetection() {
        let d = CGRect(x: 1920, y: -360, width: 2560, height: 1440)
        XCTAssertTrue(isFullScreen(windows: [CGRect(x: 0, y: 0, width: 9, height: 9), d], display: d)); XCTAssertFalse(isFullScreen(windows: [d.offsetBy(dx: 5, dy: 0)], display: d))
    }

    // MARK: Arrangement and grid
    func testArrangement() {
        var a = Arrangement(order: ["c", "gone", "a"], hidden: ["b"]); let all = ["a", "b", "c", "d"]
        XCTAssertEqual(a.sorted(all), ["c", "a", "b", "d"]); XCTAssertEqual(a.visible(all), ["c", "a", "d"])
        a.move("d", before: "c", among: all); XCTAssertEqual(a.visible(all), ["d", "c", "a"])
        a.move("d", before: nil, among: all); XCTAssertEqual(a.visible(all), ["c", "a", "d"]); XCTAssertTrue(a.order.contains("gone"), "keeps the place of a disabled feature")
        a.shift("c", by: 1, among: all); XCTAssertEqual(a.visible(all), ["a", "c", "d"]); a.shift("d", by: -1, among: all); XCTAssertEqual(a.visible(all), ["a", "d", "c"])
        a.shift("a", by: -1, among: all); a.move("zz", before: "a", among: all); XCTAssertEqual(a.visible(all), ["a", "d", "c"])
    }
    func testGrid() {
        XCTAssertEqual(GridPacker.rows(units: [1, 2, 2, 1], columns: 4), [[0, 1, 3], [2]])
        XCTAssertEqual(GridPacker.rows(units: [2, 2], columns: 1), [[0], [1]]); XCTAssertEqual(GridPacker.rows(units: [], columns: 4), [])
        let f = GridPacker.frames(units: [1, 2, 2, 1], columns: 4, width: 630, height: 120, gap: 10)
        XCTAssertEqual(f[0].width, 150); XCTAssertEqual(f[1].width, 310); XCTAssertEqual(f[3].maxX, 630); XCTAssertEqual(f[2].width, 630, "a lone tile fills its row"); XCTAssertEqual(f[2].minY, 130)
    }

    // MARK: Activities and feature
    func testActivityRanking() {
        let l = LiveActivities.shared
        func a(_ id: String, _ k: LiveActivity.Kind) -> LiveActivity { LiveActivity(id: id, kind: k, title: id) { EmptyView() } trailing: { EmptyView() } }
        l.post(a("m", .music)); l.post(a("t1", .timer)); l.post(a("t2", .timer)); l.post(a("h", .hud))
        XCTAssertEqual(l.ranked(hiding: []).map(\.id), ["h", "t2", "t1", "m"]); XCTAssertEqual(l.ranked(hiding: [.hud, .timer]).map(\.id), ["m"])
        l.post(a("t1", .timer)); XCTAssertEqual(l.all.count, 4, "update, not duplicate")
    }
    func testActivityExpires() {
        let l = LiveActivities.shared, e = expectation(description: "gone")
        l.post(ToastActivity.make("x", "bell"), for: 0.05); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { XCTAssertFalse(l.contains("toast")); e.fulfill() }; wait(for: [e], timeout: 2)
    }
    func testBridge() {
        let b = ActivityBridge(); b.start(); defer { b.stop() }
        NotificationCenter.default.post(name: ActivityBridge.name, object: nil, userInfo: ["id": "rec", "title": "Recording", "since": Date()]); XCTAssertTrue(LiveActivities.shared.contains("ext.rec"))
        b.handle(["title": "no id"]); b.handle(["id": "rec", "end": true]); XCTAssertFalse(LiveActivities.shared.contains("ext.rec"))
    }
    func testFeatureFollowsDisplays() throws {
        let f = NotchFeature(); var screens = [Fake.external, Fake.second]; f.screenProvider = { screens }
        try f.start(); XCTAssertEqual(Set(f.controllers.keys), [2, 3]); XCTAssertNotNil(Toast.presenter)
        screens = [Fake.notched]; f.sync(); XCTAssertEqual(Set(f.controllers.keys), [1])
        f.disabledDisplays = [Fake.notched.uuid]; f.sync(); XCTAssertTrue(f.controllers.isEmpty); f.disabledDisplays = []; f.sync()
        let c = try XCTUnwrap(f.controllers[1]); c.send(.open); XCTAssertEqual(c.display.phase, .expanded); c.send(.close); XCTAssertEqual(c.display.phase, .closed)
        f.stop(); XCTAssertTrue(f.controllers.isEmpty); XCTAssertNil(Toast.presenter)
    }
    func testControllersAreReleased() throws {
        weak var w: NotchWindowController?; weak var d: NotchDisplay?
        let f = NotchFeature(); f.screenProvider = { [Fake.external] }
        try autoreleasepool { try f.start(); w = f.controllers[2]; d = w?.display; f.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3)); XCTAssertNil(w); XCTAssertNil(d)
    }
    func testTabFallsBackWhenFeatureStops() {
        let f = NotchFeature(), d = NotchDisplay(feature: f, layout: NotchLayout(screen: Fake.external)); var on = true
        d.widgetSource = { on ? [NotchWidget(id: "p", title: "P", icon: "star", size: .page) { EmptyView() }] : [] }
        d.tab = "p"; XCTAssertNotNil(d.selectedPage); d.stepTab(-1); XCTAssertEqual(d.tab, "home"); d.stepTab(5); XCTAssertEqual(d.tab, "p"); on = false; XCTAssertNil(d.selectedPage)
    }
}
import SwiftUI

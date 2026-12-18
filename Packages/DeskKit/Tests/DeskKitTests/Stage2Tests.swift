import XCTest
import CoreGraphics
import QoLCore
@testable import DeskKit

final class QuitGuardTests: XCTestCase {
    func testClassify() {
        func c(_ s: String?, _ f: CGEventFlags, close: Bool = false, mode: QuitGuard.Mode = .hold) -> String? {
            QuitGuard.classify(chars: s, flags: f, guardClose: close, mode: mode).map { "\($0.key == .quit ? "Q" : "W")\($0.extra ? "+" : "")" }
        }
        XCTAssertEqual(c("q", .maskCommand), "Q"); XCTAssertEqual(c("Q", [.maskCommand, .maskAlphaShift]), "Q", "caps lock does not matter")
        XCTAssertNil(c("w", .maskCommand), "⌘W only when asked"); XCTAssertEqual(c("w", .maskCommand, close: true), "W")
        XCTAssertNil(c("q", [.maskCommand, .maskShift]), "Log Out"); XCTAssertNil(c("q", [.maskCommand, .maskControl]), "Lock Screen")
        XCTAssertNil(c("q", [.maskCommand, .maskAlternate]), "⌥⌘Q is the app's own unless it is the chosen way")
        XCTAssertEqual(c("q", [.maskCommand, .maskAlternate], mode: .modifier), "Q+"); XCTAssertNil(c("q", []), "typing"); XCTAssertNil(c("a", .maskCommand)); XCTAssertNil(c(nil, .maskCommand))
    }
    func testHold() {
        var g = QuitGuard(mode: .hold, delay: 0.6)
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: false, at: 10), .init(consume: true, effect: .holdHint(.quit)))
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: true, at: 10.3), .init(consume: true, effect: .none))
        XCTAssertEqual(g.tick(at: 10.5), .none); XCTAssertEqual(g.tick(at: 10.61), .fire(.quit))
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: true, at: 10.7), .init(consume: true, effect: .none), "never fires twice while held")
        XCTAssertEqual(g.tick(at: 12), .none); XCTAssertEqual(g.release(), .none); XCTAssertEqual(g.phase, .idle)
        // Let go early: nothing happens.
        _ = g.down(.quit, extra: false, isRepeat: false, at: 20); XCTAssertEqual(g.release(), .hide); XCTAssertEqual(g.tick(at: 30), .none)
        // A key repeat past the hold time fires even if the timer is late.
        _ = g.down(.close, extra: false, isRepeat: false, at: 40); XCTAssertEqual(g.down(.close, extra: false, isRepeat: true, at: 40.7).effect, .fire(.close))
        XCTAssertEqual(g.release(), .none)
        // Held since before we were watching: swallowed, never fires.
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: true, at: 50), .init(consume: true, effect: .none)); XCTAssertEqual(g.tick(at: 60), .none)
    }
    func testDoublePress() {
        var g = QuitGuard(mode: .doublePress, delay: 0.5)
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: false, at: 1).effect, .pressAgainHint(.quit))
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: true, at: 1.1).effect, .none, "a repeat is not a second press")
        XCTAssertEqual(g.release(), .none, "letting go between presses is fine")
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: false, at: 1.4), .init(consume: true, effect: .fire(.quit)))
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: false, at: 5).effect, .pressAgainHint(.quit))
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: false, at: 5.6).effect, .pressAgainHint(.quit), "too slow: starts over")
        XCTAssertEqual(g.tick(at: 5.9), .none); XCTAssertEqual(g.tick(at: 6.2), .hide); XCTAssertEqual(g.phase, .idle)
        _ = g.down(.close, extra: false, isRepeat: false, at: 7); XCTAssertEqual(g.down(.quit, extra: false, isRepeat: false, at: 7.1).effect, .pressAgainHint(.quit), "different key")
    }
    func testModifier() {
        var g = QuitGuard(mode: .modifier, delay: 0)
        XCTAssertEqual(g.down(.quit, extra: false, isRepeat: false, at: 0), .init(consume: true, effect: .modifierHint(.quit)))
        XCTAssertEqual(g.down(.quit, extra: true, isRepeat: false, at: 1), .init(consume: true, effect: .fire(.quit)))
        XCTAssertEqual(g.down(.quit, extra: true, isRepeat: true, at: 1.2).effect, .none); XCTAssertEqual(g.tick(at: 9), .none)
    }
}

final class DockClickTests: XCTestCase {
    func testDecide() {
        func d(_ a: DockClickAction = .minimize, clicked: String? = "a", front: String? = "a", hidden: Bool = false, windows: Int = 1, excluded: [String] = []) -> DockClickAction? {
            DockClickLogic.decide(a, clicked: clicked, front: front, frontHidden: hidden, visibleWindows: windows, excluded: excluded)
        }
        XCTAssertEqual(d(), .minimize); XCTAssertEqual(d(.hide), .hide); XCTAssertEqual(d(.cycle, windows: 3), .cycle)
        XCTAssertNil(d(front: "b"), "another app's icon: the Dock switches as usual"); XCTAssertNil(d(clicked: nil), "not an app icon"); XCTAssertNil(d(clicked: "", front: ""))
        XCTAssertNil(d(windows: 0), "nothing open here: the Dock restores a minimized window"); XCTAssertNil(d(.cycle, windows: 1), "nothing to cycle to")
        XCTAssertNil(d(hidden: true)); XCTAssertNil(d(excluded: ["a"]))
    }
    func testIsClick() {
        XCTAssertTrue(DockClickLogic.isClick(down: .zero, up: CGPoint(x: 3, y: 2), duration: 0.2))
        XCTAssertFalse(DockClickLogic.isClick(down: .zero, up: CGPoint(x: 40, y: 0), duration: 0.2), "dragging an icon")
        XCTAssertFalse(DockClickLogic.isClick(down: .zero, up: .zero, duration: 1.5), "long press opens the menu")
    }
}

final class SpaceOrderTests: XCTestCase {
    typealias Store = DockTests.FakeStore
    func testNotSetBefore() {
        let s = Store(), key = "test.\(UUID())", p = PrefRecorder(key, store: s)
        XCTAssertTrue(SpaceOrder.apply(p), "restart the Dock"); XCTAssertEqual(s.d[SpaceOrder.key] as? Bool, false)
        XCTAssertFalse(SpaceOrder.apply(p), "already applied: no second restart")
        let later = PrefRecorder(key, store: s) // after a relaunch
        XCTAssertTrue(SpaceOrder.revert(later)); XCTAssertNil(s.d[SpaceOrder.key], "back to not set, not to true")
        XCTAssertFalse(SpaceOrder.revert(later)); XCTAssertFalse(PrefRecorder(key, store: s).hasChanges)
    }
    func testExplicitlyOn() {
        let s = Store(), p = PrefRecorder("test.\(UUID())", store: s); s.d[SpaceOrder.key] = true
        XCTAssertTrue(SpaceOrder.apply(p)); XCTAssertTrue(SpaceOrder.revert(p)); XCTAssertEqual(s.d[SpaceOrder.key] as? Bool, true)
    }
    func testAlreadyOffIsNotOurs() {
        let s = Store(), p = PrefRecorder("test.\(UUID())", store: s); s.d[SpaceOrder.key] = false
        XCTAssertFalse(SpaceOrder.apply(p), "nothing changed, no restart"); XCTAssertFalse(p.hasChanges)
        XCTAssertFalse(SpaceOrder.revert(p)); XCTAssertEqual(s.d[SpaceOrder.key] as? Bool, false, "the user's own choice stays")
    }
    func testDescribe() {
        XCTAssertTrue(SpaceOrder.describe(false).hasPrefix("Off")); XCTAssertTrue(SpaceOrder.describe(true).hasPrefix("On")); XCTAssertTrue(SpaceOrder.describe(nil).hasPrefix("Not set"))
    }
}

final class BluetoothSleepTests: XCTestCase {
    func testOnlyRestoresWhatItTurnedOff() {
        var f = BluetoothSleepFlow()
        XCTAssertTrue(f.willSleep(isOn: true)); XCTAssertTrue(f.turnedOff); XCTAssertTrue(f.restore(isOn: false)); XCTAssertFalse(f.turnedOff)
        XCTAssertFalse(f.willSleep(isOn: false), "already off: not ours"); XCTAssertFalse(f.restore(isOn: false), "so it stays off after waking")
        XCTAssertFalse(f.willSleep(isOn: nil), "unknown: hands off"); XCTAssertFalse(f.restore(isOn: nil))
        XCTAssertTrue(f.willSleep(isOn: true)); XCTAssertFalse(f.restore(isOn: true), "already back on: leave it"); XCTAssertFalse(f.turnedOff)
        XCTAssertFalse(f.restore(isOn: false), "a second wake does nothing")
    }
    func testDoubleSleepAndRelaunch() throws {
        var f = BluetoothSleepFlow()
        XCTAssertTrue(f.willSleep(isOn: true)); XCTAssertFalse(f.willSleep(isOn: false), "slept again before the wake was handled"); XCTAssertTrue(f.turnedOff)
        // The app quits while asleep: the saved flow still owes a restore.
        let saved = try JSONDecoder().decode(BluetoothSleepFlow.self, from: JSONEncoder().encode(f))
        var g = saved; XCTAssertTrue(g.restore(isOn: false)); XCTAssertEqual(g, BluetoothSleepFlow())
        XCTAssertTrue(f.restore(isOn: nil), "we turned it off and cannot read it: switching on is the safe side")
    }
}

final class GreenFillTests: XCTestCase {
    let t = GreenTarget(pid: 7, window: 3, windowBounds: CGRect(x: 100, y: 100, width: 800, height: 600), button: CGRect(x: 152, y: 106, width: 14, height: 14), fullScreen: false, bundleID: "a")
    var w: WindowInfo { WindowInfo(id: 3, pid: 7, bounds: t.windowBounds) }
    func testIntercept() {
        let p = CGPoint(x: 158, y: 112)
        XCTAssertTrue(GreenFillLogic.intercept(t, at: p, under: w, option: false, excluded: []))
        XCTAssertFalse(GreenFillLogic.intercept(t, at: p, under: w, option: true, excluded: []), "Option keeps macOS's behaviour")
        XCTAssertFalse(GreenFillLogic.intercept(t, at: p, under: w, option: false, excluded: ["a"]), "excluded app")
        XCTAssertTrue(GreenFillLogic.intercept(t, at: p, under: w, option: false, excluded: ["b"]))
        XCTAssertFalse(GreenFillLogic.intercept(t, at: CGPoint(x: 140, y: 112), under: w, option: false, excluded: []), "the yellow button")
        XCTAssertFalse(GreenFillLogic.intercept(nil, at: p, under: w, option: false, excluded: []), "not seen while hovering")
        var full = t; full.fullScreen = true
        XCTAssertFalse(GreenFillLogic.intercept(full, at: p, under: w, option: false, excluded: []), "leaving full screen stays normal")
        var moved = w; moved.bounds.origin.x += 5
        XCTAssertFalse(GreenFillLogic.intercept(t, at: p, under: moved, option: false, excluded: []), "the window moved since")
        XCTAssertFalse(GreenFillLogic.intercept(t, at: p, under: WindowInfo(id: 4, pid: 7, bounds: t.windowBounds), option: false, excluded: []), "another window on top")
        XCTAssertFalse(GreenFillLogic.intercept(t, at: p, under: nil, option: false, excluded: []))
    }
    func testPlan() {
        let v = CGRect(x: 0, y: 25, width: 1440, height: 830), r = CGRect(x: 200, y: 200, width: 600, height: 400)
        let first = GreenFillLogic.plan(current: r, visible: v, previous: nil)
        XCTAssertEqual(first.frame, v); XCTAssertEqual(first.remember, r)
        let second = GreenFillLogic.plan(current: CGRect(x: 0, y: 26, width: 1440, height: 828), visible: v, previous: r)
        XCTAssertEqual(second.frame, r, "click again: back to where it was"); XCTAssertNil(second.remember)
        XCTAssertEqual(GreenFillLogic.plan(current: v, visible: v, previous: nil).frame, v, "already filling and nothing to go back to")
        XCTAssertTrue(GreenFillLogic.fills(v.insetBy(dx: 2, dy: 2), v)); XCTAssertFalse(GreenFillLogic.fills(v.insetBy(dx: 10, dy: 0), v))
    }
}

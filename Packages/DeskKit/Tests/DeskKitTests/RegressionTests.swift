import XCTest
import CoreGraphics
import QoLCore
@testable import DeskKit

/// Bugs found in the pre-release review, one test each.
final class RegressionTests: XCTestCase {
    /// With "also when only the displays sleep", the displays sleep first (we pause the player), then the Mac
    /// sleeps: the second notice sees nothing playing, and used to forget that a resume was owed.
    func testWakeFlowKeepsResumeWhenDisplaysThenMacSleep() {
        var f = WakeFlow()
        XCTAssertEqual(f.willSleep(players: ["com.apple.Safari"], ignored: []), .pause)
        XCTAssertEqual(f.willSleep(players: [], ignored: []), .none, "already paused: nothing to do")
        XCTAssertTrue(f.didWake(at: 1), "the paused video is still owed a resume")
        // Nothing was playing at either notice: still nothing owed.
        var g = WakeFlow()
        _ = g.willSleep(players: [], ignored: []); _ = g.willSleep(players: [], ignored: [])
        XCTAssertFalse(g.didWake(at: 1))
    }

    /// "Include Finder" says Finder can be hidden but is never quit; "Quit" for every idle app used to quit it.
    func testIdleAppsNeverQuitFinder() {
        var l = IdleLogic()
        let finder = IdleLogic.App(pid: 1, bundleID: "com.apple.finder", hidden: false, playing: false)
        let other = IdleLogic.App(pid: 2, bundleID: "com.example.app", hidden: false, playing: false)
        _ = l.due([finder, other], front: 9, now: 0, rules: [], defaultMinutes: 1, defaultAction: .quit)
        let due = l.due([finder, other], front: 9, now: 120, rules: [], defaultMinutes: 1, defaultAction: .quit)
        XCTAssertEqual(due.map(\.0.pid), [1, 2])
        XCTAssertEqual(due.map(\.1), [.hide, .quit])
        // Also with an explicit rule, and an already hidden Finder is left alone.
        var m = IdleLogic()
        let hiddenFinder = IdleLogic.App(pid: 1, bundleID: "com.apple.finder", hidden: true, playing: false)
        let rule = [IdleRule(bundleID: "com.apple.finder", minutes: 1, action: .quit)]
        _ = m.due([hiddenFinder], front: 9, now: 0, rules: rule, defaultMinutes: nil)
        XCTAssertTrue(m.due([hiddenFinder], front: 9, now: 120, rules: rule, defaultMinutes: nil).isEmpty)
    }

    /// Two displays side by side share the edge x = 1920. The first column of the right one used to count as
    /// the right edge of the left one, so a drop there snapped to the wrong display.
    func testDropZoneOnSharedEdgePicksTheDisplayUnderThePointer() {
        let left = ScreenInfo(id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), visible: CGRect(x: 0, y: 30, width: 1920, height: 1050))
        let right = ScreenInfo(id: 2, frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080), visible: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        let z = SnapEngine.dropZone(CGPoint(x: 1920, y: 500), screens: [left, right])
        XCTAssertEqual(z?.0, .left); XCTAssertEqual(z?.1.id, 2)
        let y = SnapEngine.dropZone(CGPoint(x: 1919, y: 500), screens: [left, right])
        XCTAssertEqual(y?.0, .right); XCTAssertEqual(y?.1.id, 1)
        // Negative arrangement: a display to the left of the primary.
        let neg = ScreenInfo(id: 3, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), visible: CGRect(x: -1920, y: 0, width: 1920, height: 1080))
        let n = SnapEngine.dropZone(CGPoint(x: 0, y: 500), screens: [neg, left])
        XCTAssertEqual(n?.0, .left); XCTAssertEqual(n?.1.id, 1)
        // The one-point slack still catches the far bottom/right edge, where no display continues.
        XCTAssertEqual(SnapEngine.dropZone(CGPoint(x: 960, y: 1080), screens: [left])?.1.id, 1)
    }
}

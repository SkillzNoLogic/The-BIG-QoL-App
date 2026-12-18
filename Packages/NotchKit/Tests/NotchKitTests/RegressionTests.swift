import XCTest
import QoLCore
@testable import NotchKit

/// Defects found before release; each test fails without its fix.
@MainActor final class RegressionTests: XCTestCase {
    override func setUp() { super.setUp(); Fake.clear() }
    override func tearDown() { Fake.clear(); super.tearDown() }

    /// Turning "Hide while an app is full screen" off must show a hidden notch at once, not after the next app switch.
    func testTurningOffFullScreenHidingShowsTheNotch() throws {
        let f = NotchFeature(); f.screenProvider = { [Fake.external] }
        f.hideInFullScreen = true
        FeatureRegistry.shared.activate(f); defer { FeatureRegistry.shared.deactivate(f); f.hideInFullScreen = true }
        XCTAssertTrue(f.isRunning)
        let c = try XCTUnwrap(f.controllers[2])
        c.setHidden(true); XCTAssertTrue(c.isHidden)
        f.hideInFullScreen = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(c.isHidden)
    }

    /// A player that quits mid-song must not stay "playing" next to the notch.
    func testPlayerQuittingClearsTheTrack() {
        let f = NowPlayingFeature()
        f.receive(#"{"title":"Song","artist":"Band","bundle":"com.spotify.client","playing":true,"rate":1,"duration":200,"elapsed":10}"#)
        f.refreshActivity(); XCTAssertTrue(LiveActivities.shared.contains("music"))
        f.playerQuit("com.apple.Music"); XCTAssertEqual(f.media.title, "Song", "another app quitting changes nothing")
        f.playerQuit("com.spotify.client")
        XCTAssertTrue(f.media.title.isEmpty); XCTAssertFalse(f.media.playing); XCTAssertFalse(LiveActivities.shared.contains("music"))
    }

    /// Changing the refresh interval (every step of a slider) must not fetch each time.
    func testRefresherCanChangeIntervalWithoutRunning() {
        let r = Refresher(); var runs = 0
        r.start(every: 3600, runNow: false) { runs += 1 }; XCTAssertEqual(runs, 0)
        r.start(every: 3600) { runs += 1 }; XCTAssertEqual(runs, 1)
        r.stop()
    }
}

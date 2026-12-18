import XCTest
import Carbon.HIToolbox
@testable import QoLCore
@testable import InputKit

/// Click Filter, Key Debounce, Trackpad Edge Gestures and Music App Blocker.
@MainActor final class FilterTests: XCTestCase {
    var posted: [CGEvent] = []
    override func setUp() async throws { await MainActor.run { posted = []; Post.sink = { self.posted.append($0) } } }
    override func tearDown() async throws { await MainActor.run { Post.sink = nil } }

    func mouse(_ t: CGEventType, _ b: CGMouseButton = .left, n: Int64? = nil) -> CGEvent {
        let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: .zero, mouseButton: b)!
        e.flags = []; if let n { e.setIntegerValueField(.mouseEventButtonNumber, value: n) }; return e
    }
    func key(_ k: Int, _ down: Bool, repeat r: Bool = false) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(k), keyDown: down)!
        e.flags = []; if r { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }; return e
    }

    // MARK: event clock
    func testEventClock() {
        // Ticks of 125/3 ns (Apple silicon): a recent tick count is converted, a nanosecond count is taken as is.
        let mach: UInt64 = 1_000_000_000_000, ns = mach * 125 / 3
        XCTAssertEqual(EventClock.seconds(timestamp: mach - 24_000_000, machNow: mach, numer: 125, denom: 3, uptime: 0), Double(mach) * 125 / 3 / 1e9 - 1, accuracy: 0.001)
        XCTAssertEqual(EventClock.seconds(timestamp: ns, machNow: mach, numer: 125, denom: 3, uptime: 0), Double(ns) / 1e9, accuracy: 0.001)
        XCTAssertEqual(EventClock.seconds(timestamp: 5_000_000_000, machNow: 6_000_000_000, numer: 1, denom: 1, uptime: 0), 5, accuracy: 1e-9)
        XCTAssertEqual(EventClock.seconds(timestamp: 0, machNow: mach, numer: 125, denom: 3, uptime: 42), 42, "no timestamp: now")
    }

    // MARK: bounce filter
    func testClickBounceDroppedWithItsRelease() {
        var f = BounceFilter(reference: .release); let w = 0.040
        XCTAssertFalse(f.press(0, at: 1.000, window: w)); XCTAssertFalse(f.release(0, at: 1.080))
        XCTAssertTrue(f.press(0, at: 1.100, window: w), "20 ms after the release: a bounce")
        XCTAssertTrue(f.isSwallowing(0)); XCTAssertTrue(f.release(0, at: 1.110), "its release goes too"); XCTAssertFalse(f.isSwallowing(0))
        XCTAssertTrue(f.press(0, at: 1.130, window: w), "a train of bounces is measured from the last release")
        XCTAssertTrue(f.release(0, at: 1.135))
        XCTAssertFalse(f.press(0, at: 1.300, window: w), "the next real click passes"); XCTAssertFalse(f.release(0, at: 1.380))
        XCTAssertEqual(f.dropped, 2)
    }
    func testRealDoubleClickPasses() {
        var f = BounceFilter(reference: .release)
        // A fast real double-click: 70 ms press, 90 ms gap.
        XCTAssertFalse(f.press(0, at: 0, window: 0.040)); XCTAssertFalse(f.release(0, at: 0.070))
        XCTAssertFalse(f.press(0, at: 0.160, window: 0.040)); XCTAssertFalse(f.release(0, at: 0.230))
        XCTAssertFalse(f.press(0, at: 0.300, window: 0.040), "triple click too")
        XCTAssertEqual(f.dropped, 0)
    }
    func testButtonsAreSeparateAndWindowZeroIsOff() {
        var f = BounceFilter(reference: .release)
        _ = f.press(0, at: 0, window: 0.04); _ = f.release(0, at: 0.05)
        XCTAssertFalse(f.press(1, at: 0.06, window: 0.04), "another button")
        XCTAssertFalse(f.press(0, at: 0.06, window: 0), "off for this button")
    }
    func testLeaveAloneAskedOnlyWhenDropping() {
        var f = BounceFilter(reference: .release); var asked = 0
        func allowed() -> Bool { asked += 1; return false }
        XCTAssertFalse(f.press(0, at: 0, window: 0.04, allowed: allowed())); XCTAssertEqual(asked, 0)
        _ = f.release(0, at: 0.05)
        XCTAssertFalse(f.press(0, at: 0.06, window: 0.04, allowed: allowed()), "in an app left alone"); XCTAssertEqual(asked, 1)
        XCTAssertFalse(f.release(0, at: 0.07), "its release passes as well")
    }
    func testPressWithoutReleaseNeverSticksAKey() {
        var f = BounceFilter(reference: .press)
        XCTAssertFalse(f.press(7, at: 0, window: 0.04))
        XCTAssertTrue(f.press(7, at: 0.01, window: 0.04), "second press while still down")
        XCTAssertFalse(f.isSwallowing(7)); XCTAssertFalse(f.release(7, at: 0.1), "the real release still reaches the app")
    }
    func testClockGoingBackwardsDropsNothing() {
        var f = BounceFilter(reference: .release)
        _ = f.press(0, at: 5, window: 0.04); _ = f.release(0, at: 5.05)
        XCTAssertFalse(f.press(0, at: 4, window: 0.04))
    }

    // MARK: click filter feature
    func testClickFilterFeature() {
        let f = ClickFilter(); f.windows = [40, 40, 40, 0, 40]; var t = 0.0
        f.clock = { _ in t }; f.leaveAlone = { false }
        func send(_ type: CGEventType, _ b: CGMouseButton = .left, n: Int64? = nil, at time: Double) -> EventHub.Verdict { t = time; return f.handle(type, mouse(type, b, n: n)) }
        XCTAssertEqual(send(.leftMouseDown, at: 1.000), .pass); XCTAssertEqual(send(.leftMouseUp, at: 1.080), .pass)
        XCTAssertEqual(send(.leftMouseDown, at: 1.100), .consume); XCTAssertEqual(send(.leftMouseDragged, at: 1.105), .consume); XCTAssertEqual(send(.leftMouseUp, at: 1.110), .consume)
        XCTAssertEqual(send(.leftMouseDown, at: 1.250), .pass, "real double-click"); XCTAssertEqual(send(.leftMouseDragged, at: 1.260), .pass); XCTAssertEqual(send(.leftMouseUp, at: 1.300), .pass)
        XCTAssertEqual(send(.rightMouseDown, .right, at: 2.000), .pass); XCTAssertEqual(send(.rightMouseUp, .right, at: 2.050), .pass); XCTAssertEqual(send(.rightMouseDown, .right, at: 2.060), .consume)
        XCTAssertEqual(send(.rightMouseUp, .right, at: 2.065), .consume)
        XCTAssertEqual(send(.otherMouseDown, .center, n: 3, at: 3.000), .pass); XCTAssertEqual(send(.otherMouseUp, .center, n: 3, at: 3.050), .pass)
        XCTAssertEqual(send(.otherMouseDown, .center, n: 3, at: 3.060), .pass, "button 4 is off")
        _ = send(.otherMouseUp, .center, n: 3, at: 3.07)
        XCTAssertEqual(send(.otherMouseDown, .center, n: 4, at: 4.000), .pass); XCTAssertEqual(send(.otherMouseUp, .center, n: 4, at: 4.050), .pass)
        XCTAssertEqual(send(.otherMouseDown, .center, n: 4, at: 4.060), .consume)
        XCTAssertEqual(f.dropped, 3)
        f.leaveAlone = { true }
        XCTAssertEqual(send(.otherMouseUp, .center, n: 4, at: 4.07), .consume, "already dropped press keeps its release")
        XCTAssertEqual(send(.otherMouseDown, .center, n: 4, at: 4.08), .pass, "left alone"); XCTAssertEqual(send(.otherMouseUp, .center, n: 4, at: 4.2), .pass)
        XCTAssertEqual(f.window(for: 9), 0); XCTAssertEqual(f.window(for: 0), 0.04, accuracy: 1e-9)
        f.windows = [40, 40, 40, 40, 40]
    }

    // MARK: key debounce
    func testKeyDebounce() {
        let f = KeyDebounce(); f.windowMs = 40; f.exceptions = [kVK_ANSI_L]; var t = 0.0; f.clock = { _ in t }
        func send(_ k: Int, _ down: Bool, repeat r: Bool = false, at time: Double) -> EventHub.Verdict { t = time; return f.handle(down ? .keyDown : .keyUp, key(k, down, repeat: r)) }
        XCTAssertEqual(send(kVK_ANSI_E, true, at: 1.000), .pass); XCTAssertEqual(send(kVK_ANSI_E, false, at: 1.010), .pass)
        XCTAssertEqual(send(kVK_ANSI_E, true, at: 1.025), .consume, "chatter"); XCTAssertEqual(send(kVK_ANSI_E, false, at: 1.030), .consume)
        XCTAssertEqual(send(kVK_ANSI_E, true, at: 1.120), .pass, "a fast real double letter"); XCTAssertEqual(send(kVK_ANSI_E, false, at: 1.180), .pass)
        // Held: autorepeat is never filtered, however fast it is.
        XCTAssertEqual(send(kVK_ANSI_A, true, at: 2.000), .pass)
        for i in 1...5 { XCTAssertEqual(send(kVK_ANSI_A, true, repeat: true, at: 2.4 + Double(i) * 0.03), .pass) }
        XCTAssertEqual(send(kVK_ANSI_A, false, at: 2.6), .pass)
        // Different keys in quick succession are typing, not chatter.
        XCTAssertEqual(send(kVK_ANSI_S, true, at: 3.000), .pass); XCTAssertEqual(send(kVK_ANSI_D, true, at: 3.005), .pass)
        // Exceptions.
        XCTAssertEqual(send(kVK_ANSI_L, true, at: 4.000), .pass); XCTAssertEqual(send(kVK_ANSI_L, false, at: 4.005), .pass); XCTAssertEqual(send(kVK_ANSI_L, true, at: 4.010), .pass)
        // Modifiers are never touched.
        XCTAssertEqual(send(kVK_Shift, true, at: 5.000), .pass); XCTAssertEqual(send(kVK_Shift, false, at: 5.005), .pass); XCTAssertEqual(send(kVK_Shift, true, at: 5.010), .pass)
        // Repeats of a dropped press go with it.
        XCTAssertEqual(send(kVK_ANSI_B, true, at: 6.000), .pass); XCTAssertEqual(send(kVK_ANSI_B, false, at: 6.010), .pass)
        XCTAssertEqual(send(kVK_ANSI_B, true, at: 6.020), .consume); XCTAssertEqual(send(kVK_ANSI_B, true, repeat: true, at: 6.5), .consume); XCTAssertEqual(send(kVK_ANSI_B, false, at: 6.6), .consume)
        XCTAssertEqual(f.dropped, 2)
        // Learning a new exception swallows the key that was pressed.
        f.learning = true; XCTAssertEqual(send(kVK_ANSI_Q, true, at: 7), .consume); XCTAssertFalse(f.learning); XCTAssertTrue(f.exceptions.contains(kVK_ANSI_Q))
        f.exceptions = []; f.windowMs = 40
    }

    // MARK: edge gestures
    func testEdgeZones() {
        let a = 0.62, z = 0.08
        XCTAssertEqual(EdgeSwipeRecognizer.edge(x: 0.5, y: 0.98, zone: z, aspect: a), .top)
        XCTAssertEqual(EdgeSwipeRecognizer.edge(x: 0.5, y: 0.02, zone: z, aspect: a), .bottom)
        XCTAssertEqual(EdgeSwipeRecognizer.edge(x: 0.03, y: 0.5, zone: z, aspect: a), .left)
        XCTAssertEqual(EdgeSwipeRecognizer.edge(x: 0.97, y: 0.5, zone: z, aspect: a), .right)
        XCTAssertNil(EdgeSwipeRecognizer.edge(x: 0.5, y: 0.5, zone: z, aspect: a), "middle")
        XCTAssertNil(EdgeSwipeRecognizer.edge(x: 0.02, y: 0.98, zone: z, aspect: a), "corner")
        // The strip has the same physical width on every side: 0.08 of the width is 0.129 of the height at this aspect.
        XCTAssertEqual(EdgeSwipeRecognizer.edge(x: 0.5, y: 0.88, zone: z, aspect: a), .top)
        XCTAssertNil(EdgeSwipeRecognizer.edge(x: 0.5, y: 0.86, zone: z, aspect: a))
        XCTAssertNil(EdgeSwipeRecognizer.edge(x: 0.09, y: 0.5, zone: z, aspect: a))
        let d = EdgeSwipeRecognizer.distances(x: 0.25, y: 0.5, aspect: 0.5)
        XCTAssertEqual(d[.left], 0.25); XCTAssertEqual(d[.right], 0.75); XCTAssertEqual(d[.top], 0.25); XCTAssertEqual(d[.bottom], 0.25)
    }
    func testEdgeSlideSteps() {
        var r = EdgeSwipeRecognizer(config: .init(zone: 0.08, leave: 0.14, step: 0.05, aspect: 0.62))
        XCTAssertNil(r.feed([Touch(id: 1, x: 0.30, y: 0.98)]))
        XCTAssertNil(r.feed([Touch(id: 1, x: 0.34, y: 0.97)]), "less than a step")
        XCTAssertEqual(r.feed([Touch(id: 1, x: 0.36, y: 0.97)]), EdgeStep(edge: .top, count: 1))
        XCTAssertEqual(r.feed([Touch(id: 1, x: 0.47, y: 0.96)]), EdgeStep(edge: .top, count: 2), "fast: two steps, remainder kept")
        XCTAssertEqual(r.feed([Touch(id: 1, x: 0.40, y: 0.96)]), EdgeStep(edge: .top, count: -1), "back the other way")
        XCTAssertNil(r.feed([Touch(id: 1, x: 0.10, y: 0.60)]), "left the strip"); XCTAssertNil(r.feed([Touch(id: 1, x: 0.90, y: 0.97)]), "stays ended until lifted")
        XCTAssertNil(r.feed([]))
        // Right edge: upwards is positive, measured in width units.
        XCTAssertNil(r.feed([Touch(id: 2, x: 0.97, y: 0.30)]))
        XCTAssertEqual(r.feed([Touch(id: 2, x: 0.97, y: 0.30 + 0.051 / 0.62)]), EdgeStep(edge: .right, count: 1))
        XCTAssertNil(r.feed([]))
        // Starting in the middle, with two fingers, or adding a finger: nothing.
        XCTAssertNil(r.feed([Touch(id: 3, x: 0.5, y: 0.5)])); XCTAssertNil(r.feed([Touch(id: 3, x: 0.5, y: 0.98)])); XCTAssertNil(r.feed([Touch(id: 3, x: 0.9, y: 0.98)])); _ = r.feed([])
        XCTAssertNil(r.feed([Touch(id: 4, x: 0.3, y: 0.98), Touch(id: 5, x: 0.5, y: 0.5)])); XCTAssertNil(r.feed([Touch(id: 4, x: 0.6, y: 0.98)])); _ = r.feed([])
        XCTAssertNil(r.feed([Touch(id: 6, x: 0.3, y: 0.98)])); XCTAssertNil(r.feed([Touch(id: 6, x: 0.3, y: 0.98), Touch(id: 7, x: 0.5, y: 0.5)])); XCTAssertNil(r.feed([Touch(id: 6, x: 0.6, y: 0.98)])); _ = r.feed([])
        // Edges without an action are ignored.
        r.config.edges = [.right]
        XCTAssertNil(r.feed([Touch(id: 8, x: 0.3, y: 0.98)])); XCTAssertNil(r.feed([Touch(id: 8, x: 0.6, y: 0.98)]))
    }
    func testEdgeActionsPostKeys() throws {
        let f = EdgeGestures(); let saved = f.actions
        f.actions = EdgeActions(); f.fine = false
        f.handle(EdgeStep(edge: .right, count: 2)); f.handle(EdgeStep(edge: .top, count: -1)); f.handle(EdgeStep(edge: .left, count: 3))
        let keys = posted.compactMap { MediaKey.decode($0) }
        XCTAssertEqual(keys.map(\.key), [MediaKey.soundUp, MediaKey.soundUp, MediaKey.soundUp, MediaKey.soundUp, MediaKey.brightnessDown, MediaKey.brightnessDown])
        XCTAssertEqual(keys.map(\.down), [true, false, true, false, true, false])
        XCTAssertTrue(posted.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == EventHub.syntheticTag })
        posted = []; f.handle(EdgeStep(edge: .right, count: 50)); XCTAssertEqual(posted.count, 2 * EdgeGestures.maxStepsPerFrame, "a flick is capped")
        XCTAssertEqual(f.requiredPermissions, [.accessibility])
        f.actions = EdgeActions(top: .none, bottom: .none, left: .custom(increase: .url("example.com"), decrease: .none), right: .none)
        XCTAssertEqual(f.requiredPermissions, [])
        XCTAssertEqual(try JSONDecoder().decode(EdgeActions.self, from: JSONEncoder().encode(f.actions)), f.actions)
        f.actions = saved
    }

    // MARK: music blocker
    func testMediaKeyDecode() {
        XCTAssertEqual(MediaKey.decode(subtype: 8, data1: MediaKey.data1(MediaKey.play, down: true)), .init(key: MediaKey.play, down: true, isRepeat: false))
        XCTAssertEqual(MediaKey.decode(subtype: 8, data1: MediaKey.data1(MediaKey.play, down: false) | 1), .init(key: MediaKey.play, down: false, isRepeat: true))
        XCTAssertNil(MediaKey.decode(subtype: 7, data1: MediaKey.data1(MediaKey.play, down: true)), "mouse button state, not a key")
        XCTAssertNil(MediaKey.decode(subtype: 8, data1: 16 << 16), "no key state")
    }
    func testMusicLaunchRule() {
        var g = MusicLaunchGuard()
        XCTAssertFalse(g.launched(MusicLaunchGuard.musicID, at: 1), "no Play press: the user opened it")
        g.playPressed(at: 10, musicRunning: false)
        XCTAssertFalse(g.launched("com.spotify.client", at: 10.5), "another app")
        XCTAssertTrue(g.launched(MusicLaunchGuard.musicID, at: 11.2))
        XCTAssertFalse(g.launched(MusicLaunchGuard.musicID, at: 11.5), "one launch per press")
        g.playPressed(at: 20, musicRunning: false); XCTAssertFalse(g.launched(MusicLaunchGuard.musicID, at: 22.5), "too late")
        g.playPressed(at: 30, musicRunning: true); XCTAssertFalse(g.launched(MusicLaunchGuard.musicID, at: 30.5), "Music was running: it was quit and reopened by hand")
        g.playPressed(at: 40, musicRunning: false); g.userInput(at: 40.6); XCTAssertFalse(g.launched(MusicLaunchGuard.musicID, at: 41), "clicked the Dock or typed in Spotlight")
        g.userInput(at: 49); g.playPressed(at: 50, musicRunning: false); XCTAssertTrue(g.launched(MusicLaunchGuard.musicID, at: 50.4), "input before the press does not count")
        g.playPressed(at: 60, musicRunning: false); XCTAssertFalse(g.launched(MusicLaunchGuard.musicID, at: 59), "clock went backwards")
    }
    func testMusicBlockerFeature() {
        let f = MusicBlocker(); var t = 0.0, running = false
        f.now = { t }; f.isMusicRunning = { running }; f.notify = false; f.forwardTo = nil
        func media(_ key: Int32, down: Bool = true) -> CGEvent {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                               subtype: 8, data1: MediaKey.data1(key, down: down), data2: -1)!.cgEvent!
        }
        let music = MusicLaunchGuard.musicID
        XCTAssertFalse(f.decide(music), "opened by hand")
        t = 1; f.handle(MediaKey.eventType, media(MediaKey.play)); t = 1.4; XCTAssertTrue(f.decide(music)); XCTAssertEqual(f.blocked, 1)
        t = 2; f.handle(MediaKey.eventType, media(MediaKey.play, down: false)); t = 2.1; XCTAssertFalse(f.decide(music), "a release is not a press")
        t = 3; f.handle(MediaKey.eventType, media(MediaKey.next)); t = 3.1; XCTAssertFalse(f.decide(music), "only Play")
        t = 4; f.handle(MediaKey.eventType, media(MediaKey.play)); t = 4.3; f.handle(.leftMouseDown, mouse(.leftMouseDown)); t = 4.6; XCTAssertFalse(f.decide(music), "clicked the Dock")
        t = 5; f.handle(MediaKey.eventType, media(MediaKey.play)); t = 5.2; f.handle(.keyDown, key(kVK_Return, true)); t = 5.5; XCTAssertFalse(f.decide(music), "Return in Spotlight")
        running = true; t = 6; f.handle(MediaKey.eventType, media(MediaKey.play)); t = 6.5; XCTAssertFalse(f.decide(music), "it was running")
        XCTAssertEqual(f.blocked, 1); f.notify = true
    }
}

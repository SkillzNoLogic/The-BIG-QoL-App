import XCTest
import Carbon.HIToolbox
@testable import QoLCore
@testable import InputKit

/// The options added to every feature: their logic, that they keep today's behaviour by default, and their keys.
@MainActor final class CustomiseTests: XCTestCase {
    var posted: [CGEvent] = []
    var feedback: [String] = []
    override func setUp() async throws {
        await MainActor.run { posted = []; feedback = []; Post.sink = { self.posted.append($0) }; Feedback.sink = { self.feedback.append($0) } }
    }
    override func tearDown() async throws {
        await MainActor.run {
            Post.sink = nil; Feedback.sink = nil
            for f in InputKit.features() { Settings.reset(prefix: f.id + ".") }
        }
    }
    func mouse(_ t: CGEventType, _ b: CGMouseButton = .left, n: Int64? = nil, flags: CGEventFlags = []) -> CGEvent {
        let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: .zero, mouseButton: b)!
        if let n { e.setIntegerValueField(.mouseEventButtonNumber, value: n) }; e.flags = flags; return e
    }
    func key(_ k: Int, _ down: Bool, flags: CGEventFlags = []) -> CGEvent { let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(k), keyDown: down)!; e.flags = flags; return e }
    /// Flags cleared: an event made here picks up whatever modifiers are physically held while the tests run.
    func wheel(_ y: Int32, _ x: Int32 = 0) -> CGEvent { let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)!; e.flags = []; return e }

    // MARK: rules every page relies on

    /// "Reset to defaults" removes keys by prefix, so every setting must start with its feature's id.
    func testEverySettingKeyHasTheFeaturePrefix() {
        var all: [String] = []
        for f in InputKit.features() {
            let keys = Self.settingKeys(f)
            XCTAssertFalse(keys.isEmpty, "\(f.id) has settings")
            for k in keys { XCTAssertTrue(k.hasPrefix(f.id + "."), "\(f.id): \(k)") }
            all += keys
        }
        XCTAssertEqual(Set(all).count, all.count, "keys are unique")
    }
    /// At least three settings per feature, so every page has something to customise.
    func testEveryFeatureIsCustomisable() {
        for f in InputKit.features() { XCTAssertGreaterThanOrEqual(Self.settingKeys(f).count, 3, f.id); XCTAssertNotNil(f.settingsView, f.id) }
    }
    /// A fresh feature reports no customised settings: the new options only exist once changed.
    func testDefaultsAreNotStored() {
        for f in InputKit.features() { Settings.reset(prefix: f.id + ".") }
        for f in InputKit.features() { XCTAssertFalse(f.hasCustomSettings, f.id) }
    }
    /// Internal state (originals to restore, remembered records, user data) survives "Reset to defaults"; options do not.
    func testResetKeepsInternalState() {
        let expected: [String: Set<String>] = ["mouse-accel": ["mouse-accel.saved"], "mic-mute": ["mic-mute.saved"], "audio-switcher": ["audio-switcher.names"],
                                               "instant-screenshots": ["instant-screenshots.saved"], "screenshot-tool": ["screenshot-tool.last"], "color-picker": ["color-picker.history"]]
        for f in InputKit.features() {
            XCTAssertEqual(f.keysKeptOnReset, expected[f.id] ?? [], f.id)
            for k in f.keysKeptOnReset { XCTAssertTrue(Self.settingKeys(f).contains(k), "\(f.id): \(k) is one of its settings") }
        }
        let m = MicMute(); Settings.save(["uid": MicMuter.Saved(muted: false)], "mic-mute.saved"); m.indicatorSize = 50
        XCTAssertTrue(m.hasCustomSettings); m.resetSettings()
        XCTAssertFalse(m.hasCustomSettings, "kept state is not a customisation"); XCTAssertEqual(m.indicatorSize, 34)
        XCTAssertEqual(Settings.load("mic-mute.saved", as: [String: MicMuter.Saved].self)?["uid"], MicMuter.Saved(muted: false), "what to restore survives")
        let c = ColorPickerTool(); c.history = [.red]; c.uppercase = false; c.resetSettings()
        XCTAssertTrue(c.uppercase); XCTAssertEqual(c.history, [.red], "picked colours survive")
        Settings.defaults.removeObject(forKey: "mic-mute.saved"); c.history = []
    }
    static func settingKeys(_ f: Feature) -> [String] {
        var out: [String] = [], m: Mirror? = Mirror(reflecting: f)
        while let mirror = m {
            for c in mirror.children {
                guard String(describing: type(of: c.value)).hasPrefix("Setting<") else { continue }
                if let k = Mirror(reflecting: c.value).children.first(where: { $0.label == "key" })?.value as? String { out.append(k) }
            }
            m = mirror.superclassMirror
        }
        return out
    }

    // MARK: shared pieces

    func testAppFilter() {
        var f = AppFilter()
        XCTAssertFalse(f.isActive); XCTAssertTrue(f.allows("x")); XCTAssertTrue(f.allows(nil)); XCTAssertTrue(f.allowsFrontmost())
        f.mode = .except; XCTAssertFalse(f.isActive, "an empty exception list checks nothing"); f.apps = ["game"]
        XCTAssertTrue(f.isActive); XCTAssertFalse(f.allows("game")); XCTAssertTrue(f.allows("notes")); XCTAssertTrue(f.allows(nil))
        f.mode = .only; XCTAssertTrue(f.allows("game")); XCTAssertFalse(f.allows("notes")); XCTAssertFalse(f.allows(nil))
        f.apps = []; XCTAssertTrue(f.isActive); XCTAssertFalse(f.allows("game"), "only, with no app, is nowhere")
        XCTAssertEqual(try JSONDecoder().decode(AppFilter.self, from: JSONEncoder().encode(AppFilter(mode: .only, apps: ["a"]))), AppFilter(mode: .only, apps: ["a"]))
    }
    func testScreenSpots() {
        let v = CGRect(x: 0, y: 0, width: 1000, height: 800), s = CGSize(width: 100, height: 50)
        XCTAssertEqual(ScreenSpot.bottomRight.origin(s, in: v), CGPoint(x: 880, y: 20), "the screenshot preview's old corner")
        XCTAssertEqual(ScreenSpot.bottom.origin(s, in: v, top: 20, bottom: 40), CGPoint(x: 450, y: 40), "Show Keys' old bottom position")
        XCTAssertEqual(ScreenSpot.top.origin(s, in: v, top: 20, bottom: 40), CGPoint(x: 450, y: 730), "Show Keys' old top position")
        XCTAssertEqual(ScreenSpot.topRight.origin(CGSize(width: 34, height: 34), in: v, side: 12, top: 8, bottom: 8), CGPoint(x: 1000 - 46, y: 800 - 42), "the mic indicator's old place")
        XCTAssertEqual(ScreenSpot.topLeft.origin(s, in: v.offsetBy(dx: -1000, dy: 0)), CGPoint(x: -980, y: 730), "displays left of the main one")
        XCTAssertEqual(ScreenSpot.bottomLeft.origin(s, in: v).x, 20); XCTAssertTrue(ScreenSpot.topLeft.isTop); XCTAssertFalse(ScreenSpot.bottom.isTop)
        XCTAssertEqual(ScreenSpot(rawValue: "top"), .top); XCTAssertEqual(ScreenSpot(rawValue: "bottom"), .bottom)
    }
    func testFeedbackGoesToTheSinkOnly() {
        Feedback.play(.none); Feedback.haptic(false); Feedback.toast(false, "x", icon: "x"); XCTAssertEqual(feedback, [])
        Feedback.play(.tink); Feedback.haptic(true); Feedback.toast(true, "Hi", icon: "x"); Feedback.later(sound: .pop, toast: "Later")
        XCTAssertEqual(feedback, ["sound:tink", "haptic", "toast:Hi", "sound:pop", "toast:Later"])
        XCTAssertEqual(FeedbackSound.sosumi.title, "Sosumi"); XCTAssertEqual(FeedbackSound.none.title, "None")
    }

    // MARK: scrolling

    func testScrollSpeedAndPauseKey() {
        var d = ScrollDelta(lineY: 2, pointY: 20, fixedY: 2); d.scale(1); XCTAssertEqual(d, ScrollDelta(lineY: 2, pointY: 20, fixedY: 2))
        d.scale(2); XCTAssertEqual(d, ScrollDelta(lineY: 4, pointY: 40, fixedY: 4))
        d = ScrollDelta(lineY: -1, pointY: -10, fixedY: -0.1); d.scale(0.25); XCTAssertEqual(d.lineY, -1, "a notch never rounds to nothing"); XCTAssertEqual(d.fixedY, -0.025, accuracy: 1e-9)
        let f = ScrollReverser(); f.mouseVertical = false
        let plain = wheel(3), before = ScrollDelta(plain); f.handle(plain); XCTAssertEqual(ScrollDelta(plain), before, "defaults leave a wheel alone")
        f.mouseSpeed = 2; let e = wheel(3); f.handle(e); XCTAssertEqual(ScrollDelta(e).lineY, 6)
        f.mouseVertical = true; f.pauseKey = .option
        let held = wheel(3); held.flags = .maskAlternate; let b = ScrollDelta(held); f.handle(held); XCTAssertEqual(ScrollDelta(held), b, "paused while ⌥ is held")
    }
    func testWheelAcceleration() {
        var a = WheelAcceleration()
        XCTAssertEqual(a.factor(at: 0), 1); XCTAssertEqual(a.factor(at: 0.05), 1, "off by default")
        a = WheelAcceleration(amount: 1)
        XCTAssertEqual(a.factor(at: 1), 1); XCTAssertEqual(a.factor(at: 1.05), 1.5); XCTAssertEqual(a.factor(at: 1.1), 2)
        XCTAssertEqual(a.factor(at: 2), 1, "a pause starts again")
        for i in 0..<40 { _ = a.factor(at: 3 + Double(i) * 0.01) }; XCTAssertEqual(a.factor(at: 3.41), 6, "capped")
    }
    func testSmoothScrollOptions() {
        let f = SmoothScroll(); f.clock = { _ in 0 }
        XCTAssertEqual(f.handle(wheel(0, 2)), .consume, "sideways is smooth by default"); f.stop()
        f.horizontal = false; XCTAssertEqual(f.handle(wheel(0, 2)), .pass)
        XCTAssertEqual(f.handle(wheel(1, 2)), .consume); XCTAssertEqual(f.animator.remainingX, 0)
        f.bypassKey = .shift; let e = wheel(1); e.flags = .maskShift; XCTAssertEqual(f.handle(e), .pass)
        f.stop()
    }

    // MARK: gestures and buttons

    func testGestureOptions() {
        let g = Gestures(); g.pinch = 0.5; g.tapMovement = 0.05
        XCTAssertEqual(TouchHub.shared.config.pinchRatio, 0.5); XCTAssertEqual(TouchHub.shared.config.tapMaxMovement, 0.05)
        g.resetSettings(); XCTAssertEqual(TouchHub.shared.config, GestureRecognizer.Config(), "reset puts the shared recogniser back")
        let tap = TouchGesture(fingers: 3, kind: .tap)
        g.rules = [.init(gesture: tap, action: .back)]; g.haptic = true; g.sound = .pop; g.toast = true
        g.handle(tap); XCTAssertEqual(feedback, ["haptic", "sound:pop", "toast:Back"])
        feedback = []; g.apps = AppFilter(mode: .only, apps: []); g.handle(tap); XCTAssertEqual(feedback, [], "not in this app")
        feedback = []; g.apps = AppFilter(); g.handle(TouchGesture(fingers: 4, kind: .tap)); XCTAssertEqual(feedback, [], "no rule, no feedback")
    }
    func testMiddleClickOutputs() {
        let f = MiddleClick(); f.fingersDown = { 3 }
        f.output = .right
        let d = mouse(.leftMouseDown); f.handle(.leftMouseDown, d); XCTAssertEqual(d.type, .rightMouseDown); XCTAssertEqual(d.getIntegerValueField(.mouseEventButtonNumber), 1)
        let u = mouse(.leftMouseUp); f.handle(.leftMouseUp, u); XCTAssertEqual(u.type, .rightMouseUp)
        f.output = .commandClick
        let c = mouse(.leftMouseDown); f.handle(.leftMouseDown, c); XCTAssertEqual(c.type, .leftMouseDown); XCTAssertTrue(c.flags.contains(.maskCommand))
        let cu = mouse(.leftMouseUp); f.handle(.leftMouseUp, cu); XCTAssertTrue(cu.flags.contains(.maskCommand))
        f.tapped(); XCTAssertEqual(posted.map(\.type), [.leftMouseDown, .leftMouseUp]); XCTAssertTrue(posted[0].flags.contains(.maskCommand))
        posted = []; f.output = .middle; f.sound = .tink; f.tapped(); XCTAssertEqual(posted.map(\.type), [.otherMouseDown, .otherMouseUp]); XCTAssertEqual(feedback, ["sound:tink"])
    }
    func testMouseGestureOptions() {
        let f = MouseGestures(); f.unknownSound = .basso; f.minSegment = 100
        XCTAssertEqual(f.handle(.rightMouseDown, mouse(.rightMouseDown, .right, n: 1)), .consume)
        let drag = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDragged, mouseCursorPosition: CGPoint(x: -60, y: 0), mouseButton: .right)!; drag.flags = []
        drag.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        XCTAssertEqual(f.handle(.rightMouseDragged, drag), .consume)
        _ = f.handle(.rightMouseUp, mouse(.rightMouseUp, .right, n: 1))
        XCTAssertEqual(posted.map(\.type), [.rightMouseDown, .rightMouseUp], "60 pt is shorter than the stroke length: a plain right click")
        XCTAssertEqual(feedback, [])
        posted = []; f.minSegment = 30; f.rules = []
        _ = f.handle(.rightMouseDown, mouse(.rightMouseDown, .right, n: 1)); _ = f.handle(.rightMouseDragged, drag); _ = f.handle(.rightMouseUp, mouse(.rightMouseUp, .right, n: 1))
        XCTAssertEqual(posted, []); XCTAssertEqual(feedback, ["sound:basso"], "a gesture with no action")
        f.stop()
    }
    func testMouseButtonRulesPerApp() {
        typealias R = MouseButtons.Rule
        let all = R(button: 3, action: .back), safari = R(button: 3, action: .forward, apps: ["safari"]), other = R(button: 4, action: .middleClick)
        XCTAssertEqual(MouseButtons.rule(for: 3, in: [all, other], app: "x"), all)
        XCTAssertEqual(MouseButtons.rule(for: 3, in: [all, safari], app: "safari"), safari, "the app's own rule wins, wherever it is")
        XCTAssertEqual(MouseButtons.rule(for: 3, in: [all, safari], app: "notes"), all)
        XCTAssertNil(MouseButtons.rule(for: 3, in: [safari], app: "notes")); XCTAssertNil(MouseButtons.rule(for: 3, in: [safari], app: nil))
        XCTAssertEqual(MouseButtons.rule(for: 3, in: [R(button: 3, action: .back, apps: [])], app: nil)?.action, .back, "empty means every app")
        // Rules stored before the app list existed still load.
        let old = #"[{"id":"\#(UUID().uuidString)","button":3,"action":{"back":{}}}]"#
        XCTAssertEqual(try JSONDecoder().decode([R].self, from: Data(old.utf8)).first?.apps, nil)
        XCTAssertTrue(MouseButtons.canRepeat(.back)); XCTAssertTrue(MouseButtons.canRepeat(.command("x"))); XCTAssertFalse(MouseButtons.canRepeat(.app("/A.app"))); XCTAssertFalse(MouseButtons.canRepeat(.middleClick))
        let f = MouseButtons(); f.frontmost = { "safari" }; f.rules = [all, safari]; f.toast = true
        XCTAssertEqual(f.handle(.otherMouseDown, mouse(.otherMouseDown, .center, n: 3)), .consume)
        XCTAssertEqual(feedback, ["toast:Forward"], "Safari's own rule ran")
        XCTAssertEqual(f.handle(.otherMouseUp, mouse(.otherMouseUp, .center, n: 3)), .consume)
    }
    func testMouseAccelScope() {
        XCTAssertTrue(MouseAccel.applies(to: "MX", excluded: [], appAllowed: true))
        XCTAssertFalse(MouseAccel.applies(to: "Tablet", excluded: ["Tablet"], appAllowed: true))
        XCTAssertFalse(MouseAccel.applies(to: "MX", excluded: [], appAllowed: false))
    }
    func testHotCornerSize() {
        let f = HotCorners(); XCTAssertEqual(f.configured().size, 4); XCTAssertEqual(f.configured().rearm, 40)
        f.size = 30; f.rearm = 10; XCTAssertEqual(f.configured().size, 30); XCTAssertEqual(f.configured().rearm, 34, "re-arming never sits inside the corner")
        let d = [CGRect(x: 0, y: 0, width: 100, height: 100)]
        XCTAssertNil(CornerDetector().hit(CGPoint(x: 20, y: 20), d)); XCTAssertEqual(f.configured().hit(CGPoint(x: 20, y: 20), d)?.corner, .topLeft)
    }
    func testEdgeGestureOptions() {
        let f = EdgeGestures(); f.actions = EdgeActions(top: .none, bottom: .none, left: .none, right: .volume)
        f.handle(EdgeStep(edge: .right, count: 50)); XCTAssertEqual(posted.count, 2 * 4, "four steps at most by default")
        posted = []; f.maxSteps = 1; f.handle(EdgeStep(edge: .right, count: 50)); XCTAssertEqual(posted.count, 2)
        posted = []; f.reverse = true; f.handle(EdgeStep(edge: .right, count: 1))
        XCTAssertEqual(posted.first.flatMap(MediaKey.decode)?.key, MediaKey.soundDown, "reversed: up lowers")
        posted = []; f.haptic = true; f.apps = AppFilter(mode: .only, apps: []); f.handle(EdgeStep(edge: .right, count: 1)); XCTAssertEqual(posted, []); XCTAssertEqual(feedback, [])
    }

    // MARK: keyboard

    func testAppHotkeysSuspended() {
        XCTAssertFalse(AppHotkeys.suspended(recording: false, filter: AppFilter(), frontmost: "x"))
        XCTAssertTrue(AppHotkeys.suspended(recording: true, filter: AppFilter(), frontmost: "x"))
        XCTAssertTrue(AppHotkeys.suspended(recording: false, filter: AppFilter(mode: .except, apps: ["game"]), frontmost: "game"))
        XCTAssertFalse(AppHotkeys.suspended(recording: false, filter: AppFilter(mode: .except, apps: ["game"]), frontmost: "notes"))
    }
    func testHyperKeyModifiersAndTapTime() {
        let f = HyperKey()
        XCTAssertEqual(f.flags, [.maskControl, .maskAlternate, .maskCommand, .maskShift], "the classic Hyper key")
        f.includeCommand = false; XCTAssertEqual(f.flags, [.maskControl, .maskAlternate, .maskShift], "Meh")
        f.includeShift = false; f.includeControl = false; XCTAssertEqual(f.flags, [.maskAlternate])
        var m = HyperState(tapTime: 0.8)
        XCTAssertEqual(m.handle(.keyDown, key: HyperState.f18, at: 0, physicallyDown: true), .swallow)
        XCTAssertEqual(m.handle(.keyUp, key: HyperState.f18, at: 0.6, physicallyDown: false), .tap, "a longer tap counts")
        FeatureRegistryHarness.start(f); f.tapAction = .none; f.tapSound = .morse
        _ = f.handle(.keyDown, key(kVK_F18, true)); _ = f.handle(.keyUp, key(kVK_F18, false)); XCTAssertEqual(feedback, ["sound:morse"])
        let a = key(kVK_ANSI_A, true); _ = f.handle(.keyDown, key(kVK_F18, true)); _ = f.handle(.keyDown, a); XCTAssertEqual(a.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift]), [.maskAlternate])
        f.stop()
    }
    func testClickFilterOptions() {
        let f = ClickFilter(); var t = 0.0; f.clock = { _ in t }; f.leaveAlone = { false }; f.notify = true
        FeatureRegistryHarness.start(f)
        XCTAssertEqual(f.handle(.leftMouseDown, mouse(.leftMouseDown)), .pass); t = 0.05
        XCTAssertEqual(f.handle(.leftMouseUp, mouse(.leftMouseUp)), .pass); t = 0.07
        XCTAssertEqual(f.handle(.leftMouseDown, mouse(.leftMouseDown)), .consume); XCTAssertEqual(feedback, ["toast:Ignored an extra left click"])
        f.stop(); f.reference = .press; FeatureRegistryHarness.start(f); t = 10
        XCTAssertEqual(f.handle(.leftMouseDown, mouse(.leftMouseDown)), .pass); t = 10.06
        XCTAssertEqual(f.handle(.leftMouseUp, mouse(.leftMouseUp)), .pass); t = 10.07
        XCTAssertEqual(f.handle(.leftMouseDown, mouse(.leftMouseDown)), .pass, "70 ms after the press: from the press it is no chatter")
        f.stop()
    }
    func testKeyDebounceOnlyListedKeys() {
        let f = KeyDebounce(); var t = 0.0; f.clock = { _ in t }
        f.mode = .onlyListed; f.exceptions = [kVK_ANSI_E]
        XCTAssertTrue(f.filters(kVK_ANSI_E)); XCTAssertFalse(f.filters(kVK_ANSI_A))
        for k in [kVK_ANSI_A, kVK_ANSI_E] { XCTAssertEqual(f.handle(.keyDown, key(k, true)), .pass); _ = f.handle(.keyUp, key(k, false)) }
        t = 0.01
        XCTAssertEqual(f.handle(.keyDown, key(kVK_ANSI_A, true)), .pass, "not listed: never filtered")
        XCTAssertEqual(f.handle(.keyDown, key(kVK_ANSI_E, true)), .consume)
        f.mode = .allExcept; XCTAssertFalse(f.filters(kVK_ANSI_E)); XCTAssertTrue(f.filters(kVK_ANSI_A))
    }

    // MARK: visuals

    func testCursorRingVisibility() {
        XCTAssertTrue(CursorRing.shows(holdKey: .off, flags: [], idleFor: 100, idleHide: 0), "always, by default")
        XCTAssertFalse(CursorRing.shows(holdKey: .control, flags: [], idleFor: 0, idleHide: 0))
        XCTAssertTrue(CursorRing.shows(holdKey: .control, flags: .maskControl, idleFor: 0, idleHide: 0))
        XCTAssertFalse(CursorRing.shows(holdKey: .off, flags: [], idleFor: 3, idleHide: 2)); XCTAssertTrue(CursorRing.shows(holdKey: .off, flags: [], idleFor: 1, idleHide: 2))
        let auto = CursorRing.mark(.ring, size: 100, color: .red, bounds: .zero), thick = CursorRing.mark(.ring, size: 100, color: .red, bounds: .zero, thickness: 12)
        XCTAssertEqual(auto.lineWidth, 6); XCTAssertEqual(thick.lineWidth, 12)
    }
    func testLens() {
        XCTAssertEqual(LensMath.origin(cursor: CGPoint(x: 100, y: 100), lens: 200, beside: false), .zero)
        XCTAssertEqual(LensMath.origin(cursor: CGPoint(x: 100, y: 100), lens: 200, beside: true), CGPoint(x: 124, y: 124))
        XCTAssertEqual(LensMath.zoom(9.8, by: 0.5), 10); XCTAssertEqual(LensMath.zoom(2, by: -1), 1.5)
        let f = Magnifier(); f.zoomStep = 1; f.step(1); XCTAssertEqual(f.zoom, 3.5); f.step(-10); XCTAssertEqual(f.zoom, 1.5, "never below the slider")
        XCTAssertTrue(f.commands.map(\.id).contains("magnifier.zoom-in"))
    }
    func testShowKeysOptions() {
        XCTAssertEqual(KeyCaption.click(.leftMouseDown, clicks: 1, flags: .maskCommand), "⌘Click")
        XCTAssertEqual(KeyCaption.click(.rightMouseDown, clicks: 2, flags: []), "Double-right click")
        XCTAssertEqual(KeyCaption.click(.otherMouseDown, clicks: 1, flags: []), "Middle click")
        let f = KeyOverlay(); f.isSecure = { false }
        XCTAssertEqual(f.spot, .bottom); f.spot = .topLeft; XCTAssertEqual(f.position, "topLeft")
        f.click(.leftMouseDown, mouse(.leftMouseDown)); XCTAssertEqual(f.caption.chips.count, 0, "clicks are off by default")
        f.showClicks = true; f.click(.leftMouseDown, mouse(.leftMouseDown)); XCTAssertEqual(f.caption.chips.map(\.text), ["Click"])
        f.maxKeys = 1; f.handle(key(kVK_ANSI_A, true, flags: .maskCommand)); XCTAssertEqual(f.caption.chips.map(\.text), ["⌘A"])
        f.apps = AppFilter(mode: .only, apps: []); f.handle(key(kVK_ANSI_B, true, flags: .maskCommand)); XCTAssertEqual(f.caption.chips.map(\.text), ["⌘A"], "not in this app")
        f.stop()
    }
    func testKeySoundEvents() {
        var down = Set<Int64>()
        func s(_ t: CGEventType, _ k: Int, rep: Bool = false, release: Bool = true, wide: Bool = true) -> String? {
            KeySounds.sound(t, key: Int64(k), isRepeat: rep, down: &down, release: release, wideKeys: wide).map { "\($0.key == .wide ? "wide" : "normal")-\($0.down ? "down" : "up")" }
        }
        XCTAssertEqual(s(.keyDown, kVK_Space), "wide-down"); XCTAssertNil(s(.keyDown, kVK_Space, rep: true)); XCTAssertEqual(s(.keyUp, kVK_Space), "wide-up"); XCTAssertNil(s(.keyUp, kVK_Space), "no up without a down")
        XCTAssertEqual(s(.keyDown, kVK_Space, wide: false), "normal-down"); XCTAssertNil(s(.keyUp, kVK_Space, release: false))
        XCTAssertEqual(s(.flagsChanged, kVK_Shift), "normal-down"); XCTAssertEqual(s(.flagsChanged, kVK_Shift), "normal-up")
        XCTAssertEqual(s(.leftMouseDown, 1000), "normal-down"); XCTAssertEqual(s(.leftMouseUp, 1000), "normal-up")
    }
    func testCleaningOptions() {
        var l = CleaningLock(start: 0, seconds: 60); l.allowEscape = false
        l.key(kVK_Escape, down: true, at: 1); XCTAssertEqual(l.progress(at: 5), 0, "Esc does nothing when not allowed")
        l.holdTime = 1; l.flags(CleaningLock.leftCommand | CleaningLock.rightCommand, at: 1); XCTAssertTrue(l.isOver(at: 2))
        let f = CleaningMode(); XCTAssertEqual(f.unlockHint, "Hold both ⌘ keys, or Esc, for 2 seconds to unlock now")
        f.escapeUnlocks = false; f.holdTime = 1.5; XCTAssertEqual(f.unlockHint, "Hold both ⌘ keys for 1.5 seconds to unlock now")
    }
    func testQuickMenuFileName() throws {
        XCTAssertEqual(FinderFiles.cleanName(" a/b:c ", fallback: "x"), "a-b-c"); XCTAssertEqual(FinderFiles.cleanName("  ", fallback: "x"), "x"); XCTAssertEqual(FinderFiles.cleanName(".hidden", fallback: "x"), "x")
        let d = ImageFile.tempFolder()
        XCTAssertEqual(try FinderFiles.createTextFile(in: d, base: "Notes", ext: ".md").lastPathComponent, "Notes.md")
        XCTAssertEqual(try FinderFiles.createTextFile(in: d, base: "", ext: "").lastPathComponent, "Untitled.txt")
        let f = ContextMenu(); f.trigger = .option; f.apps = AppFilter(mode: .only, apps: [])
        XCTAssertEqual(f.handle(.rightMouseDown, mouse(.rightMouseDown, .right, flags: .maskAlternate)), .pass, "not in this app")
        f.apps = AppFilter(); f.button = .middle; f.present = { _ in }
        XCTAssertEqual(f.handle(.otherMouseDown, mouse(.otherMouseDown, .center, n: 3, flags: .maskAlternate)), .pass, "only the middle button")
        XCTAssertEqual(f.handle(.otherMouseDown, mouse(.otherMouseDown, .center, n: 2, flags: .maskAlternate)), .consume)
        XCTAssertEqual(f.handle(.otherMouseUp, mouse(.otherMouseUp, .center, n: 2)), .consume)
    }
    func testAutomationTiming() {
        XCTAssertEqual(ClickRun.interval(rate: 10, jitter: 0, random: 0.9), 0.1, accuracy: 1e-9)
        XCTAssertEqual(ClickRun.interval(rate: 10, jitter: 0.5, random: 0), 0.05, accuracy: 1e-9); XCTAssertEqual(ClickRun.interval(rate: 10, jitter: 0.5, random: 1), 0.15, accuracy: 1e-9)
        XCTAssertEqual(ClickRun.interval(rate: 50, jitter: 0.5, random: 0), 1 / ClickRun.maxRate, "never faster than the limit")
        XCTAssertTrue(Jiggler.inHours(9, from: 9, to: 17)); XCTAssertFalse(Jiggler.inHours(17, from: 9, to: 17)); XCTAssertTrue(Jiggler.inHours(3, from: 3, to: 3), "same hour: all day")
        XCTAssertTrue(Jiggler.inHours(23, from: 22, to: 6)); XCTAssertTrue(Jiggler.inHours(5, from: 22, to: 6)); XCTAssertFalse(Jiggler.inHours(12, from: 22, to: 6))
    }

    // MARK: audio

    func testMixerOrderAndLimits() {
        let apps = [AudioApp(id: "b", name: "B", processes: [1], isPlaying: false), AudioApp(id: "c", name: "C", processes: [2], isPlaying: true), AudioApp(id: "a", name: "A", processes: [3], isPlaying: true)]
        let levels = ["b": AppLevel(volume: 0.5)]
        XCTAssertEqual(MixerList.rows(apps: apps, pinned: [], levels: levels, name: { $0 }).map(\.id), ["a", "b", "c"])
        XCTAssertEqual(MixerList.rows(apps: apps, pinned: [], levels: levels, name: { $0 }, showSilent: false).map(\.id), ["a", "c"])
        XCTAssertEqual(MixerList.rows(apps: apps, pinned: ["b"], levels: levels, name: { $0 }, showSilent: false).map(\.id), ["b", "a", "c"], "pinned stays")
        XCTAssertEqual(MixerList.rows(apps: apps, pinned: [], levels: levels, name: { $0 }, playingFirst: true).map(\.id), ["a", "c", "b"])
        let f = AppVolume(); f.set("x") { $0.volume = 5 }; XCTAssertEqual(f.level("x").volume, 2)
        f.maxLevel = 1; f.set("x") { $0.volume = 5 }; XCTAssertEqual(f.level("x").volume, 1); XCTAssertNil(f.levels["x"], "100% is the default again")
        f.levels = [:]
    }
    func testDynamicSoundOptions() {
        let f = DynamicSound(); XCTAssertEqual(f.params, AudioParams(gain: 1, evening: 0.6), "today's sound by default")
        f.preamp = 6; XCTAssertEqual(f.params.gain, 1.995, accuracy: 0.001); f.preamp = 0; f.bassHz = 80; f.voiceHz = 3000
        XCTAssertEqual(f.params.bassHz, 80); XCTAssertEqual(f.params.voiceHz, 3000)
        var i = AudioPlan.Input(); i.defaultOutput = "spk"; i.rates = ["spk": 48_000]
        i.apps = [AudioApp(id: "music", name: "M", processes: [1], isPlaying: true), AudioApp(id: "tv", name: "T", processes: [2], isPlaying: true)]
        i.dynamic = AudioParams(evening: 0.5)
        XCTAssertEqual(AudioPlan.engines(i).map(\.app), ["music", "tv"])
        i.dynamicApps = AppFilter(mode: .except, apps: ["music"]); XCTAssertEqual(AudioPlan.engines(i).map(\.app), ["tv"], "left alone")
        XCTAssertEqual(AudioPlan.params("music", [:], i.dynamic, apps: i.dynamicApps), AudioParams())
        XCTAssertEqual(AudioPlan.params("tv", ["tv": AppLevel(volume: 0.5)], AudioParams(gain: 2, evening: 0.5), apps: i.dynamicApps).gain, 0.5, "preamp times level")
    }
    func testAudioSwitcherCycle() {
        XCTAssertEqual(AudioSwitcher.cycleList(["a", "b", "c"], favourites: [], hidden: [], favouritesOnly: false), ["a", "b", "c"])
        XCTAssertEqual(AudioSwitcher.cycleList(["a", "b", "c"], favourites: [], hidden: ["b"], favouritesOnly: false), ["a", "c"])
        XCTAssertEqual(AudioSwitcher.cycleList(["a", "b", "c"], favourites: ["c", "z", "a"], hidden: [], favouritesOnly: true), ["c", "a"], "favourites in their order")
        XCTAssertEqual(AudioSwitcher.cycleList(["a", "b"], favourites: ["z"], hidden: [], favouritesOnly: true), ["a", "b"], "none connected: every device")
    }
    func testMusicBlockerOptions() {
        let f = MusicBlocker(); var t = 0.0; f.now = { t }; f.isMusicRunning = { false }
        FeatureRegistryHarness.start(f)
        XCTAssertFalse(f.decide(MusicLaunchGuard.musicID), "opened by hand is allowed by default")
        f.always = true; f.notify = false; f.sound = .funk
        XCTAssertTrue(f.decide(MusicLaunchGuard.musicID)); XCTAssertFalse(f.decide("other")); XCTAssertEqual(feedback, ["sound:funk"])
        f.always = false; f.window = 5; f.handle(MediaKey.eventType, NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: MediaKey.data1(MediaKey.play, down: true), data2: -1)!.cgEvent!)
        t = 4; XCTAssertTrue(f.decide(MusicLaunchGuard.musicID), "within the longer window")
        f.stop()
    }

    // MARK: capture

    final class Prefs: PrefStore { var d: [String: Any] = [:]; func get(_ k: String) -> Any? { d[k] }; func set(_ k: String, _ v: Any?) { d[k] = v } }
    func testInstantScreenshotsKeys() {
        let f = InstantScreenshots()
        XCTAssertEqual(f.wanted["show-thumbnail"] as? Bool, false); XCTAssertNil(f.wanted["showsCursor"]); XCTAssertNil(f.wanted["target"], "Apple's own settings are left alone by default")
        f.thumbnail = true; f.cursor = true; f.target = "clipboard"
        XCTAssertEqual(f.wanted["show-thumbnail"] as? Bool, true); XCTAssertEqual(f.wanted["showsCursor"] as? Bool, true); XCTAssertEqual(f.wanted["target"] as? String, "clipboard")
        f.target = "nonsense"; XCTAssertNil(f.wanted["target"])
        let s = Prefs(); s.d["target"] = "preview"; f.store = s; f.target = "clipboard"; FeatureRegistryHarness.start(f)
        XCTAssertEqual(s.d["target"] as? String, "clipboard"); f.target = ""; XCTAssertEqual(s.d["target"] as? String, "preview", "put back when no longer wanted")
        f.stop()
    }
    func testOneXAndQuality() throws {
        let ctx = CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(NSColor.red.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let s = Shot(image: ctx.makeImage()!, scale: 2), one = ShotMath.atOneX(s)
        XCTAssertEqual(one.image.width, 20); XCTAssertEqual(one.image.height, 10); XCTAssertEqual(one.scale, 1); XCTAssertEqual(one.date, s.date)
        XCTAssertEqual(ShotMath.atOneX(one).image.width, 20, "already 1×")
        XCTAssertLessThan(ImageFile.data(s, .jpg, quality: 0.3)!.count, ImageFile.data(s, .jpg, quality: 1)!.count + 1)
        let u = try ImageFile.write(s, .png, to: ImageFile.tempFolder(), prefix: "Bug")
        XCTAssertTrue(u.lastPathComponent.hasPrefix("Bug "))
    }
    func testRecorderLimit() {
        XCTAssertNil(ScreenRecorder.limit(minutes: 0)); XCTAssertEqual(ScreenRecorder.limit(minutes: 5), 300)
        XCTAssertFalse(RecordingOptions().clicks)
    }
    func testTextGrabOptions() {
        XCTAssertEqual(OCR.joinHyphens("an exam-\nple of\nhy-\nphens"), "an example of\nhyphens")
        XCTAssertEqual(OCR.joinHyphens("in 2020-\nnext\nNew-\nYork"), "in 2020-\nnext\nNew-\nYork", "only words, and not before a capital")
        XCTAssertEqual(OCRGrab.result("exam-\nple", joinHyphens: false, keepBreaks: true, appendTo: nil), "exam-\nple")
        XCTAssertEqual(OCRGrab.result("exam-\nple", joinHyphens: true, keepBreaks: true, appendTo: "old"), "old\nexample")
        XCTAssertEqual(OCRGrab.result("b", joinHyphens: false, keepBreaks: false, appendTo: "a"), "a b"); XCTAssertEqual(OCRGrab.result("b", joinHyphens: false, keepBreaks: false, appendTo: ""), "b")
    }
    func testColourOptions() {
        let c = CodableColor(r: 1, g: 0.5, b: 0)
        XCTAssertEqual(ColorFormat.hex.string(c, uppercase: false, hash: false), "ff8000"); XCTAssertEqual(ColorFormat.rgb.string(c, uppercase: false, hash: false), "rgb(255, 128, 0)")
        let f = ColorPickerTool(); f.history = []
        for i in 0..<10 { f.remember(CodableColor(r: Double(i) / 10, g: 0, b: 0)) }
        f.limit = 6; XCTAssertEqual(f.history.count, 6, "a smaller limit trims at once"); f.remember(c); XCTAssertEqual(f.history.count, 6)
        f.uppercase = false; XCTAssertEqual(f.text(c), "#ff8000"); XCTAssertEqual(f.text(c, as: .rgb), "rgb(255, 128, 0)")
        f.toast = false; f.sound = .glass; f.copy(c); XCTAssertEqual(feedback, ["sound:glass"])
        f.history = []
    }
    func testRulerUnits() {
        let m = Measurement.make(.zero, CGPoint(x: 30, y: 40), straight: false)
        XCTAssertEqual(m.text(scale: 2, units: .points), "30 × 40  ↗ 50 pt"); XCTAssertEqual(m.text(scale: 2, units: .pixels), "60 × 80  ↗ 100 px")
        XCTAssertEqual(m.text(scale: 2), m.text(scale: 2, units: .both)); XCTAssertEqual(Measurement.make(.zero, CGPoint(x: 30, y: 0), straight: false).text(scale: 1, units: .pixels), "30 × 0 px")
    }
    // MARK: regressions

    /// A quick physical three-finger click also looks like a three-finger tap: it must make one click, not two.
    func testMiddleClickPhysicalClickIsNotAlsoATap() {
        let f = MiddleClick(); f.fingersDown = { 3 }; var t = 100.0; f.now = { t }
        let tap = TouchGesture(fingers: 3, kind: .tap)
        f.handle(.leftMouseDown, mouse(.leftMouseDown)); f.handle(.leftMouseUp, mouse(.leftMouseUp))
        t += 0.2; f.gesture(tap); XCTAssertEqual(posted, [], "the tap belonged to the click")
        t += 5; f.gesture(tap); XCTAssertEqual(posted.map(\.type), [.otherMouseDown, .otherMouseUp], "a real tap later still clicks")
        posted = []; f.onClick = false; f.handle(.leftMouseDown, mouse(.leftMouseDown)); f.handle(.leftMouseUp, mouse(.leftMouseUp))
        t += 0.2; f.gesture(tap); XCTAssertEqual(posted, [], "a plain click with three fingers does not add a middle click either")
        f.fingersDown = { 1 }; t += 5; f.handle(.leftMouseDown, mouse(.leftMouseDown)); t += 0.2; f.gesture(tap)
        XCTAssertEqual(posted.count, 2, "a one-finger click does not hide a tap")
    }
    /// Editing a shortcut while the shortcuts are let go (recording, or an app where they are off) must not grab the keys again.
    func testAppHotkeysEditWhileSuspendedDoesNotRegister() {
        let f = AppHotkeys(); f.apps = AppFilter(mode: .only, apps: []) // never allowed: always suspended
        FeatureRegistryHarness.start(f); defer { f.stop(); f.state = .off }
        f.items = [.init(hotkey: Hotkey(kVK_ANSI_K, [.control, .option]), action: .url("example.com"))]
        XCTAssertEqual(f.taken, [], "no registration was attempted while suspended")
        f.apps = AppFilter()
        XCTAssertEqual(f.taken, Set(f.items.map(\.id)), "registered once no longer suspended (tests cannot register, so it counts as taken)")
    }
    /// "Also while dragging" can only work if drags reach the detector.
    func testHotCornersSeeDrags() {
        XCTAssertTrue(HotCorners.events.contains(.leftMouseDragged)); XCTAssertTrue(HotCorners.events.contains(.mouseMoved))
    }
}

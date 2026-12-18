import XCTest
import Carbon.HIToolbox
@testable import QoLCore
@testable import InputKit

@MainActor final class InputTests: XCTestCase {
    var posted: [CGEvent] = []
    override func setUp() async throws { await MainActor.run { posted = []; Post.sink = { self.posted.append($0) } } }
    override func tearDown() async throws { await MainActor.run { Post.sink = nil } }

    /// Flags cleared: an event made here picks up whatever modifiers are physically held while the tests run.
    func wheel(_ y: Int32, _ x: Int32 = 0) -> CGEvent { let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)!; e.flags = []; return e }
    func trackpad(_ y: Int32, phase: Int64 = 2, momentum: Int64 = 0) -> CGEvent {
        let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: 4, wheel3: 0)!; e.flags = []
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase); e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        return e
    }
    func mouse(_ t: CGEventType, _ p: CGPoint, _ b: CGMouseButton = .right, n: Int64? = nil, flags: CGEventFlags = []) -> CGEvent {
        let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: b)!
        if let n { e.setIntegerValueField(.mouseEventButtonNumber, value: n) }; e.flags = flags; return e
    }
    func key(_ k: Int, _ down: Bool, flags: CGEventFlags = []) -> CGEvent { let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(k), keyDown: down)!; e.flags = flags; return e }
    func run(_ f: Feature) { FeatureRegistryHarness.start(f) }

    // MARK: scrolling
    func testReverseEveryField() {
        let f = ScrollReverser(); let e = wheel(3, -2); let before = ScrollDelta(e)
        f.handle(e); let d = ScrollDelta(e)
        XCTAssertEqual(d.lineY, -before.lineY); XCTAssertEqual(d.pointY, -before.pointY); XCTAssertEqual(d.fixedY, -before.fixedY, accuracy: 0.001)
        XCTAssertEqual(d.lineX, before.lineX); XCTAssertEqual(d.pointX, before.pointX); XCTAssertEqual(d.fixedX, before.fixedX, accuracy: 0.001)
    }
    func testTrackpadUntouchedByDefaultAndMomentumToo() {
        let f = ScrollReverser()
        for e in [trackpad(9), trackpad(9, phase: 0, momentum: 2)] { let b = ScrollDelta(e); f.handle(e); XCTAssertEqual(ScrollDelta(e), b) }
        f.trackpadVertical = true; let e = trackpad(9), b = ScrollDelta(e); f.handle(e); XCTAssertEqual(ScrollDelta(e).pointY, -b.pointY); XCTAssertEqual(ScrollDelta(e).pointX, b.pointX)
        f.trackpadVertical = false
    }
    func testClassify() {
        XCTAssertEqual(ScrollSource.classify(continuous: false, phase: 0, momentum: 0, touchedMouse: false), .wheel)
        XCTAssertEqual(ScrollSource.classify(continuous: true, phase: 0, momentum: 0, touchedMouse: false), .wheel)
        XCTAssertEqual(ScrollSource.classify(continuous: true, phase: 2, momentum: 0, touchedMouse: false), .trackpad)
        XCTAssertEqual(ScrollSource.classify(continuous: true, phase: 0, momentum: 2, touchedMouse: true), .wheel)
    }
    func testLinesPerNotch() {
        var d = ScrollDelta(lineY: 7, pointY: 70, fixedY: 7.3); d.setLinesPerNotch(3)
        XCTAssertEqual(d, ScrollDelta(lineY: 3, pointY: 30, fixedY: 3))
        d = ScrollDelta(lineY: -1, pointY: -1, fixedY: -0.1); d.setLinesPerNotch(3); XCTAssertEqual(d.lineY, -3)
        d = ScrollDelta(fixedY: 0.25); d.setLinesPerNotch(4); XCTAssertEqual(d.fixedY, 1); XCTAssertEqual(d.lineY, 0)
        d = ScrollDelta(lineY: 5); d.setLinesPerNotch(0); XCTAssertEqual(d.lineY, 5)
        let e = wheel(1); ScrollDelta(lineY: 3, pointY: 30, fixedY: 3).write(to: e); XCTAssertEqual(ScrollDelta(e), ScrollDelta(lineY: 3, pointY: 30, fixedY: 3))
    }
    /// Linear scrolling: slow and fast notches scroll the same, trackpads and smooth wheels keep their own deltas.
    func testLinearScrollIgnoresWheelSpeed() {
        let f = ScrollReverser(); f.mouseVertical = false; f.linesPerNotch = 3
        for speed: Int32 in [1, 4, 12, -1, -9] {
            let e = wheel(speed); f.handle(e); let d = ScrollDelta(e)
            XCTAssertEqual(d.lineY, 3 * Int64(speed.signum()), "\(speed)"); XCTAssertEqual(d.fixedY, Double(3 * speed.signum()), accuracy: 0.001); XCTAssertEqual(d.pointY, 30 * Int64(speed.signum()))
        }
        let slow = wheel(1); slow.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0.1); f.handle(slow); XCTAssertEqual(ScrollDelta(slow).lineY, 3, "slow notch is a whole notch")
        let pad = trackpad(9), before = ScrollDelta(pad); f.handle(pad); XCTAssertEqual(ScrollDelta(pad), before, "never the trackpad")
        let smooth = wheel(5); smooth.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); let b2 = ScrollDelta(smooth); f.handle(smooth); XCTAssertEqual(ScrollDelta(smooth), b2, "continuous wheels keep their feel")
        f.mouseVertical = true; let r = wheel(7); f.handle(r); XCTAssertEqual(ScrollDelta(r).lineY, -3, "linear, then reversed")
        f.linesPerNotch = 0; f.mouseVertical = true
    }
    func testSidewaysWhileHoldingModifier() {
        let f = ScrollReverser(); f.mouseVertical = false; f.sidewaysKey = .option
        let e = wheel(-3, 1); e.flags = [.maskAlternate, .maskShift]; let b = ScrollDelta(e); f.handle(e); let d = ScrollDelta(e)
        XCTAssertEqual(d.lineY, 0); XCTAssertEqual(d.pointY, 0); XCTAssertEqual(d.fixedY, 0)
        XCTAssertEqual(d.lineX, b.lineY + b.lineX); XCTAssertEqual(d.pointX, b.pointY + b.pointX); XCTAssertEqual(d.fixedX, b.fixedY + b.fixedX, accuracy: 0.001)
        XCTAssertEqual(e.flags.intersection([.maskAlternate, .maskShift]), .maskShift, "only the chosen modifier is taken off")
        let plain = wheel(-3); let pb = ScrollDelta(plain); f.handle(plain); XCTAssertEqual(ScrollDelta(plain), pb, "not held: vertical")
        let pad = trackpad(9); pad.flags = .maskAlternate; let tb = ScrollDelta(pad); f.handle(pad); XCTAssertEqual(ScrollDelta(pad), tb, "mouse only"); XCTAssertTrue(pad.flags.contains(.maskAlternate))
        f.mouseVertical = true; let r = wheel(2); r.flags = .maskAlternate; f.handle(r); XCTAssertEqual(ScrollDelta(r).lineX, -2, "keeps the direction chosen for vertical")
        f.sidewaysKey = .off; let off = wheel(2); off.flags = .maskAlternate; f.handle(off); XCTAssertEqual(ScrollDelta(off).lineX, 0)
        XCTAssertFalse(SidewaysKey.off.isHeld(.maskAlternate)); XCTAssertTrue(SidewaysKey.command.isHeld([.maskCommand, .maskShift]))
        var z = ScrollDelta(); z.sideways(); XCTAssertEqual(z, ScrollDelta())
    }
    func testAppMatch() {
        let l: Set = ["game", "vm"]
        XCTAssertTrue(AppMatch.excluded(l, scope: .either, frontmost: "game", underPointer: "finder")); XCTAssertTrue(AppMatch.excluded(l, scope: .either, frontmost: "finder", underPointer: "vm"))
        XCTAssertFalse(AppMatch.excluded(l, scope: .pointer, frontmost: "game", underPointer: "finder")); XCTAssertTrue(AppMatch.excluded(l, scope: .frontmost, frontmost: "game", underPointer: "finder"))
        XCTAssertFalse(AppMatch.excluded(l, scope: .frontmost, frontmost: nil, underPointer: "vm")); XCTAssertFalse(AppMatch.excluded([], scope: .either, frontmost: "game", underPointer: "game"))
        XCTAssertFalse(AppMatch.excluded(l, scope: .either, frontmost: "Game", underPointer: nil), "bundle identifiers are exact")
    }
    /// Every mouse enhancement stands aside in an app on the shared list.
    func testLeaveAloneIsHonouredEverywhere() {
        let list = LeaveAlone.shared, oldProbe = list.probe
        list.apps = ["game"]; list.scope = .either; var front = "game"; list.probe = { _ in (front, "finder") }
        defer { list.apps = []; list.scope = .either; list.probe = oldProbe }
        XCTAssertEqual(LeaveAlone().apps, ["game"], "stored")

        let r = ScrollReverser(); r.linesPerNotch = 3; r.sidewaysKey = .option
        let e = wheel(5); e.flags = .maskAlternate; let b = ScrollDelta(e); r.handle(e); XCTAssertEqual(ScrollDelta(e), b, "reverser, linear and sideways"); XCTAssertEqual(e.flags, .maskAlternate)
        let s = SmoothScroll(); XCTAssertEqual(s.handle(wheel(2)), .pass, "smooth scrolling"); XCTAssertTrue(s.animator.isIdle)
        let mb = MouseButtons(); mb.rules = [.init(button: 3, action: .back)]; XCTAssertEqual(mb.handle(.otherMouseDown, mouse(.otherMouseDown, .zero, .center, n: 3)), .pass, "mouse buttons")
        let g = MouseGestures(); XCTAssertEqual(g.handle(.rightMouseDown, mouse(.rightMouseDown, .zero)), .pass, "mouse gestures")
        let m = MiddleClick(); m.fingersDown = { 3 }; let d = mouse(.leftMouseDown, .zero, .left); m.handle(.leftMouseDown, d); XCTAssertEqual(d.type, .leftMouseDown, "middle click")

        front = "notes"; XCTAssertFalse(list.applies())
        let e2 = wheel(5); r.handle(e2); XCTAssertEqual(ScrollDelta(e2).lineY, -3, "other apps get the enhancements")
        list.scope = .frontmost; list.probe = { _ in ("notes", "game") }; XCTAssertFalse(list.applies()); list.scope = .pointer; XCTAssertTrue(list.applies())
        r.linesPerNotch = 0; r.sidewaysKey = .off
    }
    func testAnimatorCoversExactDistanceAndEnds() {
        for target in [40.0, -40, 3, 401.4, 0.6] {
            var a = ScrollAnimator(); a.add(y: target, x: 0); var sum: Int64 = 0, n = 0
            while !a.isIdle, n < 2000 { let d = a.step(1.0 / 120); XCTAssertTrue(Double(d.y) * target >= 0); sum += d.y; n += 1 }
            XCTAssertEqual(Double(sum), target, accuracy: 1.0); XCTAssertLessThan(n, 400)
        }
    }
    func testAnimatorTurnsAtOnce() {
        var a = ScrollAnimator(); a.add(y: 500, x: 0); _ = a.step(0.01); a.add(y: -40, x: 0)
        XCTAssertEqual(a.remainingY, -40); XCTAssertLessThanOrEqual(a.step(0.01).y, 0)
    }
    func testReverserAndSmootherCompose() throws {
        let r = ScrollReverser(), s = SmoothScroll(); run(s); run(r) // started in the "wrong" order on purpose
        XCTAssertEqual(s.state, .running); XCTAssertEqual(r.state, .running)
        XCTAssertFalse(EventHub.shared.dispatch(.scrollWheel, wheel(2)), "smoother takes over the event")
        XCTAssertEqual(s.animator.remainingY, -80, accuracy: 0.01, "reversed exactly once")
        for _ in 0..<300 { s.tick(1.0 / 120) }
        XCTAssertEqual(posted.reduce(0) { $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }, -80)
        for e in posted {
            let b = ScrollDelta(e)
            XCTAssertTrue(EventHub.shared.dispatch(.scrollWheel, e)); XCTAssertEqual(ScrollDelta(e), b, "our own events are not reversed again")
            XCTAssertEqual(e.getIntegerValueField(.scrollWheelEventIsContinuous), 1)
        }
        XCTAssertTrue(EventHub.shared.dispatch(.scrollWheel, trackpad(5)))
        let zoom = wheel(2); zoom.flags = .maskControl; XCTAssertTrue(EventHub.shared.dispatch(.scrollWheel, zoom))
        _ = EventHub.shared.dispatch(.scrollWheel, wheel(5)); r.stop(); s.stop()
        XCTAssertTrue(s.animator.isIdle)
        let e = wheel(2), b = ScrollDelta(e); XCTAssertTrue(EventHub.shared.dispatch(.scrollWheel, e)); XCTAssertEqual(ScrollDelta(e), b, "released after stop")
    }

    // MARK: touch gestures
    func feed(_ g: inout GestureRecognizer, _ frames: [(Double, [Touch])]) -> [TouchGesture] { frames.compactMap { g.feed($0.1, at: $0.0) } }
    func hand(_ n: Int, dx: Double = 0, dy: Double = 0, spread: Double = 1) -> [Touch] {
        (0..<n).map { i in let a = Double(i) / Double(n) * 2 * .pi; return Touch(id: Int32(i + 1), x: 0.5 + cos(a) * 0.15 * spread + dx, y: 0.5 + sin(a) * 0.2 * spread + dy) }
    }
    func testTap() {
        for n in 3...5 {
            var g = GestureRecognizer()
            XCTAssertEqual(feed(&g, [(0, hand(1)), (0.03, hand(n)), (0.1, hand(n)), (0.12, Array(hand(n).dropFirst())), (0.15, [])]), [.init(fingers: n, kind: .tap)])
            XCTAssertEqual(feed(&g, [(1, hand(n)), (1.1, [])]).count, 1, "ready for the next one")
        }
    }
    func testNotATap() {
        var g = GestureRecognizer()
        XCTAssertEqual(feed(&g, [(0, hand(3)), (0.8, [])]), [], "too long")
        XCTAssertEqual(feed(&g, [(2, hand(2)), (2.1, [])]), [], "two fingers")
        XCTAssertEqual(feed(&g, [(3, hand(3)), (3.1, hand(3, dx: 0.06)), (3.2, [])]), [], "moved")
        XCTAssertEqual(feed(&g, [(4, hand(1)), (4.3, hand(3)), (4.34, [])]), [], "resting finger first")
        XCTAssertEqual(feed(&g, [(5, hand(6)), (5.1, [])]), [], "whole hand")
        XCTAssertEqual(feed(&g, [(6, [])]), [])
    }
    func testSwipes() {
        for (dx, dy, k) in [(-0.2, 0.0, TouchGesture.Kind.swipeLeft), (0.2, 0, .swipeRight), (0, 0.3, .swipeUp), (0, -0.3, .swipeDown)] {
            for n in 3...5 {
                var g = GestureRecognizer()
                let f = (0...10).map { i in (Double(i) * 0.02, hand(n, dx: dx * Double(i) / 10, dy: dy * Double(i) / 10)) } + [(0.25, [])]
                XCTAssertEqual(feed(&g, f), [.init(fingers: n, kind: k)], "once, and no tap afterwards")
            }
        }
    }
    func testSwipeStartsFromFullHandAndIgnoresLifting() {
        var g = GestureRecognizer()
        XCTAssertEqual(feed(&g, [(0, hand(2)), (0.05, hand(2, dx: 0.3)), (0.1, hand(3, dx: 0.3)), (0.5, hand(3, dx: 0.33)), (0.6, [])]), [], "two-finger scroll before")
        XCTAssertEqual(feed(&g, [(2, hand(3)), (2.1, Array(hand(3).prefix(2))), (2.2, Array(hand(3, dx: 0.4).prefix(2))), (2.5, [])]), [])
        XCTAssertEqual(feed(&g, [(4, hand(3)), (4.1, hand(3, dx: 0.2, dy: 0.32)), (4.6, [])]), [], "diagonal")
    }
    func testPinch() {
        for (s, k) in [(0.4, TouchGesture.Kind.pinchIn), (1.8, .pinchOut)] {
            var g = GestureRecognizer()
            let f = (0...10).map { i in (Double(i) * 0.03, hand(4, spread: 1 + (s - 1) * Double(i) / 10)) } + [(0.4, [])]
            XCTAssertEqual(feed(&g, f), [.init(fingers: 4, kind: k)])
        }
    }
    func testLostFramesReset() {
        var g = GestureRecognizer(); _ = g.feed(hand(3), at: 0)
        XCTAssertNil(g.feed(hand(3, dx: 0.4), at: 60), "after sleep the old start position does not count")
        XCTAssertNil(g.feed(hand(3), at: 1)); XCTAssertNil(g.feed([Touch(id: 9, x: 0, y: 0)] + hand(2), at: 1.1))
    }
    func testParseContacts() {
        var d = Data(count: MT.stride * 3)
        func put<T>(_ v: T, _ o: Int) { withUnsafeBytes(of: v) { d.replaceSubrange(o..<o + $0.count, with: $0) } }
        for (i, s) in [Int32(4), 7, 5].enumerated() { put(Int32(i + 10), i * 96 + 16); put(s, i * 96 + 20); put(Float(0.25), i * 96 + 32); put(i == 2 ? Float.nan : Float(0.5), i * 96 + 36) }
        d.withUnsafeBytes { XCTAssertEqual(MT.parse($0.baseAddress, count: 3), [Touch(id: 10, x: 0.25, y: 0.5)]) }
        XCTAssertEqual(MT.parse(nil, count: 3), [])
    }
    func testTouchTableIgnoresMouse() {
        let t = TouchTable(), m = UnsafeMutableRawPointer(bitPattern: 0x10)!, p = UnsafeMutableRawPointer(bitPattern: 0x20)!
        nonisolated(unsafe) var got = [TouchGesture](); t.onGesture = { got.append($0) }
        t.add(m, isMouse: true, aspect: 1.7); t.add(p, isMouse: false, aspect: 0.6)
        t.frame(m, hand(3), 0); XCTAssertTrue(t.lastTouchWasMouse); XCTAssertEqual(t.fingersDown, 0); t.frame(m, [], 0.1); XCTAssertEqual(got, [])
        t.frame(p, hand(3), 1); XCTAssertFalse(t.lastTouchWasMouse); XCTAssertEqual(t.fingersDown, 3); t.frame(p, [], 1.1); XCTAssertEqual(got.count, 1)
        t.remove(p); t.frame(p, hand(3), 2); XCTAssertEqual(t.fingersDown, 0)
    }
    func testMiddleClickRewritesWholeClick() {
        let f = MiddleClick(); f.fingersDown = { 3 }
        let d = mouse(.leftMouseDown, .zero, .left); f.handle(.leftMouseDown, d); XCTAssertEqual(d.type, .otherMouseDown); XCTAssertEqual(d.getIntegerValueField(.mouseEventButtonNumber), 2)
        f.fingersDown = { 0 } // fingers may lift before the button
        let u = mouse(.leftMouseUp, .zero, .left); f.handle(.leftMouseUp, u); XCTAssertEqual(u.type, .otherMouseUp)
        let n = mouse(.leftMouseDown, .zero, .left); f.handle(.leftMouseDown, n); XCTAssertEqual(n.type, .leftMouseDown)
    }

    // MARK: mouse
    func strokes(_ p: [CGPoint]) -> String { var s = StrokeParser(start: p[0]); p.dropFirst().forEach { s.add($0) }; return s.text }
    func line(_ a: CGPoint, _ b: CGPoint) -> [CGPoint] { (0...20).map { CGPoint(x: a.x + (b.x - a.x) * CGFloat($0) / 20, y: a.y + (b.y - a.y) * CGFloat($0) / 20) } }
    func testStrokes() {
        let o = CGPoint(x: -500, y: 300)
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: o.x + x, y: o.y + y) }
        XCTAssertEqual(strokes(line(o, at(-100, 8))), "L"); XCTAssertEqual(strokes(line(o, at(0, -100)) + line(at(0, -100), at(100, -100))), "UR")
        XCTAssertEqual(strokes(line(o, at(0, 200)) + line(at(0, 200), at(0, 0))), "DU"); XCTAssertEqual(strokes(line(o, at(10, 10))), "")
        XCTAssertEqual(strokes(line(o, at(200, 0)) + line(at(200, 0), at(200, 100)) + line(at(200, 100), at(0, 100))), "RDL")
    }
    func testPlainRightClickIsReplayed() {
        let f = MouseGestures(); let p = CGPoint(x: 50, y: 60)
        XCTAssertEqual(f.handle(.rightMouseDown, mouse(.rightMouseDown, p)), .consume); XCTAssertEqual(f.handle(.rightMouseUp, mouse(.rightMouseUp, p)), .consume)
        XCTAssertEqual(posted.map(\.type), [.rightMouseDown, .rightMouseUp]); XCTAssertEqual(posted.map(\.location), [p, p])
    }
    func testDrawnGestureDoesNotClick() {
        let f = MouseGestures(); f.rules = [.init(strokes: "L", action: .middleClick)]
        _ = f.handle(.rightMouseDown, mouse(.rightMouseDown, .zero))
        for p in line(.zero, CGPoint(x: -120, y: 0)) { XCTAssertEqual(f.handle(.rightMouseDragged, mouse(.rightMouseDragged, p)), .consume) }
        _ = f.handle(.rightMouseUp, mouse(.rightMouseUp, CGPoint(x: -120, y: 0)))
        XCTAssertEqual(posted.map(\.type), [.otherMouseDown, .otherMouseUp])
        XCTAssertEqual(f.handle(.rightMouseUp, mouse(.rightMouseUp, .zero)), .pass, "idle again")
    }
    func testHoldHandsOverToApp() {
        let f = MouseGestures(); _ = f.handle(.rightMouseDown, mouse(.rightMouseDown, .zero)); f.heldStill()
        XCTAssertEqual(posted.map(\.type), [.rightMouseDown]); XCTAssertEqual(f.handle(.rightMouseDragged, mouse(.rightMouseDragged, CGPoint(x: 99, y: 0))), .pass)
        f.stop(); XCTAssertEqual(posted.last?.type, .rightMouseUp, "stop releases the button")
    }
    func testMouseButtons() {
        let f = MouseButtons(); f.rules = [.init(button: 3, action: .back), .init(button: 4, action: .middleClick), .init(button: 5, action: .none)]
        XCTAssertEqual(f.handle(.otherMouseDown, mouse(.otherMouseDown, .zero, .center, n: 3)), .consume); XCTAssertEqual(f.handle(.otherMouseUp, mouse(.otherMouseUp, .zero, .center, n: 3)), .consume)
        XCTAssertEqual(f.handle(.otherMouseUp, mouse(.otherMouseUp, .zero, .center, n: 3)), .pass)
        let e = mouse(.otherMouseDown, .zero, .center, n: 4); XCTAssertEqual(f.handle(.otherMouseDown, e), .pass); XCTAssertEqual(e.getIntegerValueField(.mouseEventButtonNumber), 2)
        XCTAssertEqual(f.handle(.otherMouseDown, mouse(.otherMouseDown, .zero, .center, n: 5)), .pass)
        f.learning = true; XCTAssertEqual(f.handle(.otherMouseDown, mouse(.otherMouseDown, .zero, .center, n: 7)), .consume); XCTAssertTrue(f.rules.contains { $0.button == 7 }); XCTAssertFalse(f.learning)
    }
    func testCorners() {
        let a = CGRect(x: 0, y: 0, width: 1000, height: 800), b = CGRect(x: -1200, y: -300, width: 1200, height: 900)
        var c = CornerDetector()
        XCTAssertEqual(c.update(CGPoint(x: 1, y: 1), displays: [a, b]), .init(display: 0, corner: .topLeft))
        XCTAssertNil(c.update(CGPoint(x: 0, y: 0), displays: [a, b])); XCTAssertNil(c.update(CGPoint(x: 20, y: 20), displays: [a, b])); XCTAssertNil(c.update(CGPoint(x: 1, y: 0), displays: [a, b]), "not re-armed yet")
        XCTAssertNil(c.update(CGPoint(x: 300, y: 300), displays: [a, b])); XCTAssertNotNil(c.update(CGPoint(x: 999.5, y: 799.5), displays: [a, b]))
        XCTAssertEqual(c.update(CGPoint(x: -1200, y: -300), displays: [a, b]), .init(display: 1, corner: .topLeft))
        XCTAssertEqual(c.update(CGPoint(x: -1199, y: 599), displays: [a, b]), .init(display: 1, corner: .bottomLeft)); XCTAssertNil(c.update(CGPoint(x: 5000, y: 0), displays: [a, b]))
        XCTAssertNil(c.update(CGPoint(x: -1199, y: 599), displays: []), "display unplugged while active")
    }
    func testGeometry() {
        let r = CGRect(x: -100, y: 50, width: 30, height: 20); XCTAssertEqual(Geo.flip(Geo.flip(r, primaryHeight: 900), primaryHeight: 900), r)
        XCTAssertEqual(Geo.flip(CGRect(x: 0, y: 0, width: 10, height: 10), primaryHeight: 100).minY, 90)
        XCTAssertEqual(LensMath.contentsRect(cursor: CGPoint(x: -500, y: 400), screen: CGRect(x: -1000, y: 0, width: 1000, height: 800), lens: CGSize(width: 200, height: 200), zoom: 2), CGRect(x: 0.45, y: 0.4375, width: 0.1, height: 0.125))
    }

    // MARK: keyboard
    func testHyper() {
        var h = HyperState(); let f = HyperState.f18
        XCTAssertEqual(h.handle(.keyDown, key: f, at: 0, physicallyDown: true), .swallow); XCTAssertEqual(h.handle(.keyDown, key: f, at: 0.1, physicallyDown: true), .swallow)
        XCTAssertEqual(h.handle(.keyUp, key: f, at: 0.2, physicallyDown: false), .tap); XCTAssertEqual(h.handle(.keyUp, key: f, at: 0.3, physicallyDown: false), .swallow)
        _ = h.handle(.keyDown, key: f, at: 1, physicallyDown: true); XCTAssertEqual(h.handle(.keyDown, key: 0, at: 1.1, physicallyDown: true), .addFlags)
        XCTAssertEqual(h.handle(.keyUp, key: f, at: 1.2, physicallyDown: false), .swallow, "used as a modifier: no Escape"); XCTAssertEqual(h.handle(.keyDown, key: 0, at: 1.3, physicallyDown: false), .pass)
        _ = h.handle(.keyDown, key: f, at: 2, physicallyDown: true); XCTAssertEqual(h.handle(.keyUp, key: f, at: 3, physicallyDown: false), .swallow, "long press")
        _ = h.handle(.keyDown, key: f, at: 4, physicallyDown: true); XCTAssertEqual(h.handle(.keyDown, key: 0, at: 9, physicallyDown: false), .pass, "lost key-up"); XCTAssertFalse(h.isHeld)
    }
    func testHyperExcludedAppsGetTheKey() {
        var h = HyperState(); let f = HyperState.f18
        XCTAssertEqual(h.handle(.keyDown, key: f, at: 0, physicallyDown: true, excluded: true), .pass); XCTAssertTrue(h.isBypassed)
        XCTAssertEqual(h.handle(.keyDown, key: 0, at: 0.1, physicallyDown: true, excluded: false), .pass, "no modifiers added")
        XCTAssertEqual(h.handle(.keyDown, key: f, at: 0.1, physicallyDown: true, excluded: false), .pass, "autorepeat of the same press")
        XCTAssertEqual(h.handle(.keyUp, key: f, at: 0.2, physicallyDown: false, excluded: false), .pass, "no tap action"); XCTAssertFalse(h.isBypassed)
        XCTAssertEqual(h.handle(.keyDown, key: f, at: 1, physicallyDown: true, excluded: false), .swallow)
        XCTAssertEqual(h.handle(.keyDown, key: f, at: 1.05, physicallyDown: true, excluded: true), .swallow, "decided when the key went down")
        XCTAssertEqual(h.handle(.keyUp, key: f, at: 1.1, physicallyDown: false, excluded: true), .tap)
    }
    func testHyperTapAction() {
        let f = HyperKey(); XCTAssertEqual(f.tapAction, HyperKey.escape, "Escape by default"); XCTAssertEqual(f.tapAction, .shortcut(Hotkey(kVK_Escape, [])))
        f.tapAction = .command("mic-mute.toggle"); XCTAssertEqual(HyperKey().tapAction, .command("mic-mute.toggle"), "stored")
        f.excluded = ["com.example.vm"]; XCTAssertTrue(f.isExcluded("com.example.vm")); XCTAssertFalse(f.isExcluded("com.apple.Notes")); XCTAssertFalse(f.isExcluded(nil))
        f.tapAction = .none; run(f)
        XCTAssertFalse(EventHub.shared.dispatch(.keyDown, key(kVK_F18, true))); XCTAssertFalse(EventHub.shared.dispatch(.keyUp, key(kVK_F18, false)), "tap with nothing to do is still swallowed")
        f.stop(); f.tapAction = HyperKey.escape; f.excluded = []
        Settings.defaults.removeObject(forKey: "hyper-key.tap"); Settings.save(false, "hyper-key.escape"); XCTAssertEqual(HyperKey().tapAction, UserAction.none, "old Escape switch carried over")
        Settings.defaults.removeObject(forKey: "hyper-key.tap"); Settings.defaults.removeObject(forKey: "hyper-key.escape"); XCTAssertEqual(HyperKey().tapAction, HyperKey.escape)
    }
    func testHyperFlagsOnEvent() throws {
        let f = HyperKey(); run(f); XCTAssertFalse(EventHub.shared.dispatch(.keyDown, key(kVK_F18, true)))
        let e = key(kVK_ANSI_A, true); XCTAssertTrue(EventHub.shared.dispatch(.keyDown, e)); XCTAssertTrue(e.flags.isSuperset(of: [.maskCommand, .maskControl, .maskAlternate, .maskShift]))
        f.stop(); let p = key(kVK_ANSI_A, true); _ = EventHub.shared.dispatch(.keyDown, p); XCTAssertFalse(p.flags.contains(.maskCommand))
    }
    func testKeyMappingKeepsOthersAndReverts() {
        let s = KeyMapping.srcKey, d = KeyMapping.dstKey, other: KeyMapping.Entry = [s: 1, d: 2], caps: KeyMapping.Entry = [s: KeyMapping.capsLock, d: 5]
        for orig in [[], [other], [other, caps]] {
            let on = KeyMapping.adding(to: orig); XCTAssertEqual(on.filter { $0[s] == KeyMapping.capsLock }.map { $0[d]! }, [KeyMapping.f18]); XCTAssertEqual(KeyMapping.adding(to: on), on)
            XCTAssertEqual(KeyMapping.removing(from: on, original: orig), orig); XCTAssertEqual(KeyMapping.removing(from: on, original: on), orig.filter { $0 == other }, "after a crash")
        }
        let j = try! JSONSerialization.jsonObject(with: Data(KeyMapping.json([other]).utf8)) as! [String: Any]; XCTAssertEqual(KeyMapping.parse(j["UserKeyMapping"]), [other])
        XCTAssertEqual(KeyMapping.parse("junk"), []); XCTAssertEqual(KeyMapping.parse([["x": 1]]), [])
    }
    func testKeyCaption() {
        XCTAssertEqual(KeyCaption.text(name: "A", typed: "a", flags: [], special: false), "a"); XCTAssertEqual(KeyCaption.text(name: "A", typed: "A", flags: .maskShift, special: false), "A")
        XCTAssertEqual(KeyCaption.text(name: "A", typed: "\u{1}", flags: [.maskCommand, .maskShift], special: false), "⇧⌘A"); XCTAssertEqual(KeyCaption.text(name: "Space", typed: " ", flags: [], special: true), "Space")
        var c = KeyCaption(); for i in 0..<12 { c.add("\(i)", at: 1) }; XCTAssertEqual(c.chips.count, c.limit); c.add("11", at: 1.1); XCTAssertEqual(c.chips.last?.count, 2); c.add("x", at: 10); XCTAssertEqual(c.chips.map(\.text), ["x"])
    }
    func testKeyOverlayHidesSecureInput() {
        let f = KeyOverlay(); f.isSecure = { false }; f.handle(key(kVK_ANSI_A, true, flags: .maskCommand)); XCTAssertEqual(f.caption.chips.count, 1)
        f.isSecure = { true }; f.handle(key(kVK_ANSI_B, true)); XCTAssertTrue(f.caption.chips.isEmpty)
    }
    func testSwitchSounds() {
        for p in SwitchSound.Profile.allCases { for k in SwitchSound.Key.allCases { for d in [true, false] {
            let x = SwitchSound(profile: p, key: k, isDown: d, variant: 1).render(sampleRate: 48_000)
            XCTAssertTrue(x.allSatisfy { $0.isFinite && abs($0) <= 1 }); XCTAssertEqual(x.first!, 0, accuracy: 0.01); XCTAssertEqual(x.last!, 0, accuracy: 0.01)
            XCTAssertGreaterThan(x.map(abs).max()!, 0.3); let peak = x.firstIndex { abs($0) == x.map(abs).max()! }!; XCTAssertLessThan(Double(peak) / 48_000, 0.015, "low latency")
        } } }
        XCTAssertNotEqual(SwitchSound(profile: .blue, key: .normal, isDown: true, variant: 0).render(sampleRate: 48_000), SwitchSound(profile: .blue, key: .normal, isDown: true, variant: 1).render(sampleRate: 48_000))
    }

    // MARK: safety
    func testCleaningLockAlwaysEnds() {
        XCTAssertTrue(CleaningLock(start: 0, seconds: 1e9).isOver(at: 301)); XCTAssertEqual(CleaningLock(start: 0, seconds: -5).ends, 5)
        var l = CleaningLock(start: 0, seconds: 60); l.flags(0x8, at: 1); XCTAssertFalse(l.isOver(at: 10), "one key is not enough"); l.flags(0x18, at: 10); XCTAssertFalse(l.isOver(at: 11)); XCTAssertTrue(l.isOver(at: 12.1))
        l.flags(0x8, at: 11); XCTAssertFalse(l.isOver(at: 20)); l.key(kVK_Escape, down: true, at: 20); l.key(kVK_Escape, down: true, at: 21); XCTAssertTrue(l.isOver(at: 22)); l.key(kVK_Escape, down: false, at: 22); XCTAssertFalse(l.isOver(at: 23))
    }
    func testCleaningModeBlocksThenReleases() {
        let f = CleaningMode(); run(f); f.begin(); XCTAssertTrue(f.isLocked)
        XCTAssertFalse(EventHub.shared.dispatch(.keyDown, key(0, true))); XCTAssertFalse(EventHub.shared.dispatch(.leftMouseDown, mouse(.leftMouseDown, .zero, .left))); XCTAssertFalse(EventHub.shared.dispatch(.scrollWheel, wheel(1)))
        f.stop(); XCTAssertFalse(f.isLocked); XCTAssertTrue(EventHub.shared.dispatch(.keyDown, key(0, true)))
    }
    func testClickRunLimits() {
        var r = ClickRun(start: 0, seconds: 1e9, maxClicks: 2, origin: .zero); XCTAssertEqual(r.seconds, ClickRun.maxSeconds)
        XCTAssertNil(r.next(at: 1, cursor: .zero, moveLimit: 60)); XCTAssertEqual(r.next(at: 1, cursor: CGPoint(x: 61, y: 0), moveLimit: 60), .moved); XCTAssertNil(r.next(at: 1, cursor: CGPoint(x: 61, y: 0), moveLimit: nil))
        XCTAssertEqual(r.next(at: 2, cursor: .zero, moveLimit: 60), .count); XCTAssertEqual(r.next(at: 601, cursor: .zero, moveLimit: nil), .time); XCTAssertEqual(ClickRun.interval(rate: 1e6), 1 / ClickRun.maxRate)
        XCTAssertFalse(Jiggler.shouldMove(idle: 100, threshold: 60, buttonDown: true)); XCTAssertTrue(Jiggler.shouldMove(idle: 60, threshold: 60, buttonDown: false)); XCTAssertFalse(Jiggler.shouldMove(idle: .infinity, threshold: 60, buttonDown: false))
    }

    // MARK: actions and menu
    func testURLs() {
        XCTAssertEqual(UserAction.normalizedURL("example.com/a")?.absoluteString, "https://example.com/a"); XCTAssertEqual(UserAction.normalizedURL(" raycast://x ")?.scheme, "raycast"); XCTAssertEqual(UserAction.normalizedURL("mailto:a@b.c")?.scheme, "mailto")
        XCTAssertEqual(UserAction.normalizedURL("localhost:3000")?.absoluteString, "https://localhost:3000"); for s in ["", "  ", "hello", "two words.com"] { XCTAssertNil(UserAction.normalizedURL(s), s) }
    }
    func testActionCoding() throws {
        for a in [UserAction.none, .command("a.b"), .app("/x.app"), .url("u"), .shortcut(Hotkey(1, .command)), .back] { XCTAssertEqual(try JSONDecoder().decode(UserAction.self, from: JSONEncoder().encode(a)), a) }
    }
    func testContextMenuTrigger() {
        let f = ContextMenu(); let shown = expectation(description: "menu"); f.present = { _ in shown.fulfill() }
        XCTAssertEqual(f.handle(.rightMouseDown, mouse(.rightMouseDown, .zero)), .pass); XCTAssertEqual(f.handle(.rightMouseUp, mouse(.rightMouseUp, .zero)), .pass)
        XCTAssertEqual(f.handle(.rightMouseDown, mouse(.rightMouseDown, .zero, flags: [.maskAlternate, .maskCommand])), .pass, "exact modifiers only")
        XCTAssertEqual(f.handle(.rightMouseDown, mouse(.rightMouseDown, .zero, flags: .maskAlternate)), .consume); XCTAssertEqual(f.handle(.rightMouseUp, mouse(.rightMouseUp, .zero)), .consume); wait(for: [shown], timeout: 1)
    }
    func testFinderFiles() throws {
        let p = FinderFiles.parse("/Users/a/Desktop/\n/Users/a/Desktop/x y.txt\n/Users/a/Dir/\n"); XCTAssertEqual(p.folder, "/Users/a/Desktop/"); XCTAssertEqual(p.selection, ["/Users/a/Desktop/x y.txt", "/Users/a/Dir"])
        XCTAssertNil(FinderFiles.parse("").folder); XCTAssertEqual(FinderFiles.parse("\n/a/b\n").selection, ["/a/b"])
        let d = ImageFile.tempFolder(); XCTAssertEqual(try FinderFiles.createTextFile(in: d).lastPathComponent, "Untitled.txt"); XCTAssertEqual(try FinderFiles.createTextFile(in: d).lastPathComponent, "Untitled 2.txt")
        XCTAssertEqual(FinderFiles.directory(for: d.path), d.path); XCTAssertEqual(FinderFiles.directory(for: d.path + "/Untitled.txt"), d.path)
    }
}

@MainActor enum FeatureRegistryHarness {
    /// Starts a feature as the registry does, but without asking for the permissions this test runner lacks.
    static func start(_ f: Feature) { do { try f.start(); f.state = .running } catch { XCTFail("\(f.id): \(error)") } }
}

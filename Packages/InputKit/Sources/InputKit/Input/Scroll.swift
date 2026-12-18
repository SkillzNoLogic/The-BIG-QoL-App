import SwiftUI
import QoLCore

/// All three representations of one scroll event. Apps read different ones, so they must stay consistent.
struct ScrollDelta: Equatable {
    var lineY: Int64 = 0, lineX: Int64 = 0
    var pointY: Int64 = 0, pointX: Int64 = 0
    var fixedY = 0.0, fixedX = 0.0

    init(lineY: Int64 = 0, lineX: Int64 = 0, pointY: Int64 = 0, pointX: Int64 = 0, fixedY: Double = 0, fixedX: Double = 0) {
        self.lineY = lineY; self.lineX = lineX; self.pointY = pointY; self.pointX = pointX; self.fixedY = fixedY; self.fixedX = fixedX
    }
    init(_ e: CGEvent) {
        lineY = e.getIntegerValueField(.scrollWheelEventDeltaAxis1); lineX = e.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        pointY = e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1); pointX = e.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        fixedY = e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1); fixedX = e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
    }
    /// Line deltas go first: Quartz recomputes the point and fixed-point fields when they are set.
    func write(to e: CGEvent) {
        e.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: lineY); e.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: lineX)
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixedY); e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fixedX)
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: pointY); e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: pointX)
    }
    mutating func reverse(vertical: Bool, horizontal: Bool) {
        if vertical { lineY = -lineY; pointY = -pointY; fixedY = -fixedY }
        if horizontal { lineX = -lineX; pointX = -pointX; fixedX = -fixedX }
    }
    /// Replaces acceleration with a constant number of lines per notch. High-resolution wheels report
    /// fractions between notches (line == 0); those scale instead.
    mutating func setLinesPerNotch(_ n: Int) {
        guard n > 0 else { return }
        func axis(_ line: inout Int64, _ point: inout Int64, _ fixed: inout Double) {
            if line != 0 { line = line.signum() * Int64(n); fixed = Double(line); point = line * 10 }
            else if fixed != 0 { fixed *= Double(n); point = Int64((fixed * 10).rounded()) }
        }
        axis(&lineY, &pointY, &fixedY); axis(&lineX, &pointX, &fixedX)
    }
    /// Multiplies the distance. Line deltas never round down to nothing, so a slow notch still scrolls.
    mutating func scale(_ k: Double) {
        guard k > 0, k != 1 else { return }
        func axis(_ line: inout Int64, _ point: inout Int64, _ fixed: inout Double) {
            fixed *= k; point = Int64((Double(point) * k).rounded())
            if line != 0 { let l = (Double(line) * k).rounded(); line = l == 0 ? line.signum() : Int64(l) }
        }
        axis(&lineY, &pointY, &fixedY); axis(&lineX, &pointX, &fixedX)
    }
    /// Wheel turned vertically becomes a horizontal scroll, keeping its direction convention (down → right).
    mutating func sideways() {
        guard lineY != 0 || pointY != 0 || fixedY != 0 else { return }
        lineX += lineY; pointX += pointY; fixedX += fixedY
        lineY = 0; pointY = 0; fixedY = 0
    }
    /// Slow notches report line 1 but fixed 0.1, fast ones the same in both.
    var notches: (y: Double, x: Double) {
        func v(_ l: Int64, _ f: Double) -> Double { l != 0 ? (abs(f) > abs(Double(l)) ? f : Double(l)) : f }
        return (v(lineY, fixedY), v(lineX, fixedX))
    }
}

enum ScrollSource: Equatable {
    case wheel, trackpad
    /// Trackpads send continuous events with a gesture or momentum phase. Wheels never have a phase, also when
    /// a driver makes them continuous. A Magic Mouse looks like a trackpad, so the caller says which was touched.
    static func classify(continuous: Bool, phase: Int64, momentum: Int64, touchedMouse: Bool) -> ScrollSource {
        guard continuous, phase != 0 || momentum != 0 else { return .wheel }
        return touchedMouse ? .wheel : .trackpad
    }
}

/// Modifier that turns the vertical wheel sideways while held.
enum SidewaysKey: String, Codable, CaseIterable {
    case off, option, shift, command, control
    var mask: CGEventFlags {
        switch self { case .off: []; case .option: .maskAlternate; case .shift: .maskShift; case .command: .maskCommand; case .control: .maskControl }
    }
    var title: String { switch self { case .off: "Off"; case .option: "⌥ Option"; case .shift: "⇧ Shift"; case .command: "⌘ Command"; case .control: "⌃ Control" } }
    /// Held is "this one is down", other modifiers may be down as well.
    func isHeld(_ flags: CGEventFlags) -> Bool { self != .off && flags.contains(mask) }
}

/// The smoothing runs after reversal and swallows the event; what it posts is tagged, so it is never reversed again.
enum ScrollOrder { static let reverse = 200, smooth = 100 }

final class ScrollReverser: Feature {
    @Setting("scroll-reverser.mouse-vertical") var mouseVertical = true
    @Setting("scroll-reverser.mouse-horizontal") var mouseHorizontal = false
    @Setting("scroll-reverser.trackpad-vertical") var trackpadVertical = false
    @Setting("scroll-reverser.trackpad-horizontal") var trackpadHorizontal = false
    /// Linear scrolling: lines per notch, 0 = off (system acceleration).
    @Setting("scroll-reverser.lines") var linesPerNotch = 0
    @Setting("scroll-reverser.sideways") var sidewaysKey = SidewaysKey.off
    @Setting("scroll-reverser.magic-mouse") var magicMouseIsMouse = true { didSet { syncTouch() } }
    /// Distance multipliers; 1 leaves the scroll as macOS made it.
    @Setting("scroll-reverser.mouse-speed") var mouseSpeed = 1.0
    @Setting("scroll-reverser.trackpad-speed") var trackpadSpeed = 1.0
    /// While held, every scroll passes untouched.
    @Setting("scroll-reverser.pause-key") var pauseKey = HoldKey.off
    private var token: UUID?
    private var touch: TouchHub.Token?
    private var touchedMouse = false
    private var gestureLeftAlone = false

    init() {
        super.init(FeatureInfo(id: "scroll-reverser", title: "Scroll Reverser", summary: "Set the scroll direction for mouse and trackpad separately, with linear and sideways mouse scrolling.",
            icon: "arrow.up.arrow.down", category: .input, permissions: [.accessibility], keywords: ["natural", "wheel", "direction", "lines", "linear", "acceleration", "horizontal", "sideways", "shift scroll"],
            limitations: "Directions are relative to “Natural scrolling” in System Settings. Telling a Magic Mouse from a trackpad uses a private framework; without it, a Magic Mouse counts as a trackpad. Linear scrolling applies to notched wheels only: wheels that a driver makes smooth, and trackpads, keep their own feel. A very fast spin that macOS merges into one event counts as one notch. Sideways scrolling removes the held modifier from the scroll, so the app sees a plain horizontal scroll; Control is also the system zoom gesture when that is turned on in Accessibility settings."))
    }
    override func start() throws {
        token = try EventHub.shared.add([.scrollWheel], priority: ScrollOrder.reverse) { [weak self] _, e in self?.handle(e); return .pass }
        syncTouch(force: true)
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil
        TouchHub.shared.remove(touch); touch = nil
    }
    private func syncTouch(force: Bool = false) {
        guard force || isRunning else { return }
        TouchHub.shared.remove(touch); touch = nil
        if magicMouseIsMouse { touch = TouchHub.shared.add { _ in } }
    }
    func handle(_ e: CGEvent) {
        let phase = e.getIntegerValueField(.scrollWheelEventScrollPhase), momentum = e.getIntegerValueField(.scrollWheelEventMomentumPhase)
        // Decide once per gesture, so that momentum keeps the direction of the fingers that caused it.
        if phase == 1 || phase == 128 { touchedMouse = magicMouseIsMouse && TouchHub.shared.lastTouchWasMouse; gestureLeftAlone = LeaveAlone.shared.applies() }
        let leftAlone = (phase != 0 || momentum != 0) ? gestureLeftAlone : LeaveAlone.shared.applies()
        if leftAlone || pauseKey.isHeld(e.flags) { return }
        let continuous = e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let s = ScrollSource.classify(continuous: continuous, phase: phase, momentum: momentum, touchedMouse: touchedMouse)
        var d = ScrollDelta(e)
        if s == .wheel, !continuous { d.setLinesPerNotch(linesPerNotch) }
        d.scale(s == .wheel ? mouseSpeed : trackpadSpeed)
        d.reverse(vertical: s == .wheel ? mouseVertical : trackpadVertical, horizontal: s == .wheel ? mouseHorizontal : trackpadHorizontal)
        if s == .wheel, sidewaysKey.isHeld(e.flags) {
            d.sideways()
            e.flags.remove(sidewaysKey.mask) // otherwise the app sees, for example, an Option-scroll
        }
        d.write(to: e)
    }
    override var settingsView: AnyView? { AnyView(ScrollReverserView(f: self)) }
}

private struct ScrollReverserView: View {
    @ObservedObject var f: ScrollReverser
    var body: some View {
        SettingsGroup("Mouse") {
            SettingsRow("Reverse vertical") { Toggle("Reverse mouse vertical", isOn: $f.mouseVertical).toggleStyle(.switch) }
            SettingsRow("Reverse horizontal") { Toggle("Reverse mouse horizontal", isOn: $f.mouseHorizontal).toggleStyle(.switch) }
            SettingsRow("Linear scrolling", detail: "Every notch scrolls the same number of lines, however fast the wheel turns. Mouse wheels only, never the trackpad.") {
                Picker("Linear scrolling", selection: $f.linesPerNotch) {
                    Text("Off").tag(0); ForEach([1, 2, 3, 4, 5, 8, 10], id: \.self) { Text($0 == 1 ? "1 line" : "\($0) lines").tag($0) }
                }.frame(width: 110)
            }
            SettingsRow("Scroll sideways while holding", detail: "The wheel scrolls horizontally while this key is held.") {
                Picker("Scroll sideways while holding", selection: $f.sidewaysKey) { ForEach(SidewaysKey.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 130)
            }
            SliderRow("Wheel speed", value: $f.mouseSpeed, in: 0.25...4) { String(format: "%.2f×", $0) }
            SettingsRow("Treat Magic Mouse as a mouse") { Toggle("Treat Magic Mouse as a mouse", isOn: $f.magicMouseIsMouse).toggleStyle(.switch) }
        }
        SettingsGroup("Trackpad") {
            SettingsRow("Reverse vertical") { Toggle("Reverse trackpad vertical", isOn: $f.trackpadVertical).toggleStyle(.switch) }
            SettingsRow("Reverse horizontal") { Toggle("Reverse trackpad horizontal", isOn: $f.trackpadHorizontal).toggleStyle(.switch) }
            SliderRow("Scroll speed", value: $f.trackpadSpeed, in: 0.25...4) { String(format: "%.2f×", $0) }
        }
        SettingsGroup("Advanced", footer: "Speeds of 1.00× leave the distance as macOS sets it.") {
            HoldKeyRow(title: "Leave scrolling alone while holding", detail: "For apps where the usual direction is easier, for a moment.", key: $f.pauseKey)
        }
        LeaveAloneSection()
    }
}

/// Spinning the wheel quickly adds distance to each notch. Pure.
struct WheelAcceleration {
    var amount = 0.0
    private var last = -1.0, streak = 0
    init(amount: Double = 0) { self.amount = amount }
    /// Notches closer than this count as one spin.
    static let gap = 0.12
    mutating func factor(at t: Double) -> Double {
        streak = last >= 0 && t >= last && t - last < Self.gap ? min(streak + 1, 10) : 0
        last = t
        return amount > 0 ? 1 + amount * Double(streak) * 0.5 : 1
    }
}

/// Turns notches into a decaying stream of whole pixels without losing fractions.
struct ScrollAnimator {
    /// Seconds until about 95% of the distance is covered.
    var duration = 0.35
    private(set) var remainingY = 0.0, remainingX = 0.0
    private var carryY = 0.0, carryX = 0.0
    var isIdle: Bool { remainingY == 0 && remainingX == 0 }

    mutating func add(y: Double, x: Double) {
        // Reversing direction must respond at once rather than cancel out the old momentum.
        if y * remainingY < 0 { remainingY = 0; carryY = 0 }
        if x * remainingX < 0 { remainingX = 0; carryX = 0 }
        remainingY += y; remainingX += x
    }
    mutating func reset() { remainingY = 0; remainingX = 0; carryY = 0; carryX = 0 }
    mutating func step(_ dt: TimeInterval) -> (y: Int64, x: Int64) {
        let k = 1 - exp(-3 * dt / max(duration, 0.02))
        func axis(_ r: inout Double, _ c: inout Double) -> Int64 {
            guard r != 0 else { return 0 }
            var move = r * k
            if abs(r) < 0.5 { move = r }
            r -= move; c += move
            let whole = r == 0 ? c.rounded() : c.rounded(.towardZero)
            c = r == 0 ? 0 : c - whole
            return Int64(whole)
        }
        return (axis(&remainingY, &carryY), axis(&remainingX, &carryX))
    }
}

final class SmoothScroll: Feature {
    @Setting("smooth-scroll.step") var step = 40.0
    @Setting("smooth-scroll.duration") var duration = 0.35
    /// 0 off: every notch goes the same distance.
    @Setting("smooth-scroll.acceleration") var acceleration = 0.0
    @Setting("smooth-scroll.horizontal") var horizontal = true
    /// While held, notches pass as they are.
    @Setting("smooth-scroll.bypass-key") var bypassKey = HoldKey.off
    private var accel = WheelAcceleration()
    var clock: (CGEvent) -> Double = EventClock.seconds
    private var token: UUID?
    private let ticker = FrameTicker()
    private(set) var animator = ScrollAnimator()
    private var flags: CGEventFlags = []
    private let observers = Observers()

    init() {
        super.init(FeatureInfo(id: "smooth-scroll", title: "Smooth Scrolling", summary: "Gives notched mouse wheels a smooth, gliding scroll.",
            icon: "wind", category: .input, permissions: [.accessibility], keywords: ["inertia", "mos", "wheel", "momentum"],
            limitations: "Trackpads and Magic Mouse are already smooth and are left alone. Games that read the wheel directly belong in “Apps to leave alone”."))
    }
    override func start() throws {
        token = try EventHub.shared.add([.scrollWheel], priority: ScrollOrder.smooth) { [weak self] _, e in self?.handle(e) ?? .pass }
        observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.settle() }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; settle(); observers.removeAll() }
    private func settle() { ticker.stop(); animator.reset() }

    func handle(_ e: CGEvent) -> EventHub.Verdict {
        guard e.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 else { settle(); return .pass }
        // Control-scroll is the system zoom, and many apps zoom with Command: they want real notches.
        if !e.flags.intersection([.maskControl, .maskCommand]).isEmpty { settle(); return .pass }
        if bypassKey.isHeld(e.flags) || LeaveAlone.shared.applies() { settle(); return .pass }
        var n = ScrollDelta(e).notches
        if !horizontal { if n.y == 0 { return .pass }; n.x = 0 }
        guard n.y != 0 || n.x != 0 else { return .pass }
        flags = e.flags
        animator.duration = duration
        accel.amount = acceleration
        let k = step * accel.factor(at: clock(e))
        animator.add(y: n.y * k, x: n.x * k)
        if !ticker.isRunning { ticker.start { [weak self] dt in self?.tick(dt) } }
        return .consume
    }
    func tick(_ dt: TimeInterval) {
        let d = animator.step(dt)
        if animator.isIdle { ticker.stop() }
        guard d.y != 0 || d.x != 0, let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                                   wheel1: Int32(clamping: d.y), wheel2: Int32(clamping: d.x), wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.flags = flags
        Post.event(e)
    }
    override var settingsView: AnyView? { AnyView(SmoothScrollView(f: self)) }
}

private struct SmoothScrollView: View {
    @ObservedObject var f: SmoothScroll
    var body: some View {
        SettingsGroup("Feel") {
            SliderRow("Distance per notch", value: $f.step, in: 10...150) { "\(Int($0)) px" }
            SliderRow("Glide time", value: $f.duration, in: 0.1...1.2) { String(format: "%.2f s", $0) }
            SliderRow("Acceleration", value: $f.acceleration, in: 0...1) { $0 < 0.01 ? "Off" : "\(Int(($0 * 100).rounded()))%" }
        }
        SettingsGroup("Behaviour", footer: "Acceleration makes a fast spin go further than slow notches. ⌘ and ⌃ always scroll in plain notches, for zooming.") {
            ToggleRow(title: "Smooth sideways scrolling", detail: "Tilt wheels and horizontal wheels.", isOn: $f.horizontal)
            HoldKeyRow(title: "Plain notches while holding", key: $f.bypassKey)
        }
        LeaveAloneSection()
    }
}

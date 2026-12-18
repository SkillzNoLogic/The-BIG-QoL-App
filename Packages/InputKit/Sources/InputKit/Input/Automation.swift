import SwiftUI
import Carbon.HIToolbox
import IOKit.pwr_mgt
import QoLCore

/// Limits of one auto-click run.
struct ClickRun {
    static let maxRate = 50.0, maxSeconds = 600.0
    let start: Double, seconds: Double, maxClicks: Int, origin: CGPoint
    private(set) var clicks = 0
    init(start: Double, seconds: Double, maxClicks: Int = 0, origin: CGPoint) {
        self.start = start; self.seconds = min(max(seconds, 1), Self.maxSeconds); self.maxClicks = maxClicks; self.origin = origin
    }
    static func interval(rate: Double) -> Double { 1 / min(max(rate, 0.1), maxRate) }
    /// With jitter, each interval varies by up to that share either way; `random` is 0…1. Never faster than the maximum rate.
    static func interval(rate: Double, jitter: Double, random: Double) -> Double {
        let base = interval(rate: rate), j = min(max(jitter, 0), 0.9)
        return max(base * (1 + j * (random * 2 - 1)), 1 / maxRate)
    }
    enum Stop: Equatable { case time, count, moved }
    /// Call before each click. Returns why the run must end, or nil and counts the click.
    mutating func next(at t: Double, cursor: CGPoint, moveLimit: CGFloat?) -> Stop? {
        if t - start >= seconds { return .time }
        if maxClicks > 0, clicks >= maxClicks { return .count }
        if let m = moveLimit, hypot(cursor.x - origin.x, cursor.y - origin.y) > m { return .moved }
        clicks += 1; return nil
    }
}

final class AutoClicker: Feature {
    @Setting("auto-clicker.rate") var rate = 10.0
    @Setting("auto-clicker.button") var button = 0
    @Setting("auto-clicker.seconds") var seconds = 60.0
    @Setting("auto-clicker.count") var count = 0
    @Setting("auto-clicker.stop-on-move") var stopOnMove = true
    @Setting("auto-clicker.move-limit") var moveLimit = 60.0
    /// Seconds before the first click; 0 starts at once.
    @Setting("auto-clicker.countdown") var countdownSeconds = 3
    /// 1 single, 2 double, 3 triple clicks.
    @Setting("auto-clicker.clicks") var clicksPerAction = 1
    /// Share by which each interval varies, so the rhythm is less mechanical.
    @Setting("auto-clicker.jitter") var jitter = 0.0
    @Setting("auto-clicker.toast") var toast = true
    @Setting("auto-clicker.sound") var sound = FeedbackSound.none
    @Published private(set) var isClicking = false
    @Published private(set) var countdown = 0
    private var run: ClickRun?
    private var timer: DispatchSourceTimer?
    private var delay: DispatchWorkItem?
    private var token: UUID?
    private let observers = Observers()
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init() {
        super.init(FeatureInfo(id: "auto-clicker", title: "Auto Clicker", summary: "Clicks repeatedly where the pointer is.",
            icon: "cursorarrow.click.2", category: .input, risk: .caution, permissions: [.accessibility], keywords: ["click", "repeat", "automate"],
            limitations: "Stops when you press Esc, move the pointer away, after the time limit (10 minutes at most) or when the Mac sleeps. Some games block synthetic clicks."))
    }
    override func stop() { end(nil) }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "auto-clicker.toggle", title: isClicking || countdown > 0 ? "Stop Auto Clicker" : "Start Auto Clicker", icon: "cursorarrow.click.2") { [weak self] in self?.toggle() }]
    }
    func toggle() { isClicking || countdown > 0 ? end("Auto clicker stopped") : arm(after: max(countdownSeconds, 0)) }
    private func arm(after s: Int) {
        guard isRunning else { return }
        guard Permissions.shared.isGranted(.accessibility) || Settings.isTesting else { Toast.show("Auto clicker needs Accessibility", icon: "exclamationmark.triangle"); return }
        do {
            if token == nil {
                // Before anything else: a way out that works in every app.
                token = try EventHub.shared.add([.keyDown], priority: 10_000) { [weak self] _, e in
                    guard e.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Escape) else { return .pass }
                    self?.end("Auto clicker stopped"); return .consume
                }
                observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.end(nil) }
                observers.on(NSWorkspace.screensDidSleepNotification, workspace: true) { [weak self] in self?.end(nil) }
                observers.on(NSWorkspace.sessionDidResignActiveNotification, workspace: true) { [weak self] in self?.end(nil) }
            }
        } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); return }
        guard s > 0 else { countdown = 0; return begin() }
        countdown = s; Feedback.toast(toast, "Clicking in \(s)… Esc stops it", icon: "cursorarrow.click.2")
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.arm(after: s - 1) } }
        delay = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }
    private func begin() {
        run = ClickRun(start: now, seconds: seconds, maxClicks: count, origin: Post.cursor); isClicking = true
        let t = DispatchSource.makeTimerSource(queue: .main)
        if jitter > 0 { t.schedule(deadline: .now(), leeway: .milliseconds(1)) }
        else { t.schedule(deadline: .now(), repeating: ClickRun.interval(rate: rate), leeway: .milliseconds(1)) }
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        timer = t; t.resume()
    }
    private func click(at p: CGPoint) {
        let b: CGMouseButton = button == 1 ? .right : button == 2 ? .center : .left
        for n in 1...min(max(clicksPerAction, 1), 3) { Post.click(b, at: p, clicks: Int64(n)) }
        if jitter > 0 { timer?.schedule(deadline: .now() + ClickRun.interval(rate: rate, jitter: jitter, random: Double.random(in: 0...1)), leeway: .milliseconds(1)) }
    }
    private func tick() {
        let p = Post.cursor
        switch run?.next(at: now, cursor: p, moveLimit: stopOnMove ? CGFloat(max(moveLimit, 2)) : nil) {
        case .time: end("Auto clicker reached its time limit")
        case .count: end("Auto clicker finished")
        case .moved: end("Auto clicker stopped: the pointer moved")
        case nil: run == nil ? end(nil) : click(at: p)
        }
    }
    private func end(_ message: String?) {
        timer?.cancel(); timer = nil; delay?.cancel(); delay = nil; run = nil
        EventHub.shared.remove(token); token = nil; observers.removeAll()
        if isClicking { isClicking = false }; if countdown != 0 { countdown = 0 }
        if let message { Feedback.toast(toast, message, icon: "cursorarrow.click.2"); Feedback.play(sound) }
    }
    override var settingsView: AnyView? { AnyView(AutoClickerView(f: self)) }
}
private struct AutoClickerView: View {
    @ObservedObject var f: AutoClicker
    var body: some View {
        let busy = f.isClicking || f.countdown > 0
        SettingsGroup(footer: (f.countdownSeconds > 0 ? "Starts after \(f.countdownSeconds) second\(f.countdownSeconds == 1 ? "" : "s"). " : "Starts at once. ") + "Press Esc to stop at any time.") {
            HStack(spacing: 10) {
                Button { f.toggle() } label: {
                    Label(busy ? "Stop" : "Start", systemImage: busy ? "stop.fill" : "cursorarrow.click.2").contentTransition(.symbolEffect(.replace))
                }
                .glassButtonStyle(prominent: true).tint(busy ? .red : nil).disabled(!f.isRunning)
                if f.countdown > 0 {
                    Text("Starting in \(f.countdown)").monospacedDigit().numericTransition().foregroundStyle(.secondary).transition(.opacity)
                } else if f.isClicking {
                    Label("Clicking", systemImage: "cursorarrow.click.2").foregroundStyle(.secondary).symbolRenderingMode(.hierarchical).pulsing(true).transition(.opacity)
                }
            }
            .springAnimation(value: f.countdown).springAnimation(value: f.isClicking)
            SliderRow("Clicks per second", value: $f.rate, in: 1...ClickRun.maxRate) { "\(Int($0))" }
            TabsRow(title: "Button", selection: $f.button, items: [(0, "Left", nil), (1, "Right", nil), (2, "Middle", nil)])
            TabsRow(title: "Each time", selection: $f.clicksPerAction, items: [(1, "Click", nil), (2, "Double", nil), (3, "Triple", nil)])
        }
        SettingsGroup("Stopping") {
            SliderRow("Stop after", value: $f.seconds, in: 5...ClickRun.maxSeconds) { "\(Int($0)) s" }
            SettingsRow("Number of clicks", detail: "0 means no limit.") {
                HStack(spacing: 4) {
                    TextField("Number of clicks", value: $f.count, format: .number).frame(width: 70).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                    Stepper("Number of clicks", value: $f.count, in: 0...100_000, step: 10).labelsHidden()
                }
            }
            ToggleRow(title: "Stop when the pointer moves", isOn: $f.stopOnMove)
            if f.stopOnMove { SliderRow("Further than", value: $f.moveLimit, in: 5...400) { "\(Int($0)) pt" }.listRowTransition() }
        }
        .springAnimation(value: f.stopOnMove)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Show messages", detail: "Countdown, and why it stopped.", isOn: $f.toast)
            SoundRow(title: "Sound when it stops", sound: $f.sound)
        }
        SettingsGroup("Advanced", footer: "Varying the rhythm makes the clicks less regular; the average rate stays the same.") {
            TabsRow(title: "Countdown", selection: $f.countdownSeconds, items: [0, 1, 3, 5, 10].map { ($0, $0 == 0 ? "None" : "\($0) s", nil) })
            SliderRow("Vary the rhythm", value: $f.jitter, in: 0...0.5) { $0 < 0.01 ? "Off" : "±\(Int(($0 * 100).rounded()))%" }
        }
    }
}

final class Jiggler: Feature {
    @Setting("jiggler.idle") var idle = 60.0
    /// How far the pointer is nudged, in points.
    @Setting("jiggler.distance") var distance = 1.0
    /// How often to check whether you are away.
    @Setting("jiggler.interval") var interval = 15.0 { didSet { if isRunning, oldValue != interval { stop(); do { try start() } catch { fail(error.localizedDescription) } } } }
    /// Only between these hours (local time).
    @Setting("jiggler.hours") var limitHours = false
    @Setting("jiggler.from") var fromHour = 9
    @Setting("jiggler.to") var toHour = 17
    /// Also tells macOS you are active, which keeps the display awake and prevents the automatic lock.
    @Setting("jiggler.display-awake") var keepDisplayAwake = true
    private var timer: Timer?
    private var assertion: IOPMAssertionID = 0
    @Published private(set) var lastMove: Date?

    init() {
        super.init(FeatureInfo(id: "jiggler", title: "Stay Active", summary: "Nudges the pointer by a pixel when you are away, so apps keep showing you as active.",
            icon: "figure.walk.motion", category: .input, permissions: [.accessibility], keywords: ["jiggler", "awake", "idle", "presence", "teams", "slack"],
            limitations: "Also keeps the display awake and prevents the automatic lock. Your workplace may not allow this."))
    }
    static func shouldMove(idle: Double, threshold: Double, buttonDown: Bool) -> Bool { idle.isFinite && idle >= threshold && !buttonDown }
    /// `from` == `to` means all day; a range past midnight (22 to 6) works too.
    static func inHours(_ h: Int, from: Int, to: Int) -> Bool {
        guard from != to else { return true }
        return from < to ? (h >= from && h < to) : (h >= from || h < to)
    }
    override func start() throws {
        guard !Settings.isTesting else { return }
        let every = min(max(interval, 5), 300)
        let t = Timer(timeInterval: every, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = every / 5; RunLoop.main.add(t, forMode: .common); timer = t
    }
    override func stop() {
        timer?.invalidate(); timer = nil
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
    }
    private func tick() {
        guard let any = CGEventType(rawValue: ~0) else { return }
        let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        guard Self.shouldMove(idle: s, threshold: idle, buttonDown: CGEventSource.buttonState(.combinedSessionState, button: .left)) else { return }
        if limitHours, !Self.inHours(Calendar.current.component(.hour, from: Date()), from: fromHour, to: toHour) { return }
        let p = Post.cursor
        for q in [CGPoint(x: p.x + CGFloat(min(max(distance, 1), 50)), y: p.y), p] {
            if let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left) { Post.event(e, tap: .cghidEventTap) }
        }
        if keepDisplayAwake { IOPMAssertionDeclareUserActivity("Stay Active" as CFString, kIOPMUserActiveLocal, &assertion) }
        lastMove = Date()
    }
    override var settingsView: AnyView? { AnyView(JigglerView(f: self)) }
}
private struct JigglerView: View {
    @ObservedObject var f: Jiggler
    var body: some View {
        SettingsGroup(footer: "The pointer moves out and straight back, so it ends where it was.") {
            SliderRow("Start after", value: $f.idle, in: 30...600) { "\(Int($0)) s" }
            ToggleRow(title: "Keep the display awake", detail: "Off: only the pointer moves; the display may still sleep and lock.", isOn: $f.keepDisplayAwake)
            if let d = f.lastMove {
                StatusStrip("Last nudge at \(d.formatted(date: .omitted, time: .shortened))", symbol: "figure.walk.motion", color: .green).listRowTransition()
            }
        }
        .springAnimation(value: f.lastMove)
        SettingsGroup("Schedule") {
            ToggleRow(title: "Only during these hours", isOn: $f.limitHours)
            if f.limitHours {
                HStack(spacing: 8) {
                    Text("From")
                    Picker("From", selection: $f.fromHour) { ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) } }.labelsHidden().frame(width: 90)
                    Text("until")
                    Picker("Until", selection: $f.toHour) { ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) } }.labelsHidden().frame(width: 90)
                    Spacer()
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: f.limitHours)
        SettingsGroup("Advanced") {
            SliderRow("Nudge by", value: $f.distance, in: 1...20) { "\(Int($0)) pt" }
            SliderRow("Check every", value: $f.interval, in: 5...120) { "\(Int($0)) s" }
        }
    }
}

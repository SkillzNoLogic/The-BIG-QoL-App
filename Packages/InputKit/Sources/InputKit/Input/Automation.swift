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
    func toggle() { isClicking || countdown > 0 ? end("Auto clicker stopped") : arm(after: 3) }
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
        countdown = s; Toast.show("Clicking in \(s)… Esc stops it", icon: "cursorarrow.click.2")
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.arm(after: s - 1) } }
        delay = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }
    private func begin() {
        run = ClickRun(start: now, seconds: seconds, maxClicks: count, origin: Post.cursor); isClicking = true
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: ClickRun.interval(rate: rate), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        timer = t; t.resume()
    }
    private func tick() {
        let p = Post.cursor
        switch run?.next(at: now, cursor: p, moveLimit: stopOnMove ? 60 : nil) {
        case .time: end("Auto clicker reached its time limit")
        case .count: end("Auto clicker finished")
        case .moved: end("Auto clicker stopped: the pointer moved")
        case nil: run == nil ? end(nil) : Post.click(button == 1 ? .right : button == 2 ? .center : .left, at: p)
        }
    }
    private func end(_ message: String?) {
        timer?.cancel(); timer = nil; delay?.cancel(); delay = nil; run = nil
        EventHub.shared.remove(token); token = nil; observers.removeAll()
        if isClicking { isClicking = false }; if countdown != 0 { countdown = 0 }
        if let message { Toast.show(message, icon: "cursorarrow.click.2") }
    }
    override var settingsView: AnyView? { AnyView(AutoClickerView(f: self)) }
}
private struct AutoClickerView: View {
    @ObservedObject var f: AutoClicker
    var body: some View {
        SettingsGroup(footer: "Starts after 3 seconds. Press Esc to stop at any time.") {
            SliderRow("Clicks per second", value: $f.rate, in: 1...ClickRun.maxRate) { "\(Int($0))" }
            SettingsRow("Button") { Picker("Button", selection: $f.button) { Text("Left").tag(0); Text("Right").tag(1); Text("Middle").tag(2) }.pickerStyle(.segmented).frame(width: 190) }
            SliderRow("Stop after", value: $f.seconds, in: 5...ClickRun.maxSeconds) { "\(Int($0)) s" }
            SettingsRow("Number of clicks", detail: "0 means no limit.") { TextField("Number of clicks", value: $f.count, format: .number).frame(width: 80).textFieldStyle(.roundedBorder) }
            SettingsRow("Stop when the pointer moves") { Toggle("Stop when the pointer moves", isOn: $f.stopOnMove).toggleStyle(.switch) }
            Button(f.isClicking || f.countdown > 0 ? "Stop" : "Start") { f.toggle() }.disabled(!f.isRunning)
        }
    }
}

final class Jiggler: Feature {
    @Setting("jiggler.idle") var idle = 60.0
    private var timer: Timer?
    private var assertion: IOPMAssertionID = 0
    @Published private(set) var lastMove: Date?

    init() {
        super.init(FeatureInfo(id: "jiggler", title: "Stay Active", summary: "Nudges the pointer by a pixel when you are away, so apps keep showing you as active.",
            icon: "figure.walk.motion", category: .input, permissions: [.accessibility], keywords: ["jiggler", "awake", "idle", "presence", "teams", "slack"],
            limitations: "Also keeps the display awake and prevents the automatic lock. Your workplace may not allow this."))
    }
    static func shouldMove(idle: Double, threshold: Double, buttonDown: Bool) -> Bool { idle.isFinite && idle >= threshold && !buttonDown }
    override func start() throws {
        guard !Settings.isTesting else { return }
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 3; RunLoop.main.add(t, forMode: .common); timer = t
    }
    override func stop() {
        timer?.invalidate(); timer = nil
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
    }
    private func tick() {
        guard let any = CGEventType(rawValue: ~0) else { return }
        let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        guard Self.shouldMove(idle: s, threshold: idle, buttonDown: CGEventSource.buttonState(.combinedSessionState, button: .left)) else { return }
        let p = Post.cursor
        for q in [CGPoint(x: p.x + 1, y: p.y), p] {
            if let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left) { Post.event(e, tap: .cghidEventTap) }
        }
        IOPMAssertionDeclareUserActivity("Stay Active" as CFString, kIOPMUserActiveLocal, &assertion)
        lastMove = Date()
    }
    override var settingsView: AnyView? { AnyView(JigglerView(f: self)) }
}
private struct JigglerView: View {
    @ObservedObject var f: Jiggler
    var body: some View {
        SettingsGroup {
            SliderRow("Start after", value: $f.idle, in: 30...600) { "\(Int($0)) s" }
            if let d = f.lastMove { SettingsRow("Last nudge") { Text(d, style: .time).foregroundStyle(.secondary) } }
        }
    }
}

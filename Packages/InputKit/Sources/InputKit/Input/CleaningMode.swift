import SwiftUI
import Carbon.HIToolbox
import QoLCore

/// When to let the user out again. Pure, so that "never trap the user" can be tested.
struct CleaningLock {
    static let maxSeconds = 300.0
    let ends: Double
    var holdTime = 2.0
    var allowEscape = true
    private var left = false, right = false, escape = false
    private var heldSince: Double?
    init(start: Double, seconds: Double) { ends = start + min(max(seconds, 5), Self.maxSeconds) }

    /// Device-dependent bits of the left and right Command keys.
    static let leftCommand: UInt64 = 0x8, rightCommand: UInt64 = 0x10
    mutating func flags(_ raw: UInt64, at t: Double) { left = raw & Self.leftCommand != 0; right = raw & Self.rightCommand != 0; update(t) }
    mutating func key(_ code: Int, down: Bool, at t: Double) { if code == kVK_Escape, allowEscape { escape = down; update(t) } }
    private mutating func update(_ t: Double) {
        if (left && right) || escape { if heldSince == nil { heldSince = t } } else { heldSince = nil }
    }
    func progress(at t: Double) -> Double { heldSince.map { min(1, (t - $0) / holdTime) } ?? 0 }
    func remaining(at t: Double) -> Double { max(0, ends - t) }
    func isOver(at t: Double) -> Bool { t >= ends || progress(at: t) >= 1 }
}

final class CleaningMode: Feature {
    @Setting("cleaning-mode.seconds") var seconds = 60.0
    /// How long the unlock keys must be held.
    @Setting("cleaning-mode.hold") var holdTime = 2.0
    @Setting("cleaning-mode.escape") var escapeUnlocks = true
    @Setting("cleaning-mode.dim") var dim = 0.88
    @Setting("cleaning-mode.countdown") var showCountdown = true
    @Setting("cleaning-mode.toast") var toast = true
    @Setting("cleaning-mode.sound") var sound = FeedbackSound.none
    @Published private(set) var remaining = 0.0
    @Published private(set) var progress = 0.0
    @Published private(set) var isLocked = false
    private var lock: CleaningLock?
    private var token: UUID?
    private var timer: Timer?
    private var panels: [FloatingPanel] = []
    private let observers = Observers()
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init() {
        super.init(FeatureInfo(id: "cleaning-mode", title: "Cleaning Mode", summary: "Locks the keyboard and trackpad for a moment so you can wipe them.",
            icon: "sparkles.rectangle.stack", category: .input, permissions: [.accessibility], keywords: ["clean", "wipe", "lock keyboard"],
            limitations: "The pointer can still move, but clicks do nothing. The power and Touch ID button always works. Unlocks by itself after at most 5 minutes."))
    }
    override func stop() { unlock() }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "cleaning-mode.start", title: "Clean Keyboard", subtitle: "Locks input for \(Int(seconds)) seconds", icon: "sparkles", keywords: ["lock", "wipe"]) { [weak self] in self?.begin() }]
    }
    func begin() {
        guard !isLocked, isRunning || Settings.isTesting else { return }
        // Every kind of input, including media keys (14) and trackpad gestures (29…34).
        let raw: [UInt32] = [14, 18, 19, 20, 29, 30, 31, 32, 34]
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                                    .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel] + raw.compactMap(CGEventType.init(rawValue:))
        var l = CleaningLock(start: now, seconds: seconds); l.holdTime = min(max(holdTime, 0.5), 5); l.allowEscape = escapeUnlocks
        lock = l
        do { token = try EventHub.shared.add(types, priority: 100_000) { [weak self] t, e in self?.handle(t, e) ?? .pass } }
        catch { lock = nil; Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); return }
        isLocked = true; remaining = lock!.remaining(at: now); progress = 0
        // The timer runs on the same thread as the event handler: if it stalls, macOS disables the tap and input works again.
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common); timer = t
        observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.unlock() }
        observers.on(NSWorkspace.sessionDidResignActiveNotification, workspace: true) { [weak self] in self?.unlock() }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.showPanels() }
        showPanels()
    }
    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        guard lock != nil else { return .pass }
        switch t {
        case .flagsChanged: lock?.flags(e.flags.rawValue, at: now)
        case .keyDown, .keyUp: lock?.key(Int(e.getIntegerValueField(.keyboardEventKeycode)), down: t == .keyDown, at: now)
        default: break
        }
        return .consume
    }
    private func tick() {
        guard let l = lock else { return unlock() }
        if l.isOver(at: now) { return unlock() }
        remaining = l.remaining(at: now); progress = l.progress(at: now)
    }
    func unlock() {
        EventHub.shared.remove(token); token = nil; timer?.invalidate(); timer = nil; observers.removeAll()
        panels.forEach { $0.orderOut(nil) }; panels = []; lock = nil
        if isLocked { isLocked = false; Feedback.toast(toast, "Keyboard and trackpad unlocked", icon: "lock.open"); Feedback.play(sound) }
    }
    private func showPanels() {
        guard !Settings.isTesting else { return }
        panels.forEach { $0.orderOut(nil) }
        panels = NSScreen.screens.map { s in
            let p = FloatingPanel(size: s.frame.size, level: .screenSaver) { CleaningOverlay(f: self) }
            p.setFrame(s.frame, display: true); p.orderFrontRegardless(); return p
        }
    }
    var unlockHint: String {
        let s = holdTime == holdTime.rounded() ? "\(Int(holdTime)) second\(holdTime == 1 ? "" : "s")" : String(format: "%.1f seconds", holdTime)
        return "Hold both ⌘ keys\(escapeUnlocks ? ", or Esc," : "") for \(s) to unlock now"
    }
    override var settingsView: AnyView? { AnyView(CleaningModeView(f: self)) }
}
struct CleaningOverlay: View {
    @ObservedObject var f: CleaningMode
    var body: some View {
        ZStack {
            Color.black.opacity(f.dim)
            GlassPanel(radius: 34, padding: 34) {
                VStack(spacing: 14) {
                    Image(systemName: "sparkles").font(.system(size: 46, weight: .medium)).symbolRenderingMode(.palette).foregroundStyle(.white, .cyan, .mint).accessibilityHidden(true)
                    Text("Safe to clean").font(.largeTitle.bold())
                    if f.showCountdown {
                        Text("\(Int(f.remaining.rounded(.up)))").font(.system(size: 84, weight: .semibold, design: .rounded)).monospacedDigit()
                            .contentTransition(.numericText(countsDown: true)).springAnimation(value: Int(f.remaining.rounded(.up)))
                    }
                    Text(f.unlockHint).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.8))
                    ProgressView(value: f.progress).frame(width: 240).tint(.green).opacity(f.progress > 0 ? 1 : 0.25)
                }
                .foregroundStyle(.white).frame(minWidth: 320)
            }
            .environment(\.colorScheme, .dark)
        }
    }
}
private struct CleaningModeView: View {
    @ObservedObject var f: CleaningMode
    var body: some View {
        SettingsGroup(footer: f.unlockHint + ". It always unlocks by itself after the time is up.") {
            Button { f.begin() } label: { Label("Start Cleaning", systemImage: "sparkles") }.glassButtonStyle(prominent: true).controlSize(.large).disabled(!f.isRunning)
            SliderRow("Lock for", value: $f.seconds, in: 15...CleaningLock.maxSeconds) { "\(Int($0)) s" }
        }
        SettingsGroup("Unlocking") {
            SliderRow("Hold to unlock for", value: $f.holdTime, in: 0.5...5) { String(format: "%.1f s", $0) }
            ToggleRow(title: "Esc also unlocks", detail: "Off: only both ⌘ keys, so wiping over Esc cannot end it.", isOn: $f.escapeUnlocks)
        }
        SettingsGroup("Appearance") {
            SliderRow("Darken the screen", value: $f.dim, in: 0.3...1) { "\(Int(($0 * 100).rounded()))%" }
            ToggleRow(title: "Show the countdown", isOn: $f.showCountdown)
        }
        SettingsGroup("Feedback") {
            ToggleRow(title: "Tell me when it unlocks", isOn: $f.toast)
            SoundRow(title: "Sound when it unlocks", sound: $f.sound)
        }
    }
}

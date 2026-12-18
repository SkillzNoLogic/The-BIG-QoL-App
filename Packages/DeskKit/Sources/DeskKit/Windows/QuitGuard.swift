import AppKit
import SwiftUI
import QoLCore

/// Timing rules for guarded ⌘Q / ⌘W. Pure state machine: the feature feeds it key events and a timer.
struct QuitGuard: Equatable {
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case hold, doublePress, modifier
        var id: String { rawValue }
        var title: String { switch self { case .hold: "Hold the shortcut"; case .doublePress: "Press it twice"; case .modifier: "Add Option (⌥)" } }
    }
    enum Key: Equatable { case quit, close }
    enum Effect: Equatable { case none, holdHint(Key), pressAgainHint(Key), modifierHint(Key), hide, fire(Key) }
    struct Result: Equatable { var consume: Bool, effect: Effect }
    enum Phase: Equatable { case idle, holding(Key, since: TimeInterval), fired(Key), armed(Key, at: TimeInterval) }

    var mode: Mode
    /// Hold time, or the longest gap between the two presses.
    var delay: TimeInterval
    private(set) var phase = Phase.idle
    init(mode: Mode, delay: TimeInterval) { self.mode = mode; self.delay = delay }

    /// Which guarded shortcut a key press is, if any. `chars` ignores modifiers. ⇧ and ⌃ variants are never touched:
    /// ⇧⌘Q is Log Out and ⌃⌘Q Lock Screen.
    static func classify(chars: String?, flags: CGEventFlags, guardClose: Bool, mode: Mode) -> (key: Key, extra: Bool)? {
        let m = flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
        let extra: Bool
        switch m {
        case .maskCommand: extra = false
        case [.maskCommand, .maskAlternate] where mode == .modifier: extra = true
        default: return nil
        }
        switch chars?.lowercased() {
        case "q": return (.quit, extra)
        case "w" where guardClose: return (.close, extra)
        default: return nil
        }
    }

    mutating func down(_ k: Key, extra: Bool, isRepeat: Bool, at t: TimeInterval) -> Result {
        switch mode {
        case .hold:
            switch phase {
            case .holding(k, let since):
                // A key repeat may arrive before the timer does.
                if t - since >= delay { phase = .fired(k); return Result(consume: true, effect: .fire(k)) }
                return Result(consume: true, effect: .none)
            case .fired(k) where isRepeat:
                return Result(consume: true, effect: .none) // still held after quitting: never fire twice
            default:
                if isRepeat { return Result(consume: true, effect: .none) } // held since before we were watching
                phase = .holding(k, since: t)
                return Result(consume: true, effect: .holdHint(k))
            }
        case .doublePress:
            if isRepeat { return Result(consume: true, effect: .none) }
            if case .armed(k, let at) = phase, t - at <= delay { phase = .idle; return Result(consume: true, effect: .fire(k)) }
            phase = .armed(k, at: t)
            return Result(consume: true, effect: .pressAgainHint(k))
        case .modifier:
            phase = .idle
            if isRepeat { return Result(consume: true, effect: .none) }
            return Result(consume: true, effect: extra ? .fire(k) : .modifierHint(k))
        }
    }
    /// The letter or ⌘ went up.
    mutating func release() -> Effect {
        switch phase {
        case .holding: phase = .idle; return .hide
        case .fired: phase = .idle; return .none
        case .idle, .armed: return .none
        }
    }
    mutating func tick(at t: TimeInterval) -> Effect {
        switch phase {
        case .holding(let k, let since) where t - since >= delay: phase = .fired(k); return .fire(k)
        case .armed(_, let at) where t - at > delay: phase = .idle; return .hide
        default: return .none
        }
    }
    mutating func reset() { phase = .idle }
}

final class QuitGuardFeature: Feature {
    @Setting("quit-guard.mode") var mode = QuitGuard.Mode.hold
    @Setting("quit-guard.holdMs") var holdMs = 600.0
    @Setting("quit-guard.doubleMs") var doubleMs = 500.0
    @Setting("quit-guard.guardClose") var guardClose = false
    @Setting("quit-guard.hud") var showHUD = true
    @Setting("quit-guard.excluded") var excluded: [String] = []
    private var tap: UUID?
    private var logic = QuitGuard(mode: .hold, delay: 0.6)
    private var active: (pid: pid_t, name: String, code: CGKeyCode)?
    private var timer: Timer?
    private var hud: FloatingPanel?
    private var hudTimer: Timer?

    init() {
        super.init(FeatureInfo(
            id: "quit-guard", title: "Quit and Close Protection",
            summary: "Stops an accidental ⌘Q (and optionally ⌘W): hold it, press it twice, or add Option before an app quits.",
            icon: "hand.raised", category: .windows, maturity: .beta, permissions: [.accessibility],
            keywords: ["cmd q", "command q", "accidental quit", "slow quit", "close", "protect", "safeguard"],
            limitations: "Guards the keyboard shortcut only: Quit in the menu still works at once. Once you have held or repeated it, the app gets a normal ⌘Q or ⌘W. ⇧⌘Q (Log Out) and ⌃⌘Q (Lock Screen) are left to macOS. Works by the letter typed, so other keyboard layouts are covered."))
    }

    override func start() throws {
        tap = try EventHub.shared.add([.keyDown, .keyUp, .flagsChanged], priority: 150) { [weak self] t, e in self?.key(t, e) ?? .pass }
    }
    override func stop() {
        EventHub.shared.remove(tap); tap = nil
        timer?.invalidate(); timer = nil; logic.reset(); active = nil; hideHUD()
    }

    private func key(_ type: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        switch type {
        case .flagsChanged:
            if !e.flags.contains(.maskCommand), logic.phase != .idle { apply(logic.release()) }
            return .pass
        case .keyUp:
            if let a = active, CGKeyCode(e.getIntegerValueField(.keyboardEventKeycode)) == a.code { apply(logic.release()) }
            return .pass
        case .keyDown:
            // Cheap checks first: almost every key press ends here.
            guard e.flags.contains(.maskCommand),
                  let k = QuitGuard.classify(chars: NSEvent(cgEvent: e)?.charactersIgnoringModifiers, flags: e.flags, guardClose: guardClose, mode: mode),
                  let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
                  !excluded.contains(app.bundleIdentifier ?? "") else { return .pass }
            let code = CGKeyCode(e.getIntegerValueField(.keyboardEventKeycode))
            if active?.pid != app.processIdentifier || active?.code != code { logic.reset() }
            logic.mode = mode
            logic.delay = (mode == .doublePress ? doubleMs : holdMs) / 1000
            active = (app.processIdentifier, app.localizedName ?? "this app", code)
            let r = logic.down(k.key, extra: k.extra, isRepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0, at: ProcessInfo.processInfo.systemUptime)
            apply(r.effect)
            return r.consume ? .consume : .pass
        default: return .pass
        }
    }

    private func apply(_ effect: QuitGuard.Effect) {
        let name = active?.name ?? "this app"
        func shortcut(_ k: QuitGuard.Key, option: Bool = false) -> String { (option ? "⌥⌘" : "⌘") + (k == .quit ? "Q" : "W") }
        func verb(_ k: QuitGuard.Key) -> String { k == .quit ? "quit \(name)" : "close this window" }
        switch effect {
        case .none: break
        case .holdHint(let k):
            schedule(logic.delay + 0.01)
            presentHUD("Keep holding \(shortcut(k)) to \(verb(k))", progress: logic.delay, hideAfter: nil)
        case .pressAgainHint(let k):
            schedule(logic.delay + 0.01)
            presentHUD("Press \(shortcut(k)) again to \(verb(k))", progress: nil, hideAfter: nil)
        case .modifierHint(let k):
            presentHUD("Press \(shortcut(k, option: true)) to \(verb(k))", progress: nil, hideAfter: 1.5)
        case .hide:
            timer?.invalidate(); timer = nil; hideHUD()
        case .fire:
            timer?.invalidate(); timer = nil; hideHUD()
            if let a = active { Synth.key(a.code, flags: .maskCommand) } // tagged: passes our own handler
        }
    }
    private func schedule(_ seconds: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.timer = nil; self.apply(self.logic.tick(at: ProcessInfo.processInfo.systemUptime)) }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func presentHUD(_ text: String, progress: TimeInterval?, hideAfter: TimeInterval?) {
        hideHUD()
        guard showHUD, !Settings.isTesting else { return }
        let size = CGSize(width: 380, height: 56)
        let p = FloatingPanel(size: size, level: .statusBar, clickThrough: true) { QuitGuardHUD(text: text, duration: progress) }
        if let f = NSScreen.underMouse?.visibleFrame { p.setFrameOrigin(CGPoint(x: f.midX - size.width / 2, y: f.minY + 90)) }
        p.orderFrontRegardless(); hud = p
        if let hideAfter {
            let t = Timer(timeInterval: hideAfter, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.hideHUD() } }
            RunLoop.main.add(t, forMode: .common); hudTimer = t
        }
    }
    private func hideHUD() { hudTimer?.invalidate(); hudTimer = nil; hud?.orderOut(nil); hud = nil }

    override var settingsView: AnyView? { AnyView(QuitGuardSettings(f: self)) }
}

struct QuitGuardHUD: View {
    let text: String, duration: TimeInterval?
    @State private var filled = false
    var body: some View {
        HStack(spacing: 10) {
            if let duration {
                ZStack {
                    Circle().stroke(.secondary.opacity(0.3), lineWidth: 3)
                    Circle().trim(from: 0, to: filled ? 1 : 0).stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                }
                .frame(width: 18, height: 18).accessibilityHidden(true)
                .onAppear { withAnimation(.linear(duration: duration)) { filled = true } }
            } else { Image(systemName: "hand.raised").accessibilityHidden(true) }
            Text(text).lineLimit(1)
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(.regularMaterial, in: .capsule)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct QuitGuardSettings: View {
    @ObservedObject var f: QuitGuardFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(footer: footer) {
                SettingsRow("To quit or close") {
                    Picker("To quit or close", selection: $f.mode) { ForEach(QuitGuard.Mode.allCases) { Text($0.title).tag($0) } }.fixedSize()
                }
                switch f.mode {
                case .hold: SliderRow("Hold for", value: $f.holdMs, in: 200...2000) { "\(Int($0)) ms" }
                case .doublePress: SliderRow("Second press within", value: $f.doubleMs, in: 200...1500) { "\(Int($0)) ms" }
                case .modifier: EmptyView()
                }
                SettingsRow("Also guard ⌘W", detail: "Closing windows and tabs. Off at first because ⌘W is pressed far more often.") {
                    Toggle("Also guard ⌘W", isOn: $f.guardClose).toggleStyle(.switch)
                }
                SettingsRow("Show a hint") { Toggle("Show a hint", isOn: $f.showHUD).toggleStyle(.switch) }
            }
            AppListEditor("Not guarded", apps: $f.excluded, empty: "Every app is guarded",
                          footer: "Every app is guarded unless it is listed here: an accidental ⌘Q costs the most in the app you did not think of. Add apps you quit often on purpose.")
        }
    }
    private var footer: String {
        switch f.mode {
        case .hold: "Keep ⌘Q held until the circle fills. Letting go earlier does nothing."
        case .doublePress: "Press ⌘Q, then press it again quickly."
        case .modifier: "Plain ⌘Q does nothing; ⌥⌘Q quits. ⇧ and ⌃ are not offered because ⇧⌘Q logs out and ⌃⌘Q locks the screen."
        }
    }
}

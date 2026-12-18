import AppKit
import SwiftUI
import QoLCore

/// Tells whether the user asked for an app switch, from the timing of recent input.
struct ActivationJudge {
    enum Input { case click, switcherKey, confirmKey, shortcut }
    /// Stretches every grace period; 1 is the built-in timing.
    var scale: Double = 1
    private(set) var click = -Double.infinity, switcher = -Double.infinity, confirm = -Double.infinity, shortcut = -Double.infinity

    mutating func note(_ i: Input, at t: TimeInterval) {
        switch i {
        case .click: click = t
        case .switcherKey: switcher = t
        case .confirmKey: confirm = t
        case .shortcut: shortcut = t
        }
    }
    /// Classifies a key press. Plain typing (a game, a document) never counts as asking for a switch.
    static func input(keyCode: Int64, flags: CGEventFlags) -> Input? {
        let m = flags.intersection([.maskCommand, .maskControl, .maskAlternate])
        if keyCode == 48 || keyCode == 50, !m.isEmpty { return .switcherKey }       // ⌘Tab, ⌘`
        if (123...126).contains(keyCode), m == .maskControl { return .switcherKey }  // Mission Control, Spaces
        if keyCode == 36 || keyCode == 76 { return .confirmKey }                     // Return in a launcher
        return m.isEmpty ? nil : .shortcut                                           // ⌘Space, custom hotkeys
    }
    func isSolicited(at t: TimeInterval) -> Bool {
        let k = scale
        if t - click < 1.0 * k || t - switcher < 2.5 * k || t - shortcut < 1.2 * k { return true }
        // Return only launches something when a launcher was opened shortly before.
        return t - confirm < 2.5 * k && t - shortcut < 20
    }
}

final class FocusGuardFeature: Feature {
    static let systemApps: Set<String> = ["com.apple.dock", "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.ScreenSaver.Engine",
                                          "com.apple.LocalAuthentication.UIAgent", "com.apple.UserNotificationCenter", "com.apple.systemuiserver", "com.apple.controlcenter"]
    @Setting("focus-guard.allowed") var allowed: [String] = ["com.apple.FaceTime"]
    @Setting("focus-guard.swoosh") var keepSpace = true
    @Setting("focus-guard.toast") var showToast = true
    @Setting("focus-guard.protect") var protect = GuardMode.fullScreen
    @Setting("focus-guard.grace") var grace = 1.0
    @Setting("focus-guard.attempts") var attempts = 4
    @Setting("focus-guard.sound") var sound = SoundChoice.none
    @Setting("focus-guard.protectedScope") var protectedScope = AppScope.allExcept
    @Setting("focus-guard.protected") var protectedApps: [String] = []
    @Published private(set) var blocked: [(name: String, date: Date)] = []
    /// Trackpad swipes between Spaces and Mission Control arrive as this undocumented event type.
    private static let dockSwipe = CGEventType(rawValue: 30)!
    private var judge = ActivationJudge()
    private var space: UInt64?
    private var tap: UUID?
    private var observers = Observers()
    private var timer: Timer?
    private var current: (pid: pid_t, window: CGWindowID?, fullScreen: Bool)?
    private var strikes: [pid_t: (count: Int, at: TimeInterval)] = [:]
    private let prefs = PrefRecorder("focus-guard.originals")
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { [prefs.storageKey] }
    private static let swoosh = PrefKey("com.apple.dock", "workspaces-auto-swoosh")

    init() {
        super.init(FeatureInfo(
            id: "focus-guard", title: "Focus Guard",
            summary: "Stops other apps from pulling you out of a full-screen app. You are told who tried.",
            icon: "shield.lefthalf.filled", category: .windows, maturity: .beta, permissions: [.accessibility],
            keywords: ["focus", "steal", "game", "full screen", "space", "background"],
            limitations: "macOS cannot veto an activation, so an app may appear for a moment before you are returned. Keeping the current Space restarts the Dock once when it is turned on or off. Password and login windows are always let through."))
    }
    override func start() throws {
        tap = try EventHub.shared.add([.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, Self.dockSwipe], priority: 200) { [weak self] t, e in
            let now = ProcessInfo.processInfo.systemUptime
            if t == .keyDown {
                if let i = ActivationJudge.input(keyCode: e.getIntegerValueField(.keyboardEventKeycode), flags: e.flags) { self?.judge.note(i, at: now) }
            } else { self?.judge.note(t == Self.dockSwipe ? .switcherKey : .click, at: now) }
            return .pass
        }
        observers.workspace(NSWorkspace.didActivateApplicationNotification) { [weak self] n in if let a = n.app { self?.activated(a) } }
        observers.workspace(NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in after(0.5) { self?.refresh() } }
        timer = every(2) { [weak self] in self?.refresh() }
        refresh(); applySpaceSetting()
    }
    override func stop() {
        EventHub.shared.remove(tap); tap = nil
        observers.removeAll(); timer?.invalidate(); timer = nil; current = nil; strikes = [:]
        if isBeingDisabled, prefs.restoreAll() { DockProcess.restart() }
    }
    func applySpaceSetting() {
        let changed = keepSpace ? prefs.set(Self.swoosh, false) : prefs.restoreAll()
        if changed { DockProcess.restart() }
    }
    private func refresh() {
        guard let a = NSWorkspace.shared.frontmostApplication else { return }
        current = describe(a.processIdentifier); space = WindowList.activeSpace
    }
    private func describe(_ pid: pid_t) -> (pid: pid_t, window: CGWindowID?, fullScreen: Bool) {
        let w = WindowList.all(), displays = Screens.current().map(\.frame)
        return (pid, w.first { $0.pid == pid && $0.layer == 0 }?.id, WindowList.coversDisplay(pid: pid, windows: w, displays: displays))
    }
    private func activated(_ a: NSRunningApplication) {
        let now = ProcessInfo.processInfo.systemUptime, pid = a.processIdentifier
        guard let c = current, c.pid != pid else { return }
        judge.scale = grace
        let guarded = protect == .always || c.fullScreen
        let frontIncluded = protectedScope.includes(NSRunningApplication.bundleID(c.pid), list: protectedApps)
        let id = a.bundleIdentifier ?? ""
        // With automatic Space switching off, only the user can have changed the Space.
        let leftBySelf = keepSpace && space != nil && WindowList.activeSpace != space
        let still = NSRunningApplication(processIdentifier: c.pid).map { !$0.isTerminated && !$0.isHidden } ?? false
        guard guarded, frontIncluded, still, pid != getpid(), !Self.systemApps.contains(id), !allowed.contains(id), !judge.isSolicited(at: now), !leftBySelf else {
            // Let the Space animation finish before judging whether the new app is full screen.
            current = (pid, nil, false); after(0.8) { [weak self] in self?.refresh() }
            return
        }
        // Give up on an app that insists, so that the two of us never fight in a loop.
        var s = strikes[pid] ?? (0, now)
        s = now - s.at > 10 ? (1, now) : (s.count + 1, s.at)
        strikes[pid] = s
        guard s.count <= max(1, attempts) else { current = (pid, nil, false); return }
        Focus.window(pid: c.pid, id: c.window)
        blocked.insert((a.localizedName ?? id, Date()), at: 0)
        if blocked.count > 20 { blocked.removeLast() }
        if s.count == 1 { sound.play() }
        if showToast, s.count == 1 { Toast.show("\(a.localizedName ?? "An app") tried to take over", icon: "shield.lefthalf.filled") }
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "focus-guard.open-in-background", title: "Open App in Background…", subtitle: "Focus Guard", icon: "square.stack.3d.down.right", availableWhenOff: true) {
            guard let u = pickApplication() else { return }
            let c = NSWorkspace.OpenConfiguration(); c.activates = false; c.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: u, configuration: c) { _, e in
                if let e { let m = e.localizedDescription; DispatchQueue.main.async { Toast.show(m, icon: "exclamationmark.triangle") } }
            }
        }]
    }
    override var settingsView: AnyView? { AnyView(FocusGuardSettings(f: self).deskSettings()) }
}

struct FocusGuardSettings: View {
    @ObservedObject var f: FocusGuardFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(footer: "A click, ⌘Tab, the Dock, a shortcut or a launcher always works. Only activations you did not ask for are undone.") {
                TabsRow("Protect", value: $f.protect, options: GuardMode.allCases, label: \.title, symbol: { $0 == .fullScreen ? "arrow.up.left.and.arrow.down.right" : "macwindow" })
                SettingsRow("Keep the current Space", detail: "Stops macOS from switching Spaces when an app activates. Restarts the Dock.") {
                    Toggle("Keep the current Space", isOn: $f.keepSpace).toggleStyle(.switch).onChange(of: f.keepSpace) { if f.isRunning { f.applySpaceSetting() } }
                }
            }
            SettingsGroup("Recently stopped") {
                if f.blocked.isEmpty { EmptyRow("Nothing yet", symbol: "checkmark.shield") }
                ForEach(Array(f.blocked.prefix(6).enumerated()), id: \.offset) { _, b in
                    HStack { Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityHidden(true); Text(b.name); Spacer(); Text(b.date, style: .time).foregroundStyle(.secondary) }
                        .rowTransition()
                }
            }
            .springAnimation(value: f.blocked.count)
            AppListEditor("Always allowed", apps: $f.allowed, footer: "These apps may always come to the front.")
            ScopedAppList("Protected apps", scope: $f.protectedScope, apps: $f.protectedApps, footer: "Focus is only guarded while one of these apps is in front.")
            SettingsGroup("Feedback") {
                ToggleRow("Tell me who tried", isOn: $f.showToast)
                SoundRow(value: $f.sound)
            }
            SettingsGroup("Advanced") {
                DetailSlider("Grace after your input", value: $f.grace, in: 0.5...3) { String(format: "%.1f×", $0) }
                DetailSlider("Give up after", detail: "Attempts within 10 seconds before an insistent app is let through.", value: .double($f.attempts), in: 1...10, step: 1) { "\(Int($0))" }
            }
        }
        .springAnimation(value: f.protectedScope)
    }
}

/// When Focus Guard steps in.
enum GuardMode: String, CaseIterable, Codable, Identifiable {
    case fullScreen, always
    var id: String { rawValue }
    var title: String { self == .fullScreen ? "Full-screen apps" : "Any app in front" }
}

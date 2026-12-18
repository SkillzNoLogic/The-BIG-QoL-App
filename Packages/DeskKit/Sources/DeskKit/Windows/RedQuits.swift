import AppKit
import SwiftUI
import QoLCore

/// What we know about an app some time after its close button was clicked.
struct CloseObservation: Equatable {
    var clickedWindowExists: Bool
    var hasSheet: Bool
    /// Windows left, including minimised, full-screen and other-Space ones.
    var otherWindows: Int
    var appHidden: Bool
    var responded = true
}

enum CloseDecision: Equatable { case wait, quit, leave }

enum RedQuitLogic {
    static let maxWait: TimeInterval = 120
    /// `elapsed` since the click; `delay` is the grace period chosen by the user.
    static func decide(_ o: CloseObservation, elapsed: TimeInterval, delay: TimeInterval) -> CloseDecision {
        if o.appHidden { return .leave }
        if !o.responded { return elapsed < maxWait ? .wait : .leave } // hung or busy: we know nothing, so do nothing
        if o.otherWindows > 0 { return .leave }
        if o.clickedWindowExists {
            if o.hasSheet { return elapsed < maxWait ? .wait : .leave } // "Do you want to save?"
            return elapsed < delay + 2 ? .wait : .leave                 // slow to close, or it only hid itself
        }
        return elapsed >= delay ? .quit : .wait
    }
}

final class RedQuitsFeature: Feature {
    static let defaultExclusions = ["com.apple.finder", "com.apple.Music", "com.spotify.client", "com.apple.mail", "com.apple.MobileSMS",
                                    "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram",
                                    "com.microsoft.teams2", "com.apple.podcasts", "com.docker.docker"]
    @Setting("red-quits.excluded") var excluded: [String] = RedQuitsFeature.defaultExclusions
    @Setting("red-quits.delay") var delay = 1.0
    @Setting("red-quits.scope") var scope = AppScope.allExcept
    @Setting("red-quits.included") var included: [String] = []
    @Setting("red-quits.action") var action = RedQuitAction.quit
    @Setting("red-quits.countMinimized") var countMinimized = true
    @Setting("red-quits.toasts") var toasts = false
    @Setting("red-quits.sound") var sound = SoundChoice.none
    private var tap: UUID?
    private var pending: [pid_t: Task<Void, Never>] = [:]
    private var press: (pid: pid_t, id: CGWindowID, button: CGRect)?
    private var serial = 0

    init() {
        super.init(FeatureInfo(
            id: "red-quits", title: "Red Button Quits",
            summary: "Closing an app's last window with the red button quits the app.",
            icon: "xmark.circle.fill", category: .windows, permissions: [.accessibility], keywords: ["close", "quit", "swift quit", "redquits"],
            limitations: "Apps are asked to quit normally and may still show a save dialog or refuse. Menu bar apps are never touched. Music, chat and mail apps are excluded at first; edit the list below."))
    }
    override func start() throws {
        tap = try EventHub.shared.add([.leftMouseDown, .leftMouseUp], priority: -10) { [weak self] t, e in
            t == .leftMouseDown ? self?.down(e.location) : self?.up(e.location)
            return .pass
        }
    }
    override func stop() {
        EventHub.shared.remove(tap); tap = nil
        pending.values.forEach { $0.cancel() }; pending = [:]; press = nil; serial += 1
    }

    private func down(_ p: CGPoint) {
        press = nil; serial += 1
        // Traffic lights sit in the top left corner: skip the AX round trip for every other click.
        guard let w = WindowList.topmost(at: p, in: WindowList.all()), p.x - w.bounds.minX < 110, p.y - w.bounds.minY < 70 else { return }
        let app = NSRunningApplication(processIdentifier: w.pid)
        guard app?.activationPolicy == .regular, applies(to: app?.bundleIdentifier) else { return }
        let n = serial
        background({ () -> CGRect? in
            guard let win = AX.window(w.pid, id: w.id), let b = AX.element(win.element, kAXCloseButtonAttribute),
                  let f = AX.frame(b), f.insetBy(dx: -2, dy: -2).contains(p) else { return nil }
            return f
        }) { [weak self] f in
            guard let self, let f, serial == n else { return }
            press = (w.pid, w.id, f)
            if releasedSerial == n, let r = releasedAt { finish(r) } // the button came up before AX answered
        }
    }
    func applies(to bundleID: String?) -> Bool {
        scope == .allExcept ? !excluded.contains(bundleID ?? "") : included.contains(bundleID ?? "")
    }
    private var releasedSerial = -1
    private var releasedAt: CGPoint?
    private func up(_ p: CGPoint) {
        releasedSerial = serial; releasedAt = p
        if press != nil { finish(p) }
    }
    private func finish(_ p: CGPoint) {
        guard let c = press else { return }
        press = nil
        if c.button.insetBy(dx: -3, dy: -3).contains(p) { watch(c.pid, c.id) }
    }

    private func watch(_ pid: pid_t, _ id: CGWindowID) {
        pending[pid]?.cancel()
        let t0 = ProcessInfo.processInfo.systemUptime, delay = delay, countMinimized = countMinimized
        pending[pid] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { break }
                let hidden = app.isHidden
                let o = await withCheckedContinuation { c in AX.queue.async { c.resume(returning: Self.observe(pid, clicked: id, hidden: hidden, countMinimized: countMinimized)) } }
                let d = RedQuitLogic.decide(o, elapsed: ProcessInfo.processInfo.systemUptime - t0, delay: delay)
                if d == .wait { continue }
                if d == .quit, !Task.isCancelled, !Settings.isTesting { self?.act(on: app) }
                break
            }
            if !Task.isCancelled { self?.pending[pid] = nil }
        }
    }

    private func act(on app: NSRunningApplication) {
        let name = app.localizedName ?? "the app"
        Log.info("red-quits: \(action.rawValue) \(name)")
        if action == .hide { app.hide() } else { app.terminate() }
        sound.play()
        Notify.toast(toasts, action == .hide ? "Hid \(name)" : "Quit \(name)", icon: "xmark.circle")
    }

    nonisolated static func observe(_ pid: pid_t, clicked: CGWindowID, hidden: Bool, countMinimized: Bool = true) -> CloseObservation {
        var v: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(AX.app(pid), kAXWindowsAttribute as CFString, &v)
        let responded = e == .success || e == .noValue
        let windows = (v as? [AXUIElement] ?? []).map { AXWindow($0, pid: pid) }
        let ids = windows.map(\.id)
        let clickedWin = zip(windows, ids).first { $0.1 == clicked }?.0
        let axOthers = zip(windows, ids).filter {
            $0.1 != clicked && [kAXStandardWindowSubrole, kAXDialogSubrole].contains($0.0.subrole) && (countMinimized || !$0.0.isMinimized)
        }.count
        // Full-screen and other-Space windows are missing from AX. Without the Spaces API count every candidate, i.e. err on not quitting.
        let known = Set(ids.compactMap { $0 })
        let elsewhere = WindowList.all(onScreenOnly: false).filter {
            $0.pid == pid && $0.layer == 0 && $0.id != clicked && !known.contains($0.id) && $0.alpha > 0.01
                && $0.bounds.width > 100 && $0.bounds.height > 80 && (WindowList.isOnSomeSpace($0.id) ?? true)
        }.count
        return CloseObservation(clickedWindowExists: clickedWin != nil || WindowList.isOnSomeSpace(clicked) == true, hasSheet: clickedWin?.hasSheet ?? false,
                                otherWindows: axOthers + elsewhere, appHidden: hidden, responded: responded)
    }

    override var settingsView: AnyView? { AnyView(RedQuitsSettings(f: self).deskSettings()) }
}

/// What happens after the last window closed.
enum RedQuitAction: String, CaseIterable, Codable, Identifiable {
    case quit, hide
    var id: String { rawValue }
    var title: String { self == .quit ? "Quit the app" : "Hide the app" }
}

struct RedQuitsSettings: View {
    @ObservedObject var f: RedQuitsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Behaviour", footer: "Nothing happens while the app still has a hidden or full-screen window, or while it asks about unsaved changes.") {
                TabsRow("After the last window closes", value: $f.action, options: RedQuitAction.allCases, label: { $0 == .quit ? "Quit" : "Hide" },
                        symbol: { $0 == .quit ? "xmark.circle" : "eye.slash" })
                DetailSlider("Wait before quitting", value: $f.delay, in: 0.5...10) { String(format: "%.1f s", $0) }
                ToggleRow("Minimized windows keep the app open", detail: "Off: quit even if only minimized windows are left.", isOn: $f.countMinimized)
            }
            SettingsGroup("Apps") { ScopeRow(scope: $f.scope) }
            if f.scope == .allExcept {
                AppListEditor("Never quit", apps: $f.excluded).transition(.opacity)
                Button("Restore Default List", systemImage: "arrow.counterclockwise") { f.excluded = RedQuitsFeature.defaultExclusions }.labelStyle(.titleAndIcon)
            } else {
                AppListEditor("Only these apps", apps: $f.included, empty: "No apps yet: nothing is quit").transition(.opacity)
            }
            SettingsGroup("Feedback") {
                ToggleRow("Show a message", isOn: $f.toasts)
                SoundRow(value: $f.sound)
            }
        }
        .springAnimation(value: f.scope)
    }
}

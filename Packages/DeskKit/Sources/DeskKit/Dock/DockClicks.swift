import AppKit
import SwiftUI
import QoLCore

enum DockClickAction: String, Codable, CaseIterable, Identifiable {
    case minimize, hide, cycle
    var id: String { rawValue }
    var title: String {
        switch self { case .minimize: "Minimize its windows"; case .hide: "Hide the app"; case .cycle: "Show its next window" }
    }
}

enum DockClickLogic {
    /// What to do after a Dock click, from what was true when the button went down. nil: leave it to the Dock.
    /// `hideWithoutWindows`: hiding also applies when the front app has no window open.
    static func decide(_ choice: DockClickAction, clicked: String?, front: String?, frontHidden: Bool, visibleWindows: Int, excluded: [String],
                       hideWithoutWindows: Bool = false) -> DockClickAction? {
        guard let clicked, !clicked.isEmpty, clicked == front, !frontHidden, !excluded.contains(clicked) else { return nil }
        // No window to act on: the Dock brings back a minimised one or opens a new one, as usual.
        guard visibleWindows > 0 || (choice == .hide && hideWithoutWindows) else { return nil }
        if choice == .cycle, visibleWindows < 2 { return nil }
        return choice
    }
    /// A short press without movement. Long presses open the Dock menu, drags move icons.
    static func isClick(down: CGPoint, up: CGPoint, duration: TimeInterval, longest: TimeInterval = 0.6) -> Bool {
        hypot(up.x - down.x, up.y - down.y) < 6 && duration < longest
    }
}

final class DockClickActionsFeature: Feature {
    @Setting("dock-click-actions.action") var action = DockClickAction.minimize
    @Setting("dock-click-actions.excluded") var excluded: [String] = []
    @Setting("dock-click-actions.scope") var scope = AppScope.allExcept
    @Setting("dock-click-actions.included") var included: [String] = []
    @Setting("dock-click-actions.requireKey") var requireKey = HoldKey.none
    @Setting("dock-click-actions.longest") var longestPress = 0.6
    @Setting("dock-click-actions.hideWithoutWindows") var hideWithoutWindows = false
    @Setting("dock-click-actions.sound") var sound = SoundChoice.none
    private var tap: UUID?
    private var serial = 0
    private var down: (p: CGPoint, at: TimeInterval, pid: pid_t, bundle: String, hidden: Bool)?
    /// Answer of the Dock hit test for the current press: clicked bundle id and visible windows of the front app.
    private var probe: (serial: Int, clicked: String?, windows: Int)?
    private var released: (serial: Int, p: CGPoint, at: TimeInterval)?
    private var dockApp: NSRunningApplication?

    init() {
        super.init(FeatureInfo(
            id: "dock-click-actions", title: "Dock Click Actions",
            summary: "Clicking the Dock icon of the app you are already using minimizes it, hides it or shows its next window.",
            icon: "cursorarrow.click.2", category: .windows, maturity: .beta, permissions: [.accessibility],
            keywords: ["dock", "click", "minimize", "hide", "cycle", "windows taskbar"],
            limitations: "Only when the app is already in front and has a window open on this Space; otherwise the Dock does what it always does, so clicking again brings a minimized window back. Minimize affects the app's windows on the current Space only."))
    }

    override func start() throws {
        tap = try EventHub.shared.add([.leftMouseDown, .leftMouseUp], priority: -10) { [weak self] t, e in
            t == .leftMouseDown ? self?.pressed(e.location) : self?.lifted(e.location)
            return .pass // the Dock still gets the click; we act afterwards
        }
    }
    override func stop() {
        EventHub.shared.remove(tap); tap = nil
        serial += 1; down = nil; probe = nil; released = nil; dockApp = nil
    }

    private func pressed(_ p: CGPoint) {
        serial += 1; probe = nil; released = nil; down = nil
        guard requireKey == .none || NSEvent.modifierFlags.contains(requireKey.nsFlag),
              let front = NSWorkspace.shared.frontmostApplication, let bundle = front.bundleIdentifier,
              scope.includes(bundle, list: scope == .allExcept ? excluded : included), let dock = currentDock() else { return }
        let n = serial, pid = front.processIdentifier, dockPID = dock.processIdentifier
        down = (p, ProcessInfo.processInfo.systemUptime, pid, bundle, front.isHidden)
        background({ () -> (String?, Int) in
            guard let clicked = Self.dockItem(dockPID: dockPID, at: p), clicked == bundle else { return (nil, 0) }
            return (clicked, Self.visibleWindows(pid).count)
        }) { [weak self] r in
            guard let self, isRunning, serial == n else { return }
            probe = (n, r.0, r.1)
            if released?.serial == n { finish() } // the button came up before Accessibility answered
        }
    }
    /// The Dock restarts now and then (Dock Tweaks, Fixed Space Order); look it up again when it does.
    private func currentDock() -> NSRunningApplication? {
        if dockApp?.isTerminated ?? true { dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first }
        return dockApp
    }
    private func lifted(_ p: CGPoint) {
        guard down != nil else { return }
        released = (serial, p, ProcessInfo.processInfo.systemUptime)
        if probe?.serial == serial { finish() }
    }
    private func finish() {
        guard let d = down, let r = released, let pr = probe, r.serial == pr.serial else { return }
        down = nil; released = nil; probe = nil
        guard DockClickLogic.isClick(down: d.p, up: r.p, duration: r.at - d.at, longest: longestPress),
              let a = DockClickLogic.decide(action, clicked: pr.clicked, front: d.bundle, frontHidden: d.hidden, visibleWindows: pr.windows,
                                            excluded: scope == .allExcept ? excluded : [], hideWithoutWindows: hideWithoutWindows) else { return }
        let pid = d.pid
        sound.play()
        after(0.05) { Self.perform(a, pid: pid) } // after the Dock has handled the same click
    }

    /// Bundle id of the Dock app icon at `p`. Blocks.
    nonisolated static func dockItem(dockPID: pid_t, at p: CGPoint) -> String? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AX.app(dockPID), Float(p.x), Float(p.y), &hit) == .success, var e = hit else { return nil }
        // The hit may be a part of the icon; walk up to the item itself.
        for _ in 0..<3 {
            if AX.string(e, kAXSubroleAttribute) == "AXApplicationDockItem" {
                return (AX.value(e, kAXURLAttribute) as? URL).flatMap { Bundle(url: $0)?.bundleIdentifier }
            }
            guard let parent = AX.element(e, kAXParentAttribute) else { return nil }
            e = parent
        }
        return nil
    }
    /// Standard, not minimised windows on the current Space, front to back. Blocks.
    nonisolated static func visibleWindows(_ pid: pid_t) -> [AXWindow] {
        AX.windows(pid).filter { $0.isStandard && !$0.isMinimized }
    }

    private static func perform(_ a: DockClickAction, pid: pid_t) {
        guard !Settings.isTesting else { return }
        switch a {
        case .hide: NSRunningApplication(processIdentifier: pid)?.hide()
        case .minimize: background({ visibleWindows(pid).forEach { $0.setMinimized(true) } })
        case .cycle:
            background({
                // Raising the backmost window each time steps through all of them.
                guard let w = visibleWindows(pid).last else { return }
                w.raise(); AX.set(w.element, kAXMainAttribute, true as CFBoolean)
            })
        }
    }

    override var settingsView: AnyView? { AnyView(DockClickSettings(f: self).deskSettings()) }
}

struct DockClickSettings: View {
    @ObservedObject var f: DockClickActionsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(footer: "Only when you click the icon of the app that is already in front. Clicking it again brings the app back as usual.") {
                Text("When I click the front app's icon").font(.callout)
                GlassTabs(selection: $f.action, items: DockClickAction.allCases.map { ($0, $0.shortTitle, $0.symbol) })
                    .accessibilityElement(children: .contain).accessibilityLabel("When I click the front app's icon")
                if f.action == .hide { ToggleRow("Hide even without open windows", isOn: $f.hideWithoutWindows).rowTransition() }
            }
            .springAnimation(value: f.action)
            SettingsGroup("Apps") { ScopeRow(scope: $f.scope) }
            if f.scope == .allExcept {
                AppListEditor("Leave alone", apps: $f.excluded, footer: "Clicking these apps' icons does what the Dock normally does.").transition(.opacity)
            } else {
                AppListEditor("Only these apps", apps: $f.included, empty: "No apps yet: the Dock behaves as usual").transition(.opacity)
            }
            SettingsGroup("Trigger", footer: "Longer presses open the Dock menu and are never taken over.") {
                ChoiceRow("Only while holding", value: $f.requireKey, options: HoldKey.allCases.filter { $0 != .fn }, label: \.title)
                DetailSlider("Longest click", value: $f.longestPress, in: 0.2...1.0) { String(format: "%.1f s", $0) }
            }
            SettingsGroup("Feedback") { SoundRow(value: $f.sound) }
        }
        .springAnimation(value: f.scope)
    }
}

extension DockClickAction {
    /// For tabs.
    var shortTitle: String { switch self { case .minimize: "Minimize"; case .hide: "Hide"; case .cycle: "Next window" } }
    var symbol: String { switch self { case .minimize: "minus.rectangle"; case .hide: "eye.slash"; case .cycle: "macwindow.on.rectangle" } }
}

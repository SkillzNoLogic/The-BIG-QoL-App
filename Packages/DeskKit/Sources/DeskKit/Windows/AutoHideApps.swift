import AppKit
import SwiftUI
import QoLCore

struct IdleRule: Codable, Equatable, Identifiable {
    enum Action: String, Codable, CaseIterable { case hide, quit, never
        var title: String { switch self { case .hide: "Hide"; case .quit: "Quit"; case .never: "Leave alone" } } }
    var bundleID: String, minutes: Int = 10, action: Action = .hide
    var id: String { bundleID }
}

struct IdleLogic {
    struct App: Equatable { var pid: pid_t, bundleID: String, hidden: Bool, playing: Bool }
    var lastUsed: [pid_t: TimeInterval] = [:]
    private(set) var handled = Set<pid_t>()
    static let neverQuit: Set<String> = ["com.apple.finder"]

    mutating func used(_ pid: pid_t, _ t: TimeInterval) { lastUsed[pid] = t; handled.remove(pid) }
    mutating func forget(_ pid: pid_t) { lastUsed[pid] = nil; handled.remove(pid) }

    /// Each app is acted on once per idle spell.
    /// `defaultAction` applies to apps without a rule; `spareAudio` also keeps apps playing sound from being hidden.
    mutating func due(_ apps: [App], front: pid_t?, now: TimeInterval, rules: [IdleRule], defaultMinutes: Int?,
                      defaultAction: IdleRule.Action = .hide, spareAudio: Bool = false) -> [(App, IdleRule.Action)] {
        if let front { used(front, now) }
        var out: [(App, IdleRule.Action)] = []
        for a in apps where a.pid != front {
            guard let since = lastUsed[a.pid] else { lastUsed[a.pid] = now; continue } // first seen: start counting
            let rule = rules.first { $0.bundleID == a.bundleID } ?? defaultMinutes.map { IdleRule(bundleID: a.bundleID, minutes: $0, action: defaultAction) }
            guard let rule, rule.action != .never, !handled.contains(a.pid), now - since >= Double(max(1, rule.minutes)) * 60 else { continue }
            // Finder is hidden at most, never quit (it would only relaunch, and the settings promise it).
            let action = rule.action == .quit && Self.neverQuit.contains(a.bundleID) ? IdleRule.Action.hide : rule.action
            if action == .hide && a.hidden { continue }
            if a.playing && (action == .quit || spareAudio) { continue }
            handled.insert(a.pid); out.append((a, action))
        }
        return out
    }
}

final class AutoHideAppsFeature: Feature {
    @Setting("auto-hide-apps.rules") var rules: [IdleRule] = []
    @Setting("auto-hide-apps.all") var allApps = false
    @Setting("auto-hide-apps.minutes") var minutes = 15
    @Setting("auto-hide-apps.allAction") var allAction = IdleRule.Action.hide
    @Setting("auto-hide-apps.spareAudio") var spareAudio = false
    @Setting("auto-hide-apps.includeFinder") var includeFinder = false
    @Setting("auto-hide-apps.interval") var interval = 20.0
    @Setting("auto-hide-apps.toasts") var toasts = false
    private var logic = IdleLogic()
    private var timer: Timer?
    private var observers = Observers()

    init() {
        super.init(FeatureInfo(
            id: "auto-hide-apps", title: "Hide Idle Apps",
            summary: "Hides or quits apps you have not used for a while.",
            icon: "moon.zzz", category: .windows, risk: .caution, keywords: ["idle", "quit", "inactive", "declutter"],
            limitations: "Quitting is a normal quit: an app with unsaved changes asks first. Apps playing sound are not quit."))
    }
    override func start() throws {
        logic = IdleLogic()
        observers.workspace(NSWorkspace.didActivateApplicationNotification) { [weak self] n in
            if let p = n.app?.processIdentifier { self?.logic.used(p, ProcessInfo.processInfo.systemUptime) }
        }
        observers.workspace(NSWorkspace.didDeactivateApplicationNotification) { [weak self] n in
            if let p = n.app?.processIdentifier { self?.logic.used(p, ProcessInfo.processInfo.systemUptime) }
        }
        observers.workspace(NSWorkspace.didTerminateApplicationNotification) { [weak self] n in if let p = n.app?.processIdentifier { self?.logic.forget(p) } }
        timer = every(max(5, interval)) { [weak self] in self?.tick() }
        tick()
    }
    override func stop() { timer?.invalidate(); timer = nil; observers.removeAll(); logic = IdleLogic() }

    private func tick() {
        let playing = AudioActivity.playingPIDs()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() && (includeFinder || $0.bundleIdentifier != "com.apple.finder") }
        let list = apps.map { IdleLogic.App(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier ?? "", hidden: $0.isHidden, playing: playing.contains($0.processIdentifier)) }
        for (a, action) in logic.due(list, front: NSWorkspace.shared.frontmostApplication?.processIdentifier, now: ProcessInfo.processInfo.systemUptime,
                                     rules: rules, defaultMinutes: allApps ? minutes : nil, defaultAction: allAction == .never ? .hide : allAction, spareAudio: spareAudio) {
            guard let app = NSRunningApplication(processIdentifier: a.pid), !Settings.isTesting else { continue }
            if action == .quit { app.terminate() } else { app.hide() }
            Notify.toast(toasts, "\(action == .quit ? "Quit" : "Hid") idle \(app.localizedName ?? "app")", icon: "moon.zzz")
        }
    }
    override var settingsView: AnyView? { AnyView(AutoHideSettings(f: self).deskSettings()) }
}

struct AutoHideSettings: View {
    @ObservedObject var f: AutoHideAppsFeature
    private func add(_ id: String) { if !f.rules.contains(where: { $0.bundleID == id }) { f.rules.append(IdleRule(bundleID: id)) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Rules", footer: "Each listed app is hidden or quit after it has been idle this long. Rules take priority over “All apps”.") {
                if f.rules.isEmpty {
                    EmptyStateView("No rules yet", message: "Hide or quit an app after it sits unused.", symbol: "moon.zzz",
                                   action: ("Add App…", { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier { add(id) } }))
                        .padding(-12).transition(.opacity)
                } else {
                    ForEach($f.rules) { $r in
                        HStack {
                            AppIcon(bundleID: r.bundleID); Text(AppNames.name(r.bundleID)).lineLimit(1); Spacer()
                            Picker("Action", selection: $r.action) { ForEach(IdleRule.Action.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
                            if r.action != .never {
                                Stepper(value: $r.minutes, in: 1...240) {
                                    HStack(spacing: 3) { Text("after"); Text("\(r.minutes)").monospacedDigit().numericTransition(); Text("min") }
                                }
                                .fixedSize().accessibilityLabel("After \(r.minutes) minutes")
                                .transition(.opacity)
                            }
                            RemoveButton("Remove rule for \(AppNames.name(r.bundleID))") { f.rules.removeAll { $0.id == r.id } }
                        }
                        .springAnimation(value: r.minutes, Motion.snappy)
                        .springAnimation(value: r.action)
                        .rowTransition()
                    }
                    AddAppButton { add($0) }
                }
            }
            .springAnimation(value: f.rules.map(\.id))
            SettingsGroup("All apps") {
                ToggleRow("Act on every idle app", detail: "Rules above take priority.", isOn: $f.allApps)
                if f.allApps {
                    Group {
                        TabsRow("Action", value: $f.allAction, options: [IdleRule.Action.hide, .quit], label: \.title,
                                symbol: { $0 == .hide ? "eye.slash" : "xmark.circle" })
                        DetailSlider("After", value: .double($f.minutes), in: 1...120) { "\(Int($0)) min" }
                    }
                    .rowTransition()
                }
            }
            .springAnimation(value: f.allApps)
            SettingsGroup("Behaviour", footer: "Apps playing sound are never quit.") {
                ToggleRow("Don't hide apps playing sound", isOn: $f.spareAudio)
                ToggleRow("Include Finder", detail: "Finder can be hidden but is never quit.", isOn: $f.includeFinder)
                DetailSlider("Check every", value: $f.interval, in: 5...120) { "\(Int($0)) s" }
            }
            SettingsGroup("Feedback") { ToggleRow("Tell me when an app is hidden or quit", isOn: $f.toasts) }
        }
    }
}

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

    mutating func used(_ pid: pid_t, _ t: TimeInterval) { lastUsed[pid] = t; handled.remove(pid) }
    mutating func forget(_ pid: pid_t) { lastUsed[pid] = nil; handled.remove(pid) }

    /// Each app is acted on once per idle spell.
    mutating func due(_ apps: [App], front: pid_t?, now: TimeInterval, rules: [IdleRule], defaultMinutes: Int?) -> [(App, IdleRule.Action)] {
        if let front { used(front, now) }
        var out: [(App, IdleRule.Action)] = []
        for a in apps where a.pid != front {
            guard let since = lastUsed[a.pid] else { lastUsed[a.pid] = now; continue } // first seen: start counting
            let rule = rules.first { $0.bundleID == a.bundleID } ?? defaultMinutes.map { IdleRule(bundleID: a.bundleID, minutes: $0, action: .hide) }
            guard let rule, rule.action != .never, !handled.contains(a.pid), now - since >= Double(max(1, rule.minutes)) * 60 else { continue }
            if rule.action == .hide && a.hidden { continue }
            if rule.action == .quit && a.playing { continue }
            handled.insert(a.pid); out.append((a, rule.action))
        }
        return out
    }
}

final class AutoHideAppsFeature: Feature {
    @Setting("auto-hide-apps.rules") var rules: [IdleRule] = []
    @Setting("auto-hide-apps.all") var allApps = false
    @Setting("auto-hide-apps.minutes") var minutes = 15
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
        timer = every(20) { [weak self] in self?.tick() }
        tick()
    }
    override func stop() { timer?.invalidate(); timer = nil; observers.removeAll(); logic = IdleLogic() }

    private func tick() {
        let playing = AudioActivity.playingPIDs()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() && $0.bundleIdentifier != "com.apple.finder" }
        let list = apps.map { IdleLogic.App(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier ?? "", hidden: $0.isHidden, playing: playing.contains($0.processIdentifier)) }
        for (a, action) in logic.due(list, front: NSWorkspace.shared.frontmostApplication?.processIdentifier, now: ProcessInfo.processInfo.systemUptime,
                                     rules: rules, defaultMinutes: allApps ? minutes : nil) {
            guard let app = NSRunningApplication(processIdentifier: a.pid), !Settings.isTesting else { continue }
            if action == .quit { app.terminate() } else { app.hide() }
        }
    }
    override var settingsView: AnyView? { AnyView(AutoHideSettings(f: self)) }
}

struct AutoHideSettings: View {
    @ObservedObject var f: AutoHideAppsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("All apps") {
                SettingsRow("Hide every idle app", detail: "Rules below take priority.") { Toggle("Hide every idle app", isOn: $f.allApps).toggleStyle(.switch) }
                if f.allApps { SliderRow("After", value: .double($f.minutes), in: 1...120) { "\(Int($0)) min" } }
            }
            SettingsGroup("Rules") {
                if f.rules.isEmpty { Text("No rules yet").foregroundStyle(.secondary) }
                ForEach($f.rules) { $r in
                    HStack {
                        AppIcon(bundleID: r.bundleID); Text(AppNames.name(r.bundleID)).lineLimit(1); Spacer()
                        Picker("Action", selection: $r.action) { ForEach(IdleRule.Action.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
                        if r.action != .never { Stepper("after \(r.minutes) min", value: $r.minutes, in: 1...240).fixedSize() }
                        Button { f.rules.removeAll { $0.id == r.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove rule")
                    }
                }
                AddAppButton { id in if !f.rules.contains(where: { $0.bundleID == id }) { f.rules.append(IdleRule(bundleID: id)) } }
            }
        }
    }
}

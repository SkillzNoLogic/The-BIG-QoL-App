import SwiftUI
import QoLCore

/// A running app with a Dock icon, as far as quitting is concerned.
struct QuitCandidate: Identifiable, Equatable, Sendable {
    let pid: Int32, bundleID: String?, name: String, path: String?
    /// Hidden with ⌘H. Only used by Quit Hidden Apps.
    var hidden = false
    var launched: Date?
    var id: Int32 { pid }
    /// The same process: hiding or showing an app does not make it another one.
    static func == (a: Self, b: Self) -> Bool { a.pid == b.pid && a.bundleID == b.bundleID && a.name == b.name && a.path == b.path }
    /// What the exclusion list stores: the bundle id, or the bundle path for the rare app without one.
    var key: String { bundleID ?? path ?? name }
}

/// Which apps a quit command would touch. Pure, so that it can be tested without quitting anything.
enum QuitPlan {
    enum Mode: Sendable { case all, allButFrontmost, hidden }
    enum Sort: String, Codable, CaseIterable, Identifiable, Sendable { case name = "Name", recent = "Recently opened first"; var id: String { rawValue } }
    /// Never quit by this feature, whatever the user's list says.
    static let alwaysKept: Set<String> = ["com.apple.finder"]

    /// Why an app is never quit by this feature, or nil.
    static func keptReason(_ a: QuitCandidate, excluded: Set<String>, selfPID: Int32, selfBundle: String?, keepApple: Bool = false) -> String? {
        if a.pid == selfPID || (selfBundle != nil && a.bundleID == selfBundle) { return "This app" }
        if let b = a.bundleID, alwaysKept.contains(b) { return "Part of macOS" }
        if excluded.contains(a.key) { return "On your keep-open list" }
        if keepApple, a.bundleID?.lowercased().hasPrefix("com.apple.") == true { return "Made by Apple" }
        return nil
    }
    /// The app the user was in: the frontmost one, or the last one before this app came to the front (e.g. through the launcher).
    static func frontmost(current: Int32?, lastOther: Int32?, selfPID: Int32) -> Int32? {
        if let c = current, c != selfPID { return c }
        return lastOther
    }
    static func targets(_ apps: [QuitCandidate], mode: Mode, frontmost: Int32?, excluded: Set<String>, selfPID: Int32, selfBundle: String?, keepApple: Bool = false) -> [QuitCandidate] {
        apps.filter { a in
            keptReason(a, excluded: excluded, selfPID: selfPID, selfBundle: selfBundle, keepApple: keepApple) == nil && !(mode == .allButFrontmost && a.pid == frontmost)
                && (mode != .hidden || (a.hidden && a.pid != frontmost))
        }
    }
    static func sorted(_ apps: [QuitCandidate], by s: Sort) -> [QuitCandidate] {
        apps.sorted { a, b in
            if s == .recent, a.launched != b.launched { return (a.launched ?? .distantPast) > (b.launched ?? .distantPast) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    /// Apps that were asked to quit and are still there, the same process (pid and bundle) as when asked.
    static func stillRunning(asked: [QuitCandidate], now: [QuitCandidate]) -> [QuitCandidate] {
        let live = Set(now.map { "\($0.pid)/\($0.key)" })
        return asked.filter { live.contains("\($0.pid)/\($0.key)") }
    }
    static func list(_ apps: [QuitCandidate], max: Int = 15) -> String {
        let names = apps.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return names.prefix(max).map { "• \($0)" }.joined(separator: "\n") + (names.count > max ? "\n…and \(names.count - max) more" : "")
    }
}

@MainActor final class QuitApps: Feature {
    @Setting("quit-apps.excluded") var excluded: [String] = []
    @Setting("quit-apps.timeout") var timeout = 10.0
    @Setting("quit-apps.sort") var sort: QuitPlan.Sort = .name
    @Setting("quit-apps.offer-force") var offerForce = true
    @Setting("quit-apps.keep-apple") var keepApple = false
    @Setting("quit-apps.notify") var notify = true
    @Published private(set) var apps: [QuitCandidate] = []
    /// Asked to quit, waited for `timeout`, still running.
    @Published private(set) var stuck: [QuitCandidate] = []
    @Published private(set) var waiting = 0
    @Published var message: String?
    private var icons: [Int32: NSImage] = [:]
    private var observers: [NSObjectProtocol] = []
    private var lastOther: Int32?
    private lazy var window = CareWindow()

    init() { super.init(FeatureInfo(id: "quit-apps", title: "Quit Apps", summary: "Lists the open apps and quits one, all of them, or all but the one you are using. Finder, this app and apps on your keep-open list stay open.", icon: "xmark.app", category: .system, risk: .caution,
        keywords: ["quit all", "close all apps", "force quit", "quit others", "hide others"],
        limitations: "Apps are asked to quit, as with ⌘Q: an app with unsaved work may wait for you to answer it, and some refuse. Only those still open after the wait are offered for Force Quit, which loses unsaved work. Menu-bar-only apps and background processes are not listed; see Processes for those.")) }

    override func start() throws {
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } })
        }
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { if let pid, pid != getpid() { self?.lastOther = pid } }
        })
        lastOther = NSWorkspace.shared.frontmostApplication.map(\.processIdentifier).flatMap { $0 == getpid() ? nil : $0 }
        refresh()
    }
    override func stop() {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver); observers = []
        apps = []; stuck = []; icons = [:]; waiting = 0; message = nil; window.close()
    }

    func refresh() {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }
        apps = QuitPlan.sorted(running.map { QuitCandidate(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName ?? $0.bundleURL?.deletingPathExtension().lastPathComponent ?? "pid \($0.processIdentifier)", path: $0.bundleURL?.path, hidden: $0.isHidden, launched: $0.launchDate) }, by: sort)
        icons = Dictionary(running.compactMap { a in a.icon.map { (a.processIdentifier, $0) } }, uniquingKeysWith: { a, _ in a })
        stuck = QuitPlan.stillRunning(asked: stuck, now: apps)
    }
    func icon(_ a: QuitCandidate) -> NSImage? { icons[a.pid] }
    func keptReason(_ a: QuitCandidate, ignoringList: Bool = false) -> String? { QuitPlan.keptReason(a, excluded: ignoringList ? [] : Set(excluded), selfPID: getpid(), selfBundle: Bundle.main.bundleIdentifier, keepApple: keepApple && !ignoringList) }
    var frontmostPID: Int32? { QuitPlan.frontmost(current: NSWorkspace.shared.frontmostApplication?.processIdentifier, lastOther: lastOther, selfPID: getpid()) }
    func targets(_ mode: QuitPlan.Mode) -> [QuitCandidate] {
        refresh()
        return QuitPlan.targets(apps, mode: mode, frontmost: frontmostPID, excluded: Set(excluded), selfPID: getpid(), selfBundle: Bundle.main.bundleIdentifier, keepApple: keepApple)
    }
    func setExcluded(_ a: QuitCandidate, _ on: Bool) { if on { if !excluded.contains(a.key) { excluded.append(a.key) } } else { excluded.removeAll { $0 == a.key } } }
    func addExclusion() { guard let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier else { return }; if !excluded.contains(id) { excluded.append(id) } }

    /// The running app object, only if it is still the same app that was listed.
    private func running(_ a: QuitCandidate) -> NSRunningApplication? {
        guard let r = NSRunningApplication(processIdentifier: a.pid), !r.isTerminated, r.bundleIdentifier == a.bundleID else { return nil }
        return r
    }
    func quitOne(_ a: QuitCandidate) {
        // The keep-open list guards against Quit All and Quit Others; quitting one app by hand is always allowed.
        if let r = keptReason(a, ignoringList: true) { message = "\(a.name) is kept open: \(r.lowercased())."; return }
        quit([a])
    }
    func quitMany(_ mode: QuitPlan.Mode) {
        guard isRunning else { return }
        let t = targets(mode)
        guard !t.isEmpty else { let m = mode == .hidden ? "No hidden apps to quit" : "No apps to quit"; message = m + "."; Toast.show(m, icon: "xmark.app"); return }
        let kept = apps.filter { a in !t.contains(a) }.map(\.name), s = t.count == 1 ? "" : "s"
        guard confirm(mode == .all ? "Quit \(t.count) app\(s)?" : mode == .hidden ? "Quit \(t.count) hidden app\(s)?" : "Quit \(t.count) other app\(s)?",
                      QuitPlan.list(t) + "\n\nEach app is asked to quit and may ask you to save first." + (kept.isEmpty ? "" : "\nStays open: " + kept.joined(separator: ", ") + "."),
                      button: "Quit", destructive: false) else { return }
        quit(t)
    }
    /// Asks politely, waits, then offers Force Quit for what is left.
    private func quit(_ list: [QuitCandidate]) {
        message = nil
        var asked: [QuitCandidate] = [], refused: [String] = []
        for a in list { guard let r = running(a) else { continue }; if r.terminate() { asked.append(a) } else { refused.append(a.name) } }
        if !refused.isEmpty { message = "Did not accept the request: " + refused.joined(separator: ", ") + "." }
        guard !asked.isEmpty else { return }
        waiting += asked.count
        let wait = max(2, timeout)
        Task { [weak self] in
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.isRunning else { return }
                self.refresh()
                if QuitPlan.stillRunning(asked: asked, now: self.apps).isEmpty { break }
            }
            guard let self, self.isRunning else { return }
            self.waiting = max(0, self.waiting - asked.count)
            let left = QuitPlan.stillRunning(asked: asked, now: self.apps)
            if self.offerForce { self.stuck = (self.stuck + left.filter { !self.stuck.contains($0) }) }
            let done = asked.count - left.count
            if done > 0, self.notify { Toast.show("Quit \(done) app\(done == 1 ? "" : "s")", icon: "xmark.app") }
            if !left.isEmpty { self.message = "Still open after \(Int(wait)) s: " + left.map(\.name).joined(separator: ", ") + ". They may be waiting for you to save." }
        }
    }
    func forceQuitStuck() {
        refresh()
        let left = stuck.filter { running($0) != nil }
        guard !left.isEmpty else { stuck = []; return }
        guard confirm("Force \(left.count) app\(left.count == 1 ? "" : "s") to quit?", QuitPlan.list(left) + "\n\nThey stop at once. Unsaved work in them is lost.", button: "Force Quit") else { return }
        var failed: [String] = []
        for a in left { if running(a)?.forceTerminate() != true { failed.append(a.name) } }
        stuck = []
        message = failed.isEmpty ? nil : "Could not force quit: " + failed.joined(separator: ", ") + "."
    }

    override var settingsView: AnyView? { AnyView(QuitAppsView(f: self).careControls()) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "quit-apps.open", title: "Show Open Apps", icon: "xmark.app", keywords: ["quit apps"]) { [weak self] in guard let self else { return }; self.refresh(); self.window.show("Quit Apps", size: CGSize(width: 520, height: 560)) { QuitAppsView(f: self) } },
        QoLCommand(id: "quit-apps.quit-all", title: "Quit All Apps", subtitle: "Keeps Finder, this app and your keep-open list", icon: "xmark.square", keywords: ["close all"], isDestructive: true) { [weak self] in self?.quitMany(.all) },
        QoLCommand(id: "quit-apps.quit-others", title: "Quit Other Apps", subtitle: "All but the app you are using", icon: "xmark.square.fill", keywords: ["quit all but", "close others"], isDestructive: true) { [weak self] in self?.quitMany(.allButFrontmost) },
        QoLCommand(id: "quit-apps.quit-hidden", title: "Quit Hidden Apps", subtitle: "Apps you hid with ⌘H", icon: "eye.slash", keywords: ["quit hidden", "close hidden"], isDestructive: true) { [weak self] in self?.quitMany(.hidden) },
    ] }
}

struct QuitAppsView: View {
    @ObservedObject var f: QuitApps
    var body: some View {
        MainActionCard("\(f.apps.count) app\(f.apps.count == 1 ? "" : "s") open", detail: "Apps are asked to quit and may ask you to save. Finder, this app and your keep-open list stay open.",
                       symbol: "xmark.app.fill", color: .red, busy: f.waiting > 0) {
            Button("Quit All…", systemImage: "xmark.square") { f.quitMany(.all) }.destructiveAction().disabled(!f.isRunning)
        }
        SettingsGroup("Open apps") {
            HStack {
                if f.waiting > 0 { ProgressView().controlSize(.small); Text("Waiting for apps to quit…").foregroundStyle(.secondary).streamIn() }
                Spacer()
                Button("Quit Hidden…") { f.quitMany(.hidden) }.disabled(!f.apps.contains(where: \.hidden)); Button("Quit Others…") { f.quitMany(.allButFrontmost) }
            }.disabled(!f.isRunning)
            if let m = f.message { StatusStrip(m, symbol: "exclamationmark.triangle.fill", color: .orange) }
            if !f.stuck.isEmpty {
                StatusStrip("Did not quit: " + f.stuck.map(\.name).joined(separator: ", "), symbol: "hourglass", color: .orange) {
                    Button("Force Quit…", role: .destructive) { f.forceQuitStuck() }.destructiveAction()
                }
            }
            if f.apps.isEmpty { EmptyStateView("No apps open", message: "Everything is already closed.", symbol: "checkmark.seal").bounceOnAppear() }
            else { ScrollView { LazyVStack(spacing: 4) { ForEach(f.apps) { a in row(a).streamIn() } }.padding(.trailing, 8) }.frame(height: min(380, CGFloat(max(f.apps.count, 1)) * 36)) }
        }
        .springAnimation(value: f.apps.count)
        .springAnimation(value: f.stuck.count)
        .springAnimation(value: f.message)
        .onAppear { if f.isRunning { f.refresh() } }
        SettingsGroup("Keep open", footer: "Apps on this list are never quit by Quit All or Quit Others.") {
            ForEach(f.excluded, id: \.self) { k in
                HStack { RemoveButton(f.apps.first { $0.key == k }?.name ?? k) { Motion.animate { f.excluded.removeAll { $0 == k } } }; Text(f.apps.first { $0.key == k }?.name ?? k).lineLimit(1); Spacer() }.streamIn()
            }
            HStack { Button("Add App…", systemImage: "plus") { f.addExclusion() }; Spacer() }
            SettingsRow("Also keep Apple's apps open", detail: "Mail, Music, Safari and other apps made by Apple stay open on Quit All, Quit Others and Quit Hidden.") { Toggle("Also keep Apple's apps open", isOn: $f.keepApple).toggleStyle(.switch) }
        }.springAnimation(value: f.excluded)
        SettingsGroup("Display") {
            SettingsRow("Sort open apps") { GlassTabs(selection: Binding(get: { f.sort }, set: { f.sort = $0; f.refresh() }), items: QuitPlan.Sort.allCases.map { ($0, $0.rawValue, nil) }) }
        }
        SettingsGroup("Advanced", footer: "Force Quit always asks first and loses unsaved work in the apps it stops.") {
            SettingsRow("Offer Force Quit", detail: "For apps still open after the wait. Off: they are only named.") { Toggle("Offer Force Quit", isOn: $f.offerForce).toggleStyle(.switch) }
            SliderRow("Wait before offering Force Quit", value: $f.timeout, in: 3...60) { "\(Int($0)) s" }
            SettingsRow("Show a message when apps quit") { Toggle("Show a message when apps quit", isOn: $f.notify).toggleStyle(.switch) }
        }
    }
    private func row(_ a: QuitCandidate) -> some View {
        let kept = f.keptReason(a)
        return HStack {
            if let i = f.icon(a) { Image(nsImage: i).resizable().frame(width: 26, height: 26).accessibilityHidden(true) } else { IconTile("app.fill", color: .gray, size: 26) }
            Text(a.name).lineLimit(1).help(a.path ?? a.name)
            if a.pid == f.frontmostPID { GlassBadge("in use", color: .blue) }
            if a.hidden { GlassBadge("hidden") }
            if let k = kept { GlassBadge(k, color: .green) }
            Spacer()
            if a.bundleID.map({ !QuitPlan.alwaysKept.contains($0) }) ?? true, a.pid != getpid() {
                Toggle("Keep open", isOn: Binding(get: { f.excluded.contains(a.key) }, set: { f.setExcluded(a, $0) })).toggleStyle(.checkbox).font(.caption)
            }
            Button("Quit") { f.quitOne(a) }.disabled(f.keptReason(a, ignoringList: true) != nil || !f.isRunning)
        }
    }
}

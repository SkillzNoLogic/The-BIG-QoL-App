import SwiftUI
import QoLCore

@MainActor final class StartupManager: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["startup-manager.apps", "startup-manager.last", "startup-manager.sort"] }
    @Setting("startup-manager.apps") var delayed: [DelayedApp] = []
    @Setting("startup-manager.last") var lastLogin: TimeInterval = 0
    @Published private(set) var items: [StartupItem] = []
    @Published private(set) var background: [StartupScan.BackgroundItem] = []
    @Published private(set) var loginItems: [String]?
    @Published private(set) var busy = false
    @Setting("startup-manager.sort") var sort = "Impact"
    @Setting("startup-manager.show-apple") var showApple = true
    @Setting("startup-manager.kinds") var kinds: [StartupItem.Kind] = StartupItem.Kind.allCases
    @Setting("startup-manager.login-window") var loginWindow = 10.0
    @Setting("startup-manager.skip-on-battery") var skipOnBattery = false
    @Published var message: String?
    private var sequence: Task<Void, Never>?
    private lazy var window = CareWindow()

    init() { super.init(FeatureInfo(id: "startup-manager", title: "Startup Manager", summary: "Shows what starts by itself, turns it on or off, and opens your own apps in order after login.", icon: "power", category: .system, risk: .caution, keywords: ["login items", "launch agents", "startup", "background items", "autostart", "boot"],
        limitations: "Items that apps register with macOS can only be switched in Login Items & Extensions; this app lists them after you enter your password. Items for all users need your password. The impact is an estimate from what an item uses now. The ordered list works when this app itself opens at login.")) }
    override func start() throws { guard !Settings.isTesting else { return }; runSequence() }
    override func stop() { sequence?.cancel(); sequence = nil; items = []; background = []; loginItems = nil; window.close() }

    private func runSequence() {
        let login = LaunchSequence.loginTime()
        guard !delayed.isEmpty, LaunchSequence.shouldRun(login: login, last: lastLogin, now: Date().timeIntervalSince1970, window: loginWindow * 60) else { return }
        lastLogin = login ?? 0
        guard LaunchSequence.allowed(onBattery: PowerReading.read().map { !$0.onAC }, skipOnBattery: skipOnBattery) else { message = "Your startup apps were not opened: the Mac is on battery."; return }
        launch(delayed)
    }
    func launch(_ apps: [DelayedApp]) {
        sequence?.cancel()
        sequence = Task { [weak self] in
            var failed: [String] = []
            for a in apps {
                try? await Task.sleep(for: .seconds(max(0, a.delay))); guard !Task.isCancelled else { return }
                if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.path == a.path }) { continue }
                let c = NSWorkspace.OpenConfiguration(); c.activates = false; c.hides = a.hidden
                do { _ = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: a.path), configuration: c) } catch { failed.append(a.name) }
            }
            if !failed.isEmpty { self?.message = "Could not open: \(failed.joined(separator: ", "))." }
        }
    }
    func refresh() {
        guard !busy else { return }; busy = true
        Task { [weak self] in
            let l = await Task.detached(priority: .userInitiated) { () -> [StartupItem] in
                let lc = "/bin/launchctl", u = Shell.runSync(lc, ["print-disabled", "gui/\(getuid())"], timeout: 10).stdout, s = Shell.runSync(lc, ["print-disabled", "system"], timeout: 10).stdout
                return StartupScan.scan(StartupScan.roots(), userOverrides: StartupScan.parseOverrides(u), systemOverrides: StartupScan.parseOverrides(s), running: StartupScan.parseRunning(Shell.runSync(lc, ["list"], timeout: 10).stdout), procs: Procs.list())
            }.value
            guard let self else { return }; self.items = l; self.busy = false
        }
    }
    var sorted: [StartupItem] { StartupFilter.sorted(StartupFilter.visible(items, showApple: showApple, kinds: kinds), by: sort) }
    var hiddenCount: Int { items.count - StartupFilter.visible(items, showApple: showApple, kinds: kinds).count }
    func set(_ i: StartupItem, _ on: Bool) {
        let warn = i.isApple ? "This one belongs to macOS. Turning it off can break parts of the system.\n\n" : ""
        guard confirm(on ? "Turn on “\(i.name)”?" : "Turn off “\(i.name)”?", warn + (on ? "It will start again by itself." : "It stops now and does not start by itself any more. Features of its app that rely on it, such as updates or syncing, stop working. The file stays in place, so you can turn it on again.") + "\n\n\(i.label)\n\(i.plist)", button: on ? "Turn On" : "Turn Off", destructive: i.isApple) else { objectWillChange.send(); return }
        message = nil
        let cmds = StartupScan.commands(i, enable: on, uid: getuid())
        Task { [weak self] in
            var error: String?
            if i.kind == .daemon {
                let r = await Shell.runAsAdmin(cmds, prompt: "BIG QoL wants to turn \(on ? "on" : "off") \(i.label).")
                if !r.ok { error = CareText.firstLine(r.stderr) }
            } else {
                let r = await Shell.run(cmds[0][0], Array(cmds[0].dropFirst()), timeout: 15)
                if r.ok { _ = await Shell.run(cmds[1][0], Array(cmds[1].dropFirst()), timeout: 15) } else { error = CareText.firstLine(r.stderr) }
            }
            // The second command fails harmlessly when the job is already (un)loaded, so macOS's own record decides.
            let now = StartupScan.parseOverrides(await Shell.run("/bin/launchctl", ["print-disabled", i.domain(getuid())], timeout: 10).stdout)
            if now[i.label] == on { error = nil } else if error == nil { error = "macOS kept the old setting." }
            guard let self else { return }
            if let error { self.message = "Could not change “\(i.name)”: \(error)" }
            self.refresh()
        }
    }
    func loadBackground() {
        Task { [weak self] in
            let r = await Shell.runAsAdmin([["/usr/bin/sfltool", "dumpbtm"]], prompt: "BIG QoL wants to read the list of background items.")
            guard let self else { return }
            if r.ok { self.background = StartupScan.parseBTM(r.stdout, uid: getuid()); if self.background.isEmpty { self.message = "macOS returned no background items in a form this app can read." } } else { self.message = "Could not read background items: \(CareText.firstLine(r.stderr))" }
        }
    }
    /// Asks for permission to control System Events the first time.
    func loadLoginItems() {
        Task { [weak self] in
            let r = await Shell.appleScript("tell application \"System Events\" to get the name of every login item")
            guard let self else { return }
            if r.ok { self.loginItems = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ", ").filter { !$0.isEmpty } } else { self.message = "Could not read login items: \(CareText.firstLine(r.stderr))" }
        }
    }
    override var settingsView: AnyView? { AnyView(StartupView(f: self).careControls()) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "startup-manager.open", title: "Show Startup Items", icon: "power") { [weak self] in guard let self else { return }; self.window.show("Startup Manager") { StartupView(f: self) }; self.refresh() },
        QoLCommand(id: "startup-manager.launch", title: "Open My Startup Apps Now", icon: "play.rectangle.on.rectangle") { [weak self] in guard let self else { return }; self.launch(self.delayed) }] }
}

struct StartupView: View {
    @ObservedObject var f: StartupManager
    var body: some View {
        MainActionCard("Startup items", detail: "Programs that start by themselves at login or boot. Switch off what you don't need.", symbol: "power", color: .orange, busy: f.busy) {
            Button(f.items.isEmpty ? "List Items" : "Refresh", systemImage: "arrow.clockwise") { f.refresh() }.primaryAction().disabled(f.busy || !f.isRunning)
        }
        SettingsGroup("Agents and daemons") {
            HStack {
                GlassTabs(selection: $f.sort, items: [("Impact", "Impact", "flame"), ("Name", "Name", nil), ("Developer", "Developer", nil), ("Kind", "Kind", nil)])
                Spacer()
                if f.busy { ProgressView().controlSize(.small) }
            }
            if let m = f.message { StatusStrip(m, symbol: "exclamationmark.triangle.fill", color: .orange) }
            if f.items.isEmpty, !f.busy { EmptyStateView("Nothing listed yet", message: "Press List Items to see what starts by itself.", symbol: "power") }
            if f.hiddenCount > 0 { HelpText("\(f.hiddenCount) hidden by the display options below.").numericTransition() }
            ForEach(f.sorted) { i in
                HStack(spacing: 10) {
                    IconTile(Self.symbol(i.kind), color: i.isApple ? .gray : Self.color(i.kind), size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) { Text(i.name).lineLimit(1); if i.isApple { GlassBadge("Apple", color: .orange) }; if i.pid != nil { Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.green).accessibilityLabel("Running") } }
                        Text([i.kind.rawValue, i.starts, i.developer].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(i.programMissing ? Color.orange : .secondary).lineLimit(1)
                    }.help(i.label)
                    Spacer(); VStack(alignment: .trailing) { Text(i.impact.text).font(.callout.weight(.medium)); if i.memory > 0 { Text(i.memory.fileSize).font(.caption).foregroundStyle(.secondary).monospacedDigit().numericTransition() } }
                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: i.plist)]) } label: { Image(systemName: "folder") }.buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("Show in Finder").help("Show in Finder")
                    Toggle("\(i.name) starts by itself", isOn: Binding(get: { i.enabled }, set: { f.set(i, $0) })).labelsHidden().toggleStyle(.switch).disabled(!f.isRunning)
                }.streamIn()
            }
        }
        .springAnimation(value: f.sorted.map(\.id))
        .springAnimation(value: f.busy)
        SettingsGroup("Open in order after login", footer: "Each app waits for its own delay after the one before. Turn off the app's own “open at login” so that it does not start twice.") {
            if f.delayed.isEmpty { HelpText("Add apps to open them one after another, so login stays quick.") }
            ForEach($f.delayed) { $a in
                HStack {
                    RemoveButton(a.name) { Motion.animate { f.delayed.removeAll { $0.id == a.id } } }
                    Image(nsImage: NSWorkspace.shared.icon(forFile: a.path)).resizable().frame(width: 22, height: 22).accessibilityHidden(true)
                    Text(a.name).lineLimit(1); Spacer(); ValueStepper("wait \(Int(a.delay)) s", value: $a.delay, in: 0...300, step: 5).monospacedDigit().fixedSize(); Toggle("Hidden", isOn: $a.hidden)
                    Button { move(a, -1) } label: { Image(systemName: "arrow.up") }.accessibilityLabel("Move \(a.name) up"); Button { move(a, 1) } label: { Image(systemName: "arrow.down") }.accessibilityLabel("Move \(a.name) down")
                }.buttonStyle(.borderless).streamIn()
            }
            HStack { Button("Add App…", systemImage: "plus") { if let u = pickApplication() { Motion.animate { f.delayed.append(DelayedApp(path: u.path)) } } }; Button("Sort by Name") { Motion.animate { f.delayed.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending } } }.disabled(f.delayed.count < 2) }
            SettingsRow("Skip on battery power", detail: "Saves energy when you start the Mac unplugged. “Open My Startup Apps Now” still works.") { Toggle("Skip on battery power", isOn: $f.skipOnBattery).toggleStyle(.switch) }
            SliderRow("Only within", value: Binding(get: { f.loginWindow }, set: { f.loginWindow = $0.rounded() }), in: 2...60) { "\(Int($0)) min" }
            HelpText("The list runs only if this app starts within this time after login, so reopening the app later does not open them again.")
        }
        .springAnimation(value: f.delayed.count)
        SettingsGroup("Login items and background items", footer: "macOS lets only its own settings page switch these.") {
            HStack { Button("Open Login Items Settings", systemImage: "gear") { openSettings(Pane.loginItems) }; Button("List Login Items") { f.loadLoginItems() }; Button("List Background Items…") { f.loadBackground() } }.disabled(!f.isRunning)
            if let l = f.loginItems { Text(l.isEmpty ? "No login items." : l.joined(separator: ", ")).streamIn() }
            ForEach(f.background) { b in HStack(spacing: 10) { IconTile("gearshape.2.fill", color: .indigo, size: 22); VStack(alignment: .leading) { Text(b.name.isEmpty ? b.identifier : b.name); Text([b.type, b.developer].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }; Spacer(); GlassBadge(b.enabled && b.allowed ? "On" : "Off", color: b.enabled && b.allowed ? .green : .secondary) }.streamIn() }
        }
        .springAnimation(value: f.background.count)
        .springAnimation(value: f.loginItems)
        SettingsGroup("Display", footer: "Hidden items still start as before; this only changes what is listed.") {
            SettingsRow("Show items that belong to macOS", detail: "Turning those off can break parts of the system.") { Toggle("Show items that belong to macOS", isOn: $f.showApple).toggleStyle(.switch) }
            ForEach(StartupItem.Kind.allCases, id: \.self) { k in
                SettingsRow(k.rawValue) { Toggle(k.rawValue, isOn: Binding(get: { f.kinds.contains(k) }, set: { on in f.kinds = StartupItem.Kind.allCases.filter { $0 == k ? on : f.kinds.contains($0) } })).toggleStyle(.switch) }
            }
        }
    }
    static func symbol(_ k: StartupItem.Kind) -> String { switch k { case .userAgent: "person.fill"; case .globalAgent: "person.2.fill"; case .daemon: "gearshape.2.fill" } }
    static func color(_ k: StartupItem.Kind) -> Color { switch k { case .userAgent: .blue; case .globalAgent: .teal; case .daemon: .orange } }
    private func move(_ a: DelayedApp, _ by: Int) { guard let i = f.delayed.firstIndex(where: { $0.id == a.id }), f.delayed.indices.contains(i + by) else { return }; f.delayed.swapAt(i, i + by) }
}

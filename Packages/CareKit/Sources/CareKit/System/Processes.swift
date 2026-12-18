import SwiftUI
import Darwin
import QoLCore

struct ProcRow: Identifiable, Equatable, Sendable { let pid: Int32, ppid: Int32, user: String, cpu: Double, memory: Int64, path: String
    var id: Int32 { pid }
    var name: String { (path as NSString).lastPathComponent }
    /// The outermost app bundle, so that helpers count towards their app.
    var appPath: String? { path.range(of: ".app/").map { String(path[..<$0.lowerBound]) + ".app" } }
}
struct AppUsage: Identifiable, Equatable, Sendable { let name: String, path: String?, pids: [Int32], cpu: Double, memory: Int64; var id: String { path ?? "\(name)/\(pids.first ?? 0)" } }

enum Procs {
    static let args = ["-axwwo", "pid=,ppid=,pcpu=,rss=,user=,comm="]
    static func parse(_ s: String) -> [ProcRow] {
        s.split(separator: "\n").compactMap { l in
            let c = l.split(maxSplits: 5, omittingEmptySubsequences: true, whereSeparator: { $0 == " " })
            guard c.count == 6, let pid = Int32(c[0]), let pp = Int32(c[1]), let cpu = Double(c[2].replacingOccurrences(of: ",", with: ".")), let rss = Int64(c[3]) else { return nil }
            return ProcRow(pid: pid, ppid: pp, user: String(c[4]), cpu: cpu, memory: rss * 1024, path: c[5].trimmingCharacters(in: .whitespaces))
        }
    }
    /// Activity Monitor's "Memory" figure where allowed (own processes), resident size otherwise.
    static func footprint(_ pid: Int32) -> Int64? {
        var i = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &i) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
        return r == 0 ? Int64(i.ri_phys_footprint) : nil
    }
    static func list() -> [ProcRow] {
        parse(Shell.runSync("/bin/ps", args, timeout: 10).stdout).map { r in footprint(r.pid).map { ProcRow(pid: r.pid, ppid: r.ppid, user: r.user, cpu: r.cpu, memory: $0, path: r.path) } ?? r }
    }
    static func byApp(_ rows: [ProcRow]) -> [AppUsage] {
        Dictionary(grouping: rows) { $0.appPath ?? "pid:\($0.pid)" }.map { k, v in
            let app = v[0].appPath
            return AppUsage(name: app.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? v[0].name, path: app, pids: v.map(\.pid).sorted(), cpu: v.reduce(0) { $0 + $1.cpu }, memory: v.reduce(0) { $0 + $1.memory })
        }
    }
    /// Start time tells a process from a later one that got the same number.
    static func startTime(_ pid: Int32) -> TimeInterval? {
        var k = kinfo_proc(), n = MemoryLayout<kinfo_proc>.stride, mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &k, &n, nil, 0) == 0, n > 0 else { return nil }
        let t = k.kp_proc.p_starttime; return TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1e6
    }
    static let critical: Set<String> = ["kernel_task", "launchd", "WindowServer", "loginwindow", "logd", "opendirectoryd", "configd", "securityd", "tccd", "coreauthd", "powerd", "diskarbitrationd", "fseventsd", "notifyd", "cfprefsd", "syspolicyd", "endpointsecurityd", "hidd", "coreaudiod", "runningboardd", "launchservicesd", "SystemUIServer", "Dock", "Finder", "ControlCenter", "trustd", "secd"]
    /// Why a process must not be stopped.
    static func refusal(_ p: ProcRow, me: String = NSUserName()) -> String? {
        if p.pid <= 1 || critical.contains(p.name) { return "\(p.name) is part of macOS. Stopping it can log you out or lose work." }
        if p.pid == getpid() { return "That is this app." }
        if p.user != me { return "\(p.name) belongs to \(p.user), not to you." }
        return nil
    }
    @MainActor static func stop(_ p: ProcRow, force: Bool) async -> String? {
        if let r = refusal(p) { return r }
        let start = startTime(p.pid)
        guard confirm(force ? "Force \(p.name) to quit?" : "Quit \(p.name)?", "Process \(p.pid), \(p.path)\n\n" + (force ? "It stops at once. Unsaved work in it is lost." : "It is asked to quit and may ask you to save."), button: force ? "Force Quit" : "Quit", destructive: force) else { return nil }
        guard let s = startTime(p.pid), s == start else { return "\(p.name) has already ended." }
        if let a = NSRunningApplication(processIdentifier: p.pid), !force { return a.terminate() ? nil : "\(p.name) did not accept the request." }
        if kill(p.pid, force ? SIGKILL : SIGTERM) != 0 { return "Could not stop \(p.name): \(String(cString: strerror(errno)))" }
        return nil
    }
}

/// Which processes the list shows, in which order. Pure.
enum ProcessList {
    static func shown(_ rows: [ProcRow], search: String, sort: String, limit: Int, mineOnly: Bool, me: String = NSUserName()) -> [ProcRow] {
        let f = rows.filter { r in (!mineOnly || r.user == me) && (search.isEmpty || r.name.localizedCaseInsensitiveContains(search) || String(r.pid) == search) }
        return Array(f.sorted { sort == "Memory" ? $0.memory > $1.memory : sort == "Name" ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.cpu > $1.cpu }.prefix(max(1, limit)))
    }
}

@MainActor final class ProcessManager: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["process-manager.sort"] }
    @Setting("process-manager.sort") var sort = "CPU"
    @Setting("process-manager.interval") var interval = 3.0
    @Setting("process-manager.limit") var limit = 150.0
    @Setting("process-manager.mine-only") var mineOnly = false
    @Setting("process-manager.show-pid") var showPID = true
    @Setting("process-manager.show-user") var showUser = false
    @Published private(set) var rows: [ProcRow] = []
    @Published var search = ""
    @Published var message: String?
    private let ticker = Ticker()
    private var viewers = 0, loading = false
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "process-manager", title: "Processes", summary: "Lists what is running by processor and memory use, and lets you quit it.", icon: "list.bullet.rectangle", category: .system, risk: .caution, keywords: ["task manager", "activity monitor", "kill", "force quit"],
        limitations: "Only your own processes can be stopped. Processes macOS depends on are refused.")) }
    override func stop() { ticker.stop(); rows = []; window.close() }
    /// Refreshes only while somebody is looking.
    func appear() { viewers += 1; guard isRunning, viewers == 1 else { return }; refresh(); startTicker() }
    func disappear() { viewers = max(0, viewers - 1); if viewers == 0 { ticker.stop() } }
    private func startTicker() { ticker.start(every: max(1, interval)) { [weak self] in self?.refresh() } }
    func setInterval(_ s: Double) { interval = s.rounded(); if isRunning, viewers > 0 { startTicker() } }
    override func settingsDidReset() { if viewers > 0 { startTicker() } }
    func refresh() {
        guard !loading else { return }; loading = true
        Task { [weak self] in let r = await Task.detached { Procs.list() }.value; guard let self else { return }; self.loading = false; self.rows = r }
    }
    var shown: [ProcRow] { ProcessList.shown(rows, search: search, sort: sort, limit: Int(limit), mineOnly: mineOnly) }
    func end(_ p: ProcRow, force: Bool) { Task { [weak self] in let m = await Procs.stop(p, force: force); self?.message = m; try? await Task.sleep(for: .seconds(1)); self?.refresh() } }
    override var settingsView: AnyView? { AnyView(ProcessView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "process-manager.open", title: "Show Processes", icon: "list.bullet.rectangle", keywords: ["kill", "force quit"]) { [weak self] in guard let self else { return }; self.window.show("Processes") { ProcessView(f: self) } }] }
}
struct ProcessView: View {
    @ObservedObject var f: ProcessManager
    var body: some View {
        SettingsGroup("Running now", footer: "Processor use is per core: 100% is one core fully busy.") {
            HStack { GlassSearchField("Search name or number", text: $f.search); GlassTabs(selection: $f.sort, items: [("CPU", "CPU", "cpu"), ("Memory", "Memory", "memorychip"), ("Name", "Name", "textformat")]).fixedSize() }
            if let m = f.message { StatusStrip(m, symbol: "exclamationmark.triangle.fill", color: .orange).streamIn() }
            if f.shown.isEmpty, !f.search.isEmpty { EmptyStateView("No matches", message: "No process matches “\(f.search)”.", symbol: "magnifyingglass").streamIn() }
            ScrollView { LazyVStack(spacing: 3) { ForEach(f.shown) { p in
                HStack {
                    Text(p.name).lineLimit(1).help(p.path)
                    if f.showPID { Text("\(p.pid)").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                    if f.showUser { Text(p.user).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer()
                    Text(String(format: "%.1f%%", p.cpu)).monospacedDigit().numericTransition().frame(width: 64, alignment: .trailing); Text(p.memory.fileSize).monospacedDigit().numericTransition().frame(width: 80, alignment: .trailing)
                    Menu { Button("Quit…") { f.end(p, force: false) }; Button("Force Quit…", role: .destructive) { f.end(p, force: true) } } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(Procs.refusal(p) != nil).accessibilityLabel("Actions for \(p.name)")
                }.padding(.vertical, 1).padding(.trailing, 8).streamIn()
            } }.springAnimation(value: f.shown.map(\.id)) }.frame(height: 400)
        }.springAnimation(value: f.message).onAppear { f.appear() }.onDisappear { f.disappear() }
        SettingsGroup("What to show") {
            SettingsRow("Only my processes", detail: "Hides those of the system and other users. Only your own can be stopped anyway.") { Toggle("Only my processes", isOn: $f.mineOnly).toggleStyle(.switch) }
            SliderRow("Show at most", value: Binding(get: { f.limit }, set: { f.limit = ($0 / 10).rounded() * 10 }), in: 20...1000) { "\(Int($0)) rows" }
        }
        SettingsGroup("Display", footer: "The list refreshes only while it is on screen.") {
            SettingsRow("Process number column") { Toggle("Process number column", isOn: $f.showPID).toggleStyle(.switch) }
            SettingsRow("User column") { Toggle("User column", isOn: $f.showUser).toggleStyle(.switch) }
            SliderRow("Refresh every", value: Binding(get: { f.interval }, set: f.setInterval), in: 1...30) { "\(Int($0)) s" }
        }
    }
}

// MARK: - Ports

struct PortRow: Identifiable, Equatable, Sendable { let pid: Int32, command: String, user: String, address: String, port: Int; var proto = "TCP"; var id: String { "\(proto)/\(pid)/\(address)/\(port)" }
    /// Reachable only from this Mac.
    var isLocal: Bool { let a = address.lowercased(); return a.hasPrefix("127.") || a == "[::1]" || a == "::1" || a == "localhost" || a.hasPrefix("[::ffff:127.") }
}
enum Ports {
    static let args = ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcLn"]
    static let udpArgs = ["-nP", "-iUDP", "-F", "pcLn"]
    enum Sort: String, Codable, CaseIterable, Identifiable, Sendable { case port = "Port", name = "Program", pid = "Process number"; var id: String { rawValue } }
    /// Parses `lsof -F`: one field per line, process fields first, then one `n` per socket. Connected UDP sockets (`a->b`) are not waiting and are left out.
    static func parse(_ s: String, proto: String = "TCP") -> [PortRow] {
        var pid: Int32 = 0, cmd = "", user = "", out: [PortRow] = [], seen = Set<String>()
        for l in s.split(separator: "\n") {
            let v = String(l.dropFirst())
            switch l.first {
            case "p": pid = Int32(v) ?? 0; cmd = ""; user = ""
            case "c": cmd = v.replacingOccurrences(of: "\\x20", with: " ")
            case "L": user = v
            case "n":
                guard !v.contains("->"), let i = v.lastIndex(of: ":"), let port = Int(v[v.index(after: i)...]), pid > 0 else { continue }
                let r = PortRow(pid: pid, command: cmd, user: user, address: String(v[..<i]), port: port, proto: proto)
                if seen.insert(r.id).inserted { out.append(r) }
            default: continue
            }
        }
        return out.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }
    static func filter(_ rows: [PortRow], hideLocal: Bool, ignored: [String], sort: Sort) -> [PortRow] {
        let ign = Set(ignored.map { $0.lowercased() })
        return rows.filter { !(hideLocal && $0.isLocal) && !ign.contains($0.command.lowercased()) }.sorted {
            switch sort {
            case .port: ($0.port, $0.proto, $0.pid) < ($1.port, $1.proto, $1.pid)
            case .name: ($0.command.lowercased(), $0.port) < ($1.command.lowercased(), $1.port)
            case .pid: ($0.pid, $0.port) < ($1.pid, $1.port)
            }
        }
    }
}
@MainActor final class PortManager: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["port-manager.sort"] }
    @Setting("port-manager.sort") var sort: Ports.Sort = .port
    @Setting("port-manager.hide-local") var hideLocal = false
    @Setting("port-manager.auto-refresh") var autoRefresh = 0.0
    @Setting("port-manager.ignored") var ignored: [String] = []
    @Setting("port-manager.udp") var udp = false
    @Published private(set) var rows: [PortRow] = []
    @Published private(set) var loaded = false
    @Published var message: String?
    private let ticker = Ticker()
    private var viewers = 0
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "port-manager", title: "Ports", summary: "Shows which programs wait for network connections, and lets you stop them.", icon: "network", category: .system, risk: .caution, keywords: ["port", "localhost", "listening", "kill port"], limitations: "Programs of other users and of the system are not shown without administrator rights.")) }
    override func stop() { ticker.stop(); rows = []; loaded = false; window.close() }
    var shown: [PortRow] { Ports.filter(rows, hideLocal: hideLocal, ignored: ignored, sort: sort) }
    func refresh() {
        let u = udp
        Task { [weak self] in
            let r = await Task.detached { Ports.parse(Shell.runSync("/usr/sbin/lsof", Ports.args, timeout: 20).stdout) + (u ? Ports.parse(Shell.runSync("/usr/sbin/lsof", Ports.udpArgs, timeout: 20).stdout, proto: "UDP") : []) }.value
            self?.rows = r; self?.loaded = true
        }
    }
    func appear() { viewers += 1; guard isRunning else { return }; if viewers == 1 { refresh(); syncTicker() } }
    func disappear() { viewers = max(0, viewers - 1); if viewers == 0 { ticker.stop() } }
    func setAutoRefresh(_ s: Double) { autoRefresh = s.rounded(); syncTicker() }
    override func settingsDidReset() { syncTicker() }
    private func syncTicker() { guard isRunning, viewers > 0, autoRefresh >= 1, !Settings.isTesting else { ticker.stop(); return }; ticker.start(every: autoRefresh) { [weak self] in self?.refresh() } }
    func end(_ r: PortRow, force: Bool) {
        Task { [weak self] in
            let p = await Task.detached { Procs.list().first { $0.pid == r.pid } }.value
            if let p { self?.message = await Procs.stop(p, force: force) } else { self?.message = "\(r.command) has already ended." }
            try? await Task.sleep(for: .seconds(1)); self?.refresh()
        }
    }
    override var settingsView: AnyView? { AnyView(PortView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "port-manager.open", title: "Show Open Ports", icon: "network") { [weak self] in guard let self else { return }; self.window.show("Ports") { PortView(f: self) } }] }
}
struct PortView: View {
    @ObservedObject var f: PortManager
    var body: some View {
        let shown = f.shown
        SettingsGroup("Waiting for connections", footer: "127.0.0.1 and [::1] can be reached from this Mac only. * can be reached from your network, unless the firewall blocks it.") {
            HStack { Text(shown.count == f.rows.count ? "\(f.rows.count) ports" : "\(shown.count) of \(f.rows.count) ports").monospacedDigit().numericTransition().foregroundStyle(.secondary); Spacer(); GlassTabs(selection: $f.sort, items: Ports.Sort.allCases.map { ($0, $0.rawValue, nil) }).fixedSize(); Button("Refresh", systemImage: "arrow.clockwise") { f.refresh() }.disabled(!f.isRunning) }
            if let m = f.message { StatusStrip(m, symbol: "exclamationmark.triangle.fill", color: .orange).streamIn() }
            if f.loaded, shown.isEmpty { EmptyStateView("No open ports", message: "No program is waiting for connections right now.", symbol: "checkmark.shield").streamIn() }
            ForEach(shown) { r in
                HStack { Text(String(r.port)).font(.body.weight(.semibold)).monospacedDigit().frame(width: 60, alignment: .leading); if f.udp { GlassBadge(r.proto, color: r.proto == "UDP" ? .purple : .blue) }; Text(r.command).lineLimit(1); if r.isLocal { GlassBadge("this Mac") } else { GlassBadge("network", color: .orange) }; Text(r.address).font(.caption).foregroundStyle(.secondary); Spacer(); Text("\(r.pid)").monospacedDigit().foregroundStyle(.secondary)
                    Menu("Stop") { Button("Quit…") { f.end(r, force: false) }; Button("Force Quit…", role: .destructive) { f.end(r, force: true) } }.fixedSize() }.streamIn()
            }
        }.springAnimation(value: shown.map(\.id)).springAnimation(value: f.message).onAppear { f.appear() }.onDisappear { f.disappear() }
        SettingsGroup("What to show", footer: "Hidden programs are only left out of this list; nothing is stopped.") {
            SettingsRow("Hide ports only this Mac can reach", detail: "Leaves out 127.0.0.1, localhost and [::1].") { Toggle("Hide ports only this Mac can reach", isOn: $f.hideLocal).toggleStyle(.switch) }
            SettingsRow("Include UDP", detail: "Programs receiving UDP, such as DNS or AirPlay helpers. UDP has no listening state, so every open UDP socket without a fixed peer is listed.") { Toggle("Include UDP", isOn: Binding(get: { f.udp }, set: { f.udp = $0; if f.isRunning { f.refresh() } })).toggleStyle(.switch) }
            HelpText("Programs to hide")
            ListEditor(items: $f.ignored, placeholder: "Program name, e.g. rapportd", label: { $0 })
        }
        SettingsGroup("Refresh") {
            SliderRow("Refresh while shown", value: Binding(get: { f.autoRefresh }, set: f.setAutoRefresh), in: 0...60) { $0 < 1 ? "off" : "\(Int($0)) s" }
        }
    }
}

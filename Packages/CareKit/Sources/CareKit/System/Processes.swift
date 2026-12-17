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

@MainActor final class ProcessManager: Feature {
    @Published private(set) var rows: [ProcRow] = []
    @Published var search = ""
    @Published var sort = "CPU"
    @Published var message: String?
    private let ticker = Ticker()
    private var viewers = 0, loading = false
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "process-manager", title: "Processes", summary: "Lists what is running by processor and memory use, and lets you quit it.", icon: "list.bullet.rectangle", category: .system, risk: .caution, keywords: ["task manager", "activity monitor", "kill", "force quit"],
        limitations: "Only your own processes can be stopped. Processes macOS depends on are refused.")) }
    override func stop() { ticker.stop(); rows = []; window.close() }
    /// Refreshes only while somebody is looking.
    func appear() { viewers += 1; guard isRunning, viewers == 1 else { return }; refresh(); ticker.start(every: 3) { [weak self] in self?.refresh() } }
    func disappear() { viewers = max(0, viewers - 1); if viewers == 0 { ticker.stop() } }
    func refresh() {
        guard !loading else { return }; loading = true
        Task { [weak self] in let r = await Task.detached { Procs.list() }.value; guard let self else { return }; self.loading = false; self.rows = r }
    }
    var shown: [ProcRow] {
        let f = search.isEmpty ? rows : rows.filter { $0.name.localizedCaseInsensitiveContains(search) || String($0.pid) == search }
        return Array(f.sorted { sort == "Memory" ? $0.memory > $1.memory : sort == "Name" ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.cpu > $1.cpu }.prefix(150))
    }
    func end(_ p: ProcRow, force: Bool) { Task { [weak self] in let m = await Procs.stop(p, force: force); self?.message = m; try? await Task.sleep(for: .seconds(1)); self?.refresh() } }
    override var settingsView: AnyView? { AnyView(ProcessView(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "process-manager.open", title: "Show Processes", icon: "list.bullet.rectangle", keywords: ["kill", "force quit"]) { [weak self] in guard let self else { return }; self.window.show("Processes") { ProcessView(f: self) } }] }
}
struct ProcessView: View {
    @ObservedObject var f: ProcessManager
    var body: some View {
        SettingsGroup("Running now", footer: "Processor use is per core: 100% is one core fully busy.") {
            HStack { TextField("Search name or number", text: $f.search).textFieldStyle(.roundedBorder); Picker("Sort by", selection: $f.sort) { ForEach(["CPU", "Memory", "Name"], id: \.self) { Text($0) } }.pickerStyle(.segmented).fixedSize() }
            if let m = f.message { Label(m, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            ScrollView { LazyVStack(spacing: 3) { ForEach(f.shown) { p in
                HStack {
                    Text(p.name).lineLimit(1).help(p.path); Text("\(p.pid)").font(.caption).foregroundStyle(.secondary).monospacedDigit(); Spacer()
                    Text(String(format: "%.1f%%", p.cpu)).monospacedDigit().frame(width: 64, alignment: .trailing); Text(p.memory.fileSize).monospacedDigit().frame(width: 80, alignment: .trailing)
                    Menu { Button("Quit…") { f.end(p, force: false) }; Button("Force Quit…", role: .destructive) { f.end(p, force: true) } } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(Procs.refusal(p) != nil).accessibilityLabel("Actions for \(p.name)")
                }.padding(.trailing, 8)
            } } }.frame(height: 400)
        }.onAppear { f.appear() }.onDisappear { f.disappear() }
    }
}

// MARK: - Ports

struct PortRow: Identifiable, Equatable, Sendable { let pid: Int32, command: String, user: String, address: String, port: Int; var id: String { "\(pid)/\(address)/\(port)" } }
enum Ports {
    static let args = ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcLn"]
    /// Parses `lsof -F`: one field per line, process fields first, then one `n` per socket.
    static func parse(_ s: String) -> [PortRow] {
        var pid: Int32 = 0, cmd = "", user = "", out: [PortRow] = [], seen = Set<String>()
        for l in s.split(separator: "\n") {
            let v = String(l.dropFirst())
            switch l.first {
            case "p": pid = Int32(v) ?? 0; cmd = ""; user = ""
            case "c": cmd = v.replacingOccurrences(of: "\\x20", with: " ")
            case "L": user = v
            case "n":
                guard let i = v.lastIndex(of: ":"), let port = Int(v[v.index(after: i)...]), pid > 0 else { continue }
                let r = PortRow(pid: pid, command: cmd, user: user, address: String(v[..<i]), port: port)
                if seen.insert(r.id).inserted { out.append(r) }
            default: continue
            }
        }
        return out.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }
}
@MainActor final class PortManager: Feature {
    @Published private(set) var rows: [PortRow] = []
    @Published private(set) var loaded = false
    @Published var message: String?
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "port-manager", title: "Ports", summary: "Shows which programs wait for network connections, and lets you stop them.", icon: "network", category: .system, risk: .caution, keywords: ["port", "localhost", "listening", "kill port"], limitations: "Programs of other users and of the system are not shown without administrator rights.")) }
    override func stop() { rows = []; loaded = false; window.close() }
    func refresh() { Task { [weak self] in let r = await Task.detached { Ports.parse(Shell.runSync("/usr/sbin/lsof", Ports.args, timeout: 20).stdout) }.value; self?.rows = r; self?.loaded = true } }
    func end(_ r: PortRow, force: Bool) {
        Task { [weak self] in
            let p = await Task.detached { Procs.list().first { $0.pid == r.pid } }.value
            if let p { self?.message = await Procs.stop(p, force: force) } else { self?.message = "\(r.command) has already ended." }
            try? await Task.sleep(for: .seconds(1)); self?.refresh()
        }
    }
    override var settingsView: AnyView? { AnyView(PortView(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "port-manager.open", title: "Show Open Ports", icon: "network") { [weak self] in guard let self else { return }; self.window.show("Ports") { PortView(f: self) } }] }
}
struct PortView: View {
    @ObservedObject var f: PortManager
    var body: some View {
        SettingsGroup("Waiting for connections", footer: "127.0.0.1 and [::1] can be reached from this Mac only. * can be reached from your network, unless the firewall blocks it.") {
            HStack { Text("\(f.rows.count) ports").foregroundStyle(.secondary); Spacer(); Button("Refresh") { f.refresh() }.disabled(!f.isRunning) }
            if let m = f.message { Label(m, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if f.loaded, f.rows.isEmpty { Text("No open ports.").foregroundStyle(.secondary) }
            ForEach(f.rows) { r in
                HStack { Text(String(r.port)).bold().monospacedDigit().frame(width: 60, alignment: .leading); Text(r.command).lineLimit(1); Text(r.address).font(.caption).foregroundStyle(.secondary); Spacer(); Text("\(r.pid)").monospacedDigit().foregroundStyle(.secondary)
                    Menu("Stop") { Button("Quit…") { f.end(r, force: false) }; Button("Force Quit…", role: .destructive) { f.end(r, force: true) } }.fixedSize() }
            }
        }.onAppear { if f.isRunning { f.refresh() } }
    }
}

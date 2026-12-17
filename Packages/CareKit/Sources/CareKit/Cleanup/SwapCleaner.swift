import SwiftUI
import Darwin
import QoLCore

struct MemoryStatus: Equatable, Sendable {
    var total: Int64 = 0, free: Int64 = 0, app: Int64 = 0, wired: Int64 = 0, compressed: Int64 = 0, cached: Int64 = 0, swapUsed: Int64 = 0, swapTotal: Int64 = 0
    /// 1 normal, 2 warning, 4 critical, as the kernel reports it.
    var pressure = 1
    var used: Int64 { app + wired + compressed }
    var pressureText: String { pressure >= 4 ? "Critical" : pressure >= 2 ? "High" : "Normal" }

    static func read() -> MemoryStatus {
        var m = MemoryStatus(); m.total = Int64(ProcessInfo.processInfo.physicalMemory)
        var sw = xsw_usage(), n = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &sw, &n, nil, 0) == 0 { m.swapUsed = Int64(sw.xsu_used); m.swapTotal = Int64(sw.xsu_total) }
        var p: Int32 = 1; n = 4
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &p, &n, nil, 0) == 0 { m.pressure = Int(p) }
        var s = vm_statistics64(), c = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self(); defer { mach_port_deallocate(mach_task_self_, host) }
        let r = withUnsafeMutablePointer(to: &s) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { host_statistics64(host, HOST_VM_INFO64, $0, &c) } }
        guard r == KERN_SUCCESS else { return m }
        let g = Int64(sysconf(_SC_PAGESIZE))
        m.free = (Int64(s.free_count) - Int64(s.speculative_count)) * g; m.wired = Int64(s.wire_count) * g; m.compressed = Int64(s.compressor_page_count) * g
        m.app = max(0, Int64(s.internal_page_count) - Int64(s.purgeable_count)) * g; m.cached = (Int64(s.external_page_count) + Int64(s.purgeable_count)) * g
        return m
    }
}

/// Decides when automatic mode acts: only after the limit was exceeded several times in a row, then not again for a while.
struct SwapPolicy {
    var limit: Int64, needed = 3, cooldown: TimeInterval = 1800
    private var over = 0, last = Date.distantPast
    init(limit: Int64) { self.limit = limit }
    mutating func shouldAct(_ m: MemoryStatus, now: Date) -> Bool {
        over = m.swapUsed > limit || m.pressure >= 4 ? over + 1 : 0
        guard over >= needed, now.timeIntervalSince(last) >= cooldown else { return false }
        over = 0; last = now; return true
    }
    struct Candidate: Equatable { let id: String; let memory: Int64; let active: Bool }
    /// The biggest app the user opted in that is not in front.
    static func pick(_ c: [Candidate], allowed: Set<String>) -> Candidate? { c.filter { allowed.contains($0.id) && !$0.active }.max { $0.memory < $1.memory } }
}

@MainActor final class SwapCleaner: Feature {
    enum Mode: String, Codable, CaseIterable { case off = "Off", suggest = "Suggest", quit = "Quit chosen apps" }
    struct OptIn: Codable, Hashable { let id: String; let name: String; var relaunch = false }
    @Setting("swap-cleaner.mode") var mode: Mode = .off
    @Setting("swap-cleaner.gigabytes") var gigabytes = 4.0
    @Setting("swap-cleaner.apps") var optIn: [OptIn] = []
    @Published private(set) var status = MemoryStatus()
    @Published private(set) var top: [AppUsage] = []
    @Published private(set) var report: String?
    @Published private(set) var busy = false
    private let ticker = Ticker()
    private var policy = SwapPolicy(limit: 0), loading = false
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "swap-cleaner", title: "Memory and Swap", summary: "Shows memory pressure and swap, which apps cause it, and helps you free it.", icon: "memorychip", category: .cleanup, risk: .caution, keywords: ["swap", "ram", "memory cleaner", "purge", "memory pressure"],
        limitations: "Nobody can delete swap files in use: macOS does that when they are no longer needed. What helps is quitting or reopening big apps, and restarting. “Purge” empties the file cache only; it does not shrink swap and makes the next minutes slower. Some swap is normal and no cause for concern.")) }
    override func start() throws { sync(); refresh() }
    override func stop() { ticker.stop(); top = []; window.close() }
    func setMode(_ m: Mode) { mode = m; if isRunning { sync() } }
    private func sync() {
        policy = SwapPolicy(limit: Int64(gigabytes * 1e9))
        guard !Settings.isTesting, mode != .off else { ticker.stop(); return }
        ticker.start(every: 60) { [weak self] in self?.tick() }
    }
    private func tick() {
        status = .read(); policy.limit = Int64(gigabytes * 1e9)
        guard policy.shouldAct(status, now: Date()) else { return }
        Task { [weak self] in await self?.act() }
    }
    private func act() async {
        await load()
        let apps = NSWorkspace.shared.runningApplications
        let c = top.compactMap { u -> SwapPolicy.Candidate? in
            guard let path = u.path, let a = apps.first(where: { $0.bundleURL?.path == path }), let id = a.bundleIdentifier else { return nil }
            return .init(id: id, memory: u.memory, active: a.isActive)
        }
        let text = "Swap is at \(status.swapUsed.fileSize)."
        if mode == .quit, let p = SwapPolicy.pick(c, allowed: Set(optIn.map(\.id))), let o = optIn.first(where: { $0.id == p.id }) { await quit(o.id, name: o.name, relaunch: o.relaunch); return }
        Toast.show(text + (top.first.map { " \($0.name) uses the most memory (\($0.memory.fileSize))." } ?? ""), icon: "memorychip")
    }
    func refresh() { Task { [weak self] in await self?.load() } }
    private func load() async {
        guard !loading else { return }; loading = true
        let r = await Task.detached { (MemoryStatus.read(), Array(Procs.byApp(Procs.list()).sorted { $0.memory > $1.memory }.prefix(12))) }.value
        loading = false; status = r.0; top = r.1
    }
    static func comparison(_ a: MemoryStatus, _ b: MemoryStatus) -> String {
        "Swap: \(a.swapUsed.fileSize) → \(b.swapUsed.fileSize). Memory in use: \(a.used.fileSize) → \(b.used.fileSize). Pressure: \(a.pressureText.lowercased()) → \(b.pressureText.lowercased())."
    }
    /// Asks politely, never forces: an app with unsaved work stays open.
    private func quit(_ id: String, name: String, relaunch: Bool) async {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: id); guard let a = apps.first else { return }
        busy = true; defer { busy = false }
        let before = MemoryStatus.read(), url = a.bundleURL
        apps.forEach { $0.terminate() }
        for _ in 0..<60 where apps.contains(where: { !$0.isTerminated }) { try? await Task.sleep(for: .milliseconds(500)) }
        guard apps.allSatisfy(\.isTerminated) else { report = "\(name) did not quit. It may be asking about unsaved work."; Toast.show(report!, icon: "exclamationmark.triangle"); return }
        try? await Task.sleep(for: .seconds(4))
        let after = MemoryStatus.read()
        report = "\(relaunch ? "Reopened" : "Quit") \(name). " + Self.comparison(before, after)
        Toast.show("\(relaunch ? "Reopened" : "Quit") \(name): swap \(before.swapUsed.fileSize) → \(after.swapUsed.fileSize)", icon: "memorychip")
        if relaunch, let url { let c = NSWorkspace.OpenConfiguration(); c.activates = false; _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: c) }
        await load()
    }
    func bundle(_ u: AppUsage) -> NSRunningApplication? {
        guard let path = u.path, !path.hasPrefix("/System/Library/") else { return nil } // no path: not an app, and nil would match any process without a bundle
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.path == path && $0.activationPolicy != .prohibited && $0.processIdentifier != getpid() } }
    func ask(_ u: AppUsage, relaunch: Bool) {
        guard let a = bundle(u), let id = a.bundleIdentifier, confirm(relaunch ? "Quit and reopen \(u.name)?" : "Quit \(u.name)?", "It uses \(u.memory.fileSize). It is asked to quit normally and can still ask you to save.", button: relaunch ? "Quit and Reopen" : "Quit", destructive: false) else { return }
        Task { [weak self] in await self?.quit(id, name: u.name, relaunch: relaunch) }
    }
    func purge() {
        guard confirm("Empty the file cache?", "macOS keeps recently used files in spare memory to be faster and gives that memory back when apps need it. Emptying it shows more free memory but rarely helps, and does not reduce swap. Needs your password.", button: "Purge", destructive: false) else { return }
        Task { [weak self] in
            let b = MemoryStatus.read(); self?.busy = true
            let r = await Shell.runAsAdmin([["/usr/sbin/purge"]], prompt: "BIG QoL wants to empty the file cache.")
            let a = MemoryStatus.read(); self?.busy = false
            self?.report = r.ok ? "File cache: \(b.cached.fileSize) → \(a.cached.fileSize). Free: \(b.free.fileSize) → \(a.free.fileSize)." : "Not done: \(CareText.firstLine(r.stderr))"
        }
    }
    override var settingsView: AnyView? { AnyView(SwapView(f: self)) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "swap-cleaner.open", title: "Show Memory and Swap", icon: "memorychip") { [weak self] in guard let self else { return }; self.window.show("Memory and Swap") { SwapView(f: self) }; self.refresh() },
        QoLCommand(id: "swap-cleaner.purge", title: "Purge File Cache…", icon: "wind", isDestructive: true) { [weak self] in self?.purge() }] }
}
struct SwapView: View {
    @ObservedObject var f: SwapCleaner
    var body: some View {
        let s = f.status
        SettingsGroup("Now", footer: "Pressure matters more than free memory. Used swap that stays level does no harm.") {
            HStack(spacing: 24) { stat("Pressure", s.pressureText); stat("Memory in use", "\(s.used.fileSize) of \(s.total.fileSize)"); stat("Compressed", s.compressed.fileSize); stat("Swap", s.swapUsed.fileSize); Spacer(); if f.busy { ProgressView().controlSize(.small) } }
            if let r = f.report { Label(r, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true) }
            HStack { Button("Refresh") { f.refresh() }; Button("Purge File Cache…") { f.purge() }; Spacer(); Button("Restart Mac…") { if confirm("Restart this Mac?", "Restarting is the one sure way to empty swap. Apps can ask you to save first.", button: "Restart", destructive: false) { Task { _ = await Shell.appleScript("tell application \"System Events\" to restart") } } } }.disabled(!f.isRunning || f.busy)
        }
        SettingsGroup("Biggest memory users") {
            if f.top.isEmpty { Text("Press Refresh.").foregroundStyle(.secondary) }
            ForEach(f.top) { u in
                HStack { Text(u.name).lineLimit(1); Spacer(); Text(u.memory.fileSize).monospacedDigit().foregroundStyle(.secondary)
                    if f.bundle(u) != nil { Button("Reopen…") { f.ask(u, relaunch: true) }.help("Quit and open again"); Button("Quit…") { f.ask(u, relaunch: false) } } }
            }
        }
        SettingsGroup("Automatic", footer: "Acts when swap stays above the limit for three minutes, at most twice an hour. Apps are asked to quit, never forced, and the app in front is left alone. Choose only apps you can do without.") {
            SettingsRow("When swap is high") { Picker("When swap is high", selection: Binding(get: { f.mode }, set: f.setMode)) { ForEach(SwapCleaner.Mode.allCases, id: \.self) { Text($0.rawValue) } }.fixedSize() }
            SliderRow("Limit", value: $f.gigabytes, in: 1...32) { "\(Int($0)) GB" }
            if f.mode == .quit {
                ForEach($f.optIn, id: \.id) { $o in HStack { Text(o.name); Spacer(); Toggle("Open again", isOn: $o.relaunch); Button { f.optIn.removeAll { $0.id == o.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Remove \(o.name)") } }
                Button("Add App…") { if let u = pickApplication(), let a = AppInventory.basics(u), !f.optIn.contains(where: { $0.id == a.bundleID }) { f.optIn.append(.init(id: a.bundleID, name: a.name)) } }
            }
        }
    }
    private func stat(_ t: String, _ v: String) -> some View { VStack(alignment: .leading) { Text(t).font(.caption).foregroundStyle(.secondary); Text(v).monospacedDigit().bold() } }
}

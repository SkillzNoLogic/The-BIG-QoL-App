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
    /// Critical memory pressure counts as over the limit even when swap is below it.
    var onPressure = true
    private var over = 0, last = Date.distantPast
    init(limit: Int64) { self.limit = limit }
    mutating func shouldAct(_ m: MemoryStatus, now: Date) -> Bool {
        over = m.swapUsed > limit || (onPressure && m.pressure >= 4) ? over + 1 : 0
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
    @Setting("swap-cleaner.interval") var interval = 60.0
    @Setting("swap-cleaner.needed") var needed = 3.0
    @Setting("swap-cleaner.cooldown") var cooldown = 30.0
    @Setting("swap-cleaner.pressure") var onPressure = true
    @Setting("swap-cleaner.top") var topCount = 12.0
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
    func setInterval(_ s: Double) { interval = (s / 15).rounded() * 15; if isRunning { sync() } }
    override func settingsDidReset() { policy = SwapPolicy(limit: Int64(gigabytes * 1e9)); configure(&policy) }
    private func configure(_ p: inout SwapPolicy) { p.limit = Int64(gigabytes * 1e9); p.needed = max(1, Int(needed)); p.cooldown = max(5, cooldown) * 60; p.onPressure = onPressure }
    private func sync() {
        policy = SwapPolicy(limit: Int64(gigabytes * 1e9)); configure(&policy)
        guard !Settings.isTesting, mode != .off else { ticker.stop(); return }
        ticker.start(every: max(15, interval)) { [weak self] in self?.tick() }
    }
    /// Plain description of when automatic mode acts.
    nonisolated static func ruleText(interval: Double, needed: Int, cooldown: Double, pressure: Bool) -> String {
        let held = Double(max(1, needed)) * max(15, interval)
        let span = held < 120 ? "\(Int(held)) seconds" : "\(Int((held / 60).rounded())) minutes"
        return "Acts when swap stays above the limit\(pressure ? ", or memory pressure stays critical," : "") for \(span), then waits at least \(Int(max(5, cooldown))) minutes before acting again."
    }
    private func tick() {
        status = .read(); configure(&policy)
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
        let n = max(3, Int(topCount))
        let r = await Task.detached { (MemoryStatus.read(), Array(Procs.byApp(Procs.list()).sorted { $0.memory > $1.memory }.prefix(n))) }.value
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
    override var settingsView: AnyView? { AnyView(SwapView(f: self).careControls()) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "swap-cleaner.open", title: "Show Memory and Swap", icon: "memorychip") { [weak self] in guard let self else { return }; self.window.show("Memory and Swap") { SwapView(f: self) }; self.refresh() },
        QoLCommand(id: "swap-cleaner.purge", title: "Purge File Cache…", icon: "wind", isDestructive: true) { [weak self] in self?.purge() }] }
}
struct SwapView: View {
    @ObservedObject var f: SwapCleaner
    var body: some View {
        let s = f.status
        SettingsGroup("Now", footer: "Pressure matters more than free memory. Used swap that stays level does no harm.") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                SummaryTile("Pressure", value: s.pressureText, symbol: "gauge.with.dots.needle.67percent", color: s.pressure >= 4 ? .red : s.pressure >= 2 ? .orange : .green)
                SummaryTile("Memory in use of \(s.total.fileSize)", value: s.used.fileSize, symbol: "memorychip.fill", color: .blue)
                SummaryTile("Compressed", value: s.compressed.fileSize, symbol: "rectangle.compress.vertical", color: .purple)
                SummaryTile("Swap", value: s.swapUsed.fileSize, symbol: "arrow.left.arrow.right", color: .teal)
            }.glassGroup(spacing: 10)
            if f.busy { StatusStrip("Working…", busy: true) }
            if let r = f.report { StatusStrip(r, symbol: "checkmark.circle.fill", color: .green).bounceOnAppear() }
            HStack { Button("Purge File Cache…", systemImage: "wind") { f.purge() }.primaryAction(); Button("Refresh", systemImage: "arrow.clockwise") { f.refresh() }; Spacer(); Button("Restart Mac…") { if confirm("Restart this Mac?", "Restarting is the one sure way to empty swap. Apps can ask you to save first.", button: "Restart", destructive: false) { Task { _ = await Shell.appleScript("tell application \"System Events\" to restart") } } } }.disabled(!f.isRunning || f.busy)
        }
        .springAnimation(value: f.report).springAnimation(value: f.busy)
        SettingsGroup("Biggest memory users") {
            if f.top.isEmpty { EmptyStateView("Not measured yet", message: "Refresh to see which apps use the most memory.", symbol: "memorychip", action: ("Refresh", { f.refresh() })) }
            ForEach(f.top) { u in
                HStack { IconTile("app.fill", color: .gray, size: 20); Text(u.name).lineLimit(1); Spacer(); Text(u.memory.fileSize).monospacedDigit().numericTransition().foregroundStyle(.secondary)
                    if f.bundle(u) != nil { Button("Reopen…") { f.ask(u, relaunch: true) }.help("Quit and open again"); Button("Quit…") { f.ask(u, relaunch: false) } } }.streamIn()
            }
        }.springAnimation(value: f.top.map(\.id))
        SettingsGroup("Automatic", footer: SwapCleaner.ruleText(interval: f.interval, needed: Int(f.needed), cooldown: f.cooldown, pressure: f.onPressure) + " Apps are asked to quit, never forced, and the app in front is left alone. Choose only apps you can do without.") {
            SettingsRow("When swap is high") { GlassTabs(selection: Binding(get: { f.mode }, set: f.setMode), items: SwapCleaner.Mode.allCases.map { ($0, $0.rawValue, nil) }) }
            SliderRow("Limit", value: $f.gigabytes, in: 1...32) { "\(Int($0)) GB" }
            if f.mode == .quit {
                ForEach($f.optIn, id: \.id) { $o in HStack { RemoveButton(o.name) { Motion.animate { f.optIn.removeAll { $0.id == o.id } } }; Text(o.name); Spacer(); Toggle("Open again", isOn: $o.relaunch) }.streamIn() }
                Button("Add App…", systemImage: "plus.app") { if let u = pickApplication(), let a = AppInventory.basics(u), !f.optIn.contains(where: { $0.id == a.bundleID }) { Motion.animate { f.optIn.append(.init(id: a.bundleID, name: a.name)) } } }
            }
        }.springAnimation(value: f.mode)
        SettingsGroup("Advanced", footer: "Checks cost almost nothing. A longer wait avoids reacting to short spikes.") {
            SliderRow("Check every", value: Binding(get: { f.interval }, set: f.setInterval), in: 15...600) { $0 < 60 ? "\(Int($0)) s" : String(format: "%.1f min", $0 / 60) }
            SliderRow("Over the limit for", value: Binding(get: { f.needed }, set: { f.needed = $0.rounded() }), in: 1...10) { "\(Int($0)) check\(Int($0) == 1 ? "" : "s")" }
            SliderRow("Then wait at least", value: Binding(get: { f.cooldown }, set: { f.cooldown = ($0 / 5).rounded() * 5 }), in: 5...240) { "\(Int($0)) min" }
            SettingsRow("Also act on critical memory pressure", detail: "Even while swap is below the limit.") { Toggle("Also act on critical memory pressure", isOn: $f.onPressure).toggleStyle(.switch) }
        }
        SettingsGroup("Display") {
            SliderRow("Apps listed", value: Binding(get: { f.topCount }, set: { f.topCount = $0.rounded(); f.refresh() }), in: 3...40) { "\(Int($0))" }
        }
    }
}

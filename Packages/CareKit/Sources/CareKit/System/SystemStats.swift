import SwiftUI
import QoLCore

@MainActor final class SystemStats: Feature {
    enum BarItem: String, Codable, CaseIterable { case cpu = "Processor", gpu = "Graphics", memory = "Memory", temperature = "Temperature", network = "Network", power = "Power" }
    @Setting("system-stats.menu-bar") var menuBar = false
    @Setting("system-stats.bar-items") var barItems: [BarItem] = [.cpu, .memory]
    @Setting("system-stats.interval") var interval = 2.0
    @Published private(set) var now = StatsSample()
    @Published private(set) var history: [StatsSample] = []
    static let length = 90
    private let ticker = Ticker()
    private var sampler: StatsSampler?, task: Task<Void, Never>?, item: NSStatusItem?
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "system-stats", title: "System Monitor", summary: "Processor, graphics, memory, disk, network, temperatures and power, in the notch and the menu bar.", icon: "gauge.with.dots.needle.50percent", category: .system, maturity: .beta, keywords: ["cpu", "gpu", "ram", "temperature", "istat", "monitor"],
        limitations: "Apple does not document its temperature and power sensors. Readings are averages of the sensors that look like the processor's and graphics chip's; a sensor that is missing on your Mac is left out, not guessed.")) }
    override func start() throws {
        sampler = StatsSampler(); history = []
        guard !Settings.isTesting else { return }
        sync(); tick()
    }
    override func stop() { ticker.stop(); task?.cancel(); task = nil; sampler = nil; history = []; if let item { NSStatusBar.system.removeStatusItem(item) }; item = nil; window.close() }
    func sync() {
        guard sampler != nil, !Settings.isTesting else { return }
        ticker.start(every: max(1, interval)) { [weak self] in self?.tick() }
        if menuBar, item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            i.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); i.button?.target = self; i.button?.action = #selector(clicked); i.button?.setAccessibilityLabel("System monitor"); item = i
        } else if !menuBar, let i = item { NSStatusBar.system.removeStatusItem(i); item = nil }
        updateBar()
    }
    @objc private func clicked() { openWindow() }
    func openWindow() { window.show("System Monitor", size: CGSize(width: 660, height: 460)) { StatsPage(f: self, large: true) } }
    private func tick() {
        guard task == nil, let sampler else { return }
        task = Task { [weak self] in let s = await sampler.sample(); guard !Task.isCancelled, let self else { return }; self.task = nil; self.add(s) }
    }
    func add(_ s: StatsSample) { now = s; history.append(s); if history.count > Self.length { history.removeFirst(history.count - Self.length) }; updateBar() }
    static func text(_ s: StatsSample, _ items: [BarItem]) -> String {
        items.compactMap { i in
            switch i {
            case .cpu: "CPU \(pct(s.cpu))"; case .gpu: s.gpu.map { "GPU \(pct($0))" }; case .memory: "MEM \(pct(s.memory.total > 0 ? Double(s.memory.used) / Double(s.memory.total) : 0))"
            case .temperature: s.cpuTemp.map { "\(Int($0.rounded()))°" }; case .network: "↓\(rate(s.down)) ↑\(rate(s.up))"; case .power: s.watts.map { String(format: "%.0f W", $0) }
            }
        }.joined(separator: "  ")
    }
    nonisolated static func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    nonisolated static func rate(_ b: Double) -> String { b < 1000 ? "0K" : b < 999_500 ? "\(Int(b / 1000))K" : b < 1e9 ? String(format: "%.1fM", b / 1e6) : String(format: "%.1fG", b / 1e9) }
    private func updateBar() { item?.button?.title = barItems.isEmpty ? "Stats" : Self.text(now, barItems) }
    override var settingsView: AnyView? { AnyView(StatsSettings(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "system-stats.open", title: "Show System Monitor", icon: "gauge.with.dots.needle.50percent") { [weak self] in self?.openWindow() },
        QoLCommand(id: "system-stats.menu-bar", title: "Show or Hide Stats in the Menu Bar", icon: "menubar.rectangle") { [weak self] in self?.menuBar.toggle(); self?.sync() }] }
    override var notchWidgets: [NotchWidget] { [
        NotchWidget(id: "system-stats.small", title: "System", icon: "gauge.with.dots.needle.50percent", size: .small) { StatsTile(f: self) },
        NotchWidget(id: "system-stats.page", title: "System Monitor", icon: "gauge.with.dots.needle.50percent", size: .page) { StatsPage(f: self, large: false) }] }
}
struct Spark: View {
    let values: [Double]; var ceiling: Double = 1; let color: Color
    var body: some View {
        GeometryReader { g in
            let m = max(ceiling, values.max() ?? 0, 0.0001), step = g.size.width / CGFloat(SystemStats.length - 1), x0 = g.size.width - step * CGFloat(max(0, values.count - 1))
            let line = Path { p in for (i, v) in values.enumerated() { let q = CGPoint(x: x0 + step * CGFloat(i), y: g.size.height * (1 - CGFloat(max(0, v) / m))); i == 0 ? p.move(to: q) : p.addLine(to: q) } }
            if values.count > 1 {
                Path { p in p.addPath(line); p.addLine(to: CGPoint(x: g.size.width, y: g.size.height)); p.addLine(to: CGPoint(x: x0, y: g.size.height)); p.closeSubpath() }.fill(color.opacity(0.2))
                line.stroke(color, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            }
        }.accessibilityHidden(true)
    }
}
struct StatsTile: View {
    @ObservedObject var f: SystemStats
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            bar("CPU", f.now.cpu, .blue); if let g = f.now.gpu { bar("GPU", g, .purple) }
            bar("MEM", f.now.memory.total > 0 ? Double(f.now.memory.used) / Double(f.now.memory.total) : 0, .green)
            HStack { if let t = f.now.cpuTemp { Text("\(Int(t.rounded()))°C") }; Spacer(); if let w = f.now.watts { Text(String(format: "%.0f W", w)) } }.font(.caption).foregroundStyle(.secondary)
        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func bar(_ n: String, _ v: Double, _ c: Color) -> some View { HStack(spacing: 6) { Text(n).font(.caption2.bold()).frame(width: 28, alignment: .leading); ProgressView(value: min(1, max(0, v))).tint(c); Text(SystemStats.pct(v)).font(.caption2).monospacedDigit().frame(width: 30, alignment: .trailing) }.accessibilityElement(children: .combine) }
}
struct StatsPage: View {
    @ObservedObject var f: SystemStats; let large: Bool
    var body: some View {
        let s = f.now, h = f.history
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                card("Processor", SystemStats.pct(s.cpu), [s.average(performance: true).map { "P \(SystemStats.pct($0))" }, s.average(performance: false).map { "E \(SystemStats.pct($0))" }, s.cpuTemp.map { "\(Int($0.rounded()))°C" }], h.map(\.cpu), 1, .blue)
                card("Graphics", s.gpu.map(SystemStats.pct) ?? "–", [s.gpuTemp.map { "\(Int($0.rounded()))°C" }], h.map { $0.gpu ?? 0 }, 1, .purple)
                card("Memory", s.memory.used.fileSize, [s.memory.pressureText, "swap \(s.memory.swapUsed.fileSize)"], h.map { $0.memory.total > 0 ? Double($0.memory.used) / Double($0.memory.total) : 0 }, 1, .green)
            }
            HStack(spacing: 10) {
                card("Network", "↓ \(SystemStats.rate(s.down))B/s", ["↑ \(SystemStats.rate(s.up))B/s"], h.map { $0.down + $0.up }, 100_000, .teal)
                card("Disk", "\(SystemStats.rate(s.read + s.write))B/s", ["read \(SystemStats.rate(s.read))", "write \(SystemStats.rate(s.write))"], h.map { $0.read + $0.write }, 1_000_000, .orange)
                card("Power", s.watts.map { String(format: "%.1f W", $0) } ?? "–", s.fans.isEmpty ? [] : ["fans \(s.fans.map { "\(Int($0.rpm))" }.joined(separator: "/")) rpm"], h.map { $0.watts ?? 0 }, 10, .pink)
            }
            if large, !s.cores.isEmpty {
                HStack(alignment: .bottom, spacing: 6) { ForEach(Array(s.cores.enumerated()), id: \.offset) { i, c in
                    VStack(spacing: 3) { GeometryReader { g in VStack { Spacer(minLength: 0); RoundedRectangle(cornerRadius: 2).fill(c.performance == false ? Color.teal : .blue).frame(height: max(2, g.size.height * c.load)) } }; Text(c.performance.map { $0 ? "P" : "E" } ?? "\(i + 1)").font(.caption2).foregroundStyle(.secondary) }.accessibilityElement().accessibilityLabel("Core \(i + 1)").accessibilityValue(SystemStats.pct(c.load))
                } }.frame(height: 90).padding(10).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
            }
        }.padding(large ? 0 : 10)
    }
    private func card(_ t: String, _ v: String, _ d: [String?], _ h: [Double], _ top: Double, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) { Text(t).font(.caption).foregroundStyle(.secondary); Spacer(); Text(v).font(.callout.bold()).monospacedDigit().lineLimit(1) }
            Text(d.compactMap { $0 }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            Spark(values: h, ceiling: top, color: c).frame(minHeight: 24)
        }.padding(8).frame(maxWidth: .infinity, minHeight: 78).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10)).accessibilityElement(children: .combine)
    }
}
struct StatsSettings: View {
    @ObservedObject var f: SystemStats
    var body: some View {
        SettingsGroup("Now") { if f.isRunning { StatsPage(f: f, large: true) } else { Text("Turn the feature on to see readings.").foregroundStyle(.secondary) } }
        SettingsGroup("Menu bar") {
            SettingsRow("Show in the menu bar") { Toggle("Show in the menu bar", isOn: Binding(get: { f.menuBar }, set: { f.menuBar = $0; f.sync() })).toggleStyle(.switch) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), alignment: .leading)], alignment: .leading) { ForEach(SystemStats.BarItem.allCases, id: \.self) { b in Toggle(b.rawValue, isOn: Binding(get: { f.barItems.contains(b) }, set: { on in f.barItems = SystemStats.BarItem.allCases.filter { $0 == b ? on : f.barItems.contains($0) } })) } }.disabled(!f.menuBar)
            SliderRow("Update every", value: Binding(get: { f.interval }, set: { f.interval = $0.rounded(); f.sync() }), in: 1...10) { "\(Int($0)) s" }
        }
    }
}

// MARK: - Fans

@MainActor final class FanMonitor: Feature {
    @Published private(set) var fans: [SMC.Fan] = []
    @Published private(set) var temperatures: [(String, Double)] = []
    private let ticker = Ticker()
    private var smc: SMC?, map: TemperatureMap?, busy = false
    init() { super.init(FeatureInfo(id: "fan-control", title: "Fans", summary: "Shows fan speeds and temperatures.", icon: "fan", category: .system, maturity: .experimental, keywords: ["fan speed", "cooling", "temperature", "rpm"],
        limitations: "Reading only. Setting fan speeds needs a permanent helper with full administrator rights, and a fan left too slow after a crash can overheat the Mac. That could not be made safe, so it is not offered. macOS controls the fans by itself.")) }
    override func start() throws {
        guard let s = SMC() else { throw FeatureError("This Mac's sensors cannot be read.") }
        guard (s.value("FNum") ?? 0) > 0 else { throw FeatureError("This Mac has no fans, or does not report them.") }
        smc = s; tick(); if !Settings.isTesting { ticker.start(every: 3) { [weak self] in self?.tick() } }
    }
    override func stop() { ticker.stop(); smc = nil; map = nil; fans = []; temperatures = [] }
    private func tick() {
        guard let smc, !busy else { return }; busy = true; let m = map
        Task { [weak self] in
            let r = await Task.detached { () -> (TemperatureMap, [SMC.Fan], [(String, Double)]) in
                let m = m ?? TemperatureMap(keys: smc.keys())
                return (m, smc.fans(), [("Processor", m.cpu), ("Graphics", m.gpu), ("Battery", m.battery), ("SSD", m.disk)].compactMap { n, k in TemperatureMap.average(k, smc.value).map { (n, $0) } })
            }.value
            guard let self else { return }; self.busy = false; guard self.smc != nil else { return }
            self.map = r.0; self.fans = r.1; self.temperatures = r.2
        }
    }
    override var settingsView: AnyView? { AnyView(FanView(f: self)) }
}
struct FanView: View {
    @ObservedObject var f: FanMonitor
    var body: some View {
        SettingsGroup("Fans") {
            if f.fans.isEmpty { Text(f.isRunning ? "Reading…" : "Turn the feature on to see readings.").foregroundStyle(.secondary) }
            ForEach(f.fans) { n in SettingsRow("Fan \(n.id + 1)", detail: "\(Int(n.min))–\(Int(n.max)) rpm · " + (n.manual ? "set by another app" : "automatic")) { HStack { ProgressView(value: n.fraction).frame(width: 140); Text("\(Int(n.rpm)) rpm").monospacedDigit().frame(width: 80, alignment: .trailing) } } }
        }
        if !f.temperatures.isEmpty { SettingsGroup("Temperatures", footer: "Averages of several undocumented sensors.") { ForEach(f.temperatures, id: \.0) { t in SettingsRow(t.0) { Text("\(Int(t.1.rounded())) °C").monospacedDigit() } } } }
    }
}

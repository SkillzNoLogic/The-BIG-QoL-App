import SwiftUI
import QoLCore

@MainActor final class SystemStats: Feature {
    enum BarItem: String, Codable, CaseIterable { case cpu = "Processor", gpu = "Graphics", memory = "Memory", temperature = "Temperature", battery = "Battery time", fans = "Fan speed", network = "Network", power = "Power"
        var short: String { switch self { case .cpu: "C"; case .gpu: "G"; case .memory: "M"; case .temperature: "T"; case .battery: "B"; case .fans: "F"; case .network: "N"; case .power: "W" } }
    }
    enum BarStyle: String, Codable, CaseIterable { case text = "Text", bars = "Mini bars" }
    enum Card: String, Codable, CaseIterable { case cpu = "Processor", gpu = "Graphics", memory = "Memory", network = "Network", disk = "Disk", power = "Power" }
    @Setting("system-stats.menu-bar") var menuBar = false
    @Setting("system-stats.bar-items") var barItems: [BarItem] = [.cpu, .memory]
    @Setting("system-stats.bar-style") var barStyle: BarStyle = .text
    @Setting("system-stats.interval") var interval = 2.0
    @Setting("system-stats.alerts") private var storedAlerts: [StatsAlert] = StatsAlert.defaults
    @Setting("system-stats.alert-cooldown") var cooldown = 30.0
    @Setting("system-stats.temp-unit") var unit = TempUnit.celsius
    /// Readings kept for the graphs. At the default 2 s interval, 90 is three minutes.
    @Setting("system-stats.history") var historyLength = Double(SystemStats.length)
    @Setting("system-stats.cards") var cards: [Card] = Card.allCases
    @Setting("system-stats.cores") var showCores = true
    @Setting("system-stats.compact") var compact = false
    @Setting("system-stats.bits") var bits = false
    @Published private(set) var now = StatsSample()
    @Published private(set) var history: [StatsSample] = []
    @Published private(set) var activeAlerts: [StatsAlert.Kind: Double] = [:]
    static let length = 90
    private let ticker = Ticker()
    private var sampler: StatsSampler?, task: Task<Void, Never>?, item: NSStatusItem?
    private var monitor = AlertMonitor(), freeDisk: Int64?, diskAt = Date.distantPast, diskBusy = false
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "system-stats", title: "System Monitor", summary: "Processor, graphics, memory, disk, network, temperatures, fans and battery, in the notch and the menu bar, with alerts when something stays high.", icon: "gauge.with.dots.needle.50percent", category: .system, maturity: .beta, keywords: ["cpu", "gpu", "ram", "temperature", "istat", "monitor"],
        limitations: "Apple does not document its temperature and power sensors. Readings are averages of the sensors that look like the processor's and graphics chip's; a sensor that is missing on your Mac is left out, not guessed.")) }
    override func start() throws {
        sampler = StatsSampler(); history = []
        guard !Settings.isTesting else { return }
        sync(); tick()
    }
    override func stop() { ticker.stop(); task?.cancel(); task = nil; sampler = nil; history = []; if let item { NSStatusBar.system.removeStatusItem(item) }; item = nil; window.close(); monitor = AlertMonitor(); activeAlerts = [:]; freeDisk = nil; diskAt = .distantPast }
    var alertRules: [StatsAlert] { StatsAlert.merged(storedAlerts) }
    func update(_ k: StatsAlert.Kind, _ change: (inout StatsAlert) -> Void) {
        var a = alertRules; guard let i = a.firstIndex(where: { $0.kind == k }) else { return }
        let was = a[i].on; change(&a[i]); storedAlerts = a
        if a[i].on, !was { Notify.requestPermission() }
    }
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
    var capacity: Int { Self.capacity(historyLength) }
    static func capacity(_ v: Double) -> Int { min(600, max(10, Int(v.rounded()))) }
    func add(_ s: StatsSample, at time: Date = Date()) { now = s; history.append(s); trim(); updateBar(); checkAlerts(s, at: time) }
    private func trim() { if history.count > capacity { history.removeFirst(history.count - capacity) } }
    func setHistoryLength(_ v: Double) { historyLength = v; trim() }
    override func settingsDidReset() { trim(); updateBar() }
    /// Costs nothing while every alert is off.
    private func checkAlerts(_ s: StatsSample, at time: Date) {
        let rules = alertRules
        guard rules.contains(where: \.on) else { if !activeAlerts.isEmpty { activeAlerts = [:]; monitor = AlertMonitor() }; return }
        if rules.contains(where: { $0.on && $0.kind == .disk }) { refreshDisk(time) } else { freeDisk = nil }
        let v = AlertMonitor.values(s, freeDisk: freeDisk), fired = monitor.check(v, rules: rules, cooldown: cooldown * 60, now: time)
        if monitor.active != activeAlerts { activeAlerts = monitor.active }
        for k in fired { guard let r = rules.first(where: { $0.kind == k }), let x = v[k] else { continue }; let m = AlertMonitor.message(r, value: x, unit: unit); Notify.post(id: "system-stats.alert.\(k.rawValue)", title: m.title, body: m.body, icon: k.icon) }
    }
    /// Free space changes slowly: read at most once a minute, in the background.
    private func refreshDisk(_ time: Date) {
        guard sampler != nil, !diskBusy, time.timeIntervalSince(diskAt) >= 60 else { return }
        diskBusy = true; diskAt = time
        Task { [weak self] in let f = await Task.detached(priority: .utility) { DiskScan.freeSpace("/")?.free }.value; self?.diskBusy = false; if self?.sampler != nil { self?.freeDisk = f } }
    }
    /// `compact` uses one-letter labels; `bits` shows the network in bits rather than bytes.
    static func text(_ s: StatsSample, _ items: [BarItem], compact: Bool = false, unit: TempUnit = .celsius, bits: Bool = false) -> String {
        items.compactMap { i in
            let v: String? = switch i {
            case .cpu: pct(s.cpu); case .gpu: s.gpu.map(pct); case .memory: pct(s.memory.total > 0 ? Double(s.memory.used) / Double(s.memory.total) : 0)
            case .temperature: s.cpuTemp.map { unit == .celsius ? "\(Int($0.rounded()))°" : unit.text($0, space: false) }
            case .network: "↓\(rate(s.down, bits: bits)) ↑\(rate(s.up, bits: bits))"; case .power: s.watts.map { String(format: "%.0f W", $0) }
            case .battery: s.battery.map(batteryText); case .fans: s.fans.isEmpty ? nil : "\(Int((s.fans.map(\.rpm).max() ?? 0).rounded()))"
            }
            guard let v else { return nil }
            switch i {
            case .cpu: return compact ? "C" + v : "CPU " + v
            case .gpu: return compact ? "G" + v : "GPU " + v
            case .memory: return compact ? "M" + v : "MEM " + v
            case .fans: return compact ? "F" + v : "FAN " + v
            case .battery: return compact ? v.replacingOccurrences(of: "BAT ", with: "B").replacingOccurrences(of: "CHG ", with: "⚡").replacingOccurrences(of: "AC ", with: "B") : v
            case .temperature, .network, .power: return v
            }
        }.joined(separator: compact ? " " : "  ")
    }
    /// Time left on battery, time to full while charging, otherwise the charge level. Never a guessed time.
    nonisolated static func batteryText(_ p: PowerReading) -> String {
        if !p.onAC, let m = p.toEmpty { return "BAT \(clock(m))" }
        if p.charging, let m = p.toFull { return "CHG \(clock(m))" }
        return (p.charging ? "CHG " : p.onAC ? "AC " : "BAT ") + "\(p.percent)%"
    }
    nonisolated static func clock(_ minutes: Int) -> String { String(format: "%d:%02d", minutes / 60, minutes % 60) }
    /// Readings that fit a 0–1 bar, with a one-letter label. Network and power have no natural ceiling and stay text.
    static func levels(_ s: StatsSample, _ items: [BarItem]) -> [(label: String, value: Double)] {
        items.compactMap { i -> (String, Double)? in
            let v: Double? = switch i {
            case .cpu: s.cpu; case .gpu: s.gpu; case .memory: s.memory.total > 0 ? Double(s.memory.used) / Double(s.memory.total) : nil
            case .temperature: s.cpuTemp.map { ($0 - 20) / 80 } // 20–100 °C
            case .battery: s.battery.map { Double($0.percent) / 100 }; case .fans: s.fans.map(\.fraction).max()
            case .network, .power: nil
            }
            return v.map { (i.short, min(1, max(0, $0))) }
        }
    }
    static func textOnly(_ items: [BarItem]) -> [BarItem] { items.filter { $0 == .network || $0 == .power } }
    /// Template image so it follows the menu bar's light or dark look.
    static func barImage(_ levels: [(label: String, value: Double)]) -> NSImage? {
        guard !levels.isEmpty else { return nil }
        let w: CGFloat = 12, h: CGFloat = 16, font = NSFont.monospacedSystemFont(ofSize: 8, weight: .semibold)
        let img = NSImage(size: CGSize(width: w * CGFloat(levels.count) + 2 * CGFloat(levels.count - 1), height: h), flipped: false) { _ in
            for (n, l) in levels.enumerated() {
                let x = CGFloat(n) * (w + 2)
                (l.label as NSString).draw(at: CGPoint(x: x, y: 3), withAttributes: [.font: font, .foregroundColor: NSColor.black])
                let bar = CGRect(x: x + 6, y: 1, width: 5, height: h - 2)
                NSColor.black.withAlphaComponent(0.35).setStroke(); let o = NSBezierPath(roundedRect: bar.insetBy(dx: 0.5, dy: 0.5), xRadius: 1, yRadius: 1); o.lineWidth = 1; o.stroke()
                NSColor.black.setFill(); NSBezierPath(rect: CGRect(x: bar.minX, y: bar.minY, width: bar.width, height: bar.height * l.value)).fill()
            }
            return true
        }
        img.isTemplate = true; return img
    }
    nonisolated static func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    nonisolated static func rate(_ b: Double, bits: Bool = false) -> String { let b = bits ? b * 8 : b; return b < 1000 ? "0K" : b < 999_500 ? "\(Int(b / 1000))K" : b < 1e9 ? String(format: "%.1fM", b / 1e6) : String(format: "%.1fG", b / 1e9) }
    /// "B/s" or "bit/s", after a value from `rate`.
    nonisolated static func rateUnit(bits: Bool) -> String { bits ? "bit/s" : "B/s" }
    private func updateBar() {
        guard let b = item?.button else { return }
        let all = barItems.isEmpty ? "Stats" : Self.text(now, barItems, compact: compact, unit: unit, bits: bits)
        if barStyle == .bars, !barItems.isEmpty, let img = Self.barImage(Self.levels(now, barItems)) {
            b.image = img; b.imagePosition = .imageLeft; b.title = Self.text(now, Self.textOnly(barItems), compact: compact, unit: unit, bits: bits)
        } else { b.image = nil; b.title = all }
        b.setAccessibilityValue(all)
    }
    override var settingsView: AnyView? { AnyView(StatsSettings(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "system-stats.open", title: "Show System Monitor", icon: "gauge.with.dots.needle.50percent") { [weak self] in self?.openWindow() },
        QoLCommand(id: "system-stats.menu-bar", title: "Show or Hide Stats in the Menu Bar", icon: "menubar.rectangle") { [weak self] in self?.menuBar.toggle(); self?.sync() }] }
    override var notchWidgets: [NotchWidget] { [
        NotchWidget(id: "system-stats.small", title: "System", icon: "gauge.with.dots.needle.50percent", size: .small) { StatsTile(f: self) },
        NotchWidget(id: "system-stats.page", title: "System Monitor", icon: "gauge.with.dots.needle.50percent", size: .page) { StatsPage(f: self, large: false) },
        NotchWidget(id: "system-stats.alerts", title: "System Alerts", icon: "exclamationmark.triangle", size: .small) { AlertsTile(f: self) }] }
}
struct Spark: View {
    let values: [Double]; var ceiling: Double = 1; let color: Color; var capacity = SystemStats.length
    var body: some View {
        GeometryReader { g in
            let m = max(ceiling, values.max() ?? 0, 0.0001), step = g.size.width / CGFloat(max(2, capacity) - 1), x0 = g.size.width - step * CGFloat(max(0, values.count - 1))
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
            HStack { if let t = f.now.cpuTemp { Text(f.unit.text(t, space: false)) }; Spacer(); if let w = f.now.watts { Text(String(format: "%.0f W", w)) } }.font(.caption).foregroundStyle(.secondary)
        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func bar(_ n: String, _ v: Double, _ c: Color) -> some View { HStack(spacing: 6) { Text(n).font(.caption2.bold()).frame(width: 28, alignment: .leading); ProgressView(value: min(1, max(0, v))).tint(c); Text(SystemStats.pct(v)).font(.caption2).monospacedDigit().frame(width: 30, alignment: .trailing) }.accessibilityElement(children: .combine) }
}
struct StatsPage: View {
    @ObservedObject var f: SystemStats; let large: Bool
    var body: some View {
        let s = f.now, h = f.history
        let u = f.unit, bits = f.bits, ru = SystemStats.rateUnit(bits: bits), cap = f.capacity
        let all: [(SystemStats.Card, AnyView)] = [
            (.cpu, card("Processor", SystemStats.pct(s.cpu), [s.average(performance: true).map { "P \(SystemStats.pct($0))" }, s.average(performance: false).map { "E \(SystemStats.pct($0))" }, s.cpuTemp.map { u.text($0, space: false) }], h.map(\.cpu), 1, .blue, cap)),
            (.gpu, card("Graphics", s.gpu.map(SystemStats.pct) ?? "–", [s.gpuTemp.map { u.text($0, space: false) }], h.map { $0.gpu ?? 0 }, 1, .purple, cap)),
            (.memory, card("Memory", s.memory.used.fileSize, [s.memory.pressureText, "swap \(s.memory.swapUsed.fileSize)"], h.map { $0.memory.total > 0 ? Double($0.memory.used) / Double($0.memory.total) : 0 }, 1, .green, cap)),
            (.network, card("Network", "↓ \(SystemStats.rate(s.down, bits: bits))\(ru)", ["↑ \(SystemStats.rate(s.up, bits: bits))\(ru)"], h.map { $0.down + $0.up }, 100_000, .teal, cap)),
            (.disk, card("Disk", "\(SystemStats.rate(s.read + s.write))B/s", ["read \(SystemStats.rate(s.read))", "write \(SystemStats.rate(s.write))"], h.map { $0.read + $0.write }, 1_000_000, .orange, cap)),
            (.power, card("Power", s.watts.map { String(format: "%.1f W", $0) } ?? "–", s.fans.isEmpty ? [] : ["fans \(s.fans.map { "\(Int($0.rpm))" }.joined(separator: "/")) rpm"], h.map { $0.watts ?? 0 }, 10, .pink, cap)),
        ]
        let shown = all.filter { f.cards.contains($0.0) }, rows = stride(from: 0, to: shown.count, by: 3).map { Array(shown[$0..<min($0 + 3, shown.count)]) }
        VStack(spacing: 10) {
            if shown.isEmpty, !(large && f.showCores) { Text("No readings chosen. Choose them under Display.").foregroundStyle(.secondary) }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in HStack(spacing: 10) { ForEach(r, id: \.0) { $0.1 } } }
            if large, f.showCores, !s.cores.isEmpty {
                HStack(alignment: .bottom, spacing: 6) { ForEach(Array(s.cores.enumerated()), id: \.offset) { i, c in
                    VStack(spacing: 3) { GeometryReader { g in VStack { Spacer(minLength: 0); RoundedRectangle(cornerRadius: 2).fill(c.performance == false ? Color.teal : .blue).frame(height: max(2, g.size.height * c.load)) } }; Text(c.performance.map { $0 ? "P" : "E" } ?? "\(i + 1)").font(.caption2).foregroundStyle(.secondary) }.accessibilityElement().accessibilityLabel("Core \(i + 1)").accessibilityValue(SystemStats.pct(c.load))
                } }.frame(height: 90).padding(10).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
            }
        }.padding(large ? 0 : 10)
    }
    private func card(_ t: String, _ v: String, _ d: [String?], _ h: [Double], _ top: Double, _ c: Color, _ cap: Int) -> AnyView { AnyView(

        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) { Text(t).font(.caption).foregroundStyle(.secondary); Spacer(); Text(v).font(.callout.bold()).monospacedDigit().lineLimit(1) }
            Text(d.compactMap { $0 }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            Spark(values: h, ceiling: top, color: c, capacity: cap).frame(minHeight: 24)
        }.padding(8).frame(maxWidth: .infinity, minHeight: 78).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10)).accessibilityElement(children: .combine))
    }
}
struct StatsSettings: View {
    @ObservedObject var f: SystemStats
    var body: some View {
        SettingsGroup("Now") { if f.isRunning { StatsPage(f: f, large: true) } else { Text("Turn the feature on to see readings.").foregroundStyle(.secondary) } }
        SettingsGroup("Menu bar") {
            SettingsRow("Show in the menu bar") { Toggle("Show in the menu bar", isOn: Binding(get: { f.menuBar }, set: { f.menuBar = $0; f.sync() })).toggleStyle(.switch) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), alignment: .leading)], alignment: .leading) { ForEach(SystemStats.BarItem.allCases, id: \.self) { b in Toggle(b.rawValue, isOn: Binding(get: { f.barItems.contains(b) }, set: { on in f.barItems = SystemStats.BarItem.allCases.filter { $0 == b ? on : f.barItems.contains($0) }; f.sync() })) } }.disabled(!f.menuBar)
            SettingsRow("Show as", detail: "Mini bars for readings with a natural scale; network and power stay as text. A reading this Mac does not have is left out.") { Picker("Show as", selection: Binding(get: { f.barStyle }, set: { f.barStyle = $0; f.sync() })) { ForEach(SystemStats.BarStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.fixedSize() }.disabled(!f.menuBar)
            SettingsRow("Compact text", detail: "One-letter labels (C, G, M, F, B) take less room in the menu bar.") { Toggle("Compact text", isOn: Binding(get: { f.compact }, set: { f.compact = $0; f.sync() })).toggleStyle(.switch) }.disabled(!f.menuBar)
            SliderRow("Update every", value: Binding(get: { f.interval }, set: { f.interval = $0.rounded(); f.sync() }), in: 1...10) { "\(Int($0)) s" }
        }
        SettingsGroup("Display", footer: "Choices here apply to this page, the notch and the menu bar. Alerts still use °C internally; they are shown in your unit.") {
            SettingsRow("Temperature in") { Picker("Temperature in", selection: Binding(get: { f.unit }, set: { f.unit = $0; f.sync() })) { ForEach(TempUnit.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).fixedSize() }
            SettingsRow("Network speed in", detail: "Bits are what internet plans are sold in; bytes are what file sizes use.") { Picker("Network speed in", selection: Binding(get: { f.bits }, set: { f.bits = $0; f.sync() })) { Text("Bytes/s").tag(false); Text("Bits/s").tag(true) }.pickerStyle(.segmented).fixedSize() }
            SliderRow("Graph history", value: Binding(get: { f.historyLength }, set: { f.setHistoryLength(($0 / 10).rounded() * 10) }), in: 30...600) { v in let t = v * max(1, f.interval); return t < 120 ? "\(Int(t)) s" : "\(Int(t / 60)) min" }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), alignment: .leading)], alignment: .leading) {
                ForEach(SystemStats.Card.allCases, id: \.self) { c in Toggle(c.rawValue, isOn: Binding(get: { f.cards.contains(c) }, set: { on in f.cards = SystemStats.Card.allCases.filter { $0 == c ? on : f.cards.contains($0) } })) }
                Toggle("Per-core bars", isOn: $f.showCores)
            }
        }
        AlertSettings(f: f)
    }
}

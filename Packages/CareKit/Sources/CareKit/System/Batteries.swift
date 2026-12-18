import SwiftUI
import QoLCore

struct BatteryReading: Identifiable, Equatable, Sendable {
    let name: String; var percent: Int; var charging = false; var isMac = false
    var cycles: Int?, health: Int?, temperature: Double?
    var id: String { name }
}
enum BatteryParser {
    /// Properties of `AppleSmartBattery`. Newer systems moved some into `BatteryData`.
    static func mac(_ p: [String: Any]) -> BatteryReading? {
        let d = p["BatteryData"] as? [String: Any] ?? [:]
        func n(_ k: String) -> Int? { (p[k] as? NSNumber)?.intValue ?? (d[k] as? NSNumber)?.intValue }
        guard let cur = n("CurrentCapacity"), let max = n("MaxCapacity"), max > 0 else { return nil }
        var r = BatteryReading(name: "This Mac", percent: min(100, Swift.max(0, cur * 100 / max)), charging: (p["IsCharging"] as? NSNumber)?.boolValue ?? false, isMac: true)
        r.cycles = n("CycleCount")
        if let full = n("NominalChargeCapacity") ?? n("AppleRawMaxCapacity"), let design = n("DesignCapacity"), design > 0 { r.health = min(100, full * 100 / design) }
        if let t = n("Temperature"), t > 0 { r.temperature = Double(t) / 100 }
        return r
    }
    /// `system_profiler SPBluetoothDataType -json`: connected devices only.
    static func bluetooth(_ data: Data) -> [BatteryReading] {
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let c = j["SPBluetoothDataType"] as? [[String: Any]] else { return [] }
        func pct(_ v: Any?) -> Int? { (v as? String).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) }.flatMap { (0...100).contains($0) ? $0 : nil } }
        return c.flatMap { ($0["device_connected"] as? [[String: Any]]) ?? [] }.flatMap { $0 }.flatMap { name, v -> [BatteryReading] in
            guard let d = v as? [String: Any] else { return [] }
            return [("device_batteryLevelMain", ""), ("device_batteryLevel", ""), ("device_batteryLevelLeft", " (left)"), ("device_batteryLevelRight", " (right)"), ("device_batteryLevelCase", " (case)")].compactMap { k, s in pct(d[k]).map { BatteryReading(name: name + s, percent: $0) } }
        }
    }
    static func merge(_ lists: [[BatteryReading]]) -> [BatteryReading] { var seen = Set<String>(); return lists.flatMap { $0 }.filter { seen.insert($0.name).inserted } }
    /// Readings without the devices the user hid (matched by exact name, ignoring case).
    static func visible(_ r: [BatteryReading], hidden: [String]) -> [BatteryReading] {
        let h = Set(hidden.map { $0.lowercased() }); return r.filter { !h.contains($0.name.lowercased()) }
    }
    static func read(bluetooth includeBluetooth: Bool = true) -> [BatteryReading] {
        var mac: [BatteryReading] = [], hid: [BatteryReading] = []
        StatsSampler.services(IOServiceMatching("AppleSmartBattery")) { e in var p: Unmanaged<CFMutableDictionary>?; if IORegistryEntryCreateCFProperties(e, &p, kCFAllocatorDefault, 0) == KERN_SUCCESS, let d = p?.takeRetainedValue() as? [String: Any], let b = Self.mac(d) { mac.append(b) } }
        StatsSampler.services(IOServiceMatching("AppleDeviceManagementHIDEventService")) { e in if let b = (StatsSampler.property(e, "BatteryPercent") as? NSNumber)?.intValue, let n = StatsSampler.property(e, "Product") as? String, (0...100).contains(b) { hid.append(.init(name: n, percent: b)) } }
        let bt = includeBluetooth ? bluetooth(Data(Shell.runSync("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"], timeout: 30).stdout.utf8)).sorted { $0.name < $1.name } : []
        return merge([mac, hid, bt])
    }
}
/// One message per crossing, with a gap so that a level hovering at the limit does not repeat it.
struct BatteryAlerts {
    private var low = Set<String>(), high = Set<String>()
    mutating func check(_ b: [BatteryReading], low l: Int, high h: Int?) -> [String] {
        var out: [String] = []
        for r in b {
            if r.percent <= l, !r.charging { if low.insert(r.id).inserted { out.append("\(r.name): \(r.percent)% left") } } else if r.percent > l + 5 || r.charging { low.remove(r.id) }
            guard r.isMac, let h else { continue }
            if r.percent >= h, r.charging { if high.insert(r.id).inserted { out.append("\(r.name) is at \(r.percent)%. Unplug it to go easy on the battery.") } } else if r.percent < h - 5 { high.remove(r.id) }
        }
        return out
    }
}
@MainActor final class Batteries: Feature {
    @Setting("batteries.low") var low = 15.0
    @Setting("batteries.high-on") var highOn = false
    @Setting("batteries.high") var high = 80.0
    @Setting("batteries.interval") var interval = 5.0
    @Setting("batteries.bluetooth") var bluetooth = true
    @Setting("batteries.hidden") var hidden: [String] = []
    @Setting("batteries.tile-count") var tileCount = 4.0
    @Setting("batteries.notice") var notice: NoticeStyle = .toast
    /// Everything found at the last refresh, hidden devices included, so that they can be shown again.
    @Published private(set) var all: [BatteryReading] = []
    private let ticker = Ticker(); private var alerts = BatteryAlerts(), busy = false
    init() { super.init(FeatureInfo(id: "batteries", title: "Batteries", summary: "Charge of your Mac and Bluetooth devices, battery health, and a warning before one runs out.", icon: "battery.75percent", category: .system, keywords: ["battery", "airpods", "mouse", "charge", "cycles", "health"],
        limitations: "Only connected devices that report a level to macOS are shown. Health is computed from the battery's own figures and can differ slightly from System Settings. This app cannot stop charging; macOS has a charge limit in Battery settings on supported Macs.")) }
    var readings: [BatteryReading] { BatteryParser.visible(all, hidden: hidden) }
    override func start() throws { guard !Settings.isTesting else { return }; refresh(); sync() }
    override func stop() { ticker.stop(); all = []; alerts = BatteryAlerts() }
    override func settingsDidReset() { alerts = BatteryAlerts() }
    private func sync() { guard !Settings.isTesting else { return }; ticker.start(every: max(1, interval) * 60) { [weak self] in self?.refresh() } }
    func setInterval(_ m: Double) { interval = m.rounded(); if isRunning { sync() } }
    func setHidden(_ name: String, _ on: Bool) { if on { if !hidden.contains(name) { hidden.append(name) } } else { hidden.removeAll { $0.lowercased() == name.lowercased() } } }
    func refresh() {
        guard !busy else { return }; busy = true
        let bt = bluetooth
        Task { [weak self] in
            let r = await Task.detached(priority: .utility) { BatteryParser.read(bluetooth: bt) }.value
            guard let self else { return }; self.busy = false; guard self.isRunning else { return }
            self.all = r
            let m = self.alerts.check(self.readings, low: Int(self.low), high: self.highOn ? Int(self.high) : nil)
            if !m.isEmpty { self.notice.post(id: "batteries.warning", title: m.joined(separator: "\n"), icon: "battery.25percent") }
        }
    }
    func show(_ r: [BatteryReading]) { all = r }
    override var settingsView: AnyView? { AnyView(BatteryView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "batteries.refresh", title: "Check Batteries", icon: "battery.75percent") { [weak self] in guard let self else { return }; self.refresh(); if !self.readings.isEmpty { Toast.show(self.readings.prefix(4).map { "\($0.name) \($0.percent)%" }.joined(separator: " · "), icon: "battery.75percent") } }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "batteries.tile", title: "Batteries", icon: "battery.75percent", size: .small) { BatteryTile(f: self) }] }
}
struct BatteryTile: View {
    @ObservedObject var f: Batteries
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if f.readings.isEmpty { Text("No batteries found").font(.caption).foregroundStyle(.secondary) }
            ForEach(f.readings.prefix(max(1, Int(f.tileCount)))) { r in HStack(spacing: 4) { Text(r.name).lineLimit(1); Spacer(minLength: 2); if r.charging { Image(systemName: "bolt.fill").accessibilityLabel("Charging") }; Text("\(r.percent)%").monospacedDigit().numericTransition().foregroundStyle(r.percent <= Int(f.low) ? Color.red : .secondary) }.font(.caption).springAnimation(value: r.percent) }
        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
struct BatteryView: View {
    @ObservedObject var f: Batteries
    static func symbol(_ r: BatteryReading) -> String {
        if r.isMac { return r.charging ? "battery.100percent.bolt" : "laptopcomputer" }
        let n = r.name.lowercased()
        return n.contains("mouse") ? "computermouse.fill" : n.contains("keyboard") ? "keyboard.fill" : n.contains("trackpad") ? "rectangle.and.hand.point.up.left.fill" : n.contains("airpods") || n.contains("headphone") || n.contains("beats") ? "airpodspro" : n.contains("pencil") ? "applepencil" : "battery.75percent"
    }
    var body: some View {
        SettingsGroup("Now") {
            if f.readings.isEmpty {
                EmptyStateView(f.isRunning ? "No batteries found yet" : "Nothing measured yet", message: f.isRunning ? "Devices appear here as soon as macOS reports them." : "Turn the feature on to see readings.", symbol: "battery.0percent")
            }
            ForEach(f.readings) { r in
                HStack(spacing: 10) {
                    IconTile(Self.symbol(r), color: r.percent <= Int(f.low) ? .red : r.charging ? .green : .blue, size: 30)
                    SettingsRow(r.name, detail: [r.charging ? "Charging" : nil, r.health.map { "Health \($0)%" }, r.cycles.map { "\($0) cycles" }, r.temperature.map { String(format: "%.0f °C", $0) }].compactMap { $0 }.joined(separator: " · ")) { HStack { LevelBar(value: Double(r.percent) / 100, color: r.percent <= Int(f.low) ? .red : .green).frame(width: 120); Text("\(r.percent)%").font(.body.weight(.medium)).monospacedDigit().numericTransition().frame(width: 44, alignment: .trailing)
                        Group { if !r.isMac { Button { f.setHidden(r.name, true) } label: { Image(systemName: "eye.slash") }.buttonStyle(.borderless).foregroundStyle(.secondary).help("Hide this device").accessibilityLabel("Hide \(r.name)") } }.frame(width: 22) } }
                }
                .springAnimation(value: r.percent).streamIn()
            }
            HStack { Spacer(); Button("Refresh", systemImage: "arrow.clockwise") { f.refresh() }.disabled(!f.isRunning) }
        }
        .springAnimation(value: f.readings.map(\.name))
        SettingsGroup("Warnings") {
            SliderRow("Warn below", value: $f.low, in: 5...50) { "\(Int($0))%" }
            SettingsRow("Remind me to unplug", detail: "When the Mac charges above the level below.") { Toggle("Remind me to unplug", isOn: $f.highOn).toggleStyle(.switch) }
            if f.highOn { SliderRow("Unplug at", value: $f.high, in: 50...100) { "\(Int($0))%" } }
            SettingsRow("Show warnings as", detail: "Notifications need permission; without it you get the on-screen message.") { Picker("Show warnings as", selection: $f.notice) { ForEach(NoticeStyle.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
            SettingsRow("Charge limit", detail: "macOS can stop charging early by itself on supported Macs.") { Button("Battery Settings") { openSettings(Pane.battery) } }
        }
        SettingsGroup("What to check", footer: "Hidden devices are neither shown nor warned about.") {
            SettingsRow("Bluetooth devices", detail: "Asks macOS's system profiler, which takes a few seconds. Mice, keyboards and trackpads that report their level directly are always included.") { Toggle("Bluetooth devices", isOn: Binding(get: { f.bluetooth }, set: { f.bluetooth = $0; f.refresh() })).toggleStyle(.switch) }
            SliderRow("Check every", value: Binding(get: { f.interval }, set: f.setInterval), in: 1...60) { "\(Int($0)) min" }
            if !f.hidden.isEmpty { HelpText("Hidden devices") }
            ListEditor(items: $f.hidden, placeholder: "Device name to hide", label: { $0 })
        }
        SettingsGroup("Display") {
            SliderRow("Devices in the notch tile", value: $f.tileCount, in: 1...8) { "\(Int($0))" }
        }
    }
}

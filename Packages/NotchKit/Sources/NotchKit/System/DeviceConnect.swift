import SwiftUI
import AppKit
import CoreAudio
import IOKit
import QoLCore

/// A Bluetooth audio device as Core Audio sees it. Input and output of one device share the address.
struct BluetoothAudioDevice: Equatable, Hashable {
    /// Twelve upper-case hex digits.
    var address: String
    var name: String
}

enum BluetoothAddress {
    /// "10:B5:88:A5:0A:69", "10-b5-88-a5-0a-69" → "10B588A50A69". nil unless exactly six bytes.
    static func normalize(_ s: String) -> String? {
        let raw = s.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty, raw.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "-" }) else { return nil }
        let hex = raw.filter(\.isHexDigit).uppercased()
        return hex.count == 12 ? hex : nil
    }
    /// Core Audio UIDs of Bluetooth devices look like "10-B5-88-A5-0A-69:output".
    static func fromAudioUID(_ uid: String) -> String? {
        uid.split(separator: ":").first.flatMap { normalize(String($0)) }
    }
}

/// Charge levels that macOS reports for one device. Absent values stay nil; nothing is estimated.
struct DeviceBattery: Equatable {
    var main: Int?, left: Int?, right: Int?, caseLevel: Int?
    var isEmpty: Bool { parts.isEmpty }
    /// (short label, spoken label, percent)
    var parts: [(String, String, Int)] {
        [("", "Battery", main), ("L", "Left", left), ("R", "Right", right), ("Case", "Case", caseLevel)].compactMap { a, b, v in v.map { (a, b, $0) } }
    }
    /// Fills gaps of `self` from `other`.
    func merged(_ other: DeviceBattery?) -> DeviceBattery {
        guard let o = other else { return self }
        return DeviceBattery(main: main ?? o.main, left: left ?? o.left, right: right ?? o.right, caseLevel: caseLevel ?? o.caseLevel)
    }
}

enum DeviceBatteryParser {
    /// "45%", "37 %", 45 → 45. Anything outside 0...100 or unreadable is dropped.
    static func percent(_ v: Any?) -> Int? {
        let n: Int?
        if let s = v as? String { n = Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) }
        else if let x = v as? NSNumber, CFGetTypeID(x) != CFBooleanGetTypeID() { n = x.intValue }
        else { n = nil }
        return n.flatMap { (0...100).contains($0) ? $0 : nil }
    }

    /// Output of `system_profiler SPBluetoothDataType -json`, connected devices only, keyed by address.
    static func profiler(_ data: Data) -> [String: DeviceBattery] {
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let c = j["SPBluetoothDataType"] as? [[String: Any]] else { return [:] }
        var out: [String: DeviceBattery] = [:]
        for entry in c.flatMap({ ($0["device_connected"] as? [[String: Any]]) ?? [] }) {
            for case let (_, d as [String: Any]) in entry {
                guard let a = (d["device_address"] as? String).flatMap(BluetoothAddress.normalize) else { continue }
                let b = DeviceBattery(main: percent(d["device_batteryLevelMain"]) ?? percent(d["device_batteryLevel"]),
                                      left: percent(d["device_batteryLevelLeft"]), right: percent(d["device_batteryLevelRight"]),
                                      caseLevel: percent(d["device_batteryLevelCase"]))
                if !b.isEmpty { out[a] = b }
            }
        }
        return out
    }

    /// Properties of an `AppleDeviceManagementHIDEventService` (Apple and some other Bluetooth accessories).
    static func registry(_ p: [String: Any]) -> (address: String, battery: DeviceBattery)? {
        guard let level = percent(p["BatteryPercent"]),
              let a = ((p["DeviceAddress"] as? String) ?? (p["SerialNumber"] as? String)).flatMap(BluetoothAddress.normalize) else { return nil }
        return (a, DeviceBattery(main: level))
    }

    /// Devices that just appeared. The first list is a baseline and reports nothing.
    /// Devices that were there at the last look and are gone now.
    static func disconnected(before: [BluetoothAudioDevice]?, now: [BluetoothAudioDevice]) -> [BluetoothAudioDevice] {
        guard let before else { return [] }
        let here = Set(now.map(\.address))
        var seen = Set<String>()
        return before.filter { !here.contains($0.address) && seen.insert($0.address).inserted }
    }
    static func newlyConnected(known: Set<String>?, now: [BluetoothAudioDevice]) -> [BluetoothAudioDevice] {
        guard let known else { return [] }
        var seen = Set<String>()
        return now.filter { !known.contains($0.address) && seen.insert($0.address).inserted }
    }
}

/// Reads; nothing here changes a device.
enum BluetoothAudio {
    /// Bluetooth and Bluetooth LE devices that Core Audio lists right now.
    static func devices() -> [BluetoothAudioDevice] {
        var a = SystemAudio.address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
        var seen = Set<String>()
        return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).compactMap { id in
            let t = SystemAudio.get(id, SystemAudio.address(kAudioDevicePropertyTransportType), UInt32(0))
            guard t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE,
                  let addr = SystemAudio.string(id, kAudioDevicePropertyDeviceUID).flatMap(BluetoothAddress.fromAudioUID),
                  seen.insert(addr).inserted else { return nil }
            return BluetoothAudioDevice(address: addr, name: SystemAudio.string(id, kAudioObjectPropertyName) ?? "Headphones")
        }
    }

    /// Battery of one device from the I/O Registry and from what bluetoothd reports through system_profiler.
    /// Slow (a subprocess); never call on the main thread.
    static func battery(for address: String) -> DeviceBattery? {
        var reg: DeviceBattery?
        var it: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleDeviceManagementHIDEventService"), &it) == KERN_SUCCESS {
            while case let e = IOIteratorNext(it), e != 0 {
                var props: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(e, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let d = props?.takeRetainedValue() as? [String: Any], let r = DeviceBatteryParser.registry(d), r.address == address { reg = r.battery }
                IOObjectRelease(e)
            }
            IOObjectRelease(it)
        }
        let out = Shell.runSync("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"], timeout: 10)
        let b = (out.ok ? DeviceBatteryParser.profiler(Data(out.stdout.utf8))[address] : nil)?.merged(reg) ?? reg
        return b?.isEmpty == false ? b : nil
    }
}

@MainActor
final class DeviceConnectFeature: Feature {
    @Setting("device-connect.battery") var showBattery = true
    @Setting("device-connect.seconds") var seconds = 4.0
    /// Levels at or below this show in red.
    @Setting("device-connect.low") var lowLevel = 20
    @Setting("device-connect.disconnect") var onDisconnect = false
    @Setting("device-connect.color") var color = Accent.automatic
    /// Devices at the last look, for noticing which went away.
    private var lastDevices: [BluetoothAudioDevice]?
    private let watcher = AudioWatcher()
    /// Addresses connected at the last look; nil until the first look finished.
    private var known: Set<String>?
    /// Bumped by `stop()` so that late results are dropped.
    private var generation = 0
    private var pending: [DispatchWorkItem] = []
    private var shownUntil = Date.distantPast
    static let activityID = "device-connect"

    init() {
        super.init(FeatureInfo(id: "device-connect", title: "Headphones in the Notch", summary: "Shows the name and battery of AirPods and other Bluetooth headphones in the notch when they connect.",
                               icon: "airpods", category: .notch, enabledByDefault: true, keywords: ["airpods", "bluetooth", "headphones", "battery", "connect"],
                               limitations: "Battery levels appear only when macOS reports them (AirPods, Beats and some other headphones), usually a moment after connecting. Other devices show their name only. Only audio devices are noticed."))
    }

    override func start() throws {
        watcher.watch(AudioObjectID(kAudioObjectSystemObject), SystemAudio.address(kAudioHardwarePropertyDevices)) { [weak self] in self?.look() }
        look()
    }
    override func stop() {
        watcher.stop(); known = nil; lastDevices = nil; generation += 1
        pending.forEach { $0.cancel() }; pending = []
        LiveActivities.shared.end(Self.activityID)
    }

    /// Core Audio can stall while a device connects, so the list is read off the main thread.
    private func look() {
        let g = generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let now = BluetoothAudio.devices()
            DispatchQueue.main.async {
                guard let self, g == self.generation else { return }
                let new = DeviceBatteryParser.newlyConnected(known: self.known, now: now)
                let gone = DeviceBatteryParser.disconnected(before: self.lastDevices, now: now)
                self.known = Set(now.map(\.address)); self.lastDevices = now
                if let d = new.last { self.connected(d) } else if self.onDisconnect, let d = gone.last { self.disconnected(d) }
            }
        }
    }

    func connected(_ d: BluetoothAudioDevice) {
        shownUntil = Date().addingTimeInterval(seconds)
        LiveActivities.shared.post(Self.activity(d, nil, low: lowLevel, tint: tint), for: seconds)
        guard showBattery, !Settings.isTesting else { return }
        pending.forEach { $0.cancel() }; pending = []
        // Headphones report their levels a moment after the link comes up; look twice.
        for delay in [0.8, 2.5] { fetch(d, after: delay) }
    }
    private func fetch(_ d: BluetoothAudioDevice, after delay: Double) {
        let g = generation
        let w = DispatchWorkItem { [weak self] in
            DispatchQueue.global(qos: .utility).async {
                let b = BluetoothAudio.battery(for: d.address)
                DispatchQueue.main.async {
                    guard let self, g == self.generation, let b, LiveActivities.shared.contains(Self.activityID) else { return }
                    self.pending.forEach { $0.cancel() }; self.pending = []
                    LiveActivities.shared.post(Self.activity(d, b, low: self.lowLevel, tint: self.tint), for: max(1.5, self.shownUntil.timeIntervalSinceNow))
                }
            }
        }
        pending.append(w)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    static func icon(_ name: String) -> String {
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpodspro" }
        if n.contains("airpods") { return "airpods" }
        if n.contains("beats") { return "beats.headphones" }
        return "headphones"
    }
    var tint: Color { color.color(Ink.blue) }
    func disconnected(_ d: BluetoothAudioDevice) {
        pending.forEach { $0.cancel() }; pending = []
        LiveActivities.shared.post(Self.activity(d, nil, tint: tint, gone: true), for: min(seconds, 3))
    }
    static func activity(_ d: BluetoothAudioDevice, _ b: DeviceBattery?, low: Int = 20, tint: Color = Ink.blue, gone: Bool = false) -> LiveActivity {
        let parts = b?.parts ?? []
        let spoken = parts.map { "\($0.1) \($0.2) percent" }.joined(separator: ", ")
        let nameWidth = (d.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .semibold)]).width
        let width = min(max(nameWidth + CGFloat(max(1, parts.count)) * 62 + 70, 180), 420)
        let row = HStack(spacing: 8) {
            Image(systemName: icon(d.name)).font(.system(size: 13, weight: .semibold)).foregroundStyle(gone ? Ink.secondary : tint)
                // Says hello twice when the headphones arrive.
                .symbolEffect(.pulse, options: .repeat(2), isActive: !gone)
            Text(d.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if parts.isEmpty { Text(gone ? "Disconnected" : "Connected").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Ink.secondary).fixedSize() }
            ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                HStack(spacing: 3) {
                    if !p.0.isEmpty { Text(p.0).foregroundStyle(Ink.secondary) }
                    Text("\(p.2)%").monospacedDigit().foregroundStyle(p.2 <= low ? Ink.red : Ink.primary).numericTransition()
                }.font(.system(size: 11.5, weight: .medium)).fixedSize()
                .transition(.scale(scale: 0.8, anchor: .trailing).combined(with: .opacity))
            }
        }.springAnimation(value: parts.map(\.2)).accessibilityElement(children: .ignore).accessibilityLabel(gone ? "\(d.name) disconnected" : spoken.isEmpty ? "\(d.name) connected" : "\(d.name) connected, \(spoken)")
        var a = LiveActivity(id: activityID, kind: .device, title: "\(d.name) \(gone ? "disconnected" : "connected")", subtitle: spoken, leadingWidth: 0, trailingWidth: 0, tint: tint) { EmptyView() } trailing: { EmptyView() }
            .detail(CGSize(width: width, height: 32)) { row.padding(.horizontal, 10).frame(maxHeight: .infinity).notchGlass(Capsule()).padding(.horizontal, 2).padding(.bottom, 5) }
        a.inline = (width, { AnyView(row.padding(.horizontal, 14)) })
        return a
    }

    override var settingsView: AnyView? {
        AnyView(Observing(self) { f in
            VStack(alignment: .leading, spacing: 18) {
                SettingsGroup("When headphones connect", footer: "Battery levels are read from macOS once or twice right after connecting, never on a timer.") {
                    SwitchRow("Show battery levels", isOn: bind(f, \.showBattery))
                    if f.showBattery { StepperRow("Red at or below", value: bind(f, \.lowLevel), in: 5...50, format: { "\($0)%" }) }
                    SliderRow("Stay for", value: bind(f, \.seconds), in: 2...8) { String(format: "%.0f s", $0) }
                }
                .springAnimation(value: f.showBattery)
                SettingsGroup("More") {
                    SwitchRow("Also show when they disconnect", isOn: bind(f, \.onDisconnect))
                    AccentRow("Colour", selection: bind(f, \.color), automatic: Ink.blue, automaticHelp: "Blue")
                }
            }
        })
    }
}

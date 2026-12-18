import SwiftUI
import UserNotifications
import QoLCore

/// One alert the user can turn on: a threshold that has to hold for a while before it is reported.
struct StatsAlert: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case cpu, temperature, memory, disk, battery
        var title: String { switch self { case .cpu: "Sustained processor load"; case .temperature: "High temperature"; case .memory: "Memory pressure"; case .disk: "Low disk space"; case .battery: "Low battery" } }
        var icon: String { switch self { case .cpu: "cpu"; case .temperature: "thermometer.high"; case .memory: "memorychip"; case .disk: "internaldrive"; case .battery: "battery.25percent" } }
        /// Low readings are the problem for disk and battery, high ones for the rest.
        var below: Bool { self == .disk || self == .battery }
        var range: ClosedRange<Double> { switch self { case .cpu: 50...100; case .temperature: 60...110; case .memory: 2...4; case .disk: 1...100; case .battery: 5...50 } }
        func breached(_ value: Double, _ threshold: Double) -> Bool { below ? value <= threshold : value >= threshold }
    }
    var kind: Kind, on = false, threshold: Double, duration: TimeInterval
    var id: Kind { kind }
    static let defaults: [StatsAlert] = [
        .init(kind: .cpu, threshold: 90, duration: 300), .init(kind: .temperature, threshold: 95, duration: 120), .init(kind: .memory, threshold: 4, duration: 60),
        .init(kind: .disk, threshold: 10, duration: 0), .init(kind: .battery, threshold: 10, duration: 0)]
    /// Stored rules, with any kind missing from older settings filled in from the defaults.
    static func merged(_ stored: [StatsAlert]) -> [StatsAlert] { defaults.map { d in stored.first { $0.kind == d.kind } ?? d } }
}

/// Tracks how long each condition has held, and when each alert last went out.
struct AlertMonitor {
    /// A gap this long between readings (sleep, the feature paused) restarts every duration.
    var maxGap: TimeInterval = 90
    private var since: [StatsAlert.Kind: Date] = [:], last: [StatsAlert.Kind: Date] = [:], lastCheck: Date?
    /// Conditions that have held long enough, with their current value. Independent of the cooldown.
    private(set) var active: [StatsAlert.Kind: Double] = [:]

    /// Returns the alerts to send now.
    mutating func check(_ values: [StatsAlert.Kind: Double], rules: [StatsAlert], cooldown: TimeInterval, now: Date) -> [StatsAlert.Kind] {
        if let l = lastCheck, now.timeIntervalSince(l) > maxGap || now < l { since = [:] }
        lastCheck = now
        var fired: [StatsAlert.Kind] = [], act: [StatsAlert.Kind: Double] = [:]
        for r in rules {
            guard r.on, let v = values[r.kind], r.kind.breached(v, r.threshold) else { since[r.kind] = nil; continue }
            let start = since[r.kind] ?? now; since[r.kind] = start
            guard now.timeIntervalSince(start) >= r.duration else { continue }
            act[r.kind] = v
            if let l = last[r.kind], now.timeIntervalSince(l) < cooldown { continue }
            last[r.kind] = now; fired.append(r.kind)
        }
        active = act
        return fired
    }
    /// The values alerts are judged on. A reading the Mac does not provide is left out, never assumed.
    static func values(_ s: StatsSample, freeDisk: Int64?) -> [StatsAlert.Kind: Double] {
        var v: [StatsAlert.Kind: Double] = [:]
        if !s.cores.isEmpty { v[.cpu] = s.cpu * 100 } // the first sample has no load yet
        if let t = s.cpuTemp { v[.temperature] = t }
        if s.memory.total > 0 { v[.memory] = Double(s.memory.pressure) }
        if let f = freeDisk { v[.disk] = Double(f) / 1e9 }
        if let b = s.battery, !b.onAC { v[.battery] = Double(b.percent) }
        return v
    }
    static func valueText(_ k: StatsAlert.Kind, _ v: Double, unit: TempUnit = .celsius) -> String {
        switch k {
        case .cpu, .battery: "\(Int(v.rounded()))%"
        case .temperature: unit.text(v)
        case .memory: v >= 4 ? "Critical" : v >= 2 ? "High" : "Normal"
        case .disk: v < 10 ? String(format: "%.1f GB", v) : "\(Int(v.rounded())) GB"
        }
    }
    static func durationText(_ s: TimeInterval) -> String { s <= 0 ? "right away" : s < 60 ? "\(Int(s)) s" : "\(Int((s / 60).rounded())) min" }
    static func message(_ r: StatsAlert, value v: Double, unit: TempUnit = .celsius) -> (title: String, body: String) {
        let held = r.duration > 0 ? " for \(durationText(r.duration))" : "", now = valueText(r.kind, v, unit: unit), limit = valueText(r.kind, r.threshold, unit: unit)
        switch r.kind {
        case .cpu: return ("Processor busy", "Processor load has been at or above \(limit)\(held). Now \(now).")
        case .temperature: return ("Mac is running hot", "Processor temperature has been at or above \(limit)\(held). Now \(now).")
        case .memory: return ("Memory pressure is \(now.lowercased())", "It has been \(now.lowercased())\(held). Quitting apps you are not using frees memory.")
        case .disk: return ("Low disk space", "\(now) free on the startup disk (alert below \(limit)).")
        case .battery: return ("Battery low", "\(now) left (alert at \(limit)). Connect the charger.")
        }
    }
}

/// macOS notifications when the app is allowed to post them, otherwise the app's own on-screen message.
@MainActor enum Notify {
    /// Notifications need a real app bundle. A bare executable (tests, `swift run`) uses the fallback.
    static var available: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }
    /// Call in response to the user turning on something that notifies.
    static func requestPermission() {
        guard !Settings.isTesting, available else { return }
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }
    static func post(id: String, title: String, body: String, icon: String) {
        guard !Settings.isTesting else { return }
        let fallback = { Toast.show("\(title). \(body)", icon: icon) }
        guard available else { fallback(); return }
        Task {
            let c = UNUserNotificationCenter.current(), status = await c.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { fallback(); return }
            let n = UNMutableNotificationContent(); n.title = title; n.body = body; n.threadIdentifier = "system-stats"
            do { try await c.add(UNNotificationRequest(identifier: id, content: n, trigger: nil)) } catch { fallback() }
        }
    }
}

struct AlertsTile: View {
    @ObservedObject var f: SystemStats
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Alerts", systemImage: f.activeAlerts.isEmpty ? "checkmark.circle" : "exclamationmark.triangle.fill").font(.caption.bold()).foregroundStyle(f.activeAlerts.isEmpty ? Color.secondary : .orange)
                .contentTransition(.symbolEffect(.replace)).bounce(on: f.activeAlerts.count)
            if !f.alertRules.contains(where: \.on) { Text("No alerts turned on").font(.caption).foregroundStyle(.secondary) }
            else if f.activeAlerts.isEmpty { Text("All readings normal").font(.caption).foregroundStyle(.secondary) }
            ForEach(StatsAlert.Kind.allCases.filter { f.activeAlerts[$0] != nil }, id: \.self) { k in
                HStack(spacing: 4) { Image(systemName: k.icon).frame(width: 14); Text(k.title).lineLimit(1); Spacer(minLength: 2); Text(AlertMonitor.valueText(k, f.activeAlerts[k] ?? 0, unit: f.unit)).monospacedDigit().numericTransition() }.font(.caption).streamIn()
            }
        }.springAnimation(value: f.activeAlerts.count).padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct AlertSettings: View {
    @ObservedObject var f: SystemStats
    var body: some View {
        SettingsGroup("Alerts", footer: "Sent as macOS notifications when this app may post them, otherwise as a short message on screen. Readings are taken while System Monitor is on, at its update interval. A reading this Mac does not provide never triggers an alert.") {
            ForEach(f.alertRules) { r in
                SettingsRow(r.kind.title, detail: detail(r)) { Toggle(r.kind.title, isOn: bind(r.kind, \.on)).toggleStyle(.switch) }
                if r.on {
                    if r.kind == .memory {
                        SettingsRow("Alert at") { GlassTabs(selection: bind(r.kind, \.threshold), items: [(2.0, "High", nil), (4.0, "Critical", nil)]).fixedSize() }.streamIn()
                    } else {
                        SliderRow("Alert \(r.kind.below ? "below" : "above")", value: bind(r.kind, \.threshold), in: r.kind.range) { AlertMonitor.valueText(r.kind, $0, unit: f.unit) }
                    }
                    SliderRow("For at least", value: Binding(get: { r.duration / 60 }, set: { v in f.update(r.kind) { $0.duration = (v * 2).rounded() * 30 } }), in: 0...30) { AlertMonitor.durationText($0 * 60) }.streamIn()
                }
            }
            .springAnimation(value: f.alertRules.map(\.on))
            SliderRow("Repeat an alert at most every", value: Binding(get: { f.cooldown }, set: { f.cooldown = $0.rounded() }), in: 5...240) { "\(Int($0)) min" }
        }
    }
    private func detail(_ r: StatsAlert) -> String {
        let v = f.activeAlerts[r.kind].map { "Now: " + AlertMonitor.valueText(r.kind, $0, unit: f.unit) }
        return r.on ? [r.kind.below ? "below" : "at or above", AlertMonitor.valueText(r.kind, r.threshold, unit: f.unit), r.duration > 0 ? "for \(AlertMonitor.durationText(r.duration))" : nil, v.map { "· " + $0 }].compactMap { $0 }.joined(separator: " ") : "Off"
    }
    private func bind<T>(_ k: StatsAlert.Kind, _ p: WritableKeyPath<StatsAlert, T>) -> Binding<T> {
        Binding(get: { f.alertRules.first { $0.kind == k }![keyPath: p] }, set: { v in f.update(k) { $0[keyPath: p] = v } })
    }
}

import SwiftUI
import AppKit
import Combine
import IOKit.ps
import QoLCore

struct PowerState: Equatable {
    var level: Int
    var plugged: Bool
    var charging: Bool
    var minutesLeft: Int?

    /// nil on Macs without a battery.
    static func read() -> PowerState? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for s in list {
            guard let d = IOPSGetPowerSourceDescription(blob, s)?.takeUnretainedValue() as? [String: Any], let p = parse(d) else { continue }
            return p
        }
        return nil
    }
    static func parse(_ d: [String: Any]) -> PowerState? {
        guard d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType, let cur = d[kIOPSCurrentCapacityKey] as? Int, let mx = d[kIOPSMaxCapacityKey] as? Int, mx > 0 else { return nil }
        let charging = d[kIOPSIsChargingKey] as? Bool ?? false
        let t = d[charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int
        return PowerState(level: min(100, cur * 100 / mx), plugged: d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue, charging: charging, minutesLeft: t.flatMap { $0 > 0 ? $0 : nil })
    }

    enum Event: Equatable { case plugged, unplugged, full, low(Int) }
    /// What is worth telling after a change. Each threshold fires once on the way down.
    static func event(from a: PowerState?, to b: PowerState, thresholds: [Int]) -> Event? {
        guard let a else { return nil }
        if a.plugged != b.plugged { return b.plugged ? .plugged : .unplugged }
        if b.plugged, a.level < 100, b.level == 100 { return .full }
        if !b.plugged, let t = thresholds.sorted().first(where: { a.level > $0 && b.level <= $0 }) { return .low(t) }
        return nil
    }
}

@MainActor
final class BatteryLiveFeature: Feature {
    @Setting("battery-live.low") var lowLevel = 20.0
    @Published private(set) var power: PowerState?
    let events = PassthroughSubject<PowerState.Event, Never>()
    private var source: CFRunLoopSource?

    init() {
        super.init(FeatureInfo(id: "battery-live", title: "Charging Animation", summary: "Shows the battery in the notch when you plug in, unplug or run low.",
                               icon: "battery.100percent.bolt", category: .notch, keywords: ["battery", "power", "charger"]))
    }
    override func start() throws {
        power = PowerState.read()
        guard power != nil else { throw FeatureError("This Mac has no battery.") }
        let me = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let f = Unmanaged<BatteryLiveFeature>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { f.changed() }
        }, me)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
    }
    override func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; power = nil
        LiveActivities.shared.end("battery")
    }
    private func changed() {
        guard let now = PowerState.read(), now != power else { return }
        let e = PowerState.event(from: power, to: now, thresholds: [Int(lowLevel), 10, 5])
        power = now
        guard let e else { return }
        events.send(e)
        LiveActivities.shared.post(Self.activity(now, e), for: 4)
    }
    static func activity(_ p: PowerState, _ e: PowerState.Event) -> LiveActivity {
        let low = { if case .low = e { true } else { false } }()
        let tint = low ? Ink.red : p.plugged ? Ink.green : p.level <= 20 ? Ink.orange : .white
        let title = switch e { case .plugged: "Charging"; case .unplugged: "On battery"; case .full: "Fully charged"; case .low: "Battery low" }
        let left = p.minutesLeft.map { p.charging ? "\($0 / 60)h \($0 % 60)m to full" : "\($0 / 60)h \($0 % 60)m left" } ?? ""
        return LiveActivity(id: "battery", kind: .battery, title: title, subtitle: left, leadingWidth: 88, trailingWidth: 66, tint: tint) {
            Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize().frame(maxWidth: .infinity, alignment: .leading)
        } trailing: {
            HStack(spacing: 6) { Text("\(p.level)%").monospacedDigit().foregroundStyle(tint).fixedSize(); BatteryGlyph(level: p.level, tint: tint, bolt: p.plugged) }
        }
    }
    override var settingsView: AnyView? {
        AnyView(Observing(self) { f in SettingsGroup("Charging animation") { SliderRow("Warn at", value: bind(f, \.lowLevel), in: 5...50) { "\(Int($0))%" } } })
    }
}

struct BatteryGlyph: View {
    var level: Int, tint: Color, bolt: Bool
    @State private var shown = 0.0
    var body: some View {
        HStack(spacing: 1.5) {
            RoundedRectangle(cornerRadius: 3.5, style: .continuous).strokeBorder(.white.opacity(0.4), lineWidth: 1).frame(width: 25, height: 12.5)
                .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 2, style: .continuous).fill(tint).frame(width: max(2, 21 * shown), height: 8.5).padding(.leading, 2) }
                .overlay { if bolt { Image(systemName: "bolt.fill").font(.system(size: 8, weight: .black)).foregroundStyle(.white).shadow(color: .black, radius: 1) } }
            Capsule().fill(.white.opacity(0.4)).frame(width: 1.5, height: 4.5)
        }
        .onAppear { withAnimation(Motion.reduced ? nil : .spring(response: 0.9, dampingFraction: 0.8)) { shown = Double(level) / 100 } }
        .accessibilityHidden(true)
    }
}

// MARK: Fringe

@MainActor
final class FringeFeature: Feature {
    @Setting("fringe.music") var music = true
    @Setting("fringe.charging") var charging = true
    @Setting("fringe.notifications") var notifications = true
    @Setting("fringe.always") var always = false
    @Setting("fringe.strength") var strength = 0.7
    @Setting("fringe.hue") var hue = 0.6
    private var bag = Set<AnyCancellable>()
    private var pulseEnd: DispatchWorkItem?
    private var seen = Set<String>()

    init() {
        super.init(FeatureInfo(id: "fringe", title: "Edge Glow", summary: "A soft coloured edge around the notch that reacts to music, charging and notifications.",
                               icon: "light.max", category: .notch, keywords: ["glow", "light", "colour", "decoration"],
                               limitations: "Decorative. With music it takes the colour of the cover and pulses on track changes; it does not follow the sound."))
    }
    override func start() throws {
        LiveActivities.shared.$all.receive(on: DispatchQueue.main).sink { [weak self] a in self?.react(a) }.store(in: &bag)
        objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.settle() }.store(in: &bag)
        settle()
    }
    override func stop() { bag = []; pulseEnd?.cancel(); pulseEnd = nil; seen = []; NotchGlow.shared.color = nil; NotchGlow.shared.strength = 0 }

    private func react(_ a: [LiveActivity]) {
        // A music activity is one per track; the others one per appearance.
        let now = Set(a.map { $0.kind == .music ? "music:\($0.title)" : $0.id })
        for x in a where !seen.contains(x.kind == .music ? "music:\(x.title)" : x.id) {
            switch x.kind {
            case .music where music, .battery where charging, .notification where notifications: pulse(x.tint)
            default: break
            }
        }
        seen = now
        if pulseEnd == nil { settle() }
    }
    private func pulse(_ c: Color) {
        pulseEnd?.cancel()
        NotchGlow.shared.color = c
        withAnimation(.easeOut(duration: 0.25)) { NotchGlow.shared.strength = strength }
        let w = DispatchWorkItem { [weak self] in self?.pulseEnd = nil; self?.settle() }
        pulseEnd = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: w)
    }
    /// Resting glow. Static, so it costs nothing.
    private func settle() {
        guard pulseEnd == nil else { return }
        let g = NotchGlow.shared
        let track = music ? LiveActivities.shared.all.first { $0.kind == .music } : nil
        let c = track?.tint ?? (always ? Color(hue: hue, saturation: 0.7, brightness: 1) : nil)
        withAnimation(.easeInOut(duration: 0.8)) {
            if let c { g.color = c; g.strength = strength * (track != nil ? 0.55 : 0.5) } else { g.strength = 0 }
        }
        if c == nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { if g.strength == 0 { g.color = nil } } }
    }
    override var settingsView: AnyView? { AnyView(FringeSettings(f: self)) }
}

private struct FringeSettings: View {
    @ObservedObject var f: FringeFeature
    var body: some View {
        SettingsGroup("Edge glow") {
            SettingsRow("Music", detail: "Uses the colour of the cover") { Toggle("", isOn: $f.music).toggleStyle(.switch) }
            SettingsRow("Charging") { Toggle("", isOn: $f.charging).toggleStyle(.switch) }
            SettingsRow("Notifications") { Toggle("", isOn: $f.notifications).toggleStyle(.switch) }
            SettingsRow("Always glow") { Toggle("", isOn: $f.always).toggleStyle(.switch) }
            if f.always {
                SettingsRow("Colour") {
                    HStack { Slider(value: $f.hue, in: 0...1) { Text("Colour") }.frame(width: 180); Circle().fill(Color(hue: f.hue, saturation: 0.7, brightness: 1)).frame(width: 16, height: 16) }
                }
            }
            SliderRow("Strength", value: $f.strength, in: 0.2...1) { "\(Int($0 * 100))%" }
        }
    }
}

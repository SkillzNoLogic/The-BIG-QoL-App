import SwiftUI
import Combine
import CoreAudio
import AudioToolbox
import QoLCore

/// Which device should be the default after something changed. Pure.
enum DevicePolicy {
    /// `priority`: best first. `recent`: devices that connected a moment ago.
    /// Acts only around a connection or disconnection, so a manual choice at any other time is respected.
    static func pick(priority: [String], available: Set<String>, recent: Set<String>, current: String?) -> String? {
        guard let best = priority.first(where: available.contains), best != current else { return nil }
        let gone = current.map { !available.contains($0) } ?? true
        return gone || recent.contains(best) || recent.contains(current!) ? best : nil
    }
    static func lock(_ uid: String?, available: Set<String>, current: String?) -> String? {
        guard let uid, available.contains(uid), uid != current else { return nil }
        return uid
    }
}

/// Stops a tug of war with another app that keeps changing the same setting.
struct RateLimit {
    var limit = 6, window = 10.0
    private var times: [Double] = []
    init(limit: Int = 6, window: Double = 10) { self.limit = limit; self.window = window }
    mutating func allow(_ t: Double) -> Bool {
        times.removeAll { t - $0 > window }
        guard times.count < limit else { return false }
        times.append(t); return true
    }
}

/// Keeps sound from blasting out of the speakers when headphones go away. Pure.
enum DisconnectGuard {
    enum Mode: String, Codable, CaseIterable {
        case off, lower, mute
        var title: String { switch self { case .off: "Do nothing"; case .lower: "Lower the volume"; case .mute: "Mute" } }
    }
    enum Action: Equatable { case mute, volume(Float) }
    /// Bluetooth audio, or a device whose name says it is worn.
    static func isHeadphones(name: String, transport: UInt32) -> Bool {
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE { return true }
        let n = name.lowercased()
        return ["headphone", "airpods", "headset", "earbud", "earphone", "buds"].contains { n.contains($0) }
    }
    /// `chosen` empty means "any headphones".
    static func isWatched(uid: String, name: String, transport: UInt32, chosen: [String]) -> Bool {
        chosen.isEmpty ? isHeadphones(name: name, transport: transport) : chosen.contains(uid)
    }
    /// nil: leave it. Lowering never raises a volume that is already below the level.
    static func action(_ mode: Mode, level: Float, currentVolume: Float?) -> Action? {
        switch mode {
        case .off: return nil
        case .mute: return .mute
        case .lower:
            guard let v = currentVolume else { return .volume(level) } // unknown: lowering is the safe side
            return v > level + 0.005 ? .volume(level) : nil
        }
    }
}

/// Tells a disconnection of the default output apart from switching away from it by hand.
/// macOS may move the default a moment before the device leaves the list, or after; both orders count. Pure.
struct DisconnectWatch {
    var window = 3.0
    private var current: (uid: String, watched: Bool)?
    private var left: (uid: String, at: Double)?
    /// True when sound should be guarded now. Moving to other headphones needs no guard.
    mutating func update(defaultOutput: String?, defaultWatched: Bool, available: Set<String>, now t: Double) -> Bool {
        if let c = current, c.uid != defaultOutput, c.watched { left = (c.uid, t) }
        current = defaultOutput.map { ($0, defaultWatched) }
        guard let l = left else { return false }
        if t - l.at > window || l.uid == defaultOutput { left = nil; return false } // switched by hand, or back again
        guard !available.contains(l.uid), defaultOutput != nil else { return false } // still here, or no output yet: wait
        left = nil
        return !defaultWatched
    }
}

/// Output volume and mute of one device.
protocol OutputHardware {
    func volume(_ uid: String) -> Float?
    func setVolume(_ uid: String, _ v: Float) -> Bool
    func setMuted(_ uid: String, _ on: Bool) -> Bool
}

struct SystemOutputs: OutputHardware {
    private func object(_ uid: String) -> AudioObjectID? { AudioSystem.read().first { $0.uid == uid && $0.hasOutput }?.object }
    private let main = HAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    private let mute = HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    private func channel(_ e: UInt32) -> AudioObjectPropertyAddress { HAL.address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, e) }
    private func channels(_ o: AudioObjectID) -> [UInt32] { (UInt32(0)...8).filter { HAL.isSettable(o, channel($0)) } }

    /// The same volume the menu bar slider shows, or the loudest channel when the device has no such control.
    func volume(_ uid: String) -> Float? {
        guard let o = object(uid) else { return nil }
        if let v = HAL.get(o, main, Float32(0)) { return v }
        return channels(o).compactMap { HAL.get(o, channel($0), Float32(0)) }.max()
    }
    func setVolume(_ uid: String, _ v: Float) -> Bool {
        guard let o = object(uid) else { return false }
        let x = Float32(min(max(v, 0), 1))
        if HAL.isSettable(o, main), HAL.set(o, main, x) { return true }
        let c = channels(o)
        return !c.isEmpty && c.allSatisfy { HAL.set(o, channel($0), x) }
    }
    func setMuted(_ uid: String, _ on: Bool) -> Bool {
        guard let o = object(uid) else { return false }
        if HAL.isSettable(o, mute), HAL.set(o, mute, UInt32(on ? 1 : 0)) { return true }
        return on && setVolume(uid, 0)
    }
}

final class AudioSwitcher: Feature {
    @Setting("audio-switcher.outputs") var outputPriority: [String] = []
    @Setting("audio-switcher.inputs") var inputPriority: [String] = []
    @Setting("audio-switcher.lock-input") var lockedInput: String? = nil { didSet { if isRunning { evaluate() } } }
    @Setting("audio-switcher.names") var names: [String: String] = [:]
    @Setting("audio-switcher.disconnect") var disconnectMode = DisconnectGuard.Mode.off
    @Setting("audio-switcher.disconnect-level") var disconnectLevel = 0.25
    /// Outputs whose disconnection is guarded; empty means any headphones.
    @Setting("audio-switcher.disconnect-devices") var guardedOutputs: [String] = []
    /// Favourites take over when they connect.
    @Setting("audio-switcher.auto") var autoSwitch = true
    @Setting("audio-switcher.notify-auto") var notifyAuto = false
    @Setting("audio-switcher.toast") var toast = true
    /// Devices left out of “Next…”, the device commands and the notch.
    @Setting("audio-switcher.hidden") var hidden: [String] = []
    @Setting("audio-switcher.cycle-favourites") var cycleFavourites = false
    var outputs: OutputHardware = SystemOutputs()
    private var watch = DisconnectWatch()
    private var bag: AnyCancellable?
    private var known: Set<String> = []
    private var connected: [String: Double] = [:]
    private var limiter = RateLimit()
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init() {
        super.init(FeatureInfo(id: "audio-switcher", title: "Audio Switcher", summary: "Switch speakers and microphones quickly, with favourites that take over when connected.",
            icon: "hifispeaker.2", category: .audio, keywords: ["output", "input", "airpods", "microphone", "lock", "priority", "headphones", "disconnect", "speakers"],
            limitations: "When headphones disconnect, macOS moves the sound to the next output by itself; the volume is lowered a moment later, so a fraction of a second can still be heard. Bluetooth speakers count as headphones unless you choose the outputs yourself. Outputs without a volume control cannot be lowered and are reported."))
    }
    override func start() throws {
        AudioSystem.shared.retain()
        watch = DisconnectWatch()
        known = Set(AudioSystem.shared.devices.map(\.uid))
        bag = AudioSystem.shared.changed.sink { [weak self] in self?.evaluate() }
        evaluate()
    }
    override func stop() { guard bag != nil else { return }; bag = nil; connected = [:]; AudioSystem.shared.release() }

    private func evaluate() {
        let sys = AudioSystem.shared, t = now, uids = Set(sys.devices.map(\.uid))
        for u in uids.subtracting(known) { connected[u] = t }
        known = uids; connected = connected.filter { t - $0.value < 5 } // macOS switches a moment after the device appears
        let recent = Set(connected.keys)
        let new = sys.devices.reduce(into: names) { $0[$1.uid] = $1.name }
        if new != names { names = new }
        let outs = Set(sys.outputs.map(\.uid)), def = sys.device(sys.defaultOutput)
        let lost = watch.update(defaultOutput: sys.defaultOutput, defaultWatched: def.map(isGuarded) ?? false, available: outs, now: t)
        let pick = autoSwitch ? DevicePolicy.pick(priority: outputPriority, available: outs, recent: recent, current: sys.defaultOutput) : nil
        if let u = pick { choose(u, false, t) }
        if lost, let target = sys.device(pick ?? sys.defaultOutput) { guardSound(target) }
        let ins = Set(sys.inputs.map(\.uid))
        if let u = DevicePolicy.lock(lockedInput, available: ins, current: sys.defaultInput) { choose(u, true, t) }
        else if autoSwitch, lockedInput.map({ !ins.contains($0) }) ?? true,
                let u = DevicePolicy.pick(priority: inputPriority, available: ins, recent: recent, current: sys.defaultInput) { choose(u, true, t) }
    }
    func isGuarded(_ d: AudioDeviceInfo) -> Bool { DisconnectGuard.isWatched(uid: d.uid, name: d.name, transport: d.transport, chosen: guardedOutputs) }
    /// The headphones are gone and `d` plays now.
    func guardSound(_ d: AudioDeviceInfo) {
        guard let a = DisconnectGuard.action(disconnectMode, level: Float(disconnectLevel), currentVolume: outputs.volume(d.uid)) else { return }
        switch a {
        case .mute:
            if outputs.setMuted(d.uid, true) { Toast.show("Headphones disconnected: \(d.name) muted", icon: "speaker.slash") }
            else { Toast.show("Headphones disconnected, but \(d.name) could not be muted", icon: "exclamationmark.triangle") }
        case .volume(let v):
            if outputs.setVolume(d.uid, v) { Toast.show("Headphones disconnected: \(d.name) at \(Int((v * 100).rounded()))%", icon: "speaker.wave.1") }
            else { Toast.show("Headphones disconnected, but the volume of \(d.name) cannot be changed", icon: "exclamationmark.triangle") }
        }
    }
    private func choose(_ uid: String, _ input: Bool, _ t: Double) {
        guard let d = AudioSystem.shared.device(uid), limiter.allow(t) else { return }
        if AudioSystem.shared.select(d, input: input) { Feedback.toast(notifyAuto, "\(input ? "Microphone" : "Output"): \(d.name)", icon: d.icon) }
    }
    func select(_ d: AudioDeviceInfo, input: Bool) {
        if input, lockedInput != nil { lockedInput = d.uid } // choosing another microphone moves the lock
        if AudioSystem.shared.select(d, input: input) { Feedback.toast(toast, d.name, icon: d.icon) } else { Toast.show("\(d.name) could not be selected", icon: "exclamationmark.triangle") }
    }
    /// Devices “Next…” steps through, in order. Pure.
    static func cycleList(_ all: [String], favourites: [String], hidden: [String], favouritesOnly: Bool) -> [String] {
        let shown = all.filter { !hidden.contains($0) }
        guard favouritesOnly else { return shown }
        let fav = favourites.filter(shown.contains)
        return fav.isEmpty ? shown : fav
    }
    private func cycle(input: Bool) {
        let s = AudioSystem.shared
        let ids = Self.cycleList((input ? s.inputs : s.outputs).map(\.uid), favourites: input ? inputPriority : outputPriority, hidden: hidden, favouritesOnly: cycleFavourites)
        guard !ids.isEmpty else { return }
        let i = ids.firstIndex(of: (input ? s.defaultInput : s.defaultOutput) ?? "") ?? -1
        if let d = s.device(ids[(i + 1) % ids.count]) { select(d, input: input) }
    }
    func visible(_ l: [AudioDeviceInfo]) -> [AudioDeviceInfo] { l.filter { !hidden.contains($0.uid) } }
    override var commands: [QoLCommand] {
        let s = AudioSystem.shared
        func list(_ l: [AudioDeviceInfo], _ input: Bool) -> [QoLCommand] {
            l.map { d in QoLCommand(id: "audio-switcher.\(input ? "input" : "output").\(d.uid)", title: "\(input ? "Microphone" : "Output"): \(d.name)", icon: d.icon, keywords: ["audio", "sound", "switch"]) { [weak self] in self?.select(d, input: input) } }
        }
        return [QoLCommand(id: "audio-switcher.next-output", title: "Next Audio Output", icon: "hifispeaker") { [weak self] in self?.cycle(input: false) },
                QoLCommand(id: "audio-switcher.next-input", title: "Next Microphone", icon: "mic") { [weak self] in self?.cycle(input: true) }]
            + (isRunning ? list(visible(s.outputs), false) + list(visible(s.inputs), true) : [])
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "audio-switcher.devices", title: "Audio Devices", icon: "hifispeaker.2", size: .medium) { [weak self] in if let self { DeviceTile(f: self, system: .shared) } }]
    }
    /// Names of devices seen before, so that disconnected favourites keep their name.
    override var keysKeptOnReset: Set<String> { ["audio-switcher.names"] }
    override var settingsView: AnyView? { AnyView(AudioSwitcherView(f: self, system: .shared)) }
}

private struct DeviceTile: View {
    @ObservedObject var f: AudioSwitcher
    @ObservedObject var system: AudioSystem
    @Namespace private var ns
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            column("Output", f.visible(system.outputs), system.defaultOutput, false)
            column("Microphone", f.visible(system.inputs), system.defaultInput, true)
        }
        .springAnimation(value: system.defaultOutput).springAnimation(value: system.defaultInput)
    }
    private func column(_ t: String, _ l: [AudioDeviceInfo], _ current: String?, _ input: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(l) { d in
                        let on = d.uid == current
                        Button { f.select(d, input: input) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: on ? "checkmark.circle.fill" : d.icon).symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(on ? Color.accentColor : .secondary).frame(width: 16).contentTransition(.symbolEffect(.replace))
                                Text(d.name).lineLimit(1); Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            // The highlight slides to the device in use.
                            .background {
                                if on { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.16)).matchedGeometryEffect(id: "current-\(input)", in: ns) }
                            }
                            .contentShape(.rect)
                        }.buttonStyle(.pressable).font(.callout).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct AudioSwitcherView: View {
    @ObservedObject var f: AudioSwitcher
    @ObservedObject var system: AudioSystem
    var body: some View {
        if !f.isRunning { SettingsGroup { EmptyStateView("Audio Switcher is off", message: "Turn this on to see your devices.", symbol: "hifispeaker.2") } }
        else {
            section("Outputs", system.outputs, system.defaultOutput, false, $f.outputPriority)
            section("Microphones", system.inputs, system.defaultInput, true, $f.inputPriority)
            SettingsGroup(footer: "Keeps this microphone selected, for example when AirPods connect.") {
                SettingsRow("Always use microphone") {
                    Picker("Always use microphone", selection: $f.lockedInput) {
                        Text("Off").tag(String?.none)
                        ForEach(system.inputs) { Text($0.name).tag(Optional($0.uid)) }
                        if let l = f.lockedInput, system.device(l) == nil { Text("\(f.names[l] ?? l) (disconnected)").tag(Optional(l)) }
                    }.frame(width: 220)
                }
            }
            SettingsGroup("Behaviour") {
                ToggleRow(title: "Favourites take over when they connect", isOn: $f.autoSwitch)
                ToggleRow(title: "Show the device when I switch", isOn: $f.toast)
                ToggleRow(title: "Tell me when it switches by itself", isOn: $f.notifyAuto)
                ToggleRow(title: "“Next” only steps through favourites", detail: "When none is connected, it steps through every device.", isOn: $f.cycleFavourites)
            }
            DisconnectSection(f: f, system: system)
            SettingsGroup("Hidden devices", footer: "Hidden devices are left out of “Next Output”, “Next Microphone”, the device commands and the notch, for example virtual devices you never pick by hand.") {
                if f.hidden.isEmpty { Label("No hidden devices", systemImage: "eye").font(.caption).foregroundStyle(.secondary).listRowTransition() }
                ForEach(f.hidden, id: \.self) { uid in
                    HStack {
                        Label(system.device(uid)?.name ?? "\(f.names[uid] ?? uid) (disconnected)", systemImage: system.device(uid)?.icon ?? "bolt.slash").lineLimit(1)
                        Spacer()
                        RemoveButton("Show \(f.names[uid] ?? uid) again") { f.hidden.removeAll { $0 == uid } }
                    }
                    .insetRow().listRowTransition()
                }
                Menu {
                    ForEach(system.devices.filter { !f.hidden.contains($0.uid) }) { d in Button(d.name) { Motion.animate { f.hidden.append(d.uid) } } }
                } label: { Label("Hide a Device", systemImage: "eye.slash") }
                .fixedSize()
            }
            .springAnimation(value: f.hidden)
        }
    }
    private func section(_ t: String, _ l: [AudioDeviceInfo], _ current: String?, _ input: Bool, _ p: Binding<[String]>) -> some View {
        SettingsGroup(t, footer: "Starred devices take over when they connect. The first one wins.") {
            let starred = p.wrappedValue, rest = l.filter { !starred.contains($0.uid) }
            ForEach(Array(starred.enumerated()), id: \.element) { i, uid in
                HStack {
                    star(true, f.names[uid] ?? uid) { p.wrappedValue.removeAll { $0 == uid } }
                    Text("\(i + 1).").monospacedDigit().numericTransition().foregroundStyle(.secondary)
                    name(system.device(uid), uid, current)
                    Spacer()
                    HStack(spacing: 2) {
                        Button { Motion.animate { p.wrappedValue.swapAt(i, i - 1) } } label: { Image(systemName: "chevron.up").frame(width: 16, height: 16) }.disabled(i == 0).accessibilityLabel("Move up")
                        Button { Motion.animate { p.wrappedValue.swapAt(i, i + 1) } } label: { Image(systemName: "chevron.down").frame(width: 16, height: 16) }.disabled(i == starred.count - 1).accessibilityLabel("Move down")
                    }
                    .buttonStyle(.pressable).foregroundStyle(.secondary)
                    use(system.device(uid), current, input)
                }
                .insetRow().listRowTransition()
            }
            ForEach(rest) { d in
                HStack { star(false, d.name) { p.wrappedValue.append(d.uid) }; name(d, d.uid, current); Spacer(); use(d, current, input) }
                    .padding(.horizontal, 8).listRowTransition()
            }
            if starred.isEmpty, rest.isEmpty { EmptyStateView("None connected", symbol: input ? "mic.slash" : "speaker.slash") }
        }
        .springAnimation(value: p.wrappedValue).springAnimation(value: l.map(\.uid)).springAnimation(value: current)
    }
    private func star(_ on: Bool, _ n: String, _ a: @escaping () -> Void) -> some View {
        Button { Motion.animate(a) } label: { Image(systemName: on ? "star.fill" : "star").contentTransition(.symbolEffect(.replace)).bounceOn(on) }
            .buttonStyle(.pressable).foregroundStyle(on ? .yellow : .secondary).accessibilityLabel(on ? "Remove \(n) from favourites" : "Add \(n) to favourites")
    }
    private func name(_ d: AudioDeviceInfo?, _ uid: String, _ current: String?) -> some View {
        Label(d?.name ?? "\(f.names[uid] ?? uid) (disconnected)", systemImage: d?.icon ?? "bolt.slash").foregroundStyle(d == nil ? .secondary : .primary).lineLimit(1)
    }
    @ViewBuilder private func use(_ d: AudioDeviceInfo?, _ current: String?, _ input: Bool) -> some View {
        if let d {
            if d.uid == current {
                Label("In use", systemImage: "checkmark.circle.fill").symbolRenderingMode(.hierarchical).foregroundStyle(.green).font(.callout)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
            else { Button("Use") { f.select(d, input: input) }.glassButtonStyle().controlSize(.small).transition(.opacity) }
        }
    }
}

private struct DisconnectSection: View {
    @ObservedObject var f: AudioSwitcher
    @ObservedObject var system: AudioSystem
    var body: some View {
        SettingsGroup("When headphones disconnect", footer: "Applies to the output that plays next, so sound does not suddenly come out of the speakers.") {
            TabsRow(title: "Then", selection: $f.disconnectMode, items: [(DisconnectGuard.Mode.off, "Do nothing", nil), (.lower, "Lower", nil), (.mute, "Mute", nil)])
            if f.disconnectMode == .lower { SliderRow("Lower to", value: $f.disconnectLevel, in: 0...0.6) { "\(Int(($0 * 100).rounded()))%" }.listRowTransition() }
            if f.disconnectMode != .off {
                Group {
                    SettingsRow("Watch", detail: f.guardedOutputs.isEmpty ? "Any headphones: Bluetooth audio and outputs named as headphones." : nil) {
                        Menu {
                            ForEach(system.outputs.filter { !f.guardedOutputs.contains($0.uid) }) { d in Button(d.name) { Motion.animate { f.guardedOutputs.append(d.uid) } } }
                        } label: { Label("Add Output", systemImage: "plus") }
                        .fixedSize()
                    }
                    ForEach(f.guardedOutputs, id: \.self) { uid in
                        HStack {
                            Label(system.device(uid)?.name ?? "\(f.names[uid] ?? uid) (disconnected)", systemImage: system.device(uid)?.icon ?? "bolt.slash").lineLimit(1)
                            Spacer()
                            RemoveButton("Stop watching \(f.names[uid] ?? uid)") { f.guardedOutputs.removeAll { $0 == uid } }
                        }
                        .insetRow().listRowTransition()
                    }
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: f.disconnectMode).springAnimation(value: f.guardedOutputs)
    }
}

// MARK: Microphone mute

protocol MicHardware {
    func inputs() -> [String]
    /// nil when the device has no mute switch.
    func isMuted(_ uid: String) -> Bool?
    func setMuted(_ uid: String, _ on: Bool) -> Bool
    func volumes(_ uid: String) -> [UInt32: Float]
    func setVolumes(_ uid: String, _ v: [UInt32: Float]) -> Bool
}

struct SystemMics: MicHardware {
    private func object(_ uid: String) -> AudioObjectID? { AudioSystem.read().first { $0.uid == uid && $0.hasInput }?.object }
    private let mute = HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput)
    private func volume(_ e: UInt32) -> AudioObjectPropertyAddress { HAL.address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput, e) }
    func inputs() -> [String] { AudioSystem.read().filter { $0.hasInput && !$0.isAggregate }.map(\.uid) }
    func isMuted(_ uid: String) -> Bool? {
        guard let o = object(uid), HAL.isSettable(o, mute) else { return nil }
        return HAL.get(o, mute, UInt32(0)).map { $0 != 0 }
    }
    func setMuted(_ uid: String, _ on: Bool) -> Bool { object(uid).map { HAL.set($0, mute, UInt32(on ? 1 : 0)) } ?? false }
    func volumes(_ uid: String) -> [UInt32: Float] {
        guard let o = object(uid) else { return [:] }
        return (UInt32(0)...8).reduce(into: [:]) { d, e in if HAL.isSettable(o, volume(e)), let v = HAL.get(o, volume(e), Float32(0)) { d[e] = v } }
    }
    func setVolumes(_ uid: String, _ v: [UInt32: Float]) -> Bool {
        guard let o = object(uid), !v.isEmpty else { return false }
        return v.allSatisfy { HAL.set(o, volume($0.key), $0.value) }
    }
}

/// Mutes every microphone and remembers what to restore.
struct MicMuter {
    struct Saved: Codable, Equatable { var muted: Bool?; var volumes: [UInt32: Float] = [:] }
    var saved: [String: Saved] = [:]
    /// Also used for devices that connect later. Returns the devices that could not be muted.
    mutating func mute(_ h: MicHardware) -> [String] {
        h.inputs().filter { uid in
            guard saved[uid] == nil else { return false }
            if let was = h.isMuted(uid) { if was || h.setMuted(uid, true) { saved[uid] = Saved(muted: was); return false } }
            let v = h.volumes(uid)
            guard !v.isEmpty, h.setVolumes(uid, v.mapValues { _ in 0 }) else { return true }
            saved[uid] = Saved(volumes: v); return false
        }
    }
    /// Reads every input back. A device whose mute switch does not report muted also gets its volume set to zero.
    /// Returns the devices that still cannot be confirmed silent: no control, mute not on, or a volume above zero.
    mutating func confirm(_ h: MicHardware) -> [String] {
        h.inputs().filter { uid in
            guard var s = saved[uid] else { return true }
            if s.muted != nil, h.isMuted(uid) == true { return false }
            if s.volumes.isEmpty {
                let v = h.volumes(uid)
                guard !v.isEmpty, h.setVolumes(uid, v.mapValues { _ in 0 }) else { return true }
                s.volumes = v; saved[uid] = s
            }
            let now = h.volumes(uid)
            return now.isEmpty || now.values.contains { $0 > 0.001 }
        }
    }
    /// Devices that are away keep their entry, so that they are restored when they return.
    mutating func restore(_ h: MicHardware) {
        let here = Set(h.inputs())
        for (uid, s) in saved where here.contains(uid) {
            if !s.volumes.isEmpty { _ = h.setVolumes(uid, s.volumes) }
            if s.muted == false { _ = h.setMuted(uid, false) }
            saved[uid] = nil
        }
    }
}

final class MicMute: Feature {
    @Setting("mic-mute.saved") private var saved: [String: MicMuter.Saved] = [:]
    @Setting("mic-mute.indicator") var showIndicator = true { didSet { updateIndicator() } }
    @Setting("mic-mute.indicator-spot") var indicatorSpot = ScreenSpot.topRight { didSet { updateIndicator() } }
    @Setting("mic-mute.indicator-size") var indicatorSize = 34.0 { didSet { updateIndicator() } }
    @Setting("mic-mute.indicator-display") var indicatorDisplay = DisplayChoice.primary { didSet { updateIndicator() } }
    @Setting("mic-mute.toast") var toast = true
    @Setting("mic-mute.mute-sound") var muteSound = FeedbackSound.none
    @Setting("mic-mute.unmute-sound") var unmuteSound = FeedbackSound.none
    /// Mutes as soon as the feature starts, for example when the app opens.
    @Setting("mic-mute.mute-on-start") var muteOnStart = false
    @Published private(set) var isMuted = false
    /// Names of inputs whose controls did not confirm silence after muting.
    @Published private(set) var unconfirmed: [String] = []
    private var check: DispatchWorkItem?
    private var bag: AnyCancellable?
    private var panel: FloatingPanel?
    private let observers = Observers()
    var hardware: MicHardware = SystemMics()

    init() {
        super.init(FeatureInfo(id: "mic-mute", title: "Mute Microphone", summary: "One switch that mutes every microphone, with an indicator on screen.",
            icon: "mic.slash", category: .audio, keywords: ["meeting", "call", "zoom", "teams", "silence"],
            limitations: "Apps see a silent microphone; they do not show themselves as muted. Every microphone is read back after muting; one whose controls do not report muted or zero volume is named in a warning. Siri, dictation and some apps that reach the hardware their own way may still hear you."))
    }
    override func start() throws {
        AudioSystem.shared.retain()
        restoreAll() // left over after a crash
        bag = AudioSystem.shared.changed.sink { [weak self] in self?.devicesChanged() }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.updateIndicator() }
        if muteOnStart { DispatchQueue.main.async { [weak self] in if self?.isRunning == true, self?.isMuted == false { self?.toggle() } } }
    }
    override func stop() {
        guard bag != nil else { return }
        bag = nil; observers.removeAll(); check?.cancel(); check = nil
        restoreAll(); isMuted = false; unconfirmed = []; updateIndicator(); AudioSystem.shared.release()
    }
    private func devicesChanged() {
        if isMuted { muteAll(); scheduleCheck() } else if !saved.isEmpty { restoreAll() }
    }
    private func muteAll() {
        var m = MicMuter(saved: saved); _ = m.mute(hardware)
        if m.saved != saved { saved = m.saved }
    }
    /// Some drivers apply a change a moment later, so the read-back waits a little.
    private func scheduleCheck() {
        check?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.verify() } }
        check = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }
    /// Warns once for each input that cannot be confirmed silent.
    func verify() {
        guard isMuted else { return }
        var m = MicMuter(saved: saved); let ids = m.confirm(hardware)
        if m.saved != saved { saved = m.saved }
        let names = ids.map { AudioSystem.shared.device($0)?.name ?? $0 }
        let new = names.filter { !unconfirmed.contains($0) }
        if names != unconfirmed { unconfirmed = names }
        if !new.isEmpty { Toast.show("Could not confirm that \(new.joined(separator: ", ")) \(new.count == 1 ? "is" : "are") muted", icon: "exclamationmark.triangle") }
    }
    private func restoreAll() {
        guard !saved.isEmpty else { return }
        var m = MicMuter(saved: saved); m.restore(hardware); saved = m.saved
    }
    func toggle() {
        guard isRunning else { return }
        check?.cancel(); check = nil; unconfirmed = []
        if isMuted { restoreAll(); isMuted = false; Feedback.toast(toast, "Microphone on", icon: "mic"); Feedback.play(unmuteSound) }
        else {
            isMuted = true; muteAll()
            if saved.isEmpty {
                isMuted = false
                let names = hardware.inputs().map { AudioSystem.shared.device($0)?.name ?? $0 }
                Toast.show(names.isEmpty ? "No microphone is connected" : "\(names.joined(separator: ", ")) cannot be muted", icon: "exclamationmark.triangle")
            } else { Feedback.toast(toast, "Microphone muted", icon: "mic.slash"); Feedback.play(muteSound); scheduleCheck() }
        }
        updateIndicator()
    }
    private func updateIndicator() {
        panel?.orderOut(nil); panel = nil
        guard isMuted, showIndicator, !Settings.isTesting, let s = indicatorDisplay.screen else { return }
        let side = CGFloat(min(max(indicatorSize, 20), 120)), dot = side - 6
        let p = FloatingPanel(size: CGSize(width: side, height: side), level: .statusBar) { MicMutedIndicator(dot: dot) { [weak self] in self?.toggle() } }
        p.setFrameOrigin(indicatorSpot.origin(CGSize(width: side, height: side), in: s.visibleFrame, side: 12, top: 8, bottom: 8)); p.orderFrontRegardless(); panel = p
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "mic-mute.toggle", title: isMuted ? "Unmute Microphone" : "Mute Microphone", icon: isMuted ? "mic" : "mic.slash", keywords: ["mic"]) { [weak self] in self?.toggle() }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "mic-mute.button", title: "Microphone", icon: "mic", size: .small) { [weak self] in if let self { MicTile(f: self) } }]
    }
    /// What each microphone was before muting, restored when it returns or after a crash.
    override var keysKeptOnReset: Set<String> { ["mic-mute.saved"] }
    override var settingsView: AnyView? { AnyView(MicMuteView(f: self)) }
}
/// The red button shown while the microphone is muted: red glass on macOS 26, a red disc before.
struct MicMutedIndicator: View {
    let dot: CGFloat, action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "mic.slash.fill").font(.system(size: 13 * dot / 28, weight: .semibold)).foregroundStyle(.white)
                .frame(width: dot, height: dot).contentShape(.circle)
        }
        .buttonStyle(.pressable).modifier(RedGlass()).hoverLift(1.06)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help("Microphone muted. Click to turn it on.").accessibilityLabel("Turn microphone on")
    }
    /// `glassSurface` tints too lightly for a warning, so the red is stronger here; same fallback switch as QoLCore.
    private struct RedGlass: ViewModifier {
        func body(content: Content) -> some View {
            if #available(macOS 26, *), !GlassStyle.forceFallback { content.glassEffect(.regular.tint(.red).interactive(), in: .circle) }
            else { content.background(Color.red.gradient, in: .circle).overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 0.5)) }
        }
    }
}
private struct MicTile: View {
    @ObservedObject var f: MicMute
    var body: some View {
        Button { f.toggle() } label: {
            VStack(spacing: 6) {
                Image(systemName: f.isMuted ? "mic.slash.fill" : "mic.fill").font(.title2).symbolRenderingMode(.hierarchical)
                    .foregroundStyle(f.isMuted ? .red : .primary).contentTransition(.symbolEffect(.replace))
                    .frame(width: 42, height: 42).glassSurface(Circle(), tint: f.isMuted ? .red : nil, interactive: true)
                Text(f.isMuted ? (f.unconfirmed.isEmpty ? "Muted" : "Not all muted") : "On").font(.callout).contentTransition(.interpolate)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
        }.buttonStyle(.pressable).hoverLift().springAnimation(value: f.isMuted).accessibilityLabel(f.isMuted ? "Unmute microphone" : "Mute microphone")
    }
}
private struct MicMuteView: View {
    @ObservedObject var f: MicMute
    var body: some View {
        SettingsGroup {
            HStack(spacing: 14) {
                Button { f.toggle() } label: {
                    Image(systemName: f.isMuted ? "mic.slash.fill" : "mic.fill").font(.title2).symbolRenderingMode(.hierarchical)
                        .foregroundStyle(f.isMuted ? .red : .primary).contentTransition(.symbolEffect(.replace))
                        .frame(width: 46, height: 46).glassSurface(Circle(), tint: f.isMuted ? .red : nil, interactive: true).contentShape(.circle)
                }
                .buttonStyle(.pressable).hoverLift(1.05).disabled(!f.isRunning)
                .accessibilityLabel(f.isMuted ? "Unmute microphone" : "Mute microphone")
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.isMuted ? "Microphone muted" : "Microphone on").font(.headline).contentTransition(.interpolate)
                    Text(f.isRunning ? "Click to \(f.isMuted ? "unmute" : "mute")." : "Turn the feature on to mute.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if f.isMuted, !f.unconfirmed.isEmpty {
                StatusStrip("Not confirmed muted: \(f.unconfirmed.joined(separator: ", ")). Its controls did not report muted or zero volume, so it may still pick up sound.",
                            symbol: "exclamationmark.triangle.fill", color: .orange)
            }
            ToggleRow(title: "Mute when this starts", detail: "For example, every time the app opens.", isOn: $f.muteOnStart)
        }
        .springAnimation(value: f.isMuted).springAnimation(value: f.unconfirmed)
        SettingsGroup("Indicator", footer: "Click the red button to turn the microphone back on.") {
            ToggleRow(title: "Show a red button while muted", isOn: $f.showIndicator)
            if f.showIndicator {
                Group {
                    SpotRow(title: "Place", spot: $f.indicatorSpot)
                    DisplayRow(title: "Display", display: $f.indicatorDisplay)
                    SliderRow("Size", value: $f.indicatorSize, in: 24...80) { "\(Int($0)) pt" }
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: f.showIndicator)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Show a message when it changes", isOn: $f.toast)
            SoundRow(title: "Sound when muted", sound: $f.muteSound)
            SoundRow(title: "Sound when unmuted", sound: $f.unmuteSound)
        }
    }
}

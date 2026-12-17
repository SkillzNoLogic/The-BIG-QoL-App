import SwiftUI
import Combine
import CoreAudio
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

final class AudioSwitcher: Feature {
    @Setting("audio-switcher.outputs") var outputPriority: [String] = []
    @Setting("audio-switcher.inputs") var inputPriority: [String] = []
    @Setting("audio-switcher.lock-input") var lockedInput: String? = nil { didSet { if isRunning { evaluate() } } }
    @Setting("audio-switcher.names") var names: [String: String] = [:]
    private var bag: AnyCancellable?
    private var known: Set<String> = []
    private var connected: [String: Double] = [:]
    private var limiter = RateLimit()
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init() {
        super.init(FeatureInfo(id: "audio-switcher", title: "Audio Switcher", summary: "Switch speakers and microphones quickly, with favourites that take over when connected.",
            icon: "hifispeaker.2", category: .audio, keywords: ["output", "input", "airpods", "microphone", "lock", "priority"]))
    }
    override func start() throws {
        AudioSystem.shared.retain()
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
        if let u = DevicePolicy.pick(priority: outputPriority, available: Set(sys.outputs.map(\.uid)), recent: recent, current: sys.defaultOutput) { choose(u, false, t) }
        let ins = Set(sys.inputs.map(\.uid))
        if let u = DevicePolicy.lock(lockedInput, available: ins, current: sys.defaultInput) { choose(u, true, t) }
        else if lockedInput.map({ !ins.contains($0) }) ?? true,
                let u = DevicePolicy.pick(priority: inputPriority, available: ins, recent: recent, current: sys.defaultInput) { choose(u, true, t) }
    }
    private func choose(_ uid: String, _ input: Bool, _ t: Double) {
        guard let d = AudioSystem.shared.device(uid), limiter.allow(t) else { return }
        AudioSystem.shared.select(d, input: input)
    }
    func select(_ d: AudioDeviceInfo, input: Bool) {
        if input, lockedInput != nil { lockedInput = d.uid } // choosing another microphone moves the lock
        if AudioSystem.shared.select(d, input: input) { Toast.show(d.name, icon: d.icon) } else { Toast.show("\(d.name) could not be selected", icon: "exclamationmark.triangle") }
    }
    private func cycle(input: Bool) {
        let s = AudioSystem.shared, l = input ? s.inputs : s.outputs
        guard !l.isEmpty else { return }
        let i = l.firstIndex { $0.uid == (input ? s.defaultInput : s.defaultOutput) } ?? -1
        select(l[(i + 1) % l.count], input: input)
    }
    override var commands: [QoLCommand] {
        let s = AudioSystem.shared
        func list(_ l: [AudioDeviceInfo], _ input: Bool) -> [QoLCommand] {
            l.map { d in QoLCommand(id: "audio-switcher.\(input ? "input" : "output").\(d.uid)", title: "\(input ? "Microphone" : "Output"): \(d.name)", icon: d.icon, keywords: ["audio", "sound", "switch"]) { [weak self] in self?.select(d, input: input) } }
        }
        return [QoLCommand(id: "audio-switcher.next-output", title: "Next Audio Output", icon: "hifispeaker") { [weak self] in self?.cycle(input: false) },
                QoLCommand(id: "audio-switcher.next-input", title: "Next Microphone", icon: "mic") { [weak self] in self?.cycle(input: true) }]
            + (isRunning ? list(s.outputs, false) + list(s.inputs, true) : [])
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "audio-switcher.devices", title: "Audio Devices", icon: "hifispeaker.2", size: .medium) { [weak self] in if let self { DeviceTile(f: self, system: .shared) } }]
    }
    override var settingsView: AnyView? { AnyView(AudioSwitcherView(f: self, system: .shared)) }
}

private struct DeviceTile: View {
    @ObservedObject var f: AudioSwitcher
    @ObservedObject var system: AudioSystem
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            column("Output", system.outputs, system.defaultOutput, false)
            column("Microphone", system.inputs, system.defaultInput, true)
        }
    }
    private func column(_ t: String, _ l: [AudioDeviceInfo], _ current: String?, _ input: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(l) { d in
                        Button { f.select(d, input: input) } label: {
                            HStack(spacing: 5) {
                                Image(systemName: d.uid == current ? "checkmark.circle.fill" : d.icon).foregroundStyle(d.uid == current ? Color.accentColor : .secondary).frame(width: 16)
                                Text(d.name).lineLimit(1); Spacer(minLength: 0)
                            }.contentShape(.rect)
                        }.buttonStyle(.plain).font(.callout).accessibilityAddTraits(d.uid == current ? .isSelected : [])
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
        if !f.isRunning { SettingsGroup { Text("Turn this on to see your devices.").foregroundStyle(.secondary) } }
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
        }
    }
    private func section(_ t: String, _ l: [AudioDeviceInfo], _ current: String?, _ input: Bool, _ p: Binding<[String]>) -> some View {
        SettingsGroup(t, footer: "Starred devices take over when they connect. The first one wins.") {
            let starred = p.wrappedValue, rest = l.filter { !starred.contains($0.uid) }
            ForEach(Array(starred.enumerated()), id: \.element) { i, uid in
                HStack {
                    star(true, f.names[uid] ?? uid) { p.wrappedValue.removeAll { $0 == uid } }
                    Text("\(i + 1).").monospacedDigit().foregroundStyle(.secondary)
                    name(system.device(uid), uid, current)
                    Spacer()
                    Button { p.wrappedValue.swapAt(i, i - 1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).disabled(i == 0).accessibilityLabel("Move up")
                    Button { p.wrappedValue.swapAt(i, i + 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).disabled(i == starred.count - 1).accessibilityLabel("Move down")
                    use(system.device(uid), current, input)
                }
            }
            ForEach(rest) { d in
                HStack { star(false, d.name) { p.wrappedValue.append(d.uid) }; name(d, d.uid, current); Spacer(); use(d, current, input) }
            }
            if starred.isEmpty, rest.isEmpty { Text("None connected.").foregroundStyle(.secondary) }
        }
    }
    private func star(_ on: Bool, _ n: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Image(systemName: on ? "star.fill" : "star") }.buttonStyle(.plain).foregroundStyle(on ? .yellow : .secondary).accessibilityLabel(on ? "Remove \(n) from favourites" : "Add \(n) to favourites")
    }
    private func name(_ d: AudioDeviceInfo?, _ uid: String, _ current: String?) -> some View {
        Label(d?.name ?? "\(f.names[uid] ?? uid) (disconnected)", systemImage: d?.icon ?? "bolt.slash").foregroundStyle(d == nil ? .secondary : .primary).lineLimit(1)
    }
    @ViewBuilder private func use(_ d: AudioDeviceInfo?, _ current: String?, _ input: Bool) -> some View {
        if let d { if d.uid == current { Text("In use").foregroundStyle(.secondary) } else { Button("Use") { f.select(d, input: input) } } }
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
    /// Devices that are away keep their entry, so that they are restored when they return.
    mutating func restore(_ h: MicHardware) {
        let here = Set(h.inputs())
        for (uid, s) in saved where here.contains(uid) {
            if let m = s.muted { if !m { _ = h.setMuted(uid, false) } } else { _ = h.setVolumes(uid, s.volumes) }
            saved[uid] = nil
        }
    }
}

final class MicMute: Feature {
    @Setting("mic-mute.saved") private var saved: [String: MicMuter.Saved] = [:]
    @Setting("mic-mute.indicator") var showIndicator = true { didSet { updateIndicator() } }
    @Published private(set) var isMuted = false
    private var bag: AnyCancellable?
    private var panel: FloatingPanel?
    private let observers = Observers()
    var hardware: MicHardware = SystemMics()

    init() {
        super.init(FeatureInfo(id: "mic-mute", title: "Mute Microphone", summary: "One switch that mutes every microphone, with an indicator on screen.",
            icon: "mic.slash", category: .audio, keywords: ["meeting", "call", "zoom", "teams", "silence"],
            limitations: "Apps see a silent microphone; they do not show themselves as muted. A few devices have no mute or volume control and are reported when you mute."))
    }
    override func start() throws {
        AudioSystem.shared.retain()
        restoreAll() // left over after a crash
        bag = AudioSystem.shared.changed.sink { [weak self] in self?.devicesChanged() }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.updateIndicator() }
    }
    override func stop() {
        guard bag != nil else { return }
        bag = nil; observers.removeAll(); restoreAll(); isMuted = false; updateIndicator(); AudioSystem.shared.release()
    }
    private func devicesChanged() {
        if isMuted { muteAll(quiet: true) } else if !saved.isEmpty { restoreAll() }
    }
    private func muteAll(quiet: Bool) {
        var m = MicMuter(saved: saved); let bad = m.mute(hardware)
        if m.saved != saved { saved = m.saved }
        if !bad.isEmpty, !quiet { Toast.show("\(bad.compactMap { AudioSystem.shared.device($0)?.name }.joined(separator: ", ")) cannot be muted", icon: "exclamationmark.triangle") }
    }
    private func restoreAll() {
        guard !saved.isEmpty else { return }
        var m = MicMuter(saved: saved); m.restore(hardware); saved = m.saved
    }
    func toggle() {
        guard isRunning else { return }
        if isMuted { restoreAll(); isMuted = false; Toast.show("Microphone on", icon: "mic") }
        else {
            isMuted = true; muteAll(quiet: false)
            if saved.isEmpty { isMuted = false } else { Toast.show("Microphone muted", icon: "mic.slash") }
        }
        updateIndicator()
    }
    private func updateIndicator() {
        panel?.orderOut(nil); panel = nil
        guard isMuted, showIndicator, !Settings.isTesting, let s = NSScreen.screens.first else { return }
        let p = FloatingPanel(size: CGSize(width: 34, height: 34), level: .statusBar) {
            Button { [weak self] in self?.toggle() } label: {
                Image(systemName: "mic.slash.fill").foregroundStyle(.white).frame(width: 28, height: 28).background(.red, in: .circle)
            }.buttonStyle(.plain).help("Microphone muted. Click to turn it on.").accessibilityLabel("Turn microphone on")
        }
        p.setFrameOrigin(CGPoint(x: s.visibleFrame.maxX - 46, y: s.visibleFrame.maxY - 42)); p.orderFrontRegardless(); panel = p
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "mic-mute.toggle", title: isMuted ? "Unmute Microphone" : "Mute Microphone", icon: isMuted ? "mic" : "mic.slash", keywords: ["mic"]) { [weak self] in self?.toggle() }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "mic-mute.button", title: "Microphone", icon: "mic", size: .small) { [weak self] in if let self { MicTile(f: self) } }]
    }
    override var settingsView: AnyView? { AnyView(MicMuteView(f: self)) }
}
private struct MicTile: View {
    @ObservedObject var f: MicMute
    var body: some View {
        Button { f.toggle() } label: {
            VStack(spacing: 6) {
                Image(systemName: f.isMuted ? "mic.slash.fill" : "mic.fill").font(.title).foregroundStyle(f.isMuted ? .red : .primary)
                Text(f.isMuted ? "Muted" : "On").font(.callout)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
        }.buttonStyle(.plain).accessibilityLabel(f.isMuted ? "Unmute microphone" : "Mute microphone")
    }
}
private struct MicMuteView: View {
    @ObservedObject var f: MicMute
    var body: some View {
        SettingsGroup {
            SettingsRow("Microphone") { Button(f.isMuted ? "Unmute" : "Mute") { f.toggle() }.disabled(!f.isRunning) }
            SettingsRow("Show a red button while muted") { Toggle("Show a red button while muted", isOn: $f.showIndicator).toggleStyle(.switch) }
        }
    }
}

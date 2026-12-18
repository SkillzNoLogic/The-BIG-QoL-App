import AppKit
import SwiftUI
import CoreAudio
import QoLCore

/// What to do around sleep so that video starts with sound. Pure state machine.
struct WakeFlow: Equatable {
    enum Phase: Equatable { case idle, asleep(resume: Bool), waking(since: TimeInterval, nudged: Bool) }
    enum Action: Equatable { case none, pause, nudge, resume }
    static let timeout: TimeInterval = 12
    /// Longest wait for sound before resuming anyway.
    var limit: TimeInterval = WakeFlow.timeout
    private(set) var phase = Phase.idle

    mutating func willSleep(players: [String], ignored: Set<String>) -> Action {
        // Sleeping again before the last wake was dealt with: what we paused then still counts as playing.
        if case .waking = phase { phase = .asleep(resume: true); return .none }
        // Displays slept first, then the Mac (or the other way round): what we paused then still counts as playing.
        if case .asleep(resume: true) = phase { return .none }
        let relevant = players.filter { !$0.isEmpty && !ignored.contains($0) }
        phase = .asleep(resume: !relevant.isEmpty)
        return relevant.isEmpty ? .none : .pause
    }
    mutating func didWake(at t: TimeInterval) -> Bool {
        guard case .asleep(let resume) = phase else { return false }
        phase = resume ? .waking(since: t, nudged: false) : .idle
        return resume
    }
    mutating func poll(deviceReady: Bool, audioFlowing: Bool, at t: TimeInterval) -> Action {
        guard case .waking(let since, let nudged) = phase else { return .none }
        if t - since > limit || audioFlowing { phase = .idle; return .resume }
        if deviceReady, !nudged { phase = .waking(since: since, nudged: true); return .nudge }
        return .none
    }
    mutating func reset() { phase = .idle }
}

@MainActor enum MediaRemote {
    private typealias Send = @convention(c) (UInt32, CFDictionary?) -> Bool
    enum Command: UInt32 { case play = 0, pause = 1 }
    @discardableResult static func send(_ c: Command) -> Bool {
        guard !Settings.isTesting, let f = Private.symbol("MRMediaRemoteSendCommand", as: Send.self) else { return false }
        return f(c.rawValue, nil)
    }
}

/// Plays silence on the output device and counts how often the hardware asked for data. That is the only real proof it is running.
final class OutputProbe: @unchecked Sendable {
    private var proc: AudioDeviceIOProcID?, device = AudioObjectID(0)
    private let lock = NSLock(), queue = DispatchQueue(label: "qol.desk.probe", qos: .userInteractive)
    private var callbacks = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return callbacks }

    static var defaultOutput: AudioObjectID? {
        AudioActivity.get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)).flatMap { $0 == 0 ? nil : $0 }
    }
    static func isReady(_ d: AudioObjectID) -> Bool {
        (AudioActivity.get(d, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) ?? 0) != 0 && (AudioActivity.get(d, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0) > 0
    }
    static func select(_ d: AudioObjectID) {
        guard !Settings.isTesting else { return }
        var a = AudioActivity.address(kAudioHardwarePropertyDefaultOutputDevice), v = d
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &v)
    }
    static func others(than d: AudioObjectID) -> [AudioObjectID] {
        AudioActivity.list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).filter { o in
            var a = AudioActivity.address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), n: UInt32 = 0
            return o != d && AudioObjectGetPropertyDataSize(o, &a, 0, nil, &n) == noErr && n > 0
        }
    }
    func start(_ d: AudioObjectID) {
        stop()
        guard !Settings.isTesting else { return }
        var id: AudioDeviceIOProcID?
        let e = AudioDeviceCreateIOProcIDWithBlock(&id, d, queue) { [weak self] _, _, _, out, _ in
            for b in UnsafeMutableAudioBufferListPointer(out) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
            guard let self else { return }
            lock.lock(); callbacks += 1; lock.unlock()
        }
        guard e == noErr, let id else { return }
        proc = id; device = d
        AudioDeviceStart(d, id)
    }
    func stop() {
        if let proc { AudioDeviceStop(device, proc); AudioDeviceDestroyIOProcID(device, proc) }
        proc = nil
        lock.lock(); callbacks = 0; lock.unlock()
    }
    deinit { stop() }
}

final class VideoWakeFixFeature: Feature {
    static let calls = ["com.hnc.Discord", "us.zoom.xos", "com.apple.FaceTime", "com.microsoft.teams2", "com.tinyspeck.slackmacgap", "com.skype.skype"]
    @Setting("video-wake-fix.resume") var resume = true
    @Setting("video-wake-fix.switchDevice") var switchDevice = false
    @Setting("video-wake-fix.ignored") var ignored: [String] = VideoWakeFixFeature.calls
    @Setting("video-wake-fix.timeout") var timeout = WakeFlow.timeout
    @Setting("video-wake-fix.resumeDelay") var resumeDelay = 0.0
    @Setting("video-wake-fix.minSleep") var minSleepMinutes = 0.0
    @Setting("video-wake-fix.displaySleep") var displaySleep = false
    @Setting("video-wake-fix.toasts") var toasts = false
    private var sleptAt: Date?
    @Published private(set) var lastResult: String?
    private var flow = WakeFlow()
    private var observers = Observers()
    private var timer: Timer?
    private var probe: OutputProbe?
    private let audio = DispatchQueue(label: "qol.desk.wakeaudio", qos: .userInitiated)
    private var away: (from: AudioObjectID, to: AudioObjectID)?

    init() {
        super.init(FeatureInfo(
            id: "video-wake-fix", title: "Video After Wake Fix",
            summary: "Pauses video before sleep and starts it again only once the sound hardware is really running.",
            icon: "play.rectangle", category: .displays, maturity: .experimental, keywords: ["silent", "no sound", "buffering", "youtube", "lid", "wake"],
            limitations: "Why it happens: after waking, the video's clock starts before the sound device does. The player shows pictures without sound, notices the two have drifted apart and buffers again. This cannot fix the player itself; it keeps the video paused until sound flows. Works with players that react to media keys. Only one player can be resumed (the last one used). Uses private API to send play and pause."))
    }
    override func start() throws {
        Private.loadAll() // not at the moment of sleep, when every millisecond counts
        observers.workspace(NSWorkspace.willSleepNotification) { [weak self] _ in self?.willSleep() }
        observers.workspace(NSWorkspace.didWakeNotification) { [weak self] _ in self?.didWake() }
        if displaySleep {
            observers.workspace(NSWorkspace.screensDidSleepNotification) { [weak self] _ in self?.willSleep() }
            observers.workspace(NSWorkspace.screensDidWakeNotification) { [weak self] _ in self?.didWake() }
        }
    }
    /// Short naps (shorter than `minimum` minutes) are left alone: the player is resumed at once instead of waiting for sound.
    nonisolated static func isShortNap(sleptAt: Date?, now: Date, minimum: Double) -> Bool {
        guard minimum > 0, let sleptAt else { return false }
        return now.timeIntervalSince(sleptAt) < minimum * 60
    }
    override func stop() {
        observers.removeAll(); timer?.invalidate(); timer = nil; endProbe(); switchBack(); flow.reset()
    }
    private func willSleep() {
        timer?.invalidate(); timer = nil; endProbe(); switchBack()
        sleptAt = Date(); flow.limit = max(3, timeout)
        if flow.willSleep(players: AudioActivity.players().map(\.bundleID), ignored: Set(ignored)) == .pause { MediaRemote.send(.pause) }
    }
    private func didWake() {
        let t0 = ProcessInfo.processInfo.systemUptime
        guard flow.didWake(at: t0) else { return }
        if Self.isShortNap(sleptAt: sleptAt, now: Date(), minimum: minSleepMinutes) {
            flow.reset(); lastResult = "Short sleep: resumed at once"
            if resume { MediaRemote.send(.play) }
            return
        }
        timer?.invalidate()
        timer = every(0.25) { [weak self] in
            guard let self else { return }
            let d = OutputProbe.defaultOutput, now = ProcessInfo.processInfo.systemUptime
            switch flow.poll(deviceReady: d.map(OutputProbe.isReady) ?? false, audioFlowing: (probe?.count ?? 0) >= 20, at: now) {
            case .none, .pause: break
            case .nudge: if let d { nudge(d) }
            case .resume:
                let flowed = (probe?.count ?? 0) >= 20
                timer?.invalidate(); timer = nil; endProbe(); switchBack()
                lastResult = flowed ? String(format: "Sound was back %.1f s after waking", now - t0) : "Sound device did not answer within \(Int(flow.limit)) s"
                Notify.toast(toasts, lastResult ?? "", icon: flowed ? "speaker.wave.2" : "speaker.slash")
                if resume {
                    if resumeDelay > 0.05 { after(resumeDelay) { MediaRemote.send(.play) } } else { MediaRemote.send(.play) }
                }
            }
        }
    }
    /// Choosing the output again makes audio clients rebuild their stream instead of keeping the stale one.
    private func nudge(_ d: AudioObjectID) {
        let p = OutputProbe()
        probe = p
        if switchDevice, let o = OutputProbe.others(than: d).first {
            away = (d, o); OutputProbe.select(o)
            after(0.3) { [weak self] in
                guard let self else { return }
                switchBack()
                if probe === p { audio.async { p.start(d) } } // not when stopped meanwhile
            }
        } else { audio.async { OutputProbe.select(d); p.start(d) } }
    }
    private func switchBack() { if let a = away { OutputProbe.select(a.from); away = nil } }
    private func endProbe() { if let p = probe { probe = nil; audio.async { p.stop() } } }

    override var settingsView: AnyView? { AnyView(VideoWakeSettings(f: self).deskSettings()) }
}

struct VideoWakeSettings: View {
    @ObservedObject var f: VideoWakeFixFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup {
                SettingsRow("Start playing again after waking", detail: "Only when something was playing before sleep.") { Toggle("Start playing again after waking", isOn: $f.resume).toggleStyle(.switch) }
                SettingsRow("Switch the sound output away and back", detail: "Stronger nudge. Try this if video still starts silent.") { Toggle("Switch the sound output away and back", isOn: $f.switchDevice).toggleStyle(.switch) }
                SettingsRow("Last wake") { Text(f.lastResult ?? "Nothing yet").foregroundStyle(.secondary) }
            }
            SettingsGroup("Timing") {
                DetailSlider("Wait for sound at most", value: $f.timeout, in: 3...30) { "\(Int($0)) s" }
                DetailSlider("Extra pause before playing", value: $f.resumeDelay, in: 0...3) { $0 < 0.05 ? "None" : String(format: "%.1f s", $0) }
                DetailSlider("Skip naps shorter than", value: $f.minSleepMinutes, in: 0...30) { $0 < 0.5 ? "Off" : "\(Int($0)) min" }
            }
            SettingsGroup("Behaviour", footer: "Changes to the display option take effect the next time the feature starts.") {
                ToggleRow("Also when only the displays sleep", detail: "Pause when the displays turn off and wait for sound when they turn on.", isOn: $f.displaySleep)
                ToggleRow("Tell me how long sound took", isOn: $f.toasts)
            }
            AppListEditor("Ignore sound from", apps: $f.ignored, footer: "Calls should not count as a playing video.")
        }
    }
}

// MARK: - Hooks

struct PowerHook: Codable, Equatable, Identifiable {
    enum Event: String, Codable, CaseIterable { case sleep, wake, displaysOff, displaysOn, lidClosed, lidOpened, unplugged, pluggedIn
        var title: String {
            switch self {
            case .sleep: "Before sleep"; case .wake: "After waking"; case .displaysOff: "Displays turn off"; case .displaysOn: "Displays turn on"
            case .lidClosed: "Lid closes"; case .lidOpened: "Lid opens"; case .unplugged: "Power unplugged"; case .pluggedIn: "Power plugged in"
            }
        } }
    enum Power: String, Codable, CaseIterable { case any, battery, adapter
        var title: String { switch self { case .any: "Always"; case .battery: "On battery"; case .adapter: "On the power adapter" } } }
    var id = UUID()
    var event = Event.wake
    var shortcut: String
    /// Optional so that hooks saved before these existed still load.
    var paused: Bool?
    var power: Power?
    func applies(onBattery: Bool) -> Bool {
        guard paused != true else { return false }
        switch power ?? .any { case .any: return true; case .battery: return onBattery; case .adapter: return !onBattery }
    }
}

/// Turns polled states into edges.
struct PowerEdges: Equatable {
    private(set) var lid: Bool?, battery: Bool?
    mutating func update(lidClosed: Bool?, onBattery: Bool) -> [PowerHook.Event] {
        var out: [PowerHook.Event] = []
        if let a = lid, let b = lidClosed, a != b { out.append(b ? .lidClosed : .lidOpened) }
        if let a = battery, a != onBattery { out.append(onBattery ? .unplugged : .pluggedIn) }
        lid = lidClosed; battery = onBattery
        return out
    }
}

final class SleepHooksFeature: Feature {
    @Setting("sleep-hooks.hooks") var hooks: [PowerHook] = []
    @Setting("sleep-hooks.wakeDelay") var wakeDelay = 0.0
    @Setting("sleep-hooks.poll") var pollInterval = 2.0
    @Setting("sleep-hooks.toasts") var toasts = false
    @Setting("sleep-hooks.timeout") var timeout = 120.0
    @Published private(set) var shortcuts: [String] = []
    private var observers = Observers(), timer: Timer?, edges = PowerEdges()

    init() {
        super.init(FeatureInfo(
            id: "sleep-hooks", title: "Run Shortcuts on Sleep and Wake",
            summary: "Runs one of your Shortcuts when the Mac sleeps, wakes, its lid moves or power changes.",
            icon: "bolt.badge.clock", category: .displays, keywords: ["automation", "hook", "trigger", "lid"],
            limitations: "macOS allows only a few seconds before sleep, so keep those shortcuts short."))
    }
    override func start() throws {
        observers.workspace(NSWorkspace.willSleepNotification) { [weak self] _ in self?.fire(.sleep) }
        observers.workspace(NSWorkspace.didWakeNotification) { [weak self] _ in self?.fire(.wake) }
        observers.workspace(NSWorkspace.screensDidSleepNotification) { [weak self] _ in self?.fire(.displaysOff) }
        observers.workspace(NSWorkspace.screensDidWakeNotification) { [weak self] _ in self?.fire(.displaysOn) }
        timer = every(min(max(pollInterval, 1), 30)) { [weak self] in
            guard let self, hooks.contains(where: { [.lidClosed, .lidOpened, .unplugged, .pluggedIn].contains($0.event) }) else { return }
            edges.update(lidClosed: PowerInfo.lidClosed, onBattery: PowerInfo.current().onBattery).forEach(fire)
        }
    }
    override func stop() { observers.removeAll(); timer?.invalidate(); timer = nil; edges = PowerEdges() }
    private func fire(_ e: PowerHook.Event) {
        let onBattery = PowerInfo.current().onBattery
        let due = hooks.filter { $0.event == e && $0.applies(onBattery: onBattery) }
        guard !due.isEmpty, !Settings.isTesting else { return }
        // Waking needs a moment for the network and disks; sleep cannot wait.
        let delay = [.wake, .displaysOn, .lidOpened].contains(e) ? wakeDelay : 0
        let toasts = toasts, limit = max(5, timeout)
        for h in due {
            Task {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                let r = await Shell.run("/usr/bin/shortcuts", ["run", h.shortcut], timeout: limit)
                if !r.ok { Toast.show("Shortcut “\(h.shortcut)” failed", icon: "exclamationmark.triangle") }
                else if toasts { Toast.show("Ran “\(h.shortcut)”", icon: "bolt.badge.clock") }
            }
        }
    }
    func loadShortcuts() {
        guard !Settings.isTesting else { return }
        Task { [weak self] in
            let r = await Shell.run("/usr/bin/shortcuts", ["list"], timeout: 15)
            self?.shortcuts = r.stdout.split(separator: "\n").map(String.init).sorted()
        }
    }
    override var settingsView: AnyView? { AnyView(SleepHooksSettings(f: self).deskSettings()) }
}

struct SleepHooksSettings: View {
    @ObservedObject var f: SleepHooksFeature
    private var addMenu: some View {
        Menu {
            if f.shortcuts.isEmpty { Text("No shortcuts found in the Shortcuts app") }
            ForEach(f.shortcuts, id: \.self) { s in Button(s) { f.hooks.append(PowerHook(shortcut: s)) } }
        } label: { Label("Add Shortcut", systemImage: "plus") }
        .fixedSize()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Shortcuts", footer: "Untick a shortcut to pause it without removing it. The power menu limits it to battery or the adapter.") {
                if f.hooks.isEmpty {
                    VStack(spacing: 10) {
                        EmptyStateView("No shortcuts added", message: "Run a shortcut from the Shortcuts app when the Mac sleeps, wakes or changes power.", symbol: "bolt.badge.clock")
                            .padding(-12)
                        addMenu.glassButtonStyle(prominent: true)
                    }
                    .frame(maxWidth: .infinity).transition(.opacity)
                } else {
                    ForEach($f.hooks) { $h in
                        HStack {
                            Toggle("On", isOn: Binding(get: { h.paused != true }, set: { h.paused = $0 ? nil : true })).toggleStyle(.checkbox).labelsHidden()
                                .accessibilityLabel("Run \(h.shortcut)")
                            Picker("When", selection: $h.event) { ForEach(PowerHook.Event.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
                            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                            Text(h.shortcut).lineLimit(1).foregroundStyle(h.paused == true ? .secondary : .primary); Spacer()
                            Picker("Power", selection: Binding(get: { h.power ?? .any }, set: { h.power = $0 == .any ? nil : $0 })) {
                                ForEach(PowerHook.Power.allCases, id: \.self) { Text($0.title).tag($0) }
                            }.labelsHidden().fixedSize()
                            RemoveButton("Remove \(h.shortcut)") { f.hooks.removeAll { $0.id == h.id } }
                        }
                        .rowTransition()
                    }
                    addMenu
                }
            }
            .springAnimation(value: f.hooks.map(\.id))
            SettingsGroup("Timing", footer: "Lid and power changes are checked this often. Before sleep there is never a delay.") {
                DetailSlider("Wait after waking", value: $f.wakeDelay, in: 0...30) { $0 < 0.5 ? "None" : "\(Int($0)) s" }
                DetailSlider("Check lid and power every", value: $f.pollInterval, in: 1...30) { "\(Int($0)) s" }
                DetailSlider("Give up after", value: $f.timeout, in: 10...600) { "\(Int($0)) s" }
            }
            SettingsGroup("Feedback") {
                ToggleRow("Tell me when a shortcut ran", detail: "Failures are always shown.", isOn: $f.toasts)
            }
        }.onAppear { f.loadShortcuts() }
    }
}

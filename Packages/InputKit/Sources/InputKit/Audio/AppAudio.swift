import AppKit
import Combine
import CoreAudio
import QoLCore

struct AudioApp: Identifiable, Hashable { var id: String; var name: String; var processes: [AudioObjectID]; var isPlaying: Bool }

struct AppLevel: Codable, Equatable {
    var volume = 1.0, muted = false
    var outputUID: String?
    var isDefault: Bool { volume == 1 && !muted && outputUID == nil }
    var gain: Float { muted ? 0 : DSPChain.gain(level: volume) }
}

/// Decides which apps need an engine. Pure.
enum AudioPlan {
    struct Input {
        var apps: [AudioApp] = []
        var levels: [String: AppLevel] = [:]
        var dynamic: AudioParams?
        /// Apps Dynamic Sound applies to.
        var dynamicApps = AppFilter()
        var defaultOutput: String?
        /// Sample rate by device UID; devices missing here are disconnected.
        var rates: [String: Double] = [:]
        /// Apps that played recently: their engine stays a little, so a short pause does not cause a jump in volume.
        var lingering: Set<String> = []
        var allowed = true
    }
    static func engines(_ i: Input) -> [EngineSpec] {
        guard i.allowed else { return [] } // without consent the tap delivers silence, which would mute every app
        return i.apps.compactMap { a in
            let l = i.levels[a.id] ?? AppLevel(), dynamic = i.dynamicApps.allows(a.id) ? i.dynamic : nil
            guard !a.processes.isEmpty, a.isPlaying || i.lingering.contains(a.id), !l.isDefault || dynamic.map({ !$0.isNeutral }) == true else { return nil }
            guard let uid = [l.outputUID, i.defaultOutput].compactMap({ $0 }).first(where: { i.rates[$0] != nil }), let r = i.rates[uid] else { return nil }
            // Only a disconnected custom device is different from normal: nothing to do.
            if l.volume == 1, !l.muted, dynamic?.isNeutral ?? true, uid == i.defaultOutput { return nil }
            return EngineSpec(app: a.id, processes: a.processes.sorted(), outputUID: uid, sampleRate: r)
        }
    }
    /// The dynamic chain's own gain (its preamp) multiplies the app's level.
    static func params(_ app: String, _ levels: [String: AppLevel], _ dynamic: AudioParams?, apps: AppFilter = AppFilter()) -> AudioParams {
        var p = (apps.allows(app) ? dynamic : nil) ?? AudioParams(); p.gain *= (levels[app] ?? AppLevel()).gain; return p
    }
}

/// Finds the app a process belongs to: helpers (browser tabs, WebKit) count as their parent app.
@MainActor final class ProcessNames {
    private var cache: [pid_t: (id: String, name: String)?] = [:]
    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    private static let responsible = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: Responsible.self) }

    static func outermostApp(_ path: String) -> String? {
        var out = ""
        for c in path.split(separator: "/") { out += "/" + c; if c.hasSuffix(".app") { return out } }
        return nil
    }
    func app(_ pid: pid_t) -> (id: String, name: String)? {
        if let c = cache[pid] { return c }
        let r = find(pid); cache[pid] = .some(r); return r
    }
    func prune(_ live: Set<pid_t>) { cache = cache.filter { live.contains($0.key) } }
    private func find(_ pid: pid_t) -> (id: String, name: String)? {
        let owner = Self.responsible?(pid) ?? pid
        for p in owner > 0 && owner != pid ? [owner, pid] : [pid] {
            var buf = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(p, &buf, UInt32(buf.count)) > 0, let path = Self.outermostApp(String(cString: buf)),
                  let id = Bundle(path: path)?.bundleIdentifier else { continue }
            return (id, UserAction.name(path))
        }
        return nil
    }
}

/// Shared by App Volume and Dynamic Sound. Runs only while one of them is on.
@MainActor final class AppAudio: ObservableObject {
    static let shared = AppAudio()
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var allowed = false
    /// nil while App Volume / Dynamic Sound is off.
    var levels: [String: AppLevel]? { didSet { if oldValue != levels { sync() } } }
    var dynamic: AudioParams? { didSet { if oldValue != dynamic { sync() } } }
    var dynamicApps = AppFilter() { didSet { if oldValue != dynamicApps { sync() } } }

    private let queue = DispatchQueue(label: "qol.audio.engines", qos: .userInitiated)
    private final class Engines: @unchecked Sendable { var live: [String: TapEngine] = [:] } // only touched on `queue`
    private let engines = Engines()
    private var specs: [String: EngineSpec] = [:]
    private var failed: Set<EngineSpec> = []
    private var lastPlayed: [String: Date] = [:]
    private static let linger: TimeInterval = 15
    private let system = HALListeners(), perProcess = HALListeners(), perDevice = HALListeners()
    private var watched: Set<AudioObjectID> = [], watchedDevices: Set<AudioObjectID> = []
    private var lingerWork: DispatchWorkItem?
    private let names = ProcessNames()
    private let observers = Observers()
    private var bag: AnyCancellable?
    private var active = false
    private var justGranted = false

    private func sync() {
        let want = levels != nil || dynamic != nil
        if want != active { active = want; want ? begin() : end() } else if active { update() }
    }
    private func begin() {
        AudioSystem.shared.retain()
        bag = AudioSystem.shared.changed.sink { [weak self] in self?.failed = []; self?.update() }
        system.add(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList)) { [weak self] in self?.reload() }
        observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.apply([]) }
        observers.on(NSWorkspace.didWakeNotification, workspace: true) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.failed = []; self?.reload() }
        }
        observers.on(NSApplication.didBecomeActiveNotification) { [weak self] in self?.update() } // consent may have changed in System Settings
        reload()
    }
    private func end() {
        bag = nil; system.removeAll(); perProcess.removeAll(); perDevice.removeAll(); watched = []; watchedDevices = []
        observers.removeAll(); lingerWork?.cancel(); lingerWork = nil
        apply([]); AudioSystem.shared.release()
        apps = []; errors = [:]; failed = []; lastPlayed = [:]
    }
    func reload() {
        guard active else { return }
        let (list, pids) = Self.read(names)
        names.prune(pids)
        let objects = Set(list.flatMap(\.processes))
        if objects != watched {
            perProcess.removeAll(); watched = objects
            for o in objects { perProcess.add(o, HAL.address(kAudioProcessPropertyIsRunningOutput)) { [weak self] in self?.reload() } }
        }
        let now = Date()
        for a in apps where a.isPlaying { lastPlayed[a.id] = now }
        for a in list where a.isPlaying { lastPlayed[a.id] = now }
        if list != apps { apps = list }
        update()
    }
    static func read(_ names: ProcessNames) -> ([AudioApp], Set<pid_t>) {
        var out: [String: AudioApp] = [:], pids = Set<pid_t>()
        for o in HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), AudioObjectID(0)) {
            guard let pid = HAL.get(o, HAL.address(kAudioProcessPropertyPID), pid_t(0)), pid != getpid() else { continue }
            pids.insert(pid)
            guard let n = names.app(pid) else { continue }
            let on = (HAL.get(o, HAL.address(kAudioProcessPropertyIsRunningOutput), UInt32(0)) ?? 0) != 0
            var a = out[n.id] ?? AudioApp(id: n.id, name: n.name, processes: [], isPlaying: false)
            a.processes.append(o); a.isPlaying = a.isPlaying || on
            out[n.id] = a
        }
        return (out.values.map { var a = $0; a.processes.sort(); return a }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }, pids)
    }
    private func update() {
        guard active else { return }
        // When the state cannot be read, do nothing: a tap without consent would turn the app silent.
        let allow = justGranted || AudioCapturePermission.status == .granted
        if allow != allowed { allowed = allow }
        let sys = AudioSystem.shared
        var i = AudioPlan.Input()
        i.apps = apps; i.levels = levels ?? [:]; i.dynamic = dynamic; i.dynamicApps = dynamicApps; i.defaultOutput = sys.defaultOutput; i.allowed = allow
        for d in sys.outputs { i.rates[d.uid] = HAL.get(d.object, HAL.address(kAudioDevicePropertyNominalSampleRate), Float64(0)) ?? 48_000 }
        let recent = lastPlayed.filter { Date().timeIntervalSince($0.value) < Self.linger }
        i.lingering = Set(recent.keys)
        lingerWork?.cancel(); lingerWork = nil
        if apps.contains(where: { !$0.isPlaying && recent[$0.id] != nil }) {
            let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.update() } }
            lingerWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + Self.linger + 0.5, execute: w)
        }
        let outs = Set(sys.outputs.map(\.object))
        if outs != watchedDevices {
            perDevice.removeAll(); watchedDevices = outs
            for o in outs { perDevice.add(o, HAL.address(kAudioDevicePropertyNominalSampleRate)) { [weak self] in self?.update() } }
        }
        apply(AudioPlan.engines(i))
    }
    private func apply(_ wanted: [EngineSpec]) {
        let want = Dictionary(wanted.filter { !failed.contains($0) }.map { ($0.app, $0) }, uniquingKeysWith: { a, _ in a })
        let drop = specs.filter { want[$0.key] != $0.value }.map(\.key), make = want.values.filter { specs[$0.app] != $0 }
        specs = want
        let params = want.keys.reduce(into: [String: AudioParams]()) { $0[$1] = AudioPlan.params($1, levels ?? [:], dynamic, apps: dynamicApps) }
        let devices = AudioSystem.shared.devices.reduce(into: [String: AudioDeviceInfo]()) { $0[$1.uid] = $1 }
        for k in Array(errors.keys) where want[k] == nil && !failed.contains(where: { $0.app == k }) { errors[k] = nil }
        let box = engines
        // Creating Core Audio objects can take hundreds of milliseconds: never on the main thread.
        queue.async {
            for k in drop { box.live.removeValue(forKey: k)?.stop() }
            for (k, p) in params { box.live[k]?.update(p) }
            for s in make {
                do {
                    guard let d = devices[s.outputUID] else { throw FeatureError("The output device is gone.") }
                    guard !d.isAggregate else { throw FeatureError("“\(d.name)” combines several devices. App volume does not work with it.") }
                    box.live[s.app] = try TapEngine(s, outputDevice: d.object, params: params[s.app] ?? AudioParams())
                } catch {
                    DispatchQueue.main.async { MainActor.assumeIsolated {
                        let a = AppAudio.shared
                        guard a.specs[s.app] == s else { return }
                        a.specs[s.app] = nil; a.failed.insert(s); a.errors[s.app] = error.localizedDescription
                        Log.error("audio tap \(s.app): \(error.localizedDescription)")
                    } }
                }
            }
        }
    }
    /// Only from a click.
    func requestAccess() {
        if AudioCapturePermission.status == .denied {
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") { NSWorkspace.shared.open(u) }
            return
        }
        guard AudioCapturePermission.status != .unknown else { Toast.show("This version of macOS does not let the app ask for audio access", icon: "exclamationmark.triangle"); return }
        AudioCapturePermission.request { ok in DispatchQueue.main.async { MainActor.assumeIsolated {
            AppAudio.shared.justGranted = ok; AppAudio.shared.failed = []; AppAudio.shared.update()
        } } }
    }
}

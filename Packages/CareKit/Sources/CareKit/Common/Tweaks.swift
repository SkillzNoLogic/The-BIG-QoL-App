import SwiftUI
import QoLCore

/// A value from a preferences file that we know how to put back.
enum PrefValue: Codable, Equatable, Sendable {
    case bool(Bool), int(Int), double(Double), string(String)
    /// Keeps the exact property list type, so that restoring does not turn `1` into `true`. nil: a type we cannot restore.
    init?(plist: Any) {
        if let s = plist as? String { self = .string(s); return }
        guard let n = plist as? NSNumber else { return nil }
        if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) }
        else if CFNumberIsFloatType(n) { self = .double(n.doubleValue) } else { self = .int(n.intValue) }
    }
    var plist: CFPropertyList {
        switch self {
        case .bool(let b): (b ? kCFBooleanTrue : kCFBooleanFalse)!
        case .int(let i): i as CFNumber
        case .double(let d): d as CFNumber
        case .string(let s): s as CFString
        }
    }
    var number: Double? { switch self { case .bool(let b): b ? 1 : 0; case .int(let i): Double(i); case .double(let d): d; case .string(let s): Double(s) } }
    /// `1`, `1.0` and `true` mean the same to the apps reading them.
    func matches(_ o: PrefValue?) -> Bool {
        guard let o else { return false }
        if self == o { return true }
        if let a = number, let b = o.number { return abs(a - b) < 0.0001 }
        return false
    }
}

protocol PrefStore { func read(_ domain: String, _ key: String) -> Any?; func write(_ domain: String, _ key: String, _ v: PrefValue?) -> Bool }
/// The user's own preferences through CFPreferences, the same route as `defaults`.
struct SystemPrefs: PrefStore {
    private func app(_ d: String) -> CFString { d == "-g" ? kCFPreferencesAnyApplication : d as CFString }
    func read(_ domain: String, _ key: String) -> Any? {
        CFPreferencesSynchronize(app(domain), kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(key as CFString, app(domain), kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    func write(_ domain: String, _ key: String, _ v: PrefValue?) -> Bool {
        guard !Settings.isTesting else { return false }
        CFPreferencesSetValue(key as CFString, v?.plist, app(domain), kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(app(domain), kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}

struct Tweak: Identifiable {
    enum Effect: String { case immediate = "in newly opened apps", dock = "after restarting the Dock", finder = "after restarting Finder", login = "after logging out and in" }
    let id: String, title: String, detail: String, domain: String, key: String
    let on: PrefValue
    var effect: Effect = .immediate
    var group = "General"
    /// Shown when macOS refuses the write.
    var settingsURL: String?
}

/// Applies tweaks, remembering what was there before the first change, so that Restore is exact.
@MainActor final class TweakEngine: ObservableObject {
    struct Original: Codable, Equatable { var value: PrefValue? }
    let tweaks: [Tweak]
    private let store: PrefStore, key: String
    @Published private(set) var originals: [String: Original]
    @Published private(set) var pending: Set<String> = []
    @Published var error: String?
    init(_ tweaks: [Tweak], key: String, store: PrefStore = SystemPrefs()) {
        self.tweaks = tweaks; self.key = key; self.store = store
        originals = Settings.load(key) ?? [:]
    }
    func isOn(_ t: Tweak) -> Bool { t.on.matches(store.read(t.domain, t.key).flatMap(PrefValue.init(plist:))) }

    @discardableResult func set(_ t: Tweak, _ on: Bool) -> Bool {
        error = nil
        guard isOn(t) != on else { return true }
        let raw = store.read(t.domain, t.key), old = raw.flatMap(PrefValue.init(plist:))
        if raw != nil, old == nil { error = "“\(t.title)” holds a value this app could not restore, so it was left alone."; return false }
        let target: PrefValue?
        if on {
            if originals[t.id] == nil { originals[t.id] = Original(value: old); save() } // saved before the write: a crash cannot lose it
            target = t.on
        } else {
            // Turning off returns to the recorded value; if the tweak was already on before us, to the macOS default.
            let o = originals[t.id]?.value
            target = t.on.matches(o) ? nil : o
        }
        _ = store.write(t.domain, t.key, target)
        guard isOn(t) == on else {
            if on { originals[t.id] = nil; save() }
            error = "macOS did not accept the change to “\(t.title)”." + (t.settingsURL == nil ? "" : " Change it in System Settings instead.")
            return false
        }
        if !on { originals[t.id] = nil; save() }
        if t.effect == .dock { pending.insert("Dock") }; if t.effect == .finder { pending.insert("Finder") }
        objectWillChange.send()
        return true
    }
    func restoreAll() {
        var failed: [String] = []
        for t in tweaks {
            guard let o = originals[t.id] else { continue }
            _ = store.write(t.domain, t.key, o.value)
            let now = store.read(t.domain, t.key).flatMap(PrefValue.init(plist:))
            guard now == o.value || (o.value?.matches(now) ?? false) else { failed.append(t.title); continue }
            originals[t.id] = nil
            if t.effect == .dock { pending.insert("Dock") }; if t.effect == .finder { pending.insert("Finder") }
        }
        save()
        error = failed.isEmpty ? nil : "Could not restore: \(failed.joined(separator: ", "))."
        objectWillChange.send()
    }
    private func save() { Settings.save(originals, key) }

    func restartPending() {
        let names = pending.sorted()
        guard !names.isEmpty, confirm("Restart \(names.joined(separator: " and "))?", "Open Finder windows close and reopen; minimised windows and the Dock flicker for a moment. Do not do this while Finder is copying files.", button: "Restart", destructive: false) else { return }
        pending = []
        Task { for n in names { _ = await Shell.run("/usr/bin/killall", [n]) } }
    }
}

/// Which tweaks a list shows.
enum TweakFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case all = "All", changed = "Changed by me"
    var id: String { rawValue }
    func shows(_ t: Tweak, originals: [String: TweakEngine.Original]) -> Bool { self == .all || originals[t.id] != nil }
}

/// A feature page that is only tweaks. Observes the feature so that its switches follow the on/off state.
struct TweakPage: View {
    @ObservedObject var feature: Feature; let engine: TweakEngine
    var compact = false
    var filter = TweakFilter.all
    var onChange: ((Tweak) -> Void)? = nil
    var body: some View { TweakList(engine: engine, compact: compact, filter: filter, onChange: onChange).disabled(!feature.isRunning) }
}
struct TweakList: View {
    @ObservedObject var engine: TweakEngine
    /// Hides each tweak's description.
    var compact = false
    var filter = TweakFilter.all
    /// Called after a switch was changed successfully.
    var onChange: ((Tweak) -> Void)? = nil
    var body: some View {
        let shown = engine.tweaks.filter { filter.shows($0, originals: engine.originals) }
        let groups = shown.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } }
        if shown.isEmpty {
            EmptyStateView(filter == .changed ? "Nothing changed yet" : "Nothing to show", message: filter == .changed ? "No switch has been changed by this app." : nil,
                           symbol: filter == .changed ? "checkmark.seal" : "switch.2").glassCard().streamIn()
        }
        ForEach(groups, id: \.self) { g in
            SettingsGroup(g) {
                ForEach(shown.filter { $0.group == g }) { t in
                    SettingsRow(t.title, detail: compact ? nil : "\(t.detail) Takes effect \(t.effect.rawValue).") {
                        Toggle(t.title, isOn: Binding(get: { engine.isOn(t) }, set: { if engine.set(t, $0) { onChange?(t) } })).toggleStyle(.switch)
                    }.help(compact ? "\(t.detail) Takes effect \(t.effect.rawValue)." : "").streamIn()
                }
            }
        }
        if let e = engine.error { StatusStrip(e, symbol: "exclamationmark.triangle.fill", color: .orange) }
        HStack {
            if !engine.pending.isEmpty { Button("Restart \(engine.pending.sorted().joined(separator: " and ")) to apply…", systemImage: "arrow.clockwise") { engine.restartPending() }.primaryAction().streamIn() }
            Spacer()
            Button("Restore my old values", systemImage: "arrow.uturn.backward") { engine.restoreAll() }.disabled(engine.originals.isEmpty)
        }.springAnimation(value: engine.pending)
    }
}

@MainActor func openSettings(_ url: String) { if let u = URL(string: url) { NSWorkspace.shared.open(u) } }
enum Pane {
    static let loginItems = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    static let siri = "x-apple.systempreferences:com.apple.Siri-Settings.extension"
    static let privacy = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
    static let storage = "x-apple.systempreferences:com.apple.settings.Storage"
    static let motion = "x-apple.systempreferences:com.apple.preference.universalaccess?Seeing_Display"
    static let battery = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
    static let profiles = "x-apple.systempreferences:com.apple.Profiles-Settings.extension"
    static let spotlight = "x-apple.systempreferences:com.apple.Spotlight-Settings.extension"
}

/// Repeating main-thread timer that dies with its owner.
@MainActor final class Ticker {
    private var timer: Timer?
    func start(every s: TimeInterval, tolerance: TimeInterval? = nil, _ f: @escaping @MainActor () -> Void) {
        stop()
        let t = Timer(timeInterval: s, repeats: true) { _ in MainActor.assumeIsolated { f() } }
        t.tolerance = tolerance ?? s * 0.2
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    func stop() { timer?.invalidate(); timer = nil }
    deinit { timer?.invalidate() }
}

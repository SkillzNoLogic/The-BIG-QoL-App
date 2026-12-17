import SwiftUI
import Combine
import Carbon.HIToolbox
import IOKit.hidsystem
import QoLCore

final class AppHotkeys: Feature {
    struct Item: Codable, Identifiable, Equatable { var id = UUID(); var hotkey: Hotkey?; var action: UserAction; var toggles = true }
    @Setting("app-hotkeys.items") var items: [Item] = [] { didSet { if isRunning { register() } } }
    @Published private(set) var taken: Set<UUID> = []
    private var tokens: [UInt32] = []
    private var bag: AnyCancellable?

    init() {
        super.init(FeatureInfo(id: "app-hotkeys", title: "App Hotkeys", summary: "Open apps, files and links with your own shortcuts.",
            icon: "keyboard", category: .input, keywords: ["shortcut", "launch", "toggle", "open"]))
    }
    override var requiredPermissions: [Permission] { items.contains { $0.action.needsAccessibility } ? [.accessibility] : [] }
    override func start() throws {
        register()
        // Let go of the keys while any shortcut is being recorded, otherwise they could not be typed.
        bag = HotkeyCenter.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.recordingChanged() }
        }
    }
    override func stop() { bag = nil; release(); taken = [] }
    private func recordingChanged() {
        if HotkeyCenter.shared.isRecording { release() } else if tokens.isEmpty, !items.isEmpty { register() }
    }
    private func release() { tokens.forEach { HotkeyCenter.shared.unregister($0) }; tokens = [] }
    private func register() {
        release(); var bad = Set<UUID>()
        for i in items {
            guard let k = i.hotkey, i.action != .none else { continue }
            if let t = HotkeyCenter.shared.register(k, { if !HotkeyCenter.shared.isRecording { i.run() } }) { tokens.append(t) } else { bad.insert(i.id) }
        }
        if bad != taken { taken = bad }
    }
    override var settingsView: AnyView? { AnyView(AppHotkeysView(f: self)) }
}
extension AppHotkeys.Item {
    @MainActor func run() { if case .app(let p) = action, toggles { Opener.toggleApp(p) } else { action.perform() } }
    var isApp: Bool { if case .app = action { true } else { false } }
}

private struct AppHotkeysView: View {
    @ObservedObject var f: AppHotkeys
    var body: some View {
        SettingsGroup("Shortcuts") {
            if f.items.isEmpty { Text("No shortcuts yet.").foregroundStyle(.secondary) }
            ForEach($f.items) { $i in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        HotkeyRecorder($i.hotkey); Spacer(minLength: 4)
                        if i.isApp { Toggle("Hide if active", isOn: $i.toggles).toggleStyle(.checkbox) }
                        ActionPicker(action: $i.action)
                        RemoveButton("Remove shortcut") { f.items.removeAll { $0.id == i.id } }
                    }
                    if f.taken.contains(i.id) { Label("Another app or shortcut uses this combination.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                }
            }
            HStack {
                Button("Add App…") { if let u = pickApplication() { f.items.append(.init(hotkey: nil, action: .app(u.path))) } }
                Button("Add Other") { f.items.append(.init(hotkey: nil, action: .none)) }
            }
        }
    }
}

// MARK: Hyper key

/// Decides what each key event means while Caps Lock (remapped to F18) acts as a modifier.
struct HyperState {
    enum Output: Equatable { case pass, swallow, tap, addFlags }
    static let f18: Int64 = Int64(kVK_F18)
    var tapTime = 0.35
    private(set) var isHeld = false
    private var used = false, since = 0.0
    init(tapTime: Double = 0.35) { self.tapTime = tapTime }

    mutating func handle(_ type: CGEventType, key: Int64, at t: Double, physicallyDown: @autoclosure () -> Bool) -> Output {
        if key == Self.f18, type == .keyDown || type == .keyUp {
            if type == .keyDown {
                if !isHeld { isHeld = true; used = false; since = t } // later downs are autorepeat
                return .swallow
            }
            defer { isHeld = false }
            return isHeld && !used && t - since <= tapTime ? .tap : .swallow
        }
        guard isHeld else { return .pass }
        // Key-up can be lost (password fields hide keys from us). Never leave the modifier stuck.
        guard physicallyDown() else { isHeld = false; return .pass }
        if type == .keyDown || type == .leftMouseDown { used = true }
        return .addFlags
    }
    mutating func release() { isHeld = false }
}

/// The `UserKeyMapping` list that `hidutil` edits.
enum KeyMapping {
    static let srcKey = "HIDKeyboardModifierMappingSrc", dstKey = "HIDKeyboardModifierMappingDst"
    static let capsLock: Int64 = 0x700000039, f18: Int64 = 0x70000006D
    typealias Entry = [String: Int64]
    /// Other remappings the user has are kept; one for Caps Lock itself is replaced.
    static func adding(to m: [Entry]) -> [Entry] { m.filter { $0[srcKey] != capsLock } + [[srcKey: capsLock, dstKey: f18]] }
    /// Takes out ours and puts back what Caps Lock was mapped to before.
    static func removing(from m: [Entry], original: [Entry]) -> [Entry] {
        m.filter { !($0[srcKey] == capsLock && $0[dstKey] == f18) } + original.filter { $0[srcKey] == capsLock && $0[dstKey] != f18 }
    }
    static func json(_ m: [Entry]) -> String {
        let list = m.map { e in "{" + e.sorted { $0.key > $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}" }
        return "{\"UserKeyMapping\":[\(list.joined(separator: ","))]}"
    }
    static func parse(_ any: Any?) -> [Entry] {
        (any as? [[String: Any]] ?? []).compactMap { d in
            guard let s = (d[srcKey] as? NSNumber)?.int64Value, let t = (d[dstKey] as? NSNumber)?.int64Value else { return nil }
            return [srcKey: s, dstKey: t]
        }
    }
}

final class HyperKey: Feature {
    @Setting("hyper-key.escape") var escapeOnTap = true
    @Setting("hyper-key.shift") var includeShift = true
    private var machine = HyperState()
    private var token: UUID?
    private var original: [KeyMapping.Entry] = []
    private var applied = false
    private var watcher: PlugWatcher?
    private let observers = Observers()

    init() {
        super.init(FeatureInfo(id: "hyper-key", title: "Hyper Key", summary: "Caps Lock becomes ⌃⌥⇧⌘ when held and Escape when tapped.",
            icon: "capslock", category: .input, maturity: .beta, permissions: [.accessibility], keywords: ["caps lock", "escape", "modifier", "karabiner"],
            limitations: "Caps Lock stops locking capitals while this is on. If the app is force-quit, Caps Lock stays remapped until you open the app again or restart the Mac. Karabiner-Elements rules for Caps Lock take precedence, and hidutil mappings made for a single keyboard are applied to all keyboards."))
    }
    override func start() throws {
        machine = HyperState()
        token = try EventHub.shared.add([.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .scrollWheel], priority: 500) {
            [weak self] t, e in self?.handle(t, e) ?? .pass
        }
        guard !Settings.isTesting else { return }
        original = current(); applied = true
        try apply()
        watcher = PlugWatcher("IOHIDInterface", delay: 1.5) { [weak self] in self?.reapply() }
        observers.on(NSWorkspace.didWakeNotification, workspace: true) { [weak self] in
            self?.machine.release()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.reapply() }
        }
    }
    private func reapply() { if applied { try? apply() } }

    private func current() -> [KeyMapping.Entry] {
        let c = HIDProperties.client()
        let all = [KeyMapping.parse(IOHIDEventSystemClientCopyProperty(c, "UserKeyMapping" as CFString))]
            + HIDProperties.services(c).map { KeyMapping.parse(HIDProperties.get($0, "UserKeyMapping")) }
        return all.first { !$0.isEmpty } ?? []
    }
    /// Same property and same call as `hidutil property --set`, without a subprocess, so that stop() is immediate.
    private func set(_ m: [KeyMapping.Entry]) -> Bool {
        IOHIDEventSystemClientSetProperty(HIDProperties.client(), "UserKeyMapping" as CFString, m as CFArray)
    }
    private func apply() throws {
        let want = KeyMapping.adding(to: current())
        if set(want) { return }
        Task {
            let r = await Shell.run("/usr/bin/hidutil", ["property", "--set", KeyMapping.json(want)], timeout: 10)
            if !r.ok, self.isRunning { self.fail("macOS refused to remap Caps Lock. \(r.stderr)") }
        }
    }
    override func stop() {
        watcher?.stop(); watcher = nil; observers.removeAll()
        EventHub.shared.remove(token); token = nil; machine.release()
        guard applied else { return }
        applied = false
        let back = KeyMapping.removing(from: current(), original: original)
        if !set(back) { Task.detached { _ = await Shell.run("/usr/bin/hidutil", ["property", "--set", KeyMapping.json(back)], timeout: 10) } }
    }
    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let isKey = t == .keyDown || t == .keyUp
        let o = machine.handle(t, key: isKey ? e.getIntegerValueField(.keyboardEventKeycode) : -1, at: ProcessInfo.processInfo.systemUptime,
                               physicallyDown: Settings.isTesting || CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_F18)))
        switch o {
        case .pass: return .pass
        case .swallow: return .consume
        case .tap: if escapeOnTap { Synth.key(CGKeyCode(kVK_Escape)) }; return .consume
        case .addFlags:
            e.flags.formUnion(includeShift ? [.maskControl, .maskAlternate, .maskCommand, .maskShift] : [.maskControl, .maskAlternate, .maskCommand])
            return .pass
        }
    }
    override var settingsView: AnyView? { AnyView(HyperKeyView(f: self)) }
}
private struct HyperKeyView: View {
    @ObservedObject var f: HyperKey
    var body: some View {
        SettingsGroup {
            SettingsRow("Tap for Escape") { Toggle("Tap for Escape", isOn: $f.escapeOnTap).toggleStyle(.switch) }
            SettingsRow("Include Shift", detail: "Off gives ⌃⌥⌘.") { Toggle("Include Shift", isOn: $f.includeShift).toggleStyle(.switch) }
        }
    }
}

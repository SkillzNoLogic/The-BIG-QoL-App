import SwiftUI
import Combine
import Carbon.HIToolbox
import IOKit.hidsystem
import QoLCore

final class AppHotkeys: Feature {
    struct Item: Codable, Identifiable, Equatable { var id = UUID(); var hotkey: Hotkey?; var action: UserAction; var toggles = true }
    /// Re-registered only while not suspended: an edit made while recording or in an excluded app must not grab the keys.
    @Setting("app-hotkeys.items") var items: [Item] = [] { didSet { if isRunning { release(); recordingChanged() } } }
    /// Outside the allowed apps the shortcuts are let go, so the keys reach the app.
    @Setting("app-hotkeys.apps") var apps = AppFilter() { didSet { if isRunning { recordingChanged() } } }
    @Setting("app-hotkeys.toast") var toast = false
    @Setting("app-hotkeys.sound") var sound = FeedbackSound.none
    @Published private(set) var taken: Set<UUID> = []
    private var tokens: [UInt32] = []
    private var bag: AnyCancellable?
    private let observers = Observers()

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
        observers.on(NSWorkspace.didActivateApplicationNotification, workspace: true) { [weak self] in if self?.apps.isActive == true { self?.recordingChanged() } }
        recordingChanged()
    }
    override func stop() { bag = nil; observers.removeAll(); release(); taken = [] }
    /// Pure: whether the shortcuts are let go right now.
    static func suspended(recording: Bool, filter: AppFilter, frontmost: @autoclosure () -> String?) -> Bool {
        recording || (filter.isActive && !filter.allows(frontmost()))
    }
    private func recordingChanged() {
        if Self.suspended(recording: HotkeyCenter.shared.isRecording, filter: apps, frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) { release() }
        else if tokens.isEmpty, !items.isEmpty { register() }
    }
    private func ran(_ i: Item) {
        Feedback.play(sound)
        Feedback.toast(toast, i.action.title, icon: "keyboard")
        i.run()
    }
    private func release() { tokens.forEach { HotkeyCenter.shared.unregister($0) }; tokens = [] }
    private func register() {
        release(); var bad = Set<UUID>()
        for i in items {
            guard let k = i.hotkey, i.action != .none else { continue }
            if let t = HotkeyCenter.shared.register(k, { [weak self] in if !HotkeyCenter.shared.isRecording { self?.ran(i) } }) { tokens.append(t) } else { bad.insert(i.id) }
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
            if f.items.isEmpty {
                EmptyStateView("No shortcuts yet", message: "Open or hide an app, a file, a link or a command with one key combination.", symbol: "command.square")
                    .listRowTransition()
            }
            ForEach($f.items) { $i in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        HotkeyRecorder($i.hotkey); Spacer(minLength: 4)
                        if i.isApp { Toggle("Hide if active", isOn: $i.toggles).toggleStyle(.checkbox) }
                        ActionPicker(action: $i.action)
                        RemoveButton("Remove shortcut") { f.items.removeAll { $0.id == i.id } }
                    }
                    if f.taken.contains(i.id) { Label("Another app or shortcut uses this combination.", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange) }
                }
                .insetRow().listRowTransition()
            }
            HStack {
                Button { if let u = pickApplication() { Motion.animate { f.items.append(.init(hotkey: nil, action: .app(u.path))) } } } label: { Label("Add App…", systemImage: "plus.app") }
                    .glassButtonStyle(prominent: f.items.isEmpty)
                Button { Motion.animate { f.items.append(.init(hotkey: nil, action: .none)) } } label: { Label("Add Other", systemImage: "plus") }.glassButtonStyle()
            }
            .glassGroup(spacing: 8)
        }
        .springAnimation(value: f.items.map(\.id)).springAnimation(value: f.taken)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Show what ran", isOn: $f.toast)
            SoundRow(title: "Sound", sound: $f.sound)
        }
        AppFilterSection(footer: "Where the shortcuts are off, the keys go to the app as usual. The frontmost app counts.", filter: $f.apps)
    }
}

// MARK: Hyper key

/// Decides what each key event means while Caps Lock (remapped to F18) acts as a modifier.
struct HyperState {
    enum Output: Equatable { case pass, swallow, tap, addFlags }
    static let f18: Int64 = Int64(kVK_F18)
    var tapTime = 0.35
    private(set) var isHeld = false
    /// The press started in an excluded app: the key goes to the app as F18, from press to release.
    private(set) var isBypassed = false
    private var used = false, since = 0.0
    init(tapTime: Double = 0.35) { self.tapTime = tapTime }

    /// `excluded` is only asked when the key goes down, so a press never changes meaning halfway.
    mutating func handle(_ type: CGEventType, key: Int64, at t: Double, physicallyDown: @autoclosure () -> Bool, excluded: @autoclosure () -> Bool = false) -> Output {
        if key == Self.f18, type == .keyDown || type == .keyUp {
            if isBypassed { if type == .keyUp { isBypassed = false }; return .pass }
            if type == .keyDown, !isHeld, excluded() { isBypassed = true; return .pass }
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
    mutating func release() { isHeld = false; isBypassed = false }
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
    static let escape = UserAction.shortcut(Hotkey(kVK_Escape, []))
    /// Keys that make sense on their own, without modifiers. Anything else goes through the action picker.
    static let plainKeys: [(String, Int)] = [("Escape", kVK_Escape), ("Return", kVK_Return), ("Tab", kVK_Tab), ("Delete", kVK_Delete), ("Forward Delete", kVK_ForwardDelete),
        ("Space", kVK_Space), ("F13", kVK_F13), ("F14", kVK_F14), ("F15", kVK_F15), ("F16", kVK_F16), ("F17", kVK_F17), ("F19", kVK_F19), ("F20", kVK_F20)]
    @Setting("hyper-key.tap") var tapAction: UserAction = HyperKey.escape
    @Setting("hyper-key.shift") var includeShift = true
    @Setting("hyper-key.control") var includeControl = true
    @Setting("hyper-key.option") var includeOption = true
    @Setting("hyper-key.command") var includeCommand = true
    /// A press shorter than this, with no other key, counts as a tap.
    @Setting("hyper-key.tap-time") var tapTime = 0.35 { didSet { machine.tapTime = tapTime } }
    @Setting("hyper-key.sound") var tapSound = FeedbackSound.none
    /// Frontmost apps in which Caps Lock is left as it reaches them (F18) and adds no modifiers.
    @Setting("hyper-key.excluded") var excluded: [String] = []
    private var machine = HyperState()
    private var token: UUID?
    private var original: [KeyMapping.Entry] = []
    private var applied = false
    private var watcher: PlugWatcher?
    private let observers = Observers()

    init() {
        super.init(FeatureInfo(id: "hyper-key", title: "Hyper Key", summary: "Caps Lock becomes ⌃⌥⇧⌘ when held, and Escape or any key or command when tapped.",
            icon: "capslock", category: .input, maturity: .beta, permissions: [.accessibility], keywords: ["caps lock", "escape", "modifier", "karabiner", "tap"],
            limitations: "Caps Lock stops locking capitals while this is on. In apps you exclude, Caps Lock reaches the app as the F18 key: the remapping is system-wide, so it cannot lock capitals there either. If the app is force-quit, Caps Lock stays remapped until you open the app again or restart the Mac. Karabiner-Elements rules for Caps Lock take precedence, and hidutil mappings made for a single keyboard are applied to all keyboards."))
        // Before the tap action could be chosen there was only an Escape switch.
        if Settings.load("hyper-key.tap", as: UserAction.self) == nil, Settings.load("hyper-key.escape", as: Bool.self) == false { tapAction = .none }
    }
    override func start() throws {
        machine = HyperState(tapTime: tapTime)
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
                               physicallyDown: Settings.isTesting || CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_F18)),
                               excluded: self.isExcluded(NSWorkspace.shared.frontmostApplication?.bundleIdentifier))
        switch o {
        case .pass: return .pass
        case .swallow: return .consume
        case .tap:
            let a = tapAction
            if tapSound != .none { Feedback.later(sound: tapSound) }
            // A key goes out at once, in order with the typing; anything slower runs after this event is handled.
            if case .shortcut = a { a.perform() } else if a != .none { DispatchQueue.main.async { a.perform() } }
            return .consume
        case .addFlags:
            e.flags.formUnion(flags)
            return .pass
        }
    }
    /// The modifiers Caps Lock adds while held.
    var flags: CGEventFlags {
        var f: CGEventFlags = []
        if includeControl { f.insert(.maskControl) }; if includeOption { f.insert(.maskAlternate) }
        if includeCommand { f.insert(.maskCommand) }; if includeShift { f.insert(.maskShift) }
        return f
    }
    func isExcluded(_ bundleID: String?) -> Bool {
        AppMatch.excluded(Set(excluded), scope: .frontmost, frontmost: bundleID, underPointer: nil)
    }
    override var settingsView: AnyView? { AnyView(HyperKeyView(f: self)) }
}
private struct HyperKeyView: View {
    @ObservedObject var f: HyperKey
    private var noModifier: Bool { !f.includeControl && !f.includeOption && !f.includeShift && !f.includeCommand }
    var body: some View {
        SettingsGroup("While held", footer: "All four give the classic Hyper key; ⌃⌥⇧ without ⌘ is sometimes called Meh.") {
            SettingsRow("Caps Lock adds") {
                HStack(spacing: 4) {
                    modifier("⌃", "Control", $f.includeControl)
                    modifier("⌥", "Option", $f.includeOption)
                    modifier("⇧", "Shift", $f.includeShift)
                    modifier("⌘", "Command", $f.includeCommand)
                }
                .glassGroup(spacing: 4)
            }
            if noModifier { StatusStrip("With no modifier, holding Caps Lock does nothing.", symbol: "exclamationmark.triangle.fill", color: .orange) }
        }
        .springAnimation(value: noModifier)
        SettingsGroup("When tapped") {
            SettingsRow("Action", detail: "A quick press on its own.") {
                HStack(spacing: 6) {
                    Menu("Key") {
                        ForEach(HyperKey.plainKeys, id: \.1) { k in Button(k.0) { f.tapAction = .shortcut(Hotkey(k.1, [])) } }
                    }.frame(width: 70).accessibilityLabel("Choose a key to press when tapped")
                    ActionPicker(action: $f.tapAction)
                }
            }
            SoundRow(title: "Sound when tapped", sound: $f.tapSound)
        }
        SettingsGroup(footer: "In these apps Caps Lock adds no modifiers and runs no tap action. The frontmost app counts.") {
            AppListEditor(title: "Off in these apps", bundleIDs: $f.excluded)
        }
        SettingsGroup("Advanced") {
            SliderRow("Longest tap", value: $f.tapTime, in: 0.15...1) { String(format: "%.2f s", $0) }
        }
    }
    /// A modifier key as a toggle chip: accent glass while included.
    private func modifier(_ glyph: String, _ name: String, _ on: Binding<Bool>) -> some View {
        Button { Motion.animate { on.wrappedValue.toggle() } } label: {
            Text(glyph).font(.title3.weight(.medium)).frame(width: 30, height: 26)
                .foregroundStyle(on.wrappedValue ? Color.white : Color.secondary)
                .background(on.wrappedValue ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8, style: .continuous))
                .glassSurface(RoundedRectangle(cornerRadius: 8, style: .continuous), interactive: true)
                .contentShape(.rect(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.pressable).help(name).accessibilityLabel(name).accessibilityAddTraits(on.wrappedValue ? .isSelected : []).accessibilityValue(on.wrappedValue ? "On" : "Off")
    }
}

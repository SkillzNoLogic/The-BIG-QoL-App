import SwiftUI
import IOKit.hidsystem
import QoLCore

final class MouseButtons: Feature {
    /// Keyed by the Quartz button number: 2 middle, 3 and 4 the side buttons.
    /// `apps`: the rule only applies while one of these apps is frontmost; nil or empty for every app.
    struct Rule: Codable, Identifiable, Equatable { var id = UUID(); var button: Int; var action: UserAction; var apps: [String]? = nil }
    @Setting("mouse-buttons.rules") var rules: [Rule] = [Rule(button: 3, action: .back), Rule(button: 4, action: .forward)]
    /// Holding a button repeats its shortcut or command.
    @Setting("mouse-buttons.repeat") var repeats = false
    @Setting("mouse-buttons.repeat-delay") var repeatDelay = 0.4
    @Setting("mouse-buttons.repeat-interval") var repeatInterval = 0.1
    @Setting("mouse-buttons.toast") var toast = false
    @Setting("mouse-buttons.sound") var sound = FeedbackSound.none
    @Published var learning = false
    private var token: UUID?
    private var held = Set<Int>()
    private var repeater: Timer?
    /// Replaced in tests.
    var frontmost: () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }

    /// A rule for the frontmost app wins over one for every app. Pure.
    /// No allocation: runs for every press of an extra button.
    static func rule(for button: Int, in rules: [Rule], app: @autoclosure () -> String?) -> Rule? {
        var general: Rule?, scoped = false
        for r in rules where r.button == button {
            if let a = r.apps, !a.isEmpty { scoped = true } else if general == nil { general = r }
        }
        guard scoped else { return general }
        guard let a = app() else { return general }
        for r in rules where r.button == button { if let apps = r.apps, apps.contains(a) { return r } }
        return general
    }
    /// Actions that make sense many times over while the button is held.
    static func canRepeat(_ a: UserAction) -> Bool {
        switch a { case .shortcut, .back, .forward, .command: true; default: false }
    }
    /// Buttons passed on as a real middle button, so that dragging with them works.
    private var asMiddle = Set<Int>()

    init() {
        super.init(FeatureInfo(id: "mouse-buttons", title: "Mouse Buttons", summary: "Use the extra mouse buttons for back, forward or any command.",
            icon: "computermouse.fill", category: .input, permissions: [.accessibility], keywords: ["side button", "back", "forward", "sensible"],
            limitations: "Back and Forward press ⌘[ and ⌘]. Buttons that a vendor driver turns into keys do not arrive here."))
    }
    override func start() throws {
        token = try EventHub.shared.add([.otherMouseDown, .otherMouseUp, .otherMouseDragged], priority: 20) { [weak self] t, e in self?.handle(t, e) ?? .pass }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; held = []; asMiddle = []; learning = false; stopRepeat() }
    private func stopRepeat() { repeater?.invalidate(); repeater = nil }
    private func startRepeat(_ a: UserAction) {
        stopRepeat()
        guard repeats, Self.canRepeat(a), !Settings.isTesting else { return }
        let interval = max(repeatInterval, 0.03)
        let t = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { a.perform() } }
        t.fireDate = Date(timeIntervalSinceNow: max(repeatDelay, 0.1))
        RunLoop.main.add(t, forMode: .common); repeater = t
    }
    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let n = Int(e.getIntegerValueField(.mouseEventButtonNumber))
        if t == .otherMouseDown {
            if learning {
                learning = false; held.insert(n)
                if !rules.contains(where: { $0.button == n }) { rules.append(Rule(button: n, action: .none)) }
                return .consume
            }
            guard let r = Self.rule(for: n, in: rules, app: self.frontmost()), r.action != .none, !LeaveAlone.shared.applies() else { return .pass }
            if r.action == .middleClick { asMiddle.insert(n); e.setIntegerValueField(.mouseEventButtonNumber, value: 2); return .pass }
            held.insert(n)
            if toast || sound != .none { Feedback.later(sound: sound, toast: toast ? r.action.title : nil, icon: "computermouse.fill") }
            r.action.perform(); startRepeat(r.action); return .consume
        }
        if asMiddle.contains(n) {
            e.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            if t == .otherMouseUp { asMiddle.remove(n) }
            return .pass
        }
        guard held.contains(n) else { return .pass }
        if t == .otherMouseUp { held.remove(n); if held.isEmpty { stopRepeat() } }
        return .consume
    }
    override var settingsView: AnyView? { AnyView(MouseButtonsView(f: self)) }
}

private struct MouseButtonsView: View {
    @ObservedObject var f: MouseButtons
    var body: some View {
        SettingsGroup("Buttons", footer: "Give a button a different action in some apps: copy its row with the app menu and choose the apps. A rule for the frontmost app wins over one for every app.") {
            if f.rules.isEmpty {
                EmptyStateView("No buttons yet", message: f.isRunning ? "Click Add Button, then press the mouse button you want to change." : "Turn the feature on, then add a button by pressing it.", symbol: "computermouse")
                    .listRowTransition()
            }
            ForEach($f.rules) { $r in
                SettingsRow("Button \(r.button + 1)", detail: r.button == 2 ? "Middle" : nil) {
                    HStack {
                        RuleAppsMenu(apps: $r.apps) { c in Motion.animate { f.rules.append(.init(button: r.button, action: r.action, apps: c)) } }
                        ActionPicker(action: $r.action); RemoveButton("Remove button \(r.button + 1)") { f.rules.removeAll { $0.id == r.id } }
                    }
                }
                .insetRow().listRowTransition()
            }
            HStack {
                Button { f.learning.toggle() } label: {
                    Label(f.learning ? "Press a mouse button… (click to cancel)" : "Add Button", systemImage: f.learning ? "computermouse.fill" : "plus").pulsing(f.learning)
                }
                .glassButtonStyle(prominent: f.learning).disabled(!f.isRunning)
                if !f.isRunning, !f.rules.isEmpty { Text("Turn the feature on to add a button.").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .springAnimation(value: f.rules.map(\.id)).springAnimation(value: f.learning)
        SettingsGroup("Holding a button", footer: "Repeats shortcuts, Back, Forward and commands, for example to step through pages.") {
            ToggleRow(title: "Repeat while held", isOn: $f.repeats)
            if f.repeats {
                Group {
                    SliderRow("Start repeating after", value: $f.repeatDelay, in: 0.15...1.5) { String(format: "%.2f s", $0) }
                    SliderRow("Repeat every", value: $f.repeatInterval, in: 0.03...0.5) { "\(Int(($0 * 1000).rounded())) ms" }
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: f.repeats)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Show what ran", isOn: $f.toast)
            SoundRow(title: "Sound", sound: $f.sound)
        }
        LeaveAloneSection()
    }
}

/// Chooses the apps a rule is limited to, or copies the rule for another app.
struct RuleAppsMenu: View {
    @Binding var apps: [String]?
    var copy: (([String]) -> Void)? = nil
    var body: some View {
        let list = apps ?? []
        Menu {
            Button("Every App") { apps = nil }.disabled(list.isEmpty)
            Button("Add App…") { if let id = pickBundleID(), !list.contains(id) { apps = list + [id] } }
            if let copy { Button("Copy for Another App…") { if let id = pickBundleID() { copy([id]) } } }
            if !list.isEmpty {
                Divider()
                ForEach(list, id: \.self) { id in Button("Remove \(AppNames.name(id))") { let r = list.filter { $0 != id }; apps = r.isEmpty ? nil : r } }
            }
        } label: {
            Text(list.isEmpty ? "Every app" : list.map(AppNames.name).joined(separator: ", ")).lineLimit(1)
        }.frame(width: 110).accessibilityLabel("Apps: \(list.isEmpty ? "every app" : list.map(AppNames.name).joined(separator: ", "))")
    }
}
@MainActor func pickBundleID() -> String? { pickApplication().flatMap { Bundle(url: $0)?.bundleIdentifier } }

/// Reads and writes live properties of the HID event system. Nothing here survives a restart.
enum HIDProperties {
    static let linearKey = "HIDUseLinearScalingMouseAcceleration", accelKey = "HIDMouseAcceleration", typeKey = "HIDPointerAccelerationType"
    static func client() -> IOHIDEventSystemClient { IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault) }
    static func services(_ c: IOHIDEventSystemClient) -> [IOHIDServiceClient] { IOHIDEventSystemClientCopyServices(c) as? [IOHIDServiceClient] ?? [] }
    static func id(_ s: IOHIDServiceClient) -> UInt64 { (IOHIDServiceClientGetRegistryID(s) as? NSNumber)?.uint64Value ?? 0 }
    static func get(_ s: IOHIDServiceClient, _ k: String) -> Any? { IOHIDServiceClientCopyProperty(s, k as CFString) }
    @discardableResult static func set(_ s: IOHIDServiceClient, _ k: String, _ v: Int) -> Bool { IOHIDServiceClientSetProperty(s, k as CFString, v as CFNumber) }
    /// Pointing devices that use the mouse curve. Trackpads have their own acceleration type.
    static func mice(_ c: IOHIDEventSystemClient) -> [IOHIDServiceClient] {
        services(c).filter { get($0, typeKey) as? String == accelKey && get($0, accelKey) != nil }
    }
}

final class MouseAccel: Feature {
    private var client: IOHIDEventSystemClient?
    /// Original values by device. Devices are only touched once.
    /// Stored, so that after a crash our own values are not mistaken for the originals.
    @Setting("mouse-accel.saved") private var saved: [String: Original] = [:]
    struct Original: Codable, Equatable { var linear: Int?; var accel: Int }
    /// Mice, by product name, that keep macOS's acceleration.
    @Setting("mouse-accel.excluded") var excluded: [String] = [] { didSet { if isRunning { apply() } } }
    /// Acceleration is only taken away while an allowed app is frontmost.
    @Setting("mouse-accel.apps") var apps = AppFilter() { didSet { if isRunning { apply() } } }
    @Setting("mouse-accel.notify") var notify = false
    private var watcher: PlugWatcher?
    private let observers = Observers()
    private var announced = false
    @Published private(set) var devices: [String] = []
    /// Every mouse seen, including those left alone.
    @Published private(set) var connected: [String] = []

    init() {
        super.init(FeatureInfo(id: "mouse-accel", title: "No Mouse Acceleration", summary: "The pointer moves exactly as far as the mouse does.",
            icon: "cursorarrow.motionlines", category: .input, maturity: .beta, keywords: ["acceleration", "linear", "gaming", "pointer"],
            limitations: "Applies to mice, not trackpads. It is a live setting: turning this off, reconnecting the mouse or restarting the Mac brings acceleration back. Drivers that move the pointer themselves are not affected."))
    }
    override func start() throws {
        guard !Settings.isTesting else { return }
        client = HIDProperties.client()
        apply()
        watcher = PlugWatcher("IOHIDInterface", delay: 1.5) { [weak self] in self?.apply() }
        observers.on(NSWorkspace.didWakeNotification, workspace: true) { [weak self] in DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.apply() } }
        observers.on(NSWorkspace.didActivateApplicationNotification, workspace: true) { [weak self] in if self?.apps.isActive == true { self?.apply() } }
    }
    /// Pure: whether a mouse loses its acceleration right now.
    static func applies(to name: String, excluded: [String], appAllowed: Bool) -> Bool { appAllowed && !excluded.contains(name) }
    private func apply() {
        guard let client else { return }
        var names: [String] = [], all: [String] = []
        let allowed = apps.allowsFrontmost()
        for s in HIDProperties.mice(client) {
            let id = String(HIDProperties.id(s)), product = HIDProperties.get(s, "Product") as? String ?? "Mouse"
            if !all.contains(product) { all.append(product) }
            guard Self.applies(to: product, excluded: excluded, appAllowed: allowed) else { restore(s); continue }
            if saved[id] == nil {
                saved[id] = Original(linear: HIDProperties.get(s, HIDProperties.linearKey) as? Int, accel: HIDProperties.get(s, HIDProperties.accelKey) as? Int ?? 32768)
            }
            let linear = HIDProperties.set(s, HIDProperties.linearKey, 1)
            // Older systems have no linear mode: a negative acceleration disables the curve there.
            let ok = linear && (HIDProperties.get(s, HIDProperties.linearKey) as? Int) == 1 || HIDProperties.set(s, HIDProperties.accelKey, -65536)
            if ok, !names.contains(product) { names.append(product) }
        }
        let new = names.filter { !devices.contains($0) }
        if announced, notify, !new.isEmpty { Toast.show("No acceleration: \(new.joined(separator: ", "))", icon: "cursorarrow.motionlines") }
        announced = true
        if devices != names { devices = names }
        if connected != all { connected = all }
    }
    /// Puts back what one device had before.
    private func restore(_ s: IOHIDServiceClient) {
        let id = String(HIDProperties.id(s))
        guard let o = saved[id] else { return }
        HIDProperties.set(s, HIDProperties.linearKey, o.linear ?? 0)
        HIDProperties.set(s, HIDProperties.accelKey, o.accel)
        saved[id] = nil
    }
    override func stop() {
        watcher?.stop(); watcher = nil; observers.removeAll()
        if let client { for s in HIDProperties.services(client) { restore(s) } }
        if client != nil { saved = [:] }
        client = nil; devices = []; connected = []; announced = false
    }
    /// The original acceleration of each mouse, needed to put it back after a crash.
    override var keysKeptOnReset: Set<String> { ["mouse-accel.saved"] }
    override var settingsView: AnyView? { AnyView(MouseAccelView(f: self)) }
}
private struct MouseAccelView: View {
    @ObservedObject var f: MouseAccel
    var body: some View {
        let mice = Array(Set(f.connected + f.excluded)).sorted()
        SettingsGroup("Mice", footer: "Switch a mouse off to give it back macOS's acceleration, for example a drawing tablet or a second mouse.") {
            if mice.isEmpty {
                EmptyStateView(f.isRunning ? "No mouse connected" : "No mice yet", message: f.isRunning ? nil : "Turn this on to see which mice it applies to.", symbol: "computermouse")
                    .listRowTransition()
            }
            ForEach(mice, id: \.self) { n in
                SettingsRow(n, detail: f.connected.contains(n) ? (f.devices.contains(n) ? "No acceleration" : "macOS acceleration") : "Not connected") {
                    Toggle(n, isOn: Binding(get: { !f.excluded.contains(n) }, set: { on in if on { f.excluded.removeAll { $0 == n } } else if !f.excluded.contains(n) { f.excluded.append(n) } })).toggleStyle(.switch)
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: mice)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Tell me when a mouse connects", isOn: $f.notify)
        }
        AppFilterSection(footer: "Outside these apps the mouse keeps macOS's acceleration, for example to remove it only for games. The frontmost app counts.", filter: $f.apps)
    }
}

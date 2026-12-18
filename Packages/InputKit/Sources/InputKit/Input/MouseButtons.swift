import SwiftUI
import IOKit.hidsystem
import QoLCore

final class MouseButtons: Feature {
    /// Keyed by the Quartz button number: 2 middle, 3 and 4 the side buttons.
    struct Rule: Codable, Identifiable, Equatable { var id = UUID(); var button: Int; var action: UserAction }
    @Setting("mouse-buttons.rules") var rules: [Rule] = [Rule(button: 3, action: .back), Rule(button: 4, action: .forward)]
    @Published var learning = false
    private var token: UUID?
    private var held = Set<Int>()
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
    override func stop() { EventHub.shared.remove(token); token = nil; held = []; asMiddle = []; learning = false }
    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let n = Int(e.getIntegerValueField(.mouseEventButtonNumber))
        if t == .otherMouseDown {
            if learning {
                learning = false; held.insert(n)
                if !rules.contains(where: { $0.button == n }) { rules.append(Rule(button: n, action: .none)) }
                return .consume
            }
            guard let r = rules.first(where: { $0.button == n }), r.action != .none, !LeaveAlone.shared.applies() else { return .pass }
            if r.action == .middleClick { asMiddle.insert(n); e.setIntegerValueField(.mouseEventButtonNumber, value: 2); return .pass }
            held.insert(n)
            r.action.perform(); return .consume
        }
        if asMiddle.contains(n) {
            e.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            if t == .otherMouseUp { asMiddle.remove(n) }
            return .pass
        }
        guard held.contains(n) else { return .pass }
        if t == .otherMouseUp { held.remove(n) }
        return .consume
    }
    override var settingsView: AnyView? { AnyView(MouseButtonsView(f: self)) }
}

private struct MouseButtonsView: View {
    @ObservedObject var f: MouseButtons
    var body: some View {
        SettingsGroup("Buttons") {
            if f.rules.isEmpty { Text("No buttons yet.").foregroundStyle(.secondary) }
            ForEach($f.rules) { $r in
                SettingsRow("Button \(r.button + 1)", detail: r.button == 2 ? "Middle" : nil) {
                    HStack { ActionPicker(action: $r.action); RemoveButton("Remove button \(r.button + 1)") { f.rules.removeAll { $0.id == r.id } } }
                }
            }
            Button(f.learning ? "Press a mouse button… (click to cancel)" : "Add Button") { f.learning.toggle() }.disabled(!f.isRunning)
            if !f.isRunning { Text("Turn the feature on to add a button.").font(.caption).foregroundStyle(.secondary) }
        }
        LeaveAloneSection()
    }
}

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
    private var watcher: PlugWatcher?
    private let observers = Observers()
    @Published private(set) var devices: [String] = []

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
    }
    private func apply() {
        guard let client else { return }
        var names: [String] = []
        for s in HIDProperties.mice(client) {
            let id = String(HIDProperties.id(s))
            if saved[id] == nil {
                saved[id] = Original(linear: HIDProperties.get(s, HIDProperties.linearKey) as? Int, accel: HIDProperties.get(s, HIDProperties.accelKey) as? Int ?? 32768)
            }
            let linear = HIDProperties.set(s, HIDProperties.linearKey, 1)
            // Older systems have no linear mode: a negative acceleration disables the curve there.
            let ok = linear && (HIDProperties.get(s, HIDProperties.linearKey) as? Int) == 1 || HIDProperties.set(s, HIDProperties.accelKey, -65536)
            if ok, let n = HIDProperties.get(s, "Product") as? String, !names.contains(n) { names.append(n) }
        }
        devices = names
    }
    override func stop() {
        watcher?.stop(); watcher = nil; observers.removeAll()
        if let client {
            for s in HIDProperties.services(client) {
                guard let o = saved[String(HIDProperties.id(s))] else { continue }
                HIDProperties.set(s, HIDProperties.linearKey, o.linear ?? 0)
                HIDProperties.set(s, HIDProperties.accelKey, o.accel)
            }
        }
        if client != nil { saved = [:] }
        client = nil; devices = []
    }
    override var settingsView: AnyView? { AnyView(MouseAccelView(f: self)) }
}
private struct MouseAccelView: View {
    @ObservedObject var f: MouseAccel
    var body: some View {
        SettingsGroup("Mice") {
            if f.devices.isEmpty { Text(f.isRunning ? "No mouse connected." : "Turn this on to see which mice it applies to.").foregroundStyle(.secondary) }
            ForEach(f.devices, id: \.self) { Label($0, systemImage: "computermouse") }
        }
    }
}

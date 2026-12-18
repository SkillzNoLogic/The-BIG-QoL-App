import AppKit
import SwiftUI
import QoLCore

/// Only ever switches Bluetooth back on when it was this feature that switched it off. Pure.
struct BluetoothSleepFlow: Codable, Equatable {
    private(set) var turnedOff = false
    init(turnedOff: Bool = false) { self.turnedOff = turnedOff }

    /// Before sleep. True when Bluetooth should be switched off now. Marks it as ours first, so that a wake
    /// arriving before we hear back still restores it.
    mutating func willSleep(isOn: Bool?) -> Bool {
        if turnedOff { return false } // slept again before the wake was handled: still ours, already off
        guard isOn == true else { return false } // off already, or unknown: not ours to touch
        turnedOff = true
        return true
    }
    /// After wake, or when the feature stops. True when Bluetooth should be switched on now.
    mutating func restore(isOn: Bool?) -> Bool {
        guard turnedOff else { return false }
        turnedOff = false
        return isOn != true // someone already switched it on again: leave it
    }
}

/// IOBluetooth's controller power switch. Not in the headers: looked up at run time.
enum BluetoothPower {
    private typealias Get = @convention(c) () -> Int32
    private typealias Set = @convention(c) (Int32) -> Void
    private static let handle = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY)
    private static let getter = handle.flatMap { dlsym($0, "IOBluetoothPreferenceGetControllerPowerState") }.map { unsafeBitCast($0, to: Get.self) }
    private static let setter = handle.flatMap { dlsym($0, "IOBluetoothPreferenceSetControllerPowerState") }.map { unsafeBitCast($0, to: Set.self) }

    static var isAvailable: Bool { getter != nil && setter != nil }
    /// nil when unknown. Blocks briefly: call off the main thread.
    static func isOn() -> Bool? {
        guard let getter else { return nil }
        switch getter() { case 1: return true; case 0: return false; default: return nil }
    }
    /// Returns whether the controller reports the wanted state afterwards. Blocks.
    @discardableResult static func set(_ on: Bool) -> Bool {
        guard !Settings.isTesting, let setter else { return false }
        setter(on ? 1 : 0)
        for _ in 0..<10 { if isOn() == on { return true }; Thread.sleep(forTimeInterval: 0.1) }
        return false
    }
}

final class BluetoothSleepFeature: Feature {
    private nonisolated static let storageKey = "bluetooth-sleep.flow"
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { [Self.storageKey] }
    @Setting("bluetooth-sleep.wakeDelay") var wakeDelay = 1.0
    @Setting("bluetooth-sleep.onlyOnBattery") var onlyOnBattery = false
    @Setting("bluetooth-sleep.displaySleep") var displaySleep = false
    @Setting("bluetooth-sleep.toasts") var toasts = false
    @Published private(set) var lastEvent: String?
    @Published private(set) var bluetoothOn: Bool?
    private var observers = Observers()
    private let queue = DispatchQueue(label: "qol.desk.bluetooth", qos: .userInitiated)
    /// Only touched on `queue`. Saved so that a crash or quit while asleep still gets Bluetooth back.
    private nonisolated(unsafe) var flow = Settings.load(BluetoothSleepFeature.storageKey, as: BluetoothSleepFlow.self) ?? BluetoothSleepFlow()

    init() {
        super.init(FeatureInfo(
            id: "bluetooth-sleep", title: "Bluetooth Off During Sleep",
            summary: "Turns Bluetooth off when the Mac sleeps and back on when it wakes, but only if it was on before.",
            icon: "antenna.radiowaves.left.and.right.slash", category: .displays, maturity: .experimental,
            keywords: ["bluetooth", "sleep", "battery", "headphones", "airpods", "wake"],
            limitations: "While asleep, Bluetooth keyboards, mice and trackpads cannot wake the Mac; use the built-in keyboard, the lid or the power button. Apple Watch unlock and AirPods handoff wait until Bluetooth is back. Uses a private IOBluetooth function that a macOS update may remove; the feature then refuses to start and says so. macOS may ask once for Bluetooth access. If Bluetooth was already off, or you turn it on yourself before waking finishes, it is left alone."))
    }

    override func start() throws {
        guard BluetoothPower.isAvailable else {
            throw FeatureError("This version of macOS no longer offers the Bluetooth power switch this feature uses.")
        }
        observers.workspace(NSWorkspace.willSleepNotification) { [weak self] _ in self?.willSleep() }
        observers.workspace(NSWorkspace.didWakeNotification) { [weak self] _ in self?.didWake(delay: self?.wakeDelay ?? 1) }
        if displaySleep {
            observers.workspace(NSWorkspace.screensDidSleepNotification) { [weak self] _ in self?.willSleep() }
            observers.workspace(NSWorkspace.screensDidWakeNotification) { [weak self] _ in self?.didWake(delay: self?.wakeDelay ?? 1) }
        }
        didWake(delay: 0) // left off by a previous run that never saw the wake
    }
    override func stop() {
        observers.removeAll()
        didWake(delay: 0)
    }
    func refresh() { background(queue, { BluetoothPower.isOn() }) { [weak self] in self?.bluetoothOn = $0 } }

    private func willSleep() {
        // Sleep waits for nothing: decide and switch in one go on our own queue.
        if onlyOnBattery, !PowerInfo.current().onBattery { return }
        queue.async { [weak self] in
            guard let self else { return }
            guard flow.willSleep(isOn: BluetoothPower.isOn()) else { return }
            Settings.save(flow, Self.storageKey)
            let ok = BluetoothPower.set(false)
            report(ok ? "Turned Bluetooth off for sleep" : "Could not turn Bluetooth off before sleep")
        }
    }
    /// The controller needs a moment after waking before it accepts commands.
    private func didWake(delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self else { return }
            guard flow.restore(isOn: BluetoothPower.isOn()) else { Settings.save(flow, Self.storageKey); return }
            var ok = BluetoothPower.set(true)
            if !ok { Thread.sleep(forTimeInterval: 2); ok = BluetoothPower.set(true) }
            if !ok { flow = BluetoothSleepFlow(turnedOff: true) } // still ours: try again at the next wake or start
            Settings.save(flow, Self.storageKey)
            report(ok ? "Turned Bluetooth back on after waking" : "Could not turn Bluetooth back on. Turn it on in Control Center.", error: !ok)
        }
    }
    private nonisolated func report(_ text: String, error: Bool = false) {
        let on = BluetoothPower.isOn()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.lastEvent = "\(text) at \(Date().formatted(date: .omitted, time: .shortened))"; self?.bluetoothOn = on
                if error { Toast.show(text, icon: "exclamationmark.triangle") }
                else if self?.toasts == true { Toast.show(text, icon: "antenna.radiowaves.left.and.right") }
            }
        }
    }

    override var settingsView: AnyView? { AnyView(BluetoothSleepSettings(f: self).deskSettings()) }
}

struct BluetoothSleepSettings: View {
    @ObservedObject var f: BluetoothSleepFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                SummaryTile("Bluetooth now", value: f.bluetoothOn.map { $0 ? "On" : "Off" } ?? "Unknown", symbol: "dot.radiowaves.left.and.right",
                            color: f.bluetoothOn == true ? .blue : .gray)
                SummaryTile("Last sleep or wake", value: f.lastEvent ?? "Nothing yet", symbol: "moon.zzz.fill", color: .indigo)
            }
            .glassGroup(spacing: 10)
            SettingsGroup("Behaviour", footer: "Bluetooth is only turned back on if this feature turned it off. Bluetooth keyboards and mice cannot wake the Mac while it sleeps.") {
                ToggleRow("Only on battery", detail: "On the power adapter Bluetooth stays on during sleep.", isOn: $f.onlyOnBattery)
                ToggleRow("Also when only the displays sleep", detail: "Takes effect the next time the feature starts.", isOn: $f.displaySleep)
                DetailSlider("Wait after waking", value: $f.wakeDelay, in: 0...10) { String(format: "%.1f s", $0) }
                ToggleRow("Tell me each time", detail: "Failures are always shown.", isOn: $f.toasts)
            }
        }.onAppear { f.refresh() }
    }
}

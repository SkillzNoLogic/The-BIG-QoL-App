import AppKit
import SwiftUI
import QoLCore

/// "Automatically rearrange Spaces based on most recent use" lives in the Dock's preferences.
enum SpaceOrder {
    static let key = PrefKey("com.apple.dock", "mru-spaces")
    /// Turns rearranging off and remembers what was there. True when the Dock has to restart.
    @discardableResult static func apply(_ p: PrefRecorder) -> Bool { p.set(key, false) }
    /// Puts back exactly what was there before `apply`, including "not set". True when the Dock has to restart.
    @discardableResult static func revert(_ p: PrefRecorder) -> Bool { p.restore(key) }
    /// nil when the key is not set, which macOS treats as rearranging on.
    static func describe(_ v: Any?) -> String {
        switch v as? Bool {
        case .some(false): "Off: Spaces keep their order"
        case .some(true): "On: macOS rearranges Spaces"
        case nil: "Not set: macOS rearranges Spaces (its default)"
        }
    }
}

final class FixedSpaceOrderFeature: Feature {
    private let prefs = PrefRecorder("fixed-space-order.originals")
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { [prefs.storageKey] }
    @Published private(set) var current = ""
    @Setting("fixed-space-order.toasts") var toasts = true
    @Setting("fixed-space-order.restartNow") var restartNow = true
    @Setting("fixed-space-order.revertOnQuit") var revertOnQuit = false
    @Setting("fixed-space-order.watch") var watch = false
    private var timer: Timer?

    init() {
        super.init(FeatureInfo(
            id: "fixed-space-order", title: "Fixed Space Order",
            summary: "Stops macOS from rearranging your Spaces by most recent use, so each desktop stays where you put it.",
            icon: "rectangle.split.3x1", category: .system, keywords: ["spaces", "desktops", "mission control", "mru", "rearrange", "order"],
            limitations: "This is the setting \"Automatically rearrange Spaces based on most recent use\" in Desktop & Dock. The Dock restarts to apply it, when you turn this on and again when you turn it off (a second of flicker; minimised windows stay). It stays when this app quits and goes back to what it was when you turn the feature off."))
    }
    override func start() throws {
        if SpaceOrder.apply(prefs) { restartDock("Restarting the Dock to keep Spaces in order") }
        refresh()
        // Something else (System Settings, a profile) may turn rearranging back on.
        if watch { timer = every(60) { [weak self] in self?.reassert() } }
    }
    override func stop() {
        timer?.invalidate(); timer = nil
        if isBeingDisabled || revertOnQuit, SpaceOrder.revert(prefs) { restartDock("Restarting the Dock to put Spaces back") }
    }
    private func reassert() {
        guard prefs.current(SpaceOrder.key) as? Bool != false else { return }
        if SpaceOrder.apply(prefs) { restartDock("Spaces were set to rearrange again: turned it back off") }
        refresh()
    }
    private func restartDock(_ message: String) {
        guard restartNow else { Notify.toast(toasts, "Saved. Takes effect the next time the Dock restarts or you log in", icon: "clock"); return }
        Notify.toast(toasts, message, icon: "arrow.clockwise")
        DockProcess.restart()
    }
    func refresh() { current = SpaceOrder.describe(prefs.current(SpaceOrder.key)) }

    override var settingsView: AnyView? { AnyView(FixedSpaceOrderSettings(f: self).deskSettings()) }
}

struct FixedSpaceOrderSettings: View {
    @ObservedObject var f: FixedSpaceOrderFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StatusStrip("Rearrange Spaces by recent use: \(f.current)", symbol: "square.3.layers.3d")
            SettingsGroup("Behaviour", footer: "Turning this on or off restarts the Dock once. Your previous setting is restored when you turn it off. Changes here take effect the next time the feature starts.") {
                ToggleRow("Restart the Dock right away", detail: "Off: the change waits until the Dock restarts or you log in.", isOn: $f.restartNow)
                ToggleRow("Keep it off", detail: "Checks once a minute and turns rearranging off again if something switched it back on.", isOn: $f.watch)
                ToggleRow("Put back when this app quits", detail: "Otherwise the setting stays while the app is closed.", isOn: $f.revertOnQuit)
            }
            SettingsGroup("Feedback") { ToggleRow("Show messages", isOn: $f.toasts) }
        }
        .springAnimation(value: f.current)
        .onAppear { f.refresh() }
    }
}

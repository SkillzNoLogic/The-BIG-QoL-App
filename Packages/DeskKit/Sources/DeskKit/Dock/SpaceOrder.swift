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
    @Published private(set) var current = ""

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
    }
    override func stop() {
        if isBeingDisabled, SpaceOrder.revert(prefs) { restartDock("Restarting the Dock to put Spaces back") }
    }
    private func restartDock(_ message: String) {
        Toast.show(message, icon: "arrow.clockwise")
        DockProcess.restart()
    }
    func refresh() { current = SpaceOrder.describe(prefs.current(SpaceOrder.key)) }

    override var settingsView: AnyView? { AnyView(FixedSpaceOrderSettings(f: self)) }
}

struct FixedSpaceOrderSettings: View {
    @ObservedObject var f: FixedSpaceOrderFeature
    var body: some View {
        SettingsGroup(footer: "Turning this on or off restarts the Dock once. Your previous setting is remembered and restored when you turn it off.") {
            SettingsRow("Rearrange Spaces by recent use") { Text(f.current).foregroundStyle(.secondary) }
        }.onAppear { f.refresh() }
    }
}

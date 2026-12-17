import AppKit
import SwiftUI
import QoLCore

struct DockOptions: Codable, Equatable {
    /// nil everywhere means "leave as macOS has it".
    var autohide: Bool?, delay: Double?, animation: Double?, showRecents: Bool?, scrollToOpen: Bool?
    var lockSize: Bool?, singleApp: Bool?, onlyRunning: Bool?, dimHidden: Bool?, minimizeToIcon: Bool?

    static let domain = "com.apple.dock"
    var preferences: [(PrefKey, Any?)] {
        func k(_ s: String) -> PrefKey { PrefKey(Self.domain, s) }
        return [(k("autohide"), autohide), (k("autohide-delay"), delay), (k("autohide-time-modifier"), animation), (k("show-recents"), showRecents),
                (k("scroll-to-open"), scrollToOpen), (k("size-immutable"), lockSize), (k("single-app"), singleApp), (k("static-only"), onlyRunning),
                (k("showhidden"), dimHidden), (k("minimize-to-application"), minimizeToIcon)]
    }
    /// Returns true when the Dock has to be restarted.
    func apply(_ p: PrefRecorder) -> Bool { preferences.reduce(false) { r, kv in (kv.1 == nil ? p.restore(kv.0) : p.set(kv.0, kv.1)) || r } }
}

enum DockSpacers {
    static let tile: [String: Any] = ["tile-type": "small-spacer-tile", "tile-data": [String: Any]()]
    static func isSpacer(_ t: Any) -> Bool { ((t as? [String: Any])?["tile-type"] as? String)?.hasSuffix("spacer-tile") ?? false }
    static func adding(to a: [Any]) -> [Any] { a + [tile] }
    static func removingAll(from a: [Any]) -> [Any] { a.filter { !isSpacer($0) } }
}

final class DockTweaksFeature: Feature {
    @Setting("dock-tweaks.options") var options = DockOptions()
    @Published private(set) var spacers = 0
    private let prefs = PrefRecorder("dock-tweaks.originals"), store = SystemPrefStore()
    private static let apps = PrefKey(DockOptions.domain, "persistent-apps")

    init() {
        super.init(FeatureInfo(
            id: "dock-tweaks", title: "Dock Tweaks",
            summary: "Hidden Dock options: hide speed, spacers, recent apps, scroll to open, locked size and single-app mode.",
            icon: "dock.arrow.down.rectangle", category: .system, keywords: ["dock", "autohide", "spacer", "recent"],
            limitations: "Each change restarts the Dock, which takes a second. Settings stay when this app quits and go back to what they were when you turn the feature off; spacers stay until you remove them."))
    }
    override func start() throws { apply(); countSpacers() }
    override func stop() { if isBeingDisabled, prefs.restoreAll() { DockProcess.restart() } }
    func apply() { if options.apply(prefs) { DockProcess.restart() } }
    private func countSpacers() { spacers = (store.read(Self.apps) as? [Any] ?? []).filter(DockSpacers.isSpacer).count }
    func editSpacers(_ edit: ([Any]) -> [Any]) {
        guard let now = store.read(Self.apps) as? [Any], !now.isEmpty else { Toast.show("Could not read the Dock's apps", icon: "exclamationmark.triangle"); return }
        store.write(Self.apps, edit(now)); DockProcess.restart(); countSpacers()
    }
    func current(_ key: String) -> Any? { store.read(PrefKey(DockOptions.domain, key)) }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "dock-tweaks.add-spacer", title: "Add Dock Spacer", subtitle: "Dock", icon: "rectangle.split.3x1") { [weak self] in self?.editSpacers(DockSpacers.adding) },
         QoLCommand(id: "dock-tweaks.restart", title: "Restart Dock", subtitle: "Dock", icon: "arrow.clockwise") { DockProcess.restart() }]
    }
    override var settingsView: AnyView? { AnyView(DockTweaksSettings(f: self)) }
}

struct DockTweaksSettings: View {
    @ObservedObject var f: DockTweaksFeature
    @State private var draft = DockOptions()
    private func choice(_ title: String, _ detail: String? = nil, _ k: WritableKeyPath<DockOptions, Bool?>) -> some View {
        SettingsRow(title, detail: detail) {
            Picker(title, selection: $draft[dynamicMember: k]) { Text("Don't change").tag(Bool?.none); Text("On").tag(Bool?.some(true)); Text("Off").tag(Bool?.some(false)) }.fixedSize()
        }
    }
    @ViewBuilder private func number(_ title: String, _ k: WritableKeyPath<DockOptions, Double?>, _ range: ClosedRange<Double>, standard: Double) -> some View {
        SettingsRow("Change \(title.lowercased())") { Toggle(title, isOn: Binding(get: { draft[keyPath: k] != nil }, set: { draft[keyPath: k] = $0 ? standard : nil })).toggleStyle(.switch) }
        if draft[keyPath: k] != nil { SliderRow(title, value: Binding(get: { draft[keyPath: k] ?? standard }, set: { draft[keyPath: k] = $0 }), in: range) { String(format: "%.2f s", $0) } }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Hiding") {
                choice("Hide the Dock", nil, \.autohide)
                number("Delay before it appears", \.delay, 0...2, standard: 0)
                number("Animation time", \.animation, 0...2, standard: 0.3)
            }
            SettingsGroup("Behaviour") {
                choice("Show recent apps", nil, \.showRecents)
                choice("Scroll on an icon to open", "Scroll up on an icon to see its windows, on a folder to open it.", \.scrollToOpen)
                choice("Lock the Dock size", nil, \.lockSize)
                choice("Single-app mode", "Opening an app from the Dock hides all others.", \.singleApp)
                choice("Only show running apps", nil, \.onlyRunning)
                choice("Dim hidden apps", nil, \.dimHidden)
                choice("Minimize into the app icon", nil, \.minimizeToIcon)
            }
            HStack {
                Button("Apply and Restart Dock") { f.options = draft; f.apply() }.disabled(draft == f.options || !f.isRunning)
                Button("Put Everything Back") { draft = DockOptions(); f.options = draft; f.apply() }.disabled(f.options == DockOptions() || !f.isRunning)
            }
            SettingsGroup("Spacers", footer: "Drag a spacer in the Dock to move it. Drag it out to remove it.") {
                SettingsRow("\(f.spacers) in the Dock") {
                    HStack { Button("Add") { f.editSpacers(DockSpacers.adding) }; Button("Remove All") { f.editSpacers(DockSpacers.removingAll) }.disabled(f.spacers == 0) }
                }
            }.disabled(!f.isRunning)
        }.onAppear { draft = f.options }
    }
}

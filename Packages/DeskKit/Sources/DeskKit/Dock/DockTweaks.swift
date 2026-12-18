import AppKit
import SwiftUI
import QoLCore

struct DockOptions: Codable, Equatable {
    /// nil everywhere means "leave as macOS has it".
    var autohide: Bool?, delay: Double?, animation: Double?, showRecents: Bool?, scrollToOpen: Bool?
    var lockSize: Bool?, singleApp: Bool?, onlyRunning: Bool?, dimHidden: Bool?, minimizeToIcon: Bool?
    var magnification: Bool?, largeSize: Double?, tileSize: Double?, position: DockPosition?, minimizeEffect: DockMinimizeEffect?
    var showIndicators: Bool?, bounceOnLaunch: Bool?, bounceForAttention: Bool?

    static let domain = "com.apple.dock"
    var preferences: [(PrefKey, Any?)] {
        func k(_ s: String) -> PrefKey { PrefKey(Self.domain, s) }
        return [(k("autohide"), autohide), (k("autohide-delay"), delay), (k("autohide-time-modifier"), animation), (k("show-recents"), showRecents),
                (k("scroll-to-open"), scrollToOpen), (k("size-immutable"), lockSize), (k("single-app"), singleApp), (k("static-only"), onlyRunning),
                (k("showhidden"), dimHidden), (k("minimize-to-application"), minimizeToIcon),
                (k("magnification"), magnification), (k("largesize"), largeSize), (k("tilesize"), tileSize),
                (k("orientation"), position?.rawValue), (k("mineffect"), minimizeEffect?.rawValue),
                (k("show-process-indicators"), showIndicators), (k("launchanim"), bounceOnLaunch),
                (k("no-bouncing"), bounceForAttention.map { !$0 })]
    }
    /// Returns true when the Dock has to be restarted.
    func apply(_ p: PrefRecorder) -> Bool { preferences.reduce(false) { r, kv in (kv.1 == nil ? p.restore(kv.0) : p.set(kv.0, kv.1)) || r } }
}

enum DockPosition: String, Codable, CaseIterable, Identifiable {
    case bottom, left, right
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}
enum DockMinimizeEffect: String, Codable, CaseIterable, Identifiable {
    case genie, scale, suck
    var id: String { rawValue }
    var title: String { self == .suck ? "Suck (hidden)" : rawValue.capitalized }
}

enum DockSpacers {
    static let tile: [String: Any] = ["tile-type": "small-spacer-tile", "tile-data": [String: Any]()]
    static let wide: [String: Any] = ["tile-type": "spacer-tile", "tile-data": [String: Any]()]
    static func isSpacer(_ t: Any) -> Bool { ((t as? [String: Any])?["tile-type"] as? String)?.hasSuffix("spacer-tile") ?? false }
    static func adding(to a: [Any]) -> [Any] { a + [tile] }
    static func addingWide(to a: [Any]) -> [Any] { a + [wide] }
    static func removingAll(from a: [Any]) -> [Any] { a.filter { !isSpacer($0) } }
}

final class DockTweaksFeature: Feature {
    @Setting("dock-tweaks.options") var options = DockOptions()
    @Setting("dock-tweaks.wideSpacers") var wideSpacers = false
    @Setting("dock-tweaks.toasts") var toasts = true
    @Published private(set) var spacers = 0
    private let prefs = PrefRecorder("dock-tweaks.originals"), store = SystemPrefStore()
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { [prefs.storageKey] }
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
        guard let now = store.read(Self.apps) as? [Any], !now.isEmpty else { Notify.toast(toasts, "Could not read the Dock's apps", icon: "exclamationmark.triangle"); return }
        store.write(Self.apps, edit(now)); DockProcess.restart(); countSpacers()
    }
    func addSpacer() { editSpacers(wideSpacers ? DockSpacers.addingWide : DockSpacers.adding) }
    func current(_ key: String) -> Any? { store.read(PrefKey(DockOptions.domain, key)) }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "dock-tweaks.add-spacer", title: "Add Dock Spacer", subtitle: "Dock", icon: "rectangle.split.3x1") { [weak self] in self?.addSpacer() },
         QoLCommand(id: "dock-tweaks.restart", title: "Restart Dock", subtitle: "Dock", icon: "arrow.clockwise") { DockProcess.restart() }]
    }
    override var settingsView: AnyView? { AnyView(DockTweaksSettings(f: self).deskSettings()) }
}

struct DockTweaksSettings: View {
    @ObservedObject var f: DockTweaksFeature
    @State private var draft = DockOptions()
    private func choice(_ title: String, _ detail: String? = nil, _ k: WritableKeyPath<DockOptions, Bool?>) -> some View {
        TabsRow(title, detail: detail, value: $draft[dynamicMember: k], options: [nil, true, false], label: { $0.map { $0 ? "On" : "Off" } ?? "Don't change" })
    }
    @ViewBuilder private func number(_ title: String, _ k: WritableKeyPath<DockOptions, Double?>, _ range: ClosedRange<Double>, standard: Double,
                                     format: @escaping (Double) -> String = { String(format: "%.2f s", $0) }) -> some View {
        SettingsRow("Change \(title.lowercased())") { Toggle(title, isOn: Binding(get: { draft[keyPath: k] != nil }, set: { draft[keyPath: k] = $0 ? standard : nil })).toggleStyle(.switch) }
        if draft[keyPath: k] != nil { DetailSlider(title, value: Binding(get: { draft[keyPath: k] ?? standard }, set: { draft[keyPath: k] = $0 }), in: range, format: format).rowTransition() }
    }
    private func pick<T: Hashable & Identifiable & CaseIterable>(_ title: String, _ k: WritableKeyPath<DockOptions, T?>, _ label: @escaping (T) -> String) -> some View
    where T.AllCases: RandomAccessCollection {
        SettingsRow(title) {
            Picker(title, selection: $draft[dynamicMember: k]) {
                Text("Don't change").tag(T?.none)
                ForEach(T.allCases) { Text(label($0)).tag(T?.some($0)) }
            }.fixedSize()
        }
    }
    private var pending: Bool { draft != f.options }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StatusStrip(pending ? "Not applied yet. Applying restarts the Dock." : "“Don't change” leaves a setting as it is.",
                        symbol: pending ? "pencil.circle.fill" : "dock.rectangle", color: pending ? .accentColor : .secondary) {
                HStack {
                    Button("Put All Back") { draft = DockOptions(); f.options = draft; f.apply() }.disabled(f.options == DockOptions() || !f.isRunning)
                    Button("Apply") { f.options = draft; f.apply() }.disabled(!pending || !f.isRunning).glassButtonStyle(prominent: true)
                }
                .controlSize(.small)
            }
            SettingsGroup("Hiding") {
                choice("Hide the Dock", nil, \.autohide)
                number("Delay before it appears", \.delay, 0...2, standard: 0)
                number("Animation time", \.animation, 0...2, standard: 0.3)
            }
            SettingsGroup("Size and position") {
                pick("Position on screen", \.position, \.title)
                number("Icon size", \.tileSize, 16...128, standard: 48) { "\(Int($0)) pt" }
                choice("Magnification", nil, \.magnification)
                number("Magnified size", \.largeSize, 16...128, standard: 80) { "\(Int($0)) pt" }
            }
            SettingsGroup("Animation") {
                pick("Minimize effect", \.minimizeEffect, \.title)
                choice("Animate opening apps", nil, \.bounceOnLaunch)
                choice("Bounce for attention", "Off stops icons bouncing when an app wants your attention.", \.bounceForAttention)
            }
            SettingsGroup("Behaviour") {
                choice("Show recent apps", nil, \.showRecents)
                choice("Scroll on an icon to open", "Scroll up on an icon to see its windows, on a folder to open it.", \.scrollToOpen)
                choice("Lock the Dock size", nil, \.lockSize)
                choice("Single-app mode", "Opening an app from the Dock hides all others.", \.singleApp)
                choice("Only show running apps", nil, \.onlyRunning)
                choice("Dim hidden apps", nil, \.dimHidden)
                choice("Minimize into the app icon", nil, \.minimizeToIcon)
                choice("Dots under open apps", nil, \.showIndicators)
            }
            SettingsGroup("Spacers", footer: "Drag a spacer in the Dock to move it. Drag it out to remove it.") {
                HStack {
                    Text("\(f.spacers)").monospacedDigit().numericTransition().fontWeight(.semibold)
                    Text(f.spacers == 1 ? "spacer in the Dock" : "spacers in the Dock")
                    Spacer()
                    Button("Add", systemImage: "plus") { f.addSpacer() }
                    Button("Remove All", systemImage: "trash", role: .destructive) { f.editSpacers(DockSpacers.removingAll) }.disabled(f.spacers == 0)
                }
                .labelStyle(.titleAndIcon)
                .springAnimation(value: f.spacers)
                ToggleRow("Full-width spacers", detail: "New spacers are as wide as an icon instead of half.", isOn: $f.wideSpacers)
            }.disabled(!f.isRunning)
            SettingsGroup("Feedback") { ToggleRow("Show messages", isOn: $f.toasts) }
        }
        .springAnimation(value: draft)
        .springAnimation(value: pending)
        .onAppear { draft = f.options }
    }
}

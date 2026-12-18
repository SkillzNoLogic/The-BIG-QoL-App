import SwiftUI
import Combine

public enum FeatureCategory: String, CaseIterable, Identifiable, Sendable {
    case input = "Input & Gestures"
    case audio = "Audio"
    case capture = "Capture"
    case windows = "Windows"
    case displays = "Displays & Power"
    case notch = "Notch"
    case launcher = "Launcher"
    case productivity = "Productivity"
    case ai = "AI"
    case integrations = "Integrations"
    case cleanup = "Cleanup"
    case system = "System"

    public var id: String { rawValue }
    /// Tile colour for this area, in the spirit of System Settings.
    public var color: Color {
        switch self {
        case .input: .blue
        case .audio: .pink
        case .capture: .orange
        case .windows: .indigo
        case .displays: .cyan
        case .notch: Color(white: 0.25)
        case .launcher: .purple
        case .productivity: .green
        case .ai: .mint
        case .integrations: .teal
        case .cleanup: .red
        case .system: .gray
        }
    }
    public var icon: String {
        switch self {
        case .input: "hand.draw"
        case .audio: "speaker.wave.2"
        case .capture: "camera.viewfinder"
        case .windows: "macwindow.on.rectangle"
        case .displays: "display.2"
        case .notch: "rectangle.topthird.inset.filled"
        case .launcher: "magnifyingglass"
        case .productivity: "checklist"
        case .ai: "sparkles"
        case .integrations: "puzzlepiece.extension"
        case .cleanup: "trash"
        case .system: "gearshape.2"
        }
    }
}

/// How much a feature can affect the machine. Shown as a badge; `.dangerous` needs confirmation to enable.
public enum FeatureRisk: Int, Comparable, Sendable {
    case safe, caution, dangerous
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// How well macOS lets us do this. Shown honestly in the UI.
public enum FeatureMaturity: String, Sendable {
    case stable = "Stable"
    case beta = "Beta"
    /// Uses private API or a best-effort workaround which may stop working after a macOS update.
    case experimental = "Experimental"
}

public enum FeatureState: Equatable, Sendable {
    case off
    case running
    case needsPermission([Permission])
    case failed(String)
}

public struct FeatureInfo: Sendable {
    public let id: String
    public let title: String
    public let summary: String
    public let icon: String
    public let category: FeatureCategory
    public var risk: FeatureRisk
    public var maturity: FeatureMaturity
    public var permissions: [Permission]
    public var enabledByDefault: Bool
    public var keywords: [String]
    /// Caveats the user should know about: what macOS does not permit, requirements and so on.
    public var limitations: String?

    public init(id: String, title: String, summary: String, icon: String, category: FeatureCategory,
                risk: FeatureRisk = .safe, maturity: FeatureMaturity = .stable,
                permissions: [Permission] = [], enabledByDefault: Bool = false,
                keywords: [String] = [], limitations: String? = nil) {
        self.id = id; self.title = title; self.summary = summary; self.icon = icon
        self.category = category; self.risk = risk; self.maturity = maturity
        self.permissions = permissions; self.enabledByDefault = enabledByDefault
        self.keywords = keywords; self.limitations = limitations
    }
}

/// Base class for everything the user can switch on. Subclass, override what you need.
/// `start`/`stop` must be symmetrical: after `stop()` no tap, timer, observer or window may remain.
@MainActor
open class Feature: ObservableObject, Identifiable {
    nonisolated public let info: FeatureInfo
    @Published public internal(set) var state: FeatureState = .off
    nonisolated public var id: String { info.id }

    public init(_ info: FeatureInfo) { self.info = info }

    /// Permissions needed right now. Override when they depend on settings.
    open var requiredPermissions: [Permission] { info.permissions }
    open func start() throws {}
    open func stop() {}
    /// Awaited after `stop()` when the app quits, for work that must finish first (e.g. saving a recording).
    open func finishBeforeQuit() async {}
    /// Controls shown on the feature's page, below the toggle. Use `SettingsGroup` and friends.
    open var settingsView: AnyView? { nil }
    /// Actions offered in the launcher, menu bar, hotkeys and qol:// URLs. Only offered while running,
    /// unless the command sets `availableWhenOff`.
    open var commands: [QoLCommand] { [] }
    /// Tiles/pages shown in the expanded notch while the feature is running.
    open var notchWidgets: [NotchWidget] { [] }

    public var isRunning: Bool { state == .running }

    /// Stored keys that are internal state, not options: "Reset to defaults" leaves them alone. Full keys, e.g. "stay-awake.lidOurs".
    open var keysKeptOnReset: Set<String> { [] }
    /// Called after the feature's settings were reset to their defaults, before it restarts. Override to clear caches built from settings.
    open func settingsDidReset() {}
    /// Puts every setting of this feature back to its default and restarts it if it is running, so the defaults take effect.
    @MainActor public func resetSettings() {
        let wasRunning = isRunning
        if wasRunning { stop(); state = .off }
        Settings.reset(prefix: id + ".", keeping: keysKeptOnReset)
        settingsDidReset()
        objectWillChange.send()
        if wasRunning { FeatureRegistry.shared.activate(self) }
    }
    /// True when any setting of this feature differs from its default.
    public var hasCustomSettings: Bool { !Settings.customisedKeys(prefix: id + ".", ignoring: keysKeptOnReset).isEmpty }
    /// Call from a running feature when it breaks at runtime.
    public func fail(_ message: String) { stop(); state = .failed(message); Log.error("\(id): \(message)") }
}

public struct FeatureError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

@MainActor
public struct QoLCommand: Identifiable {
    public let id: String
    public let title: String
    public var subtitle: String
    public let icon: String
    public var keywords: [String]
    /// Destructive commands are never exposed to automation (URL scheme, MCP, gestures).
    public var isDestructive: Bool
    public var availableWhenOff: Bool
    public var defaultHotkey: Hotkey?
    public let run: @MainActor () -> Void

    public init(id: String, title: String, subtitle: String = "", icon: String, keywords: [String] = [],
                isDestructive: Bool = false, availableWhenOff: Bool = false, defaultHotkey: Hotkey? = nil,
                run: @escaping @MainActor () -> Void) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.icon = icon; self.keywords = keywords
        self.isDestructive = isDestructive; self.availableWhenOff = availableWhenOff
        self.defaultHotkey = defaultHotkey; self.run = run
    }
}

@MainActor
public struct NotchWidget: Identifiable {
    public enum Size: Sendable { case small /* ~150x120 */, medium /* ~310x120 */, page /* full tab, ~620x220 */ }
    public let id: String
    public let title: String
    public let icon: String
    public let size: Size
    public let view: @MainActor () -> AnyView
    public init<V: View>(id: String, title: String, icon: String, size: Size, @ViewBuilder view: @escaping @MainActor () -> V) {
        self.id = id; self.title = title; self.icon = icon; self.size = size
        self.view = { AnyView(view()) }
    }
}

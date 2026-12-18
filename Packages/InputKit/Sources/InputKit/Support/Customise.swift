import SwiftUI
import QoLCore

// Building blocks shared by the settings pages of this module: sounds and haptics, per-app rules,
// on-screen positions, displays and colours. All defaults mean "as before".

/// One of macOS's built-in alert sounds, or none.
enum FeedbackSound: String, Codable, CaseIterable {
    case none, tink, pop, glass, morse, purr, funk, bottle, frog, hero, ping, submarine, basso, blow, sosumi
    var title: String { self == .none ? "None" : rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// Sounds, haptics and toasts that features play when something happens.
@MainActor enum Feedback {
    /// Receives "sound:<name>", "haptic" and "toast:<text>" in tests; nothing is played there.
    static var sink: ((String) -> Void)?
    private static var sounds: [FeedbackSound: NSSound] = [:]

    static func play(_ s: FeedbackSound, volume: Double = 1) {
        guard s != .none else { return }
        if Settings.isTesting { sink?("sound:\(s.rawValue)"); return }
        let n = sounds[s] ?? NSSound(named: NSSound.Name(s.title))
        sounds[s] = n
        n?.stop(); n?.volume = Float(min(max(volume, 0), 1)); n?.play()
    }
    /// A tap on Force Touch trackpads. Does nothing on other hardware.
    static func haptic(_ on: Bool) {
        guard on else { return }
        if Settings.isTesting { sink?("haptic"); return }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
    static func toast(_ on: Bool, _ text: String, icon: String) {
        guard on else { return }
        if Settings.isTesting { sink?("toast:\(text)"); return }
        Toast.show(text, icon: icon)
    }
    /// From an event handler: runs after the event has been handled, so the tap stays fast.
    static func later(sound: FeedbackSound = .none, haptic: Bool = false, toast: String? = nil, icon: String = "checkmark.circle") {
        guard sound != .none || haptic || toast != nil else { return }
        if Settings.isTesting { play(sound); Self.haptic(haptic); if let toast { Self.toast(true, toast, icon: icon) }; return }
        DispatchQueue.main.async { MainActor.assumeIsolated { play(sound); Self.haptic(haptic); if let toast { Self.toast(true, toast, icon: icon) } } }
    }
}

/// Where a feature works: everywhere, everywhere but some apps, or only in some apps. Pure.
struct AppFilter: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case everywhere, except, only
        var title: String { switch self { case .everywhere: "In every app"; case .except: "Except in these apps"; case .only: "Only in these apps" } }
    }
    var mode = Mode.everywhere
    var apps: [String] = []

    /// False only when there is something to check: lets callers skip looking up the frontmost app.
    var isActive: Bool { mode == .only || (mode == .except && !apps.isEmpty) }
    func allows(_ bundleID: String?) -> Bool {
        switch mode {
        case .everywhere: return true
        case .except: guard let id = bundleID else { return true }; return !apps.contains(id)
        case .only: guard let id = bundleID else { return false }; return apps.contains(id)
        }
    }
    /// Checks the frontmost app; costs nothing while the filter is inactive.
    @MainActor func allowsFrontmost() -> Bool {
        guard isActive else { return true }
        return allows(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }
}

/// A place on a display for a small panel. Pure.
enum ScreenSpot: String, Codable, CaseIterable {
    case topLeft, top, topRight, bottomLeft, bottom, bottomRight
    var title: String {
        switch self {
        case .topLeft: "Top left"; case .top: "Top centre"; case .topRight: "Top right"
        case .bottomLeft: "Bottom left"; case .bottom: "Bottom centre"; case .bottomRight: "Bottom right"
        }
    }
    var isTop: Bool { self == .topLeft || self == .top || self == .topRight }
    /// Origin (bottom left, Cocoa) of a panel of `size` inside the visible frame `v`.
    func origin(_ size: CGSize, in v: CGRect, side: CGFloat = 20, top: CGFloat = 20, bottom: CGFloat = 20) -> CGPoint {
        let x: CGFloat = switch self {
        case .topLeft, .bottomLeft: v.minX + side
        case .top, .bottom: v.midX - size.width / 2
        case .topRight, .bottomRight: v.maxX - size.width - side
        }
        return CGPoint(x: x, y: isTop ? v.maxY - size.height - top : v.minY + bottom)
    }
}

/// Which display a panel appears on.
enum DisplayChoice: String, Codable, CaseIterable {
    case pointer, primary, active
    var title: String { switch self { case .pointer: "With the pointer"; case .primary: "With the menu bar"; case .active: "With the active window" } }
    @MainActor var screen: NSScreen? {
        switch self {
        case .pointer: NSScreen.underMouse
        case .primary: NSScreen.screens.first ?? NSScreen.main
        case .active: NSScreen.main
        }
    }
}

/// A modifier that must be held, or none.
typealias HoldKey = SidewaysKey

// MARK: Controls

struct SoundRow: View {
    let title: String
    var detail: String? = nil
    @Binding var sound: FeedbackSound
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 6) {
                Picker(title, selection: $sound) { ForEach(FeedbackSound.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 120)
                Button { Feedback.play(sound) } label: { Image(systemName: "play.fill").font(.system(size: 10)).frame(width: 12, height: 12) }
                    .glassButtonStyle().buttonBorderShape(.circle).disabled(sound == .none).help("Play").accessibilityLabel("Play \(sound.title)")
            }
        }
    }
}

struct ToggleRow: View {
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool
    var body: some View { SettingsRow(title, detail: detail) { Toggle(title, isOn: $isOn).toggleStyle(.switch) } }
}

struct HoldKeyRow: View {
    let title: String
    var detail: String? = nil
    @Binding var key: HoldKey
    var offTitle = "Off"
    var body: some View {
        SettingsRow(title, detail: detail) {
            Picker(title, selection: $key) { ForEach(HoldKey.allCases, id: \.self) { Text($0 == .off ? offTitle : $0.title).tag($0) } }.frame(width: 130)
        }
    }
}

struct SpotRow: View {
    let title: String
    @Binding var spot: ScreenSpot
    var body: some View {
        SettingsRow(title) { Picker(title, selection: $spot) { ForEach(ScreenSpot.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 150) }
    }
}

struct DisplayRow: View {
    let title: String
    @Binding var display: DisplayChoice
    var body: some View {
        SettingsRow(title) { Picker(title, selection: $display) { ForEach(DisplayChoice.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 190) }
    }
}

/// A colour that falls back to a system colour while unset.
struct OptionalColorRow: View {
    let title: String
    @Binding var color: CodableColor?
    let fallback: NSColor
    var body: some View {
        SettingsRow(title) {
            HStack(spacing: 6) {
                if color != nil { Button("Default") { color = nil }.glassButtonStyle().controlSize(.small) }
                ColorPicker(title, selection: Binding(get: { (color ?? CodableColor(fallback)).color }, set: { color = CodableColor(NSColor($0)) }), supportsOpacity: false)
            }
        }
    }
}

struct AppFilterSection: View {
    var title = "Apps"
    var footer: String? = nil
    @Binding var filter: AppFilter
    var body: some View {
        SettingsGroup(title, footer: footer) {
            SettingsRow("Works") {
                Picker("Works", selection: $filter.mode) { ForEach(AppFilter.Mode.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 200)
            }
            if filter.mode != .everywhere {
                AppListEditor(title: filter.mode == .only ? "Only in" : "Not in", bundleIDs: $filter.apps)
                if filter.mode == .only, filter.apps.isEmpty { Label("Add an app, otherwise this works nowhere.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            }
        }
    }
}

extension CodableColor {
    static let red = CodableColor(r: 1, g: 0.231, b: 0.188)
    static let black = CodableColor(r: 0, g: 0, b: 0)
    static let white = CodableColor(r: 1, g: 1, b: 1)
}

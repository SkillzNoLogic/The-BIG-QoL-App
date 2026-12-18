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
// Settings rows built from QoLCore's glass components. Only what QoLCore has no equivalent for lives here.

struct SoundRow: View {
    let title: String
    var detail: String? = nil
    @Binding var sound: FeedbackSound
    @State private var played = 0
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 6) {
                Picker(title, selection: $sound) { ForEach(FeedbackSound.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 120)
                Button { Feedback.play(sound); played += 1 } label: {
                    Image(systemName: "play.fill").font(.system(size: 10)).frame(width: 12, height: 12).bounceOn(played)
                }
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

/// A few short choices as glass tabs whose highlight slides; replaces segmented pickers.
struct TabsRow<V: Hashable>: View {
    let title: String
    var detail: String? = nil
    @Binding var selection: V
    let items: [(V, String, String?)]
    var body: some View { SettingsRow(title, detail: detail) { GlassTabs(selection: $selection, items: items).fixedSize().accessibilityLabel(title) } }
}

struct HoldKeyRow: View {
    let title: String
    var detail: String? = nil
    @Binding var key: HoldKey
    var offTitle = "Off"
    var body: some View {
        TabsRow(title: title, detail: detail, selection: $key,
                items: HoldKey.allCases.map { ($0, $0 == .off ? offTitle : String($0.title.prefix(1)), nil) })
    }
}

/// Where a small panel appears: a miniature display with the six places; the chosen one slides.
struct SpotRow: View {
    let title: String
    @Binding var spot: ScreenSpot
    @Namespace private var ns
    var body: some View {
        SettingsRow(title, detail: spot.title) {
            let screen = RoundedRectangle(cornerRadius: 7, style: .continuous)
            Grid(horizontalSpacing: 12, verticalSpacing: 8) {
                ForEach([[ScreenSpot.topLeft, .top, .topRight], [.bottomLeft, .bottom, .bottomRight]], id: \.self) { row in
                    GridRow {
                        ForEach(row, id: \.self) { s in
                            Button { Motion.animate { spot = s } } label: {
                                ZStack {
                                    Capsule().fill(.secondary.opacity(0.35)).frame(width: 14, height: 6)
                                    if s == spot { Capsule().fill(Color.accentColor.gradient).frame(width: 18, height: 8).matchedGeometryEffect(id: "spot", in: ns) }
                                }
                                .frame(width: 20, height: 12).contentShape(.rect)
                            }
                            .buttonStyle(.pressable).help(s.title).accessibilityLabel(s.title).accessibilityAddTraits(s == spot ? .isSelected : [])
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(screen.fill(.background.opacity(0.35)))
            .overlay(screen.strokeBorder(.secondary.opacity(0.35), lineWidth: 1))
            // SettingsRow aligns on the first text baseline; the title sits level with the middle of the picture.
            .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 5 }
            .accessibilityElement(children: .contain).accessibilityLabel(title)
        }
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
                if color != nil {
                    Button("Default") { Motion.animate { color = nil } }.glassButtonStyle().controlSize(.small)
                        .transition(.scale(scale: 0.9, anchor: .trailing).combined(with: .opacity))
                }
                ColorPicker(title, selection: Binding(get: { (color ?? CodableColor(fallback)).color }, set: { color = CodableColor(NSColor($0)) }), supportsOpacity: false)
            }
            .springAnimation(value: color == nil)
        }
    }
}

struct AppFilterSection: View {
    var title = "Apps"
    var footer: String? = nil
    @Binding var filter: AppFilter
    var body: some View {
        SettingsGroup(title, footer: footer) {
            TabsRow(title: "Works", selection: $filter.mode, items: [(.everywhere, "In every app", nil), (.except, "Except…", nil), (.only, "Only in…", nil)])
            if filter.mode != .everywhere {
                AppListEditor(title: filter.mode == .only ? "Only in" : "Not in", bundleIDs: $filter.apps).listRowTransition()
                if filter.mode == .only, filter.apps.isEmpty {
                    StatusStrip("Add an app, otherwise this works nowhere.", symbol: "exclamationmark.triangle.fill", color: .orange)
                }
            }
        }
        .springAnimation(value: filter.mode)
        .springAnimation(value: filter.apps.isEmpty)
    }
}

/// The red minus that removes a row.
struct RemoveButton: View {
    let label: String, action: () -> Void
    init(_ label: String, _ action: @escaping () -> Void) { self.label = label; self.action = action }
    var body: some View {
        Button { Motion.animate(action) } label: {
            Image(systemName: "minus.circle.fill").symbolRenderingMode(.hierarchical).font(.system(size: 15)).contentShape(.circle)
        }
        .buttonStyle(.pressable).foregroundStyle(.red).hoverLift(1.12).help(label).accessibilityLabel(label)
    }
}

private struct RowTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    func body(content: Content) -> some View {
        content.transition(reduce ? .opacity : .asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .scale(scale: 0.92, anchor: .leading).combined(with: .opacity)))
    }
}
private struct Bounce<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let value: V
    func body(content: Content) -> some View {
        if reduce { content } else { content.symbolEffect(.bounce, value: value) }
    }
}
private struct Pulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let active: Bool
    func body(content: Content) -> some View { content.symbolEffect(.pulse, options: .repeating, isActive: active && !reduce) }
}

extension View {
    /// A row of an editable list inside a settings card: a faint inset tile, not glass on glass.
    func insetRow() -> some View {
        padding(.horizontal, 8).padding(.vertical, 5)
            .background(.primary.opacity(0.045), in: .rect(cornerRadius: GlassStyle.control, style: .continuous))
    }
    /// Rows of an editable list slide in and fade out (a plain fade with Reduce Motion). Animate the change with `Motion.animate` or `springAnimation`.
    func listRowTransition() -> some View { modifier(RowTransition()) }
    /// An SF Symbol bounces when `value` changes, for example after a success. Still with Reduce Motion.
    func bounceOn<V: Equatable>(_ value: V) -> some View { modifier(Bounce(value: value)) }
    /// An SF Symbol pulses while `active`, for example while recording or listening. Still with Reduce Motion.
    func pulsing(_ active: Bool) -> some View { modifier(Pulse(active: active)) }
}

extension CodableColor {
    static let red = CodableColor(r: 1, g: 0.231, b: 0.188)
    static let black = CodableColor(r: 0, g: 0, b: 0)
    static let white = CodableColor(r: 1, g: 1, b: 1)
}

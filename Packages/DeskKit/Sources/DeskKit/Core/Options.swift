import AppKit
import SwiftUI
import QoLCore

// Shared building blocks for feature options: colours, sounds, display choice, app rules and compact rows.

/// A colour that can live in a `@Setting`. sRGB components 0...1.
struct RGBA: Codable, Equatable, Hashable, Sendable {
    var r: Double, g: Double, b: Double, a: Double = 1
    init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    /// Sentinel meaning "the system accent colour"; resolved at draw time so that it follows System Settings.
    static let accent = RGBA(-1, -1, -1, 1)
    var isAccent: Bool { r < 0 }
    var color: Color { isAccent ? Color.accentColor.opacity(a) : Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
    var nsColor: NSColor { isAccent ? NSColor.controlAccentColor.withAlphaComponent(a) : NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var cgColor: CGColor { nsColor.cgColor }
    init(_ c: NSColor) {
        let s = c.usingColorSpace(.sRGB) ?? .black
        self.init(Double(s.redComponent), Double(s.greenComponent), Double(s.blueComponent), Double(s.alphaComponent))
    }
    func with(alpha: Double) -> RGBA { var c = self; c.a = alpha; return c }
}

/// Colour row with a "follow the accent colour" switch. Writing through the binding stores the picked colour.
struct ColorRow: View {
    let title: String, detail: String?
    @Binding var value: RGBA
    var allowsAccent = true
    var supportsOpacity = true
    init(_ title: String, detail: String? = nil, value: Binding<RGBA>, allowsAccent: Bool = true, supportsOpacity: Bool = true) {
        self.title = title; self.detail = detail; _value = value; self.allowsAccent = allowsAccent; self.supportsOpacity = supportsOpacity
    }
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 10) {
                if allowsAccent {
                    Toggle("Accent", isOn: Binding(get: { value.isAccent }, set: { on in
                        value = on ? .accent.with(alpha: value.a) : RGBA(NSColor.controlAccentColor).with(alpha: value.a)
                    })).toggleStyle(.checkbox).labelsHidden().help("Follow the system accent colour")
                    Text("Accent").font(.caption).foregroundStyle(.secondary)
                }
                ColorPicker(title, selection: Binding(get: { value.color }, set: { c in
                    value = RGBA(NSColor(c))
                }), supportsOpacity: supportsOpacity).disabled(value.isAccent)
            }
        }
    }
}

/// System sounds a feature may play. `.none` keeps today's silence.
enum SoundChoice: String, CaseIterable, Codable, Identifiable {
    case none, tink, pop, glass, purr, morse, funk, hero, submarine, bottle, frog, ping, basso, blow, sosumi
    var id: String { rawValue }
    var title: String { self == .none ? "None" : rawValue.capitalized }
    @MainActor func play() {
        guard self != .none, !Settings.isTesting else { return }
        NSSound(named: NSSound.Name(title))?.play()
    }
}

struct SoundRow: View {
    let title: String, detail: String?
    @Binding var value: SoundChoice
    init(_ title: String = "Sound", detail: String? = nil, value: Binding<SoundChoice>) { self.title = title; self.detail = detail; _value = value }
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack {
                Picker(title, selection: $value) { ForEach(SoundChoice.allCases) { Text($0.title).tag($0) } }.fixedSize()
                GlassIconButton(value == .none ? "speaker.slash.fill" : "speaker.wave.2.fill", "Play sound") { value.play() }.disabled(value == .none)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
    }
}

/// Which display a panel appears on.
enum DisplayChoice: String, CaseIterable, Codable, Identifiable {
    case mouse, main, primary
    var id: String { rawValue }
    var title: String {
        switch self { case .mouse: "Under the pointer"; case .main: "With the active window"; case .primary: "Primary display" }
    }
    @MainActor var screen: NSScreen? {
        switch self {
        case .mouse: NSScreen.underMouse
        case .main: NSScreen.main ?? NSScreen.underMouse
        case .primary: NSScreen.screens.first
        }
    }
}

/// Where on a display a panel sits.
enum PanelPosition: String, CaseIterable, Codable, Identifiable {
    case center, top, bottom, topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }
    var title: String {
        switch self {
        case .center: "Centre"; case .top: "Top"; case .bottom: "Bottom"
        case .topLeft: "Top left"; case .topRight: "Top right"; case .bottomLeft: "Bottom left"; case .bottomRight: "Bottom right"
        }
    }
    /// Origin (Cocoa, bottom-left) of a panel of `size` inside `visible`, keeping `margin` from the edges.
    func origin(for size: CGSize, in visible: CGRect, margin: CGFloat = 24) -> CGPoint {
        let left = visible.minX + margin, right = visible.maxX - size.width - margin, midX = visible.midX - size.width / 2
        let top = visible.maxY - size.height - margin, bottom = visible.minY + margin, midY = visible.midY - size.height / 2
        let p: CGPoint
        switch self {
        case .center: p = CGPoint(x: midX, y: midY)
        case .top: p = CGPoint(x: midX, y: top)
        case .bottom: p = CGPoint(x: midX, y: bottom)
        case .topLeft: p = CGPoint(x: left, y: top)
        case .topRight: p = CGPoint(x: right, y: top)
        case .bottomLeft: p = CGPoint(x: left, y: bottom)
        case .bottomRight: p = CGPoint(x: right, y: bottom)
        }
        return CGPoint(x: p.x.rounded(), y: p.y.rounded())
    }
}

/// Whether an app list is an exclusion list or the only apps a feature acts on.
enum AppScope: String, CaseIterable, Codable, Identifiable {
    case allExcept, only
    var id: String { rawValue }
    var title: String { self == .allExcept ? "All apps except the list" : "Only the apps in the list" }
    /// With `.only` and an empty list nothing matches.
    func includes(_ bundleID: String?, list: [String]) -> Bool {
        let listed = bundleID.map(list.contains) ?? false
        return self == .allExcept ? !listed : listed
    }
}

/// App list with a scope choice above it.
struct ScopedAppList: View {
    let title: String, footer: String?
    @Binding var scope: AppScope
    @Binding var apps: [String]
    init(_ title: String, scope: Binding<AppScope>, apps: Binding<[String]>, footer: String? = nil) {
        self.title = title; _scope = scope; _apps = apps; self.footer = footer
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsGroup(title) { ScopeRow(scope: $scope) }
            AppListEditor(scope == .allExcept ? "Excluded apps" : "Included apps", apps: $apps,
                          empty: scope == .allExcept ? "No apps excluded" : "No apps yet: nothing is affected", footer: footer)
        }
    }
}

/// "Applies to" as two tabs.
struct ScopeRow: View {
    @Binding var scope: AppScope
    var body: some View {
        TabsRow("Applies to", value: $scope, options: AppScope.allCases, label: \.shortTitle, symbol: { $0 == .allExcept ? "square.stack.3d.up" : "checklist" })
    }
}

extension AppScope {
    /// For tabs, where the full title does not fit.
    var shortTitle: String { self == .allExcept ? "All except these" : "Only these" }
}

/// A few choices as glass tabs whose highlight slides; replaces segmented and short menu pickers.
struct TabsRow<T: Hashable>: View {
    let title: String, detail: String?, options: [T], label: (T) -> String, symbol: ((T) -> String?)?
    @Binding var value: T
    init(_ title: String, detail: String? = nil, value: Binding<T>, options: [T], label: @escaping (T) -> String, symbol: ((T) -> String?)? = nil) {
        self.title = title; self.detail = detail; _value = value; self.options = options; self.label = label; self.symbol = symbol
    }
    var body: some View {
        SettingsRow(title, detail: detail) {
            GlassTabs(selection: $value, items: options.map { ($0, label($0), symbol?($0)) }).fixedSize()
                .accessibilityElement(children: .contain).accessibilityLabel(title)
        }
    }
}

/// Switch row.
struct ToggleRow: View {
    let title: String, detail: String?
    @Binding var isOn: Bool
    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) { self.title = title; self.detail = detail; _isOn = isOn }
    var body: some View { SettingsRow(title, detail: detail) { Toggle(title, isOn: $isOn).toggleStyle(.switch) } }
}

/// Menu picker row over a CaseIterable enum with titles.
struct ChoiceRow<T: Hashable & Identifiable>: View {
    let title: String, detail: String?, options: [T], label: (T) -> String
    @Binding var value: T
    init(_ title: String, detail: String? = nil, value: Binding<T>, options: [T], label: @escaping (T) -> String) {
        self.title = title; self.detail = detail; _value = value; self.options = options; self.label = label
    }
    var body: some View {
        SettingsRow(title, detail: detail) {
            Picker(title, selection: $value) { ForEach(options) { Text(label($0)).tag($0) } }.fixedSize()
        }
    }
}

/// Slider row with a caption underneath.
struct DetailSlider: View {
    let title: String, detail: String?
    @Binding var value: Double
    let range: ClosedRange<Double>, step: Double?, format: (Double) -> String
    init(_ title: String, detail: String? = nil, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil, format: @escaping (Double) -> String) {
        self.title = title; self.detail = detail; _value = value; self.range = range; self.step = step; self.format = format
    }
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack {
                Group {
                    if let step { Slider(value: $value, in: range, step: step) { Text(title) } }
                    else { Slider(value: $value, in: range) { Text(title) } }
                }.frame(width: 180)
                Text(format(value)).monospacedDigit().numericTransition().frame(width: 60, alignment: .trailing)
                    .springAnimation(value: format(value), Motion.snappy)
            }
        }
    }
}

extension Binding where Value == Double {
    /// Lets a slider drive a CGFloat setting.
    static func cg(_ b: Binding<CGFloat>) -> Binding<Double> {
        Binding<Double>(get: { Double(b.wrappedValue) }, set: { b.wrappedValue = CGFloat($0) })
    }
}

/// Feature toasts that the user can silence.
@MainActor enum Notify {
    static func toast(_ on: Bool, _ text: String, icon: String = "checkmark.circle") { if on { Toast.show(text, icon: icon) } }
}

extension NSRunningApplication {
    static func bundleID(_ pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
}

/// A single modifier that must (or need not) be held for something to happen.
enum HoldKey: String, CaseIterable, Codable, Identifiable {
    case none, shift, option, control, command, fn
    var id: String { rawValue }
    var title: String {
        switch self { case .none: "Nothing"; case .shift: "⇧ Shift"; case .option: "⌥ Option"; case .control: "⌃ Control"; case .command: "⌘ Command"; case .fn: "fn" }
    }
    var flag: CGEventFlags {
        switch self {
        case .none: []; case .shift: .maskShift; case .option: .maskAlternate; case .control: .maskControl; case .command: .maskCommand; case .fn: .maskSecondaryFn
        }
    }
    var nsFlag: NSEvent.ModifierFlags {
        switch self { case .none: []; case .shift: .shift; case .option: .option; case .control: .control; case .command: .command; case .fn: .function }
    }
    /// `.none` is always satisfied.
    func isHeld(_ f: CGEventFlags) -> Bool { self == .none || f.contains(flag) }
    func isHeld(_ f: NSEvent.ModifierFlags) -> Bool { self == .none || f.contains(nsFlag) }
}

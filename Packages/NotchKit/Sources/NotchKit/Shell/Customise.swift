import SwiftUI
import AppKit
import QoLCore
import UniformTypeIdentifiers

// Small, shared choices that many features offer, so that every settings page speaks the same language.

/// A colour picked from the notch palette. `automatic` means "whatever the feature used before".
enum Accent: String, Codable, CaseIterable, Identifiable {
    case automatic, white, orange, red, green, blue, purple, yellow, teal, pink
    var id: String { rawValue }
    var title: String { self == .automatic ? "Automatic" : rawValue.capitalized }
    func color(_ fallback: Color) -> Color {
        switch self {
        case .automatic: fallback
        case .white: Ink.primary
        case .orange: Ink.orange
        case .red: Ink.red
        case .green: Ink.green
        case .blue: Ink.blue
        case .purple: Ink.purple
        case .yellow: Ink.yellow
        case .teal: Ink.teal
        case .pink: Ink.pink
        }
    }
}

/// 12 or 24 hour clocks, or whatever macOS is set to.
enum ClockFormat: String, Codable, CaseIterable, Identifiable {
    case system, twelve, twentyFour
    var id: String { rawValue }
    var title: String { switch self { case .system: "System"; case .twelve: "12-hour"; case .twentyFour: "24-hour" } }

    /// The locale with its hour cycle forced, so that other conventions (names of days, digits) stay the user's own.
    func locale(_ base: Locale = .current) -> Locale {
        guard self != .system else { return base }
        var c = Locale.Components(locale: base)
        c.hourCycle = self == .twelve ? .oneToTwelve : .zeroToTwentyThree
        return Locale(components: c)
    }
    /// "15:05", "3:05 PM", optionally with the weekday or seconds.
    func time(_ d: Date, zone: TimeZone = .current, weekday: Bool = false, seconds: Bool = false, base: Locale = .current) -> String {
        var s = Date.FormatStyle.dateTime.hour().minute()
        if seconds { s = s.second() }
        if weekday { s = s.weekday(.abbreviated) }
        s.timeZone = zone; s.locale = locale(base)
        return d.formatted(s)
    }
    /// Just the hour, for hourly forecasts.
    func hour(_ d: Date, zone: TimeZone = .current, base: Locale = .current) -> String {
        var s = Date.FormatStyle.dateTime.hour(); s.timeZone = zone; s.locale = locale(base)
        return d.formatted(s)
    }
}

/// Alerts the user can pick from. Every one of these ships with macOS.
enum SystemSound {
    static let all = ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"]
}

/// Text sizes for small, normal and large variants of a widget.
enum TextScale: String, Codable, CaseIterable, Identifiable {
    case small, regular, large
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var factor: CGFloat { switch self { case .small: 0.86; case .regular: 1; case .large: 1.18 } }
}

/// Typefaces that read well on the black surface.
enum FontDesign: String, Codable, CaseIterable, Identifiable {
    case standard, rounded, serif, monospaced
    var id: String { rawValue }
    var title: String { self == .standard ? "System" : rawValue.capitalized }
    var design: Font.Design { switch self { case .standard: .default; case .rounded: .rounded; case .serif: .serif; case .monospaced: .monospaced } }
}

// MARK: Settings controls

/// A row of colour swatches. The first one stands for the feature's own colour.
struct AccentRow: View {
    let title: String
    var detail: String?
    @Binding var selection: Accent
    /// What `automatic` looks like for this feature.
    var automatic: Color = .gray
    var automaticHelp = "The feature's own colour"
    init(_ title: String, detail: String? = nil, selection: Binding<Accent>, automatic: Color = .gray, automaticHelp: String = "The feature's own colour") {
        self.title = title; self.detail = detail; _selection = selection; self.automatic = automatic; self.automaticHelp = automaticHelp
    }
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 5) {
                ForEach(Accent.allCases) { a in
                    Button { selection = a } label: {
                        Group {
                            if a == .automatic {
                                Circle().fill(AngularGradient(colors: [Ink.orange, Ink.pink, Ink.blue, Ink.green, Ink.orange], center: .center))
                                    .overlay(Circle().fill(automatic).padding(4))
                            } else { Circle().fill(a.color(.white)).overlay(Circle().strokeBorder(.black.opacity(a == .white ? 0.25 : 0), lineWidth: 1)) }
                        }
                        .frame(width: 16, height: 16)
                        .scaleEffect(selection == a ? 1 : 0.88)
                        .padding(2)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: selection == a ? 2 : 0))
                        .contentShape(.circle)
                        .hoverLift(1.12)
                    }
                    .buttonStyle(.plain).help(a == .automatic ? automaticHelp : a.title)
                    .accessibilityLabel(a == .automatic ? "Automatic colour" : a.title).accessibilityAddTraits(selection == a ? .isSelected : [])
                }
            }
            .springAnimation(value: selection, Motion.snappy)
        }
    }
}

/// Picks one of the system alert sounds and plays it on change.
struct SoundRow: View {
    let title: String
    var detail: String?
    @Binding var name: String
    @State private var played = 0
    init(_ title: String, detail: String? = nil, name: Binding<String>) { self.title = title; self.detail = detail; _name = name }
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 6) {
                Picker(title, selection: $name) { ForEach(SystemSound.all, id: \.self) { Text($0).tag($0) } }.fixedSize()
                Button { Chime.play(name); played += 1 } label: { Image(systemName: "play.circle").symbolEffect(.bounce, value: played) }
                    .buttonStyle(.borderless).help("Play").accessibilityLabel("Play \(name)")
            }
        }
    }
}

/// Glass tabs (with a highlight that slides) or a pop-up menu for any small enum.
struct ChoiceRow<T: Hashable & Identifiable>: View {
    let title: String
    var detail: String?
    let options: [T]
    let label: (T) -> String
    @Binding var selection: T
    var segmented = true
    init(_ title: String, detail: String? = nil, _ options: [T], selection: Binding<T>, segmented: Bool = true, label: @escaping (T) -> String) {
        self.title = title; self.detail = detail; self.options = options; _selection = selection; self.segmented = segmented; self.label = label
    }
    var body: some View {
        SettingsRow(title, detail: detail) {
            if segmented { GlassTabs(selection: $selection, items: options.map { ($0, label($0), nil) }).fixedSize().accessibilityLabel(title) }
            else { Picker(title, selection: $selection) { ForEach(options) { Text(label($0)).tag($0) } }.fixedSize() }
        }
    }
}

/// Plain on/off row.
struct SwitchRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) { self.title = title; self.detail = detail; _isOn = isOn }
    var body: some View { SettingsRow(title, detail: detail) { Toggle(title, isOn: $isOn).toggleStyle(.switch) } }
}

/// Whole-number stepper with its value next to it.
struct StepperRow: View {
    let title: String
    var detail: String?
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    var format: (Int) -> String = { "\($0)" }
    init(_ title: String, detail: String? = nil, value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1, format: @escaping (Int) -> String = { "\($0)" }) {
        self.title = title; self.detail = detail; _value = value; self.range = range; self.step = step; self.format = format
    }
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 6) { Text(format(value)).monospacedDigit().counting(value); Stepper(title, value: $value, in: range, step: step).labelsHidden() }
        }
    }
}

// MARK: Drag to reorder

extension View {
    /// Lets a settings row be dragged to a new place. Rows make room live while it moves, with the app spring.
    /// `move(from, to)` puts `from` where `to` is. Buttons (up/down, VoiceOver actions) stay the other way to move.
    func reorderable(_ id: String, dragging: Binding<String?>, move: @escaping (_ from: String, _ to: String) -> Void) -> some View {
        modifier(Reorderable(id: id, dragging: dragging, move: move))
    }
}

private struct Reorderable: ViewModifier {
    let id: String
    @Binding var dragging: String?
    let move: (String, String) -> Void
    func body(content: Content) -> some View {
        content
            .contentShape(.rect)
            // No dimming of the dragged row: a drag that ends outside the list never reports back, and the row
            // would stay dim. macOS draws the dragged picture itself.
            .onDrag {
                dragging = id
                return NSItemProvider(object: id as NSString)
            }
            .onDrop(of: [.text], delegate: Drop(id: id, dragging: $dragging, move: move))
    }
    private struct Drop: DropDelegate {
        let id: String
        @Binding var dragging: String?
        let move: (String, String) -> Void
        func dropEntered(info: DropInfo) {
            guard let d = dragging, d != id else { return }
            Motion.animate { move(d, id) }
        }
        func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
        func performDrop(info: DropInfo) -> Bool { dragging = nil; return true }
        func validateDrop(info: DropInfo) -> Bool { dragging != nil }
    }
}

/// Keeps a value used by a slider in range when the stored one came from an older version.
extension Comparable {
    func clamped(_ r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}

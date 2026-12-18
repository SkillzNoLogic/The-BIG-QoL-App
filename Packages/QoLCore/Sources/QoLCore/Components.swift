import SwiftUI
import AppKit

// Shared, modern building blocks. Every module uses these instead of its own copies, so the app looks and moves the same everywhere.

/// The app's motion: one spring, switched off (or reduced to a fade) when Reduce Motion is on.
public enum Motion {
    public static let spring = Animation.spring(response: 0.38, dampingFraction: 0.82)
    public static let snappy = Animation.spring(response: 0.26, dampingFraction: 0.86)
    public static let gentle = Animation.easeInOut(duration: 0.45)
    /// `spring`, or nil when the user asked for less motion.
    @MainActor public static var current: Animation? { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : spring }
    /// Runs `body` with the app spring, or without animation when Reduce Motion is on.
    @MainActor public static func animate(_ body: () -> Void) { withAnimation(current) { body() } }
}

private struct SpringValue<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let value: V, animation: Animation
    func body(content: Content) -> some View { content.animation(reduce ? nil : animation, value: value) }
}

private struct HoverLift: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var hover = false
    let scale: CGFloat
    func body(content: Content) -> some View {
        content
            .scaleEffect(hover && !reduce ? scale : 1)
            .brightness(hover ? 0.02 : 0)
            .animation(Motion.snappy, value: hover)
            .onHover { hover = $0 }
    }
}

private struct PressDown: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(Motion.snappy, value: configuration.isPressed)
    }
}

public extension View {
    /// Animates changes of `value` with the app spring (a short fade with Reduce Motion).
    func springAnimation<V: Equatable>(value: V, _ animation: Animation = Motion.spring) -> some View { modifier(SpringValue(value: value, animation: animation)) }
    /// Cards and tiles lift a little under the pointer.
    func hoverLift(_ scale: CGFloat = 1.015) -> some View { modifier(HoverLift(scale: scale)) }
    /// Numbers count rather than jump when they change.
    func numericTransition() -> some View { contentTransition(.numericText()) }
}

public extension ButtonStyle where Self == PlainPressStyle {
    /// A plain button that dips when pressed; for cards and tiles that act as buttons.
    static var pressable: PlainPressStyle { PlainPressStyle() }
}
public struct PlainPressStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View { PressDown().makeBody(configuration: configuration) }
}

/// A rounded search field on glass.
public struct GlassSearchField: View {
    @Binding var text: String
    let prompt: String, large: Bool
    var focus: FocusState<Bool>.Binding?
    @FocusState private var ownFocus: Bool
    private var focused: Bool { focus?.wrappedValue ?? ownFocus }
    /// `large` gives the launcher-sized field. Pass `focus` to focus it from outside (e.g. when a window opens).
    public init(_ prompt: String = "Search", text: Binding<String>, large: Bool = false, focus: FocusState<Bool>.Binding? = nil) {
        self.prompt = prompt; _text = text; self.large = large; self.focus = focus
    }
    public var body: some View {
        HStack(spacing: large ? 10 : 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(large ? .title2 : .body)
            field.textFieldStyle(.plain).font(large ? .title2 : .body)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain).transition(.scale.combined(with: .opacity)).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, large ? 16 : 11).padding(.vertical, large ? 11 : 7)
        .glassSurface(Capsule())
        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(focused && !large ? 0.6 : 0), lineWidth: 1.5))
        .springAnimation(value: text.isEmpty)
        .springAnimation(value: focused)
    }
    @ViewBuilder private var field: some View {
        if let focus { TextField(prompt, text: $text).focused(focus) } else { TextField(prompt, text: $text).focused($ownFocus) }
    }
}

/// A small tinted capsule label (status, counts, "Beta").
public struct GlassBadge: View {
    let text: String, color: Color, icon: String?
    public init(_ text: String, color: Color = .secondary, icon: String? = nil) { self.text = text; self.color = color; self.icon = icon }
    public var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).imageScale(.small) }
            Text(text)
        }
        .font(.caption2.weight(.semibold)).foregroundStyle(color)
        .padding(.horizontal, 7).padding(.vertical, 2.5)
        .background(color.opacity(0.14), in: .capsule)
        .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.5))
        .fixedSize()
    }
}

/// An icon tile with a big value and a caption, on a glass card. Values animate as they change.
public struct SummaryTile: View {
    let title: String, value: String, symbol: String, color: Color, detail: String?
    public init(_ title: String, value: String, symbol: String, color: Color, detail: String? = nil) { self.title = title; self.value = value; self.symbol = symbol; self.color = color; self.detail = detail }
    public var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol, color: color, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().numericTransition()
                Text(title).font(.caption).foregroundStyle(.secondary)
                if let detail { Text(detail).font(.caption2).foregroundStyle(.tertiary) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .glassCard(radius: 16)
        .springAnimation(value: value)
    }
}

/// A one-line status message on a glass strip, with an optional trailing control.
public struct StatusStrip<Trailing: View>: View {
    let text: String, symbol: String, color: Color, busy: Bool, trailing: Trailing
    public init(_ text: String, symbol: String = "info.circle", color: Color = .secondary, busy: Bool = false, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.text = text; self.symbol = symbol; self.color = color; self.busy = busy; self.trailing = trailing()
    }
    public var body: some View {
        HStack(spacing: 10) {
            if busy { ProgressView().controlSize(.small) } else { Image(systemName: symbol).foregroundStyle(color).symbolRenderingMode(.hierarchical) }
            Text(text).font(.callout).lineLimit(2)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassCard(radius: 14, tint: busy ? nil : color.opacity(color == .secondary ? 0 : 0.2))
        .streamIn()
    }
}

/// Capsule tabs with a highlight that slides between them; replaces segmented pickers.
public struct GlassTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let items: [(value: Value, title: String, symbol: String?)]
    let fill: Bool, tint: Color?
    @Namespace private var ns
    /// `fill` gives every tab the same width across the available space; `tint` colours the selected tab.
    public init(selection: Binding<Value>, items: [(Value, String, String?)], fill: Bool = false, tint: Color? = nil) {
        _selection = selection; self.items = items.map { (value: $0.0, title: $0.1, symbol: $0.2) }; self.fill = fill; self.tint = tint
    }
    public var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { item in
                // (accessibility: each tab is a button with its title, and the chosen one is marked selected)
                let on = item.value == selection
                Button { Motion.animate { selection = item.value } } label: {
                    HStack(spacing: 5) {
                        if let s = item.symbol { Image(systemName: s).imageScale(.small) }
                        Text(item.title).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .font(.callout.weight(on ? .semibold : .regular))
                    .foregroundStyle(on ? (tint == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white)) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .frame(maxWidth: fill ? .infinity : nil)
                    .background {
                        if on {
                            Capsule().fill(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(Color.primary.opacity(0.13)))
                                .shadow(color: .black.opacity(0.12), radius: 3, y: 1).matchedGeometryEffect(id: "tab", in: ns)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .glassSurface(Capsule())
    }
}

/// A short floating text pill (measurements, hints, levels).
public struct GlassPill: View {
    let text: String, symbol: String?
    public init(_ text: String, symbol: String? = nil) { self.text = text; self.symbol = symbol }
    public var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol) }
            Text(text).monospacedDigit().numericTransition()
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .glassSurface(Capsule())
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }
}

/// A section title with an optional icon and trailing accessory, used above groups of cards.
public struct SectionHeader<Trailing: View>: View {
    let title: String, symbol: String?, trailing: Trailing
    public init(_ title: String, symbol: String? = nil, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) { self.title = title; self.symbol = symbol; self.trailing = trailing() }
    public var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) }
            Text(title).font(.title3.weight(.semibold))
            Spacer()
            trailing
        }.padding(.horizontal, 4)
    }
}

/// An empty or "nothing here yet" state with an icon, a line of text and an optional action.
public struct EmptyStateView: View {
    let title: String, message: String?, symbol: String, action: (title: String, run: () -> Void)?
    public init(_ title: String, message: String? = nil, symbol: String = "sparkles", action: (String, () -> Void)? = nil) {
        self.title = title; self.message = message; self.symbol = symbol; self.action = action.map { (title: $0.0, run: $0.1) }
    }
    public var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(.secondary).symbolRenderingMode(.hierarchical)
            Text(title).font(.headline)
            if let message { Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            if let action { Button(action.title, action: action.run).glassButtonStyle(prominent: true).padding(.top, 4) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(28)
    }
}

/// A number with a stepper beside it. Use instead of a bare `Stepper` inside `SettingsRow`, which hides control labels.
public struct ValueStepper<V: Strideable>: View {
    let text: String; @Binding var value: V; let range: ClosedRange<V>; let step: V.Stride
    public init(_ text: String, value: Binding<V>, in range: ClosedRange<V>, step: V.Stride = 1) { self.text = text; _value = value; self.range = range; self.step = step }
    public var body: some View {
        HStack(spacing: 6) {
            Text(text).monospacedDigit().numericTransition().foregroundStyle(.secondary)
            Stepper(text, value: $value, in: range, step: step).labelsHidden()
        }
        .springAnimation(value: text, Motion.snappy)
    }
}

/// The red minus that removes an entry from a list.
public struct RemoveButton: View {
    let help: String, action: () -> Void
    public init(_ help: String = "Remove", action: @escaping () -> Void) { self.help = help; self.action = action }
    public var body: some View {
        Button(action: action) { Image(systemName: "minus.circle.fill").symbolRenderingMode(.hierarchical).foregroundStyle(.red).imageScale(.large) }
            .buttonStyle(.pressable).help(help).accessibilityLabel(help)
    }
}

/// A keyboard shortcut hint like "⌘K Actions", on glass.
public struct KeyHint: View {
    let keys: String, label: String?
    public init(_ keys: String, _ label: String? = nil) { self.keys = keys; self.label = label }
    public var body: some View {
        HStack(spacing: 5) {
            Text(keys).font(.caption.monospaced().weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2).glassSurface(RoundedRectangle(cornerRadius: 6, style: .continuous))
            if let label { Text(label).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

private struct StreamInTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    func body(content: Content) -> some View {
        content.transition(reduce ? .opacity : .asymmetric(insertion: .opacity.combined(with: .move(edge: .top)).combined(with: .scale(scale: 0.98, anchor: .top)),
                                                           removal: .opacity.combined(with: .scale(scale: 0.96))))
    }
}

private struct BounceOnce: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var trigger = 0
    func body(content: Content) -> some View {
        content.symbolEffect(.bounce, options: reduce ? .nonRepeating.speed(100) : .nonRepeating, value: trigger)
            .onAppear { if !reduce { trigger += 1 } }
    }
}

public extension View {
    /// Rows slide in and fade; just fade with Reduce Motion.
    func streamIn() -> some View { modifier(StreamInTransition()) }
    /// An SF Symbol bounces once when it appears (not with Reduce Motion).
    func bounceOnAppear() -> some View { modifier(BounceOnce()) }
}

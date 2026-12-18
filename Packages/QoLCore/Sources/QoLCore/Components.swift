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
    func body(content: Content) -> some View { content.animation(reduce ? .easeOut(duration: 0.15) : animation, value: value) }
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
    let prompt: String
    @FocusState private var focused: Bool
    public init(_ prompt: String = "Search", text: Binding<String>) { self.prompt = prompt; _text = text }
    public var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain).focused($focused)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain).transition(.scale.combined(with: .opacity)).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .glassSurface(Capsule())
        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(focused ? 0.6 : 0), lineWidth: 1.5))
        .springAnimation(value: text.isEmpty)
        .springAnimation(value: focused)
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
    let title: String, value: String, symbol: String, color: Color
    public init(_ title: String, value: String, symbol: String, color: Color) { self.title = title; self.value = value; self.symbol = symbol; self.color = color }
    public var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol, color: color, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().numericTransition()
                Text(title).font(.caption).foregroundStyle(.secondary)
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
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Capsule tabs with a highlight that slides between them; replaces segmented pickers.
public struct GlassTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let items: [(value: Value, title: String, symbol: String?)]
    @Namespace private var ns
    public init(selection: Binding<Value>, items: [(Value, String, String?)]) {
        _selection = selection; self.items = items.map { (value: $0.0, title: $0.1, symbol: $0.2) }
    }
    public var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { item in
                let on = item.value == selection
                Button { Motion.animate { selection = item.value } } label: {
                    HStack(spacing: 5) {
                        if let s = item.symbol { Image(systemName: s).imageScale(.small) }
                        Text(item.title).lineLimit(1)
                    }
                    .font(.callout.weight(on ? .semibold : .regular))
                    .foregroundStyle(on ? .primary : .secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background {
                        if on { Capsule().fill(.background.opacity(0.75)).shadow(color: .black.opacity(0.12), radius: 3, y: 1).matchedGeometryEffect(id: "tab", in: ns) }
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
        .frame(maxWidth: .infinity).padding(28)
    }
}

import SwiftUI
import AppKit
import QoLCore

/// The look shared by everything drawn on the black surface.
enum Ink {
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.62)
    static let tertiary = Color.white.opacity(0.40)
    static let card = Color.white.opacity(0.075)
    static let cardHover = Color.white.opacity(0.11)
    static let hairline = Color.white.opacity(0.09)
    /// Opaque stand-in for glass when Reduce Transparency is on.
    static let solidCard = Color(white: 0.15)

    static let orange = Color(red: 1.00, green: 0.62, blue: 0.26)
    static let red = Color(red: 1.00, green: 0.40, blue: 0.38)
    static let green = Color(red: 0.36, green: 0.86, blue: 0.52)
    static let blue = Color(red: 0.42, green: 0.69, blue: 1.00)
    static let purple = Color(red: 0.74, green: 0.60, blue: 1.00)
    static let yellow = Color(red: 1.00, green: 0.84, blue: 0.36)
    static let teal = Color(red: 0.38, green: 0.85, blue: 0.85)
    static let pink = Color(red: 1.00, green: 0.52, blue: 0.72)
}

extension View {
    func notchTitle() -> some View { font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.primary) }
    func notchBody() -> some View { font(.system(size: 12)).foregroundStyle(Ink.primary) }
    func notchCaption() -> some View { font(.system(size: 11)).foregroundStyle(Ink.secondary) }
    /// Big figures: clocks, temperatures, countdowns. Digits roll when the change is animated.
    func notchNumber(_ size: CGFloat = 26) -> some View {
        font(.system(size: size, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(Ink.primary).numericTransition()
    }
    /// Figures that count to their new value instead of jumping (a short fade with Reduce Motion).
    func counting<V: Equatable>(_ value: V) -> some View { numericTransition().springAnimation(value: value, Motion.snappy) }
    /// A glass tile (Liquid Glass on macOS 26+, frosted before, a solid fill with Reduce Transparency).
    func notchCard(_ radius: CGFloat = 14, tint: Color? = nil, interactive: Bool = false) -> some View {
        notchGlass(RoundedRectangle(cornerRadius: radius, style: .continuous), tint: tint, interactive: interactive)
    }
    /// Glass in any shape, drawn behind the view.
    func notchGlass<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(NotchGlass(shape: shape, tint: tint, interactive: interactive))
    }
}

extension GlassStyle {
    /// Whether system Liquid Glass is drawn: macOS 26 and later, unless the render tests asked for the frosted
    /// macOS 15 look (off-screen snapshots cannot capture real glass).
    static var isLiquid: Bool {
        if #available(macOS 26, *) { return !forceFallback }
        return false
    }
}

/// Chrome for NotchKit's own floating windows (basket, floating player): glass over the desktop, dark enough for
/// white text. Solid with Reduce Transparency, or when `translucent` is off.
struct NotchPanelBackground: View {
    var radius: CGFloat
    var translucent = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if !translucent || reduceTransparency {
            shape.fill(Color(white: 0.09)).overlay(shape.strokeBorder(.white.opacity(0.12)))
        } else if GlassStyle.isLiquid {
            Color.clear.glassSurface(shape, tint: .black.opacity(0.32))
        } else {
            ZStack { BlurView(); Color.black.opacity(0.35) }.clipShape(shape).overlay(shape.strokeBorder(.white.opacity(0.14)))
        }
    }
}

/// The one place the notch decides how glass looks, so every tile, button and banner agrees.
struct NotchGlass<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color?
    var interactive = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background { ZStack { shape.fill(Ink.solidCard); if let tint { shape.fill(tint) } } }
        } else if GlassStyle.isLiquid {
            content.glassSurface(shape, tint: tint, interactive: interactive && !reduceMotion)
        } else {
            // The frosted look of `glassSurface` before macOS 26. Material over the black notch is nearly black
            // on its own, so a faint fill keeps tiles visible.
            content.background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Ink.card)
                    if let tint { shape.fill(tint) }
                    shape.stroke(LinearGradient(colors: [.white.opacity(0.2), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 0.6)
                }
            }
        }
    }
}

/// Round icon button; every one carries a spoken label and a tooltip.
struct GlyphButton: View {
    let icon: String, label: String
    var size: CGFloat = 26
    var tint: Color = Ink.primary
    var filled = true
    let action: () -> Void
    @State private var hover = false
    init(_ icon: String, _ label: String, size: CGFloat = 26, tint: Color = Ink.primary, filled: Bool = true, action: @escaping () -> Void) {
        self.icon = icon; self.label = label; self.size = size; self.tint = tint; self.filled = filled; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(tint)
                // Play becomes pause, edit becomes done: the glyph morphs instead of swapping.
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size, height: size)
                .background { if filled || hover { Color.clear.notchGlass(Circle(), tint: hover ? .white.opacity(0.12) : nil, interactive: true).transition(.opacity) } }
                .contentShape(.circle)
        }
        .buttonStyle(PressStyle()).onHover { hover = $0 }.springAnimation(value: hover, Motion.snappy).springAnimation(value: icon, Motion.snappy)
        .help(label).accessibilityLabel(label)
    }
}

/// Small glyphs dip deeper than QoLCore's `.pressable` cards, so a press on a 20 pt button still reads.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.9 : 1).opacity(configuration.isPressed ? 0.8 : 1)
            .animation(Motion.snappy, value: configuration.isPressed)
    }
}

/// Text button on the black surface.
struct PillButtonStyle: ButtonStyle {
    var tint: Color = .white
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
            .padding(.horizontal, 11).padding(.vertical, 5.5)
            .foregroundStyle(prominent ? Color.black : tint)
            .notchGlass(Capsule(), tint: prominent ? tint.opacity(0.9) : (tint == .white ? nil : tint.opacity(0.22)), interactive: true)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(Motion.snappy, value: configuration.isPressed)
            .contentShape(.capsule)
    }
}

/// Progress ring. It draws itself in when it appears and glides to each new value.
struct Ring: View {
    var progress: Double
    var color: Color
    var width: CGFloat = 5
    @State private var shown = false
    var body: some View {
        let p = min(1, max(0.001, progress))
        ZStack {
            Circle().stroke(color.opacity(0.2), lineWidth: width)
            Circle().trim(from: 0, to: shown ? p : 0.001).stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round)).rotationEffect(.degrees(-90))
        }
        .padding(width / 2)
        .springAnimation(value: p)
        .springAnimation(value: shown)
        .onAppear { shown = true }
    }
}

/// Thin level bar, optionally draggable.
struct LevelBar: View {
    var value: Double
    var color: Color = .white
    var height: CGFloat = 5
    var label = "Level"
    var onChange: ((Double, _ final: Bool) -> Void)?
    @State private var hover = false
    @State private var dragging = false
    var body: some View {
        GeometryReader { g in
            let v = min(1, max(0, value))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.18))
                Capsule().fill(color).frame(width: v == 0 ? 0 : max(height, g.size.width * v))
                    // Glides to new values; follows the pointer exactly while dragged.
                    .animation(dragging ? nil : Motion.snappy, value: v)
            }
            .frame(height: hover && onChange != nil ? height + 2 : height).frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { dragging = true; onChange?(min(1, max(0, $0.location.x / g.size.width)), false) }
                .onEnded { dragging = false; onChange?(min(1, max(0, $0.location.x / g.size.width)), true) }, isEnabled: onChange != nil)
        }
        .frame(height: max(height + 2, 12)).onHover { hover = $0 }.springAnimation(value: hover, Motion.snappy)
        .accessibilityElement().accessibilityLabel(label).accessibilityValue("\(Int(min(1, max(0, value)) * 100)) percent")
        .accessibilityAdjustableAction { d in
            guard let onChange else { return }
            onChange(min(1, max(0, value + (d == .increment ? 0.05 : -0.05))), true)
        }
    }
}

/// QoLCore's `EmptyStateView`, fitted to the notch: its outer padding (28 pt) is taken back because tiles are only
/// 96 pt tall inside, and the glyph is scaled to the space it gets.
struct EmptyHint: View {
    let icon: String, title: String
    var detail = ""
    var body: some View {
        EmptyStateView(title, message: detail.isEmpty ? nil : detail, symbol: icon)
            .padding(-EmptyHint.corePadding)
            .frame(maxWidth: 340)
            .foregroundStyle(Ink.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }
    /// The padding `EmptyStateView` puts around itself.
    static let corePadding: CGFloat = 28
}

/// Text field matching the cards.
struct NotchField: View {
    let prompt: String
    @Binding var text: String
    var icon: String?
    var onSubmit: () -> Void
    init(_ prompt: String, text: Binding<String>, icon: String? = nil, onSubmit: @escaping () -> Void) {
        self.prompt = prompt; _text = text; self.icon = icon; self.onSubmit = onSubmit
    }
    var body: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.tertiary) }
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(Ink.tertiary)).textFieldStyle(.plain).font(.system(size: 12)).onSubmit(onSubmit)
        }.padding(.horizontal, 10).frame(height: 28).notchCard(9)
    }
}

extension Double {
    /// 65 → "1:05", 3700 → "1:01:40"
    var clock: String {
        guard isFinite else { return "0:00" }
        let s = Int(max(0, self).rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Redraws small settings pages when their feature changes.
struct Observing<F: Feature, V: View>: View {
    @ObservedObject var f: F
    @ViewBuilder var content: (F) -> V
    init(_ f: F, @ViewBuilder content: @escaping (F) -> V) { self.f = f; self.content = content }
    var body: some View { content(f) }
}

import SwiftUI
import QoLCore

/// The look shared by everything drawn on the black surface.
enum Ink {
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.62)
    static let tertiary = Color.white.opacity(0.40)
    static let card = Color.white.opacity(0.075)
    static let cardHover = Color.white.opacity(0.11)
    static let hairline = Color.white.opacity(0.09)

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
    /// Big figures: clocks, temperatures, countdowns.
    func notchNumber(_ size: CGFloat = 26) -> some View {
        font(.system(size: size, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(Ink.primary)
    }
    func notchCard(_ radius: CGFloat = 14) -> some View {
        background(Ink.card, in: .rect(cornerRadius: radius, style: .continuous))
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
                .frame(width: size, height: size)
                .background(filled || hover ? (hover ? Color.white.opacity(0.18) : Ink.card) : .clear, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(PressStyle()).onHover { hover = $0 }.help(label).accessibilityLabel(label)
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.92 : 1).opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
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
            .background(prominent ? tint : tint.opacity(0.16), in: .capsule)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
    }
}

struct Ring: View {
    var progress: Double
    var color: Color
    var width: CGFloat = 5
    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.2), lineWidth: width)
            Circle().trim(from: 0, to: min(1, max(0.001, progress))).stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round)).rotationEffect(.degrees(-90))
        }.padding(width / 2)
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
    var body: some View {
        GeometryReader { g in
            let v = min(1, max(0, value))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.18))
                Capsule().fill(color).frame(width: v == 0 ? 0 : max(height, g.size.width * v))
            }
            .frame(height: hover && onChange != nil ? height + 2 : height).frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { onChange?(min(1, max(0, $0.location.x / g.size.width)), false) }
                .onEnded { onChange?(min(1, max(0, $0.location.x / g.size.width)), true) }, isEnabled: onChange != nil)
        }
        .frame(height: max(height + 2, 12)).onHover { hover = $0 }
        .accessibilityElement().accessibilityLabel(label).accessibilityValue("\(Int(min(1, max(0, value)) * 100)) percent")
        .accessibilityAdjustableAction { d in
            guard let onChange else { return }
            onChange(min(1, max(0, value + (d == .increment ? 0.05 : -0.05))), true)
        }
    }
}

struct EmptyHint: View {
    let icon: String, title: String
    var detail = ""
    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 22, weight: .regular)).foregroundStyle(Ink.tertiary).padding(.bottom, 2)
            Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Ink.secondary)
            if !detail.isEmpty { Text(detail).font(.system(size: 11)).foregroundStyle(Ink.tertiary).multilineTextAlignment(.center).frame(maxWidth: 320) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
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

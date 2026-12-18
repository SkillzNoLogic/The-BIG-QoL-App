import SwiftUI
import AppKit

// One design language for the whole app: Liquid Glass on macOS 26 and later, frosted material on macOS 15.
// Use these instead of hand-made backgrounds so every window, panel and page looks the same.

public enum GlassStyle {
    /// Corner radii used across the app (continuous corners).
    public static let card: CGFloat = 18
    public static let panel: CGFloat = 26
    public static let control: CGFloat = 12
    /// Tests set this to draw the macOS 15 fallback, because offscreen snapshots cannot capture real Liquid Glass.
    nonisolated(unsafe) public static var forceFallback = false
}

public extension View {
    /// A glass surface in `shape`. `tint` colours the glass lightly; `interactive` makes it react to the pointer on macOS 26+.
    @ViewBuilder func glassSurface<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26, *), !GlassStyle.forceFallback {
            self.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            self.background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint { shape.fill(tint.opacity(0.18)) }
                    shape.stroke(.white.opacity(0.14), lineWidth: 0.6).padding(0.3)
                }
            }
        }
    }
    /// Rounded-rectangle glass with the standard card radius.
    func glassCard(radius: CGFloat = GlassStyle.card, tint: Color? = nil, interactive: Bool = false) -> some View {
        glassSurface(RoundedRectangle(cornerRadius: radius, style: .continuous), tint: tint, interactive: interactive)
    }
    /// Glass buttons: `.glass` / `.glassProminent` on macOS 26+, bordered styles before.
    @ViewBuilder func glassButtonStyle(prominent: Bool = false) -> some View {
        if #available(macOS 26, *), !GlassStyle.forceFallback {
            if prominent { self.buttonStyle(.glassProminent) } else { self.buttonStyle(.glass) }
        } else {
            if prominent { self.buttonStyle(.borderedProminent) } else { self.buttonStyle(.bordered) }
        }
    }
    /// Lets glass shapes inside blend and morph together on macOS 26+.
    @ViewBuilder func glassGroup(spacing: CGFloat = 12) -> some View {
        if #available(macOS 26, *), !GlassStyle.forceFallback { GlassEffectContainer(spacing: spacing) { self } } else { self }
    }
}

/// The chrome for floating panels (launcher, switchers, HUDs, pop-ups): glass, generous corners, soft shadow.
public struct GlassPanel<Content: View>: View {
    let radius: CGFloat, padding: CGFloat, tint: Color?, shadow: Bool, content: Content
    /// Pass `shadow: false` when the panel fills its window exactly: the window then draws the shadow, which isn't clipped.
    public init(radius: CGFloat = GlassStyle.panel, padding: CGFloat = 14, tint: Color? = nil, shadow: Bool = true, @ViewBuilder content: () -> Content) {
        self.radius = radius; self.padding = padding; self.tint = tint; self.shadow = shadow; self.content = content()
    }
    public var body: some View {
        content
            .padding(padding)
            .glassCard(radius: radius, tint: tint)
            .shadow(color: .black.opacity(shadow ? 0.22 : 0), radius: 24, y: 10)
    }
}

/// A coloured rounded square with a white SF Symbol, like the icons in System Settings.
public struct IconTile: View {
    let symbol: String, color: Color, size: CGFloat, shadow: Bool
    /// `shadow: false` for small tiles in dense lists, where a glow reads as blur.
    public init(_ symbol: String, color: Color, size: CGFloat = 28, shadow: Bool = true) { self.symbol = symbol; self.color = color; self.size = size; self.shadow = shadow }
    public var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(LinearGradient(colors: [color.mix(with: .white, by: 0.18), color.mix(with: .black, by: 0.12)], startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
            .overlay { Image(systemName: symbol).resizable().scaledToFit().fontWeight(.semibold).frame(width: size * 0.58, height: size * 0.58).foregroundStyle(.white).symbolRenderingMode(.hierarchical) }
            .frame(width: size, height: size)
            .shadow(color: color.opacity(shadow ? 0.35 : 0), radius: size * 0.12, y: size * 0.05)
            .accessibilityHidden(true)
    }
}

/// A soft, slowly drifting colour field for window backgrounds, so glass has something to refract.
public struct AmbientBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var active
    let colors: [Color]
    /// Only drift while the window is in front; inactive windows keep a still picture.
    private var visible: Bool { active != .inactive }
    public init(colors: [Color] = [.indigo, .blue, .purple, .teal]) { self.colors = colors }
    public var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 4, paused: reduceMotion || !visible)) { t in
            let s = reduceMotion ? 0 : t.date.timeIntervalSinceReferenceDate / 14
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(scheme == .dark ? Color(white: 0.07) : Color(white: 0.96)))
                for (i, c) in colors.enumerated() {
                    let a = s + Double(i) * 1.7
                    let p = CGPoint(x: size.width * (0.5 + 0.38 * cos(a * 0.9 + Double(i))), y: size.height * (0.5 + 0.38 * sin(a * 0.7 + Double(i) * 2)))
                    let r = max(size.width, size.height) * 0.55
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                             with: .radialGradient(Gradient(colors: [c.opacity(scheme == .dark ? 0.32 : 0.22), c.opacity(0)]), center: p, startRadius: 0, endRadius: r))
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

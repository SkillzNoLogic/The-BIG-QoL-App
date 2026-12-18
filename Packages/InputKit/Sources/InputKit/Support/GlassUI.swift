import SwiftUI
import AppKit
import QoLCore

// InputKit's small additions to the QoLCore glass design language: motion, toolbar selection, and HUD labels.

/// The spring used for InputKit's panels. Views use `springAnimation(value:)`, which drops it with Reduce Motion.
enum Motion {
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    /// For AppKit and Core Animation code that cannot read the SwiftUI environment.
    @MainActor static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

private struct SpringOnChange<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let value: V
    func body(content: Content) -> some View { content.animation(reduce ? nil : Motion.spring, value: value) }
}

extension View {
    /// Animates changes of `value` with the standard spring, or not at all with Reduce Motion.
    func springAnimation<V: Equatable>(value: V) -> some View { modifier(SpringOnChange(value: value)) }
    /// A glass toolbar: the content in a capsule of glass whose items can blend together.
    func glassToolbar(padding: CGFloat = 5, tint: Color? = nil) -> some View {
        self.padding(padding).glassSurface(Capsule(), tint: tint).glassGroup(spacing: 8)
    }
    /// The chosen item of a glass toolbar: an accent shape that slides between items (give every item the same namespace).
    /// The caller sets the foreground: white on the chosen item.
    func toolbarSelection(_ on: Bool, in ns: Namespace.ID, radius: CGFloat) -> some View {
        self.background {
            if on {
                RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color.accentColor.gradient)
                    .matchedGeometryEffect(id: "toolbar-selection", in: ns)
                    .shadow(color: Color.accentColor.opacity(0.35), radius: 4, y: 1)
            }
        }
    }
}

/// Short text on a dark glass capsule, readable over any wallpaper or picture. Used by overlays for hints and measurements.
struct HUDPill: View {
    var text: String
    var icon: String?
    var body: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).symbolRenderingMode(.hierarchical).accessibilityHidden(true) }
            Text(text).lineLimit(1)
        }
        .font(.system(size: 13, weight: .medium).monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .glassSurface(Capsule(), tint: Color.black.opacity(0.32))
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }
}

/// A `HUDPill` placed inside an AppKit overlay view. It never takes clicks, so the overlay underneath keeps them.
final class PillHost: NSHostingView<HUDPill> {
    required init(rootView: HUDPill) { super.init(rootView: rootView); sizingOptions = []; isHidden = true }
    convenience init() { self.init(rootView: HUDPill(text: "")) }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// Shows `text` centred on `p` (in the superview's coordinates), kept inside `bounds`.
    func show(_ text: String, icon: String? = nil, at p: CGPoint, in bounds: CGRect) {
        if rootView.text != text || rootView.icon != icon { rootView = HUDPill(text: text, icon: icon) }
        let z = fittingSize
        var r = CGRect(x: p.x - z.width / 2, y: p.y - z.height / 2, width: z.width, height: z.height)
        r.origin.x = min(max(r.minX, bounds.minX + 4), bounds.maxX - r.width - 4)
        r.origin.y = min(max(r.minY, bounds.minY + 4), bounds.maxY - r.height - 4)
        if frame != r { frame = r.integral }
        isHidden = false
    }
    func hide() { isHidden = true }
}

/// A click-through window with one `HUDPill`, for overlays drawn with Core Animation (which cannot host SwiftUI).
@MainActor final class HUDPanel {
    final class Model: ObservableObject { @Published var text = ""; @Published var icon: String? }
    private struct Label: View {
        @ObservedObject var model: Model
        var body: some View {
            ZStack { if !model.text.isEmpty { HUDPill(text: model.text, icon: model.icon).transition(.scale(scale: 0.9).combined(with: .opacity)) } }
                .springAnimation(value: model.text.isEmpty)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    static let size = CGSize(width: 720, height: 60)
    private let model = Model()
    private let panel: FloatingPanel
    init(level: NSWindow.Level = .screenSaver) {
        let m = model
        panel = FloatingPanel(size: Self.size, level: level, clickThrough: true) { Label(model: m) }
    }
    /// Shows the pill centred on `center` (global Cocoa coordinates); an empty text hides it.
    func show(_ text: String, icon: String? = nil, center: CGPoint) {
        model.text = text; model.icon = icon
        panel.setFrameOrigin(CGPoint(x: center.x - Self.size.width / 2, y: center.y - Self.size.height / 2))
        if !Settings.isTesting, !panel.isVisible { panel.orderFrontRegardless() }
    }
    func close() { panel.orderOut(nil) }
}

import SwiftUI
import AppKit
import QoLCore

// Hosts QoLCore's `GlassPill` in the AppKit and Core Animation overlays of this module (selection, ruler, mouse gestures).
// Only the hosting lives here; the pill itself, the motion and the glass come from QoLCore.

/// A `GlassPill` on dark glass, so it reads over any wallpaper or picture.
struct OverlayPill: View {
    var text: String
    var icon: String?
    var body: some View { GlassPill(text, symbol: icon).lineLimit(1).environment(\.colorScheme, .dark).fixedSize() }
}

/// An `OverlayPill` placed inside an AppKit overlay view. It never takes clicks, so the overlay underneath keeps them.
final class PillHost: NSHostingView<OverlayPill> {
    required init(rootView: OverlayPill) { super.init(rootView: rootView); sizingOptions = []; isHidden = true }
    convenience init() { self.init(rootView: OverlayPill(text: "")) }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// Shows `text` centred on `p` (in the superview's coordinates), kept inside `bounds`.
    func show(_ text: String, icon: String? = nil, at p: CGPoint, in bounds: CGRect) {
        if rootView.text != text || rootView.icon != icon { rootView = OverlayPill(text: text, icon: icon) }
        let z = fittingSize
        var r = CGRect(x: p.x - z.width / 2, y: p.y - z.height / 2, width: z.width, height: z.height)
        r.origin.x = min(max(r.minX, bounds.minX + 4), bounds.maxX - r.width - 4)
        r.origin.y = min(max(r.minY, bounds.minY + 4), bounds.maxY - r.height - 4)
        if frame != r { frame = r.integral }
        isHidden = false
    }
    func hide() { isHidden = true }
}

/// A click-through window with one `OverlayPill`, for overlays drawn with Core Animation (which cannot host SwiftUI).
@MainActor final class HUDPanel {
    final class Model: ObservableObject { @Published var text = ""; @Published var icon: String? }
    private struct Label: View {
        @ObservedObject var model: Model
        var body: some View {
            ZStack { if !model.text.isEmpty { OverlayPill(text: model.text, icon: model.icon).transition(.scale(scale: 0.9).combined(with: .opacity)) } }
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

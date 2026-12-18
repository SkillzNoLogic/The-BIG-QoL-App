import AppKit
import QoLCore

struct RGB: Equatable { var r = 1.0, g = 1.0, b = 1.0
    static func * (a: RGB, b: RGB) -> RGB { RGB(r: a.r * b.r, g: a.g * b.g, b: a.b * b.b) }
    static func * (a: RGB, k: Double) -> RGB { RGB(r: a.r * k, g: a.g * k, b: a.b * k) }
    /// Part of the way from neutral to `self`: 0 is neutral, 1 is `self`.
    func strength(_ s: Double) -> RGB {
        let k = min(max(s, 0), 1)
        return RGB(r: 1 + (r - 1) * k, g: 1 + (g - 1) * k, b: 1 + (b - 1) * k)
    }
}

enum ColorTemperature {
    /// White point multipliers, 6500 K = neutral. Fit by Tanner Helland to the CIE blackbody data.
    static func rgb(_ kelvin: Double) -> RGB {
        let t = min(max(kelvin, 1000), 6500) / 100
        let g = (99.4708025861 * log(t) - 161.1195681661) / 255
        let b = t <= 19 ? 0 : (138.5177312231 * log(t - 10) - 305.0447927307) / 255
        // Normalise so that 6500 K is exactly neutral.
        let g0 = (99.4708025861 * log(65) - 161.1195681661) / 255, b0 = (138.5177312231 * log(55) - 305.0447927307) / 255
        return RGB(r: 1, g: min(max(g / g0, 0), 1), b: min(max(b / b0, 0), 1))
    }
}

/// The only place that writes gamma tables, so dimming, tint and XDR combine instead of overwriting each other.
/// Tables vanish with the process: a crash cannot leave the display dark.
@MainActor final class GammaCoordinator {
    static let shared = GammaCoordinator()
    enum Layer: Hashable { case dim, tint, boost }
    private struct Table { var r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue] }
    private var layers: [Layer: [CGDirectDisplayID: RGB]] = [:]
    private var base: [CGDirectDisplayID: Table] = [:]
    private var observers = Observers()
    private var touched = false

    func set(_ layer: Layer, _ display: CGDirectDisplayID, _ m: RGB) {
        if m == RGB() { layers[layer]?[display] = nil } else { layers[layer, default: [:]][display] = m }
        apply(display)
    }
    func clear(_ layer: Layer) {
        let ids = layers.removeValue(forKey: layer)?.keys.map { $0 } ?? []
        ids.forEach(apply)
    }
    func multiplier(_ d: CGDirectDisplayID) -> RGB { layers.values.reduce(RGB()) { $0 * ($1[d] ?? RGB()) } }

    nonisolated static func scaled(_ t: [CGGammaValue], _ k: Double) -> [CGGammaValue] { t.map { $0 * CGGammaValue(k) } }

    private func apply(_ d: CGDirectDisplayID) {
        guard !Settings.isTesting else { return }
        let m = multiplier(d)
        if layers.values.allSatisfy(\.isEmpty) {
            if touched { CGDisplayRestoreColorSyncSettings(); touched = false }
            base = [:]; observers.removeAll()
            return
        }
        if !touched { watch() }
        touched = true
        guard let t = base[d] ?? capture(d) else { return }
        base[d] = t
        CGSetDisplayTransferByTable(d, UInt32(t.r.count), Self.scaled(t.r, m.r), Self.scaled(t.g, m.g), Self.scaled(t.b, m.b))
    }
    private func capture(_ d: CGDirectDisplayID) -> Table? {
        let n = min(CGDisplayGammaTableCapacity(d), 1024)
        guard n > 1 else { return nil }
        var r = [CGGammaValue](repeating: 0, count: Int(n)), g = r, b = r, got: UInt32 = 0
        guard CGGetDisplayTransferByTable(d, n, &r, &g, &b, &got) == .success, got > 1 else { return nil }
        return Table(r: Array(r.prefix(Int(got))), g: Array(g.prefix(Int(got))), b: Array(b.prefix(Int(got))))
    }
    /// macOS reloads the calibrated tables after a display change or wake, so ours have to go on again.
    private func watch() {
        let redo: @MainActor (Notification) -> Void = { [weak self] _ in after(1) { self?.reapply() } }
        observers.on(NSApplication.didChangeScreenParametersNotification, .default, redo)
        observers.workspace(NSWorkspace.screensDidWakeNotification, redo)
    }
    private func reapply() {
        guard touched else { return }
        CGDisplayRestoreColorSyncSettings(); base = [:]
        Set(layers.values.flatMap(\.keys)).intersection(NSScreen.screens.map(\.displayID)).forEach(apply)
    }
}

/// Darkening by a black, click-through window instead of gamma: works where gamma tables are not honoured
/// (DisplayLink, AirPlay, Sidecar) and does not fight other apps that write gamma. Excluded from screenshots.
@MainActor final class DimOverlay {
    static let shared = DimOverlay()
    private var panels: [CGDirectDisplayID: NSPanel] = [:]
    private var observers = Observers()

    /// 0 removes the overlay.
    func set(_ d: CGDirectDisplayID, alpha: Double) {
        guard !Settings.isTesting else { return }
        guard alpha > 0.001, let s = NSScreen.screens.first(where: { $0.displayID == d }) else { panels.removeValue(forKey: d)?.orderOut(nil); idle(); return }
        let p = panels[d] ?? make()
        panels[d] = p
        p.alphaValue = min(alpha, BrightnessScale.maxOverlay)
        p.setFrame(s.frame, display: false)
        p.orderFrontRegardless()
        if observers.isEmpty { observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.follow() } }
    }
    func clear() { panels.values.forEach { $0.orderOut(nil) }; panels = [:]; idle() }
    var displays: Set<CGDirectDisplayID> { Set(panels.keys) }

    private func idle() { if panels.isEmpty { observers.removeAll() } }
    private func follow() {
        for (d, p) in panels {
            if let s = NSScreen.screens.first(where: { $0.displayID == d }) { p.setFrame(s.frame, display: false) } else { p.orderOut(nil); panels[d] = nil }
        }
        idle()
    }
    private func make() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .screenSaver; p.backgroundColor = .black; p.isOpaque = false; p.hasShadow = false
        p.ignoresMouseEvents = true; p.hidesOnDeactivate = false; p.isReleasedWhenClosed = false; p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.sharingType = .none
        return p
    }
}

import SwiftUI
import QoLCore

struct CodableColor: Codable, Hashable {
    var r = 1.0, g = 0.8, b = 0.0
    var ns: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
    init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
    init(_ c: NSColor) { let s = c.usingColorSpace(.sRGB) ?? .white; r = s.redComponent; g = s.greenComponent; b = s.blueComponent }
}
extension Binding where Value == CodableColor {
    var asColor: Binding<Color> { Binding<Color>(get: { wrappedValue.color }, set: { wrappedValue = CodableColor(NSColor($0)) }) }
}

final class CursorRing: Feature {
    enum Style: String, Codable, CaseIterable {
        case ring, halo, bar, spotlight
        var title: String { switch self { case .ring: "Ring"; case .halo: "Halo"; case .bar: "Bar"; case .spotlight: "Spotlight" } }
    }
    @Setting("cursor-ring.style") var style = Style.ring { didSet { rebuild() } }
    @Setting("cursor-ring.size") var size = 56.0 { didSet { rebuild() } }
    @Setting("cursor-ring.color") var color = CodableColor(r: 1, g: 0.75, b: 0) { didSet { rebuild() } }
    @Setting("cursor-ring.opacity") var opacity = 0.8 { didSet { rebuild() } }
    @Setting("cursor-ring.pulse") var pulse = true
    /// Ring line width in points; 0 scales with the size.
    @Setting("cursor-ring.thickness") var thickness = 0.0 { didSet { rebuild() } }
    /// Ripple colour for right and other clicks; nil is the system blue.
    @Setting("cursor-ring.click-color") var clickColor: CodableColor? = nil
    @Setting("cursor-ring.pulse-scale") var pulseScale = 1.5
    @Setting("cursor-ring.pulse-duration") var pulseDuration = 0.4
    /// Hides the highlight after the pointer rests this long; 0 never.
    @Setting("cursor-ring.idle-hide") var idleHide = 0.0 { didSet { if token != nil { syncIdle() } } }
    /// Shown only while this key is held (for presentations); off shows it always.
    @Setting("cursor-ring.hold-key") var holdKey = HoldKey.off { didSet { lastFlags = CGEventSource.flagsState(.combinedSessionState); updateShown() } }
    private var token: UUID?
    private var lastMove = 0.0, lastFlags: CGEventFlags = []
    private var idleTimer: Timer?
    private(set) var isShown = true
    private var overlays: [LayerOverlay] = []
    private var marks: [CAShapeLayer] = []
    private var current: Int?
    private let observers = Observers()

    init() {
        super.init(FeatureInfo(id: "cursor-ring", title: "Cursor Highlight", summary: "A ring, halo, bar or spotlight that follows the pointer and pulses on clicks.",
            icon: "cursorarrow.rays", category: .input, permissions: [.accessibility], keywords: ["pointer", "spotlight", "presentation", "find cursor"],
            limitations: "The highlight also appears in screen recordings made with other apps."))
    }
    override func start() throws {
        token = try EventHub.shared.add([.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .flagsChanged], priority: -30) {
            [weak self] t, e in
            if t == .flagsChanged { self?.flagsChanged(e.flags) } else { self?.handle(t, e.location) }
            return .pass
        }
        lastMove = ProcessInfo.processInfo.systemUptime; lastFlags = Settings.isTesting ? [] : CGEventSource.flagsState(.combinedSessionState)
        build(); syncIdle()
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.build() }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; observers.removeAll(); idleTimer?.invalidate(); idleTimer = nil; clear() }
    /// Pure: whether the highlight is visible.
    static func shows(holdKey: HoldKey, flags: CGEventFlags, idleFor: Double, idleHide: Double) -> Bool {
        (holdKey == .off || holdKey.isHeld(flags)) && (idleHide <= 0 || idleFor < idleHide)
    }
    private func updateShown(now: Double = ProcessInfo.processInfo.systemUptime) {
        let show = Self.shows(holdKey: holdKey, flags: lastFlags, idleFor: now - lastMove, idleHide: idleHide)
        guard show != isShown else { return }
        isShown = show
        CATransaction.begin(); CATransaction.setDisableActions(true)
        overlays.forEach { $0.root.isHidden = !show }
        CATransaction.commit()
    }
    func flagsChanged(_ f: CGEventFlags) { guard holdKey != .off else { return }; lastFlags = f; updateShown() }
    private func syncIdle() {
        idleTimer?.invalidate(); idleTimer = nil
        updateShown()
        guard idleHide > 0, !Settings.isTesting else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateShown() } }
        RunLoop.main.add(t, forMode: .common); idleTimer = t
    }
    private func clear() { overlays.forEach { $0.close() }; overlays = []; marks = []; current = nil; isShown = true }
    private func rebuild() { if token != nil { build() } }
    private func build() {
        clear()
        guard !Settings.isTesting else { return }
        for s in NSScreen.screens {
            let o = LayerOverlay(s), m = Self.mark(style, size: size, color: color.ns.withAlphaComponent(opacity), bounds: o.root.bounds, thickness: thickness)
            m.isHidden = true; o.root.masksToBounds = true; o.root.addSublayer(m); o.show()
            overlays.append(o); marks.append(m)
        }
        move(Screens.toCocoa(Post.cursor))
        isShown = true; updateShown()
    }
    static func mark(_ style: Style, size: CGFloat, color: NSColor, bounds: CGRect, thickness: Double = 0) -> CAShapeLayer {
        let l = CAShapeLayer(), r = CGRect(x: -size / 2, y: -size / 2, width: size, height: size)
        switch style {
        case .ring: l.path = CGPath(ellipseIn: r, transform: nil); l.fillColor = nil; l.strokeColor = color.cgColor; l.lineWidth = thickness > 0 ? thickness : max(2, size * 0.06)
        case .halo: l.path = CGPath(ellipseIn: r, transform: nil); l.fillColor = color.withAlphaComponent(color.alphaComponent * 0.45).cgColor
        case .bar:
            let h = max(4, size * 0.1)
            l.path = CGPath(roundedRect: CGRect(x: -size / 2, y: -size * 0.45, width: size, height: h), cornerWidth: h / 2, cornerHeight: h / 2, transform: nil)
            l.fillColor = color.cgColor
        case .spotlight:
            // Large enough to cover the display wherever the pointer is.
            let p = CGMutablePath(); p.addRect(CGRect(x: -bounds.width, y: -bounds.height, width: bounds.width * 2, height: bounds.height * 2))
            p.addEllipse(in: r.insetBy(dx: -size, dy: -size)); l.path = p; l.fillRule = .evenOdd
            l.fillColor = NSColor.black.withAlphaComponent(min(color.alphaComponent, 0.75)).cgColor
        }
        return l
    }
    private func handle(_ t: CGEventType, _ quartz: CGPoint) {
        let p = Screens.toCocoa(quartz)
        lastMove = ProcessInfo.processInfo.systemUptime
        if !isShown { updateShown(now: lastMove) }
        move(p)
        if pulse, isShown, t == .leftMouseDown || t == .rightMouseDown || t == .otherMouseDown { ripple(p, t == .leftMouseDown ? color.ns : clickColor?.ns ?? .systemBlue) }
    }
    private func move(_ p: CGPoint) {
        let i = Geo.index(of: p, in: overlays.map(\.screenFrame))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if i != current {
            for (n, m) in marks.enumerated() {
                m.isHidden = n != i && style != .spotlight
                if n != i, style == .spotlight { m.position = CGPoint(x: -10_000, y: -10_000) } // only the display with the pointer is dimmed
            }
            current = i
        }
        if let i { marks[i].position = overlays[i].local(p) }
        CATransaction.commit()
    }
    private func ripple(_ p: CGPoint, _ c: NSColor) {
        guard let i = current else { return }
        let l = CAShapeLayer(), r = size / 2
        l.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: size, height: size), transform: nil)
        l.fillColor = nil; l.strokeColor = c.cgColor; l.lineWidth = 3; l.position = overlays[i].local(p); l.opacity = 0
        overlays[i].root.addSublayer(l)
        // With Reduce Motion the ripple only fades, without growing.
        let s = CABasicAnimation(keyPath: "transform.scale"); let still = Motion.current == nil; s.fromValue = still ? 1 : 0.4; s.toValue = still ? 1 : max(pulseScale, 0.5)
        let o = CABasicAnimation(keyPath: "opacity"); o.fromValue = 0.9; o.toValue = 0
        let g = CAAnimationGroup(); g.animations = [s, o]; g.duration = max(pulseDuration, 0.1); g.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        CATransaction.begin(); CATransaction.setCompletionBlock { l.removeFromSuperlayer() }
        l.add(g, forKey: nil); CATransaction.commit()
    }
    override var settingsView: AnyView? { AnyView(CursorRingView(f: self)) }
}
private struct CursorRingView: View {
    @ObservedObject var f: CursorRing
    var body: some View {
        SettingsGroup("Appearance") {
            TabsRow(title: "Style", selection: $f.style, items: CursorRing.Style.allCases.map { ($0, $0.title, nil) })
            SettingsRow("Colour") { ColorPicker("Colour", selection: $f.color.asColor, supportsOpacity: false) }
            SliderRow("Size", value: $f.size, in: 24...160) { "\(Int($0)) pt" }
            SliderRow("Opacity", value: $f.opacity, in: 0.1...1) { "\(Int($0 * 100))%" }
            if f.style == .ring { SliderRow("Ring thickness", value: $f.thickness, in: 0...16) { $0 < 0.5 ? "Auto" : "\(Int($0)) pt" }.listRowTransition() }
        }
        .springAnimation(value: f.style)
        SettingsGroup("Clicks") {
            ToggleRow(title: "Pulse on click", isOn: $f.pulse)
            if f.pulse {
                Group {
                    OptionalColorRow(title: "Right-click colour", color: $f.clickColor, fallback: .systemBlue)
                    SliderRow("Pulse size", value: $f.pulseScale, in: 0.8...3) { String(format: "%.1f×", $0) }
                    SliderRow("Pulse length", value: $f.pulseDuration, in: 0.15...1.5) { String(format: "%.2f s", $0) }
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: f.pulse)
        SettingsGroup("When to show", footer: "Holding a key is handy for presentations: the highlight appears only while you point at something.") {
            HoldKeyRow(title: "Only while holding", key: $f.holdKey, offTitle: "Always")
            SliderRow("Hide when the pointer rests for", value: $f.idleHide, in: 0...10) { $0 < 0.25 ? "Never" : String(format: "%.1f s", $0) }
        }
    }
}

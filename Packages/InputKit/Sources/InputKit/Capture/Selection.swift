import AppKit
import QoLCore

struct WindowInfo: Equatable { var id: CGWindowID; var frame: CGRect /* Quartz */; var layer: Int; var alpha: Double; var pid: pid_t }

enum WindowPick {
    static func parse(_ list: [[String: Any]]) -> [WindowInfo] {
        list.compactMap { d in
            guard let n = d[kCGWindowNumber as String] as? UInt32, let b = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return nil }
            return WindowInfo(id: n, frame: r, layer: d[kCGWindowLayer as String] as? Int ?? 0, alpha: d[kCGWindowAlpha as String] as? Double ?? 1, pid: d[kCGWindowOwnerPID as String] as? pid_t ?? 0)
        }
    }
    /// Frontmost ordinary window at a point. The list is ordered front to back.
    static func top(at p: CGPoint, _ l: [WindowInfo], excluding: Set<CGWindowID> = []) -> WindowInfo? {
        l.first { $0.layer == 0 && $0.alpha > 0.05 && $0.frame.width > 40 && $0.frame.height > 40 && $0.frame.contains(p) && !excluding.contains($0.id) }
    }
}

/// Dimmed overlay on every display for choosing an area, a window, a display or a pixel. One at a time.
@MainActor final class Selector {
    enum Mode { case area, window, screen, point }
    enum Choice { case area(CGRect, NSScreen), window(CGWindowID), screen(NSScreen), point(CGPoint, NSScreen) }
    private static var active: Selector?
    static var isActive: Bool { active != nil }
    private var panels: [FloatingPanel] = []
    private var views: [SelectionView] = []
    private var bar: FloatingPanel?
    private var reply: CheckedContinuation<Choice?, Never>?
    private let observers = Observers()
    fileprivate var mode: Mode
    fileprivate var windows: [WindowInfo] = []
    fileprivate let allowsSwitch: Bool
    fileprivate var hint: String
    /// The capture picker's toolbar state, when the overlay was opened as the picker.
    fileprivate var picker: CapturePickerState?
    /// A still picture of each display taken just before the overlay opened, for the loupe.
    fileprivate var frozen: [CGDirectDisplayID: CGImage] = [:]

    private init(_ m: Mode, _ allowsSwitch: Bool, _ hint: String) { mode = m; self.allowsSwitch = allowsSwitch; self.hint = hint }

    /// nil when cancelled.
    static func pick(_ m: Mode, allowsSwitch: Bool = true, hint: String) async -> Choice? {
        guard !Settings.isTesting, active == nil else { return nil }
        let s = Selector(m, allowsSwitch, hint); active = s
        return await s.run()
    }
    /// The capture picker: the toolbar switches between what is being captured. nil when cancelled.
    static func pickCapture(_ state: CapturePickerState, frozen: [CGDirectDisplayID: CGImage]) async -> Choice? {
        guard !Settings.isTesting, active == nil else { return nil }
        let s = Selector(state.mode, false, state.hint); s.picker = state; s.frozen = frozen; active = s
        state.changed = { [weak s] in s?.pickerChanged() }
        defer { state.changed = nil }
        return await s.run()
    }
    private func run() async -> Choice? {
        let r = await withCheckedContinuation { c in reply = c; show() }
        // Let the window server remove the overlay before the picture is taken.
        if r != nil { try? await Task.sleep(for: .milliseconds(120)) }
        return r
    }
    static func cancel() { active?.finish(nil) }

    private func show() {
        windows = WindowPick.parse(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
        for s in NSScreen.screens {
            let v = SelectionView(self, s)
            let p = FloatingPanel(size: s.frame.size, level: .screenSaver, keyable: true) { EmptyView() }
            p.contentView = v; p.setFrame(s.frame, display: true); p.acceptsMouseMovedEvents = true
            p.onCancel = { [weak self] in self?.finish(nil) }
            p.orderFrontRegardless(); p.makeFirstResponder(v); panels.append(p); views.append(v)
        }
        let i = NSScreen.screens.firstIndex { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? 0
        if panels.indices.contains(i) { panels[i].makeKey() }
        if let picker, let s = NSScreen.underMouse {
            let size = CapturePickerBar.size
            let b = FloatingPanel(size: size, level: NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)) { CapturePickerBar(state: picker) { [weak self] in self?.finish(nil) } }
            b.setFrameOrigin(CGPoint(x: s.frame.midX - size.width / 2, y: s.visibleFrame.maxY - size.height - 4)) // the bar sits 12 pt inside its window
            b.orderFrontRegardless(); bar = b
        }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.finish(nil) }
        observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.finish(nil) }
        NSCursor.crosshair.set()
    }
    fileprivate func toggleMode() { guard allowsSwitch else { return }; mode = mode == .area ? .window : .area; refresh() }
    private func pickerChanged() { guard let p = picker else { return }; mode = p.mode; hint = p.hint; views.forEach { $0.reset() }; refresh() }
    fileprivate func refresh() { views.forEach { $0.needsDisplay = true } }
    fileprivate func finish(_ c: Choice?) {
        guard let r = reply else { return }
        reply = nil; observers.removeAll(); panels.forEach { $0.orderOut(nil); $0.contentView = nil }; panels = []; views = []
        bar?.orderOut(nil); bar = nil; frozen = [:]
        Self.active = nil; NSCursor.arrow.set(); r.resume(returning: c)
    }
}
import SwiftUI

private final class SelectionView: NSView {
    private weak var owner: Selector?
    private let screen: NSScreen
    private var start: CGPoint?, rect: CGRect?
    /// Hint or size, and the loupe's colour: glass labels over the dimmed screen.
    private let hintPill = PillHost(), loupePill = PillHost()
    init(_ o: Selector, _ s: NSScreen) {
        owner = o; screen = s; super.init(frame: CGRect(origin: .zero, size: s.frame.size))
        addSubview(hintPill); addSubview(loupePill)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .mouseEnteredAndExited], owner: self))
    }
    func reset() { start = nil; rect = nil }
    private var mouseInside: Bool { NSMouseInRect(NSEvent.mouseLocation, screen.frame, false) }
    private var hovered: WindowInfo? {
        guard owner?.mode == .window, mouseInside else { return nil }
        return WindowPick.top(at: Geo.flip(NSEvent.mouseLocation, primaryHeight: Screens.primaryHeight), owner?.windows ?? [])
    }
    override func mouseMoved(with e: NSEvent) { owner?.refresh() }
    override func mouseExited(with e: NSEvent) { needsDisplay = true }
    override func mouseDown(with e: NSEvent) { if owner?.mode == .area { start = e.locationInWindow; rect = nil; needsDisplay = true } }
    override func mouseDragged(with e: NSEvent) {
        guard let s = start else { owner?.refresh(); return }
        rect = Geo.rect(s, e.locationInWindow).intersection(bounds); owner?.refresh()
    }
    override func mouseUp(with e: NSEvent) {
        switch owner?.mode {
        case .window: if let w = hovered { owner?.finish(.window(w.id)) }; return
        case .screen: owner?.finish(.screen(screen)); return
        case .point: owner?.finish(.point(NSEvent.mouseLocation, screen)); return
        default: break
        }
        start = nil
        // A click without a drag is not a selection: keep waiting.
        guard let r = rect, r.width >= 4, r.height >= 4 else { rect = nil; needsDisplay = true; return }
        owner?.finish(.area(r.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY), screen))
    }
    override func rightMouseDown(with e: NSEvent) { owner?.finish(nil) }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: owner?.finish(nil)
        case 49: owner?.toggleMode()
        default: if let p = owner?.picker, let ch = e.charactersIgnoringModifiers?.lowercased().first { _ = p.select(key: ch) }
        }
    }
    /// The clear part: the area dragged, the window under the pointer, or the display.
    private var hole: CGRect? {
        guard let owner else { return nil }
        var hole = rect
        if let w = hovered { hole = Screens.toCocoa(w.frame).offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).intersection(bounds) }
        if owner.mode == .screen, mouseInside { hole = bounds.insetBy(dx: 2, dy: 2) }
        return hole.flatMap { $0.isNull ? nil : $0 }
    }
    private var showsLoupe: Bool { guard let owner else { return false }; return (owner.mode == .area || owner.mode == .point) && mouseInside && owner.frozen[screen.displayID] != nil }
    /// Labels are views, so they are placed before drawing rather than during it.
    override func viewWillDraw() {
        super.viewWillDraw()
        guard let owner else { hintPill.hide(); loupePill.hide(); return }
        if let h = hole {
            if owner.mode == .area { hintPill.show("\(Int(h.width)) × \(Int(h.height))", at: CGPoint(x: h.midX, y: h.minY > 34 ? h.minY - 18 : h.minY + 18), in: bounds) }
            else if owner.mode == .screen { hintPill.show(owner.hint + "  ·  Esc: cancel", icon: "display", at: CGPoint(x: bounds.midX, y: bounds.midY), in: bounds) }
            else { hintPill.hide() }
        } else if mouseInside {
            hintPill.show(owner.hint + (owner.allowsSwitch ? (owner.mode == .area ? "  ·  Space: window" : "  ·  Space: area") : "") + "  ·  Esc: cancel",
                          icon: owner.picker?.kind.icon, at: CGPoint(x: bounds.midX, y: owner.mode == .point ? bounds.minY + 80 : bounds.midY), in: bounds)
        } else { hintPill.hide() }
        if showsLoupe, let img = owner.frozen[screen.displayID] {
            let (r, px) = loupeSpot(img)
            let colour = LoupeMath.color(img, at: px).map { ColorFormat.hex.string($0) } ?? "—"
            loupePill.show("\(colour)  \(px.x), \(px.y)", at: CGPoint(x: r.midX, y: r.minY - 18), in: bounds)
        } else { loupePill.hide() }
    }
    override func draw(_ dirty: NSRect) {
        guard let owner, let c = NSGraphicsContext.current?.cgContext else { return }
        c.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor); c.fill(bounds)
        if let h = hole {
            c.clear(h)
            c.setFillColor(NSColor.white.withAlphaComponent(0.01).cgColor); c.fill(h) // fully clear pixels would let clicks through
            c.setStrokeColor(NSColor.controlAccentColor.cgColor); c.setLineWidth(owner.mode == .area ? 1 : 3); c.stroke(h)
        }
        if showsLoupe, let img = owner.frozen[screen.displayID] { loupe(img, c) }
    }
    /// Where the loupe goes beside the pointer, and the pixel under the pointer.
    private func loupeSpot(_ img: CGImage) -> (CGRect, (x: Int, y: Int)) {
        let g = NSEvent.mouseLocation, side: CGFloat = 143
        let local = CGPoint(x: g.x - screen.frame.minX, y: g.y - screen.frame.minY)
        var r = CGRect(x: local.x + 26, y: local.y - 26 - side, width: side, height: side)
        if r.maxX > bounds.maxX - 4 { r.origin.x = local.x - 26 - side }
        if r.minY < bounds.minY + 40 { r.origin.y = local.y + 26 }
        return (r, LoupeMath.pixel(at: g, screen: screen.frame, scale: CGFloat(img.width) / max(screen.frame.width, 1)))
    }
    /// A grid of the pixels around the pointer, with the one under it outlined. Its colour is in `loupePill`.
    private func loupe(_ img: CGImage, _ c: CGContext) {
        let n = LoupeMath.count, (r, px) = loupeSpot(img), cell = r.width / CGFloat(n)
        let win = LoupeMath.window(around: px, count: n), inside = win.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        let shape = NSBezierPath(roundedRect: r, xRadius: GlassStyle.card, yRadius: GlassStyle.card).cgPath
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -4), blur: 14, color: NSColor.black.withAlphaComponent(0.4).cgColor)
        c.addPath(shape); c.setFillColor(NSColor.black.cgColor); c.fillPath()
        c.restoreGState()
        c.saveGState()
        c.addPath(shape); c.clip()
        if !inside.isNull, let part = img.cropping(to: inside) {
            c.interpolationQuality = .none
            c.draw(part, in: LoupeMath.destination(of: inside, window: win, in: r))
        }
        c.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor); c.setLineWidth(0.5)
        for i in 1..<n { let o = CGFloat(i) * cell; c.strokeLineSegments(between: [CGPoint(x: r.minX + o, y: r.minY), CGPoint(x: r.minX + o, y: r.maxY), CGPoint(x: r.minX, y: r.minY + o), CGPoint(x: r.maxX, y: r.minY + o)]) }
        let mid = CGRect(x: r.minX + CGFloat(n / 2) * cell, y: r.minY + CGFloat(n / 2) * cell, width: cell, height: cell)
        c.setStrokeColor(NSColor.white.cgColor); c.setLineWidth(1.5); c.stroke(mid.insetBy(dx: -0.75, dy: -0.75))
        c.setStrokeColor(NSColor.black.cgColor); c.setLineWidth(0.75); c.stroke(mid.insetBy(dx: -2, dy: -2))
        c.restoreGState()
        // A light rim like the edge of glass.
        c.addPath(shape); c.setStrokeColor(NSColor.white.withAlphaComponent(0.7).cgColor); c.setLineWidth(1.5); c.strokePath()
    }
}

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

/// Dimmed overlay on every display for choosing an area or a window. One at a time.
@MainActor final class Selector {
    enum Mode { case area, window }
    enum Choice { case area(CGRect, NSScreen), window(CGWindowID) }
    private static var active: Selector?
    static var isActive: Bool { active != nil }
    private var panels: [FloatingPanel] = []
    private var views: [SelectionView] = []
    private var reply: CheckedContinuation<Choice?, Never>?
    private let observers = Observers()
    fileprivate var mode: Mode
    fileprivate var windows: [WindowInfo] = []
    fileprivate let allowsSwitch: Bool
    fileprivate let hint: String

    private init(_ m: Mode, _ allowsSwitch: Bool, _ hint: String) { mode = m; self.allowsSwitch = allowsSwitch; self.hint = hint }

    /// nil when cancelled.
    static func pick(_ m: Mode, allowsSwitch: Bool = true, hint: String) async -> Choice? {
        guard !Settings.isTesting, active == nil else { return nil }
        let s = Selector(m, allowsSwitch, hint); active = s
        let r = await withCheckedContinuation { c in s.reply = c; s.show() }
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
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.finish(nil) }
        observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.finish(nil) }
        NSCursor.crosshair.set()
    }
    fileprivate func toggleMode() { guard allowsSwitch else { return }; mode = mode == .area ? .window : .area; refresh() }
    fileprivate func refresh() { views.forEach { $0.needsDisplay = true } }
    fileprivate func finish(_ c: Choice?) {
        guard let r = reply else { return }
        reply = nil; observers.removeAll(); panels.forEach { $0.orderOut(nil); $0.contentView = nil }; panels = []; views = []
        Self.active = nil; NSCursor.arrow.set(); r.resume(returning: c)
    }
}
import SwiftUI

private final class SelectionView: NSView {
    private weak var owner: Selector?
    private let screen: NSScreen
    private var start: CGPoint?, rect: CGRect?
    init(_ o: Selector, _ s: NSScreen) { owner = o; screen = s; super.init(frame: CGRect(origin: .zero, size: s.frame.size)) }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .mouseEnteredAndExited], owner: self))
    }
    private var hovered: WindowInfo? {
        guard owner?.mode == .window, NSMouseInRect(NSEvent.mouseLocation, screen.frame, false) else { return nil }
        return WindowPick.top(at: Geo.flip(NSEvent.mouseLocation, primaryHeight: Screens.primaryHeight), owner?.windows ?? [])
    }
    override func mouseMoved(with e: NSEvent) { owner?.refresh() }
    override func mouseExited(with e: NSEvent) { needsDisplay = true }
    override func mouseDown(with e: NSEvent) { if owner?.mode == .area { start = e.locationInWindow; rect = nil; needsDisplay = true } }
    override func mouseDragged(with e: NSEvent) {
        guard let s = start else { return }
        rect = Geo.rect(s, e.locationInWindow).intersection(bounds); needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        if owner?.mode == .window { if let w = hovered { owner?.finish(.window(w.id)) }; return }
        start = nil
        // A click without a drag is not a selection: keep waiting.
        guard let r = rect, r.width >= 4, r.height >= 4 else { rect = nil; needsDisplay = true; return }
        owner?.finish(.area(r.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY), screen))
    }
    override func rightMouseDown(with e: NSEvent) { owner?.finish(nil) }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode { case 53: owner?.finish(nil); case 49: owner?.toggleMode(); default: break }
    }
    override func draw(_ dirty: NSRect) {
        guard let owner, let c = NSGraphicsContext.current?.cgContext else { return }
        c.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor); c.fill(bounds)
        var hole = rect
        if let w = hovered { hole = Screens.toCocoa(w.frame).offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).intersection(bounds) }
        if let h = hole, !h.isNull {
            c.clear(h)
            c.setFillColor(NSColor.white.withAlphaComponent(0.01).cgColor); c.fill(h) // fully clear pixels would let clicks through
            c.setStrokeColor(NSColor.controlAccentColor.cgColor); c.setLineWidth(owner.mode == .window ? 3 : 1); c.stroke(h)
            if owner.mode == .area { label("\(Int(h.width)) × \(Int(h.height))", at: CGPoint(x: h.midX, y: h.minY > 34 ? h.minY - 18 : h.minY + 18)) }
        } else if NSMouseInRect(NSEvent.mouseLocation, screen.frame, false) {
            label(owner.hint + (owner.allowsSwitch ? (owner.mode == .area ? "  ·  Space: window" : "  ·  Space: area") : "") + "  ·  Esc: cancel", at: CGPoint(x: bounds.midX, y: bounds.midY))
        }
    }
    private func label(_ s: String, at p: CGPoint) { drawPill(s, at: p, in: bounds) }
}

/// White text on a dark pill, kept inside `bounds`.
@MainActor func drawPill(_ s: String, at p: CGPoint, in bounds: CGRect) {
    let t = NSAttributedString(string: s, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white])
    let z = t.size()
    var r = CGRect(x: p.x - z.width / 2 - 9, y: p.y - z.height / 2 - 4, width: z.width + 18, height: z.height + 8)
    r.origin.x = min(max(r.minX, 4), bounds.width - r.width - 4); r.origin.y = min(max(r.minY, 4), bounds.height - r.height - 4)
    NSColor.black.withAlphaComponent(0.75).setFill(); NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
    t.draw(at: CGPoint(x: r.minX + 9, y: r.minY + 4))
}

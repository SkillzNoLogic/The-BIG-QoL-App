import AppKit
import SwiftUI
import QoLCore

enum GrabMath {
    struct Corner: Equatable { var left: Bool, top: Bool }
    static func corner(_ p: CGPoint, in r: CGRect) -> Corner { Corner(left: p.x < r.midX, top: p.y < r.midY) }
    /// Resizes from the corner nearest to the pointer; the opposite corner stays put.
    static func resize(_ r: CGRect, corner c: Corner, by d: CGSize, min m: CGSize = CGSize(width: 160, height: 100)) -> CGRect {
        let w = max(r.width + (c.left ? -d.width : d.width), min(m.width, r.width))
        let h = max(r.height + (c.top ? -d.height : d.height), min(m.height, r.height))
        return CGRect(x: c.left ? r.maxX - w : r.minX, y: c.top ? r.maxY - h : r.minY, width: w, height: h)
    }
}

enum ModifierChoice: String, CaseIterable, Codable, Identifiable {
    case controlOption, controlCommand, optionCommand, fn, controlOptionCommand
    var id: String { rawValue }
    var title: String {
        switch self {
        case .controlOption: "⌃⌥"; case .controlCommand: "⌃⌘"; case .optionCommand: "⌥⌘"; case .fn: "fn"; case .controlOptionCommand: "⌃⌥⌘"
        }
    }
    var flags: CGEventFlags {
        switch self {
        case .controlOption: [.maskControl, .maskAlternate]; case .controlCommand: [.maskControl, .maskCommand]
        case .optionCommand: [.maskAlternate, .maskCommand]; case .fn: .maskSecondaryFn
        case .controlOptionCommand: [.maskControl, .maskAlternate, .maskCommand]
        }
    }
    /// Exactly these modifiers, so that e.g. ⌃⌥⌘ does not trigger ⌃⌥.
    func matches(_ f: CGEventFlags, ignoringShift: Bool = true) -> Bool {
        var all: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
        if !ignoringShift { all.insert(.maskShift) }
        return f.intersection(all) == flags
    }
}

final class WindowGrabFeature: Feature {
    @Setting("window-grab.modifier") var modifier = ModifierChoice.controlOption
    @Setting("window-grab.focus") var focusOnGrab = true
    @Setting("window-grab.ignored") var ignored: [String] = []
    private var tap: UUID?
    private var session: Session?
    private let queue = DispatchQueue(label: "qol.desk.grab", qos: .userInteractive)

    private final class Session {
        let info: WindowInfo, start: CGPoint, resizing: Bool, corner: GrabMath.Corner
        var window: AXWindow?, latest: CGPoint, busy = false, dirty = false
        init(_ i: WindowInfo, _ p: CGPoint, resizing: Bool) {
            info = i; start = p; latest = p; self.resizing = resizing; corner = GrabMath.corner(p, in: i.bounds)
        }
        var target: CGRect {
            let d = CGSize(width: latest.x - start.x, height: latest.y - start.y)
            return resizing ? GrabMath.resize(info.bounds, corner: corner, by: d) : info.bounds.offsetBy(dx: d.width, dy: d.height)
        }
    }

    init() {
        super.init(FeatureInfo(
            id: "window-grab", title: "Grab Windows Anywhere",
            summary: "Hold a modifier and drag anywhere in a window to move it, or drag with the right button or Shift to resize it.",
            icon: "hand.draw", category: .windows, permissions: [.accessibility], keywords: ["move", "resize", "alt drag", "easy move"],
            limitations: "Clicks with the chosen modifier no longer reach the app below. Apps that redraw slowly lag while resizing."))
    }
    override func start() throws {
        tap = try EventHub.shared.add([.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp], priority: 20) { [weak self] t, e in
            self?.handle(t, e) ?? .pass
        }
    }
    override func stop() { EventHub.shared.remove(tap); tap = nil; session = nil }

    private func handle(_ type: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        switch type {
        case .leftMouseDown, .rightMouseDown:
            session = nil
            guard modifier.matches(e.flags), let w = WindowList.topmost(at: e.location, in: WindowList.all()) else { return .pass }
            if let b = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier, ignored.contains(b) { return .pass }
            let s = Session(w, e.location, resizing: type == .rightMouseDown || e.flags.contains(.maskShift))
            session = s
            let focus = focusOnGrab
            background(queue, { AX.window(w.pid, id: w.id).flatMap { $0.isFullScreen ? nil : $0 } }) { [weak self] found in
                guard let self, session === s, let found else { return }
                s.window = found
                if focus { Focus.window(pid: w.pid, id: w.id) }
                pump(s)
            }
            return .consume
        case .leftMouseDragged, .rightMouseDragged:
            guard let s = session else { return .pass }
            s.latest = e.location; s.dirty = true; pump(s)
            return .consume
        case .leftMouseUp, .rightMouseUp:
            guard let s = session else { return .pass }
            s.latest = e.location; s.dirty = true; pump(s); session = nil
            return .consume
        default: return .pass
        }
    }
    /// One AX request at a time; intermediate positions are dropped when the app cannot keep up.
    private func pump(_ s: Session) {
        guard let w = s.window, s.dirty, !s.busy else { return }
        s.busy = true; s.dirty = false
        let r = s.target, resizing = s.resizing, moves = !resizing || s.corner.left || s.corner.top
        background(queue, {
            if moves { w.setOrigin(r.origin) }
            if resizing { w.setSize(r.size) }
        }) { [weak self] in s.busy = false; self?.pump(s) }
    }

    override var settingsView: AnyView? { AnyView(WindowGrabSettings(f: self)) }
}

struct WindowGrabSettings: View {
    @ObservedObject var f: WindowGrabFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Dragging", footer: "Drag moves the window. Right-drag, or drag with ⇧ held, resizes it from the nearest corner.") {
                SettingsRow("Hold") {
                    Picker("Hold", selection: $f.modifier) { ForEach(ModifierChoice.allCases) { Text($0.title).tag($0) } }.fixedSize()
                }
                SettingsRow("Bring the window to the front") { Toggle("Bring the window to the front", isOn: $f.focusOnGrab).toggleStyle(.switch) }
            }
            AppListEditor("Ignored apps", apps: $f.ignored)
        }
    }
}

// MARK: - Focus follows mouse

/// Decides when the pointer has rested long enough on another window.
struct HoverFocus {
    var delay: TimeInterval
    private(set) var moved: TimeInterval?
    init(delay: TimeInterval) { self.delay = delay }
    mutating func mouseMoved(_ t: TimeInterval) { moved = t }
    mutating func cancel() { moved = nil }
    /// True once per rest.
    mutating func due(_ t: TimeInterval) -> Bool {
        guard let m = moved, t - m >= delay else { return false }
        moved = nil
        return true
    }
}

final class FocusFollowsMouseFeature: Feature {
    @Setting("focus-follows-mouse.delay") var delay = 0.3
    @Setting("focus-follows-mouse.ignored") var ignored: [String] = []
    private var timer: Timer?
    private var hover = HoverFocus(delay: 0.3)
    private var last = CGPoint.zero
    private var focused: CGWindowID?

    init() {
        super.init(FeatureInfo(
            id: "focus-follows-mouse", title: "Focus Follows Mouse",
            summary: "Focuses and raises the window under the pointer after a short pause.",
            icon: "cursorarrow.motionlines", category: .windows, permissions: [.accessibility], keywords: ["hover", "autoraise", "x11"],
            limitations: "The window is raised as well: macOS has no supported way to focus a window that stays behind others."))
    }
    override func start() throws { last = NSEvent.mouseLocation; timer = every(0.05) { [weak self] in self?.tick() } }
    override func stop() { timer?.invalidate(); timer = nil; hover.cancel(); focused = nil }

    private func tick() {
        let p = NSEvent.mouseLocation, t = ProcessInfo.processInfo.systemUptime
        if NSEvent.pressedMouseButtons != 0 { hover.cancel(); last = p; return }
        if p != last { last = p; hover.delay = delay; hover.mouseMoved(t); return }
        guard hover.due(t), NSEvent.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return }
        let list = WindowList.all()
        // An open menu belongs to the focused app: switching would close it.
        guard !list.contains(where: { $0.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) }) else { return }
        guard let w = WindowList.topmost(at: Screens.mouse, in: list) else { return }
        guard w.id != focused || Focus.frontPID != w.pid else { return }
        let app = NSRunningApplication(processIdentifier: w.pid)
        guard app?.activationPolicy == .regular, !ignored.contains(app?.bundleIdentifier ?? "") else { return }
        focused = w.id
        if Focus.frontPID == w.pid, list.first(where: { $0.pid == w.pid && $0.layer == 0 })?.id == w.id { return }
        Focus.window(pid: w.pid, id: w.id)
    }
    override var settingsView: AnyView? { AnyView(FocusFollowsSettings(f: self)) }
}

struct FocusFollowsSettings: View {
    @ObservedObject var f: FocusFollowsMouseFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(footer: "Paused while a mouse button, ⌘, ⌥ or ⌃ is held and while a menu is open.") {
                SliderRow("Delay", value: $f.delay, in: 0.1...2) { String(format: "%.1f s", $0) }
            }
            AppListEditor("Ignored apps", apps: $f.ignored)
        }
    }
}

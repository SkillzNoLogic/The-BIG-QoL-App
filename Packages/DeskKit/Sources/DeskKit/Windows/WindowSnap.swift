import AppKit
import SwiftUI
import QoLCore

final class WindowSnapFeature: Feature {
    @Setting("window-snap.gap") var gap = 0.0
    @Setting("window-snap.drag") var dragToEdge = true
    @Setting("window-snap.cycle") var cycling = true
    @Setting("window-snap.almost") var almost = 0.9
    @Setting("window-snap.ignored") var ignored: [String] = []
    @Setting("window-snap.disableSystemTiling") var disableSystemTiling = false

    private var memory = SnapMemory()
    private var taps: UUID?
    private var drag: Drag?
    private var overlay: FloatingPanel?
    private let prefs = PrefRecorder("window-snap.originals")
    private static let systemTiling = ["EnableTilingByEdgeDrag", "EnableTopTilingByEdgeDrag"].map { PrefKey("com.apple.WindowManager", $0) }

    private struct Drag {
        var window: WindowInfo, start: CGPoint, moving = false, lastCheck: TimeInterval = 0
        var target: (SnapAction, ScreenInfo)?
    }

    init() {
        super.init(FeatureInfo(
            id: "window-snap", title: "Window Snapping",
            summary: "Move windows to halves, thirds and quarters with shortcuts or by dragging to a screen edge.",
            icon: "rectangle.split.2x1", category: .windows, permissions: [.accessibility],
            keywords: ["tile", "tiling", "rectangle", "magnet", "resize", "half", "quarter", "maximize"],
            limitations: "Apps with a minimum or fixed window size keep it. Native full-screen windows cannot be snapped. If macOS's own edge tiling is on, both react to a drag."))
    }

    override func start() throws {
        taps = try EventHub.shared.add([.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] type, e in
            self?.mouse(type, e); return .pass
        }
        applySystemTiling()
    }
    override func stop() {
        EventHub.shared.remove(taps); taps = nil
        drag = nil; hideOverlay(); memory = SnapMemory()
        if isBeingDisabled { prefs.restoreAll() }
    }
    func applySystemTiling() {
        if disableSystemTiling { Self.systemTiling.forEach { prefs.set($0, false) } } else { prefs.restoreAll() }
    }
    private var engine: SnapEngine { SnapEngine(gap: gap, almostFraction: almost) }

    // MARK: Commands

    override var commands: [QoLCommand] {
        SnapAction.allCases.map { a in
            QoLCommand(id: "window-snap.\(a.rawValue)", title: a.title, subtitle: "Window", icon: a.icon,
                       keywords: ["window", "snap", "tile"], defaultHotkey: a.hotkey) { [weak self] in self?.perform(a) }
        }
    }

    func perform(_ action: SnapAction) {
        guard let pid = Focus.frontPID else { Toast.show("No window is focused", icon: "macwindow"); return }
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, ignored.contains(id) { return }
        let screens = Screens.current()
        background({ () -> (AXWindow, CGWindowID, CGRect, Bool)? in
            guard let w = AX.focusedWindow(pid), let f = w.frame else { return nil }
            return (w, w.id ?? CGWindowID(truncatingIfNeeded: CFHash(w.element)), f, w.isFullScreen)
        }) { [weak self] found in
            guard let self, isRunning else { return }
            guard let (w, id, frame, full) = found else { Toast.show("This app has no window to move", icon: "macwindow"); return }
            if full { Toast.show("Leave full screen first", icon: "macwindow"); return }
            apply(action, to: w, id: id, frame: frame, screens: screens, on: nil)
        }
    }

    private func apply(_ action: SnapAction, to w: AXWindow, id: CGWindowID, frame: CGRect, screens: [ScreenInfo], on forced: ScreenInfo?) {
        guard let screen = forced ?? SnapMath.screen(for: frame, in: screens) else { return }
        var target: CGRect?, step = 0, final = screen, stored = action
        switch action {
        case .restore:
            guard let o = memory.original(id) else { Toast.show("Nothing to restore", icon: "arrow.uturn.backward"); return }
            memory.forget(id)
            let home = SnapMath.screen(for: o, in: screens) ?? screen
            move(w, to: SnapMath.clamp(o, to: home.visible), visible: home.visible) { _ in }
            return
        case .nextDisplay, .previousDisplay:
            guard let n = SnapMath.neighbour(of: screen, in: screens, offset: action == .nextDisplay ? 1 : -1) else {
                Toast.show("Only one display", icon: "display"); return
            }
            final = n
            if let e = memory.snapped(id, current: frame) {
                stored = e.action; step = e.step
                target = engine.rect(e.action, in: n.visible, step: e.step, current: frame)
            }
            target = target ?? SnapMath.transfer(frame, from: screen.visible, to: n.visible)
        default:
            step = cycling && forced == nil ? memory.step(id, action, current: frame, screen: screen.id) : 0
            target = engine.rect(action, in: screen.visible, step: step, current: frame)
        }
        guard let target else { return }
        move(w, to: target, visible: final.visible) { [weak self] result in
            self?.memory.record(id, stored, step: step, before: frame, result: result ?? target, screen: final.id)
        }
    }

    private func move(_ w: AXWindow, to r: CGRect, visible: CGRect, then: @escaping @MainActor (CGRect?) -> Void) {
        background({ () -> CGRect? in
            guard let actual = w.setFrame(r) else { return nil }
            if let o = SnapMath.corrected(actual: actual, wanted: r, visible: visible) { w.setOrigin(o); return CGRect(origin: o, size: actual.size) }
            return actual
        }, then: then)
    }

    // MARK: Dragging

    private func mouse(_ type: CGEventType, _ e: CGEvent) {
        switch type {
        case .leftMouseDown:
            drag = nil
            guard dragToEdge, let w = WindowList.topmost(at: e.location, in: WindowList.all()) else { return }
            if let b = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier, ignored.contains(b) { return }
            drag = Drag(window: w, start: e.location)
        case .leftMouseDragged:
            guard var d = drag else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - d.lastCheck > 0.03, hypot(e.location.x - d.start.x, e.location.y - d.start.y) > 8 else { return }
            d.lastCheck = now
            if !d.moving {
                // The window follows the pointer at unchanged size: a title bar drag, not a resize or text selection.
                guard let b = WindowList.bounds(of: d.window.id) else { drag = nil; return }
                d.moving = b.origin != d.window.bounds.origin && b.size == d.window.bounds.size
                if b.size != d.window.bounds.size { drag = nil; return }
            }
            if d.moving {
                let zone = SnapEngine.dropZone(e.location, screens: Screens.current())
                if zone?.0 != d.target?.0 || zone?.1.id != d.target?.1.id { d.target = zone; preview(zone) }
            }
            drag = d
        case .leftMouseUp:
            defer { drag = nil; hideOverlay() }
            guard let d = drag, d.moving, let (action, screen) = d.target else { return }
            let pid = d.window.pid, id = d.window.id, before = d.window.bounds
            after(0.05) { [weak self] in // let the app finish its own drag first
                background({ AX.window(pid, id: id) }) { w in
                    guard let self, self.isRunning, let w else { return }
                    self.apply(action, to: w, id: id, frame: before, screens: Screens.current(), on: screen)
                }
            }
        default: break
        }
    }

    private func preview(_ zone: (SnapAction, ScreenInfo)?) {
        guard let (a, s) = zone, let r = engine.rect(a, in: s.visible) else { hideOverlay(); return }
        let p = overlay ?? FloatingPanel(size: r.size, level: .floating, clickThrough: true) { SnapPreview() }
        overlay = p
        p.setFrame(Screens.cocoa(r), display: true)
        p.orderFrontRegardless()
    }
    private func hideOverlay() { overlay?.orderOut(nil); overlay = nil }

    override var settingsView: AnyView? { AnyView(WindowSnapSettings(f: self)) }
}

struct SnapPreview: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.22))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 2)).padding(4)
    }
}

struct WindowSnapSettings: View {
    @ObservedObject var f: WindowSnapFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Snapping") {
                SettingsRow("Drag to screen edges", detail: "Edges give halves, corners quarters, the top maximizes, the bottom thirds.") {
                    Toggle("Drag to screen edges", isOn: $f.dragToEdge).toggleStyle(.switch)
                }
                SettingsRow("Repeat to change size", detail: "Pressing the same shortcut again steps through ½, ⅔ and ⅓.") {
                    Toggle("Repeat to change size", isOn: $f.cycling).toggleStyle(.switch)
                }
                SettingsRow("Turn off macOS edge tiling", detail: "Avoids two previews when you drag. Put back when you turn this off.") {
                    Toggle("Turn off macOS edge tiling", isOn: $f.disableSystemTiling).toggleStyle(.switch)
                        .onChange(of: f.disableSystemTiling) { if f.isRunning { f.applySystemTiling() } }
                }
                SliderRow("Gap between windows", value: $f.gap, in: 0...40) { "\(Int($0)) pt" }
                SliderRow("Almost maximize", value: $f.almost, in: 0.6...0.98) { "\(Int($0 * 100))%" }
            }
            SettingsGroup("Shortcuts", footer: "Change any of these on the Shortcuts page.") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                    ForEach(f.commands) { c in
                        HStack {
                            Image(systemName: c.icon).frame(width: 20).foregroundStyle(.secondary)
                            Text(c.title).lineLimit(1)
                            Spacer()
                            Text(HotkeyCenter.shared.binding(for: c)?.display ?? "–").foregroundStyle(.secondary).monospaced()
                        }.padding(.trailing, 12)
                    }
                }
            }
            AppListEditor("Ignored apps", apps: $f.ignored, footer: "Windows of these apps are never snapped.")
        }
    }
}

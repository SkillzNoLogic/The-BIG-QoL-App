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
    @Setting("window-snap.separateOuterGap") var separateOuterGap = false
    @Setting("window-snap.outerGap") var outerGap = 0.0
    @Setting("window-snap.cycleOrder") var cycleOrder = SnapCycle.halfTwoThirdsThird
    @Setting("window-snap.edgeSize") var edgeSize = 6.0
    @Setting("window-snap.cornerSize") var cornerSize = 140.0
    @Setting("window-snap.cornerZones") var cornerZones = true
    @Setting("window-snap.topEdge") var topEdge = SnapTopEdge.maximize
    @Setting("window-snap.bottomEdge") var bottomEdge = SnapBottomEdge.thirds
    @Setting("window-snap.dragModifier") var dragModifier = HoldKey.none
    @Setting("window-snap.showPreview") var showPreview = true
    @Setting("window-snap.previewColor") var previewColor = RGBA.accent
    @Setting("window-snap.previewFill") var previewFill = 0.22
    @Setting("window-snap.previewRadius") var previewRadius = 12.0
    @Setting("window-snap.toasts") var toasts = true
    @Setting("window-snap.sound") var sound = SoundChoice.none

    private var memory = SnapMemory()
    private var taps: UUID?
    private var drag: Drag?
    private var overlay: FloatingPanel?
    private let prefs = PrefRecorder("window-snap.originals")
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { [prefs.storageKey] }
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
    var engine: SnapEngine {
        SnapEngine(gap: gap, almostFraction: almost, outer: separateOuterGap ? outerGap : nil, sizes: cycleOrder.sizes)
    }
    private func say(_ text: String, _ icon: String) { Notify.toast(toasts, text, icon: icon) }

    // MARK: Commands

    override var commands: [QoLCommand] {
        SnapAction.allCases.map { a in
            QoLCommand(id: "window-snap.\(a.rawValue)", title: a.title, subtitle: "Window", icon: a.icon,
                       keywords: ["window", "snap", "tile"], defaultHotkey: a.hotkey) { [weak self] in self?.perform(a) }
        }
    }

    func perform(_ action: SnapAction) {
        guard let pid = Focus.frontPID else { say("No window is focused", "macwindow"); return }
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, ignored.contains(id) { return }
        let screens = Screens.current()
        background({ () -> (AXWindow, CGWindowID, CGRect, Bool)? in
            guard let w = AX.focusedWindow(pid), let f = w.frame else { return nil }
            return (w, w.id ?? CGWindowID(truncatingIfNeeded: CFHash(w.element)), f, w.isFullScreen)
        }) { [weak self] found in
            guard let self, isRunning else { return }
            guard let (w, id, frame, full) = found else { say("This app has no window to move", "macwindow"); return }
            if full { say("Leave full screen first", "macwindow"); return }
            apply(action, to: w, id: id, frame: frame, screens: screens, on: nil)
        }
    }

    private func apply(_ action: SnapAction, to w: AXWindow, id: CGWindowID, frame: CGRect, screens: [ScreenInfo], on forced: ScreenInfo?) {
        guard let screen = forced ?? SnapMath.screen(for: frame, in: screens) else { return }
        var target: CGRect?, step = 0, final = screen, stored = action
        switch action {
        case .restore:
            guard let o = memory.original(id) else { say("Nothing to restore", "arrow.uturn.backward"); return }
            memory.forget(id)
            let home = SnapMath.screen(for: o, in: screens) ?? screen
            sound.play()
            move(w, to: SnapMath.clamp(o, to: home.visible), visible: home.visible) { _ in }
            return
        case .nextDisplay, .previousDisplay:
            guard let n = SnapMath.neighbour(of: screen, in: screens, offset: action == .nextDisplay ? 1 : -1) else {
                say("Only one display", "display"); return
            }
            final = n
            if let e = memory.snapped(id, current: frame) {
                stored = e.action; step = e.step
                target = engine.rect(e.action, in: n.visible, step: e.step, current: frame)
            }
            target = target ?? SnapMath.transfer(frame, from: screen.visible, to: n.visible)
        default:
            step = cycling && forced == nil ? memory.step(id, action, current: frame, screen: screen.id, count: engine.sizes.count) : 0
            target = engine.rect(action, in: screen.visible, step: step, current: frame)
        }
        guard let target else { return }
        sound.play()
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
                let zone = dragModifier.isHeld(e.flags) ? dropZone(e.location, screens: Screens.current()) : nil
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

    func dropZone(_ p: CGPoint, screens: [ScreenInfo]) -> (SnapAction, ScreenInfo)? {
        SnapEngine.dropZone(p, screens: screens, edge: max(1, edgeSize), corner: cornerSize, top: topEdge, bottom: bottomEdge, corners: cornerZones)
    }

    private func preview(_ zone: (SnapAction, ScreenInfo)?) {
        guard showPreview, let (a, s) = zone, let r = engine.rect(a, in: s.visible)
        else { hideOverlay(); return }
        let style = SnapPreview(color: previewColor, fill: previewFill, radius: previewRadius)
        let p = overlay ?? FloatingPanel(size: r.size, level: .floating, clickThrough: true) { style }
        overlay = p
        p.setFrame(Screens.cocoa(r), display: true)
        p.orderFrontRegardless()
    }
    private func hideOverlay() { overlay?.orderOut(nil); overlay = nil }

    override var settingsView: AnyView? { AnyView(WindowSnapSettings(f: self).deskSettings()) }
}

struct SnapPreview: View {
    var color = RGBA.accent, fill = 0.22, radius = 12.0
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(color.with(alpha: fill).color)
            .glassSurface(shape, tint: color.with(alpha: 1).color)
            .overlay(shape.strokeBorder(color.with(alpha: 0.8).color, lineWidth: 1.5))
            .padding(4)
    }
}

struct WindowSnapSettings: View {
    @ObservedObject var f: WindowSnapFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Dragging", footer: "Edges give halves, corners quarters.") {
                ToggleRow("Drag to screen edges", isOn: $f.dragToEdge)
                if f.dragToEdge {
                    Group {
                        ChoiceRow("Only while holding", detail: "Require a key while dragging, so ordinary drags never snap.", value: $f.dragModifier, options: HoldKey.allCases, label: \.title)
                        ChoiceRow("Top edge", value: $f.topEdge, options: SnapTopEdge.allCases, label: \.title)
                        TabsRow("Bottom edge", value: $f.bottomEdge, options: SnapBottomEdge.allCases, label: \.title)
                        ToggleRow("Corners give quarters", isOn: $f.cornerZones)
                        if f.cornerZones { DetailSlider("Corner size", value: $f.cornerSize, in: 40...400) { "\(Int($0)) pt" }.rowTransition() }
                        DetailSlider("Edge sensitivity", value: $f.edgeSize, in: 1...40) { "\(Int($0)) pt" }
                        ToggleRow("Turn off macOS edge tiling", detail: "Avoids two previews when you drag. Put back when you turn this off.", isOn: $f.disableSystemTiling)
                            .onChange(of: f.disableSystemTiling) { if f.isRunning { f.applySystemTiling() } }
                    }
                    .rowTransition()
                }
            }
            .springAnimation(value: f.dragToEdge)
            .springAnimation(value: f.cornerZones)
            SettingsGroup("Layout", footer: "Gaps apply to every snapped half, third and quarter.") {
                DetailSlider("Gap between windows", value: $f.gap, in: 0...40) { "\(Int($0)) pt" }
                ToggleRow("Different gap at screen edges", detail: "Use its own margin between windows and the display edge.", isOn: $f.separateOuterGap)
                if f.separateOuterGap { DetailSlider("Screen edge margin", value: $f.outerGap, in: 0...60) { "\(Int($0)) pt" }.rowTransition() }
                DetailSlider("Almost maximize", value: $f.almost, in: 0.6...0.98) { "\(Int($0 * 100))%" }
            }
            .springAnimation(value: f.separateOuterGap)
            SettingsGroup("Repeating a shortcut") {
                ToggleRow("Repeat to change size", detail: "Pressing the same shortcut again steps through sizes.", isOn: $f.cycling)
                if f.cycling { TabsRow("Size order", value: $f.cycleOrder, options: SnapCycle.allCases, label: \.title).rowTransition() }
            }
            .springAnimation(value: f.cycling)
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
            SettingsGroup("Drop preview", footer: "Shows where a dragged window will land.") {
                ToggleRow("Show drop preview", isOn: $f.showPreview)
                if f.showPreview {
                    Group {
                        ColorRow("Preview colour", value: $f.previewColor, supportsOpacity: false)
                        DetailSlider("Preview fill", value: $f.previewFill, in: 0...0.8) { "\(Int($0 * 100))%" }
                        DetailSlider("Corner radius", value: $f.previewRadius, in: 0...30) { "\(Int($0)) pt" }
                        SnapPreview(color: f.previewColor, fill: f.previewFill, radius: f.previewRadius).frame(height: 56)
                            .accessibilityLabel("Preview")
                    }
                    .rowTransition()
                }
            }
            .springAnimation(value: f.showPreview)
            AppListEditor("Ignored apps", apps: $f.ignored, footer: "Windows of these apps are never snapped.")
            SettingsGroup("Feedback") {
                ToggleRow("Show messages", detail: "For example \u{201C}Nothing to restore\u{201D} or \u{201C}Only one display\u{201D}.", isOn: $f.toasts)
                SoundRow("Sound when snapping", value: $f.sound)
            }
        }
    }
}

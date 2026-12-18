import AppKit
import SwiftUI
import QoLCore

/// The green button under the pointer, found while the pointer rests on it, so that a click can be judged
/// at once without asking the app (which may be slow or hung) from inside the event tap.
struct GreenTarget: Equatable {
    var pid: pid_t, window: CGWindowID, windowBounds: CGRect, button: CGRect, fullScreen: Bool, bundleID: String
}

enum GreenFillLogic {
    static let buttonSubroles: Set<String> = ["AXZoomButton", "AXFullScreenButton"]

    /// Whether a mouse-down at `p` is a plain click on a known green button that we should take over.
    /// `under` is the window the window server reports at `p` right now: the hover result must still describe it.
    static func intercept(_ t: GreenTarget?, at p: CGPoint, under: WindowInfo?, option: Bool, excluded: [String]) -> Bool {
        guard let t, !option, !t.fullScreen, !excluded.contains(t.bundleID), t.button.insetBy(dx: -1, dy: -1).contains(p),
              let w = under, w.id == t.window, w.pid == t.pid, w.bounds == t.windowBounds else { return false }
        return true
    }

    static func fills(_ r: CGRect, _ v: CGRect, tolerance: CGFloat = 4) -> Bool {
        abs(r.minX - v.minX) <= tolerance && abs(r.minY - v.minY) <= tolerance && abs(r.maxX - v.maxX) <= tolerance && abs(r.maxY - v.maxY) <= tolerance
    }

    /// Fills the usable area; a second click puts back the frame from before, like the zoom button does.
    /// Returns the frame to apply and the frame to remember for the next click.
    static func plan(current: CGRect, visible: CGRect, previous: CGRect?) -> (frame: CGRect, remember: CGRect?) {
        if fills(current, visible) {
            if let previous, !fills(previous, visible) { return (previous, nil) }
            return (visible, nil)
        }
        return (visible, current)
    }
}

final class GreenFillFeature: Feature {
    @Setting("green-fill.excluded") var excluded: [String] = []
    private var tap: UUID?
    private var target: GreenTarget?
    private var pressed: GreenTarget?
    private var probing = false
    private var lastProbe: TimeInterval = 0
    private var windows: [WindowInfo] = []
    private var windowsAt: TimeInterval = 0
    private var previous: [CGWindowID: CGRect] = [:]

    init() {
        super.init(FeatureInfo(
            id: "green-fill", title: "Fill Screen with Green Button",
            summary: "The green button makes a window fill the screen instead of opening a separate full-screen Space. Option-click does what macOS normally does.",
            icon: "arrow.up.left.and.arrow.down.right", category: .windows, maturity: .beta, permissions: [.accessibility],
            keywords: ["zoom", "maximize", "full screen", "green", "traffic light", "space"],
            limitations: "The button is recognised while the pointer rests on it, so a click within a split second of a window appearing still goes full screen. The window fills the screen area not covered by the menu bar and Dock. Apps with a maximum or fixed size keep it. Clicking again puts the window back. Windows that are already full screen leave it normally."))
    }

    override func start() throws {
        tap = try EventHub.shared.add([.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp], priority: 40) { [weak self] t, e in
            self?.mouse(t, e) ?? .pass
        }
    }
    override func stop() {
        EventHub.shared.remove(tap); tap = nil
        target = nil; pressed = nil; probing = false; windows = []; previous = [:]
    }

    private func mouse(_ type: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let p = e.location
        switch type {
        case .mouseMoved:
            hover(p); return .pass
        case .leftMouseDown:
            pressed = nil
            guard let t = target, t.button.insetBy(dx: -1, dy: -1).contains(p) else { return .pass } // the common case costs nothing
            let under = WindowList.topmost(at: p, in: WindowList.all())
            guard GreenFillLogic.intercept(t, at: p, under: under, option: e.flags.contains(.maskAlternate), excluded: excluded) else { return .pass }
            pressed = t
            return .consume
        case .leftMouseDragged:
            return pressed == nil ? .pass : .consume
        case .leftMouseUp:
            guard let t = pressed else { return .pass }
            pressed = nil
            if t.button.insetBy(dx: -3, dy: -3).contains(p) { fill(t) } // released elsewhere: cancelled, like any button
            return .consume
        default: return .pass
        }
    }

    /// Throttled. Only asks Accessibility when the pointer is in the traffic-light corner of a window.
    private func hover(_ p: CGPoint) {
        if let t = target, t.button.contains(p) { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard !probing, now - lastProbe > 0.05 else { return }
        lastProbe = now
        if now - windowsAt > 0.5 { windows = WindowList.all(); windowsAt = now }
        guard Self.inCorner(p, WindowList.topmost(at: p, in: windows)) else { target = nil; return }
        windows = WindowList.all(); windowsAt = now // fresh bounds for the window we describe
        guard let w = WindowList.topmost(at: p, in: windows), Self.inCorner(p, w) else { target = nil; return }
        let app = NSRunningApplication(processIdentifier: w.pid)
        guard app?.activationPolicy == .regular else { target = nil; return }
        let bundle = app?.bundleIdentifier ?? ""
        probing = true
        background({ Self.probe(pid: w.pid, at: p) }) { [weak self] r in
            guard let self else { return }
            probing = false
            guard isRunning else { return }
            target = r.map { GreenTarget(pid: w.pid, window: w.id, windowBounds: w.bounds, button: $0.button, fullScreen: $0.fullScreen, bundleID: bundle) }
        }
    }
    private static func inCorner(_ p: CGPoint, _ w: WindowInfo?) -> Bool {
        guard let w else { return false }
        return p.x - w.bounds.minX < 100 && p.y - w.bounds.minY < 60
    }

    /// Accessibility hit test. Blocks: call on `AX.queue`.
    nonisolated static func probe(pid: pid_t, at p: CGPoint) -> (button: CGRect, fullScreen: Bool)? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AX.app(pid), Float(p.x), Float(p.y), &hit) == .success, let hit,
              GreenFillLogic.buttonSubroles.contains(AX.string(hit, kAXSubroleAttribute) ?? ""), let f = AX.frame(hit) else { return nil }
        return (f, AX.element(hit, kAXWindowAttribute).map { AX.bool($0, "AXFullScreen") } ?? false)
    }

    private func fill(_ t: GreenTarget) {
        let screens = Screens.current(), prev = previous[t.window]
        background({ () -> (CGRect?, Bool)? in
            guard let w = AX.window(t.pid, id: t.window), let f = w.frame, let s = SnapMath.screen(for: f, in: screens) else { return nil }
            let plan = GreenFillLogic.plan(current: f, visible: s.visible, previous: prev)
            guard let actual = w.setFrame(plan.frame) else { return nil }
            if let o = SnapMath.corrected(actual: actual, wanted: plan.frame, visible: s.visible) { w.setOrigin(o) }
            return (plan.remember, true)
        }) { [weak self] r in
            guard let self, isRunning else { return }
            guard let r else { Toast.show("This window cannot be resized", icon: "macwindow"); return }
            if previous.count > 100 { previous = [:] }
            previous[t.window] = r.0
        }
    }

    override var settingsView: AnyView? { AnyView(GreenFillSettings(f: self)) }
}

struct GreenFillSettings: View {
    @ObservedObject var f: GreenFillFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(footer: "Click the green button to fill the screen, click it again to put the window back. Hold Option while clicking for macOS's usual behaviour.") {
                SettingsRow("Option-click") { Text("Normal macOS behaviour").foregroundStyle(.secondary) }
            }
            AppListEditor("Leave alone", apps: $f.excluded, footer: "In these apps the green button works as macOS intends, for example games or video players you want in their own Space.")
        }
    }
}

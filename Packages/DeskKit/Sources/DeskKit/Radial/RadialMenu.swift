import AppKit
import SwiftUI
import Carbon.HIToolbox
import QoLCore

final class RadialMenuFeature: Feature {
    @Setting("radial-menu.config") var config = RadialConfig.starter
    @Setting("radial-menu.mouseTrigger") var mouseTrigger = RadialMouseTrigger.off
    @Setting("radial-menu.modifier") var modifier = ModifierChoice.controlOption
    @Setting("radial-menu.mouseIgnored") var mouseIgnored: [String] = []
    @Setting("radial-menu.size") var size = 1.0
    @Setting("radial-menu.highlight") var highlight = RGBA.accent
    @Setting("radial-menu.labels") var labels = RadialLabels.automatic
    @Setting("radial-menu.inner") var innerFraction = 0.3
    @Setting("radial-menu.shadow") var shadow = true
    @Setting("radial-menu.opacity") var opacity = 1.0
    @Setting("radial-menu.centreText") var showCentre = true
    @Setting("radial-menu.animate") var animate = true
    @Setting("radial-menu.placement") var placement = RadialPlacement.pointer
    @Setting("radial-menu.tapTime") var tapTime = RadialHold.tapTime
    @Setting("radial-menu.scroll") var scrollSelects = true
    @Setting("radial-menu.sound") var sound = SoundChoice.none

    /// The open wheel; nil when closed.
    @Published var nav: RadialNavigator?
    private var panel: FloatingPanel?
    private var openTap: UUID?
    private var mouseTap: UUID?
    let icons = RadialIcons()

    // Gesture state of the open wheel.
    private enum Source: Equatable { case key(CGKeyCode, CGEventFlags), mouse(RadialMouseTrigger), sticky }
    private var source = Source.sticky
    private var openedAt = Date()
    private var moved = false
    /// Wheel centre in Cocoa coordinates, and the primary display's height for flipping event locations.
    private var centre = CGPoint.zero
    private var primaryHeight: CGFloat = 0
    /// A button pressed on the open wheel, acted on when it is let go.
    private var pressed: (down: CGEventType, up: CGEventType)?
    /// The trigger button's release when the wheel closed while it was still held.
    private var swallowUp: CGEventType?

    static let showID = "radial-menu.show"
    var radius: CGFloat { 118 * CGFloat(size) }
    var deadZone: CGFloat { radius * CGFloat(innerFraction) }
    var style: RadialStyle {
        RadialStyle(highlight: highlight, labels: labels, innerFraction: CGFloat(innerFraction), shadow: shadow, opacity: opacity, showCentre: showCentre)
    }

    init() {
        super.init(FeatureInfo(
            id: "radial-menu", title: "Radial Menu",
            summary: "A wheel of actions around the pointer: open apps, files and links, send shortcuts, run commands and Shortcuts. Different wheels per app.",
            icon: "circle.circle", category: .windows, permissions: [.accessibility],
            keywords: ["pie menu", "wheel", "radial", "launcher", "gesture", "middle click"],
            limitations: "Hold the shortcut and let go over a slice, or tap it and click. A mouse trigger takes that button away from every app except the ones you exclude. Keyboard shortcuts are sent to the frontmost app as if typed; secure text fields ignore them. Running a Shortcut uses the shortcuts tool, which can take a moment to start."))
    }

    override func start() throws { try installMouseTrigger() }
    override func stop() {
        close()
        EventHub.shared.remove(mouseTap); mouseTap = nil
        icons.clear()
    }

    /// Called again when the trigger setting changes.
    func installMouseTrigger() throws {
        EventHub.shared.remove(mouseTap); mouseTap = nil
        guard let down = mouseTrigger.downType, let up = mouseTrigger.upType else { return }
        mouseTap = try EventHub.shared.add([down, up], priority: 30) { [weak self] t, e in self?.mouse(t, e) ?? .pass }
    }
    func applyMouseTrigger() {
        guard isRunning else { return }
        do { try installMouseTrigger() } catch { fail(error.localizedDescription) }
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: Self.showID, title: "Show Radial Menu", subtitle: "Radial Menu", icon: "circle.circle", keywords: ["pie", "wheel"],
                    defaultHotkey: Hotkey(kVK_ANSI_R, [.control, .option])) { [weak self] in self?.hotkeyPressed() }]
    }
    var showCommand: QoLCommand { commands[0] }

    // MARK: Opening and closing

    private func hotkeyPressed() {
        if nav != nil { if source == .sticky || moved { close() }; return }
        // Held when the shortcut's key is still down (not when run from the launcher or a URL).
        if let k = HotkeyCenter.shared.binding(for: showCommand), !Settings.isTesting,
           CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(k.keyCode)) {
            open(.key(CGKeyCode(k.keyCode), k.eventFlags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])))
        } else { open(.sticky) }
    }

    private func open(_ how: Source) {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let p = config.profile(for: front)
        guard !p.slices.isEmpty else { Toast.show("The radial menu has no slices yet. Add some in its settings.", icon: "circle.circle"); return }
        source = how; openedAt = Date(); moved = false; swallowUp = nil; pressed = nil
        nav = RadialNavigator(title: p.name, slices: p.slices)
        primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        do {
            openTap = try EventHub.shared.add([.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                               .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                                               .scrollWheel], priority: 300) { [weak self] t, e in self?.event(t, e) ?? .pass }
        } catch { nav = nil; Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); return }
        let at = placement == .screenCentre ? (NSScreen.underMouse?.frame.center ?? NSEvent.mouseLocation) : NSEvent.mouseLocation
        show(at: at)
    }

    private func show(at point: CGPoint) {
        let side = (radius + 14) * 2
        var origin = CGPoint(x: point.x - side / 2, y: point.y - side / 2)
        // Keep the wheel on screen; its centre then is not exactly under the pointer.
        if let v = (NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main)?.frame {
            origin.x = min(max(origin.x, v.minX), v.maxX - side); origin.y = min(max(origin.y, v.minY), v.maxY - side)
        }
        centre = CGPoint(x: origin.x + side / 2, y: origin.y + side / 2)
        let p = FloatingPanel(size: CGSize(width: side, height: side), level: .popUpMenu, clickThrough: true) { RadialPanelView(f: self) }
        p.setFrameOrigin(origin); p.orderFrontRegardless()
        panel = p
    }

    func close() {
        if case .mouse(let t) = source { swallowUp = t.upType } // still held: its release is ours
        if let p = pressed { swallowUp = p.up }
        source = .sticky; pressed = nil
        EventHub.shared.remove(openTap); openTap = nil
        panel?.orderOut(nil); panel = nil
        nav = nil
    }

    // MARK: Input

    private func mouse(_ type: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        if nav != nil { return .pass } // the open wheel's own handler runs first
        if type == mouseTrigger.upType {
            if swallowUp == type { swallowUp = nil; return .consume }
            return .pass
        }
        let button = e.getIntegerValueField(.mouseEventButtonNumber)
        guard mouseTrigger.matchesDown(type, button: button, flags: e.flags, modifier: modifier) else { return .pass }
        if let b = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, mouseIgnored.contains(b) { return .pass }
        open(.mouse(mouseTrigger))
        return nav == nil ? .pass : .consume
    }

    /// Pointer relative to the wheel centre, y-up.
    private func offset(_ e: CGEvent) -> CGVector {
        let l = e.location
        return CGVector(dx: l.x - centre.x, dy: (primaryHeight - l.y) - centre.y)
    }
    private func hit(_ e: CGEvent, outer: Bool) -> (index: Int?, inside: Bool) {
        let v = offset(e), r = (v.dx * v.dx + v.dy * v.dy).squareRoot()
        let i = RadialGeometry.slice(dx: v.dx, dy: v.dy, count: nav?.slices.count ?? 0, deadZone: deadZone, outer: outer ? radius + 10 : nil)
        return (i, r <= radius + 10)
    }

    private func event(_ type: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        guard nav != nil else { return .pass }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let i = hit(e, outer: false).index
            if i != nil { moved = true }
            if i != nav?.selected { nav?.hover(i) }
            return .pass
        case .keyDown: return key(e)
        case .keyUp:
            if case .key(let code, _) = source, e.getIntegerValueField(.keyboardEventKeycode) == Int64(code) { release() }
            return .pass
        case .flagsChanged:
            if case .key(_, let flags) = source, !flags.isEmpty, e.flags.intersection(flags) != flags { release() }
            return .pass
        case .scrollWheel:
            guard scrollSelects else { return .consume }
            let d = e.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            if d != 0 { perform(nav?.handle(d < 0 ? .next : .previous) ?? .nothing) }
            return .consume
        default: break
        }
        // Buttons act when let go, so that no stray release reaches the app below.
        if let p = pressed, type == p.up {
            pressed = nil
            let (i, inside) = hit(e, outer: true)
            switch p.down {
            case .leftMouseDown: if let i { activate(i) } else if inside { perform(nav?.back() ?? .close) }
            case .rightMouseDown: perform(nav?.back() ?? .close)
            default: close()
            }
            return .consume
        }
        if case .mouse(let t) = source, type == t.upType { release(); return .consume }
        guard let up = Self.upType[type] else { return .pass }
        guard hit(e, outer: true).inside else { close(); return .pass } // a click elsewhere closes and still reaches what was clicked
        pressed = (type, up)
        return .consume
    }
    private static let upType: [CGEventType: CGEventType] = [.leftMouseDown: .leftMouseUp, .rightMouseDown: .rightMouseUp, .otherMouseDown: .otherMouseUp]

    /// Let go of the shortcut or the mouse button that opened the wheel.
    private func release() {
        guard nav != nil, source != .sticky else { return }
        let outcome = RadialHold.release(heldFor: Date().timeIntervalSince(openedAt), selected: nav?.selected, moved: moved, tapTime: tapTime)
        source = .sticky
        switch outcome {
        case .stayOpen: break
        case .close: close()
        case .activate(let i): activate(i)
        }
    }

    private func key(_ e: CGEvent) -> EventHub.Verdict {
        let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
        if case .key(let held, _) = source, code == Int(held) { return .consume } // the shortcut's own repeat
        if source == .sticky, let k = HotkeyCenter.shared.binding(for: showCommand), code == Int(k.keyCode),
           e.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]) == k.eventFlags {
            close(); return .consume // pressed again: toggle off
        }
        let k: RadialNavigator.Key?
        switch code {
        case kVK_UpArrow: k = .up; case kVK_DownArrow: k = .down; case kVK_LeftArrow: k = .left; case kVK_RightArrow: k = .right
        case kVK_Tab: k = e.flags.contains(.maskShift) ? .previous : .next
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space: k = .enter
        case kVK_Escape: k = .escape
        case kVK_Delete: k = .back
        case kVK_ANSI_Minus: k = .number(11); case kVK_ANSI_Equal: k = .number(12)
        default: k = Self.digits[code].map { .number($0) }
        }
        if let k { perform(nav?.handle(k) ?? .nothing) }
        return .consume // nothing typed while the wheel is open reaches the app
    }
    private static let digits: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5, kVK_ANSI_6: 6, kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9, kVK_ANSI_0: 0,
        kVK_ANSI_Keypad1: 1, kVK_ANSI_Keypad2: 2, kVK_ANSI_Keypad3: 3, kVK_ANSI_Keypad4: 4, kVK_ANSI_Keypad5: 5, kVK_ANSI_Keypad6: 6,
        kVK_ANSI_Keypad7: 7, kVK_ANSI_Keypad8: 8, kVK_ANSI_Keypad9: 9, kVK_ANSI_Keypad0: 0,
    ]

    func activate(_ i: Int) { perform(nav?.activate(i) ?? .nothing) }

    private func perform(_ effect: RadialNavigator.Effect) {
        switch effect {
        case .nothing: break
        case .pushed, .popped: source = .sticky; moved = false
        case .close: close()
        case .run(let s):
            close()
            // Out of the event tap first: a slow action or a confirmation must not stall input.
            after(0) { [weak self] in self?.sound.play(); self?.run(s.action, label: s.label) }
        }
    }

    // MARK: Running

    func run(_ a: RadialAction, label: String) {
        guard !Settings.isTesting else { return }
        switch a {
        case .app(let id):
            guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return report("\(label): the app \(id) is not installed") }
            NSWorkspace.shared.openApplication(at: u, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { Task { @MainActor in Self.report("\(label): \(error.localizedDescription)") } }
            }
        case .file(let path):
            guard !path.isEmpty else { return report("\(label): no file chosen") }
            let u = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            background(DispatchQueue.global(qos: .userInitiated), { FileManager.default.fileExists(atPath: u.path) }) { exists in
                guard exists else { return Self.report("\(label): \((path as NSString).abbreviatingWithTildeInPath) no longer exists") }
                NSWorkspace.shared.open(u)
            }
        case .url(let s):
            guard let u = RadialAction.normalizedURL(s) else { return report("\(label): “\(s)” is not a link that can be opened") }
            NSWorkspace.shared.open(u, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { Task { @MainActor in Self.report("\(label): \(error.localizedDescription)") } }
            }
        case .command(let id):
            let refs = FeatureRegistry.shared.commands.map { RadialCommandGate.Ref(id: $0.id, title: $0.title, isDestructive: $0.isDestructive) }
            switch RadialCommandGate.decide(id, among: refs) {
            case .refused: report("\(label): the radial menu cannot run itself")
            case .unavailable: report("\(label): this command is not available. Is its feature on?")
            case .run: FeatureRegistry.shared.run(command: id)
            case .confirm(let title):
                if confirm("Run “\(title)”?", "This command changes or removes things and cannot be undone from the radial menu.", button: "Run") {
                    FeatureRegistry.shared.run(command: id)
                }
            }
        case .keys(let k):
            // A moment for the shortcut that opened the wheel to be let go.
            after(0.05) { Synth.key(CGKeyCode(k.keyCode), flags: k.eventFlags) }
        case .shortcut(let name):
            guard !name.isEmpty else { return report("\(label): no shortcut chosen") }
            Task { @MainActor in
                let r = await Shell.run("/usr/bin/shortcuts", ["run", name], timeout: 300)
                if !r.ok {
                    let why = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    Self.report("Shortcut “\(name)” failed\(why.isEmpty ? "" : ": \(why)")")
                }
            }
        case .submenu: break
        }
    }
    private func report(_ s: String) { Self.report(s) }
    private static func report(_ s: String) { Log.error("radial-menu: \(s)"); Toast.show(s, icon: "exclamationmark.triangle") }

    override var settingsView: AnyView? { AnyView(RadialSettings(f: self).deskSettings()) }
}

/// App and file icons for the open wheel, loaded once per app.
@MainActor final class RadialIcons {
    private var cache: [String: NSImage] = [:]
    func app(_ bundleID: String) -> NSImage? {
        if let i = cache[bundleID] { return i }
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let i = NSWorkspace.shared.icon(forFile: u.path); cache[bundleID] = i
        return i
    }
    func clear() { cache = [:] }
}

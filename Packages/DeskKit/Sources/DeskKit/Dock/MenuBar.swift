import AppKit
import SwiftUI
import QoLCore

enum MenuBarLogic {
    static let collapsedLength: CGFloat = 10_000
    /// The divider has to be left of the arrow, otherwise expanding it would push the arrow away as well.
    static func canCollapse(divider: CGRect?, arrow: CGRect?) -> Bool {
        guard let d = divider, let a = arrow, d.width > 0, a.width > 0 else { return false }
        return d.minX < a.minX && abs(d.midY - a.midY) < 60
    }
    /// After growing the divider macOS must really have made room, or the trick does not work in this version.
    static func didCollapse(divider: CGRect?, screenWidth: CGFloat) -> Bool { (divider?.width ?? 0) > screenWidth * 0.9 || (divider?.minX ?? 0) < -100 }
}

final class MenuBarManagerFeature: Feature {
    @Setting("menu-bar-manager.autoCollapse") var autoCollapse = true
    @Setting("menu-bar-manager.delay") var delay = 10.0
    @Setting("menu-bar-manager.hover") var showOnHover = false
    @Setting("menu-bar-manager.collapsed") var startCollapsed = false
    @Setting("menu-bar-manager.spacingOn") var spacingOn = false
    @Setting("menu-bar-manager.spacing") var spacing = 8
    @Published private(set) var collapsed = false
    @Published private(set) var problem: String?
    private var arrow: NSStatusItem?, divider: NSStatusItem?
    private var timer: Timer?, idleSince: TimeInterval = 0
    private let prefs = PrefRecorder("menu-bar-manager.originals")
    private let target = ClickTarget()
    private static let keys = [PrefKey("-g", "NSStatusItemSpacing", host: .current), PrefKey("-g", "NSStatusItemSelectionPadding", host: .current)]
    private final class ClickTarget: NSObject { var action: (() -> Void)?; @objc func fire() { action?() } }

    init() {
        super.init(FeatureInfo(
            id: "menu-bar-manager", title: "Menu Bar Organizer",
            summary: "Hides menu bar icons behind an arrow and changes the space between them.",
            icon: "menubar.rectangle", category: .system, maturity: .experimental, keywords: ["hidden bar", "bartender", "ice", "status item", "spacing"],
            limitations: "Hold ⌘ and drag the icons you want to hide to the left of the thin divider. This works by making the divider very wide, which pushes icons off screen. macOS owns the layout: if a version stops allowing that, you see a message here and nothing is hidden. Clock and Control Center always stay. Spacing applies to each app when it is next opened, and fully after logging in again."))
    }
    override func start() throws {
        guard !Settings.isTesting else { return }
        let bar = NSStatusBar.system
        let a = bar.statusItem(withLength: 22); a.autosaveName = "qol-menu-arrow"
        let d = bar.statusItem(withLength: 12); d.autosaveName = "qol-menu-divider" // created second, so macOS puts it to the left
        target.action = { [weak self] in self?.toggle() }
        a.button?.target = target; a.button?.action = #selector(ClickTarget.fire)
        arrow = a; divider = d
        draw()
        timer = every(0.25) { [weak self] in self?.tick() }
        applySpacing()
        if startCollapsed { after(1) { [weak self] in if self?.isRunning == true { self?.setCollapsed(true) } } }
    }
    override func stop() {
        timer?.invalidate(); timer = nil; target.action = nil
        for i in [divider, arrow].compactMap({ $0 }) { NSStatusBar.system.removeStatusItem(i) }
        arrow = nil; divider = nil; collapsed = false; problem = nil
        if isBeingDisabled { prefs.restoreAll() }
    }
    func applySpacing() {
        if spacingOn { prefs.set(Self.keys[0], spacing); prefs.set(Self.keys[1], max(2, spacing / 2)) } else { prefs.restoreAll() }
    }
    private func draw() {
        arrow?.button?.image = NSImage(systemSymbolName: collapsed ? "chevron.left" : "chevron.right", accessibilityDescription: collapsed ? "Show hidden icons" : "Hide icons")
        divider?.button?.title = collapsed ? "" : "|"
        divider?.button?.appearsDisabled = true
        divider?.button?.toolTip = "Icons to the left of this line are hidden"
    }
    func toggle() { setCollapsed(!collapsed); startCollapsed = collapsed || (autoCollapse && startCollapsed) }

    func setCollapsed(_ on: Bool) {
        guard on != collapsed, let divider else { return }
        if on {
            guard MenuBarLogic.canCollapse(divider: divider.button?.window?.frame, arrow: arrow?.button?.window?.frame) else {
                problem = "Hold ⌘ and drag the divider line to the left of the arrow first."; Toast.show(problem!, icon: "menubar.rectangle"); return
            }
        }
        collapsed = on; problem = nil
        divider.length = on ? MenuBarLogic.collapsedLength : 12
        draw(); idleSince = ProcessInfo.processInfo.systemUptime
        guard on else { return }
        after(0.7) { [weak self] in
            guard let self, collapsed else { return }
            let w = NSScreen.screens.map(\.frame.width).max() ?? 0
            if !MenuBarLogic.didCollapse(divider: self.divider?.button?.window?.frame, screenWidth: w) {
                setCollapsed(false)
                problem = "This version of macOS does not let the icons be pushed away."
            }
        }
    }
    private func tick() {
        let p = NSEvent.mouseLocation, now = ProcessInfo.processInfo.systemUptime
        let inBar = NSScreen.screens.contains { s in s.frame.contains(p) && p.y > s.frame.maxY - max(24, s.frame.maxY - s.visibleFrame.maxY) && p.x > s.frame.midX }
        if collapsed { if showOnHover, inBar { setCollapsed(false) } }
        else if inBar || NSEvent.pressedMouseButtons != 0 || NSEvent.modifierFlags.contains(.command) { idleSince = now }
        else if autoCollapse, startCollapsed || showOnHover, problem == nil, now - idleSince > (showOnHover ? min(delay, 2) : delay) { setCollapsed(true) }
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "menu-bar-manager.toggle", title: "Show or Hide Menu Bar Icons", subtitle: "Menu Bar", icon: "menubar.rectangle") { [weak self] in self?.toggle() }]
    }
    override var settingsView: AnyView? { AnyView(MenuBarSettings(f: self)) }
}

struct MenuBarSettings: View {
    @ObservedObject var f: MenuBarManagerFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Hidden icons", footer: "Hold ⌘ and drag icons to the left of the line | in the menu bar. Click the arrow to hide or show them.") {
                if let p = f.problem { Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                SettingsRow("Show while pointing at the menu bar") { Toggle("Show while pointing at the menu bar", isOn: $f.showOnHover).toggleStyle(.switch) }
                SettingsRow("Hide again by itself") { Toggle("Hide again by itself", isOn: $f.autoCollapse).toggleStyle(.switch) }
                if f.autoCollapse { SliderRow("After", value: $f.delay, in: 2...60) { "\(Int($0)) s" } }
                Button(f.collapsed ? "Show Icons" : "Hide Icons") { f.toggle() }.disabled(!f.isRunning)
            }
            SettingsGroup("Spacing", footer: "Log out and in again to see it everywhere.") {
                SettingsRow("Change the space between icons") { Toggle("Change the space between icons", isOn: $f.spacingOn).toggleStyle(.switch).onChange(of: f.spacingOn) { if f.isRunning { f.applySpacing() } } }
                if f.spacingOn {
                    Stepper("Space: \(f.spacing) pt (macOS uses about 16)", value: $f.spacing, in: 0...24).onChange(of: f.spacing) { if f.isRunning { f.applySpacing() } }
                }
            }
        }
    }
}

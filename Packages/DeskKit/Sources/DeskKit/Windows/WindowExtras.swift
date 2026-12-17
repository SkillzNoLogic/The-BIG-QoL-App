import AppKit
import SwiftUI
import QoLCore

// MARK: - Tile all

final class TileAllFeature: Feature {
    @Setting("tile-all.gap") var gap = 8.0
    init() {
        super.init(FeatureInfo(
            id: "tile-all", title: "Tile All Windows",
            summary: "Arranges all windows of a display or app in a grid, columns, rows or a cascade.",
            icon: "square.grid.2x2", category: .windows, permissions: [.accessibility], keywords: ["arrange", "cascade", "grid"],
            limitations: "Only windows of the current Space. Apps with a minimum size may overlap when there are many."))
    }
    override var commands: [QoLCommand] {
        TileLayout.allCases.flatMap { l in
            [QoLCommand(id: "tile-all.\(l.rawValue)", title: "Tile Display: \(l.title)", subtitle: "Window", icon: "square.grid.2x2") { [weak self] in self?.tile(l, appOnly: false) },
             QoLCommand(id: "tile-all.app-\(l.rawValue)", title: "Tile App Windows: \(l.title)", subtitle: "Window", icon: "square.grid.2x2") { [weak self] in self?.tile(l, appOnly: true) }]
        }
    }
    func tile(_ l: TileLayout, appOnly: Bool) {
        let screens = Screens.current(), front = Focus.frontPID, gap = gap
        guard let screen = screens.first(where: { $0.frame.contains(Screens.mouse) }) ?? screens.first else { return }
        let apps = WindowCatalog.apps().filter { !$0.hidden && (!appOnly || $0.pid == front) }
        background({ () -> Int in
            let items = WindowCatalog.load(apps).filter { !$0.minimized && !$0.otherSpace && (appOnly || SnapMath.screen(for: $0.bounds, in: screens)?.id == screen.id) }
            let windows = items.compactMap { i in AX.window(i.pid, id: i.id) }.filter { !$0.isFullScreen && $0.isStandard }
            for (w, r) in zip(windows, l.rects(windows.count, in: screen.visible, gap: gap)) { w.setFrame(r) }
            if l == .cascade { windows.forEach { $0.raise() } }
            return windows.count
        }) { n in if n == 0 { Toast.show("No windows to arrange", icon: "square.grid.2x2") } }
    }
    override var settingsView: AnyView? { AnyView(TileAllSettings(f: self)) }
}

struct TileAllSettings: View {
    @ObservedObject var f: TileAllFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Arrange the display under the pointer", footer: "Also available as commands in the launcher and as shortcuts.") {
                HStack { ForEach(TileLayout.allCases, id: \.self) { l in Button(l.title) { f.tile(l, appOnly: false) } } }.disabled(!f.isRunning)
                SliderRow("Gap", value: $f.gap, in: 0...40) { "\(Int($0)) pt" }
            }
        }
    }
}

// MARK: - Tidy commands

final class WindowTidyFeature: Feature {
    init() {
        super.init(FeatureInfo(
            id: "window-tidy", title: "Tidy Windows",
            summary: "Commands to minimize everything else, hide other apps or show the desktop.",
            icon: "rectangle.compress.vertical", category: .windows, permissions: [.accessibility], keywords: ["minimize", "minimise", "desktop", "declutter"],
            limitations: "Showing the desktop uses the Dock's private command, the same one as the macOS gesture."))
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "window-tidy.minimize-others", title: "Minimize Other Windows", subtitle: "Window", icon: "minus.rectangle") { Self.minimize(keepFocused: true) },
         QoLCommand(id: "window-tidy.minimize-all", title: "Minimize All Windows", subtitle: "Window", icon: "minus.rectangle") { Self.minimize(keepFocused: false) },
         QoLCommand(id: "window-tidy.restore-all", title: "Restore Minimized Windows", subtitle: "Window", icon: "plus.rectangle") {
             let apps = WindowCatalog.apps()
             background({ apps.forEach { AX.windows($0.pid).filter(\.isMinimized).forEach { $0.setMinimized(false) } } })
         },
         QoLCommand(id: "window-tidy.hide-others", title: "Hide Other Apps", subtitle: "Window", icon: "eye.slash") {
             let front = Focus.frontPID
             NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != front && $0.processIdentifier != getpid() }.forEach { $0.hide() }
         },
         QoLCommand(id: "window-tidy.show-desktop", title: "Show Desktop", subtitle: "Window", icon: "menubar.dock.rectangle") { Self.showDesktop() }]
    }
    static func minimize(keepFocused: Bool, then: (@MainActor () -> Void)? = nil) {
        let front = Focus.frontPID, apps = WindowCatalog.apps()
        background({
            let keep = keepFocused ? front.flatMap { AX.focusedWindow($0) } : nil
            for a in apps where !a.hidden {
                for w in AX.windows(a.pid) where w.isStandard && !w.isMinimized && !w.isFullScreen {
                    if let keep, CFEqual(keep.element, w.element) { continue }
                    w.setMinimized(true)
                }
            }
        }) { then?() }
    }
    static func showDesktop() {
        guard !Settings.isTesting else { return }
        typealias Send = @convention(c) (CFString, Int32) -> Void
        if let send = Private.symbol("CoreDockSendNotification", as: Send.self) { send("com.apple.showdesktop.awake" as CFString, 0) }
        else { Task { _ = await Shell.run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", ["1"]) } }
    }
    override var settingsView: AnyView? {
        AnyView(SettingsGroup("Commands", footer: "Run these from the launcher, or give them a shortcut.") {
            ForEach(commands) { c in HStack { Image(systemName: c.icon).frame(width: 20).foregroundStyle(.secondary); Text(c.title) } }
        })
    }
}

// MARK: - Borderless

enum BorderlessMath {
    /// Window frame which puts the title bar behind the covered menu bar (or above the display when there is none).
    static func frame(display: CGRect, menuBar: CGFloat, titleBar: CGFloat) -> CGRect {
        let top = display.minY + menuBar - titleBar
        return CGRect(x: display.minX, y: top, width: display.width, height: display.maxY - top)
    }
    /// How much of the title bar can still be seen below the covered strip.
    static func visibleTitleBar(actual: CGRect, display: CGRect, menuBar: CGFloat, titleBar: CGFloat) -> CGFloat {
        max(0, min(actual.minY + titleBar - (display.minY + menuBar), titleBar))
    }
}

final class BorderlessFeature: Feature {
    @Setting("borderless.titleBar") var titleBar = 28.0
    @Setting("borderless.backdrop") var backdrop = true
    private struct Active { var pid: pid_t, id: CGWindowID, original: CGRect; var panels: [NSPanel] }
    private var active: Active?
    private var observers = Observers()
    private var timer: Timer?

    init() {
        super.init(FeatureInfo(
            id: "borderless", title: "Borderless Window",
            summary: "Makes the focused window fill the display with its title bar tucked away, on a black backdrop.",
            icon: "rectangle.dashed", category: .windows, maturity: .experimental, permissions: [.accessibility], keywords: ["game", "full screen", "windowed"],
            limitations: "macOS does not let one app remove another's title bar. This hides it behind a black strip over the menu bar instead. Apps that refuse to resize, keep an aspect ratio or force themselves below the menu bar (many games, System Settings, Calculator) stay framed, and you are told when that happens. Toolbars that are part of the title bar are hidden with it or remain, depending on the height you set."))
    }
    override func start() throws {}
    override func stop() { restore() }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "borderless.toggle", title: "Toggle Borderless Window", subtitle: "Window", icon: "rectangle.dashed") { [weak self] in self?.toggle() }]
    }
    var isActive: Bool { active != nil }

    func toggle() {
        if active != nil { restore(); return }
        guard let pid = Focus.frontPID else { Toast.show("No window is focused", icon: "macwindow"); return }
        let screens = Screens.current(), titleBar = titleBar
        background({ () -> (CGWindowID, CGRect, CGRect, ScreenInfo)? in
            guard let w = AX.focusedWindow(pid), !w.isFullScreen, let id = w.id, let before = w.frame, let s = SnapMath.screen(for: before, in: screens) else { return nil }
            let want = BorderlessMath.frame(display: s.frame, menuBar: s.visible.minY - s.frame.minY, titleBar: titleBar)
            guard let got = w.setFrame(want) else { return nil }
            return (id, before, got, s)
        }) { [weak self] r in
            guard let self, isRunning else { return }
            guard let (id, before, got, s) = r else { Toast.show("This window cannot be changed", icon: "rectangle.dashed"); return }
            let menuBar = s.visible.minY - s.frame.minY
            active = Active(pid: pid, id: id, original: before, panels: [])
            if abs(got.width - s.frame.width) > 4 { Toast.show("This app does not accept the full size", icon: "exclamationmark.triangle") }
            else if BorderlessMath.visibleTitleBar(actual: got, display: s.frame, menuBar: menuBar, titleBar: titleBar) > 4 {
                Toast.show("This app keeps its title bar on screen", icon: "exclamationmark.triangle")
            }
            addCovers(s, menuBar: menuBar, below: id)
            observe(pid)
            objectWillChange.send()
        }
    }
    private func addCovers(_ s: ScreenInfo, menuBar: CGFloat, below id: CGWindowID) {
        func cover(_ r: CGRect, _ level: NSWindow.Level) -> NSPanel {
            let p = FloatingPanel(size: r.size, level: level, clickThrough: true) { Color.black }
            p.collectionBehavior = [.ignoresCycle]
            p.setFrame(Screens.cocoa(r), display: true)
            return p
        }
        if menuBar > 0 {
            let strip = cover(CGRect(x: s.frame.minX, y: s.frame.minY, width: s.frame.width, height: menuBar), NSWindow.Level(Int(CGWindowLevelForKey(.mainMenuWindow)) + 2))
            strip.orderFrontRegardless(); active?.panels.append(strip)
        }
        if backdrop {
            let back = cover(s.frame, .normal)
            back.order(.below, relativeTo: Int(id)); active?.panels.append(back)
        }
    }
    private func observe(_ pid: pid_t) {
        observers.workspace(NSWorkspace.didActivateApplicationNotification) { [weak self] n in
            guard let self, let a = n.app else { return }
            // Another app in front needs its menu bar: show the covers only while the borderless app is active.
            setCovers(visible: a.processIdentifier == pid)
        }
        observers.workspace(NSWorkspace.didTerminateApplicationNotification) { [weak self] n in if n.app?.processIdentifier == pid { self?.restore() } }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.restore() }
        timer = every(1) { [weak self] in
            guard let self, let a = active else { return }
            if WindowList.bounds(of: a.id) == nil || WindowList.isOnSomeSpace(a.id) == false { restore() }
        }
    }
    private func setCovers(visible: Bool) {
        guard let a = active else { return }
        for p in a.panels {
            if !visible { p.orderOut(nil) }
            else if p.level == .normal { p.order(.below, relativeTo: Int(a.id)) } else { p.orderFrontRegardless() }
        }
    }
    func restore() {
        observers.removeAll(); timer?.invalidate(); timer = nil
        guard let a = active else { return }
        a.panels.forEach { $0.orderOut(nil) }
        active = nil
        background({ AX.window(a.pid, id: a.id)?.setFrame(a.original) })
        objectWillChange.send()
    }
    override var settingsView: AnyView? { AnyView(BorderlessSettings(f: self)) }
}

struct BorderlessSettings: View {
    @ObservedObject var f: BorderlessFeature
    var body: some View {
        SettingsGroup(footer: "Run “Toggle Borderless Window” with the window focused; run it again to put the window back.") {
            SettingsRow("Black backdrop", detail: "Covers the wallpaper and other windows behind it.") { Toggle("Black backdrop", isOn: $f.backdrop).toggleStyle(.switch) }
            SliderRow("Title bar height", value: $f.titleBar, in: 20...60) { "\(Int($0)) pt" }
            if f.isActive { Button("Restore window") { f.restore() } }
        }
    }
}

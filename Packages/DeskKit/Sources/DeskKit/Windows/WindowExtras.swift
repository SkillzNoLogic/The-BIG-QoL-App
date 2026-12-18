import AppKit
import SwiftUI
import QoLCore

// MARK: - Tile all

final class TileAllFeature: Feature {
    @Setting("tile-all.gap") var gap = 8.0
    @Setting("tile-all.separateMargin") var separateMargin = false
    @Setting("tile-all.margin") var margin = 8.0
    @Setting("tile-all.maxColumns") var maxColumns = 0
    @Setting("tile-all.cascadeStep") var cascadeStep = 32.0
    @Setting("tile-all.display") var display = DisplayChoice.mouse
    @Setting("tile-all.order") var order = TileOrder.frontToBack
    @Setting("tile-all.unminimize") var unminimize = false
    @Setting("tile-all.ignored") var ignored: [String] = []
    @Setting("tile-all.toasts") var toasts = true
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
        let wanted = display == .mouse ? screens.first(where: { $0.frame.contains(Screens.mouse) }) : display.screen.flatMap { s in screens.first { $0.id == s.displayID } }
        guard let screen = wanted ?? screens.first else { return }
        let ignored = Set(ignored), order = order, unminimize = unminimize, toasts = toasts
        let margin: CGFloat? = separateMargin ? margin : nil, cols = maxColumns, step = cascadeStep
        let apps = WindowCatalog.apps().filter { !$0.hidden && (!appOnly || $0.pid == front) && !ignored.contains($0.bundleID) }
        background({ () -> Int in
            let items = order.apply(WindowCatalog.load(apps).filter {
                (unminimize || !$0.minimized) && !$0.otherSpace && (appOnly || $0.minimized || SnapMath.screen(for: $0.bounds, in: screens)?.id == screen.id)
            })
            let windows = items.compactMap { i in AX.window(i.pid, id: i.id) }.filter { !$0.isFullScreen && $0.isStandard }
            for w in windows where w.isMinimized { w.setMinimized(false) }
            for (w, r) in zip(windows, l.rects(windows.count, in: screen.visible, gap: gap, margin: margin, maxColumns: cols, cascadeStep: step)) { w.setFrame(r) }
            if l == .cascade { windows.forEach { $0.raise() } }
            return windows.count
        }) { n in if n == 0 { Notify.toast(toasts, "No windows to arrange", icon: "square.grid.2x2") } }
    }
    override var settingsView: AnyView? { AnyView(TileAllSettings(f: self).deskSettings()) }
}

struct TileAllSettings: View {
    @ObservedObject var f: TileAllFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Arrange now").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 6)
                HStack(spacing: 10) {
                    ForEach(TileLayout.allCases, id: \.self) { l in
                        ActionTile(title: l.title, symbol: l.tileSymbol, color: .blue) { f.tile(l, appOnly: false) }
                    }
                }
                .glassGroup(spacing: 10)
                .disabled(!f.isRunning)
                Text("Also available as commands in the launcher and as shortcuts.").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
            SettingsGroup("Layout") {
                DetailSlider("Gap", value: $f.gap, in: 0...40) { "\(Int($0)) pt" }
                ToggleRow("Different margin at screen edges", isOn: $f.separateMargin)
                if f.separateMargin { DetailSlider("Screen edge margin", value: $f.margin, in: 0...80) { "\(Int($0)) pt" }.rowTransition() }
                DetailSlider("Most columns", detail: "For grid and columns. Extra windows go to new rows.", value: .double($f.maxColumns), in: 0...8, step: 1) { $0 < 1 ? "Auto" : "\(Int($0))" }
                DetailSlider("Cascade offset", value: $f.cascadeStep, in: 8...80) { "\(Int($0)) pt" }
            }
            .springAnimation(value: f.separateMargin)
            SettingsGroup("Windows") {
                ChoiceRow("Display", value: $f.display, options: DisplayChoice.allCases, label: \.title)
                ChoiceRow("Order", value: $f.order, options: TileOrder.allCases, label: \.title)
                ToggleRow("Bring back minimized windows", isOn: $f.unminimize)
            }
            AppListEditor("Left alone", apps: $f.ignored, footer: "Windows of these apps are never arranged.")
            SettingsGroup("Feedback") { ToggleRow("Show messages", isOn: $f.toasts) }
        }
    }
}

extension TileLayout {
    var tileSymbol: String { switch self { case .grid: "square.grid.2x2"; case .columns: "rectangle.split.3x1"; case .rows: "rectangle.split.1x2"; case .cascade: "square.stack.3d.down.right" } }
}

// MARK: - Tidy commands

final class WindowTidyFeature: Feature {
    @Setting("window-tidy.ignored") var ignored: [String] = []
    @Setting("window-tidy.scope") var scope = TidyScope.allDisplays
    @Setting("window-tidy.keepApp") var keepWholeApp = false
    @Setting("window-tidy.toasts") var toasts = false
    @Setting("window-tidy.sound") var sound = SoundChoice.none
    init() {
        super.init(FeatureInfo(
            id: "window-tidy", title: "Tidy Windows",
            summary: "Commands to minimize everything else, hide other apps or show the desktop.",
            icon: "rectangle.compress.vertical", category: .windows, permissions: [.accessibility], keywords: ["minimize", "minimise", "desktop", "declutter"],
            limitations: "Showing the desktop uses the Dock's private command, the same one as the macOS gesture."))
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "window-tidy.minimize-others", title: "Minimize Other Windows", subtitle: "Window", icon: "minus.rectangle") { [weak self] in self?.minimizeCommand(keepFocused: true) },
         QoLCommand(id: "window-tidy.minimize-all", title: "Minimize All Windows", subtitle: "Window", icon: "minus.rectangle") { [weak self] in self?.minimizeCommand(keepFocused: false) },
         QoLCommand(id: "window-tidy.restore-all", title: "Restore Minimized Windows", subtitle: "Window", icon: "plus.rectangle") { [weak self] in
             guard let self else { return }
             let ignored = Set(ignored), apps = WindowCatalog.apps().filter { !ignored.contains($0.bundleID) }, toasts = toasts
             sound.play()
             background({ apps.reduce(0) { n, a in
                 let m = AX.windows(a.pid).filter(\.isMinimized); m.forEach { $0.setMinimized(false) }; return n + m.count
             } }) { n in Notify.toast(toasts, "Restored \(n) window\(n == 1 ? "" : "s")", icon: "plus.rectangle") }
         },
         QoLCommand(id: "window-tidy.hide-others", title: "Hide Other Apps", subtitle: "Window", icon: "eye.slash") { [weak self] in
             guard let self else { return }
             let front = Focus.frontPID
             let apps = NSWorkspace.shared.runningApplications.filter {
                 $0.activationPolicy == .regular && $0.processIdentifier != front && $0.processIdentifier != getpid() && !self.ignored.contains($0.bundleIdentifier ?? "")
             }
             apps.forEach { $0.hide() }
             sound.play()
             Notify.toast(toasts, "Hid \(apps.count) app\(apps.count == 1 ? "" : "s")", icon: "eye.slash")
         },
         QoLCommand(id: "window-tidy.show-desktop", title: "Show Desktop", subtitle: "Window", icon: "menubar.dock.rectangle") { Self.showDesktop() }]
    }
    private func minimizeCommand(keepFocused: Bool) {
        let display: CGRect? = scope == .pointerDisplay ? Screens.current().first { $0.frame.contains(Screens.mouse) }?.frame : nil
        let toasts = toasts
        sound.play()
        Self.minimize(keepFocused: keepFocused, keepApp: keepWholeApp, ignored: Set(ignored), display: display) { n in
            Notify.toast(toasts, "Minimized \(n) window\(n == 1 ? "" : "s")", icon: "minus.rectangle")
        }
    }
    /// `keepApp`: spare every window of the focused app, not just the focused window. `display`: only windows mostly on it.
    static func minimize(keepFocused: Bool, keepApp: Bool = false, ignored: Set<String> = [], display: CGRect? = nil, then: (@MainActor (Int) -> Void)? = nil) {
        let front = Focus.frontPID, apps = WindowCatalog.apps().filter { !ignored.contains($0.bundleID) }
        background({ () -> Int in
            let keep = keepFocused ? front.flatMap { AX.focusedWindow($0) } : nil
            var n = 0
            for a in apps where !a.hidden {
                if keepFocused, keepApp, a.pid == front { continue }
                for w in AX.windows(a.pid) where w.isStandard && !w.isMinimized && !w.isFullScreen {
                    if let keep, CFEqual(keep.element, w.element) { continue }
                    if let display, let f = w.frame, !TidyScope.isMostlyOn(f, display) { continue }
                    if w.setMinimized(true) { n += 1 }
                }
            }
            return n
        }) { then?($0) }
    }
    static func showDesktop() {
        guard !Settings.isTesting else { return }
        typealias Send = @convention(c) (CFString, Int32) -> Void
        if let send = Private.symbol("CoreDockSendNotification", as: Send.self) { send("com.apple.showdesktop.awake" as CFString, 0) }
        else { Task { _ = await Shell.run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", ["1"]) } }
    }
    override var settingsView: AnyView? { AnyView(WindowTidySettings(f: self).deskSettings()) }
}

/// Which windows the minimize commands reach.
enum TidyScope: String, CaseIterable, Codable, Identifiable {
    case allDisplays, pointerDisplay
    var id: String { rawValue }
    var title: String { self == .allDisplays ? "Every display" : "Display under the pointer" }
    static func isMostlyOn(_ r: CGRect, _ display: CGRect) -> Bool {
        let i = r.intersection(display)
        return !i.isNull && i.width * i.height * 2 >= r.width * r.height
    }
}

/// Order windows are arranged in.
enum TileOrder: String, CaseIterable, Codable, Identifiable {
    case frontToBack, byApp, byTitle
    var id: String { rawValue }
    var title: String { switch self { case .frontToBack: "Front to back"; case .byApp: "By app"; case .byTitle: "By title" } }
    func apply(_ items: [WindowItem]) -> [WindowItem] {
        switch self {
        case .frontToBack: items
        case .byApp: SwitcherOrder.appName.apply(items)
        case .byTitle: SwitcherOrder.title.apply(items)
        }
    }
}

struct WindowTidySettings: View {
    @ObservedObject var f: WindowTidyFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Commands", footer: "Run these from the launcher, or give them a shortcut.") {
                ForEach(f.commands) { c in
                    HStack(spacing: 10) {
                        IconTile(c.icon, color: .indigo, size: 24)
                        Text(c.title)
                        Spacer()
                        if let k = HotkeyCenter.shared.binding(for: c)?.display { Text(k).foregroundStyle(.secondary).monospaced() }
                    }
                }
            }
            SettingsGroup("Minimizing") {
                TabsRow("Windows on", value: $f.scope, options: TidyScope.allCases, label: { $0 == .allDisplays ? "Every display" : "Pointer's display" })
                ToggleRow("“Minimize Others” keeps the whole app", detail: "Leave every window of the focused app, not only the focused window.", isOn: $f.keepWholeApp)
            }
            AppListEditor("Left alone", apps: $f.ignored, footer: "Never minimized, restored or hidden by these commands.")
            SettingsGroup("Feedback") {
                ToggleRow("Show how many were changed", isOn: $f.toasts)
                SoundRow(value: $f.sound)
            }
        }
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
    @Setting("borderless.color") var coverColor = RGBA(0, 0, 0)
    @Setting("borderless.coverMenuBar") var coverMenuBar = true
    @Setting("borderless.hideWhenInactive") var hideWhenInactive = true
    @Setting("borderless.restoreOnDisplayChange") var restoreOnDisplayChange = true
    @Setting("borderless.toasts") var toasts = true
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
        guard let pid = Focus.frontPID else { Notify.toast(toasts, "No window is focused", icon: "macwindow"); return }
        let screens = Screens.current(), titleBar = titleBar
        background({ () -> (CGWindowID, CGRect, CGRect, ScreenInfo)? in
            guard let w = AX.focusedWindow(pid), !w.isFullScreen, let id = w.id, let before = w.frame, let s = SnapMath.screen(for: before, in: screens) else { return nil }
            let want = BorderlessMath.frame(display: s.frame, menuBar: s.visible.minY - s.frame.minY, titleBar: titleBar)
            guard let got = w.setFrame(want) else { return nil }
            return (id, before, got, s)
        }) { [weak self] r in
            guard let self, isRunning else { return }
            guard let (id, before, got, s) = r else { Notify.toast(toasts, "This window cannot be changed", icon: "rectangle.dashed"); return }
            let menuBar = s.visible.minY - s.frame.minY
            active = Active(pid: pid, id: id, original: before, panels: [])
            if abs(got.width - s.frame.width) > 4 { Notify.toast(toasts, "This app does not accept the full size", icon: "exclamationmark.triangle") }
            else if BorderlessMath.visibleTitleBar(actual: got, display: s.frame, menuBar: menuBar, titleBar: titleBar) > 4 {
                Notify.toast(toasts, "This app keeps its title bar on screen", icon: "exclamationmark.triangle")
            }
            addCovers(s, menuBar: menuBar, below: id)
            observe(pid)
            objectWillChange.send()
        }
    }
    private func addCovers(_ s: ScreenInfo, menuBar: CGFloat, below id: CGWindowID) {
        func cover(_ r: CGRect, _ level: NSWindow.Level) -> NSPanel {
            let c = coverColor.with(alpha: 1).color
            let p = FloatingPanel(size: r.size, level: level, clickThrough: true) { c }
            p.collectionBehavior = [.ignoresCycle]
            p.setFrame(Screens.cocoa(r), display: true)
            return p
        }
        if menuBar > 0, coverMenuBar {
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
            setCovers(visible: !hideWhenInactive || a.processIdentifier == pid)
        }
        observers.workspace(NSWorkspace.didTerminateApplicationNotification) { [weak self] n in if n.app?.processIdentifier == pid { self?.restore() } }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in if self?.restoreOnDisplayChange == true { self?.restore() } }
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
    override var settingsView: AnyView? { AnyView(BorderlessSettings(f: self).deskSettings()) }
}

struct BorderlessSettings: View {
    @ObservedObject var f: BorderlessFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if f.isActive {
                StatusStrip("A window is borderless now.", symbol: "rectangle.dashed", color: .accentColor) {
                    Button("Restore Window") { f.restore() }
                }
            }
            SettingsGroup(footer: "Run “Toggle Borderless Window” with the window focused; run it again to put the window back.") {
                DetailSlider("Title bar height", value: $f.titleBar, in: 20...60) { "\(Int($0)) pt" }
            }
            SettingsGroup("Appearance", footer: "Changes apply the next time a window goes borderless.") {
                ToggleRow("Backdrop", detail: "Covers the wallpaper and other windows behind it.", isOn: $f.backdrop)
                ToggleRow("Cover the menu bar", detail: "Off leaves the menu bar visible; the title bar may then show.", isOn: $f.coverMenuBar)
                ColorRow("Cover colour", value: $f.coverColor, allowsAccent: false, supportsOpacity: false)
            }
            SettingsGroup("Behaviour") {
                ToggleRow("Uncover when switching apps", detail: "Shows the menu bar again while another app is in front.", isOn: $f.hideWhenInactive)
                ToggleRow("Put back when displays change", isOn: $f.restoreOnDisplayChange)
                ToggleRow("Show messages", isOn: $f.toasts)
            }
        }
        .springAnimation(value: f.isActive)
    }
}

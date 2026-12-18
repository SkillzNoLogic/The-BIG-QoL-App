import AppKit
import SwiftUI
import QoLCore

enum CPULoad {
    struct Ticks: Equatable { var busy: UInt64, total: UInt64 }
    static func read() -> Ticks? {
        var info = host_cpu_load_info(), n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let e = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &n) } }
        guard e == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks, idle = UInt64(t.2), busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        return Ticks(busy: busy, total: busy + idle)
    }
    static func percent(_ a: Ticks, _ b: Ticks) -> Double? {
        guard b.total > a.total, b.busy >= a.busy else { return nil } // counters wrap
        return Double(b.busy - a.busy) / Double(b.total - a.total) * 100
    }
}

enum BarPlacement {
    /// Cocoa coordinates. Beside a bottom Dock when there is room, otherwise in the bottom right corner of the usable area.
    static func besideDock(bar: CGSize, dock: CGRect?, screen: CGRect, visible: CGRect, gap: CGFloat = 12) -> CGPoint {
        if let d = dock, d.width > d.height, screen.intersects(d), d.maxX + gap + bar.width <= screen.maxX - 4 {
            return CGPoint(x: d.maxX + gap, y: max(screen.minY + 4, d.midY - bar.height / 2))
        }
        return CGPoint(x: visible.maxX - bar.width - gap, y: visible.minY + gap)
    }
    static func edge(_ e: QuickBarFeature.Edge, bar: CGSize, visible v: CGRect, cursor: CGPoint, margin m: CGFloat = 6) -> CGPoint {
        var p: CGPoint
        switch e {
        case .left: p = CGPoint(x: v.minX + m, y: v.midY - bar.height / 2)
        case .right: p = CGPoint(x: v.maxX - bar.width - m, y: v.midY - bar.height / 2)
        case .top: p = CGPoint(x: v.midX - bar.width / 2, y: v.maxY - bar.height - m)
        case .bottom: p = CGPoint(x: v.midX - bar.width / 2, y: v.minY + m)
        case .cursor: p = CGPoint(x: cursor.x - bar.width / 2, y: cursor.y - bar.height / 2)
        }
        p.x = max(v.minX + 2, min(p.x, v.maxX - bar.width - 2)); p.y = max(v.minY + 2, min(p.y, v.maxY - bar.height - 2))
        return p
    }
}

enum WidgetPlacement: String, CaseIterable, Codable, Identifiable {
    case besideDock, topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }
    var title: String {
        switch self {
        case .besideDock: "Beside the Dock"; case .topLeft: "Top left"; case .topRight: "Top right"
        case .bottomLeft: "Bottom left"; case .bottomRight: "Bottom right"
        }
    }
    var corner: PanelPosition? {
        switch self { case .besideDock: nil; case .topLeft: .topLeft; case .topRight: .topRight; case .bottomLeft: .bottomLeft; case .bottomRight: .bottomRight }
    }
}

enum ClockStyle: String, CaseIterable, Codable, Identifiable {
    case system, twelve, twentyFour
    var id: String { rawValue }
    var title: String { switch self { case .system: "As in System Settings"; case .twelve: "12-hour"; case .twentyFour: "24-hour" } }
    func string(_ d: Date, seconds: Bool, date: Bool) -> String {
        var t: String
        switch self {
        case .system: t = d.formatted(date: .omitted, time: seconds ? .standard : .shortened)
        case .twelve, .twentyFour:
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = (self == .twelve ? "h:mm" : "HH:mm") + (seconds ? ":ss" : "") + (self == .twelve ? " a" : "")
            t = f.string(from: d)
        }
        if date { t = d.formatted(.dateTime.weekday(.abbreviated).day()) + "  " + t }
        return t
    }
}

final class DockWidgetsFeature: Feature {
    nonisolated static let defaultOrder = ["clock", "battery", "cpu"]
    @Setting("dock-widgets.clock") var clock = true
    @Setting("dock-widgets.seconds") var seconds = false
    @Setting("dock-widgets.battery") var battery = true
    @Setting("dock-widgets.cpu") var cpu = true
    @Setting("dock-widgets.order") var order = DockWidgetsFeature.defaultOrder
    @Setting("dock-widgets.clockStyle") var clockStyle = ClockStyle.system
    @Setting("dock-widgets.date") var showDate = false
    @Setting("dock-widgets.placement") var placement = WidgetPlacement.besideDock
    @Setting("dock-widgets.fontSize") var fontSize = 12.0
    @Setting("dock-widgets.opacity") var opacity = 1.0
    @Setting("dock-widgets.cpuWarn") var cpuWarn = 0.0
    @Setting("dock-widgets.batteryWarn") var batteryWarn = 0.0
    @Setting("dock-widgets.fullScreen") var showInFullScreen = false
    @Published private(set) var load: Double?
    @Published private(set) var power = PowerInfo()
    private var last: CPULoad.Ticks?
    private var timer: Timer?, panel: FloatingPanel?, observers = Observers(), ticks = 0

    init() {
        super.init(FeatureInfo(
            id: "dock-widgets", title: "Dock Widgets",
            summary: "A small bar beside the Dock with the time, battery and processor load.",
            icon: "gauge.with.dots.needle.33percent", category: .system, permissions: [.accessibility], keywords: ["clock", "battery", "cpu", "widget"],
            limitations: "macOS does not allow anything inside the Dock, so this floats next to it (or in the corner when there is no room). Hidden in full-screen apps."))
    }
    override func start() throws {
        last = CPULoad.read(); power = .current()
        let p = FloatingPanel(size: size, level: .floating, clickThrough: true) { DockWidgetBar(f: self) }
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        panel = p
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in after(1) { self?.place() } }
        timer = every(2) { [weak self] in self?.tick() }
        place()
    }
    override func stop() { timer?.invalidate(); timer = nil; observers.removeAll(); panel?.orderOut(nil); panel = nil; last = nil; load = nil }
    private var size: CGSize {
        let k = fontSize / 12
        let clockWidth: CGFloat = (seconds ? 92 : 72) + (clockStyle == .twelve ? 18 : 0) + (showDate ? 62 : 0)
        let w = (clock ? clockWidth : 0) + (battery && power.level != nil ? 72 : 0) + (cpu ? 72 : 0)
        return CGSize(width: (w * k + 16).rounded(), height: (34 * max(1, k * 0.9)).rounded())
    }
    /// Shown widgets in the user's order; unknown or missing names fall back to the default order.
    nonisolated static func arranged(_ order: [String]) -> [String] {
        var seen = Set<String>()
        return (order + defaultOrder).filter { defaultOrder.contains($0) && seen.insert($0).inserted }
    }
    func move(_ name: String, by d: Int) {
        var o = Self.arranged(order)
        guard let i = o.firstIndex(of: name), o.indices.contains(i + d) else { return }
        o.swapAt(i, i + d); order = o
    }

    private func tick() {
        if cpu, let n = CPULoad.read() { if let l = last { load = CPULoad.percent(l, n) ?? load }; last = n }
        ticks += 1
        let p = PowerInfo.current(); if p != power { power = p }
        updateVisibility()
        if ticks % 5 == 0 { place() } // the Dock grows and shrinks with running apps
    }
    private func updateVisibility() {
        guard let panel, let s = NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) }) ?? NSScreen.screens.first else { return }
        let f = SnapMath.flip(s.frame, primaryHeight: Screens.primaryHeight)
        let covered = NSWorkspace.shared.frontmostApplication.map { WindowList.coversDisplay(pid: $0.processIdentifier, windows: WindowList.all(), displays: [f]) } ?? false
        panel.alphaValue = opacity
        if (covered && !showInFullScreen) || !(clock || cpu || battery) { panel.orderOut(nil) } else if !panel.isVisible { panel.orderFrontRegardless() }
    }
    func place() {
        background({ DockAX.read()?.list }) { [weak self] dock in
            guard let self, let panel else { return }
            let d = dock.map(Screens.cocoa)
            guard let s = d.flatMap({ d in NSScreen.screens.first { $0.frame.contains(d.center) } }) ?? NSScreen.screens.first else { return }
            panel.setContentSize(size)
            if let corner = placement.corner {
                let screen = NSScreen.screens.first ?? s
                panel.setFrameOrigin(corner.origin(for: size, in: screen.visibleFrame, margin: 12))
            } else {
                panel.setFrameOrigin(BarPlacement.besideDock(bar: size, dock: d, screen: s.frame, visible: s.visibleFrame))
            }
            updateVisibility()
        }
    }
    override var settingsView: AnyView? { AnyView(DockWidgetSettings(f: self).deskSettings()) }
}

struct DockWidgetBar: View {
    @ObservedObject var f: DockWidgetsFeature
    var body: some View {
        HStack(spacing: 12) {
            ForEach(DockWidgetsFeature.arranged(f.order), id: \.self) { widget($0).transition(.opacity) }
        }
        .contentTransition(.numericText())
        .springAnimation(value: [f.clock, f.battery, f.cpu])
        .springAnimation(value: f.power.level)
        .springAnimation(value: f.load.map { Int($0.rounded()) })
        .font(.system(size: f.fontSize, weight: .medium)).monospacedDigit().lineLimit(1).fixedSize()
        .symbolRenderingMode(.hierarchical)
        .padding(.horizontal, 8).frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassCard(radius: GlassStyle.control)
    }
    @ViewBuilder private func widget(_ name: String) -> some View {
        switch name {
        case "clock" where f.clock:
            TimelineView(.periodic(from: .now, by: f.seconds ? 1 : 10)) { c in
                Text(f.clockStyle.string(c.date, seconds: f.seconds, date: f.showDate)).fontWeight(.semibold)
                    .contentTransition(.numericText()).springAnimation(value: c.date, Motion.snappy)
            }
        case "battery" where f.battery:
            if let l = f.power.level {
                Label("\(l)%", systemImage: f.power.onBattery ? (l > 60 ? "battery.75percent" : l > 25 ? "battery.50percent" : "battery.25percent") : "battery.100percent.bolt")
                    .foregroundStyle(f.batteryWarn > 0 && f.power.onBattery && Double(l) <= f.batteryWarn ? Color.red : f.power.onBattery ? Color.primary : Color.green)
            }
        case "cpu" where f.cpu:
            Label(f.load.map { "\(Int($0.rounded()))%" } ?? "–", systemImage: "cpu").accessibilityLabel("Processor load")
                .foregroundStyle(f.cpuWarn > 0 && (f.load ?? 0) >= f.cpuWarn ? Color.red : Color.primary)
        default: EmptyView()
        }
    }
}

struct DockWidgetSettings: View {
    @ObservedObject var f: DockWidgetsFeature
    private func title(_ n: String) -> String { ["clock": "Clock", "battery": "Battery", "cpu": "Processor load"][n] ?? n }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Show", footer: "Use the arrows to change the order.") {
                let o = DockWidgetsFeature.arranged(f.order)
                ForEach(Array(o.enumerated()), id: \.element) { i, n in
                    HStack {
                        Image(systemName: ["clock": "clock", "battery": "battery.75percent", "cpu": "cpu"][n] ?? "square").foregroundStyle(.secondary).frame(width: 20).accessibilityHidden(true)
                        GlassIconButton("arrow.up", "Move \(title(n)) up", size: .mini) { f.move(n, by: -1) }.disabled(i == 0)
                        GlassIconButton("arrow.down", "Move \(title(n)) down", size: .mini) { f.move(n, by: 1) }.disabled(i == o.count - 1)
                        switch n {
                        case "clock": ToggleRow("Clock", isOn: $f.clock)
                        case "battery": ToggleRow("Battery", isOn: $f.battery)
                        default: ToggleRow("Processor load", isOn: $f.cpu)
                        }
                    }
                }
            }
            .springAnimation(value: f.order)
            if f.clock {
                SettingsGroup("Clock") {
                    TabsRow("Format", value: $f.clockStyle, options: ClockStyle.allCases, label: { $0 == .system ? "System" : $0.title })
                    ToggleRow("Seconds", isOn: $f.seconds)
                    ToggleRow("Day and date", isOn: $f.showDate)
                }
            }
            SettingsGroup("Warnings", footer: "Turns the value red. 0 turns a warning off.") {
                DetailSlider("Processor above", value: $f.cpuWarn, in: 0...100) { $0 < 1 ? "Off" : "\(Int($0))%" }
                DetailSlider("Battery at or below", value: $f.batteryWarn, in: 0...50) { $0 < 1 ? "Off" : "\(Int($0))%" }
            }
            SettingsGroup("Appearance") {
                ChoiceRow("Position", value: $f.placement, options: WidgetPlacement.allCases, label: \.title)
                DetailSlider("Text size", value: $f.fontSize, in: 9...20) { "\(Int($0)) pt" }
                DetailSlider("Opacity", value: $f.opacity, in: 0.3...1) { "\(Int($0 * 100))%" }
                ToggleRow("Show over full-screen apps", isOn: $f.showInFullScreen)
            }
        }
        .springAnimation(value: f.clock)
        .onChange(of: [f.clock, f.seconds, f.battery, f.cpu, f.showDate, f.showInFullScreen]) { f.place() }
        .onChange(of: f.placement) { f.place() }.onChange(of: f.fontSize) { f.place() }.onChange(of: f.clockStyle) { f.place() }
        .onChange(of: f.opacity) { f.place() }
    }
}

// MARK: - Quick bar

final class QuickBarFeature: Feature {
    enum Edge: String, Codable, CaseIterable { case cursor, left, right, top, bottom
        var title: String { self == .cursor ? "At the pointer" : rawValue.capitalized } }
    @Setting("quick-bar.items") var items: [String] = [] // paths
    @Setting("quick-bar.edge") var edge = Edge.cursor
    @Setting("quick-bar.pinned") var alwaysVisible = false
    @Setting("quick-bar.size") var iconSize = 44.0
    @Setting("quick-bar.display") var display = DisplayChoice.mouse
    @Setting("quick-bar.labels") var showLabels = false
    @Setting("quick-bar.magnify") var magnify = 1.12
    @Setting("quick-bar.radius") var cornerRadius = 16.0
    @Setting("quick-bar.margin") var edgeMargin = 6.0
    @Setting("quick-bar.leaveCursor") var leaveDelayCursor = 0.4
    @Setting("quick-bar.leaveEdge") var leaveDelayEdge = 2.0
    @Setting("quick-bar.closeOnOpen") var closeOnOpen = true
    @Setting("quick-bar.toasts") var toasts = true
    private var panel: FloatingPanel?, timer: Timer?, shownAt: TimeInterval = 0, observers = Observers()

    init() {
        super.init(FeatureInfo(
            id: "quick-bar", title: "Quick Bar",
            summary: "A second small dock with apps, folders and files you pick, at the pointer or a screen edge.",
            icon: "dock.rectangle", category: .system, keywords: ["dock", "launcher", "favourites", "folder"]))
    }
    override func start() throws {
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in if self?.panel != nil { self?.show() } }
        if alwaysVisible, edge != .cursor { show() }
    }
    override func stop() { observers.removeAll(); hide() }
    var isShown: Bool { panel != nil }
    func toggle() { panel == nil ? show() : hide() }
    func refresh() { guard isRunning else { return }; hide(); if alwaysVisible, edge != .cursor { show() } }

    func show() {
        hide()
        guard let s = display.screen else { return }
        let vertical = edge == .left || edge == .right
        let wide = showLabels ? max(iconSize, 64) : iconSize, tall = iconSize + (showLabels ? 16 : 0)
        let long = CGFloat(max(items.count, 1)) * ((vertical ? tall : wide) + 10) + 14, short = (vertical ? wide : tall) + 20
        let size = items.isEmpty ? CGSize(width: 240, height: 56) : vertical ? CGSize(width: short, height: min(long, s.visibleFrame.height)) : CGSize(width: min(long, s.visibleFrame.width), height: short)
        let p = FloatingPanel.clickable(size: size, level: .floating) { QuickBarView(f: self, vertical: vertical) }
        p.setFrameOrigin(BarPlacement.edge(edge, bar: size, visible: s.visibleFrame, cursor: NSEvent.mouseLocation, margin: edgeMargin))
        p.orderFrontRegardless(); panel = p
        shownAt = ProcessInfo.processInfo.systemUptime
        if !alwaysVisible || edge == .cursor { timer = every(0.15) { [weak self] in self?.hideWhenLeft() } }
    }
    private func hideWhenLeft() {
        guard let panel else { return }
        let p = NSEvent.mouseLocation, t = ProcessInfo.processInfo.systemUptime, inside = panel.frame.insetBy(dx: -30, dy: -30).contains(p)
        if inside { shownAt = t } else if t - shownAt > (edge == .cursor ? leaveDelayCursor : leaveDelayEdge) { hide() }
    }
    private func hide() { timer?.invalidate(); timer = nil; panel?.orderOut(nil); panel = nil }
    func open(_ path: String) {
        if closeOnOpen, !alwaysVisible || edge == .cursor { hide() }
        guard !Settings.isTesting else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) { Notify.toast(toasts, "Could not open \((path as NSString).lastPathComponent)", icon: "exclamationmark.triangle") }
    }
    func add() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = true; p.allowsMultipleSelection = true; p.directoryURL = URL(fileURLWithPath: "/Applications"); p.prompt = "Add"
        NSApp.activate()
        guard p.runModal() == .OK else { return }
        for u in p.urls where !items.contains(u.path) { items.append(u.path) }
        refresh()
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "quick-bar.toggle", title: "Show Quick Bar", subtitle: "Dock", icon: "dock.rectangle") { [weak self] in self?.toggle() }]
    }
    override var settingsView: AnyView? { AnyView(QuickBarSettings(f: self).deskSettings()) }
}

struct QuickBarView: View {
    @ObservedObject var f: QuickBarFeature
    let vertical: Bool
    @State private var hovered: String?
    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if f.items.isEmpty { Label("Add apps in the settings", systemImage: "plus.app").symbolRenderingMode(.hierarchical).foregroundStyle(.secondary) }
            ForEach(f.items, id: \.self) { path in
                let name = FileManager.default.displayName(atPath: path)
                Button { f.open(path) } label: {
                    VStack(spacing: 2) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: f.iconSize, height: f.iconSize)
                            .shadow(color: .black.opacity(hovered == path ? 0.25 : 0.12), radius: hovered == path ? 6 : 2, y: hovered == path ? 3 : 1)
                            .scaleEffect(hovered == path ? f.magnify : 1, anchor: vertical ? .center : .bottom)
                        if f.showLabels { Text(name).font(.caption2.weight(.medium)).lineLimit(1).truncationMode(.middle).frame(width: max(f.iconSize, 64)) }
                    }
                    .contentShape(.rect)
                }.buttonStyle(.pressable).onHover { hovered = $0 ? path : nil }.help(name).accessibilityLabel(name)
                .motionTransition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .springAnimation(value: f.items)
        .springAnimation(value: hovered)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassCard(radius: f.cornerRadius)
    }
}

struct QuickBarSettings: View {
    @ObservedObject var f: QuickBarFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Items") {
                if f.items.isEmpty {
                    EmptyStateView("Nothing added yet", message: "Add apps, files or folders to open them from the bar.", symbol: "square.grid.3x1.below.line.grid.1x2",
                                   action: ("Add…", { f.add() }))
                        .padding(-12).transition(.opacity)
                } else {
                    ForEach(f.items, id: \.self) { p in
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
                            Text(FileManager.default.displayName(atPath: p)).lineLimit(1); Spacer()
                            if let i = f.items.firstIndex(of: p), i > 0 { GlassIconButton("arrow.up", "Move up", size: .mini) { f.items.swapAt(i, i - 1); f.refresh() } }
                            RemoveButton("Remove \(FileManager.default.displayName(atPath: p))", size: .mini) { f.items.removeAll { $0 == p }; f.refresh() }
                        }
                        .rowTransition()
                    }
                    Button { f.add() } label: { Label("Add…", systemImage: "plus").labelStyle(.titleAndIcon) }
                }
            }
            .springAnimation(value: f.items)
            SettingsGroup("Position") {
                TabsRow("Appears", value: $f.edge, options: QuickBarFeature.Edge.allCases, label: { $0 == .cursor ? "Pointer" : $0.title })
                if f.edge != .cursor { SettingsRow("Always visible") { Toggle("Always visible", isOn: $f.alwaysVisible).toggleStyle(.switch) }.rowTransition() }
                ChoiceRow("Display", value: $f.display, options: DisplayChoice.allCases, label: \.title)
                if f.edge != .cursor { DetailSlider("Distance from the edge", value: $f.edgeMargin, in: 0...60) { "\(Int($0)) pt" }.rowTransition() }
            }
            .springAnimation(value: f.edge == .cursor)
            .onChange(of: f.edge) { f.refresh() }.onChange(of: f.alwaysVisible) { f.refresh() }
            SettingsGroup("Appearance") {
                DetailSlider("Icon size", value: $f.iconSize, in: 24...80) { "\(Int($0)) pt" }
                DetailSlider("Grow on hover", value: $f.magnify, in: 1...1.5) { $0 < 1.01 ? "Off" : "\(Int(($0 - 1) * 100 + 0.5))%" }
                ToggleRow("Names under icons", isOn: $f.showLabels)
                DetailSlider("Corner radius", value: $f.cornerRadius, in: 0...30) { "\(Int($0)) pt" }
            }.onChange(of: f.showLabels) { f.refresh() }.onChange(of: f.iconSize) { f.refresh() }
            SettingsGroup("Behaviour") {
                ToggleRow("Close after opening something", isOn: $f.closeOnOpen)
                DetailSlider("Hide after leaving (pointer)", value: $f.leaveDelayCursor, in: 0.1...3) { String(format: "%.1f s", $0) }
                DetailSlider("Hide after leaving (edge)", value: $f.leaveDelayEdge, in: 0.2...10) { String(format: "%.1f s", $0) }
            }
            SettingsGroup("Feedback") { ToggleRow("Show messages", isOn: $f.toasts) }
        }
    }
}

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
    static func edge(_ e: QuickBarFeature.Edge, bar: CGSize, visible v: CGRect, cursor: CGPoint) -> CGPoint {
        var p: CGPoint
        switch e {
        case .left: p = CGPoint(x: v.minX + 6, y: v.midY - bar.height / 2)
        case .right: p = CGPoint(x: v.maxX - bar.width - 6, y: v.midY - bar.height / 2)
        case .top: p = CGPoint(x: v.midX - bar.width / 2, y: v.maxY - bar.height - 6)
        case .bottom: p = CGPoint(x: v.midX - bar.width / 2, y: v.minY + 6)
        case .cursor: p = CGPoint(x: cursor.x - bar.width / 2, y: cursor.y - bar.height / 2)
        }
        p.x = max(v.minX + 2, min(p.x, v.maxX - bar.width - 2)); p.y = max(v.minY + 2, min(p.y, v.maxY - bar.height - 2))
        return p
    }
}

final class DockWidgetsFeature: Feature {
    @Setting("dock-widgets.clock") var clock = true
    @Setting("dock-widgets.seconds") var seconds = false
    @Setting("dock-widgets.battery") var battery = true
    @Setting("dock-widgets.cpu") var cpu = true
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
    private var size: CGSize { CGSize(width: (clock ? (seconds ? 92 : 72) : 0) + (battery && power.level != nil ? 72 : 0) + (cpu ? 72 : 0) + 16, height: 34) }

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
        if covered || !(clock || cpu || battery) { panel.orderOut(nil) } else if !panel.isVisible { panel.orderFrontRegardless() }
    }
    func place() {
        background({ DockAX.read()?.list }) { [weak self] dock in
            guard let self, let panel else { return }
            let d = dock.map(Screens.cocoa)
            guard let s = d.flatMap({ d in NSScreen.screens.first { $0.frame.contains(d.center) } }) ?? NSScreen.screens.first else { return }
            panel.setContentSize(size)
            panel.setFrameOrigin(BarPlacement.besideDock(bar: size, dock: d, screen: s.frame, visible: s.visibleFrame))
            updateVisibility()
        }
    }
    override var settingsView: AnyView? { AnyView(DockWidgetSettings(f: self)) }
}

struct DockWidgetBar: View {
    @ObservedObject var f: DockWidgetsFeature
    var body: some View {
        HStack(spacing: 12) {
            if f.clock {
                TimelineView(.periodic(from: .now, by: f.seconds ? 1 : 10)) { c in
                    Text(c.date.formatted(date: .omitted, time: f.seconds ? .standard : .shortened)).fontWeight(.medium)
                }
            }
            if f.battery, let l = f.power.level {
                Label("\(l)%", systemImage: f.power.onBattery ? (l > 60 ? "battery.75percent" : l > 25 ? "battery.50percent" : "battery.25percent") : "battery.100percent.bolt")
            }
            if f.cpu { Label(f.load.map { "\(Int($0.rounded()))%" } ?? "–", systemImage: "cpu").accessibilityLabel("Processor load") }
        }
        .font(.system(size: 12)).monospacedDigit().lineLimit(1).fixedSize()
        .padding(.horizontal, 8).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: .rect(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }
}

struct DockWidgetSettings: View {
    @ObservedObject var f: DockWidgetsFeature
    var body: some View {
        SettingsGroup("Show") {
            SettingsRow("Clock") { Toggle("Clock", isOn: $f.clock).toggleStyle(.switch) }
            if f.clock { SettingsRow("Seconds") { Toggle("Seconds", isOn: $f.seconds).toggleStyle(.switch) } }
            SettingsRow("Battery") { Toggle("Battery", isOn: $f.battery).toggleStyle(.switch) }
            SettingsRow("Processor load") { Toggle("Processor load", isOn: $f.cpu).toggleStyle(.switch) }
        }.onChange(of: [f.clock, f.seconds, f.battery, f.cpu]) { f.place() }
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
        guard let s = NSScreen.underMouse else { return }
        let vertical = edge == .left || edge == .right
        let long = CGFloat(max(items.count, 1)) * (iconSize + 10) + 14, short = iconSize + 20
        let size = items.isEmpty ? CGSize(width: 240, height: 56) : vertical ? CGSize(width: short, height: min(long, s.visibleFrame.height)) : CGSize(width: min(long, s.visibleFrame.width), height: short)
        let p = FloatingPanel.clickable(size: size, level: .floating) { QuickBarView(f: self, vertical: vertical) }
        p.setFrameOrigin(BarPlacement.edge(edge, bar: size, visible: s.visibleFrame, cursor: NSEvent.mouseLocation))
        p.orderFrontRegardless(); panel = p
        shownAt = ProcessInfo.processInfo.systemUptime
        if !alwaysVisible || edge == .cursor { timer = every(0.15) { [weak self] in self?.hideWhenLeft() } }
    }
    private func hideWhenLeft() {
        guard let panel else { return }
        let p = NSEvent.mouseLocation, t = ProcessInfo.processInfo.systemUptime, inside = panel.frame.insetBy(dx: -30, dy: -30).contains(p)
        if inside { shownAt = t } else if t - shownAt > (edge == .cursor ? 0.4 : 2) { hide() }
    }
    private func hide() { timer?.invalidate(); timer = nil; panel?.orderOut(nil); panel = nil }
    func open(_ path: String) {
        if !alwaysVisible || edge == .cursor { hide() }
        guard !Settings.isTesting else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) { Toast.show("Could not open \((path as NSString).lastPathComponent)", icon: "exclamationmark.triangle") }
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
    override var settingsView: AnyView? { AnyView(QuickBarSettings(f: self)) }
}

struct QuickBarView: View {
    @ObservedObject var f: QuickBarFeature
    let vertical: Bool
    @State private var hovered: String?
    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if f.items.isEmpty { Text("Add apps in the settings").foregroundStyle(.secondary) }
            ForEach(f.items, id: \.self) { path in
                let name = FileManager.default.displayName(atPath: path)
                Button { f.open(path) } label: {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: f.iconSize, height: f.iconSize).scaleEffect(hovered == path ? 1.12 : 1)
                }.buttonStyle(.plain).onHover { hovered = $0 ? path : nil }.help(name).accessibilityLabel(name)
            }
        }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: .rect(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.separator))
    }
}

struct QuickBarSettings: View {
    @ObservedObject var f: QuickBarFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Items") {
                if f.items.isEmpty { Text("Nothing added yet").foregroundStyle(.secondary) }
                ForEach(f.items, id: \.self) { p in
                    HStack {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
                        Text(FileManager.default.displayName(atPath: p)).lineLimit(1); Spacer()
                        if let i = f.items.firstIndex(of: p), i > 0 { Button { f.items.swapAt(i, i - 1); f.refresh() } label: { Image(systemName: "arrow.up") }.buttonStyle(.plain).accessibilityLabel("Move up") }
                        Button { f.items.removeAll { $0 == p }; f.refresh() } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove")
                    }
                }
                Button("Add…") { f.add() }
            }
            SettingsGroup("Position") {
                SettingsRow("Appears") { Picker("Appears", selection: $f.edge) { ForEach(QuickBarFeature.Edge.allCases, id: \.self) { Text($0.title).tag($0) } }.fixedSize() }
                if f.edge != .cursor { SettingsRow("Always visible") { Toggle("Always visible", isOn: $f.alwaysVisible).toggleStyle(.switch) } }
                SliderRow("Icon size", value: $f.iconSize, in: 24...80) { "\(Int($0)) pt" }
            }.onChange(of: f.edge) { f.refresh() }.onChange(of: f.alwaysVisible) { f.refresh() }
        }
    }
}

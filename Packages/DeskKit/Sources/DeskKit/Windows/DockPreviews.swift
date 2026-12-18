import AppKit
import SwiftUI
import QoLCore

struct DockItem: Equatable {
    var bundleID: String, title: String, frame: CGRect, running: Bool
}

enum DockAX {
    /// App icons of the Dock, and the frame of the whole icon list. Blocks.
    static func read() -> (items: [DockItem], list: CGRect)? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        guard let list = AX.elements(AX.app(dock.processIdentifier), kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == kAXListRole }),
              let frame = AX.frame(list) else { return nil }
        let items = AX.elements(list, kAXChildrenAttribute).compactMap { e -> DockItem? in
            guard AX.string(e, kAXSubroleAttribute) == "AXApplicationDockItem", let f = AX.frame(e) else { return nil }
            let url = AX.value(e, kAXURLAttribute) as? URL
            return DockItem(bundleID: url.flatMap { Bundle(url: $0)?.bundleIdentifier } ?? "", title: AX.string(e, kAXTitleAttribute) ?? "",
                            frame: f, running: AX.bool(e, "AXIsApplicationRunning"))
        }
        return (items, frame)
    }
}

/// Hover timing for Dock previews: opens after a rest, survives the trip from icon to panel, closes a moment after leaving.
struct DockHover: Equatable {
    enum Action: Equatable { case none, show(String), hide }
    var openDelay: TimeInterval = 0.35, closeDelay: TimeInterval = 0.3
    private(set) var shown: String?
    private var candidate: String?, since: TimeInterval = 0, leftAt: TimeInterval?

    init(openDelay: TimeInterval = 0.35, closeDelay: TimeInterval = 0.3) { self.openDelay = openDelay; self.closeDelay = closeDelay }

    mutating func update(icon: String?, inPanel: Bool, now: TimeInterval) -> Action {
        if inPanel { leftAt = nil; candidate = nil; return .none }
        if let icon {
            leftAt = nil
            if icon == shown { candidate = nil; return .none }
            if icon != candidate { candidate = icon; since = now }
            // Moving along the Dock with a preview open switches quickly.
            guard now - since >= (shown == nil ? openDelay : 0.12) else { return .none }
            shown = icon; candidate = nil
            return .show(icon)
        }
        candidate = nil; since = 0
        guard shown != nil else { return .none }
        if leftAt == nil { leftAt = now }
        guard now - leftAt! >= closeDelay else { return .none }
        reset()
        return .hide
    }
    mutating func reset() { shown = nil; candidate = nil; leftAt = nil; since = 0 }
}

enum DockPlacement {
    /// Cocoa coordinates. Puts the panel beside the icon, away from the screen edge the Dock sits on, inside the display.
    static func origin(panel: CGSize, icon: CGRect, screen: CGRect, gap: CGFloat = 10) -> CGPoint {
        let dl = icon.minX - screen.minX, dr = screen.maxX - icon.maxX, db = icon.minY - screen.minY
        var o: CGPoint
        if db <= dl, db <= dr { o = CGPoint(x: icon.midX - panel.width / 2, y: icon.maxY + gap) }
        else if dl < dr { o = CGPoint(x: icon.maxX + gap, y: icon.midY - panel.height / 2) }
        else { o = CGPoint(x: icon.minX - gap - panel.width, y: icon.midY - panel.height / 2) }
        o.x = max(screen.minX + 4, min(o.x, screen.maxX - panel.width - 4))
        o.y = max(screen.minY + 4, min(o.y, screen.maxY - panel.height - 4))
        return o
    }
}

final class DockPreviewsFeature: Feature {
    @Setting("dock-previews.delay") var delay = 0.35
    @Setting("dock-previews.size") var size = 200.0
    @Setting("dock-previews.closeDelay") var closeDelay = 0.3
    @Setting("dock-previews.max") var maxWindows = 12
    @Setting("dock-previews.titles") var showTitles = true
    @Setting("dock-previews.controls") var showControls = true
    @Setting("dock-previews.minimized") var showMinimized = true
    @Setting("dock-previews.otherSpaces") var showOtherSpaces = true
    @Setting("dock-previews.requireKey") var requireKey = HoldKey.none
    @Setting("dock-previews.distance") var distance = 10.0
    @Setting("dock-previews.highlight") var highlight = RGBA.accent
    @Setting("dock-previews.ignored") var ignored: [String] = []
    @Setting("dock-previews.toasts") var toasts = true
    @Published var items: [WindowItem] = []
    @Published var appName = ""
    let thumbs = Thumbnails()
    private var timer: Timer?
    private var hover = DockHover()
    private var dock: [DockItem] = []
    private var dockFrame = CGRect.null
    private var readAt: TimeInterval = 0
    private var reading = false
    private var panel: FloatingPanel?
    private var lastMouse = CGPoint.zero

    init() {
        super.init(FeatureInfo(
            id: "dock-previews", title: "Dock Previews",
            summary: "Rest the pointer on a Dock icon to see that app's windows. Click one to open it, or close and minimize it from there.",
            icon: "dock.rectangle", category: .windows, permissions: [.accessibility, .screenRecording], keywords: ["dockdoor", "hover", "thumbnail"],
            limitations: "Covers the app name label the Dock draws. Turn off similar apps such as DockDoor, or both will show a preview."))
    }
    override func start() throws { timer = every(0.08) { [weak self] in self?.tick() } }
    override func stop() { timer?.invalidate(); timer = nil; hide(); hover.reset(); dock = []; dockFrame = .null; thumbs.clear() }

    private func tick() {
        let cocoa = NSEvent.mouseLocation
        // Idle pointer and nothing on screen: nothing to do.
        if cocoa == lastMouse, hover == DockHover(openDelay: delay, closeDelay: closeDelay) { return }
        lastMouse = cocoa
        hover.openDelay = delay; hover.closeDelay = closeDelay
        let now = ProcessInfo.processInfo.systemUptime, p = Screens.mouse
        // Magnification and autohide move the Dock, so re-read while the pointer is near a screen edge.
        let near = dockFrame.insetBy(dx: -60, dy: -60).contains(p) || Screens.current().contains { s in
            s.frame.contains(p) && (s.frame.maxY - p.y < 90 || p.x - s.frame.minX < 90 || s.frame.maxX - p.x < 90)
        }
        if near, !reading, now - readAt > 0.25 {
            reading = true
            background({ DockAX.read() }) { [weak self] r in
                guard let self else { return }
                reading = false; readAt = ProcessInfo.processInfo.systemUptime
                guard isRunning else { return }
                dock = r?.items ?? []; dockFrame = r?.list ?? .null
            }
        }
        let wanted = near && requireKey.isHeld(NSEvent.modifierFlags)
        let icon = wanted ? dock.first { $0.running && !$0.bundleID.isEmpty && !ignored.contains($0.bundleID) && $0.frame.contains(p) } : nil
        let inPanel = panel.map { $0.frame.insetBy(dx: -12, dy: -14).contains(cocoa) } ?? false
        switch hover.update(icon: icon?.bundleID, inPanel: inPanel && icon == nil, now: now) {
        case .none: break
        case .hide: hide()
        case .show(let id): if let icon { open(id, icon) }
        }
    }
    private func open(_ id: String, _ icon: DockItem) {
        let apps = WindowCatalog.apps(only: id)
        background({ WindowCatalog.load(apps) }) { [weak self] found in
            guard let self, isRunning, hover.shown == id else { return }
            let kept = found.filter { (self.showMinimized || !$0.minimized) && (self.showOtherSpaces || !$0.otherSpace) }
            guard !kept.isEmpty else { hide(); return }
            items = Array(kept.prefix(max(1, maxWindows))); appName = icon.title
            place(icon); thumbs.load(items)
        }
    }
    private func place(_ icon: DockItem) {
        let r = Screens.cocoa(icon.frame)
        guard let s = NSScreen.screens.first(where: { $0.frame.contains(r.center) }) ?? NSScreen.underMouse else { return }
        let per = max(1, Int((s.frame.width - 60) / (size + 12)))
        let cols = min(items.count, per), rows = Int(ceil(Double(items.count) / Double(cols)))
        let sz = CGSize(width: CGFloat(cols) * (size + 12) + 20, height: CGFloat(rows) * (size * 0.62 + (showTitles ? 40 : 20)) + 24)
        panel?.orderOut(nil)
        let p = FloatingPanel.clickable(size: sz, level: .popUpMenu) { DockPreviewView(f: self, thumbs: self.thumbs, columns: cols) }
        p.setFrameOrigin(DockPlacement.origin(panel: sz, icon: r, screen: s.frame, gap: distance))
        p.orderFrontRegardless(); panel = p
    }
    private func hide() { panel?.orderOut(nil); panel = nil; items = []; thumbs.cancel() }

    func focus(_ i: WindowItem) { hover.reset(); hide(); Focus.window(pid: i.pid, id: i.id) }
    func close(_ i: WindowItem) {
        background({ AX.window(i.pid, id: i.id)?.close() ?? false }) { [weak self] ok in
            guard ok else { Notify.toast(self?.toasts ?? true, "Open this window to close it", icon: "macwindow"); return }
            after(0.3) {
                background({ AX.window(i.pid, id: i.id) == nil }) { gone in
                    guard let self, gone else { return }
                    self.items.removeAll { $0.id == i.id }
                    if self.items.isEmpty { self.hover.reset(); self.hide() }
                }
            }
        }
    }
    func minimize(_ i: WindowItem) {
        background({ AX.window(i.pid, id: i.id)?.setMinimized(!i.minimized) ?? false }) { [weak self] ok in
            guard let self else { return }
            if ok, let n = items.firstIndex(where: { $0.id == i.id }) { items[n].minimized.toggle() }
            else if !ok { Notify.toast(toasts, "Open this window to minimize it", icon: "macwindow") }
        }
    }
    override var settingsView: AnyView? { AnyView(DockPreviewSettings(f: self).deskSettings()) }
}

struct DockPreviewView: View {
    @ObservedObject var f: DockPreviewsFeature
    @ObservedObject var thumbs: Thumbnails
    let columns: Int
    @State private var hovered: CGWindowID?
    @Namespace private var ns
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(f.size), spacing: 12), count: max(1, columns)), spacing: 8) {
            ForEach(f.items) { i in
                VStack(spacing: 4) {
                    if f.showTitles { Text(i.title.isEmpty ? f.appName : i.title).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle) }
                    WindowThumb(item: i, image: thumbs.images[i.id]).frame(width: f.size - 8, height: f.size * 0.6)
                        .overlay(alignment: .topLeading) {
                            if hovered == i.id, f.showControls {
                                HStack(spacing: 6) {
                                    GlassIconButton("xmark", "Close window", tint: .red, size: .mini) { f.close(i) }
                                    GlassIconButton(i.minimized ? "plus" : "minus", i.minimized ? "Restore window" : "Minimize window", tint: .orange, size: .mini) { f.minimize(i) }
                                }
                                .glassGroup(spacing: 6)
                                .padding(6)
                                .motionTransition(.scale(scale: 0.8, anchor: .topLeading).combined(with: .opacity))
                            }
                        }
                }
                .padding(4)
                .selectionGlass(hovered == i.id, tint: f.highlight.with(alpha: 1).color, radius: GlassStyle.control, stroke: false, in: ns)
                .hoverLift()
                .contentShape(.rect)
                .onHover { hovered = $0 ? i.id : (hovered == i.id ? nil : hovered) }
                .onTapGesture { f.focus(i) }
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            }
        }
        .springAnimation(value: hovered, Motion.snappy)
        .springAnimation(value: f.items.map(\.id))
        .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassCard(radius: GlassStyle.card)
    }
}

struct DockPreviewSettings: View {
    @ObservedObject var f: DockPreviewsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Showing") {
                DetailSlider("Delay", value: $f.delay, in: 0...1.5) { String(format: "%.2f s", $0) }
                ChoiceRow("Only while holding", detail: "Show previews only while this key is held.", value: $f.requireKey, options: HoldKey.allCases, label: \.title)
                DetailSlider("Close after leaving", value: $f.closeDelay, in: 0.05...1.5) { String(format: "%.2f s", $0) }
            }
            SettingsGroup("Content") {
                ToggleRow("Window titles", isOn: $f.showTitles)
                ToggleRow("Close and minimize buttons", isOn: $f.showControls)
                ToggleRow("Minimized windows", isOn: $f.showMinimized)
                ToggleRow("Windows on other Spaces", isOn: $f.showOtherSpaces)
                DetailSlider("Most windows", value: .double($f.maxWindows), in: 1...30, step: 1) { "\(Int($0))" }
            }
            SettingsGroup("Appearance") {
                DetailSlider("Picture size", value: $f.size, in: 140...320) { "\(Int($0)) pt" }
                DetailSlider("Distance from the Dock", value: $f.distance, in: 0...60) { "\(Int($0)) pt" }
                ColorRow("Highlight", value: $f.highlight, supportsOpacity: false)
            }
            AppListEditor("Apps without previews", apps: $f.ignored)
            SettingsGroup("Feedback") { ToggleRow("Show messages", isOn: $f.toasts) }
        }
    }
}

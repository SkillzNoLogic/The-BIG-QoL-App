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
    @Published private(set) var items: [WindowItem] = []
    @Published private(set) var appName = ""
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
        if cocoa == lastMouse, hover == DockHover(openDelay: delay) { return }
        lastMouse = cocoa
        hover.openDelay = delay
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
        let icon = near ? dock.first { $0.running && !$0.bundleID.isEmpty && $0.frame.contains(p) } : nil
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
            guard !found.isEmpty else { hide(); return }
            items = Array(found.prefix(12)); appName = icon.title
            place(icon); thumbs.load(items)
        }
    }
    private func place(_ icon: DockItem) {
        let r = Screens.cocoa(icon.frame)
        guard let s = NSScreen.screens.first(where: { $0.frame.contains(r.center) }) ?? NSScreen.underMouse else { return }
        let per = max(1, Int((s.frame.width - 60) / (size + 12)))
        let cols = min(items.count, per), rows = Int(ceil(Double(items.count) / Double(cols)))
        let sz = CGSize(width: CGFloat(cols) * (size + 12) + 20, height: CGFloat(rows) * (size * 0.62 + 40) + 24)
        panel?.orderOut(nil)
        let p = FloatingPanel.clickable(size: sz, level: .popUpMenu) { DockPreviewView(f: self, thumbs: self.thumbs, columns: cols) }
        p.setFrameOrigin(DockPlacement.origin(panel: sz, icon: r, screen: s.frame))
        p.orderFrontRegardless(); panel = p
    }
    private func hide() { panel?.orderOut(nil); panel = nil; items = []; thumbs.cancel() }

    func focus(_ i: WindowItem) { hover.reset(); hide(); Focus.window(pid: i.pid, id: i.id) }
    func close(_ i: WindowItem) {
        background({ AX.window(i.pid, id: i.id)?.close() ?? false }) { [weak self] ok in
            guard ok else { Toast.show("Open this window to close it", icon: "macwindow"); return }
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
            else if !ok { Toast.show("Open this window to minimize it", icon: "macwindow") }
        }
    }
    override var settingsView: AnyView? { AnyView(DockPreviewSettings(f: self)) }
}

struct DockPreviewView: View {
    @ObservedObject var f: DockPreviewsFeature
    @ObservedObject var thumbs: Thumbnails
    let columns: Int
    @State private var hovered: CGWindowID?
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(f.size), spacing: 12), count: max(1, columns)), spacing: 8) {
            ForEach(f.items) { i in
                VStack(spacing: 4) {
                    Text(i.title.isEmpty ? f.appName : i.title).font(.caption).lineLimit(1).truncationMode(.middle)
                    WindowThumb(item: i, image: thumbs.images[i.id]).frame(width: f.size - 8, height: f.size * 0.6)
                        .overlay(alignment: .topLeading) {
                            if hovered == i.id {
                                HStack(spacing: 6) {
                                    button("xmark", "Close window", .red) { f.close(i) }
                                    button(i.minimized ? "plus" : "minus", i.minimized ? "Restore window" : "Minimize window", .orange) { f.minimize(i) }
                                }.padding(6)
                            }
                        }
                }
                .padding(4)
                .background(hovered == i.id ? Color.accentColor.opacity(0.25) : .clear, in: .rect(cornerRadius: 8))
                .contentShape(.rect)
                .onHover { hovered = $0 ? i.id : (hovered == i.id ? nil : hovered) }
                .onTapGesture { f.focus(i) }
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            }
        }
        .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator))
    }
    private func button(_ icon: String, _ label: String, _ c: Color, _ go: @escaping () -> Void) -> some View {
        Button(action: go) { Image(systemName: icon).font(.system(size: 10, weight: .bold)).foregroundStyle(.white).frame(width: 20, height: 20).background(c, in: .circle) }
            .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

struct DockPreviewSettings: View {
    @ObservedObject var f: DockPreviewsFeature
    var body: some View {
        SettingsGroup {
            SliderRow("Delay", value: $f.delay, in: 0...1.5) { String(format: "%.2f s", $0) }
            SliderRow("Picture size", value: $f.size, in: 140...320) { "\(Int($0)) pt" }
        }
    }
}

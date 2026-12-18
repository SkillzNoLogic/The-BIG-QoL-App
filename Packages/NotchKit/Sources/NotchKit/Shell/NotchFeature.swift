import SwiftUI
import AppKit
import Combine
import QoLCore

/// The notch itself. Owns one window controller per enabled display.
@MainActor
final class NotchFeature: Feature {
    /// Reset to defaults keeps these. The widget order and folders are arranged by hand, not options.
    override var keysKeptOnReset: Set<String> { ["notch.home", "notch.tabs", "notch.homeByDisplay", "notch.tabsByDisplay", "notch.folders"] }
    @Setting("notch.style") var style = NotchStyle.notch
    @Setting("notch.idle") var idle = IdleLook.automatic
    @Setting("notch.size") var size = NotchSize.regular
    @Setting("notch.radius") var radius = 24.0
    @Setting("notch.peek") var peekOnHover = true
    @Setting("notch.hoverExpands") var hoverExpands = true
    @Setting("notch.hoverDelay") var hoverDelay = 0.35
    @Setting("notch.closeDelay") var closeDelay = 0.25
    @Setting("notch.haptics") var haptics = true
    @Setting("notch.hideInFullScreen") var hideInFullScreen = true
    @Setting("notch.hideFromCapture") var hideFromCapture = false
    @Setting("notch.disabledDisplays") var disabledDisplays: Set<String> = []
    @Setting("notch.hiddenActivities") var hiddenActivities: Set<LiveActivity.Kind> = []
    @Setting("notch.home") var home = Arrangement()
    @Setting("notch.tabs") var tabs = Arrangement()
    /// Orders of single displays, keyed by `ScreenInfo.stableID`.
    @Setting("notch.homeByDisplay") var homeByDisplay: [String: Arrangement] = [:]
    @Setting("notch.tabsByDisplay") var tabsByDisplay: [String: Arrangement] = [:]
    /// Widgets stacked into folders on Home. Shared by every display.
    @Setting("notch.folders") var folders = Folders()
    // Opening
    @Setting("notch.clickOpens") var clickOpens = true
    @Setting("notch.swipeOpens") var swipeOpens = true
    /// Tab shown when the notch opens: "" keeps the last one, "home" or a page id.
    @Setting("notch.defaultTab") var defaultTab = ""
    /// 1 is the original speed; 2 is twice as fast.
    @Setting("notch.speed") var speed = 1.0
    // Look
    @Setting("notch.background") var background = NotchBackground.solid
    @Setting("notch.tint") var tint = Accent.blue
    @Setting("notch.tintStrength") var tintStrength = 0.3
    /// Darkness laid over the blur, 0...1.
    @Setting("notch.glassDarkness") var glassDarkness = 0.55
    /// Opacity of the shadow below the open notch; 0 turns it off.
    @Setting("notch.shadow") var shadow = 0.45
    @Setting("notch.edge") var edgeHighlight = true
    @Setting("notch.headerClock") var headerClock = true
    @Setting("notch.clockFormat") var clockFormat = ClockFormat.system

    /// Tests replace this with invented displays.
    var screenProvider: @MainActor () -> [ScreenInfo] = ScreenInfo.current
    private(set) var controllers: [UInt32: NotchWindowController] = [:]
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var bag = Set<AnyCancellable>()
    private var pendingSync: DispatchWorkItem?
    private let bridge = ActivityBridge()
    /// `hideInFullScreen` as last applied, so that switching it takes effect at once.
    private var appliedHideInFullScreen = true

    init() {
        super.init(FeatureInfo(
            id: "notch", title: "Notch", summary: "Turns the notch, or the top centre of any display, into a place for widgets, files and live activities.",
            icon: "rectangle.topthird.inset.filled", category: .notch, enabledByDefault: true,
            keywords: ["dynamic island", "widgets", "top bar", "pill"],
            limitations: "macOS lets the notch cover the middle of the menu bar, so menus of apps with very many items may run underneath it."))
    }

    static var current: NotchFeature? {
        guard let f = FeatureRegistry.shared.feature(NotchFeature.self), f.isRunning else { return nil }
        return f
    }

    var machineConfig: NotchMachine.Config {
        .init(peekOnHover: peekOnHover, expandOnHover: hoverExpands, hoverDelay: hoverDelay, closeDelay: closeDelay, openOnClick: clickOpens, openOnSwipe: swipeOpens)
    }
    func layout(for s: ScreenInfo) -> NotchLayout {
        NotchLayout(screen: s, style: style, idle: idle, size: size, cornerRadius: radius)
    }

    // MARK: Order per display and folders

    var homeSet: ArrangementSet {
        get { ArrangementSet(global: home, displays: homeByDisplay) }
        set { if newValue.global != home { home = newValue.global }; if newValue.displays != homeByDisplay { homeByDisplay = newValue.displays } }
    }
    var tabsSet: ArrangementSet {
        get { ArrangementSet(global: tabs, displays: tabsByDisplay) }
        set { if newValue.global != tabs { tabs = newValue.global }; if newValue.displays != tabsByDisplay { tabsByDisplay = newValue.displays } }
    }
    func isCustom(_ key: String?) -> Bool { homeSet.isCustom(key) || tabsSet.isCustom(key) }
    func setCustom(_ on: Bool, for key: String) { homeSet.setCustom(on, for: key); tabsSet.setCustom(on, for: key) }

    /// Home tiles with folders in place of their members. `folderView` draws a folder's tile.
    func homeEntries(_ tiles: [NotchWidget], folderView: @escaping @MainActor (Folder, [NotchWidget]) -> AnyView = { _, _ in AnyView(EmptyView()) }) -> [NotchWidget] {
        let ids = tiles.map(\.id), by = Dictionary(tiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return folders.entries(ids).compactMap { id in
            guard Folders.isFolder(id), let f = folders.folder(id) else { return by[id] }
            let members = folders.members(id, available: ids).compactMap { by[$0] }
            return NotchWidget(id: f.id, title: f.title, icon: "folder.fill", size: .small) { folderView(f, members) }
        }
    }
    /// Stacks one Home widget onto another or onto a folder; the folder takes the target's place in every order.
    func stack(_ item: String, onto target: String) {
        var f = folders
        guard let r = f.stack(item, onto: target) else { return }
        folders = f
        var h = homeSet
        if let l = r.left { h.editAll { $0.release(l.released, from: l.folder, dissolved: l.dissolved) } }
        if r.created { h.editAll { $0.put(r.folder, at: target) } }
        homeSet = h
    }
    /// Takes a widget out of its folder; it appears right after the folder, or in its place when the folder dissolves.
    func unstack(_ member: String) {
        var f = folders
        guard let c = f.remove(member) else { return }
        folders = f; apply(c)
    }
    func dissolve(_ folder: String) {
        var f = folders
        guard let c = f.dissolve(folder) else { return }
        folders = f; apply(c)
    }
    private func apply(_ c: FolderChange) {
        var h = homeSet
        h.editAll { $0.release(c.released, from: c.folder, dissolved: c.dissolved) }
        homeSet = h
    }

    // MARK: Lifecycle

    override func start() throws {
        sync()
        let nc = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter
        observe(nc, NSApplication.didChangeScreenParametersNotification) { $0.scheduleSync() }
        observe(ws, NSWorkspace.didWakeNotification) { $0.scheduleSync() }
        observe(ws, NSWorkspace.activeSpaceDidChangeNotification) { $0.checkFullScreen() }
        observe(ws, NSWorkspace.didActivateApplicationNotification) { $0.checkFullScreen() }
        // Settings change through `@Setting`; apply them once the new value is in place.
        objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.sync()
            if self.hideInFullScreen != self.appliedHideInFullScreen { self.checkFullScreen() }
        }.store(in: &bag)
        Toast.presenter = { [weak self] text, icon in self?.present(text, icon) ?? false }
        bridge.start()
        checkFullScreen()
    }

    override func stop() {
        pendingSync?.cancel(); pendingSync = nil
        observers.forEach { $0.0.removeObserver($0.1) }; observers = []
        bag = []
        Toast.presenter = nil
        bridge.stop()
        controllers.values.forEach { $0.close() }; controllers = [:]
    }

    private func observe(_ c: NotificationCenter, _ n: Notification.Name, _ f: @escaping @MainActor (NotchFeature) -> Void) {
        observers.append((c, c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { f(self) } }
        }))
    }

    /// Displays often come and go in bursts; settle first.
    private func scheduleSync() {
        pendingSync?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.sync(); self?.checkFullScreen() }
        pendingSync = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    func sync() {
        let screens = screenProvider().filter { !disabledDisplays.contains($0.uuid) && $0.frame.width > 0 }
        let ids = Set(screens.map(\.id))
        for (id, c) in controllers where !ids.contains(id) { c.close(); controllers[id] = nil }
        for s in screens {
            let l = layout(for: s)
            if let c = controllers[s.id] { c.apply(l) } else { controllers[s.id] = NotchWindowController(feature: self, layout: l) }
        }
    }

    private func checkFullScreen() {
        appliedHideInFullScreen = hideInFullScreen
        guard hideInFullScreen else { controllers.values.forEach { $0.setHidden(false) }; return }
        let ids = Array(controllers.keys)
        guard !ids.isEmpty, !Settings.isTesting else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
            let rects: [CGRect] = list.compactMap { w in
                guard w[kCGWindowLayer] as? Int == 0, let b = w[kCGWindowBounds] as? NSDictionary else { return nil }
                return CGRect(dictionaryRepresentation: b)
            }
            let full = Set(ids.filter { isFullScreen(windows: rects, display: CGDisplayBounds($0)) })
            DispatchQueue.main.async {
                self?.controllers.forEach { $1.setHidden(full.contains($0) && (self?.hideInFullScreen ?? false)) }
            }
        }
    }

    // MARK: Opening

    /// The notch on the display with the pointer, or any other.
    var activeController: NotchWindowController? {
        let p = NSEvent.mouseLocation
        return controllers.values.first { $0.display.layout.screen.frame.contains(p) } ?? controllers.sorted { $0.key < $1.key }.first?.value
    }
    func open(tab: String? = nil) {
        guard let c = activeController else { return }
        if let tab { c.display.tab = tab; c.tabChosen = true }
        c.send(.open)
    }
    /// For commands of other features in this module.
    static func show(tab: String) {
        if let f = current { f.open(tab: tab) } else { Toast.show("Turn on the Notch to see this", icon: "rectangle.topthird.inset.filled") }
    }

    private func present(_ text: String, _ icon: String) -> Bool {
        guard controllers.values.contains(where: { !$0.isHidden }), !hiddenActivities.contains(.toast) else { return false }
        LiveActivities.shared.post(ToastActivity.make(text, icon), for: min(6, 2 + Double(text.count) / 40))
        return true
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "notch.toggle", title: "Open or Close Notch", icon: "rectangle.topthird.inset.filled", keywords: ["widgets", "island"]) { [weak self] in
            self?.activeController?.send(.toggle)
        },
        QoLCommand(id: "notch.edit", title: "Edit Notch Widgets", icon: "square.grid.2x2") { [weak self] in
            self?.activeController?.display.editing = true
            self?.open(tab: NotchDisplay.homeTab)
        }]
    }
    override var settingsView: AnyView? { AnyView(NotchSettingsView(f: self)) }
}

enum ToastActivity {
    @MainActor static func make(_ text: String, _ icon: String) -> LiveActivity {
        let w = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium)]).width + 34
        let width = min(max(w, 150), 400)
        let row = HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
                .symbolEffect(.bounce, options: .nonRepeating, value: text)
            Text(text).font(.system(size: 12.5, weight: .medium)).lineLimit(2).minimumScaleFactor(0.85)
        }
        var a = LiveActivity(id: "toast", kind: .toast, title: text, leadingWidth: 0, trailingWidth: 0) { EmptyView() } trailing: { EmptyView() }
            .detail(CGSize(width: width, height: w > 400 ? 46 : 32)) { row.padding(.bottom, 4) }
        if w <= 400 { a.inline = (width, { AnyView(row) }) }
        return a
    }
}

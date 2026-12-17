import SwiftUI
import AppKit
import Combine
import QoLCore

/// The notch itself. Owns one window controller per enabled display.
@MainActor
final class NotchFeature: Feature {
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

    /// Tests replace this with invented displays.
    var screenProvider: @MainActor () -> [ScreenInfo] = ScreenInfo.current
    private(set) var controllers: [UInt32: NotchWindowController] = [:]
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var bag = Set<AnyCancellable>()
    private var pendingSync: DispatchWorkItem?
    private let bridge = ActivityBridge()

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
        .init(peekOnHover: peekOnHover, expandOnHover: hoverExpands, hoverDelay: hoverDelay, closeDelay: closeDelay)
    }
    func layout(for s: ScreenInfo) -> NotchLayout {
        NotchLayout(screen: s, style: style, idle: idle, size: size, cornerRadius: radius)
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
        if let tab { c.display.tab = tab }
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
            Text(text).font(.system(size: 12.5, weight: .medium)).lineLimit(2).minimumScaleFactor(0.85)
        }
        var a = LiveActivity(id: "toast", kind: .toast, title: text, leadingWidth: 0, trailingWidth: 0) { EmptyView() } trailing: { EmptyView() }
            .detail(CGSize(width: width, height: w > 400 ? 46 : 32)) { row.padding(.bottom, 4) }
        if w <= 400 { a.inline = (width, { AnyView(row) }) }
        return a
    }
}

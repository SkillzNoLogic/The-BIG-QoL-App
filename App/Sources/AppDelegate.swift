import AppKit
import SwiftUI
import Combine
import ServiceManagement
import QoLCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var bag = Set<AnyCancellable>()
    private var permissionPoll: Timer?
    private let registry = FeatureRegistry.shared
    private var signalSources: [DispatchSourceSignal] = []
    nonisolated(unsafe) private static var lockFD: Int32 = -1
    /// URLs that arrive before launching finished (a qol:// link that launched the app): features are not started yet.
    private var launched = false
    private var pendingURLs: [URL] = []

    /// Holds an exclusive lock on a file in the support folder for the life of the process. The system releases it if the app crashes.
    private static func takeInstanceLock() -> Bool {
        let path = Settings.supportDirectory.appendingPathComponent("instance.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return true } // cannot tell: do not block launching
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
        lockFD = fd
        return true
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        // One copy only, even when two bundles share the id or one was started from a terminal: a lock file decides.
        guard Self.takeInstanceLock() else {
            if let id = Bundle.main.bundleIdentifier { NSRunningApplication.runningApplications(withBundleIdentifier: id).first { $0 != .current }?.activate() }
            exit(0)
        }
        // A terminate signal (kill, launchctl, a script) gets the same clean shutdown as Quit, so every feature undoes its changes.
        for s in [SIGTERM, SIGINT, SIGHUP] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            // Not from inside this block: quitting waits for main-actor tasks, which cannot run while the main queue is busy here.
            src.setEventHandler { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }
            src.resume(); signalSources.append(src)
        }
        AppearanceController.shared.apply()
        buildMainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "The BIG QoL App")
        item.autosaveName = "BigQoLMain"
        let menu = NSMenu(); menu.delegate = self; item.menu = menu
        statusItem = item

        registry.startEnabled()
        Updater.shared.schedule()
        if Settings.defaults.bool(forKey: "updates.justInstalled") {
            Settings.defaults.removeObject(forKey: "updates.justInstalled")
            Toast.show("Updated to \(Updater.shared.currentText)", icon: "checkmark.circle")
        }
        // After an update, or the first time something waits for access, walk through the permissions instead of leaving features silently waiting.
        if Settings.defaults.bool(forKey: "app.onboarded") {
            let missing = Permissions.shared.needed(by: registry.features.filter(registry.isEnabled)).filter { !Permissions.shared.isGranted($0) }
            if !missing.isEmpty && (Permissions.shared.isNewBuild || !Settings.defaults.bool(forKey: "app.permissionSetupShown")) {
                Settings.defaults.set(true, forKey: "app.permissionSetupShown")
                DispatchQueue.main.async { [weak self] in self?.showWindow(); Navigation.shared.setup = true }
            }
        }
        HotkeyCenter.shared.syncCommands()
        registry.$revision.dropFirst().debounce(for: .milliseconds(80), scheduler: RunLoop.main)
            .sink { [weak self] _ in HotkeyCenter.shared.syncCommands(); self?.updatePoll() }.store(in: &bag)
        updatePoll()

        if !Settings.defaults.bool(forKey: "app.onboarded") { showWindow() }
        launched = true
        if !pendingURLs.isEmpty { let u = pendingURLs; pendingURLs = []; application(NSApp, open: u) }
    }

    func applicationDidBecomeActive(_ note: Notification) { Permissions.shared.refresh() }
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool { showWindow(); return true }
    /// Every feature puts back what it changed (sleep, gamma, key remaps...), then pending work gets up to 30 s.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        registry.stopAll()
        var replied = false
        let reply = { if !replied { replied = true; app.reply(toApplicationShouldTerminate: true) } }
        Task {
            for f in registry.features { await f.finishBeforeQuit() }
            try? await Task.sleep(for: .seconds(1)) // some restores run in a subprocess
            reply()
        }
        Task { try? await Task.sleep(for: .seconds(30)); reply() }
        return .terminateLater
    }

    /// Granting Accessibility sends no notification, so poll only while a feature is waiting.
    private func updatePoll() {
        let waiting = registry.features.contains { if case .needsPermission = $0.state { true } else { false } }
        if waiting, permissionPoll == nil {
            permissionPoll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
                MainActor.assumeIsolated { Permissions.shared.refresh() }
            }
        } else if !waiting { permissionPoll?.invalidate(); permissionPoll = nil }
    }

    /// qol://run/<command-id>, qol://settings, qol://feature/<id>
    func application(_ application: NSApplication, open urls: [URL]) {
        guard launched else { pendingURLs += urls; return }
        for u in urls where u.scheme == "qol" {
            switch u.host {
            case "run":
                // Any web page can open a URL, so destructive commands are refused here.
                let id = u.lastPathComponent
                if !registry.run(command: id, fromAutomation: true) { Toast.show("Command not available: \(id)", icon: "exclamationmark.triangle") }
            case "feature": Navigation.shared.open(feature: u.lastPathComponent); showWindow()
            default: showWindow()
            }
        }
    }

    // MARK: Window

    @objc func showWindow() {
        if window == nil {
            let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 980, height: 660),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "The BIG QoL App"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentMinSize = CGSize(width: 820, height: 520)
            w.contentView = NSHostingView(rootView: RootView())
            w.center(); w.setFrameAutosaveName("BigQoLSettings")
            window = w
            NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: w)
                .sink { _ in NSApp.setActivationPolicy(.accessory) }.store(in: &bag)
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Status menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let waiting = registry.features.filter { if case .needsPermission = $0.state { true } else { false } }
        if !waiting.isEmpty {
            add(menu, "\(waiting.count) feature\(waiting.count == 1 ? " needs" : "s need") permission…", "exclamationmark.triangle") { [weak self] in
                Navigation.shared.selection = .permissions; self?.showWindow()
            }
            menu.addItem(.separator())
        }
        for category in FeatureCategory.allCases {
            let features = registry.features.filter { $0.info.category == category && $0.isRunning && !$0.commands.isEmpty }
            guard !features.isEmpty else { continue }
            let sub = NSMenu()
            for f in features {
                if sub.numberOfItems > 0 { sub.addItem(.separator()) }
                sub.addItem(.sectionHeader(title: f.info.title))
                for c in f.commands { add(sub, c.title, c.icon, shortcut: HotkeyCenter.shared.binding(for: c)?.display) { c.run() } }
            }
            let item = NSMenuItem(title: category.rawValue, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: category.icon, accessibilityDescription: nil)
            item.submenu = sub
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if let r = Updater.shared.available {
            add(menu, "Install Update \(r.version?.description ?? r.tag_name)…", "arrow.down.circle") { [weak self] in
                Navigation.shared.selection = .general; self?.showWindow()
            }
        }
        add(menu, "Check for Updates…", "arrow.triangle.2.circlepath") { [weak self] in
            Navigation.shared.selection = .general; self?.showWindow(); Task { await Updater.shared.check(userInitiated: true) }
        }
        add(menu, "Settings…", "gearshape") { [weak self] in self?.showWindow() }
        add(menu, "Quit The BIG QoL App", "power") { NSApp.terminate(nil) }
    }

    private func add(_ menu: NSMenu, _ title: String, _ icon: String, shortcut: String? = nil, _ run: @escaping @MainActor () -> Void) {
        let i = ActionItem(title: title, run: run)
        i.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        if let shortcut { i.badge = NSMenuItemBadge(string: shortcut) }
        menu.addItem(i)
    }

    /// Accessory apps have no menu bar, but text fields still need ⌘C/⌘V and windows ⌘W.
    private func buildMainMenu() {
        let main = NSMenu()
        func menu(_ title: String, _ items: [(String, Selector, String)]) {
            let m = NSMenu(title: title)
            items.forEach { m.addItem(withTitle: $0.0, action: $0.1, keyEquivalent: $0.2) }
            let i = NSMenuItem(); i.submenu = m; main.addItem(i)
        }
        menu("The BIG QoL App", [("Hide", #selector(NSApplication.hide(_:)), "h"), ("Quit", #selector(NSApplication.terminate(_:)), "q")])
        menu("Edit", [("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"), ("Cut", #selector(NSText.cut(_:)), "x"),
                      ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
        menu("Window", [("Close", #selector(NSWindow.performClose(_:)), "w"), ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        NSApp.mainMenu = main
    }
}

@MainActor final class ActionItem: NSMenuItem {
    private let handler: @MainActor () -> Void
    init(title: String, run: @escaping @MainActor () -> Void) {
        handler = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() { handler() }
}

@MainActor final class LoginItem: ObservableObject {
    var isOn: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { Toast.show("Could not change login item: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
            objectWillChange.send()
        }
    }
}

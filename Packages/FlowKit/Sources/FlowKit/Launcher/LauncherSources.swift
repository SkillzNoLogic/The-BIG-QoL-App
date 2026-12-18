import AppKit
import ApplicationServices
import CoreServices
import QoLCore

/// Builds launcher items. Everything that touches other apps is here; ranking stays in LauncherModel.
@MainActor enum LauncherSources {
    static func reveal(_ p: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
    static func copy(_ s: String, _ what: String = "Copied") { NSPasteboard.general.copyText(s); Toast.show(what, icon: "doc.on.doc") }
    static func open(_ u: URL, with app: URL? = nil) {
        let c = NSWorkspace.OpenConfiguration()
        let done: @Sendable (NSRunningApplication?, Error?) -> Void = { _, e in if let e { let m = e.localizedDescription; Task { @MainActor in Toast.show(m, icon: "exclamationmark.triangle") } } }
        if let app { NSWorkspace.shared.open([u], withApplicationAt: app, configuration: c, completionHandler: done) } else { NSWorkspace.shared.open(u, configuration: c, completionHandler: done) }
    }

    static func app(_ a: AppIndex.App, showFolder: Bool = false) -> LauncherItem {
        let u = URL(fileURLWithPath: a.path)
        return LauncherItem(id: "app:\(a.path)", title: a.name, subtitle: showFolder ? a.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") : "", icon: .file((a.path as NSString).resolvingSymlinksInPath), kind: .app, keywords: a.alternate == a.name ? [] : [a.alternate], path: a.path, actions: [
            LauncherAction(title: "Open", icon: "arrow.up.forward.app", shortcut: "↩") {
                NSWorkspace.shared.openApplication(at: u, configuration: .init()) { _, e in if let e { let m = e.localizedDescription; Task { @MainActor in Toast.show(m, icon: "exclamationmark.triangle") } } }
            },
            LauncherAction(title: "Show in Finder", icon: "folder", shortcut: "⌘↩") { reveal(a.path) },
            LauncherAction(title: "Copy Path", icon: "doc.on.doc", shortcut: "⌘C") { copy(a.path, "Path copied") },
        ])
    }

    static func commands() -> [LauncherItem] {
        FeatureRegistry.shared.commands.filter { $0.id != "launcher.toggle" }.map { c in
            let id = c.id
            var run = LauncherAction(title: "Run", icon: "play", shortcut: "↩") { FeatureRegistry.shared.run(command: id) }
            // Commands ending in "…" ask by themselves, and so does clearing the clipboard history.
            if c.isDestructive, !c.title.hasSuffix("…"), id != "clipboard.clear" { run.confirmation = (c.title, c.subtitle.isEmpty ? "This changes or removes something. Continue?" : c.subtitle, "Continue") }
            return LauncherItem(id: "command:\(id)", title: c.title, subtitle: c.subtitle, icon: .symbol(c.icon), kind: .command, keywords: c.keywords, actions: [run])
        }
    }

    static func panes() -> [LauncherItem] {
        SettingsPane.all.map { p in
            LauncherItem(id: "pane:\(p.id)", title: p.name, subtitle: "System Settings", icon: .symbol(p.icon), kind: .setting, keywords: p.keywords + ["settings \(p.name)"],
                         actions: [LauncherAction(title: "Open", icon: "gear", shortcut: "↩") { open(p.url) }])
        }
    }

    static func system() -> [LauncherItem] {
        func item(_ id: String, _ t: String, _ icon: String, _ k: [String], ask: (String, String, String)? = nil, _ run: @escaping @MainActor () -> Void) -> LauncherItem {
            LauncherItem(id: "system:\(id)", title: t, subtitle: "System", icon: .symbol(icon), kind: .system, keywords: k,
                         actions: [LauncherAction(title: t, icon: icon, shortcut: "↩", confirmation: ask.map { (title: $0.0, message: $0.1, button: $0.2) }, run: run)])
        }
        func tell(_ app: String, _ verb: String) { Task { let r = await Shell.appleScript("tell application \"\(app)\" to \(verb)", timeout: 120); if !r.ok { Toast.show(r.stderr.contains("-1743") ? "Allow control of \(app) in Privacy & Security → Automation" : r.stderr.trimmed, icon: "exclamationmark.triangle") } } }
        let lose = "Open apps are asked to quit; unsaved work may need your attention."
        var out = [
            item("sleep", "Sleep", "moon.zzz", ["suspend"]) { Task { _ = await Shell.run("/usr/bin/pmset", ["sleepnow"]) } },
            item("display-sleep", "Turn Off Displays", "display", ["sleep display screen"]) { Task { _ = await Shell.run("/usr/bin/pmset", ["displaysleepnow"]) } },
            item("lock", "Lock Screen", "lock", ["lock"]) { lockScreen() },
            item("saver", "Start Screen Saver", "sparkles.tv", ["screensaver"]) { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app"), configuration: .init()) },
            item("restart", "Restart", "arrow.clockwise", ["reboot"], ask: ("Restart this Mac?", lose, "Restart")) { tell("System Events", "restart") },
            item("shutdown", "Shut Down", "power", ["power off"], ask: ("Shut down this Mac?", lose, "Shut Down")) { tell("System Events", "shut down") },
            item("logout", "Log Out", "rectangle.portrait.and.arrow.right", ["sign out"], ask: ("Log out?", lose, "Log Out")) { tell("System Events", "log out") },
            item("empty-trash", "Empty Trash", "trash", ["bin delete"], ask: ("Empty the Trash?", "Finder will permanently delete everything in the Trash. This cannot be undone.", "Empty Trash")) { tell("Finder", "empty trash") },
            item("open-trash", "Open Trash", "trash", ["bin"]) { open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash")) },
        ]
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeNameKey], options: .skipHiddenVolumes) ?? []
        for v in vols {
            guard let r = try? v.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeNameKey]), r.volumeIsEjectable == true || r.volumeIsRemovable == true || r.volumeIsInternal == false, v.path != "/" else { continue }
            let n = r.volumeName ?? v.lastPathComponent
            out.append(item("eject:\(v.path)", "Eject \(n)", "eject", ["unmount"]) {
                Task.detached {
                    var msg = "\(n) can be removed"
                    do { try NSWorkspace.shared.unmountAndEjectDevice(at: v) } catch { msg = error.localizedDescription }
                    let m = msg; await MainActor.run { Toast.show(m, icon: "eject") }
                }
            })
        }
        return out
    }

    static func lockScreen() {
        typealias Fn = @convention(c) () -> Int32
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY), let s = dlsym(h, "SACLockScreenImmediate") {
            _ = unsafeBitCast(s, to: Fn.self)()
        } else if AXIsProcessTrusted() { Synth.key(12, flags: [.maskCommand, .maskControl]) }
        else { Toast.show("Could not lock the screen on this version of macOS", icon: "exclamationmark.triangle") }
    }

    static func runningApps() -> [LauncherItem] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }.map { a in
            let n = a.localizedName ?? "App"
            return LauncherItem(id: "quit:\(a.bundleIdentifier ?? n)", title: "Quit \(n)", subtitle: "Running", icon: a.bundleURL.map { .file($0.path) } ?? .symbol("app"), kind: .running, keywords: ["close \(n)"], actions: [
                LauncherAction(title: "Quit", icon: "xmark.circle", shortcut: "↩") { if !a.terminate() { Toast.show("\(n) did not accept the request", icon: "exclamationmark.triangle") } },
                LauncherAction(title: "Force Quit", icon: "bolt.circle", confirmation: ("Force quit \(n)?", "Unsaved changes in \(n) will be lost.", "Force Quit")) { a.forceTerminate() },
                LauncherAction(title: "Hide", icon: "eye.slash") { a.hide() },
            ])
        }
    }

    /// Open windows: the window server lists them on every Space, Accessibility supplies titles and raises the one picked.
    /// Runs off the main thread; apps that hang are skipped after 0.15 s.
    static func windows() async -> [LauncherItem] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
        let apps = Dictionary(running.map { ($0.processIdentifier, ($0.localizedName ?? "", $0.bundleURL?.path)) }, uniquingKeysWith: { a, _ in a })
        let trusted = AXIsProcessTrusted()
        let (entries, refs): ([WindowList.Entry], [pid_t: [Int: AXRef]]) = await Task.detached(priority: .userInitiated) {
            let cg = WindowList.windowServer(pids: Set(apps.keys))
            // Only apps with a window are asked, which keeps slow apps without windows out of the way.
            var ax: [WindowList.AXWin] = [], refs: [pid_t: [Int: AXRef]] = [:]
            if trusted {
                for pid in Set(cg.map(\.pid)) {
                    for (w, r) in AXRead.windows(pid: pid) { ax.append(w); refs[pid, default: [:]][w.index] = r }
                }
            }
            return (WindowList.merge(cg: cg, ax: ax, appNames: apps.mapValues(\.0)), refs)
        }.value
        return entries.enumerated().map { i, e in
            let path = apps[e.pid]?.1, ref = e.axIndex.flatMap { refs[e.pid]?[$0] }
            let sub = e.axIndex == nil && e.title == e.app ? "\(e.count) window\(e.count == 1 ? "" : "s")\(trusted ? "" : " · titles need Accessibility")" : "\(e.app) window"
            return LauncherItem(id: "window:\(e.pid):\(i)", title: e.title, subtitle: sub, icon: path.map { .file($0) } ?? .symbol("macwindow"), kind: .window, keywords: ["\(e.app) \(e.title)"], actions: [
                LauncherAction(title: "Switch to Window", icon: "macwindow", shortcut: "↩") { focus(pid: e.pid, ref) },
                LauncherAction(title: "Copy Title", icon: "doc.on.doc", shortcut: "⌘C") { copy(e.title) },
            ])
        }
    }
    /// Raises the window when Accessibility knows it, otherwise brings its app forward (macOS then switches Space).
    static func focus(pid: pid_t, _ ref: AXRef?) {
        let app = NSRunningApplication(processIdentifier: pid)
        guard let ref else { app?.activate(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            AXUIElementSetAttributeValue(ref.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(ref.element, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(ref.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            DispatchQueue.main.async { app?.activate() }
        }
    }

    /// Commands from the menu bar of the app that was in front when the launcher opened.
    static func menuItems(_ cs: [(MenuCommand, AXRef?)], app: NSRunningApplication) -> [(MenuCommand, LauncherItem)] {
        let name = app.localizedName ?? "App", icon: LauncherIcon = app.bundleURL.map { .file($0.path) } ?? .symbol("menubar.rectangle")
        return cs.enumerated().compactMap { i, x in
            guard let ref = x.1 else { return nil }
            let c = x.0
            return (c, LauncherItem(id: "menu:\(app.bundleIdentifier ?? name):\(c.path.joined(separator: "/"))", title: c.title, subtitle: "\(name) › \(c.location)\(c.shortcut.isEmpty ? "" : "   \(c.shortcut)")", icon: icon, kind: .menu, keywords: [], actions: [
                LauncherAction(title: "Choose Menu Item", icon: "filemenu.and.selection", shortcut: "↩") {
                    // Pressing waits for the app; a dialog it opens must not freeze BigQoL.
                    DispatchQueue.global(qos: .userInitiated).async {
                        let r = AXUIElementPerformAction(ref.element, kAXPressAction as CFString)
                        if r != .success, r != .cannotComplete { DispatchQueue.main.async { Toast.show("\(name) did not accept “\(c.title)”", icon: "exclamationmark.triangle") } }
                    }
                },
            ]))
        }
    }

    static func file(_ h: FileHit) -> LauncherItem {
        let u = URL(fileURLWithPath: h.path)
        let dir = (h.path as NSString).deletingLastPathComponent.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        var actions = [
            LauncherAction(title: "Open", icon: "arrow.up.forward.app", shortcut: "↩") { open(u) },
            LauncherAction(title: "Show in Finder", icon: "folder", shortcut: "⌘↩") { reveal(h.path) },
            LauncherAction(title: "Copy Path", icon: "doc.on.doc", shortcut: "⌘C") { copy(h.path, "Path copied") },
            LauncherAction(title: "Copy File", icon: "doc.on.clipboard") { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([u as NSURL]); Toast.show("File copied") },
            LauncherAction(title: "AirDrop…", icon: "dot.radiowaves.left.and.right") { AirDrop.send([u]) },
            LauncherAction(title: "Move to Trash", icon: "trash", confirmation: ("Move “\(h.name)” to the Trash?", h.path, "Move to Trash")) {
                let o = SafeFiles.trash([u]); Toast.show(o.failed.first?.1 ?? "Moved to Trash", icon: "trash")
            },
        ]
        for a in NSWorkspace.shared.urlsForApplications(toOpen: u).dropFirst().prefix(5) {
            actions.append(LauncherAction(title: "Open with \(a.deletingPathExtension().lastPathComponent)", icon: "app") { open(u, with: a) })
        }
        return LauncherItem(id: "file:\(h.path)", title: h.name, subtitle: dir, icon: .file(h.path), kind: .file, path: h.path, actions: actions)
    }

    /// The file actions above are costly to build per result; they are added only for the selected row.
    static func lightFile(_ h: FileHit) -> LauncherItem {
        let dir = (h.path as NSString).deletingLastPathComponent.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return LauncherItem(id: "file:\(h.path)", title: h.name, subtitle: dir, icon: .file(h.path), kind: .file, path: h.path, actions: [
            LauncherAction(title: "Open", icon: "arrow.up.forward.app", shortcut: "↩") { open(URL(fileURLWithPath: h.path)) }])
    }

    static func quicklink(_ l: Quicklink, query: String) -> LauncherItem {
        let named = l.needsQuery && !query.isEmpty
        return LauncherItem(id: "link:\(l.id)", title: named ? "\(l.name): \(query)" : l.name, subtitle: l.url, icon: .symbol("link"), kind: .link, keywords: [l.name], copyText: l.resolved(query)?.absoluteString, actions: [
            LauncherAction(title: "Open Link", icon: "safari", shortcut: "↩") { if let u = l.resolved(query) { open(u) } else { Toast.show("This link is not a valid address", icon: "exclamationmark.triangle") } },
            LauncherAction(title: "Copy Link", icon: "doc.on.doc", shortcut: "⌘C") { copy(l.resolved(query)?.absoluteString ?? l.url) },
        ])
    }

    static func define(_ word: String) -> LauncherItem? {
        guard let d = DictionaryLookup.define(word) else { return nil }
        return LauncherItem(id: "define:\(word.lowercased())", title: word, subtitle: String(d.prefix(300)), icon: .symbol("character.book.closed"), kind: .dictionary, copyText: d, fixedScore: 1500, actions: [
            LauncherAction(title: "Open in Dictionary", icon: "character.book.closed", shortcut: "↩") { DictionaryLookup.openApp(word) },
            LauncherAction(title: "Copy Definition", icon: "doc.on.doc", shortcut: "⌘C") { copy(d) },
        ])
    }

    static func answer(_ id: String, _ title: String, _ sub: String, icon: String, copy value: String) -> LauncherItem {
        LauncherItem(id: "answer:\(id)", title: title, subtitle: sub, icon: .symbol(icon), kind: .answer, copyText: value, fixedScore: 2000, actions: [
            LauncherAction(title: "Copy Answer", icon: "doc.on.doc", shortcut: "↩") { copy(value) },
            LauncherAction(title: "Paste into App", icon: "arrow.down.doc") { Task { await TextBridge.insert(value) } },
        ])
    }
}

enum DictionaryLookup {
    static func define(_ w: String) -> String? {
        let s = w.trimmed as NSString
        guard s.length > 0, s.length < 60 else { return nil }
        return DCSCopyTextDefinition(nil, s, CFRange(location: 0, length: s.length))?.takeRetainedValue() as String?
    }
    @MainActor static func openApp(_ w: String) {
        if let e = w.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), let u = URL(string: "dict://\(e)") { NSWorkspace.shared.open(u) }
    }
}

/// Bookmarks of installed browsers, read only after the user switches this on.
enum BrowserBookmarks {
    struct Mark: Equatable, Sendable { let title: String; let url: String }
    static let chromium = ["Google/Chrome", "BraveSoftware/Brave-Browser", "Microsoft Edge", "Arc/User Data", "Vivaldi", "Chromium"]
    static func parseChromium(_ d: Data) -> [Mark] {
        guard let v = try? JSONValue(data: d), let roots = v["roots"]?.object else { return [] }
        var out: [Mark] = []
        func walk(_ n: JSONValue, _ depth: Int) {
            guard depth < 40 else { return }
            if n["type"]?.string == "url", let u = n["url"]?.string { out.append(Mark(title: n["name"]?.string?.nilIfEmpty ?? u, url: u)) }
            n["children"]?.array?.forEach { walk($0, depth + 1) }
        }
        roots.keys.sorted().forEach { walk(roots[$0]!, 0) }
        return out
    }
    static func parseSafari(_ d: Data) -> [Mark] {
        guard let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return [] }
        var out: [Mark] = []
        func walk(_ n: [String: Any], _ depth: Int) {
            guard depth < 40 else { return }
            if let u = n["URLString"] as? String { out.append(Mark(title: (n["URIDictionary"] as? [String: Any])?["title"] as? String ?? u, url: u)) }
            (n["Children"] as? [[String: Any]])?.forEach { walk($0, depth + 1) }
        }
        walk(p, 0); return out
    }
    static func load() -> [Mark] {
        let base = NSHomeDirectory() + "/Library/Application Support/"
        var out: [Mark] = []
        for b in chromium {
            for prof in (try? FileManager.default.contentsOfDirectory(atPath: base + b)) ?? [] where prof == "Default" || prof.hasPrefix("Profile ") {
                if let d = FileManager.default.contents(atPath: "\(base)\(b)/\(prof)/Bookmarks") { out += parseChromium(d) }
            }
        }
        if let d = FileManager.default.contents(atPath: NSHomeDirectory() + "/Library/Safari/Bookmarks.plist") { out += parseSafari(d) }
        var seen = Set<String>(); return out.filter { seen.insert($0.url).inserted }
    }
}

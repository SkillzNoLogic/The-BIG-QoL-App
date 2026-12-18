import AppKit
import SwiftUI
import Carbon.HIToolbox
import QoLCore

/// What a key press means inside the launcher window.
enum LauncherKey: Equatable {
    case up, down, run, reveal, actions, copy, ask, back, preview, pick(Int), settings
    static func map(code: Int, chars: String, mods: NSEvent.ModifierFlags, hasTextSelection: Bool) -> LauncherKey? {
        let m = mods.intersection([.command, .option, .control, .shift])
        switch code {
        case kVK_UpArrow where m.isEmpty: return .up
        case kVK_DownArrow where m.isEmpty: return .down
        case kVK_Return, kVK_ANSI_KeypadEnter: return m == .command ? .reveal : m.isEmpty ? .run : nil
        case kVK_Tab where m.isEmpty: return .ask
        case kVK_Escape: return .back
        default: break
        }
        if m == .control { return chars == "n" || chars == "j" ? .down : chars == "p" || chars == "k" ? .up : nil }
        guard m == .command else { return nil }
        switch chars {
        case "k": return .actions
        case "y": return .preview
        case ",": return .settings
        // ⌘C on marked text in the search field must stay an ordinary copy.
        case "c": return hasTextSelection ? nil : .copy
        default: if let n = Int(chars), (1...9).contains(n) { return .pick(n - 1) }; return nil
        }
    }
}

@MainActor final class LauncherFeature: Feature {
    @Setting("launcher.searchFiles") var searchFiles = true
    @Setting("launcher.searchContents") var searchContents = true
    @Setting("launcher.fileScopes") var fileScopes = [NSHomeDirectory()]
    @Setting("launcher.exclusions") var exclusions = ["~/Library", "node_modules", ".git", "DerivedData", ".build", "Pods", ".Trash", "__pycache__", ".venv"]
    @Setting("launcher.currency") var currency = true
    @Setting("launcher.webSearch") var webSearch = false
    @Setting("launcher.webSearchURL") var webSearchURL = "https://duckduckgo.com/?q={query}"
    @Setting("launcher.browserBookmarks") var browserBookmarks = false
    @Setting("launcher.menuCommands") var menuCommands = true
    @Setting("launcher.quicklinks") var quicklinks = [
        Quicklink(name: "Maps", url: "https://maps.apple.com/?q={query}"), Quicklink(name: "YouTube", url: "https://www.youtube.com/results?search_query={query}"),
        Quicklink(name: "GitHub", url: "https://github.com/search?q={query}"), Quicklink(name: "Wikipedia", url: "https://en.wikipedia.org/w/index.php?search={query}")]
    @Setting("launcher.aliases") var aliases: [String: String] = [:]
    @Setting("launcher.keepHistory") var keepHistory = true
    @Setting("launcher.theme") var theme = LauncherTheme.system
    @Setting("launcher.accent") var accent = LauncherAccent.system
    @Setting("launcher.compact") var compact = false
    @Published private(set) var learning = UsageLearning()
    private(set) var history: [String] = []

    private struct Memory: Codable { var learning = UsageLearning(); var history: [String] = [] }
    private let store: JSONStore<Memory>
    private(set) lazy var model = LauncherModel(self)
    private var panel: FloatingPanel?
    private var monitor: Any?
    private var blur: NSObjectProtocol?

    init() {
        store = JSONStore("launcher.json")
        super.init(FeatureInfo(id: "launcher", title: "Launcher", summary: "Open apps, files, settings and every BigQoL command from the keyboard. Also calculates, converts and defines words. Contacts frankfurter.dev only when you type a currency conversion.",
            icon: "magnifyingglass", category: .launcher, enabledByDefault: true, keywords: ["spotlight", "raycast", "alfred", "search", "calculator"],
            limitations: "File search uses the Spotlight index, so folders excluded from Spotlight are not found. Window titles and menu commands need Accessibility access; without it windows are listed per app, with titles only if Screen Recording is allowed. Windows on other Spaces are brought forward by switching to their app. Menu commands are those of the app in front when the launcher opens; menus an app fills only when opened are not found."))
    }

    override func start() throws {
        let m = store.load() ?? Memory()
        learning = m.learning; history = m.history
        model.close = { [weak self] in self?.hide() }
        model.warmUp()
        if !Settings.isTesting { buildPanel() }
    }
    override func stop() {
        hide(); panel?.contentView = nil; panel = nil
        store.flush(Memory(learning: learning, history: history))
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "launcher.toggle", title: "Open Launcher", icon: "magnifyingglass", keywords: ["search"], defaultHotkey: Hotkey(kVK_Space, .option)) { [weak self] in self?.toggle() },
         QoLCommand(id: "launcher.emoji", title: "Search Emoji in Launcher", icon: "face.smiling") { [weak self] in self?.show(initial: ":") }]
    }
    override var settingsView: AnyView? { AnyView(LauncherSettings(f: self)) }

    // MARK: window

    /// Built once and kept, so that opening is only an order-front.
    private func buildPanel() {
        let p = FloatingPanel(size: CGSize(width: 720, height: 460), level: .modalPanel, keyable: true) { LauncherView(f: self, m: model) }
        p.hasShadow = true
        p.onCancel = { [weak self] in self?.handle(.back) }
        panel = p
    }
    func toggle() { panel?.isVisible == true ? hide() : show() }
    func show(initial: String = "") {
        guard let p = panel else { return }
        model.prepare(initial: initial)
        if let f = (NSScreen.underMouse ?? NSScreen.main)?.visibleFrame { p.setFrameOrigin(CGPoint(x: (f.midX - p.frame.width / 2).rounded(), y: (f.maxY - p.frame.height - f.height * 0.16).rounded())) }
        present()
    }
    /// Shows the window as it is, for example again after a confirmation dialog took the focus.
    func present() {
        guard let p = panel else { return }
        p.makeKeyAndOrderFront(nil)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak p] e in
            guard let self, let p, e.window === p else { return e }
            let editor = p.firstResponder as? NSTextView
            // An input method is composing: arrows and return belong to it.
            if editor?.hasMarkedText() == true { return e }
            guard let k = LauncherKey.map(code: Int(e.keyCode), chars: e.charactersIgnoringModifiers?.lowercased() ?? "", mods: e.modifierFlags, hasTextSelection: (editor?.selectedRange().length ?? 0) > 0) else { return e }
            return self.handle(k) ? nil : e
        }
        blur = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: p, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.hide() } }
    }
    func hide() {
        if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil
        if let blur { NotificationCenter.default.removeObserver(blur) }; blur = nil
        guard let p = panel, p.isVisible else { return }
        p.orderOut(nil); model.tearDown()
    }
    @discardableResult func handle(_ k: LauncherKey) -> Bool {
        // Argument fields and script output use the ordinary text keys.
        if case .arguments(let s) = model.mode {
            switch k { case .run: model.run(s, model.arguments); return true; case .back: model.mode = .search; return true; default: return false }
        }
        if case .output = model.mode { if k == .back { model.mode = .search; return true }; if k != .copy { return false }; LauncherSources.copy(model.output); return true }
        switch k {
        case .up: model.move(-1)
        case .down: model.move(1)
        case .run: model.activate()
        case .reveal: model.reveal()
        case .actions: model.actionSelection = 0; model.mode = model.mode == .actions ? .search : .actions
        case .copy: model.copyCurrent()
        case .ask: model.askAI()
        case .back: if !model.back() { hide() }
        case .preview: model.showPreview.toggle()
        case .pick(let n): model.activate(n)
        case .settings: return false
        }
        return true
    }

    // MARK: memory

    func record(_ i: LauncherItem, query: String) {
        if i.kind != .answer, i.kind != .ai, i.kind != .web { learning.record(i.id, query: query) }
        let q = query.trimmed
        if keepHistory, q.count > 1 { history.removeAll { $0 == q }; history.insert(q, at: 0); history = Array(history.prefix(50)) }
        store.save(Memory(learning: learning, history: history))
    }
    func forget(_ id: String) { learning.forget(id); store.save(Memory(learning: learning, history: history)) }
    func clearMemory() { learning = UsageLearning(); history = []; store.save(Memory(), delay: 0) }
    func setAlias(_ s: String, for id: String) {
        let k = s.trimmed.lowercased()
        var a = aliases.filter { $0.value != id }
        if !k.isEmpty { a[k] = id }
        aliases = a
    }
    func scriptItems(_ m: LauncherModel) -> [LauncherItem] {
        guard let e = FeatureRegistry.shared.feature(ExtensionsFeature.self), e.isRunning else { return [] }
        return e.scripts.map { s in
            LauncherItem(id: "script:\(s.path)", title: s.title, subtitle: s.package ?? "Script", icon: s.emoji.map { .text($0) } ?? .symbol("terminal"), kind: .script, keywords: [s.details ?? ""].filter { !$0.isEmpty }, path: s.path, actions: [
                LauncherAction(title: "Run", icon: "play", shortcut: "↩", keepsOpen: true) { [weak m] in m?.start(s) },
                LauncherAction(title: "Edit Script", icon: "pencil") { LauncherSources.open(URL(fileURLWithPath: s.path), with: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")) },
                LauncherAction(title: "Show in Finder", icon: "folder", shortcut: "⌘↩") { LauncherSources.reveal(s.path) }])
        }
    }

    /// Spotlight's own shortcut. Read only: macOS applies changes only when made in System Settings.
    static var spotlightUsesCommandSpace: Bool {
        guard let d = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys") else { return true }
        return spotlightUsesCommandSpace(d)
    }
    static func spotlightUsesCommandSpace(_ keys: [String: Any]) -> Bool {
        guard let k = keys["64"] as? [String: Any] else { return true }
        if (k["enabled"] as? NSNumber)?.boolValue == false { return false }
        guard let p = (k["value"] as? [String: Any])?["parameters"] as? [NSNumber], p.count == 3 else { return true }
        return p[1].intValue == kVK_Space && p[2].intValue == 0x100000
    }
}

enum LauncherTheme: String, Codable, CaseIterable { case system = "System", light = "Light", dark = "Dark"
    var scheme: ColorScheme? { switch self { case .system: nil; case .light: .light; case .dark: .dark } }
}
enum LauncherAccent: String, Codable, CaseIterable { case system = "System", blue = "Blue", purple = "Purple", pink = "Pink", orange = "Orange", green = "Green", graphite = "Graphite"
    var color: Color { switch self { case .system: .accentColor; case .blue: .blue; case .purple: .purple; case .pink: .pink; case .orange: .orange; case .green: .green; case .graphite: .gray } }
}

struct LauncherSettings: View {
    @ObservedObject var f: LauncherFeature
    @State private var spotlight = LauncherFeature.spotlightUsesCommandSpace
    @State private var scope = ""
    private var toggleCommand: QoLCommand { f.commands[0] }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Shortcut", footer: "macOS does not let apps change the Spotlight shortcut. Open Keyboard Shortcuts → Spotlight and clear “Show Spotlight search”, then press Use ⌘Space.") {
                SettingsRow("Open launcher") { HotkeyRecorder(Binding(get: { HotkeyCenter.shared.binding(for: toggleCommand) }, set: { HotkeyCenter.shared.bind(toggleCommand, to: $0); f.objectWillChange.send() })) }
                SettingsRow("Replace Spotlight", detail: spotlight ? "Spotlight is using ⌘Space." : "⌘Space is free.") {
                    if spotlight {
                        HStack { Button("Open Keyboard Settings") { LauncherSources.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts")!) }; Button("Check Again") { spotlight = LauncherFeature.spotlightUsesCommandSpace } }
                    } else { Button("Use ⌘Space") { HotkeyCenter.shared.bind(toggleCommand, to: Hotkey(kVK_Space, .command)); f.objectWillChange.send() } }
                }
            }
            SettingsGroup("Files", footer: "Try “pdf budget”, “kind:image in:Downloads”, “ext:swift content:parser” or “modified:week”. ⌘Y shows a preview.") {
                Toggle("Search files", isOn: $f.searchFiles)
                Toggle("Search inside files", isOn: $f.searchContents).disabled(!f.searchFiles)
                ForEach(f.fileScopes, id: \.self) { s in
                    SettingsRow(s.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { Button { f.fileScopes.removeAll { $0 == s } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).accessibilityLabel("Remove \(s)").disabled(f.fileScopes.count == 1) }
                }
                Button("Add Folder…") { f.fileScopes += pickFiles(folders: true).map(\.path).filter { !f.fileScopes.contains($0) } }
                SettingsRow("Never show", detail: "Folder names or paths, separated by commas") {
                    TextField("Exclusions", text: Binding(get: { f.exclusions.joined(separator: ", ") }, set: { f.exclusions = $0.split(separator: ",").map { String($0).trimmed }.filter { !$0.isEmpty } })).textFieldStyle(.roundedBorder).frame(width: 260)
                }
            }
            SettingsGroup("Results") {
                Toggle("Currency conversion (frankfurter.dev)", isOn: $f.currency)
                Toggle("Browser bookmarks", isOn: $f.browserBookmarks)
                Toggle("Menu commands of the app in front (needs Accessibility)", isOn: $f.menuCommands)
                Toggle("Offer web search as the last result", isOn: $f.webSearch)
                if f.webSearch { TextField("Search address", text: $f.webSearchURL).textFieldStyle(.roundedBorder) }
                SettingsRow("Remember searches and rank by use") { HStack { Toggle("", isOn: $f.keepHistory); Button("Clear") { f.clearMemory() } } }
            }
            SettingsGroup("Quick links", footer: "{query} is replaced by what you type after the name.") {
                ForEach($f.quicklinks) { $l in
                    HStack { TextField("Name", text: $l.name).frame(width: 110); TextField("Address", text: $l.url)
                        Button { let id = l.id; f.quicklinks.removeAll { $0.id == id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).accessibilityLabel("Remove link") }.textFieldStyle(.roundedBorder)
                }
                Button("Add Link") { f.quicklinks.append(Quicklink(name: "New link", url: "https://")) }
            }
            SettingsGroup("Look") {
                SettingsRow("Appearance") { Picker("", selection: $f.theme) { ForEach(LauncherTheme.allCases, id: \.self) { Text($0.rawValue) } }.frame(width: 140) }
                SettingsRow("Highlight") { Picker("", selection: $f.accent) { ForEach(LauncherAccent.allCases, id: \.self) { Text($0.rawValue) } }.frame(width: 140) }
                Toggle("Compact rows", isOn: $f.compact)
            }
            if !f.aliases.isEmpty {
                SettingsGroup("Aliases") {
                    ForEach(f.aliases.keys.sorted(), id: \.self) { k in SettingsRow(k, detail: f.aliases[k]) { Button("Remove") { f.aliases[k] = nil } } }
                }
            }
        }
    }
}

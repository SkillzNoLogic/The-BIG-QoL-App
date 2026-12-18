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
    /// Aliases and quick links are the user's own entries: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["launcher.aliases", "launcher.quicklinks"] }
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
    // Window
    @Setting("launcher.width") var width = 720.0
    @Setting("launcher.height") var height = 460.0
    @Setting("launcher.position") var position = LauncherPosition.upper
    @Setting("launcher.searchFontSize") var searchFontSize = 22.0
    @Setting("launcher.hideOnBlur") var hideOnBlur = true
    @Setting("launcher.restoreQuery") var restoreQuery = false
    // Rows
    @Setting("launcher.showSubtitles") var showSubtitles = true
    @Setting("launcher.showShortcuts") var showShortcuts = true
    @Setting("launcher.showKinds") var showKinds = true
    @Setting("launcher.showFooter") var showFooter = true
    @Setting("launcher.maxResults") var maxResults = 60
    @Setting("launcher.maxFileResults") var maxFileResults = 30
    @Setting("launcher.suggestionCount") var suggestionCount = 8
    @Setting("launcher.historyLimit") var historyLimit = 50
    // Sources and ranking
    @Setting("launcher.hiddenKinds") var hiddenKinds: [LauncherItem.Kind] = []
    /// Empty means the built-in order.
    @Setting("launcher.kindOrder") var kindOrder: [LauncherItem.Kind] = []
    // Answers
    @Setting("launcher.calculator") var calculator = true
    @Setting("launcher.units") var units = true
    @Setting("launcher.dateMath") var dateMath = true
    @Setting("launcher.define") var define = true
    @Setting("launcher.decimals") var decimals = 10
    @Setting("launcher.grouping") var grouping = true
    @Setting("launcher.copyFormatted") var copyFormatted = false
    @Published private(set) var learning = UsageLearning()
    /// Counts openings, so the window can spring in each time.
    @Published private(set) var openCount = 0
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
        let p = FloatingPanel(size: windowSize, level: .modalPanel, keyable: true) { LauncherView(f: self, m: model) }
        p.hasShadow = true
        p.onCancel = { [weak self] in self?.handle(.back) }
        panel = p
    }
    var windowSize: CGSize { CGSize(width: width.clamped(to: 480...1400), height: height.clamped(to: 300...1000)) }
    func toggle() { panel?.isVisible == true ? hide() : show() }
    func show(initial: String = "") {
        guard let p = panel else { return }
        model.prepare(initial: initial.isEmpty && restoreQuery ? model.query : initial)
        if p.frame.size != windowSize { p.setContentSize(windowSize) }
        if let f = (NSScreen.underMouse ?? NSScreen.main)?.visibleFrame { p.setFrameOrigin(Self.origin(size: p.frame.size, in: f, position)) }
        openCount &+= 1
        present()
    }
    static func origin(size: CGSize, in f: CGRect, _ p: LauncherPosition) -> CGPoint {
        let x = (f.midX - size.width / 2).rounded()
        switch p {
        case .upper: return CGPoint(x: x, y: (f.maxY - size.height - f.height * 0.16).rounded())
        case .center: return CGPoint(x: x, y: (f.midY - size.height / 2).rounded())
        case .top: return CGPoint(x: x, y: (f.maxY - size.height - 24).rounded())
        }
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
        guard hideOnBlur else { return }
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
        if keepHistory, q.count > 1 { history.removeAll { $0 == q }; history.insert(q, at: 0); history = Array(history.prefix(max(1, historyLimit))) }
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
        return e.offered.map { s in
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

enum LauncherPosition: String, Codable, CaseIterable { case upper = "Upper third", center = "Centre", top = "Near the top" }
extension Comparable { func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) } }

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
    static let sourceKinds: [LauncherItem.Kind] = [.app, .command, .script, .setting, .system, .window, .running, .clipboard, .snippet, .link, .emoji, .dictionary, .ai]
    static func label(_ k: LauncherItem.Kind) -> String {
        switch k { case .app: "Applications"; case .running: "Running apps (Quit …)"; case .setting: "System Settings panes"; case .system: "System actions (Sleep, Lock …)"; case .link: "Quick links and bookmarks"
        case .emoji: "Emoji (type “:”)"; case .ai: "Ask AI"; case .clipboard: "Clipboard history"; case .snippet: "Snippets"; default: k.rawValue + "s" }
    }
    static func target(_ id: String) -> String {
        if id.hasPrefix("app:") { return ((String(id.dropFirst(4)) as NSString).lastPathComponent as NSString).deletingPathExtension + " (app)" }
        return id
    }
    private var order: [LauncherItem.Kind] { f.kindOrder.isEmpty ? LauncherModel.rankable : f.kindOrder }
    private func move(_ i: Int, _ d: Int) { var o = order; o.swapAt(i, i + d); Motion.animate { f.kindOrder = o } }
    private func kindOn(_ k: LauncherItem.Kind) -> Binding<Bool> {
        Binding(get: { !f.hiddenKinds.contains(k) }, set: { on in f.hiddenKinds.removeAll { $0 == k }; if !on { f.hiddenKinds.append(k) } })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Shortcut", footer: "macOS does not let apps change the Spotlight shortcut. Open Keyboard Shortcuts → Spotlight and clear “Show Spotlight search”, then press Use ⌘Space.") {
                SettingsRow("Open launcher") { HotkeyRecorder(Binding(get: { HotkeyCenter.shared.binding(for: toggleCommand) }, set: { HotkeyCenter.shared.bind(toggleCommand, to: $0); f.objectWillChange.send() })) }
                SettingsRow("Replace Spotlight", detail: spotlight ? "Spotlight is using ⌘Space." : "⌘Space is free.") {
                    if spotlight {
                        HStack { Button("Open Keyboard Settings") { LauncherSources.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts")!) }.glassButtonStyle(); Button("Check Again", systemImage: "arrow.clockwise") { spotlight = LauncherFeature.spotlightUsesCommandSpace }.glassButtonStyle() }.glassGroup()
                    } else { Button("Use ⌘Space") { HotkeyCenter.shared.bind(toggleCommand, to: Hotkey(kVK_Space, .command)); f.objectWillChange.send() }.glassButtonStyle(prominent: true) }
                }
            }
            SettingsGroup("Results") {
                SettingsRow("Results shown", detail: "Most rows listed for one search.") { CountStepper("\(f.maxResults)", value: $f.maxResults, in: 5...100, step: 5) }
                SettingsRow("Suggestions before typing", detail: "Your most used items; 0 shows an empty window.") { CountStepper("\(f.suggestionCount)", value: $f.suggestionCount, in: 0...20) }
                Toggle("Show detail line under each result", isOn: $f.showSubtitles)
                Toggle("Show ⌘1–⌘9 shortcuts", isOn: $f.showShortcuts)
                Toggle("Show the kind of each result", isOn: $f.showKinds)
                Toggle("Show the key hints at the bottom", isOn: $f.showFooter)
                SettingsRow("Remember searches and rank by use", detail: "↑ in an empty field recalls earlier searches.") { HStack { Toggle("", isOn: $f.keepHistory); Button("Clear") { f.clearMemory() }.glassButtonStyle() } }
                if f.keepHistory { SettingsRow("Searches remembered") { CountStepper("\(f.historyLimit)", value: $f.historyLimit, in: 5...200, step: 5) } }
            }
            SettingsGroup("Answers", footer: "Answers appear above everything else while you type.") {
                Toggle("Calculator (“18% of 240”, “sqrt(2)”)", isOn: $f.calculator)
                Toggle("Unit conversion (“5 km in mi”)", isOn: $f.units)
                Toggle("Date maths (“today + 3 weeks”, “time in tokyo”)", isOn: $f.dateMath)
                Toggle("Definitions (“define harbour”)", isOn: $f.define)
                Toggle("Currency conversion (frankfurter.dev)", isOn: $f.currency)
                SettingsRow("Decimal places", detail: "At most this many digits after the point.") { CountStepper("\(f.decimals)", value: $f.decimals, in: 0...10) }
                Toggle("Thousands separators", isOn: $f.grouping)
                SettingsRow("Copy answers as shown", detail: "Off copies plain digits for code and spreadsheets.") { Toggle("", isOn: $f.copyFormatted) }
            }
            SettingsGroup("Sources", footer: "Turned-off kinds never appear. Files, menu commands, bookmarks and web search have their own switches below.") {
                ForEach(Self.sourceKinds, id: \.self) { k in Toggle(Self.label(k), isOn: kindOn(k)) }
            }
            SettingsGroup("Files", footer: "Try “pdf budget”, “kind:image in:Downloads”, “ext:swift content:parser” or “modified:week”. ⌘Y shows a preview.") {
                Toggle("Search files", isOn: $f.searchFiles)
                Toggle("Search inside files", isOn: $f.searchContents).disabled(!f.searchFiles)
                SettingsRow("Most files listed") { CountStepper("\(f.maxFileResults)", value: $f.maxFileResults, in: 5...100, step: 5) }.disabled(!f.searchFiles)
                ForEach(f.fileScopes, id: \.self) { s in
                    SettingsRow(s.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { Button { f.fileScopes.removeAll { $0 == s } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove \(s)").disabled(f.fileScopes.count == 1) }
                }
                Button("Add Folder…", systemImage: "plus") { f.fileScopes += pickFiles(folders: true).map(\.path).filter { !f.fileScopes.contains($0) } }
                SettingsRow("Never show", detail: "Folder names or paths, separated by commas") {
                    TextField("Exclusions", text: Binding(get: { f.exclusions.joined(separator: ", ") }, set: { f.exclusions = $0.split(separator: ",").map { String($0).trimmed }.filter { !$0.isEmpty } })).textFieldStyle(.roundedBorder).frame(width: 260)
                }
            }
            SettingsGroup("Window", footer: "Size and place take effect the next time the launcher opens.") {
                SliderRow("Width", value: $f.width, in: 480...1400) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.height, in: 300...1000) { "\(Int($0)) pt" }
                SettingsRow("Position on screen") { GlassTabs(items: LauncherPosition.allCases, selection: $f.position, title: { $0 == .top ? "Top" : $0 == .upper ? "Upper third" : "Centre" }).accessibilityLabel("Position on screen") }
                SliderRow("Search text size", value: $f.searchFontSize, in: 14...32) { "\(Int($0)) pt" }
                SettingsRow("Appearance") { GlassTabs(items: LauncherTheme.allCases, selection: $f.theme, title: \.rawValue, icon: { $0 == .system ? "circle.lefthalf.filled" : $0 == .light ? "sun.max" : "moon" }).accessibilityLabel("Appearance") }
                SettingsRow("Highlight", detail: f.accent.rawValue) {
                    HStack(spacing: 6) {
                        ForEach(LauncherAccent.allCases, id: \.self) { c in
                            Button { Motion.animate { f.accent = c } } label: {
                                Circle().fill(c.color.gradient).frame(width: 18, height: 18)
                                    .overlay { if c == .system { Image(systemName: "gearshape.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.white) } }
                                    .padding(3).overlay(Circle().strokeBorder(c == f.accent ? c.color : .clear, lineWidth: 2))
                            }
                            .buttonStyle(.pressable).hoverLift(1.1).help(c.rawValue).accessibilityLabel(c.rawValue).accessibilityAddTraits(c == f.accent ? .isSelected : [])
                        }
                    }
                }
                Toggle("Compact rows", isOn: $f.compact)
                SettingsRow("Close when another window is clicked", detail: "When off, the launcher stays until you press ⎋ or the shortcut again.") { Toggle("", isOn: $f.hideOnBlur) }
                SettingsRow("Keep the last search", detail: "Reopening shows what you typed last time.") { Toggle("", isOn: $f.restoreQuery) }
            }
            SettingsGroup("More results") {
                Toggle("Browser bookmarks", isOn: $f.browserBookmarks)
                Toggle("Menu commands of the app in front (needs Accessibility)", isOn: $f.menuCommands)
                Toggle("Offer web search as the last result", isOn: $f.webSearch)
                if f.webSearch { TextField("Search address", text: $f.webSearchURL).textFieldStyle(.roundedBorder) }
            }
            SettingsGroup("Quick links", footer: "{query} is replaced by what you type after the name.") {
                ForEach($f.quicklinks) { $l in
                    HStack { TextField("Name", text: $l.name).frame(width: 110); TextField("Address", text: $l.url)
                        Button { let id = l.id; f.quicklinks.removeAll { $0.id == id } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove link") }.textFieldStyle(.roundedBorder)
                }
                Button("Add Link", systemImage: "plus") { f.quicklinks.append(Quicklink(name: "New link", url: "https://")) }
            }
            SettingsGroup("Aliases", footer: "Typing an alias exactly puts its item first. ⌘K → Set Alias… works on any result.") {
                ForEach(f.aliases.keys.sorted(), id: \.self) { k in SettingsRow(k, detail: f.aliases[k].map(Self.target)) { Button { f.aliases[k] = nil } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove alias \(k)") } }
                Button("Add Alias for an App…", systemImage: "plus") {
                    guard let app = pickApplication(), let s = askText("Alias for \(app.deletingPathExtension().lastPathComponent)", "Typing exactly this opens the app.") else { return }
                    f.setAlias(s, for: "app:\(app.path)")
                }
            }
            SettingsGroup("Ranking (advanced)", footer: "Kinds higher in the list win when names match equally well. Exact aliases and answers always come first.") {
                ForEach(Array(order.enumerated()), id: \.element) { i, k in
                    HStack {
                        Text("\(i + 1). \(Self.label(k))")
                        Spacer()
                        Button { move(i, -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless).disabled(i == 0).accessibilityLabel("Move \(Self.label(k)) up")
                        Button { move(i, 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless).disabled(i == order.count - 1).accessibilityLabel("Move \(Self.label(k)) down")
                    }
                }
                if !f.kindOrder.isEmpty { Button("Use Built-in Order", systemImage: "arrow.uturn.backward") { Motion.animate { f.kindOrder = [] } }.glassButtonStyle() }
            }
        }
    }
}

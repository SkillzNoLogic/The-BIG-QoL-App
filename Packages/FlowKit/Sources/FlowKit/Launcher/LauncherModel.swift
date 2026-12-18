import AppKit
import SwiftUI
import QoLCore

@MainActor final class LauncherModel: ObservableObject {
    enum Mode: Equatable { case search, actions, output(String), arguments(UserScript) }
    @Published var query = "" { didSet { if query != oldValue { historyIndex = nil; if mode != .search, mode != .actions { mode = .search }; if mode == .actions { mode = .search }; refresh() } } }
    @Published private(set) var results: [LauncherItem] = []
    @Published var selection = 0
    @Published var mode: Mode = .search
    @Published var actionSelection = 0
    @Published var output = ""
    @Published var outputBusy = false
    @Published var showPreview = false
    @Published private(set) var searchingFiles = false
    @Published var arguments: [String] = []

    unowned let feature: LauncherFeature
    private var apps: [IndexedItem] = [], fixed: [IndexedItem] = [], live: [IndexedItem] = [], windows: [IndexedItem] = [], marks: [IndexedItem] = []
    private var menus: [(MenuCommand, LauncherItem)] = []
    private var appsScanned = Date.distantPast
    private let files = FileSearch()
    private var fileItems: [LauncherItem] = [], extra: [LauncherItem] = []
    private var debounce: Task<Void, Never>?, currencyTask: Task<Void, Never>?
    private var historyIndex: Int?
    var close: () -> Void = {}
    init(_ f: LauncherFeature) { feature = f }

    // MARK: index

    func warmUp() {
        fixed = LauncherSources.panes().map(IndexedItem.init)
        scanApps()
    }
    func setApps(_ a: [AppIndex.App]) {
        // Two apps with one name are told apart by their folder.
        let count = Dictionary(a.map { ($0.name, 1) }, uniquingKeysWith: +)
        apps = a.map { IndexedItem(LauncherSources.app($0, showFolder: count[$0.name, default: 0] > 1)) }
    }
    private func scanApps() {
        appsScanned = Date()
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) { AppIndex.scan() }.value
            self?.setApps(found); self?.refresh()
        }
        if feature.browserBookmarks {
            Task { [weak self] in
                let m = await Task.detached(priority: .utility) { BrowserBookmarks.load() }.value
                self?.marks = m.map { k in IndexedItem(LauncherItem(id: "bookmark:\(k.url)", title: k.title, subtitle: k.url, icon: .symbol("bookmark"), kind: .link, keywords: [k.url], copyText: k.url, actions: [
                    LauncherAction(title: "Open Link", icon: "safari", shortcut: "↩") { if let u = URL(string: k.url) { LauncherSources.open(u) } }])) }
            }
        } else { marks = [] }
    }

    /// Called each time the window opens. Anything slow arrives later.
    func prepare(initial: String = "") {
        mode = .search; output = ""; fileItems = []; extra = []; historyIndex = nil; showPreview = false
        live = (LauncherSources.commands() + LauncherSources.system() + LauncherSources.runningApps() + feature.scriptItems(self)).map(IndexedItem.init)
        windows = []; menus = []
        // The launcher does not take the focus, so the front app is still the one the user was in.
        let front = NSWorkspace.shared.frontmostApplication
        if query != initial { query = initial } else { refresh() }
        if Date().timeIntervalSince(appsScanned) > 120 { scanApps() }
        guard !Settings.isTesting else { return }
        if !feature.hiddenKinds.contains(.window) { Task { [weak self] in
            let w = await LauncherSources.windows().map(IndexedItem.init)
            guard let self else { return }
            self.windows = w; if !self.query.isEmpty { self.refresh(keepSelection: true, restartAsync: false) }
        } }
        if feature.menuCommands, !feature.hiddenKinds.contains(.menu), let front, front.processIdentifier != getpid() {
            Task { [weak self] in
                let found = await MenuReader.shared.commands(pid: front.processIdentifier)
                guard let self, NSWorkspace.shared.frontmostApplication == front else { return }
                self.menus = LauncherSources.menuItems(found, app: front)
                if !self.query.isEmpty { self.refresh(keepSelection: true, restartAsync: false) }
            }
        }
    }
    func tearDown() { debounce?.cancel(); currencyTask?.cancel(); files.cancel(); searchingFiles = false }

    // MARK: search

    func refresh(keepSelection: Bool = false, restartAsync: Bool = true) {
        let q = query.trimmed, selected = current?.id
        if restartAsync { startAsync(q) }
        results = q.isEmpty ? suggestions() : ranked(q)
        if keepSelection, let i = results.firstIndex(where: { $0.id == selected }) { selection = i } else { selection = 0 }
    }

    private func suggestions() -> [LauncherItem] {
        let all = Dictionary((apps + fixed + live).map { ($0.item.id, $0.item) }, uniquingKeysWith: { a, _ in a })
        let n = max(0, feature.suggestionCount), hidden = Set(feature.hiddenKinds)
        var out = feature.learning.frequent(n).compactMap { all[$0] }.filter { !hidden.contains($0.kind) }
        let have = Set(out.map(\.id)), fill = min(6, n)
        if out.count < fill { out += NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap { $0.bundleURL.flatMap { all["app:\($0.path)"] } }.filter { !have.contains($0.id) }.prefix(fill - out.count) }
        return out
    }

    private func ranked(_ q: String) -> [LauncherItem] {
        let hidden = Set(feature.hiddenKinds), order = feature.kindOrder
        if q.hasPrefix(":"), q.count > 1, !hidden.contains(.emoji) { return EmojiData.shared.search(String(q.dropFirst()), limit: 40).map { emoji($0) } }
        var instant = answers(q)
        let folded = Array(FuzzyMatcher.fold(q))
        let l = feature.learning
        var scored: [(LauncherItem, Double)] = []
        // Aliases are exact by definition.
        let aliasID = feature.aliases[q.lowercased()]
        for i in apps + fixed + live + windows + marks {
            if i.item.id == aliasID { scored.append((i.item, 3000)); continue }
            guard let s = i.score(folded) else { continue }
            scored.append((i.item, s + Self.weight(i.item.kind, order: order) + l.boost(i.item.id, query: q)))
        }
        for (c, item) in menus { if let s = MenuCommands.score(c, folded) { scored.append((item, s + Self.weight(.menu, order: order) + l.boost(item.id, query: q))) } }
        for link in feature.quicklinks {
            let word = q.split(separator: " ", maxSplits: 1).map(String.init)
            if link.needsQuery, word.count == 2, FuzzyMatcher.fold(word[0]) == FuzzyMatcher.fold(link.name) || feature.aliases[word[0].lowercased()] == "link:\(link.id)" {
                scored.append((LauncherSources.quicklink(link, query: word[1]), 1800))
            } else if aliasID == "link:\(link.id)" { scored.append((LauncherSources.quicklink(link, query: ""), 3000)) }
            else if let s = FuzzyMatcher.score(q, link.name) { scored.append((LauncherSources.quicklink(link, query: ""), s + l.boost("link:\(link.id)", query: q))) }
        }
        if let c = FeatureRegistry.shared.feature(ClipboardFeature.self), c.isRunning, q.count >= 3 {
            for e in c.search(q).prefix(5) {
                scored.append((LauncherItem(id: "clip:\(e.id)", title: e.title, subtitle: "Clipboard · \(Dates.ago(e.date))", icon: .symbol(e.icon), kind: .clipboard, copyText: e.text, actions: [
                    LauncherAction(title: "Paste", icon: "arrow.down.doc", shortcut: "↩") { c.paste(e) },
                    LauncherAction(title: "Copy", icon: "doc.on.doc") { c.copy(e) }]), 420))
            }
        }
        if let s = FeatureRegistry.shared.feature(SnippetsFeature.self), s.isRunning, s.inLauncher {
            for n in s.snippets {
                guard let v = [FuzzyMatcher.score(q, n.name), FuzzyMatcher.score(q, n.trigger)].compactMap({ $0 }).max() else { continue }
                scored.append((LauncherItem(id: "snippet:\(n.id)", title: n.name, subtitle: "\(n.trigger) · \(n.text.prefix(80))", icon: .symbol("text.badge.plus"), kind: .snippet, copyText: n.text, actions: [
                    LauncherAction(title: "Insert", icon: "arrow.down.doc", shortcut: "↩") { s.insert(n) }]), v * 0.9 + l.boost("snippet:\(n.id)", query: q)))
            }
        }
        scored += extra.map { ($0, $0.fixedScore ?? 0) }
        let fileCap = max(0, feature.maxFileResults), maxFiles = scored.contains { $0.1 > 700 } ? min(12, fileCap) : fileCap
        for (i, f) in fileItems.prefix(maxFiles).enumerated() { scored.append((f, (FuzzyMatcher.score(prepared: folded, .init(f.title)) ?? 200) * 0.75 - Double(i) + l.boost(f.id, query: q) * 0.5)) }
        instant += scored.sorted { $0.1 == $1.1 ? $0.0.title.count < $1.0.title.count : $0.1 > $1.1 }.map(\.0)
        if let ai = FeatureRegistry.shared.feature(AIChatFeature.self), ai.isRunning {
            instant.append(LauncherItem(id: "ai:ask", title: "Ask AI: \(q)", subtitle: "Press Tab from anywhere in the list", icon: .symbol("sparkles"), kind: .ai, actions: [LauncherAction(title: "Ask AI", icon: "sparkles", shortcut: "⇥") { ai.open(prompt: q) }]))
        }
        if feature.webSearch, let u = Quicklink(name: "", url: feature.webSearchURL).resolved(q) {
            instant.append(LauncherItem(id: "web:search", title: "Search the web for “\(q)”", subtitle: u.host ?? "", icon: .symbol("globe"), kind: .web, actions: [LauncherAction(title: "Search", icon: "globe", shortcut: "↩") { LauncherSources.open(u) }]))
        }
        var seen = Set<String>()
        return Array(instant.filter { !hidden.contains($0.kind) && seen.insert($0.id).inserted }.prefix(max(1, feature.maxResults)))
    }
    static func weight(_ k: LauncherItem.Kind) -> Double {
        switch k { case .app: 60; case .script: 30; case .command: 20; case .setting, .system: 10; case .window: -20; case .menu: -10; case .running: -60; case .link: -30; default: 0 }
    }
    /// Kinds whose order the user may change, in the built-in order.
    static let rankable: [LauncherItem.Kind] = [.app, .script, .command, .setting, .system, .menu, .window, .link, .running]
    /// The user's order replaces the built-in weights: the first kind gets the most, each next one 20 less.
    static func weight(_ k: LauncherItem.Kind, order: [LauncherItem.Kind]) -> Double {
        guard !order.isEmpty else { return weight(k) }
        guard let i = order.firstIndex(of: k) else { return rankable.contains(k) ? 60 - Double(order.count) * 20 : 0 }
        return 60 - Double(i) * 20
    }

    private func answers(_ q: String) -> [LauncherItem] {
        let f = feature
        func shown(_ v: Double) -> String { Calculator.format(v, decimals: f.decimals, grouping: f.grouping) }
        func copied(_ v: Double) -> String { f.copyFormatted ? shown(v) : Calculator.raw(v) }
        if f.calculator, let v = Calculator.evaluate(q) { return [LauncherSources.answer("calc", shown(v), q, icon: "equal.circle", copy: copied(v))] }
        if f.units, let c = UnitConverter.convert(q) { return [LauncherSources.answer("unit", "\(shown(c.value)) \(c.unit.symbol)", c.from, icon: "ruler", copy: copied(c.value))] }
        if f.dateMath, let d = DateCalculator.evaluate(q) { return [LauncherSources.answer("date", d.text, d.detail, icon: "calendar", copy: d.text)] }
        if let f = FeatureRegistry.shared.feature(CleanURLFeature.self), f.isRunning, let c = f.launcherAnswer(q) {
            return [LauncherSources.answer("clean-url", c.clean, "Clean link · \(c.removed) characters of tracking removed", icon: "link.badge.plus", copy: c.clean)]
        }
        for p in ["define ", "def ", "meaning of "] where f.define && q.lowercased().hasPrefix(p) { if let d = LauncherSources.define(String(q.dropFirst(p.count))) { return [d] } }
        return []
    }
    private func emoji(_ e: EmojiEntry) -> LauncherItem {
        LauncherItem(id: "emoji:\(e.symbol)", title: e.name.capitalized, icon: .text(e.symbol), kind: .emoji, copyText: e.symbol, actions: [
            LauncherAction(title: "Insert", icon: "arrow.down.doc", shortcut: "↩") { Task { await TextBridge.insert(e.symbol) } },
            LauncherAction(title: "Copy", icon: "doc.on.doc", shortcut: "⌘C") { LauncherSources.copy(e.symbol) }])
    }

    private func startAsync(_ q: String) {
        debounce?.cancel(); currencyTask?.cancel(); extra = []
        if q.isEmpty || q.hasPrefix(":") || !feature.searchFiles || feature.maxFileResults <= 0 || feature.hiddenKinds.contains(.file) { files.cancel(); fileItems = []; searchingFiles = false }
        else if q.count >= 2 {
            debounce = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(110))
                guard !Task.isCancelled, let self, !Settings.isTesting else { return }
                let fq = FileQuery(q)
                self.searchingFiles = true
                self.files.run(fq, roots: self.feature.fileScopes, exclusions: self.feature.exclusions, contents: self.feature.searchContents, limit: max(1, self.feature.maxFileResults), learning: self.feature.learning) { [weak self] hits in
                    guard let self, self.query.trimmed == q else { return }
                    self.fileItems = hits.map(LauncherSources.lightFile); self.searchingFiles = false
                    self.refresh(keepSelection: self.selection > 0, restartAsync: false)
                }
            }
        } else { files.cancel(); fileItems = []; searchingFiles = false }   // a cancelled search never reports back
        if feature.currency, !feature.hiddenKinds.contains(.answer), let r = UnitConverter.currencyRequest(q), UnitConverter.convert(q) == nil, !Settings.isTesting {
            currencyTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let item: LauncherItem
                do {
                    let t = try await CurrencyRates.shared.current()
                    guard let v = t.convert(r) else { return }
                    let shown = v.formatted(.currency(code: r.to))
                    item = LauncherSources.answer("currency", shown, "\(r.amount.formatted(.currency(code: r.from))) · ECB rate of \(t.date)", icon: "banknote", copy: String(format: "%.2f", v))
                } catch { item = LauncherSources.answer("currency", "Exchange rate unavailable", error.localizedDescription, icon: "wifi.exclamationmark", copy: "") }
                guard let self, !Task.isCancelled, self.query.trimmed == q else { return }
                self.extra = [item]; self.refresh(restartAsync: false)
            }
        }
    }

    // MARK: actions

    var current: LauncherItem? { results.indices.contains(selection) ? results[selection] : nil }
    /// All actions of the selected row, including those that apply to everything.
    var currentActions: [LauncherAction] {
        guard let i = current else { return [] }
        var a = i.kind == .file ? i.path.map { LauncherSources.file(FileHit(path: $0, name: i.title, modified: nil, used: nil)).actions } ?? i.actions : i.actions
        if i.kind != .answer, i.kind != .ai, i.kind != .web {
            let alias = feature.aliases.first { $0.value == i.id }?.key
            a.append(LauncherAction(title: alias.map { "Change Alias “\($0)”…" } ?? "Set Alias…", icon: "character.cursor.ibeam") { [feature] in
                if let s = askText("Alias for \(i.title)", "Typing exactly this puts the item first. Leave empty to remove it.", value: alias ?? "") { feature.setAlias(s, for: i.id) }
            })
            a.append(LauncherAction(title: "Reset Ranking", icon: "arrow.counterclockwise", keepsOpen: true) { [weak self] in self?.feature.forget(i.id); self?.mode = .search; self?.refresh() })
        }
        return a
    }

    func move(_ d: Int) {
        if mode == .actions { let n = currentActions.count; if n > 0 { actionSelection = (actionSelection + d + n) % n } }
        // Once a search was recalled the field is no longer empty: further ↑ go on to older searches.
        else if d < 0, historyIndex != nil || (query.isEmpty && selection == 0) { recall(1) }
        else if !results.isEmpty { selection = (selection + d + results.count) % results.count }
    }
    private func recall(_ d: Int) {
        let h = feature.history; guard !h.isEmpty else { return }
        let i = min((historyIndex ?? -1) + d, h.count - 1)
        query = h[i]; historyIndex = i
    }
    func activate(_ index: Int? = nil) {
        if let index { guard results.indices.contains(index) else { return }; selection = index }
        guard let i = current, let a = mode == .actions ? currentActions.dropFirst(actionSelection).first : i.actions.first else { return }
        perform(a, for: i)
    }
    func perform(_ a: LauncherAction, for i: LauncherItem) {
        feature.record(i, query: query)
        if a.keepsOpen { a.run(); return }
        close()
        if let c = a.confirmation, !confirm(c.title, c.message, button: c.button) { return }
        a.run()
    }
    func reveal() { guard let p = current?.path, let i = current else { return }; feature.record(i, query: query); close(); LauncherSources.reveal(p) }
    func copyCurrent() { guard let i = current, let s = i.path ?? i.copyText else { return }; LauncherSources.copy(s, i.path != nil ? "Path copied" : "Copied"); close() }
    func askAI() {
        guard let ai = FeatureRegistry.shared.feature(AIChatFeature.self), ai.isRunning else { Toast.show("Turn on AI Chat to ask from here", icon: "sparkles"); return }
        let q = query.trimmed; close(); ai.open(prompt: q.isEmpty ? nil : q)
    }
    func back() -> Bool {
        if mode != .search { mode = .search; return true }
        if !query.isEmpty { query = ""; return true }
        return false
    }

    // MARK: scripts

    func start(_ s: UserScript) {
        if !s.arguments.isEmpty { arguments = s.arguments.map { _ in "" }; mode = .arguments(s) } else { run(s, []) }
    }
    func run(_ s: UserScript, _ args: [String]) {
        for (a, v) in zip(s.arguments, args) where !a.optional && v.isEmpty { Toast.show("“\(a.placeholder)” is required", icon: "exclamationmark.triangle"); return }
        let ext = FeatureRegistry.shared.feature(ExtensionsFeature.self)
        let ask = s.needsConfirmation || ext?.alwaysConfirm == true, limit = ext?.timeout ?? 300, extraPath = ext?.extraPath ?? "", tell = ext?.notifySilent ?? true
        if ask, !confirm("Run \(s.title)?", s.path, button: "Run") { return }
        if ask { feature.present() }
        if s.mode == .silent { close() } else { output = ""; outputBusy = true; mode = .output(s.title) }
        Task { [weak self] in
            let r = await s.run(args, timeout: limit, extraPath: extraPath)
            let text = (r.stdout + (r.ok ? "" : "\n" + r.stderr)).trimmed
            let last = text.split(separator: "\n").last.map(String.init) ?? ""
            if s.mode == .silent { if tell || !r.ok { Toast.show(r.ok ? (last.nilIfEmpty ?? "\(s.title) finished") : "\(s.title) failed: \(r.stderr.trimmed.prefix(120))", icon: r.ok ? "checkmark.circle" : "exclamationmark.triangle") }; return }
            guard let self else { return }
            self.outputBusy = false
            self.output = (s.mode == .compact && r.ok ? last : text).nilIfEmpty ?? (r.ok ? "Finished without output." : "Failed with status \(r.status).")
        }
    }
}

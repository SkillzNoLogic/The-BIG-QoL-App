import SwiftUI
import QoLCore

struct InstalledApp: Identifiable, Hashable, Sendable {
    let app: AppIdentity; var size: Int64?; var lastUsed: Date?
    var id: String { app.path }
}

/// Notices when a known app disappears from its folder for good, as opposed to being replaced by an update.
struct RemovalDetector {
    private(set) var known: [String: AppIdentity] = [:]
    private var missing: [String: Date] = [:]
    init(_ apps: [AppIdentity]) { known = Dictionary(apps.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a }) }
    /// Feed the current app paths. Returns apps gone for at least `grace` and not present elsewhere under the same id.
    mutating func update(present: [AppIdentity], now: Date, grace: TimeInterval) -> [AppIdentity] {
        let paths = Set(present.map(\.path)), ids = Set(present.map { $0.bundleID.lowercased() })
        for a in present { known[a.path] = a; missing[a.path] = nil }
        var gone: [AppIdentity] = []
        for (p, a) in known where !paths.contains(p) {
            let since = missing[p] ?? now; missing[p] = since
            guard now.timeIntervalSince(since) >= grace else { continue }
            known[p] = nil; missing[p] = nil
            if !ids.contains(a.bundleID.lowercased()) { gone.append(a) } // moved or renamed: not removed
        }
        return gone.sorted { $0.name < $1.name }
    }
    mutating func forget(_ path: String) { known[path] = nil; missing[path] = nil }
    var isWaiting: Bool { !missing.isEmpty }
}

@MainActor final class AppUninstaller: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["app-uninstaller.sort"] }
    @Setting("app-uninstaller.watch") var watchRemovals = true
    @Setting("app-uninstaller.include-system") var includeSystem = true
    @Setting("app-uninstaller.preselect") var preselect = true
    @Setting("app-uninstaller.include-maybe") var includeMaybe = true
    @Setting("app-uninstaller.sort") var sort = "Name"
    @Setting("app-uninstaller.protected") var protected: [String] = []
    @Setting("app-uninstaller.grace") var grace = 15.0
    @Published var apps: [InstalledApp] = []
    @Published var loading = false
    @Published var target: AppIdentity?
    @Published var search = ""
    @Published var message: String?
    let review = ReviewModel(trasher: AppUninstaller.appFirst { SafeFiles.trash($0) }), orphans = ReviewModel()
    private let window = CareWindow()
    private var watcher: FolderWatcher?, detector: RemovalDetector?, task: Task<Void, Never>?, loadTask: Task<Void, Never>?
    private var includesApp = false

    init() {
        super.init(FeatureInfo(id: "app-uninstaller", title: "App Uninstaller", summary: "Removes an app together with the files it left around the system. You review every file first.",
            icon: "xmark.app", category: .cleanup, risk: .caution, keywords: ["uninstall", "remove app", "leftovers", "app cleaner", "delete app"],
            limitations: "Apple's apps are refused. Files are matched by exact id or exact name, so a file an app named differently can be missed. Apps and files owned by the system need your password: remove those in Finder. Some folders need Full Disk Access."))
        review.prepare = { [weak self] items in await self?.prepareRemoval(items) }
        review.didTrash = { [weak self] urls in
            guard let self, let t = self.target else { return }
            if urls.contains(t.url) { self.detector?.forget(t.path); self.apps.removeAll { $0.id == t.path } }
        }
    }
    override func start() throws { syncWatcher() }
    override func stop() {
        watcher?.stop(); watcher = nil; task?.cancel(); task = nil; loadTask?.cancel(); loadTask = nil; detector = nil; loading = false
        review.reset(); orphans.reset(); target = nil; window.close()
    }
    func setWatch(_ on: Bool) { watchRemovals = on; if isRunning { syncWatcher() } }
    private func syncWatcher() {
        watcher?.stop(); watcher = nil; task?.cancel(); detector = nil
        guard watchRemovals, !Settings.isTesting else { return }
        task = Task { [weak self] in
            let apps = await Task.detached(priority: .utility) { AppInventory.apps().compactMap(AppInventory.full) }.value
            guard !Task.isCancelled, let self else { return }
            self.detector = RemovalDetector(apps)
            self.watcher = FolderWatcher(AppInventory.folders.map(\.path)) { [weak self] _ in self?.foldersChanged() }
        }
    }
    private func foldersChanged() {
        task?.cancel()
        task = Task { [weak self] in
            // Updaters replace the bundle: give them time before calling it removed.
            while !Task.isCancelled {
                let now = await Task.detached(priority: .utility) { AppInventory.apps().compactMap(AppInventory.basics) }.value
                guard !Task.isCancelled, let self, var d = self.detector else { return }
                let gone = d.update(present: now.map { a in d.known[a.path].map { k in k.bundleID == a.bundleID && k.version == a.version ? k : a } ?? a }, now: Date(), grace: max(5, self.grace))
                self.detector = d
                for a in gone where Self.refusal(a, protected: self.protected) == nil { self.offerLeftovers(a) }
                if !d.isWaiting { return }
                try? await Task.sleep(for: .seconds(8))
            }
        }
    }
    private func offerLeftovers(_ a: AppIdentity) {
        // Moved somewhere else (another disk, say)? Then it is still installed.
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: a.bundleID), !u.path.contains("/.Trash"), !u.path.contains("/.Trashes"), DiskScan.exists(u) { return }
        let sc = scanner
        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { AppUninstaller.find(a, includeApp: false, scanner: sc) }.value
            guard let self, self.isRunning, !found.items.isEmpty else { return }
            let size = found.items.reduce(Int64(0)) { $0 + $1.size }.fileSize
            guard confirm("\(a.name) was removed. Look at what it left behind?", "\(found.items.count) files and folders (\(size)) seem to belong to it. You can review them before anything is removed.", button: "Review", destructive: false) else { return }
            self.target = a; self.includesApp = false
            self.review.reset(); self.review.show(found.items, notes: found.notes)
            self.showWindow()
        }
    }
    /// Slow: call off the main thread.
    nonisolated static func find(_ a: AppIdentity, includeApp: Bool, scanner: LeftoverScanner = LeftoverScanner()) -> (items: [CareItem], notes: [String]) {
        let others = AppInventory.apps().filter { $0.path != a.path }.compactMap { u -> AppIdentity? in
            guard var b = AppInventory.basics(u) else { return nil }
            let s = Signature.read(u); b.teamID = s.team; b.groups = s.groups; return b
        }
        let r = scanner.leftovers(LeftoverMatcher(a, others: others))
        guard includeApp else { return r }
        let s = DiskScan.summary(a.url)
        return ([CareItem(url: a.url, group: "App", why: "The app itself, version \(a.version).", size: s.bytes, modified: s.newest, preselected: scanner.preselectSure)] + r.items, r.notes)
    }

    /// The app goes first. When it cannot be removed its files stay too: an app without its data is worse than either.
    nonisolated static func appFirst(_ trash: @escaping Trasher) -> Trasher {
        { urls in
            guard let app = urls.first(where: { $0.pathExtension.lowercased() == "app" }) else { return trash(urls) }
            var o = trash([app])
            guard o.failed.isEmpty else {
                o.failed[0].1 += " Remove it in Finder with your password, then come back for its files. Nothing else was removed."
                return o
            }
            let rest = trash(urls.filter { $0 != app })
            o.removed += rest.removed; o.failed += rest.failed
            return o
        }
    }
    func choose(_ url: URL) {
        message = nil
        guard let a = AppInventory.basics(url) else { message = "\(url.lastPathComponent) is not an app."; return }
        if let r = Self.refusal(a, protected: protected) { message = r; return }
        target = a; includesApp = true; review.reset()
        let sc = scanner
        review.scan("Looking for files of \(a.name)…") {
            AppUninstaller.find(AppInventory.full(url) ?? a, includeApp: true, scanner: sc)
        }
    }
    /// The leftover scanner with the user's scope and ticking choices.
    var scanner: LeftoverScanner { var s = LeftoverScanner(); s.includeSystem = includeSystem; s.preselectSure = preselect; s.includeMaybe = includeMaybe; return s }

    nonisolated static func refusal(_ a: AppIdentity, protected: [String] = []) -> String? {
        if a.isApple { return "\(a.name) is made by Apple and is not removed by this app." }
        if a.bundleID == Bundle.main.bundleIdentifier || a.bundleID == "com.skillznologic.bigqol" { return "This app cannot uninstall itself." }
        if protected.contains(where: { $0.caseInsensitiveCompare(a.bundleID) == .orderedSame }) { return "\(a.name) is on your protected list." }
        return nil
    }
    /// Quit the app, unload its launch agents. Anything that goes wrong stops the removal.
    private func prepareRemoval(_ items: [CareItem]) async -> String? {
        guard let t = target else { return "No app chosen." }
        if let r = Self.refusal(t, protected: protected) { return r }
        let removingApp = items.contains { $0.url == t.url }
        if includesApp, !removingApp, DiskScan.exists(t.url), !confirm("Keep \(t.name) but remove its files?", "The app stays installed and will start as if new: settings and data in the ticked files are gone.", button: "Remove Files") { return "Cancelled." }
        let running = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == t.bundleID || $0.bundleURL?.path.hasPrefix(t.path + "/") == true }
        running.forEach { $0.terminate() }
        for _ in 0..<40 where running.contains(where: { !$0.isTerminated }) { try? await Task.sleep(for: .milliseconds(250)) }
        if running.contains(where: { !$0.isTerminated }) { return "\(t.name) did not quit. It may be asking about unsaved work. Nothing was removed." }
        for i in items where i.url.deletingLastPathComponent().lastPathComponent == "LaunchAgents" {
            _ = await Shell.run("/bin/launchctl", ["bootout", "gui/\(getuid())", i.url.path], timeout: 10)
        }
        return nil
    }

    func loadApps() {
        guard !loading else { return }
        loading = true
        loadTask = Task { [weak self] in
            let list = await Task.detached(priority: .userInitiated) {
                AppInventory.apps().compactMap(AppInventory.basics).filter { !$0.isApple }.map { InstalledApp(app: $0, size: nil, lastUsed: AppUninstaller.lastUsed($0.url)) }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.apps = list; self.loading = false
            for a in list {
                let s = await Task.detached(priority: .utility) { DiskScan.summary(a.app.url).bytes }.value
                guard !Task.isCancelled else { return }
                if let i = self.apps.firstIndex(where: { $0.id == a.id }) { self.apps[i].size = s }
            }
        }
    }
    nonisolated static func lastUsed(_ u: URL) -> Date? {
        MDItemCreateWithURL(nil, u as CFURL).flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date }
    }
    var shown: [InstalledApp] {
        let f = search.isEmpty ? apps : apps.filter { $0.app.name.localizedCaseInsensitiveContains(search) }
        switch sort {
        case "Size": return f.sorted { ($0.size ?? 0) > ($1.size ?? 0) }
        case "Last used": return f.sorted { ($0.lastUsed ?? .distantPast) < ($1.lastUsed ?? .distantPast) }
        default: return f.sorted { $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending }
        }
    }
    func scanOrphans() {
        let running = RunningApps.current()
        orphans.scan("Comparing files with installed apps…") {
            // Look beyond /Applications, so that an app kept elsewhere is not mistaken for a removed one.
            let found = Shell.runSync("/usr/bin/mdfind", ["kMDItemContentType == 'com.apple.application-bundle'"], timeout: 30)
            let extra = found.stdout.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
            guard found.ok, !extra.isEmpty else { return ([], ["Spotlight did not answer, so it is not possible to tell which apps are installed. Nothing is listed."]) }
            let urls = Dictionary((AppInventory.apps() + extra).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a }).values
            return LeftoverScanner().orphans(installed: urls.compactMap(AppInventory.basics), running: running)
        }
    }
    func showWindow() { window.show("App Uninstaller") { UninstallerView(f: self) } }
    override var settingsView: AnyView? { AnyView(UninstallerView(f: self).careControls()) }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "app-uninstaller.open", title: "Uninstall an App…", subtitle: "Review its files before removing", icon: "xmark.app", keywords: ["remove", "delete"]) { [weak self] in self?.showWindow(); self?.loadApps() },
         QoLCommand(id: "app-uninstaller.orphans", title: "Find Leftovers of Removed Apps", icon: "questionmark.folder") { [weak self] in self?.showWindow(); self?.scanOrphans() },
         QoLCommand(id: "app-uninstaller.frontmost", title: "Uninstall the Frontmost App…", icon: "xmark.app.fill", isDestructive: true) { [weak self] in
             guard let self, let u = NSWorkspace.shared.frontmostApplication?.bundleURL else { return }
             self.choose(u); self.showWindow()
         }]
    }
}

struct UninstallerView: View {
    @ObservedObject var f: AppUninstaller
    @State private var dropping = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Group { if let t = f.target { targetView(t) } else { listView } }.springAnimation(value: f.target?.path).springAnimation(value: f.shown.count).springAnimation(value: f.apps.isEmpty)
            SettingsGroup("Leftovers of removed apps", footer: "Nothing here is ticked for you: check each entry. Files of command-line tools can look like leftovers.") {
                HStack { HelpText("Files named after apps that are no longer installed."); Spacer(); Button("Find Leftovers", systemImage: "questionmark.folder") { f.scanOrphans() }.disabled(!f.isRunning) }
                ReviewList(model: f.orphans, empty: "No leftovers found.", confirmTitle: "Move these leftovers to the Trash?")
            }
            SettingsGroup("When an app is removed") {
                SettingsRow("Offer to remove leftovers", detail: "When you drag an app from Applications to the Trash.") { Toggle("Offer to remove leftovers", isOn: Binding(get: { f.watchRemovals }, set: f.setWatch)).toggleStyle(.switch) }
                SliderRow("Wait before calling it removed", value: $f.grace, in: 5...120) { "\(Int($0)) s" }.disabled(!f.watchRemovals)
            }
            SettingsGroup("What to look for", footer: "Applies to the next search. Uncertain files are never ticked for you.") {
                SettingsRow("Look in /Library too", detail: "Files for all users. macOS may refuse to move them; then use Finder with your password.") { Toggle("Look in /Library too", isOn: $f.includeSystem).toggleStyle(.switch) }
                SettingsRow("List uncertain matches", detail: "Files that start with the app's id but could belong to a related app.") { Toggle("List uncertain matches", isOn: $f.includeMaybe).toggleStyle(.switch) }
                SettingsRow("Tick files that surely belong to the app", detail: "Off: nothing is ticked, the app itself included.") { Toggle("Tick files that surely belong to the app", isOn: $f.preselect).toggleStyle(.switch) }
            }
            SettingsGroup("Protected apps", footer: "Never uninstalled from here, and never offered for leftover removal. Enter a bundle id or choose an app.") {
                ListEditor(items: $f.protected, placeholder: "Bundle id, e.g. com.vendor.app", apps: true)
            }
        }
    }
    private func targetView(_ t: AppIdentity) -> some View {
        SettingsGroup {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: t.path)).resizable().frame(width: 56, height: 56).shadow(color: .black.opacity(0.18), radius: 6, y: 3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) { Text(t.name).font(.title2.weight(.semibold)); Text("\(t.bundleID) · \(t.version)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("All Apps", systemImage: "chevron.left") { f.review.reset(); f.target = nil; if f.apps.isEmpty { f.loadApps() } }
            }
            ReviewList(model: f.review, empty: "No files left.", confirmTitle: "Remove \(t.name)?")
        }
    }
    private var listView: some View {
        SettingsGroup("Apps") {
            HStack(spacing: 10) {
                IconTile("arrow.down.app.fill", color: dropping ? .accentColor : .gray, size: 30).bounce(on: dropping)
                Text(dropping ? "Drop to review" : "Drop an app here, or choose one below").foregroundStyle(dropping ? .primary : .secondary)
            }
                .frame(maxWidth: .infinity, minHeight: 64)
                .glassCard(radius: GlassStyle.control + 2, tint: dropping ? .accentColor.opacity(0.4) : nil)
                .overlay(RoundedRectangle(cornerRadius: GlassStyle.control + 2, style: .continuous).strokeBorder(.secondary.opacity(dropping ? 0 : 0.35), style: StrokeStyle(lineWidth: 1, dash: [5])))
                .scaleEffect(dropping ? 1.01 : 1)
                .springAnimation(value: dropping)
                .dropDestination(for: URL.self) { u, _ in if let a = u.first, f.isRunning { f.choose(a) }; return !u.isEmpty } isTargeted: { dropping = $0 }
            if let m = f.message { StatusStrip(m, symbol: "exclamationmark.triangle.fill", color: .orange) }
            if f.apps.isEmpty {
                HStack { if f.loading { ProgressView().controlSize(.small); Text("Reading apps…") } else { HelpText("See every app with its size and when you last used it.") }; Spacer(); Button("Show Installed Apps", systemImage: "square.grid.2x2") { f.loadApps() }.primaryAction().disabled(f.loading || !f.isRunning) }
            } else {
                HStack {
                    GlassSearchField("Search apps", text: $f.search)
                    Picker("Sort by", selection: $f.sort) { ForEach(["Name", "Size", "Last used"], id: \.self) { Text($0) } }.fixedSize()
                }
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(f.shown) { a in
                            HStack {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: a.id)).resizable().frame(width: 30, height: 30).accessibilityHidden(true)
                                VStack(alignment: .leading) { Text(a.app.name).lineLimit(1); Text(a.lastUsed.map { "Last used \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "Last use unknown").font(.caption).foregroundStyle(.secondary) }
                                Spacer(); Text(a.size?.fileSize ?? "…").monospacedDigit().numericTransition().foregroundStyle(.secondary)
                                Button("Uninstall…") { f.choose(a.app.url) }
                            }.padding(.vertical, 2).padding(.trailing, 8).streamIn()
                        }
                    }
                }.frame(height: min(300, CGFloat(f.shown.count) * 40 + 8))
                if f.shown.isEmpty { EmptyStateView("No app matches “\(f.search)”", symbol: "magnifyingglass").streamIn() }
            }
        }
    }
}

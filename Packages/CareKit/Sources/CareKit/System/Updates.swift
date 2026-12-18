import SwiftUI
import QoLCore

enum Versions {
    /// Compares dotted versions by number. Text suffixes (beta, rc) count as older than the plain version.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> ([Int], Bool) { let core = s.prefix { $0.isNumber || $0 == "." }; return (core.split(separator: ".").map { Int($0) ?? 0 }, core.count < s.count && s.dropFirst(core.count).contains(where: \.isLetter)) }
        let (x, xp) = parts(a.hasPrefix("v") ? String(a.dropFirst()) : a), (y, yp) = parts(b.hasPrefix("v") ? String(b.dropFirst()) : b); guard !x.isEmpty, !y.isEmpty else { return false }
        for i in 0..<max(x.count, y.count) { let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0; if l != r { return l > r } }
        return yp && !xp
    }
}
/// Reads a Sparkle appcast and keeps the newest release on the default channel that this macOS can run.
final class AppcastParser: NSObject, XMLParserDelegate {
    struct Release: Equatable { var build = "", short = "", minimum = "", channel = "", link = "" ; var version: String { short.isEmpty ? build : short } }
    private var cur: Release?, text = "", all: [Release] = []
    /// `betas` also accepts releases on other channels (beta, nightly…) that the developer publishes in the same feed.
    static func newest(_ d: Data, system: String, betas: Bool = false) -> Release? {
        let p = AppcastParser(), x = XMLParser(data: d); x.shouldResolveExternalEntities = false; x.delegate = p; _ = x.parse()
        return p.all.filter { (betas || $0.channel.isEmpty) && !$0.version.isEmpty && ($0.minimum.isEmpty || !Versions.isNewer($0.minimum, than: system)) }.reduce(nil) { b, r in b.map { Versions.isNewer(r.build.isEmpty ? r.short : r.build, than: $0.build.isEmpty ? $0.short : $0.build) ? r : $0 } ?? r }
    }
    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) { text = ""; if e == "item" { cur = Release() }; if e == "enclosure", a["sparkle:deltaFrom"] == nil { if let v = a["sparkle:version"] { cur?.build = v }; if let v = a["sparkle:shortVersionString"] { cur?.short = v } } }
    func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) { let t = text.trimmingCharacters(in: .whitespacesAndNewlines); switch e { case "sparkle:version": cur?.build = t; case "sparkle:shortVersionString": cur?.short = t; case "sparkle:minimumSystemVersion": cur?.minimum = t; case "sparkle:channel": cur?.channel = t; case "link": cur?.link = t; case "item": if let c = cur { all.append(c) }; cur = nil; default: break }; text = "" }
}
struct AppUpdate: Identifiable, Equatable, Sendable { let name: String, path: String, installed: String, available: String, source: String; let page: URL?; var id: String { path } }
enum CaskIndex {
    struct Cask: Equatable { let token: String, version: String, home: String }
    /// App file name → cask. Names used by several casks are dropped unless exactly one is the plain (not `@beta`) one.
    static func parse(_ d: Data) -> [String: Cask] {
        var m: [String: [Cask]] = [:]
        for c in (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] ?? [] {
            // `version` may be "1.2,345" (version,build): only the first part counts. An empty one is skipped, never indexed.
            guard let t = c["token"] as? String, let full = c["version"] as? String, full != "latest", let first = full.split(separator: ",").first,
                  c["disabled"] as? Bool != true, c["deprecated"] as? Bool != true else { continue }
            let v = String(first)
            for a in c["artifacts"] as? [[String: Any]] ?? [] { if let n = (a["app"] as? [Any])?.first as? String { m[(n as NSString).lastPathComponent.lowercased(), default: []].append(Cask(token: t, version: v, home: c["homepage"] as? String ?? "")) } }
        }
        return m.compactMapValues { l in if l.count == 1 { return l[0] }; let p = l.filter { !$0.token.contains("@") }; return p.count == 1 ? p[0] : nil }
    }
}
@MainActor final class AppUpdates: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["app-updates.last-check"] }
    @Setting("app-updates.feeds") var useFeeds = true
    @Setting("app-updates.brew-list") var useBrewList = true
    @Setting("app-updates.ignored") var ignored: [String] = []
    @Setting("app-updates.betas") var betas = false
    @Setting("app-updates.schedule") var schedule: CareSchedule = .off
    @Setting("app-updates.notice") var notice: NoticeStyle = .toast
    @Setting("app-updates.last-check") var lastCheck = Date.distantPast
    @Published private(set) var updates: [AppUpdate] = []
    @Published private(set) var busy = false
    @Published private(set) var summary: String?
    private var task: Task<Void, Never>?
    private let ticker = Ticker()
    init() { super.init(FeatureInfo(id: "app-updates", title: "App Updates", summary: "Checks installed apps for new versions. Asks each app's own update address and the public Homebrew list (formulae.brew.sh), only when you click or on the schedule you turn on.", icon: "arrow.down.app", category: .system, maturity: .beta, keywords: ["update apps", "sparkle", "outdated"], limitations: "Apps from the App Store are left to the App Store. Apps that are in neither source cannot be checked. This app does not install updates: it opens the app, or its web page. The developer's server sees your internet address when asked. The automatic check, when you turn it on, contacts the same servers and only tells you what it found.")) }
    override func start() throws { syncSchedule() }
    override func stop() { ticker.stop(); task?.cancel(); task = nil; busy = false; updates = []; summary = nil }
    override func settingsDidReset() { if isRunning { syncSchedule() } }
    func setSchedule(_ c: CareSchedule) { schedule = c; if isRunning { syncSchedule() } }
    private func syncSchedule() {
        guard schedule != .off, !Settings.isTesting else { ticker.stop(); return }
        ticker.start(every: 3600) { [weak self] in self?.scheduledCheck() }
    }
    func scheduledCheck(now: Date = Date()) {
        guard isRunning, !busy, schedule.due(last: lastCheck, now: now) else { return }
        check { [weak self] in
            guard let self, self.isRunning, !self.updates.isEmpty else { return }
            let n = self.updates.count
            self.notice.post(id: "app-updates.found", title: "\(n) app update\(n == 1 ? "" : "s") available", body: self.updates.prefix(4).map(\.name).joined(separator: ", "), icon: "arrow.down.app")
        }
    }
    /// Apps the user asked to skip, matched by bundle id or path.
    nonisolated static func isIgnored(_ a: AppIdentity, _ ignored: [String]) -> Bool {
        let l = Set(ignored.map { $0.lowercased() }); return l.contains(a.bundleID.lowercased()) || l.contains(a.path.lowercased())
    }
    nonisolated static func feed(_ app: URL) -> (URL?, build: String, store: Bool) { let p = (try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]; let u = (p?["SUFeedURL"] as? String).flatMap { URL(string: $0) }; return (u?.scheme == "https" ? u : nil, p?["CFBundleVersion"] as? String ?? "", FileManager.default.fileExists(atPath: app.path + "/Contents/_MASReceipt/receipt")) }
    func check(then: (@MainActor () -> Void)? = nil) {
        guard !busy else { return }
        guard useFeeds || useBrewList else { summary = "Both sources are turned off below."; return }
        busy = true; updates = []; summary = nil
        let ign = ignored, feeds = useFeeds, brew = useBrewList, betas = betas
        task = Task { [weak self] in
            let apps = await Task.detached(priority: .utility) { AppInventory.apps().compactMap(AppInventory.basics).filter { !$0.isApple && !AppUpdates.isIgnored($0, ign) }.map { ($0, AppUpdates.feed($0.url)) }.filter { !$0.1.store } }.value
            let v = ProcessInfo.processInfo.operatingSystemVersion, system = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            let casks = brew ? await Task.detached { (try? await HTTP.data(URL(string: "https://formulae.brew.sh/api/cask.json")!)).map(CaskIndex.parse) }.value : nil
            var out: [AppUpdate] = [], checked = 0
            for (a, f) in apps {
                guard !Task.isCancelled else { return }
                if feeds, let u = f.0, let d = try? await HTTP.data(u), let r = AppcastParser.newest(d, system: system, betas: betas) {
                    checked += 1; if Versions.isNewer(r.build.isEmpty ? r.short : r.build, than: r.build.isEmpty ? a.version : f.build) { out.append(.init(name: a.name, path: a.path, installed: a.version, available: r.version, source: r.channel.isEmpty ? "Developer" : "Developer, \(r.channel)", page: URL(string: r.link))) }
                } else if let c = casks?[(a.path as NSString).lastPathComponent.lowercased()] { checked += 1; if Versions.isNewer(c.version, than: a.version) { out.append(.init(name: a.name, path: a.path, installed: a.version, available: c.version, source: "Homebrew list", page: URL(string: c.home))) } }
                self?.updates = out.sorted { $0.name < $1.name }
            }
            guard let self else { return }; self.busy = false; self.lastCheck = Date()
            self.summary = "\(checked) of \(apps.count) apps could be checked." + (brew && casks == nil ? " The Homebrew list could not be loaded." : "") + (ign.isEmpty ? "" : " \(ign.count) ignored.")
            then?()
        }
    }
    override var settingsView: AnyView? { AnyView(AppUpdatesView(f: self).careControls()) }
}
struct AppUpdatesView: View {
    @ObservedObject var f: AppUpdates
    var body: some View {
        MainActionCard("Check your apps for new versions", detail: f.lastCheck == .distantPast ? "Looks for newer versions of your apps. Nothing is downloaded or installed." : "Last checked \(f.lastCheck.formatted(.relative(presentation: .named))).",
                       symbol: "arrow.triangle.2.circlepath", color: .blue, busy: f.busy) {
            Button("Check for Updates", systemImage: "arrow.triangle.2.circlepath") { f.check() }.primaryAction().disabled(f.busy || !f.isRunning)
        }
        SettingsGroup("New versions") {
            if f.busy { StatusStrip("Checking…", busy: true) }
            ForEach(f.updates) { u in HStack { Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 32, height: 32).accessibilityHidden(true); VStack(alignment: .leading, spacing: 1) { HStack(spacing: 6) { Text(u.name).font(.body.weight(.medium)); GlassBadge(u.available, color: .blue) }; Text("\(u.installed) → \(u.available) · \(u.source)").font(.caption).foregroundStyle(.secondary) }; Spacer(); if let p = u.page, p.scheme == "https" { Button("Web Page") { NSWorkspace.shared.open(p) } }; Button("Open App") { NSWorkspace.shared.open(URL(fileURLWithPath: u.path)) }.primaryAction() }.streamIn() }
            if f.updates.isEmpty, !f.busy {
                if let s = f.summary { EmptyStateView("No updates found", message: s, symbol: "checkmark.seal").bounceOnAppear() }
                else { EmptyStateView("Not checked yet", message: "Check to see which apps have newer versions.", symbol: "arrow.triangle.2.circlepath") }
            } else if let s = f.summary { HelpText(s) }
        }.springAnimation(value: f.updates.map(\.id)).springAnimation(value: f.busy)
        SettingsGroup("Schedule", footer: "Only tells you what it found. Nothing is downloaded or installed.") {
            SettingsRow("Check automatically") { Picker("Check automatically", selection: Binding(get: { f.schedule }, set: f.setSchedule)) { ForEach(CareSchedule.allCases) { Text($0.title).tag($0) } }.fixedSize() }
            if f.schedule != .off { SettingsRow("Tell me with") { Picker("Tell me with", selection: $f.notice) { ForEach(NoticeStyle.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() } }
        }
        SettingsGroup("Where to look", footer: "Each app's own update address is asked first; the Homebrew list (formulae.brew.sh) is used for apps without one.") {
            SettingsRow("Developers' update feeds", detail: "Contacts each developer's server.") { Toggle("Developers' update feeds", isOn: $f.useFeeds).toggleStyle(.switch) }
            SettingsRow("Homebrew's public list") { Toggle("Homebrew's public list", isOn: $f.useBrewList).toggleStyle(.switch) }
            SettingsRow("Include beta versions", detail: "Releases a developer marks for a beta or other channel in its feed.") { Toggle("Include beta versions", isOn: $f.betas).toggleStyle(.switch) }.disabled(!f.useFeeds)
        }
        SettingsGroup("Skip these apps", footer: "Apps whose updates you do not want to hear about. Bundle id or app path.") {
            ListEditor(items: $f.ignored, placeholder: "com.example.app", apps: true, label: { $0 })
        }
    }
}

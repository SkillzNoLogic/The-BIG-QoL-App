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
struct BrewItem: Identifiable, Equatable, Sendable { let name: String, installed: String, current: String, cask: Bool, pinned: Bool; var id: String { (cask ? "cask/" : "formula/") + name } }
enum Brew {
    static var path: String? { ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: FileManager.default.isExecutableFile) }
    static func parse(_ d: Data) -> [BrewItem]? {
        guard let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        func l(_ k: String, _ cask: Bool) -> [BrewItem] { (j[k] as? [[String: Any]] ?? []).compactMap { i in guard let n = i["name"] as? String, let c = i["current_version"] as? String else { return nil }; let v = (i["installed_versions"] as? [String])?.last ?? i["installed_versions"] as? String ?? ""; return BrewItem(name: n, installed: v, current: c, cask: cask, pinned: i["pinned"] as? Bool ?? false) } }
        return l("formulae", false) + l("casks", true)
    }
    static func upgrade(_ i: [BrewItem]) -> [[String]] { [false, true].compactMap { c in let n = i.filter { $0.cask == c && !$0.pinned }.map(\.name); return n.isEmpty ? nil : ["upgrade", c ? "--cask" : "--formula"] + n } }
}
@MainActor final class BrewUpdates: Feature {
    @Published private(set) var items: [BrewItem] = []
    @Published var selected: Set<String> = []
    @Published private(set) var busy: String?
    @Published var message: String?
    @Published private(set) var loaded = false
    private var task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "brew-updates", title: "Homebrew Updates", summary: "Lists outdated Homebrew packages and apps and updates those you choose. Homebrew contacts its own servers.", icon: "mug", category: .system, keywords: ["homebrew", "brew", "outdated", "upgrade"], limitations: "Needs Homebrew. Casks whose installer asks for a password cannot be updated from here: Homebrew says so, and you can run the command in Terminal. Homebrew may also update packages that the chosen ones depend on.")) }
    override func start() throws { guard Brew.path != nil || Settings.isTesting else { throw FeatureError("Homebrew is not installed.") } }
    override func stop() { task?.cancel(); task = nil; busy = nil; items = []; selected = []; loaded = false }
    func check() { guard let b = Brew.path, busy == nil else { return }; busy = "Checking…"; message = nil
        task = Task { [weak self] in _ = await Shell.run(b, ["update", "--quiet"], timeout: 180); let r = await Shell.run(b, ["outdated", "--json=v2"], timeout: 120); guard !Task.isCancelled, let self else { return }; self.busy = nil; if let l = Brew.parse(Data(r.stdout.utf8)) { self.items = l; self.loaded = true; self.selected = [] } else { self.message = "Homebrew did not answer as expected: \(CareText.firstLine(r.stderr))" } } }
    func upgrade() { let c = items.filter { selected.contains($0.id) }; guard let b = Brew.path, busy == nil, !c.isEmpty, confirm("Update \(c.count) Homebrew item\(c.count == 1 ? "" : "s")?", c.map { "\($0.name) \($0.installed) → \($0.current)" }.joined(separator: "\n") + "\n\nApps being updated may have to be reopened.", button: "Update", destructive: false) else { return }
        busy = "Updating. This can take several minutes…"
        task = Task { [weak self] in var errors: [String] = []; for a in Brew.upgrade(c) { let r = await Shell.run(b, a, timeout: 3600); if !r.ok { errors.append(r.stderr.split(separator: "\n").last { $0.contains("Error") }.map(String.init) ?? CareText.firstLine(r.stderr)) } }; guard !Task.isCancelled, let self else { return }; self.busy = nil; self.check(); self.message = errors.isEmpty ? "Updated." : errors.joined(separator: "\n") } }
    override var settingsView: AnyView? { AnyView(BrewView(f: self)) }
}
struct BrewView: View {
    @ObservedObject var f: BrewUpdates
    var body: some View {
        SettingsGroup("Outdated") {
            if let b = f.busy { HStack { ProgressView().controlSize(.small); Text(b) } }; if let m = f.message { Text(m).fixedSize(horizontal: false, vertical: true) }
            if f.loaded, f.items.isEmpty { Text("Everything is up to date.").foregroundStyle(.secondary) }
            if !f.items.isEmpty { ScrollView { LazyVStack(spacing: 4) { ForEach(f.items) { i in HStack { Toggle("Select \(i.name)", isOn: Binding(get: { f.selected.contains(i.id) }, set: { if $0 { f.selected.insert(i.id) } else { f.selected.remove(i.id) } })).labelsHidden().disabled(i.pinned); Text(i.name); if i.cask { Text("app").font(.caption).foregroundStyle(.secondary) }; if i.pinned { Text("pinned").font(.caption).foregroundStyle(.secondary) }; Spacer(); Text("\(i.installed) → \(i.current)").font(.callout).foregroundStyle(.secondary).lineLimit(1) }.padding(.trailing, 8) } } }.frame(height: min(320, CGFloat(f.items.count) * 26)) }
            HStack { Button("Check") { f.check() }; Spacer(); Button("Select All") { f.selected = Set(f.items.filter { !$0.pinned }.map(\.id)) }.disabled(f.items.isEmpty); Button("Update Selected…") { f.upgrade() }.buttonStyle(.borderedProminent).disabled(f.selected.isEmpty) }.disabled(f.busy != nil || !f.isRunning)
        }
    }
}

/// Reads a Sparkle appcast and keeps the newest release on the default channel that this macOS can run.
final class AppcastParser: NSObject, XMLParserDelegate {
    struct Release: Equatable { var build = "", short = "", minimum = "", channel = "", link = "" ; var version: String { short.isEmpty ? build : short } }
    private var cur: Release?, text = "", all: [Release] = []
    static func newest(_ d: Data, system: String) -> Release? {
        let p = AppcastParser(), x = XMLParser(data: d); x.shouldResolveExternalEntities = false; x.delegate = p; _ = x.parse()
        return p.all.filter { $0.channel.isEmpty && !$0.version.isEmpty && ($0.minimum.isEmpty || !Versions.isNewer($0.minimum, than: system)) }.reduce(nil) { b, r in b.map { Versions.isNewer(r.build.isEmpty ? r.short : r.build, than: $0.build.isEmpty ? $0.short : $0.build) ? r : $0 } ?? r }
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
            guard let t = c["token"] as? String, let v = c["version"] as? String, v != "latest", c["disabled"] as? Bool != true, c["deprecated"] as? Bool != true else { continue }
            for a in c["artifacts"] as? [[String: Any]] ?? [] { if let n = (a["app"] as? [Any])?.first as? String { m[(n as NSString).lastPathComponent.lowercased(), default: []].append(Cask(token: t, version: String(v.split(separator: ",")[0]), home: c["homepage"] as? String ?? "")) } }
        }
        return m.compactMapValues { l in if l.count == 1 { return l[0] }; let p = l.filter { !$0.token.contains("@") }; return p.count == 1 ? p[0] : nil }
    }
}
@MainActor final class AppUpdates: Feature {
    @Published private(set) var updates: [AppUpdate] = []
    @Published private(set) var busy = false
    @Published private(set) var summary: String?
    private var task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "app-updates", title: "App Updates", summary: "Checks installed apps for new versions. Asks each app's own update address and the public Homebrew list (formulae.brew.sh), only when you click.", icon: "arrow.down.app", category: .system, maturity: .beta, keywords: ["update apps", "sparkle", "outdated"], limitations: "Apps from the App Store are left to the App Store. Apps that are in neither source cannot be checked. This app does not install updates: it opens the app, or its web page. The developer's server sees your internet address when asked.")) }
    override func stop() { task?.cancel(); task = nil; busy = false; updates = []; summary = nil }
    nonisolated static func feed(_ app: URL) -> (URL?, build: String, store: Bool) { let p = (try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]; let u = (p?["SUFeedURL"] as? String).flatMap { URL(string: $0) }; return (u?.scheme == "https" ? u : nil, p?["CFBundleVersion"] as? String ?? "", FileManager.default.fileExists(atPath: app.path + "/Contents/_MASReceipt/receipt")) }
    func check() {
        guard !busy else { return }; busy = true; updates = []; summary = nil
        task = Task { [weak self] in
            let apps = await Task.detached(priority: .utility) { AppInventory.apps().compactMap(AppInventory.basics).filter { !$0.isApple }.map { ($0, AppUpdates.feed($0.url)) }.filter { !$0.1.store } }.value
            let v = ProcessInfo.processInfo.operatingSystemVersion, system = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            let casks = await Task.detached { (try? await HTTP.data(URL(string: "https://formulae.brew.sh/api/cask.json")!)).map(CaskIndex.parse) }.value
            var out: [AppUpdate] = [], checked = 0
            for (a, f) in apps {
                guard !Task.isCancelled else { return }
                if let u = f.0, let d = try? await HTTP.data(u), let r = AppcastParser.newest(d, system: system) {
                    checked += 1; if Versions.isNewer(r.build.isEmpty ? r.short : r.build, than: r.build.isEmpty ? a.version : f.build) { out.append(.init(name: a.name, path: a.path, installed: a.version, available: r.version, source: "Developer", page: URL(string: r.link))) }
                } else if let c = casks?[(a.path as NSString).lastPathComponent.lowercased()] { checked += 1; if Versions.isNewer(c.version, than: a.version) { out.append(.init(name: a.name, path: a.path, installed: a.version, available: c.version, source: "Homebrew list", page: URL(string: c.home))) } }
                self?.updates = out.sorted { $0.name < $1.name }
            }
            guard let self else { return }; self.busy = false; self.summary = "\(checked) of \(apps.count) apps could be checked." + (casks == nil ? " The Homebrew list could not be loaded." : "")
        }
    }
    override var settingsView: AnyView? { AnyView(AppUpdatesView(f: self)) }
}
struct AppUpdatesView: View {
    @ObservedObject var f: AppUpdates
    var body: some View {
        SettingsGroup("New versions") {
            ForEach(f.updates) { u in HStack { Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 24, height: 24).accessibilityHidden(true); VStack(alignment: .leading) { Text(u.name); Text("\(u.installed) → \(u.available) · \(u.source)").font(.caption).foregroundStyle(.secondary) }; Spacer(); if let p = u.page, p.scheme == "https" { Button("Web Page") { NSWorkspace.shared.open(p) } }; Button("Open App") { NSWorkspace.shared.open(URL(fileURLWithPath: u.path)) } } }
            if let s = f.summary { Text(f.updates.isEmpty ? "No updates found. \(s)" : s).foregroundStyle(.secondary) }
            HStack { Spacer(); if f.busy { ProgressView().controlSize(.small) }; Button("Check for Updates") { f.check() }.disabled(f.busy || !f.isRunning) }
        }
    }
}

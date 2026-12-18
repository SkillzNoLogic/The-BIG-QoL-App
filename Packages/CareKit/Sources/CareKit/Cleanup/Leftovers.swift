import AppKit
import QoLCore

/// Everything needed to recognise files belonging to one app.
struct AppIdentity: Codable, Hashable, Sendable {
    var name: String
    var bundleID: String
    var path: String
    var version = ""
    var executable: String?
    var teamID: String?
    var groups: [String] = []
    /// Bundle ids of helpers inside the app that start with the app's own id.
    var helpers: [String] = []
    /// Apple's apps are never uninstalled by us.
    var isApple: Bool { bundleID.lowercased().hasPrefix("com.apple.") || path.hasPrefix("/System/") }
    var url: URL { URL(fileURLWithPath: path) }
}

enum AppInventory {
    static let folders = ["/Applications", "/Applications/Utilities", NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0) }

    static func basics(_ app: URL) -> AppIdentity? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard app.pathExtension.lowercased() == "app", let d = try? Data(contentsOf: plist),
              let p = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any],
              let id = p["CFBundleIdentifier"] as? String, !id.isEmpty else { return nil }
        return AppIdentity(name: app.deletingPathExtension().lastPathComponent, bundleID: id, path: app.path,
                           version: p["CFBundleShortVersionString"] as? String ?? p["CFBundleVersion"] as? String ?? "", executable: p["CFBundleExecutable"] as? String)
    }
    /// Adds team, app groups and helper ids. Slower: reads the signature and looks inside the bundle.
    static func full(_ app: URL) -> AppIdentity? {
        guard var a = basics(app) else { return nil }
        let s = Signature.read(app)
        a.teamID = s.team; a.groups = s.groups
        let prefix = a.bundleID.lowercased() + "."
        var n = 0
        DiskScan.walk(app.path) { e, info in
            n += 1
            guard info == FTS_D, n < 40_000 else { return n < 40_000 }
            let p = DiskScan.path(e)
            guard e.pointee.fts_level > 0, ["app", "appex", "xpc", "systemextension"].contains((p as NSString).pathExtension.lowercased()) else { return true }
            if let d = try? Data(contentsOf: URL(fileURLWithPath: p + "/Contents/Info.plist")),
               let i = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any], let id = i["CFBundleIdentifier"] as? String,
               id.lowercased().hasPrefix(prefix) { a.helpers.append(id) }
            return true
        }
        return a
    }
    /// Apps in a folder and one level below (vendor folders).
    static func apps(in folders: [URL] = folders) -> [URL] {
        var out: [URL] = [], seen = Set<String>()
        for f in folders {
            for u in DiskScan.children(f) where !u.lastPathComponent.hasPrefix(".") {
                if u.pathExtension.lowercased() == "app" { if seen.insert(u.path).inserted { out.append(u) } }
                else if DiskScan.isDirectory(u) { for v in DiskScan.children(u) where v.pathExtension.lowercased() == "app" && seen.insert(v.path).inserted { out.append(v) } }
            }
        }
        return out
    }
}

struct Signature: Sendable, Equatable {
    var team: String?, authority: String?, groups: [String] = [], valid = false, signed = false
    var developer: String { authority.map { $0.replacingOccurrences(of: "Developer ID Application: ", with: "") } ?? (signed ? "Signed ad hoc" : "Not signed") }
    var isApple: Bool { team == nil && (authority?.hasSuffix("Software Signing") ?? false) }
    /// Blocks for a moment on big apps. Off the main thread only.
    static func read(_ url: URL, verify: Bool = false) -> Signature {
        var code: SecStaticCode?, info: CFDictionary?, s = Signature()
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any], d[kSecCodeInfoIdentifier as String] != nil else { return s }
        s.signed = true
        s.team = d[kSecCodeInfoTeamIdentifier as String] as? String
        if let c = (d[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first { s.authority = SecCertificateCopySubjectSummary(c) as String? }
        if let e = d[kSecCodeInfoEntitlementsDict as String] as? [String: Any] { s.groups = e["com.apple.security.application-groups"] as? [String] ?? [] }
        if verify { s.valid = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSBasicValidateOnly), nil) == errSecSuccess }
        return s
    }
}

enum LeftoverMatch: Equatable { case sure(String), maybe(String) }

/// Decides whether a file name belongs to an app. Exact ids and exact names only; never substrings.
struct LeftoverMatcher: Sendable {
    let app: AppIdentity
    let others: [AppIdentity]
    private let id: String, helpers: Set<String>, otherIDs: [String], otherNames: Set<String>, otherGroups: [String: String]

    /// Names too common to prove anything.
    static let generic: Set<String> = ["app", "apps", "application", "code", "helper", "launcher", "update", "updater", "player", "music", "notes", "mail", "photos", "calendar", "terminal",
        "electron", "main", "client", "server", "desktop", "installer", "uninstaller", "setup", "agent", "service", "browser", "editor", "viewer", "manager", "monitor", "studio", "games", "game",
        "chat", "data", "cache", "caches", "logs", "preferences", "support", "library", "system", "tools", "utilities", "test", "demo", "java", "python", "node", "google", "microsoft", "adobe",
        "apple", "mozilla", "jetbrains", "steam helper", "crashreporter", "diagnosticreports", "addressbook", "dock", "finder", "safari", "icloud", "cloudkit", "fonts", "keyboard", "default"]
    /// Folders that apps name differently from themselves. Verified, hand-written.
    static let aliases: [String: [String]] = ["com.microsoft.vscode": ["Code"], "com.google.chrome": ["Google/Chrome"], "com.microsoft.edgemac": ["Microsoft Edge"],
        "com.brave.browser": ["BraveSoftware/Brave-Browser"], "company.thebrowser.browser": ["Arc"], "com.hnc.discord": ["discord"], "com.tinyspeck.slackmacgap": ["Slack"], "com.valvesoftware.steam": ["Steam"]]

    init(_ app: AppIdentity, others: [AppIdentity]) {
        self.app = app
        self.others = others.filter { $0.path != app.path }
        id = app.bundleID.lowercased()
        helpers = Set(app.helpers.map { $0.lowercased() })
        // A second copy of the same app keeps using the same files.
        otherIDs = self.others.flatMap { [$0.bundleID] + $0.helpers }.map { $0.lowercased() }
        otherNames = Set(self.others.flatMap { [$0.name, $0.executable].compactMap { $0?.lowercased() } })
        otherGroups = self.others.reduce(into: [:]) { m, a in a.groups.forEach { m[$0.lowercased()] = a.name } }
    }
    var hasOtherCopy: Bool { otherIDs.contains(id) }
    /// `com.x`-style ids with only one part prove nothing.
    private var idUsable: Bool { id.split(separator: ".").count >= 2 && id.count >= 6 }

    static func stem(_ name: String) -> String {
        var n = name
        for s in [".plist", ".savedState", ".binarycookies", ".shipit", ".sfl3", ".sfl4", ".lockfile"] where n.lowercased().hasSuffix(s.lowercased()) { n.removeLast(s.count); break }
        // ByHost preferences: <id>.<UUID>
        if let dot = n.lastIndex(of: "."), UUID(uuidString: String(n[n.index(after: dot)...])) != nil { n = String(n[..<dot]) }
        return n
    }
    func matchID(_ fileName: String) -> LeftoverMatch? {
        guard idUsable else { return nil }
        let s = Self.stem(fileName).lowercased()
        // `com.google.Chrome.canary` belongs to Canary when that is installed, not to Chrome.
        if otherIDs.contains(where: { o in (s == o || s.hasPrefix(o + ".")) && o.count >= id.count }) { return nil }
        if s == id { return .sure("Named exactly after the app's id \(app.bundleID).") }
        if helpers.contains(s) || helpers.contains(where: { s.hasPrefix($0 + ".") }) { return .sure("Belongs to a helper inside the app.") }
        if s.hasPrefix(id + ".") {
            let rest = s.dropFirst(id.count + 1)
            if ["shipit", "helper", "sparkle", "savedstate", "httpstorages", "updater"].contains(String(rest)) { return .sure("Belongs to the app's own \(rest).") }
            return .maybe("Starts with the app's id, but could belong to a related app.")
        }
        return nil
    }
    func matchGroup(_ folder: String) -> LeftoverMatch? {
        let f = folder.lowercased()
        let mine = app.groups.contains { $0.lowercased() == f }
        let byID = idUsable && (f == "group." + id || app.teamID.map { f == ($0 + "." + id).lowercased() } == true)
        guard mine || byID else { return nil }
        if let o = otherGroups[f] { return .maybe("Shared with \(o), which is still installed.") }
        // A group the app declares but that is not named after it may be shared by other apps of the same developer.
        if let t = app.teamID, let o = others.first(where: { $0.teamID == t }), !byID { return .maybe("May be shared with \(o.name) from the same developer.") }
        return .sure("Shared storage declared by the app.")
    }
    func matchName(_ folder: String) -> LeftoverMatch? {
        let f = folder.lowercased()
        let names = [app.name, app.executable].compactMap { $0?.lowercased() }
        guard names.contains(f), f.count >= 4, !Self.generic.contains(f) else { return nil }
        if otherNames.contains(f) { return nil }
        return .sure("Folder named exactly like the app.")
    }
}

/// Looks in the places apps leave files. Roots are injectable.
struct LeftoverScanner: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var system = URL(fileURLWithPath: "/Library")
    static let byID = ["Application Support", "Caches", "Preferences", "Preferences/ByHost", "Logs", "Containers", "Saved Application State", "HTTPStorages", "WebKit", "Cookies", "LaunchAgents",
                       "Application Scripts", "Application Support/CrashReporter"]
    static let byName: Set<String> = ["Application Support", "Caches", "Logs"]
    static let systemFolders = ["Application Support", "Caches", "Preferences", "Logs", "LaunchAgents", "LaunchDaemons", "PrivilegedHelperTools"]
    /// Also look in /Library, where files for all users live.
    var includeSystem = true
    /// Tick files that certainly belong to the app.
    var preselectSure = true
    /// List files that only may belong to it.
    var includeMaybe = true

    func leftovers(_ m: LeftoverMatcher) -> (items: [CareItem], notes: [String]) {
        var out: [CareItem] = [], notes: [String] = []
        if m.hasOtherCopy { return ([], ["Another copy of this app is installed and uses the same files, so they are not listed."]) }
        let lib = home.appendingPathComponent("Library")
        func add(_ u: URL, _ r: LeftoverMatch?, _ group: String, system: Bool = false) {
            guard let r else { return }
            if case .maybe = r, !includeMaybe { return }
            let s = DiskScan.summary(u, cancelled: { Task.isCancelled })
            var i = CareItem(url: u, group: group, why: "", size: s.bytes, modified: s.newest)
            switch r {
            case .sure(let w): i.why = w; i.preselected = !system && preselectSure
            case .maybe(let w): i.why = w; i.warning = w
            }
            if system { i.warning = "For all users. macOS may refuse; then remove it in Finder with your password." }
            i.note(s); out.append(i)
        }
        for (root, folders, isSystem) in [(lib, Self.byID, false), (system, Self.systemFolders, true)] where includeSystem || !isSystem {
            for f in folders {
                let dir = root.appendingPathComponent(f)
                if DiskScan.isBlocked(dir) { if !isSystem { notes.append("macOS did not allow reading ~/Library/\(f). Full Disk Access is needed for it.") }; continue }
                for u in DiskScan.children(dir) {
                    if Task.isCancelled { return ([], []) }
                    let n = u.lastPathComponent
                    if n.hasPrefix(".") || Self.systemFolders.contains(n) { continue }
                    let name = f == "Containers" ? Self.containerID(u) ?? n : n
                    let launch = f.hasPrefix("Launch") && Self.program(u)?.hasPrefix(m.app.path + "/") == true ? LeftoverMatch.sure("Starts a program inside the app.") : nil
                    add(u, m.matchID(name) ?? launch ?? (Self.byName.contains(f) ? m.matchName(n) : nil), isSystem ? "For all users" : f, system: isSystem)
                }
            }
        }
        let groups = lib.appendingPathComponent("Group Containers")
        if DiskScan.isBlocked(groups) { notes.append("macOS did not allow reading ~/Library/Group Containers. Full Disk Access is needed for it.") }
        for u in DiskScan.children(groups) { add(u, m.matchGroup(u.lastPathComponent), "Group Containers") }
        for a in LeftoverMatcher.aliases[m.app.bundleID.lowercased()] ?? [] {
            for f in ["Application Support", "Caches"] {
                let u = lib.appendingPathComponent(f).appendingPathComponent(a)
                if DiskScan.exists(u) { add(u, .sure("Known data folder of \(m.app.name)."), f) }
            }
        }
        return (out, notes)
    }
    static func program(_ plist: URL) -> String? {
        guard let d = try? Data(contentsOf: plist), let p = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] else { return nil }
        return p["Program"] as? String ?? (p["ProgramArguments"] as? [String])?.first
    }
    /// Newer containers are folders named by UUID with the app's id in a metadata file.
    static func containerID(_ u: URL) -> String? {
        guard UUID(uuidString: u.lastPathComponent) != nil,
              let d = try? Data(contentsOf: u.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")),
              let p = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] else { return nil }
        return p["MCMMetadataIdentifier"] as? String
    }

    /// Files named after an app id that belongs to nothing installed. Never preselected.
    func orphans(installed: [AppIdentity], running: RunningApps) -> (items: [CareItem], notes: [String]) {
        var out: [CareItem] = [], notes: [String] = []
        let ids = Set(installed.flatMap { [$0.bundleID] + $0.helpers }.map { $0.lowercased() })
        let vendors = Set(ids.compactMap(Self.vendor))
        // Command-line tools and services have no app, only a launch item.
        let agents = [home.appendingPathComponent("Library/LaunchAgents"), system.appendingPathComponent("LaunchAgents"), system.appendingPathComponent("LaunchDaemons")]
            .flatMap(DiskScan.children).map { LeftoverMatcher.stem($0.lastPathComponent).lowercased() }
        let live = vendors.union(agents.compactMap(Self.vendor))
        for f in ["Application Support", "Caches", "Preferences", "Containers", "Saved Application State", "HTTPStorages", "WebKit", "Application Scripts"] {
            let dir = home.appendingPathComponent("Library/\(f)")
            if DiskScan.isBlocked(dir) { notes.append("macOS did not allow reading ~/Library/\(f)."); continue }
            for u in DiskScan.children(dir) {
                if Task.isCancelled { return ([], []) }
                let raw = f == "Containers" ? Self.containerID(u) ?? u.lastPathComponent : u.lastPathComponent
                let s = LeftoverMatcher.stem(raw).lowercased()
                guard CleanerRules.looksLikeBundleID(s), !CleanerRules.isDeniedCache(s), !s.hasPrefix("group."), !running.uses(s),
                      let v = Self.vendor(s), !live.contains(v) else { continue }
                let z = DiskScan.summary(u, cancelled: { Task.isCancelled })
                var i = CareItem(url: u, group: s, why: "No installed app or background item from “\(v)” was found.", size: z.bytes, modified: z.newest,
                                    warning: ["Application Support", "Containers"].contains(f) ? "May hold documents or settings you want if you reinstall." : nil)
                i.note(z); out.append(i)
            }
        }
        return (out.sorted { ($0.group, -$0.size) < ($1.group, -$1.size) }, notes)
    }
    /// `com.vendor` of `com.vendor.app`.
    static func vendor(_ id: String) -> String? {
        let p = id.split(separator: "."); return p.count >= 3 ? p.prefix(2).joined(separator: ".") : nil
    }
}

import AppKit
import QoLCore

/// What the cleaner may look at. Everything is an explicit allow list; nothing is ever found by guessing.
struct CleanRule: Sendable {
    enum Shape: Sendable { case children, whole, filesWithExtension([String]) }
    let category: String
    let path: String // relative to home
    let shape: Shape
    let why: String
    /// Ticked after a scan: only things which are rebuilt or downloaded again by themselves.
    var regenerable = false
    /// Newest content must be at least this old.
    var minAge: TimeInterval = 3600
    var warning: String?
    /// Skipped while one of these apps is running.
    var owners: [String] = []
}

enum CleanerRules {
    static let day: TimeInterval = 86_400
    static let userCaches = "App caches", logs = "Logs", crash = "Crash reports", temp = "Temporary files", browsers = "Browser caches", xcode = "Xcode and simulators",
               dev = "Developer caches", installers = "Old installers", ios = "iPhone and iPad", state = "Saved window state", mail = "Mail downloads"
    static let categories = [userCaches, browsers, dev, xcode, logs, crash, temp, installers, ios, state, mail]
    /// Categories a scheduled check may read without macOS asking for access to other apps' data.
    static let quiet = categories.filter { $0 != mail && $0 != ios }

    private static let xcodeIDs = ["com.apple.dt.Xcode"]
    static let fixed: [CleanRule] = [
        .init(category: browsers, path: "Library/Caches/Google/Chrome", shape: .whole, why: "Copies of web pages and images. Sign-ins, history and bookmarks are stored elsewhere.", regenerable: true, owners: ["com.google.Chrome"]),
        .init(category: browsers, path: "Library/Caches/Microsoft Edge", shape: .whole, why: "Copies of web pages and images. Sign-ins and history are stored elsewhere.", regenerable: true, owners: ["com.microsoft.edgemac"]),
        .init(category: browsers, path: "Library/Caches/BraveSoftware/Brave-Browser", shape: .whole, why: "Copies of web pages and images. Sign-ins and history are stored elsewhere.", regenerable: true, owners: ["com.brave.Browser"]),
        .init(category: browsers, path: "Library/Caches/Firefox/Profiles", shape: .children, why: "Copies of web pages. The Firefox profile itself is stored elsewhere.", regenerable: true, owners: ["org.mozilla.firefox"]),
        .init(category: browsers, path: "Library/Caches/com.operasoftware.Opera", shape: .whole, why: "Copies of web pages and images.", regenerable: true, owners: ["com.operasoftware.Opera"]),
        .init(category: browsers, path: "Library/Caches/Arc/User Data", shape: .whole, why: "Copies of web pages and images.", regenerable: true, owners: ["company.thebrowser.Browser"]),
        .init(category: browsers, path: "Library/Caches/Vivaldi", shape: .whole, why: "Copies of web pages and images.", regenerable: true, owners: ["com.vivaldi.Vivaldi"]),

        .init(category: dev, path: ".npm/_cacache", shape: .whole, why: "npm downloads packages again when needed.", regenerable: true),
        .init(category: dev, path: "Library/Caches/Yarn", shape: .whole, why: "Yarn downloads packages again when needed.", regenerable: true),
        .init(category: dev, path: ".bun/install/cache", shape: .whole, why: "Bun downloads packages again when needed.", regenerable: true),
        .init(category: dev, path: "Library/pnpm/store", shape: .whole, why: "pnpm downloads packages again when needed.", warning: "Projects share these files, so less space than shown may be freed."),
        .init(category: dev, path: "Library/Caches/pip", shape: .whole, why: "pip downloads packages again when needed.", regenerable: true),
        .init(category: dev, path: ".cache/uv", shape: .whole, why: "uv downloads packages again when needed.", warning: "Environments may share these files, so less space than shown may be freed."),
        .init(category: dev, path: ".cargo/registry/cache", shape: .whole, why: "Cargo downloads crates again when needed.", regenerable: true),
        .init(category: dev, path: ".cargo/registry/src", shape: .whole, why: "Cargo unpacks crates again when needed.", regenerable: true),
        .init(category: dev, path: ".gradle/caches", shape: .whole, why: "Gradle downloads dependencies again; the next build is slower.", regenerable: true, minAge: day, owners: ["com.google.android.studio"]),
        .init(category: dev, path: "Library/Caches/Homebrew", shape: .whole, why: "Downloaded bottles and casks. Installed software is not touched.", regenerable: true),
        .init(category: dev, path: "Library/Caches/CocoaPods", shape: .whole, why: "CocoaPods downloads pods again when needed.", regenerable: true),
        .init(category: dev, path: "Library/Caches/go-build", shape: .whole, why: "Go rebuilds this; the next build is slower.", regenerable: true),
        .init(category: dev, path: "Library/Caches/org.swift.swiftpm", shape: .whole, why: "Swift packages are fetched again when needed.", regenerable: true, owners: xcodeIDs),
        .init(category: dev, path: "Library/Caches/ms-playwright", shape: .whole, why: "Browsers downloaded by Playwright.", warning: "Playwright tests fail until you run “playwright install” again."),

        .init(category: xcode, path: "Library/Developer/Xcode/DerivedData", shape: .children, why: "Build products and indexes. Xcode rebuilds them.", regenerable: true, minAge: day, owners: xcodeIDs),
        .init(category: xcode, path: "Library/Caches/com.apple.dt.Xcode", shape: .whole, why: "Xcode's own downloads cache.", regenerable: true, owners: xcodeIDs),
        .init(category: xcode, path: "Library/Developer/CoreSimulator/Caches", shape: .whole, why: "Simulator start-up caches. Rebuilt at the next simulator start.", regenerable: true, owners: xcodeIDs + ["com.apple.iphonesimulator"]),
        .init(category: xcode, path: "Library/Developer/Xcode/iOS DeviceSupport", shape: .children, why: "Debug symbols, copied again when you connect a device with that version.", minAge: 30 * day, owners: xcodeIDs),
        .init(category: xcode, path: "Library/Developer/Xcode/watchOS DeviceSupport", shape: .children, why: "Debug symbols, copied again when you connect a device with that version.", minAge: 30 * day, owners: xcodeIDs),
        .init(category: xcode, path: "Library/Developer/Xcode/Archives", shape: .children, why: "Archives of apps you built.", minAge: 30 * day, warning: "Cannot be rebuilt. Needed to read crash reports of, or re-export, apps you shipped.", owners: xcodeIDs),

        .init(category: logs, path: "Library/Logs", shape: .children, why: "Old log files. Only useful when looking into a problem.", regenerable: true, minAge: 7 * day),
        .init(category: crash, path: "Library/Logs/DiagnosticReports", shape: .children, why: "Reports about past crashes.", regenerable: true, minAge: 7 * day),
        .init(category: installers, path: "Downloads", shape: .filesWithExtension(["dmg", "pkg", "mpkg", "xip"]), why: "Installer not changed for 30 days.", minAge: 30 * day, warning: "Check that you can download it again."),
        .init(category: installers, path: "Desktop", shape: .filesWithExtension(["dmg", "pkg", "mpkg", "xip"]), why: "Installer not changed for 30 days.", minAge: 30 * day, warning: "Check that you can download it again."),
        .init(category: ios, path: "Library/iTunes/iPhone Software Updates", shape: .filesWithExtension(["ipsw"]), why: "Downloaded iOS update. Downloaded again if you restore through this Mac.", regenerable: true, minAge: day),
        .init(category: ios, path: "Library/iTunes/iPad Software Updates", shape: .filesWithExtension(["ipsw"]), why: "Downloaded iPadOS update. Downloaded again if you restore through this Mac.", regenerable: true, minAge: day),
        .init(category: ios, path: "Library/Application Support/MobileSync/Backup", shape: .children, why: "Backup of an iPhone or iPad.", minAge: 7 * day, warning: "This is a device backup. If it is your only one, its data is lost."),
        .init(category: state, path: "Library/Saved Application State", shape: .children, why: "Lets apps reopen their windows.", minAge: 7 * day, warning: "These apps will not reopen their last windows."),
        .init(category: mail, path: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads", shape: .children, why: "Attachments you opened from Mail. The originals stay in the messages.", minAge: 30 * day, warning: "Changes you made to an opened attachment exist only here.", owners: ["com.apple.mail"]),
    ]

    /// Folders in ~/Library/Caches that other rules or nobody handles.
    static let handledElsewhere: Set<String> = Set(fixed.compactMap { r in
        let p = r.path.split(separator: "/"); return p.count >= 3 && p[0] == "Library" && p[1] == "Caches" ? p[2].lowercased() : nil
    })
    /// Never offered: Apple's caches regenerate badly or hold sync state, the rest may hold secrets or downloads the user wants.
    static let denied: Set<String> = ["cloudkit", "metadata", "geoservices", "familycircle", "passkit", "animoji", "arfilecache", "gamekit", "askpermissiond", "homekit", "icloud",
        "knowledge", "coreduet", "safari", "sharedimagecache", "amsdatamigratortool", "com.skillznologic.bigqol", "bigqol", "temporaryitems", "storedownloadd", "ilifemediabrowser"]
    static let deniedWords = ["1password", "bitwarden", "lastpass", "dashlane", "keepass", "protonpass", "keychain", "authenticator", "password", "wallet", "agilebits", "ledger"]

    static func isDeniedCache(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasPrefix(".") || n == "com.apple" || n.hasPrefix("com.apple.") || n.contains(".com.apple.") || denied.contains(n) || deniedWords.contains { n.contains($0) }
    }
    /// Reverse-DNS names such as `com.vendor.app`.
    static func looksLikeBundleID(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 3 && parts.allSatisfy { p in !p.isEmpty && p.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") } } && parts[0].count <= 10
    }
    static let cacheWarnings: [String: String] = ["com.spotify.client": "May include music downloaded for offline listening."]
}

/// Apps running now, in the forms cache folders are named after.
struct RunningApps: Sendable {
    var ids: Set<String> = [], names: Set<String> = []
    init(ids: Set<String> = [], names: Set<String> = []) { self.ids = Set(ids.map { $0.lowercased() }); self.names = Set(names.map { $0.lowercased() }) }
    static func current() -> RunningApps {
        let a = NSWorkspace.shared.runningApplications
        return RunningApps(ids: Set(a.compactMap(\.bundleIdentifier)),
                           names: Set(a.flatMap { [$0.localizedName, $0.executableURL?.lastPathComponent, $0.bundleURL?.deletingPathExtension().lastPathComponent].compactMap { $0 } }))
    }
    /// A folder belongs to a running app when named after it, its helper (`id.helper`), or its parent app.
    func uses(_ folder: String) -> Bool {
        let f = folder.lowercased()
        if ids.contains(f) || names.contains(f) { return true }
        return ids.contains { f.hasPrefix($0 + ".") || $0.hasPrefix(f + ".") }
    }
}

struct CleanerScanner: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var temp: URL? = FileManager.default.temporaryDirectory
    var now = Date()
    var running = RunningApps()
    var rules = CleanerRules.fixed
    /// Keep-list (PathRules): never listed.
    var excluded: [String] = []
    /// Smaller items are not listed.
    var minBytes: Int64 = 0
    /// Every rule's minimum age is raised to at least this.
    var extraAge: TimeInterval = 0
    /// Tick rebuildable items after a scan. Off: nothing is ticked.
    var preselect = true
    /// Sort by size alone instead of by category.
    var bySize = false

    func scan(_ categories: Set<String>) -> (items: [CareItem], notes: [String]) {
        var out: [CareItem] = [], notes: [String] = []
        for r in rules where categories.contains(r.category) {
            if Task.isCancelled { return ([], []) }
            let root = home.appendingPathComponent(r.path)
            guard let checked = usable(root) else { continue }
            if DiskScan.isBlocked(checked) { notes.append("macOS did not allow reading ~/\(r.path). Full Disk Access is needed for it."); continue }
            if let o = r.owners.first(where: running.uses) { notes.append("Skipped ~/\(r.path): \(o) is running."); continue }
            let targets: [URL]
            switch r.shape {
            case .whole: targets = [root]
            case .children: targets = DiskScan.children(root).filter { !$0.lastPathComponent.hasPrefix(".") }
            case .filesWithExtension(let e): targets = DiskScan.children(root).filter { e.contains($0.pathExtension.lowercased()) }
            }
            for t in targets {
                let n = t.lastPathComponent
                // DiagnosticReports has its own category; folders of running or Apple's own services stay.
                if r.path == "Library/Logs", n == "DiagnosticReports" || n.lowercased().hasPrefix("com.apple.") || running.uses(n) { continue }
                if r.category == CleanerRules.state, running.uses(n.replacingOccurrences(of: ".savedState", with: "")) { continue }
                add(t, r.category, r.why, r.minAge, r.regenerable, r.warning, r.owners.first, &out)
            }
        }
        if categories.contains(CleanerRules.userCaches) { appCaches(&out, &notes) }
        if categories.contains(CleanerRules.temp), let temp { tempFiles(temp, &out) }
        let order = Dictionary(uniqueKeysWithValues: CleanerRules.categories.enumerated().map { ($1, $0) })
        if bySize { out.sort { (-$0.size, $0.id) < (-$1.size, $1.id) } }
        else { out.sort { (order[$0.group] ?? 99, -$0.size, $0.id) < (order[$1.group] ?? 99, -$1.size, $1.id) } }
        return (out, notes)
    }

    /// Foundation may report /private/var as /var: try both spellings.
    static func isExcluded(_ u: URL, _ rules: [String]) -> Bool {
        guard !rules.isEmpty else { return false }
        return PathRules.matches(u.path, rules) || PathRules.matches(u.resolvingSymlinksInPath().path, rules)
    }
    /// A root that is (or is reached through) a symlink could lead anywhere: leave it alone.
    private func usable(_ root: URL) -> URL? {
        guard DiskScan.exists(root) else { return nil }
        let base = home.resolvingSymlinksInPath().path, real = root.resolvingSymlinksInPath().path
        let relative = root.path.dropFirst(home.path.count)
        return real == base + relative ? root : nil
    }
    private func add(_ u: URL, _ group: String, _ why: String, _ minAge: TimeInterval, _ regenerable: Bool, _ warning: String?, _ owner: String?, _ out: inout [CareItem]) {
        guard !DiskScan.isSymlink(u), !Self.isExcluded(u, excluded) else { return }
        let s = DiskScan.summary(u, cancelled: { Task.isCancelled })
        guard s.bytes > 0 || s.unreadable > 0, s.bytes >= minBytes else { return }
        let newest = s.newest ?? DiskScan.modified(u) ?? now
        guard now.timeIntervalSince(newest) >= max(minAge, extraAge) else { return }
        var i = CareItem(url: u, group: group, why: why, size: s.bytes, modified: newest, preselected: preselect && regenerable && warning == nil && s.unreadable == 0, warning: warning, owner: owner)
        i.note(s); out.append(i)
    }
    private func appCaches(_ out: inout [CareItem], _ notes: inout [String]) {
        guard let root = usable(home.appendingPathComponent("Library/Caches")) else { return }
        if DiskScan.isBlocked(root) { notes.append("macOS did not allow reading ~/Library/Caches."); return }
        for u in DiskScan.children(root) where !Task.isCancelled {
            let n = u.lastPathComponent
            guard DiskScan.isDirectory(u), !CleanerRules.isDeniedCache(n), !CleanerRules.handledElsewhere.contains(n.lowercased()), !running.uses(n) else { continue }
            let known = CleanerRules.looksLikeBundleID(n)
            add(u, CleanerRules.userCaches, known ? "Cache of an app that is not running. The app rebuilds it." : "Cache folder, but the app it belongs to could not be identified.",
                CleanerRules.day, known, CleanerRules.cacheWarnings[n.lowercased()], known ? n : nil, &out)
        }
    }
    private func tempFiles(_ root: URL, _ out: inout [CareItem]) {
        for u in DiskScan.children(root) where !Task.isCancelled {
            let n = u.lastPathComponent
            guard !n.hasPrefix("com.apple."), !n.hasPrefix("."), n != "TemporaryItems", !running.uses(n) else { continue }
            add(u, CleanerRules.temp, "Temporary file not touched for a week. macOS also clears these by itself.", 7 * CleanerRules.day, false, nil, nil, &out)
        }
    }

    /// Right before trashing: the app may have been opened, or the folder used, since the scan.
    static func recheck(_ items: [CareItem], running: RunningApps) -> (ok: [CareItem], dropped: [String]) {
        var ok: [CareItem] = [], dropped: [String] = []
        for i in items {
            if let o = i.owner, running.uses(o) { dropped.append("Kept \(i.url.lastPathComponent): \(o) is running now."); continue }
            if DiskScan.isSymlink(i.url) { dropped.append("Kept \(i.url.lastPathComponent): it is now a link."); continue }
            if let m = i.modified, let n = DiskScan.summary(i.url).newest, n > m.addingTimeInterval(1) { dropped.append("Kept \(i.url.lastPathComponent): it was used since the scan."); continue }
            ok.append(i)
        }
        return (ok, dropped)
    }
}

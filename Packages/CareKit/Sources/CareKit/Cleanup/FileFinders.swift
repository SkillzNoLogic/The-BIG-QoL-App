import SwiftUI
import CryptoKit
import QoLCore

/// Walks user folders for ordinary files. Libraries, packages, hidden files and ~/Library are never entered.
enum UserFiles {
    struct Entry: Sendable, Hashable { let path: String; let bytes: Int64; let length: Int64; let modified: Date; let accessed: Date; let inode: UInt64; let device: Int32 }
    static let skippedFolders: Set<String> = ["node_modules", "venv", "__pycache__", "DerivedData", "Pods"]
    /// Every group `kind(_:)` can return, in display order.
    static let kinds = ["Videos", "Archives", "Installers and disk images", "Images", "Audio", "Documents", "Other"]
    /// `hidden` also enters hidden folders and lists hidden files (never the Trash). `excluded` uses PathRules.
    static func walk(_ roots: [URL], home: URL = FileManager.default.homeDirectoryForCurrentUser, hidden: Bool = false, excluded: [String] = [], _ visit: (Entry) -> Void) {
        let library = home.appendingPathComponent("Library").path
        for r in roots {
            DiskScan.walk(r.path) { e, info in
                if Task.isCancelled { return false }
                let path = DiskScan.path(e), name = (path as NSString).lastPathComponent
                if info == FTS_D {
                    let top = e.pointee.fts_level == 0
                    if !top, (name.hasPrefix(".") && (!hidden || name == ".Trash" || name == ".Trashes")) || DiskScan.packageExtensions.contains((name as NSString).pathExtension.lowercased()) || skippedFolders.contains(name) || path == library || PathRules.matches(path, excluded, home: home.path) { DiskScan.skip(e) }
                    return true
                }
                guard info == FTS_F, hidden || !name.hasPrefix("."), name != ".DS_Store", !PathRules.matches(path, excluded, home: home.path) else { return true }
                let s = e.pointee.fts_statp.pointee
                visit(Entry(path: DiskScan.path(e), bytes: Int64(s.st_blocks) * 512, length: Int64(s.st_size), modified: Date(timeIntervalSince1970: TimeInterval(s.st_mtimespec.tv_sec)),
                            accessed: Date(timeIntervalSince1970: TimeInterval(s.st_atimespec.tv_sec)), inode: s.st_ino, device: s.st_dev))
                return true
            }
        }
    }
    /// Which date tells whether a file is old.
    enum DateBasis: String, Codable, CaseIterable, Identifiable, Sendable {
        case used = "Last opened or changed", modified = "Last changed", opened = "Last opened"
        var id: String { rawValue }
        func date(_ f: Entry) -> Date { switch self { case .used: max(f.modified, f.accessed); case .modified: f.modified; case .opened: f.accessed } }
    }
    enum Grouping: String, Codable, CaseIterable, Identifiable, Sendable { case kind = "Kind", folder = "Folder"; var id: String { rawValue } }
    /// `kinds`: groups from `kind(_:)` to include, nil for all.
    static func largeFiles(_ roots: [URL], minBytes: Int64, olderThan: TimeInterval, now: Date = Date(), limit: Int = 500, kinds: Set<String>? = nil, excluded: [String] = [],
                           basis: DateBasis = .used, hidden: Bool = false, grouping: Grouping = .kind, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [CareItem] {
        var out: [CareItem] = []
        walk(roots, home: home, hidden: hidden, excluded: excluded) { f in
            let used = basis.date(f), k = kind(f.path)
            guard f.bytes >= minBytes, now.timeIntervalSince(used) >= olderThan, kinds?.contains(k) ?? true else { return }
            let group = grouping == .kind ? k : ((f.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
            out.append(CareItem(url: URL(fileURLWithPath: f.path), group: group, why: "\(basis.rawValue) \(used.formatted(date: .abbreviated, time: .omitted)).", size: f.bytes, modified: f.modified))
        }
        return Array(out.sorted { $0.size > $1.size }.prefix(max(1, limit)))
    }
    static func kind(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "mov", "mp4", "mkv", "avi", "m4v", "webm": "Videos"
        case "zip", "rar", "7z", "gz", "tar", "bz2", "xz", "tgz": "Archives"
        case "dmg", "pkg", "iso", "xip", "ipsw", "img": "Installers and disk images"
        case "jpg", "jpeg", "png", "heic", "tiff", "psd", "raw", "dng", "cr2", "nef", "gif", "svg": "Images"
        case "mp3", "wav", "aiff", "flac", "m4a": "Audio"
        case "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx", "txt", "csv": "Documents"
        default: "Other"
        }
    }
}

struct FolderPicker: View {
    @Binding var paths: [String]
    var body: some View {
        ForEach(paths, id: \.self) { p in
            HStack { RemoveButton(p) { Motion.animate { paths.removeAll { $0 == p } } }; IconTile("folder.fill", color: .blue, size: 20); Text((p as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(p); Spacer() }.streamIn()
        }
        if paths.isEmpty { HelpText("Add at least one folder to search.") }
        Button("Add Folder…", systemImage: "folder.badge.plus") { if let u = pickFolder() { if !paths.contains(u.path) { Motion.animate { paths.append(u.path) } } } }
    }
}
@MainActor func pickFolder(start: URL? = nil) -> URL? {
    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.prompt = "Choose"; p.directoryURL = start
    NSApp.activate(); return p.runModal() == .OK ? p.url : nil
}

@MainActor final class LargeFiles: Feature {
    @Setting("large-files.folders") var folders: [String] = [NSHomeDirectory()]
    @Setting("large-files.megabytes") var megabytes = 100.0
    @Setting("large-files.days") var days = 0.0
    @Setting("large-files.limit") var limit = 500.0
    @Setting("large-files.kinds") var kinds: [String] = UserFiles.kinds
    @Setting("large-files.excluded") var excluded: [String] = []
    @Setting("large-files.date-basis") var basis: UserFiles.DateBasis = .used
    @Setting("large-files.hidden") var hidden = false
    @Setting("large-files.group-by") var grouping: UserFiles.Grouping = .kind
    let review = ReviewModel()
    private let window = CareWindow()
    init() {
        super.init(FeatureInfo(id: "large-files", title: "Large and Old Files", summary: "Lists your biggest files, and those you have not opened for a long time.", icon: "doc.badge.ellipsis", category: .cleanup,
            risk: .caution, keywords: ["big files", "disk space", "old files"], limitations: "Photo, music and video libraries, apps, hidden files and ~/Library are left out. Files kept only in iCloud take no space here and are not listed. macOS may ask for access to Desktop, Documents and Downloads."))
    }
    override func stop() { review.reset(); window.close() }
    func scan() {
        let roots = folders.map { URL(fileURLWithPath: $0) }, m = Int64(megabytes) * 1_000_000, d = days * 86_400
        let l = Int(limit), k: Set<String>? = Set(kinds) == Set(UserFiles.kinds) ? nil : Set(kinds), x = excluded, b = basis, h = hidden, g = grouping
        review.scan("Measuring files…") { (UserFiles.largeFiles(roots, minBytes: m, olderThan: d, limit: l, kinds: k, excluded: x, basis: b, hidden: h, grouping: g), []) }
    }
    override var settingsView: AnyView? { AnyView(LargeFilesView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "large-files.scan", title: "Find Large Files", icon: "doc.badge.ellipsis") { [weak self] in
        guard let self else { return }; self.window.show("Large and Old Files") { LargeFilesView(f: self) }; self.scan() }] }
}
struct LargeFilesView: View {
    @ObservedObject var f: LargeFiles
    @ObservedObject private var review: ReviewModel
    init(f: LargeFiles) { self.f = f; review = f.review }
    var body: some View {
        MainActionCard(review.scanned ? "Search again" : "Find big and forgotten files",
                       detail: "Files of at least \(Int(f.megabytes)) MB\(f.days < 1 ? "" : " not used for \(Int(f.days)) days"). Nothing is ticked for you.",
                       symbol: "doc.badge.ellipsis", color: .orange, busy: review.isScanning) {
            Button("Search", systemImage: "magnifyingglass") { f.scan() }.primaryAction().disabled(review.busy != nil || f.folders.isEmpty || f.kinds.isEmpty || !f.isRunning)
        }
        SettingsGroup("Files") { ReviewList(model: f.review, empty: "No files match.", confirmTitle: "Move these files to the Trash?", maxHeight: 420) }
        SettingsGroup("Search") {
            FolderPicker(paths: $f.folders)
            SliderRow("At least", value: $f.megabytes, in: 10...2000) { "\(Int($0)) MB" }
            SliderRow("Not used for", value: $f.days, in: 0...730) { $0 < 1 ? "any" : "\(Int($0)) d" }
            SettingsRow("Judge age by", detail: "macOS does not always record when a file was opened; “last opened or changed” is the safest.") { Picker("Judge age by", selection: $f.basis) { ForEach(UserFiles.DateBasis.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
        }
        SettingsGroup("Kinds of files") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading) {
                ForEach(UserFiles.kinds, id: \.self) { k in KindToggle(title: k, isOn: Binding(get: { f.kinds.contains(k) }, set: { on in f.kinds = UserFiles.kinds.filter { $0 == k ? on : f.kinds.contains($0) } })) }
            }
        }
        SettingsGroup("Leave out", footer: "A path such as ~/Movies/Projects skips that folder; a pattern such as *.vmdk or Backups is matched against names. Photo, music and video libraries, apps and ~/Library are always left out.") {
            ListEditor(items: $f.excluded, placeholder: "Path or pattern", folders: true)
            SettingsRow("Include hidden files", detail: "Files and folders whose names start with a dot. The Trash is never included.") { Toggle("Include hidden files", isOn: $f.hidden).toggleStyle(.switch) }
        }
        SettingsGroup("Display") {
            SettingsRow("Group results by") { GlassTabs(selection: $f.grouping, items: UserFiles.Grouping.allCases.map { ($0, $0.rawValue, nil) }) }
            SliderRow("Show at most", value: $f.limit, in: 50...2000) { "\(Int($0)) files" }
        }
    }
}

// MARK: - Duplicates

enum Duplicates {
    struct Group: Sendable { let hash: String; let files: [UserFiles.Entry] }

    /// Which copy of a group stays: it is listed first and left unticked by “Tick All but…”.
    enum Keep: String, Codable, CaseIterable, Identifiable, Sendable {
        case oldest = "Oldest", newest = "Newest", shortestPath = "Shortest path"
        var id: String { rawValue }
        func order(_ f: [UserFiles.Entry]) -> [UserFiles.Entry] {
            switch self {
            case .oldest: f.sorted { ($0.modified, $0.path) < ($1.modified, $1.path) }
            case .newest: f.sorted { ($0.modified, $1.path) > ($1.modified, $0.path) }
            case .shortestPath: f.sorted { ($0.path.count, $0.path) < ($1.path.count, $1.path) }
            }
        }
    }
    /// size → first and last 64 KB → whole file. Hard links to one file count as one. `maxBytes` 0: no upper limit. `kinds` nil: all.
    static func find(_ roots: [URL], minBytes: Int64, maxBytes: Int64 = 0, kinds: Set<String>? = nil, excluded: [String] = [], hidden: Bool = false, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Group] {
        var bySize: [Int64: [UserFiles.Entry]] = [:], paths = Set<String>()
        UserFiles.walk(roots, home: home, hidden: hidden, excluded: excluded) { f in
            if f.length >= minBytes, maxBytes <= 0 || f.length <= maxBytes, f.bytes > 0, kinds?.contains(UserFiles.kind(f.path)) ?? true, paths.insert(f.path).inserted { bySize[f.length, default: []].append(f) }
        }
        var out: [Group] = []
        for (_, files) in bySize where files.count > 1 {
            var ids = Set<String>()
            let distinct = files.sorted { $0.path < $1.path }.filter { ids.insert("\($0.device)/\($0.inode)").inserted }
            guard distinct.count > 1 else { continue }
            for part in split(distinct, by: quickHash) { for g in split(part, by: { fullHash($0) }) { out.append(Group(hash: fullKey(g[0]), files: g.sorted { $0.modified < $1.modified })) } }
            if Task.isCancelled { return [] }
        }
        return out.sorted { $0.files[0].bytes * Int64($0.files.count - 1) > $1.files[0].bytes * Int64($1.files.count - 1) }
    }
    private static func fullKey(_ e: UserFiles.Entry) -> String { "\(e.device)-\(e.inode)" }
    private static func split(_ f: [UserFiles.Entry], by key: (String) -> String?) -> [[UserFiles.Entry]] {
        var m: [String: [UserFiles.Entry]] = [:]
        for e in f { if Task.isCancelled { return [] }; if let k = key(e.path) { m[k, default: []].append(e) } } // unreadable files drop out
        return m.values.filter { $0.count > 1 }
    }
    static func quickHash(_ path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var s = SHA256()
        guard let a = try? h.read(upToCount: 65_536), let end = try? h.seekToEnd() else { return nil }
        s.update(data: a)
        if end > 131_072 { guard (try? h.seek(toOffset: end - 65_536)) != nil, let b = try? h.read(upToCount: 65_536) else { return nil }; s.update(data: b) }
        return hex(s.finalize())
    }
    static func fullHash(_ path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var s = SHA256()
        while true {
            if Task.isCancelled { return nil }
            guard let more = autoreleasepool(invoking: { () -> Bool? in guard let d = try? h.read(upToCount: 1 << 20) ?? Data() else { return nil }; s.update(data: d); return !d.isEmpty }) else { return nil }
            if !more { break }
        }
        return hex(s.finalize())
    }
    static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }

    /// Bytes that deleting this one file would give back: less than its size when it shares blocks with an APFS clone. nil when unknown.
    static func privateSize(_ path: String) -> Int64? {
        var l = attrlist(); l.bitmapcount = u_short(ATTR_BIT_MAP_COUNT); l.forkattr = attrgroup_t(0x8) // ATTR_CMNEXT_PRIVATESIZE
        var buf = [UInt8](repeating: 0, count: 16)
        guard getattrlist(path, &l, &buf, buf.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) >= 12 ? $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) : nil }
    }
    /// The kept copy comes first. `autoTick` ticks every other copy; the move still asks first and recheck keeps one.
    static func items(_ groups: [Group], keep: Keep = .oldest, autoTick: Bool = false) -> [CareItem] {
        groups.enumerated().flatMap { n, g -> [CareItem] in
            let files = keep.order(g.files)
            let title = "\(n + 1). \((files[0].path as NSString).lastPathComponent) · \(files.count) copies"
            return files.enumerated().map { i, f in
                let frees = privateSize(f.path) ?? f.bytes
                return CareItem(url: URL(fileURLWithPath: f.path), group: title, why: (i == 0 ? "\(keep == .shortestPath ? "Copy with the shortest path" : keep.rawValue + " copy"), kept. " : "Identical copy. ") + (frees < f.bytes / 2 ? "Shares its storage with another copy, so removing it frees only \(frees.fileSize)." : "Same contents, checked byte for byte."),
                                size: min(frees, f.bytes), modified: f.modified, preselected: autoTick && i > 0)
            }
        }
    }
    /// Keeps at least one verified copy of every group, whatever was ticked.
    static func recheck(_ chosen: [CareItem], groups: [String: [String]]) -> (ok: [CareItem], dropped: [String]) {
        var ok: [CareItem] = [], dropped: [String] = []
        for (g, items) in Dictionary(grouping: chosen, by: \.group) {
            let picked = Set(items.map(\.id)), kept = (groups[g] ?? []).filter { !picked.contains($0) }
            // The kept copy must still be there and still be the same.
            guard let k = kept.lazy.compactMap({ p in fullHash(p).map { (p, $0) } }).first else {
                dropped.append("Kept all of “\(g)”: no other copy would be left."); continue
            }
            for i in items {
                var a = stat(), b = stat()
                if lstat(i.id, &a) == 0, lstat(k.0, &b) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev { dropped.append("Kept \(i.url.lastPathComponent): it is the same file as the kept copy."); continue }
                if fullHash(i.id) == k.1 { ok.append(i) } else { dropped.append("Kept \(i.url.lastPathComponent): it changed since the scan.") }
            }
        }
        return (ok, dropped)
    }
}

@MainActor final class DuplicateFinder: Feature {
    @Setting("duplicate-finder.folders") var folders: [String] = [NSHomeDirectory() + "/Downloads"]
    @Setting("duplicate-finder.megabytes") var megabytes = 1.0
    @Setting("duplicate-finder.max-megabytes") var maxMegabytes = 0.0
    @Setting("duplicate-finder.excluded") var excluded: [String] = []
    @Setting("duplicate-finder.kinds") var kinds: [String] = UserFiles.kinds
    @Setting("duplicate-finder.keep") var keep: Duplicates.Keep = .oldest
    @Setting("duplicate-finder.hidden") var hidden = false
    @Setting("duplicate-finder.auto-tick") var autoTick = false
    let review = ReviewModel()
    private let window = CareWindow()
    private final class Members: @unchecked Sendable { let lock = NSLock(); private var v: [String: [String]] = [:]; var value: [String: [String]] { get { lock.withLock { v } } set { lock.withLock { v = newValue } } } }
    private let members = Members()
    init() {
        super.init(FeatureInfo(id: "duplicate-finder", title: "Duplicate Finder", summary: "Finds files with identical contents. At least one copy is always kept.", icon: "doc.on.doc", category: .cleanup, risk: .caution, keywords: ["duplicates", "same files", "copies"],
            limitations: "Compares whole files: similar photos are not duplicates. Copies made by Finder on the same disk share storage, so removing them frees little; the list shows the real amount."))
        let m = members
        review.recheck = { Duplicates.recheck($0, groups: m.value) }
    }
    override func stop() { review.reset(); window.close(); members.value = [:] }
    func scan() {
        let roots = folders.map { URL(fileURLWithPath: $0) }, b = Int64(max(0.1, megabytes) * 1_000_000), m = members
        let top = Int64(max(0, maxMegabytes) * 1_000_000), k: Set<String>? = Set(kinds) == Set(UserFiles.kinds) ? nil : Set(kinds), x = excluded, h = hidden, keep = keep, tick = autoTick
        review.scan("Comparing files…") {
            let i = Duplicates.items(Duplicates.find(roots, minBytes: b, maxBytes: top, kinds: k, excluded: x, hidden: h), keep: keep, autoTick: tick)
            m.value = Dictionary(grouping: i, by: \.group).mapValues { $0.map(\.id) }
            return (i, [])
        }
    }
    func selectExtras() { review.selected = Set(review.groups.flatMap { $0.items.dropFirst() }.map(\.id)) }
    override var settingsView: AnyView? { AnyView(DuplicatesView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "duplicate-finder.open", title: "Find Duplicate Files", icon: "doc.on.doc") { [weak self] in
        guard let self else { return }; self.window.show("Duplicate Finder") { DuplicatesView(f: self) } }] }
}
struct DuplicatesView: View {
    @ObservedObject var f: DuplicateFinder
    @ObservedObject private var review: ReviewModel
    init(f: DuplicateFinder) { self.f = f; review = f.review }
    var body: some View {
        MainActionCard(review.scanned ? "Search again" : "Find identical files",
                       detail: "Compares whole files. At least one copy of every group is always kept.",
                       symbol: "doc.on.doc", color: .teal, busy: review.isScanning) {
            Button("Search", systemImage: "magnifyingglass") { f.scan() }.primaryAction().disabled(review.busy != nil || f.folders.isEmpty || f.kinds.isEmpty || !f.isRunning)
        }
        SettingsGroup("Duplicates") {
            if !review.items.isEmpty {
                HStack { HelpText(f.autoTick ? "Every copy but the kept one is ticked." : "Nothing is ticked until you choose."); Spacer(); Button("Tick All but the \(f.keep == .shortestPath ? "Shortest Path" : f.keep.rawValue)", systemImage: "checklist") { Motion.animate { f.selectExtras() } } }.streamIn()
            }
            ReviewList(model: review, empty: "No duplicates found.", confirmTitle: "Move these duplicates to the Trash?", maxHeight: 420)
        }
        SettingsGroup("Search") {
            FolderPicker(paths: $f.folders)
            SliderRow("Ignore files under", value: $f.megabytes, in: 0.1...100) { String(format: "%.1f MB", $0) }
            SliderRow("Ignore files over", value: $f.maxMegabytes, in: 0...10_000) { $0 < 1 ? "no limit" : "\(Int($0)) MB" }
        }
        SettingsGroup("Which copy to keep", footer: "At least one copy of every group is always kept, and checked again right before anything moves.") {
            SettingsRow("Keep", detail: "Listed first in each group and left unticked by “Tick All but…”.") { GlassTabs(selection: $f.keep, items: Duplicates.Keep.allCases.map { ($0, $0.rawValue, nil) }) }
            SettingsRow("Tick the other copies after a search", detail: "You still review the list and confirm before anything moves.") { Toggle("Tick the other copies after a search", isOn: $f.autoTick).toggleStyle(.switch) }
        }
        SettingsGroup("Kinds of files") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading) {
                ForEach(UserFiles.kinds, id: \.self) { k in KindToggle(title: k, isOn: Binding(get: { f.kinds.contains(k) }, set: { on in f.kinds = UserFiles.kinds.filter { $0 == k ? on : f.kinds.contains($0) } })) }
            }
        }
        SettingsGroup("Leave out", footer: "A path such as ~/Music/Masters skips that folder; a pattern such as *.sketch or Backups is matched against names.") {
            ListEditor(items: $f.excluded, placeholder: "Path or pattern", folders: true)
            SettingsRow("Include hidden files", detail: "Files and folders whose names start with a dot. The Trash is never included.") { Toggle("Include hidden files", isOn: $f.hidden).toggleStyle(.switch) }
        }
    }
}

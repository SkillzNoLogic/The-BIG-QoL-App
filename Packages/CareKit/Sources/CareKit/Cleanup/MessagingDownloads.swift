import SwiftUI
import Darwin
import QoLCore

enum MessagingApp: String, CaseIterable, Codable, Identifiable, Sendable {
    case whatsapp, telegram, signal, slack, discord, messages, wechat
    var id: String { rawValue }
    var title: String {
        switch self {
        case .whatsapp: "WhatsApp"; case .telegram: "Telegram"; case .signal: "Signal"; case .slack: "Slack"
        case .discord: "Discord"; case .messages: "Messages"; case .wechat: "WeChat"
        }
    }
    /// The app names macOS writes into the quarantine mark of files these apps save (see `xattr -p com.apple.quarantine`).
    var agents: Set<String> {
        switch self {
        case .whatsapp: ["WhatsApp"]
        case .telegram: ["Telegram", "Telegram Desktop"]
        case .signal: ["Signal"]
        case .slack: ["Slack"]
        case .discord: ["Discord", "Discord PTB", "Discord Canary"]
        case .messages: ["Messages"]
        case .wechat: ["WeChat", "微信"]
        }
    }
    /// Bundle ids that must not be running while their own storage is changed.
    var bundleIDs: [String] {
        switch self {
        case .whatsapp: ["net.whatsapp.WhatsApp", "desktop.WhatsApp"]
        case .telegram: ["ru.keepcoder.Telegram", "org.telegram.desktop"]
        case .signal: ["org.whispersystems.signal-desktop"]
        case .slack: ["com.tinyspeck.slackmacgap"]
        case .discord: ["com.hnc.Discord"]
        case .messages: ["com.apple.MobileSMS"]
        case .wechat: ["com.tencent.xinWeChat"]
        }
    }
    static func forAgent(_ a: String) -> MessagingApp? { allCases.first { $0.agents.contains(a) } }
}

enum FileKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case image, video, audio, document, archive, other
    var id: String { rawValue }
    var title: String { switch self { case .image: "Images"; case .video: "Video"; case .audio: "Audio"; case .document: "Documents"; case .archive: "Archives"; case .other: "Other" } }
    static func of(extension e: String) -> FileKind? {
        switch e.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp", "svg", "thumb": .image
        case "mp4", "mov", "m4v", "webm", "mkv", "avi", "3gp": .video
        case "mp3", "m4a", "aac", "wav", "ogg", "opus", "oga", "flac", "aiff", "amr", "caf": .audio
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf", "md", "csv", "odt", "ods", "epub": .document
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "pkg", "iso": .archive
        case "": nil
        default: .other
        }
    }
    /// For files without an extension (Telegram keeps its media like that): the first bytes say what it is.
    static func sniff(_ d: Data) -> FileKind {
        let b = [UInt8](d.prefix(12))
        func at(_ i: Int, _ s: String) -> Bool { let x = Array(s.utf8); return b.count >= i + x.count && Array(b[i..<(i + x.count)]) == x }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) || b.starts(with: [0x89, 0x50, 0x4E, 0x47]) || at(0, "GIF8") || (at(0, "RIFF") && at(8, "WEBP")) || at(4, "ftypheic") || at(4, "ftypmif1") { return .image }
        if at(4, "ftyp") || b.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return .video }
        if at(0, "OggS") || at(0, "ID3") || at(0, "#!AMR") || (at(0, "RIFF") && at(8, "WAVE")) { return .audio }
        if at(0, "%PDF") { return .document }
        if b.starts(with: [0x50, 0x4B, 0x03, 0x04]) || b.starts(with: [0x1F, 0x8B]) || at(0, "Rar!") || b.starts(with: [0x37, 0x7A, 0xBC, 0xAF]) { return .archive }
        return .other
    }
}

/// Where an app keeps what it received. `pattern` is relative to the home folder; `*` matches one folder name.
struct MessagingLocation: Sendable, Equatable {
    let app: MessagingApp, pattern: String
    /// nil: files may be moved. Otherwise why this app is only measured.
    var readOnly: String? = nil
    var note: String
    /// Shown as a warning on every file from here.
    var warning: String? = nil

    static let all: [MessagingLocation] = [
        .init(app: .whatsapp, pattern: "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media", note: "Media WhatsApp downloaded into chats", warning: "WhatsApp shows the message without the file afterwards; it may download it again while the sender's copy is still on its servers."),
        .init(app: .telegram, pattern: "Library/Group Containers/*.ru.keepcoder.Telegram/*/account-*/postbox/media", note: "Telegram's media cache", warning: "Telegram downloads it again when you open the chat. Telegram › Settings › Data and Storage can also limit this cache."),
        .init(app: .telegram, pattern: "Downloads/Telegram Desktop", note: "Saved by Telegram Desktop"),
        .init(app: .telegram, pattern: "Library/Containers/org.telegram.desktop/Data/Downloads/Telegram Desktop", note: "Saved by Telegram Desktop (App Store)"),
        .init(app: .signal, pattern: "Library/Application Support/Signal/attachments.noindex", readOnly: "Signal keeps attachments in its own format and links them from its database: moving them would break your chats. Delete messages in Signal to free this space.", note: "Signal's attachments"),
        .init(app: .messages, pattern: "Library/Messages/Attachments", readOnly: "Messages links these from its database, and macOS protects the folder. Use Messages › Settings › General › Keep messages, or System Settings › General › Storage › Messages.", note: "Messages attachments"),
        .init(app: .wechat, pattern: "Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/*/*/Message/MessageTemp", note: "Files, images and video WeChat received", warning: "WeChat shows these as expired afterwards."),
        .init(app: .wechat, pattern: "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/*/msg", note: "Files, images and video WeChat received", warning: "WeChat shows these as expired afterwards."),
    ]
    /// Slack and Discord keep no folder of their own: what you save from them goes to Downloads and is found by its quarantine mark.
    static let markedFolders = ["Downloads", "Desktop"]
}

struct MessagingFile: Identifiable, Hashable, Sendable {
    let url: URL, app: MessagingApp, kind: FileKind, size: Int64, date: Date
    var note: String, warning: String? = nil
    /// In the app's own storage rather than a folder of the user's.
    var insideApp = false
    var id: String { url.path }
}
/// A folder that exists but could not be listed, or whose files are only measured.
struct MessagingFolder: Identifiable, Hashable, Sendable {
    let app: MessagingApp, url: URL
    var bytes: Int64 = 0, files = 0
    var blocked = false
    var readOnly: String?
    var id: String { url.path }
}

enum MessagingScan {
    struct Result: Sendable { var files: [MessagingFile] = []; var folders: [MessagingFolder] = [] }

    /// Expands `*` in a relative pattern against what exists under `home`. Blocked folders are returned too, so that they can be explained.
    static func expand(_ pattern: String, home: URL) -> [URL] {
        var current = [home]
        for part in pattern.split(separator: "/").map(String.init) {
            if part.contains("*") {
                current = current.flatMap { dir in DiskScan.children(dir).filter { fnmatch(part, $0.lastPathComponent, 0) == 0 && DiskScan.isDirectory($0) } }
                    .sorted { $0.path < $1.path }
            } else {
                current = current.map { $0.appendingPathComponent(part) }.filter { DiskScan.isDirectory($0) }
            }
            if current.isEmpty { break }
        }
        return current
    }

    /// `0083;6add957e;WhatsApp;UUID` → agent name and date.
    static func quarantine(_ s: String) -> (agent: String, date: Date?)? {
        let f = s.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 3, !f[2].isEmpty else { return nil }
        return (f[2], UInt64(f[1], radix: 16).map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }
    static func quarantineString(_ path: String) -> String? {
        let n = getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        guard n > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        guard getxattr(path, "com.apple.quarantine", &buf, n, 0, XATTR_NOFOLLOW) == n else { return nil }
        return String(decoding: buf, as: UTF8.self)
    }

    static func info(_ u: URL) -> (size: Int64, date: Date, regular: Bool)? {
        guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]) else { return nil }
        // The newer of the two dates: a downloaded file can carry the sender's old date.
        let d = [v.contentModificationDate, v.creationDate].compactMap { $0 }.max() ?? Date()
        return (Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0), d, v.isRegularFile == true)
    }
    static func kind(_ u: URL) -> FileKind {
        if let k = FileKind.of(extension: u.pathExtension) { return k }
        guard let h = FileHandle(forReadingAtPath: u.path) else { return .other }
        defer { try? h.close() }
        return FileKind.sniff((try? h.read(upToCount: 16)) ?? Data())
    }
    /// Unfinished downloads and the apps' own bookkeeping files are never offered.
    static func skip(_ u: URL) -> Bool {
        let n = u.lastPathComponent
        return n.hasPrefix(".") || n.hasSuffix("_partial") || n.hasSuffix("_partial.meta") || Tidy.partial.contains(u.pathExtension.lowercased()) || ["ds_store", "plist", "sqlite", "db", "sqlite-wal", "sqlite-shm", "meta"].contains(u.pathExtension.lowercased())
    }

    /// `quiet` leaves out other apps' storage, where macOS may ask the user for permission (for checks nobody clicked).
    /// `marked`: also look in Downloads and on the Desktop for files carrying a messaging app's download mark.
    static func scan(home: URL, apps: Set<MessagingApp> = Set(MessagingApp.allCases), quiet: Bool = false, marked: Bool = true, cancelled: () -> Bool = { false }) -> Result {
        var r = Result(), seen = Set<String>(), roots: [String] = []
        for loc in MessagingLocation.all where apps.contains(loc.app) && !(quiet && loc.pattern.hasPrefix("Library/")) {
            for dir in expand(loc.pattern, home: home) {
                if cancelled() { return r }
                roots.append(dir.path)
                if DiskScan.isBlocked(dir) { r.folders.append(MessagingFolder(app: loc.app, url: dir, blocked: true, readOnly: loc.readOnly)); continue }
                if let ro = loc.readOnly {
                    let s = DiskScan.summary(dir, cancelled: cancelled)
                    r.folders.append(MessagingFolder(app: loc.app, url: dir, bytes: s.bytes, files: s.files, blocked: s.unreadable > 0 && s.files == 0, readOnly: ro)); continue
                }
                var blocked = 0
                DiskScan.walk(dir.path) { e, i in
                    if cancelled() { return false }
                    let p = DiskScan.path(e), u = URL(fileURLWithPath: p)
                    switch i {
                    case FTS_D: if p != dir.path, u.lastPathComponent.hasPrefix(".") || DiskScan.packageExtensions.contains(u.pathExtension.lowercased()) { DiskScan.skip(e) }
                    case FTS_DNR, FTS_ERR, FTS_NS: blocked += 1
                    case FTS_F:
                        guard !skip(u), seen.insert(p).inserted, let f = info(u), f.regular else { break }
                        r.files.append(MessagingFile(url: u, app: loc.app, kind: kind(u), size: f.size, date: f.date, note: loc.note, warning: loc.warning, insideApp: loc.pattern.hasPrefix("Library/")))
                    default: break
                    }
                    return true
                }
                if blocked > 0 { r.folders.append(MessagingFolder(app: loc.app, url: dir, blocked: true)) }
            }
        }
        // Files saved from these apps into Downloads or onto the Desktop, by their quarantine mark.
        for folder in marked ? MessagingLocation.markedFolders : [] {
            let dir = home.appendingPathComponent(folder)
            guard DiskScan.isDirectory(dir) else { continue }
            if DiskScan.isBlocked(dir) { continue }
            DiskScan.walk(dir.path) { e, i in
                if cancelled() { return false }
                let p = DiskScan.path(e), u = URL(fileURLWithPath: p)
                if i == FTS_D {
                    if roots.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) || (p != dir.path && (u.lastPathComponent.hasPrefix(".") || DiskScan.packageExtensions.contains(u.pathExtension.lowercased()) || e.pointee.fts_level > 2)) { DiskScan.skip(e) }
                    return true
                }
                guard i == FTS_F, !skip(u), let q = quarantineString(p).flatMap(quarantine), let app = MessagingApp.forAgent(q.agent), apps.contains(app),
                      seen.insert(p).inserted, let f = info(u), f.regular else { return true }
                r.files.append(MessagingFile(url: u, app: app, kind: kind(u), size: f.size, date: f.date, note: "Saved from \(app.title) to \(folder)"))
                return true
            }
        }
        return r
    }
}

/// Which files a view or a retention rule picks. Pure.
struct MessagingFilter: Codable, Equatable, Sendable {
    var apps: Set<MessagingApp> = Set(MessagingApp.allCases)
    var kinds: Set<FileKind> = Set(FileKind.allCases)
    /// Only files at least this many days old. 0 shows everything.
    var olderThanDays = 0
    var minBytes: Int64 = 0
    func matches(_ f: MessagingFile, now: Date) -> Bool {
        apps.contains(f.app) && kinds.contains(f.kind) && f.size >= minBytes && (olderThanDays <= 0 || now.timeIntervalSince(f.date) >= Double(olderThanDays) * 86_400)
    }
    func apply(_ files: [MessagingFile], now: Date = Date()) -> [MessagingFile] { files.filter { matches($0, now: now) } }
    enum Sort: String, Codable, CaseIterable, Identifiable, Sendable { case size = "Size", date = "Date", name = "Name"; var id: String { rawValue } }
    /// Biggest first, newest first, or by name.
    static func sorted(_ files: [MessagingFile], by s: Sort) -> [MessagingFile] {
        switch s {
        case .size: files.sorted { $0.size == $1.size ? $0.id < $1.id : $0.size > $1.size }
        case .date: files.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
        case .name: files.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        }
    }
    /// What the reminder reports: files of the rule at least `days` old, outside the keep-list, when together they reach `minTotal`.
    static func reminder(_ files: [MessagingFile], filter: MessagingFilter, days: Int, excluded: [String], minTotal: Int64, now: Date) -> [MessagingFile]? {
        var rule = filter; rule.olderThanDays = max(rule.olderThanDays, days)
        let old = rule.apply(files, now: now).filter { !PathRules.matches($0.url.path, excluded) }
        return old.isEmpty || old.reduce(Int64(0), { $0 + $1.size }) < minTotal ? nil : old
    }
    static func totals(_ files: [MessagingFile]) -> [MessagingApp: (count: Int, bytes: Int64)] {
        files.reduce(into: [:]) { t, f in let o = t[f.app] ?? (0, 0); t[f.app] = (o.count + 1, o.bytes + f.size) }
    }
}

/// Moving into a folder the user chose: `<folder>/<App>/<file>`, never overwriting.
enum MessagingOrganiser {
    static func plan(_ files: [MessagingFile], into dest: URL) -> [TidyMove] {
        var taken = Set<String>()
        return files.map { f in
            let to = Tidy.free(dest.appendingPathComponent(f.app.title).appendingPathComponent(f.url.lastPathComponent), taken)
            taken.insert(to.path); return TidyMove(from: f.url.path, to: to.path)
        }
    }
    /// A destination inside an app's own storage, or inside the Trash, is refused.
    static func refusal(_ dest: URL, home: URL) -> String? {
        let p = dest.standardizedFileURL.resolvingSymlinksInPath().path, h = home.resolvingSymlinksInPath().path
        for bad in ["Library", ".Trash"] where p == "\(h)/\(bad)" || p.hasPrefix("\(h)/\(bad)/") { return "Choose a folder outside ~/\(bad)." }
        if SafeFiles.refusal(for: dest) != nil, p != "\(h)/Documents", p != "\(h)/Downloads", p != "\(h)/Desktop", p != "\(h)/Pictures", p != "\(h)/Movies" { return "Choose a folder inside your home folder, such as Documents." }
        return nil
    }
}

enum MessagingSchedule: String, Codable, CaseIterable, Identifiable, Sendable {
    case off, daily, weekly
    var id: String { rawValue }
    var title: String { switch self { case .off: "Never"; case .daily: "Every day"; case .weekly: "Every week" } }
    var interval: TimeInterval? { switch self { case .off: nil; case .daily: 86_400; case .weekly: 7 * 86_400 } }
    func due(last: Date, now: Date) -> Bool { interval.map { now.timeIntervalSince(last) >= $0 } ?? false }
}

@MainActor final class MessagingDownloads: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["messaging-downloads.last-check", "messaging-downloads.last-moves"] }
    @Setting("messaging-downloads.filter") var filter = MessagingFilter()
    @Setting("messaging-downloads.retention-days") var retentionDays = 30
    @Setting("messaging-downloads.schedule") var schedule = MessagingSchedule.off
    @Setting("messaging-downloads.last-check") var lastCheck = Date.distantPast
    @Setting("messaging-downloads.last-moves") var lastMoves: [TidyMove] = []
    @Setting("messaging-downloads.sort") var sort = MessagingFilter.Sort.size
    @Setting("messaging-downloads.excluded") var excluded: [String] = []
    @Setting("messaging-downloads.marked") var lookMarked = true
    @Setting("messaging-downloads.remind-mb") var remindMB = 0.0
    @Published private(set) var files: [MessagingFile] = []
    @Published private(set) var folders: [MessagingFolder] = []
    @Published var message: String?
    @Published private(set) var scanning = false
    let review = ReviewModel()
    private let ticker = Ticker()
    private lazy var window = CareWindow()
    private var scanTask: Task<Void, Never>?
    var home = FileManager.default.homeDirectoryForCurrentUser

    init() {
        super.init(FeatureInfo(id: "messaging-downloads", title: "Messaging Downloads", summary: "Finds files that WhatsApp, Telegram, Signal, Slack, Discord, Messages and WeChat saved, shows how much each takes, and moves the ones you pick into a folder or to the Trash.", icon: "bubble.left.and.text.bubble.right", category: .cleanup, risk: .caution,
            keywords: ["whatsapp media", "telegram cache", "attachments", "chat files", "slack downloads", "discord downloads", "wechat"],
            limitations: "Looks inside other apps' storage only when you click Scan; macOS may ask whether to allow that, and Messages needs Full Disk Access. Signal and Messages are only measured, because they link their files from a database. Slack and Discord keep nothing of their own: files saved from them are found in Downloads and on the Desktop by the mark macOS puts on downloads, so files whose mark was removed are missed. Quit an app before its own files are moved. The scheduled check only reminds you; nothing moves without your confirmation."))
        review.prepare = { items in Self.busyMessage(Set(items.compactMap { $0.owner.flatMap(MessagingApp.init(rawValue:)) })) }
        review.didTrash = { [weak self] urls in let gone = Set(urls.map(\.path)); self?.files.removeAll { gone.contains($0.id) } }
    }
    override func start() throws { syncSchedule() }
    override func stop() { ticker.stop(); scanTask?.cancel(); scanTask = nil; scanning = false; review.reset(); files = []; folders = []; message = nil; window.close() }
    func setSchedule(_ s: MessagingSchedule) { schedule = s; if isRunning { syncSchedule() } }
    private func syncSchedule() {
        guard schedule != .off, !Settings.isTesting else { ticker.stop(); return }
        ticker.start(every: 3600) { [weak self] in self?.scheduledCheck() }
    }

    var shown: [MessagingFile] { MessagingFilter.sorted(filter.apply(files).filter { !PathRules.matches($0.url.path, excluded) }, by: sort) }
    /// Files inside an app's own storage are only changed while that app is closed.
    static func busyMessage(_ apps: Set<MessagingApp>) -> String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let busy = apps.filter { $0.bundleIDs.contains(where: running.contains) }.map(\.title).sorted()
        return busy.isEmpty ? nil : "Quit \(busy.joined(separator: " and ")) first: its own files would change while it runs."
    }
    var hasFullDiskAccess: Bool { Permissions.shared.isGranted(.fullDiskAccess) }

    func scan() {
        scanTask?.cancel(); message = nil; scanning = true
        let h = home, apps = filter.apps, marked = lookMarked
        scanTask = Task { [weak self] in
            let job = Task.detached(priority: .utility) { MessagingScan.scan(home: h, apps: apps, marked: marked, cancelled: { Task.isCancelled }) }
            let r = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.scanning = false; self.scanTask = nil
            self.files = r.files.sorted { $0.size > $1.size }; self.folders = r.folders; self.lastCheck = Date()
            self.applyFilter()
        }
    }
    func cancelScan() { scanTask?.cancel(); scanTask = nil; scanning = false }
    /// What the list below shows and what Move to Trash and Organise act on: the matching files, nothing preselected.
    func applyFilter() {
        let items = shown.map { f in
            CareItem(url: f.url, group: f.app.title, why: "\(f.kind.title) · \(f.note)", size: f.size, modified: f.date, warning: f.warning, owner: f.insideApp ? f.app.rawValue : nil)
        }
        review.show(items)
    }
    /// Selects what the retention rule picks: matching files at least `retentionDays` old.
    func selectRetention() {
        var f = filter; f.olderThanDays = max(f.olderThanDays, retentionDays)
        let ids = Set(f.apply(files).filter { !PathRules.matches($0.url.path, excluded) }.map(\.id)); review.selected = Set(review.items.map(\.id)).intersection(ids)
    }

    func organise() {
        let chosen = review.selectedItems
        guard !chosen.isEmpty, review.busy == nil, let dest = pickFolder(start: home.appendingPathComponent("Documents")) else { return }
        if let r = MessagingOrganiser.refusal(dest, home: home) { message = r; return }
        let picked = files.filter { f in chosen.contains { $0.id == f.id } }
        if let b = Self.busyMessage(Set(picked.filter(\.insideApp).map(\.app))) { message = b; return }
        let moves = MessagingOrganiser.plan(picked, into: dest)
        let bytes = picked.reduce(Int64(0)) { $0 + $1.size }
        let list = moves.prefix(12).map { "• \(($0.from as NSString).abbreviatingWithTildeInPath)" }.joined(separator: "\n") + (moves.count > 12 ? "\n…and \(moves.count - 12) more" : "")
        guard confirm("Move \(moves.count) file\(moves.count == 1 ? "" : "s") (\(bytes.fileSize)) to \(dest.lastPathComponent)?", list + "\n\nThey go into a folder per app inside \((dest.path as NSString).abbreviatingWithTildeInPath). Nothing is deleted or overwritten, and Undo puts them back.", button: "Move", destructive: false) else { return }
        message = "Moving…"
        Task { [weak self] in
            let r = await Task.detached(priority: .utility) { Tidy.perform(moves) }.value
            guard let self else { return }
            self.lastMoves = r.done
            let gone = Set(r.done.map(\.from)); self.files.removeAll { gone.contains($0.id) }; self.applyFilter()
            self.message = "Moved \(r.done.count) file\(r.done.count == 1 ? "" : "s")." + (r.errors.isEmpty ? "" : " Problems: " + r.errors.prefix(3).joined(separator: "; "))
        }
    }
    func undoOrganise() {
        let l = lastMoves
        Task { [weak self] in
            let r = await Task.detached { Tidy.undo(l) }.value
            let back = Set(r.done.map(\.from)); self?.lastMoves = l.filter { !back.contains($0.to) }
            self?.message = "Put back \(r.done.count) file\(r.done.count == 1 ? "" : "s"). Scan again to see them." + (r.errors.isEmpty ? "" : " Problems: " + r.errors.prefix(3).joined(separator: "; "))
        }
    }

    /// Reminds; never moves anything. Without Full Disk Access it skips other apps' storage, so that macOS never asks out of the blue.
    func scheduledCheck(now: Date = Date()) {
        guard isRunning, !scanning, schedule.due(last: lastCheck, now: now) else { return }
        lastCheck = now
        let h = home, days = retentionDays, f = filter, quiet = !hasFullDiskAccess, marked = lookMarked, ex = excluded, minTotal = Int64(remindMB * 1_000_000)
        Task { [weak self] in
            let r = await Task.detached(priority: .background) { MessagingScan.scan(home: h, apps: f.apps, quiet: quiet, marked: marked) }.value
            guard let old = MessagingFilter.reminder(r.files, filter: f, days: days, excluded: ex, minTotal: minTotal, now: now), let self, self.isRunning else { return }
            Toast.show("\(old.count) messaging files older than \(days) days take \(old.reduce(Int64(0)) { $0 + $1.size }.fileSize). Review them in Messaging Downloads.", icon: "bubble.left.and.text.bubble.right")
        }
    }

    override var settingsView: AnyView? { AnyView(MessagingView(f: self).careControls()) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "messaging-downloads.open", title: "Messaging Downloads", subtitle: "Files saved by chat apps", icon: "bubble.left.and.text.bubble.right", keywords: ["whatsapp", "telegram", "attachments"]) { [weak self] in guard let self else { return }; self.window.show("Messaging Downloads", size: CGSize(width: 720, height: 640)) { MessagingView(f: self) }; if self.files.isEmpty { self.scan() } },
    ] }
}

struct MessagingView: View {
    @ObservedObject var f: MessagingDownloads
    @ObservedObject private var perms = Permissions.shared
    var body: some View {
        MainActionCard(f.review.scanned ? "Scan chat apps again" : "Find files saved by chat apps",
                       detail: "Photos, videos and documents from WhatsApp, Telegram, Messages and others. Nothing is looked at until you scan.",
                       symbol: "bubble.left.and.text.bubble.right", color: .green, busy: f.scanning) {
            if f.scanning { Button("Cancel") { f.cancelScan() } }
            Button(f.review.scanned ? "Scan Again" : "Scan", systemImage: "magnifyingglass") { f.scan() }.primaryAction().disabled(!f.isRunning || f.scanning)
        }
        SettingsGroup("Files", footer: "Move to Trash can be undone from the Trash. Move to Folder keeps the files and can be undone here.") {
            HStack {
                Button("Select Older Than \(f.retentionDays) Days", systemImage: "calendar.badge.clock") { Motion.animate { f.selectRetention() } }.disabled(f.review.items.isEmpty)
                Spacer()
                Button("Move to Folder…", systemImage: "folder") { f.organise() }.disabled(f.review.selectedItems.isEmpty || f.review.busy != nil)
                Button("Undo Move", systemImage: "arrow.uturn.backward") { f.undoOrganise() }.disabled(f.lastMoves.isEmpty)
            }
            if let m = f.message { StatusStrip(m, symbol: "info.circle.fill", color: .blue).streamIn() }
            ReviewList(model: f.review, empty: "No files from messaging apps match.", confirmTitle: "Move these messaging files to the Trash?", maxHeight: 360)
        }.springAnimation(value: f.message)
        SettingsGroup("Apps", footer: "Sizes are for the files found, before the filters below.") {
            let t = MessagingFilter.totals(f.files)
            ForEach(MessagingApp.allCases) { a in
                let folders = f.folders.filter { $0.app == a }
                HStack(alignment: .top) {
                    KindToggle(title: a.title, isOn: Binding(get: { f.filter.apps.contains(a) }, set: { on in var x = f.filter; if on { x.apps.insert(a) } else { x.apps.remove(a) }; f.filter = x; f.applyFilter() })).frame(width: 140, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        if let v = t[a] { Text("\(v.count) files · \(v.bytes.fileSize)").monospacedDigit().numericTransition() }
                        ForEach(folders) { d in
                            if d.blocked { Text("macOS did not allow looking in \((d.url.path as NSString).abbreviatingWithTildeInPath).").font(.caption).foregroundStyle(.orange) }
                            else if let ro = d.readOnly { Text("\(d.files) files · \(d.bytes.fileSize), not moved here: \(ro)").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        }
                        if t[a] == nil, folders.isEmpty, f.review.scanned { Text("Nothing found").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                }
            }
            if f.folders.contains(where: \.blocked) || (f.filter.apps.contains(.messages) && !f.hasFullDiskAccess) {
                StatusStrip("Messages and some apps' folders need Full Disk Access for this app. Without it they are skipped.", symbol: "lock.fill", color: .orange) { Button("Open Settings") { Permissions.shared.request(.fullDiskAccess) }.glassButtonStyle() }
            }
        }
        SettingsGroup("Filter") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading) {
                ForEach(FileKind.allCases) { k in KindToggle(title: k.title, isOn: Binding(get: { f.filter.kinds.contains(k) }, set: { on in var x = f.filter; if on { x.kinds.insert(k) } else { x.kinds.remove(k) }; f.filter = x; f.applyFilter() })).toggleStyle(.checkbox) }
            }
            SettingsRow("Older than") { Picker("Older than", selection: Binding(get: { f.filter.olderThanDays }, set: { var x = f.filter; x.olderThanDays = $0; f.filter = x; f.applyFilter() })) { ForEach([0, 7, 30, 90, 180, 365], id: \.self) { Text($0 == 0 ? "Any age" : "\($0) days").tag($0) } }.fixedSize() }
            SettingsRow("At least") { Picker("At least", selection: Binding(get: { f.filter.minBytes }, set: { var x = f.filter; x.minBytes = $0; f.filter = x; f.applyFilter() })) { ForEach([0, 1, 10, 50, 100, 500].map { Int64($0) * 1_000_000 }, id: \.self) { Text($0 == 0 ? "Any size" : "\($0 / 1_000_000) MB").tag($0) } }.fixedSize() }
            SettingsRow("Sort by") { GlassTabs(selection: Binding(get: { f.sort }, set: { f.sort = $0; f.applyFilter() }), items: MessagingFilter.Sort.allCases.map { ($0, $0.rawValue, nil) }) }
        }
        SettingsGroup("Retention", footer: "The check only tells you how much could go; you review and confirm every move.") {
            SettingsRow("Older than", detail: "Used by Select Older Than and by the reminder.") { ValueStepper("\(f.retentionDays) days", value: $f.retentionDays, in: 1...3650, step: f.retentionDays < 30 ? 1 : 30).fixedSize() }
            SettingsRow("Remind me", detail: f.lastCheck == .distantPast ? nil : "Last looked \(f.lastCheck.formatted(.relative(presentation: .named))).") {
                Picker("Remind me", selection: Binding(get: { f.schedule }, set: f.setSchedule)) { ForEach(MessagingSchedule.allCases) { Text($0.title).tag($0) } }.fixedSize()
            }
            SliderRow("Only when they take more than", value: Binding(get: { f.remindMB }, set: { f.remindMB = $0 < 50 ? 0 : ($0 / 50).rounded() * 50 }), in: 0...5000) { $0 < 1 ? "any size" : $0 < 1000 ? "\(Int($0)) MB" : String(format: "%.1f GB", $0 / 1000) }.disabled(f.schedule == .off)
        }
        SettingsGroup("What to scan", footer: "Keep-list: names or patterns such as *.pdf, or full paths. Matching files are never listed, selected or moved. Changes apply at the next scan.") {
            SettingsRow("Look in Downloads and on the Desktop", detail: "For files saved from these apps, recognised by the mark macOS puts on downloads. Slack and Discord are found only this way.") { Toggle("Look in Downloads and on the Desktop", isOn: $f.lookMarked).toggleStyle(.switch) }
            ListEditor(items: Binding(get: { f.excluded }, set: { f.excluded = $0; f.applyFilter() }), placeholder: "Keep, e.g. ~/Downloads/Contracts", folders: true)
        }
    }
}

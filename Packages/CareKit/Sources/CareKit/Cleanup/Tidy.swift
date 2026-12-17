import SwiftUI
import QoLCore

struct TidyRule: Codable, Identifiable, Hashable, Sendable {
    var id = UUID(); var name: String; var extensions: [String]; var minDays = 1.0; var folder: String; var on = true
}
struct TidyMove: Codable, Hashable, Sendable { let from: String; let to: String }

enum Tidy {
    static let defaults = [
        TidyRule(name: "Images", extensions: ["png", "jpg", "jpeg", "heic", "gif", "webp", "svg", "tiff"], folder: "Images"),
        TidyRule(name: "Documents", extensions: ["pdf", "doc", "docx", "pages", "txt", "rtf", "md", "xls", "xlsx", "numbers", "csv", "ppt", "pptx", "key"], folder: "Documents"),
        TidyRule(name: "Video", extensions: ["mov", "mp4", "mkv", "webm", "m4v"], folder: "Video"),
        TidyRule(name: "Audio", extensions: ["mp3", "wav", "m4a", "flac", "aiff"], folder: "Audio"),
        TidyRule(name: "Archives", extensions: ["zip", "rar", "7z", "tar", "gz", "tgz"], folder: "Archives"),
        TidyRule(name: "Installers", extensions: ["dmg", "pkg", "iso", "xip"], folder: "Installers"),
    ]
    /// Downloads still in progress.
    static let partial: Set<String> = ["crdownload", "download", "part", "partial", "opdownload", "aria2", "tmp"]
    /// A rule's folder stays inside the folder being tidied.
    static func safeFolder(_ s: String) -> String? {
        let parts = s.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        return parts.isEmpty || parts.contains { $0.isEmpty || $0 == "." || $0 == ".." || $0.hasPrefix(".") } || s.hasPrefix("/") || s.hasPrefix("~") ? nil : parts.joined(separator: "/")
    }
    /// What would happen. Only loose files directly in `folder`; folders and links stay.
    static func plan(_ folder: URL, rules: [TidyRule], now: Date = Date()) -> [TidyMove] {
        var taken = Set<String>(), out: [TidyMove] = []
        let files = DiskScan.children(folder).filter { !$0.lastPathComponent.hasPrefix(".") && !DiskScan.isSymlink($0) && !DiskScan.isDirectory($0) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let busy = Set(files.filter { partial.contains($0.pathExtension.lowercased()) }.map { $0.deletingPathExtension().lastPathComponent })
        for u in files {
            let e = u.pathExtension.lowercased()
            guard !e.isEmpty, !partial.contains(e), !busy.contains(u.lastPathComponent), let r = rules.first(where: { $0.on && $0.extensions.contains(e) }), let sub = safeFolder(r.folder) else { continue }
            let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
            let date = [attrs?[.modificationDate] as? Date, attrs?[.creationDate] as? Date].compactMap { $0 }.max() ?? now
            guard now.timeIntervalSince(date) >= max(r.minDays * 86_400, 300) else { continue }
            let to = free(folder.appendingPathComponent(sub).appendingPathComponent(u.lastPathComponent), taken)
            taken.insert(to.path); out.append(TidyMove(from: u.path, to: to.path))
        }
        return out
    }
    /// Never overwrites: `name 2.ext`, `name 3.ext`…
    static func free(_ u: URL, _ taken: Set<String> = []) -> URL {
        var v = u, n = 2; let base = u.deletingPathExtension().lastPathComponent, e = u.pathExtension
        while taken.contains(v.path) || DiskScan.exists(v) { v = u.deletingLastPathComponent().appendingPathComponent("\(base) \(n)" + (e.isEmpty ? "" : ".\(e)")); n += 1 }
        return v
    }
    static func perform(_ moves: [TidyMove]) -> (done: [TidyMove], errors: [String]) {
        var done: [TidyMove] = [], errors: [String] = []
        for m in moves {
            let to = URL(fileURLWithPath: m.to)
            do {
                guard !DiskScan.exists(to) else { throw FeatureError("a file with that name exists at the destination") }
                try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(atPath: m.from, toPath: m.to); done.append(m)
            } catch { errors.append("\((m.from as NSString).lastPathComponent): \(error.localizedDescription)") }
        }
        return (done, errors)
    }
    static func undo(_ moves: [TidyMove]) -> (done: [TidyMove], errors: [String]) { perform(moves.reversed().map { TidyMove(from: $0.to, to: $0.from) }) }
}

@MainActor final class AutoTidy: Feature {
    @Setting("auto-tidy.folders") var folders: [String] = [NSHomeDirectory() + "/Downloads"]
    @Setting("auto-tidy.rules") var rules: [TidyRule] = Tidy.defaults
    @Setting("auto-tidy.automatic") var automatic = false
    @Setting("auto-tidy.last") var last: [TidyMove] = []
    @Published var preview: [TidyMove]?
    @Published var message: String?
    private let ticker = Ticker(), window = CareWindow()
    init() { super.init(FeatureInfo(id: "auto-tidy", title: "Tidy Downloads", summary: "Sorts loose files in Downloads or on the Desktop into folders by type and age. Preview first, undo afterwards.", icon: "tray.and.arrow.down", category: .cleanup, keywords: ["sort", "organise", "organize", "desktop", "downloads"],
        limitations: "Files are only moved, never deleted or overwritten. Folders, links and unfinished downloads stay where they are.")) }
    override func start() throws { sync() }
    override func stop() { ticker.stop(); preview = nil; window.close() }
    func setAutomatic(_ on: Bool) { automatic = on; if isRunning { sync() } }
    private func sync() { automatic && !Settings.isTesting ? ticker.start(every: 3600) { [weak self] in self?.tidy() } : ticker.stop() }
    private func planned() async -> [TidyMove] { let f = folders, r = rules; return await Task.detached(priority: .utility) { f.flatMap { Tidy.plan(URL(fileURLWithPath: $0), rules: r) } }.value }
    func showPreview() { message = nil; Task { [weak self] in let p = await self?.planned(); self?.preview = p } }
    func tidy() {
        Task { [weak self] in
            guard let p = await self?.planned(), !p.isEmpty else { self?.message = "Nothing to sort."; return }
            let r = await Task.detached(priority: .utility) { Tidy.perform(p) }.value
            guard let self else { return }
            if !r.done.isEmpty { self.last = r.done; Toast.show("Sorted \(r.done.count) files", icon: "tray.and.arrow.down") }
            self.preview = nil; self.message = "Sorted \(r.done.count) files." + (r.errors.isEmpty ? "" : " Problems: " + r.errors.prefix(3).joined(separator: "; "))
        }
    }
    func undo() {
        let l = last
        Task { [weak self] in
            let r = await Task.detached { Tidy.undo(l) }.value
            let back = Set(r.done.map(\.from)); self?.last = l.filter { !back.contains($0.to) }
            self?.message = "Put back \(r.done.count) files." + (r.errors.isEmpty ? "" : " Problems: " + r.errors.prefix(3).joined(separator: "; "))
        }
    }
    override var settingsView: AnyView? { AnyView(TidyView(f: self)) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "auto-tidy.preview", title: "Tidy Downloads: Preview", icon: "tray.and.arrow.down") { [weak self] in guard let self else { return }; self.window.show("Tidy Downloads") { TidyView(f: self) }; self.showPreview() },
        QoLCommand(id: "auto-tidy.undo", title: "Undo Last Tidy", icon: "arrow.uturn.backward") { [weak self] in self?.undo() }] }
}
struct TidyView: View {
    @ObservedObject var f: AutoTidy
    var body: some View {
        SettingsGroup("Folders") {
            FolderPicker(paths: $f.folders)
            SettingsRow("Tidy automatically", detail: "Every hour, with the rules below.") { Toggle("Tidy automatically", isOn: Binding(get: { f.automatic }, set: f.setAutomatic)).toggleStyle(.switch) }
        }
        SettingsGroup("Rules", footer: "The first rule that fits is used. Separate file types with spaces. Folders are created inside the folder being tidied.") {
            ForEach($f.rules) { $r in
                HStack {
                    Toggle("Use rule \(r.name)", isOn: $r.on).labelsHidden()
                    TextField("Folder", text: $r.folder).frame(width: 110)
                    TextField("File types", text: Binding(get: { r.extensions.joined(separator: " ") }, set: { r.extensions = $0.lowercased().split { " ,.;".contains($0) }.map(String.init) }))
                    Stepper("after \(Int(r.minDays)) d", value: $r.minDays, in: 0...365).fixedSize()
                    Button { f.rules.removeAll { $0.id == r.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Remove rule")
                }.textFieldStyle(.roundedBorder)
            }
            HStack { Button("Add Rule") { f.rules.append(TidyRule(name: "New", extensions: [], folder: "New Folder")) }; Spacer(); Button("Reset Rules") { f.rules = Tidy.defaults } }
        }
        SettingsGroup("Preview") {
            if let p = f.preview {
                if p.isEmpty { Text("Nothing to sort.").foregroundStyle(.secondary) } else {
                    ScrollView { LazyVStack(alignment: .leading, spacing: 4) { ForEach(p, id: \.from) { m in
                        HStack { Text((m.from as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle); Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(((m.to as NSString).deletingLastPathComponent as NSString).lastPathComponent).foregroundStyle(.secondary); Spacer() } } } }.frame(height: min(260, CGFloat(p.count) * 22 + 8))
                }
            }
            if let m = f.message { Text(m).foregroundStyle(.secondary) }
            HStack { Button("Preview") { f.showPreview() }; if f.preview?.isEmpty == false { Button("Sort \(f.preview!.count) Files") { f.tidy() }.buttonStyle(.borderedProminent) }; Spacer(); Button("Undo Last") { f.undo() }.disabled(f.last.isEmpty) }.disabled(!f.isRunning)
        }
    }
}

// MARK: - Trash reminder

@MainActor final class TrashReminder: Feature {
    @Setting("trash-reminder.gigabytes") var gigabytes = 5.0
    @Published private(set) var size: Int64?
    @Published private(set) var count = 0
    private let ticker = Ticker()
    private var reminded = Date.distantPast
    let tweaks = TweakEngine([Tweak(id: "trash30", title: "Remove items after 30 days", detail: "Finder's own setting: permanently deletes items that have been in the Trash for 30 days.", domain: "com.apple.finder", key: "FXRemoveOldTrashItems", on: .bool(true), effect: .finder, group: "Automatic emptying")], key: "trash-reminder.originals")
    init() { super.init(FeatureInfo(id: "trash-reminder", title: "Trash Reminder", summary: "Reminds you when the Trash grows large, and can let Finder empty old items by itself.", icon: "trash.circle", category: .cleanup, permissions: [.fullDiskAccess], keywords: ["empty trash", "trash size"],
        limitations: "macOS only shows apps the Trash with Full Disk Access. Trash folders on external disks are not counted.")) }
    override func start() throws { guard !Settings.isTesting else { return }; check(); ticker.start(every: 6 * 3600) { [weak self] in self?.check() } }
    override func stop() { ticker.stop() }
    func check() {
        Task { [weak self] in
            let r = await Task.detached(priority: .utility) { () -> (Int64, Int)? in
                let t = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
                return DiskScan.isBlocked(t) ? nil : (DiskScan.summary(t).bytes, DiskScan.children(t).filter { $0.lastPathComponent != ".DS_Store" }.count)
            }.value
            guard let self, self.isRunning || r == nil else { return }
            self.size = r?.0; self.count = r?.1 ?? 0
            if let s = r?.0, Double(s) > self.gigabytes * 1e9, Date().timeIntervalSince(self.reminded) > 86_400 { self.reminded = Date(); Toast.show("The Trash holds \(s.fileSize)", icon: "trash") }
        }
    }
    override var settingsView: AnyView? { AnyView(TrashReminderView(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "trash-reminder.check", title: "Check Trash Size", icon: "trash.circle") { [weak self] in self?.reminded = .distantPast; self?.check(); if let s = self?.size { Toast.show("The Trash holds \(s.fileSize)", icon: "trash") } }] }
}
struct TrashReminderView: View {
    @ObservedObject var f: TrashReminder
    var body: some View {
        SettingsGroup("Trash") {
            SettingsRow("In the Trash now", detail: f.size == nil ? "Not measured yet." : "\(f.count) items") { HStack { Text(f.size?.fileSize ?? "–").monospacedDigit(); Button("Empty…") { TrashControl.emptyWithConfirmation() } } }
            SliderRow("Remind me above", value: $f.gigabytes, in: 1...50) { "\(Int($0)) GB" }
        }
        TweakList(engine: f.tweaks)
    }
}

// MARK: - Small junk

enum JunkFinder {
    /// `.DS_Store`, Windows thumbnails and folders holding nothing else. Packages and version-control folders are not entered.
    static func scan(_ root: URL, emptyFolders: Bool) -> [CareItem] {
        var out: [CareItem] = [], counts: [String: Int] = [:]
        DiskScan.walk(root.path) { e, info in
            if Task.isCancelled { return false }
            let p = DiskScan.path(e), name = (p as NSString).lastPathComponent, parent = (p as NSString).deletingLastPathComponent
            switch info {
            case FTS_D:
                if e.pointee.fts_level > 0, name.hasPrefix(".") || DiskScan.packageExtensions.contains((name as NSString).pathExtension.lowercased()) { counts[p] = 1; DiskScan.skip(e) } // counts as content: fts still reports leaving it
            case FTS_DP where e.pointee.fts_level > 0:
                if counts.removeValue(forKey: p) ?? 0 == 0 {
                    if emptyFolders { out.append(CareItem(url: URL(fileURLWithPath: p), group: "Empty folders", why: "Contains no files.")) } else { counts[parent, default: 0] += 1 }
                } else { counts[parent, default: 0] += 1 }
            case FTS_DNR: counts[p, default: 0] += 1; counts[parent, default: 0] += 1
            case FTS_F where [".DS_Store", "Thumbs.db", "desktop.ini"].contains(name):
                out.append(CareItem(url: URL(fileURLWithPath: p), group: "View settings files", why: name == ".DS_Store" ? "Finder's view settings for this folder. Finder creates it again when needed." : "Left by Windows.", size: Int64(e.pointee.fts_statp.pointee.st_blocks) * 512, preselected: name != "desktop.ini"))
            case FTS_DP, FTS_DC: break
            default: counts[parent, default: 0] += 1
            }
            return true
        }
        return out
    }
    /// A folder must still be empty when it is trashed.
    static func recheck(_ items: [CareItem]) -> (ok: [CareItem], dropped: [String]) {
        var ok: [CareItem] = [], dropped: [String] = []
        for i in items { if i.group == "Empty folders", !onlyJunk(i.url) { dropped.append("Kept \(i.url.lastPathComponent): no longer empty.") } else { ok.append(i) } }
        return (ok, dropped)
    }
    private static func onlyJunk(_ u: URL) -> Bool {
        var clean = true
        DiskScan.walk(u.path) { e, i in if i != FTS_D, i != FTS_DP, ![".DS_Store", "Thumbs.db", "desktop.ini"].contains((DiskScan.path(e) as NSString).lastPathComponent) { clean = false }; return clean }
        return clean
    }
}
@MainActor final class JunkFiles: Feature {
    @Setting("junk-files.empty") var emptyFolders = false
    @Published var folder: URL?
    let review = ReviewModel()
    init() {
        super.init(FeatureInfo(id: "junk-files", title: "Empty Folders and .DS_Store", summary: "Cleans a disk or folder of Finder's hidden .DS_Store files, Windows thumbnails and empty folders.", icon: "folder.badge.minus", category: .cleanup, risk: .caution, keywords: ["ds_store", "usb stick", "empty folders"],
            limitations: "Finder writes .DS_Store again when you change a folder's view; Finder Tweaks can turn that off for network and USB disks. Some USB disks have no Trash: macOS then refuses."))
        review.recheck = { JunkFinder.recheck($0) }
    }
    override func stop() { review.reset() }
    var volumes: [URL] { (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsInternalKey, .volumeIsReadOnlyKey], options: .skipHiddenVolumes) ?? []).filter {
        let v = try? $0.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsReadOnlyKey]); return v?.volumeIsInternal != true && v?.volumeIsReadOnly != true } }
    func scan(_ u: URL) { folder = u; let e = emptyFolders; review.scan("Looking in \(u.lastPathComponent)…") { (JunkFinder.scan(u, emptyFolders: e), []) } }
    override var settingsView: AnyView? { AnyView(JunkView(f: self)) }
}
struct JunkView: View {
    @ObservedObject var f: JunkFiles
    var body: some View {
        SettingsGroup("Where") {
            ForEach(f.volumes, id: \.self) { v in HStack { Label(v.lastPathComponent, systemImage: "externaldrive"); Spacer(); Button("Scan") { f.scan(v) } } }
            if f.volumes.isEmpty { Text("No external disks are connected.").foregroundStyle(.secondary) }
            SettingsRow("Also list empty folders", detail: "Never ticked for you: some apps expect their folders.") { Toggle("Also list empty folders", isOn: $f.emptyFolders).toggleStyle(.switch) }
            Button("Choose Folder…") { if let u = pickFolder() { f.scan(u) } }
        }.disabled(!f.isRunning)
        SettingsGroup("Found") { ReviewList(model: f.review, empty: "Nothing to clean.", confirmTitle: "Move these to the Trash?", showsEmptyTrash: false) }
    }
}

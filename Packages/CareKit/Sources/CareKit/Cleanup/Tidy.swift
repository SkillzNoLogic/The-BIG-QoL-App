import SwiftUI
import QoLCore

struct TidyRule: Codable, Identifiable, Hashable, Sendable {
    var id = UUID(); var name: String; var extensions: [String]; var minDays = 1.0; var folder: String; var on = true
}
struct TidyMove: Codable, Hashable, Sendable { let from: String; let to: String }
/// Extra choices for a tidy run. The defaults are the original behaviour.
struct TidyOptions: Sendable, Equatable {
    enum DateFolders: String, Codable, CaseIterable, Identifiable, Sendable { case none = "No", year = "By year", month = "By year and month"; var id: String { rawValue } }
    var dateFolders = DateFolders.none
    /// Patterns (see PathRules) of files that are never moved.
    var ignore: [String] = []
    /// Folder for files that no rule fits; empty leaves them where they are.
    var unmatched = ""
    /// Files changed more recently than this stay, whatever the rule says. Never below 5 minutes.
    var minMinutes = 5.0
    var floor: TimeInterval { max(5, minMinutes) * 60 }
    static func subfolder(_ d: Date, _ m: DateFolders, calendar: Calendar = .current) -> String? {
        let c = calendar.dateComponents([.year, .month], from: d)
        switch m {
        case .none: return nil
        case .year: return String(format: "%04d", c.year ?? 0)
        case .month: return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
        }
    }
}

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
    static func plan(_ folder: URL, rules: [TidyRule], now: Date = Date(), options o: TidyOptions = TidyOptions()) -> [TidyMove] {
        var taken = Set<String>(), out: [TidyMove] = []
        let files = DiskScan.children(folder).filter { !$0.lastPathComponent.hasPrefix(".") && !DiskScan.isSymlink($0) && !DiskScan.isDirectory($0) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let busy = Set(files.filter { partial.contains($0.pathExtension.lowercased()) }.map { $0.deletingPathExtension().lastPathComponent })
        for u in files {
            let e = u.pathExtension.lowercased()
            guard !e.isEmpty, !partial.contains(e), !busy.contains(u.lastPathComponent), !PathRules.matches(u.path, o.ignore) else { continue }
            let rule = rules.first(where: { $0.on && $0.extensions.contains(e) })
            // Files no rule fits go to the catch-all folder after a day, if one is set.
            guard let sub = rule.map({ safeFolder($0.folder) }) ?? (o.unmatched.isEmpty ? nil : safeFolder(o.unmatched)) else { continue }
            let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
            let date = [attrs?[.modificationDate] as? Date, attrs?[.creationDate] as? Date].compactMap { $0 }.max() ?? now
            guard now.timeIntervalSince(date) >= max((rule?.minDays ?? 1) * 86_400, o.floor) else { continue }
            var dest = folder.appendingPathComponent(sub)
            if let d = TidyOptions.subfolder(date, o.dateFolders) { dest.appendPathComponent(d) }
            let to = free(dest.appendingPathComponent(u.lastPathComponent), taken)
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
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["auto-tidy.last"] }
    @Setting("auto-tidy.folders") var folders: [String] = [NSHomeDirectory() + "/Downloads"]
    @Setting("auto-tidy.rules") var rules: [TidyRule] = Tidy.defaults
    @Setting("auto-tidy.automatic") var automatic = false
    @Setting("auto-tidy.last") var last: [TidyMove] = []
    @Setting("auto-tidy.interval") var interval = 1.0
    @Setting("auto-tidy.notify") var notify = true
    @Setting("auto-tidy.date-folders") var dateFolders = TidyOptions.DateFolders.none
    @Setting("auto-tidy.ignore") var ignore: [String] = []
    @Setting("auto-tidy.unmatched") var unmatched = ""
    @Setting("auto-tidy.min-minutes") var minMinutes = 5.0
    var options: TidyOptions { TidyOptions(dateFolders: dateFolders, ignore: ignore, unmatched: unmatched, minMinutes: minMinutes) }
    @Published var preview: [TidyMove]?
    @Published var message: String?
    private let ticker = Ticker(), window = CareWindow()
    init() { super.init(FeatureInfo(id: "auto-tidy", title: "Tidy Downloads", summary: "Sorts loose files in Downloads or on the Desktop into folders by type and age. Preview first, undo afterwards.", icon: "tray.and.arrow.down", category: .cleanup, keywords: ["sort", "organise", "organize", "desktop", "downloads"],
        limitations: "Files are only moved, never deleted or overwritten. Folders, links and unfinished downloads stay where they are.")) }
    override func start() throws { sync() }
    override func stop() { ticker.stop(); preview = nil; window.close() }
    func setAutomatic(_ on: Bool) { automatic = on; if isRunning { sync() } }
    func setInterval(_ h: Double) { interval = h.rounded(); if isRunning { sync() } }
    private func sync() { automatic && !Settings.isTesting ? ticker.start(every: max(1, interval) * 3600) { [weak self] in self?.tidy() } : ticker.stop() }
    private func planned() async -> [TidyMove] { let f = folders, r = rules, o = options; return await Task.detached(priority: .utility) { f.flatMap { Tidy.plan(URL(fileURLWithPath: $0), rules: r, options: o) } }.value }
    func showPreview() { message = nil; Task { [weak self] in let p = await self?.planned(); self?.preview = p } }
    func tidy() {
        Task { [weak self] in
            guard let p = await self?.planned(), !p.isEmpty else { self?.message = "Nothing to sort."; return }
            let r = await Task.detached(priority: .utility) { Tidy.perform(p) }.value
            guard let self else { return }
            if !r.done.isEmpty { self.last = r.done; if self.notify { Toast.show("Sorted \(r.done.count) files", icon: "tray.and.arrow.down") } }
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
    override var settingsView: AnyView? { AnyView(TidyView(f: self).careControls()) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "auto-tidy.preview", title: "Tidy Downloads: Preview", icon: "tray.and.arrow.down") { [weak self] in guard let self else { return }; self.window.show("Tidy Downloads") { TidyView(f: self) }; self.showPreview() },
        QoLCommand(id: "auto-tidy.undo", title: "Undo Last Tidy", icon: "arrow.uturn.backward") { [weak self] in self?.undo() }] }
}
struct TidyView: View {
    @ObservedObject var f: AutoTidy
    var body: some View {
        let count = f.preview?.count ?? 0
        MainActionCard(count > 0 ? "\(count) file\(count == 1 ? "" : "s") ready to sort" : "Sort loose files into folders",
                       detail: "Preview first: you see where each file goes. Nothing is ever deleted or overwritten, and Undo puts files back.",
                       symbol: "tray.and.arrow.down", color: .blue) {
            if count > 0 { Button("Preview Again") { f.showPreview() }.disabled(!f.isRunning); Button("Sort \(count) Files", systemImage: "arrow.right.doc.on.clipboard") { f.tidy() }.primaryAction().disabled(!f.isRunning) }
            else { Button("Preview", systemImage: "eye") { f.showPreview() }.primaryAction().disabled(!f.isRunning) }
        }
        SettingsGroup("Preview") {
            if let p = f.preview {
                if p.isEmpty { EmptyStateView("Nothing to sort", message: "Every file already has a place, or is newer than the safety delay.", symbol: "checkmark.seal").bounceOnAppear() } else {
                    ScrollView { LazyVStack(alignment: .leading, spacing: 4) { ForEach(p, id: \.from) { m in
                        HStack { Image(nsImage: ReviewList.kindIcon(URL(fileURLWithPath: m.from))).resizable().frame(width: 16, height: 16).accessibilityHidden(true)
                            Text((m.from as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle); Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Label(((m.to as NSString).deletingLastPathComponent as NSString).lastPathComponent, systemImage: "folder.fill").foregroundStyle(.secondary); Spacer() }.streamIn() } } }.frame(height: min(260, CGFloat(p.count) * 22 + 8))
                }
            } else { HelpText("Preview to see which files would move, and where.") }
            if let m = f.message { StatusStrip(m, symbol: "checkmark.circle.fill", color: .green).bounceOnAppear().streamIn() }
            HStack { Spacer(); Button("Undo Last", systemImage: "arrow.uturn.backward") { f.undo() }.disabled(f.last.isEmpty || !f.isRunning) }
        }
        .springAnimation(value: f.preview?.count).springAnimation(value: f.message)
        SettingsGroup("Folders") {
            FolderPicker(paths: $f.folders)
        }
        SettingsGroup("Schedule") {
            SettingsRow("Tidy automatically", detail: "With the rules below. Nothing is ever deleted or overwritten.") { Toggle("Tidy automatically", isOn: Binding(get: { f.automatic }, set: f.setAutomatic)).toggleStyle(.switch) }
            SliderRow("Every", value: Binding(get: { f.interval }, set: f.setInterval), in: 1...24) { "\(Int($0)) h" }.disabled(!f.automatic)
            SettingsRow("Show a message after sorting") { Toggle("Show a message after sorting", isOn: $f.notify).toggleStyle(.switch) }
        }
        SettingsGroup("Rules", footer: "The first rule that fits is used. Separate file types with spaces. Folders are created inside the folder being tidied.") {
            ForEach($f.rules) { $r in
                HStack {
                    RemoveButton("rule \(r.name)") { Motion.animate { f.rules.removeAll { $0.id == r.id } } }
                    Toggle("Use rule \(r.name)", isOn: $r.on).labelsHidden()
                    TextField("Folder", text: $r.folder).frame(width: 110)
                    TextField("File types", text: Binding(get: { r.extensions.joined(separator: " ") }, set: { r.extensions = $0.lowercased().split { " ,.;".contains($0) }.map(String.init) }))
                    ValueStepper("after \(Int(r.minDays)) d", value: $r.minDays, in: 0...365).fixedSize()
                }.textFieldStyle(.roundedBorder).streamIn()
            }
            HStack { Button("Add Rule", systemImage: "plus") { Motion.animate { f.rules.append(TidyRule(name: "New", extensions: [], folder: "New Folder")) } }; Spacer(); Button("Reset Rules", systemImage: "arrow.uturn.backward") { Motion.animate { f.rules = Tidy.defaults } } }
        }
        SettingsGroup("Where files go", footer: "Folders are created inside the folder being tidied.") {
            SettingsRow("Sort into dated folders", detail: "Inside each rule's folder, by the date the file last changed, e.g. Images/2026-12.") {
                Picker("Sort into dated folders", selection: $f.dateFolders) { ForEach(TidyOptions.DateFolders.allCases) { Text($0.rawValue).tag($0) } }.fixedSize()
            }
            SettingsRow("Files no rule fits", detail: "Folder name, e.g. Other. Empty leaves them where they are. They move after a day; files without an extension always stay.") {
                TextField("Leave them", text: $f.unmatched).textFieldStyle(.roundedBorder).frame(width: 140)
            }
        }
        SettingsGroup("Safety", footer: "Names or patterns such as *.torrent or Invoice*, or full paths. Matching files are never moved.") {
            SliderRow("Leave files newer than", value: $f.minMinutes, in: 5...1440) { $0 < 60 ? "\(Int($0)) min" : String(format: "%.1f h", $0 / 60) }
            ListEditor(items: $f.ignore, placeholder: "Never move, e.g. *.torrent")
        }
    }
}

// MARK: - Trash reminder

@MainActor final class TrashReminder: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["trash-reminder.originals"] }
    @Setting("trash-reminder.gigabytes") var gigabytes = 5.0
    @Setting("trash-reminder.interval") var interval = 6.0
    @Setting("trash-reminder.repeat") var repeatHours = 24.0
    @Setting("trash-reminder.count-on") var countOn = false
    @Setting("trash-reminder.count") var countLimit = 500.0
    @Setting("trash-reminder.style") var style = NoticeStyle.toast
    @Published private(set) var size: Int64?
    @Published private(set) var count = 0
    private let ticker = Ticker()
    private var reminded = Date.distantPast
    let tweaks = TweakEngine([Tweak(id: "trash30", title: "Remove items after 30 days", detail: "Finder's own setting: permanently deletes items that have been in the Trash for 30 days.", domain: "com.apple.finder", key: "FXRemoveOldTrashItems", on: .bool(true), effect: .finder, group: "Automatic emptying")], key: "trash-reminder.originals")
    init() { super.init(FeatureInfo(id: "trash-reminder", title: "Trash Reminder", summary: "Reminds you when the Trash grows large, and can let Finder empty old items by itself.", icon: "trash.circle", category: .cleanup, permissions: [.fullDiskAccess], keywords: ["empty trash", "trash size"],
        limitations: "macOS only shows apps the Trash with Full Disk Access. Trash folders on external disks are not counted.")) }
    // `start()` runs before the registry marks the feature running, so the timer is started without the `isRunning` check.
    override func start() throws { guard !Settings.isTesting else { return }; check(); sync(starting: true) }
    override func stop() { ticker.stop() }
    private func sync(starting: Bool = false) { guard starting || isRunning, !Settings.isTesting else { return }; ticker.start(every: max(1, interval) * 3600) { [weak self] in self?.check() } }
    func setInterval(_ h: Double) { interval = h.rounded(); sync() }
    override func settingsDidReset() { reminded = .distantPast }
    /// The reminder to show, or nil. Size and count limits are independent; reminders are spaced by `repeatHours`.
    nonisolated static func reminder(size: Int64, count: Int, gigabytes: Double, countLimit: Int?, last: Date, now: Date, repeatHours: Double) -> String? {
        guard now.timeIntervalSince(last) >= max(1, repeatHours) * 3600 else { return nil }
        let big = Double(size) > gigabytes * 1e9, many = countLimit.map { count > $0 } ?? false
        guard big || many else { return nil }
        return many && !big ? "The Trash holds \(count) items (\(size.fileSize))" : "The Trash holds \(size.fileSize)"
    }
    /// `announce`: show the fresh result (for the command), not whatever was measured last time.
    func check(announce: Bool = false) {
        Task { [weak self] in
            let r = await Task.detached(priority: .utility) { () -> (Int64, Int)? in
                let t = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
                return DiskScan.isBlocked(t) ? nil : (DiskScan.summary(t).bytes, DiskScan.children(t).filter { $0.lastPathComponent != ".DS_Store" }.count)
            }.value
            guard let self, self.isRunning || r == nil else { return }
            self.size = r?.0; self.count = r?.1 ?? 0
            if announce { Toast.show(r.map { "The Trash holds \($0.0.fileSize)" } ?? "The Trash could not be measured: Full Disk Access is needed.", icon: "trash") }
            if let s = r?.0, let m = Self.reminder(size: s, count: self.count, gigabytes: self.gigabytes, countLimit: self.countOn ? Int(self.countLimit) : nil, last: self.reminded, now: Date(), repeatHours: self.repeatHours) {
                self.reminded = Date(); self.style.post(id: "trash-reminder.full", title: m, body: "Empty it in Finder to free the space.", icon: "trash")
            }
        }
    }
    override var settingsView: AnyView? { AnyView(TrashReminderView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "trash-reminder.check", title: "Check Trash Size", icon: "trash.circle") { [weak self] in self?.reminded = .distantPast; self?.check(announce: true) }] }
}
struct TrashReminderView: View {
    @ObservedObject var f: TrashReminder
    var body: some View {
        MainActionCard(f.size.map { "The Trash holds \($0.fileSize)" } ?? "The Trash is not measured yet",
                       detail: f.size == nil ? "It is measured in the background while this feature is on." : "\(f.count) item\(f.count == 1 ? "" : "s"). Emptying goes through Finder and asks first.",
                       symbol: "trash.fill", color: .gray) {
            Button("Empty…", systemImage: "trash") { TrashControl.emptyWithConfirmation() }.destructiveAction()
        }.numericTransition().springAnimation(value: f.size)
        SettingsGroup("When to remind", footer: "Emptying always goes through Finder and asks first.") {
            SliderRow("Remind me above", value: $f.gigabytes, in: 1...50) { "\(Int($0)) GB" }
            SettingsRow("Also remind by number of items", detail: "Many small files can slow Finder down even when they take little space.") { Toggle("Also remind by number of items", isOn: $f.countOn).toggleStyle(.switch) }
            if f.countOn { SliderRow("More than", value: Binding(get: { f.countLimit }, set: { f.countLimit = ($0 / 50).rounded() * 50 }), in: 50...5000) { "\(Int($0)) items" }.streamIn() }
        }.springAnimation(value: f.countOn)
        SettingsGroup("Schedule") {
            SliderRow("Measure every", value: Binding(get: { f.interval }, set: f.setInterval), in: 1...24) { "\(Int($0)) h" }
            SliderRow("Remind at most every", value: Binding(get: { f.repeatHours }, set: { f.repeatHours = $0.rounded() }), in: 1...168) { $0 < 48 ? "\(Int($0)) h" : "\(Int($0 / 24)) d" }
            SettingsRow("Remind with") { Picker("Remind with", selection: $f.style) { ForEach(NoticeStyle.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
        }
        TweakList(engine: f.tweaks)
    }
}

// MARK: - Small junk

struct JunkOptions: Sendable, Equatable {
    var dsStore = true, windows = true, appleDouble = false
    /// Tick .DS_Store and Thumbs.db after a scan.
    var preselect = true
    /// Patterns (see PathRules) that are never listed; matching folders are not entered.
    var excluded: [String] = []
}
enum JunkFinder {
    /// `.DS_Store`, Windows thumbnails and folders holding nothing else. Packages and version-control folders are not entered.
    static func scan(_ root: URL, emptyFolders: Bool, options o: JunkOptions = JunkOptions()) -> [CareItem] {
        var out: [CareItem] = [], counts: [String: Int] = [:]
        DiskScan.walk(root.path) { e, info in
            if Task.isCancelled { return false }
            let p = DiskScan.path(e), name = (p as NSString).lastPathComponent, parent = (p as NSString).deletingLastPathComponent
            switch info {
            case FTS_D:
                if e.pointee.fts_level > 0, name.hasPrefix(".") || PathRules.matches(p, o.excluded) || DiskScan.packageExtensions.contains((name as NSString).pathExtension.lowercased()) { counts[p] = 1; DiskScan.skip(e) } // counts as content: fts still reports leaving it
            case FTS_DP where e.pointee.fts_level > 0:
                if counts.removeValue(forKey: p) ?? 0 == 0 {
                    if emptyFolders, !PathRules.matches(p, o.excluded) { out.append(CareItem(url: URL(fileURLWithPath: p), group: "Empty folders", why: "Contains no files.")) } else { counts[parent, default: 0] += 1 }
                } else { counts[parent, default: 0] += 1 }
            case FTS_DNR: counts[p, default: 0] += 1; counts[parent, default: 0] += 1
            case FTS_F where [".DS_Store", "Thumbs.db", "desktop.ini"].contains(name):
                // Junk counts as nothing for empty folders even when it is not listed.
                guard name == ".DS_Store" ? o.dsStore : o.windows, !PathRules.matches(p, o.excluded) else { break }
                out.append(CareItem(url: URL(fileURLWithPath: p), group: "View settings files", why: name == ".DS_Store" ? "Finder's view settings for this folder. Finder creates it again when needed." : "Left by Windows.", size: Int64(e.pointee.fts_statp.pointee.st_blocks) * 512, preselected: o.preselect && name != "desktop.ini"))
            case FTS_F where name.hasPrefix("._") && name.count > 2:
                counts[parent, default: 0] += 1
                guard o.appleDouble, !PathRules.matches(p, o.excluded) else { break }
                let main = String(name.dropFirst(2)), orphan = !FileManager.default.fileExists(atPath: (parent as NSString).appendingPathComponent(main))
                out.append(CareItem(url: URL(fileURLWithPath: p), group: "AppleDouble files", why: orphan ? "Mac metadata for “\(main)”, which is gone." : "Mac metadata (icons, tags, Finder info) for “\(main)” on a disk that cannot store it.", size: Int64(e.pointee.fts_statp.pointee.st_blocks) * 512))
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
    @Setting("junk-files.ds-store") var dsStore = true
    @Setting("junk-files.windows") var windows = true
    @Setting("junk-files.apple-double") var appleDouble = false
    @Setting("junk-files.preselect") var preselect = true
    @Setting("junk-files.excluded") var excluded: [String] = []
    @Setting("junk-files.folders") var savedFolders: [String] = []
    var options: JunkOptions { JunkOptions(dsStore: dsStore, windows: windows, appleDouble: appleDouble, preselect: preselect, excluded: excluded) }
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
    func scan(_ u: URL) { folder = u; let e = emptyFolders, o = options; review.scan("Looking in \(u.lastPathComponent)…") { (JunkFinder.scan(u, emptyFolders: e, options: o), []) } }
    override var settingsView: AnyView? { AnyView(JunkView(f: self).careControls()) }
}
struct JunkView: View {
    @ObservedObject var f: JunkFiles
    var body: some View {
        SettingsGroup("Where", footer: "Pick a disk or folder to scan. Nothing moves until you review the list.") {
            ForEach(f.volumes, id: \.self) { v in
                HStack { Label { Text(v.lastPathComponent) } icon: { IconTile("externaldrive.fill", color: .orange, size: 22) }; Spacer(); Button("Scan", systemImage: "magnifyingglass") { f.scan(v) }.primaryAction() }.streamIn()
            }
            if f.volumes.isEmpty { Label("No external disks are connected.", systemImage: "externaldrive.badge.xmark").foregroundStyle(.secondary) }
            ForEach(f.savedFolders, id: \.self) { p in
                HStack { Label { Text((p as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle) } icon: { IconTile("folder.fill", color: .blue, size: 22) }; Spacer(); Button("Scan") { f.scan(URL(fileURLWithPath: p)) } }.streamIn()
            }
            Button("Choose Folder…", systemImage: "folder") { if let u = pickFolder() { f.scan(u) } }
        }.disabled(!f.isRunning).springAnimation(value: f.volumes)
        SettingsGroup("Found") { ReviewList(model: f.review, empty: "Nothing to clean.", confirmTitle: "Move these to the Trash?", showsEmptyTrash: false) }
        SettingsGroup("What to look for") {
            SettingsRow(".DS_Store files", detail: "Finder's view settings. Finder makes them again when needed.") { Toggle(".DS_Store files", isOn: $f.dsStore).toggleStyle(.switch) }
            SettingsRow("Windows files", detail: "Thumbs.db and desktop.ini.") { Toggle("Windows files", isOn: $f.windows).toggleStyle(.switch) }
            SettingsRow("AppleDouble files (._name)", detail: "Mac metadata on USB sticks and network disks formatted for Windows. Never ticked for you: they hold tags and icons.") { Toggle("AppleDouble files", isOn: $f.appleDouble).toggleStyle(.switch) }
            SettingsRow("Also list empty folders", detail: "Never ticked for you: some apps expect their folders.") { Toggle("Also list empty folders", isOn: $f.emptyFolders).toggleStyle(.switch) }
        }
        SettingsGroup("Saved folders", footer: "Shown above with a Scan button.") { ListEditor(items: $f.savedFolders, placeholder: "Folder path", folders: true) }
        SettingsGroup("Safety", footer: "Names or patterns such as .git or Backup*, or full paths. Matching files are not listed and matching folders are not entered.") {
            SettingsRow("Tick .DS_Store and Thumbs.db after a scan", detail: "Off: nothing is ticked until you choose.") { Toggle("Tick after a scan", isOn: $f.preselect).toggleStyle(.switch) }
            ListEditor(items: $f.excluded, placeholder: "Leave alone, e.g. Backup*", folders: true)
        }
    }
}

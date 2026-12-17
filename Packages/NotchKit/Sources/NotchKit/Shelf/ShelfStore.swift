import AppKit
import QuickLookThumbnailing
import QoLCore

struct ShelfItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var bookmark: Data
    var name: String
    /// Created by the shelf from dropped text, links or images; goes to the Trash when removed.
    var owned = false
    var added = Date()
}

/// Files on the shelf, remembered by bookmark so that moving or renaming them does not lose them.
@MainActor
final class ShelfStore: ObservableObject {
    @Published private(set) var items: [ShelfItem] = []
    @Published var selection = Set<UUID>()
    private(set) var urls: [UUID: URL] = [:]
    let folder: URL
    private var index: URL { folder.appendingPathComponent("shelf.json") }
    var files: URL { folder.appendingPathComponent("Files", isDirectory: true) }

    init(folder: URL = Settings.supportDirectory.appendingPathComponent("Shelf", isDirectory: true)) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        load()
    }

    func load() {
        guard let d = try? Data(contentsOf: index), let saved = try? JSONDecoder().decode([ShelfItem].self, from: d) else { return }
        items = saved; refresh()
    }
    private func save() {
        do { try JSONEncoder().encode(items).write(to: index, options: .atomic) } catch { Log.error("shelf: \(error.localizedDescription)") }
    }
    /// Resolves bookmarks again and forgets files that are gone. Files on disconnected volumes stay.
    func refresh() {
        var kept: [ShelfItem] = [], changed = false
        for var i in items {
            var stale = false
            let found = try? URL(resolvingBookmarkData: i.bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard let u = found, FileManager.default.fileExists(atPath: u.path) else {
                // Gone for good, or only its disk? The bookmark still knows the old path.
                let path = found?.path ?? URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: i.bookmark)?.path ?? "/"
                let c = (path as NSString).pathComponents, volume = c.count > 2 && c[1] == "Volumes" ? "/Volumes/" + c[2] : "/"
                if FileManager.default.fileExists(atPath: volume) { changed = true } else { urls[i.id] = nil; kept.append(i) }
                continue
            }
            if stale, let b = try? u.bookmarkData() { i.bookmark = b; changed = true }
            if i.name != u.lastPathComponent { i.name = u.lastPathComponent; changed = true }
            urls[i.id] = u; kept.append(i)
        }
        if kept != items { items = kept }
        if changed { save() }
        selection.formIntersection(kept.map(\.id))
    }

    @discardableResult
    func add(_ new: [URL], owned: Bool = false) -> Int {
        var n = 0
        for u in new {
            let u = u.standardizedFileURL
            guard !urls.values.contains(u), let b = try? u.bookmarkData() else { continue }
            let i = ShelfItem(bookmark: b, name: u.lastPathComponent, owned: owned)
            items.append(i); urls[i.id] = u; n += 1
        }
        if n > 0 { save() }
        return n
    }
    func remove(_ ids: Set<UUID>) {
        let gone = items.filter { ids.contains($0.id) }
        let mine = gone.filter(\.owned).compactMap { urls[$0.id] }.filter { $0.path.hasPrefix(files.path + "/") }
        items.removeAll { ids.contains($0.id) }
        ids.forEach { urls[$0] = nil }
        selection.subtract(ids); save()
        if !mine.isEmpty { SafeFiles.trash(mine) }
    }

    /// Selected items, or everything when nothing is selected.
    var target: [ShelfItem] { selection.isEmpty ? items : items.filter { selection.contains($0.id) } }
    func urls(_ i: [ShelfItem]) -> [URL] { i.compactMap { urls[$0.id] } }

    /// A name that is not taken in `dir`: "Note.txt", "Note 2.txt"…
    static func free(_ name: String, in dir: URL) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let base = (safe as NSString).deletingPathExtension, ext = (safe as NSString).pathExtension
        var u = dir.appendingPathComponent(safe), n = 2
        while FileManager.default.fileExists(atPath: u.path) { u = dir.appendingPathComponent("\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")); n += 1 }
        return u
    }

    // MARK: Pasteboard

    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .string, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) }

    /// Files first, then promised files (Photos, Mail, browsers), then images, links and text.
    func accept(_ pb: NSPasteboard) -> Bool {
        if let u = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !u.isEmpty { add(u); return true }
        if let p = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver], !p.isEmpty {
            for r in p {
                r.receivePromisedFiles(atDestination: files, options: [:], operationQueue: .main) { [weak self] u, e in
                    MainActor.assumeIsolated {
                        if let e { Toast.show("Could not receive file: \(e.localizedDescription)", icon: "exclamationmark.triangle") } else { self?.add([u], owned: true) }
                    }
                }
            }
            return true
        }
        do {
            if let d = pb.data(forType: .png) ?? pb.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
                let u = Self.free("Image.png", in: files); try d.write(to: u); add([u], owned: true); return true
            }
            if let s = pb.string(forType: .URL) ?? pb.string(forType: .string), !s.isEmpty {
                if let link = URL(string: s), link.scheme == "http" || link.scheme == "https" {
                    let u = Self.free("\(link.host ?? "Link").webloc", in: files)
                    try PropertyListSerialization.data(fromPropertyList: ["URL": s], format: .xml, options: 0).write(to: u); add([u], owned: true)
                } else {
                    let first = s.split(whereSeparator: \.isNewline).first.map { String($0.prefix(40)).trimmingCharacters(in: .whitespaces) } ?? ""
                    let u = Self.free((first.isEmpty ? "Text" : first.trimmingCharacters(in: ["."])) + ".txt", in: files)
                    try s.write(to: u, atomically: true, encoding: .utf8); add([u], owned: true)
                }
                return true
            }
        } catch { Toast.show("Could not keep that: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
        return false
    }

    // MARK: Zip

    /// Arguments for `tar`, which writes real zip files and takes entries from different folders.
    static func zipArguments(_ u: [URL], to out: URL) throws -> [String] {
        guard !u.isEmpty else { throw FeatureError("Nothing to compress.") }
        guard Set(u.map { $0.lastPathComponent.lowercased() }).count == u.count else { throw FeatureError("Two of these files have the same name. Compress them separately.") }
        // "./" keeps names starting with "-" or "@" from being read as options.
        return ["--format", "zip", "-cf", out.path] + u.flatMap { ["-C", $0.deletingLastPathComponent().path, "./" + $0.lastPathComponent] }
    }
    func zip(_ u: [URL]) async throws -> URL {
        let name = u.count == 1 ? u[0].deletingPathExtension().lastPathComponent : "Archive"
        let out = Self.free(name + ".zip", in: files)
        let r = await Shell.run("/usr/bin/tar", try Self.zipArguments(u, to: out), timeout: 600)
        guard r.ok else { throw FeatureError(r.stderr.isEmpty ? "Compressing failed." : r.stderr) }
        add([out], owned: true)
        return out
    }
}

/// Notices the pointer being shaken: several quick changes of direction.
struct ShakeDetector {
    var turns = 4, window = 0.7, travel: CGFloat = 28
    private var last: CGFloat?, origin: CGFloat = 0, direction: CGFloat = 0
    private var times: [Double] = []
    init() {}
    mutating func reset() { last = nil; direction = 0; times = [] }
    /// True once per shake.
    mutating func move(x: CGFloat, at t: Double) -> Bool {
        guard let l = last else { last = x; origin = x; return false }
        last = x
        let d: CGFloat = x > l ? 1 : x < l ? -1 : 0
        guard d != 0 else { return false }
        if d != direction {
            if direction != 0, abs(l - origin) >= travel { times.append(t) }
            direction = d; origin = l
        }
        times.removeAll { t - $0 > window }
        guard times.count >= turns else { return false }
        times = []; return true
    }
}

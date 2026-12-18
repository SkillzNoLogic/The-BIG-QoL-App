import AppKit
import QuickLookThumbnailing
import QoLCore

/// Where an item is shown: the notch shelf, or the floating basket.
enum ShelfPlace: String, Codable, CaseIterable, Identifiable {
    case shelf, basket
    var id: String { rawValue }
    var title: String { self == .shelf ? "Shelf" : "Basket" }
}

struct ShelfItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var bookmark: Data
    var name: String
    /// Created by the shelf (dropped text, links, images, promised files); goes to the Trash when removed.
    var owned = false
    var added = Date()
    var place = ShelfPlace.shelf

    enum CodingKeys: String, CodingKey { case id, bookmark, name, owned, added, place }
}

extension ShelfItem {
    /// Lists saved before the basket existed have no `place`.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        bookmark = try c.decode(Data.self, forKey: .bookmark)
        name = try c.decode(String.self, forKey: .name)
        owned = try c.decodeIfPresent(Bool.self, forKey: .owned) ?? false
        added = try c.decodeIfPresent(Date.self, forKey: .added) ?? Date()
        place = try c.decodeIfPresent(ShelfPlace.self, forKey: .place) ?? .shelf
    }
}

/// Files on the shelf and in the basket, remembered by bookmark so that moving or renaming them does not lose them.
@MainActor
final class ShelfStore: ObservableObject {
    /// Shelf and basket together. Every file is in one place only.
    @Published private(set) var all: [ShelfItem] = []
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

    /// The notch shelf.
    var items: [ShelfItem] { all.filter { $0.place == .shelf } }
    var basket: [ShelfItem] { all.filter { $0.place == .basket } }
    func items(in p: ShelfPlace) -> [ShelfItem] { p == .shelf ? items : basket }

    func load() {
        guard let d = try? Data(contentsOf: index), let saved = try? JSONDecoder().decode([ShelfItem].self, from: d) else { return }
        all = saved; refresh()
    }
    private func save() {
        do { try JSONEncoder().encode(all).write(to: index, options: .atomic) } catch { Log.error("shelf: \(error.localizedDescription)") }
    }
    /// Resolves bookmarks again and forgets files that are gone. Files on disconnected volumes stay.
    func refresh() {
        var kept: [ShelfItem] = [], changed = false
        for var i in all {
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
        if kept != all { all = kept }
        if changed { save() }
        selection.formIntersection(kept.map(\.id))
    }

    /// Adds files to `place`. A file that is already in the other place moves over. Returns how many arrived.
    @discardableResult
    func add(_ new: [URL], owned: Bool = false, to place: ShelfPlace = .shelf) -> Int {
        var n = 0, moved = Set<UUID>()
        for u in new {
            let u = u.standardizedFileURL
            if let id = urls.first(where: { $0.value == u })?.key {
                if let i = all.firstIndex(where: { $0.id == id }), all[i].place != place { moved.insert(id); n += 1 }
                continue
            }
            guard let b = try? u.bookmarkData() else { continue }
            let i = ShelfItem(bookmark: b, name: u.lastPathComponent, owned: owned, place: place)
            all.append(i); urls[i.id] = u; n += 1
        }
        if !moved.isEmpty { move(moved, to: place) } else if n > 0 { save() }
        return n
    }
    func move(_ ids: Set<UUID>, to place: ShelfPlace) {
        var a = all
        for i in a.indices where ids.contains(a[i].id) { a[i].place = place }
        // Moved items go to the end, as if just dropped.
        a = a.filter { !ids.contains($0.id) } + a.filter { ids.contains($0.id) }
        guard a != all else { return }
        all = a
        if place == .basket { selection.subtract(ids) }
        save()
    }
    func remove(_ ids: Set<UUID>) {
        let gone = all.filter { ids.contains($0.id) }
        let mine = gone.filter(\.owned).compactMap { urls[$0.id] }.filter { $0.path.hasPrefix(files.path + "/") }
        all.removeAll { ids.contains($0.id) }
        ids.forEach { urls[$0] = nil }
        selection.subtract(ids); save()
        if !mine.isEmpty { SafeFiles.trash(mine) }
    }

    /// Selected shelf items, or the whole shelf when nothing is selected.
    var target: [ShelfItem] { selection.isEmpty ? items : items.filter { selection.contains($0.id) } }
    func urls(_ i: [ShelfItem]) -> [URL] { i.compactMap { urls[$0.id] } }

    /// A name that is not taken in `dir`: "Note.txt", "Note 2.txt", "Backup 2.tar.gz"…
    nonisolated static func free(_ name: String, in dir: URL) -> URL {
        let (base, ext) = split(name)
        var u = dir.appendingPathComponent(base + ext), n = 2
        while FileManager.default.fileExists(atPath: u.path) { u = dir.appendingPathComponent("\(base) \(n)\(ext)"); n += 1 }
        return u
    }
    /// Safe file name split into base and extension (with its dot). Keeps double extensions such as ".tar.gz" together.
    nonisolated static func split(_ name: String) -> (String, String) {
        var safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        if safe.isEmpty || safe == "." || safe == ".." { safe = "Untitled" }
        let lower = safe.lowercased()
        for d in [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"] where lower.hasSuffix(d) && lower.count > d.count {
            return (String(safe.dropLast(d.count)), String(safe.suffix(d.count)))
        }
        let ext = (safe as NSString).pathExtension, base = (safe as NSString).deletingPathExtension
        return ext.isEmpty || base.isEmpty ? (safe, "") : (base, "." + ext)
    }
    /// Reserves a free name by creating it (an empty file or folder) so that nothing else can take it. Never overwrites.
    nonisolated static func claim(_ name: String, in dir: URL, directory: Bool = false) throws -> URL {
        for _ in 0..<50 {
            let u = free(name, in: dir)
            if directory {
                do { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false); return u }
                catch CocoaError.fileWriteFileExists { continue }
            } else {
                let fd = open(u.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
                if fd >= 0 { close(fd); return u }
                if errno == EEXIST { continue }
                throw FeatureError("Cannot write in \(dir.lastPathComponent): \(String(cString: strerror(errno)))")
            }
        }
        throw FeatureError("No free name for \(name) in \(dir.lastPathComponent).")
    }
    /// Copies without overwriting: takes the next free name when the first is taken.
    nonisolated static func copy(_ src: URL, into dir: URL) throws -> URL {
        for _ in 0..<50 {
            let u = free(src.lastPathComponent, in: dir)
            do { try FileManager.default.copyItem(at: src, to: u); return u }
            catch CocoaError.fileWriteFileExists { continue }
        }
        throw FeatureError("No free name for \(src.lastPathComponent) in \(dir.lastPathComponent).")
    }
    /// Results go next to the original when that folder is writable, otherwise into the shelf's own folder.
    func outputFolder(for u: URL) -> (URL, owned: Bool) {
        let parent = u.deletingLastPathComponent()
        return FileManager.default.isWritableFile(atPath: parent.path) ? (parent, false) : (files, true)
    }

    // MARK: Pasteboard

    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .string, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) }

    /// Files first, then promised files (Photos, Mail, browsers), then images, links and text.
    func accept(_ pb: NSPasteboard, into place: ShelfPlace = .shelf) -> Bool {
        if let u = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !u.isEmpty { add(u, to: place); return true }
        if let p = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver], !p.isEmpty {
            for r in p {
                r.receivePromisedFiles(atDestination: files, options: [:], operationQueue: .main) { [weak self] u, e in
                    MainActor.assumeIsolated {
                        if let e { Toast.show("Could not receive file: \(e.localizedDescription)", icon: "exclamationmark.triangle") } else { self?.add([u], owned: true, to: place) }
                    }
                }
            }
            return true
        }
        do {
            if let d = pb.data(forType: .png) ?? pb.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
                let u = Self.free("Image.png", in: files); try d.write(to: u, options: .withoutOverwriting); add([u], owned: true, to: place); return true
            }
            if let s = pb.string(forType: .URL) ?? pb.string(forType: .string), !s.isEmpty {
                if let link = URL(string: s), link.scheme == "http" || link.scheme == "https" {
                    let u = Self.free("\(link.host ?? "Link").webloc", in: files)
                    try PropertyListSerialization.data(fromPropertyList: ["URL": s], format: .xml, options: 0).write(to: u, options: .withoutOverwriting); add([u], owned: true, to: place)
                } else {
                    let first = s.split(whereSeparator: \.isNewline).first.map { String($0.prefix(40)).trimmingCharacters(in: .whitespaces) } ?? ""
                    let u = Self.free((first.isEmpty ? "Text" : first.trimmingCharacters(in: ["."])) + ".txt", in: files)
                    try Data(s.utf8).write(to: u, options: .withoutOverwriting); add([u], owned: true, to: place)
                }
                return true
            }
        } catch { Toast.show("Could not keep that: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
        return false
    }

    // MARK: Zip and unzip, next to the originals

    /// Arguments for `tar`, which writes real zip files and takes entries from different folders.
    static func zipArguments(_ u: [URL], to out: URL) throws -> [String] {
        guard !u.isEmpty else { throw FeatureError("Nothing to compress.") }
        guard Set(u.map { $0.lastPathComponent.lowercased() }).count == u.count else { throw FeatureError("Two of these files have the same name. Compress them separately.") }
        // "./" keeps names starting with "-" or "@" from being read as options.
        return ["--format", "zip", "-cf", out.path] + u.flatMap { ["-C", $0.deletingLastPathComponent().path, "./" + $0.lastPathComponent] }
    }
    /// One item: `ditto`, which keeps Finder metadata the way Archive Utility does. Several: `tar`.
    /// The archive goes next to the first item, under a name nothing else has.
    func zip(_ u: [URL], place: ShelfPlace = .shelf) async throws -> URL {
        guard let first = u.first else { throw FeatureError("Nothing to compress.") }
        let args: (URL) throws -> [String] = u.count == 1
            ? { ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, $0.path] }
            : { try Self.zipArguments(u, to: $0) }
        _ = try args(first) // Fails before anything is written when names clash.
        let (dir, owned) = outputFolder(for: first)
        let name = u.count == 1 ? first.lastPathComponent : "Archive"
        let out = try Self.claim(name + ".zip", in: dir)
        let r = await Shell.run(u.count == 1 ? "/usr/bin/ditto" : "/usr/bin/tar", try args(out), timeout: 600)
        guard r.ok else { SafeFiles.trash([out]); throw FeatureError(r.stderr.isEmpty ? "Compressing failed." : r.stderr) }
        add([out], owned: owned, to: place)
        return out
    }

    /// How to expand an archive without touching anything that exists.
    enum UnzipPlan: Equatable {
        /// The archive holds one file or folder: extract right next to it when that name is free.
        case beside(String, folder: Bool)
        /// Anything else goes into a new folder named after the archive.
        case newFolder
    }
    nonisolated static func unzipPlan(entries: [String]) throws -> UnzipPlan {
        let paths = entries.map { $0.replacingOccurrences(of: "\\", with: "/") }.filter { !$0.isEmpty }
        if paths.contains(where: { $0.hasPrefix("/") || $0.split(separator: "/").contains("..") }) { throw FeatureError("This archive has paths that point outside of it, so it was not expanded.") }
        let parts = paths.map { $0.split(separator: "/", omittingEmptySubsequences: true) }.filter { $0.first.map { $0 != "__MACOSX" } ?? false }
        let tops = Set(parts.compactMap { $0.first.map(String.init) })
        guard tops.count == 1, let top = tops.first, top != "." else { return .newFolder }
        let folder = parts.contains { $0.count > 1 } || paths.contains { $0 == top + "/" }
        return .beside(top, folder: folder)
    }
    /// Expands next to the archive with `ditto`. Returns the new file or folder.
    func unzip(_ zip: URL, place: ShelfPlace = .shelf) async throws -> URL {
        let list = await Shell.run("/usr/bin/zipinfo", ["-1", zip.path], timeout: 60)
        guard list.ok else { throw FeatureError("\(zip.lastPathComponent) is not a zip archive that can be read.") }
        let plan = try Self.unzipPlan(entries: list.stdout.split(whereSeparator: \.isNewline).map(String.init))
        let (dir, owned) = outputFolder(for: zip)
        let made: URL, into: URL
        // Claiming the name first makes sure ditto only ever writes into something new and empty.
        if case .beside(let name, let folder) = plan, let u = Self.claimExact(name, in: dir, directory: folder) {
            made = u; into = dir
        } else {
            made = try Self.claim(zip.deletingPathExtension().lastPathComponent, in: dir, directory: true); into = made
        }
        let r = await Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, into.path], timeout: 600)
        guard r.ok else { SafeFiles.trash([made]); throw FeatureError(r.stderr.isEmpty ? "Expanding failed." : r.stderr) }
        add([made], owned: owned, to: place)
        return made
    }
    /// Creates exactly this name, or nil when it is taken.
    nonisolated private static func claimExact(_ name: String, in dir: URL, directory: Bool) -> URL? {
        let u = dir.appendingPathComponent(name)
        if directory { return (try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: false)) == nil ? nil : u }
        let fd = open(u.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        guard fd >= 0 else { return nil }
        close(fd); return u
    }
}

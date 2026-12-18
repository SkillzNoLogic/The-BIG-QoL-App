import Foundation
import QoLCore

/// A folder the user chose: pinned to the shelf as a drop target, or watched for new files.
struct ShelfFolder: Codable, Identifiable, Equatable {
    var id = UUID()
    var bookmark: Data?
    var path: String
    /// For watched folders: where new files go.
    var into = ShelfPlace.shelf

    init(url: URL, into: ShelfPlace = .shelf) {
        let u = url.standardizedFileURL
        path = u.path; bookmark = try? u.bookmarkData(); self.into = into
    }
    var name: String { FileManager.default.displayName(atPath: path) }
    /// Where the folder is now: bookmarks follow renames and moves.
    var url: URL? {
        var stale = false
        if let b = bookmark, let u = try? URL(resolvingBookmarkData: b, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) { return u }
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }
}

extension Array where Element == ShelfFolder {
    /// False when the folder is already in the list.
    @discardableResult
    mutating func add(_ u: URL, into: ShelfPlace = .shelf) -> Bool {
        let f = ShelfFolder(url: u, into: into)
        guard !contains(where: { $0.path == f.path }) else { return false }
        append(f); return true
    }
}

/// What changed in a watched folder between two looks, ignoring files that are still being written.
struct FolderScan {
    struct Entry: Equatable, Sendable { var size: Int64; var modified: Double }
    private(set) var known: Set<String> = []
    private(set) var pending: [String: Entry] = [:]
    var hasPending: Bool { !pending.isEmpty }

    /// Extensions of downloads and copies in progress (Chrome, Safari, Firefox, Opera, torrents, FTP clients…).
    static let partial: Set<String> = ["crdownload", "download", "part", "partial", "opdownload", "tmp", "temp", "!ut", "!qb", "aria2", "filepart", "dtapart", "inprogress"]

    static func isPartial(_ name: String) -> Bool {
        if name.hasPrefix(".") || name.hasPrefix("~$") { return true }
        return partial.contains((name as NSString).pathExtension.lowercased())
    }
    /// Partial downloads, and the empty placeholder some browsers create next to them under the final name.
    static func ignored(_ name: String, among e: [String: Entry]) -> Bool {
        isPartial(name) || partial.contains { e[name + "." + $0] != nil }
    }

    /// What is there to begin with is not new.
    mutating func prime(_ e: [String: Entry]) { known = Set(e.keys); pending = [:] }

    /// Returns new names that have stopped changing since the previous look.
    mutating func scan(_ e: [String: Entry]) -> [String] {
        known.formIntersection(e.keys)
        pending = pending.filter { e[$0.key] != nil }
        var ready: [String] = []
        for (name, entry) in e.sorted(by: { $0.key < $1.key }) where !known.contains(name) {
            if Self.ignored(name, among: e) { pending[name] = nil; continue }
            if pending[name] == entry { ready.append(name); known.insert(name); pending[name] = nil } else { pending[name] = entry }
        }
        return ready
    }
}

/// Coalesces bursts of events: fires `delay` after the last one, but never later than `maxWait` after the first.
struct Debounce {
    var delay: Double, maxWait: Double
    private(set) var first: Double?, last: Double?
    init(delay: Double, maxWait: Double) { self.delay = delay; self.maxWait = maxWait }
    mutating func event(at t: Double) { if first == nil { first = t }; last = t }
    var deadline: Double? {
        guard let f = first, let l = last else { return nil }
        return min(l + delay, f + maxWait)
    }
    func due(at t: Double) -> Bool { deadline.map { t >= $0 } ?? false }
    mutating func fired() { first = nil; last = nil }
}

/// Watches one folder (not its subfolders) with a kernel event source and reports new, finished files.
final class FolderWatcher: @unchecked Sendable {
    let url: URL
    private let q = DispatchQueue(label: "file-shelf.watch", qos: .utility)
    private let found: @Sendable ([URL]) -> Void
    private let settle: Double
    // Only touched on `q`.
    private var source: DispatchSourceFileSystemObject?
    private var scan = FolderScan()
    private var debounce: Debounce
    private var work: DispatchWorkItem?
    private var stopped = false

    init(url: URL, delay: Double = 0.8, maxWait: Double = 4, settle: Double = 1.2, found: @escaping @Sendable ([URL]) -> Void) {
        self.url = url; self.settle = settle; self.found = found
        debounce = Debounce(delay: delay, maxWait: maxWait)
    }

    /// Opens the folder on the watcher's queue: for Downloads, Desktop and Documents macOS may first ask the user,
    /// and that must not hold up the main thread. `failed` is called on that queue when the folder cannot be watched.
    func start(failed: @escaping @Sendable (String) -> Void = { _ in }) {
        q.async { [self] in
            guard !stopped else { return }
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { failed("Cannot watch \(url.lastPathComponent): \(String(cString: strerror(errno)))"); return }
            let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .link], queue: q)
            s.setEventHandler { [weak self] in self?.changed() }
            s.setCancelHandler { close(fd) }
            scan.prime(Self.list(url))
            source = s; s.resume()
        }
    }
    func stop() {
        q.async { [self] in
            stopped = true
            work?.cancel(); work = nil
            source?.cancel(); source = nil
        }
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }
    private func changed() {
        guard !stopped else { return }
        debounce.event(at: Self.now)
        schedule(at: debounce.deadline ?? Self.now)
    }
    private func schedule(at t: Double) {
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.look() }
        work = w
        q.asyncAfter(deadline: .now() + max(0, t - Self.now), execute: w)
    }
    private func look() {
        guard !stopped else { return }
        debounce.fired(); work = nil
        let ready = scan.scan(Self.list(url))
        if !ready.isEmpty { found(ready.map { url.appendingPathComponent($0) }) }
        // Files still being written: look again once they had time to settle.
        if scan.hasPending { schedule(at: Self.now + settle) }
    }

    static func list(_ dir: URL) -> [String: FolderScan.Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [])) ?? []
        var out: [String: FolderScan.Entry] = [:]
        for u in items {
            let v = try? u.resourceValues(forKeys: Set(keys))
            out[u.lastPathComponent] = .init(size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0)
        }
        return out
    }
}

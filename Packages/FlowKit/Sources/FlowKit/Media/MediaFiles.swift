import Foundation
import QoLCore

/// Where results go and how they are named. Originals are never opened for writing.
struct OutputPlan: Sendable, Equatable {
    /// nil: next to each original.
    var folder: URL?
    init(folder: URL? = nil) { self.folder = folder }

    func directory(for source: URL) -> URL { folder ?? source.deletingLastPathComponent() }

    /// "photo (small).jpg", "photo (small) 2.jpg", … An empty suffix gives "photo.jpg", "photo 2.jpg".
    static func name(_ base: String, suffix: String, ext: String, number: Int) -> String {
        let stem = suffix.isEmpty ? base : "\(base) (\(suffix))"
        let numbered = number < 2 ? stem : "\(stem) \(number)"
        return ext.isEmpty ? numbered : "\(numbered).\(ext)"
    }

    /// First name that is free right now. `place` re-checks atomically, so this is only a preview.
    func preview(for source: URL, suffix: String, ext: String) -> URL {
        let dir = directory(for: source), base = source.deletingPathExtension().lastPathComponent
        var n = 1
        while true {
            let u = dir.appendingPathComponent(Self.name(base, suffix: suffix, ext: ext, number: n))
            if !FileManager.default.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }

    /// Moves a finished scratch file or folder to the first free name in `dir`.
    /// Uses rename with RENAME_EXCL, so an existing file is never replaced, not even one that appears meanwhile.
    static func place(_ item: URL, in dir: URL, base: String, suffix: String, ext: String) throws -> URL {
        for n in 1...10_000 {
            let dst = dir.appendingPathComponent(name(base, suffix: suffix, ext: ext, number: n))
            if renamex_np(item.path, dst.path, UInt32(RENAME_EXCL)) == 0 { return dst }
            let e = errno
            if e == EEXIST || e == ENOTEMPTY { continue }
            if e == EXDEV {
                // Different volume: copy exclusively (copyItem refuses an existing destination).
                if FileManager.default.fileExists(atPath: dst.path) { continue }
                do { try FileManager.default.copyItem(at: item, to: dst); return dst } catch CocoaError.fileWriteFileExists { continue }
            }
            throw FeatureError("Could not save “\(dst.lastPathComponent)”: \(String(cString: strerror(e)))")
        }
        throw FeatureError("Too many files named “\(base)” in \(dir.lastPathComponent)")
    }

    func place(_ item: URL, for source: URL, suffix: String, ext: String) throws -> URL {
        try Self.place(item, in: directory(for: source), base: source.deletingPathExtension().lastPathComponent, suffix: suffix, ext: ext)
    }
}

/// A private working folder on the same volume as the output, so that finished files can be renamed into place.
/// Only files this app created inside it are ever removed; nothing of the user's is touched.
final class Scratch: @unchecked Sendable {
    let url: URL
    init(near dir: URL) throws {
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: dir.path) else { throw FeatureError("Cannot write to “\(dir.lastPathComponent)”") }
        let base = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dir, create: true)) ?? fm.temporaryDirectory
        url = base.appendingPathComponent("bigqol-media-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
    /// Removes the working folder this object created (our own temporary data, never a user's file).
    func discard() {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        // The system's replacement folder is empty by now; leave it if anything else is inside.
        let parent = url.deletingLastPathComponent()
        if parent.path != fm.temporaryDirectory.path, (try? fm.contentsOfDirectory(atPath: parent.path))?.isEmpty == true { try? fm.removeItem(at: parent) }
    }
    deinit { discard() }
}

/// At most `limit` jobs at a time; the rest wait their turn in order.
actor Limiter {
    let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ limit: Int) { self.limit = max(1, limit) }
    func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }
    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await body()
    }
}

/// Thread-safe cancel flag and progress relay for work that runs on callback queues.
final class Cancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [() -> Void] = []
    var isCancelled: Bool { lock.withLock { cancelled } }
    func onCancel(_ h: @escaping () -> Void) {
        let now = lock.withLock { () -> Bool in if cancelled { return true }; handlers.append(h); return false }
        if now { h() }
    }
    func cancel() {
        let hs = lock.withLock { () -> [() -> Void] in cancelled = true; defer { handlers = [] }; return handlers }
        hs.forEach { $0() }
    }
}

enum FileSize {
    /// Logical size in bytes (what Finder shows as the file size).
    static func of(_ u: URL) -> Int64 {
        if let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]), v.isDirectory != true { return Int64(v.fileSize ?? 0) }
        var sum: Int64 = 0
        let en = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let f = en?.nextObject() as? URL { sum += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return sum
    }
    /// Shrinking only pays off when the result is strictly smaller.
    /// A copy that saves less than 5 % is clutter, not a smaller file.
    static func worthKeeping(original: Int64, result: Int64) -> Bool { result > 0 && Double(result) <= Double(original) * 0.95 }
}

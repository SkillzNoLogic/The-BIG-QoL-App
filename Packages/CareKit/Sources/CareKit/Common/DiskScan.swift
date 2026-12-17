import Foundation
import Darwin

/// Fast, read-only file system walking built on fts(3). Never follows symlinks or crosses volumes.
enum DiskScan {
    struct Summary: Equatable { var bytes: Int64 = 0; var files = 0; var newest: Date? ; var unreadable = 0 }

    /// Allocated size and newest modification date of a file or a whole tree. Hard links are counted once.
    static func summary(_ url: URL, cancelled: () -> Bool = { false }) -> Summary {
        var s = Summary(), seen = Set<UInt64>(), newest = 0
        walk(url.path) { e, info in
            switch info {
            case FTS_D: return !cancelled()
            case FTS_DNR, FTS_ERR, FTS_NS: s.unreadable += 1; return !cancelled()
            case FTS_F:
                let st = e.pointee.fts_statp.pointee
                newest = max(newest, st.st_mtimespec.tv_sec)
                if st.st_nlink > 1, !seen.insert(st.st_ino).inserted { return true }
                s.bytes += Int64(st.st_blocks) * 512; s.files += 1
                return true
            default: return true
            }
        }
        if newest > 0 { s.newest = Date(timeIntervalSince1970: TimeInterval(newest)) }
        return s
    }

    /// `visit` returns false to stop the walk.
    static func walk(_ path: String, _ visit: (UnsafeMutablePointer<FTSENT>, Int32) -> Bool) {
        guard let c = strdup(path) else { return }
        defer { free(c) }
        var argv: [UnsafeMutablePointer<CChar>?] = [c, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
        defer { fts_close(fts) }
        while let e = fts_read(fts) { if !visit(e, Int32(e.pointee.fts_info)) { break } }
    }
    static func path(_ e: UnsafeMutablePointer<FTSENT>) -> String { String(cString: e.pointee.fts_path) }
    static func skip(_ e: UnsafeMutablePointer<FTSENT>) { e.pointee.fts_instr = UInt16(FTS_SKIP) }

    /// Direct children, hidden ones included; empty when unreadable.
    static func children(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    }
    static func isSymlink(_ url: URL) -> Bool {
        var st = stat(); return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }
    static func isDirectory(_ url: URL) -> Bool {
        var st = stat(); return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
    static func exists(_ url: URL) -> Bool { var st = stat(); return lstat(url.path, &st) == 0 }
    static func modified(_ url: URL) -> Date? {
        var st = stat(); return lstat(url.path, &st) == 0 ? Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)) : nil
    }
    /// Exists but macOS will not let us look inside (privacy protection or ownership).
    static func isBlocked(_ url: URL) -> Bool {
        guard isDirectory(url) else { return false }
        guard let d = opendir(url.path) else { return true }
        closedir(d); return false
    }
    static func freeSpace(_ path: String = NSHomeDirectory()) -> (free: Int64, total: Int64)? {
        guard let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
              let f = v.volumeAvailableCapacityForImportantUsage, let t = v.volumeTotalCapacity else { return nil }
        return (f, Int64(t))
    }
    /// Folders whose contents must be treated as one thing.
    static let packageExtensions: Set<String> = ["app", "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "bundle",
        "framework", "plugin", "kext", "xcarchive", "xcodeproj", "xcworkspace", "playground", "rtfd", "pages", "numbers", "key", "sparsebundle", "pvm",
        "vmwarevm", "utm", "aplibrary", "dsym", "component", "vst", "vst3", "appex", "xpc", "prefpane", "lproj", "photolibrary", "theater", "localized", "backupbundle"]
}

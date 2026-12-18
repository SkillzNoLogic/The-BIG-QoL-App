import AppKit
import QoLCore

/// When the system clipboard empties itself. Kept free of AppKit state so that the rule can be tested:
/// the clipboard is cleared only while it still holds exactly what was copied (same change count).
struct ClipboardAutoClear: Equatable {
    enum Scope: String, Codable, CaseIterable { case everything = "Everything", sensitive = "Passwords and sensitive items" }
    enum Trigger: Equatable { case timer, sleep, lock }
    struct Armed: Equatable { let changeCount: Int; let at: Date; let sensitive: Bool; var entry: UUID? }

    /// Seconds after a copy; 0 means no timer.
    var delay: TimeInterval = 0
    var onSleep = false, onLock = false
    var scope = Scope.everything
    private(set) var armed: Armed?

    var isActive: Bool { delay > 0 || onSleep || onLock }

    /// Call once for every new clipboard content.
    mutating func copied(changeCount: Int, sensitive: Bool, entry: UUID? = nil, at: Date) {
        armed = isActive && (scope == .everything || sensitive) ? Armed(changeCount: changeCount, at: at, sensitive: sensitive, entry: entry) : nil
    }
    mutating func attach(_ entry: UUID?, changeCount: Int) { if armed?.changeCount == changeCount { armed?.entry = entry } }
    mutating func disarm() { armed = nil }

    /// What to clear now, or nil. Nothing is due once something else has been copied.
    func due(_ t: Trigger, changeCount: Int, now: Date) -> Armed? {
        guard let a = armed, a.changeCount == changeCount else { return nil }
        switch t {
        case .timer: return delay > 0 && now.timeIntervalSince(a.at) >= delay ? a : nil
        case .sleep: return onSleep ? a : nil
        case .lock: return onLock ? a : nil
        }
    }

    static let delays: [(TimeInterval, String)] = [(0, "Never"), (15, "15 seconds"), (30, "30 seconds"), (60, "1 minute"), (120, "2 minutes"), (300, "5 minutes"), (900, "15 minutes"), (3600, "1 hour")]
}

/// Saves an image on the clipboard as a PNG file. Never replaces an existing file.
enum ImageFiles {
    /// An image, and no files: copying files in Finder also puts their icons on the clipboard.
    static func holdsImageOnly(_ types: [NSPasteboard.PasteboardType], allowText: Bool = true) -> Bool {
        let t = Set(types.map(\.rawValue))
        guard !t.contains(NSPasteboard.PasteboardType.fileURL.rawValue), !t.contains("NSFilenamesPboardType") else { return false }
        if !allowText, t.contains(NSPasteboard.PasteboardType.string.rawValue) { return false }
        return !t.isDisjoint(with: [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue, "public.jpeg", "public.heic"])
    }
    static func pngData(_ pb: NSPasteboard) -> Data? {
        guard holdsImageOnly(pb.types ?? []) else { return nil }
        if let d = pb.data(forType: .png) { return d }
        guard let d = pb.data(forType: .tiff) ?? pb.data(forType: .init("public.jpeg")) ?? pb.data(forType: .init("public.heic")) else { return nil }
        return NSBitmapImageRep(data: d)?.representation(using: .png, properties: [:])
    }

    static func baseName(_ d: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        return String(format: "Pasted Image %04d-%02d-%02d at %02d.%02d.%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
    /// "name.png", then "name 2.png", "name 3.png"… The first that is not taken (compared case-insensitively, like APFS).
    static func uniqueName(_ base: String, ext: String = "png", taken: (String) -> Bool) -> String {
        let clean = base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmed.nilIfEmpty ?? "Pasted Image"
        var n = 1
        while true {
            let name = n == 1 ? "\(clean).\(ext)" : "\(clean) \(n).\(ext)"
            if !taken(name) { return name }
            n += 1
        }
    }
    /// Creates the file exclusively (O_EXCL), so that a file appearing at the same moment is not replaced either.
    static func save(_ data: Data, in folder: URL, base: String) throws -> URL {
        for _ in 0..<50 {
            let existing = Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map { $0.lowercased() })
            let url = folder.appendingPathComponent(uniqueName(base) { existing.contains($0.lowercased()) })
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if fd < 0 {
                if errno == EEXIST { continue }
                throw FeatureError("Could not create \(url.lastPathComponent) in \(folder.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do { try h.write(contentsOf: data); try h.close() } catch {
                try? h.close(); unlink(url.path)
                throw FeatureError("Could not write \(url.lastPathComponent): \(error.localizedDescription)")
            }
            return url
        }
        throw FeatureError("Could not find a free file name in \(folder.lastPathComponent)")
    }

    /// The folder a new item would go to in Finder: the front window's folder, or the Desktop when it has the focus.
    static func finderFolder() async -> (URL, String?) {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let r = await Shell.appleScript("tell application \"Finder\" to get POSIX path of (insertion location as alias)", timeout: 5)
        let p = r.stdout.trimmed
        var dir: ObjCBool = false
        if r.ok, p.hasPrefix("/"), FileManager.default.fileExists(atPath: p, isDirectory: &dir), dir.boolValue { return (URL(fileURLWithPath: p, isDirectory: true), nil) }
        let why = r.stderr.contains("-1743") ? "Allow BigQoL to control Finder in Privacy & Security → Automation to save into the open folder." : "The Finder window has no folder."
        return (desktop, why)
    }
}

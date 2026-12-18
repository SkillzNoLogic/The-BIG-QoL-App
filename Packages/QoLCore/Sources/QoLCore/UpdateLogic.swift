import Foundation

/// A version like 1.0.0, 1.2.3-beta.7 or 2.0.0-rc.1. Releases sort above their own prereleases.
public struct AppVersion: Comparable, CustomStringConvertible, Sendable {
    public let core: [Int]
    public let pre: [String]
    public let text: String
    public init?(_ s: String) {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("v") || t.hasPrefix("V") { t.removeFirst() }
        let parts = t.split(separator: "-", maxSplits: 1).map(String.init)
        guard let first = parts.first else { return nil }
        let nums = first.split(separator: ".").map { Int($0) }
        guard !nums.isEmpty, nums.count <= 4, nums.allSatisfy({ $0 != nil }) else { return nil }
        core = nums.map { $0! } + Array(repeating: 0, count: max(0, 3 - nums.count))
        pre = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
        text = t
    }
    public var isPrerelease: Bool { !pre.isEmpty }
    public var description: String { text }
    public static func == (a: AppVersion, b: AppVersion) -> Bool { a.core == b.core && a.pre == b.pre }
    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        for (x, y) in zip(a.core, b.core) where x != y { return x < y }
        if a.core.count != b.core.count { return a.core.count < b.core.count }
        if a.pre.isEmpty != b.pre.isEmpty { return !a.pre.isEmpty }
        for (x, y) in zip(a.pre, b.pre) where x != y {
            switch (Int(x), Int(y)) {
            case let (i?, j?): return i < j
            case (_?, nil): return true
            case (nil, _?): return false
            default: return x < y
            }
        }
        return a.pre.count < b.pre.count
    }
}

/// The parts of a GitHub release the updater needs.
public struct ReleaseInfo: Decodable, Sendable, Equatable {
    public struct Asset: Decodable, Sendable, Equatable {
        public let name: String
        public let browser_download_url: URL
        public let size: Int
    }
    public let tag_name: String
    public let name: String?
    public let body: String?
    public let html_url: URL
    public let draft: Bool
    public let prerelease: Bool
    public let assets: [Asset]
    public var version: AppVersion? { AppVersion(tag_name) }
    /// The app zip and its checksum file. A release without both is never installed.
    /// The first zip that has its own checksum file, so the hash always belongs to the zip that is downloaded.
    public var zip: Asset? {
        let zips = assets.filter { $0.name.hasSuffix(".zip") }
        return zips.first { z in assets.contains { $0.name == z.name + ".sha256" } } ?? zips.first
    }
    public var checksum: Asset? { zip.flatMap { z in assets.first { $0.name == z.name + ".sha256" } } }
}

public enum UpdatePicker {
    /// The newest installable release that is newer than `current`, or nil.
    public static func newest(_ releases: [ReleaseInfo], current: AppVersion, includeBetas: Bool, skipped: String? = nil) -> ReleaseInfo? {
        releases
            .filter { !$0.draft && (includeBetas || !$0.prerelease) && $0.zip != nil && $0.checksum != nil }
            .compactMap { r in r.version.map { (r, $0) } }
            .filter { $0.1 > current && $0.0.tag_name != skipped }
            .max { $0.1 < $1.1 }?.0
    }
    /// Reads "abc123…  file.zip" or a bare hash.
    public static func parseChecksum(_ text: String) -> String? {
        let h = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)?.lowercased()
        guard let h, h.count == 64, h.allSatisfy({ $0.isHexDigit }) else { return nil }
        return h
    }
}

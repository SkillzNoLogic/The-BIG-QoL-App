import Foundation
import CoreGraphics

/// Where the floating player sits: a position per display and one size per mode.
struct PlayerPlacement: Codable, Equatable {
    enum Mode: String, Codable { case compact, expanded }

    /// Distance of the window's top-left corner from the top-left of the display's visible area, per display key.
    var offsets: [String: CGPoint] = [:]
    var compact = Self.defaultSize(.compact)
    var expanded = Self.defaultSize(.expanded)

    static func defaultSize(_ m: Mode) -> CGSize { m == .compact ? CGSize(width: 340, height: 118) : CGSize(width: 360, height: 580) }
    static func minSize(_ m: Mode) -> CGSize { m == .compact ? CGSize(width: 280, height: 96) : CGSize(width: 300, height: 420) }
    static func maxSize(_ m: Mode) -> CGSize { m == .compact ? CGSize(width: 640, height: 180) : CGSize(width: 900, height: 1400) }
    static let margin: CGFloat = 16

    func size(_ m: Mode) -> CGSize { m == .compact ? compact : expanded }
    mutating func setSize(_ s: CGSize, _ m: Mode) {
        let c = Self.clampSize(s, m)
        if m == .compact { compact = c } else { expanded = c }
    }
    static func clampSize(_ s: CGSize, _ m: Mode) -> CGSize {
        let lo = minSize(m), hi = maxSize(m)
        return CGSize(width: min(max(s.width, lo.width), hi.width), height: min(max(s.height, lo.height), hi.height))
    }

    /// The frame to open with on a display. Never larger than the display, never even partly off it.
    func frame(_ m: Mode, display: String, visible: CGRect) -> CGRect {
        let s = size(m)
        guard let o = offsets[display] else {
            // First time on this display: top right, below the menu bar.
            return Self.clamp(CGRect(x: visible.maxX - s.width - Self.margin, y: visible.maxY - Self.margin - s.height, width: s.width, height: s.height), to: visible)
        }
        return Self.clamp(CGRect(x: visible.minX + o.x, y: visible.maxY - o.y - s.height, width: s.width, height: s.height), to: visible)
    }
    /// Remembers where a frame is on a display.
    mutating func remember(_ f: CGRect, _ m: Mode, display: String, visible: CGRect) {
        offsets[display] = CGPoint(x: (f.minX - visible.minX).rounded(), y: (visible.maxY - f.maxY).rounded())
        setSize(f.size, m)
    }

    /// Shrinks to fit, then moves inside.
    static func clamp(_ f: CGRect, to v: CGRect) -> CGRect {
        guard v.width > 0, v.height > 0 else { return f }
        let w = min(f.width, v.width), h = min(f.height, v.height)
        let x = min(max(f.minX, v.minX), v.maxX - w), y = min(max(f.minY, v.minY), v.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }
    /// Switching modes keeps the top edge where it is, so the window grows downwards.
    static func resized(_ f: CGRect, to s: CGSize, visible: CGRect) -> CGRect {
        clamp(CGRect(x: f.minX, y: f.maxY - s.height, width: s.width, height: s.height), to: visible)
    }
}

/// What the compact player shows of synced lyrics: the line being sung and the one after it.
struct LyricFocus: Equatable {
    var current: Int?
    var next: Int?

    static func at(_ lines: [LyricLine], time: Double, offset: Double = 0) -> LyricFocus {
        make(lines, index: LRC.index(lines, at: time + offset))
    }
    /// Empty lines are instrumental gaps: the next line skips them.
    static func make(_ lines: [LyricLine], index: Int?) -> LyricFocus {
        guard !lines.isEmpty else { return LyricFocus() }
        let i = index.flatMap { lines.indices.contains($0) ? $0 : nil }
        let from = (i ?? -1) + 1
        let n = lines.indices.dropFirst(max(0, from)).first { !lines[$0].text.trimmingCharacters(in: .whitespaces).isEmpty }
        return LyricFocus(current: i, next: n)
    }
    func text(_ lines: [LyricLine]) -> (current: String, next: String) {
        let c = current.map { lines[$0].text.isEmpty ? "♪" : lines[$0].text } ?? ""
        return (c, next.map { lines[$0].text } ?? "")
    }
}

/// The tracks that follow the current one, as far as the player tells.
struct UpNextQueue: Equatable {
    struct Track: Equatable, Identifiable {
        var id: Int
        var title: String
        var artist: String
        var album: String
        var duration: Double
    }
    var source = ""
    var shuffled = false
    var tracks: [Track] = []
}

enum UpNext {
    static let fieldSeparator: Character = "\u{1F}", recordSeparator: Character = "\u{1E}"
    static let limit = 25
    static let musicBundle = "com.apple.Music", spotifyBundle = "com.spotify.client"

    enum Outcome: Equatable {
        case queue(UpNextQueue)
        /// The player answered but has no list for what is playing (radio, a single song from the catalogue).
        case noList
        case notRunning
    }

    /// Reads the playlist Music is playing from, starting after the current track. Read only; never starts Music.
    static let musicScript = """
    if application id "com.apple.Music" is running then
        tell application id "com.apple.Music"
            if player state is stopped then return "stopped"
            set fs to character id 31
            set rs to character id 30
            try
                set pl to current playlist
                set i to index of current track
                set n to count of tracks of pl
                set sh to shuffle enabled
            on error
                return "none"
            end try
            set out to "playlist" & fs & (name of pl) & fs & (sh as text) & rs
            set stopAt to i + \(limit)
            if stopAt > n then set stopAt to n
            repeat with k from (i + 1) to stopAt
                set t to track k of pl
                set out to out & (name of t) & fs & (artist of t) & fs & (album of t) & fs & ((duration of t) as integer) & rs
            end repeat
            return out
        end tell
    end if
    return "not running"
    """

    /// Parses what `musicScript` prints.
    static func parse(_ output: String) -> Outcome? {
        let s = output.trimmingCharacters(in: .newlines)
        switch s {
        case "not running", "stopped", "": return .notRunning
        case "none": return .noList
        default: break
        }
        var records = s.split(separator: recordSeparator, omittingEmptySubsequences: true).map { $0.split(separator: fieldSeparator, omittingEmptySubsequences: false).map(String.init) }
        guard let head = records.first, head.first == "playlist", head.count >= 3 else { return nil }
        records.removeFirst()
        var q = UpNextQueue(source: head[1], shuffled: head[2].trimmingCharacters(in: .whitespacesAndNewlines) == "true")
        for (i, r) in records.prefix(limit).enumerated() where r.count >= 4 {
            // Some locales print reals with a comma.
            let d = Double(r[3].trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")) ?? 0
            q.tracks.append(.init(id: i, title: r[0], artist: r[1], album: r[2], duration: max(0, d)))
        }
        return .queue(q)
    }

    /// Turns osascript's error into something to act on.
    static func explain(_ stderr: String, app: String) -> String {
        if stderr.contains("-1743") { return "macOS did not allow this app to control \(app). Allow it in System Settings › Privacy & Security › Automation." }
        if stderr.contains("-1712") { return "\(app) did not answer in time." }
        if stderr.contains("-600") { return "\(app) is not running." }
        let line = stderr.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? "\(app) did not share its queue." : line
    }
    /// Why there is no queue for a player, nil when there may be one.
    static func unsupported(_ bundle: String) -> String? {
        switch bundle {
        case musicBundle: nil
        case spotifyBundle: "Spotify's scripting does not share its queue with other apps, so Up Next cannot show it."
        case "": "Nothing is playing."
        default: "This player does not share its queue with other apps."
        }
    }
}

/// Searches for the artist in Apple Music or Spotify. Neither offers an offline lookup of an artist's page, so a search is the honest best.
enum ArtistLinks {
    enum Service: String, CaseIterable { case appleMusic = "Apple Music", spotify = "Spotify" }

    /// The URL the app handles, then a web page for when the app is not installed.
    static func urls(_ artist: String, _ s: Service) -> (app: URL, web: URL)? {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return nil }
        var allowed = CharacterSet.urlQueryAllowed; allowed.remove(charactersIn: "&+=?#/:")
        guard let q = a.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        switch s {
        case .appleMusic:
            guard let app = URL(string: "music://music.apple.com/search?term=\(q)"), let web = URL(string: "https://music.apple.com/search?term=\(q)") else { return nil }
            return (app, web)
        case .spotify:
            guard let app = URL(string: "spotify:search:\(q)"), let web = URL(string: "https://open.spotify.com/search/\(q)") else { return nil }
            return (app, web)
        }
    }
    static let bundle: [Service: String] = [.appleMusic: UpNext.musicBundle, .spotify: UpNext.spotifyBundle]
}

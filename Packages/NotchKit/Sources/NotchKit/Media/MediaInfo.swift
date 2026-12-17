import Foundation

/// What is playing, from whichever source reported it.
struct MediaInfo: Equatable {
    var title = ""
    var artist = ""
    var album = ""
    var duration = 0.0
    /// Position at `stamp`; extrapolate with `position(at:)`.
    var elapsed = 0.0
    var stamp = Date.distantPast
    var rate = 0.0
    var playing = false
    var bundleID = ""
    var shuffled: Bool?

    var trackKey: String { [bundleID, artist, title, album].joined(separator: "\u{1}") }
    func position(at now: Date = .now) -> Double {
        let p = playing && stamp != .distantPast ? elapsed + max(0, now.timeIntervalSince(stamp)) * (rate > 0 ? rate : 1) : elapsed
        return duration > 0 ? min(max(0, p), duration) : max(0, p)
    }

    /// A line printed by `MediaHelper`. Returns nil for nonsense and an empty info when nothing plays.
    static func parse(helperLine: String) -> (info: MediaInfo, artwork: Data?, hasArtwork: Bool)? {
        guard let d = helperLine.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        func num(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue }
        var i = MediaInfo()
        i.title = o["title"] as? String ?? ""; i.artist = o["artist"] as? String ?? ""; i.album = o["album"] as? String ?? ""
        i.duration = max(0, num("duration") ?? 0); i.elapsed = max(0, num("elapsed") ?? 0)
        i.stamp = num("stamp").map(Date.init(timeIntervalSince1970:)) ?? .distantPast
        i.rate = num("rate") ?? 0; i.playing = o["playing"] as? Bool ?? (i.rate > 0)
        i.bundleID = o["bundle"] as? String ?? ""
        // MediaRemote: 1 = off, 2 = albums, 3 = songs
        i.shuffled = num("shuffle").map { $0 > 1 }
        let art = o["art"] as? String
        return (i, art.flatMap { Data(base64Encoded: $0) }, art != nil)
    }

    /// Music and Spotify announce changes themselves; works without any permission.
    static func parse(notification n: [AnyHashable: Any], bundleID: String, now: Date = .now) -> MediaInfo? {
        guard let state = n["Player State"] as? String else { return nil }
        var i = MediaInfo(); i.bundleID = bundleID
        guard state != "Stopped" else { return i }
        i.title = n["Name"] as? String ?? ""; i.artist = n["Artist"] as? String ?? ""; i.album = n["Album"] as? String ?? ""
        let ms = (n["Total Time"] as? NSNumber) ?? (n["Duration"] as? NSNumber)
        i.duration = (ms?.doubleValue ?? 0) / 1000
        i.elapsed = (n["Playback Position"] as? NSNumber)?.doubleValue ?? 0
        i.playing = state == "Playing"; i.rate = i.playing ? 1 : 0; i.stamp = now
        return i.title.isEmpty ? nil : i
    }
}

enum MediaAction: Equatable {
    case playPause, next, previous, seek(Double), shuffle(Bool), volume(Double)

    /// AppleScript for the two players that have a dictionary.
    func script(for bundle: String) -> String? {
        let spotify = bundle == "com.spotify.client"
        guard spotify || bundle == "com.apple.Music" else { return nil }
        let app = "application id \"\(bundle)\""
        let body: String = switch self {
        case .playPause: "playpause"
        case .next: "next track"
        case .previous: "previous track"
        case .seek(let s): "set player position to \(Int(max(0, s)))"
        case .shuffle(let on): "set \(spotify ? "shuffling" : "shuffle enabled") to \(on)"
        case .volume(let v): "set sound volume to \(Int(min(1, max(0, v)) * 100))"
        }
        return "if \(app) is running then tell \(app) to \(body)"
    }
    /// NX_KEYTYPE_* of the hardware media key.
    var mediaKey: Int32? { switch self { case .playPause: 16; case .next: 17; case .previous: 18; default: nil } }
    /// MRMediaRemoteCommand
    var remoteCommand: Int? { switch self { case .playPause: 2; case .next: 4; case .previous: 5; default: nil } }
}

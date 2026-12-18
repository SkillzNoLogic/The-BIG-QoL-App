import SwiftUI
import AppKit
import Combine
import ApplicationServices
import QoLCore

@MainActor
final class NowPlayingFeature: Feature {
    @Published private(set) var media = MediaInfo()
    @Published private(set) var artwork: NSImage?
    /// The liveliest colour of the cover.
    @Published private(set) var coverColor = Color.white
    @Published private(set) var sourceNote: String?
    @Published private(set) var appVolume: Double?
    @Setting("now-playing.visualiser") var visualiser = true
    @Setting("now-playing.showPaused") var showPaused = false
    /// Colour of the scrubber, the bars and the glow; automatic follows the cover.
    @Setting("now-playing.accent") var accentChoice = Accent.automatic
    @Setting("now-playing.artShape") var artShape = ArtShape.rounded
    @Setting("now-playing.artClick") var artClick = ArtClick.openPlayer
    @Setting("now-playing.showAlbum") var showAlbum = true
    @Setting("now-playing.showVolume") var showVolume = true
    @Setting("now-playing.showShuffle") var showShuffle = true
    /// Right of the scrubber: time left, or the length of the track.
    @Setting("now-playing.remaining") var showRemaining = true
    /// Seconds a paused track stays next to the closed notch.
    @Setting("now-playing.pauseLinger") var pauseLinger = 8.0
    /// Extra row under the closed notch (lyrics).
    var detail: (() -> (CGSize, AnyView)?)? { didSet { refreshActivity() } }

    let volumeThrottle = Throttle(0.1)
    private let helper = MediaHelper()
    private var tokens: [NSObjectProtocol] = []
    private var quitToken: NSObjectProtocol?
    private var helperWorks = false
    private var pauseTimer: DispatchWorkItem?
    private var optimisticUntil = Date.distantPast
    private var bag = Set<AnyCancellable>()

    init() {
        super.init(FeatureInfo(
            id: "now-playing", title: "Now Playing", summary: "Shows and controls what is playing in any app, with artwork, scrubber and volume.",
            icon: "music.note", category: .notch, maturity: .experimental, keywords: ["music", "spotify", "player", "media"],
            limitations: "macOS no longer lets apps read the system's now playing item directly. This reads it through Apple's own script runner, which a macOS update may stop. Music and Spotify keep working without it. Shuffle works in Music and Spotify only. The moving bars are decorative: they do not measure sound."))
    }
    static var shared: NowPlayingFeature? {
        guard let f = FeatureRegistry.shared.feature(NowPlayingFeature.self), f.isRunning else { return nil }
        return f
    }

    override func start() throws {
        helper.onLine = { [weak self] in self?.receive($0) }
        helper.onUnavailable = { [weak self] in
            self?.helperWorks = false
            self?.sourceNote = "Only Music and Spotify are shown: this macOS does not share other players."
        }
        helper.start()
        for (name, bundle) in [("com.apple.Music.playerInfo", "com.apple.Music"), ("com.spotify.client.PlaybackStateChanged", "com.spotify.client")] {
            tokens.append(DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] n in
                let info = n.userInfo ?? [:]
                MainActor.assumeIsolated { self?.announced(info, bundle) }
            })
        }
        // A player that quits mid-song does not always say it stopped (Music and Spotify without the helper never do).
        quitToken = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated { if let id { self?.playerQuit(id) } }
        }
        objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshActivity() }.store(in: &bag)
    }
    override func stop() {
        helper.stop(); helper.onLine = nil; helper.onUnavailable = nil
        tokens.forEach(DistributedNotificationCenter.default().removeObserver); tokens = []
        if let quitToken { NSWorkspace.shared.notificationCenter.removeObserver(quitToken) }
        quitToken = nil
        bag = []; pauseTimer?.cancel(); pauseTimer = nil
        media = MediaInfo(); artwork = nil; coverColor = .white; sourceNote = nil; helperWorks = false
        LiveActivities.shared.end("music")
    }

    // MARK: Input

    func receive(_ line: String) {
        guard let (i, art, hasArt) = MediaInfo.parse(helperLine: line) else { return }
        helperWorks = true; if sourceNote != nil { sourceNote = nil }
        // Right after a click the system still reports the old state for a moment.
        if Date() < optimisticUntil, i.trackKey == media.trackKey, i.playing != media.playing { return }
        update(i)
        if hasArt { setArtwork(art) }
    }
    private func announced(_ n: [AnyHashable: Any], _ bundle: String) {
        // With the helper running this only speeds up what it would report within a second.
        guard let i = MediaInfo.parse(notification: n, bundleID: bundle), !helperWorks || bundle == media.bundleID else { return }
        if helperWorks, i.trackKey == media.trackKey { return }
        update(i)
    }
    /// The app that was playing quit: forget its track instead of showing it as playing forever.
    func playerQuit(_ bundle: String) {
        guard !bundle.isEmpty, bundle == media.bundleID else { return }
        pauseTimer?.cancel(); pauseTimer = nil; pausedAt = nil
        optimisticUntil = .distantPast
        media = MediaInfo(); setArtwork(nil); appVolume = nil
        refreshActivity()
    }
    private func update(_ i: MediaInfo) {
        let newTrack = i.trackKey != media.trackKey
        if newTrack { setArtwork(nil); refreshAppVolume(i.bundleID) }
        if i != media { media = i }
        pauseTimer?.cancel(); pauseTimer = nil
        if !i.playing, !showPaused {
            // Keep a paused track around briefly so that play can be pressed again.
            let w = DispatchWorkItem { [weak self] in self?.refreshActivity() }
            pauseTimer = w; DispatchQueue.main.asyncAfter(deadline: .now() + pauseLinger + 0.1, execute: w)
            pausedAt = pausedAt ?? Date()
        } else { pausedAt = nil }
    }
    private var pausedAt: Date?
    private func setArtwork(_ d: Data?) {
        let img = d.flatMap(NSImage.init(data:))
        artwork = img
        coverColor = img.flatMap(AccentColor.of) ?? .white
    }

    func refreshActivity() {
        let recent = pausedAt.map { Date().timeIntervalSince($0) < pauseLinger } ?? true
        guard isRunning || Settings.isTesting, !media.title.isEmpty, media.playing || showPaused || recent else { LiveActivities.shared.end("music"); return }
        var a = LiveActivity(id: "music", kind: .music, title: media.title, subtitle: media.artist, leadingWidth: 22, trailingWidth: 22, tab: "now-playing.page", tint: accent) { [weak self] in
            ArtworkView(image: self?.artwork, size: 20, shape: self?.artShape ?? .rounded)
        } trailing: { [weak self] in
            VisualiserBars(playing: (self?.media.playing ?? false) && (self?.visualiser ?? false), color: self?.accent ?? .white).frame(width: 18, height: 14)
        }
        if media.playing, let (size, view) = detail?() { a = a.detail(size) { view } }
        LiveActivities.shared.post(a)
    }

    // MARK: Control

    func perform(_ a: MediaAction) {
        switch a {
        case .playPause:
            var m = media; m.elapsed = media.position(); m.stamp = .now; m.playing.toggle(); m.rate = m.playing ? 1 : 0
            optimisticUntil = Date().addingTimeInterval(1.5); update(m)
        case .seek(let s): media.elapsed = s; media.stamp = .now
        case .shuffle(let on): media.shuffled = on
        case .volume(let v): appVolume = v
        default: break
        }
        let bundle = media.bundleID
        Task {
            if let s = a.script(for: bundle) {
                if await Shell.appleScript(s, timeout: 5).ok { return }
            }
            if case .volume(let v) = a { SystemAudio.setVolume(v); return }
            if case .seek(let s) = a { _ = await MediaHelper.remote("$.MRMediaRemoteSetElapsedTime(\(max(0, s)))"); return }
            if let k = a.mediaKey, MediaKeys.post(k) { return }
            if let c = a.remoteCommand, await MediaHelper.remote("$.MRMediaRemoteSendCommand(\(c), null)") { return }
            if !Settings.isTesting { Toast.show("The player did not accept the command", icon: "exclamationmark.triangle") }
        }
    }
    /// The colour everything of this feature is drawn in.
    var accent: Color { accentChoice.color(coverColor) }
    /// What a click on the cover does.
    func artworkClicked() {
        switch artClick {
        case .openPlayer: openPlayer()
        case .playPause: perform(.playPause)
        case .openTab: NotchFeature.show(tab: "now-playing.page")
        }
    }
    var canShuffle: Bool { MediaAction.shuffle(true).script(for: media.bundleID) != nil }
    var volume: Double { appVolume ?? SystemAudio.volume() ?? 0 }
    var volumeLabel: String { appVolume != nil ? "Player volume" : "Mac volume" }

    private func refreshAppVolume(_ bundle: String) {
        appVolume = nil
        guard bundle == "com.spotify.client" || bundle == "com.apple.Music" else { return }
        let s = "if application id \"\(bundle)\" is running then tell application id \"\(bundle)\" to return sound volume"
        Task {
            let r = await Shell.appleScript(s, timeout: 5)
            if r.ok, media.bundleID == bundle, let v = Double(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) { appVolume = v / 100 }
        }
    }
    func openPlayer() {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: media.bundleID) {
            NSWorkspace.shared.openApplication(at: u, configuration: .init())
        }
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "now-playing.play-pause", title: "Play or Pause", icon: "playpause.fill", keywords: ["music"]) { [weak self] in self?.perform(.playPause) },
         QoLCommand(id: "now-playing.next", title: "Next Track", icon: "forward.fill") { [weak self] in self?.perform(.next) },
         QoLCommand(id: "now-playing.previous", title: "Previous Track", icon: "backward.fill") { [weak self] in self?.perform(.previous) }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "now-playing.tile", title: "Now Playing", icon: "music.note", size: .medium) { NowPlayingTile(f: self) },
         NotchWidget(id: "now-playing.page", title: "Music", icon: "music.note", size: .page) { NowPlayingPage(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(NowPlayingSettings(f: self)) }
}

private struct NowPlayingSettings: View {
    @ObservedObject var f: NowPlayingFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let n = f.sourceNote { StatusStrip(n) }
            SettingsGroup("Content", footer: "macOS asks once whether this app may control Music or Spotify. That is used for seeking, shuffle and volume.") {
                SwitchRow("Album name", isOn: $f.showAlbum)
                SwitchRow("Volume slider", isOn: $f.showVolume)
                SwitchRow("Shuffle button", detail: "Only Music and Spotify can shuffle from here.", isOn: $f.showShuffle)
                ChoiceRow("Right of the scrubber", [true, false].map(TimeLabel.init), selection: Binding(get: { TimeLabel(id: f.showRemaining) }, set: { f.showRemaining = $0.id })) { $0.id ? "Time left" : "Length" }
            }
            SettingsGroup("Behaviour") {
                ChoiceRow("Clicking the cover", ArtClick.allCases, selection: $f.artClick, segmented: false) { $0.title }
                SwitchRow("Keep showing a paused track", isOn: $f.showPaused)
                if !f.showPaused { SliderRow("Hide a paused track after", value: $f.pauseLinger, in: 2...60) { "\(Int($0)) s" } }
            }
            .springAnimation(value: f.showPaused)
            SettingsGroup("Appearance") {
                AccentRow("Colour", detail: "Used for the scrubber, the bars and Edge Glow.", selection: $f.accentChoice, automatic: f.coverColor, automaticHelp: "Taken from the cover")
                ChoiceRow("Cover", ArtShape.allCases, selection: $f.artShape) { $0.title }
                SwitchRow("Moving bars next to the notch", detail: "Decorative. They move while something plays.", isOn: $f.visualiser)
            }
        }
    }
    private struct TimeLabel: Identifiable, Hashable { let id: Bool }
}

/// How the cover is cut.
enum ArtShape: String, Codable, CaseIterable, Identifiable {
    case rounded, square, circle
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    /// Corner radius as a share of the side.
    var radius: CGFloat { switch self { case .rounded: 0.2; case .square: 0.06; case .circle: 0.5 } }
}

/// What clicking the cover does.
enum ArtClick: String, Codable, CaseIterable, Identifiable {
    case openPlayer, playPause, openTab
    var id: String { rawValue }
    var title: String { switch self { case .openPlayer: "Opens the player app"; case .playPause: "Plays or pauses"; case .openTab: "Opens the Music tab" } }
}

/// Posts the same system event as the keys on an Apple keyboard.
enum MediaKeys {
    /// False when macOS would ignore it because Accessibility is off.
    @discardableResult @MainActor static func post(_ key: Int32) -> Bool {
        guard !Settings.isTesting, AXIsProcessTrusted() else { return false }
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            guard let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)), timestamp: 0,
                                             windowNumber: 0, context: nil, subtype: 8, data1: Int(key) << 16 | state << 8, data2: -1)?.cgEvent else { return false }
            e.setIntegerValueField(.eventSourceUserData, value: EventHub.syntheticTag)
            e.post(tap: .cghidEventTap)
        }
        return true
    }
}

/// The liveliest colour of an image, brightened enough to read on black.
enum AccentColor {
    static func of(_ img: NSImage) -> Color? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let n = 12
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        return pick(stride(from: 0, to: px.count, by: 4).map { (Double(px[$0]) / 255, Double(px[$0 + 1]) / 255, Double(px[$0 + 2]) / 255) }).map { Color(hue: $0, saturation: $1, brightness: $2) }
    }
    static func pick(_ rgb: [(Double, Double, Double)]) -> (Double, Double, Double)? {
        guard !rgb.isEmpty else { return nil }
        var best = (score: -1.0, h: 0.0, s: 0.0, b: 0.0)
        for (r, g, b) in rgb {
            let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn, s = mx == 0 ? 0 : d / mx
            var h = 0.0
            if d > 0 { h = mx == r ? (g - b) / d : mx == g ? 2 + (b - r) / d : 4 + (r - g) / d; h /= 6; if h < 0 { h += 1 } }
            let score = s * 0.7 + mx * 0.3
            if score > best.score { best = (score, h, s, mx) }
        }
        return (best.h, min(best.s, 0.62), max(best.b, 0.88))
    }
}

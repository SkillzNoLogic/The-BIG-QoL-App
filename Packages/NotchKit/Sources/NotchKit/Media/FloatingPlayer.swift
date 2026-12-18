import SwiftUI
import AppKit
import Combine
import QoLCore

/// A detachable mini player. Everything it shows comes from Now Playing and Lyrics; it adds only the window, Up Next and artist links.
@MainActor
final class FloatingPlayerFeature: Feature {
    /// Reset to defaults keeps these. Where the window was put.
    override var keysKeptOnReset: Set<String> { ["floating-player.placement"] }
    enum Pane: String, Codable { case lyrics, upNext }
    enum QueueState: Equatable { case idle, needsConsent, loading, loaded(UpNextQueue), noList, unavailable(String), failed(String) }

    @Setting("floating-player.placement") var placement = PlayerPlacement()
    @Setting("floating-player.mode") var mode = PlayerPlacement.Mode.compact
    @Setting("floating-player.translucent") var translucent = true
    @Setting("floating-player.pane") var pane = Pane.lyrics
    /// The user has read what reading the queue involves and clicked to go ahead.
    @Setting("floating-player.upNextAllowed") var upNextAllowed = false
    @Setting("floating-player.radius") var cornerRadius = 16.0
    /// Opacity of the whole window, 0.3...1.
    @Setting("floating-player.opacity") private(set) var opacity = 1.0
    @Setting("floating-player.onTop") private(set) var alwaysOnTop = true
    @Setting("floating-player.allSpaces") private(set) var allSpaces = true
    @Setting("floating-player.compactLyric") var compactLyric = true
    @Setting("floating-player.artistLinks") var artistLinks = true
    @Setting("floating-player.volume") var showVolume = true
    @Published private(set) var queue = QueueState.idle
    @Published private(set) var isOpen = false

    private var window: PlayerWindow?
    private var bag = Set<AnyCancellable>()
    private var screenToken: NSObjectProtocol?
    private var queueTask: Task<Void, Never>?
    private var queueKey = ""

    init() {
        super.init(FeatureInfo(
            id: "floating-player", title: "Floating Player",
            summary: "A small always-on-top player window with artwork, controls, synced lyrics and what plays next. Lyrics come from the Lyrics feature (lrclib.net); Up Next asks Music on this Mac.",
            icon: "pip", category: .notch, keywords: ["music", "mini player", "spotify", "lyrics", "queue", "up next", "pip"],
            limitations: "Needs Now Playing; lyrics need the Lyrics feature. Up Next lists the tracks after the current one in Music's current playlist or album. Music does not let other apps read its own Up Next list, so songs added with Play Next or Play Later are missing, and with shuffle on Music plays them in another order. Spotify's scripting does not share its queue, so Up Next is not available for Spotify or other players. Reading the queue makes macOS ask once whether this app may control Music. The artist buttons open a search for the artist, because neither app offers a way to look up the artist's own page."))
    }
    static var shared: FloatingPlayerFeature? {
        guard let f = FeatureRegistry.shared.feature(FloatingPlayerFeature.self), f.isRunning else { return nil }
        return f
    }
    var music: NowPlayingFeature? { NowPlayingFeature.shared }
    var lyrics: LyricsFeature? {
        guard let l = FeatureRegistry.shared.feature(LyricsFeature.self), l.isRunning else { return nil }
        return l
    }

    // Nothing runs until the window is opened.
    override func start() throws {}
    override func stop() { close() }

    // MARK: Window

    func toggle() { isOpen ? close() : open() }
    func open() {
        NotchFeature.current?.activeController?.send(.close)
        guard window == nil else { window?.orderFrontRegardless(); return }
        isOpen = true
        subscribe()
        guard !Settings.isTesting else { return }
        let w = PlayerWindow(f: self)
        window = w
        place(w, on: NSScreen.underMouse)
        w.orderFrontRegardless()
        screenToken = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
    }
    func close() {
        if let t = screenToken { NotificationCenter.default.removeObserver(t); screenToken = nil }
        bag = []; queueTask?.cancel(); queueTask = nil; queueKey = ""; queue = .idle
        if let w = window { w.delegate = nil; w.orderOut(nil); w.contentView = nil; w.close() }
        window = nil; isOpen = false
    }

    func setMode(_ m: PlayerPlacement.Mode) {
        guard m != mode else { return }
        mode = m
        if m == .expanded { refreshQueueIfShown() }
        guard let w = window, let s = w.screen ?? NSScreen.underMouse else { return }
        let target = PlayerPlacement.resized(w.frame, to: placement.size(m), visible: s.visibleFrame)
        w.apply(limits: m)
        if Motion.reduced { w.setFrame(target, display: true) }
        else { NSAnimationContext.runAnimationGroup { $0.duration = 0.2; w.animator().setFrame(target, display: true) } }
        remember(target, on: s)
    }
    func setPane(_ p: Pane) { pane = p; refreshQueueIfShown() }
    func setTranslucent(_ on: Bool) { translucent = on }
    func setOpacity(_ v: Double) { opacity = v.clamped(0.3...1); window?.applyLook(self) }
    func setAlwaysOnTop(_ on: Bool) { alwaysOnTop = on; window?.applyLook(self) }
    func setAllSpaces(_ on: Bool) { allSpaces = on; window?.applyLook(self) }
    override func settingsDidReset() { window?.applyLook(self) }

    private func place(_ w: PlayerWindow, on s: NSScreen?) {
        guard let s else { return }
        w.apply(limits: mode)
        w.setFrame(placement.frame(mode, display: ScreenInfo(s).uuid, visible: s.visibleFrame), display: true)
    }
    /// Called by the window after the user moved or resized it.
    func remember(_ w: NSWindow) {
        if let s = w.screen { remember(w.frame, on: s) }
    }
    private func remember(_ frame: CGRect, on s: NSScreen) {
        var p = placement
        p.remember(frame, mode, display: ScreenInfo(s).uuid, visible: s.visibleFrame)
        if p != placement { placement = p }
    }
    private func screensChanged() {
        guard let w = window, let s = w.screen ?? NSScreen.underMouse else { return }
        let f = PlayerPlacement.clamp(w.frame, to: s.visibleFrame)
        if f != w.frame { w.setFrame(f, display: true) }
    }

    // MARK: Up Next

    private func subscribe() {
        guard bag.isEmpty, let m = music else { return }
        // Only the track matters; position updates must not cause queue reads.
        m.$media.map(\.trackKey).removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshQueueIfShown() }.store(in: &bag)
    }
    private var queueShown: Bool { isOpen && mode == .expanded && pane == .upNext }

    func refreshQueueIfShown() { if queueShown { loadQueue(force: false) } }
    /// After the user read the explanation; the click is what may make macOS ask.
    func allowUpNext() { upNextAllowed = true; loadQueue(force: true) }

    func loadQueue(force: Bool) {
        subscribe()
        guard let media = music?.media else { queue = .unavailable("Turn on Now Playing to see what plays next."); return }
        if let why = UpNext.unsupported(media.bundleID) { queueTask?.cancel(); queueKey = ""; queue = .unavailable(why); return }
        guard upNextAllowed else { queue = .needsConsent; return }
        let key = media.trackKey
        if !force, key == queueKey { return }
        queueKey = key; queueTask?.cancel()
        if case .loaded = queue {} else { queue = .loading }
        queueTask = Task { [weak self] in
            let r = await Shell.appleScript(UpNext.musicScript, timeout: 8)
            guard let self, !Task.isCancelled, self.queueKey == key else { return }
            self.queueTask = nil
            guard r.ok else { self.queue = .failed(UpNext.explain(r.stderr, app: "Music")); return }
            switch UpNext.parse(r.stdout) {
            case .queue(let q)?: self.queue = .loaded(q)
            case .noList?: self.queue = .noList
            case .notRunning?: self.queue = .unavailable("Music is not playing.")
            case nil: self.queue = .failed("Music answered in a way this app does not understand.")
            }
        }
    }
    /// For previews and render tests.
    func inject(_ q: QueueState) { queue = q }

    func openAutomationSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(u) }
    }

    // MARK: Artist

    func openArtist(_ s: ArtistLinks.Service) {
        guard let artist = music?.media.artist, let u = ArtistLinks.urls(artist, s) else { return }
        let installed = ArtistLinks.bundle[s].flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) } != nil
        if !(installed && NSWorkspace.shared.open(u.app)) { NSWorkspace.shared.open(u.web) }
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "floating-player.toggle", title: "Show or Hide Floating Player", icon: "pip", keywords: ["mini player", "music"]) { [weak self] in self?.toggle() },
         QoLCommand(id: "floating-player.resize", title: "Switch Floating Player Size", icon: "arrow.up.left.and.arrow.down.right") { [weak self] in
             guard let self else { return }
             if !self.isOpen { self.open() }
             self.setMode(self.mode == .compact ? .expanded : .compact)
         }]
    }
    override var settingsView: AnyView? { AnyView(FloatingPlayerSettings(f: self)) }
}

/// Always on top, resizable, does not take focus from the app in front.
final class PlayerWindow: NSPanel, NSWindowDelegate {
    private weak var f: FloatingPlayerFeature?

    init(f: FloatingPlayerFeature) {
        self.f = f
        super.init(contentRect: CGRect(origin: .zero, size: f.placement.size(f.mode)),
                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        applyLook(f)
        titleVisibility = .hidden; titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { standardWindowButton($0)?.isHidden = true }
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        hidesOnDeactivate = false; isReleasedWhenClosed = false; becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = false
        appearance = NSAppearance(named: .darkAqua)
        title = "Floating Player"
        let h = NSHostingView(rootView: FloatingPlayerRoot(f: f))
        h.sizingOptions = []
        h.safeAreaRegions = []
        contentView = h
        delegate = self
    }
    /// Level, spaces and opacity from the settings.
    func applyLook(_ f: FloatingPlayerFeature) {
        level = f.alwaysOnTop ? .floating : .normal
        collectionBehavior = f.allSpaces ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.moveToActiveSpace, .fullScreenAuxiliary]
        alphaValue = f.opacity.clamped(0.3...1)
    }
    func apply(limits m: PlayerPlacement.Mode) {
        contentMinSize = PlayerPlacement.minSize(m); contentMaxSize = PlayerPlacement.maxSize(m)
    }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { f?.close() }

    func windowDidMove(_ n: Notification) { f?.remember(self) }
    func windowDidEndLiveResize(_ n: Notification) { f?.remember(self) }
    func windowShouldClose(_ s: NSWindow) -> Bool { f?.close(); return false }
}

private struct FloatingPlayerSettings: View {
    @ObservedObject var f: FloatingPlayerFeature
    @ObservedObject private var reg = FeatureRegistry.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if NowPlayingFeature.shared == nil { StatusStrip("Turn on Now Playing to use the floating player.", symbol: "exclamationmark.triangle", color: .orange) }
            SettingsGroup("Behaviour") {
                SettingsRow("Window") { Button(f.isOpen ? "Hide" : "Show", action: f.toggle).glassButtonStyle(prominent: !f.isOpen) }
                SettingsRow("Opens", detail: "Expanded shows lyrics and Up Next.") {
                    GlassTabs(selection: Binding(get: { f.mode }, set: { f.setMode($0) }), items: [(.compact, "Compact", nil), (.expanded, "Expanded", nil)]).fixedSize()
                }
                SwitchRow("Keep above other windows", isOn: Binding(get: { f.alwaysOnTop }, set: f.setAlwaysOnTop))
                SwitchRow("Show on every desktop", detail: "Off keeps it on the desktop where it was opened.", isOn: Binding(get: { f.allSpaces }, set: f.setAllSpaces))
            }
            SettingsGroup("Content", footer: "Up Next asks Music through AppleScript. macOS asks once whether this app may control Music; it only reads the playlist and never changes playback.") {
                SwitchRow("Current lyric line in the compact player", isOn: $f.compactLyric)
                SwitchRow("Apple Music and Spotify buttons for the artist", isOn: $f.artistLinks)
                SwitchRow("Volume slider", isOn: $f.showVolume)
                SwitchRow("Reading the queue", detail: f.upNextAllowed ? "Allowed. Turn off to stop asking Music." : "Asked the first time Up Next is opened.", isOn: $f.upNextAllowed)
            }
            SettingsGroup("Appearance") {
                SwitchRow("Translucent background", isOn: $f.translucent)
                SliderRow("Window opacity", value: Binding(get: { f.opacity }, set: f.setOpacity), in: 0.3...1) { "\(Int($0 * 100))%" }
                SliderRow("Corner radius", value: $f.cornerRadius, in: 6...28) { "\(Int($0)) pt" }
            }
        }
    }
}

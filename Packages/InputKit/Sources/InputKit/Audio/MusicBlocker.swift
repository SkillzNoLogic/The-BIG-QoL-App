import SwiftUI
import QoLCore

/// Decides whether a launch of Music was caused by a Play press rather than by the user. Pure.
struct MusicLaunchGuard {
    static let musicID = "com.apple.Music"
    var window = 2.0
    /// A Play press made while Music was not running.
    private var press: Double?
    /// The last click or key press: someone opening Music by hand (Dock, Finder, Spotlight, Launchpad) clicks or types.
    private var input: Double?

    init(window: Double = 2.0) { self.window = window }

    mutating func playPressed(at t: Double, musicRunning: Bool) { press = musicRunning ? nil : t }
    mutating func userInput(at t: Double) { input = t }
    var isWaiting: Bool { press != nil }

    /// True: this launch should be undone. Each Play press accounts for at most one launch.
    mutating func launched(_ bundleID: String?, at t: Double) -> Bool {
        guard bundleID == Self.musicID, let p = press else { return false }
        press = nil
        guard t >= p, t - p <= window else { return false }
        if let i = input, i > p, i <= t { return false } // the user did something in between: they may have opened it
        return true
    }
}

final class MusicBlocker: Feature {
    static let spotify = "com.spotify.client"
    /// Bundle identifier of the player that should start instead; nil for none.
    @Setting("music-blocker.forward-to") var forwardTo: String? = nil
    @Setting("music-blocker.notify") var notify = true
    /// Seconds after a Play press in which a launch of Music counts as caused by it.
    @Setting("music-blocker.window") var window = 2.0 { didSet { rule.window = window } }
    /// Quit Music whenever it opens, also when opened by hand.
    @Setting("music-blocker.always") var always = false
    @Setting("music-blocker.sound") var sound = FeedbackSound.none
    @Published private(set) var blocked = 0
    private var rule = MusicLaunchGuard()
    private var token: UUID?
    private var launchObserver: NSObjectProtocol?
    /// Replaced in tests.
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var isMusicRunning: () -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: MusicLaunchGuard.musicID).isEmpty }

    init() {
        super.init(FeatureInfo(id: "music-blocker", title: "Music App Blocker", summary: "Stops Music from opening when you press Play and it was not running.",
            icon: "music.note.slash", category: .audio, permissions: [.accessibility], keywords: ["itunes", "play", "media key", "headphones", "spotify", "airpods"],
            limitations: "Music is quit when it opens within 2 seconds of a Play press that reached this Mac's event stream while it was closed, and you did not click or type in between. Keyboard and Touch Bar media keys are seen; Bluetooth headphones usually send Play to macOS directly, and a launch they cause is then left alone, as is any launch that was not preceded by a Play press. Starting Spotify needs Automation access, which macOS asks for the first time."))
    }
    override func start() throws {
        rule = MusicLaunchGuard(window: window)
        token = try EventHub.shared.add([MediaKey.eventType, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown], priority: 900) {
            [weak self] t, e in self?.handle(t, e); return .pass
        }
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { if let app { self?.launched(app) } }
        }
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        launchObserver = nil; rule = MusicLaunchGuard()
    }

    /// Never changes the event: it only notes Play presses, and clicks or keys while a press is pending.
    func handle(_ t: CGEventType, _ e: CGEvent) {
        if t == MediaKey.eventType {
            guard let p = MediaKey.decode(e), p.key == MediaKey.play, p.down, !p.isRepeat else { return }
            rule.playPressed(at: now(), musicRunning: isMusicRunning())
        } else if rule.isWaiting {
            rule.userInput(at: now())
        }
    }
    func launched(_ app: NSRunningApplication) { if decide(app.bundleIdentifier) { Self.terminate(app) } }
    /// True when the app that just launched is to be quit; forwards play and tells the user.
    func decide(_ bundleID: String?) -> Bool {
        let byPlay = rule.launched(bundleID, at: now())
        guard byPlay || (always && bundleID == MusicLaunchGuard.musicID) else { return false }
        blocked += 1
        let forward = byPlay ? forwardTo : nil
        if let id = forward { Self.forward(to: id) }
        Feedback.toast(notify, "Kept Music from opening" + (forward.map { " · playing in \(AppNames.name($0))" } ?? ""), icon: "music.note")
        Feedback.play(sound)
        return true
    }

    private static func terminate(_ app: NSRunningApplication) {
        guard !Settings.isTesting else { return }
        app.hide()
        if app.terminate() { return }
        // Not quite ready to quit yet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if !app.isTerminated, !app.terminate() { Toast.show("Music could not be quit", icon: "exclamationmark.triangle") }
        }
    }
    private static func forward(to id: String) {
        guard !Settings.isTesting else { return }
        if id == spotify {
            Task {
                let r = await Shell.appleScript("tell application id \"\(spotify)\" to play")
                if !r.ok { Toast.show("Spotify did not start playing: \(r.stderr.isEmpty ? "Automation access may be missing" : r.stderr)", icon: "exclamationmark.triangle") }
            }
        } else if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            Opener.open(u)
        } else {
            Toast.show("\(id) was not found", icon: "exclamationmark.triangle")
        }
    }
    override var settingsView: AnyView? { AnyView(MusicBlockerView(f: self)) }
}

private struct MusicBlockerView: View {
    @ObservedObject var f: MusicBlocker
    var body: some View {
        SettingsGroup {
            SettingsRow("Instead, play in", detail: "Spotify starts playing; any other app is opened.") {
                Menu(f.forwardTo.map { AppNames.name($0) } ?? "Nothing") {
                    Button("Nothing") { f.forwardTo = nil }
                    Button("Spotify") { f.forwardTo = MusicBlocker.spotify }
                    Button("Other App…") { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier, id != MusicLaunchGuard.musicID { f.forwardTo = id } }
                }.frame(width: 160)
            }
            if f.isRunning { Text("Launches stopped since this was turned on: \(f.blocked)").font(.caption).foregroundStyle(.secondary) }
        }
        SettingsGroup("Behaviour", footer: "A launch counts as caused by Play when it happens this soon after the press, with no click or key in between.") {
            SliderRow("Play press counts for", value: $f.window, in: 0.5...6) { String(format: "%.1f s", $0) }
            ToggleRow(title: "Never let Music open", detail: "Also quits Music when you open it yourself.", isOn: $f.always)
        }
        SettingsGroup("Feedback") {
            SettingsRow("Tell me when it happens") { Toggle("Notify", isOn: $f.notify).toggleStyle(.switch).labelsHidden() }
            SoundRow(title: "Sound", sound: $f.sound)
        }
    }
}

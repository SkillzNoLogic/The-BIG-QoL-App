import AppKit
import ApplicationServices
import AVFoundation
import EventKit
import Speech
import IOKit.hid

public enum Permission: String, CaseIterable, Codable, Sendable, Identifiable {
    case accessibility, inputMonitoring, screenRecording, microphone, camera, calendar, reminders, speech, fullDiskAccess
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        case .screenRecording: "Screen & System Audio Recording"
        case .microphone: "Microphone"
        case .camera: "Camera"
        case .calendar: "Calendars"
        case .reminders: "Reminders"
        case .speech: "Speech Recognition"
        case .fullDiskAccess: "Full Disk Access"
        }
    }
    public var icon: String {
        switch self {
        case .accessibility: "accessibility"
        case .inputMonitoring: "keyboard"
        case .screenRecording: "rectangle.dashed.badge.record"
        case .microphone: "mic"
        case .camera: "camera"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .speech: "waveform"
        case .fullDiskAccess: "externaldrive"
        }
    }
    /// What the app does with it, in plain words.
    public var why: String {
        switch self {
        case .accessibility: "Lets the app move and resize windows, read the focused text field, and change keys, clicks and scrolling as they happen."
        case .inputMonitoring: "Lets the app see the keys and buttons you press, for shortcuts, Hyper Key, key sounds and the click and key filters."
        case .screenRecording: "Lets the app take screenshots and recordings, show window previews and titles, and control the sound of each app."
        case .microphone: "Used only while you dictate, record with your voice, or mute and check microphones."
        case .camera: "Used only while the camera mirror is open."
        case .calendar: "Shows your next events and join buttons in the notch."
        case .reminders: "Shows and adds reminders."
        case .speech: "Turns speech into text on this Mac."
        case .fullDiskAccess: "Lets the cleaner, uninstaller and messaging-downloads tools look inside other apps' folders."
        }
    }
    /// macOS only applies these to a running app after it restarts.
    public var needsRelaunch: Bool { self == .screenRecording || self == .inputMonitoring }
    /// Turned on by switching the app on in System Settings rather than by a one-click prompt.
    public var managedInSettings: Bool { [.accessibility, .inputMonitoring, .screenRecording, .fullDiskAccess].contains(self) }
    var pane: String {
        switch self {
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .screenRecording: "Privacy_ScreenCapture"
        case .microphone: "Privacy_Microphone"
        case .camera: "Privacy_Camera"
        case .calendar: "Privacy_Calendars"
        case .reminders: "Privacy_Reminders"
        case .speech: "Privacy_SpeechRecognition"
        case .fullDiskAccess: "Privacy_AllFiles"
        }
    }
    /// The service name `tccutil` uses.
    var tccService: String {
        switch self {
        case .accessibility: "Accessibility"
        case .inputMonitoring: "ListenEvent"
        case .screenRecording: "ScreenCapture"
        case .microphone: "Microphone"
        case .camera: "Camera"
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .speech: "SpeechRecognition"
        case .fullDiskAccess: "SystemPolicyAllFiles"
        }
    }
}

@MainActor
public final class Permissions: ObservableObject {
    public static let shared = Permissions()
    @Published public private(set) var revision = 0
    /// Granted since launch, but macOS applies them only after a restart.
    @Published public private(set) var pendingRelaunch: Set<Permission> = []
    /// True when this build differs from the one that ran last: macOS then often keeps the old build's switches,
    /// which look on in System Settings but do not apply to this copy.
    public let isNewBuild: Bool
    private var grantedAtLaunch: Set<Permission> = []
    private var lastGranted: Set<Permission> = []

    private init() {
        let exe = Bundle.main.executableURL
        let attrs = exe.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        let stamp = "\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\((attrs?[.size] as? Int) ?? 0)"
        let previous = Settings.defaults.string(forKey: "app.buildStamp")
        isNewBuild = previous != nil && previous != stamp
        if !Settings.isTesting { Settings.defaults.set(stamp, forKey: "app.buildStamp") }
        grantedAtLaunch = Set(Permission.allCases.filter { Self.check($0) })
        lastGranted = grantedAtLaunch
    }

    /// Never prompts.
    public func isGranted(_ p: Permission) -> Bool { Self.check(p) }

    nonisolated static func check(_ p: Permission) -> Bool {
        switch p {
        case .accessibility: return AXIsProcessTrusted()
        // The CG preflight answer can stay "no" after access is granted; the HID check is read fresh.
        case .inputMonitoring: return IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted || CGPreflightListenEventAccess()
        case .screenRecording: return CGPreflightScreenCaptureAccess() || canSeeOtherWindowTitles()
        case .microphone: return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .camera: return AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .calendar: return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        case .reminders: return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        case .speech: return SFSpeechRecognizer.authorizationStatus() == .authorized
        case .fullDiskAccess: return canReadProtectedFile()
        }
    }

    /// Without Screen Recording, macOS hides the titles of other apps' windows. Seeing one proves access, even when the preflight lags.
    nonisolated static func canSeeOtherWindowTitles() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let me = getpid()
        let system: Set<String> = ["Window Server", "Dock", "SystemUIServer", "Control Center", "Notification Center", "WindowManager", "Spotlight"]
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? Int32) != me, (w[kCGWindowLayer as String] as? Int) == 0,
                  let owner = w[kCGWindowOwnerName as String] as? String, !system.contains(owner),
                  let name = w[kCGWindowName as String] as? String else { return false }
            return !name.isEmpty
        }
    }

    /// Actually opens a file that only Full Disk Access can read, instead of trusting `access()`.
    nonisolated static func canReadProtectedFile() -> Bool {
        let home = NSHomeDirectory()
        for p in ["/Library/Application Support/com.apple.TCC/TCC.db", "/Library/Safari/Bookmarks.plist", "/Library/Mail"] {
            let path = home + p
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &dir) else { continue }
            if dir.boolValue { if (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil { return true } else { return false } }
            guard let h = FileHandle(forReadingAtPath: path) else { return false }
            defer { try? h.close() }
            return (try? h.read(upToCount: 1)) != nil
        }
        return false
    }

    /// Prompts the user. Only call in response to a click.
    public func request(_ p: Permission) {
        guard !Settings.isTesting else { return }
        let done: @Sendable () -> Void = { Task { @MainActor in self.refresh() } }
        switch p {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            openSettings(p)
        case .inputMonitoring: if !IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) { openSettings(p) }
        case .screenRecording: if !CGRequestScreenCaptureAccess() { openSettings(p) }
        case .microphone: ask(AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined, p) { AVCaptureDevice.requestAccess(for: .audio) { _ in done() } }
        case .camera: ask(AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined, p) { AVCaptureDevice.requestAccess(for: .video) { _ in done() } }
        case .calendar: ask(EKEventStore.authorizationStatus(for: .event) == .notDetermined, p) { EKEventStore().requestFullAccessToEvents { _, _ in done() } }
        case .reminders: ask(EKEventStore.authorizationStatus(for: .reminder) == .notDetermined, p) { EKEventStore().requestFullAccessToReminders { _, _ in done() } }
        case .speech: ask(SFSpeechRecognizer.authorizationStatus() == .notDetermined, p) { SFSpeechRecognizer.requestAuthorization { _ in done() } }
        case .fullDiskAccess: openSettings(p)
        }
    }
    private func ask(_ canAsk: Bool, _ p: Permission, _ go: () -> Void) { canAsk ? go() : openSettings(p) }

    public func openSettings(_ p: Permission) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(p.pane)")!)
    }

    /// Clears this app's saved answer for a permission so macOS asks again. Fixes the switch that is on in System Settings
    /// but belongs to an older build. Asks for an administrator password only if the normal way is refused. Click only.
    public func repair(_ p: Permission) async -> Bool {
        guard !Settings.isTesting, let id = Bundle.main.bundleIdentifier else { return false }
        var r = await Shell.run("/usr/bin/tccutil", ["reset", p.tccService, id], timeout: 20)
        if !r.ok {
            r = await Shell.runAsAdmin([["/usr/bin/tccutil", "reset", p.tccService, id]], prompt: "The BIG QoL App wants to clear its old \(p.title) entry so macOS can ask again.")
        }
        guard r.ok else { return false }
        try? await Task.sleep(for: .milliseconds(400))
        request(p)
        refresh()
        return true
    }

    /// Restarts the app so that permissions macOS applies only at launch take effect.
    public func relaunch() {
        let path = Bundle.main.bundlePath, pid = getpid()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Waits for this process to end, lets LaunchServices notice, then opens a fresh copy (-n: never just re-activate the dying one).
        p.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; sleep 1; /usr/bin/open -n \"$0\"", path]
        try? p.run()
        // Not directly: quitting waits for main-actor tasks, which cannot run while a task or this call stack holds the main actor.
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    /// Called when the app becomes active and by a slow poll while anything is waiting.
    public func refresh() {
        let now = Set(Permission.allCases.filter { Self.check($0) })
        let gained = now.subtracting(lastGranted)
        lastGranted = now
        pendingRelaunch = Set(now.filter { $0.needsRelaunch }.subtracting(grantedAtLaunch))
        revision += 1
        FeatureRegistry.shared.retryWaiting(gained: gained)
    }

    /// Permissions needed by features that are turned on, most important first.
    public func needed(by features: [Feature]) -> [Permission] {
        let all = Set(features.flatMap(\.requiredPermissions))
        return Permission.allCases.filter(all.contains)
    }
}

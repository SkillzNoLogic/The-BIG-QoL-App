import SwiftUI
import AppKit
import CoreAudio
import CoreMediaIO
import ApplicationServices
import QoLCore

struct KeyCombo: Equatable { var code: CGKeyCode; var flags: CGEventFlags }

/// Apps that hold calls, with the shortcuts their makers document.
struct MeetingApp: Equatable {
    var name: String
    var bundles: [String]
    var mute: KeyCombo?
    var leave: KeyCombo?
    var isBrowser = false

    static let all = [
        MeetingApp(name: "Zoom", bundles: ["us.zoom.xos"], mute: KeyCombo(code: 0, flags: [.maskCommand, .maskShift]), leave: KeyCombo(code: 13, flags: .maskCommand)),
        MeetingApp(name: "Teams", bundles: ["com.microsoft.teams2", "com.microsoft.teams"], mute: KeyCombo(code: 46, flags: [.maskCommand, .maskShift]), leave: KeyCombo(code: 4, flags: [.maskCommand, .maskShift])),
        MeetingApp(name: "Slack", bundles: ["com.tinyspeck.slackmacgap"], mute: KeyCombo(code: 49, flags: [.maskCommand, .maskShift]), leave: KeyCombo(code: 4, flags: [.maskCommand, .maskShift])),
        MeetingApp(name: "Webex", bundles: ["Cisco-Systems.Spark", "com.webex.meetingmanager"], leave: KeyCombo(code: 37, flags: .maskCommand)),
        MeetingApp(name: "Discord", bundles: ["com.hnc.Discord"], mute: KeyCombo(code: 46, flags: [.maskCommand, .maskShift])),
        MeetingApp(name: "FaceTime", bundles: ["com.apple.FaceTime", "com.apple.avconferenced"]),
        MeetingApp(name: "Browser call", bundles: ["com.google.Chrome", "com.apple.Safari", "com.apple.WebKit", "com.microsoft.edgemac", "company.thebrowser.Browser", "org.mozilla.firefox", "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi"], isBrowser: true),
    ]
    /// Helpers such as "com.google.Chrome.helper" count for their parent.
    static func match(_ recording: [String]) -> (app: MeetingApp, bundle: String)? {
        for a in all { for b in a.bundles { if recording.contains(where: { $0 == b || $0.hasPrefix(b + ".") }) { return (a, b) } } }
        return nil
    }
}

/// Whether any camera is in use. Asks CoreMediaIO for the state only; never opens a camera.
enum CameraState {
    static func inUse() -> Bool {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0, used: UInt32 = 0
        let sys = CMIOObjectID(kCMIOObjectSystemObject)
        guard CMIOObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == 0, size > 0 else { return false }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(sys, &a, 0, nil, size, &used, &ids) == 0 else { return false }
        return ids.contains { id in
            var r = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))
            var on: UInt32 = 0, n: UInt32 = 0
            return CMIOObjectGetPropertyData(id, &r, 0, nil, 4, &n, &on) == 0 && on != 0
        }
    }
}

@MainActor
final class MeetingControlsFeature: Feature {
    struct Call: Equatable { var name: String; var bundle: String; var since: Date; var camera: Bool; var app: MeetingApp?
        static func == (a: Self, b: Self) -> Bool { a.bundle == b.bundle && a.since == b.since && a.camera == b.camera } }
    @Published private(set) var call: Call?
    @Published private(set) var micMuted = false
    @Setting("meeting-controls.anyMic") var anyApp = false
    @Setting("meeting-controls.timer") var showTimer = true
    @Setting("meeting-controls.camera") var showCamera = true
    /// Turns the microphone back on when the call ends, if it was muted here.
    @Setting("meeting-controls.unmuteAfter") var unmuteAfter = false
    /// Seconds between looks at the camera during a call.
    @Setting("meeting-controls.poll") var cameraPoll = 5.0
    private let system = AudioWatcher(), device = AudioWatcher()
    private var timer: Timer?
    private var savedInput: Double?
    /// The microphone was muted by this feature, not by the user elsewhere. Only then is it turned back on.
    private(set) var mutedHere = false

    init() {
        super.init(FeatureInfo(id: "meeting-controls", title: "Meeting Controls", summary: "Notices a call in progress and lets you mute the microphone, leave, or join the next meeting.",
                               icon: "video", category: .notch, maturity: .beta, keywords: ["zoom", "teams", "meet", "mute", "call"],
                               limitations: "A call is recognised by an app using the microphone, so a listen-only call without microphone is missed. Mute silences the microphone for every app and is undone when this is turned off. Leaving sends the app's own shortcut (Zoom, Teams, Slack, Webex) and needs Accessibility; browsers and FaceTime have none, so their window is brought forward instead."))
    }
    override func start() throws {
        system.watch(AudioObjectID(kAudioObjectSystemObject), SystemAudio.inputDevice) { [weak self] in self?.watchInput() }
        system.watch(AudioObjectID(kAudioObjectSystemObject), SystemAudio.address(kAudioHardwarePropertyProcessObjectList)) { [weak self] in self?.check() }
        watchInput()
    }
    override func stop() {
        if mutedHere, micMuted { setMuted(false) }
        mutedHere = false
        system.stop(); device.stop(); timer?.invalidate(); timer = nil
        call = nil; LiveActivities.shared.end("meeting")
    }
    private func watchInput() {
        device.stop()
        if let d = SystemAudio.device(input: true) {
            device.watch(d, SystemAudio.address(kAudioDevicePropertyDeviceIsRunningSomewhere)) { [weak self] in self?.check() }
            device.watch(d, SystemAudio.muteAddress(input: true)) { [weak self] in self?.readMute() }
        }
        readMute(); check()
    }
    private func readMute() {
        let m = SystemAudio.muted(input: true) ?? (savedInput != nil)
        // Unmuted from somewhere else: a later mute from elsewhere must not count as ours.
        if !m { mutedHere = false }
        if m != micMuted { micMuted = m; publish() }
    }

    private func check() {
        let recording = SystemAudio.recordingApps().filter { $0 != Bundle.main.bundleIdentifier }
        var found: Call?
        if let m = MeetingApp.match(recording) { found = Call(name: m.app.name, bundle: m.bundle, since: .now, camera: CameraState.inUse(), app: m.app) }
        else if anyApp, let b = recording.first { found = Call(name: NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.localizedName ?? "Microphone", bundle: b, since: .now, camera: CameraState.inUse(), app: nil) }
        if var f = found {
            if let c = call, c.bundle == f.bundle { f.since = c.since }
            if f != call { call = f; publish() }
            // The camera has no simple listener; look now and then, only during a call.
            if timer == nil { let p = cameraPoll.clamped(1...30); let t = Timer.scheduledTimer(withTimeInterval: p, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }; t.tolerance = p * 0.2; timer = t }
        } else {
            timer?.invalidate(); timer = nil
            if call != nil {
                call = nil; publish()
                if Self.shouldUnmute(after: unmuteAfter, muted: micMuted, mutedHere: mutedHere) { setMuted(false) }
            }
        }
    }
    func refresh() { publish() }
    private func publish() {
        guard let c = call else { LiveActivities.shared.end("meeting"); return }
        LiveActivities.shared.post(Self.activity(c, muted: micMuted, timer: showTimer, camera: showCamera))
    }
    /// Only a microphone this feature muted is turned back on; one the user muted elsewhere stays muted.
    static func shouldUnmute(after setting: Bool, muted: Bool, mutedHere: Bool) -> Bool { setting && muted && mutedHere }
    static func activity(_ c: Call, muted: Bool, timer: Bool = true, camera: Bool = true) -> LiveActivity {
        LiveActivity(id: "meeting", kind: .meeting, title: c.name, subtitle: muted ? "Microphone muted" : "Microphone in use", leadingWidth: 40, trailingWidth: 46, tab: "meeting-controls.page", tint: Ink.green) {
            HStack(spacing: 5) {
                Image(systemName: muted ? "mic.slash.fill" : "mic.fill").foregroundStyle(muted ? Ink.red : Ink.green)
                if camera, c.camera { Image(systemName: "video.fill").font(.system(size: 10)).foregroundStyle(Ink.green) }
            }
        } trailing: {
            if timer { Text(c.since, style: .timer).monospacedDigit().foregroundStyle(Ink.green).lineLimit(1) }
            else { Circle().fill(Ink.green).frame(width: 7, height: 7) }
        }
    }

    /// Uses the device's mute switch, or turns its level down to zero and remembers it.
    func setMuted(_ on: Bool) {
        var ok = SystemAudio.setMuted(on, input: true)
        if !ok {
            if on { savedInput = SystemAudio.volume(input: true); ok = savedInput != nil && SystemAudio.setVolume(0, input: true) }
            else { ok = SystemAudio.setVolume(savedInput ?? 0.7, input: true); savedInput = nil }
        }
        if ok { micMuted = on; mutedHere = on; publish() } else { savedInput = nil; Toast.show("This microphone cannot be muted by software", icon: "exclamationmark.triangle") }
    }
    func showCall() {
        guard let c = call, let a = NSRunningApplication.runningApplications(withBundleIdentifier: c.bundle).first else { return }
        a.activate()
    }
    func leave() {
        guard let c = call else { return }
        guard let k = c.app?.leave else { showCall(); Toast.show("Leave the call in its window", icon: "arrow.up.forward.app"); return }
        guard AXIsProcessTrusted() else { Permissions.shared.request(.accessibility); return }
        showCall()
        // Only send the shortcut once the right app really is in front.
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == c.bundle { Synth.key(k.code, flags: k.flags); return }
            }
            Toast.show("Could not bring \(c.name) to the front", icon: "exclamationmark.triangle")
        }
    }
    func joinNext() {
        if let c = FeatureRegistry.shared.feature(CalendarFeature.self), c.isRunning { c.joinNext() } else { Toast.show("Turn on Calendar to join meetings", icon: "calendar") }
    }
    func inject(_ c: Call?) { call = c }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "meeting-controls.mute", title: "Mute or Unmute Microphone", icon: "mic.slash") { [weak self] in
            guard let self else { return }
            self.setMuted(!self.micMuted); Toast.show(self.micMuted ? "Microphone muted" : "Microphone on", icon: self.micMuted ? "mic.slash" : "mic")
        },
        QoLCommand(id: "meeting-controls.leave", title: "Leave Call", icon: "phone.down") { [weak self] in self?.leave() }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "meeting-controls.page", title: "Call", icon: "video.fill", size: .page) { MeetingPage(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(MeetingSettings(f: self)) }
    override func settingsDidReset() { publish() }
}

private struct MeetingSettings: View {
    @ObservedObject var f: MeetingControlsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Next to the notch") {
                SwitchRow("How long the call has lasted", detail: "Off shows a green dot instead.", isOn: $f.showTimer).onChange(of: f.showTimer) { f.refresh() }
                SwitchRow("Camera symbol while the camera is on", isOn: $f.showCamera).onChange(of: f.showCamera) { f.refresh() }
            }
            SettingsGroup("Behaviour") {
                SwitchRow("Show any app that uses the microphone", detail: "Otherwise only known call apps and browsers.", isOn: $f.anyApp)
                SwitchRow("Turn the microphone back on after a call", detail: "Only when it was muted here.", isOn: $f.unmuteAfter)
                SliderRow("Look at the camera every", value: $f.cameraPoll, in: 2...15) { "\(Int($0)) s" }
            }
        }
    }
}

struct MeetingPage: View {
    @ObservedObject var f: MeetingControlsFeature
    var body: some View {
        let next = FeatureRegistry.shared.feature(CalendarFeature.self).flatMap { $0.isRunning ? $0.next : nil }
        VStack(spacing: 14) {
            if let c = f.call {
                VStack(spacing: 3) {
                    Text(c.name).font(.system(size: 17, weight: .bold))
                    HStack(spacing: 6) { Circle().fill(Ink.green).frame(width: 7, height: 7); Text(c.since, style: .timer).monospacedDigit(); if c.camera { Text("· Camera on") } }.font(.system(size: 12)).foregroundStyle(Ink.secondary)
                }
                HStack(spacing: 26) {
                    big(f.micMuted ? "mic.slash.fill" : "mic.fill", f.micMuted ? "Unmute" : "Mute", f.micMuted ? .white : nil, f.micMuted ? .black : .white) { f.setMuted(!f.micMuted) }
                    big("macwindow", "Show", nil, .white) { f.showCall() }
                    if c.app?.leave != nil { big("phone.down.fill", "Leave", Ink.red, .white) { f.leave() } }
                }
            } else {
                EmptyHint(icon: "video.slash", title: "No call in progress", detail: "Controls appear when a call app or browser uses the microphone.").fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(f.micMuted ? "Unmute microphone" : "Mute microphone") { f.setMuted(!f.micMuted) }.buttonStyle(PillButtonStyle(tint: f.micMuted ? Ink.red : .white))
                    if let n = next, n.join != nil { Button("Join “\(n.title)” \(n.start.relativeShort())") { f.joinNext() }.buttonStyle(PillButtonStyle(tint: Ink.green, prominent: true)) }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).springAnimation(value: f.call == nil)
    }
    private func big(_ icon: String, _ label: String, _ bg: Color?, _ fg: Color, _ a: @escaping () -> Void) -> some View {
        Button(action: a) {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundStyle(fg)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 56, height: 56).notchGlass(Circle(), tint: bg?.opacity(0.95), interactive: true)
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.secondary).contentTransition(.opacity)
            }
        }.buttonStyle(PressStyle()).hoverLift(1.05).springAnimation(value: icon, Motion.snappy).accessibilityLabel(label)
    }
}

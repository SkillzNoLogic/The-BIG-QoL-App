import SwiftUI
import AppKit
import AudioToolbox
import QoLCore

/// Hardware media key carried by a system-defined event.
struct SystemKey: Equatable {
    enum Key: Int { case soundUp = 0, soundDown = 1, brightnessUp = 2, brightnessDown = 3, mute = 7 }
    var key: Key
    var down: Bool
    var isRepeat: Bool
    /// `data1` of an NX_SUBTYPE_AUX_CONTROL_BUTTONS event.
    init?(subtype: Int, data1: Int) {
        guard subtype == 8, let k = Key(rawValue: (data1 >> 16) & 0xFFFF) else { return nil }
        key = k; down = (data1 >> 8) & 0xFF == 0xA; isRepeat = data1 & 1 == 1
        guard down || (data1 >> 8) & 0xFF == 0xB else { return nil }
    }
}

enum LevelStep {
    /// One of 16 steps, or a quarter of one with ⇧⌥ held, snapped to the grid like macOS does.
    static func next(_ v: Double, up: Bool, fine: Bool) -> Double {
        let n = fine ? 64.0 : 16.0, p = v * n
        let t = up ? (p + 0.01).rounded(.down) + 1 : (p - 0.01).rounded(.up) - 1
        return min(1, max(0, t / n))
    }
}

/// Built-in and Apple display brightness through the private DisplayServices framework.
@MainActor
enum DisplayBrightness {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias Can = @convention(c) (CGDirectDisplayID) -> Bool
    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static func fn<T>(_ n: String, _ t: T.Type) -> T? { lib.flatMap { dlsym($0, n) }.map { unsafeBitCast($0, to: t) } }
    private static let getter = fn("DisplayServicesGetBrightness", Get.self)
    private static let setter = fn("DisplayServicesSetBrightness", Set.self)
    private static let can = fn("DisplayServicesCanChangeBrightness", Can.self)
    /// The display the brightness keys act on: the built-in one, else the first that reports support.
    static var display: CGDirectDisplayID? {
        let ids = NSScreen.screens.map(\.displayID).filter { can?($0) == true }
        return ids.first { CGDisplayIsBuiltin($0) != 0 } ?? ids.first
    }
    static var value: Double? {
        guard let d = display, let getter else { return nil }
        var v: Float = 0
        return getter(d, &v) == 0 ? Double(v) : nil
    }
    static func set(_ v: Double) -> Bool {
        guard let d = display, let setter else { return false }
        return setter(d, Float(min(1, max(0, v)))) == 0
    }
}

@MainActor
final class NotchHUDFeature: Feature {
    enum Level { case volume, brightness, microphone }
    @Setting("notch-hud.replace") var replace = true
    @Setting("notch-hud.volume") var showVolume = true
    @Setting("notch-hud.brightness") var showBrightness = true
    @Setting("notch-hud.mic") var showMic = true
    @Setting("notch-hud.seconds") var seconds = 1.4
    @Setting("notch-hud.style") var style = HUDStyle.full
    @Setting("notch-hud.volumeColor") var volumeColor = Accent.automatic
    @Setting("notch-hud.brightnessColor") var brightnessColor = Accent.automatic
    @Setting("notch-hud.micColor") var micColor = Accent.automatic
    /// Every key press moves a quarter step, as if ⇧⌥ were held.
    @Setting("notch-hud.fine") var alwaysFine = false
    /// A click when the volume keys change the volume, as macOS can do.
    @Setting("notch-hud.feedback") var feedback = false
    @Setting("notch-hud.feedbackSound") var feedbackSound = "Pop"
    @Published private(set) var keysNote: String?
    private var tap: UUID?
    private let system = AudioWatcher(), device = AudioWatcher()
    private var last: [String: Double] = [:]
    /// Keys whose press we handled; their release must be swallowed too.
    private var swallowed = Set<Int>()

    init() {
        super.init(FeatureInfo(id: "notch-hud", title: "Volume & Brightness in the Notch", summary: "Shows volume, brightness and microphone changes in the notch instead of the macOS overlay.",
                               icon: "speaker.wave.2.fill", category: .notch, maturity: .beta, keywords: ["hud", "osd", "sound", "mute"],
                               limitations: "The macOS overlay is replaced only when this app can do the change itself: volume on devices with software volume, brightness on the built-in or an Apple display. Everything else keeps working as usual and shows the macOS overlay. Changes made elsewhere show volume and microphone only."))
    }

    override func start() throws {
        if replace { installTap() }
        let sys = AudioObjectID(kAudioObjectSystemObject)
        for a in [SystemAudio.outputDevice, SystemAudio.inputDevice] { system.watch(sys, a) { [weak self] in self?.watchDevices() } }
        watchDevices()
    }
    override func stop() {
        EventHub.shared.remove(tap); tap = nil; swallowed = []
        system.stop(); device.stop(); last = [:]; keysNote = nil
        LiveActivities.shared.end("hud")
    }
    func setReplace(_ on: Bool) {
        replace = on
        guard isRunning else { return }
        EventHub.shared.remove(tap); tap = nil; keysNote = nil
        if on { installTap() }
    }
    private func installTap() {
        guard let t = CGEventType(rawValue: 14) else { return } // NX_SYSDEFINED
        // Low priority: features that drive external displays get the key first.
        do { tap = try EventHub.shared.add([t], priority: -10) { [weak self] _, e in self?.handle(e) ?? .pass } }
        catch { keysNote = "Allow Accessibility to replace the macOS overlay. Until then both are shown." }
    }

    private func watchDevices() {
        device.stop()
        for input in [false, true] {
            guard let d = SystemAudio.device(input: input) else { continue }
            remember(input)
            for a in [SystemAudio.volumeAddress(input: input), SystemAudio.muteAddress(input: input)] {
                device.watch(d, a) { [weak self] in self?.audioChanged(input) }
            }
        }
    }
    private func signature(_ input: Bool) -> Double { SystemAudio.muted(input: input) == true ? -1 : SystemAudio.volume(input: input) ?? 0 }
    private func remember(_ input: Bool) { last[input ? "in" : "out"] = signature(input) }
    private func audioChanged(_ input: Bool) {
        let k = input ? "in" : "out", v = signature(input)
        guard abs((last[k] ?? -9) - v) > 0.001 else { return }
        last[k] = v
        show(input ? .microphone : .volume)
    }

    private func handle(_ e: CGEvent) -> EventHub.Verdict {
        guard let n = NSEvent(cgEvent: e), let k = SystemKey(subtype: Int(n.subtype.rawValue), data1: n.data1) else { return .pass }
        if !k.down { return swallowed.remove(k.key.rawValue) != nil ? .consume : .pass }
        let held = n.modifierFlags.contains([.shift, .option])
        // ⌥ alone opens the matching settings pane: leave it to macOS.
        if n.modifierFlags.contains(.option), !held { return .pass }
        guard change(k, fine: Self.fine(held: held, always: alwaysFine)) else { return .pass }
        swallowed.insert(k.key.rawValue)
        return .consume
    }
    private func change(_ k: SystemKey, fine: Bool) -> Bool {
        switch k.key {
        case .soundUp, .soundDown:
            guard showVolume, let v = SystemAudio.volume() else { return false }
            let n = LevelStep.next(SystemAudio.muted() == true && k.key == .soundUp ? v - 1.0 / 16 : v, up: k.key == .soundUp, fine: fine)
            guard SystemAudio.setVolume(n) else { return false }
            SystemAudio.setMuted(n == 0)
            if feedback, !k.isRepeat { Chime.play(feedbackSound) }
            remember(false); show(.volume)
        case .mute:
            guard showVolume, let m = SystemAudio.muted() else { return false }
            if k.isRepeat { return true }
            guard SystemAudio.setMuted(!m) else { return false }
            remember(false); show(.volume)
        case .brightnessUp, .brightnessDown:
            guard showBrightness, let v = DisplayBrightness.value, DisplayBrightness.set(LevelStep.next(v, up: k.key == .brightnessUp, fine: fine)) else { return false }
            show(.brightness)
        }
        return true
    }

    func show(_ l: Level) {
        let value: Double, icon: String, title: String, tint: Color
        switch l {
        case .volume:
            guard showVolume else { return }
            let m = SystemAudio.muted() == true; value = m ? 0 : SystemAudio.volume() ?? 0; tint = volumeColor.color(.white)
            icon = Self.volumeIcon(value, muted: m); title = m ? "Muted" : "Volume \(Int((value * 100).rounded())) percent"
        case .brightness:
            value = DisplayBrightness.value ?? 0; icon = value < 0.5 ? "sun.min.fill" : "sun.max.fill"; title = "Brightness \(Int((value * 100).rounded())) percent"; tint = brightnessColor.color(Ink.yellow)
        case .microphone:
            guard showMic else { return }
            let m = SystemAudio.muted(input: true) == true; value = m ? 0 : SystemAudio.volume(input: true) ?? 0
            icon = m || value == 0 ? "mic.slash.fill" : "mic.fill"; title = m ? "Microphone muted" : "Microphone \(Int((value * 100).rounded())) percent"; tint = m ? Ink.red : micColor.color(Ink.orange)
        }
        LiveActivities.shared.post(Self.activity(icon: icon, value: value, title: title, tint: tint, style: style), for: seconds)
    }
    static func volumeIcon(_ v: Double, muted: Bool) -> String {
        muted || v <= 0 ? "speaker.slash.fill" : v < 0.34 ? "speaker.wave.1.fill" : v < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
    }
    /// Quarter steps when ⇧⌥ is held or always is on.
    static func fine(held: Bool, always: Bool) -> Bool { held || always }
    static func activity(icon: String, value: Double, title: String, tint: Color, style: HUDStyle = .full) -> LiveActivity {
        // The number sits next to the icon with the bar, or alone on the other side.
        let number = style == .full, bar = style != .number
        return LiveActivity(id: "hud", kind: .hud, title: title, leadingWidth: number ? 72 : 30, trailingWidth: bar ? 72 : 44, tint: tint) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint).frame(width: 20).contentTransition(.symbolEffect(.replace))
                if number { Text("\(Int((value * 100).rounded()))").monospacedDigit().frame(width: 28, alignment: .leading).contentTransition(.numericText(value: value)).springAnimation(value: value, Motion.snappy) }
                Spacer(minLength: 0)
            }
        } trailing: {
            // The bar glides by itself (see `LevelBar`).
            if bar { LevelBar(value: value, color: tint, height: 5, label: title) }
            else { Text("\(Int((value * 100).rounded()))%").monospacedDigit().foregroundStyle(tint).fixedSize().contentTransition(.numericText(value: value)).springAnimation(value: value, Motion.snappy) }
        }
    }

    override var settingsView: AnyView? { AnyView(HUDSettings(f: self)) }
}

/// What the level shows next to the notch.
enum HUDStyle: String, Codable, CaseIterable, Identifiable {
    case full, bar, number
    var id: String { rawValue }
    var title: String { switch self { case .full: "Bar and number"; case .bar: "Bar only"; case .number: "Number only" } }
}

private struct HUDSettings: View {
    @ObservedObject var f: NotchHUDFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !Permissions.shared.isGranted(.accessibility) {
                StatusStrip("Replacing the macOS overlay needs Accessibility.", symbol: "hand.raised", color: .orange) {
                    Button("Allow Accessibility…") { Permissions.shared.request(.accessibility) }.glassButtonStyle(prominent: true)
                }
            }
            SettingsGroup("Show in the notch", footer: f.keysNote) {
                SettingsRow("Replace the macOS overlay", detail: "Handles the volume and brightness keys itself. Needs Accessibility.") {
                    Toggle("", isOn: Binding(get: { f.replace }, set: f.setReplace)).toggleStyle(.switch)
                }
                SwitchRow("Volume", isOn: $f.showVolume)
                SwitchRow("Brightness", isOn: $f.showBrightness)
                SwitchRow("Microphone", isOn: $f.showMic)
                SliderRow("Stay for", value: $f.seconds, in: 0.6...4) { String(format: "%.1f s", $0) }
            }
            SettingsGroup("Appearance") {
                ChoiceRow("Level", HUDStyle.allCases, selection: $f.style) { $0.title }
                AccentRow("Volume colour", selection: $f.volumeColor, automatic: .white, automaticHelp: "White")
                AccentRow("Brightness colour", selection: $f.brightnessColor, automatic: Ink.yellow, automaticHelp: "Yellow")
                AccentRow("Microphone colour", detail: "Muted is always red.", selection: $f.micColor, automatic: Ink.orange, automaticHelp: "Orange")
            }
            SettingsGroup("Keys", footer: "These apply only while the macOS overlay is replaced.") {
                SwitchRow("Always use small steps", detail: "Each press moves a quarter of a step, as with ⇧⌥ held.", isOn: $f.alwaysFine)
                SwitchRow("Click when the volume changes", isOn: $f.feedback)
                if f.feedback { SoundRow("Sound", name: $f.feedbackSound) }
            }
            .springAnimation(value: f.feedback)
        }
    }
}

import SwiftUI
import AVFoundation
import Carbon.HIToolbox
import QoLCore

/// Synthesises a switch from three parts: a click transient, the case resonance and the bottoming-out thud.
struct SwitchSound: Hashable {
    enum Profile: String, Codable, CaseIterable {
        case blue, brown, red, topre, typewriter
        var title: String {
            switch self { case .blue: "Clicky"; case .brown: "Tactile"; case .red: "Linear"; case .topre: "Soft thock"; case .typewriter: "Typewriter" }
        }
    }
    enum Key: CaseIterable { case normal, wide }
    var profile: Profile, key: Key, isDown: Bool, variant: Int

    private struct Voice { var click, clickHz, clickDecay, body, bodyHz, bodyDecay, thud, thudHz, thudDecay, noise: Double }
    private var voice: Voice {
        switch profile {
        case .blue: Voice(click: 0.9, clickHz: 4200, clickDecay: 0.004, body: 0.35, bodyHz: 1500, bodyDecay: 0.014, thud: 0.35, thudHz: 260, thudDecay: 0.022, noise: 0.5)
        case .brown: Voice(click: 0.35, clickHz: 2600, clickDecay: 0.005, body: 0.4, bodyHz: 1050, bodyDecay: 0.016, thud: 0.55, thudHz: 210, thudDecay: 0.028, noise: 0.45)
        case .red: Voice(click: 0.12, clickHz: 2200, clickDecay: 0.004, body: 0.35, bodyHz: 820, bodyDecay: 0.018, thud: 0.65, thudHz: 180, thudDecay: 0.030, noise: 0.35)
        case .topre: Voice(click: 0.04, clickHz: 1500, clickDecay: 0.004, body: 0.3, bodyHz: 520, bodyDecay: 0.024, thud: 0.85, thudHz: 140, thudDecay: 0.040, noise: 0.2)
        case .typewriter: Voice(click: 1.0, clickHz: 3300, clickDecay: 0.008, body: 0.6, bodyHz: 1900, bodyDecay: 0.030, thud: 0.5, thudHz: 320, thudDecay: 0.035, noise: 0.8)
        }
    }

    func render(sampleRate: Double) -> [Float] {
        var v = voice
        if key == .wide { v.thudHz *= 0.72; v.bodyHz *= 0.8; v.thud *= 1.25; v.thudDecay *= 1.3 }
        if !isDown { v.thud *= 0.25; v.body *= 0.7; v.bodyHz *= 1.25; v.clickHz *= 1.15; v.click *= 0.6 }
        // A few per cent of variation stops repeated keys from sounding like a machine gun.
        var seed = UInt64(variant + 1) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(isDown ? 7 : 13)
        func random() -> Double { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Double(seed % 20001) / 10000 - 1 }
        let detune = 1 + random() * 0.04
        let n = Int(sampleRate * (isDown ? 0.16 : 0.09))
        var out = [Float](repeating: 0, count: n), low = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            low += 0.35 * (random() - low)
            let click = v.click * exp(-t / v.clickDecay) * (sin(2 * .pi * v.clickHz * detune * t) * 0.6 + low * 0.8)
            let body = v.body * exp(-t / v.bodyDecay) * (sin(2 * .pi * v.bodyHz * detune * t) + 0.5 * sin(2 * .pi * v.bodyHz * 1.53 * detune * t)) * 0.6
            let thud = v.thud * exp(-t / v.thudDecay) * sin(2 * .pi * v.thudHz * (1 + 0.5 * exp(-t / 0.006)) * t)
            let rattle = v.noise * 0.25 * exp(-t / (v.bodyDecay * 1.4)) * low
            let attack = min(1, t / 0.0005), release = min(1, Double(n - 1 - i) / (sampleRate * 0.01))
            out[i] = Float(tanh((click + body + thud + rattle) * 0.8) * attack * release)
        }
        let peak = out.map(abs).max() ?? 0, target: Float = isDown ? 0.8 : 0.4
        return peak > 0 ? out.map { $0 * target / peak } : out
    }
}

/// Players with buffers rendered in advance. Stops the audio hardware after a while without typing.
@MainActor final class KeySoundPlayer {
    private var engine: AVAudioEngine?
    private var players: [AVAudioPlayerNode] = []
    private var buffers: [SwitchSound: AVAudioPCMBuffer] = [:]
    private var next = 0, profile: SwitchSound.Profile?
    private var idle: DispatchWorkItem?
    private static let variants = 4
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private let observers = Observers()

    func play(_ p: SwitchSound.Profile, key: SwitchSound.Key, down: Bool, volume: Float, vary: Bool = true) {
        guard !Settings.isTesting else { return }
        if profile != p { load(p) }
        guard ready(), let b = buffers[SwitchSound(profile: p, key: key, isDown: down, variant: vary ? Int.random(in: 0..<Self.variants) : 0)] else { return }
        let n = players[next]; next = (next + 1) % players.count
        n.volume = volume
        n.scheduleBuffer(b, at: nil, options: .interrupts)
        if !n.isPlaying { n.play() }
        idle?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.engine?.pause() } }
        idle = w; DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: w)
    }
    private func load(_ p: SwitchSound.Profile) {
        buffers = [:]; profile = p
        for k in SwitchSound.Key.allCases { for d in [true, false] { for v in 0..<Self.variants {
            let s = SwitchSound(profile: p, key: k, isDown: d, variant: v), x = s.render(sampleRate: format.sampleRate)
            guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(x.count)), let c = b.floatChannelData else { continue }
            x.withUnsafeBufferPointer { c[0].update(from: $0.baseAddress!, count: x.count) }
            b.frameLength = AVAudioFrameCount(x.count); buffers[s] = b
        } } }
    }
    private func ready() -> Bool {
        if engine == nil {
            let e = AVAudioEngine()
            players = (0..<12).map { _ in AVAudioPlayerNode() }
            for n in players { e.attach(n); e.connect(n, to: e.mainMixerNode, format: format) }
            engine = e
            // The output device changed: connections are re-made by a fresh engine on the next key.
            observers.on(.AVAudioEngineConfigurationChange) { [weak self] in self?.teardown() }
        }
        guard let engine else { return false }
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch { Log.error("key-sounds: \(error.localizedDescription)"); teardown(); return false }
        }
        return true
    }
    private func teardown() { observers.removeAll(); players.forEach { $0.stop() }; engine?.stop(); engine = nil; players = []; next = 0 }
    func stop() { idle?.cancel(); idle = nil; teardown(); buffers = [:]; profile = nil }
}

final class KeySounds: Feature {
    @Setting("key-sounds.profile") var profile = SwitchSound.Profile.brown
    @Setting("key-sounds.volume") var volume = 0.4
    @Setting("key-sounds.release") var releaseSound = true
    /// Space, Return, Delete and Tab sound deeper, like wide keycaps.
    @Setting("key-sounds.wide-keys") var wideKeys = true
    /// Small random differences between presses; off plays the identical sound every time.
    @Setting("key-sounds.variation") var variation = true
    @Setting("key-sounds.modifiers") var modifierKeys = false { didSet { if isRunning { do { try register() } catch { fail(error.localizedDescription) } } } }
    @Setting("key-sounds.clicks") var mouseClicks = false { didSet { if isRunning { do { try register() } catch { fail(error.localizedDescription) } } } }
    @Setting("key-sounds.apps") var apps = AppFilter()
    private var token: UUID?
    private let player = KeySoundPlayer()
    private var down = Set<Int64>()

    init() {
        super.init(FeatureInfo(id: "key-sounds", title: "Keyboard Sounds", summary: "Every key sounds like a mechanical switch.",
            icon: "speaker.wave.2.bubble", category: .input, permissions: [.accessibility], keywords: ["mechvibes", "mechanical", "click", "typing"],
            limitations: "Silent while a password field is active, because macOS hides those keys. The first key after a break can sound slightly late."))
    }
    override func start() throws { try register() }
    private func register() throws {
        EventHub.shared.remove(token); token = nil
        let types: [CGEventType] = [.keyDown, .keyUp] + (modifierKeys ? [.flagsChanged] : []) + (mouseClicks ? [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp] : [])
        token = try EventHub.shared.add(types, priority: -20) { [weak self] t, e in self?.handle(t, e); return .pass }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; down = []; player.stop() }
    private static let wideCodes: Set<Int64> = [Int64(kVK_Space), Int64(kVK_Return), Int64(kVK_Delete), Int64(kVK_Tab)]
    /// Mouse buttons are kept apart from key codes in `down`.
    private static let mouseBase: Int64 = 1000
    /// Pure: whether this event makes a sound, and which. nil: silent.
    static func sound(_ t: CGEventType, key k: Int64, isRepeat: Bool, down: inout Set<Int64>, release: Bool, wideKeys: Bool) -> (key: SwitchSound.Key, down: Bool)? {
        let wide: SwitchSound.Key = wideKeys && wideCodes.contains(k) ? .wide : .normal
        switch t {
        case .keyDown, .leftMouseDown, .rightMouseDown:
            guard !isRepeat else { return nil }
            down.insert(k); return (wide, true)
        case .flagsChanged:
            // A modifier toggles: pressed if it was up.
            if down.remove(k) != nil { return release ? (.normal, false) : nil }
            down.insert(k); return (.normal, true)
        default:
            guard down.remove(k) != nil, release else { return nil }
            return (wide, false)
        }
    }
    private func handle(_ t: CGEventType, _ e: CGEvent) {
        let mouse = t != .keyDown && t != .keyUp && t != .flagsChanged
        let k = mouse ? Self.mouseBase + Int64(t == .rightMouseDown || t == .rightMouseUp ? 1 : 0) : e.getIntegerValueField(.keyboardEventKeycode)
        if t == .keyDown || t == .leftMouseDown || t == .rightMouseDown || t == .flagsChanged {
            guard !IsSecureEventInputEnabled(), down.contains(k) || apps.allowsFrontmost() else { return }
        }
        guard let s = Self.sound(t, key: k, isRepeat: t == .keyDown && e.getIntegerValueField(.keyboardEventAutorepeat) != 0, down: &down, release: releaseSound, wideKeys: wideKeys) else { return }
        player.play(profile, key: s.key, down: s.down, volume: Float(volume), vary: variation)
    }
    func preview() { player.play(profile, key: .normal, down: true, volume: Float(volume), vary: variation) }
    override var settingsView: AnyView? { AnyView(KeySoundsView(f: self)) }
}
private struct KeySoundsView: View {
    @ObservedObject var f: KeySounds
    @State private var played = 0
    var body: some View {
        SettingsGroup("Sound") {
            SettingsRow("Switch") {
                HStack(spacing: 8) {
                    GlassTabs(selection: $f.profile, items: SwitchSound.Profile.allCases.map { ($0, $0.title, nil) }).fixedSize().accessibilityLabel("Switch")
                    Button { f.preview(); played += 1 } label: { Image(systemName: "play.fill").font(.system(size: 10)).frame(width: 12, height: 12).bounceOn(played) }
                        .glassButtonStyle().buttonBorderShape(.circle).accessibilityLabel("Play a sample").help("Play a sample").disabled(!f.isRunning)
                }
            }
            SliderRow("Volume", value: $f.volume, in: 0...1) { "\(Int($0 * 100))%" }
            ToggleRow(title: "Sound on release", isOn: $f.releaseSound)
        }
        SettingsGroup("Also sound for") {
            ToggleRow(title: "Modifier keys", detail: "⇧, ⌃, ⌥, ⌘ and Fn.", isOn: $f.modifierKeys)
            ToggleRow(title: "Mouse and trackpad clicks", isOn: $f.mouseClicks)
        }
        AppFilterSection(footer: "For example, stay quiet in video calls. The frontmost app counts.", filter: $f.apps)
        SettingsGroup("Advanced") {
            ToggleRow(title: "Deeper wide keys", detail: "Space, Return, Delete and Tab.", isOn: $f.wideKeys)
            ToggleRow(title: "Vary each press", detail: "Off plays exactly the same sound every time.", isOn: $f.variation)
        }
    }
}

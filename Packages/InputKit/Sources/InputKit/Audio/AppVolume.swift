import SwiftUI
import QoLCore

private let tapLimits = "Needs macOS permission to record system audio; nothing is recorded or stored. An app that starts playing can be heard at its normal volume for a fraction of a second. Multi-output and aggregate devices are not supported, and protected audio in some apps cannot be changed."

final class AppVolume: Feature {
    @Setting("app-volume.levels") var levels: [String: AppLevel] = [:] { didSet { if isRunning { AppAudio.shared.levels = levels } } }

    init() {
        super.init(FeatureInfo(id: "app-volume", title: "App Volume", summary: "Volume, mute and output device for each app, up to 150%.",
            icon: "slider.vertical.3", category: .audio, maturity: .beta, keywords: ["mixer", "per app", "mute", "soundsource", "background music", "output"], limitations: tapLimits))
    }
    override func start() throws { AppAudio.shared.levels = levels }
    override func stop() { AppAudio.shared.levels = nil }
    func level(_ id: String) -> AppLevel { levels[id] ?? AppLevel() }
    func set(_ id: String, _ f: (inout AppLevel) -> Void) {
        var l = level(id); f(&l)
        l.volume = min(max(l.volume, 0), 1.5)
        if abs(l.volume - 1) < 0.015 { l.volume = 1 } // 100% must be reachable, because it frees the engine
        let new: AppLevel? = l.isDefault ? nil : l
        if levels[id] != new { levels[id] = new }
    }
    override var commands: [QoLCommand] {
        func front(_ f: @escaping (String, String) -> Void) -> @MainActor () -> Void {
            { if let a = NSWorkspace.shared.frontmostApplication, let id = a.bundleIdentifier { f(id, a.localizedName ?? id) } }
        }
        func step(_ d: Double) -> @MainActor () -> Void {
            front { [weak self] id, n in
                guard let self else { return }
                self.set(id) { $0.volume += d; if d > 0 { $0.muted = false } }
                Toast.show("\(n) \(Int((self.level(id).volume * 100).rounded()))%", icon: "speaker.wave.2")
            }
        }
        return [
            QoLCommand(id: "app-volume.mute-front", title: "Mute Current App", icon: "speaker.slash", keywords: ["silence"], run: front { [weak self] id, n in
                guard let self else { return }
                self.set(id) { $0.muted.toggle() }
                Toast.show(self.level(id).muted ? "\(n) muted" : "\(n) unmuted", icon: self.level(id).muted ? "speaker.slash" : "speaker.wave.2")
            }),
            QoLCommand(id: "app-volume.up-front", title: "Current App Louder", icon: "speaker.plus", run: step(0.1)),
            QoLCommand(id: "app-volume.down-front", title: "Current App Quieter", icon: "speaker.minus", run: step(-0.1)),
            QoLCommand(id: "app-volume.reset", title: "Reset App Volumes", icon: "arrow.counterclockwise") { [weak self] in self?.levels = [:] },
        ]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "app-volume.mixer", title: "Mixer", icon: "slider.vertical.3", size: .page) { [weak self] in if let self { ScrollView { MixerView(f: self, audio: .shared, system: .shared).padding(.horizontal, 4) } } }]
    }
    override var settingsView: AnyView? { AnyView(SettingsGroup("Apps") { MixerView(f: self, audio: .shared, system: .shared) }) }
}

struct AudioAccessBanner: View {
    @ObservedObject var audio: AppAudio
    var body: some View {
        if !audio.allowed {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text("macOS must allow access to app audio first.").fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Allow…") { audio.requestAccess() }
            }
        }
    }
}

/// Used on the settings page and in the notch.
struct MixerView: View {
    @ObservedObject var f: AppVolume
    @ObservedObject var audio: AppAudio
    @ObservedObject var system: AudioSystem
    /// Fixed list for previews and tests.
    var sample: [AudioApp]?
    private var apps: [AudioApp] { sample ?? audio.apps.filter { $0.isPlaying || f.levels[$0.id] != nil } }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !f.isRunning, sample == nil { Text("Turn this on to see the apps that are playing sound.").foregroundStyle(.secondary) }
            else {
                if sample == nil { AudioAccessBanner(audio: audio) }
                if apps.isEmpty { Label("No app is playing sound.", systemImage: "speaker.zzz").foregroundStyle(.secondary) }
                ForEach(apps) { row($0) }
            }
        }
    }
    private func row(_ a: AudioApp) -> some View {
        let l = f.level(a.id)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                AppIcon(bundleID: a.id).frame(width: 22, height: 22)
                Text(a.name).lineLimit(1).frame(width: 110, alignment: .leading).foregroundStyle(a.isPlaying ? .primary : .secondary)
                Button { f.set(a.id) { $0.muted.toggle() } } label: { Image(systemName: l.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 20) }
                    .buttonStyle(.plain).foregroundStyle(l.muted ? .red : .secondary).accessibilityLabel(l.muted ? "Unmute \(a.name)" : "Mute \(a.name)")
                Slider(value: Binding(get: { l.volume }, set: { v in f.set(a.id) { $0.volume = v; $0.muted = false } }), in: 0...1.5)
                    .accessibilityLabel("\(a.name) volume").opacity(l.muted ? 0.5 : 1)
                Text("\(Int((l.volume * 100).rounded()))%").monospacedDigit().frame(width: 44, alignment: .trailing).foregroundStyle(l.volume > 1 ? .orange : .secondary)
                Menu {
                    Button("System output") { f.set(a.id) { $0.outputUID = nil } }
                    Divider()
                    ForEach(system.outputs.filter { !$0.isAggregate }) { d in Button(d.name) { f.set(a.id) { $0.outputUID = d.uid } } }
                } label: { Image(systemName: l.outputUID == nil ? "hifispeaker" : "hifispeaker.fill") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 24)
                    .accessibilityLabel("Output for \(a.name): \(system.device(l.outputUID)?.name ?? "System output")")
            }
            if let u = l.outputUID { Text(system.device(u).map { "Plays on \($0.name)" } ?? "Its device is disconnected, so it plays on the system output").font(.caption).foregroundStyle(.secondary).padding(.leading, 30) }
            if let e = audio.errors[a.id] { Text(e).font(.caption).foregroundStyle(.red).padding(.leading, 30) }
        }
    }
}

final class DynamicSound: Feature {
    @Setting("dynamic-sound.evening") var evening = 0.6 { didSet { push() } }
    @Setting("dynamic-sound.bass") var bass = 0.0 { didSet { push() } }
    @Setting("dynamic-sound.voice") var voice = 0.0 { didSet { push() } }

    init() {
        super.init(FeatureInfo(id: "dynamic-sound", title: "Dynamic Sound", summary: "Evens out loud and quiet passages, with optional bass and voice boost.",
            icon: "waveform.path.ecg", category: .audio, maturity: .beta, keywords: ["loudness", "compressor", "equalizer", "bass", "voice", "night mode"], limitations: tapLimits))
    }
    var params: AudioParams { AudioParams(gain: 1, evening: Float(evening), bassDB: Float(bass), voiceDB: Float(voice)) }
    private func push() { if isRunning { AppAudio.shared.dynamic = params } }
    override func start() throws { AppAudio.shared.dynamic = params }
    override func stop() { AppAudio.shared.dynamic = nil }
    override var settingsView: AnyView? { AnyView(DynamicSoundView(f: self, audio: .shared)) }
}
private struct DynamicSoundView: View {
    @ObservedObject var f: DynamicSound
    @ObservedObject var audio: AppAudio
    var body: some View {
        SettingsGroup {
            if f.isRunning { AudioAccessBanner(audio: audio) }
            SliderRow("Even out loudness", value: $f.evening, in: 0...1) { "\(Int($0 * 100))%" }
            SliderRow("Bass", value: $f.bass, in: 0...12) { String(format: "+%.0f dB", $0) }
            SliderRow("Voice", value: $f.voice, in: 0...12) { String(format: "+%.0f dB", $0) }
            HStack {
                Button("Night") { f.evening = 1; f.bass = 0; f.voice = 4 }
                Button("Speech") { f.evening = 0.7; f.bass = 0; f.voice = 7 }
                Button("Music") { f.evening = 0.2; f.bass = 5; f.voice = 0 }
            }
        }
    }
}

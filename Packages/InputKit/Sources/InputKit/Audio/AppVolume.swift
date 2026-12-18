import SwiftUI
import QoLCore

private let tapLimits = "Needs macOS permission to record system audio; nothing is recorded or stored. An app that starts playing can be heard at its normal volume for a fraction of a second. Multi-output and aggregate devices are not supported, and protected audio in some apps cannot be changed."

/// Order of the mixer: pinned apps first, in the order the user gave them, whether or not they are playing;
/// then every other app that plays or has its own level, by name. Pure.
enum MixerList {
    /// `showSilent`: apps with their own level stay while silent. `playingFirst`: playing apps come before silent ones.
    static func rows(apps: [AudioApp], pinned: [String], levels: [String: AppLevel], name: (String) -> String, showSilent: Bool = true, playingFirst: Bool = false) -> [AudioApp] {
        let byID = Dictionary(apps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let top = pinned.map { byID[$0] ?? AudioApp(id: $0, name: name($0), processes: [], isPlaying: false) }
        let rest = apps.filter { !pinned.contains($0.id) && ($0.isPlaying || (showSilent && levels[$0.id] != nil)) }
            .sorted {
                if playingFirst, $0.isPlaying != $1.isPlaying { return $0.isPlaying }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        return top + rest
    }
    static func togglePin(_ pinned: [String], _ id: String) -> [String] { pinned.contains(id) ? pinned.filter { $0 != id } : pinned + [id] }
    /// Moves a pinned app up (negative) or down (positive); stops at the ends.
    static func move(_ pinned: [String], _ id: String, by d: Int) -> [String] {
        guard let i = pinned.firstIndex(of: id) else { return pinned }
        let j = min(max(i + d, 0), pinned.count - 1)
        var p = pinned; p.remove(at: i); p.insert(id, at: j); return p
    }
}

final class AppVolume: Feature {
    @Setting("app-volume.levels") var levels: [String: AppLevel] = [:] { didSet { if isRunning { AppAudio.shared.levels = levels } } }
    /// Bundle identifiers, in the order shown.
    @Setting("app-volume.pinned") var pinned: [String] = []
    /// Change made by “Current App Louder/Quieter”.
    @Setting("app-volume.step") var step = 0.1
    /// Highest level the sliders reach: 1 (no boost), 1.5 or 2.
    @Setting("app-volume.max") var maxLevel = DSPChain.maxLevel
    @Setting("app-volume.toast") var toast = true
    @Setting("app-volume.show-silent") var showSilent = true
    @Setting("app-volume.playing-first") var playingFirst = false
    var ceiling: Double { min(max(maxLevel, 1), DSPChain.maxLevel) }

    init() {
        super.init(FeatureInfo(id: "app-volume", title: "App Volume", summary: "Volume, mute and output device for each app, up to 200%, with favourite apps pinned on top.",
            icon: "slider.vertical.3", category: .audio, maturity: .beta, keywords: ["mixer", "per app", "mute", "soundsource", "background music", "output", "boost", "pin", "favourite"],
            limitations: tapLimits + " Above 100% a limiter keeps the sound from clipping, so loud passages are boosted less than quiet ones."))
    }
    override func start() throws { AppAudio.shared.levels = levels }
    override func stop() { AppAudio.shared.levels = nil }
    func level(_ id: String) -> AppLevel { levels[id] ?? AppLevel() }
    func togglePin(_ id: String) { pinned = MixerList.togglePin(pinned, id) }
    func move(_ id: String, by d: Int) { pinned = MixerList.move(pinned, id, by: d) }
    func set(_ id: String, _ f: (inout AppLevel) -> Void) {
        var l = level(id); f(&l)
        l.volume = min(max(l.volume, 0), ceiling)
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
                let k = d * self.step
                self.set(id) { $0.volume += k; if k > 0 { $0.muted = false } }
                Feedback.toast(self.toast, "\(n) \(Int((self.level(id).volume * 100).rounded()))%", icon: "speaker.wave.2")
            }
        }
        return [
            QoLCommand(id: "app-volume.mute-front", title: "Mute Current App", icon: "speaker.slash", keywords: ["silence"], run: front { [weak self] id, n in
                guard let self else { return }
                self.set(id) { $0.muted.toggle() }
                Feedback.toast(self.toast, self.level(id).muted ? "\(n) muted" : "\(n) unmuted", icon: self.level(id).muted ? "speaker.slash" : "speaker.wave.2")
            }),
            QoLCommand(id: "app-volume.up-front", title: "Current App Louder", icon: "speaker.plus", run: step(1)),
            QoLCommand(id: "app-volume.down-front", title: "Current App Quieter", icon: "speaker.minus", run: step(-1)),
            QoLCommand(id: "app-volume.reset", title: "Reset App Volumes", icon: "arrow.counterclockwise") { [weak self] in self?.levels = [:] },
        ]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "app-volume.mixer", title: "Mixer", icon: "slider.vertical.3", size: .page) { [weak self] in if let self { ScrollView { MixerView(f: self, audio: .shared, system: .shared).padding(.horizontal, 4) } } }]
    }
    override var settingsView: AnyView? { AnyView(AppVolumeView(f: self)) }
}

private struct AppVolumeView: View {
    @ObservedObject var f: AppVolume
    var body: some View {
        SettingsGroup("Apps") { MixerView(f: f, audio: .shared, system: .shared) }
        SettingsGroup("List", footer: "Pinned apps always come first, in your order.") {
            ToggleRow(title: "Keep silent apps with their own level", detail: "Off: only apps playing now, and pinned apps.", isOn: $f.showSilent)
            ToggleRow(title: "Playing apps first", isOn: $f.playingFirst)
        }
        SettingsGroup("Behaviour", footer: "Above 100% a limiter keeps loud passages from clipping.") {
            TabsRow(title: "Loudest level", selection: $f.maxLevel, items: [(1.0, "100%", nil), (1.5, "150%", nil), (2.0, "200%", nil)])
            SliderRow("Louder and Quieter step", value: $f.step, in: 0.02...0.25) { "\(Int(($0 * 100).rounded()))%" }
            ToggleRow(title: "Show the level after a shortcut", isOn: $f.toast)
        }
    }
}

struct AudioAccessBanner: View {
    @ObservedObject var audio: AppAudio
    var body: some View {
        if !audio.allowed {
            StatusStrip("macOS must allow access to app audio first.", symbol: "exclamationmark.triangle.fill", color: .orange) {
                Button("Allow…") { audio.requestAccess() }.glassButtonStyle(prominent: true)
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
    private var apps: [AudioApp] { MixerList.rows(apps: sample ?? audio.apps, pinned: f.pinned, levels: f.levels, name: AppNames.name, showSilent: f.showSilent, playingFirst: f.playingFirst) }
    var body: some View {
        let list = apps
        VStack(alignment: .leading, spacing: 8) {
            if !f.isRunning, sample == nil { EmptyStateView("Mixer is off", message: "Turn this on to see the apps that are playing sound.", symbol: "slider.vertical.3") }
            else {
                if sample == nil { AudioAccessBanner(audio: audio) }
                if list.isEmpty { EmptyStateView("No app is playing sound", message: "Pin an app to keep it here.", symbol: "speaker.zzz").listRowTransition() }
                ForEach(list) { row($0).listRowTransition() }
            }
        }
        .springAnimation(value: list.map(\.id))
        .springAnimation(value: f.pinned)
    }
    private func row(_ a: AudioApp) -> some View {
        let l = f.level(a.id), pin = f.pinned.firstIndex(of: a.id)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Button { Motion.animate { f.togglePin(a.id) } } label: { Image(systemName: pin == nil ? "pin" : "pin.fill").symbolRenderingMode(.hierarchical).contentTransition(.symbolEffect(.replace)).frame(width: 14) }
                    .buttonStyle(.pressable).foregroundStyle(pin == nil ? Color.secondary : Color.accentColor).help(pin == nil ? "Pin to the top" : "Unpin")
                    .accessibilityLabel(pin == nil ? "Pin \(a.name)" : "Unpin \(a.name)")
                if let pin {
                    VStack(spacing: 0) {
                        Button { Motion.animate { f.move(a.id, by: -1) } } label: { Image(systemName: "chevron.up").font(.caption2) }.buttonStyle(.pressable).disabled(pin == 0).accessibilityLabel("Move \(a.name) up")
                        Button { Motion.animate { f.move(a.id, by: 1) } } label: { Image(systemName: "chevron.down").font(.caption2) }.buttonStyle(.pressable).disabled(pin == f.pinned.count - 1).accessibilityLabel("Move \(a.name) down")
                    }.frame(width: 12).foregroundStyle(.secondary)
                } else { Color.clear.frame(width: 12, height: 1) }
                AppIcon(bundleID: a.id).frame(width: 22, height: 22)
                Text(a.name).lineLimit(1).frame(width: 110, alignment: .leading).foregroundStyle(a.isPlaying ? .primary : .secondary)
                Button { f.set(a.id) { $0.muted.toggle() } } label: {
                    Image(systemName: l.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", variableValue: min(l.volume, 1)).symbolRenderingMode(.hierarchical)
                        .contentTransition(.symbolEffect(.replace)).frame(width: 20).bounceOn(l.muted)
                }
                    .buttonStyle(.pressable).foregroundStyle(l.muted ? .red : .secondary).accessibilityLabel(l.muted ? "Unmute \(a.name)" : "Mute \(a.name)")
                Slider(value: Binding(get: { l.volume }, set: { v in f.set(a.id) { $0.volume = v; $0.muted = false } }), in: 0...max(f.ceiling, l.volume))
                    .accessibilityLabel("\(a.name) volume").opacity(l.muted ? 0.5 : 1)
                Text("\(Int((l.volume * 100).rounded()))%").monospacedDigit().numericTransition().frame(width: 44, alignment: .trailing).foregroundStyle(l.volume > 1 ? .orange : .secondary)
                Menu {
                    Button("System output") { f.set(a.id) { $0.outputUID = nil } }
                    Divider()
                    ForEach(system.outputs.filter { !$0.isAggregate }) { d in Button(d.name) { f.set(a.id) { $0.outputUID = d.uid } } }
                } label: { Image(systemName: l.outputUID == nil ? "hifispeaker" : "hifispeaker.fill").symbolRenderingMode(.hierarchical) }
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
    @Setting("dynamic-sound.bass-hz") var bassHz = 110.0 { didSet { push() } }
    @Setting("dynamic-sound.voice-hz") var voiceHz = 2600.0 { didSet { push() } }
    /// Overall level before the limiter, in dB.
    @Setting("dynamic-sound.preamp") var preamp = 0.0 { didSet { push() } }
    @Setting("dynamic-sound.apps") var apps = AppFilter() { didSet { push() } }

    init() {
        super.init(FeatureInfo(id: "dynamic-sound", title: "Dynamic Sound", summary: "Evens out loud and quiet passages, with optional bass and voice boost.",
            icon: "waveform.path.ecg", category: .audio, maturity: .beta, keywords: ["loudness", "compressor", "equalizer", "bass", "voice", "night mode"], limitations: tapLimits))
    }
    var params: AudioParams {
        AudioParams(gain: abs(preamp) < 0.05 ? 1 : Float(pow(10, preamp / 20)), evening: Float(evening), bassDB: Float(bass), voiceDB: Float(voice), bassHz: Float(bassHz), voiceHz: Float(voiceHz))
    }
    private func push() { if isRunning { AppAudio.shared.dynamicApps = apps; AppAudio.shared.dynamic = params } }
    override func start() throws { AppAudio.shared.dynamicApps = apps; AppAudio.shared.dynamic = params }
    override func stop() { AppAudio.shared.dynamic = nil; AppAudio.shared.dynamicApps = AppFilter() }
    override var settingsView: AnyView? { AnyView(DynamicSoundView(f: self, audio: .shared)) }
}
private struct DynamicSoundView: View {
    @ObservedObject var f: DynamicSound
    @ObservedObject var audio: AppAudio
    var body: some View {
        SettingsGroup("Sound") {
            if f.isRunning { AudioAccessBanner(audio: audio) }
            SliderRow("Even out loudness", value: $f.evening, in: 0...1) { "\(Int($0 * 100))%" }
            SliderRow("Bass", value: $f.bass, in: 0...12) { String(format: "+%.0f dB", $0) }
            SliderRow("Voice", value: $f.voice, in: 0...12) { String(format: "+%.0f dB", $0) }
            SliderRow("Overall level", value: $f.preamp, in: -12...6) { abs($0) < 0.05 ? "0 dB" : String(format: "%+.1f dB", $0) }
        }
        SettingsGroup("Presets", footer: "A starting point: each sets loudness, bass and voice above.") {
            HStack(spacing: 8) {
                preset("Night", "moon.stars", .indigo, on: f.evening == 1 && f.bass == 0 && f.voice == 4) { f.evening = 1; f.bass = 0; f.voice = 4 }
                preset("Speech", "person.wave.2", .teal, on: f.evening == 0.7 && f.bass == 0 && f.voice == 7) { f.evening = 0.7; f.bass = 0; f.voice = 7 }
                preset("Music", "music.note", .pink, on: f.evening == 0.2 && f.bass == 5 && f.voice == 0) { f.evening = 0.2; f.bass = 5; f.voice = 0 }
            }
        }
        SettingsGroup("Tuning", footer: "Where the bass and voice boosts take effect. Lower bass sounds deeper; voices are clearest around 2 to 3 kHz.") {
            SliderRow("Bass below", value: $f.bassHz, in: 40...250) { "\(Int($0)) Hz" }
            SliderRow("Voice around", value: $f.voiceHz, in: 800...5000) { String(format: "%.1f kHz", $0 / 1000) }
        }
        AppFilterSection(footer: "For example, leave music apps alone and even out only videos and calls.", filter: $f.apps)
    }
    /// A preset as a card that acts as a button; tinted while its values are the current ones.
    private func preset(_ t: String, _ symbol: String, _ c: Color, on: Bool, _ apply: @escaping () -> Void) -> some View {
        Button { Motion.animate(apply) } label: {
            HStack(spacing: 8) {
                IconTile(symbol, color: c, size: 24).bounceOn(on)
                Text(t).font(.callout.weight(on ? .semibold : .regular))
                Spacer(minLength: 0)
                if on { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(c).transition(.scale.combined(with: .opacity)) }
            }
            .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity)
            .contentShape(.rect(cornerRadius: GlassStyle.control, style: .continuous))
        }
        .buttonStyle(.pressable)
        .background(on ? AnyShapeStyle(c.opacity(0.16)) : AnyShapeStyle(.primary.opacity(0.045)), in: .rect(cornerRadius: GlassStyle.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: GlassStyle.control, style: .continuous).strokeBorder(c.opacity(on ? 0.4 : 0), lineWidth: 1))
        .hoverLift()
        .springAnimation(value: on)
        .accessibilityLabel("\(t) preset").accessibilityAddTraits(on ? .isSelected : [])
    }
}

import SwiftUI
import AppKit
import QoLCore

enum DurationParser {
    /// "5" → 5 min, "90s", "1h 20m", "1:30" (m:s), "1:00:00", "1.5h", "2 hours 5 minutes"
    static func seconds(_ raw: String) -> Double? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !s.isEmpty else { return nil }
        if s.contains(":") {
            let p = s.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
            guard (2...3).contains(p.count), p.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
            return valid(p.compactMap { $0 }.reduce(0.0) { $0 * 60 + Double($1) })
        }
        if let n = Double(s) { return valid(n * 60) }
        guard s.range(of: #"^(\s*\d+(\.\d+)?\s*(h|hr|hrs|hours?|m|min|mins|minutes?|s|sec|secs|seconds?)\b\s*|\s*\d+(\.\d+)?[hms])+$"#, options: .regularExpression) != nil,
              let re = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*([hms])"#) else { return nil }
        let total = re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reduce(0.0) { sum, m in
            guard let a = Range(m.range(at: 1), in: s), let b = Range(m.range(at: 2), in: s), let n = Double(s[a]) else { return sum }
            return sum + n * (s[b] == "h" ? 3600 : s[b] == "m" ? 60 : 1)
        }
        return valid(total)
    }
    private static func valid(_ t: Double) -> Double? { t >= 1 && t <= 100 * 3600 ? t : nil }
}

struct CountTimer: Codable, Identifiable, Equatable {
    var id = UUID()
    var label = ""
    var length: Double
    var end: Date?
    var left: Double
    func remaining(_ now: Date) -> Double { end.map { max(0, $0.timeIntervalSince(now)) } ?? left }
}

struct Stopwatch: Codable, Equatable {
    var started: Date?
    var banked = 0.0
    var laps: [Double] = []
    func elapsed(_ now: Date) -> Double { banked + (started.map { max(0, now.timeIntervalSince($0)) } ?? 0) }
    mutating func toggle(_ now: Date) { if let s = started { banked += max(0, now.timeIntervalSince(s)); started = nil } else { started = now } }
    mutating func lap(_ now: Date) { laps.append(elapsed(now)) }
    mutating func reset() { self = Stopwatch() }
    static func format(_ t: Double) -> String { t.clock + String(format: ".%02d", Int((t * 100).rounded(.down)) % 100) }
}

@MainActor
final class TimersFeature: Feature {
    /// Reset to defaults keeps these. Running timers and the stopwatch are not options.
    override var keysKeptOnReset: Set<String> { ["notch-timers.timers", "notch-timers.stopwatch"] }
    @Setting("notch-timers.timers") private(set) var timers: [CountTimer] = []
    @Setting("notch-timers.stopwatch") private(set) var watch = Stopwatch()
    @Setting("notch-timers.sound") var sound = true
    @Setting("notch-timers.chime") var chime = "Submarine"
    @Setting("notch-timers.color") var color = Accent.automatic
    /// Minutes of the quick-start buttons.
    @Setting("notch-timers.presets") var presets = [1, 5, 10, 15, 30, 60]
    @Setting("notch-timers.hundredths") var hundredths = true
    @Setting("notch-timers.message") var message = true
    private var alarm: Timer?
    private var wake: NSObjectProtocol?

    init() {
        super.init(FeatureInfo(id: "notch-timers", title: "Timers & Stopwatch", summary: "Several timers at once and a stopwatch with laps.", icon: "stopwatch", category: .notch, keywords: ["countdown", "alarm", "laps"]))
    }
    override func start() throws {
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
        check()
    }
    override func stop() {
        alarm?.invalidate(); alarm = nil
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        wake = nil
        // Off means off: freeze everything where it is.
        let now = Date()
        timers = timers.map { var t = $0; t.left = t.remaining(now); t.end = nil; return t }
        if watch.started != nil { watch.toggle(now) }
        LiveActivities.shared.end("timer"); LiveActivities.shared.end("stopwatch")
    }
    private func check() {
        let now = Date(), done = timers.filter { $0.end.map { $0 <= now } ?? false }
        if !done.isEmpty {
            timers.removeAll { t in done.contains { $0.id == t.id } }
            if message { for t in done { Toast.show(t.label.isEmpty ? "Timer finished (\(t.length.clock))" : "\(t.label): time is up", icon: "bell.fill") } }
            if sound { Chime.play(chime) }
        }
        publish()
    }
    var tint: Color { color.color(Ink.yellow) }
    /// "1, 5, 90" → [1, 5, 90]. Whole minutes from 1 to 600, at most eight, in the order typed. nil when nothing usable.
    static func parsePresets(_ s: String) -> [Int]? {
        var out: [Int] = []
        for p in s.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }) {
            guard let n = Int(p), (1...600).contains(n) else { return nil }
            if !out.contains(n) { out.append(n) }
        }
        return out.isEmpty ? nil : Array(out.prefix(8))
    }
    static func presetLabel(_ m: Int) -> String { m % 60 == 0 ? "\(m / 60) h" : m > 60 ? "\(m / 60) h \(m % 60)" : "\(m) m" }
    static func stopwatchText(_ t: Double, hundredths: Bool) -> String { hundredths ? Stopwatch.format(t) : t.clock }
    override func settingsDidReset() { if isRunning { publish() } }
    func republish() { if isRunning { publish() } }

    private func publish() {
        alarm?.invalidate(); alarm = nil
        let tint = tint
        let next = timers.filter { $0.end != nil }.min { ($0.end ?? .now) < ($1.end ?? .now) }
        if let next, let end = next.end {
            alarm = Timer.scheduledTimer(withTimeInterval: max(0.05, end.timeIntervalSinceNow), repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
            LiveActivities.shared.post(LiveActivity(id: "timer", kind: .timer, title: next.label.isEmpty ? "Timer" : next.label, subtitle: "Ends at " + end.formatted(.dateTime.hour().minute()), leadingWidth: 20, trailingWidth: 50, tab: "notch-timers.page", tint: tint) {
                Image(systemName: "timer").foregroundStyle(tint)
            } trailing: { CountdownText(end: end, left: 0).foregroundStyle(tint) })
        } else { LiveActivities.shared.end("timer") }
        if let s = watch.started {
            let from = s.addingTimeInterval(-watch.banked)
            LiveActivities.shared.post(LiveActivity(id: "stopwatch", kind: .timer, title: "Stopwatch", leadingWidth: 20, trailingWidth: 50, tab: "notch-timers.page", tint: tint) {
                Image(systemName: "stopwatch").foregroundStyle(tint)
            } trailing: { Text(from, style: .timer).monospacedDigit().foregroundStyle(tint).lineLimit(1) })
        } else { LiveActivities.shared.end("stopwatch") }
    }
    func add(_ seconds: Double, label: String = "") { timers.append(CountTimer(label: label, length: seconds, end: Date().addingTimeInterval(seconds), left: seconds)); publish() }
    /// "10m tea" or "tea 10m"
    func add(text: String) -> Bool {
        let w = text.split(separator: " ").map(String.init)
        for n in stride(from: w.count, through: 1, by: -1) {
            if let s = DurationParser.seconds(w.prefix(n).joined(separator: " ")) { add(s, label: w.dropFirst(n).joined(separator: " ")); return true }
            if let s = DurationParser.seconds(w.suffix(n).joined(separator: " ")) { add(s, label: w.dropLast(n).joined(separator: " ")); return true }
        }
        return false
    }
    func toggle(_ t: CountTimer) {
        guard let i = timers.firstIndex(where: { $0.id == t.id }) else { return }
        if timers[i].end != nil { timers[i].left = timers[i].remaining(.now); timers[i].end = nil } else { timers[i].end = Date().addingTimeInterval(timers[i].left) }
        publish()
    }
    func remove(_ t: CountTimer) { timers.removeAll { $0.id == t.id }; publish() }
    func stopwatch(_ f: (inout Stopwatch) -> Void) { f(&watch); publish() }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "notch-timers.five", title: "Start 5 Minute Timer", icon: "timer") { [weak self] in self?.add(300) },
         QoLCommand(id: "notch-timers.stopwatch", title: "Start or Stop Stopwatch", icon: "stopwatch") { [weak self] in self?.stopwatch { $0.toggle(.now) } }]
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "notch-timers.page", title: "Timers", icon: "stopwatch.fill", size: .page) { TimersPage(f: self) }] }
    override var settingsView: AnyView? { AnyView(TimersSettings(f: self)) }
}

private struct TimersSettings: View {
    @ObservedObject var f: TimersFeature
    @State private var text = ""
    @State private var bad = false
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("When a timer ends") {
                SwitchRow("Message in the notch", isOn: $f.message)
                SwitchRow("Sound", isOn: $f.sound)
                if f.sound { SoundRow("Sound", name: $f.chime) }
            }
            SettingsGroup("Appearance") {
                AccentRow("Colour", selection: $f.color, automatic: Ink.yellow, automaticHelp: "Yellow").onChange(of: f.color) { f.republish() }
                SwitchRow("Hundredths on the stopwatch", isOn: $f.hundredths)
            }
            SettingsGroup("Quick buttons", footer: "Minutes, separated by commas. Up to eight, each up to 600.") {
                SettingsRow("Minutes") {
                    TextField("1, 5, 10", text: $text).textFieldStyle(.roundedBorder).frame(width: 200)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.red.opacity(bad ? 0.8 : 0)))
                        .onSubmit(save).onChange(of: text) { bad = false }.springAnimation(value: bad, Motion.snappy)
                }
                HStack { ForEach(f.presets, id: \.self) { GlassBadge(TimersFeature.presetLabel($0), color: .accentColor, icon: "timer").transition(.scale.combined(with: .opacity)) }; Spacer(); Button("Save", action: save).glassButtonStyle() }
                    .springAnimation(value: f.presets)
            }
        }.onAppear { text = f.presets.map(String.init).joined(separator: ", ") }
    }
    private func save() { if let p = TimersFeature.parsePresets(text) { f.presets = p; text = p.map(String.init).joined(separator: ", ") } else { bad = true } }
}

struct TimersPage: View {
    @ObservedObject var f: TimersFeature
    @State private var text = ""
    @State private var bad = false
    var body: some View {
        HStack(spacing: 16) {
            VStack(spacing: 10) {
                NotchField("“10m tea” or “1:30”", text: $text, icon: "plus") { bad = !f.add(text: text); if !bad { text = "" } }
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Ink.red.opacity(bad ? 0.8 : 0))).onChange(of: text) { bad = false }
                    .springAnimation(value: bad, Motion.snappy)
                HStack(spacing: 6) { ForEach(f.presets, id: \.self) { m in Button(TimersFeature.presetLabel(m)) { f.add(Double(m) * 60) }.buttonStyle(PillButtonStyle(tint: f.tint)) } }
                if f.timers.isEmpty { EmptyHint(icon: "timer", title: "No timers") }
                else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(f.timers) { t in
                                HStack(spacing: 8) {
                                    CountdownText(end: t.end, left: t.left).notchNumber(17)
                                    Text(t.label).notchCaption().lineLimit(1); Spacer(minLength: 0)
                                    GlyphButton(t.end != nil ? "pause.fill" : "play.fill", t.end != nil ? "Pause timer" : "Resume timer", size: 22) { f.toggle(t) }
                                    GlyphButton("xmark", "Remove timer", size: 22) { f.remove(t) }
                                }.padding(.horizontal, 10).frame(height: 34).notchCard(10)
                                .hoverLift()
                                .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .scale(scale: 0.9).combined(with: .opacity)))
                            }
                        }
                        .springAnimation(value: f.timers.map(\.id))
                    }.scrollIndicators(.never)
                }
            }.frame(maxWidth: .infinity)
            VStack(spacing: 8) {
                TimelineView(.animation(minimumInterval: f.hundredths ? 1 / 30 : 0.5, paused: f.watch.started == nil)) { t in Text(TimersFeature.stopwatchText(f.watch.elapsed(t.date), hundredths: f.hundredths)).notchNumber(28) }.padding(.top, 10)
                HStack(spacing: 8) {
                    Button(f.watch.started == nil ? "Start" : "Stop") { f.stopwatch { $0.toggle(.now) } }.buttonStyle(PillButtonStyle(tint: f.watch.started == nil ? Ink.green : Ink.red, prominent: true))
                    if f.watch.started != nil { Button("Lap") { f.stopwatch { $0.lap(.now) } }.buttonStyle(PillButtonStyle()).transition(.scale.combined(with: .opacity)) }
                    else if f.watch.banked > 0 { Button("Reset") { f.stopwatch { $0.reset() } }.buttonStyle(PillButtonStyle()).transition(.scale.combined(with: .opacity)) }
                }
                .springAnimation(value: f.watch.started == nil)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(Array(f.watch.laps.enumerated().reversed()), id: \.offset) { i, l in
                            HStack { Text("Lap \(i + 1)").foregroundStyle(Ink.secondary); Spacer(); Text(TimersFeature.stopwatchText(l - (i > 0 ? f.watch.laps[i - 1] : 0), hundredths: f.hundredths)).monospacedDigit() }.font(.system(size: 11.5))
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .springAnimation(value: f.watch.laps.count)
                }.scrollIndicators(.never)
            }.padding(12).frame(width: 220).frame(maxHeight: .infinity).notchCard(16)
        }
    }
}

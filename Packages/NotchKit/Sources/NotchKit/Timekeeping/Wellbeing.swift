import SwiftUI
import AppKit
import QoLCore

// MARK: Meditation

struct BreathPattern: Identifiable, Equatable {
    enum Step: String { case inhale = "Breathe in", holdIn = "Hold", exhale = "Breathe out", holdOut = "Hold " }
    var id: String, title: String
    /// In, hold, out, hold – seconds.
    var times: [Double]
    static let all = [BreathPattern(id: "coherent", title: "Calm 5-5", times: [5, 0, 5, 0]), BreathPattern(id: "box", title: "Box 4-4-4-4", times: [4, 4, 4, 4]),
                      BreathPattern(id: "478", title: "Sleep 4-7-8", times: [4, 7, 8, 0]), BreathPattern(id: "energy", title: "Focus 4-2-4", times: [4, 2, 4, 0])]
    var cycle: Double { times.reduce(0, +) }
    /// The user's own pattern. Missing or odd values become 0; each step is at most 20 seconds.
    static func custom(_ t: [Double]) -> BreathPattern {
        let v = (0..<4).map { i in t.indices.contains(i) ? t[i].clamped(0...20).rounded() : 0 }
        return BreathPattern(id: "custom", title: "Own " + v.filter { $0 > 0 }.map { String(Int($0)) }.joined(separator: "-"), times: v)
    }
    /// Step, fullness of the lungs 0...1, seconds left in this step.
    func at(_ t: Double) -> (step: Step, size: Double, left: Double) {
        guard cycle > 0 else { return (.inhale, 0, 0) }
        var x = max(0, t).truncatingRemainder(dividingBy: cycle)
        for (i, d) in times.enumerated() where d > 0 {
            if x < d {
                let p = x / d, eased = (1 - cos(p * .pi)) / 2
                switch i { case 0: return (.inhale, eased, d - x); case 1: return (.holdIn, 1, d - x); case 2: return (.exhale, 1 - eased, d - x); default: return (.holdOut, 0, d - x) }
            }
            x -= d
        }
        return (.inhale, 0, 0)
    }
}

@MainActor
final class MeditationFeature: Feature {
    /// Reset to defaults keeps these. Minutes so far.
    override var keysKeptOnReset: Set<String> { ["meditation.total"] }
    @Setting("meditation.minutes") var minutes = 5.0
    @Setting("meditation.pattern") var patternID = "coherent"
    @Setting("meditation.interval") var interval = 0.0
    @Setting("meditation.sound") var sound = true
    @Setting("meditation.total") private(set) var totalMinutes = 0
    @Setting("meditation.color") var color = Accent.automatic
    @Setting("meditation.bell") var bell = "Tink"
    @Setting("meditation.endSound") var endSound = "Glass"
    /// Seconds left in each breath, inside the animation.
    @Setting("meditation.count") var showCount = true
    /// In, hold, out, hold in seconds, for the pattern of your own.
    @Setting("meditation.custom") var custom = [4.0, 4.0, 6.0, 0.0]
    var patterns: [BreathPattern] { BreathPattern.all + [BreathPattern.custom(custom)] }
    var tint: Color { color.color(Ink.teal) }
    @Published private(set) var began: Date?
    @Published private(set) var ends: Date?
    private var timers: [Timer] = []
    var pattern: BreathPattern { patterns.first { $0.id == patternID && $0.cycle > 0 } ?? BreathPattern.all[0] }

    init() { super.init(FeatureInfo(id: "meditation", title: "Breathing", summary: "Guided breathing with a calm animation and optional interval bells.", icon: "wind", category: .notch, keywords: ["meditation", "relax", "mindfulness", "box breathing"])) }
    override func stop() { finish(completed: false) }
    func begin() {
        finish(completed: false)
        let now = Date(), e = now.addingTimeInterval(minutes * 60); began = now; ends = e
        if sound { Chime.play(bell) }
        timers.append(Timer.scheduledTimer(withTimeInterval: minutes * 60, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.finish(completed: true) } })
        if interval >= 1, interval < minutes {
            timers.append(Timer.scheduledTimer(withTimeInterval: interval * 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { if let self, self.sound { Chime.play(self.bell) } } })
        }
        let c = tint
        LiveActivities.shared.post(LiveActivity(id: "meditation", kind: .timer, title: "Breathing", leadingWidth: 20, trailingWidth: 44, tab: "meditation.page", tint: c) { Image(systemName: "wind").foregroundStyle(c) } trailing: { CountdownText(end: e, left: 0).foregroundStyle(c) })
    }
    func finish(completed: Bool) {
        timers.forEach { $0.invalidate() }; timers = []
        if completed { totalMinutes += Int(minutes); if sound { Chime.play(endSound) }; Toast.show("Well done: \(Int(minutes)) minutes", icon: "wind") }
        began = nil; ends = nil; LiveActivities.shared.end("meditation")
    }
    override var commands: [QoLCommand] { [QoLCommand(id: "meditation.start", title: "Start Breathing Session", icon: "wind") { [weak self] in self?.begin(); NotchFeature.show(tab: "meditation.page") }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "meditation.page", title: "Breathe", icon: "wind", size: .page) { MeditationPage(f: self) }] }
    override var settingsView: AnyView? { AnyView(MeditationSettings(f: self)) }
}
private struct MeditationSettings: View {
    @ObservedObject var f: MeditationFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Session", footer: "\(f.totalMinutes) minutes so far") {
                SliderRow("Length", value: $f.minutes, in: 1...60) { "\(Int($0)) min" }
                SettingsRow("Pattern") { Picker("Pattern", selection: $f.patternID) { ForEach(f.patterns) { Text($0.title).tag($0.id) } }.fixedSize() }
                SliderRow("Bell every", value: $f.interval, in: 0...15) { $0 < 1 ? "Off" : "\(Int($0)) min" }
            }
            SettingsGroup("Your own pattern", footer: "Pick “Own” as the pattern to use it. A step of 0 seconds is skipped.") {
                ForEach(Array(["Breathe in", "Hold", "Breathe out", "Hold again"].enumerated()), id: \.offset) { i, name in
                    SliderRow(name, value: Binding(get: { f.custom.indices.contains(i) ? f.custom[i] : 0 }, set: { v in
                        var c = BreathPattern.custom(f.custom).times; c[i] = v.rounded(); f.custom = c
                    }), in: i % 2 == 0 ? 1...12 : 0...12) { "\(Int($0)) s" }
                }
            }
            SettingsGroup("Sounds") {
                SwitchRow("Sounds", isOn: $f.sound)
                if f.sound { SoundRow("Start and interval bell", name: $f.bell); SoundRow("End", name: $f.endSound) }
            }
            SettingsGroup("Appearance") {
                AccentRow("Colour", selection: $f.color, automatic: Ink.teal, automaticHelp: "Teal")
                SwitchRow("Count the seconds of each breath", isOn: $f.showCount)
            }
        }
    }
}

struct MeditationPage: View {
    @ObservedObject var f: MeditationFeature
    var body: some View {
        HStack(spacing: 34) {
            TimelineView(.animation(minimumInterval: Motion.reduced ? 1 : 1 / 60, paused: f.began == nil)) { t in
                let b = f.began.map { f.pattern.at(t.date.timeIntervalSince($0)) }
                let s = b?.size ?? 0.25
                ZStack {
                    ForEach(0..<6, id: \.self) { i in
                        Circle().fill(LinearGradient(colors: f.color == .automatic ? [Ink.teal, Ink.blue] : [f.tint, f.tint.opacity(0.55)], startPoint: .top, endPoint: .bottom)).opacity(0.30).frame(width: 78, height: 78)
                            .offset(y: -(14 + 26 * s)).rotationEffect(.degrees(Double(i) * 60 + s * 50))
                    }
                    VStack(spacing: 0) {
                        if let b { Text(b.step.rawValue.trimmingCharacters(in: .whitespaces)).font(.system(size: 12, weight: .semibold)); if f.showCount { Text("\(Int(b.left.rounded(.up)))").notchNumber(22) } }
                    }.shadow(color: .black.opacity(0.4), radius: 4)
                }.scaleEffect(0.72 + 0.42 * s).blendMode(.normal)
            }.frame(width: 220, height: 216)
            VStack(alignment: .leading, spacing: 14) {
                if let e = f.ends {
                    CountdownText(end: e, left: 0).notchNumber(34)
                    Text(f.pattern.title).notchCaption()
                    Button("End session") { f.finish(completed: false) }.buttonStyle(PillButtonStyle())
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(f.patterns) { p in
                            Button { f.patternID = p.id } label: {
                                HStack { Text(p.title).font(.system(size: 12.5, weight: .medium)); Spacer(); if f.patternID == p.id { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(f.tint) } }
                                    .padding(.horizontal, 11).frame(height: 28).notchCard(9, tint: f.patternID == p.id ? f.tint.opacity(0.3) : nil)
                            }.buttonStyle(PressStyle()).hoverLift().accessibilityAddTraits(f.patternID == p.id ? .isSelected : [])
                        }
                    }
                    HStack(spacing: 8) {
                        GlyphButton("minus", "Shorter") { f.minutes = max(1, f.minutes - 1) }
                        Text("\(Int(f.minutes)) min").notchNumber(15).frame(width: 58).springAnimation(value: f.minutes, Motion.snappy)
                        GlyphButton("plus", "Longer") { f.minutes = min(60, f.minutes + 1) }
                        Spacer()
                        Button("Begin") { f.begin() }.buttonStyle(PillButtonStyle(tint: f.tint, prominent: true))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            .springAnimation(value: f.ends == nil)
            .springAnimation(value: f.patternID, Motion.snappy)
        }
    }
}

// MARK: Break reminders

struct BreakPlan: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case eyes, stand, water
        var id: String { rawValue }
        var title: String { switch self { case .eyes: "Rest your eyes"; case .stand: "Stand up"; case .water: "Drink water" } }
        var message: String { switch self { case .eyes: "Look at something far away"; case .stand: "Stretch or walk a little"; case .water: "Have a glass of water" } }
        var icon: String { switch self { case .eyes: "eye"; case .stand: "figure.stand"; case .water: "drop.fill" } }
        var standard: Double { switch self { case .eyes: 20; case .stand: 50; case .water: 60 } }
    }
    /// Minutes of activity before each reminder; missing = off.
    var minutes: [Kind: Double] = [.eyes: 20, .stand: 50, .water: 60]
    /// Active seconds since each was last shown.
    var used: [Kind: Double] = [:]

    /// Adds activity; a real pause counts as a break for eyes and standing. Returns what is due, most important first.
    mutating func advance(active: Double, idle: Double, breakAfter: Double = 300) -> [Kind] {
        if idle >= breakAfter { used[.eyes] = 0; used[.stand] = 0; return [] }
        if idle >= min(60, breakAfter) { return [] }
        var due: [Kind] = []
        for k in Kind.allCases {
            guard let m = minutes[k] else { continue }
            used[k, default: 0] += active
            if used[k, default: 0] >= m * 60 { due.append(k); used[k] = 0 }
        }
        return due
    }
}

@MainActor
final class BreakRemindersFeature: Feature {
    /// Reset to defaults keeps these. Glasses drunk today.
    override var keysKeptOnReset: Set<String> { ["break-reminders.glasses"] }
    @Setting("break-reminders.plan") var plan = BreakPlan()
    @Setting("break-reminders.glasses") private var glasses: [String: Int] = [:]
    @Setting("break-reminders.sound") var sound = false
    @Setting("break-reminders.chime") var chime = "Tink"
    @Setting("break-reminders.color") var color = Accent.automatic
    @Setting("break-reminders.waterGoal") var waterGoal = 8
    /// How long the eye break counts down.
    @Setting("break-reminders.eyesSeconds") var eyesSeconds = 20.0
    /// How long the other reminders stay.
    @Setting("break-reminders.stay") var stay = 12.0
    /// Minutes away from the Mac that count as a break.
    @Setting("break-reminders.idleBreak") var idleBreak = 5.0
    private var timer: Timer?
    private var queue: [BreakPlan.Kind] = []
    private let step = 30.0

    init() { super.init(FeatureInfo(id: "break-reminders", title: "Break Reminders", summary: "Reminds you to rest your eyes (20-20-20), stand up and drink water. Counts only time you are active.", icon: "figure.stand", category: .notch, keywords: ["20-20-20", "water", "health", "eyes"])) }
    override func start() throws {
        plan.used = [:]
        let t = Timer.scheduledTimer(withTimeInterval: step, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 5; timer = t
    }
    override func stop() { timer?.invalidate(); timer = nil; queue = []; LiveActivities.shared.end("break") }
    private static func idle() -> Double {
        // ~0 = any kind of input
        CGEventType(rawValue: ~0).map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) } ?? 0
    }
    private func tick() {
        var p = plan
        let due = p.advance(active: step, idle: Self.idle(), breakAfter: idleBreak.clamped(1...60) * 60)
        plan = p
        queue += due.filter { !queue.contains($0) }
        if !LiveActivities.shared.contains("break"), !queue.isEmpty { remind(queue.removeFirst()) }
    }
    func remind(_ k: BreakPlan.Kind) {
        let seconds = (k == .eyes ? eyesSeconds : stay).clamped(5...120), end = Date().addingTimeInterval(seconds)
        if sound { Chime.play(chime) }
        LiveActivities.shared.post(Self.activity(k, end, tint: color.color(Ink.teal)), for: seconds)
    }
    static func activity(_ k: BreakPlan.Kind, _ end: Date, tint: Color = Ink.teal) -> LiveActivity {
        LiveActivity(id: "break", kind: .timer, title: k.title, subtitle: k.message, leadingWidth: 22, trailingWidth: 34, tint: tint) {
            Image(systemName: k.icon).foregroundStyle(tint)
        } trailing: { if k == .eyes { CountdownText(end: end, left: 0).foregroundStyle(tint) } else { EmptyView() } }
        .detail(CGSize(width: 250, height: 44)) {
            VStack(spacing: 1) { Text(k.title).font(.system(size: 12.5, weight: .semibold)); Text(k.message).font(.system(size: 11.5)).foregroundStyle(Ink.secondary) }.padding(.bottom, 8)
        }
    }
    var glassesToday: Int { glasses[PomodoroFeature.dayKey(.now)] ?? 0 }
    func drink(_ d: Int) { glasses = [PomodoroFeature.dayKey(.now): max(0, glassesToday + d)]; plan.used[.water] = 0 }
    override var commands: [QoLCommand] { [QoLCommand(id: "break-reminders.water", title: "Log a Glass of Water", icon: "drop.fill") { [weak self] in self?.drink(1); Toast.show("\(self?.glassesToday ?? 0) glasses today", icon: "drop.fill") }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "break-reminders.tile", title: "Water", icon: "drop.fill", size: .small) { WaterTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(BreakSettings(f: self)) }
}
private struct BreakSettings: View {
    @ObservedObject var f: BreakRemindersFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Remind me after being active for") {
                ForEach(BreakPlan.Kind.allCases) { k in
                    let on = f.plan.minutes[k] != nil
                    SettingsRow(k.title, detail: k.message) {
                        HStack {
                            if on { Slider(value: Binding(get: { f.plan.minutes[k] ?? k.standard }, set: { f.plan.minutes[k] = $0 }), in: 5...120, step: 5) { Text(k.title) }.frame(width: 150); Text("\(Int(f.plan.minutes[k] ?? 0)) min").monospacedDigit().frame(width: 52, alignment: .trailing) }
                            Toggle(k.title, isOn: Binding(get: { on }, set: { f.plan.minutes[k] = $0 ? k.standard : nil })).toggleStyle(.switch)
                        }
                    }
                }
            }
            SettingsGroup("Behaviour", footer: "Time away from the Mac counts as a break for your eyes and for standing, so those start again from zero.") {
                SliderRow("Away for this long is a break", value: $f.idleBreak, in: 1...30) { "\(Int($0)) min" }
                SliderRow("Eye break lasts", value: $f.eyesSeconds, in: 10...60) { "\(Int($0)) s" }
                SliderRow("Other reminders stay for", value: $f.stay, in: 5...60) { "\(Int($0)) s" }
                SwitchRow("Sound", isOn: $f.sound)
                if f.sound { SoundRow("Sound", name: $f.chime) }
            }
            SettingsGroup("Appearance and water") {
                AccentRow("Colour", selection: $f.color, automatic: Ink.teal, automaticHelp: "Teal")
                StepperRow("Glasses a day", value: $f.waterGoal, in: 4...12)
            }
        }
    }
}
struct WaterTile: View {
    @ObservedObject var f: BreakRemindersFeature
    var body: some View {
        VStack(spacing: 6) {
            let goal = f.waterGoal.clamped(4...12)
            HStack { Text("Water").notchTitle(); Spacer(); Text("\(f.glassesToday)/\(goal)").notchCaption().monospacedDigit().counting(f.glassesToday) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: goal > 8 ? 6 : 4), spacing: 4) {
                ForEach(0..<goal, id: \.self) { i in
                    Image(systemName: i < f.glassesToday ? "drop.fill" : "drop").font(.system(size: 14)).foregroundStyle(i < f.glassesToday ? Ink.blue : Ink.tertiary)
                        .contentTransition(.symbolEffect(.replace))
                        // The glass just drunk splashes.
                        .symbolEffect(.bounce, value: i == f.glassesToday - 1 ? f.glassesToday : 0)
                }
            }.accessibilityHidden(true).springAnimation(value: f.glassesToday, Motion.snappy)
            HStack { GlyphButton("minus", "One glass less", size: 22) { f.drink(-1) }; Spacer(); GlyphButton("plus", "One glass more", size: 22, tint: Ink.blue) { f.drink(1) } }
        }
    }
}

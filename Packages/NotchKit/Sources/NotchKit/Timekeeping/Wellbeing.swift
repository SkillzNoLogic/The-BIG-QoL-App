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
    @Setting("meditation.minutes") var minutes = 5.0
    @Setting("meditation.pattern") var patternID = "coherent"
    @Setting("meditation.interval") var interval = 0.0
    @Setting("meditation.sound") var sound = true
    @Setting("meditation.total") private(set) var totalMinutes = 0
    @Published private(set) var began: Date?
    @Published private(set) var ends: Date?
    private var timers: [Timer] = []
    var pattern: BreathPattern { BreathPattern.all.first { $0.id == patternID } ?? BreathPattern.all[0] }

    init() { super.init(FeatureInfo(id: "meditation", title: "Breathing", summary: "Guided breathing with a calm animation and optional interval bells.", icon: "wind", category: .notch, keywords: ["meditation", "relax", "mindfulness", "box breathing"])) }
    override func stop() { finish(completed: false) }
    func begin() {
        finish(completed: false)
        let now = Date(), e = now.addingTimeInterval(minutes * 60); began = now; ends = e
        if sound { Chime.play("Tink") }
        timers.append(Timer.scheduledTimer(withTimeInterval: minutes * 60, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.finish(completed: true) } })
        if interval >= 1, interval < minutes {
            timers.append(Timer.scheduledTimer(withTimeInterval: interval * 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { if self?.sound == true { Chime.play("Tink") } } })
        }
        LiveActivities.shared.post(LiveActivity(id: "meditation", kind: .timer, title: "Breathing", leadingWidth: 20, trailingWidth: 44, tab: "meditation.page", tint: Ink.teal) { Image(systemName: "wind").foregroundStyle(Ink.teal) } trailing: { CountdownText(end: e, left: 0).foregroundStyle(Ink.teal) })
    }
    func finish(completed: Bool) {
        timers.forEach { $0.invalidate() }; timers = []
        if completed { totalMinutes += Int(minutes); if sound { Chime.play() }; Toast.show("Well done: \(Int(minutes)) minutes", icon: "wind") }
        began = nil; ends = nil; LiveActivities.shared.end("meditation")
    }
    override var commands: [QoLCommand] { [QoLCommand(id: "meditation.start", title: "Start Breathing Session", icon: "wind") { [weak self] in self?.begin(); NotchFeature.show(tab: "meditation.page") }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "meditation.page", title: "Breathe", icon: "wind", size: .page) { MeditationPage(f: self) }] }
    override var settingsView: AnyView? { AnyView(MeditationSettings(f: self)) }
}
private struct MeditationSettings: View {
    @ObservedObject var f: MeditationFeature
    var body: some View {
        SettingsGroup("Breathing", footer: "\(f.totalMinutes) minutes so far") {
            SliderRow("Bell every", value: $f.interval, in: 0...15) { $0 < 1 ? "Off" : "\(Int($0)) min" }
            SettingsRow("Sounds") { Toggle("", isOn: $f.sound).toggleStyle(.switch) }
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
                        Circle().fill(LinearGradient(colors: [Ink.teal, Ink.blue], startPoint: .top, endPoint: .bottom)).opacity(0.30).frame(width: 78, height: 78)
                            .offset(y: -(14 + 26 * s)).rotationEffect(.degrees(Double(i) * 60 + s * 50))
                    }
                    VStack(spacing: 0) {
                        if let b { Text(b.step.rawValue.trimmingCharacters(in: .whitespaces)).font(.system(size: 12, weight: .semibold)); Text("\(Int(b.left.rounded(.up)))").notchNumber(22) }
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
                        ForEach(BreathPattern.all) { p in
                            Button { f.patternID = p.id } label: {
                                HStack { Text(p.title).font(.system(size: 12.5, weight: .medium)); Spacer(); if f.patternID == p.id { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Ink.teal) } }
                                    .padding(.horizontal, 11).frame(height: 28).background(f.patternID == p.id ? Ink.teal.opacity(0.16) : Ink.card, in: .rect(cornerRadius: 9, style: .continuous))
                            }.buttonStyle(PressStyle()).accessibilityAddTraits(f.patternID == p.id ? .isSelected : [])
                        }
                    }
                    HStack(spacing: 8) {
                        GlyphButton("minus", "Shorter") { f.minutes = max(1, f.minutes - 1) }
                        Text("\(Int(f.minutes)) min").notchNumber(15).frame(width: 58)
                        GlyphButton("plus", "Longer") { f.minutes = min(60, f.minutes + 1) }
                        Spacer()
                        Button("Begin") { f.begin() }.buttonStyle(PillButtonStyle(tint: Ink.teal, prominent: true))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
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
    mutating func advance(active: Double, idle: Double) -> [Kind] {
        if idle >= 300 { used[.eyes] = 0; used[.stand] = 0; return [] }
        if idle >= 60 { return [] }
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
    @Setting("break-reminders.plan") var plan = BreakPlan()
    @Setting("break-reminders.glasses") private var glasses: [String: Int] = [:]
    @Setting("break-reminders.sound") var sound = false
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
        let due = p.advance(active: step, idle: Self.idle())
        plan = p
        queue += due.filter { !queue.contains($0) }
        if !LiveActivities.shared.contains("break"), !queue.isEmpty { remind(queue.removeFirst()) }
    }
    func remind(_ k: BreakPlan.Kind) {
        let seconds = k == .eyes ? 20.0 : 12.0, end = Date().addingTimeInterval(seconds)
        if sound { Chime.play("Tink") }
        LiveActivities.shared.post(Self.activity(k, end), for: seconds)
    }
    static func activity(_ k: BreakPlan.Kind, _ end: Date) -> LiveActivity {
        LiveActivity(id: "break", kind: .timer, title: k.title, subtitle: k.message, leadingWidth: 22, trailingWidth: 34, tint: Ink.teal) {
            Image(systemName: k.icon).foregroundStyle(Ink.teal)
        } trailing: { if k == .eyes { CountdownText(end: end, left: 0).foregroundStyle(Ink.teal) } else { EmptyView() } }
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
            SettingsRow("Sound") { Toggle("", isOn: $f.sound).toggleStyle(.switch) }
        }
    }
}
struct WaterTile: View {
    @ObservedObject var f: BreakRemindersFeature
    var body: some View {
        VStack(spacing: 6) {
            HStack { Text("Water").notchTitle(); Spacer(); Text("\(f.glassesToday)/8").notchCaption().monospacedDigit() }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 4) {
                ForEach(0..<8, id: \.self) { i in Image(systemName: i < f.glassesToday ? "drop.fill" : "drop").font(.system(size: 14)).foregroundStyle(i < f.glassesToday ? Ink.blue : Ink.tertiary) }
            }.accessibilityHidden(true)
            HStack { GlyphButton("minus", "One glass less", size: 22) { f.drink(-1) }; Spacer(); GlyphButton("plus", "One glass more", size: 22, tint: Ink.blue) { f.drink(1) } }
        }
    }
}

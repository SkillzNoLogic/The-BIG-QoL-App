import SwiftUI
import AppKit
import QoLCore

/// Focus and break rounds. Pure: time is passed in, so sleep and clock jumps are easy to handle and test.
struct PomodoroMachine: Codable, Equatable {
    enum Phase: String, Codable { case focus, short, long
        var title: String { switch self { case .focus: "Focus"; case .short: "Short break"; case .long: "Long break" } } }
    struct Plan: Codable, Equatable { var focus = 25.0, short = 5.0, long = 15.0, rounds = 4, autoStart = false
        func seconds(_ p: Phase) -> Double { 60 * (p == .focus ? focus : p == .short ? short : long) } }
    private(set) var phase = Phase.focus
    /// Focus rounds finished since the last long break.
    private(set) var round = 0
    /// Set while running.
    private(set) var end: Date?
    /// Seconds left while paused; nil when the phase has not begun.
    private(set) var paused: Double?

    var running: Bool { end != nil }
    var begun: Bool { running || paused != nil }
    func left(_ now: Date, _ p: Plan) -> Double { end.map { max(0, $0.timeIntervalSince(now)) } ?? paused ?? p.seconds(phase) }
    func progress(_ now: Date, _ p: Plan) -> Double { let t = p.seconds(phase); return t > 0 ? min(1, max(0, 1 - left(now, p) / t)) : 0 }

    mutating func start(_ now: Date, _ p: Plan) { guard !running else { return }; end = now.addingTimeInterval(left(now, p)); paused = nil }
    mutating func pause(_ now: Date) { guard let e = end else { return }; paused = max(0, e.timeIntervalSince(now)); end = nil }
    mutating func reset() { self = PomodoroMachine() }
    mutating func extend(_ s: Double) { if let e = end { end = e.addingTimeInterval(s) } else if let p = paused { paused = max(1, p + s) } }
    /// Goes to the next phase. `completed` counts a focus round as done; skipping does not.
    mutating func advance(completed: Bool, _ now: Date, _ p: Plan) {
        if phase == .focus {
            if completed { round += 1 }
            phase = completed && round >= p.rounds ? .long : .short
        } else { if phase == .long { round = 0 }; phase = .focus }
        end = nil; paused = nil
        if p.autoStart { start(now, p) }
    }
    /// Returns the phase that just finished, if any.
    mutating func tick(_ now: Date, _ p: Plan) -> Phase? {
        guard let e = end, now >= e else { return nil }
        let done = phase
        advance(completed: true, now, p)
        // Asleep for long: do not silently run the next phase.
        if now.timeIntervalSince(e) > 120 { end = nil }
        return done
    }
}

@MainActor
final class PomodoroFeature: Feature {
    @Setting("pomodoro.plan") var plan = PomodoroMachine.Plan()
    @Setting("pomodoro.sound") var sound = true
    @Setting("pomodoro.state") private var saved = PomodoroMachine()
    /// Finished focus rounds per day, "2026-12-17" → 3
    @Setting("pomodoro.history") private(set) var history: [String: Int] = [:]
    @Published private(set) var machine = PomodoroMachine()
    private var timer: Timer?
    private var wake: NSObjectProtocol?

    init() {
        super.init(FeatureInfo(id: "pomodoro", title: "Pomodoro", summary: "Focus and break timer with a countdown in the notch.", icon: "timer", category: .notch,
                               enabledByDefault: true, keywords: ["focus", "timer", "break", "productivity"]))
    }
    override func start() throws {
        machine = saved
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        tick()
    }
    override func stop() {
        machine.pause(.now); saved = machine
        timer?.invalidate(); timer = nil
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        wake = nil; LiveActivities.shared.end("pomodoro")
    }
    static func dayKey(_ d: Date) -> String { let c = Calendar.current.dateComponents([.year, .month, .day], from: d); return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0) }
    var today: Int { history[Self.dayKey(.now)] ?? 0 }
    /// Last seven days, oldest first.
    var week: [(Date, Int)] { (0..<7).reversed().compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: .now) }.map { ($0, history[Self.dayKey($0)] ?? 0) } }

    private func tick() {
        let before = machine
        if let done = machine.tick(.now, plan) {
            if done == .focus {
                history[Self.dayKey(.now), default: 0] += 1
                if history.count > 400 { history = Dictionary(uniqueKeysWithValues: history.sorted { $0.key > $1.key }.prefix(370).map { ($0.key, $0.value) }) }
            }
            Toast.show(done == .focus ? "Focus done. Time for a \(machine.phase == .long ? "long " : "")break." : "Break over. Ready to focus?", icon: done == .focus ? "cup.and.saucer.fill" : "timer")
            if sound { Chime.play() }
        }
        if machine != before { saved = machine }
        arm()
    }
    /// One timer for the end of the phase; views count down by themselves.
    private func arm() {
        timer?.invalidate(); timer = nil
        if let e = machine.end {
            timer = Timer.scheduledTimer(withTimeInterval: max(0.05, e.timeIntervalSinceNow), repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        }
        guard machine.running || machine.paused != nil else { LiveActivities.shared.end("pomodoro"); return }
        LiveActivities.shared.post(Self.activity(machine, plan))
    }
    static func tint(_ p: PomodoroMachine.Phase) -> Color { p == .focus ? Ink.orange : Ink.teal }
    static func activity(_ m: PomodoroMachine, _ plan: PomodoroMachine.Plan) -> LiveActivity {
        let c = tint(m.phase)
        return LiveActivity(id: "pomodoro", kind: .timer, title: m.phase.title, subtitle: m.running ? "Ends at " + (m.end ?? .now).formatted(.dateTime.hour().minute()) : "Paused", leadingWidth: 20, trailingWidth: 46, tab: "pomodoro.page", tint: c) {
            TimelineView(.periodic(from: .now, by: m.running ? 10 : 3600)) { t in Ring(progress: 1 - m.progress(t.date, plan), color: c, width: 3).frame(width: 17, height: 17) }
        } trailing: { CountdownText(end: m.end, left: m.left(.now, plan)).foregroundStyle(c) }
    }
    func change(_ f: (inout PomodoroMachine) -> Void) { f(&machine); saved = machine; arm() }
    func toggle() { machine.running ? change { $0.pause(.now) } : change { $0.start(.now, plan) } }
    func skip() { change { $0.advance(completed: false, .now, plan) } }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "pomodoro.toggle", title: "Start or Pause Pomodoro", icon: "timer", keywords: ["focus"]) { [weak self] in self?.toggle() },
         QoLCommand(id: "pomodoro.skip", title: "Skip Pomodoro Phase", icon: "forward.end") { [weak self] in self?.skip() },
         QoLCommand(id: "pomodoro.reset", title: "Reset Pomodoro", icon: "arrow.counterclockwise") { [weak self] in self?.change { $0.reset() } }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "pomodoro.tile", title: "Pomodoro", icon: "timer", size: .small) { PomodoroTile(f: self) },
         NotchWidget(id: "pomodoro.page", title: "Focus", icon: "timer", size: .page) { PomodoroPage(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(PomodoroSettings(f: self)) }
}

/// Short system sound. Silent in tests.
@MainActor enum Chime {
    static func play(_ name: String = "Glass") { if !Settings.isTesting { NSSound(named: name)?.play() } }
}

/// Countdown drawn by SwiftUI itself while running; static text otherwise.
struct CountdownText: View {
    var end: Date?
    var left: Double
    var body: some View {
        if let end, end > .now { Text(timerInterval: .now...end, countsDown: true).monospacedDigit().lineLimit(1).multilineTextAlignment(.center) }
        else { Text(left.rounded(.up).clock).monospacedDigit().lineLimit(1) }
    }
}

private struct PomodoroSettings: View {
    @ObservedObject var f: PomodoroFeature
    var body: some View {
        SettingsGroup("Pomodoro") {
            SliderRow("Focus", value: $f.plan.focus, in: 5...90) { "\(Int($0)) min" }
            SliderRow("Short break", value: $f.plan.short, in: 1...30) { "\(Int($0)) min" }
            SliderRow("Long break", value: $f.plan.long, in: 5...60) { "\(Int($0)) min" }
            SettingsRow("Rounds before a long break") { Stepper("\(f.plan.rounds)", value: $f.plan.rounds, in: 2...8).labelsHidden(); Text("\(f.plan.rounds)").monospacedDigit() }
            SettingsRow("Start the next phase automatically") { Toggle("", isOn: $f.plan.autoStart).toggleStyle(.switch) }
            SettingsRow("Sound when a phase ends") { Toggle("", isOn: $f.sound).toggleStyle(.switch) }
        }
    }
}

struct PomodoroTile: View {
    @ObservedObject var f: PomodoroFeature
    var body: some View {
        let m = f.machine, c = PomodoroFeature.tint(m.phase)
        ZStack {
            TimelineView(.periodic(from: .now, by: m.running ? 1 : 3600)) { t in Ring(progress: 1 - m.progress(t.date, f.plan), color: c, width: 5) }
            VStack(spacing: 2) {
                CountdownText(end: m.end, left: m.left(.now, f.plan)).notchNumber(17)
                GlyphButton(m.running ? "pause.fill" : "play.fill", m.running ? "Pause" : "Start \(m.phase.title)", size: 24, tint: c) { f.toggle() }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PomodoroPage: View {
    @ObservedObject var f: PomodoroFeature
    var body: some View {
        let m = f.machine, c = PomodoroFeature.tint(m.phase), top = max(1, f.week.map(\.1).max() ?? 1)
        HStack(spacing: 30) {
            ZStack {
                TimelineView(.periodic(from: .now, by: m.running ? 1 : 3600)) { t in Ring(progress: 1 - m.progress(t.date, f.plan), color: c, width: 9) }
                VStack(spacing: 3) {
                    CountdownText(end: m.end, left: m.left(.now, f.plan)).notchNumber(34)
                    Text(m.phase.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(c)
                }
            }.frame(width: 196, height: 196)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    ForEach(0..<f.plan.rounds, id: \.self) { i in Capsule().fill(i < m.round ? c : .white.opacity(0.15)).frame(height: 5) }
                }.accessibilityElement().accessibilityLabel("\(m.round) of \(f.plan.rounds) rounds done")
                Spacer()
                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 0) { Text("\(f.today)").notchNumber(34); Text("focus rounds today").notchCaption() }
                    Spacer()
                    HStack(alignment: .bottom, spacing: 7) {
                        ForEach(f.week, id: \.0) { d, n in
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 3).fill(Calendar.current.isDateInToday(d) ? c : .white.opacity(0.28)).frame(width: 14, height: 4 + 46 * CGFloat(n) / CGFloat(top))
                                Text(d, format: .dateTime.weekday(.narrow)).font(.system(size: 9.5, weight: .medium)).foregroundStyle(Ink.tertiary)
                            }.accessibilityElement().accessibilityLabel("\(d.formatted(.dateTime.weekday(.wide))): \(n) rounds")
                        }
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    Button { f.toggle() } label: { Label(m.running ? "Pause" : m.begun ? "Resume" : "Start", systemImage: m.running ? "pause.fill" : "play.fill") }.buttonStyle(PillButtonStyle(tint: c, prominent: true))
                    Button("+5 min") { f.change { $0.extend(300) } }.buttonStyle(PillButtonStyle()).disabled(!m.begun).opacity(m.begun ? 1 : 0.4)
                    Button("Skip") { f.skip() }.buttonStyle(PillButtonStyle())
                    Button("Reset") { f.change { $0.reset() } }.buttonStyle(PillButtonStyle())
                }
            }.padding(.vertical, 14)
        }.padding(.horizontal, 8)
    }
}

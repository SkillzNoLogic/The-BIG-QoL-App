import AppKit
import SwiftUI
import QoLCore

/// Timer logic of a focus session, independent of the clock and of other apps.
struct FocusPlan: Equatable {
    enum Phase: Equatable { case focus, rest, done }
    var focus: TimeInterval, rest: TimeInterval, rounds: Int, start: Date
    var pausedAt: Date?
    private(set) var pausedTotal: TimeInterval = 0
    init(focus: TimeInterval, rest: TimeInterval, rounds: Int, start: Date) { self.focus = max(60, focus); self.rest = max(0, rest); self.rounds = max(1, rounds); self.start = start }
    mutating func pause(_ now: Date) { if pausedAt == nil { pausedAt = now } }
    mutating func resume(_ now: Date) { if let p = pausedAt { pausedTotal += now.timeIntervalSince(p); pausedAt = nil } }
    /// No rest after the last round.
    func state(_ now: Date) -> (phase: Phase, left: TimeInterval, round: Int) {
        let t = max(0, (pausedAt ?? now).timeIntervalSince(start) - pausedTotal), cycle = focus + rest
        let r = Int(t / cycle), inside = t - Double(r) * cycle
        if r >= rounds || (r == rounds - 1 && inside >= focus) { return (.done, 0, rounds) }
        return inside < focus ? (.focus, focus - inside, r + 1) : (.rest, cycle - inside, r + 1)
    }
    /// A focus block ended: focus turned into rest or done, or (without breaks) the next round began.
    static func focusEnded(from last: (phase: Phase, round: Int)?, to now: (phase: Phase, round: Int)) -> Bool {
        guard let last, last.phase == .focus else { return false }
        return now.phase != .focus || now.round != last.round
    }
    static func clock(_ s: TimeInterval) -> String { let n = Int(s.rounded(.up)); return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) : String(format: "%02d:%02d", n / 60, n % 60) }
    /// "example.com" also covers its subdomains but not "notexample.com".
    static func blocked(_ url: String, _ sites: [String]) -> Bool {
        guard let h = URL(string: url)?.host?.lowercased() else { return false }
        return sites.contains { s in let d = s.lowercased().trimmed.replacingOccurrences(of: "^(https?://)?(www\\.)?", with: "", options: .regularExpression).split(separator: "/").first.map(String.init) ?? ""; return !d.isEmpty && (h == d || h.hasSuffix("." + d)) }
    }
}

enum BrowserTab {
    static let ids = ["com.apple.Safari": "Safari", "com.google.Chrome": "Google Chrome", "company.thebrowser.Browser": "Arc", "com.brave.Browser": "Brave Browser", "com.microsoft.edgemac": "Microsoft Edge", "com.vivaldi.Vivaldi": "Vivaldi"]
    static func script(_ id: String) -> String? { ids[id].map { "tell application id \"\(id)\" to get URL of \($0 == "Safari" ? "current tab" : "active tab") of front window" } }
}

@MainActor final class FocusFeature: Feature {
    /// Focus history, not an option: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["focus-session.log"] }
    @Setting("focus-session.minutes") var minutes = 25.0
    @Setting("focus-session.rest") var restMinutes = 5.0
    @Setting("focus-session.rounds") var rounds = 1.0
    @Setting("focus-session.apps") var apps: [String] = []
    @Setting("focus-session.sites") var sites: [String] = []
    @Setting("focus-session.quit") var quit = false
    @Setting("focus-session.log") var log: [String: Double] = [:]
    @Setting("focus-session.notify") var notify = true
    @Setting("focus-session.sound") var sound = ""
    @Setting("focus-session.dailyGoal") var dailyGoal = 0.0
    @Setting("focus-session.confirmEnd") var confirmEnd = false
    static let sounds = ["Glass", "Ping", "Hero", "Submarine", "Purr", "Tink"]
    @Published private(set) var plan: FocusPlan?
    @Published private(set) var now = Date()
    private var timer: Timer?, observer: NSObjectProtocol?, checking = false, siteError = false
    private var lastPhase: FocusPlan.Phase?, lastRound = 1
    init() { super.init(FeatureInfo(id: "focus-session", title: "Focus Session", summary: "A focus timer that hides the apps and websites you choose while it runs.", icon: "timer", category: .productivity, keywords: ["pomodoro", "block", "distraction", "timer"], limitations: "Websites are noticed in Safari, Chrome, Arc, Brave, Edge and Vivaldi, after you allow control of the browser; the browser is then hidden. Real network blocking would need a system extension. This is a helper, not a lock: you can end the session at any time.")) }
    override func stop() { end() }
    var isActive: Bool { plan != nil }
    func begin() {
        end(); plan = FocusPlan(focus: minutes * 60, rest: restMinutes * 60, rounds: Int(rounds), start: Date()); now = Date(); lastPhase = .focus; lastRound = 1; siteError = false
        guard !Settings.isTesting else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { if let a { self?.check(a) } }
        }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 0.1; RunLoop.main.add(t, forMode: .common); timer = t
        if quit { for a in NSWorkspace.shared.runningApplications where apps.contains(a.bundleIdentifier ?? "") { a.terminate() } } else if let a = NSWorkspace.shared.frontmostApplication { check(a) }
    }
    func end() { timer?.invalidate(); timer = nil; if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }; observer = nil; plan = nil }
    func togglePause() { guard var p = plan else { return }; p.pausedAt == nil ? p.pause(Date()) : p.resume(Date()); plan = p }
    private var blocking: Bool { plan.map { $0.pausedAt == nil && $0.state(Date()).phase == .focus } ?? false }
    private func tick() {
        now = Date(); guard let p = plan else { return }
        let s = p.state(now)
        // Without breaks the phase stays "focus" from round to round, so rounds are compared too.
        if FocusPlan.focusEnded(from: lastPhase.map { ($0, lastRound) }, to: (s.phase, s.round)) { log[Dates.dayKey(now), default: 0] += p.focus / 60 }
        lastRound = s.round
        if s.phase != lastPhase {
            lastPhase = s.phase
            if !sound.isEmpty { NSSound(named: sound)?.play() }
            switch s.phase { case .rest: say("Time for a break", "cup.and.saucer"); case .focus: say("Back to focus", "timer"); case .done: say("Focus session finished", "checkmark.circle"); end(); return }
        }
        if Int(now.timeIntervalSince(p.start)) % 3 == 0, blocking, !sites.isEmpty, let a = NSWorkspace.shared.frontmostApplication { checkSite(a) }
    }
    private func say(_ s: String, _ icon: String) { if notify { Toast.show(s, icon: icon) } }
    /// Minutes focused today, against the goal (0 = no goal).
    var todayMinutes: Double { log[Dates.dayKey(Date())] ?? 0 }
    static func goalText(_ done: Double, goal: Double) -> String { goal > 0 ? "Today \(Int(done)) of \(Int(goal)) min" : "Today \(Int(done)) min" }
    /// Ending early asks first when the user wants that.
    func requestEnd() -> Bool {
        guard isActive else { return true }
        if confirmEnd, !confirm("End the focus session?", "The time so far is not counted.", button: "End", destructive: false) { return false }
        end(); return true
    }
    private func check(_ a: NSRunningApplication) {
        guard blocking, let id = a.bundleIdentifier else { return }
        if apps.contains(id) { _ = quit ? a.terminate() : a.hide(); say("\(a.localizedName ?? "This app") is off during focus", "timer") } else { checkSite(a) }
    }
    private func checkSite(_ a: NSRunningApplication) {
        guard !checking, !siteError, !sites.isEmpty, let id = a.bundleIdentifier, let s = BrowserTab.script(id) else { return }
        checking = true
        Task {
            defer { checking = false }
            let r = await Shell.appleScript(s, timeout: 60)
            if r.stderr.contains("-1743") { siteError = true; Toast.show("To block websites, allow control of the browser in Privacy & Security → Automation", icon: "exclamationmark.triangle"); return }
            if r.ok, blocking, FocusPlan.blocked(r.stdout.trimmed, sites) { a.hide(); say("This website is off during focus", "timer") }
        }
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "focus-session.toggle", title: "Start or End Focus Session", icon: "timer", keywords: ["pomodoro"]) { [weak self] in guard let self else { return }; if self.isActive { if self.requestEnd() { self.say("Focus session ended", "timer") } } else { self.begin(); self.say("Focus for \(Int(self.minutes)) minutes", "timer") } },
         QoLCommand(id: "focus-session.pause", title: "Pause or Resume Focus Session", icon: "pause.circle") { [weak self] in self?.togglePause() }]
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "focus-session.timer", title: "Focus", icon: "timer", size: .small) { FocusWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(FocusSettings(f: self)) }
}
struct FocusWidget: View {
    @ObservedObject var f: FocusFeature
    var body: some View {
        VStack(spacing: 6) {
            if let p = f.plan {
                let s = p.state(f.now)
                Text(FocusPlan.clock(s.left)).font(.title2.monospacedDigit().weight(.semibold)).contentTransition(.numericText(countsDown: true))
                Text(p.pausedAt != nil ? "Paused" : s.phase == .rest ? "Break" : p.rounds > 1 ? "Round \(s.round) of \(p.rounds)" : "Focus").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Button { f.togglePause() } label: { Image(systemName: p.pausedAt == nil ? "pause.fill" : "play.fill").contentTransition(.symbolEffect(.replace)) }.glassButtonStyle(prominent: true).buttonBorderShape(.circle).accessibilityLabel("Pause or resume")
                    Button { _ = f.requestEnd() } label: { Image(systemName: "stop.fill") }.glassButtonStyle().buttonBorderShape(.circle).accessibilityLabel("End")
                }.glassGroup(spacing: 6)
            } else {
                Text("\(Int(f.minutes)) min").font(.title2.weight(.semibold))
                Button("Start", systemImage: "play.fill") { f.begin() }.glassButtonStyle(prominent: true)
                Text(FocusFeature.goalText(f.todayMinutes, goal: f.dailyGoal)).font(.caption).foregroundStyle(f.dailyGoal > 0 && f.todayMinutes >= f.dailyGoal ? .green : .secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
struct AppListEditor: View {
    @Binding var ids: [String]; var empty = "No apps chosen"
    var body: some View {
        if ids.isEmpty { Text(empty).foregroundStyle(.secondary) }
        ForEach(ids, id: \.self) { id in
            let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id), n = u?.deletingPathExtension().lastPathComponent ?? id
            HStack { if let u { Image(nsImage: IconCache.icon(u.path)).resizable().frame(width: 18, height: 18) }; Text(n); Spacer(); Button { ids.removeAll { $0 == id } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove \(n)") }
        }
        Button("Add App…", systemImage: "plus") { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier, !ids.contains(id) { ids.append(id) } }
    }
}
struct FocusSettings: View {
    @ObservedObject var f: FocusFeature
    @State private var site = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Session") {
                SliderRow("Focus", value: $f.minutes, in: 5...120) { "\(Int($0)) min" }; SliderRow("Break", value: $f.restMinutes, in: 0...30) { "\(Int($0)) min" }; SliderRow("Rounds", value: $f.rounds, in: 1...8) { "\(Int($0))" }
                HStack { Button(f.isActive ? "End Session" : "Start Session", systemImage: f.isActive ? "stop.fill" : "play.fill") { if f.isActive { _ = f.requestEnd() } else { f.begin() } }.glassButtonStyle(prominent: !f.isActive).disabled(!f.isRunning); if let p = f.plan { Text(FocusPlan.clock(p.state(f.now).left)).monospacedDigit().numericTransition().springAnimation(value: f.now) } }
            }
            SettingsGroup("Distracting apps") { AppListEditor(ids: $f.apps); Toggle("Quit these apps instead of hiding them", isOn: $f.quit) }
            SettingsGroup("Distracting websites") {
                ForEach(f.sites, id: \.self) { s in SettingsRow(s) { Button { f.sites.removeAll { $0 == s } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove \(s)") } }
                HStack { TextField("example.com", text: $site).textFieldStyle(.roundedBorder); Button("Add", systemImage: "plus") { f.sites.append(site.trimmed.lowercased()); site = "" }.disabled(!site.contains(".") || f.sites.contains(site.trimmed.lowercased())) }
            }
            SettingsGroup("Goal and alerts") {
                SliderRow("Daily goal", value: $f.dailyGoal, in: 0...480) { $0 < 1 ? "None" : "\(Int($0)) min" }
                Toggle("Show messages (breaks, blocked apps)", isOn: $f.notify)
                SettingsRow("Sound when a phase changes") { Picker("", selection: $f.sound) { Text("None").tag(""); ForEach(FocusFeature.sounds, id: \.self) { Text($0).tag($0) } }.frame(width: 120).onChange(of: f.sound) { if !f.sound.isEmpty { NSSound(named: f.sound)?.play() } } }
                Toggle("Ask before ending a session early", isOn: $f.confirmEnd)
            }
        }
    }
}

// MARK: Habits

struct Habit: Codable, Identifiable, Equatable {
    var id = UUID(); var name: String; var days: Set<String> = []; var weekdays: Set<Int> = Set(1...7)
    /// Consecutive planned days done, counted back from today; today may still be open.
    func streak(_ now: Date = Date(), _ cal: Calendar = .current) -> Int {
        guard !weekdays.isEmpty else { return 0 }
        var n = 0, d = cal.startOfDay(for: now)
        for i in 0..<3660 {
            if weekdays.contains(cal.component(.weekday, from: d)) { if days.contains(Dates.dayKey(d, cal)) { n += 1 } else if i > 0 { break } }
            guard let p = cal.date(byAdding: .day, value: -1, to: d) else { break }; d = p
        }
        return n
    }
}
@MainActor final class HabitsFeature: Feature {
    @Setting("habit-tracker.widgetDays") var widgetDays = 7
    @Setting("habit-tracker.historyDays") var historyDays = 14
    @Setting("habit-tracker.showStreak") var showStreak = true
    @Setting("habit-tracker.confirmDelete") var confirmDelete = true
    @Setting("habit-tracker.remind") var remind = false { didSet { syncReminder(active: isRunning) } }
    /// Minutes after midnight.
    @Setting("habit-tracker.remindAt") var remindAt = 1200.0
    @Published var habits: [Habit] { didSet { store.save(habits) } }
    private let store = JSONStore<[Habit]>("habits.json")
    private var timer: Timer?, reminded: String?
    init() { habits = store.load() ?? []; super.init(FeatureInfo(id: "habit-tracker", title: "Habits", summary: "Tick off daily habits and keep your streak.", icon: "flame", category: .productivity, keywords: ["streak", "daily", "goal"])) }
    override func start() throws { syncReminder(active: true) }
    override func stop() { timer?.invalidate(); timer = nil; store.flush(habits) }
    private func syncReminder(active: Bool) {
        timer?.invalidate(); timer = nil
        guard remind, active, !Settings.isTesting else { return }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkReminder() } }
        t.tolerance = 10; RunLoop.main.add(t, forMode: .common); timer = t
    }
    /// Habits planned for today and not yet ticked.
    func open(on d: Date = Date(), _ cal: Calendar = .current) -> [Habit] {
        let k = Dates.dayKey(d, cal), wd = cal.component(.weekday, from: d)
        return habits.filter { $0.weekdays.contains(wd) && !$0.days.contains(k) }
    }
    static func reminderDue(at now: Date, minutes: Double, lastDay: String?, _ cal: Calendar = .current) -> Bool {
        let c = cal.dateComponents([.hour, .minute], from: now), m = Double((c.hour ?? 0) * 60 + (c.minute ?? 0))
        return m >= minutes && lastDay != Dates.dayKey(now, cal)
    }
    private func checkReminder(now: Date = Date()) {
        guard Self.reminderDue(at: now, minutes: remindAt, lastDay: reminded) else { return }
        reminded = Dates.dayKey(now)
        let o = open(on: now)
        if !o.isEmpty { Toast.show("Still open today: \(o.map(\.name).joined(separator: ", "))", icon: "flame") }
    }
    func delete(_ h: Habit) { if !confirmDelete || confirm("Delete “\(h.name)”?", "Its history is deleted too.", button: "Delete") { habits.removeAll { $0.id == h.id } } }
    func toggle(_ h: Habit, _ day: String = Dates.dayKey(Date())) { if let i = habits.firstIndex(where: { $0.id == h.id }) { if habits[i].days.remove(day) == nil { habits[i].days.insert(day) } } }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "habit-tracker.today", title: "Habits", icon: "flame", size: .medium) { HabitsView(f: self, days: self.widgetDays.clamped(to: 3...7)).padding(6) }] }
    override var settingsView: AnyView? { AnyView(HabitsSettings(f: self)) }
}
struct HabitsView: View {
    @ObservedObject var f: HabitsFeature; let days: Int
    var body: some View {
        if f.habits.isEmpty { EmptyStateView("No habits yet", message: "Add one in Habit Tracker settings.", symbol: "flame").frame(maxHeight: .infinity) }
        else {
            let today = Calendar.current.startOfDay(for: Date()), keys = (0..<days).reversed().compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: today) }
            ScrollView { VStack(spacing: 6) { ForEach(f.habits) { h in HStack(spacing: 4) {
                Text(h.name).lineLimit(1); Spacer(minLength: 4)
                ForEach(keys, id: \.self) { d in let k = Dates.dayKey(d), on = h.days.contains(k), due = h.weekdays.contains(Calendar.current.component(.weekday, from: d))
                    Button { Motion.animate { f.toggle(h, k) } } label: { Image(systemName: on ? "checkmark.circle.fill" : due ? "circle" : "circle.dotted").symbolRenderingMode(.hierarchical).contentTransition(.symbolEffect(.replace)).foregroundStyle(on ? .green : .secondary.opacity(d == today ? 1 : 0.5)) }.buttonStyle(.plain).help(d.formatted(date: .abbreviated, time: .omitted)).accessibilityLabel("\(h.name), \(d.formatted(date: .abbreviated, time: .omitted)), \(on ? "done" : "open")") }
                if f.showStreak { Text("\(h.streak())").font(.caption.monospacedDigit()).frame(width: 26, alignment: .trailing); Image(systemName: "flame.fill").symbolRenderingMode(.hierarchical).font(.caption2).foregroundStyle(h.streak() > 0 ? .orange : .secondary).accessibilityHidden(true) }
            }.font(.caption) } } }
        }
    }
}
struct HabitsSettings: View {
    @ObservedObject var f: HabitsFeature
    @State private var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Habits") {
                ForEach($f.habits) { $h in HStack { TextField("Name", text: $h.name).textFieldStyle(.roundedBorder)
                    ForEach(1...7, id: \.self) { d in let on = h.weekdays.contains(d); Button(Calendar.current.veryShortWeekdaySymbols[d - 1]) { if on { h.weekdays.remove(d) } else { h.weekdays.insert(d) } }.buttonStyle(.plain).frame(width: 20, height: 20).background(on ? Color.accentColor : .clear, in: .circle).foregroundStyle(on ? .white : .secondary).accessibilityLabel(Calendar.current.weekdaySymbols[d - 1]).accessibilityAddTraits(on ? .isSelected : []) }
                    Button { f.delete(h) } label: { Image(systemName: "trash") }.buttonStyle(.plain).accessibilityLabel("Delete \(h.name)") } }
                HStack { TextField("New habit", text: $name).textFieldStyle(.roundedBorder).onSubmit(add); Button("Add", systemImage: "plus", action: add).glassButtonStyle().disabled(name.trimmed.isEmpty) }
            }
            if !f.habits.isEmpty { SettingsGroup("Last \(f.historyDays) days") { HabitsView(f: f, days: f.historyDays.clamped(to: 7...21)) } }
            SettingsGroup("Display") {
                SettingsRow("Days in the notch") { CountStepper("\(f.widgetDays)", value: $f.widgetDays, in: 3...7) }
                SettingsRow("Days on this page") { CountStepper("\(f.historyDays)", value: $f.historyDays, in: 7...21, step: 7) }
                Toggle("Show streaks", isOn: $f.showStreak)
                Toggle("Ask before deleting a habit", isOn: $f.confirmDelete)
            }
            SettingsGroup("Reminder", footer: "Once a day, a message lists the habits still open. Only while this feature is on.") {
                Toggle("Remind me", isOn: $f.remind)
                SettingsRow("At") { DatePicker("", selection: Binding(get: { Calendar.current.startOfDay(for: Date()).addingTimeInterval(f.remindAt * 60) }, set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); f.remindAt = Double((c.hour ?? 0) * 60 + (c.minute ?? 0)) }), displayedComponents: .hourAndMinute).frame(width: 100) }.disabled(!f.remind)
            }
        }
    }
    private func add() { let n = name.trimmed; if !n.isEmpty { f.habits.append(Habit(name: n)); name = "" } }
}

// MARK: Time tracker

/// Seconds per app per day. Time over midnight is split between the days.
struct UsageLog: Codable, Equatable {
    var days: [String: [String: Double]] = [:]
    var names: [String: String] = [:]
    mutating func add(_ id: String, name: String, from: Date, to: Date, _ cal: Calendar = .current) {
        guard to > from, to.timeIntervalSince(from) < 86400 * 2 else { return }
        names[id] = name; var a = from
        while a < to { let next = min(to, cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: a)) ?? to); days[Dates.dayKey(a, cal), default: [:]][id, default: 0] += next.timeIntervalSince(a); a = next }
    }
    mutating func prune(keep: Int, now: Date = Date(), _ cal: Calendar = .current) { let k = Dates.dayKey(cal.date(byAdding: .day, value: -keep, to: now) ?? now, cal); days = days.filter { $0.key >= k } }
    func top(_ keys: [String]) -> [(name: String, id: String, seconds: Double)] {
        var t: [String: Double] = [:]; for k in keys { for (i, s) in days[k] ?? [:] { t[i, default: 0] += s } }
        return t.map { (names[$0.key] ?? $0.key, $0.key, $0.value) }.sorted { $0.2 == $1.2 ? $0.1 < $1.1 : $0.2 > $1.2 }
    }
    static func csv(_ l: UsageLog) -> String { "date,app,bundle id,minutes\n" + l.days.keys.sorted().flatMap { d in l.days[d]!.sorted { $0.value > $1.value }.map { "\(d),\"\((l.names[$0.key] ?? "").replacingOccurrences(of: "\"", with: "\"\""))\",\($0.key),\(String(format: "%.1f", $0.value / 60))" } }.joined(separator: "\n") + "\n" }
}
@MainActor final class TimeTrackerFeature: Feature {
    @Setting("time-tracker.idle") var idleMinutes = 3.0
    @Setting("time-tracker.keep") var keepDays = 90.0
    @Setting("time-tracker.excluded") var excluded: [String] = []
    @Setting("time-tracker.widgetCount") var widgetCount = 4
    @Setting("time-tracker.period") var period = 1
    @Setting("time-tracker.dailyLimit") var dailyLimit = 0.0
    @Setting("time-tracker.showTotal") var showTotal = true
    private var warned: String?
    @Published private(set) var log = UsageLog()
    private let store = JSONStore<UsageLog>("time-tracker.json")
    private var current: (id: String, name: String)?, since = Date(), observers: [NSObjectProtocol] = [], timer: Timer?, away = false
    init() { super.init(FeatureInfo(id: "time-tracker", title: "Time Tracker", summary: "Shows how long you use each app. The record never leaves this Mac and holds only app names and times.", icon: "chart.pie", category: .productivity, keywords: ["usage", "screen time", "statistics"], limitations: "Counts the app in front. Time without mouse or keyboard input is not counted, so long videos may appear shorter.")) }
    override func start() throws {
        log = store.load() ?? UsageLog(); log.prune(keep: Int(keepDays)); away = false
        guard !Settings.isTesting else { return }
        begin(NSWorkspace.shared.frontmostApplication)
        let c = NSWorkspace.shared.notificationCenter
        observers.append(c.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication; MainActor.assumeIsolated { self?.commit(); self?.begin(a) } })
        for n in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] { observers.append(c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.commit(); self?.away = true } }) }
        for n in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.screensDidWakeNotification] { observers.append(c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.away = false; self?.since = Date() } }) }
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.commit() } }; t.tolerance = 5; RunLoop.main.add(t, forMode: .common); timer = t
    }
    override func stop() { if timer != nil { commit() }; timer?.invalidate(); timer = nil; observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver); observers = []; store.flush(log) }
    private func begin(_ a: NSRunningApplication?) { current = a.flatMap { x in x.bundleIdentifier.map { ($0, x.localizedName ?? $0) } }; since = Date() }
    private func commit() {
        let now = Date(); defer { since = now }
        guard !away, let c = current, !excluded.contains(c.id) else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        // Up to the limit, quiet time is reading; beyond it, only the part before the pause counts.
        let end = idle > idleMinutes * 60 ? now.addingTimeInterval(-idle) : now
        log.add(c.id, name: c.name, from: since, to: end); store.save(log, delay: 10)
        let today = Dates.dayKey(now)
        if Self.overLimit(log, day: today, minutes: dailyLimit), warned != today { warned = today; Toast.show("You have used apps for over \(Dates.duration(dailyLimit * 60)) today", icon: "hourglass") }
    }
    static func overLimit(_ l: UsageLog, day: String, minutes: Double) -> Bool { minutes > 0 && (l.days[day] ?? [:]).values.reduce(0, +) >= minutes * 60 }
    static func keys(_ n: Int) -> [String] { (0..<n).compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: Date()) }.map { Dates.dayKey($0) } }
    func clear() { if confirm("Delete the usage record?", "All recorded app times are deleted.", button: "Delete") { log = UsageLog(); store.save(log, delay: 0) } }
    func export() { let p = NSSavePanel(); p.nameFieldStringValue = "App usage.csv"; NSApp.activate(); if p.runModal() == .OK, let u = p.url { do { try UsageLog.csv(log).write(to: u, atomically: true, encoding: .utf8) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } } }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "time-tracker.today", title: "App Time", icon: "chart.pie", size: .medium) { UsageView(f: self, days: 1, limit: self.widgetCount.clamped(to: 1...4)).padding(6) }] }
    override var settingsView: AnyView? { AnyView(TimeSettings(f: self)) }
}
struct UsageView: View {
    @ObservedObject var f: TimeTrackerFeature; let days: Int, limit: Int
    var body: some View {
        let t = f.log.top(TimeTrackerFeature.keys(days)), sum = t.reduce(0) { $0 + $1.seconds }, top = t.first?.seconds ?? 1
        if t.isEmpty { EmptyStateView("Nothing recorded yet", symbol: "chart.pie").frame(maxHeight: .infinity) }
        else { VStack(alignment: .leading, spacing: 5) {
            if f.showTotal { Text("Total \(Dates.duration(sum))").font(.caption.weight(.semibold)) }
            ForEach(t.prefix(limit), id: \.id) { r in HStack(spacing: 6) { Text(r.name).lineLimit(1).frame(width: 100, alignment: .leading); GeometryReader { g in Capsule().fill(Color.secondary.opacity(0.15)).overlay(alignment: .leading) { Capsule().fill(Color.accentColor.gradient).frame(width: max(7, g.size.width * r.seconds / top)) } }.frame(height: 7); Text(Dates.duration(r.seconds)).foregroundStyle(.secondary).frame(width: 52, alignment: .trailing) }.font(.caption) }
            Spacer(minLength: 0)
        } }
    }
}
struct TimeSettings: View {
    @ObservedObject var f: TimeTrackerFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(footer: "The period chosen here is remembered.") { GlassTabs(items: [1, 7, 30], selection: $f.period, title: { $0 == 1 ? "Today" : "\($0) Days" }).accessibilityLabel("Period").frame(maxWidth: .infinity); UsageView(f: f, days: f.period, limit: 15).frame(minHeight: 80).springAnimation(value: f.period); HStack { Button("Export…", systemImage: "square.and.arrow.up") { f.export() }.glassButtonStyle(); Button("Delete Record…", systemImage: "trash") { f.clear() }.glassButtonStyle() }.glassGroup() }
            SettingsGroup("Recording") { SliderRow("Stop counting after", value: $f.idleMinutes, in: 1...30) { "\(Int($0)) min" }; SliderRow("Keep", value: $f.keepDays, in: 7...365) { "\(Int($0)) days" } }
            SettingsGroup("Display and alerts") {
                SettingsRow("Apps in the notch") { CountStepper("\(f.widgetCount)", value: $f.widgetCount, in: 1...4) }
                Toggle("Show the total time", isOn: $f.showTotal)
                SliderRow("Message after a day's use of", value: $f.dailyLimit, in: 0...720) { $0 < 1 ? "Off" : Dates.duration($0 * 60) }
            }
            SettingsGroup("Never record") { AppListEditor(ids: $f.excluded) }
        }
    }
}

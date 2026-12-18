import AppKit
import SwiftUI
import IOKit.pwr_mgt
import QoLCore

struct AwakeSession: Equatable {
    /// `condition`: started by an automatic rule, holds the reason, ends when no rule applies any more.
    enum End: Equatable { case never, at(Date), appQuits(pid_t, String), downloadsFinish, condition(String) }
    var end: End
    var displayMaySleep = false
    var started = Date()
    var title: String {
        switch end {
        case .never: "Until you turn it off"
        case .at(let d): "Until \(d.formatted(date: .omitted, time: .shortened))"
        case .appQuits(_, let n): "Until \(n) quits"
        case .downloadsFinish: "While downloading"
        case .condition(let why): why
        }
    }
    var isAutomatic: Bool { if case .condition = end { true } else { false } }
}

/// Rules that start and stop staying awake by themselves.
struct AwakeTriggers: Equatable {
    var apps: [String] = [] // bundle identifiers
    var onAC = false
    var externalDisplay = false
    var isEmpty: Bool { apps.isEmpty && !onAC && !externalDisplay }

    struct Environment { var running: Set<String> = [], power = PowerInfo(), externalDisplay = false }
    enum Action: Equatable { case none, start(String), retitle(String), stop }

    /// Why the Mac should stay awake now, or nil. A Mac without a battery counts as on AC.
    func reason(_ e: Environment, name: (String) -> String = { $0 }) -> String? {
        if let a = apps.first(where: e.running.contains) { return "While \(name(a)) is open" }
        if onAC, !e.power.onBattery { return "While on the power adapter" }
        if externalDisplay, e.externalDisplay { return "While an external display is connected" }
        return nil
    }
    /// A session the user started by hand is never touched. After the user stops an automatic session (or it
    /// ended for battery), it stays off until the rule stops applying, so that it does not restart at once.
    static func decide(reason: String?, session: AwakeSession?, suppressed: Bool) -> (action: Action, suppressed: Bool) {
        guard let reason else { return (session?.isAutomatic == true ? .stop : .none, false) }
        guard let session else { return (suppressed ? .none : .start(reason), suppressed) }
        if case .condition(let old) = session.end, old != reason { return (.retitle(reason), suppressed) }
        return (.none, suppressed)
    }
}

enum AwakeLogic {
    static let defaultPresets = [15, 30, 60, 120, 240, 480]
    /// "15, 30 90" -> [15, 30, 90]: whole minutes from 1 minute to 24 hours, sorted, without repeats.
    static func presets(_ text: String) -> [Int] {
        Array(Set(text.split { !$0.isNumber }.compactMap { Int($0) }.filter { (1...1440).contains($0) })).sorted()
    }
    static func presetTitle(_ m: Int) -> String {
        m < 60 || m % 60 != 0 ? "\(m) minute\(m == 1 ? "" : "s")" : "\(m / 60) hour\(m == 60 ? "" : "s")"
    }
    enum Verdict: Equatable { case keep, pause(String), end(String) }
    struct Conditions { var now = Date(), power = PowerInfo(), appRunning = true, lastDownload: Date? }
    static let downloadGrace: TimeInterval = 90

    static func verdict(_ s: AwakeSession, _ c: Conditions, acOnly: Bool, minBattery: Int) -> Verdict {
        if c.power.onBattery, let l = c.power.level, l <= minBattery { return .end("Battery at \(l)%") }
        switch s.end {
        case .at(let d) where c.now >= d: return .end("Time is up")
        case .appQuits(_, let n) where !c.appRunning: return .end("\(n) quit")
        case .downloadsFinish:
            // The grace period covers the moment before the first file appears and gaps between files.
            if c.now.timeIntervalSince(max(c.lastDownload ?? .distantPast, s.started)) > downloadGrace { return .end("Downloads finished") }
        default: break
        }
        return acOnly && c.power.onBattery ? .pause("On battery") : .keep
    }

    static let partial: Set<String> = ["crdownload", "download", "part", "partial", "opdownload", "aria2", "!ut"]
    static func isDownloading(_ files: [(name: String, modified: Date)], now: Date) -> Bool {
        files.contains { partial.contains(($0.name as NSString).pathExtension.lowercased()) && now.timeIntervalSince($0.modified) < 60 }
    }
    /// Blocks. Safari's ".download" is a folder: look at what is inside for the time of the last write.
    static func downloads(in dir: URL) -> [(name: String, modified: Date)] {
        let fm = FileManager.default, k: Set<URLResourceKey> = [.contentModificationDateKey]
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: k))?.contentModificationDate ?? .distantPast }
        return ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(k))) ?? []).filter { partial.contains($0.pathExtension.lowercased()) }.map { u in
            let inner = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: Array(k))) ?? []
            return (u.lastPathComponent, ([u] + inner).map(date).max() ?? .distantPast)
        }
    }
}

/// Sleep with the lid shut can only be switched off as root. One password starts a small root watchdog which switches
/// it back on as soon as the flag file says so or this app is gone, so a crash or force quit cannot leave it on.
enum LidWatchdog {
    static func script(pmset: String = "/usr/bin/pmset") -> String {
        """
        export LC_ALL=C
        flag="$1"; pid="$2"
        started="$(/bin/ps -o lstart= -p "$pid")"
        [ -n "$started" ] || exit 1
        \(pmset) -a disablesleep 1 || exit 1
        (
          trap '' HUP
          trap '\(pmset) -a disablesleep 0; exit 0' TERM INT
          while [ "$(/bin/ps -o lstart= -p "$pid" 2>/dev/null)" = "$started" ] && [ "$(/bin/cat "$flag" 2>/dev/null)" = "on" ]; do /bin/sleep 1; done
          \(pmset) -a disablesleep 0
        ) </dev/null >/dev/null 2>&1 &
        exit 0
        """
    }
    static func command(flag: URL, pid: pid_t, pmset: String = "/usr/bin/pmset") -> [String] { ["/bin/sh", "-c", script(pmset: pmset), "qol-lid", flag.path, String(pid)] }
    static func isSleepDisabled(_ pmsetOutput: String) -> Bool {
        pmsetOutput.split(separator: "\n").contains { let w = $0.split(whereSeparator: \.isWhitespace); return w.count >= 2 && w[0] == "SleepDisabled" && w[1] == "1" }
    }
}

/// Decisions of lid-closed mode, kept pure for tests. "Ours" means this app turned sleep off (stored, survives crashes).
enum LidLogic {
    /// Never take over a sleep setting something else made.
    static func mayStart(sleepDisabled: Bool, ours: Bool) -> Bool { !sleepDisabled || ours }
    /// On launch, and after the watchdog was told to stop: is sleep still off because of us?
    static func check(sleepDisabled: Bool, ours: Bool, active: Bool) -> (leftover: Bool, ours: Bool) {
        if !sleepDisabled { return (false, false) }
        return (ours && !active, ours)
    }
    static func stopReason(power: PowerInfo, minBattery: Int, thermal: ProcessInfo.ThermalState, lidClosed: Bool?, now: Date, until: Date?) -> String? {
        if power.onBattery, let l = power.level, l <= minBattery { return "battery at \(l)%" }
        if thermal == .critical || (thermal == .serious && lidClosed == true) { return "the Mac is hot" }
        if let until, now >= until { return "time is up" }
        return nil
    }
    static func warning(onBattery: Bool, minBattery: Int) -> String {
        (onBattery ? "The Mac is on battery: with the lid closed it keeps draining until \(minBattery)%, then this ends by itself. " : "")
            + "Sleep is turned off for the whole Mac until you switch this off. With the lid closed it gets warmer and cannot cool well: never put it in a bag or sleeve, and keep it on a hard surface. It also ends when the Mac gets hot and when this app quits."
    }
}

final class StayAwakeFeature: Feature {
    @Setting("stay-awake.acOnly") var acOnly = false
    @Setting("stay-awake.minBattery") var minBattery = 15
    @Setting("stay-awake.lidMinBattery") var lidMinBattery = 30
    @Setting("stay-awake.displayMaySleep") var displayMaySleep = false
    @Setting("stay-awake.lidOurs") private var lidOurs = false // survives crashes
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { ["stay-awake.lidOurs"] }
    @Setting("stay-awake.whileApps") var whileApps: [String] = []
    @Setting("stay-awake.whileAC") var whileAC = false
    @Setting("stay-awake.whileExternalDisplay") var whileExternalDisplay = false
    @Setting("stay-awake.toasts") var toasts = true
    @Setting("stay-awake.endSound") var endSound = SoundChoice.none
    @Setting("stay-awake.presets") var presets = AwakeLogic.defaultPresets
    @Setting("stay-awake.toggleMinutes") var toggleMinutes = 0
    @Setting("stay-awake.lidDisplayOff") var lidDisplayOff = true
    @Published private(set) var lidUntil: Date?
    @Published private(set) var session: AwakeSession?
    @Published private(set) var paused: String?
    @Published private(set) var lidMode = false
    @Published private(set) var lidBusy = false
    /// Sleep is still disabled from an earlier run that ended badly.
    @Published private(set) var leftover = false
    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?, lidTimer: Timer?
    private var lastDownload: Date?, lidWasClosed: Bool?, warnedHot = false
    private var triggerObservers = Observers(), triggerTimer: Timer?, triggerSuppressed = false, started = false
    /// Sleep was handed back to the watchdog and has not been seen restored yet.
    private var lidRestorePending = false
    private var flag: URL { Settings.supportDirectory.appendingPathComponent("lid-mode.flag") }

    init() {
        super.init(FeatureInfo(
            id: "stay-awake", title: "Stay Awake",
            summary: "Keeps the Mac awake for a set time, until an app quits, while downloading, or automatically while chosen apps run, on the power adapter or with an external display. Can keep it running with the lid closed, even on battery.",
            icon: "cup.and.saucer", category: .displays, risk: .caution, keywords: ["caffeine", "amphetamine", "sleep", "lid", "clamshell", "lock"],
            limitations: "Lid-closed mode needs your password each time and turns sleep off for the whole Mac until it ends (pmset disablesleep). On battery that drains it with the lid shut. Never put the Mac in a bag while it is on: it can overheat. It ends by itself at low battery, when the Mac gets hot, and when this app quits or crashes. “While downloading” looks for unfinished files in Downloads, so macOS may ask for access to that folder."))
    }
    override func start() throws {
        Task { [weak self] in
            let on = await Self.sleepDisabled()
            guard let self, isRunning else { return }
            (leftover, lidOurs) = LidLogic.check(sleepDisabled: on, ours: lidOurs, active: lidMode)
            if leftover { Toast.show("Sleep is still turned off. See Stay Awake.", icon: "exclamationmark.triangle") }
        }
        started = true
        updateTriggers()
    }
    override func stop() {
        started = false
        triggerObservers.removeAll(); triggerTimer?.invalidate(); triggerTimer = nil; triggerSuppressed = false
        end(nil); stopLid(nil); leftover = false
    }
    /// The watchdog notices the flag within a second; give it a moment so the app does not quit with sleep still off.
    override func finishBeforeQuit() async {
        guard lidRestorePending, !Settings.isTesting else { return }
        for _ in 0..<8 {
            if !(await Self.sleepDisabled()) { lidRestorePending = false; lidOurs = false; return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: Automatic

    var triggers: AwakeTriggers { AwakeTriggers(apps: whileApps, onAC: whileAC, externalDisplay: whileExternalDisplay) }
    /// Call after changing a rule. Costs nothing while there are none.
    func updateTriggers() {
        triggerObservers.removeAll(); triggerTimer?.invalidate(); triggerTimer = nil; triggerSuppressed = false
        guard started, !triggers.isEmpty else { if session?.isAutomatic == true { end(nil, byRule: true) }; return }
        let t = triggers
        let check: @MainActor (Notification) -> Void = { [weak self] _ in self?.evaluateTriggers() }
        if !t.apps.isEmpty {
            triggerObservers.workspace(NSWorkspace.didLaunchApplicationNotification, check)
            triggerObservers.workspace(NSWorkspace.didTerminateApplicationNotification, check)
        }
        if t.externalDisplay { triggerObservers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in after(1) { self?.evaluateTriggers() } } }
        if t.onAC { triggerTimer = every(15) { [weak self] in self?.evaluateTriggers() } }
        evaluateTriggers()
    }
    private func evaluateTriggers() {
        let t = triggers
        guard started, !t.isEmpty else { return }
        let env = AwakeTriggers.Environment(running: Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)), power: .current(),
                                            externalDisplay: NSScreen.screens.contains { CGDisplayIsBuiltin($0.displayID) == 0 })
        let d = AwakeTriggers.decide(reason: t.reason(env, name: AppNames.name), session: session, suppressed: triggerSuppressed)
        triggerSuppressed = d.suppressed
        switch d.action {
        case .none: break
        case .start(let why): begin(.condition(why))
        case .retitle(let why): session?.end = .condition(why)
        case .stop: end(nil, byRule: true)
        }
    }

    // MARK: Session

    func begin(_ e: AwakeSession.End, displayMaySleep: Bool? = nil) {
        releaseAssertion()
        session = AwakeSession(end: e, displayMaySleep: displayMaySleep ?? self.displayMaySleep)
        lastDownload = nil; paused = nil
        timer?.invalidate(); timer = every(5) { [weak self] in self?.tick() }
        tick()
    }
    /// `byUser`: the user pressed Stop. `byRule`: an automatic rule stopped applying.
    func end(_ reason: String?, byUser: Bool = false, byRule: Bool = false) {
        timer?.invalidate(); timer = nil; releaseAssertion()
        guard let s = session else { return }
        // Stopped by hand, or an automatic session ended for battery: rules wait until they stop applying once.
        if started, byUser || (s.isAutomatic && !byRule) { triggerSuppressed = true }
        session = nil; paused = nil
        if let reason { endSound.play(); Notify.toast(toasts, "Stay awake off: \(reason)", icon: "moon") }
        // A rule may apply now that a timed session is over.
        if !byRule { evaluateTriggers() }
    }
    private func tick() {
        guard let s = session else { return }
        if s.end == .downloadsFinish {
            let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            background(.global(qos: .utility), { AwakeLogic.isDownloading(AwakeLogic.downloads(in: dir), now: Date()) }) { [weak self] on in if on { self?.lastDownload = Date() } }
        }
        var running = true
        if case .appQuits(let pid, _) = s.end { running = NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false }
        switch AwakeLogic.verdict(s, .init(power: .current(), appRunning: running, lastDownload: lastDownload), acOnly: acOnly, minBattery: minBattery) {
        case .keep: if paused != nil { paused = nil }; holdAssertion(s)
        case .pause(let why): if paused != why { paused = why }; releaseAssertion()
        case .end(let why): end(why)
        }
    }
    private func holdAssertion(_ s: AwakeSession) {
        guard assertion == 0, !Settings.isTesting else { return }
        let type = s.displayMaySleep ? kIOPMAssertPreventUserIdleSystemSleep : kIOPMAssertPreventUserIdleDisplaySleep
        IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "BIG QoL: Stay Awake" as CFString, &assertion)
    }
    private func releaseAssertion() { if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 } }

    // MARK: Lid

    nonisolated static func sleepDisabled() async -> Bool { LidWatchdog.isSleepDisabled(await Shell.run("/usr/bin/pmset", ["-g"]).stdout) }

    /// `minutes`: nil keeps it on until switched off.
    func startLid(minutes: Int? = nil) {
        guard !lidMode, !lidBusy else { return }
        let p = PowerInfo.current()
        if p.onBattery, let l = p.level, l <= lidMinBattery { Toast.show("Battery is at \(l)%: charge first", icon: "battery.25percent"); return }
        guard confirm(p.onBattery ? "Keep running on battery with the lid closed?" : "Keep running with the lid closed?",
                      LidLogic.warning(onBattery: p.onBattery, minBattery: lidMinBattery) + "\n\nmacOS will ask for your password.", button: "Keep Running") else { return }
        lidBusy = true
        Task { [weak self] in
            guard let self else { return }
            if !LidLogic.mayStart(sleepDisabled: await Self.sleepDisabled(), ours: lidOurs) { lidBusy = false; Toast.show("Sleep is already turned off by something else", icon: "info.circle"); return }
            do { try Data("on".utf8).write(to: flag) } catch { lidBusy = false; Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); return }
            lidOurs = true
            let r = await Shell.runAsAdmin([LidWatchdog.command(flag: flag, pid: getpid())], prompt: "The BIG QoL App wants to keep the Mac running with the lid closed.")
            let on = await Self.sleepDisabled()
            lidBusy = false
            guard r.ok, on, isRunning else {
                setFlagOff(); if !on { lidOurs = false }
                if !r.ok, !r.stderr.contains("-128") { Toast.show("Could not turn off sleep: \(r.stderr.prefix(80))", icon: "exclamationmark.triangle") }
                return
            }
            lidMode = true; leftover = false; lidWasClosed = PowerInfo.lidClosed; warnedHot = false; lidRestorePending = false
            lidUntil = minutes.map { Date() + Double($0) * 60 }
            lidTimer = every(3) { [weak self] in self?.lidTick() }
            Toast.show("You can close the lid now", icon: "laptopcomputer")
        }
    }
    private func setFlagOff() { try? Data("off".utf8).write(to: flag) }
    func stopLid(_ reason: String?) {
        guard lidMode else { return }
        lidTimer?.invalidate(); lidTimer = nil; lidMode = false; lidUntil = nil
        setFlagOff(); lidRestorePending = true
        if let reason { Toast.show("Lid-closed mode off: \(reason)", icon: "moon") }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            let on = await Self.sleepDisabled()
            guard let self, !lidMode else { return }
            lidRestorePending = false
            (leftover, lidOurs) = LidLogic.check(sleepDisabled: on, ours: lidOurs, active: false)
            if leftover { Toast.show("Sleep is still off. Open Stay Awake to restore it.", icon: "exclamationmark.triangle") }
        }
    }
    private func lidTick() {
        let closed = PowerInfo.lidClosed
        if let why = LidLogic.stopReason(power: .current(), minBattery: lidMinBattery, thermal: ProcessInfo.processInfo.thermalState, lidClosed: closed, now: Date(), until: lidUntil) { stopLid(why); return }
        // macOS leaves the built-in panel lit when the lid shuts and sleep is off.
        if lidDisplayOff, closed == true, lidWasClosed == false, !NSScreen.screens.contains(where: { CGDisplayIsBuiltin($0.displayID) == 0 }) { PowerActions.displayOff() }
        lidWasClosed = closed
    }
    func repairLeftover() {
        Task { [weak self] in
            let r = await Shell.runAsAdmin([["/usr/bin/pmset", "-a", "disablesleep", "0"]], prompt: "The BIG QoL App wants to turn normal sleep back on.")
            let on = await Self.sleepDisabled()
            guard let self else { return }
            leftover = on; if !on { lidOurs = false; lidRestorePending = false }
            Toast.show(on ? "Sleep is still off: \(r.stderr.prefix(60))" : "Normal sleep restored", icon: on ? "exclamationmark.triangle" : "checkmark.circle")
        }
    }

    // MARK: Commands

    private func untilAppQuits() {
        guard let a = NSWorkspace.shared.frontmostApplication, a.processIdentifier != getpid() else { Toast.show("Switch to the app first", icon: "app"); return }
        begin(.appQuits(a.processIdentifier, a.localizedName ?? "the app")); announce()
    }
    private func announce() { if let s = session { Notify.toast(toasts, "Staying awake. \(s.title)", icon: "cup.and.saucer.fill") } }
    /// What the toggle command and the notch button start.
    func beginDefault() { begin(toggleMinutes > 0 ? .at(Date() + Double(toggleMinutes) * 60) : .never) }

    override var commands: [QoLCommand] {
        func c(_ id: String, _ t: String, _ i: String, off: Bool = false, _ go: @escaping @MainActor () -> Void) -> QoLCommand {
            QoLCommand(id: "stay-awake.\(id)", title: t, subtitle: "Power", icon: i, keywords: ["sleep", "caffeine", "power"], availableWhenOff: off, run: go)
        }
        return [
            c("toggle", "Toggle Stay Awake", "cup.and.saucer") { [weak self] in guard let self else { return }; if session == nil { beginDefault(); announce() } else { end("you turned it off", byUser: true) } },
            c("30-minutes", "Stay Awake for 30 Minutes", "timer") { [weak self] in self?.begin(.at(Date() + 1800)); self?.announce() },
            c("1-hour", "Stay Awake for 1 Hour", "timer") { [weak self] in self?.begin(.at(Date() + 3600)); self?.announce() },
            c("3-hours", "Stay Awake for 3 Hours", "timer") { [weak self] in self?.begin(.at(Date() + 10800)); self?.announce() },
            c("until-app-quits", "Stay Awake Until This App Quits", "app.badge.checkmark") { [weak self] in self?.untilAppQuits() },
            c("downloads", "Stay Awake While Downloading", "arrow.down.circle") { [weak self] in self?.begin(.downloadsFinish); self?.announce() },
            c("display-off-stay-on", "Display Off, Keep Mac Running", "display") { [weak self] in self?.begin(.never, displayMaySleep: true); PowerActions.displayOff() },
            c("lid", "Toggle Lid-Closed Mode", "laptopcomputer") { [weak self] in guard let self else { return }; lidMode ? stopLid("you turned it off") : startLid() },
            c("lid-1-hour", "Lid-Closed Mode for 1 Hour", "laptopcomputer") { [weak self] in guard let self, !lidMode else { return }; startLid(minutes: 60) },
            c("display-off", "Turn Displays Off Now", "display", off: true) { PowerActions.displayOff() },
            c("lock", "Lock Screen Now", "lock", off: true) { PowerActions.lock() },
            c("screensaver", "Start Screen Saver", "sparkles.tv", off: true) { PowerActions.screenSaver() },
        ]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "stay-awake.toggle", title: "Stay Awake", icon: "cup.and.saucer", size: .small) { [unowned self] in AwakeWidget(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(StayAwakeSettings(f: self).deskSettings()) }
}

struct AwakeWidget: View {
    @ObservedObject var f: StayAwakeFeature
    var body: some View {
        let on = f.session != nil
        Button { on ? f.end(nil, byUser: true) : f.beginDefault() } label: {
            VStack(spacing: 6) {
                Image(systemName: on ? "cup.and.saucer.fill" : "cup.and.saucer").font(.title).symbolRenderingMode(.hierarchical)
                    .foregroundStyle(on ? Color.orange : Color.primary)
                    .contentTransition(.symbolEffect(.replace))
                    .bounce(on: on)
                Text(f.session.map { f.paused ?? $0.title } ?? "Stay awake").font(.caption.weight(.medium)).multilineTextAlignment(.center).lineLimit(2)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassCard(radius: GlassStyle.card, tint: on ? .orange : nil, interactive: true)
            .contentShape(.rect)
        }
        .buttonStyle(.pressable).hoverLift().padding(8).accessibilityLabel(on ? "Stop staying awake" : "Stay awake")
        .springAnimation(value: on)
    }
}

/// A square glass tile that runs something once: icon above a short title.
struct ActionTile: View {
    let title: String, symbol: String, color: Color, action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                IconTile(symbol, color: color, size: 30)
                Text(title).font(.caption.weight(.medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .glassCard(radius: GlassStyle.control + 2, interactive: true)
            .contentShape(.rect)
        }
        .buttonStyle(.pressable).hoverLift()
    }
}

struct StayAwakeSettings: View {
    @ObservedObject var f: StayAwakeFeature
    private func go(_ minutes: Int) { f.begin(.at(Date() + Double(minutes) * 60)) }
    var body: some View {
        let on = f.session != nil
        VStack(alignment: .leading, spacing: 16) {
            if f.leftover {
                StatusStrip("Sleep is still turned off from last time.", symbol: "exclamationmark.triangle.fill", color: .orange) {
                    Button("Restore Normal Sleep…") { f.repairLeftover() }
                }
            }
            SettingsGroup {
                HStack(spacing: 12) {
                    IconTile(on ? "cup.and.saucer.fill" : "cup.and.saucer", color: on ? .orange : .gray, size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.session?.title ?? "Sleeping normally").font(.headline).contentTransition(.numericText())
                        Text(f.paused.map { "Paused: \($0)" } ?? (on ? "This Mac stays awake." : "Start a session to keep this Mac awake."))
                            .font(.caption).foregroundStyle(f.paused == nil ? Color.secondary : Color.orange)
                    }
                    Spacer()
                    if f.session == nil {
                        Menu {
                            Button("Until I turn it off") { f.begin(.never) }
                            ForEach(f.presets, id: \.self) { m in Button(AwakeLogic.presetTitle(m)) { go(m) } }
                            Divider()
                            Button("While downloading") { f.begin(.downloadsFinish) }
                            Menu("Until an app quits") {
                                ForEach(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }, id: \.processIdentifier) { a in
                                    Button(a.localizedName ?? "App") { f.begin(.appQuits(a.processIdentifier, a.localizedName ?? "the app")) }
                                }
                            }
                        } label: { Label("Start", systemImage: "play.fill") }
                        .fixedSize()
                    } else {
                        Button("Stop", systemImage: "stop.fill") { f.end(nil, byUser: true) }.glassButtonStyle(prominent: true).tint(.orange)
                    }
                }
                .labelStyle(.titleAndIcon)
                SettingsRow("Let the display turn off", detail: "The Mac keeps working behind a dark screen.") {
                    Toggle("Let the display turn off", isOn: $f.displayMaySleep).toggleStyle(.switch).onChange(of: f.displayMaySleep) { if let s = f.session { f.begin(s.end) } }
                }
                SettingsRow("Only on the power adapter") { Toggle("Only on the power adapter", isOn: $f.acOnly).toggleStyle(.switch) }
                DetailSlider("Stop at battery", value: .double($f.minBattery), in: 0...80) { "\(Int($0))%" }
            }
            .disabled(!f.isRunning)
            .springAnimation(value: on)
            .springAnimation(value: f.paused)
            VStack(alignment: .leading, spacing: 8) {
                Text("Now").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 6)
                HStack(spacing: 10) {
                    ActionTile(title: "Displays Off", symbol: "display", color: .indigo) { PowerActions.displayOff() }
                    ActionTile(title: "Lock Screen", symbol: "lock.fill", color: .blue) { PowerActions.lock() }
                    ActionTile(title: "Screen Saver", symbol: "sparkles.tv", color: .teal) { PowerActions.screenSaver() }
                }
                .glassGroup(spacing: 10)
            }
            SettingsGroup("Automatically", footer: "Starts by itself while any of these is true and stops when none is. A session you start yourself always takes priority.") {
                SettingsRow("While on the power adapter") {
                    Toggle("While on the power adapter", isOn: $f.whileAC).toggleStyle(.switch).onChange(of: f.whileAC) { f.updateTriggers() }
                }
                SettingsRow("While an external display is connected") {
                    Toggle("While an external display is connected", isOn: $f.whileExternalDisplay).toggleStyle(.switch).onChange(of: f.whileExternalDisplay) { f.updateTriggers() }
                }
            }.disabled(!f.isRunning)
            AppListEditor("While any of these apps is open", apps: $f.whileApps, empty: "No apps chosen")
                .onChange(of: f.whileApps) { f.updateTriggers() }.disabled(!f.isRunning)
            SettingsGroup("Quick start", footer: "Durations offered in the Start menu, in minutes, separated by commas.") {
                SettingsRow("Durations") {
                    TextField("Durations", text: Binding(get: { f.presets.map(String.init).joined(separator: ", ") },
                                                         set: { let p = AwakeLogic.presets($0); if !p.isEmpty { f.presets = p } })).frame(width: 200)
                }
                SettingsRow("Toggle and notch button start", detail: "What “Toggle Stay Awake” and the notch button do.") {
                    Picker("Toggle starts", selection: $f.toggleMinutes) {
                        Text("Until I turn it off").tag(0)
                        ForEach(f.presets.contains(f.toggleMinutes) || f.toggleMinutes == 0 ? f.presets : f.presets + [f.toggleMinutes], id: \.self) { Text(AwakeLogic.presetTitle($0)).tag($0) }
                    }.fixedSize()
                }
            }
            SettingsGroup("Lid-closed mode", footer: "For running with the lid shut on battery or without an external display. Turns off sleep with pmset, asks for your password each time, and always turns sleep back on when you stop it, when this app quits or if it crashes.") {
                HStack(spacing: 12) {
                    Image(systemName: f.lidMode ? "laptopcomputer.slash" : "laptopcomputer").font(.title2).symbolRenderingMode(.hierarchical)
                        .foregroundStyle(f.lidMode ? Color.orange : Color.secondary).frame(width: 30)
                        .contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
                    Text(f.lidMode ? (f.lidUntil.map { "On until \($0.formatted(date: .omitted, time: .shortened)): you can close the lid" } ?? "On: you can close the lid") : "Keep running with the lid closed")
                    Spacer()
                    if f.lidBusy { ProgressView().controlSize(.small) }
                    else if f.lidMode { Button("Turn Off") { f.stopLid(nil) } }
                    else {
                        Menu("Turn On…") {
                            Button("Until I turn it off") { f.startLid() }
                            ForEach([30, 60, 120, 240], id: \.self) { m in Button(m < 60 ? "For \(m) minutes" : "For \(m / 60) hour\(m == 60 ? "" : "s")") { f.startLid(minutes: m) } }
                        }.fixedSize()
                    }
                }
                if f.lidMode, PowerInfo.current().onBattery {
                    StatusStrip("On battery with sleep off: it drains and gets warm with the lid shut. Keep it out of bags and on a hard surface.", symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                DetailSlider("Stop at battery", value: .double($f.lidMinBattery), in: 10...90) { "\(Int($0))%" }
                ToggleRow("Turn the built-in display off when the lid closes", detail: "macOS otherwise leaves it lit behind the closed lid.", isOn: $f.lidDisplayOff)
            }
            .disabled(!f.isRunning)
            .springAnimation(value: f.lidMode)
            .springAnimation(value: f.lidBusy)
            SettingsGroup("Feedback") {
                ToggleRow("Show messages", detail: "When it starts and stops. Warnings always show.", isOn: $f.toasts)
                SoundRow("Sound when it ends", value: $f.endSound)
            }
        }
        .springAnimation(value: f.leftover)
    }
}

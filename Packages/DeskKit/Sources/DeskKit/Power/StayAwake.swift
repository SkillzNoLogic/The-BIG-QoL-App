import AppKit
import SwiftUI
import IOKit.pwr_mgt
import QoLCore

struct AwakeSession: Equatable {
    enum End: Equatable { case never, at(Date), appQuits(pid_t, String), downloadsFinish }
    var end: End
    var displayMaySleep = false
    var started = Date()
    var title: String {
        switch end {
        case .never: "Until you turn it off"
        case .at(let d): "Until \(d.formatted(date: .omitted, time: .shortened))"
        case .appQuits(_, let n): "Until \(n) quits"
        case .downloadsFinish: "While downloading"
        }
    }
}

enum AwakeLogic {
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

final class StayAwakeFeature: Feature {
    @Setting("stay-awake.acOnly") var acOnly = false
    @Setting("stay-awake.minBattery") var minBattery = 15
    @Setting("stay-awake.lidMinBattery") var lidMinBattery = 30
    @Setting("stay-awake.displayMaySleep") var displayMaySleep = false
    @Setting("stay-awake.lidOurs") private var lidOurs = false // survives crashes
    @Published private(set) var session: AwakeSession?
    @Published private(set) var paused: String?
    @Published private(set) var lidMode = false
    @Published private(set) var lidBusy = false
    /// Sleep is still disabled from an earlier run that ended badly.
    @Published private(set) var leftover = false
    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?, lidTimer: Timer?
    private var lastDownload: Date?, lidWasClosed: Bool?, warnedHot = false
    private var flag: URL { Settings.supportDirectory.appendingPathComponent("lid-mode.flag") }

    init() {
        super.init(FeatureInfo(
            id: "stay-awake", title: "Stay Awake",
            summary: "Keeps the Mac awake for a set time, until an app quits or while downloading, even with the lid closed.",
            icon: "cup.and.saucer", category: .displays, risk: .caution, keywords: ["caffeine", "amphetamine", "sleep", "lid", "clamshell", "lock"],
            limitations: "Lid-closed mode needs your password each time and turns sleep off for the whole Mac until it ends. Never put the Mac in a bag while it is on: it can overheat. It ends by itself at low battery, when the Mac gets hot, and when this app quits or crashes. “While downloading” looks for unfinished files in Downloads, so macOS may ask for access to that folder."))
    }
    override func start() throws {
        Task { [weak self] in
            let on = await Self.sleepDisabled()
            guard let self, isRunning else { return }
            leftover = on && lidOurs && !lidMode
            if !on { lidOurs = false }
            if leftover { Toast.show("Sleep is still turned off. See Stay Awake.", icon: "exclamationmark.triangle") }
        }
    }
    override func stop() { end(nil); stopLid(nil); leftover = false }

    // MARK: Session

    func begin(_ e: AwakeSession.End, displayMaySleep: Bool? = nil) {
        releaseAssertion()
        session = AwakeSession(end: e, displayMaySleep: displayMaySleep ?? self.displayMaySleep)
        lastDownload = nil; paused = nil
        timer?.invalidate(); timer = every(5) { [weak self] in self?.tick() }
        tick()
    }
    func end(_ reason: String?) {
        timer?.invalidate(); timer = nil; releaseAssertion()
        guard session != nil else { return }
        session = nil; paused = nil
        if let reason { Toast.show("Stay awake off: \(reason)", icon: "moon") }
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

    func startLid() {
        guard !lidMode, !lidBusy else { return }
        let p = PowerInfo.current()
        if p.onBattery, let l = p.level, l <= lidMinBattery { Toast.show("Battery is at \(l)%: charge first", icon: "battery.25percent"); return }
        guard confirm("Keep running with the lid closed?", "Sleep is turned off for the whole Mac until you switch this off. With the lid closed it gets warmer and the battery drains: keep it out of bags and sleeves. It ends by itself at \(lidMinBattery)% battery or when the Mac gets hot.\n\nmacOS will ask for your password.", button: "Keep Running") else { return }
        lidBusy = true
        Task { [weak self] in
            guard let self else { return }
            if await Self.sleepDisabled(), !lidOurs { lidBusy = false; Toast.show("Sleep is already turned off by something else", icon: "info.circle"); return }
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
            lidMode = true; leftover = false; lidWasClosed = PowerInfo.lidClosed; warnedHot = false
            lidTimer = every(3) { [weak self] in self?.lidTick() }
            Toast.show("You can close the lid now", icon: "laptopcomputer")
        }
    }
    private func setFlagOff() { try? Data("off".utf8).write(to: flag) }
    func stopLid(_ reason: String?) {
        guard lidMode else { return }
        lidTimer?.invalidate(); lidTimer = nil; lidMode = false
        setFlagOff()
        if let reason { Toast.show("Lid-closed mode off: \(reason)", icon: "moon") }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            let on = await Self.sleepDisabled()
            guard let self, !lidMode else { return }
            if on { leftover = true; Toast.show("Sleep is still off. Open Stay Awake to restore it.", icon: "exclamationmark.triangle") } else { lidOurs = false }
        }
    }
    private func lidTick() {
        let p = PowerInfo.current(), closed = PowerInfo.lidClosed
        if p.onBattery, let l = p.level, l <= lidMinBattery { stopLid("battery at \(l)%"); return }
        let heat = ProcessInfo.processInfo.thermalState
        if heat == .critical || (heat == .serious && closed == true) { stopLid("the Mac is hot"); return }
        // macOS leaves the built-in panel lit when the lid shuts and sleep is off.
        if closed == true, lidWasClosed == false, !NSScreen.screens.contains(where: { CGDisplayIsBuiltin($0.displayID) == 0 }) { PowerActions.displayOff() }
        lidWasClosed = closed
    }
    func repairLeftover() {
        Task { [weak self] in
            let r = await Shell.runAsAdmin([["/usr/bin/pmset", "-a", "disablesleep", "0"]], prompt: "The BIG QoL App wants to turn normal sleep back on.")
            let on = await Self.sleepDisabled()
            guard let self else { return }
            leftover = on; if !on { lidOurs = false }
            Toast.show(on ? "Sleep is still off: \(r.stderr.prefix(60))" : "Normal sleep restored", icon: on ? "exclamationmark.triangle" : "checkmark.circle")
        }
    }

    // MARK: Commands

    private func untilAppQuits() {
        guard let a = NSWorkspace.shared.frontmostApplication, a.processIdentifier != getpid() else { Toast.show("Switch to the app first", icon: "app"); return }
        begin(.appQuits(a.processIdentifier, a.localizedName ?? "the app")); announce()
    }
    private func announce() { if let s = session { Toast.show("Staying awake. \(s.title)", icon: "cup.and.saucer.fill") } }

    override var commands: [QoLCommand] {
        func c(_ id: String, _ t: String, _ i: String, off: Bool = false, _ go: @escaping @MainActor () -> Void) -> QoLCommand {
            QoLCommand(id: "stay-awake.\(id)", title: t, subtitle: "Power", icon: i, keywords: ["sleep", "caffeine", "power"], availableWhenOff: off, run: go)
        }
        return [
            c("toggle", "Toggle Stay Awake", "cup.and.saucer") { [weak self] in guard let self else { return }; if session == nil { begin(.never); announce() } else { end("you turned it off") } },
            c("30-minutes", "Stay Awake for 30 Minutes", "timer") { [weak self] in self?.begin(.at(Date() + 1800)); self?.announce() },
            c("1-hour", "Stay Awake for 1 Hour", "timer") { [weak self] in self?.begin(.at(Date() + 3600)); self?.announce() },
            c("3-hours", "Stay Awake for 3 Hours", "timer") { [weak self] in self?.begin(.at(Date() + 10800)); self?.announce() },
            c("until-app-quits", "Stay Awake Until This App Quits", "app.badge.checkmark") { [weak self] in self?.untilAppQuits() },
            c("downloads", "Stay Awake While Downloading", "arrow.down.circle") { [weak self] in self?.begin(.downloadsFinish); self?.announce() },
            c("display-off-stay-on", "Display Off, Keep Mac Running", "display") { [weak self] in self?.begin(.never, displayMaySleep: true); PowerActions.displayOff() },
            c("lid", "Toggle Lid-Closed Mode", "laptopcomputer") { [weak self] in guard let self else { return }; lidMode ? stopLid("you turned it off") : startLid() },
            c("display-off", "Turn Displays Off Now", "display", off: true) { PowerActions.displayOff() },
            c("lock", "Lock Screen Now", "lock", off: true) { PowerActions.lock() },
            c("screensaver", "Start Screen Saver", "sparkles.tv", off: true) { PowerActions.screenSaver() },
        ]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "stay-awake.toggle", title: "Stay Awake", icon: "cup.and.saucer", size: .small) { [unowned self] in AwakeWidget(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(StayAwakeSettings(f: self)) }
}

struct AwakeWidget: View {
    @ObservedObject var f: StayAwakeFeature
    var body: some View {
        Button { f.session == nil ? f.begin(.never) : f.end(nil) } label: {
            VStack(spacing: 6) {
                Image(systemName: f.session == nil ? "cup.and.saucer" : "cup.and.saucer.fill").font(.title)
                Text(f.session.map { f.paused ?? $0.title } ?? "Stay awake").font(.caption).multilineTextAlignment(.center).lineLimit(2)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
        }.buttonStyle(.plain).padding(8).accessibilityLabel(f.session == nil ? "Stay awake" : "Stop staying awake")
    }
}

struct StayAwakeSettings: View {
    @ObservedObject var f: StayAwakeFeature
    private func go(_ minutes: Int) { f.begin(.at(Date() + Double(minutes) * 60)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if f.leftover {
                SettingsGroup {
                    Label("Sleep is still turned off from last time.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Button("Restore Normal Sleep…") { f.repairLeftover() }
                }
            }
            SettingsGroup("Stay awake") {
                SettingsRow(f.session?.title ?? "Off", detail: f.paused.map { "Paused: \($0)" }) {
                    if f.session == nil {
                        Menu("Start") {
                            Button("Until I turn it off") { f.begin(.never) }
                            ForEach([15, 30, 60, 120, 240, 480], id: \.self) { m in Button(m < 60 ? "\(m) minutes" : "\(m / 60) hour\(m == 60 ? "" : "s")") { go(m) } }
                            Divider()
                            Button("While downloading") { f.begin(.downloadsFinish) }
                            Menu("Until an app quits") {
                                ForEach(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }, id: \.processIdentifier) { a in
                                    Button(a.localizedName ?? "App") { f.begin(.appQuits(a.processIdentifier, a.localizedName ?? "the app")) }
                                }
                            }
                        }.fixedSize()
                    } else { Button("Stop") { f.end(nil) } }
                }
                SettingsRow("Let the display turn off", detail: "The Mac keeps working behind a dark screen.") {
                    Toggle("Let the display turn off", isOn: $f.displayMaySleep).toggleStyle(.switch).onChange(of: f.displayMaySleep) { if let s = f.session { f.begin(s.end) } }
                }
                SettingsRow("Only on the power adapter") { Toggle("Only on the power adapter", isOn: $f.acOnly).toggleStyle(.switch) }
                SliderRow("Stop at battery", value: .double($f.minBattery), in: 0...80) { "\(Int($0))%" }
            }.disabled(!f.isRunning)
            SettingsGroup("Lid-closed mode", footer: "Works without an external display. Asks for your password, and always ends when this app quits. Keep the Mac out of bags while it is on: it cannot cool there.") {
                SettingsRow(f.lidMode ? "On: you can close the lid" : "Keep running with the lid closed") {
                    if f.lidBusy { ProgressView().controlSize(.small) }
                    else { Button(f.lidMode ? "Turn Off" : "Turn On…") { f.lidMode ? f.stopLid(nil) : f.startLid() } }
                }
                SliderRow("Stop at battery", value: .double($f.lidMinBattery), in: 10...90) { "\(Int($0))%" }
            }.disabled(!f.isRunning)
            SettingsGroup("Now") {
                HStack { Button("Displays Off") { PowerActions.displayOff() }; Button("Lock Screen") { PowerActions.lock() }; Button("Screen Saver") { PowerActions.screenSaver() } }
            }
        }
    }
}

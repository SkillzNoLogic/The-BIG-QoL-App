import SwiftUI
import QoLCore

enum GatekeeperStatus: Equatable { case on, off, unknown
    static func parse(_ s: String) -> Self { s.contains("assessments enabled") ? .on : s.contains("assessments disabled") ? .off : .unknown }
    var text: String { self == .on ? "On" : self == .off ? "Off" : "Unknown" } }

/// What macOS thinks of one app.
struct AppVerdict: Equatable, Sendable {
    enum Level: Sendable { case notarised, appStore, signed, unsigned, revoked, rejected }
    var level: Level, source: String, origin: String
    /// Parses `spctl -a -vv` (which writes to stderr) and `codesign --verify`.
    static func parse(spctl s: String, codesign c: String) -> AppVerdict {
        func field(_ n: String) -> String { s.split(separator: "\n").first { $0.hasPrefix(n + "=") }.map { String($0.dropFirst(n.count + 1)) } ?? "" }
        let all = (s + c).lowercased(), src = field("source"), o = field("origin")
        let l: Level = all.contains("revoked") || all.contains("malware") ? .revoked
            : all.contains("not signed at all") || s.contains("no usable signature") ? .unsigned
            : s.contains(": accepted") ? (src.contains("App Store") ? .appStore : src.contains("Notarized") || src.contains("Apple System") ? .notarised : .signed)
            : s.contains("rejected") ? (src.contains("Unnotarized") ? .signed : .rejected) : .rejected
        return AppVerdict(level: l, source: src, origin: o)
    }
    var text: String {
        switch level {
        case .notarised: "Checked by Apple (notarised). It should open without changes."
        case .appStore: "From the App Store."
        case .signed: "Signed by a known developer, but not checked by Apple."
        case .unsigned: "Not signed. Nobody vouches for who made it or whether it was changed."
        case .revoked: "Apple has withdrawn this app's certificate or flagged it as malware. Do not open it."
        case .rejected: "macOS does not trust its signature. It may have been modified since its developer signed it."
        }
    }
    var mayUnblock: Bool { level != .revoked }
    var risky: Bool { level == .unsigned || level == .rejected }
}

@MainActor final class Gatekeeper: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["gatekeeper.off-since"] }
    static let phrase = "TURN OFF"
    @Setting("gatekeeper.minutes") var minutes = 15.0
    /// Survives restarts of this app: the reminder must not be forgotten.
    @Setting("gatekeeper.off-since") var offSince: Date? = nil
    /// 0: repeat at the first reminder's interval (at least 10 minutes).
    @Setting("gatekeeper.repeat-minutes") var repeatMinutes = 0.0
    @Setting("gatekeeper.check-seconds") var checkSeconds = 60.0
    @Setting("gatekeeper.deep-check") var deepCheck = true
    @Setting("gatekeeper.show-details") var showDetails = false
    @Setting("gatekeeper.notify-change") var notifyChange = false
    @Setting("gatekeeper.notice-style") var noticeStyle = NoticeStyle.toast
    @Published private(set) var details: String?
    /// Set while this app itself is turning the check on or off, so that change is not reported as unexpected.
    private var acting = false
    @Published private(set) var status = GatekeeperStatus.unknown
    @Published var step = 0
    @Published var typed = ""
    @Published var understood = false
    @Published var message: String?
    @Published private(set) var app: AppIdentity?
    @Published private(set) var verdict: AppVerdict?
    @Published private(set) var quarantined: Bool?
    private let ticker = Ticker()
    private var lastReminder = Date.distantPast
    private lazy var window = CareWindow()

    init() { super.init(FeatureInfo(id: "gatekeeper", title: "Gatekeeper", summary: "Shows the state of macOS's check for downloaded apps, unblocks a single app, and guides you through turning the check off for a while.", icon: "shield.lefthalf.filled", category: .system, risk: .dangerous, keywords: ["unidentified developer", "anywhere", "quarantine", "damaged app", "cannot be opened"],
        limitations: "An app cannot switch Gatekeeper off by itself: macOS only reveals the “Anywhere” choice, and you confirm it in Privacy & Security. macOS may turn the check back on after a while. Removing the quarantine mark does not repair a damaged app or a broken signature.")) }
    override func start() throws { guard !Settings.isTesting else { return }; refresh(); sync() }
    func sync() { guard !Settings.isTesting else { return }; ticker.start(every: max(15, checkSeconds)) { [weak self] in self?.tick() } }
    func setCheckSeconds(_ v: Double) { checkSeconds = v; if isRunning { sync() } }
    override func stop() { ticker.stop(); step = 0; typed = ""; understood = false; app = nil; verdict = nil; details = nil; window.close() }

    func refresh() { Task { [weak self] in await self?.read() } }
    private func read() async {
        let r = await Shell.run("/usr/sbin/spctl", ["--status"], timeout: 15), s = GatekeeperStatus.parse(r.stdout + r.stderr)
        if Self.unexpectedChange(from: status, to: s, acting: acting), notifyChange {
            noticeStyle.post(id: "gatekeeper.change", title: s == .on ? "Gatekeeper is on again" : "Gatekeeper was turned off", body: s == .on ? "Downloaded apps are checked again." : "Downloaded apps open without being checked.", icon: "shield.lefthalf.filled")
        }
        status = s
        if s == .off, offSince == nil { offSince = Date() }; if s == .on { offSince = nil }
    }
    static func reminderDue(offSince: Date?, minutes: Double, last: Date, now: Date, repeatMinutes: Double = 0) -> Bool {
        guard let o = offSince else { return false }
        return now.timeIntervalSince(o) >= minutes * 60 && now.timeIntervalSince(last) >= max(repeatMinutes > 0 ? repeatMinutes : minutes, 10) * 60
    }
    /// A change between two known states that this app did not make.
    static func unexpectedChange(from old: GatekeeperStatus, to new: GatekeeperStatus, acting: Bool) -> Bool { !acting && old != .unknown && new != .unknown && old != new }
    private func tick() {
        guard offSince != nil || notifyChange else { return }
        Task { [weak self] in
            await self?.read(); guard let self, Self.reminderDue(offSince: self.offSince, minutes: self.minutes, last: self.lastReminder, now: Date(), repeatMinutes: self.repeatMinutes) else { return }
            self.lastReminder = Date()
            if confirm("Gatekeeper is still off", "Any downloaded app can open without being checked. Turn the check back on?", button: "Turn On Now", destructive: false) { self.enable() }
        }
    }
    var mayDisable: Bool { understood && typed.trimmingCharacters(in: .whitespaces) == Self.phrase }
    func disable() {
        guard isRunning, mayDisable, confirm("Last check: let any app open?", "Malware relies on people turning this off. Unblocking one app is safer.\n\nAfter your password, choose “Anywhere” under Security in the window that opens. Until you do, nothing changes.", button: "Continue") else { return }
        acting = true
        Task { [weak self] in
            defer { self?.acting = false }
            let r = await Shell.runAsAdmin([["/usr/sbin/spctl", "--global-disable"]], prompt: "BIG QoL wants to show the “Anywhere” choice in Privacy & Security.")
            guard let self else { return }
            self.typed = ""; self.understood = false
            guard r.ok else { self.message = "Not done: \(CareText.firstLine(r.stderr))"; self.step = 0; return }
            self.step = 3; openSettings(Pane.privacy)
            for _ in 0..<60 { try? await Task.sleep(for: .seconds(3)); await self.read(); if self.status == .off || !self.isRunning { break } }
            self.message = self.status == .off ? "Gatekeeper is off. You will be reminded in \(Int(self.minutes)) minutes." : "Gatekeeper is still on: “Anywhere” was not chosen."
            self.step = 0
        }
    }
    func enable() {
        acting = true
        Task { [weak self] in
            defer { self?.acting = false }
            let r = await Shell.runAsAdmin([["/usr/sbin/spctl", "--global-enable"]], prompt: "BIG QoL wants to turn Gatekeeper back on.")
            await self?.read(); guard let self else { return }
            self.message = self.status == .on ? "Gatekeeper is on." : "Could not turn it on\(r.ok ? "" : ": " + CareText.firstLine(r.stderr)). Choose “App Store & Known Developers” in Privacy & Security."
            if self.status != .on { openSettings(Pane.privacy) }
        }
    }
    static func hasQuarantine(_ path: String) -> Bool { getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 }
    func choose(_ u: URL) {
        guard let a = AppInventory.basics(u) else { message = "\(u.lastPathComponent) is not an app."; return }
        app = a; verdict = nil; quarantined = nil; message = nil; details = nil
        let args = Self.codesignArgs(u.path, deep: deepCheck)
        Task { [weak self] in
            let s = await Shell.run("/usr/sbin/spctl", ["-a", "-vv", "-t", "exec", u.path], timeout: 60), c = await Shell.run("/usr/bin/codesign", args, timeout: 120)
            guard let self, self.app == a else { return }
            self.verdict = AppVerdict.parse(spctl: s.stdout + s.stderr, codesign: c.stderr); self.quarantined = Self.hasQuarantine(u.path)
            self.details = ["spctl:", (s.stdout + s.stderr).trimmingCharacters(in: .whitespacesAndNewlines), "codesign:", c.stderr.trimmingCharacters(in: .whitespacesAndNewlines)].joined(separator: "\n")
        }
    }
    /// `--deep` also checks every helper and framework inside: thorough, but slow for big apps.
    static func codesignArgs(_ path: String, deep: Bool) -> [String] { ["--verify"] + (deep ? ["--deep"] : []) + ["--verbose=2", path] }
    func unblock() {
        guard isRunning, let a = app, let v = verdict, v.mayUnblock else { return }
        guard confirm("Unblock \(a.name)?", "\(v.text)\n\nmacOS will open it without its first-launch check. Only do this if you know where the app came from.\n\n\(a.path)", button: "Unblock This App", destructive: v.risky) else { return }
        Task { [weak self] in
            _ = await Shell.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", a.path], timeout: 60)
            guard let self else { return }
            self.quarantined = Self.hasQuarantine(a.path)
            self.message = self.quarantined == false ? "\(a.name) is unblocked." : "macOS did not allow changing \(a.name). Move it to Applications yourself, or allow App Management for this app in Privacy & Security."
        }
    }
    func openWindow() { window.show("Gatekeeper") { GatekeeperView(f: self) }; refresh() }
    override var settingsView: AnyView? { AnyView(GatekeeperView(f: self).careControls()) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "gatekeeper.open", title: "Gatekeeper Status", icon: "shield.lefthalf.filled") { [weak self] in self?.openWindow() },
        QoLCommand(id: "gatekeeper.unblock", title: "Unblock an App…", subtitle: "Removes its quarantine mark after showing who signed it", icon: "lock.open", isDestructive: true) { [weak self] in if let u = pickApplication() { self?.choose(u); self?.openWindow() } },
        QoLCommand(id: "gatekeeper.enable", title: "Turn Gatekeeper On", icon: "checkmark.shield", isDestructive: true) { [weak self] in self?.enable() }] }
}
struct GatekeeperView: View {
    @ObservedObject var f: Gatekeeper
    var body: some View {
        Group {
            MainActionCard("Gatekeeper: \(f.status.text)", detail: f.offSince.map { "Off since \($0.formatted(date: .abbreviated, time: .shortened)). Turn it back on as soon as you can." } ?? "Checks every app you download before it opens. To open one blocked app, unblock just that app below.",
                           symbol: f.status == .off ? "exclamationmark.shield.fill" : "checkmark.shield.fill", color: f.status == .off ? .red : f.status == .on ? .green : .gray) {
                Button("Refresh", systemImage: "arrow.clockwise") { f.refresh() }
                if f.status == .off { Button("Turn On Now", systemImage: "checkmark.shield") { f.enable() }.primaryAction() }
            }
            if let m = f.message { StatusStrip(m, symbol: "info.circle.fill", color: .blue).bounceOnAppear() }
        }.disabled(!f.isRunning).springAnimation(value: f.message).springAnimation(value: f.status.text)
        SettingsGroup("Unblock one app (recommended)", footer: "Every other download is still checked.") {
            HStack {
                IconTile("lock.open.fill", color: .blue, size: 26)
                Text(f.app?.name ?? "Choose an app macOS refuses to open.").foregroundStyle(f.app == nil ? .secondary : .primary)
                Spacer(); Button("Choose App…", systemImage: "app.badge.checkmark") { if let u = pickApplication() { f.choose(u) } }.glassButtonStyle(prominent: f.app == nil)
            }
            if f.app != nil {
                Group {
                    if let v = f.verdict {
                        Label(v.text, systemImage: v.level == .notarised || v.level == .appStore ? "checkmark.seal.fill" : "exclamationmark.triangle.fill").foregroundStyle(v.level == .revoked ? .red : v.risky ? .orange : .primary).bounceOnAppear()
                        if !v.origin.isEmpty { HelpText("Signed by: \(v.origin)") }
                        if f.showDetails, let d = f.details { Text(d).font(.system(.caption, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        if f.quarantined == false { HelpText("It has no quarantine mark, so there is nothing to unblock.") }
                        else if v.mayUnblock { HStack { Spacer(); Button("Unblock…", systemImage: "lock.open") { f.unblock() }.glassButtonStyle(prominent: true).tint(v.risky ? .orange : .accentColor) } }
                    } else { HStack { ProgressView().controlSize(.small); Text("Checking its signature…") } }
                }.streamIn()
            }
        }.disabled(!f.isRunning).springAnimation(value: f.verdict == nil).springAnimation(value: f.app?.path)
        if f.status != .off {
            SettingsGroup("Turn the check off for every app") {
                switch f.step {
                case 0:
                    Text("This removes a main protection against malware from your whole Mac. You almost never need it.").fixedSize(horizontal: false, vertical: true)
                    Button("I Still Want To…") { f.step = 1 }.streamIn()
                case 1:
                    Label("With Gatekeeper off, a malicious download opens without any warning. It could read your files, passwords and messages.", systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    SliderRow("Remind me to turn it on after", value: $f.minutes, in: 5...120) { "\(Int($0)) min" }
                    Toggle("I understand, and I take responsibility for what I open", isOn: $f.understood)
                    HStack { Button("Cancel") { f.step = 0; f.understood = false }; Button("Next") { f.step = 2 }.disabled(!f.understood) }
                case 2:
                    Text("Type \(Gatekeeper.phrase) to continue.")
                    TextField("Type \(Gatekeeper.phrase)", text: $f.typed).textFieldStyle(.roundedBorder).frame(width: 220)
                    HStack { Button("Cancel") { f.step = 0; f.typed = ""; f.understood = false }; Button("Turn Off…", role: .destructive) { f.disable() }.disabled(!f.mayDisable) }
                default:
                    HStack { ProgressView().controlSize(.small); Text("In Privacy & Security, scroll to Security and choose “Anywhere” next to “Allow applications from”. Waiting…").fixedSize(horizontal: false, vertical: true) }
                    Button("Open Privacy & Security") { openSettings(Pane.privacy) }
                }
            }.disabled(!f.isRunning).springAnimation(value: f.step)
        }
        SettingsGroup("Advanced", footer: "While Gatekeeper is off you are always reminded; these only change how often and how you are told.") {
            SliderRow("Check the status every", value: Binding(get: { f.checkSeconds }, set: { f.setCheckSeconds(($0 / 15).rounded() * 15) }), in: 15...600) { $0 < 60 ? "\(Int($0)) s" : "\(Int($0 / 60)) min\(Int($0) % 60 == 0 ? "" : " \(Int($0) % 60) s")" }
            SliderRow("Repeat the reminder every", value: Binding(get: { f.repeatMinutes }, set: { f.repeatMinutes = $0 < 10 ? 0 : $0.rounded() }), in: 0...240) { $0 < 10 ? "as first" : "\(Int($0)) min" }
            SettingsRow("Tell me when Gatekeeper changes by itself", detail: "For example when macOS turns it back on, or another app turns it off.") { Toggle("Tell me when Gatekeeper changes by itself", isOn: $f.notifyChange).toggleStyle(.switch) }
            if f.notifyChange { SettingsRow("Show as") { GlassTabs(selection: $f.noticeStyle, items: NoticeStyle.allCases.map { ($0, $0.rawValue, nil) }) }.streamIn() }
            SettingsRow("Check everything inside an app", detail: "Verifies every helper and framework too. Slower for big apps.") { Toggle("Check everything inside an app", isOn: $f.deepCheck).toggleStyle(.switch) }
            SettingsRow("Show the full check results", detail: "What spctl and codesign reported, for the app you chose.") { Toggle("Show the full check results", isOn: $f.showDetails).toggleStyle(.switch) }
        }
    }
}

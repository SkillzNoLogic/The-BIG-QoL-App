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
    static let phrase = "TURN OFF"
    @Setting("gatekeeper.minutes") var minutes = 15.0
    /// Survives restarts of this app: the reminder must not be forgotten.
    @Setting("gatekeeper.off-since") var offSince: Date? = nil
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
    override func start() throws { guard !Settings.isTesting else { return }; refresh(); ticker.start(every: 60) { [weak self] in self?.tick() } }
    override func stop() { ticker.stop(); step = 0; typed = ""; understood = false; app = nil; verdict = nil; window.close() }

    func refresh() { Task { [weak self] in await self?.read() } }
    private func read() async {
        let r = await Shell.run("/usr/sbin/spctl", ["--status"], timeout: 15), s = GatekeeperStatus.parse(r.stdout + r.stderr)
        status = s
        if s == .off, offSince == nil { offSince = Date() }; if s == .on { offSince = nil }
    }
    static func reminderDue(offSince: Date?, minutes: Double, last: Date, now: Date) -> Bool { guard let o = offSince else { return false }; return now.timeIntervalSince(o) >= minutes * 60 && now.timeIntervalSince(last) >= max(minutes, 10) * 60 }
    private func tick() {
        guard offSince != nil else { return }
        Task { [weak self] in
            await self?.read(); guard let self, Self.reminderDue(offSince: self.offSince, minutes: self.minutes, last: self.lastReminder, now: Date()) else { return }
            self.lastReminder = Date()
            if confirm("Gatekeeper is still off", "Any downloaded app can open without being checked. Turn the check back on?", button: "Turn On Now", destructive: false) { self.enable() }
        }
    }
    var mayDisable: Bool { understood && typed.trimmingCharacters(in: .whitespaces) == Self.phrase }
    func disable() {
        guard isRunning, mayDisable, confirm("Last check: let any app open?", "Malware relies on people turning this off. Unblocking one app is safer.\n\nAfter your password, choose “Anywhere” under Security in the window that opens. Until you do, nothing changes.", button: "Continue") else { return }
        Task { [weak self] in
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
        Task { [weak self] in
            let r = await Shell.runAsAdmin([["/usr/sbin/spctl", "--global-enable"]], prompt: "BIG QoL wants to turn Gatekeeper back on.")
            await self?.read(); guard let self else { return }
            self.message = self.status == .on ? "Gatekeeper is on." : "Could not turn it on\(r.ok ? "" : ": " + CareText.firstLine(r.stderr)). Choose “App Store & Known Developers” in Privacy & Security."
            if self.status != .on { openSettings(Pane.privacy) }
        }
    }
    static func hasQuarantine(_ path: String) -> Bool { getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 }
    func choose(_ u: URL) {
        guard let a = AppInventory.basics(u) else { message = "\(u.lastPathComponent) is not an app."; return }
        app = a; verdict = nil; quarantined = nil; message = nil
        Task { [weak self] in
            let s = await Shell.run("/usr/sbin/spctl", ["-a", "-vv", "-t", "exec", u.path], timeout: 60), c = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--verbose=2", u.path], timeout: 120)
            guard let self, self.app == a else { return }
            self.verdict = AppVerdict.parse(spctl: s.stdout + s.stderr, codesign: c.stderr); self.quarantined = Self.hasQuarantine(u.path)
        }
    }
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
    override var settingsView: AnyView? { AnyView(GatekeeperView(f: self)) }
    override var commands: [QoLCommand] { [
        QoLCommand(id: "gatekeeper.open", title: "Gatekeeper Status", icon: "shield.lefthalf.filled") { [weak self] in self?.openWindow() },
        QoLCommand(id: "gatekeeper.unblock", title: "Unblock an App…", subtitle: "Removes its quarantine mark after showing who signed it", icon: "lock.open", isDestructive: true) { [weak self] in if let u = pickApplication() { self?.choose(u); self?.openWindow() } },
        QoLCommand(id: "gatekeeper.enable", title: "Turn Gatekeeper On", icon: "checkmark.shield", isDestructive: true) { [weak self] in self?.enable() }] }
}
struct GatekeeperView: View {
    @ObservedObject var f: Gatekeeper
    var body: some View {
        SettingsGroup("Status") {
            HStack {
                Image(systemName: f.status == .off ? "exclamationmark.shield.fill" : "checkmark.shield.fill").font(.title2).foregroundStyle(f.status == .off ? .red : f.status == .on ? .green : .secondary).accessibilityHidden(true)
                VStack(alignment: .leading) { Text("Gatekeeper: \(f.status.text)").bold(); if let o = f.offSince { Text("Off since \(o.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary) } }
                Spacer(); Button("Refresh") { f.refresh() }; if f.status == .off { Button("Turn On Now") { f.enable() }.buttonStyle(.borderedProminent) }
            }
            if let m = f.message { Label(m, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true) }
        }.disabled(!f.isRunning)
        SettingsGroup("Unblock one app (recommended)", footer: "Every other download is still checked.") {
            HStack { Text(f.app?.name ?? "Choose an app macOS refuses to open."); Spacer(); Button("Choose App…") { if let u = pickApplication() { f.choose(u) } } }
            if f.app != nil {
                if let v = f.verdict {
                    Label(v.text, systemImage: v.level == .notarised || v.level == .appStore ? "checkmark.seal" : "exclamationmark.triangle").foregroundStyle(v.level == .revoked ? .red : v.risky ? .orange : .primary)
                    if !v.origin.isEmpty { Text("Signed by: \(v.origin)").font(.caption).foregroundStyle(.secondary) }
                    if f.quarantined == false { Text("It has no quarantine mark, so there is nothing to unblock.").foregroundStyle(.secondary) }
                    else if v.mayUnblock { Button("Unblock…") { f.unblock() } }
                } else { HStack { ProgressView().controlSize(.small); Text("Checking its signature…") } }
            }
        }.disabled(!f.isRunning)
        if f.status != .off {
            SettingsGroup("Turn the check off for every app") {
                switch f.step {
                case 0:
                    Text("This removes a main protection against malware from your whole Mac. You almost never need it.").fixedSize(horizontal: false, vertical: true)
                    Button("I Still Want To…") { f.step = 1 }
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
            }.disabled(!f.isRunning)
        }
    }
}

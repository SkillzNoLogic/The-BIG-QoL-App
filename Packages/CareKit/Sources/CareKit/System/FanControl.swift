import SwiftUI
import Charts
import AppKit
import QoLCore
import FanHelperCore

/// Fan readings, plus optional control through a small root helper (see qol-fan-helper/main.swift).
/// Off by default. Reading needs nothing. Control needs the helper, installed after a click and an admin password,
/// and a separate warning each time the user leaves Automatic.
@MainActor final class FanMonitor: Feature {
    enum Mode: String, Codable, CaseIterable, Identifiable { case automatic = "Automatic", manual = "Manual", curve = "Curve"; var id: String { rawValue } }
    enum Sensor: String, Codable, CaseIterable, Identifiable {
        case hottest = "Hottest chip sensor", cpu = "Processor (hottest)", gpu = "Graphics (hottest)"
        var id: String { rawValue }
        var prefixes: [String] { switch self { case .hottest: ["Tp", "Te", "Tg"]; case .cpu: ["Tp", "Te"]; case .gpu: ["Tg"] } }
    }
    enum HelperState: Equatable { case notBundled, notInstalled, installed, connected, outdated(Int) }

    @Setting("fan-control.mode") private var storedMode: Mode = .automatic
    @Setting("fan-control.manual-rpm") var manualRPM: [Double] = []
    @Setting("fan-control.curve") var curve: [CurvePoint] = FanCurve.defaults
    @Setting("fan-control.sensor") var sensor: Sensor = .hottest
    @Setting("fan-control.hysteresis") var hysteresis = 3.0
    @Setting("fan-control.ramp-down") var rampDown = 300.0
    @Setting("fan-control.safety-limit") var safetyLimit = 95.0
    @Setting("fan-control.ramp-up") var rampUp = 900.0
    /// Seconds between readings while macOS controls the fans. Control itself always runs every second.
    @Setting("fan-control.read-interval") var readInterval = 3.0
    @Setting("fan-control.resume-curve") var resumeCurve = true
    @Setting("fan-control.show-temperatures") var showTemperatures = true
    @Setting("fan-control.rpm-step") var rpmStep = 50.0

    @Published private(set) var fans: [SMC.Fan] = []
    @Published private(set) var temperatures: [(String, Double)] = []
    @Published private(set) var hottest: Double?
    @Published private(set) var sensorTemp: Double?
    /// What the user chose. `controlling` says whether the helper is actually carrying it out.
    @Published private(set) var mode: Mode = .automatic
    @Published private(set) var controlling = false
    @Published private(set) var helper: HelperState = .notInstalled
    @Published private(set) var targets: [Int: Double] = [:]
    @Published private(set) var note: String?
    @Published private(set) var busy: String?

    private let ticker = Ticker(), client = FanHelperClient()
    private var smc: SMC?, map: TemperatureMap?, chipKeys: [String] = [], reading = false
    private var controllers: [Int: CurveController] = [:], sent: [Int: (rpm: Double, at: Double)] = [:]
    private var inFlight = false, connecting = false, sleeping = false, lastStep: Double?
    private var observers: [NSObjectProtocol] = []

    init() { super.init(FeatureInfo(id: "fan-control", title: "Fan Control", summary: "Shows fan speeds and temperatures. Optionally sets fan speeds yourself: a fixed speed or a temperature curve, through a small helper.", icon: "fan", category: .system, risk: .caution, maturity: .beta, keywords: ["fan speed", "cooling", "temperature", "rpm", "fan curve", "macs fan control"],
        limitations: "Reading needs nothing. Control needs a helper that runs with administrator rights, installed only when you click Install. It uses undocumented SMC keys (F0Md, F0Tg); Apple does not support this, macOS may take the fans back, and an update can stop it working. Fans always return to automatic when you choose Automatic, turn this off, quit, the app hangs or crashes, the Mac sleeps, or a chip gets too hot.")) }

    var isControlMode: Bool { mode != .automatic }
    /// The mode on start: only a curve may resume, only with the helper, and only if the user allows it.
    static func startMode(stored: Mode, helperInstalled: Bool, resumeCurve: Bool) -> Mode { stored == .curve && helperInstalled && resumeCurve ? .curve : .automatic }
    static func interval(control: Bool, reading: Double) -> TimeInterval { control ? 1 : min(30, max(1, reading)) }
    static func snap(_ rpm: Double, step: Double) -> Double { let s = max(1, step); return (rpm / s).rounded() * s }
    func setReadInterval(_ v: Double) { readInterval = v; schedule() }
    static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    override func start() throws {
        guard let s = SMC() else { throw FeatureError("This Mac's sensors cannot be read.") }
        guard (s.value("FNum") ?? 0) > 0 else { throw FeatureError("This Mac has no fans, or does not report them.") }
        smc = s; refreshHelper()
        // A fixed speed is never resumed by itself; a curve follows temperature, so it is.
        mode = Self.startMode(stored: storedMode, helperInstalled: helper == .installed, resumeCurve: resumeCurve)
        tick(); schedule()
        if !Settings.isTesting {
            let c = NSWorkspace.shared.notificationCenter
            observers = [c.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.willSleep() } },
                         c.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.didWake() } }]
        }
    }
    override func stop() {
        // Hanging up is enough: the helper returns every fan to automatic when the connection closes. Never blocks.
        client.hangUp(); controlling = false; mode = .automatic; resetControl()
        // The wake observer goes away below, so a stop during sleep must not leave control blocked for the next start.
        sleeping = false
        ticker.stop(); observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver); observers = []
        smc = nil; map = nil; chipKeys = []; fans = []; temperatures = []; hottest = nil; sensorTemp = nil; busy = nil
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "fan-control.automatic", title: "Fans: Automatic", subtitle: "Give the fans back to macOS", icon: "fan", keywords: ["fan", "auto"]) { [weak self] in self?.setMode(.automatic) }]
    }
    override var settingsView: AnyView? { AnyView(FanView(f: self).careControls()) }

    private func schedule() { if smc != nil, !Settings.isTesting { ticker.start(every: Self.interval(control: isControlMode, reading: readInterval)) { [weak self] in self?.tick() } } }
    private func resetControl() { controllers = [:]; sent = [:]; targets = [:]; lastStep = nil }

    // MARK: Reading

    private func tick() {
        guard let smc, !reading else { return }; reading = true
        let m = map, keys = chipKeys, prefixes = sensor.prefixes
        Task { [weak self] in
            let r = await Task.detached { () -> (TemperatureMap, [String], [SMC.Fan], [(String, Double)], Double?, Double?) in
                var m = m, keys = keys
                if m == nil { let all = smc.keys(); m = TemperatureMap(keys: all); keys = all.filter(ChipSensors.isCandidate) }
                let chips = keys.compactMap { k in smc.value(k).map { (k, $0) } }
                let groups = m!.groups(smc.value)
                return (m!, keys, smc.fans(), groups, ChipSensors.hottest(chips), ChipSensors.hottest(chips, prefixes: prefixes))
            }.value
            guard let self else { return }; self.reading = false; guard self.smc != nil else { return }
            self.map = r.0; self.chipKeys = r.1; self.fans = r.2; self.temperatures = r.3; self.hottest = r.4; self.sensorTemp = r.5
            self.control()
        }
    }

    // MARK: Control

    /// The user's choice. Leaving Automatic needs the helper and an explicit acknowledgement of the risk.
    func setMode(_ m: Mode) {
        guard m != mode else { return }
        if m == .automatic { giveBack(nil); return }
        guard isRunning else { return }
        guard helper == .installed || helper == .connected else { note = "Install the helper first."; return }
        if mode == .automatic {
            guard confirm("Control the fans yourself?", Self.warning(limit: safetyLimit), button: "I Understand, Continue") else { return }
        }
        mode = m; storedMode = m; note = nil; resetControl(); schedule()
        if m == .manual, manualRPM.count < fans.count { manualRPM = fans.map { max($0.min, $0.rpm) } }
        tick()
    }
    static func warning(limit: Double) -> String {
        "BIG QoL will set fan speeds through its helper, which runs with full administrator rights.\n\n" +
        "Fans that run too slowly let the Mac get hot. macOS then slows the chip down, and sustained heat can shorten the life of the battery and other parts. Apple does not document or support fan control on Apple silicon; a macOS update can change or block it.\n\n" +
        "The fans go back to automatic when you choose Automatic, turn this feature off, quit, the app stops responding for \(Int(FanHelper.watchdog)) seconds or crashes, the Mac sleeps, or a chip reaches \(Int(limit)) °C (the helper enforces \(Int(FanHelper.hardLimit)) °C on its own). Use at your own risk."
    }

    /// Return the fans to macOS. `reason` is shown when it was not the user's choice.
    private func giveBack(_ reason: String?) {
        let was = controlling
        mode = .automatic; storedMode = .automatic; controlling = false; resetControl(); schedule()
        if let reason { note = "Fans returned to automatic: \(reason.hasSuffix(".") ? String(reason.dropLast()) : reason)."; Toast.show(note!, icon: "fan") }
        if was || client.isConnected { let c = client; Task { _ = await c.send(.bye, timeout: 1); c.hangUp() } }
    }

    private func control() {
        guard isControlMode, !sleeping, !inFlight, !connecting else { return }
        if let r = FanSafety.revertReason(hottest: hottest, limit: safetyLimit) { giveBack(r); return }
        guard controlling else { connect(); return }
        let now = Self.now(), dt = min(5, now - (lastStep ?? now)); lastStep = now
        var cmds: [FanCommand] = []
        for f in fans {
            let l = FanLimits(min: f.min, max: f.max); guard l.isSane else { continue }
            let target: Double
            switch mode {
            case .automatic: return
            case .manual: target = l.clamp(manualRPM.indices.contains(f.id) ? manualRPM[f.id] : l.min)
            case .curve:
                guard let t = sensorTemp else { giveBack("the curve's sensor cannot be read"); return }
                var c = controllers[f.id] ?? CurveController(); c.hysteresis = hysteresis; c.rampDown = rampDown; c.rampUp = rampUp
                target = c.update(temp: t, curve: curve, limits: l, dt: dt, current: f.rpm); controllers[f.id] = c
            }
            let rpm = target.rounded(); targets[f.id] = rpm
            if FanSafety.shouldSend(new: rpm, last: sent[f.id]?.rpm, lastAt: sent[f.id]?.at ?? 0, now: now) { cmds.append(.set(fan: f.id, rpm: Int(rpm))); sent[f.id] = (rpm, now) }
        }
        send(cmds.isEmpty ? [.ping] : cmds)
    }

    private func connect() {
        connecting = true
        Task { [weak self, client] in
            let r = await client.send(.info)
            guard let self else { return }; self.connecting = false
            guard self.isControlMode, self.isRunning else { client.hangUp(); return }
            switch r.reply {
            case .failure(let e): self.refreshHelper(); self.giveBack(e.message)
            case .success(let line):
                guard let i = FanHelperInfo.parse(line) else { self.giveBack("the helper answered “\(line)”"); return }
                guard i.version == FanHelper.version else { self.helper = .outdated(i.version); self.giveBack("the installed helper is a different version; reinstall it"); return }
                guard i.fans.count == self.fans.count else { self.giveBack("the helper sees \(i.fans.count) fans, this app \(self.fans.count)"); return }
                self.controlling = true; self.helper = .connected; self.control()
            }
        }
    }

    private func send(_ cmds: [FanCommand]) {
        inFlight = true
        Task { [weak self, client] in
            var problem: String?, slipped: [Int] = [], events: [String] = []
            for c in cmds {
                let r = await client.send(c); events += r.events
                switch r.reply {
                case .failure(let e): problem = e.message
                case .success(let s) where s.hasPrefix("ERR"): problem = "the helper refused “\(c.line)”: \(s.dropFirst(4))"
                case .success(let s): if s == "OK not-held", case let .set(f, _) = c { slipped.append(f) }
                }
                if problem != nil { break }
            }
            guard let self else { return }; self.inFlight = false
            guard self.controlling else { return }
            if let e = events.first { self.giveBack("the helper reverted (\(e))"); return }
            if let problem { self.giveBack(problem); return }
            self.note = slipped.isEmpty ? nil : "macOS still reports fan \(slipped.map { String($0 + 1) }.joined(separator: ", ")) as automatic: this Mac may not accept manual fan speeds."
        }
    }

    private func willSleep() { guard isControlMode, controlling else { return }; sleeping = true; controlling = false; resetControl(); let c = client; Task { _ = await c.send(.autoAll, timeout: 1); c.hangUp() } }
    private func didWake() {
        guard sleeping else { return }
        // Let macOS settle first; then the next tick reconnects and resumes the chosen mode.
        Task { [weak self] in try? await Task.sleep(for: .seconds(10)); self?.sleeping = false }
    }

    // MARK: Helper install

    static func bundledHelper() -> String? {
        let n = "qol-fan-helper"
        return [Bundle.main.url(forAuxiliaryExecutable: n), Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(n)]
            .compactMap { $0?.path }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    func refreshHelper() {
        if controlling { helper = .connected; return }
        if case .outdated = helper, FanHelperClient.isInstalled { return }
        helper = FanHelperClient.isInstalled ? .installed : Self.bundledHelper() == nil ? .notBundled : .notInstalled
    }
    static func installCommands(source: String, uid: uid_t) -> [[String]] {
        [["/bin/mkdir", "-p", "/Library/PrivilegedHelperTools"],
         ["/usr/bin/install", "-o", "root", "-g", "wheel", "-m", "0755", source, FanHelper.binaryPath],
         [FanHelper.binaryPath, "--install", String(uid)]]
    }

    func installHelper() {
        guard busy == nil, let src = Self.bundledHelper() else { refreshHelper(); return }
        guard confirm("Install the fan helper?", "This copies a small program to\n\(FanHelper.binaryPath)\nand registers it with launchd as\n\(FanHelper.plistPath)\n\nIt runs as root, starts when BIG QoL connects and exits when idle. It accepts only these requests, and only from your user account: set one fan's target speed within that fan's own limits, return fans to automatic. At startup, on disconnect, without a heartbeat for \(Int(FanHelper.watchdog)) s or at \(Int(FanHelper.hardLimit)) °C it returns every fan to automatic.\n\nmacOS asks for an administrator password. Remove it any time with Uninstall Helper.", button: "Install", destructive: false) else { return }
        busy = "Installing the helper…"; note = nil
        Task { [weak self] in
            let v = await Shell.run(src, ["--version"], timeout: 10)
            guard Int(v.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) == FanHelper.version else { self?.busy = nil; self?.note = "The bundled helper did not report version \(FanHelper.version)."; return }
            let r = await Shell.runAsAdmin(Self.installCommands(source: src, uid: getuid()), prompt: "BIG QoL wants to install its fan helper.")
            guard let self else { return }; self.busy = nil
            if !r.ok { self.note = "Not installed: \(CareText.firstLine(r.stderr))" }
            self.helper = .notInstalled; self.refreshHelper()
        }
    }
    func uninstallHelper() {
        guard busy == nil, FileManager.default.fileExists(atPath: FanHelper.binaryPath) else { note = FanHelperClient.isInstalled ? nil : "The helper is not installed."; return }
        guard confirm("Uninstall the fan helper?", "The fans return to automatic, then these are removed:\n\(FanHelper.plistPath)\n\(FanHelper.binaryPath)\n\nmacOS asks for an administrator password.", button: "Uninstall") else { return }
        giveBack(nil); busy = "Removing the helper…"
        Task { [weak self] in
            let r = await Shell.runAsAdmin([[FanHelper.binaryPath, "--uninstall"]], prompt: "BIG QoL wants to remove its fan helper.")
            guard let self else { return }; self.busy = nil
            self.note = r.ok ? "Helper removed." : "Not removed: \(CareText.firstLine(r.stderr))"
            self.helper = .notInstalled; self.refreshHelper()
        }
    }

    // MARK: Curve editing (keeps the curve valid)

    func setCurve(_ p: [CurvePoint]) { curve = FanCurve.normalized(p).isEmpty ? FanCurve.defaults : FanCurve.normalized(p) }
    func setManual(_ fan: Int, _ rpm: Double) {
        var m = manualRPM; while m.count <= fan { m.append(fans.first { $0.id == m.count }?.min ?? 0) }
        m[fan] = rpm; manualRPM = m
    }
}

struct FanView: View {
    @ObservedObject var f: FanMonitor
    var body: some View {
        SettingsGroup("Fans") {
            if f.fans.isEmpty {
                if f.isRunning { StatusStrip("Reading the fans…", busy: true) }
                else { EmptyStateView("Nothing measured yet", message: "Turn the feature on to see fan speeds and temperatures.", symbol: "fan") }
            }
            ForEach(f.fans) { n in
                SettingsRow("Fan \(n.id + 1)", detail: "\(Int(n.min))–\(Int(n.max)) rpm · " + (f.controlling ? f.targets[n.id].map { "target \(Int($0)) rpm" } ?? "BIG QoL" : n.manual ? "set by another app" : "automatic")) {
                    HStack { LevelBar(value: n.fraction, color: n.fraction > 0.75 ? .orange : .teal).frame(width: 140); Text("\(Int(n.rpm)) rpm").monospacedDigit().numericTransition().frame(width: 80, alignment: .trailing) }
                        .springAnimation(value: Int(n.rpm))
                }.streamIn()
            }
        }
        if f.showTemperatures, !f.temperatures.isEmpty {
            SettingsGroup("Temperatures", footer: "Averages of several undocumented sensors. “Hottest chip” is the highest single processor or graphics sensor; fan control and its safety limit use it.") {
                ForEach(f.temperatures, id: \.0) { t in SettingsRow(t.0) { Text("\(Int(t.1.rounded())) °C").monospacedDigit().numericTransition().springAnimation(value: Int(t.1.rounded())) } }
                if let h = f.hottest { SettingsRow("Hottest chip") { Text("\(Int(h.rounded())) °C").monospacedDigit().numericTransition().springAnimation(value: Int(h.rounded())) } }
            }
        }
        if f.isRunning { FanControlView(f: f) }
        SettingsGroup("Display", footer: "Reading less often costs a little less energy. While BIG QoL controls the fans it reads every second regardless.") {
            SettingsRow("Show temperatures") { Toggle("Show temperatures", isOn: $f.showTemperatures).toggleStyle(.switch) }
            SliderRow("Read sensors every", value: Binding(get: { f.readInterval }, set: { f.setReadInterval($0.rounded()) }), in: 1...30) { "\(Int($0)) s" }
        }
    }
}

struct FanControlView: View {
    @ObservedObject var f: FanMonitor
    var body: some View {
        SettingsGroup("Fan control (beta)") {
            Label {
                Text("Setting fan speeds yourself can let the Mac overheat. It uses undocumented hardware keys that Apple does not support, needs a helper with administrator rights, and is at your own risk. The fans return to automatic on Automatic, off, quit, a hang or crash, sleep, or at \(Int(f.safetyLimit)) °C.").fixedSize(horizontal: false, vertical: true)
            } icon: { IconTile("exclamationmark.triangle.fill", color: .orange, size: 24) }
            .font(.callout).padding(12).glassCard(radius: GlassStyle.control + 2, tint: .orange.opacity(0.25))
            helperRow
            SettingsRow("Mode", detail: f.controlling ? "BIG QoL is controlling the fans." : f.isControlMode ? "Connecting…" : "macOS controls the fans.") {
                GlassTabs(selection: Binding(get: { f.mode }, set: { f.setMode($0) }), items: FanMonitor.Mode.allCases.map { ($0, $0.rawValue, nil) }).fixedSize()
                    .disabled(f.helper != .installed && f.helper != .connected && f.mode == .automatic)
            }
            if let n = f.note { StatusStrip(n, symbol: "exclamationmark.triangle.fill", color: .orange).streamIn() }
            if let b = f.busy { StatusStrip(b, busy: true) }
        }
        .springAnimation(value: f.busy).springAnimation(value: f.note)
        Group {
            if f.mode == .manual { manual.streamIn() }
            if f.mode == .curve || f.mode == .automatic && f.helper != .notBundled { curveEditor.streamIn() }
        }.springAnimation(value: f.mode)
        SettingsGroup("Safety", footer: "Above this the fans go back to automatic and stay there until you choose a mode again. The helper also does this by itself at \(Int(FanHelper.hardLimit)) °C, and when it hears nothing from the app for \(Int(FanHelper.watchdog)) seconds.") {
            SliderRow("Give back to macOS at", value: bind(f, \.safetyLimit), in: 70...98, format: { "\(Int($0)) °C" })
            SettingsRow("Resume a curve when the app starts", detail: "Off: the fans always start in Automatic, and you choose Curve again yourself. A fixed speed is never resumed.") { Toggle("Resume a curve when the app starts", isOn: bind(f, \.resumeCurve)).toggleStyle(.switch) }
        }
    }
    @ViewBuilder var helperRow: some View {
        switch f.helper {
        case .notBundled: SettingsRow("Helper", detail: "This build does not include qol-fan-helper, so only reading is possible.") { EmptyView() }
        case .notInstalled: SettingsRow("Helper", detail: "Not installed. Needed to set fan speeds.") { Button("Install Helper…") { f.installHelper() }.primaryAction().disabled(f.busy != nil) }
        case .outdated(let v): SettingsRow("Helper", detail: "Installed version \(v) does not match this app.") { HStack { Button("Reinstall…") { f.installHelper() }; Button("Uninstall Helper…") { f.uninstallHelper() } }.disabled(f.busy != nil) }
        case .installed, .connected: SettingsRow("Helper", detail: "Installed at \(FanHelper.binaryPath)") { Button("Uninstall Helper…") { f.uninstallHelper() }.disabled(f.busy != nil) }
        }
    }
    var manual: some View {
        SettingsGroup("Fixed speed", footer: "Each fan stays between its own minimum and maximum, as the hardware reports them. A fixed speed is not resumed after a restart of the app.") {
            SettingsRow("Slider steps") { Picker("Slider steps", selection: bind(f, \.rpmStep)) { ForEach([10.0, 50, 100, 250, 500], id: \.self) { Text("\(Int($0)) rpm").tag($0) } }.fixedSize() }
            ForEach(f.fans) { n in
                SliderRow("Fan \(n.id + 1)", value: Binding(get: { f.manualRPM.indices.contains(n.id) ? max(n.min, min(n.max, f.manualRPM[n.id])) : n.min }, set: { f.setManual(n.id, FanMonitor.snap($0, step: f.rpmStep)) }), in: n.min...max(n.min + 1, n.max), format: { "\(Int($0))" })
            }
        }
    }
    var curveEditor: some View {
        SettingsGroup("Curve", footer: "Fan speed follows the chosen temperature between the points, and never drops when the temperature rises. Falling temperatures count only after a drop of the hysteresis; slowing down is limited to the ramp. Speeds outside a fan's limits are clamped.") {
            SettingsRow("Sensor", detail: f.sensorTemp.map { "now \(Int($0.rounded())) °C" }) { Picker("Sensor", selection: bind(f, \.sensor)) { ForEach(FanMonitor.Sensor.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
            CurveChart(points: FanCurve.normalized(f.curve), now: f.sensorTemp, range: (f.fans.map(\.min).min() ?? 0)...(f.fans.map(\.max).max() ?? 7000)).frame(height: 170).padding(12).glassCard(radius: GlassStyle.control + 2)
            ForEach(Array(f.curve.enumerated()), id: \.offset) { i, p in
                HStack {
                    ValueStepper("\(Int(p.temp)) °C", value: Binding(get: { p.temp }, set: { var c = f.curve; c[i].temp = $0; f.setCurve(c) }), in: 30...100).fixedSize()
                    ValueStepper("\(Int(p.rpm)) rpm", value: Binding(get: { p.rpm }, set: { var c = f.curve; c[i].rpm = $0; f.setCurve(c) }), in: 0...10_000, step: 100).fixedSize()
                    Spacer()
                    RemoveButton("point at \(Int(p.temp)) °C") { var c = f.curve; c.remove(at: i); Motion.animate { f.setCurve(c) } }.disabled(f.curve.count <= 2).opacity(f.curve.count <= 2 ? 0.4 : 1)
                }
            }
            HStack {
                Button("Add Point", systemImage: "plus") { var c = f.curve; let l = c.last ?? CurvePoint(temp: 60, rpm: 3000); c.append(CurvePoint(temp: min(100, l.temp + 5), rpm: l.rpm)); Motion.animate { f.setCurve(c) } }.disabled(f.curve.count >= FanCurve.maxPoints)
                Button("Reset", systemImage: "arrow.uturn.backward") { Motion.animate { f.setCurve(FanCurve.defaults) } }
            }
            SliderRow("Hysteresis", value: bind(f, \.hysteresis), in: 0...10, format: { "\(Int($0)) °C" })
            SliderRow("Slow down by at most", value: bind(f, \.rampDown), in: 50...1000, format: { "\(Int($0))/s" })
            SliderRow("Speed up by at most", value: Binding(get: { f.rampUp }, set: { f.rampUp = ($0 / 50).rounded() * 50 }), in: 100...3000, format: { "\(Int($0))/s" })
        }
    }
}

/// The curve as a Swift Charts line over a soft area, with the current temperature marked.
struct CurveChart: View {
    let points: [CurvePoint], now: Double?, range: ClosedRange<Double>
    @Environment(\.accessibilityReduceMotion) private var reduce
    private static let t0 = 30.0, t1 = 100.0
    var body: some View {
        let r0 = range.lowerBound, r1 = max(range.upperBound, r0 + 1)
        let line: [CurvePoint] = points.isEmpty ? [] : [CurvePoint(temp: Self.t0, rpm: points[0].rpm)] + points + [CurvePoint(temp: Self.t1, rpm: points[points.count - 1].rpm)]
        Chart {
            ForEach(Array(line.enumerated()), id: \.offset) { _, p in
                AreaMark(x: .value("Temperature", p.temp), yStart: .value("Speed", r0), yEnd: .value("Speed", min(r1, max(r0, p.rpm))))
                    .foregroundStyle(LinearGradient(colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.03)], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Temperature", p.temp), y: .value("Speed", min(r1, max(r0, p.rpm))))
                    .foregroundStyle(Color.accentColor).lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            }
            ForEach(Array(points.enumerated()), id: \.offset) { _, p in
                PointMark(x: .value("Temperature", min(Self.t1, max(Self.t0, p.temp))), y: .value("Speed", min(r1, max(r0, p.rpm))))
                    .symbolSize(36).foregroundStyle(Color.accentColor)
            }
            if let n = now, let r = FanCurve.rpm(points, at: n) {
                let x = min(Self.t1, max(Self.t0, n))
                RuleMark(x: .value("Now", x)).foregroundStyle(.orange.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                PointMark(x: .value("Now", x), y: .value("Speed", min(r1, max(r0, r))))
                    .symbolSize(70).foregroundStyle(.orange)
            }
        }
        .chartXScale(domain: Self.t0...Self.t1).chartYScale(domain: r0...r1)
        .chartXAxis { AxisMarks(values: [30, 40, 50, 60, 70, 80, 90]) { v in AxisGridLine(); AxisValueLabel { if let t = v.as(Double.self) { Text("\(Int(t))°") } } } }
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in AxisGridLine(); AxisValueLabel { if let r = v.as(Double.self) { Text("\(Int(r))") } } } }
        .animation(reduce ? nil : Motion.spring, value: points)
        .animation(reduce ? nil : .easeOut(duration: 0.35), value: now)
        .accessibilityLabel("Fan curve")
    }
}

import AppKit
import SwiftUI
import MetalKit
import QoLCore

// MARK: - Text clarity

enum TextClarityLogic {
    static func ppi(pixels: CGSize, millimeters: CGSize) -> Double? {
        guard millimeters.width > 10 else { return nil }
        return Double(pixels.width) / (Double(millimeters.width) / 25.4)
    }
    static func advice(scale: CGFloat, ppi: Double?, pixels: CGSize, native: CGSize) -> String {
        if scale < 2 {
            if let p = ppi, p < 115 { return "Runs at 1× with \(Int(p)) pixels per inch. Medium or strong smoothing usually helps; a virtual HiDPI mode (Display Modes) is the bigger step." }
            return "Runs at 1× although it has plenty of pixels. Pick a HiDPI mode in Display Modes for much sharper text."
        }
        if pixels.width > native.width + 1 { return "HiDPI, scaled down from \(Int(pixels.width)) to \(Int(native.width)) pixels. The size at exactly half the native resolution is the sharpest." }
        return "HiDPI at native pixels: as sharp as this display gets."
    }
}

final class TextClarityFeature: Feature {
    enum Level: Int, CaseIterable, Codable { case off = 0, light, medium, strong
        var title: String { ["Off", "Light", "Medium", "Strong"][rawValue] } }
    @Setting("text-clarity.level") var level = Level.medium
    @Setting("text-clarity.differentExternal") var differentWithExternal = false
    @Setting("text-clarity.externalLevel") var externalLevel = Level.strong
    @Setting("text-clarity.advice") var showAdvice = true
    @Setting("text-clarity.toasts") var toasts = false
    @Setting("text-clarity.revertOnQuit") var revertOnQuit = false
    private let prefs = PrefRecorder("text-clarity.originals")
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { [prefs.storageKey] }
    private var observers = Observers()
    private static let smoothing = PrefKey("-g", "AppleFontSmoothing", host: .current), disabled = PrefKey("-g", "CGFontRenderingFontSmoothingDisabled")

    init() {
        super.init(FeatureInfo(
            id: "text-clarity", title: "Text Clarity",
            summary: "Sets how strongly macOS thickens text, and explains what would make each display sharper.",
            icon: "textformat.size", category: .displays, keywords: ["font smoothing", "blurry", "external monitor", "antialiasing"],
            limitations: "Apps pick the setting up when they are opened again. It stays on after quitting this app until you turn the feature off. macOS no longer does subpixel (ClearType-style) rendering. Forcing RGB instead of YCbCr over HDMI is not possible from an app on Apple silicon: use DisplayPort or USB-C if colours fringe."))
    }
    override func start() throws {
        apply()
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in if self?.differentWithExternal == true { self?.apply() } }
    }
    override func stop() { observers.removeAll(); if isBeingDisabled || revertOnQuit { prefs.restoreAll() } }
    /// The level for the displays attached now.
    nonisolated static func wanted(base: Level, external: Level?, hasExternal: Bool) -> Level { hasExternal ? external ?? base : base }
    func apply() {
        let hasExternal = NSScreen.screens.contains { CGDisplayIsBuiltin($0.displayID) == 0 }
        let l = Self.wanted(base: level, external: differentWithExternal ? externalLevel : nil, hasExternal: hasExternal)
        let changed = prefs.set(Self.smoothing, l.rawValue)
        prefs.set(Self.disabled, l == .off)
        if changed { Notify.toast(toasts, "Font smoothing: \(l.title). Reopen apps to see it", icon: "textformat.size") }
    }

    var advice: [(String, String)] {
        NSScreen.screens.map { s in
            let px = CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor)
            let native = DisplayConfig.modes(s.displayID).map(\.0).filter { !$0.isHiDPI }.max { $0.pixelWidth < $1.pixelWidth }
            let n = native.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) } ?? px
            return (s.deskName, TextClarityLogic.advice(scale: s.backingScaleFactor, ppi: TextClarityLogic.ppi(pixels: n, millimeters: CGDisplayScreenSize(s.displayID)), pixels: px, native: n))
        }
    }
    override var settingsView: AnyView? { AnyView(TextClaritySettings(f: self).deskSettings()) }
}

struct TextClaritySettings: View {
    @ObservedObject var f: TextClarityFeature
    @State private var advice: [(String, String)] = []
    private static let symbols = ["textformat", "textformat.size.smaller", "textformat.size", "bold"]
    private func tabs(_ value: Binding<TextClarityFeature.Level>) -> some View {
        GlassTabs(selection: value, items: TextClarityFeature.Level.allCases.map { ($0, $0.title, Self.symbols[$0.rawValue]) })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Font smoothing", footer: "Reopen an app to see the change there.") {
                tabs($f.level).onChange(of: f.level) { if f.isRunning { f.apply() } }
                    .accessibilityElement(children: .contain).accessibilityLabel("Font smoothing")
                ToggleRow("Different level with an external display", detail: "Switches by itself when a monitor is connected or disconnected.", isOn: $f.differentWithExternal)
                    .onChange(of: f.differentWithExternal) { if f.isRunning { f.apply() } }
                if f.differentWithExternal {
                    tabs($f.externalLevel).onChange(of: f.externalLevel) { if f.isRunning { f.apply() } }
                        .accessibilityElement(children: .contain).accessibilityLabel("With an external display")
                        .rowTransition()
                }
            }
            .springAnimation(value: f.differentWithExternal)
            if f.showAdvice {
                SettingsGroup("Your displays") {
                    ForEach(advice, id: \.0) { a in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "display").foregroundStyle(.secondary).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) { Text(a.0); Text(a.1).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                }
                .transition(.opacity)
            }
            SettingsGroup("Behaviour") {
                ToggleRow("Put back when this app quits", detail: "Otherwise the setting stays while the app is closed.", isOn: $f.revertOnQuit)
                ToggleRow("Advice for each display", isOn: $f.showAdvice)
                ToggleRow("Tell me when it changes", isOn: $f.toasts)
            }
        }
        .springAnimation(value: f.showAdvice)
        .onAppear { advice = f.advice }
    }
}

// MARK: - Disconnect

enum DisconnectRule {
    /// At least one other display has to stay lit.
    static func refusal(_ target: CGDirectDisplayID, active: [CGDirectDisplayID], builtinWithLidClosed: CGDirectDisplayID? = nil) -> String? {
        guard active.contains(target) else { return "This display is already off" }
        return active.contains { $0 != target && $0 != builtinWithLidClosed } ? nil : "This is the only display that is on"
    }
}

final class DisplayDisconnectFeature: Feature {
    struct Off: Codable, Equatable, Identifiable { var id: CGDirectDisplayID, name: String }
    @Setting("display-disconnect.off") var off: [Off] = []
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { ["display-disconnect.off"] }
    @Setting("display-disconnect.trialSeconds") var trialSeconds = 15
    @Setting("display-disconnect.coverColor") var coverColor = RGBA(0, 0, 0)
    @Setting("display-disconnect.coverOpacity") var coverOpacity = 1.0
    @Setting("display-disconnect.clicks") var clicksToShow = 2
    @Setting("display-disconnect.toasts") var toasts = true
    @Published private(set) var covered: Set<CGDirectDisplayID> = []
    @Published private(set) var trial: TrialCountdown?
    private var trialID: CGDirectDisplayID?
    private var covers: [CGDirectDisplayID: FloatingPanel] = [:]
    private var observers = Observers()
    private var timer: Timer?, panel: FloatingPanel?

    init() {
        super.init(FeatureInfo(
            id: "display-disconnect", title: "Turn Off a Display",
            summary: "Disconnects one display in software without unplugging it, or just covers it in black.",
            icon: "display.trianglebadge.exclamationmark", category: .displays, risk: .caution, maturity: .experimental, keywords: ["disable", "disconnect", "black out", "blackout"],
            limitations: "Uses private API. The last active display cannot be turned off, and a disconnected display comes back when you do not confirm within 15 seconds, when the others disappear, and when this is turned off. If one ever stays away, unplug it or restart. Black-out leaves the display's backlight on."))
    }
    override func start() throws {
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.screensChanged() }
        observers.workspace(NSWorkspace.didWakeNotification) { [weak self] _ in after(2) { self?.rescueIfDark() } }
        if !off.isEmpty { reconnectAll() } // left over from a crash
    }
    override func stop() {
        observers.removeAll(); timer?.invalidate(); timer = nil; trial = nil; trialID = nil
        panel?.orderOut(nil); panel = nil
        covers.values.forEach { $0.orderOut(nil) }; covers = [:]; covered = []
        reconnectAll()
    }
    private typealias Enable = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private func setEnabled(_ d: CGDirectDisplayID, _ on: Bool) throws {
        guard let f = Private.symbol("CGSConfigureDisplayEnabled", as: Enable.self) else { throw FeatureError("Not available in this version of macOS") }
        try DisplayConfig.change(.forSession) { f($0, d, on) }
    }
    private var active: [CGDirectDisplayID] { NSScreen.screens.map(\.displayID) }

    func disconnect(_ s: NSScreen) {
        let id = s.displayID
        if let r = DisconnectRule.refusal(id, active: active.filter { !covered.contains($0) || $0 == id }) { Toast.show(r, icon: "display"); return }
        guard trial == nil else { return }
        // Recorded first: if the app dies in between, the next start brings the display back.
        off.append(Off(id: id, name: s.deskName))
        do { try setEnabled(id, false) } catch { off.removeAll { $0.id == id }; Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); return }
        trial = TrialCountdown(seconds: max(5, trialSeconds)); trialID = id
        timer = every(1) { [weak self] in
            guard let self, var t = trial else { return }
            let out = t.tick(); trial = t
            if out { finish(keep: false) }
        }
        after(1) { [weak self] in
            guard let self, trial != nil else { return }
            let p = FloatingPanel(size: CGSize(width: 340, height: 150), level: .modalPanel, keyable: true) { DisconnectTrial(f: self) }
            p.onCancel = { [weak self] in self?.finish(keep: false) }
            p.center(on: NSScreen.screens.first); p.makeKeyAndOrderFront(nil); panel = p
        }
    }
    func finish(keep: Bool) {
        timer?.invalidate(); timer = nil; trial = nil
        panel?.orderOut(nil); panel = nil
        if !keep, let id = trialID { reconnect(id) }
        trialID = nil
    }
    func reconnect(_ id: CGDirectDisplayID) {
        do { try setEnabled(id, true); off.removeAll { $0.id == id } }
        catch { if !Settings.isTesting { Toast.show("Could not bring the display back: \(error.localizedDescription)", icon: "exclamationmark.triangle") } }
    }
    func reconnectAll() { off.map(\.id).forEach(reconnect) }
    private func rescueIfDark() { if active.isEmpty { finish(keep: false); reconnectAll() } }
    private func screensChanged() {
        rescueIfDark()
        for (id, p) in covers { if let s = Screens.screen(id) { p.setFrame(s.frame, display: true) } else { p.orderOut(nil); covers[id] = nil; covered.remove(id) } }
    }

    func toggleCover(_ s: NSScreen) {
        let id = s.displayID
        if let p = covers.removeValue(forKey: id) { p.orderOut(nil); covered.remove(id); return }
        // A see-through cover does not take the display away, so it never counts as the last one.
        if coverOpacity >= 0.99, let r = DisconnectRule.refusal(id, active: active.filter { !covered.contains($0) }) { Toast.show(r, icon: "display"); return }
        let color = coverColor.with(alpha: 1).color, clicks = clicksToShow
        let p = FloatingPanel.clickable(size: s.frame.size, level: .screenSaver) { [weak self] in
            Group {
                if clicks > 0 { color.onTapGesture(count: clicks) { if let s = Screens.screen(id) { self?.toggleCover(s) } } } else { color }
            }.accessibilityLabel(clicks > 0 ? "Display covered. Click to show it." : "Display covered.")
        }
        p.alphaValue = min(max(coverOpacity, 0.2), 1)
        p.ignoresMouseEvents = clicks == 0 && coverOpacity < 0.99
        p.setFrame(s.frame, display: true); p.orderFrontRegardless()
        covers[id] = p; covered.insert(id)
        let how = clicks == 0 ? "Run Black Out again" : clicks == 1 ? "Click the display" : "Double-click the display"
        Notify.toast(toasts, "\(how) to show it again", icon: "display")
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "display-disconnect.blackout", title: "Black Out This Display", subtitle: "Display under pointer", icon: "rectangle.fill") { [weak self] in if let s = NSScreen.underMouse { self?.toggleCover(s) } },
         QoLCommand(id: "display-disconnect.blackout-others", title: "Black Out Other Displays", subtitle: "Displays", icon: "rectangle.fill.on.rectangle.fill") { [weak self] in
             guard let self, let here = NSScreen.underMouse?.displayID else { return }
             let others = NSScreen.screens.filter { $0.displayID != here }, show = others.allSatisfy { self.covered.contains($0.displayID) }
             others.filter { self.covered.contains($0.displayID) == show }.forEach(self.toggleCover)
         },
         QoLCommand(id: "display-disconnect.reconnect", title: "Reconnect All Displays", subtitle: "Displays", icon: "display.2") { [weak self] in self?.reconnectAll() }]
    }
    override var settingsView: AnyView? { AnyView(DisconnectSettings(f: self).deskSettings()) }
}

struct DisconnectTrial: View {
    @ObservedObject var f: DisplayDisconnectFeature
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                IconTile("display.trianglebadge.exclamationmark", color: .orange, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Keep this display off?").font(.headline)
                    if case .waiting(let n) = f.trial?.state {
                        Text("Coming back in \(n) seconds").font(.callout).monospacedDigit().foregroundStyle(.secondary).contentTransition(.numericText(countsDown: true))
                    }
                }
            }
            HStack {
                Button("Turn Back On") { f.finish(keep: false) }.keyboardShortcut(.cancelAction).glassButtonStyle()
                Button("Keep Off") { f.finish(keep: true) }.keyboardShortcut(.defaultAction).glassButtonStyle(prominent: true)
            }.controlSize(.large).glassGroup()
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassCard(radius: GlassStyle.panel)
        .springAnimation(value: f.trial)
    }
}

struct DisconnectSettings: View {
    @ObservedObject var f: DisplayDisconnectFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !f.isRunning { StatusStrip("Turn this on to use the buttons.", symbol: "power") }
            SettingsGroup("Displays") {
                ForEach(NSScreen.screens, id: \.displayID) { s in
                    let covered = f.covered.contains(s.displayID)
                    HStack(spacing: 10) {
                        Image(systemName: CGDisplayIsBuiltin(s.displayID) != 0 ? "laptopcomputer" : "display").frame(width: 20).accessibilityHidden(true)
                        Text(s.deskName)
                        if covered { GlassBadge("Blacked out", color: .secondary, icon: "moon.fill") }
                        Spacer()
                        Button(covered ? "Show" : "Black Out", systemImage: covered ? "eye" : "moon.fill") { f.toggleCover(s) }
                            .contentTransition(.symbolEffect(.replace))
                        Button("Disconnect", systemImage: "bolt.horizontal.circle") { f.disconnect(s) }.disabled(NSScreen.screens.count < 2)
                    }
                    .labelStyle(.titleAndIcon)
                    .rowTransition()
                }
                ForEach(f.off) { d in
                    HStack(spacing: 10) {
                        Image(systemName: "display").foregroundStyle(.tertiary).frame(width: 20).accessibilityHidden(true)
                        Text(d.name).foregroundStyle(.secondary)
                        GlassBadge("Off", color: .orange, icon: "power")
                        Spacer()
                        Button("Reconnect", systemImage: "bolt.horizontal.circle.fill") { f.reconnect(d.id) }.labelStyle(.titleAndIcon).glassButtonStyle(prominent: true)
                    }
                    .rowTransition()
                }
            }
            .disabled(!f.isRunning)
            .springAnimation(value: f.off.map(\.id))
            .springAnimation(value: f.covered)
            SettingsGroup("Black-out", footer: "Applies to displays covered from now on. Below 100% the display stays usable and lets clicks through when no click is needed to remove it.") {
                TabsRow("Show again with", value: $f.clicksToShow, options: [1, 2, 0], label: { [1: "Click", 2: "Double-click", 0: "Command only"][$0] ?? "" })
                ColorRow("Colour", value: $f.coverColor, allowsAccent: false, supportsOpacity: false)
                DetailSlider("Opacity", value: $f.coverOpacity, in: 0.2...1) { "\(Int($0 * 100))%" }
                ToggleRow("Show messages", isOn: $f.toasts)
            }
            SettingsGroup("Disconnecting") {
                DetailSlider("Comes back unless kept within", value: .double($f.trialSeconds), in: 5...60, step: 1) { "\(Int($0)) s" }
            }
        }
        .springAnimation(value: f.isRunning)
    }
}

// MARK: - Brightness per app

struct BrightnessRule: Codable, Equatable, Identifiable { var bundleID: String, level: Double = 0.7; var id: String { bundleID } }

/// Which brightness belongs to the app in front, and what to go back to afterwards.
struct AppBrightnessLogic {
    enum Action: Equatable { case none, set(Double), restore([String: Double]) }
    private(set) var saved: [String: Double]?
    mutating func activated(_ bundleID: String, rules: [BrightnessRule], current: [String: Double]) -> Action {
        if let r = rules.first(where: { $0.bundleID == bundleID }) {
            if saved == nil { saved = current }
            return .set(r.level)
        }
        return leave()
    }
    mutating func leave() -> Action {
        guard let s = saved else { return .none }
        saved = nil
        return .restore(s)
    }
}

final class AppBrightnessFeature: Feature {
    @Setting("app-brightness.rules") var rules: [BrightnessRule] = []
    @Setting("app-brightness.restore") var restoreOnLeave = true
    @Setting("app-brightness.displays") var displays = DisplaySet.all
    @Setting("app-brightness.fade") var fade = 0.0
    @Setting("app-brightness.defaultLevel") var defaultLevel = 0.7
    @Setting("app-brightness.toasts") var toasts = false
    private var fadeRun = 0
    private var logic = AppBrightnessLogic()
    private var observers = Observers()
    private let hub = DisplayHub.shared
    private var retained = false

    init() {
        super.init(FeatureInfo(
            id: "app-brightness", title: "Brightness per App",
            summary: "Sets your displays to a brightness you choose while an app is in front, then goes back.",
            icon: "sun.max.trianglebadge.exclamationmark", category: .displays, maturity: .experimental, keywords: ["app", "brightness", "video", "game"],
            limitations: "Changes all displays. Uses the same controls as Display Control, so monitors without DDC/CI are dimmed in software."))
    }
    override func start() throws {
        hub.retain(); retained = true
        observers.workspace(NSWorkspace.didActivateApplicationNotification) { [weak self] n in if let id = n.app?.bundleIdentifier { self?.activated(id) } }
    }
    override func stop() {
        // `isRunning` is still true inside stop(): restore at once, and cancel fades in flight, so that nothing
        // sets a level (or a software-dimming gamma layer) after the hub has been released.
        observers.removeAll(); fadeRun += 1; perform(logic.leave(), immediately: true); logic = AppBrightnessLogic()
        if retained { hub.release(); retained = false }
    }
    private func activated(_ id: String) {
        guard id != Bundle.main.bundleIdentifier, !hub.displays.isEmpty else { return }
        let now = Dictionary(hub.displays.map { ($0.uuid, $0.backend == .apple ? AppleBrightness.get($0.id) ?? $0.brightness : $0.brightness) }, uniquingKeysWith: { a, _ in a })
        var a = logic.activated(id, rules: rules, current: now)
        if case .restore = a, !restoreOnLeave { a = .none }
        if case .set(let v) = a { Notify.toast(toasts, "\(AppNames.name(id)): brightness \(Int((v * 100).rounded()))%", icon: "sun.max") }
        perform(a)
    }
    private var targets: [DisplayModel] { hub.displays.filter { displays.includes(builtin: $0.isBuiltin) } }
    private func perform(_ a: AppBrightnessLogic.Action, immediately: Bool = false) {
        switch a {
        case .none: break
        case .set(let v): targets.forEach { glide($0, to: v, immediately: immediately) }
        case .restore(let s): targets.forEach { if let v = s[$0.uuid] { glide($0, to: v, immediately: immediately) } }
        }
    }
    /// Steps towards `v` over `fade` seconds; at once when 0 or when stopping.
    private func glide(_ m: DisplayModel, to v: Double, immediately: Bool = false) {
        guard fade > 0.05, isRunning, !immediately else { m.setBrightness(v); return }
        fadeRun += 1
        let n = fadeRun, from = m.brightness, steps = 8
        for i in 1...steps {
            after(fade * Double(i) / Double(steps)) { [weak self] in
                guard let self, fadeRun == n else { return }
                m.setBrightness(from + (v - from) * Double(i) / Double(steps))
            }
        }
    }
    override var settingsView: AnyView? { AnyView(AppBrightnessSettings(f: self).deskSettings()) }
}

struct AppBrightnessSettings: View {
    @ObservedObject var f: AppBrightnessFeature
    private func add(_ id: String) { if !f.rules.contains(where: { $0.bundleID == id }) { f.rules.append(BrightnessRule(bundleID: id, level: f.defaultLevel)) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Apps", footer: "The previous brightness comes back when you switch to an app that is not listed.") {
                if f.rules.isEmpty {
                    EmptyStateView("No apps added", message: "Give an app its own brightness.", symbol: "sun.max",
                                   action: ("Add App…", { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier { add(id) } }))
                        .padding(-12).transition(.opacity)
                } else {
                    ForEach($f.rules) { $r in
                        HStack {
                            AppIcon(bundleID: r.bundleID); Text(AppNames.name(r.bundleID)).lineLimit(1); Spacer()
                            Slider(value: $r.level, in: 0...1).frame(width: 160).accessibilityLabel("Brightness for \(AppNames.name(r.bundleID))")
                            Text("\(Int(r.level * 100))%").monospacedDigit().numericTransition().frame(width: 44, alignment: .trailing)
                            RemoveButton("Remove \(AppNames.name(r.bundleID))") { f.rules.removeAll { $0.id == r.id } }
                        }
                        .rowTransition()
                    }
                    AddAppButton { add($0) }
                }
            }
            .springAnimation(value: f.rules.map(\.id))
            SettingsGroup("Behaviour") {
                TabsRow("Displays", value: $f.displays, options: DisplaySet.allCases, label: \.shortTitle)
                ToggleRow("Go back when leaving the app", detail: "Off keeps the app's brightness until you change it.", isOn: $f.restoreOnLeave)
                DetailSlider("Fade", value: $f.fade, in: 0...2) { $0 < 0.05 ? "Off" : String(format: "%.1f s", $0) }
                DetailSlider("New apps start at", value: $f.defaultLevel, in: 0...1) { "\(Int($0 * 100))%" }
                ToggleRow("Show a message", isOn: $f.toasts)
            }
        }
    }
}

/// Which displays a feature changes.
enum DisplaySet: String, CaseIterable, Codable, Identifiable {
    case all, builtIn, external
    var id: String { rawValue }
    var title: String { switch self { case .all: "Every display"; case .builtIn: "Built-in display only"; case .external: "External displays only" } }
    /// For tabs.
    var shortTitle: String { switch self { case .all: "All"; case .builtIn: "Built-in"; case .external: "External" } }
    func includes(builtin: Bool) -> Bool { self == .all || (self == .builtIn) == builtin }
}

// MARK: - XDR

final class XDRBrightnessFeature: Feature {
    @Setting("xdr-brightness.boost") var boost = 1.5
    @Setting("xdr-brightness.batteryOff") var offOnBattery = true
    @Setting("xdr-brightness.batteryBelow") var batteryBelow = 100.0
    @Setting("xdr-brightness.excludedDisplays") var excludedDisplays: [String] = []
    @Setting("xdr-brightness.pausedApps") var pausedApps: [String] = []
    @Setting("xdr-brightness.pauseWhenHot") var pauseWhenHot = false
    private var panels: [CGDirectDisplayID: NSPanel] = [:]
    private var observers = Observers()
    private var timer: Timer?

    init() {
        super.init(FeatureInfo(
            id: "xdr-brightness", title: "XDR Brightness",
            summary: "Uses the HDR headroom of XDR displays to make everything brighter than the normal maximum.",
            icon: "sun.max.fill", category: .displays, maturity: .experimental, keywords: ["hdr", "nits", "vivid", "outdoor", "edr"],
            limitations: "Only for displays with real HDR headroom (MacBook Pro 2021 or later, Pro Display XDR). Uses noticeably more battery and warms the panel; macOS lowers it by itself when hot. HDR video looks clipped while it is on."))
    }
    static func supports(_ s: NSScreen) -> Bool { s.maximumPotentialExtendedDynamicRangeColorComponentValue >= 2 }
    /// Never ask for more than the panel can show right now, or bright areas clip.
    nonisolated static func effective(boost: Double, headroom: Double) -> Double { max(1, min(boost, headroom)) }

    override func start() throws {
        guard NSScreen.screens.contains(where: Self.supports) else { throw FeatureError("No connected display has XDR headroom") }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.rebuild() }
        observers.workspace(NSWorkspace.didActivateApplicationNotification) { [weak self] _ in if self?.pausedApps.isEmpty == false { self?.update() } }
        timer = every(2) { [weak self] in self?.update() } // headroom changes with temperature and brightness
        rebuild()
    }
    override func stop() {
        observers.removeAll(); timer?.invalidate(); timer = nil
        panels.values.forEach { $0.orderOut(nil) }; panels = [:]
        GammaCoordinator.shared.clear(.boost)
    }
    private func rebuild() {
        panels.values.forEach { $0.orderOut(nil) }; panels = [:]
        GammaCoordinator.shared.clear(.boost)
        guard let gpu = MTLCreateSystemDefaultDevice() else { return }
        for s in NSScreen.screens where Self.supports(s) && !excludedDisplays.contains(DisplayID.uuid(s.displayID)) {
            // A tiny HDR surface is enough for macOS to raise the backlight; gamma then spends the headroom.
            let p = NSPanel(contentRect: CGRect(x: s.frame.minX, y: s.frame.maxY - 1, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .screenSaver; p.ignoresMouseEvents = true; p.isOpaque = false; p.backgroundColor = .clear; p.hidesOnDeactivate = false; p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            p.contentView = EDRView(device: gpu); p.orderFrontRegardless()
            panels[s.displayID] = p
        }
        after(0.6) { [weak self] in self?.update() }
    }
    func update() {
        guard isRunning || !panels.isEmpty else { return }
        let power = PowerInfo.current()
        let paused = Self.paused(onBattery: power.onBattery, level: power.level, offOnBattery: offOnBattery, below: batteryBelow)
            || pausedApps.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
            || (pauseWhenHot && ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue)
        for s in NSScreen.screens where panels[s.displayID] != nil {
            let k = paused ? 1 : Self.effective(boost: boost, headroom: s.maximumExtendedDynamicRangeColorComponentValue)
            GammaCoordinator.shared.set(.boost, s.displayID, RGB() * k)
        }
    }
    /// On battery, pause only below `below` percent (100: always on battery).
    nonisolated static func paused(onBattery: Bool, level: Int?, offOnBattery: Bool, below: Double) -> Bool {
        guard offOnBattery, onBattery else { return false }
        return below >= 100 || Double(level ?? 0) < below
    }
    func setDisplay(_ uuid: String, on: Bool) {
        if on { excludedDisplays.removeAll { $0 == uuid } } else if !excludedDisplays.contains(uuid) { excludedDisplays.append(uuid) }
        if isRunning { rebuild() }
    }
    override var settingsView: AnyView? { AnyView(XDRSettings(f: self).deskSettings()) }
}

private final class EDRView: MTKView, MTKViewDelegate {
    private var commands: MTLCommandQueue?
    init(device d: MTLDevice) {
        super.init(frame: .zero, device: d)
        commands = d.makeCommandQueue(); colorPixelFormat = .rgba16Float; delegate = self
        colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        clearColor = MTLClearColor(red: 4, green: 4, blue: 4, alpha: 1); preferredFramesPerSecond = 5
        (layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent = true
    }
    required init(coder: NSCoder) { fatalError("not used from a nib") }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let p = currentRenderPassDescriptor, let b = commands?.makeCommandBuffer(), let e = b.makeRenderCommandEncoder(descriptor: p) else { return }
        e.endEncoding()
        if let d = currentDrawable { b.present(d) }
        b.commit()
    }
}

struct XDRSettings: View {
    @ObservedObject var f: XDRBrightnessFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup {
                HStack(spacing: 12) {
                    IconTile("sun.max.trianglebadge.exclamationmark", color: .orange, size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Extra brightness").font(.headline)
                        Text("Above the usual maximum, on displays with XDR headroom.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("+\(Int((f.boost - 1) * 100))%").font(.title2.weight(.semibold)).monospacedDigit()
                        .numericTransition().springAnimation(value: Int((f.boost - 1) * 100), Motion.snappy)
                }
                Slider(value: $f.boost, in: 1...2) { Text("Extra brightness") }.onChange(of: f.boost) { if f.isRunning { f.update() } }
            }
            SettingsGroup("Your displays") {
                ForEach(NSScreen.screens, id: \.displayID) { s in
                    if XDRBrightnessFeature.supports(s) {
                        let uuid = DisplayID.uuid(s.displayID)
                        ToggleRow(s.deskName, isOn: Binding(get: { !f.excludedDisplays.contains(uuid) }, set: { f.setDisplay(uuid, on: $0) }))
                    } else { SettingsRow(s.deskName) { GlassBadge("No XDR headroom", icon: "minus.circle") } }
                }
            }
            SettingsGroup("Pause", footer: "While paused the picture has normal brightness.") {
                ToggleRow("On battery", isOn: $f.offOnBattery)
                if f.offOnBattery { DetailSlider("Only below", value: $f.batteryBelow, in: 10...100) { $0 >= 100 ? "Always" : "\(Int($0))%" }.rowTransition() }
                ToggleRow("When the Mac runs hot", detail: "macOS also lowers it by itself when the panel is hot.", isOn: $f.pauseWhenHot)
            }
            .springAnimation(value: f.offOnBattery)
            AppListEditor("Paused in these apps", apps: $f.pausedApps, footer: "For example video players, where HDR content would clip.")
        }
    }
}

// MARK: - Night tint

enum TintSchedule {
    /// Minutes since midnight; the range may cross midnight. Equal ends mean always.
    static func isActive(now: Int, from: Int, to: Int) -> Bool {
        if from == to { return true }
        return from < to ? now >= from && now < to : now >= from || now < to
    }
    /// 0...1: ramps up over `fade` minutes after `from` and down over the last `fade` minutes before `to`.
    static func strength(now: Int, from: Int, to: Int, fade: Int) -> Double {
        guard isActive(now: now, from: from, to: to) else { return 0 }
        guard fade > 0, from != to else { return 1 }
        let since = Double((now - from + 1440) % 1440), left = Double((to - now + 1440) % 1440)
        return min(1, (since + 1) / Double(fade), left / Double(fade))
    }
}

final class NightTintFeature: Feature {
    enum Mode: String, Codable, CaseIterable { case warm, red, grey
        var title: String { switch self { case .warm: "Warm"; case .red: "Red"; case .grey: "Greyscale" } } }
    @Setting("night-tint.mode") var mode = Mode.warm
    @Setting("night-tint.kelvin") var kelvin = 3400.0
    @Setting("night-tint.red") var red = 0.7
    @Setting("night-tint.scheduled") var scheduled = true
    @Setting("night-tint.from") var from = 20 * 60
    @Setting("night-tint.to") var to = 7 * 60
    @Setting("night-tint.excluded") var excluded: [String] = []
    @Setting("night-tint.fade") var fadeMinutes = 0
    @Setting("night-tint.darken") var darken = 0.0
    @Setting("night-tint.displays") var displays = DisplaySet.all
    @Setting("night-tint.toasts") var toasts = false
    @Published private(set) var active = false
    private var observers = Observers()
    private var timer: Timer?
    /// Persisted: greyscale outlives the process, so a crash has to be cleaned up on the next start.
    @Setting("night-tint.greyOn") private var grey = false
    /// Internal state, not options: survives "Reset to defaults".
    override var keysKeptOnReset: Set<String> { ["night-tint.greyOn"] }

    init() {
        super.init(FeatureInfo(
            id: "night-tint", title: "Night Tint",
            summary: "Warmer, red or grey picture on a schedule, with exceptions for apps where colour matters.",
            icon: "moon.stars", category: .displays, keywords: ["night shift", "flux", "blue light", "greyscale", "grayscale", "red"],
            limitations: "Adds to Night Shift, so use one or the other. The tint does not appear in screenshots. Greyscale uses private API and always affects all displays."))
    }
    override func start() throws {
        observers.workspace(NSWorkspace.didActivateApplicationNotification) { [weak self] _ in self?.update() }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.update() }
        timer = every(30) { [weak self] in self?.update() }
        update()
    }
    override func stop() {
        observers.removeAll(); timer?.invalidate(); timer = nil; active = false
        GammaCoordinator.shared.clear(.tint); setGrey(false)
    }
    nonisolated static func multiplier(_ m: Mode, kelvin: Double, red: Double) -> RGB {
        switch m {
        case .warm: ColorTemperature.rgb(kelvin)
        case .red: RGB(r: 1, g: 1 - red, b: 1 - red)
        case .grey: RGB()
        }
    }
    func update() {
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let now = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        let strength = scheduled ? TintSchedule.strength(now: now, from: from, to: to, fade: fadeMinutes) : 1
        let on = strength > 0 && !excluded.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
        if active != on {
            // Only the schedule flipping is announced, not switching apps.
            if isRunning, scheduled, !excluded.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "") {
                Notify.toast(toasts, on ? "Night Tint on" : "Night Tint off", icon: "moon.stars")
            }
            active = on
        }
        setGrey(on && mode == .grey)
        let m = on ? Self.tint(mode, kelvin: kelvin, red: red, darken: darken, strength: strength) : RGB()
        NSScreen.screens.forEach { s in
            GammaCoordinator.shared.set(.tint, s.displayID, displays.includes(builtin: CGDisplayIsBuiltin(s.displayID) != 0) ? m : RGB())
        }
    }
    /// The full multiplier: tint, then extra darkening, both scaled by the fade strength.
    nonisolated static func tint(_ m: Mode, kelvin: Double, red: Double, darken: Double, strength: Double) -> RGB {
        (multiplier(m, kelvin: kelvin, red: red) * (1 - min(max(darken, 0), 0.8))).strength(strength)
    }
    private func setGrey(_ on: Bool) {
        guard on != grey, !Settings.isTesting else { return }
        typealias Force = @convention(c) (Bool) -> Void
        guard let f = Private.symbol("CGDisplayForceToGray", as: Force.self) else { if on { Toast.show("Greyscale is not available in this version of macOS", icon: "exclamationmark.triangle") }; return }
        f(on); grey = on // only written on a real change
    }
    override var commands: [QoLCommand] {
        Mode.allCases.map { m in QoLCommand(id: "night-tint.\(m.rawValue)", title: "Night Tint: \(m.title)", subtitle: "Displays", icon: "moon.stars") { [weak self] in self?.mode = m; self?.update() } }
    }
    override var settingsView: AnyView? { AnyView(NightTintSettings(f: self).deskSettings()) }
}

struct NightTintSettings: View {
    @ObservedObject var f: NightTintFeature
    private func time(_ k: ReferenceWritableKeyPath<NightTintFeature, Int>) -> Binding<Date> {
        Binding(get: { Calendar.current.startOfDay(for: Date()).addingTimeInterval(Double(f[keyPath: k]) * 60) },
                set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); f[keyPath: k] = (c.hour ?? 0) * 60 + (c.minute ?? 0); refresh() })
    }
    private func refresh() { if f.isRunning { f.update() } }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if f.isRunning {
                StatusStrip(f.active ? "Tint is on now" : "Tint is off now", symbol: f.active ? "moon.stars.fill" : "moon.zzz", color: f.active ? .orange : .secondary)
            }
            SettingsGroup("Tint") {
                GlassTabs(selection: $f.mode, items: NightTintFeature.Mode.allCases.map { ($0, $0.title, $0 == .warm ? "sun.horizon.fill" : $0 == .red ? "drop.fill" : "circle.lefthalf.filled") })
                    .onChange(of: f.mode) { refresh() }
                    .accessibilityElement(children: .contain).accessibilityLabel("Tint")
                if f.mode == .warm { DetailSlider("Colour temperature", value: $f.kelvin, in: 1500...6500) { "\(Int($0)) K" }.onChange(of: f.kelvin) { refresh() }.rowTransition() }
                if f.mode == .red { DetailSlider("Strength", value: $f.red, in: 0...1) { "\(Int($0 * 100))%" }.onChange(of: f.red) { refresh() }.rowTransition() }
                DetailSlider("Also darken", value: $f.darken, in: 0...0.8) { $0 < 0.005 ? "Off" : "\(Int($0 * 100))%" }.onChange(of: f.darken) { refresh() }
                TabsRow("Displays", detail: f.mode == .grey ? "Greyscale always affects every display." : nil, value: $f.displays, options: DisplaySet.allCases, label: \.shortTitle)
                    .onChange(of: f.displays) { refresh() }
            }
            .springAnimation(value: f.mode)
            SettingsGroup("Schedule") {
                SettingsRow("Only at certain times") { Toggle("Only at certain times", isOn: $f.scheduled).toggleStyle(.switch).onChange(of: f.scheduled) { refresh() } }
                if f.scheduled {
                    Group {
                        SettingsRow("From") { DatePicker("From", selection: time(\.from), displayedComponents: .hourAndMinute) }
                        SettingsRow("To") { DatePicker("To", selection: time(\.to), displayedComponents: .hourAndMinute) }
                        DetailSlider("Fade in and out over", value: .double($f.fadeMinutes), in: 0...120, step: 5) { $0 < 1 ? "Off" : "\(Int($0)) min" }
                            .onChange(of: f.fadeMinutes) { refresh() }
                        ToggleRow("Tell me when it starts and ends", isOn: $f.toasts)
                    }
                    .rowTransition()
                }
            }
            .springAnimation(value: f.scheduled)
            AppListEditor("Off in these apps", apps: $f.excluded)
        }
        .springAnimation(value: f.active)
    }
}

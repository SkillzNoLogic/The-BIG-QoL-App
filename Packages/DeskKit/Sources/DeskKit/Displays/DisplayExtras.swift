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
    private let prefs = PrefRecorder("text-clarity.originals")
    private static let smoothing = PrefKey("-g", "AppleFontSmoothing", host: .current), disabled = PrefKey("-g", "CGFontRenderingFontSmoothingDisabled")

    init() {
        super.init(FeatureInfo(
            id: "text-clarity", title: "Text Clarity",
            summary: "Sets how strongly macOS thickens text, and explains what would make each display sharper.",
            icon: "textformat.size", category: .displays, keywords: ["font smoothing", "blurry", "external monitor", "antialiasing"],
            limitations: "Apps pick the setting up when they are opened again. It stays on after quitting this app until you turn the feature off. macOS no longer does subpixel (ClearType-style) rendering. Forcing RGB instead of YCbCr over HDMI is not possible from an app on Apple silicon: use DisplayPort or USB-C if colours fringe."))
    }
    override func start() throws { apply() }
    override func stop() { if isBeingDisabled { prefs.restoreAll() } }
    func apply() { prefs.set(Self.smoothing, level.rawValue); prefs.set(Self.disabled, level == .off) }

    var advice: [(String, String)] {
        NSScreen.screens.map { s in
            let px = CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor)
            let native = DisplayConfig.modes(s.displayID).map(\.0).filter { !$0.isHiDPI }.max { $0.pixelWidth < $1.pixelWidth }
            let n = native.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) } ?? px
            return (s.localizedName, TextClarityLogic.advice(scale: s.backingScaleFactor, ppi: TextClarityLogic.ppi(pixels: n, millimeters: CGDisplayScreenSize(s.displayID)), pixels: px, native: n))
        }
    }
    override var settingsView: AnyView? { AnyView(TextClaritySettings(f: self)) }
}

struct TextClaritySettings: View {
    @ObservedObject var f: TextClarityFeature
    @State private var advice: [(String, String)] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Font smoothing", footer: "Reopen an app to see the change there.") {
                Picker("Font smoothing", selection: $f.level) { ForEach(TextClarityFeature.Level.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().onChange(of: f.level) { if f.isRunning { f.apply() } }
            }
            SettingsGroup("Your displays") {
                ForEach(advice, id: \.0) { a in VStack(alignment: .leading, spacing: 2) { Text(a.0); Text(a.1).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } }
            }
        }.onAppear { advice = f.advice }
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
        off.append(Off(id: id, name: s.localizedName))
        do { try setEnabled(id, false) } catch { off.removeAll { $0.id == id }; Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); return }
        trial = TrialCountdown(); trialID = id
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
        if let r = DisconnectRule.refusal(id, active: active.filter { !covered.contains($0) }) { Toast.show(r, icon: "display"); return }
        let p = FloatingPanel.clickable(size: s.frame.size, level: .screenSaver) { [weak self] in
            Color.black.onTapGesture(count: 2) { if let s = Screens.screen(id) { self?.toggleCover(s) } }.accessibilityLabel("Display covered. Double-click to show it.")
        }
        p.setFrame(s.frame, display: true); p.orderFrontRegardless()
        covers[id] = p; covered.insert(id)
        Toast.show("Double-click the black display to show it again", icon: "display")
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
    override var settingsView: AnyView? { AnyView(DisconnectSettings(f: self)) }
}

struct DisconnectTrial: View {
    @ObservedObject var f: DisplayDisconnectFeature
    var body: some View {
        VStack(spacing: 12) {
            Text("Keep this display off?").font(.headline)
            if case .waiting(let n) = f.trial?.state { Text("Coming back in \(n) seconds").monospacedDigit() }
            HStack { Button("Turn Back On") { f.finish(keep: false) }.keyboardShortcut(.cancelAction); Button("Keep Off") { f.finish(keep: true) }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial, in: .rect(cornerRadius: 16))
    }
}

struct DisconnectSettings: View {
    @ObservedObject var f: DisplayDisconnectFeature
    var body: some View {
        SettingsGroup("Displays", footer: f.isRunning ? nil : "Turn this on to use the buttons.") {
            ForEach(NSScreen.screens, id: \.displayID) { s in
                HStack {
                    Image(systemName: CGDisplayIsBuiltin(s.displayID) != 0 ? "laptopcomputer" : "display"); Text(s.localizedName); Spacer()
                    Button(f.covered.contains(s.displayID) ? "Show" : "Black Out") { f.toggleCover(s) }
                    Button("Disconnect") { f.disconnect(s) }.disabled(NSScreen.screens.count < 2)
                }
            }
            ForEach(f.off) { d in HStack { Image(systemName: "display").foregroundStyle(.tertiary); Text("\(d.name) (off)").foregroundStyle(.secondary); Spacer(); Button("Reconnect") { f.reconnect(d.id) } } }
        }.disabled(!f.isRunning)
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
        observers.removeAll(); perform(logic.leave()); logic = AppBrightnessLogic()
        if retained { hub.release(); retained = false }
    }
    private func activated(_ id: String) {
        guard id != Bundle.main.bundleIdentifier, !hub.displays.isEmpty else { return }
        let now = Dictionary(hub.displays.map { ($0.uuid, $0.backend == .apple ? AppleBrightness.get($0.id) ?? $0.brightness : $0.brightness) }, uniquingKeysWith: { a, _ in a })
        perform(logic.activated(id, rules: rules, current: now))
    }
    private func perform(_ a: AppBrightnessLogic.Action) {
        switch a {
        case .none: break
        case .set(let v): hub.displays.forEach { $0.setBrightness(v) }
        case .restore(let s): hub.displays.forEach { if let v = s[$0.uuid] { $0.setBrightness(v) } }
        }
    }
    override var settingsView: AnyView? { AnyView(AppBrightnessSettings(f: self)) }
}

struct AppBrightnessSettings: View {
    @ObservedObject var f: AppBrightnessFeature
    var body: some View {
        SettingsGroup("Apps", footer: "The previous brightness comes back when you switch to an app that is not listed.") {
            if f.rules.isEmpty { Text("No apps added").foregroundStyle(.secondary) }
            ForEach($f.rules) { $r in
                HStack {
                    AppIcon(bundleID: r.bundleID); Text(AppNames.name(r.bundleID)).lineLimit(1); Spacer()
                    Slider(value: $r.level, in: 0...1).frame(width: 160).accessibilityLabel("Brightness"); Text("\(Int(r.level * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                    Button { f.rules.removeAll { $0.id == r.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove")
                }
            }
            AddAppButton { id in if !f.rules.contains(where: { $0.bundleID == id }) { f.rules.append(BrightnessRule(bundleID: id)) } }
        }
    }
}

// MARK: - XDR

final class XDRBrightnessFeature: Feature {
    @Setting("xdr-brightness.boost") var boost = 1.5
    @Setting("xdr-brightness.batteryOff") var offOnBattery = true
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
        for s in NSScreen.screens where Self.supports(s) {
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
        let paused = offOnBattery && PowerInfo.current().onBattery
        for s in NSScreen.screens where panels[s.displayID] != nil {
            let k = paused ? 1 : Self.effective(boost: boost, headroom: s.maximumExtendedDynamicRangeColorComponentValue)
            GammaCoordinator.shared.set(.boost, s.displayID, RGB() * k)
        }
    }
    override var settingsView: AnyView? { AnyView(XDRSettings(f: self)) }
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
                SliderRow("Extra brightness", value: $f.boost, in: 1...2) { "\(Int(($0 - 1) * 100))%" }.onChange(of: f.boost) { if f.isRunning { f.update() } }
                SettingsRow("Pause on battery") { Toggle("Pause on battery", isOn: $f.offOnBattery).toggleStyle(.switch) }
            }
            SettingsGroup("Your displays") {
                ForEach(NSScreen.screens, id: \.displayID) { s in SettingsRow(s.localizedName) { Text(XDRBrightnessFeature.supports(s) ? "Supported" : "No XDR headroom").foregroundStyle(.secondary) } }
            }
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
    @Published private(set) var active = false
    private var observers = Observers()
    private var timer: Timer?
    /// Persisted: greyscale outlives the process, so a crash has to be cleaned up on the next start.
    @Setting("night-tint.greyOn") private var grey = false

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
        let due = !scheduled || TintSchedule.isActive(now: (c.hour ?? 0) * 60 + (c.minute ?? 0), from: from, to: to)
        let on = due && !excluded.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
        if active != on { active = on }
        setGrey(on && mode == .grey)
        let m = on ? Self.multiplier(mode, kelvin: kelvin, red: red) : RGB()
        NSScreen.screens.forEach { GammaCoordinator.shared.set(.tint, $0.displayID, m) }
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
    override var settingsView: AnyView? { AnyView(NightTintSettings(f: self)) }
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
            SettingsGroup("Tint") {
                Picker("Tint", selection: $f.mode) { ForEach(NightTintFeature.Mode.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().onChange(of: f.mode) { refresh() }
                if f.mode == .warm { SliderRow("Colour temperature", value: $f.kelvin, in: 1500...6500) { "\(Int($0)) K" }.onChange(of: f.kelvin) { refresh() } }
                if f.mode == .red { SliderRow("Strength", value: $f.red, in: 0...1) { "\(Int($0 * 100))%" }.onChange(of: f.red) { refresh() } }
            }
            SettingsGroup("Schedule") {
                SettingsRow("Only at certain times") { Toggle("Only at certain times", isOn: $f.scheduled).toggleStyle(.switch).onChange(of: f.scheduled) { refresh() } }
                if f.scheduled {
                    SettingsRow("From") { DatePicker("From", selection: time(\.from), displayedComponents: .hourAndMinute) }
                    SettingsRow("To") { DatePicker("To", selection: time(\.to), displayedComponents: .hourAndMinute) }
                }
                if f.isRunning { Text(f.active ? "On now" : "Off now").font(.caption).foregroundStyle(.secondary) }
            }
            AppListEditor("Off in these apps", apps: $f.excluded)
        }
    }
}

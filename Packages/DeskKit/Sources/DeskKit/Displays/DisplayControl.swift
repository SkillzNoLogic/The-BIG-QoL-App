import AppKit
import SwiftUI
import QoLCore

/// Brightness keys arrive either as media keys (Apple keyboards) or as F14/F15-like key codes (many others).
enum BrightnessKey {
    static let systemDefined = CGEventType(rawValue: 14)!
    static func decodeMedia(subtype: Int, data1: Int) -> (up: Bool, down: Bool)? {
        guard subtype == 8 else { return nil }
        let code = (data1 & 0xFFFF_0000) >> 16, pressed = (data1 & 0xFF00) >> 8 == 0x0A
        guard code == 2 || code == 3 else { return nil }
        return (code == 2, pressed)
    }
    static func decodeKey(_ code: Int64) -> Bool? { code == 144 ? true : code == 145 ? false : nil }
}

enum InputSource: UInt16, CaseIterable, Identifiable {
    case vga = 0x01, dvi1 = 0x03, dvi2 = 0x04, displayPort1 = 0x0F, displayPort2 = 0x10, hdmi1 = 0x11, hdmi2 = 0x12, usbC1 = 0x1B, usbC2 = 0x1C
    var id: UInt16 { rawValue }
    var title: String {
        switch self {
        case .vga: "VGA"; case .dvi1: "DVI 1"; case .dvi2: "DVI 2"; case .displayPort1: "DisplayPort 1"; case .displayPort2: "DisplayPort 2"
        case .hdmi1: "HDMI 1"; case .hdmi2: "HDMI 2"; case .usbC1: "USB-C 1"; case .usbC2: "USB-C 2"
        }
    }
}

final class DisplayControlFeature: Feature {
    @Setting("display-control.sync") var sync = false
    @Setting("display-control.keys") var handleKeys = true
    @Setting("display-control.extraDim") var extraDim = true
    @Setting("display-control.keyStep") var keyStep = BrightnessStep.full
    @Setting("display-control.dimMethod") var dimMethod = DimMethod.gamma
    @Setting("display-control.keyTarget") var keyTarget = BrightnessTarget.pointer
    @Setting("display-control.floor") var floor = 0.0
    @Setting("display-control.syncScope") var syncScope = SyncScope.all
    @Setting("display-control.toasts") var toasts = true
    @Setting("display-control.sound") var sound = SoundChoice.none
    @Setting("display-control.widgetRows") var widgetRows = 3
    let hub = DisplayHub.shared
    /// Things the user made, not options: survive "Reset to defaults".
    override var keysKeptOnReset: Set<String> { [DisplayNames.settingsKey] }
    private var tap: UUID?

    init() {
        super.init(FeatureInfo(
            id: "display-control", title: "Display Control",
            summary: "Real brightness, contrast, volume and input controls for external monitors, dimming below the minimum, your own names for monitors, and brightness keys for the display under the pointer.",
            icon: "sun.max", category: .displays, maturity: .experimental,
            keywords: ["brightness", "ddc", "monitor", "betterdisplay", "lunar", "contrast", "volume", "input"],
            limitations: "Needs a monitor with DDC/CI switched on in its own menu. Many docks, some HDMI ports and DisplayLink adapters block it; those displays are dimmed in software instead, which does not save power and does not show in screenshots. Dimming below the minimum is also software: it darkens the picture, not the backlight. The dark overlay does not cover the pointer and may sit under some system alerts. A monitor without a serial number in its EDID keeps its name per model, or per port when two identical ones are attached. Uses private API. Brightness keys need Accessibility access."))
    }
    override var requiredPermissions: [Permission] { handleKeys ? [.accessibility] : [] }
    override func start() throws { hub.dimMethod = dimMethod; hub.retain(); do { try updateKeys() } catch { hub.release(); retained = false; throw error }; retained = true }
    private var retained = false
    /// The shared hub keeps the dimming method this feature gave it.
    override func settingsDidReset() { hub.dimMethod = dimMethod }
    override func stop() {
        EventHub.shared.remove(tap); tap = nil
        if retained { hub.release(); retained = false }
    }
    func updateKeys() throws {
        EventHub.shared.remove(tap); tap = nil
        guard handleKeys else { return }
        tap = try EventHub.shared.add([BrightnessKey.systemDefined, .keyDown], priority: 5) { [weak self] t, e in self?.key(t, e) ?? .pass }
    }
    private func key(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let up: Bool, pressed: Bool
        if t == .keyDown {
            guard let u = BrightnessKey.decodeKey(e.getIntegerValueField(.keyboardEventKeycode)) else { return .pass }
            up = u; pressed = true
        } else {
            guard let n = NSEvent(cgEvent: e), let d = BrightnessKey.decodeMedia(subtype: Int(n.subtype.rawValue), data1: n.data1) else { return .pass }
            up = d.up; pressed = d.down
        }
        // macOS handles its own panel, including the on-screen indicator.
        guard let m = keyTarget.display(in: hub), !(m.isBuiltin && !sync && !(extraDim && needsDim(m, up: up))) else { return .pass }
        if pressed { step(m, up: up, fine: e.flags.contains([.maskShift, .maskAlternate]), size: keyStep.size(fine: e.flags.contains([.maskShift, .maskAlternate]))) }
        return .consume
    }
    /// Displays that follow `m` while syncing.
    func syncedDisplays(with m: DisplayModel) -> [DisplayModel] {
        hub.displays.filter { $0 === m || syncScope.includes(builtin: $0.isBuiltin) }
    }
    func setBrightness(_ v: Double, on m: DisplayModel) {
        if sync { syncedDisplays(with: m).forEach { $0.setBrightness(v) } } else { m.setBrightness(v) }
    }
    private func needsDim(_ m: DisplayModel, up: Bool) -> Bool { up ? m.dim > 0 : (AppleBrightness.get(m.id) ?? 1) < 0.005 }

    func step(_ m: DisplayModel, up: Bool, fine: Bool = false, size: Double? = nil) {
        let from = m.backend == .apple ? AppleBrightness.get(m.id) ?? m.brightness : m.brightness
        let n = BrightnessScale.step(brightness: from, dim: m.dim, up: up, size: size ?? keyStep.size(fine: fine), allowDim: extraDim, floor: floor)
        for d in sync ? syncedDisplays(with: m) : [m] {
            if n.brightness != from || sync { d.setBrightness(n.brightness) }
            if n.dim != d.dim { d.setDim(n.dim) }
        }
        sound.play()
        Notify.toast(toasts, n.dim > 0 ? "\(m.name): dimmed \(Int(n.dim * 100))% below minimum" : "\(m.name): \(Int((n.brightness * 100).rounded()))%", icon: up ? "sun.max" : "sun.min")
    }

    override var commands: [QoLCommand] {
        func c(_ id: String, _ title: String, _ icon: String, _ go: @escaping @MainActor (DisplayControlFeature, DisplayModel) -> Void) -> QoLCommand {
            QoLCommand(id: "display-control.\(id)", title: title, subtitle: "Display under pointer", icon: icon, keywords: ["monitor"]) { [weak self] in
                guard let self else { return }
                guard let m = keyTarget.display(in: hub) else { Toast.show("Display not ready yet", icon: "display"); return }
                go(self, m)
            }
        }
        return [c("brighter", "Brightness Up", "sun.max") { $0.step($1, up: true) },
                c("darker", "Brightness Down", "sun.min") { $0.step($1, up: false) }]
            + [0, 25, 50, 75, 100].map { p in
                c("brightness-\(p)", "Brightness \(p)%", "sun.max") { f, m in m.setDim(0); f.setBrightness(Double(p) / 100, on: m) }
            }
            + [QoLCommand(id: "display-control.toggle-sync", title: "Toggle Brightness Sync", subtitle: "Displays", icon: "link") { [weak self] in
                guard let self else { return }; sync.toggle(); Toast.show(sync ? "Brightness synced" : "Brightness not synced", icon: "link") }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "display-control.sliders", title: "Brightness", icon: "sun.max", size: .medium) { [unowned self] in DisplaySlidersWidget(f: self, hub: hub) }]
    }
    override var settingsView: AnyView? { AnyView(DisplayControlSettings(f: self, hub: hub).deskSettings()) }
}

struct DisplaySlidersWidget: View {
    let f: DisplayControlFeature
    @ObservedObject var hub: DisplayHub
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hub.displays.isEmpty { Text(hub.isScanning ? "Looking for displays…" : "No displays").foregroundStyle(.secondary) }
            ForEach(hub.displays.prefix(max(1, f.widgetRows))) { Row(f: f, m: $0) }
        }.deskGroup(spacing: 8).padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    private struct Row: View {
        let f: DisplayControlFeature
        @ObservedObject var m: DisplayModel
        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: m.isBuiltin ? "laptopcomputer" : "display").symbolRenderingMode(.hierarchical).frame(width: 18).accessibilityHidden(true)
                Text(m.name).lineLimit(1).font(.caption.weight(.medium)).frame(width: 84, alignment: .leading)
                Image(systemName: "sun.min.fill").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
                Slider(value: Binding(get: { m.brightness }, set: { f.setBrightness($0, on: m) })).controlSize(.small).accessibilityLabel("Brightness of \(m.name)")
                Image(systemName: "sun.max.fill").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .deskSurface(Capsule())
        }
    }
}

struct DisplayControlSettings: View {
    @ObservedObject var f: DisplayControlFeature
    @ObservedObject var hub: DisplayHub
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !f.isRunning { Text("Turn this on to see your displays.").foregroundStyle(.secondary) }
            else if hub.displays.isEmpty { HStack { if hub.isScanning { ProgressView().controlSize(.small) }; Text(hub.isScanning ? "Looking for displays…" : "No displays found").foregroundStyle(.secondary) } }
            ForEach(hub.displays) { DisplayCard(f: f, m: $0) }
            SettingsGroup("Options") {
                SettingsRow("Sync brightness", detail: "Moving one slider sets every display.") { Toggle("Sync brightness", isOn: $f.sync).toggleStyle(.switch) }
                if f.sync { ChoiceRow("Displays that follow", value: $f.syncScope, options: SyncScope.allCases, label: \.title) }
                SettingsRow("Brightness keys", detail: "Control the display under the pointer. Hold ⇧⌥ for quarter steps.") {
                    Toggle("Brightness keys", isOn: $f.handleKeys).toggleStyle(.switch)
                        .onChange(of: f.handleKeys) { if f.isRunning { do { try f.updateKeys() } catch { f.handleKeys = false; Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } } }
                }
                if f.handleKeys { ChoiceRow("Keys and commands control", value: $f.keyTarget, options: BrightnessTarget.allCases, label: \.title) }
                SliderRow("Lowest brightness from keys", value: $f.floor, in: 0...0.5) { $0 < 0.005 ? "0%" : "\(Int(($0 * 100).rounded()))%" }
                SettingsRow("Key step", detail: "How far one press goes: a full step is 1/16, like macOS.") {
                    Picker("Key step", selection: $f.keyStep) { ForEach(BrightnessStep.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                SettingsRow("Dim below the minimum", detail: "After 0%, the keys and the Extra dimming slider darken the picture further. Software only: it does not lower the backlight.") {
                    Toggle("Dim below the minimum", isOn: $f.extraDim).toggleStyle(.switch).onChange(of: f.extraDim) { if !f.extraDim { hub.displays.forEach { $0.setDim(0) } } }
                }
                if f.extraDim {
                    SettingsRow("Dim with", detail: "Colour tables also darken the pointer and are invisible in screenshots. Use the overlay if another app (f.lux, calibration tools) resets them. Displays that ignore colour tables always use the overlay.") {
                        Picker("Dim with", selection: $f.dimMethod) { ForEach(DimMethod.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
                            .onChange(of: f.dimMethod) { hub.dimMethod = f.dimMethod }
                    }
                }
                Button("Look for displays again") { hub.scan() }.disabled(!f.isRunning || hub.isScanning)
            }
            SettingsGroup("Feedback") {
                ToggleRow("Show the level", detail: "A short message with the new brightness after each key press.", isOn: $f.toasts)
                SoundRow("Sound on key press", value: $f.sound)
                DetailSlider("Displays in the notch", value: .double($f.widgetRows), in: 1...6, step: 1) { "\(Int($0))" }
            }
        }
    }
}

struct DisplayCard: View {
    @ObservedObject var f: DisplayControlFeature
    @ObservedObject var m: DisplayModel
    var body: some View {
        SettingsGroup(m.name, footer: m.backend == .software ? "This display does not answer DDC/CI, so brightness only darkens the picture." : nil) {
            SettingsRow("Control") {
                Label(m.backend.rawValue, systemImage: m.isBuiltin ? "laptopcomputer" : "display").symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
            }
            if !m.isBuiltin { DisplayNameField(id: m.id, systemName: m.systemName, current: m.name) }
            SliderRow("Brightness", value: Binding(get: { m.brightness }, set: { f.setBrightness($0, on: m) }), in: 0...1, format: percent)
            if let c = m.contrast { SliderRow("Contrast", value: Binding(get: { c }, set: { m.setContrast($0) }), in: 0...1, format: percent) }
            if let v = m.volume { SliderRow("Volume", value: Binding(get: { v }, set: { m.setVolume($0) }), in: 0...1, format: percent) }
            if f.extraDim { SliderRow("Extra dimming", value: Binding(get: { m.dim }, set: { m.setDim($0) }), in: 0...BrightnessScale.maxDim, format: percent) }
            if m.hasDDC {
                SettingsRow("Input", detail: "Switching away may leave this Mac without a picture on this display.") {
                    Menu(m.input.map { v in InputSource(rawValue: v)?.title ?? String(format: "Input 0x%02X", v) } ?? "Choose") {
                        ForEach(InputSource.allCases) { i in
                            Button(i.title) { if i.rawValue != m.input, confirm("Switch \(m.name) to \(i.title)?", "Use the monitor's own buttons to come back if the picture is gone.", button: "Switch", destructive: false) { m.setInput(i.rawValue) } }
                        }
                    }.fixedSize()
                }
                SettingsRow("Power") {
                    Button("Turn Off…", systemImage: "power") { if confirm("Turn off \(m.name)?", "Some monitors can only be turned on again with their power button.", button: "Turn Off") { m.powerOff() } }.labelStyle(.titleAndIcon)
                }
            }
        }
    }
    private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
}

/// Which display the brightness keys and commands change.
enum BrightnessTarget: String, CaseIterable, Codable, Identifiable {
    case pointer, active, primary
    var id: String { rawValue }
    var title: String { switch self { case .pointer: "Display under the pointer"; case .active: "Display with the active window"; case .primary: "Primary display" } }
    @MainActor func display(in hub: DisplayHub) -> DisplayModel? {
        let s: NSScreen? = switch self { case .pointer: NSScreen.underMouse; case .active: NSScreen.main; case .primary: NSScreen.screens.first }
        return hub.displays.first { $0.id == s?.displayID } ?? hub.underMouse
    }
}

/// Which displays follow when brightness is synced.
enum SyncScope: String, CaseIterable, Codable, Identifiable {
    case all, externalOnly
    var id: String { rawValue }
    var title: String { self == .all ? "Every display" : "External displays only" }
    func includes(builtin: Bool) -> Bool { self == .all || !builtin }
}

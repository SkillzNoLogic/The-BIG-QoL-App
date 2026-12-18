import SwiftUI
import Carbon.HIToolbox
import QoLCore

/// Text for one key press, and the rolling line shown on screen.
struct KeyCaption: Equatable {
    struct Chip: Equatable, Identifiable { let id: Int; var text: String; var count: Int }
    private(set) var chips: [Chip] = []
    private var next = 0, last = 0.0
    var limit = 8
    var pause = 1.5

    static func modifiers(_ f: CGEventFlags) -> String {
        (f.contains(.maskControl) ? "⌃" : "") + (f.contains(.maskAlternate) ? "⌥" : "") + (f.contains(.maskShift) ? "⇧" : "") + (f.contains(.maskCommand) ? "⌘" : "")
    }
    /// `name` is the key's label without modifiers, `typed` what it produces.
    static func text(name: String, typed: String, flags: CGEventFlags, special: Bool) -> String {
        let command = !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
        if command || special { return modifiers(flags) + name }
        let t = typed.trimmingCharacters(in: .controlCharacters)
        return t.isEmpty ? modifiers(flags) + name : t
    }
    static func isShortcut(_ f: CGEventFlags) -> Bool { !f.intersection([.maskCommand, .maskControl]).isEmpty }
    /// Text for a mouse click, with its modifiers.
    static func click(_ t: CGEventType, clicks: Int64, flags: CGEventFlags) -> String {
        let b = t == .rightMouseDown ? "Right click" : t == .otherMouseDown ? "Middle click" : "Click"
        return modifiers(flags) + (clicks == 2 ? "Double-" + b.lowercased() : clicks >= 3 ? "Triple-" + b.lowercased() : b)
    }

    mutating func add(_ s: String, at t: Double) {
        guard !s.isEmpty else { return }
        if t - last > pause { chips = [] }
        last = t
        if let l = chips.last, l.text == s { chips[chips.count - 1].count += 1; return }
        chips.append(Chip(id: next, text: s, count: 1)); next += 1
        if chips.count > limit { chips.removeFirst(chips.count - limit) }
    }
    mutating func clear() { chips = [] }
}

final class KeyOverlay: Feature {
    @Setting("key-overlay.shortcuts-only") var shortcutsOnly = false
    @Setting("key-overlay.size") var size = 28.0
    @Setting("key-overlay.duration") var duration = 1.5
    /// A `ScreenSpot`; "top" and "bottom" are the centred spots.
    @Setting("key-overlay.position") var position = "bottom"
    @Setting("key-overlay.display") var display = DisplayChoice.pointer
    @Setting("key-overlay.max-keys") var maxKeys = 8
    @Setting("key-overlay.text-color") var textColor = CodableColor.white
    @Setting("key-overlay.background") var background = CodableColor.black
    @Setting("key-overlay.opacity") var opacity = 0.78
    @Setting("key-overlay.clicks") var showClicks = false { didSet { if isRunning { do { try register() } catch { fail(error.localizedDescription) } } } }
    @Setting("key-overlay.apps") var apps = AppFilter()
    var spot: ScreenSpot { get { ScreenSpot(rawValue: position) ?? .bottom } set { position = newValue.rawValue } }
    @Published private(set) var caption = KeyCaption()
    private var token: UUID?
    private var panel: FloatingPanel?
    private var hide: DispatchWorkItem?
    var isSecure: () -> Bool = { IsSecureEventInputEnabled() }

    init() {
        super.init(FeatureInfo(id: "key-overlay", title: "Show Keys", summary: "Shows the keys you press on screen, for demos and recordings.",
            icon: "keyboard.badge.eye", category: .input, permissions: [.accessibility], keywords: ["keystroke", "keycastr", "presentation", "screencast"],
            limitations: "Nothing is shown while a password field is active. Keys are never stored."))
    }
    override func start() throws { try register() }
    private func register() throws {
        EventHub.shared.remove(token); token = nil
        let types: [CGEventType] = showClicks ? [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown] : [.keyDown]
        token = try EventHub.shared.add(types, priority: -10) { [weak self] t, e in
            if t == .keyDown { self?.handle(e) } else { self?.click(t, e) }
            return .pass
        }
    }
    func click(_ t: CGEventType, _ e: CGEvent) {
        guard showClicks, !shortcutsOnly || KeyCaption.isShortcut(e.flags), apps.allowsFrontmost() else { return }
        caption.pause = duration; caption.limit = max(maxKeys, 1)
        caption.add(KeyCaption.click(t, clicks: e.getIntegerValueField(.mouseEventClickState), flags: e.flags), at: ProcessInfo.processInfo.systemUptime)
        present()
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil; hide?.cancel(); hide = nil
        panel?.orderOut(nil); panel = nil; caption.clear()
    }
    func handle(_ e: CGEvent) {
        guard !isSecure() else { caption.clear(); panel?.orderOut(nil); return }
        let f = e.flags
        if shortcutsOnly, !KeyCaption.isShortcut(f) { return }
        guard apps.allowsFrontmost() else { return }
        let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
        var n = 0; var buf = [UniChar](repeating: 0, count: 8)
        e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &n, unicodeString: &buf)
        let special = [kVK_Space, kVK_Return, kVK_Tab, kVK_Escape, kVK_Delete, kVK_ForwardDelete, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                       kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown].contains(code) || f.contains(.maskSecondaryFn)
        caption.pause = duration; caption.limit = max(maxKeys, 1)
        caption.add(KeyCaption.text(name: code == kVK_ANSI_KeypadEnter ? "⌤" : Hotkey.name(code), typed: String(utf16CodeUnits: buf, count: min(n, 8)), flags: f, special: special),
                    at: ProcessInfo.processInfo.systemUptime)
        present()
    }
    private func present() {
        guard !Settings.isTesting else { return }
        guard let s = display.screen else { return }
        let size = CGSize(width: min(900, s.visibleFrame.width - (spot == .top || spot == .bottom ? 0 : 40)), height: self.size * 2.4 + 20)
        if panel == nil { panel = FloatingPanel(size: size, level: .screenSaver, clickThrough: true) { [weak self] in if let self { KeyOverlayStrip(f: self) } } }
        panel?.setFrame(CGRect(origin: spot.origin(size, in: s.visibleFrame, side: 20, top: 20, bottom: 40), size: size), display: true)
        panel?.orderFrontRegardless()
        hide?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.panel?.orderOut(nil); self?.caption.clear() } }
        hide = w; DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
    }
    override var settingsView: AnyView? { AnyView(KeyOverlayView(f: self)) }
}
struct KeyOverlayStrip: View {
    @ObservedObject var f: KeyOverlay
    var body: some View {
        HStack(spacing: 6) {
            ForEach(f.caption.chips) { c in
                let shape = RoundedRectangle(cornerRadius: f.size * 0.42, style: .continuous)
                HStack(alignment: .top, spacing: 2) {
                    Text(c.text).font(.system(size: f.size, weight: .semibold, design: .rounded)).lineLimit(1)
                    if c.count > 1 { Text("×\(c.count)").font(.system(size: f.size * 0.5, weight: .medium)).opacity(0.7).contentTransition(.numericText()) }
                }
                .foregroundStyle(f.textColor.color).padding(.horizontal, f.size * 0.45).padding(.vertical, f.size * 0.22)
                // Your colour and opacity over glass: at full opacity it is exactly your colour.
                .background(f.background.color.opacity(f.opacity), in: shape)
                .glassSurface(shape)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .glassGroup(spacing: 6)
        .springAnimation(value: f.caption.chips)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }
    private var alignment: Alignment {
        switch f.spot { case .topLeft, .bottomLeft: .leading; case .topRight, .bottomRight: .trailing; default: .center }
    }
}
private struct KeyOverlayView: View {
    @ObservedObject var f: KeyOverlay
    var body: some View {
        SettingsGroup("What to show") {
            SettingsRow("Only shortcuts", detail: "Skips ordinary typing.") { Toggle("Only shortcuts", isOn: $f.shortcutsOnly).toggleStyle(.switch) }
            ToggleRow(title: "Mouse clicks", detail: "Shows clicks with the keys held, such as ⌘ Click.", isOn: $f.showClicks)
            SettingsRow("Keys at once") { Picker("Keys at once", selection: $f.maxKeys) { ForEach([1, 3, 5, 8, 12], id: \.self) { Text("\($0)").tag($0) } }.frame(width: 70) }
            SliderRow("Stays for", value: $f.duration, in: 0.5...5) { String(format: "%.1f s", $0) }
        }
        SettingsGroup("Appearance") {
            SliderRow("Size", value: $f.size, in: 16...60) { "\(Int($0)) pt" }
            SettingsRow("Text colour") { ColorPicker("Text colour", selection: $f.textColor.asColor, supportsOpacity: false) }
            SettingsRow("Background") { ColorPicker("Background", selection: $f.background.asColor, supportsOpacity: false) }
            SliderRow("Background opacity", value: $f.opacity, in: 0.1...1) { "\(Int(($0 * 100).rounded()))%" }
        }
        SettingsGroup("Position") {
            SpotRow(title: "Place", spot: $f.spot)
            DisplayRow(title: "Display", display: $f.display)
        }
        AppFilterSection(footer: "For example, show keys only in the app you are presenting. The frontmost app counts.", filter: $f.apps)
    }
}

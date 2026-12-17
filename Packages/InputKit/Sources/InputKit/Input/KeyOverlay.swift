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
    @Setting("key-overlay.position") var position = "bottom"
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
    override func start() throws {
        token = try EventHub.shared.add([.keyDown], priority: -10) { [weak self] _, e in self?.handle(e); return .pass }
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil; hide?.cancel(); hide = nil
        panel?.orderOut(nil); panel = nil; caption.clear()
    }
    func handle(_ e: CGEvent) {
        guard !isSecure() else { caption.clear(); panel?.orderOut(nil); return }
        let f = e.flags
        if shortcutsOnly, !KeyCaption.isShortcut(f) { return }
        let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
        var n = 0; var buf = [UniChar](repeating: 0, count: 8)
        e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &n, unicodeString: &buf)
        let special = [kVK_Space, kVK_Return, kVK_Tab, kVK_Escape, kVK_Delete, kVK_ForwardDelete, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                       kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown].contains(code) || f.contains(.maskSecondaryFn)
        caption.pause = duration
        caption.add(KeyCaption.text(name: code == kVK_ANSI_KeypadEnter ? "⌤" : Hotkey.name(code), typed: String(utf16CodeUnits: buf, count: min(n, 8)), flags: f, special: special),
                    at: ProcessInfo.processInfo.systemUptime)
        present()
    }
    private func present() {
        guard !Settings.isTesting else { return }
        guard let s = NSScreen.underMouse else { return }
        let size = CGSize(width: min(900, s.visibleFrame.width), height: self.size * 2.4 + 20)
        if panel == nil { panel = FloatingPanel(size: size, level: .screenSaver, clickThrough: true) { [weak self] in if let self { KeyOverlayStrip(f: self) } } }
        let v = s.visibleFrame
        panel?.setFrame(CGRect(x: v.midX - size.width / 2, y: position == "top" ? v.maxY - size.height - 20 : v.minY + 40, width: size.width, height: size.height), display: true)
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
                HStack(alignment: .top, spacing: 2) {
                    Text(c.text).font(.system(size: f.size, weight: .semibold, design: .rounded)).lineLimit(1)
                    if c.count > 1 { Text("×\(c.count)").font(.system(size: f.size * 0.5, weight: .medium)).opacity(0.7) }
                }
                .foregroundStyle(.white).padding(.horizontal, f.size * 0.4).padding(.vertical, f.size * 0.2)
                .background(.black.opacity(0.78), in: .rect(cornerRadius: f.size * 0.35))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
private struct KeyOverlayView: View {
    @ObservedObject var f: KeyOverlay
    var body: some View {
        SettingsGroup {
            SettingsRow("Only shortcuts", detail: "Skips ordinary typing.") { Toggle("Only shortcuts", isOn: $f.shortcutsOnly).toggleStyle(.switch) }
            SliderRow("Size", value: $f.size, in: 16...60) { "\(Int($0)) pt" }
            SliderRow("Stays for", value: $f.duration, in: 0.5...5) { String(format: "%.1f s", $0) }
            SettingsRow("Position") { Picker("Position", selection: $f.position) { Text("Bottom").tag("bottom"); Text("Top").tag("top") }.pickerStyle(.segmented).frame(width: 150) }
        }
    }
}

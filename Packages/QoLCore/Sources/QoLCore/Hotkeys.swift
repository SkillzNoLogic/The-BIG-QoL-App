import AppKit
import Carbon.HIToolbox
import SwiftUI

public struct Hotkey: Codable, Hashable, Sendable {
    public var keyCode: UInt32
    /// Carbon modifier mask (cmdKey, optionKey, controlKey, shiftKey)
    public var modifiers: UInt32
    public init(_ keyCode: Int, _ mods: NSEvent.ModifierFlags) {
        self.keyCode = UInt32(keyCode)
        var m = 0
        if mods.contains(.command) { m |= cmdKey }
        if mods.contains(.option) { m |= optionKey }
        if mods.contains(.control) { m |= controlKey }
        if mods.contains(.shift) { m |= shiftKey }
        modifiers = UInt32(m)
    }
    public var display: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + Self.name(Int(keyCode))
    }
    public static func name(_ code: Int) -> String {
        let special: [Int: String] = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋", kVK_Delete: "⌫",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_ForwardDelete: "⌦",
            kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
            kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
            kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"]
        if let s = special[code] { return s }
        guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "#\(code)" }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0, len = 0, chars = [UniChar](repeating: 0, count: 4)
        data.withUnsafeBytes { raw in
            _ = UCKeyTranslate(raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                               UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &len, &chars)
        }
        return String(utf16CodeUnits: chars, count: len).uppercased()
    }
}

/// Global hotkeys (Carbon: no permission needed). Every `QoLCommand` is bindable automatically;
/// bindings persist under `hotkey.<commandID>`.
@MainActor
public final class HotkeyCenter: ObservableObject {
    public static let shared = HotkeyCenter()
    @Published public private(set) var conflicts: Set<String> = []
    private var refs: [UInt32: (EventHotKeyRef, @MainActor () -> Void)] = [:]
    private var commandRefs: [String: UInt32] = [:]
    private var next: UInt32 = 1
    private var installed = false
    /// While a recorder is focused, hotkeys are suspended.
    public var isRecording = false { didSet { objectWillChange.send(); syncCommands() } }

    /// nil when the combination is taken. Keep the token and pass it to `unregister`.
    public func register(_ k: Hotkey, _ action: @escaping @MainActor () -> Void) -> UInt32? {
        install()
        var ref: EventHotKeyRef?
        let id = next; next += 1
        guard !Settings.isTesting,
              RegisterEventHotKey(k.keyCode, k.modifiers, EventHotKeyID(signature: 0x514F4C21, id: id),
                                  GetApplicationEventTarget(), 0, &ref) == noErr, let ref else { return nil }
        refs[id] = (ref, action)
        return id
    }
    public func unregister(_ token: UInt32?) {
        guard let token, let r = refs.removeValue(forKey: token) else { return }
        UnregisterEventHotKey(r.0)
    }

    private struct Stored: Codable { var key: Hotkey? }
    public func binding(for c: QoLCommand) -> Hotkey? {
        if let s = Settings.load("hotkey.\(c.id)", as: Stored.self) { return s.key }
        return c.defaultHotkey
    }
    public func bind(_ c: QoLCommand, to k: Hotkey?) {
        Settings.save(Stored(key: k), "hotkey.\(c.id)")
        objectWillChange.send(); syncCommands()
    }
    /// Re-registers the hotkeys of all available commands. The app calls this when features change state.
    public func syncCommands() {
        commandRefs.values.forEach { unregister($0) }
        commandRefs = [:]; var bad = Set<String>()
        guard !isRecording else { return }
        for c in FeatureRegistry.shared.commands {
            guard let k = binding(for: c) else { continue }
            let id = c.id
            if let t = register(k, { FeatureRegistry.shared.run(command: id) }) { commandRefs[c.id] = t } else { bad.insert(c.id) }
        }
        conflicts = bad
    }

    private func install() {
        guard !installed else { return }; installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ in
            var id = EventHotKeyID()
            GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let n = id.id
            MainActor.assumeIsolated { HotkeyCenter.shared.refs[n]?.1() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// Click-to-record field for any hotkey.
public struct HotkeyRecorder: View {
    @Binding var hotkey: Hotkey?
    @State private var recording = false
    @State private var monitor: Any?
    public init(_ hotkey: Binding<Hotkey?>) { _hotkey = hotkey }
    public var body: some View {
        HStack(spacing: 4) {
            Button(recording ? "Type shortcut…" : hotkey?.display ?? "Record") { recording ? end() : begin() }
                .accessibilityLabel("Keyboard shortcut: \(hotkey?.display ?? "none")")
            if hotkey != nil, !recording {
                Button { hotkey = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear shortcut")
            }
        }.onDisappear(perform: end)
    }
    private func begin() {
        recording = true; HotkeyCenter.shared.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            let isF = NSEvent.SpecialKey.f1.rawValue <= Int(e.charactersIgnoringModifiers?.utf16.first ?? 0)
                && Int(e.charactersIgnoringModifiers?.utf16.first ?? 0) <= NSEvent.SpecialKey.f35.rawValue
            if e.keyCode == 53, mods.isEmpty { end(); return nil }
            guard !mods.subtracting(.shift).isEmpty || isF else { NSSound.beep(); return nil }
            hotkey = Hotkey(Int(e.keyCode), mods); end(); return nil
        }
    }
    private func end() {
        guard recording else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil; recording = false; HotkeyCenter.shared.isRecording = false
    }
}

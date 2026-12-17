import AppKit

/// One shared, active CGEventTap for the whole app. Never create your own keyboard/mouse tap: use this.
/// Handlers run synchronously on the main thread for every matching event system-wide: they must be fast.
@MainActor
public final class EventHub {
    public static let shared = EventHub()
    public enum Verdict { case pass, consume }
    public typealias Handler = @MainActor (CGEventType, CGEvent) -> Verdict
    /// Put this in `.eventSourceUserData` of synthetic events; tagged events bypass every handler.
    nonisolated public static let syntheticTag: Int64 = 0x514F4C

    private struct Entry { let id: UUID; let types: Set<CGEventType.RawValue>; let priority: Int; let handler: Handler }
    private var entries: [Entry] = []
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var mask: CGEventMask = 0

    /// Higher priority runs first. Mutate the event in place to modify it. Throws when Accessibility is missing.
    public func add(_ types: [CGEventType], priority: Int = 0, _ handler: @escaping Handler) throws -> UUID {
        let e = Entry(id: UUID(), types: Set(types.map(\.rawValue)), priority: priority, handler: handler)
        entries.append(e)
        entries.sort { $0.priority > $1.priority }
        do { try rebuild() } catch { remove(e.id); throw error }
        return e.id
    }
    public func remove(_ id: UUID?) {
        guard let id else { return }
        entries.removeAll { $0.id == id }
        try? rebuild()
    }

    private func rebuild() throws {
        let want = entries.reduce(CGEventMask(0)) { $1.types.reduce($0) { $0 | (1 << CGEventMask($1)) } }
        guard want != mask || (want != 0 && tap == nil) else { return }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil; source = nil; mask = 0
        guard want != 0 else { return }
        guard !Settings.isTesting else { mask = want; return }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: want, callback: { _, type, event, _ in
            MainActor.assumeIsolated { EventHub.shared.dispatch(type, event) ? Unmanaged.passUnretained(event) : nil }
        }, userInfo: nil) else { throw FeatureError("Could not create an event tap. Check Accessibility access.") }
        tap = t; mask = want
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    /// Returns false when the event was consumed. Public so that tests can feed events.
    public func dispatch(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        guard event.getIntegerValueField(.eventSourceUserData) != Self.syntheticTag else { return true }
        for e in entries where e.types.contains(type.rawValue) {
            if e.handler(type, event) == .consume { return false }
        }
        return true
    }
}

public enum Synth {
    /// Press and release a key. Tagged, so our own handlers ignore it.
    public static func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        guard !Settings.isTesting else { return }
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: EventHub.syntheticTag)
            e.post(tap: .cghidEventTap)
        }
    }
    /// Type arbitrary text into the focused app.
    public static func type(_ text: String) {
        guard !Settings.isTesting else { return }
        for ch in text {
            let u = Array(String(ch).utf16)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                e.setIntegerValueField(.eventSourceUserData, value: EventHub.syntheticTag)
                e.post(tap: .cghidEventTap)
            }
        }
    }
    /// Cmd+V into the focused app.
    public static func paste() { key(9, flags: .maskCommand) }
}

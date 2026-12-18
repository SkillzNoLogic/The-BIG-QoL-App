import AppKit

/// The special keys macOS sends as system-defined events (volume, brightness, play). Decoding is pure.
enum MediaKey {
    // Key types from IOKit's ev_keymap.h.
    static let soundUp: Int32 = 0, soundDown: Int32 = 1, brightnessUp: Int32 = 2, brightnessDown: Int32 = 3
    static let play: Int32 = 16, next: Int32 = 17, previous: Int32 = 18
    /// Subtype of system-defined events that carry these keys.
    static let auxSubtype: Int16 = 8
    /// `CGEventType` of system-defined events (NX_SYSDEFINED); Swift has no case for it.
    static let eventType = CGEventType(rawValue: 14)!

    struct Press: Equatable { var key: Int32; var down: Bool; var isRepeat: Bool }

    static func decode(subtype: Int16, data1: Int) -> Press? {
        guard subtype == auxSubtype else { return nil }
        let key = Int32((data1 & 0xFFFF_0000) >> 16), flags = data1 & 0xFFFF, state = (flags & 0xFF00) >> 8
        guard state == 0xA || state == 0xB else { return nil }
        return Press(key: key, down: state == 0xA, isRepeat: flags & 1 != 0)
    }
    static func data1(_ key: Int32, down: Bool) -> Int { Int(key) << 16 | (down ? 0xA : 0xB) << 8 }

    /// Reads a system-defined event from the tap.
    static func decode(_ e: CGEvent) -> Press? {
        guard let n = NSEvent(cgEvent: e), n.type == .systemDefined else { return nil }
        return decode(subtype: n.subtype.rawValue, data1: n.data1)
    }

    /// Presses and releases a key the way the keyboard does, so macOS shows its own level indicator.
    /// ⌥⇧ makes volume and brightness move in quarter steps. Tagged; needs Accessibility.
    @MainActor static func post(_ key: Int32, fine: Bool = false) {
        let mods: NSEvent.ModifierFlags = fine ? [.option, .shift] : []
        for down in [true, false] {
            guard let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: mods.union(NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)),
                                             timestamp: 0, windowNumber: 0, context: nil, subtype: auxSubtype, data1: data1(key, down: down), data2: -1)?.cgEvent
            else { continue }
            Post.event(e, tap: .cghidEventTap)
        }
    }
}

import AppKit
import SwiftUI
import QoLCore

/// What tells one monitor from another across reconnects. The serial comes from the EDID; many monitors leave it 0.
struct DisplayIdentity: Hashable {
    var vendor: UInt32, model: UInt32, serial: UInt32
    /// macOS's display UUID. Only used when there is no serial; it can change when the monitor moves to another port.
    var uuid: String

    private var base: String { "\(vendor)-\(model)" }
    var serialKey: String? { serial == 0 ? nil : "\(base)-s\(serial)" }
    var uuidKey: String { "\(base)-u\(uuid)" }
    var modelKey: String { base }
    /// Looked up in this order: the most specific name wins.
    var keys: [String] { serialKey.map { [$0] } ?? [uuidKey, modelKey] }
    func isTwin(of o: DisplayIdentity) -> Bool { o.vendor == vendor && o.model == model && o != self }
}

/// Custom names for external monitors. Pure apart from `stored`/`save` and the live lookups at the end.
enum DisplayNames {
    static let settingsKey = "display-control.names"
    static let maxLength = 40

    /// nil: no custom name. An empty stored value hides a model-wide name for one of two serial-less twins.
    static func lookup(_ id: DisplayIdentity, in names: [String: String]) -> String? {
        for k in id.keys { if let n = names[k] { return n.isEmpty ? nil : n } }
        return nil
    }
    static func resolve(_ id: DisplayIdentity, builtin: Bool, fallback: String, in names: [String: String]) -> String {
        builtin ? fallback : lookup(id, in: names) ?? fallback
    }
    static func clean(_ s: String) -> String {
        String(s.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(maxLength))
    }

    /// Stores `name` for `id` (empty or nil clears it). `connected` is every display now attached, `id` included.
    /// With a serial the name follows that one monitor. Without one it covers the model, unless an identical
    /// monitor is attached too: then it is tied to this one's UUID so that the two stay apart.
    static func set(_ name: String?, for id: DisplayIdentity, connected: [DisplayIdentity], in names: inout [String: String]) {
        let n = clean(name ?? "")
        if let k = id.serialKey { names[k] = n.isEmpty ? nil : n; return }
        let twins = connected.contains { $0.isTwin(of: id) }
        if twins {
            // Leave the model-wide name to the twin; an empty value masks it for this one.
            names[id.uuidKey] = n.isEmpty && names[id.modelKey] == nil ? nil : n
        } else {
            names[id.uuidKey] = nil
            names[id.modelKey] = n.isEmpty ? nil : n
        }
    }

    // MARK: Live

    static var stored: [String: String] { Settings.load(settingsKey) ?? [:] }
    static func identity(_ d: CGDirectDisplayID) -> DisplayIdentity {
        DisplayIdentity(vendor: CGDisplayVendorNumber(d), model: CGDisplayModelNumber(d), serial: CGDisplaySerialNumber(d), uuid: DisplayID.uuid(d))
    }
    /// Safe off the main thread.
    static func name(_ d: CGDirectDisplayID, fallback: String) -> String {
        resolve(identity(d), builtin: CGDisplayIsBuiltin(d) != 0, fallback: fallback, in: stored)
    }
    static let changed = Notification.Name("qol.desk.displayNamesChanged")
    @MainActor static func rename(_ d: CGDirectDisplayID, to name: String?) {
        var all = stored
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        set(name, for: identity(d), connected: ids.prefix(Int(n)).map(identity), in: &all)
        Settings.save(all, settingsKey)
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

extension NSScreen {
    /// The name DeskKit shows: the user's own for external monitors, else the system's.
    var deskName: String { DisplayNames.name(displayID, fallback: localizedName) }
}

/// Inline rename for an external display.
struct DisplayNameField: View {
    let id: CGDirectDisplayID, systemName: String, current: String
    @State private var text = ""
    var body: some View {
        SettingsRow("Name", detail: "Shown everywhere instead of “\(systemName)”. Leave empty for the default.") {
            TextField(systemName, text: $text).textFieldStyle(.plain).frame(width: 170).padding(.horizontal, 10).padding(.vertical, 5).glassSurface(Capsule())
                .onSubmit(commit).accessibilityLabel("Name for \(systemName)")
                .onAppear { text = current == systemName ? "" : current }
                .onChange(of: current) { text = current == systemName ? "" : current }
                .onDisappear { if DisplayNames.clean(text) != (current == systemName ? "" : current) { commit() } }
        }
    }
    private func commit() { DisplayNames.rename(id, to: text) }
}

import AppKit
import SwiftUI
import ApplicationServices
import Carbon.HIToolbox
import QoLCore

/// Pure decisions of the Finder shortcuts, kept apart from the event tap so that they can be tested.
enum FinderKeys {
    enum Key: Equatable { case cut, paste, rename, other }
    /// What to do once the focused element is known.
    enum Action: Equatable { case replay, copyForCut, move, rename }

    static func classify(keyCode: Int64, flags: CGEventFlags, autorepeat: Bool) -> Key {
        guard !autorepeat else { return .other }
        let m = flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        switch (Int(keyCode), m) {
        case (kVK_ANSI_X, .maskCommand): return .cut
        case (kVK_ANSI_V, .maskCommand): return .paste
        case (kVK_F2, []): return .rename
        default: return .other
        }
    }

    /// Whether the tap takes the key. Cheap checks only: it runs for every key press while the feature is on.
    static func intercept(_ k: Key, finderInFront: Bool, cutPaste: Bool, rename: Bool, cut: FinderCut, changeCount: Int) -> Bool {
        guard finderInFront else { return false }
        switch k {
        case .cut: return cutPaste
        case .paste: return cutPaste && cut.shouldMove(changeCount: changeCount)
        case .rename: return rename
        case .other: return false
        }
    }

    /// After interception: while a name or the search field is being edited the key goes through unchanged.
    static func action(_ k: Key, editingText: Bool) -> Action {
        if editingText { return .replay }
        switch k {
        case .cut: return .copyForCut
        case .paste: return .move
        case .rename: return .rename
        case .other: return .replay
        }
    }

    /// The text-field guard. When Accessibility gives no answer we assume text is being edited and stay out of the way.
    static func isEditingText(role: String?, subrole: String?, editable: Bool?) -> Bool {
        guard let role else { return true }
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return true }
        if subrole == "AXSearchField" || subrole == "AXSecureTextField" { return true }
        return editable == true
    }
}

/// Cut and paste for files: ⌘X copies the selection and remembers it; the next ⌘V moves it, as long as nothing else was copied in between.
struct FinderCut: Equatable {
    /// Pasteboard change count of the copied selection.
    private(set) var armed: Int?
    private(set) var armedAt: Date?
    mutating func copied(changeCount: Int, holdsFiles: Bool, at now: Date = Date()) { armed = holdsFiles ? changeCount : nil; armedAt = holdsFiles ? now : nil }
    /// A cut older than `limit` seconds is forgotten; 0 keeps it until something else is copied.
    mutating func expire(after limit: TimeInterval, now: Date = Date()) { if limit > 0, let t = armedAt, now.timeIntervalSince(t) > limit { cancel() } }
    func shouldMove(changeCount: Int) -> Bool { armed != nil && armed == changeCount }
    mutating func moved() { armed = nil; armedAt = nil }
    /// Something else on the clipboard ends the cut.
    mutating func observe(changeCount: Int) { if let a = armed, a != changeCount { armed = nil; armedAt = nil } }
    mutating func cancel() { armed = nil; armedAt = nil }

    static func holdsFiles(_ types: [String]) -> Bool { types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) || types.contains("NSFilenamesPboardType") }
}

@MainActor final class FinderShortcutsFeature: Feature {
    @Setting("finder-shortcuts.cutPaste") var cutPaste = true
    @Setting("finder-shortcuts.renameF2") var renameF2 = true
    @Setting("finder-shortcuts.notify") var notify = true
    @Setting("finder-shortcuts.cutTimeout") var cutTimeout = 0.0
    @Setting("finder-shortcuts.sound") var sound = false
    @Published private(set) var cut = FinderCut()
    private let pasteboard: NSPasteboard
    private var tap: UUID?
    private var work: Task<Void, Never>?
    static let finder = "com.apple.finder"

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        super.init(FeatureInfo(id: "finder-shortcuts", title: "Finder Shortcuts", summary: "Cut and paste files in Finder with ⌘X and ⌘V, and rename the selection with F2. Only while Finder is in front; keys typed into a name or search field are left alone.",
            icon: "folder.badge.gearshape", category: .productivity, risk: .caution, permissions: [.accessibility], keywords: ["cut", "move", "rename", "f2", "windows"],
            limitations: "Finder itself cannot cut files, so ⌘X copies them and the next ⌘V uses Finder's own Move (⌥⌘V); copying anything else in between cancels the move. Files are never moved until you paste. F2 sends Return, which is Finder's rename key; on most Mac keyboards F2 needs the fn key unless “Use F1, F2, etc. keys as standard function keys” is on."))
    }

    override func start() throws {
        cut.cancel()
        tap = try EventHub.shared.add([.keyDown]) { [weak self] _, e in self?.handle(e) ?? .pass }
    }
    override func stop() { EventHub.shared.remove(tap); tap = nil; work?.cancel(); work = nil; cut.cancel() }

    private func handle(_ e: CGEvent) -> EventHub.Verdict {
        let k = FinderKeys.classify(keyCode: e.getIntegerValueField(.keyboardEventKeycode), flags: e.flags, autorepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        guard k != .other else { return .pass }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.finder
        let count = pasteboard.changeCount
        cut.observe(changeCount: count); cut.expire(after: cutTimeout)
        guard FinderKeys.intercept(k, finderInFront: front, cutPaste: cutPaste, rename: renameF2, cut: cut, changeCount: count) else { return .pass }
        // Asking Finder what has the focus can take a moment, so it happens off the tap; the key is replayed if it was not ours.
        work = Task { [weak self] in
            let editing = await FinderFocus.isEditingText()
            guard let self, !Task.isCancelled else { return }
            self.perform(FinderKeys.action(k, editingText: editing), key: k)
        }
        return .consume
    }

    private func perform(_ a: FinderKeys.Action, key: FinderKeys.Key) {
        switch a {
        case .replay:
            switch key {
            case .cut: Synth.key(CGKeyCode(kVK_ANSI_X), flags: .maskCommand)
            case .paste: Synth.key(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            case .rename: Synth.key(CGKeyCode(kVK_F2))
            case .other: break
            }
        case .rename: Synth.key(CGKeyCode(kVK_Return))
        case .move:
            cut.moved()
            Synth.key(CGKeyCode(kVK_ANSI_V), flags: [.maskCommand, .maskAlternate])
            if sound { NSSound(named: "Pop")?.play() }
        case .copyForCut:
            let before = pasteboard.changeCount
            Synth.key(CGKeyCode(kVK_ANSI_C), flags: .maskCommand)
            work = Task { [weak self] in
                for _ in 0..<40 {
                    guard let self, !Task.isCancelled else { return }
                    if self.pasteboard.changeCount != before { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                guard let self, !Task.isCancelled, self.pasteboard.changeCount != before else { return }
                self.noteCopied()
                if self.cut.armed != nil, self.notify {
                    let n = self.pasteboard.pasteboardItems?.count ?? 0
                    Toast.show("Cut \(n) item\(n == 1 ? "" : "s"). Press ⌘V in the destination folder to move", icon: "scissors")
                }
            }
        }
    }

    func cancelCut() { cut.cancel() }
    /// Test hook: what the tap would do with a key, given the clipboard as it is now.
    func wouldIntercept(_ k: FinderKeys.Key, finderInFront: Bool) -> Bool {
        cut.observe(changeCount: pasteboard.changeCount); cut.expire(after: cutTimeout)
        return FinderKeys.intercept(k, finderInFront: finderInFront, cutPaste: cutPaste, rename: renameF2, cut: cut, changeCount: pasteboard.changeCount)
    }
    func noteCopied() { cut.copied(changeCount: pasteboard.changeCount, holdsFiles: FinderCut.holdsFiles((pasteboard.types ?? []).map(\.rawValue))) }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "finder-shortcuts.cancel-cut", title: "Cancel Finder Cut", subtitle: "Forgets the files cut with ⌘X; ⌘V copies again.", icon: "scissors") { [weak self] in
            self?.cancelCut(); Toast.show("Cut cancelled", icon: "scissors") }]
    }
    override var settingsView: AnyView? { AnyView(FinderShortcutsSettings(f: self)) }
}

/// The focused element of the front app, asked off the main thread with a short timeout.
enum FinderFocus {
    static func isEditingText() async -> Bool {
        guard !Settings.isTesting else { return true }
        return await Task.detached(priority: .userInitiated) {
            let sys = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sys, 0.25)
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &v) == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
                return FinderKeys.isEditingText(role: nil, subrole: nil, editable: nil)
            }
            let e = v as! AXUIElement
            AXUIElementSetMessagingTimeout(e, 0.25)
            func string(_ a: String) -> String? { var r: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &r) == .success ? r as? String : nil }
            var ed: CFTypeRef?
            let editable = AXUIElementCopyAttributeValue(e, "AXEditable" as CFString, &ed) == .success ? (ed as? Bool) : nil
            return FinderKeys.isEditingText(role: string(kAXRoleAttribute), subrole: string(kAXSubroleAttribute), editable: editable)
        }.value
    }
}

struct FinderShortcutsSettings: View {
    @ObservedObject var f: FinderShortcutsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Keys", footer: "Both work only while Finder is in front, and never while you are typing a name or a search.") {
                Toggle("⌘X then ⌘V moves files", isOn: $f.cutPaste)
                Toggle("F2 renames the selected item", isOn: $f.renameF2)
                if f.cut.armed != nil { HStack { Label("Files are waiting to be moved", systemImage: "scissors").font(.caption).symbolEffect(.pulse); Spacer(); Button("Cancel") { f.cancelCut() }.glassButtonStyle().controlSize(.small) }.transition(.opacity) }
            }
            SettingsGroup("Cut and paste") {
                SettingsRow("Forget a cut after", detail: "After this, ⌘V copies again instead of moving.") { Picker("", selection: $f.cutTimeout) { Text("Never").tag(0.0); Text("1 minute").tag(60.0); Text("5 minutes").tag(300.0); Text("15 minutes").tag(900.0); Text("1 hour").tag(3600.0) }.frame(width: 120) }
                Toggle("Show a message after ⌘X", isOn: $f.notify)
                Toggle("Play a sound when files are moved", isOn: $f.sound)
            }.disabled(!f.cutPaste)
        }
    }
}

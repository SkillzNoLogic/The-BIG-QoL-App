import AppKit
import SwiftUI
import Vision
import Carbon.HIToolbox
import QoLCore

@MainActor final class ClipboardFeature: Feature {
    @Setting("clipboard.maxItems") var maxItems = 300.0
    @Setting("clipboard.maxDays") var maxDays = 30.0
    @Setting("clipboard.saveImages") var saveImages = true
    @Setting("clipboard.ocr") var ocr = true
    @Setting("clipboard.clearOnQuit") var clearOnQuit = false
    @Setting("clipboard.plainByDefault") var plainByDefault = false
    @Setting("clipboard.denied") var denied = ["com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.keychainaccess", "com.apple.Passwords", "com.dashlane.Dashlane", "com.lastpass.LastPass",
                                               "org.keepassxc.keepassxc", "in.sinew.Enpass-Desktop", "me.proton.pass.electron"]
    @Published private(set) var entries: [ClipEntry] = []
    @Published var stackMode = false
    @Published private(set) var stack: [UUID] = []
    @Published private(set) var pausedUntil: Date?

    private(set) var store: ClipboardStore?
    private let directory: URL
    private let pasteboard: NSPasteboard
    private var timer: Timer?, seen = 0, lastPrune = Date.distantPast
    private let panel = PanelHost()
    private var monitor: Any?
    private(set) lazy var list = ClipboardListModel(self)

    init(directory: URL = Settings.supportDirectory.appendingPathComponent("Clipboard", isDirectory: true), pasteboard: NSPasteboard = .general) {
        self.directory = directory; self.pasteboard = pasteboard
        super.init(FeatureInfo(id: "clipboard", title: "Clipboard History", summary: "Keeps what you copy so that you can search and paste it later. Everything stays on this Mac in a folder only your account can read.", icon: "doc.on.clipboard", category: .productivity,
            risk: .caution, keywords: ["copy", "paste", "history", "ocr"],
            limitations: "Privacy: anything you copy is stored, unencrypted apart from FileVault. Data marked as a password is skipped, but not every app marks it. Pasting into other apps needs Accessibility access. macOS may ask whether BigQoL may read the clipboard."))
        panel.onClose = { [weak self] in self?.removeMonitor() }
    }

    override func start() throws {
        let s = ClipboardStore(directory: directory); s.load()
        store = s; prune(); publish()
        seen = pasteboard.changeCount
        guard !Settings.isTesting else { return }
        // macOS has no notification for clipboard changes; comparing a counter costs next to nothing.
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 0.2; RunLoop.main.add(t, forMode: .common); timer = t
    }
    override func stop() {
        timer?.invalidate(); timer = nil; panel.close()
        if clearOnQuit { store?.clear(keepPinned: true) }
        store?.flush(); store = nil; entries = []; stack = []; stackMode = false; pausedUntil = nil
    }
    private func publish() { entries = store?.entries ?? []; stack.removeAll { id in !entries.contains { $0.id == id } } }
    private func prune() { store?.prune(maxItems: Int(maxItems), maxDays: Int(maxDays)); lastPrune = Date() }

    func tick() {
        guard pasteboard.changeCount != seen else { return }
        seen = pasteboard.changeCount
        if TextBridge.isBorrowing { return }
        if let p = pausedUntil { if p > Date() { return }; pausedUntil = nil }
        let front = NSWorkspace.shared.frontmostApplication
        capture(from: front?.bundleIdentifier, name: front?.localizedName)
    }
    func capture(from bundleID: String?, name: String?) {
        guard let store, !(bundleID.map { denied.contains($0) } ?? false), let c = ClipContent.read(pasteboard, images: saveImages) else { return }
        do {
            let e = try store.add(c, app: name)
            if stackMode { stack.append(e.id) }
            prune(); publish()
            if c.kind == .image, ocr, e.text.isEmpty, let d = c.blob { recognise(d, for: e.id) }
        } catch { Toast.show("Clipboard history: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
    }
    private func recognise(_ d: Data, for id: UUID) {
        Task { [weak self] in
            let t = await OCR.text(in: d)
            guard let self, !t.isEmpty else { return }
            self.store?.update(id) { $0.text = t }; self.publish()
        }
    }

    // MARK: use

    func search(_ q: String, kind: ClipEntry.Kind? = nil) -> [ClipEntry] { ClipboardStore.search(entries, q, kind: kind) }
    @discardableResult func copy(_ e: ClipEntry, plain: Bool = false) -> Bool {
        let ok = store?.write(e, to: pasteboard, plain: plain) ?? false
        if !ok { Toast.show(e.kind == .files ? "These files no longer exist" : "This entry has no text", icon: "exclamationmark.triangle") }
        return ok
    }
    func paste(_ e: ClipEntry, plain: Bool? = nil) {
        panel.close()
        guard copy(e, plain: plain ?? plainByDefault) else { return }
        sendPaste()
    }
    private func sendPaste() {
        guard Permissions.shared.isGranted(.accessibility) else { Toast.show("Copied. Press ⌘V, or allow Accessibility to paste directly.", icon: "doc.on.doc"); return }
        Task { await TextBridge.modifiersReleased(); try? await Task.sleep(for: .milliseconds(60)); Synth.paste() }
    }
    func merge(_ ids: [UUID], separator: String = "\n") {
        let t = ids.compactMap { id in entries.first { $0.id == id }?.text.nilIfEmpty }.joined(separator: separator)
        panel.close()
        guard !t.isEmpty else { return }
        pasteboard.copyText(t); sendPaste()
    }
    func pasteNext() {
        guard let id = stack.first, let e = entries.first(where: { $0.id == id }) else { Toast.show("The paste stack is empty", icon: "square.stack"); return }
        stack.removeFirst(); paste(e)
        if stack.isEmpty { stackMode = false; Toast.show("Paste stack finished", icon: "square.stack") }
    }
    func toggleStack() { stackMode.toggle(); stack = []; Toast.show(stackMode ? "Paste stack on: copy several things, then paste them in order" : "Paste stack off", icon: "square.stack") }
    func pin(_ e: ClipEntry) { store?.update(e.id) { $0.pinned.toggle() }; publish() }
    func delete(_ ids: Set<UUID>) { store?.remove(ids); publish() }
    func clear(keepPinned: Bool) { store?.clear(keepPinned: keepPinned); publish() }
    func askClear() {
        if confirm("Clear clipboard history?", "\(entries.filter { !$0.pinned }.count) entries are deleted for good. Pinned entries stay.", button: "Clear") { clear(keepPinned: true) }
    }
    func pause(_ minutes: Double) { pausedUntil = minutes > 0 ? Date().addingTimeInterval(minutes * 60) : nil }

    func showPanel() {
        if panel.isOpen { panel.close(); return }
        list.reset()
        panel.show(CGSize(width: 760, height: 460)) { ClipboardPanel(f: self, m: list) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, let w = self.panel.window, e.window === w else { return e }
            if (w.firstResponder as? NSTextView)?.hasMarkedText() == true { return e }
            return self.list.key(Int(e.keyCode), e.charactersIgnoringModifiers?.lowercased() ?? "", e.modifierFlags) ? nil : e
        }
    }
    func closePanel() { panel.close() }
    private func removeMonitor() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "clipboard.show", title: "Show Clipboard History", icon: "doc.on.clipboard", keywords: ["paste"], defaultHotkey: Hotkey(kVK_ANSI_V, [.command, .shift])) { [weak self] in self?.showPanel() },
         QoLCommand(id: "clipboard.stack", title: "Start or Stop Paste Stack", icon: "square.stack") { [weak self] in self?.toggleStack() },
         QoLCommand(id: "clipboard.paste-next", title: "Paste Next From Stack", icon: "square.stack.3d.down.right") { [weak self] in self?.pasteNext() },
         QoLCommand(id: "clipboard.pause", title: "Pause Clipboard History for 5 Minutes", icon: "pause.circle") { [weak self] in self?.pause(5); Toast.show("Clipboard history paused", icon: "pause.circle") },
         QoLCommand(id: "clipboard.clear", title: "Clear Clipboard History", subtitle: "Deletes all entries that are not pinned.", icon: "trash", isDestructive: true) { [weak self] in self?.askClear() }]
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "clipboard.recent", title: "Clipboard", icon: "doc.on.clipboard", size: .medium) { ClipboardWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(ClipboardSettings(f: self)) }
}

enum OCR {
    static func text(in image: Data) async -> String {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .utility).async {
                let r = VNRecognizeTextRequest(); r.recognitionLevel = .accurate; r.automaticallyDetectsLanguage = true
                try? VNImageRequestHandler(data: image).perform([r])
                c.resume(returning: (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n"))
            }
        }
    }
}

/// Selection and keyboard handling of the history window.
@MainActor final class ClipboardListModel: ObservableObject {
    unowned let f: ClipboardFeature
    @Published var query = "" { didSet { index = 0 } }
    @Published var kind: ClipEntry.Kind? { didSet { index = 0 } }
    @Published var index = 0
    @Published var marked: [UUID] = []
    init(_ f: ClipboardFeature) { self.f = f }
    var items: [ClipEntry] { f.search(query, kind: kind) }
    var current: ClipEntry? { let i = items; return i.indices.contains(index) ? i[index] : i.last }
    func reset() { query = ""; kind = nil; index = 0; marked = [] }
    func toggleMark(_ e: ClipEntry) { if let i = marked.firstIndex(of: e.id) { marked.remove(at: i) } else { marked.append(e.id) } }

    func key(_ code: Int, _ chars: String, _ mods: NSEvent.ModifierFlags) -> Bool {
        let m = mods.intersection([.command, .option, .control, .shift]), n = items.count
        switch (code, m) {
        case (kVK_DownArrow, []): if n > 0 { index = min(index + 1, n - 1) }; return true
        case (kVK_UpArrow, []): index = max(index - 1, 0); return true
        case (kVK_DownArrow, .shift), (kVK_UpArrow, .shift): if let c = current { toggleMark(c); index = max(0, min(n - 1, index + (code == kVK_DownArrow ? 1 : -1))) }; return true
        case (kVK_Return, []): marked.count > 1 ? f.merge(marked) : current.map { f.paste($0) }; return true
        case (kVK_Return, .option): current.map { f.paste($0, plain: true) }; return true
        case (kVK_Return, .command): if let c = current, f.copy(c) { f.closePanel() }; return true
        case (kVK_Delete, .command): if let c = current { f.delete(marked.isEmpty ? [c.id] : Set(marked)); marked = []; index = min(index, max(0, n - 2)) }; return true
        default: break
        }
        guard m == .command else { return false }
        if chars == "p" { current.map(f.pin); return true }
        if let d = Int(chars), (1...9).contains(d) { let i = items; if i.indices.contains(d - 1) { f.paste(i[d - 1]) }; return true }
        return false
    }
}

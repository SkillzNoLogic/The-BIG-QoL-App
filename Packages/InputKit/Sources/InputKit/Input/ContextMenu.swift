import SwiftUI
import QoLCore

enum FinderAction: String, Codable, CaseIterable {
    case copyPath, copyName, openTerminal, newTextFile
    var title: String {
        switch self { case .copyPath: "Copy Path"; case .copyName: "Copy Name"; case .openTerminal: "Open in Terminal"; case .newTextFile: "New Text File" }
    }
    var icon: String {
        switch self { case .copyPath: "doc.on.clipboard"; case .copyName: "textformat"; case .openTerminal: "terminal"; case .newTextFile: "doc.badge.plus" }
    }
}

enum FinderFiles {
    /// Selected items, or the front window's folder when nothing is selected. One path per line, folder first.
    static let script = """
    tell application "Finder"
        set out to ""
        try
            set out to POSIX path of (insertion location as alias)
        end try
        repeat with i in (get selection)
            set out to out & linefeed & POSIX path of (i as alias)
        end repeat
        return out
    end tell
    """
    static func parse(_ s: String) -> (folder: String?, selection: [String]) {
        var lines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard let first = lines.first else { return (nil, []) }
        return (first.isEmpty ? nil : first, lines.dropFirst().filter { !$0.isEmpty }.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 })
    }
    static func uniqueURL(in folder: URL, base: String, ext: String, exists: (URL) -> Bool) -> URL {
        var n = 1
        while true {
            let u = folder.appendingPathComponent(n == 1 ? "\(base).\(ext)" : "\(base) \(n).\(ext)")
            if !exists(u) { return u }
            n += 1
        }
    }
    /// Keeps a file name usable: no slashes or colons, never empty.
    static func cleanName(_ s: String, fallback: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return t.isEmpty || t.hasPrefix(".") ? fallback : t
    }
    static func createTextFile(in folder: URL, base: String = "Untitled", ext: String = "txt") throws -> URL {
        let e = cleanName(ext.hasPrefix(".") ? String(ext.dropFirst()) : ext, fallback: "txt")
        let u = uniqueURL(in: folder, base: cleanName(base, fallback: "Untitled"), ext: e) { FileManager.default.fileExists(atPath: $0.path) }
        try Data().write(to: u, options: .withoutOverwriting)
        return u
    }
    /// The folder a terminal should open in for a selected item.
    static func directory(for path: String) -> String {
        var d: ObjCBool = false
        let isDir = FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue && !path.hasSuffix(".app")
        return isDir ? path : (path as NSString).deletingLastPathComponent
    }
}

final class ContextMenu: Feature {
    struct Item: Codable, Identifiable, Equatable {
        enum Kind: Codable, Hashable { case finder(FinderAction), action(UserAction), separator }
        var id = UUID(); var kind: Kind
        @MainActor var title: String { switch kind { case .finder(let f): f.title; case .action(let a): a.title; case .separator: "Separator" } }
    }
    enum Trigger: String, Codable, CaseIterable {
        case option, control, command, shift, optionCommand
        var title: String { switch self { case .option: "⌥"; case .control: "⌃"; case .command: "⌘"; case .shift: "⇧"; case .optionCommand: "⌥⌘" } }
        var flags: CGEventFlags {
            switch self { case .option: .maskAlternate; case .control: .maskControl; case .command: .maskCommand; case .shift: .maskShift; case .optionCommand: [.maskAlternate, .maskCommand] }
        }
    }
    @Setting("context-menu.trigger") var trigger = Trigger.option
    @Setting("context-menu.items") var items: [Item] = [Item(kind: .finder(.copyPath)), Item(kind: .finder(.openTerminal)), Item(kind: .finder(.newTextFile))]
    enum MenuButton: String, Codable, CaseIterable { case right, middle }
    @Setting("context-menu.button") var button = MenuButton.right { didSet { if isRunning, oldValue != button { stop(); do { try start() } catch { fail(error.localizedDescription) } } } }
    @Setting("context-menu.apps") var apps = AppFilter()
    @Setting("context-menu.icons") var icons = true
    /// Bundle identifier of the app “Open in Terminal” uses.
    @Setting("context-menu.terminal") var terminal = "com.apple.Terminal"
    @Setting("context-menu.file-name") var fileName = "Untitled"
    @Setting("context-menu.file-ext") var fileExtension = "txt"
    private var token: UUID?
    private var swallowUp = false
    private var target: MenuTarget?
    var present: ((CGPoint) -> Void)?

    init() {
        super.init(FeatureInfo(id: "context-menu", title: "Quick Menu", summary: "Your own menu anywhere, with a modifier key and a right click.",
            icon: "contextualmenu.and.cursorarrow", category: .input, permissions: [.accessibility], keywords: ["right click", "finder", "copy path", "terminal", "new file"],
            limitations: "Finder items ask once for permission to control Finder."))
    }
    override func start() throws {
        let types: [CGEventType] = button == .right ? [.rightMouseDown, .rightMouseDragged, .rightMouseUp] : [.otherMouseDown, .otherMouseDragged, .otherMouseUp]
        token = try EventHub.shared.add(types, priority: 60) { [weak self] t, e in self?.handle(t, e) ?? .pass }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; swallowUp = false; target?.menu?.cancelTracking(); target = nil }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "context-menu.show", title: "Show Quick Menu", icon: "contextualmenu.and.cursorarrow") { [weak self] in self?.show() }]
    }
    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let isOther = t == .otherMouseDown || t == .otherMouseUp || t == .otherMouseDragged
        if isOther, e.getIntegerValueField(.mouseEventButtonNumber) != 2 { return .pass }
        guard t == .rightMouseDown || t == .otherMouseDown else {
            guard swallowUp else { return .pass }
            if t == .rightMouseUp || t == .otherMouseUp { swallowUp = false }
            return .consume
        }
        swallowUp = false
        guard e.flags.intersection([.maskAlternate, .maskControl, .maskCommand, .maskShift]) == trigger.flags, !items.isEmpty, apps.allowsFrontmost() else { return .pass }
        swallowUp = true
        let p = e.location
        // The menu runs its own loop; opening it inside the tap callback would block every event.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { if let self { self.present?(p) ?? self.show() } } }
        return .consume
    }
    private func show() {
        guard !Settings.isTesting else { return }
        let t = MenuTarget(); let m = NSMenu(); m.autoenablesItems = false
        for i in items {
            if case .separator = i.kind { m.addItem(.separator()); continue }
            let n = NSMenuItem(title: i.title, action: #selector(MenuTarget.pick(_:)), keyEquivalent: "")
            n.target = t; n.representedObject = i.id
            if icons, case .finder(let a) = i.kind { n.image = NSImage(systemSymbolName: a.icon, accessibilityDescription: nil) }
            if icons, case .action(.app(let p)) = i.kind { let g = NSWorkspace.shared.icon(forFile: p); g.size = CGSize(width: 16, height: 16); n.image = g }
            m.addItem(n)
        }
        t.menu = m; t.run = { [weak self] id in if let i = self?.items.first(where: { $0.id == id }) { self?.run(i) } }
        target = t
        m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        target = nil
    }
    private final class MenuTarget: NSObject {
        var menu: NSMenu?; var run: ((UUID) -> Void)?
        @objc func pick(_ i: NSMenuItem) { if let id = i.representedObject as? UUID { let r = run; DispatchQueue.main.async { r?(id) } } }
    }
    private func run(_ i: Item) {
        switch i.kind {
        case .separator: break
        case .action(let a): a.perform()
        case .finder(let a): Task { await finder(a) }
        }
    }
    private func finder(_ a: FinderAction) async {
        let r = await Shell.appleScript(FinderFiles.script)
        guard r.ok else {
            let denied = r.stderr.contains("-1743")
            Toast.show(denied ? "Allow controlling Finder in Privacy & Security › Automation" : "Finder did not answer", icon: "exclamationmark.triangle"); return
        }
        let (folder, selection) = FinderFiles.parse(r.stdout)
        let paths = selection.isEmpty ? [folder].compactMap { $0 } : selection
        guard let first = paths.first else { Toast.show("Nothing is selected in Finder", icon: "exclamationmark.triangle"); return }
        switch a {
        case .copyPath: copy(paths.joined(separator: "\n"), "Path copied")
        case .copyName: copy(paths.map { ($0 as NSString).lastPathComponent }.joined(separator: "\n"), "Name copied")
        case .openTerminal:
            let app = terminal.isEmpty ? "com.apple.Terminal" : terminal
            let r = await Shell.run("/usr/bin/open", ["-b", app, FinderFiles.directory(for: first)])
            if !r.ok { Toast.show("\(AppNames.name(app)) could not be opened", icon: "exclamationmark.triangle") }
        case .newTextFile:
            guard let folder else { Toast.show("Open a folder in Finder first", icon: "exclamationmark.triangle"); return }
            do { NSWorkspace.shared.activateFileViewerSelecting([try FinderFiles.createTextFile(in: URL(fileURLWithPath: folder, isDirectory: true), base: fileName, ext: fileExtension)]) }
            catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
        }
    }
    private func copy(_ s: String, _ message: String) { Clip.copy(s); Toast.show(message, icon: "doc.on.clipboard") }
    override var settingsView: AnyView? { AnyView(ContextMenuView(f: self)) }
}

/// Clipboard writes. Does nothing in tests.
@MainActor enum Clip {
    /// Text on the clipboard now; nil in tests.
    static func text() -> String? { Settings.isTesting ? nil : NSPasteboard.general.string(forType: .string) }
    static func copy(_ s: String) { guard !Settings.isTesting else { return }; let p = NSPasteboard.general; p.clearContents(); p.setString(s, forType: .string) }
    static func copy(_ png: Data, _ image: NSImage) {
        guard !Settings.isTesting else { return }
        let p = NSPasteboard.general; p.clearContents(); p.setData(png, forType: .png)
        if let t = image.tiffRepresentation { p.setData(t, forType: .tiff) }
    }
}

private struct ContextMenuView: View {
    @ObservedObject var f: ContextMenu
    var body: some View {
        SettingsGroup("Opening the menu") {
            TabsRow(title: "Button", selection: $f.button, items: [(ContextMenu.MenuButton.right, "Right", nil), (.middle, "Middle", nil)])
            TabsRow(title: "Hold while clicking", selection: $f.trigger, items: ContextMenu.Trigger.allCases.map { ($0, $0.title, nil) })
        }
        SettingsGroup("Items") {
            if f.items.isEmpty { EmptyStateView("The menu is empty", message: "Add Finder actions, apps, links, commands or separators.", symbol: "contextualmenu.and.cursorarrow").listRowTransition() }
            ForEach($f.items) { $i in
                HStack {
                    switch i.kind {
                    case .finder(let a): Label(a.title, systemImage: a.icon)
                    case .separator: Text("Separator").foregroundStyle(.secondary)
                    case .action(let a): ActionPicker(action: Binding(get: { a }, set: { i.kind = .action($0) }))
                    }
                    Spacer()
                    HStack(spacing: 2) {
                        Button { move(i.id, -1) } label: { Image(systemName: "chevron.up").frame(width: 16, height: 16) }.disabled(f.items.first?.id == i.id).accessibilityLabel("Move up")
                        Button { move(i.id, 1) } label: { Image(systemName: "chevron.down").frame(width: 16, height: 16) }.disabled(f.items.last?.id == i.id).accessibilityLabel("Move down")
                    }
                    .buttonStyle(.pressable).foregroundStyle(.secondary)
                    RemoveButton("Remove \(i.title)") { f.items.removeAll { $0.id == i.id } }
                }
                .insetRow().listRowTransition()
            }
            Menu {
                ForEach(FinderAction.allCases, id: \.self) { a in Button(a.title) { add(.finder(a)) } }
                Divider()
                Button("App, Link or Command") { add(.action(.none)) }
                Button("Separator") { add(.separator) }
            } label: { Label("Add Item", systemImage: "plus") }
            .fixedSize()
        }
        .springAnimation(value: f.items.map(\.id))
        SettingsGroup("Finder items") {
            SettingsRow("Open in Terminal uses") {
                Menu(AppNames.name(f.terminal)) {
                    Button("Terminal") { f.terminal = "com.apple.Terminal" }
                    Button("Other App…") { if let id = pickBundleID() { f.terminal = id } }
                }.frame(width: 160)
            }
            SettingsRow("New file name") {
                HStack(spacing: 4) {
                    TextField("Name", text: $f.fileName, prompt: Text("Untitled")).textFieldStyle(.roundedBorder).frame(width: 110)
                    Text(".")
                    TextField("Extension", text: $f.fileExtension, prompt: Text("txt")).textFieldStyle(.roundedBorder).frame(width: 60)
                }
            }
        }
        AppFilterSection(footer: "Elsewhere the click goes to the app as usual. The frontmost app counts.", filter: $f.apps)
    }
    private func add(_ k: ContextMenu.Item.Kind) { Motion.animate { f.items.append(.init(kind: k)) } }
    private func move(_ id: UUID, _ d: Int) {
        guard let i = f.items.firstIndex(where: { $0.id == id }), f.items.indices.contains(i + d) else { return }
        Motion.animate { f.items.swapAt(i, i + d) }
    }
}

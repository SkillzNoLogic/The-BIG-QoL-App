import SwiftUI
import AppKit
import QoLCore

// MARK: Quick note

@MainActor
final class QuickNoteFeature: Feature {
    /// Reset to defaults keeps these. Which note is open.
    override var keysKeptOnReset: Set<String> { ["quick-note.current"] }
    static let count = 3
    @Published var notes: [String] { didSet { if notes != oldValue { scheduleSave() } } }
    @Setting("quick-note.current") var current = 0
    @Setting("quick-note.size") var size = 13.0
    @Setting("quick-note.font") var font = FontDesign.standard
    @Setting("quick-note.tileLines") var tileLines = 5
    @Setting("quick-note.wordCount") var wordCount = true
    @Setting("quick-note.tileClick") var tileClick = NoteClick.open
    private(set) var cleared: (Int, String)?
    let folder: URL
    private var pending: DispatchWorkItem?

    init(folder: URL = Settings.supportDirectory.appendingPathComponent("Notes", isDirectory: true)) {
        self.folder = folder
        notes = (0..<Self.count).map { (try? String(contentsOf: folder.appendingPathComponent("Note \($0 + 1).txt"), encoding: .utf8)) ?? "" }
        super.init(FeatureInfo(id: "quick-note", title: "Quick Note", summary: "Three scratchpads in the notch, saved as plain text files on this Mac.", icon: "note.text", category: .notch, enabledByDefault: true, keywords: ["scratchpad", "notes", "text"]))
    }
    override func stop() { pending?.cancel(); save() }
    private func scheduleSave() { pending?.cancel(); let w = DispatchWorkItem { [weak self] in self?.save() }; pending = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w) }
    func save() {
        pending = nil
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (i, n) in notes.enumerated() {
                let u = folder.appendingPathComponent("Note \(i + 1).txt")
                if n.isEmpty, !FileManager.default.fileExists(atPath: u.path) { continue }
                if (try? String(contentsOf: u, encoding: .utf8)) != n { try n.write(to: u, atomically: true, encoding: .utf8) }
            }
        } catch { Toast.show("Could not save the note: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
    }
    var index: Int { min(max(0, current), Self.count - 1) }
    func clear() { guard !notes[index].isEmpty else { return }; cleared = (index, notes[index]); notes[index] = "" }
    func undo() { if let c = cleared { notes[c.0] = c.1 + (notes[c.0].isEmpty ? "" : "\n" + notes[c.0]); cleared = nil; current = c.0 } }
    func copy() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(notes[index], forType: .string); Toast.show("Note copied", icon: "doc.on.doc") }
    override var commands: [QoLCommand] { [QoLCommand(id: "quick-note.show", title: "Open Quick Note", icon: "note.text", keywords: ["scratchpad"]) { NotchFeature.show(tab: "quick-note.page") }] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "quick-note.tile", title: "Note", icon: "note.text", size: .small) { NoteTile(f: self) }, NotchWidget(id: "quick-note.page", title: "Note", icon: "note.text", size: .page) { NotePage(f: self) }] }
    override var settingsView: AnyView? { AnyView(NoteSettings(f: self)) }
    func tileClicked() { tileClick == .copy && !notes[index].isEmpty ? copy() : NotchFeature.show(tab: "quick-note.page") }
    static let colors = [Ink.yellow, Ink.pink, Ink.teal]
}
enum NoteClick: String, Codable, CaseIterable, Identifiable {
    case open, copy
    var id: String { rawValue }
    var title: String { self == .open ? "Opens the note" : "Copies the note" }
}

private struct NoteSettings: View {
    @ObservedObject var f: QuickNoteFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Appearance") {
                SliderRow("Text size", value: $f.size, in: 10...22) { "\(Int($0)) pt" }
                ChoiceRow("Font", FontDesign.allCases, selection: $f.font) { $0.title }
                StepperRow("Lines on the Home widget", value: $f.tileLines, in: 2...7)
                SwitchRow("Word count", isOn: $f.wordCount)
            }
            SettingsGroup("Behaviour") {
                ChoiceRow("Clicking the Home widget", NoteClick.allCases, selection: $f.tileClick) { $0.title }
            }
            SettingsGroup("Files", footer: "Each note is a plain text file you can open in any editor.") {
                SettingsRow("Files") { Button("Show in Finder") { f.save(); NSWorkspace.shared.open(f.folder) }.glassButtonStyle() }
            }
        }
    }
}

struct NoteTile: View {
    @ObservedObject var f: QuickNoteFeature
    var body: some View {
        Button { f.tileClicked() } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) { Image(systemName: "note.text").font(.system(size: 11, weight: .semibold)).foregroundStyle(QuickNoteFeature.colors[f.index]); Text("Note").notchTitle() }
                Text(f.notes[f.index].isEmpty ? "Click to write" : f.notes[f.index]).font(.system(size: 11.5, design: f.font.design)).foregroundStyle(f.notes[f.index].isEmpty ? Ink.tertiary : Color.white.opacity(0.8)).lineLimit(f.tileLines.clamped(2...7)).multilineTextAlignment(.leading).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }.contentShape(.rect)
        }.buttonStyle(.pressable).accessibilityLabel(f.tileClick == .copy ? "Copy note" : "Open note")
    }
}
struct NotePage: View {
    @ObservedObject var f: QuickNoteFeature
    var body: some View {
        VStack(spacing: 8) {
            NotchTextEditor(text: $f.notes[f.index], prompt: "Write something down", size: f.size, design: f.font.design).id(f.index).transition(.opacity)
            HStack(spacing: 8) {
                ForEach(0..<QuickNoteFeature.count, id: \.self) { i in
                    Button { Motion.animate { f.current = i } } label: { Circle().fill(QuickNoteFeature.colors[i].opacity(f.index == i ? 1 : 0.35)).frame(width: 13, height: 13).overlay(Circle().strokeBorder(.white, lineWidth: f.index == i ? 1.5 : 0).padding(-3)).scaleEffect(f.index == i ? 1.1 : 1).frame(width: 22, height: 22).contentShape(.rect) }.buttonStyle(PressStyle()).accessibilityLabel("Note \(i + 1)").accessibilityAddTraits(f.index == i ? .isSelected : [])
                }
                Spacer()
                if f.wordCount { let n = f.notes[f.index].split(whereSeparator: \.isWhitespace).count; Text("\(n) words").notchCaption().counting(n) }
                if f.cleared != nil { Button("Undo clear") { f.undo() }.buttonStyle(PillButtonStyle(tint: Ink.yellow)).transition(.scale(scale: 0.8).combined(with: .opacity)) }
                GlyphButton("doc.on.doc", "Copy note") { f.copy() }
                GlyphButton("trash", "Clear note", tint: Ink.red) { f.clear() }
            }.frame(height: 28).springAnimation(value: f.cleared != nil, Motion.snappy)
        }
    }
}

// MARK: Quick launch

struct LaunchItem: Codable, Equatable, Identifiable { var id = UUID(); var target: String; var title: String
    var url: URL? { target.hasPrefix("/") ? URL(fileURLWithPath: target) : URL(string: target) }
    /// Accepts "example.com" and full addresses with any scheme except script ones.
    static func link(_ s: String) -> LaunchItem? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        let full = t.contains("://") ? t : "https://" + t
        guard let u = URL(string: full), let scheme = u.scheme?.lowercased(), !["javascript", "file", "data"].contains(scheme), let host = u.host(), scheme.hasPrefix("http") ? host.contains(".") || host == "localhost" : true else { return nil }
        return LaunchItem(target: full, title: host.replacingOccurrences(of: "www.", with: ""))
    }
}
@MainActor
final class QuickLaunchFeature: Feature {
    /// Reset to defaults keeps these. The tiles and folders.
    override var keysKeptOnReset: Set<String> { ["quick-launch.items", "quick-launch.folders"] }
    @Setting("quick-launch.items") var items: [LaunchItem] = []
    /// Items stacked into folders, by `LaunchItem.id`.
    @Setting("quick-launch.folders") var folders = Folders()
    @Setting("quick-launch.columns") var columns = 6
    @Setting("quick-launch.iconSize") var iconSize = LaunchIconSize.medium
    @Setting("quick-launch.titles") var titles = false
    @Setting("quick-launch.closeAfter") var closeAfter = true
    /// Tiles that fit on the widget: two rows, or one with names under the icons.
    static func capacity(columns: Int, titles: Bool) -> Int { columns.clamped(3...8) * (titles ? 1 : 2) }
    init() { super.init(FeatureInfo(id: "quick-launch", title: "Quick Launch", summary: "Your favourite apps, files and links as tiles in the notch.", icon: "square.grid.3x2", category: .notch, keywords: ["apps", "shortcuts", "launcher"])) }
    func open(_ i: LaunchItem) {
        guard let u = i.url else { return }
        if u.isFileURL, !FileManager.default.fileExists(atPath: u.path) { Toast.show("\(i.title) is no longer there", icon: "questionmark.folder"); return }
        NSWorkspace.shared.open(u)
        if closeAfter { NotchFeature.current?.activeController?.send(.close) }
    }
    func pick() {
        let p = NSOpenPanel(); p.allowsMultipleSelection = true; p.canChooseDirectories = true; p.directoryURL = URL(fileURLWithPath: "/Applications"); p.prompt = "Add"; NSApp.activate()
        if p.runModal() == .OK { items += p.urls.filter { u in !items.contains { $0.target == u.path } }.map { LaunchItem(target: $0.path, title: FileManager.default.displayName(atPath: $0.path)) } }
    }
    /// Top level of the tile: loose items and folders, in the order of the list.
    var entries: [String] { folders.entries(items.map(\.id.uuidString)) }
    func item(_ id: String) -> LaunchItem? { items.first { $0.id.uuidString == id } }
    func members(_ folder: String) -> [LaunchItem] { folders.members(folder, available: items.map(\.id.uuidString)).compactMap(item) }
    func stack(_ item: String, onto target: String) { var f = folders; f.stack(item, onto: target); folders = f }
    func unstack(_ item: String) { var f = folders; f.remove(item); folders = f }
    func dissolve(_ folder: String) { var f = folders; f.dissolve(folder); folders = f }
    /// Removing an item also takes it out of its folder.
    func remove(_ id: UUID) { unstack(id.uuidString); items.removeAll { $0.id == id } }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "quick-launch.tile", title: "Quick Launch", icon: "square.grid.3x2", size: .medium) { LaunchTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(LaunchSettings(f: self)) }
}
enum LaunchIconSize: String, Codable, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var side: CGFloat { switch self { case .small: 30; case .medium: 38; case .large: 44 } }
}

private struct LaunchSettings: View {
    @ObservedObject var f: QuickLaunchFeature
    @State private var link = ""
    @State private var dragging: String?
    var body: some View {
        SettingsGroup("Tiles", footer: "The notch shows the first \(QuickLaunchFeature.capacity(columns: f.columns, titles: f.titles)); a folder counts as one and opens on click. Drag to change the order.") {
            if f.items.isEmpty { EmptyStateView("No tiles yet", message: "Add apps, files, folders or web addresses.", symbol: "square.grid.3x2").padding(-20) }
            ForEach($f.items) { $i in
                HStack {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                    LaunchIcon(item: i, size: 20); TextField("Title", text: $i.title).textFieldStyle(.plain)
                    if let folder = f.folders.folder(containing: i.id.uuidString) { GlassBadge(folder.title, icon: "folder") }
                    folderMenu(i)
                    Button { if let n = f.items.firstIndex(where: { $0.id == i.id }), n > 0 { Motion.animate { f.items.swapAt(n, n - 1) } } } label: { Image(systemName: "chevron.up") }.accessibilityLabel("Move \(i.title) up")
                    Button { Motion.animate { f.remove(i.id) } } label: { Image(systemName: "minus.circle") }.accessibilityLabel("Remove \(i.title)")
                }
                .buttonStyle(.borderless)
                .reorderable(i.id.uuidString, dragging: $dragging) { from, to in
                    guard let x = f.items.firstIndex(where: { $0.id.uuidString == from }), let y = f.items.firstIndex(where: { $0.id.uuidString == to }) else { return }
                    f.items.move(fromOffsets: IndexSet(integer: x), toOffset: y > x ? y + 1 : y)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            HStack { Button("Add apps or files…") { f.pick() }.glassButtonStyle(); TextField("Add a web address and press Return", text: $link).textFieldStyle(.roundedBorder).onSubmit { if let i = LaunchItem.link(link) { Motion.animate { f.items.append(i) }; link = "" } else { NSSound.beep() } } }
        }
        .springAnimation(value: f.items.map(\.id))
        if !f.folders.isEmpty {
            SettingsGroup("Folders") {
                ForEach(f.folders.list) { folder in
                    HStack {
                        Image(systemName: "folder.fill").frame(width: 20).foregroundStyle(.secondary)
                        TextField("Name", text: Binding(get: { folder.title }, set: { f.folders.rename(folder.id, $0) })).textFieldStyle(.plain)
                        GlassBadge("\(f.members(folder.id).count) items")
                        Button("Unstack") { Motion.animate { f.dissolve(folder.id) } }.buttonStyle(.borderless)
                    }
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
        }
        SettingsGroup("Appearance") {
            ChoiceRow("Icons", LaunchIconSize.allCases, selection: $f.iconSize) { $0.title }
            StepperRow("Icons in a row", value: $f.columns, in: 4...8)
            SwitchRow("Names under the icons", detail: "Shows one row instead of two.", isOn: $f.titles)
        }
        SettingsGroup("Behaviour") {
            SwitchRow("Close the notch after opening something", isOn: $f.closeAfter)
        }
    }
    private func folderMenu(_ i: LaunchItem) -> some View {
        let id = i.id.uuidString, current = f.folders.folder(containing: id)
        let others = f.items.filter { $0.id != i.id && f.folders.folder(containing: $0.id.uuidString) == nil }
        return Menu {
            if let current { Button("Take Out of “\(current.title)”") { Motion.animate { f.unstack(id) } } }
            ForEach(f.folders.list.filter { $0.id != current?.id }) { folder in Button("Move to “\(folder.title)”") { Motion.animate { f.stack(id, onto: folder.id) } } }
            if !others.isEmpty { Menu("New Folder With") { ForEach(others) { o in Button(o.title) { Motion.animate { f.stack(id, onto: o.id.uuidString) } } } } }
        } label: { Image(systemName: current == nil ? "folder.badge.plus" : "folder") }
            .menuIndicator(.hidden).fixedSize().accessibilityLabel("Folder for \(i.title)")
    }
}
struct LaunchIcon: View {
    let item: LaunchItem; let size: CGFloat
    var body: some View {
        if let u = item.url, u.isFileURL { Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: size, height: size) }
        else { Text(item.title.prefix(1).uppercased()).font(.system(size: size * 0.5, weight: .bold, design: .rounded)).foregroundStyle(.white).frame(width: size, height: size).background(Color(hue: Double(item.title.unicodeScalars.reduce(0) { $0 &+ Int($1.value) } % 100) / 100, saturation: 0.5, brightness: 0.7), in: .rect(cornerRadius: size * 0.25, style: .continuous)) }
    }
}
struct LaunchTile: View {
    @ObservedObject var f: QuickLaunchFeature
    @State private var open: String?
    var body: some View {
        if f.items.isEmpty { VStack(spacing: 6) { EmptyHint(icon: "plus.app", title: "No tiles yet").fixedSize(horizontal: false, vertical: true); Button("Add apps…") { f.pick() }.buttonStyle(PillButtonStyle()) }.frame(maxHeight: .infinity) }
        else if let id = open, let folder = f.folders.folder(id), case let m = f.members(id), m.count >= 2 {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Button { withAnimation(Motion.content) { open = nil } } label: { Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold)) }
                        .buttonStyle(PressStyle()).accessibilityLabel("Close folder")
                    Text(folder.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1); Spacer()
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: f.columns.clamped(4...8)), spacing: 8) {
                    ForEach(m.prefix(QuickLaunchFeature.capacity(columns: f.columns, titles: false))) { i in icon(i, f.iconSize.side - 6) }
                }
            }.frame(maxHeight: .infinity)
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: f.columns.clamped(4...8)), spacing: 10) {
                ForEach(f.entries.prefix(QuickLaunchFeature.capacity(columns: f.columns, titles: f.titles)), id: \.self) { id in
                    VStack(spacing: 3) {
                        if Folders.isFolder(id), let folder = f.folders.folder(id) { folderIcon(folder) } else if let i = f.item(id) { icon(i, f.iconSize.side) }
                        if f.titles { Text(Folders.isFolder(id) ? f.folders.folder(id)?.title ?? "" : f.item(id)?.title ?? "").font(.system(size: 9.5, weight: .medium)).foregroundStyle(Ink.secondary).lineLimit(1) }
                    }
                }
            }.frame(maxHeight: .infinity)
            .transition(.scale(scale: 1.05).combined(with: .opacity))
        }
    }
    private func icon(_ i: LaunchItem, _ size: CGFloat) -> some View {
        Button { f.open(i) } label: { LaunchIcon(item: i, size: size) }.buttonStyle(PressStyle()).hoverLift(1.08).help(i.title).accessibilityLabel(i.title)
    }
    private func folderIcon(_ folder: Folder) -> some View {
        let m = f.members(folder.id)
        return Button { withAnimation(Motion.content) { open = folder.id } } label: {
            LazyVGrid(columns: [GridItem(.fixed((f.iconSize.side - 8) / 2), spacing: 2), GridItem(.fixed((f.iconSize.side - 8) / 2), spacing: 2)], spacing: 2) {
                ForEach(m.prefix(4)) { LaunchIcon(item: $0, size: (f.iconSize.side - 8) / 2) }
            }.frame(width: f.iconSize.side, height: f.iconSize.side).notchCard(9)
        }.buttonStyle(PressStyle()).hoverLift(1.08).help(folder.title).accessibilityLabel("Folder \(folder.title), \(m.count) items")
    }
}

// MARK: Quick toggles

@MainActor
final class QuickTogglesFeature: Feature {
    /// Reset to defaults keeps these. The record of Finder settings for Revert must survive, and the chosen commands are a list of the user's own.
    override var keysKeptOnReset: Set<String> { ["quick-toggles.original", "quick-toggles.commands"] }
    enum Toggle: String, CaseIterable, Identifiable, Codable {
        case dark, desktop, hiddenFiles, focus
        var id: String { rawValue }
        var title: String { switch self { case .dark: "Dark mode"; case .desktop: "Desktop icons"; case .hiddenFiles: "Hidden files"; case .focus: "Do Not Disturb" } }
        var icon: String { switch self { case .dark: "moon.fill"; case .desktop: "menubar.dock.rectangle"; case .hiddenFiles: "eye.fill"; case .focus: "moon.circle.fill" } }
        /// Command of another module that does the same; used instead when it exists.
        var replacements: [String] { switch self { case .dark: ["dark-mode.toggle", "appearance.toggle"]; case .desktop: ["desktop-icons.toggle", "hide-desktop-icons.toggle"]; case .hiddenFiles: ["hidden-files.toggle", "show-hidden-files.toggle"]; case .focus: ["focus.toggle"] } }
    }
    @Setting("quick-toggles.shown") var shown = Toggle.allCases
    @Setting("quick-toggles.shortcut") var focusShortcut = ""
    /// Commands of other features shown as extra tiles.
    @Setting("quick-toggles.commands") var extra = ["stay-awake.toggle"]
    @Setting("quick-toggles.labels") var labels = true
    @Setting("quick-toggles.columns") var columns = 4
    @Setting("quick-toggles.onColor") var onColor = Accent.automatic
    /// Buttons in the order the user put them, those not shown left out.
    var orderedButtons: [Toggle] { shown.filter(available) }
    func moveUp(_ t: Toggle) { if let i = shown.firstIndex(of: t), i > 0 { shown.swapAt(i, i - 1) } }
    @Published private(set) var on: [Toggle: Bool] = [:]
    @Published private(set) var shortcuts: [String] = []
    /// Finder settings as they were before the first change, for Revert. nil value = was not set.
    @Setting("quick-toggles.original") private(set) var original: [String: String] = [:]
    private var busy = false

    init() {
        super.init(FeatureInfo(id: "quick-toggles", title: "Quick Toggles", summary: "Dark mode, desktop icons, hidden files and more as buttons in the notch.", icon: "switch.2", category: .notch, risk: .caution, keywords: ["dark mode", "do not disturb", "finder"],
                               limitations: "macOS has no public way to switch Do Not Disturb, so that button runs a shortcut you pick from the Shortcuts app. Desktop icons and hidden files restart Finder and stay as you set them; its settings page has a button that puts the original values back."))
    }
    override func start() throws { refresh() }
    /// Finder settings stay: reverting here would restart Finder on every quit. The settings page offers Revert.
    override func stop() { on = [:] }

    static func defaultsKey(_ t: Toggle) -> String? { switch t { case .desktop: "CreateDesktop"; case .hiddenFiles: "AppleShowAllFiles"; default: nil } }
    static func truth(_ s: String, fallback: Bool) -> Bool { let v = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return v.isEmpty ? fallback : ["1", "true", "yes"].contains(v) }
    func refresh() {
        on[.dark] = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String == "Dark"
        guard !Settings.isTesting else { return }
        Task {
            for (t, d) in [(Toggle.desktop, true), (.hiddenFiles, false)] {
                guard let k = Self.defaultsKey(t) else { continue }
                let r = await Shell.run("/usr/bin/defaults", ["read", "com.apple.finder", k], timeout: 5)
                on[t] = Self.truth(r.ok ? r.stdout : "", fallback: d)
            }
        }
    }
    func loadShortcuts() { guard !Settings.isTesting else { return }; Task { let r = await Shell.run("/usr/bin/shortcuts", ["list"], timeout: 10); if r.ok { shortcuts = r.stdout.split(separator: "\n").map(String.init).sorted() } } }
    func available(_ t: Toggle) -> Bool { shown.contains(t) && (t != .focus || !focusShortcut.isEmpty || replacement(t) != nil) }
    private func replacement(_ t: Toggle) -> QoLCommand? { FeatureRegistry.shared.commands.first { t.replacements.contains($0.id) } }
    /// Looked up by id each time: features come and go.
    var extraCommands: [QoLCommand] { let all = FeatureRegistry.shared.commands; return extra.compactMap { id in all.first { $0.id == id && !$0.isDestructive } } }

    func flip(_ t: Toggle) {
        if let c = replacement(t) { c.run(); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refresh() }; return }
        guard !busy, !Settings.isTesting else { return }
        busy = true
        Task {
            defer { busy = false }
            switch t {
            case .dark:
                let r = await Shell.appleScript("tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode")
                if r.ok { on[.dark] = !(on[.dark] ?? false) } else { Toast.show("Allow control of System Events in Privacy & Security, Automation", icon: "lock") }
            case .focus:
                let r = await Shell.run("/usr/bin/shortcuts", ["run", focusShortcut], timeout: 20)
                Toast.show(r.ok ? "Ran “\(focusShortcut)”" : "The shortcut failed: \(r.stderr.prefix(80))", icon: r.ok ? "moon.circle" : "exclamationmark.triangle")
            case .desktop, .hiddenFiles:
                guard let k = Self.defaultsKey(t) else { return }
                let old = await Shell.run("/usr/bin/defaults", ["read", "com.apple.finder", k], timeout: 5)
                if original[k] == nil { original[k] = old.ok ? old.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : "unset" }
                let now = Self.truth(old.ok ? old.stdout : "", fallback: t == .desktop)
                let r = await Shell.run("/usr/bin/defaults", ["write", "com.apple.finder", k, "-bool", now ? "false" : "true"], timeout: 5)
                guard r.ok else { Toast.show(r.stderr, icon: "exclamationmark.triangle"); return }
                on[t] = !now
                _ = await Shell.run("/usr/bin/killall", ["Finder"], timeout: 5)
            }
        }
    }
    /// Commands that put the Finder settings back.
    static func revertArguments(_ original: [String: String]) -> [[String]] {
        original.sorted { $0.key < $1.key }.map { k, v in v == "unset" ? ["delete", "com.apple.finder", k] : ["write", "com.apple.finder", k, "-bool", truth(v, fallback: false) ? "true" : "false"] }
    }
    func revert() {
        guard !original.isEmpty, !Settings.isTesting else { return }
        let args = Self.revertArguments(original); original = [:]
        DispatchQueue.global().async { for a in args { _ = Shell.runSync("/usr/bin/defaults", a, timeout: 5) }; _ = Shell.runSync("/usr/bin/killall", ["Finder"], timeout: 5) }
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "quick-toggles.tile", title: "Toggles", icon: "switch.2", size: .medium) { TogglesTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(TogglesSettings(f: self)) }
}
private struct TogglesSettings: View {
    @ObservedObject var f: QuickTogglesFeature
    @ObservedObject private var reg = FeatureRegistry.shared
    @State private var dragging: String?
    var body: some View {
        if !f.original.isEmpty {
            StatusStrip("Finder settings were changed here.", symbol: "arrow.uturn.backward.circle", color: .orange) {
                Button("Put Finder settings back") { f.revert(); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { f.refresh() } }.glassButtonStyle()
            }
        }
        SettingsGroup("Buttons", footer: "Drag a button, or use its arrow, to move it earlier on the widget.") {
            ForEach(f.shown + QuickTogglesFeature.Toggle.allCases.filter { !f.shown.contains($0) }) { t in
                let shown = f.shown.contains(t)
                HStack {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).opacity(shown ? 1 : 0).accessibilityHidden(true)
                    IconTile(t.icon, color: shown ? .accentColor : .gray, size: 22)
                    SettingsRow(t.title) {
                        HStack {
                            if f.shown.first != t, shown { Button { Motion.animate { f.moveUp(t) } } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless).accessibilityLabel("Move \(t.title) earlier") }
                            Toggle("", isOn: Binding(get: { shown }, set: { v in Motion.animate { if v { f.shown.append(t) } else { f.shown.removeAll { $0 == t } } } })).toggleStyle(.switch)
                        }
                    }
                }
                .reorderable(t.rawValue, dragging: $dragging) { from, to in
                    // Only buttons on the widget have an order.
                    guard let x = f.shown.firstIndex(where: { $0.rawValue == from }), let y = f.shown.firstIndex(where: { $0.rawValue == to }) else { return }
                    f.shown.move(fromOffsets: IndexSet(integer: x), toOffset: y > x ? y + 1 : y)
                }
            }
            SettingsRow("Shortcut for Do Not Disturb", detail: "Make one in Shortcuts with the action “Set Focus”.") {
                Picker("Shortcut", selection: $f.focusShortcut) { Text("None").tag(""); ForEach(Array(Set(f.shortcuts + (f.focusShortcut.isEmpty ? [] : [f.focusShortcut]))).sorted(), id: \.self) { Text($0).tag($0) } }.fixedSize()
            }
        }.onAppear { f.loadShortcuts() }
        SettingsGroup("Commands of other features", footer: "A command is hidden while its feature is off.") {
            ForEach(f.extra, id: \.self) { id in
                HStack { Text(reg.commands.first { $0.id == id }?.title ?? id); Spacer(); Button { Motion.animate { f.extra.removeAll { $0 == id } } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Remove") }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Menu("Add command") { ForEach(reg.commands.filter { c in !c.isDestructive && !f.extra.contains(c.id) }) { c in Button(c.title) { Motion.animate { f.extra.append(c.id) } } } }.fixedSize()
        }
        .springAnimation(value: f.extra)
        SettingsGroup("Appearance") {
            SwitchRow("Names under the buttons", isOn: $f.labels)
            StepperRow("Buttons in a row", value: $f.columns, in: 3...6)
            AccentRow("Colour when on", selection: $f.onColor, automatic: .white, automaticHelp: "White")
        }
    }
}
struct TogglesTile: View {
    @ObservedObject var f: QuickTogglesFeature
    var body: some View {
        let t = f.orderedButtons, c = f.extraCommands, cols = f.columns.clamped(3...6)
        if t.isEmpty && c.isEmpty { EmptyHint(icon: "switch.2", title: "Choose buttons in Settings") }
        else {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: cols), spacing: 6) {
                ForEach(t) { x in cell(x.icon, x.title, x != .focus && f.on[x] == true) { f.flip(x) }.accessibilityAddTraits(f.on[x] == true ? .isSelected : []) }
                ForEach(c.prefix(max(0, 2 * cols - t.count))) { x in cell(x.icon, x.title, false) { x.run() } }
            }.frame(maxHeight: .infinity).onAppear { f.refresh() }
        }
    }
    private func cell(_ icon: String, _ title: String, _ on: Bool, _ a: @escaping () -> Void) -> some View {
        Button(action: a) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(on ? .black : .white)
                    .symbolEffect(.bounce, value: on)
                    .frame(width: 30, height: 30).notchGlass(Circle(), tint: on ? f.onColor.color(.white).opacity(0.95) : nil, interactive: true)
                    .springAnimation(value: on, Motion.snappy)
                if f.labels { Text(title).font(.system(size: 9.5, weight: .medium)).foregroundStyle(Ink.secondary).lineLimit(1).minimumScaleFactor(0.8) }
            }.frame(maxWidth: .infinity).contentShape(.rect)
        }.buttonStyle(PressStyle()).hoverLift(1.05).help(title).accessibilityLabel(title)
    }
}

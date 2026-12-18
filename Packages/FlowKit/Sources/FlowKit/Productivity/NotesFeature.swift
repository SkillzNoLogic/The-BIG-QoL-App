import AppKit
import SwiftUI
import UniformTypeIdentifiers
import QoLCore

@MainActor final class NotesFeature: Feature {
    /// Where the notes are, their Apple Notes links and open tabs: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["notes.folder", "notes.links", "notes.tabs"] }
    @Setting("notes.folder") var folder = ""
    @Setting("notes.links") var links: [String: NoteSync.Link] = [:]
    @Setting("notes.tabs") var tabs = NoteTabs()
    @Setting("notes.fontSize") var fontSize = 13.0
    @Setting("notes.monospaced") var monospaced = false
    @Setting("notes.width") var width = 700.0
    @Setting("notes.height") var height = 440.0
    @Setting("notes.showList") var showList = true
    @Setting("notes.openInPreview") var openInPreview = false
    @Setting("notes.saveDelay") var saveDelay = 0.8
    @Setting("notes.sortByTitle") var sortByTitle = false
    @Setting("notes.fileExtension") var fileExtension = "md"
    @Setting("notes.widgetCount") var widgetCount = 3
    @Published var preview = false
    @Published private(set) var notes: [NoteFile] = []
    @Published var current: NoteFile?
    @Published var text = "" { didSet { if !loading, text != oldValue { scheduleSave() } } }
    @Published var query = "" { didSet { if query != oldValue { reload() } } }
    @Published private(set) var syncing = false
    @Published private(set) var message: String?
    private var loading = false, dirty = false, known: Date?
    private var saveWork: DispatchWorkItem?, watcher: DispatchSourceFileSystemObject?, searchTask: Task<Void, Never>?
    private let panel = PanelHost(closesOnBlur: false)
    var directory: URL { folder.isEmpty ? Settings.supportDirectory.appendingPathComponent("Notes", isDirectory: true) : URL(fileURLWithPath: folder, isDirectory: true) }

    init() {
        super.init(FeatureInfo(id: "notes", title: "Quick Notes", summary: "A floating scratchpad of Markdown notes in tabs, saved as you type, with a preview and export to Markdown, plain text or PDF. Can exchange notes with a “BigQoL” folder in Apple Notes when you press Sync.", icon: "note.text", category: .productivity, keywords: ["markdown", "apple notes", "memo", "scratchpad", "tabs", "pdf"],
            limitations: "Apple Notes has no live sync interface, so syncing happens only when you ask. Text, headings, lists and links are kept; images, tables, drawings and locked notes are not. Deleting a note on one side leaves the other side alone."))
        panel.onClose = { [weak self] in self?.saveNow() }
    }
    override func start() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); watch(); reload(); restoreTabs() }
    override func stop() { panel.close(); saveNow(); watcher?.cancel(); watcher = nil; searchTask?.cancel(); notes = []; current = nil; loading = true; text = ""; loading = false; preview = false }

    private func watch() {
        watcher?.cancel(); watcher = nil
        let fd = Darwin.open(directory.path, O_EVTONLY); guard fd >= 0 else { return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reload(); self?.pruneTabs(); self?.reloadCurrentIfChanged() } }
        s.setCancelHandler { Darwin.close(fd) }; s.resume(); watcher = s
    }
    func reload() {
        let d = directory, q = query, byTitle = sortByTitle
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            let n = await Task.detached { Self.ordered(NoteStore.search(d, q, recursive: false), byTitle: byTitle && q.trimmed.isEmpty) }.value
            guard !Task.isCancelled else { return }; self?.notes = n
        }
    }
    /// Newest first, or by title when the user prefers. Search results keep their relevance order.
    nonisolated static func ordered(_ n: [NoteFile], byTitle: Bool) -> [NoteFile] { byTitle ? n.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : n }
    func open(_ n: NoteFile) {
        saveNow()
        guard let t = try? String(contentsOf: n.url, encoding: .utf8) else { message = "“\(n.title)” could not be read"; return }
        loading = true; current = n; text = t; known = NoteStore.modified(n.url); loading = false; dirty = false
        tabs.open(n.url.lastPathComponent)
    }
    private func reloadCurrentIfChanged() {
        guard let c = current, !dirty, let m = NoteStore.modified(c.url), m != known, let t = try? String(contentsOf: c.url, encoding: .utf8), t != text else { return }
        loading = true; text = t; known = m; loading = false
    }
    func new(_ initial: String = "") { saveNow(); loading = true; current = nil; text = initial; known = nil; loading = false; dirty = !initial.isEmpty; if dirty { saveNow() } }
    private func scheduleSave() {
        dirty = true; saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + saveDelay.clamped(to: 0.2...10), execute: w)
    }
    func saveNow() {
        saveWork?.cancel(); saveWork = nil
        guard dirty else { return }; dirty = false
        guard current != nil || !text.trimmed.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let u = current?.url ?? NoteStore.unique(NoteStore.title(of: text), in: directory, ext: noteExtension)
            switch try NoteStore.save(text, to: u, known: known) {
            case .saved(let s): known = NoteStore.modified(s); if current == nil { current = NoteFile(url: s, title: s.deletingPathExtension().lastPathComponent, preview: "", modified: Date()); tabs.open(s.lastPathComponent) }
            case .conflict(let c): message = "Another app changed this note. Your text is in “\(c.lastPathComponent)”."; current = NoteFile(url: c, title: c.deletingPathExtension().lastPathComponent, preview: "", modified: Date()); known = NoteStore.modified(c); tabs.open(c.lastPathComponent)
            }
            reload()
        } catch { dirty = true; message = error.localizedDescription }
    }
    func capture(_ s: String) {
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); let u = NoteStore.unique(NoteStore.title(of: s), in: directory, ext: noteExtension); try s.write(to: u, atomically: true, encoding: .utf8); reload(); Toast.show("Note saved", icon: "note.text") } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    func rename(_ n: NoteFile) {
        guard let t = askText("Rename Note", value: n.title)?.trimmed, !t.isEmpty else { return }
        saveNow()
        let to = NoteStore.unique(NoteStore.safeName(t), in: directory, ext: n.url.pathExtension, except: n.url)
        do {
            try FileManager.default.moveItem(at: n.url, to: to)
            if let l = links.removeValue(forKey: n.url.lastPathComponent) { links[to.lastPathComponent] = l }
            tabs.rename(n.url.lastPathComponent, to: to.lastPathComponent)
            if current?.url == n.url { current = NoteFile(url: to, title: to.deletingPathExtension().lastPathComponent, preview: n.preview, modified: n.modified); known = NoteStore.modified(to) }
        } catch { message = error.localizedDescription }
        reload()
    }
    func trash(_ n: NoteFile) {
        // Rule 4: files go to the Trash only after the user confirmed exactly which one.
        guard confirm("Move “\(n.title)” to the Trash?", n.url.path, button: "Move to Trash") else { return }
        let wasCurrent = current?.url == n.url
        if wasCurrent { dirty = false; saveWork?.cancel(); loading = true; current = nil; text = ""; loading = false }
        if let e = SafeFiles.trash([n.url]).failed.first { message = e.1; reload(); return }
        tabs.close(n.url.lastPathComponent)
        if wasCurrent, let a = tabs.active { open(file(a)) }
        reload()
    }

    // MARK: tabs

    func file(_ name: String) -> NoteFile {
        let u = directory.appendingPathComponent(name)
        return NoteFile(url: u, title: u.deletingPathExtension().lastPathComponent, preview: "", modified: NoteStore.modified(u) ?? Date())
    }
    var isDraft: Bool { current == nil }
    func select(tab name: String) { guard current?.url.lastPathComponent != name else { return }; open(file(name)) }
    /// Closing a tab only hides the note; the file stays.
    func close(tab name: String) {
        let wasCurrent = current?.url.lastPathComponent == name
        if wasCurrent { saveNow() }
        tabs.close(name)
        guard wasCurrent else { return }
        if let a = tabs.active { open(file(a)) } else { new() }
    }
    func cycleTab(_ step: Int) { saveNow(); if let n = tabs.neighbour(of: current?.url.lastPathComponent, step) { select(tab: n) } }
    private func restoreTabs() {
        pruneTabs()
        if let a = tabs.active { open(file(a)) }
    }
    private func pruneTabs() {
        let d = directory
        tabs.prune { FileManager.default.fileExists(atPath: d.appendingPathComponent($0).path) }
    }

    // MARK: export

    /// Asks where to save, then writes off the main thread.
    func export(_ f: NoteExport.Format) {
        saveNow()
        guard !text.trimmed.isEmpty else { message = "This note is empty"; return }
        let title = current?.title ?? NoteStore.title(of: text)
        guard !Settings.isTesting else { return }
        let p = NSSavePanel()
        p.nameFieldStringValue = "\(title).\(f.rawValue)"; p.canCreateDirectories = true; p.level = .modalPanel
        if let t = UTType(filenameExtension: f.rawValue) { p.allowedContentTypes = [t] }
        NSApp.activate()
        guard p.runModal() == .OK, let u = p.url else { return }
        Task { await exportFile(f, to: u, title: title) }
    }
    @discardableResult func exportFile(_ f: NoteExport.Format, to u: URL, title: String? = nil) async -> Bool {
        let t = text, name = title ?? current?.title ?? NoteStore.title(of: text)
        do {
            try await Task.detached(priority: .userInitiated) { try NoteExport.write(t, as: f, title: name, to: u) }.value
            Toast.show("Exported \(u.lastPathComponent)", icon: "square.and.arrow.up"); return true
        } catch { message = error.localizedDescription; return false }
    }

    func syncAppleNotes() {
        guard !syncing else { return }
        saveNow(); syncing = true; message = nil
        Task {
            defer { syncing = false }
            do {
                let remote = try await AppleNotes.fetch(), dir = directory
                let files = NoteStore.list(dir)
                let local = files.compactMap { f in (try? String(contentsOf: f.url, encoding: .utf8)).map { NoteSync.Local(file: f.url.lastPathComponent, text: $0) } }
                let text = Dictionary(local.map { ($0.file, $0.text) }, uniquingKeysWith: { a, _ in a }), byID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                var n = 0
                @MainActor func link(_ f: String, _ t: String, _ r: NoteSync.Remote) { links[f] = .init(id: r.id, localHash: NoteSync.hash(t), remoteModified: r.modified) }
                for step in NoteSync.plan(local: local, remote: remote, links: links) {
                    switch step {
                    case .createRemote(let f): link(f, text[f]!, try await AppleNotes.create(MarkdownHTML.html(text[f]!))); n += 1
                    case .updateRemote(let f, let id): link(f, text[f]!, try await AppleNotes.update(id, MarkdownHTML.html(text[f]!))); n += 1
                    case .updateLocal(let f, let id): let t = MarkdownHTML.markdown(byID[id]!.body); try t.write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8); link(f, t, byID[id]!); n += 1
                    case .createLocal(let id):
                        let r = byID[id]!, t = MarkdownHTML.markdown(r.body), u = NoteStore.unique(NoteStore.safeName(r.name), in: dir)
                        try t.write(to: u, atomically: true, encoding: .utf8); link(u.lastPathComponent, t, r); n += 1
                    case .conflict(let f, let id):
                        // Both changed: the Notes version arrives as a separate file, ours stays linked and is sent.
                        let r = byID[id]!, u = NoteStore.unique(NoteStore.safeName(r.name + " (from Notes)"), in: dir)
                        let t = MarkdownHTML.markdown(r.body); try t.write(to: u, atomically: true, encoding: .utf8)
                        link(f, text[f]!, try await AppleNotes.update(id, MarkdownHTML.html(text[f]!)))
                        link(u.lastPathComponent, t, try await AppleNotes.create(MarkdownHTML.html(t))); n += 1
                    case .unlink(let f): links[f] = .init(id: "deleted-in-notes", localHash: 0, remoteModified: 0)
                    }
                }
                message = n == 0 ? "Already up to date" : "Synced \(n) note\(n == 1 ? "" : "s")"; reload(); reloadCurrentIfChanged()
            } catch { message = error.localizedDescription }
        }
    }
    var noteExtension: String { fileExtension == "txt" ? "txt" : "md" }
    func show() {
        if panel.isOpen { panel.close(); return }
        if openInPreview, !text.trimmed.isEmpty { preview = true }
        panel.show(CGSize(width: width.clamped(to: 420...1600), height: height.clamped(to: 280...1200))) { NotesPanel(f: self, close: { [weak self] in self?.panel.close() }) } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "notes.show", title: "Show Notes", icon: "note.text") { [weak self] in self?.show() },
         QoLCommand(id: "notes.new", title: "New Note", icon: "square.and.pencil") { [weak self] in guard let self else { return }; self.new(); self.panel.close(); self.show() },
         QoLCommand(id: "notes.from-selection", title: "Save Selected Text as Note", icon: "text.badge.plus") { [weak self] in Task { if let s = await TextBridge.selection() { self?.capture(s) } else { Toast.show("Select some text first", icon: "text.cursor") } } },
         QoLCommand(id: "notes.sync", title: "Sync Notes With Apple Notes", icon: "arrow.triangle.2.circlepath") { [weak self] in self?.syncAppleNotes() }]
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "notes.quick", title: "Notes", icon: "note.text", size: .medium) { NotesWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(NotesSettings(f: self)) }
    func chooseFolder() { if let u = pickFiles(folders: true, multiple: false).first { saveNow(); folder = u.path; links = [:]; tabs = NoteTabs(); current = nil; if isRunning { watch(); reload() } } }
}

struct NotesPanel: View {
    @ObservedObject var f: NotesFeature; let close: () -> Void
    @FocusState private var editing: Bool
    @Namespace private var selectionSpace
    var body: some View {
        HStack(spacing: 0) {
            if f.showList { VStack(spacing: 0) {
                HStack(spacing: 8) {
                    GlassSearchField("Search", text: $f.query)
                    Button { f.new(); editing = true } label: { Image(systemName: "square.and.pencil").symbolRenderingMode(.hierarchical) }.glassButtonStyle().buttonBorderShape(.circle).help("New note").accessibilityLabel("New note")
                }.glassGroup().padding(10)
                if f.notes.isEmpty { EmptyStateView(f.query.isEmpty ? "No notes yet" : "Nothing found", message: f.query.isEmpty ? "Start typing on the right." : nil, symbol: f.query.isEmpty ? "note.text" : "magnifyingglass").frame(maxHeight: .infinity).transition(.opacity) }
                else {
                    ScrollView { LazyVStack(spacing: 2) { ForEach(f.notes) { n in
                        VStack(alignment: .leading, spacing: 1) { Text(n.title).lineLimit(1); Text(n.preview.isEmpty ? Dates.ago(n.modified) : n.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 6).glassSelection(f.current?.url == n.url, in: selectionSpace).contentShape(.rect)
                            .onTapGesture { f.open(n) }.accessibilityAddTraits(.isButton)
                            .contextMenu { Button("Rename…") { f.rename(n) }; Button("Show in Finder") { LauncherSources.reveal(n.url.path) }; Button("Move to Trash", role: .destructive) { f.trash(n) } }
                            .rowTransition()
                    } }.padding(8).springAnimation(value: f.current?.url, Motion.snappy).springAnimation(value: f.notes.map(\.url)) }
                }
                HStack { Button("Sync with Apple Notes", systemImage: "arrow.triangle.2.circlepath") { f.syncAppleNotes() }.glassButtonStyle().disabled(f.syncing).controlSize(.small); if f.syncing { ProgressView().controlSize(.mini).transition(.opacity) } }.padding(10).springAnimation(value: f.syncing)
            }.frame(width: 224)
            .glassCard(radius: GlassStyle.card).padding([.vertical, .leading], 10)
            .transition(.move(edge: .leading).combined(with: .opacity)) }
            VStack(spacing: 0) {
                NoteTabBar(f: f)
                HStack {
                    Text(f.current?.title ?? "New note").font(.title3.weight(.semibold)).lineLimit(1); Spacer()
                    HStack(spacing: 6) {
                        Toggle(isOn: $f.preview) { Image(systemName: f.preview ? "eye.fill" : "eye").symbolRenderingMode(.hierarchical).frame(width: 16) }.toggleStyle(.button).glassButtonStyle().buttonBorderShape(.circle).help("Markdown preview (⇧⌘P)").accessibilityLabel("Markdown preview").keyboardShortcut("p", modifiers: [.command, .shift])
                        Menu { ForEach(NoteExport.Format.allCases) { x in Button("\(x.title) (.\(x.rawValue))…") { f.export(x) } } } label: { Image(systemName: "square.and.arrow.up").symbolRenderingMode(.hierarchical) }
                            .menuStyle(.button).glassButtonStyle().buttonBorderShape(.circle).menuIndicator(.hidden).fixedSize().help("Export").accessibilityLabel("Export note").disabled(f.text.trimmed.isEmpty)
                        CloseButton(action: close).keyboardShortcut(.cancelAction)
                    }.glassGroup(spacing: 6)
                }.padding(.horizontal, 16).padding(.vertical, 10)
                Group {
                    if f.preview {
                        ScrollView { MessageText(text: f.text.isEmpty ? "*Nothing to preview*" : f.text).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 10) }
                    } else {
                        TextEditor(text: $f.text).font(.system(size: f.fontSize, design: f.monospaced ? .monospaced : .default)).scrollContentBackground(.hidden).padding(.horizontal, 8).focused($editing)
                    }
                }.transition(.opacity)
                if let m = f.message { Text(m).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(8).transition(.opacity) }
            }
            .springAnimation(value: f.preview)
            .springAnimation(value: f.message)
        }.onAppear { editing = true }
        .springAnimation(value: f.showList)
        .background {
            // Keyboard-only buttons: new tab, close tab, next and previous tab.
            Group {
                Button("New Tab", systemImage: "plus") { f.new(); f.preview = false; editing = true }.keyboardShortcut("t")
                Button("Close Tab") { if let n = f.current?.url.lastPathComponent { f.close(tab: n) } else { f.new() } }.keyboardShortcut("w")
                Button("Next Tab") { f.cycleTab(1) }.keyboardShortcut(.tab, modifiers: .control)
                Button("Previous Tab") { f.cycleTab(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
            }.opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }
}

struct NoteTabBar: View {
    @ObservedObject var f: NotesFeature
    /// The selected tab's highlight slides between tabs.
    @Namespace private var tabSpace
    var body: some View {
        let open = f.current?.url.lastPathComponent
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(f.tabs.files, id: \.self) { name in tab(name.replacingOccurrences(of: "\\.(md|markdown|txt)$", with: "", options: .regularExpression), selected: name == open, select: { f.select(tab: name) }, close: { f.close(tab: name) }) }
                // The note being written before its first save, or one whose tab was closed elsewhere.
                if open == nil || !f.tabs.files.contains(open!) { tab(f.current?.title ?? "New note", selected: true, select: {}, close: nil) }
                Button { f.new() } label: { Image(systemName: "plus").font(.caption.weight(.semibold)).frame(width: 12, height: 12) }.glassButtonStyle().buttonBorderShape(.circle).controlSize(.small).help("New tab (⌘T)").accessibilityLabel("New tab")
            }
            .glassGroup(spacing: 6)
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 2)
            .springAnimation(value: f.tabs.files)
            .springAnimation(value: open)
        }
    }
    private func tab(_ title: String, selected: Bool, select: @escaping () -> Void, close: (() -> Void)?) -> some View {
        let label = HStack(spacing: 6) {
            Text(title).lineLimit(1).frame(maxWidth: 130)
            if let close { Button(action: close) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).opacity(0.7) }.buttonStyle(.plain).accessibilityLabel("Close tab \(title)") }
        }
        .font(.caption.weight(selected ? .semibold : .regular)).padding(.horizontal, 12).padding(.vertical, 5)
        return Group {
            if selected { label.glassSelection(true, radius: 13, in: tabSpace) } else { label.foregroundStyle(.secondary).glassSurface(Capsule(), interactive: true) }
        }
        .contentShape(Capsule()).onTapGesture(perform: select).accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .transition(.scale(scale: 0.85).combined(with: .opacity))
    }
}
struct NotesWidget: View {
    @ObservedObject var f: NotesFeature
    @State private var t = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("New note", text: $t).textFieldStyle(.roundedBorder).onSubmit { if !t.trimmed.isEmpty { f.capture(t); t = "" } }
            if f.notes.isEmpty { Text("No notes yet").font(.caption).foregroundStyle(.secondary) }
            ForEach(f.notes.prefix(max(0, f.widgetCount))) { n in Button { f.open(n); if !f.query.isEmpty { f.query = "" }; f.show() } label: { Label(n.title, systemImage: "note.text").font(.caption).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading) }.buttonStyle(.plain) }
            Spacer(minLength: 0)
        }.padding(6)
    }
}
struct NotesSettings: View {
    @ObservedObject var f: NotesFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Storage", footer: "Notes are ordinary Markdown files. Choose a folder in iCloud Drive to have them on your other devices.") {
                SettingsRow("Folder", detail: f.directory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { HStack { Button("Choose…", systemImage: "folder") { f.chooseFolder() }.glassButtonStyle(); Button("Open") { NSWorkspace.shared.open(f.directory) }.glassButtonStyle() }.glassGroup() }
                SettingsRow("New notes are saved as") { GlassTabs(items: ["md", "txt"], selection: $f.fileExtension, title: { $0 == "md" ? "Markdown" : "Plain text" }).accessibilityLabel("New notes are saved as") }
                SettingsRow("Save after a pause of", detail: "Notes are saved by themselves once you stop typing.") { Picker("", selection: $f.saveDelay) { ForEach([0.3, 0.8, 2, 5], id: \.self) { Text("\($0.formatted()) s") } }.frame(width: 90) }
                SettingsRow("Apple Notes", detail: f.message ?? "Uses a folder named “BigQoL” in your default account.") { Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { f.syncAppleNotes() }.glassButtonStyle().disabled(!f.isRunning || f.syncing) }
            }
            SettingsGroup("Window") {
                SliderRow("Width", value: $f.width, in: 420...1600) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.height, in: 280...1200) { "\(Int($0)) pt" }
                Toggle("Show the list of notes", isOn: $f.showList)
                Toggle("Open in Markdown preview", isOn: $f.openInPreview)
                SettingsRow("List order") { GlassTabs(items: [false, true], selection: $f.sortByTitle, title: { $0 ? "Title" : "Recent" }).accessibilityLabel("List order").onChange(of: f.sortByTitle) { if f.isRunning { f.reload() } } }
                SettingsRow("Notes in the notch") { CountStepper("\(f.widgetCount)", value: $f.widgetCount, in: 0...3) }
            }
            SettingsGroup("Text") {
                SliderRow("Size", value: $f.fontSize, in: 10...24) { "\(Int($0)) pt" }
                Toggle("Fixed-width font", isOn: $f.monospaced)
            }
        }
    }
}

@MainActor final class ObsidianFeature: Feature {
    /// The user's vault: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["obsidian.vault"] }
    @Setting("obsidian.vault") var vault = ""
    @Setting("obsidian.timestamp") var timestamp = true
    @Setting("obsidian.timeFormat") var timeFormat = "HH:mm"
    @Setting("obsidian.prefix") var prefix = "- "
    @Setting("obsidian.openAfterCapture") var openAfterCapture = false
    @Setting("obsidian.width") var width = 520.0
    @Setting("obsidian.height") var height = 380.0
    @Published var query = ""
    @Published private(set) var results: [NoteFile] = []
    private let panel = PanelHost()
    private var task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "obsidian", title: "Obsidian", summary: "Adds quick thoughts to today's daily note and searches your vault. Works directly on the vault's files.", icon: "diamond", category: .integrations, keywords: ["vault", "daily note", "markdown"], limitations: "Opening notes needs the Obsidian app. Templater syntax in daily-note templates is not evaluated.")) }
    override func stop() { task?.cancel(); panel.close(); results = [] }
    private var root: URL? { vault.isEmpty ? nil : URL(fileURLWithPath: vault, isDirectory: true) }
    func capture(_ s: String) {
        guard let root else { Toast.show("Choose your vault in the Obsidian settings", icon: "diamond"); return }
        let t = Self.line(s, prefix: prefix, time: timestamp ? timeFormat : nil)
        do {
            let d = Obsidian.dailyNote(root); try Obsidian.append(t, to: d.url, template: d.template)
            if openAfterCapture { open(d.url) } else { Toast.show("Added to \(d.url.deletingPathExtension().lastPathComponent)", icon: "diamond") }
        } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    /// "- 14:05 text" by default. `time` is an Obsidian (Moment) format, or nil for no time.
    static func line(_ s: String, prefix: String, time: String?, date: Date = Date()) -> String {
        let f = time?.trimmed.nilIfEmpty
        return prefix + (f.map { Obsidian.format($0, date) + " " } ?? "") + s
    }
    func openDaily() {
        guard let root else { Toast.show("Choose your vault in the Obsidian settings", icon: "diamond"); return }
        do { let d = Obsidian.dailyNote(root); try Obsidian.append("", to: d.url, template: d.template); open(d.url) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    func open(_ u: URL) { if let root, let l = Obsidian.link(root, u), !NSWorkspace.shared.open(l) { NSWorkspace.shared.open(u) }; panel.close() }
    func search() {
        task?.cancel(); guard let root else { return }; let q = query
        task = Task { try? await Task.sleep(for: .milliseconds(200)); guard !Task.isCancelled else { return }
            let work = Task.detached { NoteStore.search(root, q, recursive: true) }
            let r = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { results = r } }
    }
    private func quick() { if let t = askText("Add to Daily Note", button: "Add")?.trimmed, !t.isEmpty { capture(t) } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "obsidian.capture", title: "Add to Obsidian Daily Note", icon: "diamond") { [weak self] in self?.quick() },
         QoLCommand(id: "obsidian.daily", title: "Open Obsidian Daily Note", icon: "calendar") { [weak self] in self?.openDaily() },
         QoLCommand(id: "obsidian.search", title: "Search Obsidian Vault", icon: "magnifyingglass") { [weak self] in guard let self else { return }; self.query = ""; self.results = []; self.panel.show(CGSize(width: self.width.clamped(to: 380...1200), height: self.height.clamped(to: 260...900))) { VaultSearch(f: self) } }]
    }
    override var settingsView: AnyView? { AnyView(ObsidianSettings(f: self)) }
}
struct VaultSearch: View {
    @ObservedObject var f: ObsidianFeature
    @FocusState private var focus: Bool
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title3.weight(.medium)).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                TextField("Search vault", text: $f.query).textFieldStyle(.plain).font(.title2).focused($focus).onChange(of: f.query) { f.search() }.onSubmit { if let r = f.results.first { f.open(r.url) } }
            }.padding(.horizontal, 20).frame(height: 54)
            Divider().opacity(0.6).padding(.horizontal, 14)
            if f.results.isEmpty {
                Group {
                    if f.vault.isEmpty { EmptyStateView("No vault chosen", message: "Choose your vault in Obsidian settings first.", symbol: "diamond") }
                    else if f.query.isEmpty { EmptyStateView("Search your vault", message: "Titles and text are searched.", symbol: "diamond") }
                    else { EmptyStateView("Nothing found", symbol: "magnifyingglass") }
                }.frame(maxHeight: .infinity).transition(.opacity)
            }
            else { List(f.results) { r in Button { f.open(r.url) } label: { HStack(spacing: 10) { IconTile("doc.text.fill", color: .purple, size: 26); VStack(alignment: .leading) { Text(r.title); Text(r.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1) } } }.buttonStyle(.plain) }.scrollContentBackground(.hidden) }
        }.onAppear { focus = true }
        .springAnimation(value: f.results.map(\.url))
    }
}
struct ObsidianSettings: View {
    @ObservedObject var f: ObsidianFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Vault", footer: "The folder, date format and template of Obsidian's Daily Notes plugin are used.") {
                SettingsRow("Vault", detail: f.vault.isEmpty ? "Not chosen" : f.vault.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { Button("Choose…", systemImage: "folder") { if let u = pickFiles(folders: true, multiple: false).first { f.vault = u.path } }.glassButtonStyle(prominent: f.vault.isEmpty) }
                if !f.vault.isEmpty, !FileManager.default.fileExists(atPath: f.vault + "/.obsidian") { ErrorLine("This folder has no .obsidian folder, so it may not be a vault.") }
            }
            SettingsGroup("Captured lines", footer: "Example: " + ObsidianFeature.line("Call the plumber", prefix: f.prefix, time: f.timestamp ? f.timeFormat : nil)) {
                SettingsRow("Line starts with") { GlassTabs(items: ["- ", "- [ ] ", ""], selection: $f.prefix, title: { $0 == "- " ? "Bullet" : $0.isEmpty ? "Nothing" : "Task" }).accessibilityLabel("Line starts with") }
                Toggle("Put the time in front of captured lines", isOn: $f.timestamp)
                SettingsRow("Time format", detail: "Obsidian style: HH:mm, h:mm A, YYYY-MM-DD HH:mm") { TextField("HH:mm", text: $f.timeFormat).textFieldStyle(.roundedBorder).frame(width: 140) }.disabled(!f.timestamp)
                Toggle("Open the daily note after adding", isOn: $f.openAfterCapture)
            }
            SettingsGroup("Search window") {
                SliderRow("Width", value: $f.width, in: 380...1200) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.height, in: 260...900) { "\(Int($0)) pt" }
            }
        }
    }
}

import SwiftUI
import AppKit
import Quartz
import Combine
import QoLCore

@MainActor
final class FileShelfFeature: Feature {
    /// Reset to defaults keeps these. Pinned and watched folders are the user's own lists.
    override var keysKeptOnReset: Set<String> { ["file-shelf.pinned", "file-shelf.watched"] }
    @Setting("file-shelf.basket") var basketOnShake = true
    @Setting("file-shelf.removeAfterDrag") var removeAfterDrag = false
    @Setting("file-shelf.askClear") var askBeforeClear = true
    /// Folders shown on the shelf and in the basket as drop targets.
    @Setting("file-shelf.pinned") var pinned: [ShelfFolder] = []
    /// Folders whose new files appear on the shelf or in the basket.
    @Setting("file-shelf.watched") var watched: [ShelfFolder] = []
    @Setting("file-shelf.thumbSize") var thumbSize = ShelfThumb.medium
    @Setting("file-shelf.sort") var sort = ShelfSort.oldest
    @Setting("file-shelf.names") var showNames = true
    @Setting("file-shelf.shake") var shakeSensitivity = ShakeSensitivity.normal
    /// Shelf items listed in the chosen order.
    var sortedItems: [ShelfItem] { sort.apply(store.items) }
    let store: ShelfStore
    private var monitors: [Any] = []
    private var shake = ShakeDetector()
    private var dragCount = -1
    private(set) var basket: BasketPanel?
    private let preview = ShelfPreview()
    private var watchers: [UUID: FolderWatcher] = [:]
    /// Why a watched folder is not being watched.
    @Published private(set) var watchErrors: [UUID: String] = [:]
    private var bag = Set<AnyCancellable>()
    private var basketCount = 0

    init(store: ShelfStore? = nil) {
        self.store = store ?? ShelfStore()
        super.init(FeatureInfo(id: "file-shelf", title: "File Shelf", summary: "Drop files on the notch, or shake a drag for a floating basket, to hold them; then drag them out, share, AirDrop, zip, unzip or shrink them. Pin working folders and watch folders such as Downloads.",
                               icon: "tray.full", category: .notch, enabledByDefault: true, keywords: ["drag", "drop", "airdrop", "basket", "zip", "unzip", "shrink", "compress", "downloads", "screenshots", "pin", "folder"],
                               limitations: "The shelf remembers where files are; it does not copy them. Dropped text, links and images are saved as files in the app's own folder. Zip, unzip and shrink write new files next to the originals and never change or replace anything. Watched folders are watched at their top level only, and files appear once they stop changing. macOS asks once before the app may read Downloads, Desktop or Documents. The basket appears for drags macOS reports on its shared drag pasteboard; a few apps drag in ways it cannot see."))
    }
    override func start() throws {
        store.refresh()
        NotchDrop.types = ShelfStore.types; NotchDrop.tab = "file-shelf.page"
        NotchDrop.accept = { [weak self] pb in self?.store.accept(pb) ?? false }
        updateShake()
        updateWatchers(on: true)
        basketCount = store.basket.count
        store.$all.sink { [weak self] all in self?.basketChanged(all.filter { $0.place == .basket }.count) }.store(in: &bag)
        if basketCount > 0 { showBasket() }
    }
    override func stop() {
        NotchDrop.accept = nil
        bag = []
        monitors.forEach(NSEvent.removeMonitor); monitors = []
        updateWatchers(on: false)
        basket?.orderOut(nil); basket = nil
        preview.close()
    }

    // MARK: Basket

    func updateShake() {
        monitors.forEach(NSEvent.removeMonitor); monitors = []
        shake = shakeSensitivity.detector()
        guard basketOnShake, !Settings.isTesting else { return }
        // Delivered only while a button is down, so this is idle the rest of the time.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp], handler: { [weak self] e in
            MainActor.assumeIsolated { self?.mouse(e) }
        }) { monitors.append(m) }
    }
    private func mouse(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown: shake.reset(); dragCount = NSPasteboard(name: .drag).changeCount
        case .leftMouseDragged:
            guard basket == nil, shake.move(NSEvent.mouseLocation, at: e.timestamp) else { return }
            // A changed drag pasteboard means something is really being dragged, not a selection or a window.
            let pb = NSPasteboard(name: .drag)
            guard pb.changeCount != dragCount, pb.availableType(from: ShelfStore.types) != nil else { return }
            showBasket(fromShake: true)
        default:
            // Nothing was dropped: put the basket away again. Promised files may take a moment to arrive.
            guard let b = basket, b.fromShake, store.basket.isEmpty else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + (b.received ? 8 : 0.6)) { [weak self] in
                if let self, self.basket === b, self.store.basket.isEmpty { self.closeBasket() }
            }
        }
    }
    /// Shows the basket when files arrive in it and hides it when it runs empty.
    private func basketChanged(_ n: Int) {
        defer { basketCount = n }
        if n == 0, basketCount > 0 { closeBasket() } else if n > basketCount, basket == nil { showBasket() }
    }
    func showBasket(fromShake: Bool = false) {
        guard !Settings.isTesting else { return }
        if let b = basket { b.orderFrontRegardless(); return }
        let b = BasketPanel(f: self); b.fromShake = fromShake
        let p = NSEvent.mouseLocation, s = (NSScreen.underMouse ?? NSScreen.main)?.visibleFrame ?? .zero
        b.setFrameOrigin(CGPoint(x: min(max(p.x + 24, s.minX + 8), s.maxX - b.frame.width - 8), y: min(max(p.y - b.frame.height - 12, s.minY + 8), s.maxY - b.frame.height - 8)))
        b.orderFrontRegardless(); basket = b
    }
    func closeBasket() { basket?.orderOut(nil); basket = nil }

    // MARK: Pinned and watched folders

    func pin(_ u: URL) { var p = pinned; if p.add(u) { pinned = p } }
    func unpin(_ id: UUID) { pinned.removeAll { $0.id == id } }
    func watch(_ u: URL, into: ShelfPlace = .shelf) {
        var w = watched
        guard w.add(u, into: into) else { return }
        watched = w
        if isRunning { updateWatchers(on: true) }
    }
    func unwatch(_ id: UUID) {
        watched.removeAll { $0.id == id }
        if isRunning { updateWatchers(on: true) }
    }
    func setDestination(_ p: ShelfPlace, for id: UUID) {
        guard let i = watched.firstIndex(where: { $0.id == id }) else { return }
        watched[i].into = p
    }
    private func updateWatchers(on: Bool) {
        let want = on ? watched : []
        for (id, w) in watchers where !want.contains(where: { $0.id == id }) { w.stop(); watchers[id] = nil }
        var errors: [UUID: String] = [:]
        for f in want where watchers[f.id] == nil {
            guard let u = f.url else { errors[f.id] = "The folder cannot be found."; continue }
            let id = f.id
            let w = FolderWatcher(url: u) { [weak self] urls in Task { @MainActor in self?.arrived(urls, from: id) } }
            w.start { [weak self] e in Task { @MainActor in self?.watchErrors[id] = e } }
            watchers[id] = w
        }
        // Keep errors of folders still being tried; drop those of folders no longer watched.
        for (id, e) in watchErrors where want.contains(where: { $0.id == id }) && watchers[id] != nil { errors[id] = e }
        if errors != watchErrors { watchErrors = errors }
    }
    private func arrived(_ urls: [URL], from id: UUID) {
        guard isRunning, let f = watched.first(where: { $0.id == id }) else { return }
        let n = store.add(urls, to: f.into)
        if n > 0 { Toast.show(n == 1 ? "\(urls[0].lastPathComponent) is on the \(f.into.title.lowercased())" : "\(n) new files from \(f.name)", icon: f.into == .shelf ? "tray.and.arrow.down" : "basket") }
    }
    /// Copies into a pinned folder; never replaces what is there.
    func copy(_ urls: [URL], to folder: ShelfFolder) {
        guard let dir = folder.url else { Toast.show("\(folder.name) cannot be found", icon: "exclamationmark.triangle"); return }
        let src = urls.filter { $0.standardizedFileURL.deletingLastPathComponent() != dir.standardizedFileURL }
        guard !src.isEmpty else { return }
        Task {
            let r: (Int, String?) = await Task.detached {
                var n = 0, err: String?
                for u in src { do { _ = try ShelfStore.copy(u, into: dir); n += 1 } catch { err = error.localizedDescription } }
                return (n, err)
            }.value
            if let e = r.1 { Toast.show(e, icon: "exclamationmark.triangle") }
            if r.0 > 0 { Toast.show(r.0 == 1 ? "Copied \(src[0].lastPathComponent) to \(folder.name)" : "Copied \(r.0) items to \(folder.name)", icon: "folder") }
        }
    }
    func open(_ folder: ShelfFolder) {
        guard let u = folder.url else { Toast.show("\(folder.name) cannot be found", icon: "exclamationmark.triangle"); return }
        NSWorkspace.shared.open(u)
    }

    // MARK: Actions

    func copy(_ i: [ShelfItem]) {
        let u = store.urls(i); guard !u.isEmpty else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects(u as [NSURL])
        Toast.show(u.count == 1 ? "Copied \(u[0].lastPathComponent)" : "Copied \(u.count) files", icon: "doc.on.doc")
    }
    func airDrop(_ i: [ShelfItem]) {
        let u = store.urls(i)
        guard let s = NSSharingService(named: .sendViaAirDrop), s.canPerform(withItems: u) else { Toast.show("AirDrop is not available", icon: "exclamationmark.triangle"); return }
        NSApp.activate(); s.perform(withItems: u)
    }
    func move(_ i: [ShelfItem], to p: ShelfPlace) {
        store.move(Set(i.map(\.id)), to: p)
        if p == .shelf { Toast.show(i.count == 1 ? "\(i[0].name) is on the shelf" : "\(i.count) items moved to the shelf", icon: "tray.and.arrow.up") }
    }
    func zip(_ i: [ShelfItem]) {
        let u = store.urls(i), place = i.first?.place ?? .shelf
        Task {
            do { let z = try await store.zip(u, place: place); Toast.show("Created \(z.lastPathComponent)", icon: "archivebox") }
            catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
        }
    }
    static func isZip(_ u: URL) -> Bool { u.pathExtension.lowercased() == "zip" }
    func unzip(_ i: [ShelfItem]) {
        let zips = store.urls(i).filter(Self.isZip), place = i.first?.place ?? .shelf
        guard !zips.isEmpty else { return }
        Task {
            for z in zips {
                do { let u = try await store.unzip(z, place: place); Toast.show("Expanded to \(u.lastPathComponent)", icon: "archivebox") }
                catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
            }
        }
    }
    func shrink(_ i: [ShelfItem]) {
        let list = store.urls(i).filter { Shrinker.kind(of: $0) != nil }, place = i.first?.place ?? .shelf
        guard !list.isEmpty else { Toast.show("Only images and PDFs can be made smaller", icon: "photo"); return }
        Task {
            var made = 0, same = 0, saved: Int64 = 0, error: String?
            for u in list {
                let (dir, owned) = store.outputFolder(for: u)
                do {
                    guard let out = try await Task.detached(operation: { try Shrinker.shrink(u, into: dir) }).value else { same += 1; continue }
                    store.add([out], owned: owned, to: place); made += 1
                    let size = { (x: URL) in Int64((try? x.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
                    saved += size(u) - size(out)
                } catch let e { error = e.localizedDescription }
            }
            if let error { Toast.show(error, icon: "exclamationmark.triangle") }
            var parts: [String] = []
            if made > 0 { parts.append("\(made) smaller cop\(made == 1 ? "y" : "ies") made, \(saved.fileSize) saved") }
            if same > 0 { parts.append("\(same) already as small as it gets") }
            if !parts.isEmpty { Toast.show(parts.joined(separator: "; "), icon: "arrow.down.right.and.arrow.up.left") }
        }
    }
    func reveal(_ i: [ShelfItem]) { NSWorkspace.shared.activateFileViewerSelecting(store.urls(i)) }
    func open(_ i: [ShelfItem]) { store.urls(i).forEach { NSWorkspace.shared.open($0) } }
    func quickLook(_ i: [ShelfItem]) { preview.show(store.urls(i)) }
    /// After a drag out: the basket hands its files over; the shelf keeps them unless asked not to.
    /// Items that a drop moved to the other place in the meantime stay where they are now.
    func dragged(_ ids: Set<UUID>, from place: ShelfPlace) {
        guard place == .basket || removeAfterDrag else { return }
        let still = Set(store.all.filter { ids.contains($0.id) && $0.place == place }.map(\.id))
        if !still.isEmpty { store.remove(still) }
    }
    func clear(_ place: ShelfPlace = .shelf) {
        let all = store.items(in: place)
        guard !all.isEmpty else { return }
        let owned = all.filter(\.owned).count
        if askBeforeClear, owned > 0, !confirm("Clear the \(place.title.lowercased())?", "Your own files stay where they are. \(owned) item\(owned == 1 ? "" : "s") made by the shelf (text, links, images) will move to the Trash.", button: "Clear") { return }
        store.remove(Set(all.map(\.id)))
    }

    override func settingsDidReset() { if isRunning { updateShake() } }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "file-shelf.show", title: "Show File Shelf", icon: "tray.full") { NotchFeature.show(tab: "file-shelf.page") },
         QoLCommand(id: "file-shelf.basket", title: "Show Drop Basket", icon: "basket") { [weak self] in self?.showBasket() },
         QoLCommand(id: "file-shelf.pin", title: "Pin Folder to Shelf…", icon: "pin") { [weak self] in pickFolders("Pin").forEach { self?.pin($0) } },
         QoLCommand(id: "file-shelf.clear", title: "Clear File Shelf", icon: "tray", isDestructive: true) { [weak self] in self?.clear() }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "file-shelf.tile", title: "File Shelf", icon: "tray.full", size: .medium) { ShelfTile(f: self, store: self.store) },
         NotchWidget(id: "file-shelf.page", title: "Shelf", icon: "tray.full.fill", size: .page) { ShelfPage(f: self, store: self.store) }]
    }
    override var settingsView: AnyView? { AnyView(ShelfSettings(f: self)) }

    /// Where macOS saves screenshots: the user's choice in the Screenshot app, else the Desktop.
    static var screenshotsFolder: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let s = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !s.isEmpty {
            let u = URL(fileURLWithPath: (s as NSString).expandingTildeInPath, isDirectory: true)
            var dir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &dir), dir.boolValue { return u }
        }
        return home.appendingPathComponent("Desktop", isDirectory: true)
    }
}

/// Lets the user choose folders. Empty when cancelled.
@MainActor func pickFolders(_ prompt: String) -> [URL] {
    guard !Settings.isTesting else { return [] }
    let p = NSOpenPanel()
    p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true; p.prompt = prompt
    NSApp.activate()
    return p.runModal() == .OK ? p.urls : []
}

private struct ShelfSettings: View {
    @ObservedObject var f: FileShelfFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Behaviour") {
                SettingsRow("Show a basket when you shake the pointer while dragging files", detail: "Drop into it, then drag the files out again, share them or move them to the notch. It hides when empty.") {
                    Toggle("", isOn: $f.basketOnShake).toggleStyle(.switch).onChange(of: f.basketOnShake) { if f.isRunning { f.updateShake() } }
                }
                if f.basketOnShake {
                    ChoiceRow("Shake needed", ShakeSensitivity.allCases, selection: $f.shakeSensitivity) { $0.title }
                        .onChange(of: f.shakeSensitivity) { if f.isRunning { f.updateShake() } }
                }
                SwitchRow("Remove files from the shelf after dragging them out", isOn: $f.removeAfterDrag)
                SwitchRow("Ask before clearing items made by the shelf", isOn: $f.askBeforeClear)
            }
            .springAnimation(value: f.basketOnShake)
            SettingsGroup("Pinned folders", footer: "Shown on the shelf and in the basket. Drop files on one to copy them there; click to open it.") {
                ForEach(f.pinned) { p in
                    FolderRow(folder: p, error: p.url == nil ? "The folder cannot be found." : nil) { f.unpin(p.id) }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Button("Pin Folder…") { pickFolders("Pin").forEach(f.pin) }.glassButtonStyle()
            }
            .springAnimation(value: f.pinned.map(\.id))
            SettingsGroup("Watched folders", footer: "New files appear once they stop changing. Downloads in progress (.crdownload, .download, .part and similar) and hidden files are ignored. Only the folder itself is watched, not the folders inside it.") {
                ForEach(f.watched) { w in
                    FolderRow(folder: w, error: f.watchErrors[w.id]) { f.unwatch(w.id) } extra: {
                        GlassTabs(selection: Binding(get: { w.into }, set: { f.setDestination($0, for: w.id) }), items: ShelfPlace.allCases.map { ($0, $0.title, nil) })
                            .fixedSize().accessibilityLabel("Add to")
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                HStack {
                    Button("Watch Folder…") { pickFolders("Watch").forEach { f.watch($0) } }
                    Button("Downloads") { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first.map { f.watch($0) } }
                    Button("Screenshots") { f.watch(FileShelfFeature.screenshotsFolder) }
                }.glassButtonStyle()
            }
            .springAnimation(value: f.watched.map(\.id))
            SettingsGroup("Appearance") {
                ChoiceRow("Thumbnails", ShelfThumb.allCases, selection: $f.thumbSize) { $0.title }
                SwitchRow("File names on the Shelf tab", isOn: $f.showNames)
                ChoiceRow("Order", ShelfSort.allCases, selection: $f.sort, segmented: false) { $0.title }
            }
        }
    }
}

private struct FolderRow<Extra: View>: View {
    let folder: ShelfFolder
    var error: String?
    let remove: () -> Void
    @ViewBuilder var extra: Extra
    var body: some View {
        HStack {
            Image(nsImage: NSWorkspace.shared.icon(forFile: folder.path)).resizable().frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(folder.name)
                if let error { GlassBadge(error, color: .red, icon: "exclamationmark.triangle") }
                else { Text((folder.path as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Spacer()
            extra
            Button { remove() } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help("Remove")
        }
    }
}
private extension FolderRow where Extra == EmptyView {
    init(folder: ShelfFolder, error: String?, remove: @escaping () -> Void) { self.init(folder: folder, error: error, remove: remove) { EmptyView() } }
}

/// Quick Look panel fed from the shelf.
@MainActor
final class ShelfPreview: NSObject, @preconcurrency QLPreviewPanelDataSource {
    private var urls: [URL] = []
    func show(_ u: [URL]) {
        guard !u.isEmpty, let p = QLPreviewPanel.shared() else { return }
        urls = u; p.dataSource = self; p.reloadData(); p.currentPreviewItemIndex = 0
        // The notch floats above normal windows; the preview has to be above the notch.
        p.level = NSWindow.Level(NSWindow.Level.mainMenu.rawValue + 5)
        NSApp.activate(); p.makeKeyAndOrderFront(nil)
    }
    func close() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let p = QLPreviewPanel.shared(), p.dataSource === self else { return }
        p.orderOut(nil); p.dataSource = nil
    }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt i: Int) -> QLPreviewItem! { urls.indices.contains(i) ? urls[i] as NSURL : nil }
}

/// Small floating window near the pointer that takes whatever is being dragged.
final class BasketPanel: NSPanel {
    var received = false
    var fromShake = false
    init(f: FileShelfFeature) {
        super.init(contentRect: CGRect(x: 0, y: 0, width: 236, height: f.pinned.isEmpty ? 196 : 238), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .popUpMenu; isOpaque = false; backgroundColor = .clear; hasShadow = true; isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]; isMovableByWindowBackground = true; hidesOnDeactivate = false
        let v = NotchDropView(frame: frame)
        v.place = .basket
        v.accept = { [weak f] pb in MainActor.assumeIsolated { f?.store.accept(pb, into: .basket) ?? false } }
        let h = NSHostingView(rootView: BasketView(f: f, store: f.store))
        h.sizingOptions = []; h.frame = v.bounds; h.autoresizingMask = [.width, .height]
        v.addSubview(h); contentView = v
        v.onDrag = { [weak self] e in if e == .dropped { self?.received = true } }
    }
}

struct BasketView: View {
    @ObservedObject var f: FileShelfFeature
    @ObservedObject var store: ShelfStore
    var body: some View {
        let items = store.basket
        VStack(spacing: 8) {
            HStack(spacing: 2) {
                Text("Basket").notchTitle()
                if !items.isEmpty { Text("\(items.count)").notchCaption().counting(items.count) }
                Spacer()
                if !items.isEmpty {
                    GlyphButton("tray.and.arrow.up", "Move to the notch shelf", size: 24) { f.move(items, to: .shelf) }
                    GlyphButton("dot.radiowaves.left.and.right", "AirDrop", size: 24) { f.airDrop(items) }
                    ShareButton(urls: store.urls(items), size: 24)
                }
                GlyphButton("xmark", items.isEmpty ? "Close basket" : "Hide basket; the files stay in it", size: 24) { f.closeBasket() }
            }
            if items.isEmpty { EmptyHint(icon: "arrow.down.to.line", title: "Drop here") }
            else {
                ShelfDragArea(f: f, items: items) {
                    ZStack {
                        ForEach(Array(items.suffix(3).enumerated()), id: \.element.id) { i, item in
                            // Files drop onto the pile and fan out.
                            FileThumb(url: store.urls[item.id], size: 64).rotationEffect(.degrees(Double(i - 1) * 7))
                                .transition(.asymmetric(insertion: .scale(scale: 1.3).combined(with: .opacity).combined(with: .offset(y: -18)), removal: .opacity))
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .springAnimation(value: items.map(\.id))
                }
                Text(items.count == 1 ? items[0].name : "\(items.count) files – drag out together").notchCaption().lineLimit(1).truncationMode(.middle)
            }
            if !f.pinned.isEmpty { PinnedRow(f: f, items: items, compact: true) }
        }
        .padding(12).background(NotchPanelBackground(radius: 22))
        .environment(\.colorScheme, .dark).foregroundStyle(Ink.primary)
    }
}

/// Size of the file previews on the Shelf tab.
enum ShelfThumb: String, Codable, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var side: CGFloat { switch self { case .small: 38; case .medium: 50; case .large: 66 } }
    /// Narrowest cell of the grid.
    var cell: CGFloat { switch self { case .small: 72; case .medium: 88; case .large: 108 } }
}

/// Order of the files on the shelf. The stored order is the order they arrived in.
enum ShelfSort: String, Codable, CaseIterable, Identifiable {
    case oldest, newest, name, kind
    var id: String { rawValue }
    var title: String { switch self { case .oldest: "Oldest first"; case .newest: "Newest first"; case .name: "Name"; case .kind: "Kind" } }
    func apply(_ items: [ShelfItem]) -> [ShelfItem] {
        switch self {
        case .oldest: items
        case .newest: items.reversed()
        case .name: items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .kind:
            items.enumerated().sorted { a, b in
                let x = (a.element.name as NSString).pathExtension.lowercased(), y = (b.element.name as NSString).pathExtension.lowercased()
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }
    }
}

/// How hard the pointer has to be shaken for the basket.
enum ShakeSensitivity: String, Codable, CaseIterable, Identifiable {
    case firm, normal, light
    var id: String { rawValue }
    var title: String { switch self { case .firm: "Firm"; case .normal: "Normal"; case .light: "Light" } }
    func detector() -> ShakeDetector {
        var d = ShakeDetector()
        switch self {
        case .firm: d.turns = 4; d.travel = 40
        case .normal: break
        case .light: d.turns = 2; d.travel = 24
        }
        return d
    }
}

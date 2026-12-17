import SwiftUI
import AppKit
import Quartz
import QoLCore

@MainActor
final class FileShelfFeature: Feature {
    @Setting("file-shelf.basket") var basketOnShake = true
    @Setting("file-shelf.removeAfterDrag") var removeAfterDrag = false
    @Setting("file-shelf.askClear") var askBeforeClear = true
    let store: ShelfStore
    private var monitors: [Any] = []
    private var shake = ShakeDetector()
    private var dragCount = -1
    private(set) var basket: BasketPanel?
    private let preview = ShelfPreview()

    init(store: ShelfStore? = nil) {
        self.store = store ?? ShelfStore()
        super.init(FeatureInfo(id: "file-shelf", title: "File Shelf", summary: "Drop files on the notch to hold them, then drag them out, share, AirDrop or compress them.",
                               icon: "tray.full", category: .notch, enabledByDefault: true, keywords: ["drag", "drop", "airdrop", "basket", "zip"],
                               limitations: "The shelf remembers where files are; it does not copy them. Dropped text, links and images are saved as files in the app's own folder."))
    }
    override func start() throws {
        store.refresh()
        NotchDrop.types = ShelfStore.types; NotchDrop.tab = "file-shelf.page"
        NotchDrop.accept = { [weak self] pb in self?.store.accept(pb) ?? false }
        updateShake()
    }
    override func stop() {
        NotchDrop.accept = nil
        monitors.forEach(NSEvent.removeMonitor); monitors = []
        basket?.orderOut(nil); basket = nil
        preview.close()
    }
    func updateShake() {
        monitors.forEach(NSEvent.removeMonitor); monitors = []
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
            guard basket == nil, shake.move(x: NSEvent.mouseLocation.x, at: e.timestamp) else { return }
            // A changed drag pasteboard means something is really being dragged, not a selection or a window.
            let pb = NSPasteboard(name: .drag)
            guard pb.changeCount != dragCount, pb.availableType(from: ShelfStore.types) != nil else { return }
            showBasket()
        default:
            if let b = basket, !b.received { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in if self?.basket === b, !b.received { self?.closeBasket() } } }
        }
    }
    func showBasket() {
        let b = BasketPanel(f: self)
        let p = NSEvent.mouseLocation, s = (NSScreen.underMouse ?? NSScreen.main)?.visibleFrame ?? .zero
        b.setFrameOrigin(CGPoint(x: min(max(p.x + 24, s.minX + 8), s.maxX - b.frame.width - 8), y: min(max(p.y - b.frame.height - 12, s.minY + 8), s.maxY - b.frame.height - 8)))
        b.orderFrontRegardless(); basket = b
    }
    func closeBasket() { basket?.orderOut(nil); basket = nil }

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
    func zip(_ i: [ShelfItem]) {
        let u = store.urls(i)
        Task {
            do { let z = try await store.zip(u); Toast.show("Created \(z.lastPathComponent)", icon: "archivebox") }
            catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
        }
    }
    func reveal(_ i: [ShelfItem]) { NSWorkspace.shared.activateFileViewerSelecting(store.urls(i)) }
    func open(_ i: [ShelfItem]) { store.urls(i).forEach { NSWorkspace.shared.open($0) } }
    func quickLook(_ i: [ShelfItem]) { preview.show(store.urls(i)) }
    func dragged(_ ids: Set<UUID>) { if removeAfterDrag { store.remove(ids) } }
    func clear() {
        guard !store.items.isEmpty else { return }
        let owned = store.items.filter(\.owned).count
        if askBeforeClear, owned > 0, !confirm("Clear the shelf?", "Your own files stay where they are. \(owned) item\(owned == 1 ? "" : "s") made by the shelf (text, links, images, archives) will move to the Trash.", button: "Clear") { return }
        store.remove(Set(store.items.map(\.id)))
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "file-shelf.show", title: "Show File Shelf", icon: "tray.full") { NotchFeature.show(tab: "file-shelf.page") },
         QoLCommand(id: "file-shelf.basket", title: "New Drop Basket", icon: "basket") { [weak self] in self?.closeBasket(); self?.showBasket() },
         QoLCommand(id: "file-shelf.clear", title: "Clear File Shelf", icon: "tray", isDestructive: true) { [weak self] in self?.clear() }]
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "file-shelf.tile", title: "File Shelf", icon: "tray.full", size: .medium) { ShelfTile(f: self, store: self.store) },
         NotchWidget(id: "file-shelf.page", title: "Shelf", icon: "tray.full.fill", size: .page) { ShelfPage(f: self, store: self.store) }]
    }
    override var settingsView: AnyView? { AnyView(ShelfSettings(f: self)) }
}

private struct ShelfSettings: View {
    @ObservedObject var f: FileShelfFeature
    var body: some View {
        SettingsGroup("File shelf") {
            SettingsRow("Show a basket when you shake the pointer while dragging") { Toggle("", isOn: $f.basketOnShake).toggleStyle(.switch).onChange(of: f.basketOnShake) { if f.isRunning { f.updateShake() } } }
            SettingsRow("Remove files from the shelf after dragging them out") { Toggle("", isOn: $f.removeAfterDrag).toggleStyle(.switch) }
            SettingsRow("Ask before clearing items made by the shelf") { Toggle("", isOn: $f.askBeforeClear).toggleStyle(.switch) }
        }
    }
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
    init(f: FileShelfFeature) {
        super.init(contentRect: CGRect(x: 0, y: 0, width: 190, height: 170), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .popUpMenu; isOpaque = false; backgroundColor = .clear; hasShadow = true; isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]; isMovableByWindowBackground = true; hidesOnDeactivate = false
        let v = NotchDropView(frame: frame)
        let h = NSHostingView(rootView: BasketView(f: f, store: f.store))
        h.sizingOptions = []; h.frame = v.bounds; h.autoresizingMask = [.width, .height]
        v.addSubview(h); contentView = v
        v.onDrag = { [weak self] e in if e == .dropped { self?.received = true } }
    }
}

struct BasketView: View {
    let f: FileShelfFeature
    @ObservedObject var store: ShelfStore
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Shelf").notchTitle(); Spacer()
                GlyphButton("xmark", "Close basket", size: 20) { f.closeBasket() }
            }
            if store.items.isEmpty { EmptyHint(icon: "arrow.down.to.line", title: "Drop here") }
            else {
                ShelfDragArea(f: f, items: store.items) {
                    ZStack {
                        ForEach(Array(store.items.suffix(3).enumerated()), id: \.element.id) { i, item in
                            FileThumb(url: store.urls[item.id], size: 64).rotationEffect(.degrees(Double(i - 1) * 7))
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Text("\(store.items.count) file\(store.items.count == 1 ? "" : "s") – drag out together").notchCaption()
            }
        }
        .padding(12).background(Color(white: 0.09), in: .rect(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.14)))
        .environment(\.colorScheme, .dark).foregroundStyle(Ink.primary)
    }
}

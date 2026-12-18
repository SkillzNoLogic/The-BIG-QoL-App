import SwiftUI
import AppKit
import QuickLookThumbnailing
import QoLCore

struct FileThumb: View {
    let url: URL?
    var size: CGFloat
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).clipShape(.rect(cornerRadius: 5, style: .continuous)).transition(.opacity) }
            else if let url { Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().aspectRatio(contentMode: .fit).transition(.opacity) }
            else { Image(systemName: "externaldrive.badge.xmark").font(.system(size: size * 0.4)).foregroundStyle(Ink.tertiary) }
        }
        .frame(width: size, height: size)
        // The preview fades in over the file icon when Quick Look has made it.
        .springAnimation(value: image != nil, Motion.gentle)
        .task(id: url) {
            image = nil
            guard let url else { return }
            let r = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: 2, representationTypes: .thumbnail)
            if let t = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: r) { image = t.nsImage }
        }
        .accessibilityHidden(true)
    }
}

struct ShelfTile: View {
    @ObservedObject var f: FileShelfFeature
    @ObservedObject var store: ShelfStore
    var body: some View {
        if store.items.isEmpty {
            EmptyHint(icon: "tray.and.arrow.down", title: "Drop files here")
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.16), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Shelf").notchTitle(); Text("\(store.items.count)").notchCaption().counting(store.items.count); Spacer()
                    GlyphButton("dot.radiowaves.left.and.right", "AirDrop all", size: 22) { f.airDrop(store.items) }
                    GlyphButton("arrow.up.right", "Open shelf", size: 22) { NotchFeature.show(tab: "file-shelf.page") }
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(f.sortedItems) { i in
                            ShelfDragArea(f: f, items: [i]) { FileThumb(url: store.urls[i.id], size: 52).hoverLift(1.06) }.help(i.name)
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                    }
                    .springAnimation(value: f.sortedItems.map(\.id))
                }.scrollIndicators(.never)
                Spacer(minLength: 0)
            }
        }
    }
}

struct ShelfPage: View {
    @ObservedObject var f: FileShelfFeature
    @ObservedObject var store: ShelfStore
    var body: some View {
        VStack(spacing: 10) {
            PinnedRow(f: f, items: store.target)
            if store.items.isEmpty {
                EmptyHint(icon: "tray.and.arrow.down", title: "Drop files, links, images or text here", detail: "They stay until you remove them. Drag them out anywhere, one by one or together.")
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.16), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: f.thumbSize.cell, maximum: f.thumbSize.cell + 22), spacing: 8)], spacing: 8) {
                        ForEach(f.sortedItems) { cell($0).transition(.scale(scale: 0.7).combined(with: .opacity)) }
                    }.glassGroup(spacing: 4)
                    .springAnimation(value: f.sortedItems.map(\.id))
                }.scrollIndicators(.never).frame(maxHeight: .infinity)
                bar
            }
        }
        .onAppear { store.refresh() }
    }

    private func cell(_ i: ShelfItem) -> some View {
        let on = store.selection.contains(i.id)
        return ShelfDragArea(f: f, items: on ? store.target : [i], item: i) {
            VStack(spacing: 5) {
                FileThumb(url: store.urls[i.id], size: f.thumbSize.side)
                if f.showNames { Text(i.name).font(.system(size: 10.5, weight: .medium)).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center).frame(height: 26, alignment: .top) }
            }
            .frame(maxWidth: .infinity).padding(7)
            .notchCard(12, tint: on ? Ink.blue.opacity(0.45) : nil)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(on ? Ink.blue.opacity(0.8) : .clear, lineWidth: 1.5))
            .springAnimation(value: on, Motion.snappy)
            .hoverLift(1.03)
        }
        .help(f.showNames ? "" : i.name)
        .accessibilityElement(children: .ignore).accessibilityLabel(i.name).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { store.selection.formSymmetricDifference([i.id]) }
        .accessibilityAction(named: "Open") { f.open([i]) }
        .accessibilityAction(named: "Remove") { store.remove([i.id]) }
    }

    private var bar: some View {
        let t = store.target, n = store.selection.count
        return HStack(spacing: 6) {
            Text(n > 0 ? "\(n) selected" : "\(store.items.count) item\(store.items.count == 1 ? "" : "s")").notchCaption().counting(n > 0 ? n : store.items.count)
            if n > 0 { Button("Deselect") { store.selection = [] }.buttonStyle(PillButtonStyle(tint: Ink.blue)).transition(.scale(scale: 0.8, anchor: .leading).combined(with: .opacity)) }
            Spacer()
            GlyphButton("eye", "Quick Look") { f.quickLook(t) }
            GlyphButton("doc.on.doc", "Copy") { f.copy(t) }
            GlyphButton("archivebox", "Compress") { f.zip(t) }
            if t.contains(where: { Shrinker.kind(of: store.urls[$0.id] ?? URL(fileURLWithPath: $0.name)) != nil }) {
                GlyphButton("arrow.down.right.and.arrow.up.left", "Make smaller copies") { f.shrink(t) }
            }
            GlyphButton("dot.radiowaves.left.and.right", "AirDrop") { f.airDrop(t) }
            ShareButton(urls: store.urls(t))
            GlyphButton("folder", "Show in Finder") { f.reveal(t) }
            GlyphButton("trash", n > 0 ? "Remove from shelf" : "Clear shelf", tint: Ink.red) { n > 0 ? store.remove(store.selection) : f.clear() }
        }.frame(height: 28).glassGroup(spacing: 3).springAnimation(value: n > 0, Motion.snappy)
    }
}

struct ShareButton: View {
    let urls: [URL]
    var size: CGFloat = 26
    @State private var anchor = AnchorView()
    var body: some View {
        GlyphButton("square.and.arrow.up", "Share", size: size) {
            guard !urls.isEmpty else { return }
            NSSharingServicePicker(items: urls).show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        }.background(AnchorHost(view: anchor))
    }
    final class AnchorView: NSView {}
    struct AnchorHost: NSViewRepresentable { let view: AnchorView; func makeNSView(context: Context) -> AnchorView { view }; func updateNSView(_ v: AnchorView, context: Context) {} }
}

/// SwiftUI drags carry one item only; this AppKit layer drags many, handles selection and the context menu.
struct ShelfDragArea<Content: View>: View {
    let f: FileShelfFeature
    var items: [ShelfItem]
    var item: ShelfItem?
    @ViewBuilder var content: Content
    var body: some View { content.overlay(ShelfDragHost(f: f, items: items, item: item)) }
}

struct ShelfDragHost: NSViewRepresentable {
    let f: FileShelfFeature
    var items: [ShelfItem]
    var item: ShelfItem?
    func makeNSView(context: Context) -> ShelfDragSource { ShelfDragSource(f: f) }
    func updateNSView(_ v: ShelfDragSource, context: Context) { v.items = items; v.item = item }
}

final class ShelfDragSource: NSView, NSDraggingSource {
    private weak var f: FileShelfFeature?
    var items: [ShelfItem] = []
    var item: ShelfItem?
    private var down: NSPoint?
    /// Where the dragged items come from.
    var place: ShelfPlace? { items.first?.place }
    init(f: FileShelfFeature) { self.f = f; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { false }

    override func mouseDown(with e: NSEvent) {
        down = e.locationInWindow
        if e.clickCount == 2, let i = item ?? items.first { f?.open([i]); down = nil }
    }
    override func mouseUp(with e: NSEvent) {
        guard down != nil, let i = item, let s = f?.store else { return }
        down = nil
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.shift) { s.selection.formSymmetricDifference([i.id]) }
        else { s.selection = s.selection == [i.id] ? [] : [i.id] }
    }
    override func mouseDragged(with e: NSEvent) {
        guard let d = down, hypot(e.locationInWindow.x - d.x, e.locationInWindow.y - d.y) > 4, let f else { return }
        down = nil
        let p = convert(e.locationInWindow, from: nil)
        let drag = items.compactMap { i in f.store.urls[i.id].map { (i, $0) } }.enumerated().map { n, x -> NSDraggingItem in
            let di = NSDraggingItem(pasteboardWriter: x.1 as NSURL)
            let o = CGFloat(min(n, 4)) * 5
            di.setDraggingFrame(CGRect(x: p.x - 24 + o, y: p.y - 24 - o, width: 48, height: 48), contents: NSWorkspace.shared.icon(forFile: x.1.path))
            return di
        }
        guard !drag.isEmpty else { return }
        beginDraggingSession(with: drag, event: e, source: self).draggingFormation = .stack
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { c == .outsideApplication ? [.copy, .move, .link, .generic] : .copy }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) {
        guard let f, !operation.isEmpty, let from = place else { return }
        let ids = Set(items.map(\.id))
        // Finder may have moved the files: follow them first, so that only files still in the shelf's own folder can go to the Trash.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { f.store.refresh(); f.dragged(ids, from: from) }
    }

    override func menu(for e: NSEvent) -> NSMenu? {
        guard let f, !items.isEmpty else { return nil }
        let t = items, m = NSMenu()
        func add(_ title: String, _ icon: String, _ a: @escaping @MainActor () -> Void) { m.addItem(ClosureItem(title, icon, a)) }
        add("Open", "arrow.up.forward.app") { f.open(t) }
        add("Quick Look", "eye") { f.quickLook(t) }
        add("Show in Finder", "folder") { f.reveal(t) }
        m.addItem(.separator())
        add("Copy", "doc.on.doc") { f.copy(t) }
        add("AirDrop", "dot.radiowaves.left.and.right") { f.airDrop(t) }
        let urls = f.store.urls(t), from = place ?? .shelf
        if !f.pinned.isEmpty {
            let sub = NSMenu()
            for p in f.pinned { sub.addItem(ClosureItem(p.name, "folder") { f.copy(urls, to: p) }) }
            let i = NSMenuItem(title: "Copy to", action: nil, keyEquivalent: ""); i.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil); i.submenu = sub
            m.addItem(i)
        }
        m.addItem(.separator())
        add("Compress", "archivebox") { f.zip(t) }
        if urls.contains(where: FileShelfFeature.isZip) { add("Expand", "archivebox.circle") { f.unzip(t) } }
        if urls.contains(where: { Shrinker.kind(of: $0) != nil }) { add("Make Smaller Copy", "arrow.down.right.and.arrow.up.left") { f.shrink(t) } }
        if urls.count == 1, (try? urls[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, !f.pinned.contains(where: { $0.path == urls[0].standardizedFileURL.path }) {
            add("Pin Folder", "pin") { f.pin(urls[0]) }
        }
        m.addItem(.separator())
        if from == .basket { add("Move to Shelf", "tray.and.arrow.up") { f.move(t, to: .shelf) } }
        else { add("Move to Basket", "basket") { f.move(t, to: .basket) } }
        add(from == .basket ? "Remove from Basket" : "Remove from Shelf", "minus.circle") { f.store.remove(Set(t.map(\.id))) }
        return m
    }
}

/// Menu item that runs a closure.
final class ClosureItem: NSMenuItem {
    private let run: @MainActor () -> Void
    init(_ title: String, _ icon: String? = nil, _ run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        image = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }
    required init(coder: NSCoder) { run = {}; super.init(coder: coder) }
    @objc private func fire() { MainActor.assumeIsolated { run() } }
}

/// Pinned folders as drop targets: drop to copy there, click to open.
struct PinnedRow: View {
    @ObservedObject var f: FileShelfFeature
    /// What "Copy here" in a folder's menu copies.
    var items: [ShelfItem]
    var compact = false
    var body: some View {
        if !f.pinned.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(f.pinned) { PinnedChip(f: f, folder: $0, items: items, compact: compact) }
                }
            }.scrollIndicators(.never).frame(height: compact ? 30 : 28)
        }
    }
}

struct PinnedChip: View {
    let f: FileShelfFeature
    let folder: ShelfFolder
    var items: [ShelfItem]
    var compact = false
    @State private var targeted = false
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: targeted ? "folder.fill.badge.plus" : "folder.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(targeted ? Ink.blue : Ink.secondary)
                .contentTransition(.symbolEffect(.replace))
            if !compact || f.pinned.count < 3 { Text(folder.name).font(.system(size: 11, weight: .medium)).lineLimit(1).frame(maxWidth: 110) }
        }
        .padding(.horizontal, 9).frame(height: 26)
        .notchGlass(Capsule(), tint: targeted ? Ink.blue.opacity(0.45) : nil)
        .overlay(Capsule().strokeBorder(targeted ? Ink.blue.opacity(0.9) : .clear, lineWidth: 1.2))
        .scaleEffect(targeted && !Motion.reduced ? 1.06 : 1)
        .springAnimation(value: targeted, Motion.snappy)
        .overlay(FolderDropHost(f: f, folder: folder, items: items, targeted: $targeted))
        .help("\(folder.name) – drop files to copy them here, click to open")
        .accessibilityElement(children: .ignore).accessibilityLabel("Pinned folder \(folder.name)").accessibilityAddTraits(.isButton)
        .accessibilityAction { f.open(folder) }
    }
}

struct FolderDropHost: NSViewRepresentable {
    let f: FileShelfFeature
    let folder: ShelfFolder
    var items: [ShelfItem]
    @Binding var targeted: Bool
    func makeNSView(context: Context) -> FolderDropView { FolderDropView() }
    func updateNSView(_ v: FolderDropView, context: Context) {
        v.f = f; v.folder = folder; v.items = items
        v.onTarget = { t in if targeted != t { targeted = t } }
    }
}

/// AppKit drop target: SwiftUI drop modifiers would take every drag over the notch, not only those over the chip.
final class FolderDropView: NSView {
    weak var f: FileShelfFeature?
    var folder: ShelfFolder?
    var items: [ShelfItem] = []
    var onTarget: ((Bool) -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.fileURL]) }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { false }
    private func urls(_ s: NSDraggingInfo) -> [URL] { s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [] }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation {
        guard !urls(s).isEmpty else { return [] }
        onTarget?(true); return .copy
    }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation { urls(s).isEmpty ? [] : .copy }
    override func draggingExited(_ s: NSDraggingInfo?) { onTarget?(false) }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        onTarget?(false)
        let u = urls(s)
        guard let f, let folder, !u.isEmpty else { return false }
        f.copy(u, to: folder); return true
    }
    override func mouseUp(with e: NSEvent) { if let f, let folder, bounds.contains(convert(e.locationInWindow, from: nil)) { f.open(folder) } }
    override func mouseDown(with e: NSEvent) {}
    override func menu(for e: NSEvent) -> NSMenu? {
        guard let f, let folder else { return nil }
        let m = NSMenu(), urls = f.store.urls(items)
        m.addItem(ClosureItem("Open", "folder") { f.open(folder) })
        if let u = folder.url { m.addItem(ClosureItem("Show in Finder", "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([u]) }) }
        if !urls.isEmpty { m.addItem(ClosureItem(urls.count == 1 ? "Copy \(urls[0].lastPathComponent) Here" : "Copy \(urls.count) Items Here", "doc.on.doc") { f.copy(urls, to: folder) }) }
        m.addItem(.separator())
        m.addItem(ClosureItem("Unpin", "pin.slash") { f.unpin(folder.id) })
        return m
    }
}

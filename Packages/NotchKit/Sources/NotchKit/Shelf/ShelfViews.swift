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
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).clipShape(.rect(cornerRadius: 5, style: .continuous)) }
            else if let url { Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().aspectRatio(contentMode: .fit) }
            else { Image(systemName: "externaldrive.badge.xmark").font(.system(size: size * 0.4)).foregroundStyle(Ink.tertiary) }
        }
        .frame(width: size, height: size)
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
    let f: FileShelfFeature
    @ObservedObject var store: ShelfStore
    var body: some View {
        if store.items.isEmpty {
            EmptyHint(icon: "tray.and.arrow.down", title: "Drop files here")
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.16), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Shelf").notchTitle(); Text("\(store.items.count)").notchCaption(); Spacer()
                    GlyphButton("dot.radiowaves.left.and.right", "AirDrop all", size: 22) { f.airDrop(store.items) }
                    GlyphButton("arrow.up.right", "Open shelf", size: 22) { NotchFeature.show(tab: "file-shelf.page") }
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(store.items) { i in
                            ShelfDragArea(f: f, items: [i]) { FileThumb(url: store.urls[i.id], size: 52) }.help(i.name)
                        }
                    }
                }.scrollIndicators(.never)
                Spacer(minLength: 0)
            }
        }
    }
}

struct ShelfPage: View {
    let f: FileShelfFeature
    @ObservedObject var store: ShelfStore
    var body: some View {
        VStack(spacing: 10) {
            if store.items.isEmpty {
                EmptyHint(icon: "tray.and.arrow.down", title: "Drop files, links, images or text here", detail: "They stay until you remove them. Drag them out anywhere, one by one or together.")
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.16), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 110), spacing: 8)], spacing: 8) {
                        ForEach(store.items) { cell($0) }
                    }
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
                FileThumb(url: store.urls[i.id], size: 50)
                Text(i.name).font(.system(size: 10.5, weight: .medium)).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center).frame(height: 26, alignment: .top)
            }
            .frame(maxWidth: .infinity).padding(7)
            .background(on ? Ink.blue.opacity(0.28) : Ink.card, in: .rect(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(on ? Ink.blue.opacity(0.8) : .clear, lineWidth: 1.5))
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(i.name).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { store.selection.formSymmetricDifference([i.id]) }
        .accessibilityAction(named: "Open") { f.open([i]) }
        .accessibilityAction(named: "Remove") { store.remove([i.id]) }
    }

    private var bar: some View {
        let t = store.target, n = store.selection.count
        return HStack(spacing: 6) {
            Text(n > 0 ? "\(n) selected" : "\(store.items.count) item\(store.items.count == 1 ? "" : "s")").notchCaption()
            if n > 0 { Button("Deselect") { store.selection = [] }.buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.blue) }
            Spacer()
            GlyphButton("eye", "Quick Look") { f.quickLook(t) }
            GlyphButton("doc.on.doc", "Copy") { f.copy(t) }
            GlyphButton("archivebox", "Compress") { f.zip(t) }
            GlyphButton("dot.radiowaves.left.and.right", "AirDrop") { f.airDrop(t) }
            ShareButton(urls: store.urls(t))
            GlyphButton("folder", "Show in Finder") { f.reveal(t) }
            GlyphButton("trash", n > 0 ? "Remove from shelf" : "Clear shelf", tint: Ink.red) { n > 0 ? store.remove(store.selection) : f.clear() }
        }.frame(height: 28)
    }
}

struct ShareButton: View {
    let urls: [URL]
    @State private var anchor = AnchorView()
    var body: some View {
        GlyphButton("square.and.arrow.up", "Share") {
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
        guard let f, !operation.isEmpty else { return }
        f.dragged(Set(items.map(\.id)))
        // Finder may have moved the files: follow them.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { f.store.refresh() }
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
        add("Compress", "archivebox") { f.zip(t) }
        add("AirDrop", "dot.radiowaves.left.and.right") { f.airDrop(t) }
        m.addItem(.separator())
        add("Remove from Shelf", "minus.circle") { f.store.remove(Set(t.map(\.id))) }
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

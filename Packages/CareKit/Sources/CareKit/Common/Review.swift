import SwiftUI
import QuickLook
import UniformTypeIdentifiers
import QoLCore

/// One thing that could be moved to the Trash, and why that is (or is not) a good idea.
struct CareItem: Identifiable, Hashable, Sendable {
    let url: URL
    var group: String
    var why: String
    var size: Int64 = 0
    var modified: Date?
    /// Ticked after a scan. Only for things that rebuild themselves or that clearly belong to the thing being removed.
    var preselected = false
    var warning: String?
    /// Bundle id of the app that uses it. Re-checked right before trashing.
    var owner: String?
    /// Something inside could not be read: `size` is then only a lower bound.
    var partlyUnreadable = false
    var id: String { url.path }
    var sizeText: String { partlyUnreadable ? (size > 0 ? "over \(size.fileSize)" : "Unknown size") : size.fileSize }
    /// Never ticks, and says so, when macOS kept us from seeing everything that would be removed.
    mutating func note(_ s: DiskScan.Summary) {
        guard s.unreadable > 0 else { return }
        partlyUnreadable = true; preselected = false
        warning = ["macOS did not let this app look at everything inside.", warning].compactMap { $0 }.joined(separator: " ")
    }
}

typealias Trasher = @Sendable ([URL]) -> SafeFiles.Outcome

/// scan → exact list → selection → confirm → trash → report. Shared by everything in this module that removes files.
@MainActor final class ReviewModel: ObservableObject {
    @Published var items: [CareItem] = []
    @Published var selected: Set<String> = []
    @Published private(set) var busy: String?
    @Published var report: String?
    @Published private(set) var problems: [String] = []
    @Published private(set) var scanned = false
    /// Only a scan can be cancelled; a move to the Trash runs to its end.
    @Published private(set) var isScanning = false
    /// Last look before anything moves: drops items which are no longer safe and says why. Runs off the main thread.
    var recheck: (@Sendable ([CareItem]) -> (ok: [CareItem], dropped: [String]))?
    /// Runs after confirmation, before trashing (quit an app, unload an agent). Return an error to abort.
    var prepare: (([CareItem]) async -> String?)?
    var didTrash: (([URL]) -> Void)?
    private let trasher: Trasher
    private let ask: @MainActor (String, String, String) -> Bool
    private var task: Task<Void, Never>?

    init(trasher: @escaping Trasher = { SafeFiles.trash($0) },
         ask: @escaping @MainActor (String, String, String) -> Bool = { confirm($0, $1, button: $2) }) {
        self.trasher = trasher; self.ask = ask
    }
    var selectedItems: [CareItem] { items.filter { selected.contains($0.id) } }
    var selectedSize: Int64 { selectedItems.reduce(0) { $0 + $1.size } }
    var groups: [(name: String, items: [CareItem])] {
        var order: [String] = [], map: [String: [CareItem]] = [:]
        for i in items { if map[i.group] == nil { order.append(i.group) }; map[i.group, default: []].append(i) }
        return order.map { ($0, map[$0]!) }
    }

    func scan(_ label: String, _ work: @escaping @Sendable () -> (items: [CareItem], notes: [String])) {
        cancel()
        busy = label; isScanning = true; report = nil; problems = []
        task = Task { [weak self] in
            let job = Task.detached(priority: .utility) { work() }
            let r = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.show(r.items, notes: r.notes)
            self.busy = nil; self.isScanning = false
        }
    }
    func show(_ new: [CareItem], notes: [String] = []) {
        // Never offer what SafeFiles would refuse, nor the same path twice, nor something inside another listed item.
        var seen = Set<String>()
        let allowed = new.filter { SafeFiles.refusal(for: $0.url) == nil && seen.insert($0.id).inserted }
        items = allowed.filter { i in !Self.ancestors(i.id).contains { seen.contains($0) } }
        selected = Set(items.filter(\.preselected).map(\.id)); problems = notes; scanned = true
    }
    private static func ancestors(_ p: String) -> [String] {
        var u = URL(fileURLWithPath: p).deletingLastPathComponent(), out: [String] = []
        while u.path.count > 1 { out.append(u.path); u.deleteLastPathComponent() }
        return out
    }
    func cancel() { guard isScanning else { return }; task?.cancel(); task = nil; busy = nil; isScanning = false }
    func reset() { cancel(); items = []; selected = []; report = nil; problems = []; scanned = false }

    func trashSelected(_ title: String = "Move to the Trash?") { Task { await trashNow(title) } }

    static func summary(_ list: [CareItem]) -> String {
        let shown = list.sorted { $0.size > $1.size }.prefix(12).map { i in
            "• \((i.url.path as NSString).abbreviatingWithTildeInPath) (\(i.sizeText))" + (i.warning.map { "\n   Warning: \($0)" } ?? "")
        }
        let rest = list.count - shown.count
        return shown.joined(separator: "\n") + (rest > 0 ? "\n…and \(rest) more, all ticked in the list." : "")
            + "\n\nYou can put them back from the Trash. Disk space is freed only when the Trash is emptied."
    }
    func trashNow(_ title: String) async {
        let chosen = selectedItems
        guard !chosen.isEmpty, busy == nil else { return }
        guard ask(title, Self.summary(chosen), "Move \(chosen.count) to Trash") else { return }
        busy = "Checking…"; problems = []; report = nil
        if let prepare, let error = await prepare(chosen) { busy = nil; problems = [error]; return }
        let recheck = self.recheck, trasher = self.trasher
        busy = "Moving to the Trash…"
        let (out, dropped, sizes) = await Task.detached { () -> (SafeFiles.Outcome, [String], [String: Int64]) in
            let r = recheck?(chosen) ?? (chosen, [])
            return (trasher(r.0.map(\.url)), r.1, Dictionary(r.0.map { ($0.id, $0.size) }, uniquingKeysWith: { a, _ in a }))
        }.value
        let gone = Set(out.removed.map(\.path))
        items.removeAll { gone.contains($0.id) }; selected.subtract(gone)
        let bytes = gone.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }
        problems = dropped + out.failed.map { "\($0.0.lastPathComponent): \($0.1)" }
        report = gone.isEmpty ? "Nothing was moved." : "Moved \(gone.count) item\(gone.count == 1 ? "" : "s") (\(bytes.fileSize)) to the Trash. Empty the Trash to free the space."
        busy = nil
        didTrash?(out.removed)
    }
}

/// The exact list, grouped, with sizes and reasons.
struct ReviewList: View {
    @ObservedObject var model: ReviewModel
    var empty = "Nothing found."
    var confirmTitle = "Move to the Trash?"
    var maxHeight: CGFloat = 340
    var showsEmptyTrash = true
    @State private var preview: URL?
    @State private var collapsed: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let b = model.busy {
                StatusStrip(b, busy: true) { if model.isScanning { Button("Cancel") { model.cancel() }.glassButtonStyle() } }
            }
            if let r = model.report {
                StatusStrip(r, symbol: "checkmark.circle.fill", color: .green) {
                    if showsEmptyTrash { Button("Empty Trash…") { TrashControl.emptyWithConfirmation() }.glassButtonStyle() }
                }.bounceOnAppear()
            }
            ForEach(model.problems.prefix(8), id: \.self) { p in
                Label(p, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.secondary).symbolRenderingMode(.multicolor).fixedSize(horizontal: false, vertical: true).streamIn()
            }
            if model.problems.count > 8 { Text("…and \(model.problems.count - 8) more notes").font(.caption).foregroundStyle(.secondary) }
            if model.items.isEmpty {
                if !model.scanned, model.busy == nil { EmptyStateView("Nothing searched yet", message: "Start a scan to see what could go. Nothing moves without asking.", symbol: "magnifyingglass").streamIn() }
                if model.scanned, model.busy == nil { EmptyStateView(empty, symbol: "checkmark.seal").bounceOnAppear().streamIn() }
            } else {
                HStack(spacing: 10) {
                    SummaryTile("Found · \(model.items.count) in \(model.groups.count) group\(model.groups.count == 1 ? "" : "s")",
                                value: model.items.reduce(Int64(0)) { $0 + $1.size }.fileSize, symbol: "tray.full.fill", color: .blue)
                    SummaryTile("Selected · \(model.selectedItems.count) of \(model.items.count)", value: model.selectedSize.fileSize,
                                symbol: "checkmark.circle.fill", color: model.selected.isEmpty ? .gray : .red)
                }.glassGroup(spacing: 10).streamIn()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.groups, id: \.name) { g in
                            header(g)
                            if !collapsed.contains(g.name) { ForEach(g.items) { row($0).streamIn() } }
                        }
                    }.padding(.trailing, 8)
                }.frame(height: min(maxHeight, CGFloat(model.items.count) * 42 + CGFloat(model.groups.count) * 36))
                HStack {
                    Text("\(model.selectedItems.count) of \(model.items.count) selected · \(model.selectedSize.fileSize)").monospacedDigit().numericTransition().foregroundStyle(.secondary)
                    Spacer()
                    Button("Select None") { Motion.animate { model.selected = [] } }.glassButtonStyle().disabled(model.selected.isEmpty)
                    Button { model.trashSelected(confirmTitle) } label: { Label("Move to Trash…", systemImage: "trash") }
                        .destructiveAction().disabled(model.selectedItems.isEmpty || model.busy != nil)
                }
            }
        }
        .springAnimation(value: model.items.count)
        .springAnimation(value: model.selected)
        .springAnimation(value: collapsed)
        .springAnimation(value: model.busy)
        .springAnimation(value: model.report)
        .quickLookPreview($preview)
    }
    /// The icon of the file's type, from its extension only: no disk access on the main thread.
    static func kindIcon(_ u: URL) -> NSImage {
        let e = u.pathExtension, t = e.isEmpty ? nil : UTType(filenameExtension: e)
        return NSWorkspace.shared.icon(for: t ?? (u.hasDirectoryPath ? .folder : .data))
    }
    private func header(_ g: (name: String, items: [CareItem])) -> some View {
        let ids = Set(g.items.map(\.id)), all = ids.isSubset(of: model.selected), icon = CareIcon.group(g.name)
        return HStack(spacing: 8) {
            Toggle("Select all in \(g.name)", isOn: Binding(get: { all }, set: { $0 ? model.selected.formUnion(ids) : model.selected.subtract(ids) })).labelsHidden()
            Button { Motion.animate { if !collapsed.insert(g.name).inserted { collapsed.remove(g.name) } } } label: {
                HStack(spacing: 8) {
                    IconTile(icon.symbol, color: icon.color, size: 22)
                    Text(g.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("\(g.items.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit().numericTransition()
                    Chevron(expanded: !collapsed.contains(g.name))
                    Spacer()
                    Text(g.items.reduce(Int64(0)) { $0 + $1.size }.fileSize).font(.subheadline.weight(.medium)).monospacedDigit().numericTransition()
                }.contentShape(.rect)
            }.buttonStyle(.plain).accessibilityLabel("\(g.name), show or hide items")
        }.padding(.top, 8).padding(.bottom, 2)
    }
    private func row(_ i: CareItem) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Toggle("Select \(i.url.lastPathComponent)", isOn: Binding(get: { model.selected.contains(i.id) }, set: { if $0 { model.selected.insert(i.id) } else { model.selected.remove(i.id) } })).labelsHidden()
            Image(nsImage: Self.kindIcon(i.url)).resizable().frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text((i.url.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(i.url.path)
                Text(i.warning.map { "Warning: \($0)" } ?? i.why).font(.caption).foregroundStyle(i.warning == nil ? Color.secondary : .orange).lineLimit(2).help(i.why)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(i.sizeText).monospacedDigit()
                if let m = i.modified { Text(m, format: .dateTime.day().month().year()).font(.caption).foregroundStyle(.secondary) }
            }
            HStack(spacing: 2) {
                Button { preview = i.url } label: { Image(systemName: "eye") }.accessibilityLabel("Quick Look").help("Quick Look")
                Button { NSWorkspace.shared.activateFileViewerSelecting([i.url]) } label: { Image(systemName: "folder") }.accessibilityLabel("Show in Finder").help("Show in Finder")
            }.buttonStyle(.borderless).foregroundStyle(.secondary)
        }.padding(.leading, 22).padding(.vertical, 3)
    }
}

/// Emptying is always done by Finder after a confirmation: this app has no permanent delete of its own.
@MainActor enum TrashControl {
    static func emptyWithConfirmation() {
        guard confirm("Empty the Trash?", "Finder will permanently delete everything in the Trash, including items other apps put there. This cannot be undone.", button: "Empty Trash") else { return }
        Task {
            let r = await Shell.appleScript("tell application \"Finder\"\nif (count of items in trash) > 0 then empty trash\nend tell", timeout: 600)
            Toast.show(r.ok ? "Trash emptied" : "Finder could not empty the Trash: \(CareText.firstLine(r.stderr))", icon: r.ok ? "trash" : "exclamationmark.triangle")
        }
    }
}

enum CareText {
    static func firstLine(_ s: String) -> String { s.split(separator: "\n").first.map(String.init) ?? "unknown error" }
}

/// Feature-owned windows for things started from commands. Closed by `stop()`.
@MainActor final class CareWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let onClose: (() -> Void)?
    init(onClose: (() -> Void)? = nil) { self.onClose = onClose }
    func show<V: View>(_ title: String, size: CGSize = CGSize(width: 680, height: 560), @ViewBuilder _ view: () -> V) {
        guard !Settings.isTesting else { return }
        let w = window ?? NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false; w.title = title; w.delegate = self; w.titlebarAppearsTransparent = true
        w.contentView = NSHostingView(rootView: Self.content(view))
        if window == nil { w.setContentSize(size); w.center() }
        window = w
        NSApp.activate(); w.makeKeyAndOrderFront(nil)
    }
    /// Glass pages over the app's soft colour field, like the main window.
    static func content<V: View>(@ViewBuilder _ view: () -> V) -> some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) { view() }.padding(20).frame(maxWidth: .infinity, alignment: .topLeading).careControls() }
            .scrollContentBackground(.hidden)
            .background { AmbientBackground() }
            .frame(minWidth: 480, minHeight: 300)
    }
    func close() { window?.delegate = nil; window?.close(); window = nil }
    func windowWillClose(_ n: Notification) { window?.contentView = nil; window = nil; onClose?() }
}

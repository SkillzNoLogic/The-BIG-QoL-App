import AppKit
import SwiftUI
import QoLCore

struct SavedLink: Codable, Identifiable, Equatable { var id = UUID(); var url: String; var title: String; var tags: [String] = []; var added = Date(); var readLater = false; var read = false }

enum PageTitle {
    /// Only the <title> of the page; entities decoded.
    static func parse(_ html: String) -> String? {
        guard let m = html.firstMatch(of: /(?i)<title[^>]*>([^<]{1,400})<\/title>/) else { return nil }
        var t = String(m.1)
        for (a, b) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&nbsp;", " "), ("&ndash;", "–"), ("&mdash;", "—"), ("&amp;", "&")] { t = t.replacingOccurrences(of: a, with: b) }
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmed.nilIfEmpty
    }
    static func fetch(_ u: URL) async -> String? {
        guard ["http", "https"].contains(u.scheme?.lowercased()), let (b, r) = try? await HTTP.session.bytes(from: u), (r as? HTTPURLResponse)?.mimeType?.contains("html") == true else { return nil }
        var d = Data()
        do { for try await x in b { d.append(x); if d.count > 200_000 || (x == 62 && d.suffix(8).elementsEqual("</title>".utf8)) { break } } } catch {}
        return parse(String(decoding: d, as: UTF8.self))
    }
}
@MainActor final class BookmarksFeature: Feature {
    @Setting("bookmarks.titles") var fetchTitles = true
    @Published var links: [SavedLink] { didSet { store.save(links) } }
    @Published var query = ""
    private let store = JSONStore<[SavedLink]>("bookmarks.json"), panel = PanelHost(closesOnBlur: false)
    init() { links = store.load() ?? []; super.init(FeatureInfo(id: "bookmarks", title: "Bookmarks & Reading List", summary: "Save links from any app, tag them and keep a list to read later. Loads the page title from the website you save.", icon: "bookmark", category: .productivity, keywords: ["links", "read later", "quick links"], limitations: "Saving the page in front works in Safari, Chrome, Arc, Brave, Edge and Vivaldi after you allow control of the browser.")) }
    override func stop() { panel.close(); store.flush(links) }
    func filtered(later: Bool) -> [SavedLink] {
        let w = FuzzyMatcher.fold(query.trimmed).split(separator: " ")
        return links.filter { l in l.readLater == later && w.allSatisfy { x in FuzzyMatcher.fold(l.title + " " + l.url + " " + l.tags.map { "#" + $0 }.joined(separator: " ")).contains(x) } }.sorted { a, b in a.read == b.read ? a.added > b.added : !a.read }
    }
    /// "example.com #work #idea"
    func add(_ s: String, later: Bool) {
        let w = s.split(whereSeparator: \.isWhitespace).map(String.init), tags = w.filter { $0.hasPrefix("#") && $0.count > 1 }.map { String($0.dropFirst()) }
        guard var a = w.first(where: { !$0.hasPrefix("#") }) else { return }
        if !a.contains("://") { a = "https://" + a }
        guard let u = URL(string: a), ["http", "https"].contains(u.scheme?.lowercased()), u.host?.contains(".") == true || u.host == "localhost" else { Toast.show("This is not a web address", icon: "link"); return }
        if let i = links.firstIndex(where: { $0.url == a }) { links[i].readLater = later; links[i].read = false; links[i].tags = Array(Set(links[i].tags + tags)).sorted(); Toast.show("Already saved", icon: "bookmark"); return }
        let l = SavedLink(url: a, title: u.host ?? a, tags: tags, readLater: later); links.insert(l, at: 0); Toast.show(later ? "Saved to read later" : "Bookmark saved", icon: "bookmark")
        if fetchTitles, !Settings.isTesting { Task { if let t = await PageTitle.fetch(u), let i = links.firstIndex(where: { $0.id == l.id }) { links[i].title = t } } }
    }
    func saveFront(later: Bool) {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, let s = BrowserTab.script(id) else {
            if let c = NSPasteboard.general.string(forType: .string), ClipContent.isLink(c) { add(c, later: later) } else { Toast.show("Open a page in a browser or copy a link first", icon: "link") }; return
        }
        Task { let r = await Shell.appleScript(s, timeout: 60); if r.ok { add(r.stdout.trimmed, later: later) } else { Toast.show(r.stderr.contains("-1743") ? "Allow control of the browser in Privacy & Security → Automation" : "The browser has no page open", icon: "exclamationmark.triangle") } }
    }
    func open(_ l: SavedLink) { if let u = URL(string: l.url) { LauncherSources.open(u) }; if l.readLater, let i = links.firstIndex(where: { $0.id == l.id }) { links[i].read = true } }
    func show() { panel.isOpen ? panel.close() : panel.show(CGSize(width: 500, height: 440)) { BookmarksPanel(f: self, close: { [weak self] in self?.panel.close() }) } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "bookmarks.show", title: "Show Bookmarks", icon: "bookmark") { [weak self] in self?.show() },
         QoLCommand(id: "bookmarks.save", title: "Bookmark Current Page", icon: "bookmark.fill") { [weak self] in self?.saveFront(later: false) },
         QoLCommand(id: "bookmarks.read-later", title: "Read Current Page Later", icon: "eyeglasses") { [weak self] in self?.saveFront(later: true) }]
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "bookmarks.reading", title: "Reading List", icon: "eyeglasses", size: .medium) { ReadingWidget(f: self) }] }
    override var settingsView: AnyView? { AnyView(BookmarkSettings(f: self)) }
}
struct BookmarkSettings: View { @ObservedObject var f: BookmarksFeature; var body: some View { SettingsGroup { Toggle("Load page titles from the website", isOn: $f.fetchTitles); SettingsRow("\(f.links.count) saved links") { Button("Open") { f.show() }.disabled(!f.isRunning) } } } }
struct ReadingWidget: View { @ObservedObject var f: BookmarksFeature
    var body: some View { let l = f.links.filter { $0.readLater && !$0.read }; if l.isEmpty { EmptyState("Nothing to read", "eyeglasses") } else { VStack(alignment: .leading, spacing: 5) { ForEach(l.prefix(5)) { x in Button { f.open(x) } label: { Label(x.title, systemImage: "doc.richtext").lineLimit(1).font(.caption).frame(maxWidth: .infinity, alignment: .leading) }.buttonStyle(.plain) }; Spacer(minLength: 0) }.padding(8) } } }
struct BookmarksPanel: View {
    @ObservedObject var f: BookmarksFeature; let close: () -> Void
    @State private var later = false
    @State private var new = ""
    var body: some View {
        let items = f.filtered(later: later)
        VStack(spacing: 10) {
            HStack { Picker("List", selection: $later) { Text("Bookmarks").tag(false); Text("Reading List").tag(true) }.pickerStyle(.segmented).labelsHidden(); TextField("Search", text: $f.query).textFieldStyle(.roundedBorder).frame(width: 150); Button(action: close) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Close").keyboardShortcut(.cancelAction) }
            HStack { TextField("Add address and #tags", text: $new).textFieldStyle(.roundedBorder).onSubmit { f.add(new, later: later); new = "" }; Button("Add") { f.add(new, later: later); new = "" }.disabled(new.trimmed.isEmpty) }
            if items.isEmpty { EmptyState(f.query.isEmpty ? "No links yet" : "Nothing found", "bookmark") }
            else { ScrollView { LazyVStack(spacing: 2) { ForEach(items) { l in HStack {
                VStack(alignment: .leading, spacing: 1) { Text(l.title).lineLimit(1).foregroundStyle(l.read ? .secondary : .primary); Text(([URL(string: l.url)?.host ?? l.url] + l.tags.map { "#" + $0 }).joined(separator: "  ")).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(); if l.readLater { Button { if let i = f.links.firstIndex(where: { $0.id == l.id }) { f.links[i].read.toggle() } } label: { Image(systemName: l.read ? "checkmark.circle.fill" : "circle") }.buttonStyle(.plain).accessibilityLabel(l.read ? "Mark unread" : "Mark read") }
                Button { f.links.removeAll { $0.id == l.id } } label: { Image(systemName: "trash") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Delete")
            }.padding(8).contentShape(.rect).onTapGesture { f.open(l) } } } } }
        }.padding(14)
    }
}

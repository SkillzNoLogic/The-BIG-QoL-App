import SwiftUI
import AppKit
import QuickLookUI
import QoLCore

struct LauncherView: View {
    @ObservedObject var f: LauncherFeature
    @ObservedObject var m: LauncherModel
    @FocusState private var focused: Bool
    private var accent: Color { f.accent.color }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
                TextField("Search apps, files and commands", text: $m.query).textFieldStyle(.plain).font(.system(size: f.searchFontSize)).focused($focused)
                if m.searchingFiles { ProgressView().controlSize(.small) }
            }.padding(.horizontal, 18).frame(height: max(44, f.searchFontSize + 36))
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if f.showFooter { Divider(); footer }
        }
        .background(.regularMaterial)
        .clipShape(.rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.separator))
        .preferredColorScheme(f.theme.scheme)
        .onAppear { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in focused = true }
    }

    @ViewBuilder private var content: some View {
        switch m.mode {
        case .output(let title): ScriptOutput(title: title, text: m.output, busy: m.outputBusy)
        case .arguments(let s): ScriptArguments(script: s, m: m)
        default:
            if m.results.isEmpty { EmptyState(m.query.isEmpty ? "Type to search. “:” finds emoji, “define” looks up a word." : m.searchingFiles ? "Searching…" : "Nothing found", "magnifyingglass") }
            else {
                HStack(spacing: 0) {
                    list
                    if m.showPreview, let p = m.current?.path { Divider(); QuickLookPane(path: p).frame(width: 300) }
                }.overlay(alignment: .bottomTrailing) { if m.mode == .actions { ActionList(m: m, accent: accent).padding(10) } }
            }
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(m.results.enumerated()), id: \.element.id) { i, r in
                        LauncherRow(item: r, index: i, selected: i == m.selection, compact: f.compact, accent: accent, showSubtitle: f.showSubtitles, showShortcut: f.showShortcuts, showKind: f.showKinds)
                            .contentShape(.rect).onTapGesture { m.activate(i) }.id(r.id)
                            .accessibilityElement(children: .combine).accessibilityAddTraits(i == m.selection ? [.isButton, .isSelected] : .isButton)
                    }
                }.padding(8)
            }
            .onChange(of: m.selection) { if let id = m.current?.id { proxy.scrollTo(id) } }
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if let a = m.current?.actions.first, m.mode == .search { hint("↩", a.title) }
            Spacer()
            if m.mode == .search, m.current != nil { if m.current?.path != nil { hint("⌘Y", "Preview") }; hint("⌘K", "Actions") }
            if case .output = m.mode { hint("⌘C", "Copy"); hint("⎋", "Back") }
        }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).frame(height: 30)
    }
    private func hint(_ k: String, _ t: String) -> some View {
        HStack(spacing: 4) { Text(t).lineLimit(1); Text(k).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: .rect(cornerRadius: 4)) }
    }
}

struct LauncherIconView: View {
    let icon: LauncherIcon; let size: CGFloat
    var body: some View {
        Group {
            switch icon {
            case .symbol(let s): Image(systemName: s).font(.system(size: size * 0.6)).frame(width: size, height: size).background(.quaternary, in: .rect(cornerRadius: size * 0.22))
            case .file(let p): Image(nsImage: IconCache.icon(p)).resizable().frame(width: size, height: size)
            case .text(let t): Text(t).font(.system(size: size * 0.8)).frame(width: size, height: size)
            }
        }.accessibilityHidden(true)
    }
}
@MainActor enum IconCache {
    private static let cache = { let c = NSCache<NSString, NSImage>(); c.countLimit = 400; return c }()
    static func icon(_ p: String) -> NSImage {
        if let i = cache.object(forKey: p as NSString) { return i }
        let i = NSWorkspace.shared.icon(forFile: p); cache.setObject(i, forKey: p as NSString); return i
    }
}

struct LauncherRow: View {
    let item: LauncherItem, index: Int, selected: Bool, compact: Bool, accent: Color
    var showSubtitle = true, showShortcut = true, showKind = true
    /// Answers and definitions always keep their detail line: it is the answer.
    private var subtitleShown: Bool { !item.subtitle.isEmpty && (showSubtitle || isAnswer || item.kind == .dictionary) }
    private var isAnswer: Bool { item.kind == .answer }
    var body: some View {
        HStack(spacing: 11) {
            LauncherIconView(icon: item.icon, size: compact ? 22 : 30)
            if compact && !isAnswer {
                Text(item.title).lineLimit(1)
                if subtitleShown { Text(item.subtitle).lineLimit(1).truncationMode(.middle).foregroundStyle(selected ? .white.opacity(0.8) : .secondary).font(.caption) }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(isAnswer ? .title2.weight(.semibold) : .body).lineLimit(1)
                    if subtitleShown { Text(item.subtitle).font(.caption).foregroundStyle(selected ? .white.opacity(0.8) : .secondary).lineLimit(item.kind == .dictionary ? 4 : 1).truncationMode(item.kind == .file ? .middle : .tail) }
                }
            }
            Spacer(minLength: 8)
            if showKind { Text(item.kind.rawValue).font(.caption).foregroundStyle(selected ? .white.opacity(0.8) : .secondary) }
            if showShortcut, index < 9 { Text("⌘\(index + 1)").font(.caption2.monospacedDigit()).foregroundStyle(selected ? .white.opacity(0.7) : Color.secondary.opacity(0.7)).frame(width: 24, alignment: .trailing) }
        }
        .padding(.horizontal, 10).padding(.vertical, compact ? 3 : 6)
        .foregroundStyle(selected ? .white : .primary)
        .background(selected ? accent : .clear, in: .rect(cornerRadius: 8))
    }
}

struct ActionList: View {
    @ObservedObject var m: LauncherModel; let accent: Color
    var body: some View {
        let actions = m.currentActions
        VStack(alignment: .leading, spacing: 1) {
            Text(m.current?.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 4)
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { i, a in
                        HStack { Image(systemName: a.icon).frame(width: 18); Text(a.title).lineLimit(1); Spacer(); Text(a.shortcut).font(.caption).opacity(0.7) }
                            .padding(.horizontal, 8).padding(.vertical, 5).foregroundStyle(i == m.actionSelection ? .white : .primary)
                            .background(i == m.actionSelection ? accent : .clear, in: .rect(cornerRadius: 6)).contentShape(.rect)
                            .onTapGesture { if let c = m.current { m.perform(a, for: c) } }.accessibilityAddTraits(.isButton)
                    }
                }
            }.frame(height: min(CGFloat(actions.count) * 28, 250))
        }.padding(6).frame(width: 290).background(.thickMaterial, in: .rect(cornerRadius: 11)).overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.separator)).shadow(radius: 12, y: 4)
    }
}

struct QuickLookPane: NSViewRepresentable {
    let path: String
    func makeNSView(context: Context) -> NSView {
        let v = QLPreviewView(frame: .zero, style: .compact) ?? QLPreviewView()
        v.autostarts = false; v.previewItem = URL(fileURLWithPath: path) as NSURL
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        guard let q = v as? QLPreviewView, (q.previewItem as? NSURL)?.path != path else { return }
        q.previewItem = URL(fileURLWithPath: path) as NSURL
    }
    static func dismantleNSView(_ v: NSView, coordinator: ()) { (v as? QLPreviewView)?.close() }
}

struct ScriptOutput: View {
    let title: String, text: String, busy: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title).font(.headline); if busy { ProgressView().controlSize(.small) } }
            ScrollView { Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(14)
    }
}
struct ScriptArguments: View {
    let script: UserScript; @ObservedObject var m: LauncherModel
    @FocusState private var focus: Int?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(script.title).font(.headline)
            ForEach(Array(script.arguments.enumerated()), id: \.offset) { i, a in
                let b = Binding(get: { m.arguments.indices.contains(i) ? m.arguments[i] : "" }, set: { if m.arguments.indices.contains(i) { m.arguments[i] = $0 } })
                Group { if a.secure { SecureField(a.placeholder, text: b) } else { TextField(a.placeholder + (a.optional ? " (optional)" : ""), text: b) } }.textFieldStyle(.roundedBorder).focused($focus, equals: i)
            }
            Button("Run") { m.run(script, m.arguments) }.keyboardShortcut(.defaultAction)
            Spacer()
        }.padding(16).onAppear { focus = 0 }
    }
}

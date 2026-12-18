import SwiftUI
import AppKit
import QuickLookUI
import QoLCore

struct LauncherView: View {
    @ObservedObject var f: LauncherFeature
    @ObservedObject var m: LauncherModel
    @FocusState private var focused: Bool
    @Namespace private var selectionSpace
    private var accent: Color { f.accent.color }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: f.searchFontSize * 0.95, weight: .medium)).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                TextField("Search apps, files and commands", text: $m.query).textFieldStyle(.plain).font(.system(size: f.searchFontSize, weight: .regular)).focused($focused)
                if m.searchingFiles { ProgressView().controlSize(.small).transition(.scale.combined(with: .opacity)) }
            }.padding(.horizontal, 22).frame(height: max(52, f.searchFontSize + 40))
            .springAnimation(value: m.searchingFiles, Motion.snappy)
            Divider().opacity(0.6).padding(.horizontal, 14)
            content.frame(maxWidth: .infinity, maxHeight: .infinity).springAnimation(value: m.results.isEmpty)
            if f.showFooter { footer }
        }
        .clipShape(.rect(cornerRadius: GlassStyle.panel, style: .continuous))
        .glassCard(radius: GlassStyle.panel)
        // Each open springs up from slightly smaller and transparent, anchored under the search field.
        .springIn(trigger: f.openCount, scale: 0.94, anchor: .top)
        .preferredColorScheme(f.theme.scheme)
        .onAppear { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in focused = true }
    }

    @ViewBuilder private var content: some View {
        switch m.mode {
        case .output(let title): ScriptOutput(title: title, text: m.output, busy: m.outputBusy)
        case .arguments(let s): ScriptArguments(script: s, m: m)
        default:
            if m.results.isEmpty { LauncherEmptyState(m: m).transition(.opacity) }
            else {
                HStack(spacing: 0) {
                    list
                    if m.showPreview, let p = m.current?.path {
                        QuickLookPane(path: p).clipShape(.rect(cornerRadius: GlassStyle.card, style: .continuous)).glassWell(radius: GlassStyle.card)
                            .frame(width: 300).padding([.vertical, .trailing], 10).transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .springAnimation(value: m.showPreview)
                .overlay(alignment: .bottomTrailing) {
                    if m.mode == .actions { ActionList(m: m, accent: accent).padding(12).transition(.scale(scale: 0.94, anchor: .bottomTrailing).combined(with: .opacity)) }
                }
                .springAnimation(value: m.mode == .actions)
            }
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(m.results.enumerated()), id: \.element.id) { i, r in
                        LauncherRow(item: r, index: i, selected: i == m.selection, compact: f.compact, accent: accent, showSubtitle: f.showSubtitles, showShortcut: f.showShortcuts, showKind: f.showKinds, selectionSpace: selectionSpace)
                            .contentShape(.rect).onTapGesture { m.activate(i) }.id(r.id)
                            .accessibilityElement(children: .combine).accessibilityAddTraits(i == m.selection ? [.isButton, .isSelected] : .isButton)
                            .rowTransition()
                    }
                }.padding(.horizontal, 10).padding(.vertical, 8)
                // Rows arrive, leave and reorder with a spring as you type; the highlight slides between rows.
                .springAnimation(value: m.results.map(\.id), Motion.snappy)
                .springAnimation(value: m.selection, Motion.snappy)
            }
            .scrollIndicators(.automatic)
            .onChange(of: m.selection) { if let id = m.current?.id { proxy.scrollTo(id) } }
        }
    }

    private var footer: some View {
        HStack(spacing: 16) {
            if let a = m.current?.actions.first, m.mode == .search { KeyHint("↩", a.title) }
            Spacer()
            if m.mode == .search, m.current != nil { if m.current?.path != nil { KeyHint("⌘Y", "Preview") }; KeyHint("⌘K", "Actions") }
            if case .output = m.mode { KeyHint("⌘C", "Copy"); KeyHint("⎋", "Back") }
        }
        .glassGroup(spacing: 8)
        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18).frame(height: 36)
        .background(alignment: .top) { Divider().opacity(0.6).padding(.horizontal, 14) }
        .springAnimation(value: m.current?.id)
    }
}

/// What the launcher shows when there is nothing to list: tappable examples before typing, a short hint when nothing matched.
struct LauncherEmptyState: View {
    @ObservedObject var m: LauncherModel
    static let examples: [(text: String, symbol: String)] = [("18% of 240", "equal.circle"), ("5 km in mi", "ruler"), ("today + 3 weeks", "calendar"), ("define harbour", "character.book.closed"), (":smile", "face.smiling")]
    var body: some View {
        VStack(spacing: 0) {
            if m.query.isEmpty {
                EmptyStateView("Search apps, files and commands", message: "Or try an answer:", symbol: "sparkle.magnifyingglass")
                examplesRow
            } else if m.searchingFiles {
                EmptyStateView("Searching…", symbol: "magnifyingglass")
            } else {
                EmptyStateView("No results for “\(m.query)”", message: "Check the spelling, or turn on more sources in Launcher settings.", symbol: "questionmark.circle")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .springAnimation(value: m.query.isEmpty)
    }
    private var examplesRow: some View {
        HStack(spacing: 6) {
            ForEach(Self.examples, id: \.text) { e in
                Button { m.query = e.text } label: {
                    Label(e.text, systemImage: e.symbol).font(.callout).lineLimit(1)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .glassSurface(Capsule(), interactive: true)
                }
                .buttonStyle(.pressable).hoverLift(1.04)
                .help("Search “\(e.text)”")
            }
        }
        .glassGroup(spacing: 6)
        .padding(.horizontal, 16)
    }
}

struct LauncherIconView: View {
    let icon: LauncherIcon; let size: CGFloat
    var kind: LauncherItem.Kind? = nil
    var body: some View {
        Group {
            switch icon {
            case .symbol(let s): IconTile(s, color: kind?.tint ?? .gray, size: size)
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

extension LauncherItem.Kind {
    /// Colour of the icon tile for results drawn with a symbol, like the tiles in System Settings.
    var tint: Color {
        switch self {
        case .answer: .orange; case .app, .running: .blue; case .command: .indigo; case .script: .gray; case .setting: .gray; case .system: .red
        case .window: .teal; case .menu: .cyan; case .file: .blue; case .clipboard: .purple; case .snippet: .mint; case .emoji: .yellow
        case .link: .blue; case .dictionary: .brown; case .ai: .purple; case .web: .green
        }
    }
}

struct LauncherRow: View {
    let item: LauncherItem, index: Int, selected: Bool, compact: Bool, accent: Color
    var showSubtitle = true, showShortcut = true, showKind = true
    var selectionSpace: Namespace.ID? = nil
    /// Answers and definitions always keep their detail line: it is the answer.
    private var subtitleShown: Bool { !item.subtitle.isEmpty && (showSubtitle || isAnswer || item.kind == .dictionary) }
    private var isAnswer: Bool { item.kind == .answer }
    var body: some View {
        HStack(spacing: 11) {
            LauncherIconView(icon: item.icon, size: compact ? 22 : 32, kind: item.kind)
            if compact && !isAnswer {
                Text(item.title).lineLimit(1)
                if subtitleShown { Text(item.subtitle).lineLimit(1).truncationMode(.middle).foregroundStyle(selected ? .white.opacity(0.8) : .secondary).font(.caption) }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(isAnswer ? .title2.weight(.semibold) : .body).lineLimit(1)
                        .contentTransition(isAnswer ? .numericText() : .identity)
                    if subtitleShown { Text(item.subtitle).font(.caption).foregroundStyle(selected ? .white.opacity(0.8) : .secondary).lineLimit(item.kind == .dictionary ? 4 : 1).truncationMode(item.kind == .file ? .middle : .tail) }
                }
            }
            Spacer(minLength: 8)
            if showKind { Text(item.kind.rawValue).font(.caption).foregroundStyle(selected ? .white.opacity(0.8) : .secondary) }
            if showShortcut, index < 9 { Text("⌘\(index + 1)").font(.caption2.monospacedDigit().weight(.medium)).foregroundStyle(selected ? .white.opacity(0.75) : Color.secondary.opacity(0.7)).frame(width: 24, alignment: .trailing) }
        }
        .padding(.horizontal, 10).padding(.vertical, compact ? 4 : 7)
        .glassSelection(selected, tint: accent, in: selectionSpace)
        // Answers count to their new value as you type.
        .springAnimation(value: isAnswer ? item.title : "")
    }
}

struct ActionList: View {
    @ObservedObject var m: LauncherModel; let accent: Color
    @Namespace private var selectionSpace
    var body: some View {
        let actions = m.currentActions
        VStack(alignment: .leading, spacing: 1) {
            Text(m.current?.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 4)
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { i, a in
                        HStack { Image(systemName: a.icon).symbolRenderingMode(.hierarchical).frame(width: 18); Text(a.title).lineLimit(1); Spacer(); Text(a.shortcut).font(.caption).opacity(0.7) }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .glassSelection(i == m.actionSelection, tint: accent, radius: 8, in: selectionSpace).contentShape(.rect)
                            .onTapGesture { if let c = m.current { m.perform(a, for: c) } }.accessibilityAddTraits(.isButton)
                    }
                }.springAnimation(value: m.actionSelection, Motion.snappy)
            }.frame(height: min(CGFloat(actions.count) * 28, 250))
        }.padding(6).frame(width: 290).glassCard(radius: GlassStyle.card).shadow(color: .black.opacity(0.18), radius: 16, y: 6)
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
            HStack { Text(title).font(.headline); if busy { ProgressView().controlSize(.small).transition(.opacity) } }.springAnimation(value: busy)
            ScrollView { Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }.glassWell()
        }.padding(14).transition(.opacity)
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
            Button("Run") { m.run(script, m.arguments) }.keyboardShortcut(.defaultAction).glassButtonStyle(prominent: true)
            Spacer()
        }.padding(16).onAppear { focus = 0 }
    }
}

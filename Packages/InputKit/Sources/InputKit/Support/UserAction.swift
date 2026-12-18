import SwiftUI
import Carbon.HIToolbox
import UniformTypeIdentifiers
import QoLCore

/// Something the user can attach to a gesture, button, corner, menu item or hotkey.
enum UserAction: Codable, Hashable {
    case none
    case command(String)
    case app(String)      // bundle path
    case file(String)     // path
    case url(String)
    case shortcut(Hotkey)
    case back, forward, middleClick

    /// Posting events needs Accessibility; everything else works without it.
    var needsAccessibility: Bool {
        switch self {
        case .shortcut, .back, .forward, .middleClick: true
        default: false
        }
    }

    @MainActor var title: String {
        switch self {
        case .none: "Nothing"
        case .command(let id): FeatureRegistry.shared.features.lazy.flatMap(\.commands).first { $0.id == id }?.title ?? id
        case .app(let p): "Open " + UserAction.name(p)
        case .file(let p): "Open " + UserAction.name(p)
        case .url(let u): u.isEmpty ? "Open a link" : u
        case .shortcut(let k): "Press " + k.display
        case .back: "Back"
        case .forward: "Forward"
        case .middleClick: "Middle click"
        }
    }

    static func name(_ path: String) -> String {
        let last = (path as NSString).lastPathComponent
        return last.hasSuffix(".app") ? String(last.dropLast(4)) : last
    }

    /// Accepts "example.com" as well as full URLs. nil when it cannot be opened.
    static func normalizedURL(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(where: \.isWhitespace) else { return nil }
        if let u = URL(string: t), let scheme = u.scheme, !scheme.isEmpty, !scheme.contains("."),
           t.contains("://") || ["mailto", "tel", "facetime", "sms"].contains(scheme.lowercased()) { return u }
        guard let u = URL(string: "https://" + t), let h = u.host, h.contains(".") || h == "localhost" else { return nil }
        return u
    }

    @MainActor func perform() {
        if needsAccessibility, !Settings.isTesting, !Permissions.shared.isGranted(.accessibility) {
            Toast.show("Allow Accessibility to use “\(title)”", icon: "exclamationmark.triangle"); return
        }
        switch self {
        case .none: break
        case .command(let id):
            if !FeatureRegistry.shared.run(command: id, fromAutomation: true) {
                Toast.show("“\(title)” is not available. Is its feature on?", icon: "exclamationmark.triangle")
            }
        case .app(let p), .file(let p):
            guard FileManager.default.fileExists(atPath: p) else { Toast.show("\(UserAction.name(p)) was not found", icon: "exclamationmark.triangle"); return }
            Opener.open(URL(fileURLWithPath: p))
        case .url(let s):
            guard let u = UserAction.normalizedURL(s) else { Toast.show("“\(s)” is not a valid link", icon: "exclamationmark.triangle"); return }
            Opener.open(u)
        case .shortcut(let k): Synth.key(CGKeyCode(k.keyCode), flags: k.eventFlags)
        case .back: Synth.key(CGKeyCode(kVK_ANSI_LeftBracket), flags: .maskCommand)
        case .forward: Synth.key(CGKeyCode(kVK_ANSI_RightBracket), flags: .maskCommand)
        case .middleClick: Post.click(.center, at: Post.cursor)
        }
    }
}

extension Hotkey {
    var eventFlags: CGEventFlags {
        var f: CGEventFlags = []
        if modifiers & UInt32(cmdKey) != 0 { f.insert(.maskCommand) }
        if modifiers & UInt32(optionKey) != 0 { f.insert(.maskAlternate) }
        if modifiers & UInt32(controlKey) != 0 { f.insert(.maskControl) }
        if modifiers & UInt32(shiftKey) != 0 { f.insert(.maskShift) }
        return f
    }
}

@MainActor enum Opener {
    static func open(_ u: URL) {
        guard !Settings.isTesting else { return }
        NSWorkspace.shared.open(u, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { DispatchQueue.main.async { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } }
        }
    }
    /// Frontmost app hides, anything else comes to the front or launches.
    static func toggleApp(_ path: String) {
        guard !Settings.isTesting else { return }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if let a = NSWorkspace.shared.frontmostApplication, a.bundleURL?.resolvingSymlinksInPath() == url { a.hide(); return }
        open(url)
    }
}

/// Tagged synthetic mouse events. `sink` receives them in tests; nothing is ever posted there.
@MainActor enum Post {
    static var sink: ((CGEvent) -> Void)?
    static var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    static func event(_ e: CGEvent, tap: CGEventTapLocation = .cgSessionEventTap) {
        e.setIntegerValueField(.eventSourceUserData, value: EventHub.syntheticTag)
        if Settings.isTesting { sink?(e) } else { e.post(tap: tap) }
    }
    static func mouse(_ type: CGEventType, _ button: CGMouseButton, at p: CGPoint, flags: CGEventFlags = [], clicks: Int64 = 1) {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.flags = flags
        if type != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: clicks) }
        event(e)
    }
    static func click(_ b: CGMouseButton, at p: CGPoint, flags: CGEventFlags = [], clicks: Int64 = 1) {
        let (down, up): (CGEventType, CGEventType) = switch b {
        case .left: (.leftMouseDown, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseUp)
        default: (.otherMouseDown, .otherMouseUp)
        }
        mouse(down, b, at: p, flags: flags, clicks: clicks)
        mouse(up, b, at: p, flags: flags, clicks: clicks)
    }
}

/// Menu that edits a `UserAction`. Extra fields appear for links and shortcuts.
struct ActionPicker: View {
    @Binding var action: UserAction
    var body: some View {
        HStack(spacing: 6) {
            if case .url(let s) = action {
                TextField("https://…", text: Binding(get: { s }, set: { action = .url($0) }))
                    .textFieldStyle(.roundedBorder).frame(width: 110).accessibilityLabel("Link")
            }
            if case .shortcut(let k) = action {
                HotkeyRecorder(Binding(get: { k }, set: { action = $0.map { .shortcut($0) } ?? .none }))
            }
            Menu(menuTitle) {
                Button("Nothing") { action = .none }
                Divider()
                Button("Open App…") { if let u = pickApplication() { action = .app(u.path) } }
                Button("Open File or Folder…") { if let u = pickFile() { action = .file(u.path) } }
                Button("Open Link") { action = .url("") }
                Button("Press Shortcut") { action = .shortcut(Hotkey(kVK_UpArrow, .control)) }
                Divider()
                Button("Back") { action = .back }
                Button("Forward") { action = .forward }
                Button("Middle Click") { action = .middleClick }
                Divider()
                ForEach(groups, id: \.title) { g in
                    Menu(g.title) { ForEach(g.commands) { c in Button(c.title) { action = .command(c.id) } } }
                }
            }
            .frame(width: 140, alignment: .trailing).accessibilityLabel("Action: \(action.title)")
        }
    }
    private var menuTitle: String {
        switch action {
        case .url: "Open Link"
        case .shortcut: "Press Shortcut"
        default: action.title
        }
    }
    private struct Group { let title: String; let commands: [QoLCommand] }
    private var groups: [Group] {
        FeatureRegistry.shared.features.compactMap { f in
            let c = f.commands.filter { !$0.isDestructive }
            return c.isEmpty ? nil : Group(title: f.info.title, commands: c)
        }
    }
}

@MainActor func pickFile(directories: Bool = true) -> URL? {
    let p = NSOpenPanel(); p.canChooseDirectories = directories; p.canChooseFiles = true; p.prompt = "Choose"
    NSApp.activate()
    return p.runModal() == .OK ? p.url : nil
}
@MainActor func pickFolder(_ start: URL? = nil) -> URL? {
    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
    p.directoryURL = start; p.prompt = "Choose"
    NSApp.activate()
    return p.runModal() == .OK ? p.url : nil
}

/// Editable list of apps (bundle identifiers).
struct AppListEditor: View {
    let title: String
    @Binding var bundleIDs: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title); Spacer()
                Button {
                    if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier, !bundleIDs.contains(id) { Motion.animate { bundleIDs.append(id) } }
                } label: { Label("Add App…", systemImage: "plus.app") }.glassButtonStyle().controlSize(.small)
            }
            // A one-line empty state: this list sits inside other sections on many pages.
            if bundleIDs.isEmpty { Label("No apps yet", systemImage: "app.dashed").font(.caption).foregroundStyle(.secondary).listRowTransition() }
            ForEach(bundleIDs, id: \.self) { id in
                HStack(spacing: 8) {
                    AppIcon(bundleID: id).frame(width: 20, height: 20)
                    Text(AppNames.name(id)); Spacer()
                    RemoveButton("Remove \(AppNames.name(id))") { bundleIDs.removeAll { $0 == id } }
                }
                .insetRow()
                .listRowTransition()
            }
        }
        .springAnimation(value: bundleIDs)
    }
}

@MainActor enum AppNames {
    private static var names: [String: String] = [:]
    private static var icons: [String: NSImage] = [:]
    static func name(_ id: String) -> String {
        if let n = names[id] { return n }
        let n = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { UserAction.name($0.path) } ?? id
        names[id] = n; return n
    }
    static func icon(_ id: String) -> NSImage {
        if let i = icons[id] { return i }
        let i = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
        icons[id] = i; return i
    }
}
struct AppIcon: View {
    let bundleID: String
    var body: some View { Image(nsImage: AppNames.icon(bundleID)).resizable().scaledToFit().accessibilityHidden(true) }
}

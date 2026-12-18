import AppKit
import SwiftUI
import QoLCore

@MainActor final class CleanURLFeature: Feature {
    /// Edited rules have their own Restore button: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["clean-url.rules"] }
    @Setting("clean-url.rules") var rules = URLCleaner.defaultRules
    @Setting("clean-url.auto") var auto = false { didSet { syncTimer() } }
    @Setting("clean-url.notify") var notify = true
    @Setting("clean-url.stripFragment") var stripFragment = false
    @Setting("clean-url.upgradeHTTPS") var upgradeHTTPS = false
    @Setting("clean-url.inLauncher") var inLauncher = true
    @Setting("clean-url.ignoredApps") var ignoredApps: [String] = []
    var options: URLCleaner.Options { .init(stripFragment: stripFragment, upgradeHTTPS: upgradeHTTPS) }
    private let pasteboard: NSPasteboard
    private var timer: Timer?, active = false
    private(set) var autoGuard = AutoCleanGuard()

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        super.init(FeatureInfo(id: "clean-url", title: "Clean URL", summary: "Removes tracking parameters such as utm_source, fbclid and YouTube's si from links, using a list of rules you can edit. Clean the link on the clipboard on demand, or have every copied link cleaned automatically.",
            icon: "link.badge.plus", category: .productivity, keywords: ["tracking", "utm", "link", "url", "privacy", "fbclid", "amazon"],
            limitations: "Works on the text of the link only. Shortened links (bit.ly, t.co, a.co…) cannot be cleaned because that would mean opening them, which BigQoL does not do. Automatic cleaning checks the clipboard every half second and only acts when the clipboard holds a single link and nothing else; a link inside rich text or next to other content is left alone. Sites change their parameters, so the rules may need updating."))
    }

    override func start() throws { active = true; syncTimer() }
    override func stop() { active = false; timer?.invalidate(); timer = nil }

    private func syncTimer() {
        timer?.invalidate(); timer = nil
        guard active, auto else { return }
        autoGuard.begin(changeCount: pasteboard.changeCount)
        guard !Settings.isTesting else { return }
        // macOS has no notification for clipboard changes; comparing a counter costs next to nothing.
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { _ = self?.tick() } }
        t.tolerance = 0.2; RunLoop.main.add(t, forMode: .common); timer = t
    }

    /// One look at the clipboard in automatic mode. Returns what was decided, for tests.
    @discardableResult func tick() -> AutoCleanGuard.Decision {
        // Compare the counter first: reading the items and their text twice a second would copy the whole clipboard over IPC each time.
        guard pasteboard.changeCount != autoGuard.seen else { return .skip(.unchanged) }
        let items = pasteboard.pasteboardItems ?? []
        let d = autoGuard.decide(changeCount: pasteboard.changeCount, itemCount: items.count, types: Self.declaredTypes(items),
                                 text: pasteboard.string(forType: .string), rules: rules, options: options, busy: TextBridge.isBorrowing || frontIsIgnored)
        if case .clean(let from, let to) = d {
            write(URLPasteboard.rewrite(snapshot(items), from: from, to: to))
            if notify { Toast.show("Link cleaned", icon: "link") }
        }
        return d
    }

    private var frontIsIgnored: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map(ignoredApps.contains) ?? false }

    /// The manual command. Returns the message shown.
    @discardableResult func cleanClipboard() -> String {
        let items = pasteboard.pasteboardItems ?? []
        guard let text = pasteboard.string(forType: .string), !text.trimmed.isEmpty else { return report("The clipboard holds no link", "link") }
        let types = Set(Self.declaredTypes(items)).subtracting([URLPasteboard.marker])
        if let url = URLCleaner.singleURL(text) {
            let c = URLCleaner.clean(url, rules: rules, options: options)
            guard c != url else { return report("The link is already clean", "checkmark.circle") }
            if items.count == 1, types.isSubset(of: URLPasteboard.linkTypes) { write(URLPasteboard.rewrite(snapshot(items), from: url, to: c)) } else { writePlain(c) }
            return report("Link cleaned", "link")
        }
        let r = URLCleaner.cleanText(text, rules: rules, options: options)
        guard r.count > 0 else { return report("No link on the clipboard needed cleaning", "checkmark.circle") }
        writePlain(r.text)
        return report("Cleaned \(r.count) link\(r.count == 1 ? "" : "s"); the clipboard now holds plain text", "link")
    }
    /// The types the copying app declared. The pasteboard's own list adds converted forms (dyn.…) that are not real content.
    static func declaredTypes(_ items: [NSPasteboardItem]) -> [String] { items.flatMap { $0.types.map(\.rawValue) } }
    private func report(_ s: String, _ icon: String) -> String { Toast.show(s, icon: icon); return s }

    private func snapshot(_ items: [NSPasteboardItem]) -> [URLPasteboard.Item] {
        items.map { i in Dictionary(i.types.compactMap { t in i.data(forType: t).map { (t.rawValue, $0) } }, uniquingKeysWith: { a, _ in a }) }
    }
    private func write(_ items: [URLPasteboard.Item]) {
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { d in let i = NSPasteboardItem(); d.forEach { i.setData($1, forType: .init($0)) }; return i })
        autoGuard.wrote(changeCount: pasteboard.changeCount)
    }
    private func writePlain(_ s: String) { write([[NSPasteboard.PasteboardType.string.rawValue: Data(s.utf8), URLPasteboard.marker: Data()]]) }

    /// What the launcher shows when a link with trackers is typed or pasted into it.
    func launcherAnswer(_ q: String) -> (clean: String, removed: Int)? {
        guard inLauncher, let u = URLCleaner.singleURL(q) else { return nil }
        let c = URLCleaner.clean(u, rules: rules, options: options)
        return c == u ? nil : (c, max(0, u.count - c.count))
    }
    func resetRules() { rules = URLCleaner.defaultRules.map { var r = $0; r.id = UUID(); return r } }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "clean-url.clipboard", title: "Clean URL on Clipboard", subtitle: "Removes tracking parameters from the copied link.", icon: "link.badge.plus", keywords: ["tracking", "utm", "strip", "link"]) { [weak self] in self?.cleanClipboard() },
         QoLCommand(id: "clean-url.toggle-auto", title: "Turn Automatic Link Cleaning On or Off", icon: "wand.and.stars", keywords: ["tracking", "utm", "clean url"]) { [weak self] in
             guard let self else { return }; self.auto.toggle(); Toast.show(self.auto ? "Copied links are cleaned automatically" : "Automatic link cleaning off", icon: "link") }]
    }
    override var settingsView: AnyView? { AnyView(CleanURLSettings(f: self)) }
}

struct CleanURLSettings: View {
    @ObservedObject var f: CleanURLFeature
    @State private var sample = "https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=abc123&utm_source=share"
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(footer: "Only acts when the clipboard holds a single web link and nothing else. Its title and other forms of the same link are kept; the cleaned copy is not cleaned again.") {
                Toggle("Clean links automatically when they are copied", isOn: $f.auto)
                Toggle("Show a message when a link was cleaned", isOn: $f.notify).disabled(!f.auto)
            }
            SettingsGroup("Cleaning", footer: "These apply to every link, whatever the rules say.") {
                SettingsRow("Remove the part after “#”", detail: "Some sites keep the page position or state there.") { Toggle("", isOn: $f.stripFragment) }
                SettingsRow("Change http:// to https://", detail: "A few old sites do not offer https.") { Toggle("", isOn: $f.upgradeHTTPS) }
                SettingsRow("Offer cleaned links in the launcher", detail: "Paste a link into the launcher to get its clean form.") { Toggle("", isOn: $f.inLauncher) }
            }
            SettingsGroup("Leave alone in", footer: "Links copied while one of these apps is in front are not cleaned automatically.") {
                ForEach(f.ignoredApps, id: \.self) { id in
                    SettingsRow(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension().lastPathComponent ?? id) { Button { f.ignoredApps.removeAll { $0 == id } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove \(id)") }
                }
                Button("Add App…", systemImage: "plus") { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier, !f.ignoredApps.contains(id) { f.ignoredApps.append(id) } }
            }
            SettingsGroup("Try it") {
                TextField("Link", text: $sample).textFieldStyle(.roundedBorder)
                let c = URLCleaner.clean(sample.trimmed, rules: f.rules, options: f.options)
                Label { Text(c == sample.trimmed ? "Nothing to remove" : c).font(.caption.monospaced()).textSelection(.enabled).lineLimit(4).contentTransition(.opacity) } icon: { Image(systemName: c == sample.trimmed ? "checkmark.circle" : "sparkles").symbolRenderingMode(.hierarchical).contentTransition(.symbolEffect(.replace)) }
                    .foregroundStyle(.secondary).springAnimation(value: c)
            }
            SettingsGroup("Rules", footer: "Sites: empty means every site; “example.com” includes its subdomains; “amazon.*” covers amazon.de, amazon.co.uk and so on. Parameters are separated by commas; a trailing * matches the start of a name, as in utm_*.") {
                ForEach($f.rules) { $r in RuleRow(rule: $r) { let id = r.id; Motion.animate { f.rules.removeAll { $0.id == id } } }.padding(10).glassWell().rowTransition() }
                HStack {
                    Button("Add Rule", systemImage: "plus") { Motion.animate { f.rules.append(URLRule(name: "New rule")) } }
                    Spacer()
                    Button("Restore Default Rules", systemImage: "arrow.uturn.backward") { if confirm("Restore the default rules?", "Your own rules and changes are replaced by the built-in list.", button: "Restore") { f.resetRules() } }.glassButtonStyle()
                }
            }
        }
    }
}

private struct RuleRow: View {
    @Binding var rule: URLRule
    let remove: () -> Void
    @State private var hosts = ""
    @State private var params = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle("Enabled", isOn: $rule.enabled).labelsHidden()
                TextField("Name", text: $rule.name).textFieldStyle(.plain).font(.headline)
                if rule.rewrite == .amazonProduct { Text("+ product links → /dp/ID").font(.caption).foregroundStyle(.secondary) }
                Button(action: remove) { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove rule \(rule.name)")
            }
            TextField("Sites (empty: all)", text: $hosts).textFieldStyle(.roundedBorder).font(.caption).onChange(of: hosts) { rule.hosts = Self.items(hosts) }
            TextField("Parameters", text: $params).textFieldStyle(.roundedBorder).font(.caption).onChange(of: params) { rule.params = Self.items(params) }
        }.opacity(rule.enabled ? 1 : 0.6)
        .onAppear { hosts = rule.hosts.joined(separator: ", "); params = rule.params.joined(separator: ", ") }
    }
    static func items(_ s: String) -> [String] { s.split(separator: ",").map { String($0).trimmed }.filter { !$0.isEmpty } }
}

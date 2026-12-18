import AppKit
import SwiftUI
import Carbon.HIToolbox
import QoLCore

struct Snippet: Codable, Identifiable, Equatable { var id = UUID(); var name: String; var trigger: String; var text: String; var enabled = true }

enum SnippetTemplate {
    struct Output: Equatable { var text: String; var moveLeft: Int }
    /// {date} {time} {datetime} {weekday} {clipboard} {uuid} {cursor}; {date:yyyy-MM-dd}; {date+3d} with d, w, m, y. Unknown names stay as typed.
    /// `dateFormat` and `timeFormat`, when set, replace the system styles of plain {date}, {time} and {datetime}.
    static func expand(_ t: String, now: Date = Date(), clipboard: () -> String, locale: Locale = .current, calendar: Calendar = .current, dateFormat: String = "", timeFormat: String = "") -> Output {
        var out = "", cursor: Int?, rest = t[...]
        while let m = rest.firstMatch(of: /\{([a-z]+)([+-]\d{1,4}[dwmyh])?(?::([^{}]+))?\}/) {
            out += rest[..<m.range.lowerBound]
            rest = rest[m.range.upperBound...]
            var d = now
            if let o = m.2, let n = Int(o.dropLast()) {
                let c: Calendar.Component = switch o.last { case "w": .weekOfYear; case "m": .month; case "y": .year; case "h": .hour; default: .day }
                d = calendar.date(byAdding: c, value: n, to: now) ?? now
            }
            func formatted(_ date: DateFormatter.Style, _ time: DateFormatter.Style) -> String {
                let f = DateFormatter(); f.locale = locale; f.calendar = calendar; f.timeZone = calendar.timeZone
                let custom = [date == .none ? "" : dateFormat, time == .none ? "" : timeFormat].filter { !$0.isEmpty }
                if let p = m.3 { f.dateFormat = String(p) }
                else if !custom.isEmpty, custom.count == [date, time].filter({ $0 != .none }).count { f.dateFormat = custom.joined(separator: " ") }
                else { f.dateStyle = date; f.timeStyle = time }
                return f.string(from: d)
            }
            switch m.1 {
            case "date": out += formatted(.medium, .none)
            case "time": out += formatted(.none, .short)
            case "datetime": out += formatted(.medium, .short)
            case "weekday": let f = DateFormatter(); f.locale = locale; f.timeZone = calendar.timeZone; f.dateFormat = "EEEE"; out += f.string(from: d)
            case "clipboard": out += clipboard()
            case "uuid": out += UUID().uuidString
            case "cursor": if cursor == nil { cursor = out.count }
            default: out += m.0
            }
        }
        out += rest
        return Output(text: out, moveLeft: cursor.map { max(0, out.count - $0) } ?? 0)
    }
}

/// Follows what is typed and reports when a trigger is complete. Holds only the last few characters, in memory.
struct SnippetMatcher {
    private(set) var buffer = ""
    private let limit = 48
    mutating func reset() { buffer = "" }
    mutating func backspace() { if !buffer.isEmpty { buffer.removeLast() } }
    mutating func type(_ s: String, _ snippets: [Snippet], wordBoundary: Bool, caseSensitive: Bool = true) -> Snippet? {
        buffer += s
        if buffer.count > limit { buffer = String(buffer.suffix(limit)) }
        let typed = caseSensitive ? buffer : buffer.lowercased()
        // The longest trigger wins, so that ";addr2" is not cut short by ";addr".
        let hit = snippets.filter { $0.enabled && $0.trigger.count > 1 && typed.hasSuffix(caseSensitive ? $0.trigger : $0.trigger.lowercased()) }.max { $0.trigger.count < $1.trigger.count }
        guard let hit else { return nil }
        if wordBoundary, let before = buffer.dropLast(hit.trigger.count).last, before.isLetter || before.isNumber { return nil }
        reset(); return hit
    }
}

@MainActor final class SnippetsFeature: Feature {
    @Setting("snippets.wordBoundary") var wordBoundary = true
    @Setting("snippets.excludedApps") var excludedApps: [String] = ["com.apple.Terminal", "com.googlecode.iterm2"]
    @Setting("snippets.caseSensitive") var caseSensitive = true
    @Setting("snippets.delay") var delay = 30.0
    @Setting("snippets.sound") var sound = false
    @Setting("snippets.dateFormat") var dateFormat = ""
    @Setting("snippets.timeFormat") var timeFormat = ""
    @Setting("snippets.inLauncher") var inLauncher = true
    @Published var snippets: [Snippet] = [] { didSet { if loaded { store.save(snippets) } } }
    private var loaded = false
    private let store = JSONStore<[Snippet]>("snippets.json")
    private var matcher = SnippetMatcher(), token: UUID?, observer: NSObjectProtocol?
    private var frontID: String?

    init() {
        super.init(FeatureInfo(id: "snippets", title: "Snippets", summary: "Type a short trigger and it turns into the full text, with dates, clipboard contents and cursor position.", icon: "text.badge.plus", category: .productivity,
            permissions: [.accessibility], keywords: ["text expander", "expansion", "template"], limitations: "Never active in password fields. Off in terminals by default because control keys behave differently there."))
        snippets = store.load() ?? [Snippet(name: "Today", trigger: ";date", text: "{date:yyyy-MM-dd}"), Snippet(name: "Greeting", trigger: ";hi", text: "Hi {cursor},\n\nBest regards")]
        loaded = true
    }
    override func start() throws {
        frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated { self?.frontID = id; self?.matcher.reset() }
        }
        token = try EventHub.shared.add([.keyDown, .leftMouseDown, .rightMouseDown], priority: -10) { [weak self] t, e in self?.handle(t, e) ?? .pass }
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil; matcher.reset(); store.flush(snippets)
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }; observer = nil
    }
    func handle(_ type: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        guard type == .keyDown, !TextBridge.isSecureInput, !(frontID.map { excludedApps.contains($0) } ?? false) else { matcher.reset(); return .pass }
        let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
        if !e.flags.isDisjoint(with: [.maskCommand, .maskControl]) { matcher.reset(); return .pass }
        if code == kVK_Delete { e.flags.contains(.maskAlternate) ? matcher.reset() : matcher.backspace(); return .pass }
        if [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Escape, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete].contains(code) { matcher.reset(); return .pass }
        var n = 0, chars = [UniChar](repeating: 0, count: 8)
        e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &n, unicodeString: &chars)
        guard n > 0 else { return .pass }
        guard let s = matcher.type(String(utf16CodeUnits: chars, count: n), snippets, wordBoundary: wordBoundary, caseSensitive: caseSensitive) else { return .pass }
        // The last key never reaches the app, so one character fewer has to be removed.
        insert(s, deleting: s.trigger.count - 1)
        return .consume
    }
    func insert(_ s: Snippet, deleting: Int = 0) {
        let o = SnippetTemplate.expand(s.text, clipboard: { NSPasteboard.general.string(forType: .string) ?? "" }, dateFormat: dateFormat.trimmed, timeFormat: timeFormat.trimmed)
        let wait = Int(delay.clamped(to: 0...500))
        if sound, !Settings.isTesting { NSSound(named: "Tink")?.play() }
        Task {
            for _ in 0..<deleting { Synth.key(CGKeyCode(kVK_Delete)) }
            if deleting > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
            await TextBridge.insert(o.text, moveLeft: o.moveLeft)
        }
    }
    /// Two triggers where one ends with the other would make the shorter one fire first.
    func problem(_ s: Snippet) -> String? {
        if s.trigger.count < 2 { return "Use at least two characters" }
        if s.trigger.contains(where: \.isWhitespace) { return "No spaces in the trigger" }
        if snippets.contains(where: { $0.id != s.id && $0.trigger == s.trigger }) { return "Another snippet uses this trigger" }
        if let o = snippets.first(where: { $0.id != s.id && s.trigger.count > $0.trigger.count && $0.trigger.count > 1 && s.trigger.dropLast().contains($0.trigger) }) { return "“\(o.trigger)” fires before this one is complete" }
        return nil
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "snippets.new-from-clipboard", title: "New Snippet From Clipboard", icon: "text.badge.plus") { [weak self] in
            guard let self, let t = NSPasteboard.general.string(forType: .string), !t.isEmpty, let k = askText("Trigger for the new snippet", String(t.prefix(200)), value: ";") else { return }
            self.snippets.append(Snippet(name: String(t.trimmed.prefix(30)), trigger: k.trimmed, text: t)); Toast.show("Snippet saved")
        }]
    }
    override var settingsView: AnyView? { AnyView(SnippetSettings(f: self)) }
}
struct SnippetSettings: View {
    @ObservedObject var f: SnippetsFeature
    @State private var editing: UUID?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Snippets", footer: "Placeholders: {date}, {date:yyyy-MM-dd}, {date+7d}, {time}, {weekday}, {clipboard}, {uuid}, {cursor}.") {
                if f.snippets.isEmpty { EmptyStateView("No snippets yet", message: "Type a trigger such as “;addr” anywhere and it becomes the text you saved.", symbol: "text.badge.plus").padding(-12) }
                ForEach($f.snippets) { $s in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Toggle("Enabled", isOn: $s.enabled).labelsHidden()
                            TextField("Name", text: $s.name); TextField("Trigger", text: $s.trigger).font(.body.monospaced()).frame(width: 110)
                            Button(editing == s.id ? "Done" : "Edit") { Motion.animate { editing = editing == s.id ? nil : s.id } }.glassButtonStyle(prominent: editing == s.id)
                            Button { let id = s.id; Motion.animate { f.snippets.removeAll { $0.id == id } } } label: { RemoveIcon() }.buttonStyle(.plain).help("Delete snippet").accessibilityLabel("Delete \(s.name)")
                        }.textFieldStyle(.roundedBorder)
                        if let p = f.problem(s) { ErrorLine(p) }
                        if editing == s.id { TextEditor(text: $s.text).font(.body.monospaced()).scrollContentBackground(.hidden).padding(6).frame(height: 110).glassWell(radius: GlassStyle.control).transition(.opacity.combined(with: .move(edge: .top))) }
                    }.rowTransition()
                }
                Button("Add Snippet", systemImage: "plus") { let s = Snippet(name: "New snippet", trigger: ";new\(f.snippets.count)", text: ""); Motion.animate { f.snippets.append(s); editing = s.id } }
            }
            SettingsGroup("Behaviour") {
                Toggle("Only at the start of a word", isOn: $f.wordBoundary)
                SettingsRow("Match upper and lower case exactly", detail: "Off: “;HI” also expands “;hi”.") { Toggle("", isOn: $f.caseSensitive) }
                Toggle("Play a sound when a snippet expands", isOn: $f.sound)
                Toggle("Offer snippets in the launcher", isOn: $f.inLauncher)
                SliderRow("Pause before typing", value: $f.delay, in: 0...300) { "\(Int($0)) ms" }
            }
            SettingsGroup("Turned off in", footer: "Snippets never expand in these apps.") {
                ForEach(f.excludedApps, id: \.self) { id in SettingsRow(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension().lastPathComponent ?? id) { Button { f.excludedApps.removeAll { $0 == id } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove \(id)") } }
                Button("Add App…", systemImage: "plus") { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier, !f.excludedApps.contains(id) { f.excludedApps.append(id) } }
            }
            SettingsGroup("Formats", footer: "Patterns like yyyy-MM-dd or HH:mm. Leave empty for your Mac's own format. {date:…} in a snippet always wins.") {
                SettingsRow("{date}", detail: "Today: " + SnippetTemplate.expand("{date}", clipboard: { "" }, dateFormat: f.dateFormat.trimmed).text) { TextField("System", text: $f.dateFormat).textFieldStyle(.roundedBorder).frame(width: 150) }
                SettingsRow("{time}", detail: "Now: " + SnippetTemplate.expand("{time}", clipboard: { "" }, timeFormat: f.timeFormat.trimmed).text) { TextField("System", text: $f.timeFormat).textFieldStyle(.roundedBorder).frame(width: 150) }
            }
        }
    }
}

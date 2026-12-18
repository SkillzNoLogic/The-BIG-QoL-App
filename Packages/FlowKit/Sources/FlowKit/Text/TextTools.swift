import AppKit
import SwiftUI
import CryptoKit
import QoLCore

/// Preferences the tools read. The defaults are the built-in behaviour.
struct TextToolOptions: Equatable {
    var indent = "  "
    var wordsPerMinute = 230.0
    var loremParagraphs = 2
}

enum TextTool: String, CaseIterable, Identifiable, Codable {
    case upper = "UPPERCASE", lower = "lowercase", title = "Title Case", sentence = "Sentence case", camel = "camelCase", snake = "snake_case", kebab = "kebab-case"
    case jsonFormat = "Format JSON", jsonMinify = "Minify JSON", base64Encode = "Base64 Encode", base64Decode = "Base64 Decode", urlEncode = "URL Encode", urlDecode = "URL Decode"
    case htmlEscape = "Escape HTML", jwt = "Decode JWT", hash = "Hashes", sort = "Sort Lines", unique = "Remove Duplicate Lines", reverse = "Reverse Lines", trim = "Trim Lines", count = "Count Words"
    case timestamp = "Unix Time", uuid = "New UUID", lorem = "Lorem Ipsum"
    var id: String { rawValue }
    var needsInput: Bool { self != .uuid && self != .lorem }

    func run(_ s: String, options o: TextToolOptions = .init()) throws -> String {
        func lines() -> [String] { s.components(separatedBy: "\n") }
        switch self {
        case .upper: return s.uppercased()
        case .lower: return s.lowercased()
        case .title: return s.lowercased().capitalized
        case .sentence:
            var start = true
            return String(s.lowercased().flatMap { c -> [Character] in
                defer { if c.isLetter || c.isNumber { start = false } else if ".!?\n".contains(c) { start = true } }
                return start && c.isLetter ? Array(String(c).uppercased()) : [c]
            })
        case .camel: let w = Self.words(s); return (w.first ?? "") + w.dropFirst().map(\.capitalized).joined()
        case .snake: return Self.words(s).joined(separator: "_")
        case .kebab: return Self.words(s).joined(separator: "-")
        case .jsonFormat, .jsonMinify:
            let parsed: Any
            do { parsed = try JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed) }
            catch { throw FeatureError("Not valid JSON. \((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? "")") }
            // Numbers are re-encoded by Foundation, which would turn 1.10 into 1.1; formatting only touches whitespace instead.
            _ = parsed; return Self.reformat(s, minify: self == .jsonMinify, indent: o.indent)
        case .base64Encode: return Data(s.utf8).base64EncodedString()
        case .base64Decode:
            guard let d = Self.base64(s) else { throw FeatureError("Not valid Base64") }
            guard let t = String(data: d, encoding: .utf8) else { throw FeatureError("Decodes to \(d.count) bytes which are not text") }
            return t
        case .urlEncode:
            var ok = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "\u{0}"..."\u{7f}")); ok.insert(charactersIn: "-._~")
            return s.addingPercentEncoding(withAllowedCharacters: ok) ?? s
        case .urlDecode: guard let t = s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else { throw FeatureError("Not valid URL encoding") }; return t
        case .htmlEscape: return s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        case .jwt: return try Self.decodeJWT(s)
        case .hash:
            let d = Data(s.utf8); func hex<D: Sequence>(_ x: D) -> String where D.Element == UInt8 { x.map { String(format: "%02x", $0) }.joined() }
            return "MD5      \(hex(Insecure.MD5.hash(data: d)))\nSHA-1    \(hex(Insecure.SHA1.hash(data: d)))\nSHA-256  \(hex(SHA256.hash(data: d)))\nSHA-512  \(hex(SHA512.hash(data: d)))"
        case .sort: return lines().sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: "\n")
        case .unique: var seen = Set<String>(); return lines().filter { seen.insert($0).inserted }.joined(separator: "\n")
        case .reverse: return lines().reversed().joined(separator: "\n")
        case .trim: return lines().map(\.trimmed).joined(separator: "\n")
        case .count:
            var words = 0; s.enumerateSubstrings(in: s.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in words += 1 }
            let mins = Double(words) / max(50, o.wordsPerMinute)
            return "\(words) words\n\(s.count) characters\n\(s.filter { !$0.isWhitespace }.count) without spaces\n\(s.isEmpty ? 0 : lines().count) lines\n\(max(words > 0 ? 1 : 0, Int(mins.rounded(.up)))) min to read"
        case .timestamp:
            let t = s.trimmed
            if let n = Double(t) { let d = Date(timeIntervalSince1970: abs(n) > 1e11 ? n / 1000 : n); return "\(d.formatted(.iso8601))\n\(d.formatted(date: .complete, time: .complete))" }
            guard let d = t.isEmpty ? Date() : Dates.iso(t) ?? DateCalculator.date(t) else { throw FeatureError("Enter Unix seconds, milliseconds or a date") }
            return "\(Int(d.timeIntervalSince1970))"
        case .uuid: return UUID().uuidString
        case .lorem: return Self.lorem(paragraphs: max(1, min(50, Int(s.trimmed) ?? o.loremParagraphs)))
        }
    }
    static func words(_ s: String) -> [String] {
        var out: [String] = [], cur = "", prev: Character?
        let c = Array(s)
        for (i, ch) in c.enumerated() {
            if !(ch.isLetter || ch.isNumber) { if !cur.isEmpty { out.append(cur); cur = "" } }
            else {
                // fooBar → foo bar; HTTPServer → http server
                let nextLower = i + 1 < c.count && c[i + 1].isLowercase
                if ch.isUppercase, let p = prev, !cur.isEmpty, p.isLowercase || p.isNumber || (p.isUppercase && nextLower) { out.append(cur); cur = "" }
                cur.append(contentsOf: ch.lowercased())
            }
            prev = ch
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
    /// Input has been validated. Changes whitespace outside strings only, so numbers, key order and duplicates survive.
    static func reformat(_ s: String, minify: Bool, indent: String = "  ") -> String {
        var out = "", depth = 0, inString = false, escaped = false
        let c = Array(s); var i = 0
        func nl() { out += "\n" + String(repeating: indent, count: depth) }
        while i < c.count {
            let ch = c[i]; i += 1
            if inString { out.append(ch); if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }; continue }
            if ch.isWhitespace { continue }
            switch ch {
            case "\"": inString = true; out.append(ch)
            case "{", "[":
                out.append(ch)
                var j = i; while j < c.count, c[j].isWhitespace { j += 1 }
                if j < c.count, c[j] == "}" || c[j] == "]" { out.append(c[j]); i = j + 1 } else { depth += 1; if !minify { nl() } }
            case "}", "]": depth = max(0, depth - 1); if !minify { nl() }; out.append(ch)
            case ",": out.append(ch); if !minify { nl() }
            case ":": out += minify ? ":" : ": "
            default: out.append(ch)
            }
        }
        return out
    }
    static func base64(_ s: String) -> Data? {
        var t = s.filter { !$0.isWhitespace }.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.hasSuffix("=") { t.removeLast() }
        guard !t.isEmpty, t.count % 4 != 1 else { return nil }
        return Data(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
    }
    static func decodeJWT(_ s: String) throws -> String {
        var t = s.trimmed; if t.lowercased().hasPrefix("bearer ") { t = String(t.dropFirst(7)) }
        let p = t.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 3, let h = base64(p[0]).flatMap({ try? JSONValue(data: $0) }), let b = base64(p[1]).flatMap({ try? JSONValue(data: $0) }), h.object != nil else { throw FeatureError("Not a JSON Web Token") }
        var out = "Header\n\(h.pretty)\n\nPayload\n\(b.pretty)"
        for (k, n) in [("iat", "Issued"), ("nbf", "Valid from"), ("exp", "Expires")] { if let v = b[k]?.double { let d = Date(timeIntervalSince1970: v); out += "\n\n\(n): \(d.formatted(date: .abbreviated, time: .standard))\(k == "exp" && d < Date() ? " (expired)" : "")" } }
        return out + "\n\nThe signature is not checked."
    }
    static func lorem(paragraphs: Int) -> String {
        let w = "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua enim ad minim veniam quis nostrud exercitation ullamco laboris nisi aliquip ex ea commodo consequat duis aute irure in reprehenderit voluptate velit esse cillum fugiat nulla pariatur excepteur sint occaecat cupidatat non proident sunt culpa qui officia deserunt mollit anim id est laborum".split(separator: " ").map(String.init)
        return (0..<paragraphs).map { p in
            (0..<Int.random(in: 4...6)).map { i in
                let first = p == 0 && i == 0
                var x = first ? Array(w.prefix(8)) : (0..<Int.random(in: 7...14)).map { _ in w.randomElement()! }
                x[0] = x[0].capitalized; if first { x[4] += "," }
                return x.joined(separator: " ") + "."
            }.joined(separator: " ")
        }.joined(separator: "\n\n")
    }
}

@MainActor final class TextToolsFeature: Feature {
    private let panel = PanelHost(closesOnBlur: false)
    @Setting("text-tools.defaultTool") var defaultTool = TextTool.jsonFormat
    @Setting("text-tools.hiddenTools") var hiddenTools: [TextTool] = []
    @Setting("text-tools.indent") var indent = 2
    @Setting("text-tools.fontSize") var fontSize = 12.0
    @Setting("text-tools.width") var width = 780.0
    @Setting("text-tools.height") var height = 480.0
    @Setting("text-tools.wordsPerMinute") var wordsPerMinute = 230.0
    @Setting("text-tools.loremParagraphs") var loremParagraphs = 2
    @Setting("text-tools.pasteOnOpen") var pasteOnOpen = false
    @Published var tool = TextTool.jsonFormat
    @Published var input = ""
    /// 0 means a tab.
    var options: TextToolOptions { .init(indent: indent <= 0 ? "\t" : String(repeating: " ", count: min(indent, 8)), wordsPerMinute: wordsPerMinute, loremParagraphs: loremParagraphs) }
    var visibleTools: [TextTool] { let h = Set(hiddenTools); return TextTool.allCases.filter { !h.contains($0) || $0 == tool } }
    init() {
        super.init(FeatureInfo(id: "text-tools", title: "Text Tools", summary: "Change case, format JSON, encode, decode, hash, sort and count text. Works offline.", icon: "wrench.and.screwdriver", category: .productivity,
                               keywords: ["devly", "json", "base64", "jwt", "uuid", "case", "developer"], limitations: "Changing selected text directly needs Accessibility access."))
        tool = defaultTool
    }
    override func stop() { panel.close() }
    override func settingsDidReset() { tool = defaultTool }
    override var settingsView: AnyView? { AnyView(TextToolsSettings(f: self)) }
    func open(_ t: TextTool? = nil) {
        tool = t ?? (panel.isOpen ? tool : defaultTool)
        if pasteOnOpen, !panel.isOpen, let s = NSPasteboard.general.string(forType: .string), !s.isEmpty { input = s }
        panel.show(CGSize(width: width.clamped(to: 560...1400), height: height.clamped(to: 320...1000))) { TextToolsPanel(f: self, close: { [weak self] in self?.panel.close() }) } }
    func apply(_ t: TextTool) {
        Task {
            guard let s = await TextBridge.selection() else { Toast.show("Select some text first", icon: "text.cursor"); return }
            do { await TextBridge.insert(try t.run(s, options: options)) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
        }
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "text-tools.open", title: "Text Tools", icon: "wrench.and.screwdriver", keywords: ["json", "base64", "hash", "jwt"]) { [weak self] in self?.open() },
         QoLCommand(id: "text-tools.copy-uuid", title: "Copy New UUID", icon: "number") { LauncherSources.copy(UUID().uuidString, "UUID copied") }]
        + [(TextTool.upper, "uppercase"), (.lower, "lowercase"), (.title, "title-case"), (.sentence, "sentence-case"), (.jsonFormat, "format-json"), (.sort, "sort-lines")].map { t, id in
            QoLCommand(id: "text-tools.\(id)", title: "Selected Text: \(t.rawValue)", icon: "textformat") { [weak self] in self?.apply(t) }
        }
    }
}
struct TextToolsPanel: View {
    @ObservedObject var f: TextToolsFeature; let close: () -> Void
    @Namespace private var toolSpace
    var body: some View {
        let result = Result { try f.tool.run(f.input, options: f.options) }
        HStack(spacing: 0) {
            ScrollView { VStack(spacing: 2) { ForEach(f.visibleTools) { t in
                Button { withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Motion.snappy) { f.tool = t } } label: { Text(t.rawValue).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 5).glassSelection(t == f.tool, radius: 9, in: toolSpace).contentShape(.rect) }
                    .buttonStyle(.plain).accessibilityAddTraits(t == f.tool ? .isSelected : [])
            } }.padding(10) }.frame(width: 200)
            .glassCard(radius: GlassStyle.card).padding([.vertical, .leading], 10)
            VStack(alignment: .leading, spacing: 8) {
                HStack { Text(f.tool == .lorem ? "Number of paragraphs" : "Input").font(.headline); Spacer()
                    Button("Paste", systemImage: "doc.on.clipboard") { f.input = NSPasteboard.general.string(forType: .string) ?? "" }.glassButtonStyle()
                    CloseButton(action: close).keyboardShortcut(.cancelAction) }
                editor($f.input)
                HStack { Text("Result").font(.headline); Spacer(); if case .success(let s) = result { HStack { Button("Use as Input", systemImage: "arrow.uturn.up") { f.input = s }.glassButtonStyle(); Button("Copy", systemImage: "doc.on.doc") { LauncherSources.copy(s) }.glassButtonStyle(prominent: true) }.glassGroup() } }
                switch result {
                case .success(let s): ScrollView { Text(s).font(.system(size: f.fontSize, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8) }.frame(maxHeight: .infinity).glassWell()
                case .failure(let e): Group { if f.input.isEmpty { Color.clear } else { ErrorLine(e.localizedDescription).transition(.opacity) } }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }.padding(16)
            .springAnimation(value: f.tool)
        }
    }
    private func editor(_ t: Binding<String>) -> some View { TextEditor(text: t).font(.system(size: f.fontSize, design: .monospaced)).scrollContentBackground(.hidden).padding(6).glassWell().frame(maxHeight: .infinity) }
}

struct TextToolsSettings: View {
    @ObservedObject var f: TextToolsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Window") {
                SliderRow("Width", value: $f.width, in: 560...1400) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.height, in: 320...1000) { "\(Int($0)) pt" }
                SliderRow("Text size", value: $f.fontSize, in: 9...20) { "\(Int($0)) pt" }
                SettingsRow("Tool shown first") { Picker("", selection: $f.defaultTool) { ForEach(TextTool.allCases) { Text($0.rawValue).tag($0) } }.frame(width: 200) }
                SettingsRow("Start with the clipboard's text", detail: "Fills the input when the window opens.") { Toggle("", isOn: $f.pasteOnOpen) }
            }
            SettingsGroup("Formats") {
                SettingsRow("JSON indentation") { GlassTabs(items: [2, 4, 0], selection: $f.indent, title: { $0 == 0 ? "Tab" : "\($0) spaces" }).accessibilityLabel("JSON indentation") }
                SettingsRow("Reading speed", detail: "Used for “min to read” in Count Words.") { CountStepper("\(Int(f.wordsPerMinute)) words/min", value: $f.wordsPerMinute, in: 100...500, step: 10) }
                SettingsRow("Lorem ipsum paragraphs", detail: "When no number is typed.") { CountStepper("\(f.loremParagraphs)", value: $f.loremParagraphs, in: 1...20) }
            }
            SettingsGroup("Tools in the list", footer: "Hidden tools stay available through their commands.") {
                ForEach(TextTool.allCases) { t in Toggle(t.rawValue, isOn: Binding(get: { !f.hiddenTools.contains(t) }, set: { on in f.hiddenTools.removeAll { $0 == t }; if !on { f.hiddenTools.append(t) } })) }
            }
        }
    }
}

@MainActor final class PastePlainFeature: Feature {
    @Setting("paste-plain.trim") var trim = false
    @Setting("paste-plain.singleLine") var singleLine = false
    @Setting("paste-plain.straightQuotes") var straightQuotes = false
    @Setting("paste-plain.collapseSpaces") var collapseSpaces = false
    @Setting("paste-plain.notify") var notify = true
    init() { super.init(FeatureInfo(id: "paste-plain", title: "Paste as Plain Text", summary: "Pastes the clipboard without fonts, colours or links. Give it a shortcut of your choice.", icon: "doc.plaintext", category: .productivity, permissions: [.accessibility], keywords: ["format", "style"])) }
    struct Options: Equatable { var trim = false, singleLine = false, straightQuotes = false, collapseSpaces = false }
    var options: Options { .init(trim: trim, singleLine: singleLine, straightQuotes: straightQuotes, collapseSpaces: collapseSpaces) }
    /// The text with the chosen clean-ups. With the default options it is unchanged.
    static func clean(_ s: String, _ o: Options) -> String {
        var t = s
        if o.straightQuotes { for (a, b) in [("“", "\""), ("”", "\""), ("„", "\""), ("‘", "'"), ("’", "'"), ("‚", "'")] { t = t.replacingOccurrences(of: a, with: b) } }
        if o.singleLine { t = t.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }.joined(separator: " ") }
        if o.collapseSpaces { t = t.replacingOccurrences(of: "[ \t\u{00A0}]{2,}", with: " ", options: .regularExpression) }
        if o.trim { t = t.trimmed }
        return t
    }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "paste-plain.paste", title: "Paste as Plain Text", icon: "doc.plaintext") { [weak self] in
            guard let self, let s = NSPasteboard.general.string(forType: .string), !s.isEmpty else { Toast.show("The clipboard has no text", icon: "doc.on.clipboard"); return }
            let t = Self.clean(s, self.options)
            Task { await TextBridge.insert(t) }
        }, QoLCommand(id: "paste-plain.clean", title: "Remove Formatting From Clipboard", icon: "eraser") { [weak self] in
            guard let self, let s = NSPasteboard.general.string(forType: .string), !s.isEmpty else { return }
            let t = Self.clean(s, self.options)
            if self.notify { LauncherSources.copy(t, "Formatting removed") } else { NSPasteboard.general.copyText(t) }
        }]
    }
    override var settingsView: AnyView? { AnyView(PastePlainSettings(f: self)) }
}
struct PastePlainSettings: View {
    @ObservedObject var f: PastePlainFeature
    @State private var sample = "  “Smart quotes”,   extra   spaces\nand a second line  "
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Clean-up", footer: "Applied when pasting as plain text and when removing formatting from the clipboard.") {
                Toggle("Trim spaces and blank lines at the start and end", isOn: $f.trim)
                Toggle("Join lines into one", isOn: $f.singleLine)
                Toggle("Straighten curly quotes", isOn: $f.straightQuotes)
                Toggle("Collapse repeated spaces", isOn: $f.collapseSpaces)
            }
            SettingsGroup("Try it") {
                TextField("Text", text: $sample, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(2...4)
                Text(PastePlainFeature.clean(sample, f.options)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            SettingsGroup("Messages") { Toggle("Confirm “Remove Formatting” with a message", isOn: $f.notify) }
        }
    }
}

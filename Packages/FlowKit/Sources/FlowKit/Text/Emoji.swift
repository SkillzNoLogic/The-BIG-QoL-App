import AppKit
import CoreText
import SwiftUI
import QoLCore

struct EmojiEntry: Identifiable, Equatable, Sendable { let symbol: String; let name: String; let group: String; let tones: Bool; var id: String { symbol } }

/// Every emoji this macOS can draw, worked out from Unicode properties and the emoji font rather than a bundled list.
@MainActor final class EmojiData {
    static let shared = EmojiData()
    private(set) lazy var all: [EmojiEntry] = preloaded ?? Self.build()
    private var preloaded: [EmojiEntry]?
    private lazy var index: [(EmojiEntry, FuzzyMatcher.Candidate)] = all.map { ($0, .init($0.name + " " + (Self.synonyms[$0.symbol] ?? ""))) }
    func preload() {
        guard preloaded == nil else { return }
        Task { let b = await Task.detached(priority: .utility) { Self.build() }.value; if self.preloaded == nil { self.preloaded = b } }
    }
    func search(_ q: String, limit: Int = 200) -> [EmojiEntry] {
        let f = Array(FuzzyMatcher.fold(q.trimmed))
        guard !f.isEmpty else { return Array(all.prefix(limit)) }
        var hits: [(EmojiEntry, Double)] = []
        for (e, c) in index {
            guard let s = FuzzyMatcher.score(prepared: f, c), s > 480 else { continue }
            // A whole word ("lol") says more than the start of another one ("lollipop").
            hits.append((e, s + (c.chars.split(separator: " ").contains { $0.elementsEqual(f) } ? 300 : 0)))
        }
        return hits.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    nonisolated static let tones = ["", "\u{1F3FB}", "\u{1F3FC}", "\u{1F3FD}", "\u{1F3FE}", "\u{1F3FF}"]
    /// Puts the tone after every person or hand in the sequence.
    nonisolated static func apply(tone: Int, to s: String) -> String {
        guard tone > 0, tone < tones.count else { return s }
        var out = String.UnicodeScalarView(), skip = false
        for u in s.unicodeScalars {
            if skip, u.value == 0xFE0F { skip = false; continue }
            skip = false; out.append(u)
            if u.properties.isEmojiModifierBase { out.append(contentsOf: tones[tone].unicodeScalars); skip = true }
        }
        return String(out)
    }

    nonisolated private static let synonyms: [String: String] = ["😂": "lol laugh crying", "🤣": "rofl lol", "❤️": "love red heart", "👍": "yes like approve +1", "👎": "no dislike -1", "🙏": "please thanks pray", "🎉": "party tada congrats celebrate", "🔥": "lit hot",
        "😭": "sob cry sad", "😊": "happy smile blush", "😀": "happy smile", "😢": "sad cry", "😡": "angry mad", "🤔": "thinking hmm", "💩": "poop", "🚀": "ship launch", "✅": "done check yes", "❌": "no wrong cross", "⚠️": "warning", "🐛": "bug", "💯": "perfect",
        "👏": "clap bravo", "🤷": "shrug dunno", "🤦": "facepalm", "😍": "love", "🥳": "party birthday", "😎": "cool", "👀": "look eyes", "💡": "idea", "📌": "pin", "📎": "attachment", "☕": "coffee", "🍺": "beer", "🍕": "pizza", "🎂": "birthday cake", "🌍": "earth globe world",
        "⏰": "alarm time", "📅": "date calendar", "💰": "money", "🔒": "lock secure", "🔑": "key password", "🙈": "monkey hide", "😴": "sleep tired", "🤝": "deal agree", "✨": "new ai magic", "🫡": "salute yes sir", "🫶": "love heart hands"]

    nonisolated static func build() -> [EmojiEntry] {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 16, nil)
        func single(_ s: String) -> Bool {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.init(kCTFontAttributeName as String): font]))
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], runs.count == 1, CTRunGetGlyphCount(runs[0]) == 1 else { return false }
            var g = CGGlyph(); CTRunGetGlyphs(runs[0], CFRange(location: 0, length: 1), &g)
            guard g != 0, let f = (CTRunGetAttributes(runs[0]) as NSDictionary)[kCTFontAttributeName as String] else { return false }
            return (CTFontCopyPostScriptName(f as! CTFont) as String).contains("Emoji")
        }
        var out: [EmojiEntry] = [], people: [Unicode.Scalar] = []
        for r in [0xA9...0xAE, 0x203C...0x3299, 0x1F000...0x1FBFF] {
            for v in r {
                guard let u = Unicode.Scalar(v), u.properties.isEmoji, !(0x1F1E6...0x1F1FF).contains(v), !(0x1F3FB...0x1F3FF).contains(v), let n = u.properties.name else { continue }
                let s = u.properties.isEmojiPresentation ? String(u) : String(u) + "\u{FE0F}"
                guard single(s) else { continue }
                out.append(EmojiEntry(symbol: s, name: n.lowercased(), group: group(v), tones: u.properties.isEmojiModifierBase))
                if u.properties.isEmojiModifierBase { people.append(u) }
            }
        }
        // Gendered forms and professions are joined sequences; the font decides which of them exist.
        for p in people {
            for (g, n) in [("\u{2640}\u{FE0F}", "woman"), ("\u{2642}\u{FE0F}", "man")] {
                let s = String(p) + "\u{200D}" + g
                if single(s) { out.append(EmojiEntry(symbol: s, name: "\(n) \(p.properties.name?.lowercased() ?? "")", group: "People", tones: true)) }
            }
        }
        let jobs = [("⚕️", "health worker doctor"), ("🎓", "student"), ("🏫", "teacher"), ("⚖️", "judge"), ("🌾", "farmer"), ("🍳", "cook"), ("🔧", "mechanic"), ("🏭", "factory worker"), ("💼", "office worker"), ("🔬", "scientist"), ("💻", "technologist developer"),
                    ("🎤", "singer"), ("🎨", "artist"), ("✈️", "pilot"), ("🚀", "astronaut"), ("🚒", "firefighter"), ("🦯", "with white cane"), ("🦼", "in motorised wheelchair"), ("🦽", "in manual wheelchair"), ("🦰", "red hair"), ("🦱", "curly hair"), ("🦳", "white hair"), ("🦲", "bald"), ("🍼", "feeding baby"), ("🎄", "claus")]
        for (p, pn) in [("🧑", "person"), ("👩", "woman"), ("👨", "man")] { for (j, jn) in jobs { let s = p + "\u{200D}" + j; if single(s) { out.append(EmojiEntry(symbol: s, name: "\(pn) \(jn)", group: "People", tones: true)) } } }
        for (s, n, g) in [("❤️‍🔥", "heart on fire", "Symbols"), ("❤️‍🩹", "mending heart", "Symbols"), ("🏳️‍🌈", "rainbow pride flag", "Flags"), ("🏳️‍⚧️", "transgender flag", "Flags"), ("🏴‍☠️", "pirate flag", "Flags"), ("🐕‍🦺", "service dog", "Nature"), ("🐈‍⬛", "black cat", "Nature"), ("🐻‍❄️", "polar bear", "Nature"),
                          ("🐦‍⬛", "black bird", "Nature"), ("🐦‍🔥", "phoenix", "Nature"), ("🍋‍🟩", "lime", "Food"), ("🍄‍🟫", "brown mushroom", "Food"), ("⛓️‍💥", "broken chain", "Objects"), ("👁️‍🗨️", "eye in speech bubble", "Symbols"), ("😮‍💨", "face exhaling sigh", "Smileys"), ("😵‍💫", "face with spiral eyes dizzy", "Smileys"), ("😶‍🌫️", "face in clouds", "Smileys"),
                          ("🙂‍↔️", "head shaking horizontally no", "Smileys"), ("🙂‍↕️", "head shaking vertically yes", "Smileys"), ("👨‍👩‍👧", "family", "People"), ("👨‍👩‍👧‍👦", "family of four", "People"), ("👩‍❤️‍👨", "couple with heart", "People"), ("🧑‍🤝‍🧑", "people holding hands", "People"),
                          ("🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}", "flag england", "Flags"), ("🏴\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}", "flag scotland", "Flags"), ("🏴\u{E0067}\u{E0062}\u{E0077}\u{E006C}\u{E0073}\u{E007F}", "flag wales", "Flags")] where single(s) { out.append(EmojiEntry(symbol: s, name: n, group: g, tones: false)) }
        for k in "0123456789#*" { let s = String(k) + "\u{FE0F}\u{20E3}"; if single(s) { out.append(EmojiEntry(symbol: s, name: "keycap \(k)", group: "Symbols", tones: false)) } }
        let loc = Locale(identifier: "en")
        for r in Locale.Region.isoRegions where r.identifier.count == 2 && r.identifier.allSatisfy(\.isLetter) {
            let s = String(String.UnicodeScalarView(r.identifier.uppercased().unicodeScalars.compactMap { Unicode.Scalar(0x1F1E6 + $0.value - 65) }))
            if single(s) { out.append(EmojiEntry(symbol: s, name: "flag \(loc.localizedString(forRegionCode: r.identifier)?.lowercased() ?? r.identifier)", group: "Flags", tones: false)) }
        }
        var seen = Set<String>()
        let order = groups
        return out.filter { seen.insert($0.symbol).inserted }.enumerated().sorted { a, b in
            let x = order.firstIndex(of: a.element.group) ?? 99, y = order.firstIndex(of: b.element.group) ?? 99
            if x != y { return x < y }
            // The familiar faces come before ghosts and demons.
            func face(_ e: EmojiEntry) -> Int { e.group == "Smileys" && (0x1F600...0x1F644).contains(e.symbol.unicodeScalars.first!.value) ? 0 : 1 }
            return face(a.element) == face(b.element) ? a.offset < b.offset : face(a.element) < face(b.element)
        }.map(\.element)
    }
    nonisolated static let groups = ["Smileys", "People", "Nature", "Food", "Travel", "Activity", "Objects", "Symbols", "Flags"]
    nonisolated private static func group(_ v: Int) -> String {
        switch v {
        case 0x1F600...0x1F644, 0x1F910...0x1F917, 0x1F920...0x1F925, 0x1F927...0x1F92F, 0x1F970...0x1F97A, 0x1F9D0, 0x1FAE0...0x1FAEA, 0x2639...0x263A, 0x1F479...0x1F47B, 0x1F47D...0x1F47F, 0x1F4A9: "Smileys"
        case 0x1F440...0x1F478, 0x1F481...0x1F487, 0x1F90C...0x1F90F, 0x1F918...0x1F91F, 0x1F926, 0x1F930...0x1F93E, 0x1F9B5...0x1F9BB, 0x1F9CD...0x1F9DF, 0x1F645...0x1F64F, 0x1FAF0...0x1FAF8, 0x1FAC2...0x1FAC6, 0x270A...0x270D, 0x261D, 0x1F590, 0x1F595...0x1F596, 0x1F466...0x1F469: "People"
        case 0x1F400...0x1F43F, 0x1F330...0x1F344, 0x1F980...0x1F9AE, 0x1FAB0...0x1FABF, 0x1FACE...0x1FACF, 0x1F300...0x1F321, 0x2600...0x2604, 0x2614, 0x26C4...0x26C8, 0x2744, 0x1F490: "Nature"
        case 0x1F345...0x1F37F, 0x1F950...0x1F96F, 0x1F9C0...0x1F9CB, 0x1FAD0...0x1FADF, 0x2615, 0x1F32D...0x1F32F: "Food"
        case 0x1F680...0x1F6FC, 0x1F3D4...0x1F3F0, 0x1F5FA...0x1F5FF, 0x26E9...0x26FA, 0x26FD, 0x2708, 0x2693: "Travel"
        case 0x1F380...0x1F3D3, 0x1F93F...0x1F94F, 0x1F0CF, 0x1F004, 0x26BD...0x26BE, 0x1FA70...0x1FA7C, 0x1F9E9, 0x1FA80...0x1FA8F: "Activity"
        case 0x1F3F3...0x1F3F4, 0x1F6A9, 0x1F38C: "Flags"
        case 0x1F4A0...0x1F4FF, 0x1F500...0x1F5E3, 0x1F9E0...0x1F9FF, 0x1FA90...0x1FAAF, 0x231A...0x2328, 0x23F0...0x23F3, 0x260E, 0x2692...0x26B1, 0x2702...0x2709, 0x270F...0x2712: "Objects"
        default: "Symbols"
        }
    }
}

@MainActor final class EmojiFeature: Feature {
    /// Usage history, not an option: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["emoji-picker.recent"] }
    @Setting("emoji-picker.tone") var tone = 0
    @Setting("emoji-picker.recent") var recent: [String] = []
    @Setting("emoji-picker.recentLimit") var recentLimit = 32
    @Setting("emoji-picker.showRecent") var showRecent = true
    @Setting("emoji-picker.size") var size = 24.0
    @Setting("emoji-picker.columns") var columns = 10
    @Setting("emoji-picker.alwaysCopy") var alwaysCopy = false
    @Setting("emoji-picker.keepOpen") var keepOpen = false
    private let panel = PanelHost()
    init() { super.init(FeatureInfo(id: "emoji-picker", title: "Emoji Picker", summary: "Find emoji by name and insert them into any app.", icon: "face.smiling", category: .productivity, keywords: ["emoji", "symbol", "smiley"], limitations: "Names come from the Unicode standard, in English. Inserting directly needs Accessibility access; otherwise the emoji is copied.")) }
    override func start() throws { EmojiData.shared.preload() }
    override func stop() { panel.close() }
    /// The window grows with the grid so that every column fits.
    var panelSize: CGSize { let cols = Double(columns.clamped(to: 5...16)), cell = size.clamped(to: 16...40) + 12; return CGSize(width: max(320, cols * (cell + 2) + 60), height: 420) }
    func open() { panel.show(panelSize) { EmojiPanel(f: self) } }
    func use(_ e: EmojiEntry) {
        let s = e.tones ? EmojiData.apply(tone: tone, to: e.symbol) : e.symbol
        recent = Self.remember(e.symbol, in: recent, limit: recentLimit)
        let copyOnly = alwaysCopy || !Permissions.shared.isGranted(.accessibility)
        // Inserting needs the other app in front again, so the window stays only while copying.
        if !(copyOnly && keepOpen) { panel.close() }
        if copyOnly { LauncherSources.copy(s, "\(s) copied") } else { Task { await TextBridge.insert(s) } }
    }
    static func remember(_ s: String, in list: [String], limit: Int) -> [String] { limit <= 0 ? [] : Array(([s] + list.filter { $0 != s }).prefix(limit)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "emoji-picker.open", title: "Emoji Picker", icon: "face.smiling") { [weak self] in self?.open() }] }
    override var settingsView: AnyView? { AnyView(EmojiSettings(f: self)) }
}
struct TonePicker: View {
    @ObservedObject var f: EmojiFeature
    var body: some View { Picker("Skin tone", selection: $f.tone) { ForEach(0..<6, id: \.self) { Text(EmojiData.apply(tone: $0, to: "👋")).tag($0) } } }
}
struct EmojiSettings: View {
    @ObservedObject var f: EmojiFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Appearance") {
                SettingsRow("Skin tone") { TonePicker(f: f).frame(width: 80) }
                SliderRow("Emoji size", value: $f.size, in: 16...40) { "\(Int($0)) pt" }
                SettingsRow("Columns") { CountStepper("\(f.columns)", value: $f.columns, in: 5...16) }
            }
            SettingsGroup("Choosing", footer: "Without Accessibility access emoji are always copied.") {
                SettingsRow("Copy instead of typing", detail: "Puts the emoji on the clipboard for you to paste.") { Toggle("", isOn: $f.alwaysCopy) }
                SettingsRow("Keep the window open after copying", detail: "Pick several in a row.") { Toggle("", isOn: $f.keepOpen) }.disabled(!f.alwaysCopy)
            }
            SettingsGroup("Recently used") {
                Toggle("Show recently used at the top", isOn: $f.showRecent)
                SettingsRow("Remember", detail: f.recent.isEmpty ? "None yet" : f.recent.prefix(12).joined(separator: " ")) { HStack { CountStepper("\(f.recentLimit)", value: $f.recentLimit, in: 0...64, step: 4); Button("Clear") { f.recent = [] }.glassButtonStyle().disabled(f.recent.isEmpty) } }
            }
        }
    }
}
struct EmojiPanel: View {
    @ObservedObject var f: EmojiFeature
    @State private var q = ""
    @State private var hover: EmojiEntry?
    @FocusState private var focused: Bool
    var body: some View {
        let found = q.isEmpty ? [] : EmojiData.shared.search(q)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // Like GlassSearchField, but focused when the window opens.
                HStack { Image(systemName: "magnifyingglass").symbolRenderingMode(.hierarchical).foregroundStyle(.secondary); TextField("Search emoji", text: $q).textFieldStyle(.plain).font(.title3).focused($focused).onSubmit { if let e = found.first { f.use(e) } }
                    if !q.isEmpty { Button { q = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain).transition(.scale.combined(with: .opacity)).accessibilityLabel("Clear search") } }
                    .padding(.horizontal, 12).frame(height: 36).glassSurface(Capsule()).springAnimation(value: q.isEmpty)
                TonePicker(f: f).labelsHidden().frame(width: 60)
            }.padding(12)
            ScrollView {
                if q.isEmpty {
                    let byID = Dictionary(EmojiData.shared.all.map { ($0.symbol, $0) }, uniquingKeysWith: { a, _ in a })
                    let r = f.recent.compactMap { byID[$0] }
                    if f.showRecent, !r.isEmpty { section("Recent", r) }
                    ForEach(EmojiData.groups, id: \.self) { g in section(g, EmojiData.shared.all.filter { $0.group == g }) }
                } else if found.isEmpty { EmptyStateView("No emoji named “\(q)”", message: "Try another word, like “heart” or “party”.", symbol: "face.dashed").padding(.top, 40) } else { grid(found).padding(10) }
            }
            Text(hover?.name.capitalized ?? "Press ↩ to insert the first result").font(.caption).foregroundStyle(.secondary).lineLimit(1).contentTransition(.opacity).frame(maxWidth: .infinity).frame(height: 30)
                .background(alignment: .top) { Divider().opacity(0.6).padding(.horizontal, 14) }
        }.onAppear { focused = true }
    }
    private func section(_ t: String, _ e: [EmojiEntry]) -> some View { VStack(alignment: .leading, spacing: 6) { Text(t).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4); grid(e) }.padding(.horizontal, 12).padding(.top, 8) }
    private func grid(_ e: [EmojiEntry]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: f.columns.clamped(to: 5...16)), spacing: 2) {
            ForEach(e) { x in
                Button { f.use(x) } label: { Text(x.tones ? EmojiData.apply(tone: f.tone, to: x.symbol) : x.symbol).font(.system(size: f.size)).frame(width: f.size + 12, height: f.size + 10)
                    .background { if hover == x { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.22)).transition(.opacity) } }
                    .springAnimation(value: hover == x, Motion.snappy) }
                    // Each emoji lifts under the pointer and dips when clicked.
                    .buttonStyle(.pressable).hoverLift(1.18).onHover { if $0 { hover = x } }.accessibilityLabel(x.name)
            }
        }
    }
}

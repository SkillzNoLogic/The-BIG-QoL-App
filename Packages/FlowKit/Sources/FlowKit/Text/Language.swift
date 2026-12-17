import AppKit
import SwiftUI
import NaturalLanguage
import Translation
import QoLCore

@MainActor final class TranslateFeature: Feature {
    @Setting("quick-translate.target") var target = Locale.current.language.minimalIdentifier
    @Setting("quick-translate.second") var second = "en"
    @Published var source = ""
    @Published var languages: [Locale.Language] = []
    private let panel = PanelHost(closesOnBlur: false)
    init() { super.init(FeatureInfo(id: "quick-translate", title: "Quick Translate", summary: "Translates selected or typed text with Apple's on-device translation.", icon: "translate", category: .productivity, keywords: ["language", "translation"], limitations: "macOS downloads a language the first time it is used, after asking you. Text is translated on this Mac.")) }
    override func start() throws { Task { [weak self] in let l = await LanguageAvailability().supportedLanguages; self?.languages = l.sorted { Self.name($0) < Self.name($1) } } }
    override func stop() { panel.close(); source = "" }
    static func name(_ l: Locale.Language) -> String { Locale.current.localizedString(forIdentifier: l.minimalIdentifier) ?? l.minimalIdentifier }
    static func detect(_ s: String) -> String? { let r = NLLanguageRecognizer(); r.processString(String(s.prefix(2000))); return r.dominantLanguage?.rawValue }
    /// Text already in the target language goes to the second language instead.
    static func destination(source: String?, target: String, second: String) -> String {
        guard let source else { return target }
        return Locale.Language(identifier: source).languageCode == Locale.Language(identifier: target).languageCode ? second : target
    }
    func open(_ text: String) { source = text; panel.show(CGSize(width: 520, height: 360)) { TranslatePanel(f: self, close: { [weak self] in self?.panel.close() }) } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "quick-translate.selection", title: "Translate Selected Text", icon: "translate") { [weak self] in Task { let s = await TextBridge.selection(); self?.open(s ?? "") } },
         QoLCommand(id: "quick-translate.open", title: "Translate…", icon: "character.bubble") { [weak self] in self?.open("") }]
    }
    override var settingsView: AnyView? { AnyView(TranslateSettings(f: self)) }
}
struct LanguagePicker: View {
    let title: String; let languages: [Locale.Language]; @Binding var id: String
    var body: some View {
        Picker(title, selection: $id) {
            if !languages.contains(where: { $0.minimalIdentifier == id }) { Text(TranslateFeature.name(.init(identifier: id))).tag(id) }
            ForEach(languages, id: \.self) { Text(TranslateFeature.name($0)).tag($0.minimalIdentifier) }
        }
    }
}
struct TranslateSettings: View {
    @ObservedObject var f: TranslateFeature
    var body: some View { SettingsGroup { SettingsRow("Translate to") { LanguagePicker(title: "To", languages: f.languages, id: $f.target).frame(width: 180) }; SettingsRow("If it already is in that language") { LanguagePicker(title: "Else", languages: f.languages, id: $f.second).frame(width: 180) } } }
}
struct TranslatePanel: View {
    @ObservedObject var f: TranslateFeature; let close: () -> Void
    @State private var result = ""
    @State private var problem: String?
    @State private var config: TranslationSession.Configuration?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { LanguagePicker(title: "To", languages: f.languages, id: $f.target).frame(width: 220); Spacer(); Button(action: close) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Close").keyboardShortcut(.cancelAction) }
            TextEditor(text: $f.source).font(.body).scrollContentBackground(.hidden).padding(6).background(.background.opacity(0.6), in: .rect(cornerRadius: 8))
            if let problem { ErrorLine(problem) }
            ScrollView { Text(result.isEmpty ? "The translation appears here." : result).foregroundStyle(result.isEmpty ? .secondary : .primary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8) }.background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            HStack { Spacer(); Button("Copy") { LauncherSources.copy(result) }; Button("Insert") { close(); Task { await TextBridge.insert(result) } } }.disabled(result.isEmpty)
        }.padding(14)
        .task(id: f.source + "\u{0}" + f.target) {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, !f.source.trimmed.isEmpty else { return }
            let s = TranslateFeature.detect(f.source)
            let d = TranslateFeature.destination(source: s, target: f.target, second: f.second)
            let next = TranslationSession.Configuration(source: s.map { .init(identifier: $0) }, target: .init(identifier: d))
            if config == next { config?.invalidate() } else { config = next }
        }
        .translationTask(config) { session in
            let text = f.source
            guard !text.trimmed.isEmpty else { return }
            do { let r = try await session.translate(text); if f.source == text { result = r.targetText; problem = nil } } catch is CancellationError {} catch { problem = error.localizedDescription }
        }
    }
}

@MainActor final class DictionaryFeature: Feature {
    private let panel = PanelHost()
    init() { super.init(FeatureInfo(id: "dictionary", title: "Dictionary Lookup", summary: "Shows the definition of the selected word from the dictionaries on this Mac.", icon: "character.book.closed", category: .productivity, keywords: ["define", "word", "meaning"], limitations: "Uses the dictionaries switched on in the Dictionary app.")) }
    override func stop() { panel.close() }
    private func look(_ w: String) { panel.show(CGSize(width: 440, height: 320)) { DefinitionPanel(word: w) } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "dictionary.selection", title: "Define Selected Word", icon: "character.book.closed") { [weak self] in Task { let s = await TextBridge.selection(); self?.look(s.map { String($0.trimmed.prefix(60)) } ?? "") } }]
    }
}
struct DefinitionPanel: View {
    @State var word: String
    var body: some View {
        let d = DictionaryLookup.define(word)
        VStack(alignment: .leading, spacing: 8) {
            TextField("Word", text: $word).textFieldStyle(.plain).font(.title2.weight(.semibold))
            Divider()
            if let d { ScrollView { Text(d).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }; HStack { Spacer(); Button("Open in Dictionary") { DictionaryLookup.openApp(word) } } }
            else { EmptyState(word.isEmpty ? "Type a word" : "No definition for “\(word)”", "character.book.closed") }
        }.padding(16)
    }
}

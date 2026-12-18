import AppKit
import SwiftUI
import NaturalLanguage
import Translation
import QoLCore

@MainActor final class TranslateFeature: Feature {
    @Setting("quick-translate.target") var target = Locale.current.language.minimalIdentifier
    @Setting("quick-translate.second") var second = "en"
    @Setting("quick-translate.useSecond") var useSecond = true
    @Setting("quick-translate.delay") var delay = 400.0
    @Setting("quick-translate.autoCopy") var autoCopy = false
    @Setting("quick-translate.fontSize") var fontSize = 13.0
    @Setting("quick-translate.width") var width = 520.0
    @Setting("quick-translate.height") var height = 360.0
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
    func open(_ text: String) { source = text; panel.show(CGSize(width: width.clamped(to: 400...1200), height: height.clamped(to: 280...900))) { TranslatePanel(f: self, close: { [weak self] in self?.panel.close() }) } }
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
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Languages") {
                SettingsRow("Translate to") { LanguagePicker(title: "To", languages: f.languages, id: $f.target).frame(width: 180) }
                SettingsRow("Switch language when the text already is in it", detail: "Lets one shortcut translate both ways.") { Toggle("", isOn: $f.useSecond) }
                SettingsRow("Switch to") { LanguagePicker(title: "Else", languages: f.languages, id: $f.second).frame(width: 180) }.disabled(!f.useSecond)
            }
            SettingsGroup("Window") {
                SliderRow("Width", value: $f.width, in: 400...1200) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.height, in: 280...900) { "\(Int($0)) pt" }
                SliderRow("Text size", value: $f.fontSize, in: 10...24) { "\(Int($0)) pt" }
            }
            SettingsGroup("Behaviour") {
                SliderRow("Wait after typing", value: $f.delay, in: 100...1500) { "\(Int($0)) ms" }
                SettingsRow("Copy each translation", detail: "Puts the result on the clipboard as soon as it is ready.") { Toggle("", isOn: $f.autoCopy) }
            }
        }
    }
}
struct TranslatePanel: View {
    @ObservedObject var f: TranslateFeature; let close: () -> Void
    @State private var result = ""
    @State private var problem: String?
    @State private var config: TranslationSession.Configuration?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) { IconTile("translate", color: .blue, size: 26); LanguagePicker(title: "To", languages: f.languages, id: $f.target).frame(width: 220); Spacer(); CloseButton(action: close).keyboardShortcut(.cancelAction) }
            TextEditor(text: $f.source).font(.system(size: f.fontSize)).scrollContentBackground(.hidden).padding(8).glassWell()
            if let problem { ErrorLine(problem).transition(.opacity) }
            ScrollView { Text(result.isEmpty ? "The translation appears here." : result).font(.system(size: f.fontSize)).foregroundStyle(result.isEmpty ? .secondary : .primary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }.glassCard(radius: GlassStyle.control, tint: result.isEmpty ? nil : .blue)
            HStack { Spacer(); Button("Copy", systemImage: "doc.on.doc") { LauncherSources.copy(result) }.glassButtonStyle(); Button("Insert", systemImage: "text.insert") { close(); Task { await TextBridge.insert(result) } }.glassButtonStyle(prominent: true) }.glassGroup().disabled(result.isEmpty)
        }.padding(16)
        .springAnimation(value: result)
        .springAnimation(value: problem)
        .task(id: f.source + "\u{0}" + f.target) {
            try? await Task.sleep(for: .milliseconds(Int(f.delay.clamped(to: 0...3000))))
            guard !Task.isCancelled, !f.source.trimmed.isEmpty else { return }
            let s = TranslateFeature.detect(f.source)
            let d = f.useSecond ? TranslateFeature.destination(source: s, target: f.target, second: f.second) : f.target
            let next = TranslationSession.Configuration(source: s.map { .init(identifier: $0) }, target: .init(identifier: d))
            if config == next { config?.invalidate() } else { config = next }
        }
        .translationTask(config) { session in
            let text = f.source
            guard !text.trimmed.isEmpty else { return }
            do { let r = try await session.translate(text); if f.source == text { result = r.targetText; problem = nil; if f.autoCopy { NSPasteboard.general.copyText(r.targetText) } } } catch is CancellationError {} catch { problem = error.localizedDescription }
        }
    }
}

@MainActor final class DictionaryFeature: Feature {
    @Setting("dictionary.openInApp") var openInApp = false
    @Setting("dictionary.closeOnBlur") var closeOnBlur = true
    @Setting("dictionary.fontSize") var fontSize = 13.0
    @Setting("dictionary.width") var width = 440.0
    @Setting("dictionary.height") var height = 320.0
    private let panel = PanelHost()
    init() { super.init(FeatureInfo(id: "dictionary", title: "Dictionary Lookup", summary: "Shows the definition of the selected word from the dictionaries on this Mac.", icon: "character.book.closed", category: .productivity, keywords: ["define", "word", "meaning"], limitations: "Uses the dictionaries switched on in the Dictionary app.")) }
    override func stop() { panel.close() }
    private func look(_ w: String) {
        if openInApp, !w.isEmpty { DictionaryLookup.openApp(w); return }
        panel.closesOnBlur = closeOnBlur
        panel.show(CGSize(width: width.clamped(to: 320...1000), height: height.clamped(to: 220...900))) { DefinitionPanel(word: w, fontSize: fontSize) }
    }
    override var settingsView: AnyView? { AnyView(DictionarySettings(f: self)) }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "dictionary.selection", title: "Define Selected Word", icon: "character.book.closed") { [weak self] in Task { let s = await TextBridge.selection(); self?.look(s.map { String($0.trimmed.prefix(60)) } ?? "") } }]
    }
}
struct DictionarySettings: View {
    @ObservedObject var f: DictionaryFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Behaviour") {
                SettingsRow("Open the Dictionary app instead", detail: "Skips the small window and shows every dictionary.") { Toggle("", isOn: $f.openInApp) }
                SettingsRow("Close when another window is clicked") { Toggle("", isOn: $f.closeOnBlur) }.disabled(f.openInApp)
            }
            SettingsGroup("Window") {
                SliderRow("Width", value: $f.width, in: 320...1000) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.height, in: 220...900) { "\(Int($0)) pt" }
                SliderRow("Text size", value: $f.fontSize, in: 10...24) { "\(Int($0)) pt" }
            }.disabled(f.openInApp)
        }
    }
}
struct DefinitionPanel: View {
    @State var word: String
    var fontSize = 13.0
    var body: some View {
        let d = DictionaryLookup.define(word)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) { IconTile("character.book.closed.fill", color: .brown, size: 28); TextField("Word", text: $word).textFieldStyle(.plain).font(.title2.weight(.semibold)) }
            if let d { ScrollView { Text(d).font(.system(size: fontSize)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }; HStack { Spacer(); Button("Open in Dictionary", systemImage: "book") { DictionaryLookup.openApp(word) }.glassButtonStyle() } }
            else { EmptyStateView(word.isEmpty ? "Type a word" : "No definition for “\(word)”", message: word.isEmpty ? nil : "Check the spelling, or turn on more dictionaries in the Dictionary app.", symbol: "character.book.closed").frame(maxHeight: .infinity).transition(.opacity) }
        }.padding(18).springAnimation(value: d == nil)
    }
}

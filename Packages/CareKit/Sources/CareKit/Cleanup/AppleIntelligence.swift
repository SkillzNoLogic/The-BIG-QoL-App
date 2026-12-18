import SwiftUI
import QoLCore

struct ModelFolder: Identifiable, Equatable, Sendable {
    let name: String, path: String
    var bytes: Int64? // nil: macOS does not let us look inside
    var purpose: String
    var isSiriOrAI: Bool
    var id: String { path }
}

enum ModelAssets {
    static let root = URL(fileURLWithPath: "/System/Library/AssetsV2")
    static let prefix = "com_apple_MobileAsset_UAF_"
    /// What the known model folders are for. Others are listed under their own name.
    static func describe(_ folder: String) -> (String, Bool)? {
        guard folder.hasPrefix(prefix) else { return nil }
        let n = String(folder.dropFirst(prefix.count))
        for (p, d) in [("FM_GenerativeModels", "Apple Intelligence language models"), ("FM_Visual", "Image Playground and Genmoji models"), ("FM_", "Apple Intelligence model updates"), ("IF_Planner", "Siri AI planning models"),
                       ("Siri_Understanding", "Siri language understanding"), ("Siri_TextToSpeech", "Siri voices"), ("Siri_TTS", "Siri voice training"), ("Siri_", "Other Siri files"),
                       ("Photos_", "Photos Clean Up and spatial photos"), ("SafariBrowsingAssistant", "Safari summaries"), ("Shortcuts_Generator", "Shortcuts generation"), ("SummarizationKit", "Summaries")] where n.hasPrefix(p) { return (d, true) }
        for (p, d) in [("Speech_", "Dictation and speech recognition"), ("Translation_", "Translation"), ("LinguisticData", "Keyboard and language data"), ("Handwriting", "Handwriting")] where n.hasPrefix(p) { return (d, false) }
        return (n.replacingOccurrences(of: "_", with: " "), false)
    }
    static func scan(_ root: URL = root) -> [ModelFolder] {
        DiskScan.children(root).compactMap { u in
            guard let d = describe(u.lastPathComponent), DiskScan.isDirectory(u) else { return nil }
            return ModelFolder(name: u.lastPathComponent, path: u.path, bytes: DiskScan.isBlocked(u) ? nil : DiskScan.summary(u).bytes, purpose: d.0, isSiriOrAI: d.1)
        }.sorted { ($0.bytes ?? .max, $1.name) > ($1.bytes ?? .max, $0.name) }
    }
    /// The rows of the breakdown. Unreadable folders always pass the size limit: their size is unknown, not small.
    static func shown(_ f: [ModelFolder], minBytes: Int64, others: Bool, byName: Bool) -> [ModelFolder] {
        let l = f.filter { ($0.isSiriOrAI || others) && ($0.bytes ?? .max) > minBytes }
        return byName ? l.sorted { $0.purpose == $1.purpose ? $0.name < $1.name : $0.purpose.localizedStandardCompare($1.purpose) == .orderedAscending } : l
    }
    static func total(_ f: [ModelFolder]) -> (known: Int64, hidden: Int) {
        let a = f.filter(\.isSiriOrAI); return (a.reduce(0) { $0 + ($1.bytes ?? 0) }, a.filter { $0.bytes == nil }.count)
    }
}

/// A configuration profile with Apple's own, documented restriction keys. The user installs and removes it in System Settings.
enum RestrictionProfile {
    static let identifier = "com.skillznologic.bigqol.apple-intelligence"
    static let keys: [(key: String, title: String)] = [
        ("allowAssistant", "Siri"), ("allowWritingTools", "Writing Tools"), ("allowGenmoji", "Genmoji"), ("allowImagePlayground", "Image Playground"), ("allowExternalIntelligenceIntegrations", "ChatGPT and other extensions"),
        ("allowMailSummary", "Mail summaries"), ("allowMailSmartReplies", "Mail smart replies"), ("allowNotesTranscriptionSummary", "Notes recording summaries"), ("allowSafariSummary", "Safari summaries")]
    static func make(_ off: Set<String>) -> Data? {
        let chosen = keys.map(\.key).filter(off.contains)
        guard !chosen.isEmpty else { return nil }
        var payload: [String: Any] = ["PayloadType": "com.apple.applicationaccess", "PayloadVersion": 1, "PayloadIdentifier": identifier + ".restrictions", "PayloadUUID": "6B0E9C57-0C0B-4C53-9B43-0A6B5B6C7A11", "PayloadDisplayName": "Apple Intelligence and Siri restrictions"]
        chosen.forEach { payload[$0] = false }
        let p: [String: Any] = ["PayloadType": "Configuration", "PayloadVersion": 1, "PayloadIdentifier": identifier, "PayloadUUID": "0D3F3D0A-5F0F-4C3A-8E0E-2E5B7C1D9F22", "PayloadDisplayName": "Turn off Apple Intelligence (BIG QoL)",
            "PayloadDescription": "Turns off the Apple Intelligence and Siri features you chose. Remove this profile to get them back.", "PayloadRemovalDisallowed": false, "PayloadScope": "User", "PayloadContent": [payload]]
        return try? PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0)
    }
}

@MainActor final class AppleIntelligence: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["apple-intelligence.before"] }
    struct Snapshot: Codable { var date: Date; var bytes: Int64; var hidden: Int }
    @Published private(set) var folders: [ModelFolder] = []
    @Published private(set) var busy = false
    @Published private(set) var siriOn: Bool?
    enum Sort: String, Codable, CaseIterable, Identifiable { case size = "Size", name = "Name"; var id: String { rawValue } }
    @Setting("apple-intelligence.off") var off = Set(RestrictionProfile.keys.map(\.key))
    @Setting("apple-intelligence.min-mb") var minMB = 1.0
    @Setting("apple-intelligence.others") var showOthers = false
    @Setting("apple-intelligence.auto-measure") var autoMeasure = false
    @Setting("apple-intelligence.sort") var sort = Sort.size
    @Published var message: String?
    @Setting("apple-intelligence.before") var before: Snapshot? = nil
    private var task: Task<Void, Never>?
    private let window = CareWindow()
    init() {
        super.init(FeatureInfo(id: "apple-intelligence", title: "Apple Intelligence and Siri", summary: "Shows how much space Apple's AI and Siri files take, and helps you turn the features off.", icon: "apple.intelligence", category: .cleanup, risk: .caution, maturity: .beta,
            keywords: ["remove siri", "siri ai", "ai models", "disable ai", "storage"],
            limitations: "Turning the features off does not reliably free space. macOS 27 has no master switch, keeps the downloaded models after features are off, and decides by itself when to delete them. The files are protected by System Integrity Protection, which should stay on. Since macOS 27.3 Apple's model service takes deletion requests only from Apple's own software; this app does not work around that. The main model folders cannot be measured by other apps: see Storage settings for Apple's figure."))
    }
    override func stop() { task?.cancel(); task = nil; busy = false; window.close() }
    func measure() {
        task?.cancel(); busy = true
        task = Task { [weak self] in
            let f = await Task.detached(priority: .utility) { ModelAssets.scan() }.value
            guard !Task.isCancelled, let self else { return }
            self.folders = f; self.busy = false
            self.siriOn = (SystemPrefs().read("com.apple.assistant.support", "Assistant Enabled") as? NSNumber)?.boolValue
        }
    }
    func recordBefore() { let t = ModelAssets.total(folders); before = Snapshot(date: Date(), bytes: t.known, hidden: t.hidden) }
    func makeProfile() {
        guard let d = RestrictionProfile.make(off) else { message = "Choose at least one feature."; return }
        guard confirm("Create a restriction profile?", "Apps that rely on Apple's on-device models, and the features you ticked, stop working until you remove the profile.\n\nmacOS asks you to review and install it in System Settings > General > Device Management. Nothing changes before you do. On a Mac managed by work or school, ask your administrator first.", button: "Create and Open", destructive: false) else { return }
        let u = Settings.supportDirectory.appendingPathComponent("Turn off Apple Intelligence.mobileconfig")
        do { try d.write(to: u, options: .atomic); recordBefore(); NSWorkspace.shared.open(u); openSettings(Pane.profiles); message = "Now install the profile in Device Management. Remove it there to undo." } catch { message = "Could not write the profile: \(error.localizedDescription)" }
    }
    override var settingsView: AnyView? { AnyView(AppleIntelligenceView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "apple-intelligence.open", title: "Apple Intelligence Storage", icon: "apple.intelligence", keywords: ["siri", "ai"]) { [weak self] in
        guard let self else { return }; self.window.show("Apple Intelligence and Siri") { AppleIntelligenceView(f: self) }; self.measure() }] }
}
struct AppleIntelligenceView: View {
    @ObservedObject var f: AppleIntelligence
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        let t = ModelAssets.total(f.folders)
        SettingsGroup("Space used", footer: "Part of macOS, protected by the system. Dictation, translation and keyboard data are separate and not counted.") {
            HStack(spacing: 12) {
                IconTile("sparkles", color: .indigo, size: 36).symbolEffect(.pulse, isActive: f.busy && !reduce).bounce(on: t.known)
                if f.folders.isEmpty {
                    VStack(alignment: .leading, spacing: 2) { Text(f.busy ? "Measuring…" : "Not measured yet").font(.headline); HelpText("Measuring only reads folder sizes. Nothing is changed.") }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(t.hidden > 0 ? "At least " : "")\(t.known.fileSize)").font(.title2.bold()).monospacedDigit().numericTransition()
                        if t.hidden > 0 { HelpText("\(t.hidden) model folders are closed to other apps. Apple shows the total in Storage settings.") }
                    }
                }
                Spacer()
                Button("Storage Settings") { openSettings(Pane.storage) }
                Button("Measure", systemImage: "ruler") { f.measure() }.primaryAction().disabled(f.busy || !f.isRunning)
            }
            ForEach(ModelAssets.shown(f.folders, minBytes: Int64(f.minMB * 1_000_000), others: f.showOthers, byName: f.sort == .name)) { m in
                HStack { Text(m.purpose + (m.isSiriOrAI ? "" : " (not counted)")).help(m.name); Spacer(); Text(m.bytes?.fileSize ?? "Not readable").monospacedDigit().numericTransition().foregroundStyle(.secondary) }.font(.callout).streamIn()
            }
            if let b = f.before, !f.folders.isEmpty {
                let d = b.bytes - t.known
                Label(d > 1_000_000 ? "\(d.fileSize) less than on \(b.date.formatted(date: .abbreviated, time: .shortened))." : "No space freed since \(b.date.formatted(date: .abbreviated, time: .shortened)). macOS may remove files later, or keep them.",
                      systemImage: d > 1_000_000 ? "checkmark.circle.fill" : "clock").font(.callout).symbolRenderingMode(.hierarchical).foregroundStyle(d > 1_000_000 ? Color.green : .secondary).streamIn()
            }
        }
        .springAnimation(value: f.folders.count).springAnimation(value: t.known).springAnimation(value: f.showOthers).springAnimation(value: f.sort)
        SettingsGroup("Turn the features off", footer: "Expect less activity in the background. Do not expect all of the space back.") {
            step(1, "Turn off Siri", f.siriOn == false ? "Siri is off already." : "In Siri settings choose Turn Off Siri.") { Button("Siri Settings") { f.recordBefore(); openSettings(Pane.siri) } }
            step(2, "Restrict the rest", "Uses Apple's restriction keys in a profile that you install, and can remove, in System Settings. Not tested on every macOS version.") { Button("Create Profile…") { f.makeProfile() }.disabled(!f.isRunning) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), alignment: .leading)], alignment: .leading) {
                ForEach(RestrictionProfile.keys, id: \.key) { k in Toggle(k.title, isOn: Binding(get: { f.off.contains(k.key) }, set: { if $0 { f.off.insert(k.key) } else { f.off.remove(k.key) } })) }
            }.padding(.leading, 28)
            step(3, "Check again", "Restart, wait a day, then measure. macOS also clears models when the disk runs low.") { Button("Measure Again") { f.measure() }.disabled(f.busy || !f.isRunning) }
            if let m = f.message { StatusStrip(m, symbol: "info.circle.fill", color: .blue).streamIn() }
        }.springAnimation(value: f.message)
        SettingsGroup("Display") {
            SettingsRow("Measure when this page opens", detail: "Reads the model folders in the background. Takes a few seconds.") { Toggle("Measure when this page opens", isOn: $f.autoMeasure).toggleStyle(.switch) }
            SliderRow("Hide folders smaller than", value: $f.minMB, in: 0...1000) { $0 < 1 ? "show all" : "\(Int($0)) MB" }
            SettingsRow("Also list dictation, translation and keyboard data", detail: "Shown for comparison; they are not part of the total.") { Toggle("Also list other language data", isOn: $f.showOthers).toggleStyle(.switch) }
            SettingsRow("Sort by") { GlassTabs(selection: $f.sort, items: AppleIntelligence.Sort.allCases.map { ($0, $0.rawValue, nil) }) }
        }
        .onAppear { if f.autoMeasure, f.isRunning, f.folders.isEmpty, !f.busy { f.measure() } }
    }
    private func step<C: View>(_ n: Int, _ t: String, _ d: String, @ViewBuilder _ c: () -> C) -> some View {
        HStack(alignment: .top) { ZStack { IconTile("\(n).circle.fill", color: .accentColor, size: 24) }.accessibilityElement(children: .ignore).accessibilityLabel("Step \(n)"); SettingsRow(t, detail: d, control: c) }
    }
}

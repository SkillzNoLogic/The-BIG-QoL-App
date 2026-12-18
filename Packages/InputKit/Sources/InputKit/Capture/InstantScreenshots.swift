import SwiftUI
import QoLCore

protocol PrefStore { func get(_ k: String) -> Any?; func set(_ k: String, _ v: Any?) }
struct ScreenCapturePrefs: PrefStore {
    private let domain = "com.apple.screencapture" as CFString
    func get(_ k: String) -> Any? { CFPreferencesAppSynchronize(domain); return CFPreferencesCopyAppValue(k as CFString, domain) }
    func set(_ k: String, _ v: Any?) {
        guard !Settings.isTesting else { return }
        CFPreferencesSetAppValue(k as CFString, v as CFPropertyList?, domain); CFPreferencesAppSynchronize(domain)
    }
}

/// Changes preferences and puts back exactly what was there, including "was not set".
struct PrefPatch: Codable, Equatable {
    /// Old value as a property list; nil when the key did not exist.
    private(set) var original: [String: Data?] = [:]
    mutating func apply(_ want: [String: Any], to s: PrefStore) {
        for k in original.keys where want[k] == nil { revert(k, s) }
        for (k, v) in want {
            if original[k] == nil { // only the first time: later values are our own
                original[k] = .some(s.get(k).flatMap { try? PropertyListSerialization.data(fromPropertyList: [$0], format: .binary, options: 0) })
            }
            s.set(k, v)
        }
    }
    mutating func revertAll(_ s: PrefStore) { for k in Array(original.keys) { revert(k, s) } }
    private mutating func revert(_ k: String, _ s: PrefStore) {
        guard let o = original.removeValue(forKey: k) else { return }
        s.set(k, o.flatMap { (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [Any] }?.first)
    }
}

enum ShotFolder {
    static let standard = NSHomeDirectory() + "/Pictures/Screenshots"
    static func ensure(_ path: String) throws -> URL {
        let u = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        do { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        catch { throw FeatureError("The folder \(u.path) could not be created. \(error.localizedDescription)") }
        return u
    }
}

final class InstantScreenshots: Feature {
    @Setting("instant-screenshots.folder") var folder = ShotFolder.standard { didSet { changed() } }
    @Setting("instant-screenshots.format") var format = "png" { didSet { changed() } }
    @Setting("instant-screenshots.shadow") var shadow = true { didSet { changed() } }
    @Setting("instant-screenshots.name") var name = "" { didSet { changed() } }
    @Setting("instant-screenshots.date") var includeDate = true { didSet { changed() } }
    /// Keep Apple's floating thumbnail after all.
    @Setting("instant-screenshots.thumbnail") var thumbnail = false { didSet { changed() } }
    /// Include the pointer; off leaves Apple's own setting alone.
    @Setting("instant-screenshots.cursor") var cursor = false { didSet { changed() } }
    /// Where pictures go: "" for the folder (Apple's own setting is left alone), or clipboard or preview.
    @Setting("instant-screenshots.target") var target = "" { didSet { changed() } }
    static let targets: [(String, String)] = [("", "Folder"), ("clipboard", "Clipboard"), ("preview", "Preview")]
    @Setting("instant-screenshots.saved") private var patch = PrefPatch()
    var store: PrefStore = ScreenCapturePrefs()

    init() {
        super.init(FeatureInfo(id: "instant-screenshots", title: "Instant Screenshots", summary: "⇧⌘3 and ⇧⌘4 save straight to your folder, without the floating thumbnail.",
            icon: "bolt.square", category: .capture, keywords: ["thumbnail", "delay", "folder", "jpg", "location", "shadow"],
            limitations: "Changes the settings of Apple's own screenshot tool. They return to what they were when this is turned off or the app quits."))
    }
    var wanted: [String: Any] {
        var w: [String: Any] = ["show-thumbnail": thumbnail, "location": (folder as NSString).expandingTildeInPath, "type": format, "disable-shadow": !shadow, "include-date": includeDate]
        if cursor { w["showsCursor"] = true }
        if Self.targets.contains(where: { $0.0 == target && !target.isEmpty }) { w["target"] = target }
        let n = name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        if !n.isEmpty { w["name"] = n }
        return w
    }
    override func start() throws {
        if !Settings.isTesting { _ = try ShotFolder.ensure(folder) }
        patch.apply(wanted, to: store)
    }
    override func stop() { if !patch.original.isEmpty { patch.revertAll(store) } }
    private func changed() {
        guard isRunning else { return }
        do { try start() } catch { fail(error.localizedDescription) }
    }
    /// Apple's own screenshot settings as they were, to be put back.
    override var keysKeptOnReset: Set<String> { ["instant-screenshots.saved"] }
    override var settingsView: AnyView? { AnyView(InstantScreenshotsView(f: self)) }
}
struct FolderRow: View {
    let title: String
    @Binding var path: String
    var body: some View {
        SettingsRow(title, detail: (path as NSString).abbreviatingWithTildeInPath) {
            HStack {
                Button("Choose…") { if let u = pickFolder(URL(fileURLWithPath: path)) { path = u.path } }
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: { Image(systemName: "folder").symbolRenderingMode(.hierarchical) }.help("Open folder").accessibilityLabel("Open folder")
            }
            .glassButtonStyle().glassGroup(spacing: 6)
        }
    }
}
private struct InstantScreenshotsView: View {
    @ObservedObject var f: InstantScreenshots
    var body: some View {
        SettingsGroup("Files") {
            SettingsRow("Send to") { Picker("Send to", selection: $f.target) { ForEach(InstantScreenshots.targets, id: \.0) { Text($0.1).tag($0.0) } }.frame(width: 130) }
            FolderRow(title: "Save to", path: $f.folder)
            SettingsRow("Format") { Picker("Format", selection: $f.format) { Text("PNG").tag("png"); Text("JPEG").tag("jpg"); Text("HEIC").tag("heic"); Text("PDF").tag("pdf"); Text("TIFF").tag("tiff") }.frame(width: 110) }
            SettingsRow("Name", detail: "Leave empty for “Screenshot”.") { TextField("Name", text: $f.name, prompt: Text("Screenshot")).textFieldStyle(.roundedBorder).frame(width: 170) }
            SettingsRow("Date in the name") { Toggle("Date in the name", isOn: $f.includeDate).toggleStyle(.switch) }
        }
        SettingsGroup("Picture", footer: "These change Apple's own screenshot settings while this is on, and are put back when it is turned off.") {
            SettingsRow("Window shadow") { Toggle("Window shadow", isOn: $f.shadow).toggleStyle(.switch) }
            ToggleRow(title: "Include the pointer", isOn: $f.cursor)
            ToggleRow(title: "Floating thumbnail", detail: "Off saves at once, without waiting.", isOn: $f.thumbnail)
        }
    }
}

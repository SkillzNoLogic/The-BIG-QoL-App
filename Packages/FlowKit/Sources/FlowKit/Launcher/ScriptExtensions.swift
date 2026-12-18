import AppKit
import SwiftUI
import QoLCore

/// A script with a comment header such as `# @title Deploy` (the `@raycast.` prefix is accepted too).
struct UserScript: Equatable, Identifiable, Sendable {
    enum Mode: String, Sendable { case fullOutput, compact, silent, inline }
    struct Argument: Equatable, Sendable { var placeholder: String; var optional = false; var secure = false; var percentEncoded = false }
    let path: String
    var title: String, mode = Mode.fullOutput, package: String?, details: String?, icon: String?, directory: String?
    var needsConfirmation = false
    var arguments: [Argument] = []
    var interpreter: [String] = ["/bin/sh"]
    var id: String { path }
    var emoji: String? { icon.flatMap { i in i.count == 1 && i.unicodeScalars.contains { $0.properties.isEmoji && $0.value > 0xFF } ? i : nil } }

    /// nil when the file has no shebang or no title: such files are not commands.
    init?(path: String, source: String) {
        let lines = source.split(separator: "\n", maxSplits: 60, omittingEmptySubsequences: false).prefix(60)
        guard let first = lines.first, first.hasPrefix("#!") else { return nil }
        interpreter = first.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" }).map(String.init)
        guard interpreter.first?.hasPrefix("/") == true else { return nil }
        self.path = path; title = ""
        var args: [Int: Argument] = [:]
        for l in lines {
            guard let m = l.firstMatch(of: /^\s*(?:#|\/\/|--|;|"|\*)\s*@(?:raycast\.)?([A-Za-z0-9]+)\s+(.+?)\s*$/) else { continue }
            let v = String(m.2)
            switch m.1 {
            case "title": title = v
            case "mode": mode = Mode(rawValue: v) ?? .fullOutput
            case "packageName": package = v
            case "description": details = v
            case "icon": icon = v
            case "currentDirectoryPath": directory = v
            case "needsConfirmation": needsConfirmation = v == "true"
            default:
                if m.1.hasPrefix("argument"), let n = Int(m.1.dropFirst(8)), (1...3).contains(n), let j = JSONValue(text: v), j.object != nil {
                    args[n] = Argument(placeholder: j["placeholder"]?.string ?? "Argument \(n)", optional: j["optional"]?.bool ?? false, secure: j["secure"]?.bool ?? (j["type"]?.string == "password"), percentEncoded: j["percentEncoded"]?.bool ?? false)
                }
            }
        }
        guard !title.isEmpty else { return nil }
        arguments = args.keys.sorted().map { args[$0]! }
    }

    static func scan(_ dir: URL, depth: Int = 3) -> [UserScript] {
        let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var out: [UserScript] = []
        while let u = en?.nextObject() as? URL, out.count < 500 {
            if en!.level > depth { en!.skipDescendants(); continue }
            guard let r = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), r.isRegularFile == true, (r.fileSize ?? 0) < 1_000_000,
                  let s = try? String(contentsOf: u, encoding: .utf8), let x = UserScript(path: u.path, source: s) else { continue }
            out.append(x)
        }
        return out.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Working folder, environment, interpreter, script, arguments. Arguments stay separate array elements; nothing typed is ever interpreted by a shell.
    func commandLine(_ values: [String], extraPath: String = "") -> [String] {
        let dir = (directory.map { ($0 as NSString).expandingTildeInPath } ?? (path as NSString).deletingLastPathComponent)
        let v = zip(arguments, values).map { $0.percentEncoded ? ($1.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $1) : $1 }
        return [dir.hasPrefix("/") ? dir : (path as NSString).deletingLastPathComponent + "/" + dir, "PATH=" + Self.path(extra: extraPath), "LANG=en_US.UTF-8"] + interpreter + [path] + v
    }
    static let basePath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    /// User folders (separated by ":" or commas, "~" allowed) go first so that their tools win.
    static func path(extra: String) -> String {
        let mine = extra.split(whereSeparator: { $0 == ":" || $0 == "," }).map { ($0.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath }.filter { $0.hasPrefix("/") }
        return (mine + [basePath]).joined(separator: ":")
    }
    func run(_ values: [String], timeout: Double = 300, extraPath: String = "") async -> ShellResult {
        // A fixed one-line script changes the folder; everything typed arrives as positional arguments.
        return await Shell.run("/bin/sh", ["-c", "cd \"$1\" && shift && exec /usr/bin/env \"$@\"", "sh"] + commandLine(values, extraPath: extraPath), timeout: timeout)
    }
}

@MainActor final class ExtensionsFeature: Feature {
    /// Where the user's scripts live: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["extensions.folder"] }
    @Setting("extensions.folder") var folder = ""
    @Setting("extensions.timeout") var timeout = 300.0
    @Setting("extensions.alwaysConfirm") var alwaysConfirm = false
    @Setting("extensions.extraPath") var extraPath = ""
    @Setting("extensions.depth") var depth = 3
    @Setting("extensions.notifySilent") var notifySilent = true
    @Setting("extensions.hidden") var hidden: [String] = []
    @Published private(set) var scripts: [UserScript] = []
    /// Scripts the launcher offers.
    var offered: [UserScript] { let h = Set(hidden); return scripts.filter { !h.contains($0.path) } }
    private var watcher: DispatchSourceFileSystemObject?
    var directory: URL { folder.isEmpty ? Settings.supportDirectory.appendingPathComponent("Scripts", isDirectory: true) : URL(fileURLWithPath: folder) }
    init() {
        super.init(FeatureInfo(id: "extensions", title: "Script Commands", summary: "Adds your own scripts from a folder to the launcher. Reads @title and @mode headers, including those of Raycast script commands.", icon: "terminal", category: .launcher,
            risk: .caution, keywords: ["shell", "raycast", "plugin"], limitations: "Scripts run with your own permissions, and only when you choose them in the launcher. Compiled Raycast extensions from its store are not supported. Scripts are not offered to automation or AI."))
    }
    override func start() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        reload(); watch()
    }
    override func stop() { watcher?.cancel(); watcher = nil; scripts = [] }
    private func watch() {
        watcher?.cancel(); watcher = nil
        let fd = Darwin.open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reload() } }
        s.setCancelHandler { Darwin.close(fd) }
        s.resume(); watcher = s
    }
    func reload() {
        let d = directory, depth = max(0, depth)
        Task { [weak self] in let s = await Task.detached { UserScript.scan(d, depth: depth) }.value; if self?.watcher != nil { self?.scripts = s } }
    }
    func choose() { if let u = pickFiles(folders: true, multiple: false).first { folder = u.path; if isRunning { reload(); watch() } } }
    func addSample() {
        let u = directory.appendingPathComponent("hello.sh")
        guard !FileManager.default.fileExists(atPath: u.path) else { LauncherSources.reveal(u.path); return }
        let s = "#!/bin/bash\n\n# @title Hello\n# @mode fullOutput\n# @packageName Examples\n# @argument1 { \"type\": \"text\", \"placeholder\": \"Your name\", \"optional\": true }\n\necho \"Hello ${1:-there}\"\ndate\n"
        do { try s.write(to: u, atomically: true, encoding: .utf8); LauncherSources.reveal(u.path); reload() } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    override var commands: [QoLCommand] { [QoLCommand(id: "extensions.open-folder", title: "Open Script Commands Folder", icon: "folder") { [weak self] in if let d = self?.directory { NSWorkspace.shared.open(d) } }] }
    override var settingsView: AnyView? { AnyView(ExtensionsSettings(f: self)) }
    override func settingsDidReset() { scripts = [] }
}
struct ExtensionsSettings: View {
    @ObservedObject var f: ExtensionsFeature
    private func shown(_ s: UserScript) -> Binding<Bool> {
        Binding(get: { !f.hidden.contains(s.path) }, set: { on in f.hidden.removeAll { $0 == s.path }; if !on { f.hidden.append(s.path) } })
    }
    var body: some View {
        SettingsGroup("Scripts", footer: "Each script needs a first line such as #!/bin/bash and a comment “# @title Name”. Optional: @mode (fullOutput, compact, silent), @packageName, @icon, @needsConfirmation, @argument1…3.") {
            SettingsRow("Folder", detail: f.directory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { HStack { Button("Choose…", systemImage: "folder") { f.choose() }.glassButtonStyle(); Button("Open") { NSWorkspace.shared.open(f.directory) }.glassButtonStyle() }.glassGroup() }
            if f.scripts.isEmpty { EmptyStateView(f.isRunning ? "No scripts yet" : "Turned off", message: f.isRunning ? "Add a script to the folder, or start from the example." : "Turn the feature on to see your scripts.", symbol: "terminal").padding(-12) }
            ForEach(f.scripts) { s in SettingsRow(s.title, detail: "\(s.details ?? (s.path as NSString).lastPathComponent) · \(s.mode.rawValue)") { Toggle("Show \(s.title)", isOn: shown(s)) } }
            HStack { Button("Add Example", systemImage: "plus") { f.addSample() }.glassButtonStyle(); Button("Reload", systemImage: "arrow.clockwise") { f.reload() }.glassButtonStyle().disabled(!f.isRunning) }.glassGroup()
        }
        SettingsGroup("Running", footer: "Scripts that take longer than the time limit are stopped.") {
            SettingsRow("Time limit") { Picker("", selection: $f.timeout) { ForEach([10.0, 30, 60, 300, 900, 3600], id: \.self) { Text(Dates.duration($0)) } }.frame(width: 120) }
            SettingsRow("Always ask before running", detail: "Also for scripts without @needsConfirmation.") { Toggle("", isOn: $f.alwaysConfirm) }
            SettingsRow("Message when a silent script ends", detail: "Shows its last line of output.") { Toggle("", isOn: $f.notifySilent) }
            SettingsRow("Extra PATH folders", detail: "Searched before the standard ones; separate with “:”.") { TextField("~/bin:/opt/tools", text: $f.extraPath).textFieldStyle(.roundedBorder).frame(width: 200) }
            SettingsRow("Subfolder depth", detail: "How deep inside the folder scripts are looked for.") { CountStepper("\(f.depth)", value: $f.depth, in: 0...6).onChange(of: f.depth) { if f.isRunning { f.reload() } } }
        }
    }
}

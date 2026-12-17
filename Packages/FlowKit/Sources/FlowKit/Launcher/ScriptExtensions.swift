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

    static func scan(_ dir: URL) -> [UserScript] {
        let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var out: [UserScript] = []
        while let u = en?.nextObject() as? URL, out.count < 500 {
            if en!.level > 3 { en!.skipDescendants(); continue }
            guard let r = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), r.isRegularFile == true, (r.fileSize ?? 0) < 1_000_000,
                  let s = try? String(contentsOf: u, encoding: .utf8), let x = UserScript(path: u.path, source: s) else { continue }
            out.append(x)
        }
        return out.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Working folder, environment, interpreter, script, arguments. Arguments stay separate array elements; nothing typed is ever interpreted by a shell.
    func commandLine(_ values: [String]) -> [String] {
        let dir = (directory.map { ($0 as NSString).expandingTildeInPath } ?? (path as NSString).deletingLastPathComponent)
        let v = zip(arguments, values).map { $0.percentEncoded ? ($1.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $1) : $1 }
        return [dir.hasPrefix("/") ? dir : (path as NSString).deletingLastPathComponent + "/" + dir, "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8"] + interpreter + [path] + v
    }
    func run(_ values: [String]) async -> ShellResult {
        // A fixed one-line script changes the folder; everything typed arrives as positional arguments.
        return await Shell.run("/bin/sh", ["-c", "cd \"$1\" && shift && exec /usr/bin/env \"$@\"", "sh"] + commandLine(values), timeout: 300)
    }
}

@MainActor final class ExtensionsFeature: Feature {
    @Setting("extensions.folder") var folder = ""
    @Published private(set) var scripts: [UserScript] = []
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
        let d = directory
        Task { [weak self] in let s = await Task.detached { UserScript.scan(d) }.value; if self?.watcher != nil { self?.scripts = s } }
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
}
struct ExtensionsSettings: View {
    @ObservedObject var f: ExtensionsFeature
    var body: some View {
        SettingsGroup("Scripts", footer: "Each script needs a first line such as #!/bin/bash and a comment “# @title Name”. Optional: @mode (fullOutput, compact, silent), @packageName, @icon, @needsConfirmation, @argument1…3.") {
            SettingsRow("Folder", detail: f.directory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { HStack { Button("Choose…") { f.choose() }; Button("Open") { NSWorkspace.shared.open(f.directory) } } }
            if f.scripts.isEmpty { Text(f.isRunning ? "No scripts in this folder yet." : "Turn the feature on to see your scripts.").foregroundStyle(.secondary) }
            ForEach(f.scripts) { s in SettingsRow(s.title, detail: s.details ?? (s.path as NSString).lastPathComponent) { Text(s.mode.rawValue).foregroundStyle(.secondary) } }
            HStack { Button("Add Example") { f.addSample() }; Button("Reload") { f.reload() }.disabled(!f.isRunning) }
        }
    }
}

import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import QoLCore

/// How Copy Path writes paths.
enum PathStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case full = "Full path", tilde = "Short (~/…)", name = "Name only", quoted = "Quoted for Terminal"
    var id: String { rawValue }
    func text(_ urls: [URL], home: String = NSHomeDirectory()) -> String {
        urls.map { u in
            switch self {
            case .full: u.path
            case .tilde: u.path == home ? "~" : u.path.hasPrefix(home + "/") ? "~" + u.path.dropFirst(home.count) : u.path
            case .name: u.lastPathComponent
            case .quoted: Shell.quote(u.path)
            }
        }.joined(separator: self == .quoted ? " " : "\n")
    }
}
enum ChecksumKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case sha256 = "SHA-256", sha1 = "SHA-1", md5 = "MD5"
    var id: String { rawValue }
    /// Streams the file. nil for folders and unreadable files.
    func hash(_ path: String) -> String? {
        switch self { case .sha256: Self.run(path, SHA256()); case .sha1: Self.run(path, Insecure.SHA1()); case .md5: Self.run(path, Insecure.MD5()) }
    }
    private static func run<H: HashFunction>(_ path: String, _ start: H) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var s = start
        while true {
            guard let more = autoreleasepool(invoking: { () -> Bool? in guard let d = try? h.read(upToCount: 1 << 20) ?? Data() else { return nil }; s.update(data: d); return !d.isEmpty }) else { return nil }
            if !more { break }
        }
        return s.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Work on files, apart from how they were chosen.
enum FileActions {
    static func convert(_ u: URL, to t: UTType, quality: Double = 0.9) throws -> URL { try write(u, t, maxPixels: nil, suffix: "", quality) }
    static func resize(_ u: URL, maxPixels: Int, quality: Double = 0.9) throws -> URL { let t = UTType(filenameExtension: u.pathExtension) ?? .jpeg; return try write(u, [.png, .jpeg, .heic, .tiff].contains(t) ? t : .jpeg, maxPixels: maxPixels, suffix: " \(maxPixels)px", quality) }
    private static func write(_ u: URL, _ t: UTType, maxPixels: Int?, suffix: String, _ q: Double) throws -> URL {
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil), CGImageSourceGetCount(s) > 0, let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { throw FeatureError("\(u.lastPathComponent) is not an image.") }
        let ext = t == .jpeg ? "jpg" : t.preferredFilenameExtension ?? "png"
        let out = Tidy.free(u.deletingLastPathComponent().appendingPathComponent(u.deletingPathExtension().lastPathComponent + suffix + "." + ext))
        guard let d = CGImageDestinationCreateWithURL(out as CFURL, t.identifier as CFString, 1, nil) else { throw FeatureError("Could not write \(out.lastPathComponent).") }
        var o = p; o[kCGImageDestinationLossyCompressionQuality] = q
        if let m = maxPixels {
            let w = p[kCGImagePropertyPixelWidth] as? Int ?? 0, h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
            guard let i = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: min(m, max(w, h))] as CFDictionary) else { throw FeatureError("Could not read \(u.lastPathComponent).") }
            // The rotation is now in the pixels.
            o[kCGImagePropertyOrientation] = 1; if var f = o[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { f[kCGImagePropertyTIFFOrientation] = 1; o[kCGImagePropertyTIFFDictionary] = f }
            CGImageDestinationAddImage(d, i, o as CFDictionary)
        } else { CGImageDestinationAddImageFromSource(d, s, 0, o as CFDictionary) }
        guard CGImageDestinationFinalize(d) else { throw FeatureError("Could not write \(out.lastPathComponent).") }
        return out
    }
    static func zip(_ l: [URL]) throws -> URL {
        guard let f = l.first else { throw FeatureError("Nothing selected.") }
        let dir = f.deletingLastPathComponent(), out = Tidy.free(dir.appendingPathComponent((l.count == 1 ? f.lastPathComponent : "Archive") + ".zip"))
        var src = f, tmp: URL?; defer { if let tmp { try? FileManager.default.removeItem(at: tmp) } } // our own temporary copy, never the user's files
        if l.count > 1 { let t = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dir, create: true); tmp = t; for u in l { try FileManager.default.copyItem(at: u, to: Tidy.free(t.appendingPathComponent(u.lastPathComponent))) }; src = t }
        let r = Shell.runSync("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc"] + (l.count == 1 ? ["--keepParent"] : []) + [src.path, out.path], timeout: 3600)
        guard r.ok else { throw FeatureError("Could not compress: \(CareText.firstLine(r.stderr))") }
        return out
    }
    static func setLocked(_ u: URL, _ on: Bool) throws { try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: u.path) }
    static func isLocked(_ u: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: u.path)[.immutable] as? Bool) ?? false }
    static func newFile(in d: URL, name: String = "untitled.txt") throws -> URL { let u = Tidy.free(d.appendingPathComponent(validName(name) ?? "untitled.txt")); try Data().write(to: u, options: .withoutOverwriting); return u }
    /// A plain file name: not empty, not hidden, no folders, not too long.
    static func validName(_ s: String) -> String? {
        let n = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty || n.hasPrefix(".") || n.contains("/") || n.contains(":") || n.utf8.count > 255 ? nil : n
    }
}
struct RenameRule: Equatable, Sendable { var find = "", replace = "", prefix = "", suffix = "", number = false, start = 1, digits = 2
    /// New names in order. The extension is kept.
    func apply(_ names: [String]) -> [String] { names.enumerated().map { i, n in
        let e = (n as NSString).pathExtension; var b = e.isEmpty ? n : (n as NSString).deletingPathExtension
        if !find.isEmpty { b = b.replacingOccurrences(of: find, with: replace) }
        b = prefix + b + suffix + (number ? " " + String(format: "%0\(max(1, min(8, digits)))d", start + i) : "")
        return (e.isEmpty ? b : b + "." + e).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") } }
}
enum BatchRename {
    static func problem(_ files: [URL], _ names: [String]) -> String? {
        if names.contains(where: { ($0 as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces).isEmpty || $0.hasPrefix(".") || $0.utf8.count > 255 }) { return "A name would be empty, hidden or too long." }
        let to = zip(files, names).map { $0.deletingLastPathComponent().appendingPathComponent($1).path.lowercased() }
        if Set(to).count != to.count { return "Two files would get the same name." }
        let mine = Set(files.map { $0.path.lowercased() })
        if let c = zip(files, names).map({ $0.deletingLastPathComponent().appendingPathComponent($1) }).first(where: { !mine.contains($0.path.lowercased()) && DiskScan.exists($0) }) { return "“\(c.lastPathComponent)” already exists." }
        return nil
    }
    /// Through temporary names, so that a → b, b → a works. Puts everything back when one step fails.
    static func perform(_ files: [URL], _ names: [String]) throws -> [TidyMove] {
        if let p = problem(files, names) { throw FeatureError(p) }
        let fm = FileManager.default, tag = UUID().uuidString; var mid: [(URL, URL)] = [], done: [(URL, URL)] = []
        do {
            for (i, f) in files.enumerated() where f.lastPathComponent != names[i] { let t = f.deletingLastPathComponent().appendingPathComponent(".\(tag)-\(i)"); try fm.moveItem(at: f, to: t); mid.append((f, t)) }
            let target = Dictionary(zip(files.map(\.path), names), uniquingKeysWith: { a, _ in a })
            for (f, t) in mid { let to = f.deletingLastPathComponent().appendingPathComponent(target[f.path] ?? f.lastPathComponent); try fm.moveItem(at: t, to: to); done.append((f, to)) }
        } catch {
            for (i, m) in mid.enumerated() { if i < done.count { try? fm.moveItem(at: done[i].1, to: m.1) } }
            for m in mid { try? fm.moveItem(at: m.1, to: m.0) }
            throw error
        }
        return done.map { TidyMove(from: $0.0.path, to: $0.1.path) }
    }
}
@MainActor final class FinderServices: Feature {
    @Setting("finder-services.terminal") var terminal = "/System/Applications/Utilities/Terminal.app"
    @Setting("finder-services.pixels") var pixels = 1600.0
    @Setting("finder-services.jpeg-quality") var quality = 0.9
    @Setting("finder-services.path-style") var pathStyle: PathStyle = .full
    @Setting("finder-services.checksum") var checksum: ChecksumKind = .sha256
    @Setting("finder-services.new-file-name") var newFileName = "untitled.txt"
    @Setting("finder-services.reveal") var reveal = false
    @Published var files: [URL] = []
    @Published var rule = RenameRule()
    @Published var message: String?
    @Published private(set) var last: [TidyMove] = []
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "finder-services", title: "Finder Actions", summary: "Actions for the files selected in Finder: copy path, checksum, convert and resize images, zip, lock, rename many, new file, open in Terminal.", icon: "cursorarrow.click.2", category: .system, risk: .caution, keywords: ["copy path", "rename", "heic", "zip", "sha256", "terminal"], limitations: "macOS asks once whether this app may control Finder. Results are new files; originals stay as they are, except when renaming or locking.")) }
    override func stop() { window.close(); files = [] }
    private static let script = "tell application \"Finder\"\nset out to \"\"\nrepeat with f in (get selection as alias list)\nset out to out & POSIX path of f & linefeed\nend repeat\nreturn out\nend tell"
    private static let folderScript = "tell application \"Finder\" to return POSIX path of (insertion location as alias)"
    static func parse(_ s: String) -> [URL] { s.split(separator: "\n").map { URL(fileURLWithPath: $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : String($0)) } }
    private func selection(_ go: @escaping @MainActor ([URL]) async -> Void) { Task {
        let r = await Shell.appleScript(Self.script); guard r.ok else { Toast.show("Finder did not answer. Allow Automation for this app in Privacy & Security.", icon: "exclamationmark.triangle"); return }
        let l = Self.parse(r.stdout); guard !l.isEmpty else { Toast.show("Select files in Finder first", icon: "exclamationmark.triangle"); return }; await go(l) } }
    /// `work` returns the file it made, if any; those are shown in Finder when the user asked for it.
    private func each(_ done: String, _ work: @escaping @Sendable (URL) throws -> URL?) { selection { [weak self] l in
        let r = await Task.detached { l.map { u -> Result<URL?, Error> in Result { try work(u) } } }.value
        let e = r.compactMap { if case .failure(let x) = $0 { return x.localizedDescription }; return nil }, made = r.compactMap { try? $0.get() }
        if self?.reveal == true, !made.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(made) }
        Toast.show(e.isEmpty ? "\(done): \(l.count) file\(l.count == 1 ? "" : "s")" : e[0] + (e.count > 1 ? " (and \(e.count - 1) more)" : ""), icon: e.isEmpty ? "checkmark.circle" : "exclamationmark.triangle") } }
    private func copy(_ s: String, _ note: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string); Toast.show(note, icon: "doc.on.clipboard") }
    private func folder(_ go: @escaping @MainActor (URL) -> Void) { Task { let r = await Shell.appleScript(Self.folderScript); if r.ok, let u = Self.parse(r.stdout).first { go(u) } else { Toast.show("Finder did not answer. Allow Automation for this app in Privacy & Security.", icon: "exclamationmark.triangle") } } }
    func rename() { let f = files, n = rule.apply(f.map(\.lastPathComponent)); do { last = try BatchRename.perform(f, n); files = zip(f, n).map { $0.deletingLastPathComponent().appendingPathComponent($1) }; rule = RenameRule(); message = "Renamed \(last.count) files." } catch { message = error.localizedDescription } }
    func undoRename() { do { _ = try BatchRename.perform(last.map { URL(fileURLWithPath: $0.to) }, last.map { ($0.from as NSString).lastPathComponent }); let m = Dictionary(last.map { ($0.to, $0.from) }, uniquingKeysWith: { a, _ in a }); files = files.map { URL(fileURLWithPath: m[$0.path] ?? $0.path) }; last = []; message = "Old names are back." } catch { message = error.localizedDescription } }
    override var commands: [QoLCommand] {
        func c(_ id: String, _ t: String, _ i: String, _ s: String = "Files selected in Finder", _ run: @escaping @MainActor (FinderServices) -> Void) -> QoLCommand { QoLCommand(id: "finder-services." + id, title: t, subtitle: s, icon: i, keywords: ["finder", "selection"]) { [weak self] in if let self { run(self) } } }
        return [
            c("copy-path", "Copy Path", "link") { f in let s = f.pathStyle; f.selection { f.copy(s.text($0), "Path copied") } },
            c("hash", "Copy \(checksum.rawValue) Checksum", "number") { f in let k = f.checksum; f.selection { l in let h = await Task.detached { l.compactMap { u in k.hash(u.path).map { l.count == 1 ? $0 : "\($0)  \(u.lastPathComponent)" } } }.value; h.isEmpty ? Toast.show("Choose files, not folders", icon: "exclamationmark.triangle") : f.copy(h.joined(separator: "\n"), "\(k.rawValue) checksum copied") } },
            c("to-png", "Convert Images to PNG", "photo") { $0.each("Converted") { try FileActions.convert($0, to: .png) } },
            c("to-jpg", "Convert Images to JPEG", "photo") { f in let q = f.quality; f.each("Converted") { try FileActions.convert($0, to: .jpeg, quality: q) } },
            c("resize", "Resize Images", "arrow.down.right.and.arrow.up.left") { f in let p = Int(f.pixels), q = f.quality; f.each("Resized") { try FileActions.resize($0, maxPixels: p, quality: q) } },
            c("zip", "Compress to ZIP", "doc.zipper") { f in f.selection { l in let r = await Task.detached { Result { try FileActions.zip(l) } }.value; switch r { case .success(let u): Toast.show("Created \(u.lastPathComponent)", icon: "doc.zipper"); if f.reveal { NSWorkspace.shared.activateFileViewerSelecting([u]) }; case .failure(let e): Toast.show(e.localizedDescription, icon: "exclamationmark.triangle") } } },
            c("lock", "Lock or Unlock Files", "lock") { $0.each("Changed lock") { try FileActions.setLocked($0, !FileActions.isLocked($0)); return nil } },
            c("rename", "Rename Files…", "character.cursor.ibeam") { f in f.selection { l in f.files = l; f.message = nil; f.window.show("Rename Files") { RenameView(f: f) } } },
            c("new-file", "New Text File Here", "doc.badge.plus", "In the front Finder window") { f in let n = f.newFileName; f.folder { d in do { let u = try FileActions.newFile(in: d, name: n); NSWorkspace.shared.activateFileViewerSelecting([u]) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } } },
            c("terminal", "Open Terminal Here", "terminal", "In the front Finder window") { f in f.folder { NSWorkspace.shared.open([$0], withApplicationAt: URL(fileURLWithPath: f.terminal), configuration: .init()) { _, e in if let e { Task { @MainActor in Toast.show(e.localizedDescription, icon: "exclamationmark.triangle") } } } } },
        ]
    }
    override var settingsView: AnyView? { AnyView(FinderServicesView(f: self).careControls()) }
}
struct FinderServicesView: View {
    @ObservedObject var f: FinderServices
    var body: some View {
        SettingsGroup("Actions", footer: "Start them from the launcher, Finder's Services menu or a keyboard shortcut.") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(f.commands) { c in HStack(spacing: 8) { IconTile(c.icon, color: .blue, size: 22); Text(c.title).lineLimit(1) } }
            }
        }
        SettingsGroup("Images", footer: "Converted and resized images are new files next to the originals.") {
            SliderRow("Longest side after resizing", value: $f.pixels, in: 200...5000) { "\(Int($0)) px" }
            SliderRow("JPEG and HEIC quality", value: Binding(get: { f.quality }, set: { f.quality = ($0 * 20).rounded() / 20 }), in: 0.3...1) { "\(Int(($0 * 100).rounded()))%" }
            SettingsRow("Show results in Finder", detail: "Selects the new files after converting, resizing or compressing.") { Toggle("Show results in Finder", isOn: $f.reveal).toggleStyle(.switch) }
        }
        SettingsGroup("Copying", footer: "SHA-1 and MD5 are for comparing with checksums others publish; they are not secure.") {
            SettingsRow("Copy Path gives", detail: f.pathStyle.text([URL(fileURLWithPath: NSHomeDirectory() + "/Documents/My File.txt")])) { Picker("Copy Path gives", selection: $f.pathStyle) { ForEach(PathStyle.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
            SettingsRow("Checksum") { GlassTabs(selection: $f.checksum, items: ChecksumKind.allCases.map { ($0, $0.rawValue, nil) }) }
        }
        SettingsGroup("Finder window") {
            SettingsRow("New file name", detail: FileActions.validName(f.newFileName) == nil ? "Not a usable name: “untitled.txt” is used." : "A number is added when the name is taken.") { TextField("New file name", text: $f.newFileName).textFieldStyle(.roundedBorder).frame(width: 160) }
            SettingsRow("Terminal app") { Button(((f.terminal as NSString).lastPathComponent as NSString).deletingPathExtension, systemImage: "terminal") { if let u = pickApplication() { f.terminal = u.path } } }
        }
    }
}
struct RenameView: View {
    @ObservedObject var f: FinderServices
    var body: some View {
        let old = f.files.map(\.lastPathComponent), new = f.rule.apply(old), p = BatchRename.problem(f.files, new)
        SettingsGroup("New names") {
            HStack { TextField("Find", text: $f.rule.find); TextField("Replace with", text: $f.rule.replace) }
            HStack { TextField("Add before", text: $f.rule.prefix); TextField("Add after", text: $f.rule.suffix) }
            HStack { Toggle("Number them", isOn: $f.rule.number); if f.rule.number { ValueStepper("from \(f.rule.start)", value: $f.rule.start, in: 0...99_999).fixedSize(); ValueStepper("\(f.rule.digits) digits", value: $f.rule.digits, in: 1...8).fixedSize() } }
        }.textFieldStyle(.roundedBorder)
        SettingsGroup("Preview") {
            ScrollView { LazyVStack(alignment: .leading, spacing: 4) { ForEach(Array(zip(old, new).enumerated()), id: \.offset) { _, n in HStack { Text(n.0).lineLimit(1).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading); Image(systemName: "arrow.right").foregroundStyle(.secondary); Text(n.1).lineLimit(1).bold(n.0 != n.1).contentTransition(.interpolate).frame(maxWidth: .infinity, alignment: .leading) } } } }.frame(height: 220)
            if let p { StatusStrip(p, symbol: "exclamationmark.triangle.fill", color: .orange) }
            if let m = f.message { StatusStrip(m, symbol: "checkmark.circle.fill", color: .green).bounceOnAppear() }
            HStack {
                Button("Undo", systemImage: "arrow.uturn.backward") { f.undoRename() }.disabled(f.last.isEmpty); Spacer()
                Button { f.rename() } label: { Label { Text("Rename \(zip(old, new).filter { $0 != $1 }.count) Files").monospacedDigit().numericTransition() } icon: { Image(systemName: "pencil") } }.primaryAction().disabled(p != nil || old == new)
            }
        }
        .springAnimation(value: p)
        .springAnimation(value: f.message)
        .springAnimation(value: new)
    }
}

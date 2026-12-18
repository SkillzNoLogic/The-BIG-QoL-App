import AppKit
import QoLCore

/// Decides whether a freshly mounted disk image deserves an "Install …?" prompt.
enum InstallOffer {
    /// An empty file with this name in the image's folder, or any folder above it, turns the prompt off for images there.
    static let marker = ".bigqol-no-install"
    /// Folders macOS and installers use for scratch files. Images there were mounted by software, not opened by the user.
    static let tempRoots: [String] = {
        var r = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp", "/var/folders", "/private/var/folders"]
        let t = URL(fileURLWithPath: NSTemporaryDirectory())
        r += [t.standardizedFileURL.path, t.resolvingSymlinksInPath().path]
        return r.map { $0.hasSuffix("/") && $0.count > 1 ? String($0.dropLast()) : $0 }
    }()

    static func isTemporary(_ imagePath: String, roots: [String] = tempRoots) -> Bool {
        let p = URL(fileURLWithPath: imagePath).standardizedFileURL.path
        return roots.contains { p == $0 || p.hasPrefix($0 + "/") }
    }
    /// Mounted with `-nobrowse`, outside /Volumes, or inside a hidden folder: something mounted it for its own use.
    static func isHidden(mount: String, browsable: Bool?) -> Bool {
        if browsable == false { return true }
        let p = URL(fileURLWithPath: mount).standardizedFileURL.path
        guard p.hasPrefix("/Volumes/") else { return true }
        return p.split(separator: "/").contains { $0.hasPrefix(".") }
    }
    /// The nearest folder at or above the image's folder that holds the marker file, or nil.
    static func markerFolder(for imagePath: String, isFile: (String) -> Bool = InstallOffer.isFile) -> String? {
        var dir = URL(fileURLWithPath: imagePath).standardizedFileURL.deletingLastPathComponent()
        while true {
            if isFile(dir.appendingPathComponent(marker).path) { return dir.path }
            let up = dir.deletingLastPathComponent()
            if up.path == dir.path || dir.path == "/" { return nil }
            dir = up
        }
    }
    static func isFile(_ p: String) -> Bool { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: p, isDirectory: &d) && !d.boolValue }

    /// All checks in one place. `browsable` maps mount points to their Finder visibility (nil when unknown).
    static func shouldOffer(_ image: DiskImage, browsable: [String: Bool], roots: [String] = tempRoots, isFile: (String) -> Bool = InstallOffer.isFile) -> Bool {
        guard !image.mounts.isEmpty, !isTemporary(image.path, roots: roots) else { return false }
        guard image.mounts.allSatisfy({ !isHidden(mount: $0, browsable: browsable[$0]) }) else { return false }
        return markerFolder(for: image.path, isFile: isFile) == nil
    }
    /// Reads Finder visibility of each mount point. Touches the file system: call off the main thread.
    static func browsable(_ mounts: [String]) -> [String: Bool] {
        Dictionary(mounts.compactMap { m in (try? URL(fileURLWithPath: m).resourceValues(forKeys: [.volumeIsBrowsableKey]).volumeIsBrowsable).map { (m, $0) } }, uniquingKeysWith: { a, _ in a })
    }
    /// The one app to offer. Several different apps on one image are not guessed between.
    static func single(_ apps: [AppIdentity]) -> AppIdentity? {
        let ids = Set(apps.map { $0.bundleID.lowercased() })
        return ids.count == 1 ? apps.first : nil
    }
    /// Starting state of the "move the image to the Trash" box. Images outside Downloads are never ticked for the user.
    static func trashTicked(_ imagePath: String, downloads: URL, preferred: Bool) -> Bool {
        let p = URL(fileURLWithPath: imagePath).standardizedFileURL.path, d = downloads.standardizedFileURL.path
        return preferred && p.hasPrefix(d + "/")
    }
}

/// Copies an app into a folder. The old copy goes to the Trash only after the new one is completely in place next to it.
enum AppInstaller {
    /// Call off the main thread. Returns the installed app or a message for the user.
    static func install(_ app: URL, into folder: URL, trash: Trasher) -> Result<URL, InstallError> {
        let dest = folder.appendingPathComponent(app.lastPathComponent)
        // Hidden and without the .app extension, so app watchers ignore the half-copied bundle.
        let staging = folder.appendingPathComponent(".\(app.lastPathComponent).bigqol-\(UUID().uuidString.prefix(8))")
        let fm = FileManager.default
        func discardStaging() { if fm.fileExists(atPath: staging.path) { _ = trash([staging]) } }
        let c = Shell.runSync("/usr/bin/ditto", [app.path, staging.path], timeout: 1800)
        guard c.ok else { discardStaging(); return .failure(InstallError(message: "Could not copy \(app.lastPathComponent): " + Self.reason(c.stderr))) }
        if fm.fileExists(atPath: dest.path) {
            let o = trash([dest])
            if let f = o.failed.first { discardStaging(); return .failure(InstallError(message: "The copy already in \(folder.path) could not be moved to the Trash (\(f.1)), so nothing was changed.")) }
        }
        do { try fm.moveItem(at: staging, to: dest) } catch {
            discardStaging(); return .failure(InstallError(message: "Could not finish installing \(app.lastPathComponent): \(error.localizedDescription). Any previous copy is in the Trash."))
        }
        return .success(dest)
    }
    struct InstallError: Error, Equatable { let message: String }
    static func reason(_ stderr: String) -> String {
        let s = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "unknown error" : s.contains("Permission denied") ? "this account cannot write to that folder" : s
    }
}

/// The install question, with a box for moving the image to the Trash afterwards.
@MainActor enum InstallPrompt {
    struct Answer: Equatable { let trashImage: Bool }
    static func ask(app: AppIdentity, imageName: String, canTrash: Bool, ticked: Bool, inDownloads: Bool) -> Answer? {
        guard !Settings.isTesting else { return nil }
        let a = NSAlert(); a.alertStyle = .informational
        a.messageText = "Install \(app.name)?"
        a.informativeText = "Copies \(app.name)\(app.version.isEmpty ? "" : " " + app.version) from “\(imageName)” to the Applications folder, then ejects the disk image."
        a.addButton(withTitle: "Install"); a.addButton(withTitle: "Not Now")
        if canTrash {
            a.showsSuppressionButton = true
            a.suppressionButton?.title = "Then move “\(imageName)” to the Trash" + (inDownloads ? "" : " (it is not in Downloads)")
            a.suppressionButton?.state = ticked ? .on : .off
        }
        NSApp.activate()
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        return Answer(trashImage: canTrash && a.suppressionButton?.state == .on)
    }
}

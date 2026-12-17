import SwiftUI
import QoLCore

struct DiskImage: Equatable, Sendable { let path: String; let device: String; let mounts: [String] }

enum DiskImages {
    /// Parses `hdiutil info -plist`.
    static func parse(_ data: Data) -> [DiskImage] {
        guard let p = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any], let images = p["images"] as? [[String: Any]] else { return [] }
        return images.compactMap { i in
            guard let path = i["image-path"] as? String, let e = i["system-entities"] as? [[String: Any]] else { return nil }
            let devices = e.compactMap { $0["dev-entry"] as? String }.sorted { $0.count < $1.count }
            let mounts = e.compactMap { $0["mount-point"] as? String }
            guard let d = devices.first, !mounts.isEmpty else { return nil }
            return DiskImage(path: path, device: d, mounts: mounts)
        }
    }
    static func mounted() -> [DiskImage] { parse(Data(Shell.runSync("/usr/bin/hdiutil", ["info", "-plist"], timeout: 20).stdout.utf8)) }
    static func contents(_ i: DiskImage) -> [AppIdentity] { i.mounts.flatMap { AppInventory.apps(in: [URL(fileURLWithPath: $0)]).compactMap(AppInventory.basics) } }

    struct Match: Equatable { let image: DiskImage; let onlyApp: Bool }
    /// The image holding the same app in the same version. nil when none, or when two images qualify.
    static func source(of app: AppIdentity, images: [(DiskImage, [AppIdentity])]) -> Match? {
        let m = images.filter { $0.1.contains { $0.bundleID.lowercased() == app.bundleID.lowercased() && $0.version == app.version } }
        guard m.count == 1, let f = m.first else { return nil }
        return Match(image: f.0, onlyApp: Set(f.1.map(\.bundleID)).count == 1)
    }
    /// Only images the user downloaded are ever trashed.
    static func mayTrash(_ path: String, folders: [URL]) -> Bool {
        let u = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard ["dmg", "iso"].contains(u.pathExtension.lowercased()), DiskScan.exists(u) else { return false }
        return folders.contains { u.path.hasPrefix($0.resolvingSymlinksInPath().path + "/") }
    }
    /// First-level app folders named in a `zipinfo -1` listing.
    static func zipApps(_ listing: String) -> Set<String> {
        Set(listing.split(separator: "\n").compactMap { l in
            let c = l.split(separator: "/"); guard let f = c.first, f.hasSuffix(".app") else { return nil }; return String(f)
        })
    }
    /// True when `pkgutil --payload-files` shows that the package installs this app.
    static func pkgInstalls(_ listing: String, app: String) -> Bool {
        listing.split(separator: "\n").contains { l in let c = l.split(separator: "/").filter { $0 != "." }; return c.first.map(String.init) == app || (c.count > 1 && c[0] == "Applications" && c[1] == app) }
    }
    static func archives(for app: URL, folders: [URL]) -> [URL] {
        folders.flatMap(DiskScan.children).filter { u in
            switch u.pathExtension.lowercased() {
            case "zip": zipApps(Shell.runSync("/usr/bin/zipinfo", ["-1", u.path], timeout: 20).stdout) == [app.lastPathComponent]
            case "pkg": pkgInstalls(Shell.runSync("/usr/sbin/pkgutil", ["--payload-files", u.path], timeout: 30).stdout, app: app.lastPathComponent)
            default: false
            }
        }
    }
}

/// New or updated apps between two looks at the Applications folder.
struct AppArrivals {
    private var known: [String: String]
    init(_ apps: [AppIdentity]) { known = Dictionary(apps.map { ($0.path, $0.bundleID + $0.version) }, uniquingKeysWith: { a, _ in a }) }
    mutating func update(_ apps: [AppIdentity]) -> [AppIdentity] {
        let new = apps.filter { known[$0.path] != $0.bundleID + $0.version }
        known = Dictionary(apps.map { ($0.path, $0.bundleID + $0.version) }, uniquingKeysWith: { a, _ in a })
        return new
    }
}

@MainActor final class DmgCleaner: Feature {
    @Setting("dmg-cleaner.automatic") var automatic = false
    @Setting("dmg-cleaner.archives") var archives = false
    @Published private(set) var log: [String] = []
    private var watcher: FolderWatcher?, arrivals: AppArrivals?, task: Task<Void, Never>?, mountObserver: NSObjectProtocol?
    /// Contents of images seen while running, so that an image ejected before we look is still recognised.
    private var seen: [String: (DiskImage, [AppIdentity])] = [:]
    private let folders = [FileManager.SearchPathDirectory.downloadsDirectory, .desktopDirectory].flatMap { FileManager.default.urls(for: $0, in: .userDomainMask) }

    init() {
        super.init(FeatureInfo(id: "dmg-cleaner", title: "Installer Cleanup", summary: "After you copy an app to Applications, ejects the disk image it came from and moves the .dmg to the Trash.",
            icon: "opticaldiscdrive", category: .cleanup, risk: .caution, keywords: ["dmg", "disk image", "installer", "eject"],
            limitations: "Only images in Downloads and on the Desktop are removed, and only when they hold the same app in the same version. An image that is still in use is left mounted."))
    }
    override func start() throws {
        guard !Settings.isTesting else { return }
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.remember() }
        }
        task = Task { [weak self] in
            let apps = await Task.detached(priority: .utility) { AppInventory.apps().compactMap(AppInventory.basics) }.value
            guard !Task.isCancelled, let self else { return }
            self.arrivals = AppArrivals(apps)
            self.watcher = FolderWatcher(AppInventory.folders.map(\.path)) { [weak self] _ in self?.changed() }
        }
        remember()
    }
    override func stop() {
        watcher?.stop(); watcher = nil; task?.cancel(); task = nil; arrivals = nil; seen = [:]
        if let o = mountObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }; mountObserver = nil
    }
    private func remember() {
        Task { [weak self] in
            let l = await Task.detached(priority: .utility) { DiskImages.mounted().map { ($0, DiskImages.contents($0)) } }.value
            guard let self, self.arrivals != nil || self.task != nil else { return }
            for i in l { self.seen[i.0.path] = i }
        }
    }
    private func changed() {
        task?.cancel()
        // Every further change restarts this wait, so a copy in progress is never cut short.
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4)); guard !Task.isCancelled else { return }
            let apps = await Task.detached(priority: .utility) { AppInventory.apps().compactMap(AppInventory.basics) }.value
            guard !Task.isCancelled, let self, var a = self.arrivals else { return }
            let new = a.update(apps); self.arrivals = a
            for n in new { await self.handle(n) }
        }
    }
    private func handle(_ app: AppIdentity) async {
        let now = await Task.detached { DiskImages.mounted().map { ($0, DiskImages.contents($0)) } }.value
        var all = seen; for i in now { all[i.0.path] = i }
        if let m = DiskImages.source(of: app, images: Array(all.values)) {
            let name = (m.image.path as NSString).lastPathComponent, trash = DiskImages.mayTrash(m.image.path, folders: folders)
            let mounted = now.contains { $0.0.path == m.image.path }
            guard trash || mounted else { return }
            // An image with several apps may still be needed: ask even in automatic mode.
            if !(automatic && m.onlyApp) {
                guard confirm("\(app.name) is installed. Clean up its disk image?", "“\(name)” will be ejected" + (trash ? " and moved to the Trash." : ". The file is not in Downloads or on the Desktop, so it stays where it is.")
                    + (m.onlyApp ? "" : "\n\nThe image also contains other apps."), button: trash ? "Eject and Move to Trash" : "Eject", destructive: false) else { return }
            }
            if mounted {
                // Never forced: a busy image means something is still being copied or running from it.
                let dev = m.image.device
                var r = await Shell.run("/usr/bin/hdiutil", ["detach", dev], timeout: 60)
                if !r.ok { try? await Task.sleep(for: .seconds(5)); r = await Shell.run("/usr/bin/hdiutil", ["detach", dev], timeout: 60) }
                guard r.ok else { note("“\(name)” is still in use and was left alone.", "exclamationmark.triangle"); return }
            }
            seen[m.image.path] = nil
            guard trash else { note("Ejected “\(name)”.", "eject"); return }
            let url = URL(fileURLWithPath: m.image.path), size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let o = await Task.detached { SafeFiles.trash([url]) }.value
            if let e = o.failed.first { note("Could not remove “\(name)”: \(e.1)", "exclamationmark.triangle") } else { note("Moved “\(name)” (\(size.fileSize)) to the Trash.", "trash") }
        } else if archives {
            let f = folders, url = app.url
            let l = await Task.detached(priority: .utility) { DiskImages.archives(for: url, folders: f) }.value
            guard !l.isEmpty, confirm("\(app.name) is installed. Remove its installer?", l.map(\.path).joined(separator: "\n") + "\n\nMoved to the Trash, where you can get it back.", button: "Move to Trash") else { return }
            let o = await Task.detached { SafeFiles.trash(l) }.value
            note(o.failed.isEmpty ? "Moved \(o.removed.count) installer file(s) to the Trash." : "Could not remove \(o.failed[0].0.lastPathComponent): \(o.failed[0].1)", "trash")
        }
    }
    private func note(_ s: String, _ icon: String) { Toast.show(s, icon: icon); log.insert(s, at: 0); if log.count > 20 { log.removeLast() } }
    override var settingsView: AnyView? { AnyView(DmgView(f: self)) }
}

struct DmgView: View {
    @ObservedObject var f: DmgCleaner
    var body: some View {
        SettingsGroup("After an app is installed") {
            SettingsRow("When the disk image is found", detail: "Automatic still asks when an image holds more than one app.") {
                Picker("When the disk image is found", selection: $f.automatic) { Text("Ask me").tag(false); Text("Clean up automatically").tag(true) }.fixedSize()
            }
            SettingsRow("Also look for .zip and .pkg installers", detail: "Checks their contents for the app. Always asks.") { Toggle("Also look for .zip and .pkg installers", isOn: $f.archives).toggleStyle(.switch) }
        }
        SettingsGroup("Recent") {
            if f.log.isEmpty { Text("Nothing cleaned up yet.").foregroundStyle(.secondary) }
            ForEach(Array(f.log.enumerated()), id: \.offset) { Text($1).font(.callout) }
        }
    }
}

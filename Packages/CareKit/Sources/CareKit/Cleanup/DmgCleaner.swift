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
    @Setting("dmg-cleaner.offer-install") var offerInstall = true
    @Setting("dmg-cleaner.install-trash") var installTrash = true
    static let defaultFolders = [FileManager.SearchPathDirectory.downloadsDirectory, .desktopDirectory].flatMap { FileManager.default.urls(for: $0, in: .userDomainMask) }.map(\.path)
    /// Only images inside these folders are ever moved to the Trash.
    @Setting("dmg-cleaner.folders") var folders: [String] = DmgCleaner.defaultFolders
    /// Off: images are only ejected, never moved to the Trash.
    @Setting("dmg-cleaner.trash") var trashImages = true
    /// Bundle ids whose images and installers are left alone.
    @Setting("dmg-cleaner.ignored") var ignored: [String] = []
    @Setting("dmg-cleaner.notify") var notify = true
    @Setting("dmg-cleaner.log-length") var logLength = 20.0
    @Published private(set) var log: [String] = []
    private var watcher: FolderWatcher?, arrivals: AppArrivals?, task: Task<Void, Never>?, mountObserver: NSObjectProtocol?
    /// Contents of images seen while running, so that an image ejected before we look is still recognised.
    private var seen: [String: (DiskImage, [AppIdentity])] = [:]
    /// Images mounted now that were already there or already asked about. Pruned on every look, so a remount asks again.
    private var offered = Set<String>(), primed = false
    /// Apps this feature is copying into Applications: the arrival watcher leaves them alone.
    private var installing = Set<String>()
    private let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")
    private var folderURLs: [URL] { folders.map { URL(fileURLWithPath: PathRules.expand($0)) } }
    static func isIgnored(_ id: String, _ list: [String]) -> Bool { list.contains { $0.caseInsensitiveCompare(id) == .orderedSame } }

    init() {
        super.init(FeatureInfo(id: "dmg-cleaner", title: "Installer Cleanup", summary: "Offers to install the app from a disk image you open. After an app is in Applications, ejects the image it came from and moves the .dmg to the Trash.",
            icon: "opticaldiscdrive", category: .cleanup, risk: .caution, keywords: ["dmg", "disk image", "installer", "eject"],
            limitations: "Only images in the folders you choose (Downloads and the Desktop unless you change them) are moved to the Trash, and only when they hold the same app in the same version. An image that is still in use is left mounted. The install offer skips images that software mounted out of sight or from temporary folders, images with more than one app, and folders holding a file named \(InstallOffer.marker). Installing needs write access to /Applications; this app does not ask for an administrator password."))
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
        watcher?.stop(); watcher = nil; task?.cancel(); task = nil; arrivals = nil; seen = [:]; offered = []; primed = false; installing = []
        if let o = mountObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }; mountObserver = nil
    }
    private func remember() {
        Task { [weak self] in
            let l = await Task.detached(priority: .utility) { DiskImages.mounted().map { ($0, DiskImages.contents($0)) } }.value
            guard let self, self.arrivals != nil || self.task != nil else { return }
            for i in l { self.seen[i.0.path] = i }
            let current = Set(l.map(\.0.path)), fresh = self.primed ? l.filter { !self.offered.contains($0.0.path) } : []
            self.offered = self.offered.intersection(current).union(current); self.primed = true
            for i in fresh where self.offerInstall { await self.offer(i.0, i.1) }
        }
    }
    /// Asks to install the app from a newly mounted image, then ejects it and, if ticked, moves the image to the Trash.
    private func offer(_ image: DiskImage, _ apps: [AppIdentity]) async {
        guard let app = InstallOffer.single(apps), !Self.isIgnored(app.bundleID, ignored) else { return }
        let allowTrash = trashImages
        let dest = URL(fileURLWithPath: "/Applications").appendingPathComponent(app.url.lastPathComponent)
        let (ok, existing, canTrash) = await Task.detached(priority: .utility) { () -> (Bool, AppIdentity??, Bool) in
            let ok = InstallOffer.shouldOffer(image, browsable: InstallOffer.browsable(image.mounts))
            let e: AppIdentity?? = FileManager.default.fileExists(atPath: dest.path) ? .some(AppInventory.basics(dest)) : .none
            let u = URL(fileURLWithPath: image.path)
            return (ok, e, allowTrash && ["dmg", "iso", "img", "sparseimage"].contains(u.pathExtension.lowercased()) && DiskScan.exists(u) && SafeFiles.refusal(for: u) == nil)
        }.value
        guard ok, isRunning, offerInstall else { return }
        // Same app, same version already installed: nothing to offer. The normal clean-up still applies.
        if case .some(.some(let e)) = existing, e.bundleID.lowercased() == app.bundleID.lowercased(), e.version == app.version { return }
        let name = (image.path as NSString).lastPathComponent, inDownloads = InstallOffer.trashTicked(image.path, downloads: downloads, preferred: true)
        guard let answer = InstallPrompt.ask(app: app, imageName: name, canTrash: canTrash, ticked: InstallOffer.trashTicked(image.path, downloads: downloads, preferred: installTrash), inDownloads: inDownloads) else { return }
        if let e = existing {
            let what = e.map { "\($0.name)\($0.version.isEmpty ? "" : " " + $0.version)" } ?? dest.lastPathComponent
            guard confirm("Replace \(what)?", "\(dest.path) will be moved to the Trash, where you can get it back, and replaced with \(app.name)\(app.version.isEmpty ? "" : " " + app.version) from “\(name)”.", button: "Move to Trash and Replace") else { return }
        }
        guard isRunning else { return }
        installing.insert(dest.path)
        let src = app.url, r = await Task.detached(priority: .userInitiated) { AppInstaller.install(src, into: dest.deletingLastPathComponent(), trash: { SafeFiles.trash($0) }) }.value
        Task { [weak self] in try? await Task.sleep(for: .seconds(60)); self?.installing.remove(dest.path) }
        switch r {
        case .failure(let e): note(e.message, "exclamationmark.triangle"); return
        case .success: note("Installed \(app.name) in Applications.", "checkmark.circle")
        }
        let ejected = await eject(image)
        guard answer.trashImage else { return }
        guard ejected else { note("“\(name)” is still mounted, so it was not moved to the Trash.", "exclamationmark.triangle"); return }
        await trashImage(URL(fileURLWithPath: image.path))
    }
    /// Never forced: a busy image means something is still being copied or running from it. True when it is no longer mounted.
    private func eject(_ image: DiskImage) async -> Bool {
        let name = (image.path as NSString).lastPathComponent, dev = image.device
        var r = await Shell.run("/usr/bin/hdiutil", ["detach", dev], timeout: 60)
        if !r.ok { try? await Task.sleep(for: .seconds(5)); r = await Shell.run("/usr/bin/hdiutil", ["detach", dev], timeout: 60) }
        guard r.ok else { note("“\(name)” is still in use and was left alone.", "exclamationmark.triangle"); return false }
        seen[image.path] = nil; offered.remove(image.path)
        return true
    }
    private func trashImage(_ url: URL) async {
        let name = url.lastPathComponent
        let (o, size) = await Task.detached { () -> (SafeFiles.Outcome, Int64) in let s = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0; return (SafeFiles.trash([url]), s) }.value
        if let e = o.failed.first { note("Could not remove “\(name)”: \(e.1)", "exclamationmark.triangle") } else { note("Moved “\(name)” (\(size.fileSize)) to the Trash.", "trash") }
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
        guard !installing.contains(app.path), !Self.isIgnored(app.bundleID, ignored) else { return }
        let now = await Task.detached { DiskImages.mounted().map { ($0, DiskImages.contents($0)) } }.value
        var all = seen; for i in now { all[i.0.path] = i }
        if let m = DiskImages.source(of: app, images: Array(all.values)) {
            let name = (m.image.path as NSString).lastPathComponent, trash = trashImages && DiskImages.mayTrash(m.image.path, folders: folderURLs)
            let mounted = now.contains { $0.0.path == m.image.path }
            guard trash || mounted else { return }
            // An image with several apps may still be needed: ask even in automatic mode.
            if !(automatic && m.onlyApp) {
                guard confirm("\(app.name) is installed. Clean up its disk image?", "“\(name)” will be ejected" + (trash ? " and moved to the Trash." : trashImages ? ". The file is not in a folder you chose for clean-up, so it stays where it is." : ". The file stays where it is.")
                    + (m.onlyApp ? "" : "\n\nThe image also contains other apps."), button: trash ? "Eject and Move to Trash" : "Eject", destructive: false) else { return }
            }
            if mounted { guard await eject(m.image) else { return } }
            seen[m.image.path] = nil
            guard trash else { note("Ejected “\(name)”.", "eject"); return }
            await trashImage(URL(fileURLWithPath: m.image.path))
        } else if archives, trashImages {
            let f = folderURLs, url = app.url
            let l = await Task.detached(priority: .utility) { DiskImages.archives(for: url, folders: f) }.value
            guard !l.isEmpty, confirm("\(app.name) is installed. Remove its installer?", l.map(\.path).joined(separator: "\n") + "\n\nMoved to the Trash, where you can get it back.", button: "Move to Trash") else { return }
            let o = await Task.detached { SafeFiles.trash(l) }.value
            note(o.failed.isEmpty ? "Moved \(o.removed.count) installer file(s) to the Trash." : "Could not remove \(o.failed[0].0.lastPathComponent): \(o.failed[0].1)", "trash")
        }
    }
    private func note(_ s: String, _ icon: String) { if notify { Toast.show(s, icon: icon) }; log.insert(s, at: 0); if log.count > Int(logLength) { log.removeLast(log.count - Int(logLength)) } }
    override var settingsView: AnyView? { AnyView(DmgView(f: self).careControls()) }
}

struct DmgView: View {
    @ObservedObject var f: DmgCleaner
    var body: some View {
        SettingsGroup("When you open a disk image", footer: "Skipped for images that software mounts out of sight, images in temporary folders, and images in a folder that holds a file named \(InstallOffer.marker) (it also covers the folders inside). Images outside Downloads are only moved to the Trash when you tick the box for that install.") {
            SettingsRow("Offer to install the app", detail: "Copies it to Applications, asks before replacing a copy that is already there, then ejects the image.") { Toggle("Offer to install the app", isOn: $f.offerInstall).toggleStyle(.switch) }
            SettingsRow("Tick “Move to the Trash” for images in Downloads", detail: "You can still untick it each time.") { Toggle("Tick “Move to the Trash” for images in Downloads", isOn: $f.installTrash).toggleStyle(.switch) }.disabled(!f.offerInstall)
        }
        SettingsGroup("After an app is installed") {
            SettingsRow("When the disk image is found", detail: "Automatic still asks when an image holds more than one app.") {
                GlassTabs(selection: $f.automatic, items: [(false, "Ask me", "questionmark.bubble"), (true, "Automatically", "wand.and.sparkles")])
            }
            SettingsRow("Also look for .zip and .pkg installers", detail: "Checks their contents for the app. Always asks.") { Toggle("Also look for .zip and .pkg installers", isOn: $f.archives).toggleStyle(.switch) }.disabled(!f.trashImages)
            SettingsRow("Move the disk image to the Trash", detail: "Off: images are only ejected and stay where they are.") { Toggle("Move the disk image to the Trash", isOn: $f.trashImages).toggleStyle(.switch) }
        }
        SettingsGroup("Folders to clean up", footer: "Only images and installers inside these folders are ever moved to the Trash. Images elsewhere are only ejected.") {
            ListEditor(items: $f.folders, placeholder: "Folder path", folders: true)
            HStack { Spacer(); Button("Reset to Downloads and Desktop", systemImage: "arrow.uturn.backward") { Motion.animate { f.folders = DmgCleaner.defaultFolders } }.disabled(f.folders == DmgCleaner.defaultFolders) }
        }
        SettingsGroup("Leave alone", footer: "Disk images and installers of these apps are never offered for install, ejected or moved.") {
            ListEditor(items: $f.ignored, placeholder: "Bundle id, e.g. com.vendor.app", apps: true)
        }
        SettingsGroup("Recent") {
            if f.log.isEmpty { EmptyStateView("Nothing cleaned up yet", message: "Open a disk image to install an app; clean-ups show up here.", symbol: "externaldrive.badge.checkmark") }
            ForEach(Array(f.log.enumerated()), id: \.offset) { i, l in
                Label(l, systemImage: i == 0 ? "checkmark.circle.fill" : "clock").font(.callout).foregroundStyle(i == 0 ? .primary : .secondary).symbolRenderingMode(.hierarchical).streamIn()
            }
        }.springAnimation(value: f.log).bounce(on: f.log.first)
        SettingsGroup("Display") {
            SettingsRow("Show a message for each clean-up") { Toggle("Show a message for each clean-up", isOn: $f.notify).toggleStyle(.switch) }
            SliderRow("Keep in Recent", value: $f.logLength, in: 5...100) { "\(Int($0))" }
        }
    }
}

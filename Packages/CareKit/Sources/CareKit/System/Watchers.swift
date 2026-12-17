import SwiftUI
import IOKit
import SQLite3
import QoLCore

// MARK: - Privacy permissions

struct Grant: Identifiable, Equatable, Sendable { let service: String, client: String, allowed: Bool, limited: Bool; var id: String { service + "|" + client } }
enum TCC {
    static let names: [String: (String, String)] = ["kTCCServiceAccessibility": ("Accessibility", "Privacy_Accessibility"), "kTCCServiceScreenCapture": ("Screen Recording", "Privacy_ScreenCapture"), "kTCCServiceListenEvent": ("Input Monitoring", "Privacy_ListenEvent"), "kTCCServicePostEvent": ("Control input", "Privacy_Accessibility"), "kTCCServiceSystemPolicyAllFiles": ("Full Disk Access", "Privacy_AllFiles"), "kTCCServiceMicrophone": ("Microphone", "Privacy_Microphone"), "kTCCServiceCamera": ("Camera", "Privacy_Camera"), "kTCCServiceAppleEvents": ("Automation", "Privacy_Automation"), "kTCCServiceCalendar": ("Calendars", "Privacy_Calendars"), "kTCCServiceReminders": ("Reminders", "Privacy_Reminders"), "kTCCServiceAddressBook": ("Contacts", "Privacy_Contacts"), "kTCCServicePhotos": ("Photos", "Privacy_Photos"), "kTCCServiceSystemPolicyDesktopFolder": ("Desktop folder", "Privacy_FilesAndFolders"), "kTCCServiceSystemPolicyDocumentsFolder": ("Documents folder", "Privacy_FilesAndFolders"), "kTCCServiceSystemPolicyDownloadsFolder": ("Downloads folder", "Privacy_FilesAndFolders"), "kTCCServiceSystemPolicyAppBundles": ("App Management", "Privacy_AppBundles"), "kTCCServiceBluetoothAlways": ("Bluetooth", "Privacy_Bluetooth"), "kTCCServiceSpeechRecognition": ("Speech Recognition", "Privacy_SpeechRecognition"), "kTCCServiceDeveloperTool": ("Developer Tools", "Privacy_DevTools")]
    /// Opens the database read-only. nil: not readable.
    static func read(_ path: String) -> [Grant]? {
        var db: OpaquePointer?, st: OpaquePointer?; defer { sqlite3_finalize(st); sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, sqlite3_prepare_v2(db, "SELECT service, client, auth_value FROM access", -1, &st, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 1000); var out: [Grant] = []
        while sqlite3_step(st) == SQLITE_ROW { guard let s = sqlite3_column_text(st, 0), let c = sqlite3_column_text(st, 1) else { continue }; let v = sqlite3_column_int(st, 2); out.append(Grant(service: String(cString: s), client: String(cString: c), allowed: v >= 2, limited: v == 3)) }
        return out
    }
}
@MainActor final class PermissionsAudit: Feature {
    @Published private(set) var groups: [(service: String, pane: String, clients: [String])] = []
    @Published private(set) var message: String?
    init() { super.init(FeatureInfo(id: "permissions-audit", title: "Privacy Check", summary: "Lists which apps may use your camera, microphone, screen, files and so on.", icon: "hand.raised", category: .system, maturity: .experimental, permissions: [.fullDiskAccess], keywords: ["privacy", "tcc", "permissions", "camera access"], limitations: "Reads macOS's permission records, whose format Apple does not document. Changes are made in System Settings. Location is stored elsewhere and not shown.")) }
    override func stop() { groups = [] }
    func load() { Task { [weak self] in
        let r = await Task.detached { [NSHomeDirectory(), ""].map { TCC.read($0 + "/Library/Application Support/com.apple.TCC/TCC.db") } }.value
        guard let self else { return }; let all = r.compactMap { $0 }.flatMap { $0 }.filter(\.allowed)
        self.message = all.isEmpty ? "macOS did not let this app read the permission records." : r.contains { $0 == nil } ? "Some records could not be read, so this list is not complete." : nil
        self.groups = Dictionary(grouping: all) { TCC.names[$0.service]?.0 ?? $0.service.replacingOccurrences(of: "kTCCService", with: "") }.map { k, v in (k, v.compactMap { TCC.names[$0.service]?.1 }.first ?? "", Set(v.map { Self.name($0.client) }).sorted()) }.sorted { $0.0 < $1.0 }
    } }
    private static func name(_ c: String) -> String { c.hasPrefix("/") ? (c as NSString).lastPathComponent : NSWorkspace.shared.urlForApplication(withBundleIdentifier: c)?.deletingPathExtension().lastPathComponent ?? c }
    override var settingsView: AnyView? { AnyView(PermissionsView(f: self)) }
}
struct PermissionsView: View {
    @ObservedObject var f: PermissionsAudit
    var body: some View {
        SettingsGroup("Allowed") {
            if let m = f.message { Label(m, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if f.groups.isEmpty { Text("Press Check to read the list.").foregroundStyle(.secondary) }
            ForEach(f.groups, id: \.service) { g in SettingsRow(g.service, detail: g.clients.joined(separator: ", ")) { Button("Settings") { openSettings("x-apple.systempreferences:com.apple.preference.security" + (g.pane.isEmpty ? "" : "?\(g.pane)")) } } }
            HStack { Spacer(); Button("Check") { f.load() }.disabled(!f.isRunning) }
        }
    }
}

// MARK: - USB

@MainActor final class USBWatch: Feature {
    @Setting("usb-watch.notify") var notify = true
    @Published private(set) var devices: [String] = []
    @Published private(set) var log: [String] = []
    private var port: IONotificationPortRef?, iterators: [io_iterator_t] = [], ready = false
    init() { super.init(FeatureInfo(id: "usb-watch", title: "USB Watch", summary: "Tells you when a USB device connects or disconnects, and ejects all external disks at once.", icon: "cable.connector", category: .system, keywords: ["usb", "eject", "external disk", "connected"])) }
    override func start() throws {
        guard !Settings.isTesting else { return }
        guard let p = IONotificationPortCreate(kIOMainPortDefault) else { throw FeatureError("USB devices cannot be watched.") }
        port = p; IONotificationPortSetDispatchQueue(p, .main)
        let me = Unmanaged.passUnretained(self).toOpaque() // released from IOKit in stop(), which the registry always calls
        for (type, added) in [(kIOFirstMatchNotification, true), (kIOTerminatedNotification, false)] {
            var it: io_iterator_t = 0
            let cb: IOServiceMatchingCallback = added ? { c, i in let a = c; MainActor.assumeIsolated { Unmanaged<USBWatch>.fromOpaque(a!).takeUnretainedValue().drain(i, added: true) } } : { c, i in let a = c; MainActor.assumeIsolated { Unmanaged<USBWatch>.fromOpaque(a!).takeUnretainedValue().drain(i, added: false) } }
            guard IOServiceAddMatchingNotification(p, type, IOServiceMatching("IOUSBHostDevice"), cb, me, &it) == KERN_SUCCESS else { throw FeatureError("USB devices cannot be watched.") }
            iterators.append(it); drain(it, added: added)
        }
        ready = true
    }
    override func stop() { ready = false; iterators.forEach { IOObjectRelease($0) }; iterators = []; if let p = port { IONotificationPortDestroy(p) }; port = nil; devices = [] }
    private func drain(_ it: io_iterator_t, added: Bool) {
        while case let e = IOIteratorNext(it), e != 0 {
            let n = StatsSampler.property(e, "USB Product Name") as? String ?? StatsSampler.property(e, "kUSBProductString") as? String ?? "USB device"; IOObjectRelease(e)
            if added { devices.append(n) } else if let i = devices.firstIndex(of: n) { devices.remove(at: i) }
            guard ready else { continue }
            log.insert("\(Date().formatted(date: .omitted, time: .standard)) \(added ? "Connected" : "Disconnected"): \(n)", at: 0); if log.count > 30 { log.removeLast() }
            if notify { Toast.show("\(n) \(added ? "connected" : "disconnected")", icon: "cable.connector") }
        }
    }
    nonisolated static func isExternal(_ v: URL) -> Bool { let r = try? v.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsRemovableKey]); return r?.volumeIsLocal == true && r?.volumeIsInternal != true && (r?.volumeIsEjectable == true || r?.volumeIsRemovable == true || r?.volumeIsInternal == false) && v.path != "/" }
    func ejectAll() {
        Task {
            let r = await Task.detached { () -> (Int, [String]) in
                var n = 0, failed: [String] = []
                for v in (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []).filter(USBWatch.isExternal) { guard FileManager.default.fileExists(atPath: v.path) else { continue }; do { try NSWorkspace.shared.unmountAndEjectDevice(at: v); n += 1 } catch { failed.append("\(v.lastPathComponent): \(error.localizedDescription)") } }
                return (n, failed)
            }.value
            Toast.show(!r.1.isEmpty ? "Not ejected: \(r.1.joined(separator: "; "))" : r.0 == 0 ? "No external disks" : "Ejected \(r.0) disk\(r.0 == 1 ? "" : "s"). Safe to unplug.", icon: r.1.isEmpty ? "eject" : "exclamationmark.triangle")
        }
    }
    override var settingsView: AnyView? { AnyView(USBView(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "usb-watch.eject-all", title: "Eject All External Disks", subtitle: "Disks in use stay connected", icon: "eject") { [weak self] in self?.ejectAll() }] }
}
struct USBView: View {
    @ObservedObject var f: USBWatch
    var body: some View {
        SettingsGroup("Connected") { if f.devices.isEmpty { Text("No USB devices.").foregroundStyle(.secondary) }; ForEach(Array(f.devices.enumerated()), id: \.offset) { Text($1) }
            HStack { Toggle("Show a message on changes", isOn: $f.notify); Spacer(); Button("Eject All Disks") { f.ejectAll() } } }.disabled(!f.isRunning)
        if !f.log.isEmpty { SettingsGroup("Recent") { ForEach(Array(f.log.enumerated()), id: \.offset) { Text($1).font(.callout) } } }
    }
}

// MARK: - Uptime

@MainActor final class UptimeNudge: Feature {
    @Setting("uptime-nudge.days") var days = 14.0
    @Setting("uptime-nudge.last") var last: Date = .distantPast
    private let ticker = Ticker()
    init() { super.init(FeatureInfo(id: "uptime-nudge", title: "Restart Reminder", summary: "Reminds you to restart after many days. A restart clears swap and stuck processes.", icon: "clock.arrow.circlepath", category: .system, keywords: ["uptime", "reboot", "restart"])) }
    override func start() throws { guard !Settings.isTesting else { return }; ticker.start(every: 3600) { [weak self] in self?.check() } }
    override func stop() { ticker.stop() }
    static func due(uptime: TimeInterval, days: Double, last: Date, now: Date) -> Bool { uptime >= days * 86_400 && now.timeIntervalSince(last) >= 2 * 86_400 }
    static func text(_ s: TimeInterval) -> String { let d = Int(s) / 86_400, h = Int(s) / 3600 % 24, m = Int(s) / 60 % 60; return d > 0 ? "\(d) d \(h) h" : "\(h) h \(m) min" }
    private func check() { let u = Uptime.seconds(); guard Self.due(uptime: u, days: days, last: last, now: Date()) else { return }; last = Date(); Toast.show("Running for \(Self.text(u)). A restart would do it good.", icon: "clock.arrow.circlepath") }
    override var settingsView: AnyView? { AnyView(UptimeView(f: self)) }
    override var commands: [QoLCommand] { [QoLCommand(id: "uptime-nudge.show", title: "Show Time Since Last Restart", icon: "clock") { Toast.show("Running for \(Self.text(Uptime.seconds()))", icon: "clock") }] }
}
struct UptimeView: View { @ObservedObject var f: UptimeNudge; var body: some View { SettingsGroup { SettingsRow("Running for") { Text(UptimeNudge.text(Uptime.seconds())).monospacedDigit() }; SliderRow("Remind me after", value: $f.days, in: 1...60) { "\(Int($0)) d" } } } }

// MARK: - Recent items

enum RecentLists {
    static func items(_ folder: URL) -> [CareItem] {
        let names = ["com.apple.LSSharedFileList.RecentApplications": "Recent apps", "com.apple.LSSharedFileList.RecentDocuments": "Recent documents", "com.apple.LSSharedFileList.RecentServers": "Recent servers", "com.apple.LSSharedFileList.RecentHosts": "Recent computers"]
        func isList(_ u: URL) -> Bool { u.pathExtension.hasPrefix("sfl") }
        var out = DiskScan.children(folder).filter(isList).compactMap { u in names[u.deletingPathExtension().lastPathComponent].map { CareItem(url: u, group: "Apple menu", why: "\($0) in the Apple menu. The files themselves stay.", size: DiskScan.summary(u).bytes) } }
        out += DiskScan.children(folder.appendingPathComponent("com.apple.LSSharedFileList.ApplicationRecentDocuments")).filter(isList).map { CareItem(url: $0, group: "Open Recent menus", why: "“Open Recent” of \($0.deletingPathExtension().lastPathComponent). The files themselves stay.", size: DiskScan.summary($0).bytes) }
        return out
    }
}
@MainActor final class PrivacyClean: Feature {
    let review = ReviewModel()
    init() { super.init(FeatureInfo(id: "privacy-clean", title: "Clear Recent Items", summary: "Clears the lists of recently used files, apps and servers. The files themselves stay.", icon: "eye.slash", category: .cleanup, risk: .caution, permissions: [.fullDiskAccess], keywords: ["recent documents", "history", "privacy"], limitations: "Lists kept by apps themselves, such as browser history, are not touched. Finder's sidebar and favourites are never listed. Apps that are open may show their old list until reopened."))
        review.didTrash = { u in if !u.isEmpty { Task { _ = await Shell.run("/usr/bin/killall", ["sharedfilelistd"]) } } } } // macOS restarts it and it reads the lists anew
    override func stop() { review.reset() }
    func scan() { review.scan("Reading lists…") { let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.sharedfilelist"); return DiskScan.isBlocked(d) ? ([], ["macOS did not allow reading the lists. Full Disk Access is needed."]) : (RecentLists.items(d), []) } }
    override var settingsView: AnyView? { AnyView(PrivacyCleanView(f: self)) }
}
struct PrivacyCleanView: View { @ObservedObject var f: PrivacyClean; var body: some View { SettingsGroup("Lists") { HStack { Text("Choose which lists to clear."); Spacer(); Button("Find Lists") { f.scan() }.disabled(!f.isRunning) }; ReviewList(model: f.review, empty: "No lists found.", confirmTitle: "Clear these lists?") } } }

// MARK: - Spotlight

enum SpotlightStatus { struct Volume: Identifiable, Equatable, Sendable { let path: String, status: String; var id: String { path }; var on: Bool { status.lowercased().contains("enabled") } }
    static func parse(_ s: String) -> [Volume] { var out: [Volume] = [], path: String?; for l in s.split(separator: "\n").map(String.init) { if l.hasPrefix("/"), l.hasSuffix(":") { path = String(l.dropLast()) } else if let p = path { out.append(.init(path: p, status: l.trimmingCharacters(in: .whitespaces))); path = nil } }; return out } }
@MainActor final class SpotlightControls: Feature {
    @Published private(set) var volumes: [SpotlightStatus.Volume] = []
    @Published private(set) var load = 0.0
    @Published var message: String?
    init() { super.init(FeatureInfo(id: "spotlight-index", title: "Spotlight Index", summary: "Shows whether Spotlight is indexing, rebuilds a broken index, and turns indexing off for a disk.", icon: "magnifyingglass.circle", category: .system, risk: .caution, keywords: ["mdutil", "reindex", "search not working"], limitations: "Rebuilding takes minutes to hours; search is incomplete until then. Single folders can be excluded only in Spotlight settings, under Search Privacy.")) }
    override func stop() { volumes = [] }
    func refresh() { Task { [weak self] in let r = await Task.detached { (SpotlightStatus.parse(Shell.runSync("/usr/bin/mdutil", ["-as"], timeout: 15).stdout), Procs.list().filter { $0.name.hasPrefix("md") && $0.path.contains("Metadata.framework") }.reduce(0) { $0 + $1.cpu }) }.value; self?.volumes = r.0; self?.load = r.1 } }
    private func admin(_ a: [String], _ title: String, _ text: String, _ button: String) { guard isRunning, confirm(title, text, button: button, destructive: false) else { return }; Task { [weak self] in let r = await Shell.runAsAdmin([["/usr/bin/mdutil"] + a], prompt: "BIG QoL wants to change Spotlight indexing."); self?.message = r.ok ? "Done." : "Not done: \(CareText.firstLine(r.stderr))"; self?.refresh() } }
    func rebuild(_ v: SpotlightStatus.Volume) { admin(["-E", v.path], "Rebuild the index of \(v.path)?", "The old index is erased. Your files are not touched. Search finds little until the new index is ready, and the Mac is busy meanwhile.", "Rebuild") }
    func set(_ v: SpotlightStatus.Volume, _ on: Bool) { admin(["-i", on ? "on" : "off", v.path], "Turn indexing \(on ? "on" : "off") for \(v.path)?", on ? "Spotlight builds a new index." : "Search in Spotlight, Finder and Mail finds nothing on this disk.", on ? "Turn On" : "Turn Off") }
    override var settingsView: AnyView? { AnyView(SpotlightView(f: self)) }
}
struct SpotlightView: View {
    @ObservedObject var f: SpotlightControls
    var body: some View { SettingsGroup("Disks", footer: f.load > 30 ? "Spotlight is busy now (\(Int(f.load))% of one core). It is probably indexing." : "Spotlight is not busy.") {
        if let m = f.message { Text(m) }; if f.volumes.isEmpty { Text("Press Refresh.").foregroundStyle(.secondary) }
        ForEach(f.volumes) { v in SettingsRow(v.path, detail: v.status) { HStack { Button("Rebuild…") { f.rebuild(v) }; Button(v.on ? "Turn Off…" : "Turn On…") { f.set(v, !v.on) } } } }
        HStack { Button("Exclude Folders…") { openSettings(Pane.spotlight) }; Spacer(); Button("Refresh") { f.refresh() } } }.disabled(!f.isRunning).onAppear { if f.isRunning { f.refresh() } } }
}

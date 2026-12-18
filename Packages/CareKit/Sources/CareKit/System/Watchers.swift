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
/// How the privacy list is put together. Pure.
enum GrantList {
    enum Grouping: String, Codable, CaseIterable, Identifiable, Sendable { case permission = "Permission", app = "App"; var id: String { rawValue } }
    static func isApple(_ client: String) -> Bool { let c = client.lowercased(); return c.hasPrefix("com.apple.") || c.hasPrefix("/system/") || c.hasPrefix("/usr/") || c.hasPrefix("/library/apple/") }
    static func title(_ service: String) -> String { TCC.names[service]?.0 ?? service.replacingOccurrences(of: "kTCCService", with: "") }
    /// Groups with a sorted list of entries each. Denied entries are marked, and only listed when asked for.
    static func groups(_ grants: [Grant], includeDenied: Bool, hideApple: Bool, by g: Grouping, name: (String) -> String) -> [(service: String, pane: String, clients: [String])] {
        let shown = grants.filter { (includeDenied || $0.allowed) && !(hideApple && isApple($0.client)) }
        func mark(_ s: String, _ x: Grant) -> String { x.allowed ? s : s + " (denied)" }
        switch g {
        case .permission:
            return Dictionary(grouping: shown) { title($0.service) }.map { k, v in (k, v.compactMap { TCC.names[$0.service]?.1 }.first ?? "", Set(v.map { mark(name($0.client), $0) }).sorted()) }.sorted { $0.0 < $1.0 }
        case .app:
            return Dictionary(grouping: shown) { name($0.client) }.map { k, v in (k, "", Set(v.map { mark(title($0.service), $0) }).sorted()) }.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
        }
    }
}
@MainActor final class PermissionsAudit: Feature {
    @Setting("permissions-audit.include-denied") var includeDenied = false
    @Setting("permissions-audit.group-by") var groupBy: GrantList.Grouping = .permission
    @Setting("permissions-audit.hide-apple") var hideApple = false
    @Setting("permissions-audit.check-on-open") var checkOnOpen = false
    @Published private(set) var grants: [Grant] = []
    @Published private(set) var message: String?
    var groups: [(service: String, pane: String, clients: [String])] { GrantList.groups(grants, includeDenied: includeDenied, hideApple: hideApple, by: groupBy, name: Self.name) }
    init() { super.init(FeatureInfo(id: "permissions-audit", title: "Privacy Check", summary: "Lists which apps may use your camera, microphone, screen, files and so on.", icon: "hand.raised", category: .system, maturity: .experimental, permissions: [.fullDiskAccess], keywords: ["privacy", "tcc", "permissions", "camera access"], limitations: "Reads macOS's permission records, whose format Apple does not document. Changes are made in System Settings. Location is stored elsewhere and not shown.")) }
    override func stop() { grants = [] }
    func load() { Task { [weak self] in
        let r = await Task.detached { [NSHomeDirectory(), ""].map { TCC.read($0 + "/Library/Application Support/com.apple.TCC/TCC.db") } }.value
        guard let self else { return }; let all = r.compactMap { $0 }.flatMap { $0 }
        self.message = all.isEmpty ? "macOS did not let this app read the permission records." : r.contains { $0 == nil } ? "Some records could not be read, so this list is not complete." : nil
        self.grants = all
    } }
    private static func name(_ c: String) -> String { c.hasPrefix("/") ? (c as NSString).lastPathComponent : NSWorkspace.shared.urlForApplication(withBundleIdentifier: c)?.deletingPathExtension().lastPathComponent ?? c }
    override var settingsView: AnyView? { AnyView(PermissionsView(f: self).careControls()) }
}
struct PermissionsView: View {
    @ObservedObject var f: PermissionsAudit
    /// Icons for privacy services; app names (when grouped by app) get a plain app tile.
    static func icon(_ s: String) -> (String, Color) {
        let n = s.lowercased()
        func has(_ w: String) -> Bool { n.contains(w) }
        if has("camera") { return ("camera.fill", .gray) }; if has("microphone") { return ("mic.fill", .orange) }
        if has("screen") { return ("rectangle.dashed.badge.record", .purple) }; if has("accessibility") { return ("accessibility", .blue) }
        if has("full disk") || has("files") || has("folder") || has("document") || has("download") || has("desktop") { return ("folder.fill", .blue) }
        if has("input") || has("keyboard") { return ("keyboard.fill", .gray) }; if has("automation") || has("apple event") { return ("gearshape.2.fill", .gray) }
        if has("contact") { return ("person.crop.circle.fill", .brown) }; if has("calendar") { return ("calendar", .red) }; if has("reminder") { return ("checklist", .orange) }
        if has("photo") { return ("photo.fill", .pink) }; if has("location") { return ("location.fill", .blue) }; if has("bluetooth") { return ("dot.radiowaves.left.and.right", .blue) }
        if has("media") || has("music") { return ("music.note", .red) }; if has("speech") { return ("waveform", .gray) }; if has("developer") { return ("hammer.fill", .gray) }
        return ("lock.shield.fill", .indigo)
    }
    var body: some View {
        MainActionCard("Privacy check", detail: "See which apps may use your camera, microphone, screen and files. Change them in System Settings.", symbol: "hand.raised.fill", color: .blue) {
            Button(f.grants.isEmpty ? "Check" : "Check Again", systemImage: "checkmark.shield") { f.load() }.primaryAction().disabled(!f.isRunning)
        }
        SettingsGroup(f.includeDenied ? "Allowed and denied" : "Allowed") {
            HStack {
                GlassTabs(selection: $f.groupBy, items: GrantList.Grouping.allCases.map { ($0, $0.rawValue, nil) })
                Spacer()
                if !f.groups.isEmpty { GlassBadge("\(f.groups.count)", color: .blue).numericTransition() }
            }
            if let m = f.message { StatusStrip(m, symbol: "exclamationmark.triangle.fill", color: .orange) }
            if f.groups.isEmpty {
                EmptyStateView(f.grants.isEmpty ? "Not checked yet" : "Nothing to show", message: f.grants.isEmpty ? "Press Check to read the list." : "Nothing matches these options.",
                               symbol: f.grants.isEmpty ? "hand.raised" : "line.3.horizontal.decrease.circle")
            }
            ForEach(f.groups, id: \.service) { g in HStack(spacing: 10) { let i = Self.icon(g.service); IconTile(i.0, color: i.1, size: 26); SettingsRow(g.service, detail: g.clients.joined(separator: ", ")) { Button("Settings") { openSettings("x-apple.systempreferences:com.apple.preference.security" + (g.pane.isEmpty ? "" : "?\(g.pane)")) } } }.streamIn() }
        }
        .springAnimation(value: f.groups.map(\.service))
        .onAppear { if f.isRunning, f.checkOnOpen, f.grants.isEmpty { f.load() } }
        SettingsGroup("Display", footer: "Changes apply to the list right away; nothing is read again.") {
            SettingsRow("Also show denied entries", detail: "Apps that asked and were refused, marked “denied”.") { Toggle("Also show denied entries", isOn: $f.includeDenied).toggleStyle(.switch) }
            SettingsRow("Hide Apple's own apps and tools", detail: "Leaves out com.apple ids and programs in /System and /usr.") { Toggle("Hide Apple's own apps and tools", isOn: $f.hideApple).toggleStyle(.switch) }
            SettingsRow("Check when this page opens") { Toggle("Check when this page opens", isOn: $f.checkOnOpen).toggleStyle(.switch) }
        }
    }
}

// MARK: - USB

enum USBNotice {
    /// Whether a change is announced. Muted names match exactly or as a glob, ignoring case; muted devices are still logged.
    static func shouldAnnounce(_ name: String, added: Bool, master: Bool, connect: Bool, disconnect: Bool, muted: [String]) -> Bool {
        guard master, added ? connect : disconnect else { return false }
        return !muted.contains { m in let p = m.trimmingCharacters(in: .whitespaces); return !p.isEmpty && fnmatch(p, name, FNM_CASEFOLD) == 0 }
    }
}
@MainActor final class USBWatch: Feature {
    @Setting("usb-watch.notify") var notify = true
    @Setting("usb-watch.notify-connect") var notifyConnect = true
    @Setting("usb-watch.notify-disconnect") var notifyDisconnect = true
    @Setting("usb-watch.muted") var muted: [String] = []
    @Setting("usb-watch.style") var style: NoticeStyle = .toast
    @Setting("usb-watch.log-size") var logSize = 30.0
    @Setting("usb-watch.ask-eject") var askEject = false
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
            log.insert("\(Date().formatted(date: .omitted, time: .standard)) \(added ? "Connected" : "Disconnected"): \(n)", at: 0); trimLog()
            if USBNotice.shouldAnnounce(n, added: added, master: notify, connect: notifyConnect, disconnect: notifyDisconnect, muted: muted) { style.post(id: "usb-watch.change", title: "\(n) \(added ? "connected" : "disconnected")", icon: "cable.connector") }
        }
    }
    nonisolated static func isExternal(_ v: URL) -> Bool { let r = try? v.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsRemovableKey]); return r?.volumeIsLocal == true && r?.volumeIsInternal != true && (r?.volumeIsEjectable == true || r?.volumeIsRemovable == true || r?.volumeIsInternal == false) && v.path != "/" }
    func trimLog() { let n = max(5, Int(logSize)); if log.count > n { log.removeLast(log.count - n) } }
    func ejectAll() {
        if askEject {
            let v = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []).filter(USBWatch.isExternal)
            guard !v.isEmpty else { Toast.show("No external disks", icon: "eject"); return }
            guard confirm("Eject \(v.count) disk\(v.count == 1 ? "" : "s")?", v.map { "• \($0.lastPathComponent)" }.joined(separator: "\n") + "\n\nDisks in use stay connected.", button: "Eject", destructive: false) else { return }
        }
        Task {
            let r = await Task.detached { () -> (Int, [String]) in
                var n = 0, failed: [String] = []
                for v in (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []).filter(USBWatch.isExternal) { guard FileManager.default.fileExists(atPath: v.path) else { continue }; do { try NSWorkspace.shared.unmountAndEjectDevice(at: v); n += 1 } catch { failed.append("\(v.lastPathComponent): \(error.localizedDescription)") } }
                return (n, failed)
            }.value
            Toast.show(!r.1.isEmpty ? "Not ejected: \(r.1.joined(separator: "; "))" : r.0 == 0 ? "No external disks" : "Ejected \(r.0) disk\(r.0 == 1 ? "" : "s"). Safe to unplug.", icon: r.1.isEmpty ? "eject" : "exclamationmark.triangle")
        }
    }
    override var settingsView: AnyView? { AnyView(USBView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "usb-watch.eject-all", title: "Eject All External Disks", subtitle: "Disks in use stay connected", icon: "eject") { [weak self] in self?.ejectAll() }] }
}
struct USBView: View {
    @ObservedObject var f: USBWatch
    var body: some View {
        MainActionCard("\(f.devices.count) USB device\(f.devices.count == 1 ? "" : "s") connected", detail: "Eject every external disk at once before you unplug. Disks in use stay connected.", symbol: "cable.connector", color: .teal) {
            Button("Eject All Disks", systemImage: "eject.fill") { f.ejectAll() }.primaryAction()
        }.disabled(!f.isRunning)
        SettingsGroup("Connected") {
            if f.devices.isEmpty { EmptyStateView("No USB devices", symbol: "cable.connector.slash") }
            ForEach(Array(f.devices.enumerated()), id: \.offset) { Label($1, systemImage: "cable.connector").streamIn() }
        }.springAnimation(value: f.devices)
        SettingsGroup("Notifications") {
            SettingsRow("Tell me about changes") { Toggle("Tell me about changes", isOn: $f.notify).toggleStyle(.switch) }
            SettingsRow("When a device connects") { Toggle("When a device connects", isOn: $f.notifyConnect).toggleStyle(.switch) }.disabled(!f.notify)
            SettingsRow("When a device disconnects") { Toggle("When a device disconnects", isOn: $f.notifyDisconnect).toggleStyle(.switch) }.disabled(!f.notify)
            SettingsRow("Show as") { GlassTabs(selection: $f.style, items: NoticeStyle.allCases.map { ($0, $0.rawValue, nil) }) }.disabled(!f.notify)
        }
        if !f.log.isEmpty { SettingsGroup("Recent") { ForEach(Array(f.log.enumerated()), id: \.offset) { Text($1).font(.callout).monospacedDigit() } }.streamIn() }
        SettingsGroup("Muted devices", footer: "Names as listed above; * and ? work as wildcards. Muted devices are still logged.") {
            ListEditor(items: $f.muted, placeholder: "Device name, e.g. USB Receiver") { $0 }
        }
        SettingsGroup("Advanced") {
            SettingsRow("Ask before ejecting all disks", detail: "Lists the disks first. Applies to the button and the command.") { Toggle("Ask before ejecting all disks", isOn: $f.askEject).toggleStyle(.switch) }
            SliderRow("Keep in the log", value: Binding(get: { f.logSize }, set: { f.logSize = $0.rounded(); f.trimLog() }), in: 5...200) { "\(Int($0))" }
        }
    }
}

// MARK: - Uptime

@MainActor final class UptimeNudge: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["uptime-nudge.last"] }
    @Setting("uptime-nudge.days") var days = 14.0
    @Setting("uptime-nudge.last") var last: Date = .distantPast
    @Setting("uptime-nudge.repeat-days") var repeatDays = 2.0
    @Setting("uptime-nudge.style") var style: NoticeStyle = .toast
    @Setting("uptime-nudge.quiet") var quietOn = false
    @Setting("uptime-nudge.quiet-from") var quietFrom = 22
    @Setting("uptime-nudge.quiet-to") var quietTo = 8
    @Setting("uptime-nudge.offer-restart") var offerRestart = false
    private let ticker = Ticker()
    init() { super.init(FeatureInfo(id: "uptime-nudge", title: "Restart Reminder", summary: "Reminds you to restart after many days. A restart clears swap and stuck processes.", icon: "clock.arrow.circlepath", category: .system, keywords: ["uptime", "reboot", "restart"])) }
    override func start() throws { guard !Settings.isTesting else { return }; ticker.start(every: 3600) { [weak self] in self?.check() } }
    override func stop() { ticker.stop() }
    static func due(uptime: TimeInterval, days: Double, last: Date, now: Date, repeatDays: Double = 2) -> Bool { uptime >= days * 86_400 && now.timeIntervalSince(last) >= max(0.5, repeatDays) * 86_400 }
    /// Quiet hours may run past midnight (22 → 8). Equal hours mean no quiet time.
    static func isQuiet(hour: Int, from: Int, to: Int) -> Bool { from == to ? false : from < to ? (from..<to).contains(hour) : hour >= from || hour < to }
    static func text(_ s: TimeInterval) -> String { let d = Int(s) / 86_400, h = Int(s) / 3600 % 24, m = Int(s) / 60 % 60; return d > 0 ? "\(d) d \(h) h" : "\(h) h \(m) min" }
    private func check() {
        let u = Uptime.seconds(), now = Date()
        guard Self.due(uptime: u, days: days, last: last, now: now, repeatDays: repeatDays) else { return }
        if quietOn, Self.isQuiet(hour: Calendar.current.component(.hour, from: now), from: quietFrom, to: quietTo) { return } // tried again next hour
        last = now
        let text = "Running for \(Self.text(u)). A restart would do it good."
        guard offerRestart else { style.post(id: "uptime-nudge", title: text, icon: "clock.arrow.circlepath"); return }
        if confirm("Restart this Mac?", text + " Clears swap and stuck processes. Apps are asked to quit and can ask you to save first.", button: "Restart…", destructive: false) {
            Task { let r = await Shell.appleScript("tell application \"System Events\" to restart"); if !r.ok { Toast.show("Could not restart: \(CareText.firstLine(r.stderr))", icon: "exclamationmark.triangle") } }
        }
    }
    override var settingsView: AnyView? { AnyView(UptimeView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "uptime-nudge.show", title: "Show Time Since Last Restart", icon: "clock") { Toast.show("Running for \(Self.text(Uptime.seconds()))", icon: "clock") }] }
}
struct UptimeView: View {
    @ObservedObject var f: UptimeNudge
    var body: some View {
        let up = Uptime.seconds()
        MainActionCard("Running for \(UptimeNudge.text(up))", detail: "A restart clears swap and stuck processes. You are reminded after \(Int(f.days)) days.",
                       symbol: "clock.arrow.circlepath", color: up >= f.days * 86_400 ? .orange : .green) { EmptyView() }
        SettingsGroup("Schedule") {
            SliderRow("Remind me after", value: $f.days, in: 1...60) { "\(Int($0)) d" }
            SliderRow("Remind again every", value: $f.repeatDays, in: 1...14) { "\(Int($0)) d" }
        }
        SettingsGroup("How to remind") {
            SettingsRow("Offer to restart", detail: "Asks with a Restart button instead of a message. Apps can still ask you to save.") { Toggle("Offer to restart", isOn: $f.offerRestart).toggleStyle(.switch) }
            SettingsRow("Show as") { GlassTabs(selection: $f.style, items: NoticeStyle.allCases.map { ($0, $0.rawValue, nil) }) }.disabled(f.offerRestart)
        }
        SettingsGroup("Quiet hours", footer: "A reminder that falls into quiet hours waits until they end.") {
            SettingsRow("No reminders at certain hours") { Toggle("No reminders at certain hours", isOn: $f.quietOn).toggleStyle(.switch) }
            if f.quietOn {
                Group {
                    SettingsRow("From") { Picker("From", selection: $f.quietFrom) { ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) } }.fixedSize() }
                    SettingsRow("Until") { Picker("Until", selection: $f.quietTo) { ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) } }.fixedSize() }
                }.streamIn()
            }
        }.springAnimation(value: f.quietOn)
    }
}

// MARK: - Recent items

enum RecentLists {
    static let names = ["com.apple.LSSharedFileList.RecentApplications": "Recent apps", "com.apple.LSSharedFileList.RecentDocuments": "Recent documents", "com.apple.LSSharedFileList.RecentServers": "Recent servers", "com.apple.LSSharedFileList.RecentHosts": "Recent computers"]
    static let openRecent = "Open Recent menus"
    static let kinds = ["Recent apps", "Recent documents", "Recent servers", "Recent computers", openRecent]
    /// `kinds`: which lists to include. `keep`: app ids whose Open Recent list is never offered.
    static func items(_ folder: URL, kinds: Set<String> = Set(RecentLists.kinds), keep: [String] = [], preselect: Bool = false) -> [CareItem] {
        func isList(_ u: URL) -> Bool { u.pathExtension.hasPrefix("sfl") }
        var out = DiskScan.children(folder).filter(isList).compactMap { u in names[u.deletingPathExtension().lastPathComponent].flatMap { kinds.contains($0) ? $0 : nil }.map { CareItem(url: u, group: "Apple menu", why: "\($0) in the Apple menu. The files themselves stay.", size: DiskScan.summary(u).bytes, preselected: preselect) } }
        guard kinds.contains(openRecent) else { return out }
        let kept = Set(keep.map { $0.lowercased() })
        out += DiskScan.children(folder.appendingPathComponent("com.apple.LSSharedFileList.ApplicationRecentDocuments")).filter { isList($0) && !kept.contains($0.deletingPathExtension().lastPathComponent.lowercased()) }
            .map { CareItem(url: $0, group: openRecent, why: "“Open Recent” of \($0.deletingPathExtension().lastPathComponent). The files themselves stay.", size: DiskScan.summary($0).bytes, preselected: preselect) }
        return out
    }
}
@MainActor final class PrivacyClean: Feature {
    @Setting("privacy-clean.kinds") var kinds: [String] = RecentLists.kinds
    @Setting("privacy-clean.keep-apps") var keepApps: [String] = []
    @Setting("privacy-clean.preselect") var preselect = false
    @Setting("privacy-clean.restart-service") var restartService = true
    let review = ReviewModel()
    init() { super.init(FeatureInfo(id: "privacy-clean", title: "Clear Recent Items", summary: "Clears the lists of recently used files, apps and servers. The files themselves stay.", icon: "eye.slash", category: .cleanup, risk: .caution, permissions: [.fullDiskAccess], keywords: ["recent documents", "history", "privacy"], limitations: "Lists kept by apps themselves, such as browser history, are not touched. Finder's sidebar and favourites are never listed. Apps that are open may show their old list until reopened."))
        review.didTrash = { [weak self] u in if !u.isEmpty, self?.restartService ?? true { Task { _ = await Shell.run("/usr/bin/killall", ["sharedfilelistd"]) } } } } // macOS restarts it and it reads the lists anew
    override func stop() { review.reset() }
    func scan() {
        let k = Set(kinds), keep = keepApps, pre = preselect
        review.scan("Reading lists…") { let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.sharedfilelist"); return DiskScan.isBlocked(d) ? ([], ["macOS did not allow reading the lists. Full Disk Access is needed."]) : (RecentLists.items(d, kinds: k, keep: keep, preselect: pre), []) }
    }
    override var settingsView: AnyView? { AnyView(PrivacyCleanView(f: self).careControls()) }
}
struct PrivacyCleanView: View {
    @ObservedObject var f: PrivacyClean
    @ObservedObject private var review: ReviewModel
    init(f: PrivacyClean) { self.f = f; review = f.review }
    var body: some View {
        SettingsGroup("What to clear", footer: "Clearing always asks first, and the lists go to the Trash. The files themselves stay.") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading) {
                ForEach(RecentLists.kinds, id: \.self) { k in KindToggle(title: k, isOn: Binding(get: { f.kinds.contains(k) }, set: { on in f.kinds = RecentLists.kinds.filter { $0 == k ? on : f.kinds.contains($0) } })) }
            }
            HStack { Spacer(); Button(review.scanned ? "Find Again" : "Find Lists", systemImage: "magnifyingglass") { f.scan() }.primaryAction().disabled(!f.isRunning || f.kinds.isEmpty || review.busy != nil) }
        }
        SettingsGroup("Lists") { ReviewList(model: review, empty: "No lists found.", confirmTitle: "Clear these lists?") }
        SettingsGroup("Keep these apps' Open Recent menus", footer: "Their lists are never offered for clearing.") {
            ListEditor(items: $f.keepApps, placeholder: "App id, e.g. com.apple.TextEdit", apps: true) { id in NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension().lastPathComponent ?? id }
        }
        SettingsGroup("Advanced") {
            SettingsRow("Tick the lists found", detail: "Otherwise nothing is ticked until you choose.") { Toggle("Tick the lists found", isOn: $f.preselect).toggleStyle(.switch) }
            SettingsRow("Refresh the menus after clearing", detail: "Restarts the macOS service that keeps the lists, so menus update at once.") { Toggle("Refresh the menus after clearing", isOn: $f.restartService).toggleStyle(.switch) }
        }
    }
}

// MARK: - Spotlight

enum SpotlightStatus { struct Volume: Identifiable, Equatable, Sendable { let path: String, status: String; var id: String { path }; var on: Bool { status.lowercased().contains("enabled") } }
    static func visible(_ v: [Volume], hideSystem: Bool) -> [Volume] { hideSystem ? v.filter { !$0.path.hasPrefix("/System/Volumes/") } : v }
    /// After a rebuild: done when Spotlight was quiet for two checks in a row.
    struct RebuildWatch: Equatable { private var quiet = 0
        mutating func done(load: Double, threshold: Double) -> Bool { quiet = load < threshold ? quiet + 1 : 0; return quiet >= 2 } }
    static func parse(_ s: String) -> [Volume] { var out: [Volume] = [], path: String?; for l in s.split(separator: "\n").map(String.init) { if l.hasPrefix("/"), l.hasSuffix(":") { path = String(l.dropLast()) } else if let p = path { out.append(.init(path: p, status: l.trimmingCharacters(in: .whitespaces))); path = nil } }; return out } }
@MainActor final class SpotlightControls: Feature {
    @Setting("spotlight-index.auto-refresh") var autoRefresh = 0.0
    @Setting("spotlight-index.busy-threshold") var threshold = 30.0
    @Setting("spotlight-index.notify-done") var notifyDone = false
    @Setting("spotlight-index.hide-system") var hideSystem = false
    @Published private(set) var all: [SpotlightStatus.Volume] = []
    var volumes: [SpotlightStatus.Volume] { SpotlightStatus.visible(all, hideSystem: hideSystem) }
    var busy: Bool { load > threshold }
    private let viewTicker = Ticker(), watchTicker = Ticker()
    private var viewers = 0, watch: SpotlightStatus.RebuildWatch?
    @Published private(set) var load = 0.0
    @Published var message: String?
    init() { super.init(FeatureInfo(id: "spotlight-index", title: "Spotlight Index", summary: "Shows whether Spotlight is indexing, rebuilds a broken index, and turns indexing off for a disk.", icon: "magnifyingglass.circle", category: .system, risk: .caution, keywords: ["mdutil", "reindex", "search not working"], limitations: "Rebuilding takes minutes to hours; search is incomplete until then. Single folders can be excluded only in Spotlight settings, under Search Privacy.")) }
    override func stop() { all = []; viewTicker.stop(); watchTicker.stop(); viewers = 0; watch = nil }
    func refresh() { Task { [weak self] in let r = await Task.detached { (SpotlightStatus.parse(Shell.runSync("/usr/bin/mdutil", ["-as"], timeout: 15).stdout), Procs.list().filter { $0.name.hasPrefix("md") && $0.path.contains("Metadata.framework") }.reduce(0) { $0 + $1.cpu }) }.value; self?.all = r.0; self?.load = r.1; self?.checkWatch() } }
    /// Refreshes on a timer only while the page is visible, and only if the user chose an interval.
    func appear() { viewers += 1; if isRunning { refresh() }; syncViewTicker() }
    func disappear() { viewers = max(0, viewers - 1); syncViewTicker() }
    func syncViewTicker() { if isRunning, viewers > 0, autoRefresh >= 1 { viewTicker.start(every: autoRefresh) { [weak self] in self?.refresh() } } else { viewTicker.stop() } }
    override func settingsDidReset() { syncViewTicker() }
    private func checkWatch() {
        guard var w = watch else { return }
        if w.done(load: load, threshold: threshold) { watch = nil; watchTicker.stop(); Notify.post(id: "spotlight-index.done", title: "Spotlight has finished indexing", body: "Search should find everything again.", icon: "magnifyingglass.circle") } else { watch = w }
    }
    private func admin(_ a: [String], _ title: String, _ text: String, _ button: String, watchAfter: Bool = false) { guard isRunning, confirm(title, text, button: button, destructive: false) else { return }; Task { [weak self] in let r = await Shell.runAsAdmin([["/usr/bin/mdutil"] + a], prompt: "BIG QoL wants to change Spotlight indexing."); guard let self else { return }; self.message = r.ok ? "Done." : "Not done: \(CareText.firstLine(r.stderr))"; self.refresh()
        if r.ok, watchAfter, self.notifyDone, !Settings.isTesting { Notify.requestPermission(); self.watch = .init(); self.watchTicker.start(every: 60) { [weak self] in self?.refresh() } } } }
    func rebuild(_ v: SpotlightStatus.Volume) { admin(["-E", v.path], "Rebuild the index of \(v.path)?", "The old index is erased. Your files are not touched. Search finds little until the new index is ready, and the Mac is busy meanwhile." + (notifyDone ? " You will be told when it is done." : ""), "Rebuild", watchAfter: true) }
    func set(_ v: SpotlightStatus.Volume, _ on: Bool) { admin(["-i", on ? "on" : "off", v.path], "Turn indexing \(on ? "on" : "off") for \(v.path)?", on ? "Spotlight builds a new index." : "Search in Spotlight, Finder and Mail finds nothing on this disk.", on ? "Turn On" : "Turn Off") }
    override var settingsView: AnyView? { AnyView(SpotlightView(f: self).careControls()) }
}
struct SpotlightView: View {
    @ObservedObject var f: SpotlightControls
    var body: some View {
        Group {
            MainActionCard(f.busy ? "Spotlight is busy" : "Spotlight is idle", detail: f.busy ? "\(Int(f.load))% of one core. It is probably indexing." : "If search misses files, rebuild the index of that disk below.",
                           symbol: "magnifyingglass.circle.fill", color: f.busy ? .orange : .green, busy: f.busy) {
                Button("Refresh", systemImage: "arrow.clockwise") { f.refresh() }.primaryAction()
            }
            SettingsGroup("Disks") {
                if let m = f.message { StatusStrip(m, symbol: m == "Done." ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", color: m == "Done." ? .green : .orange).bounceOnAppear() }
                if f.volumes.isEmpty { EmptyStateView("No disks listed", message: "Press Refresh to read Spotlight's status.", symbol: "internaldrive") }
                ForEach(f.volumes) { v in
                    HStack(spacing: 10) {
                        IconTile("internaldrive.fill", color: v.on ? .blue : .gray, size: 26)
                        SettingsRow(v.path, detail: v.status) { HStack { Button("Rebuild…") { f.rebuild(v) }; Button(v.on ? "Turn Off…" : "Turn On…") { f.set(v, !v.on) } } }
                    }.streamIn()
                }
                HStack { Button("Exclude Folders…", systemImage: "folder.badge.minus") { openSettings(Pane.spotlight) }; Spacer() }
            }
            .springAnimation(value: f.volumes)
            .springAnimation(value: f.message)
        }.disabled(!f.isRunning).onAppear { f.appear() }.onDisappear { f.disappear() }
        SettingsGroup("After a rebuild", footer: "Checks once a minute while this feature is on, then stops.") {
            SettingsRow("Tell me when indexing is done", detail: "When Spotlight has been below the busy level for two checks in a row.") { Toggle("Tell me when indexing is done", isOn: $f.notifyDone).toggleStyle(.switch) }
        }
        SettingsGroup("Display and advanced") {
            SettingsRow("Hide system volumes", detail: "Leaves out the parts of the startup disk under /System/Volumes.") { Toggle("Hide system volumes", isOn: $f.hideSystem).toggleStyle(.switch) }
            SettingsRow("Refresh while this page is open") { Picker("Refresh while this page is open", selection: Binding(get: { f.autoRefresh }, set: { f.autoRefresh = $0; f.syncViewTicker() })) { Text("Off").tag(0.0); Text("Every 5 s").tag(5.0); Text("Every 15 s").tag(15.0); Text("Every minute").tag(60.0) }.fixedSize() }
            SliderRow("Call Spotlight busy above", value: $f.threshold, in: 5...200) { "\(Int($0))%" }
        }
    }
}

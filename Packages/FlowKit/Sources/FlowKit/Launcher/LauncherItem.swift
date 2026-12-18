import AppKit
import SwiftUI
import QoLCore

enum LauncherIcon: Equatable { case symbol(String), file(String), text(String) }

@MainActor struct LauncherAction: Identifiable {
    let id = UUID()
    let title: String, icon: String
    var shortcut: String = ""
    /// Shown before running. Required for everything that cannot be undone.
    var confirmation: (title: String, message: String, button: String)?
    var keepsOpen = false
    let run: @MainActor () -> Void
}

@MainActor struct LauncherItem: Identifiable {
    enum Kind: String, CaseIterable, Codable {
        case answer = "Answer", app = "Application", command = "Command", script = "Script", setting = "System Setting", system = "System", window = "Window", menu = "Menu Command", running = "Running App",
             file = "File", clipboard = "Clipboard", snippet = "Snippet", emoji = "Emoji", link = "Link", dictionary = "Dictionary", ai = "AI", web = "Web"
    }
    let id: String
    let title: String
    var subtitle = ""
    let icon: LauncherIcon
    let kind: Kind
    var keywords: [String] = []
    var path: String?
    /// Text for ⌘C when there is no path.
    var copyText: String?
    /// Fixed position for answers; nil means ranked by match.
    var fixedScore: Double?
    var actions: [LauncherAction]
}

/// Folded names kept next to the item so that each keystroke only compares characters.
@MainActor struct IndexedItem {
    let item: LauncherItem
    let title: FuzzyMatcher.Candidate
    let keys: [FuzzyMatcher.Candidate]
    init(_ i: LauncherItem) { item = i; title = .init(i.title); keys = i.keywords.map { .init($0) } }
    func score(_ q: [Character]) -> Double? {
        let a = FuzzyMatcher.score(prepared: q, title)
        // Keywords count a little less than the visible name; loose letter matches in keywords are noise.
        let b = keys.compactMap { FuzzyMatcher.score(prepared: q, $0) }.filter { $0 > 500 }.max().map { $0 * 0.85 }
        return [a, b].compactMap { $0 }.max()
    }
}

struct Quicklink: Codable, Identifiable, Equatable {
    var id = UUID(); var name: String; var url: String
    var needsQuery: Bool { url.contains("{query}") }
    func resolved(_ q: String) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed; allowed.remove(charactersIn: "&+=?#/%")
        let e = q.trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let s = url.replacingOccurrences(of: "{query}", with: e).trimmed
        guard let u = URL(string: s), let sc = u.scheme?.lowercased(), !["javascript", "data"].contains(sc) else { return URL(string: "https://" + s).flatMap { s.contains(".") && !s.contains("://") ? $0 : nil } }
        return u
    }
}

struct SettingsPane { let name: String, id: String, icon: String, keywords: [String]
    static let all: [SettingsPane] = [
        .init("Wi-Fi", "com.apple.wifi-settings-extension", "wifi", "wlan network internet"), .init("Bluetooth", "com.apple.BluetoothSettings", "dot.radiowaves.left.and.right", "headphones pair"),
        .init("Network", "com.apple.Network-Settings.extension", "network", "ethernet dns proxy firewall"), .init("VPN", "com.apple.NetworkExtensionSettingsUI.NESettingsUIExtension", "network.badge.shield.half.filled", ""),
        .init("Notifications", "com.apple.Notifications-Settings.extension", "bell.badge", "alerts banners"), .init("Sound", "com.apple.Sound-Settings.extension", "speaker.wave.3", "audio volume output input microphone"),
        .init("Focus", "com.apple.Focus-Settings.extension", "moon", "do not disturb"), .init("Screen Time", "com.apple.Screen-Time-Settings.extension", "hourglass", "limits"),
        .init("General", "com.apple.systempreferences.GeneralSettings", "gear", ""), .init("About This Mac", "com.apple.SystemProfiler.AboutExtension", "info.circle", "serial version"),
        .init("Software Update", "com.apple.Software-Update-Settings.extension", "arrow.triangle.2.circlepath", "upgrade macos"), .init("Storage", "com.apple.settings.Storage", "internaldrive", "disk space"),
        .init("AirDrop & Handoff", "com.apple.AirDrop-Handoff-Settings.extension", "airplayaudio", "continuity airplay"), .init("Login Items & Extensions", "com.apple.LoginItems-Settings.extension", "list.bullet.rectangle", "startup background"),
        .init("Language & Region", "com.apple.Localization-Settings.extension", "globe", "locale format"), .init("Date & Time", "com.apple.Date-Time-Settings.extension", "calendar.badge.clock", "timezone clock"),
        .init("Sharing", "com.apple.Sharing-Settings.extension", "square.and.arrow.up", "file sharing ssh remote login screen sharing"), .init("Time Machine", "com.apple.Time-Machine-Settings.extension", "clock.arrow.circlepath", "backup"),
        .init("Transfer or Reset", "com.apple.Transfer-Reset-Settings.extension", "arrow.counterclockwise", "erase"), .init("Startup Disk", "com.apple.Startup-Disk-Settings.extension", "externaldrive", "boot"),
        .init("Appearance", "com.apple.Appearance-Settings.extension", "circle.lefthalf.filled", "dark mode light accent colour"), .init("Accessibility", "com.apple.Accessibility-Settings.extension", "accessibility", "zoom voiceover reduce motion"),
        .init("Control Center", "com.apple.ControlCenter-Settings.extension", "switch.2", "menu bar"), .init("Spotlight", "com.apple.Spotlight-Settings.extension", "magnifyingglass", "search indexing"),
        .init("Siri", "com.apple.Siri-Settings.extension", "mic.circle", "apple intelligence"), .init("Privacy & Security", "com.apple.settings.PrivacySecurity.extension", "hand.raised", "permissions gatekeeper filevault"),
        .init("Desktop & Dock", "com.apple.Desktop-Settings.extension", "dock.rectangle", "mission control stage manager hot corners"), .init("Displays", "com.apple.Displays-Settings.extension", "display", "monitor resolution night shift arrangement"),
        .init("Wallpaper", "com.apple.Wallpaper-Settings.extension", "photo", "background screen saver"), .init("Battery", "com.apple.Battery-Settings.extension", "battery.100", "energy power"),
        .init("Lock Screen", "com.apple.Lock-Screen-Settings.extension", "lock.display", "password sleep"), .init("Touch ID & Password", "com.apple.Touch-ID-Settings.extension", "touchid", "fingerprint"),
        .init("Users & Groups", "com.apple.Users-Groups-Settings.extension", "person.2", "account login"), .init("Internet Accounts", "com.apple.Internet-Accounts-Settings.extension", "at", "mail google icloud"),
        .init("Game Center", "com.apple.Game-Center-Settings.extension", "gamecontroller", ""), .init("Wallet & Apple Pay", "com.apple.WalletSettingsExtension", "wallet.pass", "cards"),
        .init("Keyboard", "com.apple.Keyboard-Settings.extension", "keyboard", "shortcuts input source dictation text replacement"), .init("Mouse", "com.apple.Mouse-Settings.extension", "computermouse", "scroll tracking"),
        .init("Trackpad", "com.apple.Trackpad-Settings.extension", "rectangle.and.hand.point.up.left", "gestures tap click"), .init("Printers & Scanners", "com.apple.Print-Scan-Settings.extension", "printer", ""),
        .init("Apple Account", "com.apple.systempreferences.AppleIDSettings", "person.crop.circle", "icloud apple id"), .init("Device Management", "com.apple.Profiles-Settings.extension", "checkmark.seal", "profiles mdm"),
    ]
    private init(_ n: String, _ i: String, _ s: String, _ k: String) { name = n; id = i; icon = s; keywords = k.split(separator: " ").map(String.init) }
    var url: URL { URL(string: "x-apple.systempreferences:\(id)")! }
}

enum AppIndex {
    struct App: Sendable, Equatable { let path: String; let name: String; let alternate: String }
    static let roots = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications", "/System/Library/CoreServices/Applications"]
    static let extras = ["/System/Library/CoreServices/Finder.app", "/System/Library/CoreServices/Screen Sharing.app"]
    /// Walks two folder levels (Utilities, vendor folders). Call off the main thread.
    static func scan(_ roots: [String] = roots, extras: [String] = extras) -> [App] {
        let fm = FileManager.default
        var out: [App] = [], seen = Set<String>()
        func add(_ p: String) {
            guard seen.insert((p as NSString).resolvingSymlinksInPath).inserted else { return }
            let file = ((p as NSString).lastPathComponent as NSString).deletingPathExtension
            var shown = fm.displayName(atPath: p); if shown.hasSuffix(".app") { shown.removeLast(4) }
            out.append(App(path: p, name: shown, alternate: file))
        }
        func walk(_ dir: String, _ depth: Int) {
            for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !n.hasPrefix(".") {
                let p = dir + "/" + n
                if n.hasSuffix(".app") { add(p) }
                else if depth > 0, (n as NSString).pathExtension.isEmpty { var d: ObjCBool = false; if fm.fileExists(atPath: p, isDirectory: &d), d.boolValue { walk(p, depth - 1) } }
            }
        }
        roots.forEach { walk($0, 2) }
        extras.filter(fm.fileExists).forEach(add)
        return out
    }
}

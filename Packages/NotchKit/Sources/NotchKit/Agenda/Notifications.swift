import SwiftUI
import AppKit
@preconcurrency import ApplicationServices
import QoLCore

/// Minimal view of an accessibility element, so reading a banner can be tested without one.
protocol BannerNode {
    var role: String { get }
    var subrole: String { get }
    var identifier: String { get }
    var value: String { get }
    var label: String { get }
    var children: [BannerNode] { get }
}

struct BannerContent: Equatable {
    var app = "", title = "", subtitle = "", body = ""
    static let subroles: Set<String> = ["AXNotificationCenterBanner", "AXNotificationCenterAlert"]

    /// All banners below `n`, not deeper than Notification Center nests them.
    static func find(_ n: BannerNode, depth: Int = 0) -> [BannerNode] {
        if subroles.contains(n.subrole) { return [n] }
        return depth > 8 ? [] : n.children.flatMap { find($0, depth: depth + 1) }
    }
    static func read(_ n: BannerNode) -> BannerContent? {
        var c = BannerContent(), loose: [String] = []
        func walk(_ x: BannerNode, _ d: Int) {
            if x.role == "AXStaticText", !x.value.isEmpty {
                switch x.identifier { case "title": c.title = x.value; case "subtitle": c.subtitle = x.value; case "body": c.body = x.value; default: loose.append(x.value) }
            }
            if d < 6 { x.children.forEach { walk($0, d + 1) } }
        }
        walk(n, 0)
        if c.title.isEmpty, !loose.isEmpty { c.title = loose.removeFirst() }
        if c.body.isEmpty { c.body = loose.joined(separator: " ") }
        // The banner's own label starts with the app's name: "Messages, Anna, Hi!"
        if let r = n.label.range(of: ", ") { c.app = String(n.label[..<r.lowerBound]) }
        if c.app == c.title { c.app = "" }
        return c.title.isEmpty && c.body.isEmpty ? nil : c
    }
    /// Action that closes a banner. Custom actions are reported as "Name:Close\nTarget:…".
    static func closeAction(_ names: [String]) -> String? {
        let words = ["close", "clear", "schließen", "fermer", "cerrar", "chiudi", "sluit", "fechar", "stäng", "luk", "lukk", "閉じる", "关闭", "關閉"]
        return names.first { n in
            let name = (n.hasPrefix("Name:") ? n.dropFirst(5) : n[...]).prefix { !$0.isNewline }.lowercased()
            return words.contains { name == $0 || name.hasPrefix($0 + " ") }
        }
    }
}

private struct AXNode: BannerNode {
    let el: AXUIElement
    private func attr(_ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(el, a as CFString, &v) == .success ? v : nil }
    var role: String { attr(kAXRoleAttribute) as? String ?? "" }
    var subrole: String { attr(kAXSubroleAttribute) as? String ?? "" }
    var identifier: String { attr("AXIdentifier") as? String ?? "" }
    var value: String { attr(kAXValueAttribute) as? String ?? "" }
    var label: String { attr(kAXDescriptionAttribute) as? String ?? "" }
    var children: [BannerNode] { (attr(kAXChildrenAttribute) as? [AXUIElement] ?? []).map(AXNode.init) }
}

@MainActor
final class NotchNotificationsFeature: Feature {
    struct Entry: Identifiable { let id = UUID(); var content: BannerContent; var at: Date }
    @Published private(set) var recent: [Entry] = []
    @Setting("notch-notifications.dismiss") var dismissOriginal = false
    @Setting("notch-notifications.preview") var showText = true
    @Setting("notch-notifications.seconds") var seconds = 5.0
    private var observer: AXObserver?
    private var app: AXUIElement?
    private var launch: NSObjectProtocol?
    private let queue = DispatchQueue(label: "qol.notch.notifications")
    private var lastShown: (BannerContent, Date)?
    private static let bundle = "com.apple.notificationcenterui"

    init() {
        super.init(FeatureInfo(id: "notch-notifications", title: "Notifications in the Notch", summary: "Repeats notifications from other apps in the notch as they arrive. Nothing is stored on disk or sent anywhere.",
                               icon: "bell.badge", category: .notch, maturity: .beta, permissions: [.accessibility], keywords: ["alerts", "banner", "messages"],
                               limitations: "macOS has no way for apps to receive other apps' notifications, so this reads the banner macOS draws, using Accessibility. Only banners that appear on screen are seen: nothing during a Focus, with banners off, or with previews hidden. The original shows for a moment even when it is closed automatically, and closing does not work in every system language. A macOS update can break this."))
    }
    override func start() throws {
        launch = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated { if id == Self.bundle { self?.detach(); self?.attach() } }
        }
        attach()
        if observer == nil, !Settings.isTesting { throw FeatureError("Notification Center is not running or does not answer.") }
    }
    override func stop() {
        if let launch { NSWorkspace.shared.notificationCenter.removeObserver(launch) }
        launch = nil; detach(); recent = []; lastShown = nil
        LiveActivities.shared.end("notification")
    }
    private func attach() {
        guard !Settings.isTesting, let p = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle).first else { return }
        let el = AXUIElementCreateApplication(p.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.5)
        var o: AXObserver?
        guard AXObserverCreate(p.processIdentifier, { _, element, _, ctx in
            guard let ctx else { return }
            let f = Unmanaged<NotchNotificationsFeature>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { f.appeared(element) }
        }, &o) == .success, let o else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(o, el, kAXWindowCreatedNotification as CFString, me) == .success else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
        observer = o; app = el
    }
    private func detach() {
        if let o = observer, let app {
            AXObserverRemoveNotification(o, app, kAXWindowCreatedNotification as CFString)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
        }
        observer = nil; app = nil
    }

    private func appeared(_ window: AXUIElement) {
        let dismiss = dismissOriginal
        // The text arrives slightly after the window; AX calls can block, so stay off the main thread.
        queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            AXUIElementSetMessagingTimeout(window, 0.5)
            var banners = BannerContent.find(AXNode(el: window))
            if banners.isEmpty { Thread.sleep(forTimeInterval: 0.25); banners = BannerContent.find(AXNode(el: window)) }
            let found = banners.compactMap { b in BannerContent.read(b).map { (b, $0) } }
            guard let (node, content) = found.first else { return }
            if dismiss, let el = (node as? AXNode)?.el {
                var names: CFArray?
                if AXUIElementCopyActionNames(el, &names) == .success, let a = BannerContent.closeAction(names as? [String] ?? []) { AXUIElementPerformAction(el, a as CFString) }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(content) } }
        }
    }
    func show(_ c: BannerContent) {
        guard observer != nil || Settings.isTesting else { return }
        if let l = lastShown, l.0 == c, Date().timeIntervalSince(l.1) < 2 { return }
        lastShown = (c, .now)
        recent.insert(Entry(content: c, at: .now), at: 0); if recent.count > 30 { recent.removeLast() }
        LiveActivities.shared.post(Self.activity(c, showText: showText), for: seconds)
    }
    static func icon(for app: String) -> NSImage? {
        guard !app.isEmpty else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.localizedName == app }?.icon
    }
    static func activity(_ c: BannerContent, showText: Bool) -> LiveActivity {
        let text = [c.subtitle, c.body].filter { !$0.isEmpty }.joined(separator: " – ")
        return LiveActivity(id: "notification", kind: .notification, title: c.app.isEmpty ? c.title : c.app, subtitle: showText ? [c.app.isEmpty ? "" : c.title, text].filter { !$0.isEmpty }.joined(separator: ": ") : "", leadingWidth: 22, trailingWidth: 22, tab: "notch-notifications.page", tint: Ink.blue) {
            NotificationIcon(app: c.app, size: 19)
        } trailing: { Circle().fill(Ink.blue).frame(width: 7, height: 7) }
        .detail(CGSize(width: 330, height: showText ? 48 : 30)) {
            VStack(alignment: .leading, spacing: 1) {
                Text(showText ? c.title : "New notification").font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if showText { Text(text.isEmpty ? c.app : text).font(.system(size: 12)).foregroundStyle(Ink.secondary).lineLimit(1) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
        }
    }
    func clear() { recent = [] }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "notch-notifications.page", title: "Notifications", icon: "bell.fill", size: .page) { NotificationsPage(f: self) }] }
    override var settingsView: AnyView? { AnyView(NotificationSettings(f: self)) }
}

private struct NotificationSettings: View {
    @ObservedObject var f: NotchNotificationsFeature
    var body: some View {
        SettingsGroup("Notifications") {
            SettingsRow("Show sender and text") { Toggle("", isOn: $f.showText).toggleStyle(.switch) }
            SettingsRow("Close the macOS banner", detail: "It also leaves Notification Center.") { Toggle("", isOn: $f.dismissOriginal).toggleStyle(.switch) }
            SliderRow("Stay for", value: $f.seconds, in: 2...12) { String(format: "%.0f s", $0) }
        }
    }
}

struct NotificationIcon: View {
    let app: String; var size: CGFloat
    var body: some View {
        if let i = NotchNotificationsFeature.icon(for: app) { Image(nsImage: i).resizable().frame(width: size, height: size) }
        else { Image(systemName: "bell.fill").font(.system(size: size * 0.62, weight: .semibold)).foregroundStyle(Ink.blue) }
    }
}

struct NotificationsPage: View {
    @ObservedObject var f: NotchNotificationsFeature
    var body: some View {
        if f.recent.isEmpty { EmptyHint(icon: "bell", title: "No notifications yet", detail: "Banners that appear while this is on are listed here until you quit.") }
        else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(f.recent) { e in
                        HStack(spacing: 10) {
                            NotificationIcon(app: e.content.app, size: 26).frame(width: 28)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(e.content.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                Text([e.content.subtitle, e.content.body].filter { !$0.isEmpty }.joined(separator: " – ")).notchCaption().lineLimit(1)
                            }
                            Spacer()
                            Text(e.at, format: .dateTime.hour().minute()).notchCaption()
                        }.padding(.horizontal, 10).frame(height: 42).notchCard(11)
                    }
                }
            }.scrollIndicators(.never)
            .overlay(alignment: .bottomTrailing) { Button("Clear", action: f.clear).buttonStyle(PillButtonStyle()).background(.black, in: .capsule) }
        }
    }
}

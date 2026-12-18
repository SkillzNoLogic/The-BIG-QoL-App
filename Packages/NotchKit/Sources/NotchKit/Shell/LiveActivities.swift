import SwiftUI
import Combine

/// Something happening now, shown on both sides of the closed notch.
@MainActor
struct LiveActivity: Identifiable {
    enum Kind: String, CaseIterable, Identifiable, Codable {
        case toast, hud, device, notification, battery, meeting, timer, calendar, music, pet, external
        var id: String { rawValue }
        var title: String {
            switch self {
            case .toast: "Messages from this app"; case .hud: "Volume and brightness"; case .device: "Headphones connecting"; case .notification: "Notifications"
            case .battery: "Charging"; case .meeting: "Calls"; case .timer: "Timers and breaks"; case .calendar: "Upcoming events"
            case .music: "Now playing"; case .pet: "Pet"; case .external: "Other modules"
            }
        }
        /// Higher wins.
        nonisolated var priority: Int {
            switch self {
            case .toast: 100; case .hud: 90; case .device: 85; case .notification: 80; case .battery: 70; case .external: 65
            case .meeting: 60; case .timer: 50; case .calendar: 45; case .music: 40; case .pet: 5
            }
        }
    }
    let id: String
    let kind: Kind
    /// Spoken by VoiceOver and shown while peeking.
    var title: String
    var subtitle = ""
    var leadingWidth: CGFloat = 24
    var trailingWidth: CGFloat = 24
    /// Row below the strip.
    var detailSize: CGSize?
    /// Tab that a click opens.
    var tab: String?
    var tint: Color = .white
    var leading: () -> AnyView
    var trailing: () -> AnyView
    var detail: (() -> AnyView)?
    /// One line used instead of the wings and the detail row where no camera splits the strip.
    var inline: (width: CGFloat, view: () -> AnyView)?

    init<L: View, T: View>(id: String, kind: Kind, title: String, subtitle: String = "", leadingWidth: CGFloat = 24, trailingWidth: CGFloat = 24,
                           tab: String? = nil, tint: Color = .white, @ViewBuilder leading: @escaping () -> L, @ViewBuilder trailing: @escaping () -> T) {
        self.id = id; self.kind = kind; self.title = title; self.subtitle = subtitle
        self.leadingWidth = leadingWidth; self.trailingWidth = trailingWidth; self.tab = tab; self.tint = tint
        self.leading = { AnyView(leading()) }; self.trailing = { AnyView(trailing()) }
    }
    func detail<D: View>(_ size: CGSize, @ViewBuilder _ view: @escaping () -> D) -> LiveActivity {
        var c = self; c.detailSize = size; c.detail = { AnyView(view()) }; return c
    }
}

/// In-module API: features post, update and end activities here. Draws nothing itself.
@MainActor
final class LiveActivities: ObservableObject {
    static let shared = LiveActivities()
    @Published private(set) var all: [LiveActivity] = []
    private var expiry: [String: DispatchWorkItem] = [:]
    private var stamp: [String: Int] = [:]
    private var counter = 0

    /// Adds or replaces. With `seconds` it goes away by itself.
    func post(_ a: LiveActivity, for seconds: Double? = nil) {
        expiry.removeValue(forKey: a.id)?.cancel()
        if let i = all.firstIndex(where: { $0.id == a.id }) { all[i] = a }
        else { counter += 1; stamp[a.id] = counter; all.append(a) }
        guard let seconds else { return }
        let id = a.id
        let w = DispatchWorkItem { [weak self] in self?.end(id) }
        expiry[id] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }
    func end(_ id: String) {
        expiry.removeValue(forKey: id)?.cancel()
        stamp[id] = nil
        if all.contains(where: { $0.id == id }) { all.removeAll { $0.id == id } }
    }
    func contains(_ id: String) -> Bool { all.contains { $0.id == id } }

    /// Highest priority first; newer first within a kind.
    func ranked(hiding: Set<LiveActivity.Kind>) -> [LiveActivity] {
        all.filter { !hiding.contains($0.kind) }
            .sorted { ($0.kind.priority, stamp[$0.id] ?? 0) > ($1.kind.priority, stamp[$1.id] ?? 0) }
    }
}

/// Lets sibling modules show an activity without importing NotchKit:
/// post `Notification.Name("qol.liveActivity")` with userInfo `id`, `title`, and optionally
/// `icon` (SF Symbol), `detail` (short trailing text), `since` (Date, shows a running clock), `seconds`, or `end: true`.
@MainActor
final class ActivityBridge {
    static let name = Notification.Name("qol.liveActivity")
    private var token: NSObjectProtocol?
    private var ids = Set<String>()
    func start() {
        token = NotificationCenter.default.addObserver(forName: Self.name, object: nil, queue: .main) { [weak self] n in
            let info = n.userInfo ?? [:]
            MainActor.assumeIsolated { self?.handle(info) }
        }
    }
    func stop() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil; ids.forEach(LiveActivities.shared.end); ids = []
    }
    func handle(_ info: [AnyHashable: Any]) {
        guard let raw = info["id"] as? String else { return }
        let id = "ext.\(raw)"
        if info["end"] as? Bool == true { ids.remove(id); LiveActivities.shared.end(id); return }
        guard let title = info["title"] as? String else { return }
        let icon = info["icon"] as? String ?? "circle.fill", detail = info["detail"] as? String ?? "", since = info["since"] as? Date
        ids.insert(id)
        LiveActivities.shared.post(LiveActivity(id: id, kind: .external, title: title, subtitle: detail, leadingWidth: 22, trailingWidth: since != nil ? 46 : 60, tint: .red) {
            Image(systemName: icon).foregroundStyle(.red)
        } trailing: {
            if let since { Text(since, style: .timer).monospacedDigit() } else { Text(detail).lineLimit(1) }
        }, for: info["seconds"] as? Double)
    }
}

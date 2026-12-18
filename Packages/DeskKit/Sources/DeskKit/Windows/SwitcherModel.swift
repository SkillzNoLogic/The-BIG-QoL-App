import Foundation
import CoreGraphics

/// State of the open switcher. Pure: the feature feeds it keys and performs the returned effect.
struct SwitcherModel: Equatable {
    enum Effect: Equatable { case none, commit, cancel, close(CGWindowID), minimize(CGWindowID), quit(pid_t) }
    enum Key: Equatable { case next, previous, up, down, enter, escape, backspace, character(String) }

    private(set) var items: [WindowItem]
    private(set) var filter = ""
    private(set) var selectedID: CGWindowID?
    /// Opened by holding the shortcut (letting go switches) or by a click or the launcher (stays open).
    var sticky: Bool
    var columns = 4

    init(items: [WindowItem], sticky: Bool = false, backwards: Bool = false, frontID: CGWindowID? = nil, startOnCurrent: Bool = false) {
        self.items = items; self.sticky = sticky
        // The current window is first in the list, so start on the next one.
        let onFront = !startOnCurrent && (frontID == nil || items.first?.id == frontID)
        selectedID = backwards ? items.last?.id : (onFront && items.count > 1 ? items[1].id : items.first?.id)
    }

    var visible: [WindowItem] { Self.filter(items, filter) }
    var selected: WindowItem? { visible.first { $0.id == selectedID } ?? visible.first }

    /// Every word must appear in the app name or title. App-name prefix matches come first, order is otherwise kept.
    static func filter(_ items: [WindowItem], _ q: String) -> [WindowItem] {
        let words = q.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return items }
        let o: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let hits = items.filter { i in words.allSatisfy { w in i.app.range(of: w, options: o) != nil || i.title.range(of: w, options: o) != nil } }
        let first = { (i: WindowItem) in i.app.range(of: words[0], options: o.union(.anchored)) != nil }
        return hits.filter(first) + hits.filter { !first($0) }
    }

    mutating func select(_ id: CGWindowID) { selectedID = id }
    private mutating func move(_ d: Int, wrap: Bool = true) {
        let v = visible
        guard !v.isEmpty else { return }
        let i = v.firstIndex { $0.id == selectedID } ?? 0
        let n = i + d
        if !wrap, !v.indices.contains(n) { return }
        selectedID = v[((n % v.count) + v.count) % v.count].id
    }
    private mutating func setFilter(_ s: String) { filter = s; selectedID = visible.first?.id }

    /// `held`: the opening modifier is still down; `command`: ⌘ is down.
    mutating func handle(_ k: Key, held: Bool = false, command: Bool = false) -> Effect {
        switch k {
        case .next: move(1)
        case .previous: move(-1)
        case .up: move(-columns, wrap: false)
        case .down: move(columns, wrap: false)
        case .enter: return selected == nil ? .cancel : .commit
        case .escape:
            if filter.isEmpty { return .cancel }
            setFilter("")
        case .backspace: if !filter.isEmpty { setFilter(String(filter.dropLast())) }
        case .character(let c):
            // W, Q and M act while the shortcut is held (or with ⌘), until a filter has been started.
            if command || (held && !sticky && filter.isEmpty), let s = selected {
                switch c.lowercased() {
                case "w": return .close(s.id)
                case "q": return .quit(s.pid)
                case "m": return .minimize(s.id)
                default: if command { return .none }
                }
            }
            // A leading space or slash starts a filter that may itself begin with W, Q or M.
            if filter.isEmpty, c == "/" || c == " " { filter = " "; return .none }
            setFilter(filter + c)
        }
        return .none
    }

    mutating func remove(window id: CGWindowID) { drop { $0.id == id } }
    mutating func remove(app pid: pid_t) { drop { $0.pid == pid } }
    private mutating func drop(_ gone: (WindowItem) -> Bool) {
        let v = visible, i = v.firstIndex { $0.id == selectedID } ?? 0
        items.removeAll(where: gone)
        let left = visible
        if !left.contains(where: { $0.id == selectedID }) { selectedID = left.isEmpty ? nil : left[min(i, left.count - 1)].id }
    }
    mutating func toggleMinimized(_ id: CGWindowID) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].minimized.toggle() }
    }
}

/// Order of the switcher's windows.
enum SwitcherOrder: String, CaseIterable, Codable, Identifiable {
    case recent, groupedByApp, appName, title
    var id: String { rawValue }
    var title: String {
        switch self { case .recent: "Most recently used"; case .groupedByApp: "Grouped by app"; case .appName: "App name"; case .title: "Window title" }
    }
    /// `items` arrive front to back. Stable: equal keys keep that order.
    func apply(_ items: [WindowItem]) -> [WindowItem] {
        switch self {
        case .recent: return items
        case .groupedByApp:
            var rank: [pid_t: Int] = [:]
            for i in items where rank[i.pid] == nil { rank[i.pid] = rank.count }
            return items.enumerated().sorted { (rank[$0.element.pid]!, $0.offset) < (rank[$1.element.pid]!, $1.offset) }.map(\.element)
        case .appName:
            return items.enumerated().sorted { a, b in
                let c = a.element.app.localizedStandardCompare(b.element.app)
                return c == .orderedSame ? a.offset < b.offset : c == .orderedAscending
            }.map(\.element)
        case .title:
            func t(_ i: WindowItem) -> String { i.title.isEmpty ? i.app : i.title }
            return items.enumerated().sorted { a, b in
                let c = t(a.element).localizedStandardCompare(t(b.element))
                return c == .orderedSame ? a.offset < b.offset : c == .orderedAscending
            }.map(\.element)
        }
    }
}

import Foundation

enum NotchPhase: Int, Comparable {
    case closed, peek, expanded
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Decides when the notch opens and closes. No timers or views here: it returns what to schedule.
struct NotchMachine: Equatable {
    struct Config: Equatable {
        var peekOnHover = true
        var expandOnHover = true
        var hoverDelay = 0.35
        var closeDelay = 0.25
        /// A click on the closed notch opens it.
        var openOnClick = true
        /// A two-finger swipe down on the closed notch opens it.
        var openOnSwipe = true
    }
    enum Event: Equatable {
        case hoverIn, hoverOut
        /// The pointer rested long enough / has been away long enough.
        case dwell, grace
        case click, swipeDown, swipeUp, toggle, open, close, clickOutside
        case dragIn, dragOut, dropped
    }
    enum Effect: Equatable { case startDwell(Double), startGrace(Double), cancelTimers, haptic }

    private(set) var phase = NotchPhase.closed
    private(set) var hovering = false
    /// Opened from the keyboard: the pointer being elsewhere must not close it.
    private(set) var pinned = false
    private(set) var dragging = false

    mutating func handle(_ e: Event, _ c: Config = Config()) -> [Effect] {
        switch e {
        case .hoverIn:
            guard !hovering else { return [] }
            hovering = true
            guard phase != .expanded else { pinned = false; return [.cancelTimers] }
            var fx: [Effect] = [.cancelTimers]
            if c.peekOnHover, phase == .closed { phase = .peek; fx.append(.haptic) }
            if c.expandOnHover { fx.append(.startDwell(c.hoverDelay)) }
            return fx
        case .hoverOut:
            guard hovering else { return [] }
            hovering = false
            if phase == .closed || pinned || dragging { return [.cancelTimers] }
            return [.cancelTimers, .startGrace(phase == .peek ? min(0.12, c.closeDelay) : c.closeDelay)]
        case .dwell:
            guard hovering, phase != .expanded, c.expandOnHover else { return [] }
            phase = .expanded
            return [.haptic]
        case .grace:
            guard !hovering, !pinned, !dragging, phase != .closed else { return [] }
            phase = .closed
            return []
        case .click, .swipeDown:
            guard phase != .expanded, e == .click ? c.openOnClick : c.openOnSwipe else { return [] }
            phase = .expanded
            return [.cancelTimers, .haptic]
        case .open:
            pinned = !hovering; phase = .expanded
            return [.cancelTimers]
        case .toggle:
            return handle(phase == .expanded ? .close : .open, c)
        case .swipeUp, .close, .clickOutside:
            guard phase != .closed else { return [] }
            phase = .closed; pinned = false; dragging = false
            return [.cancelTimers]
        case .dragIn:
            guard !dragging else { return [] }
            dragging = true
            let was = phase; phase = .expanded
            return was == .expanded ? [.cancelTimers] : [.cancelTimers, .haptic]
        case .dragOut:
            guard dragging else { return [] }
            dragging = false
            return hovering || pinned ? [] : [.startGrace(0.45)]
        case .dropped:
            dragging = false
            // Leave it open long enough to see where the file went.
            return hovering || pinned ? [.haptic] : [.haptic, .startGrace(1.4)]
        }
    }
}

/// User's order and hidden set for widgets or tabs, merged with whatever is available right now.
struct Arrangement: Codable, Equatable {
    var order: [String] = []
    var hidden: Set<String> = []

    /// Known ids in the saved order, then new ones in their natural order.
    func sorted(_ available: [String]) -> [String] {
        let set = Set(available), known = order.filter(set.contains)
        let k = Set(known)
        return known + available.filter { !k.contains($0) }
    }
    func visible(_ available: [String]) -> [String] { sorted(available).filter { !hidden.contains($0) } }

    /// Ids that are currently unavailable (feature switched off) keep their place.
    mutating func move(_ id: String, before target: String?, among available: [String]) {
        guard id != target else { return }
        var full = order + sorted(available).filter { !order.contains($0) }
        guard let from = full.firstIndex(of: id) else { return }
        full.remove(at: from)
        let to = target.flatMap { full.firstIndex(of: $0) } ?? full.count
        full.insert(id, at: to)
        order = full
    }
    mutating func shift(_ id: String, by delta: Int, among available: [String]) {
        let v = visible(available)
        guard let i = v.firstIndex(of: id) else { return }
        let j = min(max(i + delta, 0), v.count - 1)
        guard i != j else { return }
        move(id, before: delta > 0 ? (j + 1 < v.count ? v[j + 1] : nil) : v[j], among: available)
    }
}

/// Places 1- and 2-column tiles into rows. Keeps the user's order, fills holes with later tiles.
enum GridPacker {
    static func rows(units: [Int], columns: Int) -> [[Int]] {
        var rows: [[Int]] = [], used: [Int] = []
        for (i, u) in units.enumerated() {
            let u = min(max(1, u), columns)
            if let r = used.firstIndex(where: { $0 + u <= columns }) { rows[r].append(i); used[r] += u }
            else { rows.append([i]); used.append(u) }
        }
        return rows
    }
    /// Frames in a top-left coordinate space. Rows that are not full are stretched to the full width.
    static func frames(units: [Int], columns: Int, width: CGFloat, height: CGFloat, gap: CGFloat) -> [CGRect] {
        var out = [CGRect](repeating: .zero, count: units.count)
        for (r, row) in rows(units: units, columns: columns).enumerated() {
            let total = CGFloat(row.reduce(0) { $0 + min(max(1, units[$1]), columns) })
            let col = (width - gap * (total - 1)) / total
            var x: CGFloat = 0
            for i in row {
                let u = CGFloat(min(max(1, units[i]), columns))
                let w = col * u + gap * (u - 1)
                out[i] = CGRect(x: x, y: CGFloat(r) * (height + gap), width: w, height: height)
                x += w + gap
            }
        }
        return out
    }
}

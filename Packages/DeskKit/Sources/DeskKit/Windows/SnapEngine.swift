import AppKit
import QoLCore

/// A display in global top-left coordinates (the ones AX and Core Graphics use).
struct ScreenInfo: Equatable, Identifiable {
    var id: CGDirectDisplayID, frame: CGRect, visible: CGRect
}

enum SnapMath {
    /// Cocoa (bottom-left origin) <-> AX (top-left origin). Symmetric. `primaryHeight` is the height of the screen at (0,0).
    static func flip(_ r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
    static func flip(_ p: CGPoint, primaryHeight: CGFloat) -> CGPoint { CGPoint(x: p.x, y: primaryHeight - p.y) }

    static func fit(_ s: CGSize, in box: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return .zero }
        let k = min(box.width / s.width, box.height / s.height, 1)
        return CGSize(width: s.width * k, height: s.height * k)
    }

    /// Display holding most of the window, else the nearest one.
    static func screen(for r: CGRect, in screens: [ScreenInfo]) -> ScreenInfo? {
        func area(_ s: ScreenInfo) -> CGFloat { let i = s.frame.intersection(r); return i.isNull ? 0 : i.width * i.height }
        if let best = screens.max(by: { area($0) < area($1) }), area(best) > 0 { return best }
        return screens.min { distance(r.center, $0.frame) < distance(r.center, $1.frame) }
    }
    static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }
    /// Left to right, then top to bottom; wraps around.
    static func neighbour(of s: ScreenInfo, in screens: [ScreenInfo], offset: Int) -> ScreenInfo? {
        let o = screens.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
        guard o.count > 1, let i = o.firstIndex(where: { $0.id == s.id }) else { return nil }
        return o[((i + offset) % o.count + o.count) % o.count]
    }
    /// Keeps the relative position and size when changing display.
    static func transfer(_ r: CGRect, from a: CGRect, to b: CGRect) -> CGRect {
        guard a.width > 0, a.height > 0 else { return b }
        let w = min(r.width / a.width, 1) * b.width, h = min(r.height / a.height, 1) * b.height
        return clamp(CGRect(x: b.minX + (r.minX - a.minX) / a.width * b.width, y: b.minY + (r.minY - a.minY) / a.height * b.height,
                            width: w, height: h), to: b).integral
    }
    /// Moves (and if needed shrinks) a rectangle so that it lies inside `b`.
    static func clamp(_ r: CGRect, to b: CGRect) -> CGRect {
        let w = min(r.width, b.width), h = min(r.height, b.height)
        return CGRect(x: min(max(r.minX, b.minX), b.maxX - w), y: min(max(r.minY, b.minY), b.maxY - h), width: w, height: h)
    }
    /// An app may refuse to become as small as asked. Keeps the outer edge where it belongs; nil when nothing needs moving.
    static func corrected(actual: CGRect, wanted: CGRect, visible: CGRect) -> CGPoint? {
        guard abs(actual.width - wanted.width) > 2 || abs(actual.height - wanted.height) > 2 else { return nil }
        var o = wanted.origin
        if wanted.midX > visible.midX + 1 { o.x = wanted.maxX - actual.width }
        else if abs(wanted.midX - visible.midX) <= 1 { o.x = wanted.midX - actual.width / 2 }
        if wanted.midY > visible.midY + 1 { o.y = wanted.maxY - actual.height }
        o.x = max(min(o.x, visible.maxX - actual.width), visible.minX)
        o.y = max(min(o.y, visible.maxY - actual.height), visible.minY)
        o = CGPoint(x: o.x.rounded(), y: o.y.rounded())
        return o == actual.origin ? nil : o
    }
}

extension CGRect { var center: CGPoint { CGPoint(x: midX, y: midY) } }

enum SnapAction: String, CaseIterable, Codable {
    case left, right, top, bottom
    case topLeft, topRight, bottomLeft, bottomRight
    case firstThird, centerThird, lastThird, firstTwoThirds, lastTwoThirds
    case maximize, almostMaximize, center, restore, nextDisplay, previousDisplay

    var title: String {
        switch self {
        case .left: "Left Half"; case .right: "Right Half"; case .top: "Top Half"; case .bottom: "Bottom Half"
        case .topLeft: "Top Left Quarter"; case .topRight: "Top Right Quarter"
        case .bottomLeft: "Bottom Left Quarter"; case .bottomRight: "Bottom Right Quarter"
        case .firstThird: "First Third"; case .centerThird: "Center Third"; case .lastThird: "Last Third"
        case .firstTwoThirds: "First Two Thirds"; case .lastTwoThirds: "Last Two Thirds"
        case .maximize: "Maximize"; case .almostMaximize: "Almost Maximize"; case .center: "Center"
        case .restore: "Restore Size"; case .nextDisplay: "Next Display"; case .previousDisplay: "Previous Display"
        }
    }
    var icon: String {
        switch self {
        case .left, .firstTwoThirds: "rectangle.lefthalf.filled"
        case .right, .lastTwoThirds: "rectangle.righthalf.filled"
        case .top: "rectangle.tophalf.filled"; case .bottom: "rectangle.bottomhalf.filled"
        case .topLeft: "rectangle.inset.topleft.filled"; case .topRight: "rectangle.inset.topright.filled"
        case .bottomLeft: "rectangle.inset.bottomleft.filled"; case .bottomRight: "rectangle.inset.bottomright.filled"
        case .firstThird: "rectangle.leadingthird.inset.filled"; case .centerThird: "rectangle.center.inset.filled"
        case .lastThird: "rectangle.trailingthird.inset.filled"
        case .maximize: "rectangle.fill"; case .almostMaximize: "rectangle.inset.filled"; case .center: "rectangle.center.inset.filled"
        case .restore: "arrow.uturn.backward"; case .nextDisplay: "arrow.right.to.line"; case .previousDisplay: "arrow.left.to.line"
        }
    }
    var hotkey: Hotkey? {
        let m: NSEvent.ModifierFlags = [.control, .option]
        switch self {
        case .left: return Hotkey(123, m); case .right: return Hotkey(124, m)
        case .bottom: return Hotkey(125, m); case .top: return Hotkey(126, m)
        case .topLeft: return Hotkey(32, m); case .topRight: return Hotkey(34, m)       // U I
        case .bottomLeft: return Hotkey(38, m); case .bottomRight: return Hotkey(40, m) // J K
        case .firstThird: return Hotkey(2, m); case .centerThird: return Hotkey(3, m); case .lastThird: return Hotkey(5, m) // D F G
        case .firstTwoThirds: return Hotkey(14, m); case .lastTwoThirds: return Hotkey(17, m) // E T
        case .maximize: return Hotkey(36, m); case .center: return Hotkey(8, m); case .restore: return Hotkey(51, m)
        case .nextDisplay: return Hotkey(124, [.control, .option, .command]); case .previousDisplay: return Hotkey(123, [.control, .option, .command])
        case .almostMaximize: return nil
        }
    }
}

/// Pure layout: which rectangle does an action give on a display?
struct SnapEngine: Equatable {
    var gap: CGFloat = 0
    var almostFraction: CGFloat = 0.9
    /// Gap at the display edges. nil: the same as `gap`.
    var outer: CGFloat? = nil
    /// Sizes a half or quarter steps through on repeated presses.
    var sizes: [CGFloat] = SnapEngine.cycle
    static let cycle: [CGFloat] = [1 / 2, 2 / 3, 1 / 3]

    /// `step` counts repeated presses. nil for actions that depend on the window or other displays.
    func rect(_ a: SnapAction, in v: CGRect, step: Int = 0, current: CGRect = .zero) -> CGRect? {
        let s = sizes.isEmpty ? Self.cycle : sizes
        let f = s[step % s.count], t: CGFloat = 1 / 3
        let portrait = v.height > v.width
        func third(_ start: CGFloat, _ len: CGFloat) -> CGRect {
            portrait ? unit(0, start, 1, len, v) : unit(start, 0, len, 1, v)
        }
        switch a {
        case .left: return unit(0, 0, f, 1, v)
        case .right: return unit(1 - f, 0, f, 1, v)
        case .top: return unit(0, 0, 1, f, v)
        case .bottom: return unit(0, 1 - f, 1, f, v)
        case .topLeft: return unit(0, 0, f, 0.5, v)
        case .topRight: return unit(1 - f, 0, f, 0.5, v)
        case .bottomLeft: return unit(0, 0.5, f, 0.5, v)
        case .bottomRight: return unit(1 - f, 0.5, f, 0.5, v)
        case .firstThird: return third(0, t)
        case .centerThird: return third(t, t)
        case .lastThird: return third(2 * t, t)
        case .firstTwoThirds: return third(0, 2 * t)
        case .lastTwoThirds: return third(t, 2 * t)
        case .maximize: return unit(0, 0, 1, 1, v)
        case .almostMaximize:
            let m = (1 - almostFraction) / 2
            return unit(m, m, almostFraction, almostFraction, v)
        case .center:
            let w = min(current.width, v.width), h = min(current.height, v.height)
            return CGRect(x: (v.midX - w / 2).rounded(), y: (v.midY - h / 2).rounded(), width: w, height: h)
        case .restore, .nextDisplay, .previousDisplay: return nil
        }
    }
    static func cycles(_ a: SnapAction) -> Bool {
        [.left, .right, .top, .bottom, .topLeft, .topRight, .bottomLeft, .bottomRight].contains(a)
    }

    /// Full gap at the display edge, half a gap on shared edges, so neighbours end up one gap apart. Edges are
    /// rounded rather than sizes: adjacent windows never overlap or leave a hairline.
    private func unit(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ v: CGRect) -> CGRect {
        let e: CGFloat = 0.001, limit = min(v.width, v.height) / 8, g = min(gap, limit), o = min(outer ?? gap, limit)
        let l = (v.minX + x * v.width + (x < e ? o : g / 2)).rounded()
        let t = (v.minY + y * v.height + (y < e ? o : g / 2)).rounded()
        let r = (v.minX + (x + w) * v.width - (x + w > 1 - e ? o : g / 2)).rounded()
        let b = (v.minY + (y + h) * v.height - (y + h > 1 - e ? o : g / 2)).rounded()
        return CGRect(x: l, y: t, width: max(r - l, 1), height: max(b - t, 1))
    }

    /// What dropping a dragged window at `p` does.
    static func dropZone(_ p: CGPoint, screens: [ScreenInfo], edge: CGFloat = 6, corner: CGFloat = 140,
                         top: SnapTopEdge = .maximize, bottom: SnapBottomEdge = .thirds, corners: Bool = true) -> (SnapAction, ScreenInfo)? {
        // The display really holding the pointer first: on an edge shared by two displays the slack of one
        // would otherwise claim the first column or row of its neighbour.
        guard let s = screens.first(where: { $0.frame.contains(p) }) ?? screens.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(p) }) else { return nil }
        let f = s.frame
        let l = p.x - f.minX < edge, r = f.maxX - 1 - p.x < edge, t = p.y - f.minY < edge, b = f.maxY - 1 - p.y < edge
        guard l || r || t || b else { return nil }
        let c = corners ? corner : 0
        let nearTop = p.y - f.minY < c, nearBottom = f.maxY - p.y < c
        let nearLeft = p.x - f.minX < c, nearRight = f.maxX - p.x < c
        if l { return (nearTop ? .topLeft : nearBottom ? .bottomLeft : .left, s) }
        if r { return (nearTop ? .topRight : nearBottom ? .bottomRight : .right, s) }
        if t {
            if nearLeft { return (.topLeft, s) }
            if nearRight { return (.topRight, s) }
            switch top {
            case .maximize: return (.maximize, s)
            case .almostMaximize: return (.almostMaximize, s)
            case .topHalf: return (.top, s)
            case .nothing: return nil
            }
        }
        if nearLeft { return (.bottomLeft, s) }
        if nearRight { return (.bottomRight, s) }
        let x = (p.x - f.minX) / f.width
        switch bottom {
        case .thirds: return (x < 0.4 ? .firstThird : x > 0.6 ? .lastThird : .centerThird, s)
        case .bottomHalf: return (.bottom, s)
        case .nothing: return nil
        }
    }
}

/// What dropping on the top edge (away from the corners) does.
enum SnapTopEdge: String, CaseIterable, Codable, Identifiable {
    case maximize, almostMaximize, topHalf, nothing
    var id: String { rawValue }
    var title: String {
        switch self { case .maximize: "Maximize"; case .almostMaximize: "Almost maximize"; case .topHalf: "Top half"; case .nothing: "Nothing" }
    }
}
/// What dropping on the bottom edge (away from the corners) does.
enum SnapBottomEdge: String, CaseIterable, Codable, Identifiable {
    case thirds, bottomHalf, nothing
    var id: String { rawValue }
    var title: String { switch self { case .thirds: "Thirds"; case .bottomHalf: "Bottom half"; case .nothing: "Nothing" } }
}
/// Order of sizes on repeated presses.
enum SnapCycle: String, CaseIterable, Codable, Identifiable {
    case halfTwoThirdsThird, halfThirdTwoThirds, halfOnly
    var id: String { rawValue }
    var title: String {
        switch self { case .halfTwoThirdsThird: "½ → ⅔ → ⅓"; case .halfThirdTwoThirds: "½ → ⅓ → ⅔"; case .halfOnly: "½ only" }
    }
    var sizes: [CGFloat] {
        switch self { case .halfTwoThirdsThird: [1 / 2, 2 / 3, 1 / 3]; case .halfThirdTwoThirds: [1 / 2, 1 / 3, 2 / 3]; case .halfOnly: [1 / 2] }
    }
}

/// Remembers the size before snapping and how often an action was repeated.
struct SnapMemory {
    struct Entry { var original: CGRect, last: CGRect, action: SnapAction, step: Int, screen: CGDirectDisplayID }
    private(set) var entries: [CGWindowID: Entry] = [:]

    static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 12 && abs(a.minY - b.minY) < 12 && abs(a.width - b.width) < 12 && abs(a.height - b.height) < 12
    }
    /// Step for a new press: continues the cycle only when the window is still where we put it.
    func step(_ id: CGWindowID, _ a: SnapAction, current: CGRect, screen: CGDirectDisplayID, count: Int = SnapEngine.cycle.count) -> Int {
        guard SnapEngine.cycles(a), let e = entries[id], e.action == a, e.screen == screen, Self.close(e.last, current) else { return 0 }
        return (e.step + 1) % max(count, 1)
    }
    mutating func record(_ id: CGWindowID, _ a: SnapAction, step: Int, before: CGRect, result: CGRect, screen: CGDirectDisplayID) {
        // Moved by hand since the last snap? Then that newer frame is what "restore" means.
        let original = entries[id].flatMap { Self.close($0.last, before) ? $0.original : nil } ?? before
        entries[id] = Entry(original: original, last: result, action: a, step: step, screen: screen)
        if entries.count > 300 { entries = [id: entries[id]!] }
    }
    func original(_ id: CGWindowID) -> CGRect? { entries[id]?.original }
    func snapped(_ id: CGWindowID, current: CGRect) -> Entry? { entries[id].flatMap { Self.close($0.last, current) ? $0 : nil } }
    mutating func forget(_ id: CGWindowID) { entries[id] = nil }
}

enum TileLayout: String, CaseIterable, Codable {
    case grid, columns, rows, cascade
    var title: String { rawValue.capitalized }

    /// `margin` is the space at the display edges (nil: same as `gap`); `maxColumns` 0 lets the grid choose.
    func rects(_ n: Int, in v: CGRect, gap: CGFloat = 0, margin: CGFloat? = nil, maxColumns: Int = 0, cascadeStep: CGFloat = 32) -> [CGRect] {
        guard n > 0 else { return [] }
        let m = margin ?? gap
        func cells(_ perRow: [Int]) -> [CGRect] {
            let h = (v.height - 2 * m - gap * CGFloat(perRow.count - 1)) / CGFloat(perRow.count)
            return perRow.enumerated().flatMap { r, count -> [CGRect] in
                let w = (v.width - 2 * m - gap * CGFloat(count - 1)) / CGFloat(count)
                return (0..<count).map { c in
                    CGRect(x: v.minX + m + CGFloat(c) * (w + gap), y: v.minY + m + CGFloat(r) * (h + gap), width: w, height: h).integral
                }
            }
        }
        switch self {
        case .columns where maxColumns > 0 && n > maxColumns:
            let rows = Int(ceil(Double(n) / Double(maxColumns))), base = n / rows, extra = n % rows
            return cells((0..<rows).map { base + ($0 < extra ? 1 : 0) })
        case .columns: return cells([n])
        case .rows: return cells(Array(repeating: 1, count: n))
        case .grid:
            var cols = Int(ceil(sqrt(Double(n))))
            if v.height > v.width { cols = max(1, Int(floor(sqrt(Double(n))))) }
            if maxColumns > 0 { cols = min(cols, maxColumns) }
            let rows = Int(ceil(Double(n) / Double(cols)))
            // Spread the remainder: the last rows get wider windows instead of leaving a hole.
            let base = n / rows, extra = n % rows
            return cells((0..<rows).map { base + ($0 < extra ? 1 : 0) })
        case .cascade:
            let step = max(cascadeStep, 4), w = v.width * 0.6, h = v.height * 0.7
            let perRun = max(1, Int(min((v.width - w), (v.height - h)) / step))
            return (0..<n).map { i in
                let k = CGFloat(i % perRun), run = CGFloat(i / perRun)
                return SnapMath.clamp(CGRect(x: v.minX + k * step + run * step * 2, y: v.minY + k * step, width: w, height: h), to: v).integral
            }
        }
    }
}

@MainActor enum Screens {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    static func current() -> [ScreenInfo] {
        let h = primaryHeight
        return NSScreen.screens.map { ScreenInfo(id: $0.displayID, frame: SnapMath.flip($0.frame, primaryHeight: h), visible: SnapMath.flip($0.visibleFrame, primaryHeight: h)) }
    }
    static func cocoa(_ r: CGRect) -> CGRect { SnapMath.flip(r, primaryHeight: primaryHeight) }
    static var mouse: CGPoint { SnapMath.flip(NSEvent.mouseLocation, primaryHeight: primaryHeight) }
    static func screen(_ id: CGDirectDisplayID) -> NSScreen? { NSScreen.screens.first { $0.displayID == id } }
}

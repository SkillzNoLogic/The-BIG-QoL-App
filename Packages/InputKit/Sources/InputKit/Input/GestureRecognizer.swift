import Foundation

struct Touch: Equatable { var id: Int32; var x: Double; var y: Double /* 0…1, y up */ }

struct TouchGesture: Codable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        case tap, swipeLeft, swipeRight, swipeUp, swipeDown, pinchIn, pinchOut
        var title: String {
            switch self {
            case .tap: "Tap"
            case .swipeLeft: "Swipe left"
            case .swipeRight: "Swipe right"
            case .swipeUp: "Swipe up"
            case .swipeDown: "Swipe down"
            case .pinchIn: "Pinch in"
            case .pinchOut: "Spread"
            }
        }
        var icon: String {
            switch self {
            case .tap: "hand.tap"
            case .swipeLeft: "arrow.left"
            case .swipeRight: "arrow.right"
            case .swipeUp: "arrow.up"
            case .swipeDown: "arrow.down"
            case .pinchIn: "arrow.down.right.and.arrow.up.left"
            case .pinchOut: "arrow.up.left.and.arrow.down.right"
            }
        }
    }
    var fingers: Int
    var kind: Kind
}

/// Pure state machine: feed it every contact frame of one device, it returns at most one gesture per touch sequence
/// (from the first finger down to the last finger up).
struct GestureRecognizer {
    struct Config: Equatable {
        var swipeDistance = 0.12     // fraction of the trackpad width
        var tapMaxDuration = 0.35
        var tapMaxMovement = 0.035
        var landingWindow = 0.20     // all fingers of a tap must land within this time
        var pinchRatio = 0.35        // relative change of the finger spread
        var aspect = 0.62            // height / width: makes vertical and horizontal distances comparable
    }
    var config = Config()
    static let range = 3...5

    private enum State: Equatable { case idle, tracking, done }
    private var state = State.idle
    private var began = 0.0, fullAt = 0.0, lastTime = 0.0
    private var maxFingers = 0
    private var lifting = false
    private var tapPossible = true
    private var start: [Int32: Touch] = [:]
    /// Number of fingers down right now.
    private(set) var fingers = 0

    init(config: Config = Config()) { self.config = config }
    mutating func reset() { self = GestureRecognizer(config: config) }

    mutating func feed(_ touches: [Touch], at t: Double) -> TouchGesture? {
        // Time going backwards or a long gap means frames were lost (sleep, reconnect): begin again.
        if state != .idle, t < lastTime || t - lastTime > 1 { reset() }
        lastTime = t; fingers = touches.count
        if touches.isEmpty {
            defer { state = .idle; start = [:]; maxFingers = 0 }
            guard state == .tracking, tapPossible, Self.range.contains(maxFingers), t - began <= config.tapMaxDuration else { return nil }
            return TouchGesture(fingers: maxFingers, kind: .tap)
        }
        if state == .idle {
            state = .tracking; began = t; maxFingers = 0; lifting = false; tapPossible = true
        }
        guard state == .tracking else { return nil }
        if touches.count > maxFingers {
            if touches.contains(where: { moved($0) }) { tapPossible = false }
            maxFingers = touches.count; fullAt = t; lifting = false
            if t - began > config.landingWindow { tapPossible = false }
            start = Dictionary(touches.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return nil
        }
        if touches.contains(where: { moved($0) }) { tapPossible = false }
        if touches.count < maxFingers { lifting = true; return nil } // fingers leave at different times: not a swipe
        guard !lifting, Self.range.contains(maxFingers) else { return nil }
        let pairs = touches.compactMap { n in start[n.id].map { ($0, n) } }
        // A finger was replaced without a frame in between: measure from here.
        guard pairs.count == maxFingers else {
            start = Dictionary(touches.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }); tapPossible = false; return nil
        }
        guard let k = classify(pairs) else { return nil }
        state = .done
        return TouchGesture(fingers: maxFingers, kind: k)
    }

    private func moved(_ n: Touch) -> Bool {
        guard let s = start[n.id] else { return false }
        return hypot(n.x - s.x, (n.y - s.y) * config.aspect) > config.tapMaxMovement
    }

    private func classify(_ p: [(Touch, Touch)]) -> TouchGesture.Kind? {
        let n = Double(p.count)
        let d = p.map { (x: $0.1.x - $0.0.x, y: ($0.1.y - $0.0.y) * config.aspect) }
        let dx = d.reduce(0) { $0 + $1.x } / n, dy = d.reduce(0) { $0 + $1.y } / n
        func spread(_ t: [Touch]) -> Double {
            let cx = t.reduce(0) { $0 + $1.x } / n, cy = t.reduce(0) { $0 + $1.y } / n
            return t.reduce(0) { $0 + hypot($1.x - cx, ($1.y - cy) * config.aspect) } / n
        }
        let dist = hypot(dx, dy)
        if dist >= config.swipeDistance {
            let horizontal = abs(dx) > abs(dy)
            guard max(abs(dx), abs(dy)) > 1.5 * min(abs(dx), abs(dy)) else { return nil } // diagonal: wait
            // Every finger must travel the same way, otherwise this is a pinch or a rotation.
            let along = d.map { horizontal ? $0.x * (dx < 0 ? -1 : 1) : $0.y * (dy < 0 ? -1 : 1) }
            if along.allSatisfy({ $0 > config.swipeDistance * 0.4 }) {
                return horizontal ? (dx < 0 ? .swipeLeft : .swipeRight) : (dy < 0 ? .swipeDown : .swipeUp)
            }
        }
        let s0 = spread(p.map(\.0)), s1 = spread(p.map(\.1))
        if s0 > 0.02, dist < config.swipeDistance * 0.8, abs(s1 - s0) > 0.03 {
            let r = s1 / s0
            if r <= 1 - config.pinchRatio { return .pinchIn }
            if r >= 1 + config.pinchRatio * 1.3 { return .pinchOut }
        }
        return nil
    }
}

import Foundation

/// The helper's decisions for one connected client, without any I/O, so every rule can be tested.
/// The executable feeds it lines, ticks and disconnects, and carries out the returned `FanAction`s.
public struct FanSession: Sendable {
    public struct Response: Equatable, Sendable {
        public var reply: String, actions: [FanAction] = [], close = false
        public init(reply: String, actions: [FanAction] = [], close: Bool = false) { self.reply = reply; self.actions = actions; self.close = close }
    }
    public let limits: [FanLimits]
    public private(set) var manual: Set<Int> = []
    public private(set) var lastHeard: Double
    public private(set) var overheated = false
    public init(limits: [FanLimits], now: Double) { self.limits = Array(limits.prefix(FanHelper.maxFans)); lastHeard = now }

    /// Every fan back to automatic. Used for disconnects, the watchdog, overheating and BYE.
    public var allAuto: [FanAction] { limits.indices.map { .auto(fan: $0) } }

    public mutating func handle(_ line: String, now: Double) -> Response {
        guard let c = FanCommand.parse(line) else { return Response(reply: "ERR syntax") }
        lastHeard = now
        switch c {
        case .ping: return Response(reply: "OK")
        case .info: return Response(reply: FanHelperInfo(version: FanHelper.version, watchdog: FanHelper.watchdog, hardLimit: FanHelper.hardLimit, fans: limits).line)
        case .bye: manual = []; return Response(reply: "OK", actions: allAuto, close: true)
        case .autoAll: manual = []; return Response(reply: "OK", actions: allAuto)
        case let .auto(f):
            guard limits.indices.contains(f) else { return Response(reply: "ERR fan") }
            manual.remove(f); return Response(reply: "OK", actions: [.auto(fan: f)])
        case let .set(f, rpm):
            guard limits.indices.contains(f) else { return Response(reply: "ERR fan") }
            let l = limits[f]
            guard l.isSane else { return Response(reply: "ERR limits") }
            guard Double(rpm) >= l.min, Double(rpm) <= l.max else { return Response(reply: "ERR range \(Int(l.min)) \(Int(l.max))") }
            guard !overheated else { return Response(reply: "ERR overheat") }
            manual.insert(f); return Response(reply: "OK", actions: [.setTarget(fan: f, rpm: rpm)])
        }
    }

    /// Called about once a second. `hottest` is nil when no chip temperature could be read.
    /// Returns what to do and why (for the log), or no actions.
    public mutating func tick(now: Double, hottest: Double?) -> (actions: [FanAction], reason: String?) {
        if let t = hottest {
            if t >= FanHelper.hardLimit { overheated = true } else if t < FanHelper.resumeBelow { overheated = false }
        }
        guard !manual.isEmpty else { return ([], nil) }
        let reason: String? =
            Watchdog.expired(last: lastHeard, now: now) ? "watchdog: no heartbeat for \(Int(FanHelper.watchdog)) s"
            : hottest == nil ? "no chip temperature readable"
            : overheated ? "chip at \(Int(hottest!)) °C" : nil
        guard let reason else { return ([], nil) }
        manual = []; return (allAuto, reason)
    }

    /// The client went away (quit, crash, or closed the connection).
    public mutating func end() -> [FanAction] { manual = []; return allAuto }
}

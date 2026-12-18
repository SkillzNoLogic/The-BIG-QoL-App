import Foundation

/// Constants shared by the app and the root helper. Changing any of them means a new `version`.
public enum FanHelper {
    public static let version = 1
    public static let label = "com.skillznologic.bigqol.fan-helper"
    public static let binaryPath = "/Library/PrivilegedHelperTools/\(label)"
    public static let plistPath = "/Library/LaunchDaemons/\(label).plist"
    public static let socketPath = "/var/run/\(label).sock"
    /// Longest command line the helper accepts, newline excluded.
    public static let maxLine = 48
    /// Seconds without any command before the helper returns every fan to automatic.
    public static let watchdog: Double = 6
    /// °C. At or above this the helper returns every fan to automatic, whatever the app asks.
    public static let hardLimit: Double = 100
    /// Below this again (°C) the helper accepts manual targets after an overheat.
    public static let resumeBelow: Double = 90
    /// Seconds the helper stays alive with no client and every fan automatic.
    public static let idleExit: Double = 30
    public static let maxFans = 10

    /// The only SMC keys the helper ever writes: F<n>Md (mode), F<n>Tg (target) and Ftst (older firmware's unlock).
    public static func isWritableKey(_ k: String) -> Bool {
        let c = Array(k.utf8); guard c.count == 4 else { return false }
        if k == "Ftst" { return true }
        return c[0] == UInt8(ascii: "F") && (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c[1]) && Int(c[1] - UInt8(ascii: "0")) < maxFans
            && (k.hasSuffix("Md") || k.hasSuffix("Tg"))
    }
}

/// A fan's own range, as the SMC reports it (F<n>Mn / F<n>Mx).
public struct FanLimits: Equatable, Sendable {
    public let min: Double, max: Double
    public init(min: Double, max: Double) { self.min = min; self.max = max }
    /// Readings the helper is willing to act on.
    public var isSane: Bool { min.isFinite && max.isFinite && min > 0 && max > min && max <= 20_000 }
    public func clamp(_ rpm: Double) -> Double { rpm.isFinite ? Swift.min(max, Swift.max(min, rpm)) : min }
}

/// The complete command set. One ASCII line each, single spaces, decimal digits only.
public enum FanCommand: Equatable, Sendable {
    case ping, info, set(fan: Int, rpm: Int), auto(fan: Int), autoAll, bye

    public var line: String {
        switch self {
        case .ping: "PING"
        case .info: "INFO"
        case let .set(f, r): "SET \(f) \(r)"
        case let .auto(f): "AUTO \(f)"
        case .autoAll: "AUTO ALL"
        case .bye: "BYE"
        }
    }

    /// Strict: anything not exactly in the grammar is nil.
    public static func parse(_ s: String) -> FanCommand? {
        guard !s.isEmpty, s.utf8.count <= FanHelper.maxLine, s.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        let t = s.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        func number(_ x: String, digits: Int) -> Int? {
            guard !x.isEmpty, x.count <= digits, x.utf8.allSatisfy({ (48...57).contains($0) }), x == "0" || !x.hasPrefix("0") else { return nil }
            return Int(x)
        }
        switch (t.first, t.count) {
        case ("PING", 1): return .ping
        case ("INFO", 1): return .info
        case ("BYE", 1): return .bye
        case ("AUTO", 2): return t[1] == "ALL" ? .autoAll : number(t[1], digits: 1).map { .auto(fan: $0) }
        case ("SET", 3): guard let f = number(t[1], digits: 1), let r = number(t[2], digits: 5) else { return nil }; return .set(fan: f, rpm: r)
        default: return nil
        }
    }
}

/// What the helper must do to the SMC.
public enum FanAction: Equatable, Sendable { case setTarget(fan: Int, rpm: Int), auto(fan: Int) }

/// The helper's answer to INFO, read by the app.
public struct FanHelperInfo: Equatable, Sendable {
    public var version: Int, watchdog: Double, hardLimit: Double, fans: [FanLimits]
    public init(version: Int, watchdog: Double, hardLimit: Double, fans: [FanLimits]) { self.version = version; self.watchdog = watchdog; self.hardLimit = hardLimit; self.fans = fans }
    public var line: String {
        "OK v=\(version) wd=\(Int(watchdog)) limit=\(Int(hardLimit)) fans=" + fans.map { "\(Int($0.min)):\(Int($0.max))" }.joined(separator: ",")
    }
    public static func parse(_ s: String) -> FanHelperInfo? {
        guard s.hasPrefix("OK ") else { return nil }
        var d: [String: String] = [:]
        for p in s.dropFirst(3).split(separator: " ") { let kv = p.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false); if kv.count == 2 { d[String(kv[0])] = String(kv[1]) } }
        guard let v = d["v"].flatMap(Int.init), let w = d["wd"].flatMap(Double.init), let l = d["limit"].flatMap(Double.init), let f = d["fans"] else { return nil }
        let fans = f.isEmpty ? [] : f.split(separator: ",").map { $0.split(separator: ":").compactMap { Double($0) } }
        guard fans.allSatisfy({ $0.count == 2 }) else { return nil }
        return FanHelperInfo(version: v, watchdog: w, hardLimit: l, fans: fans.map { FanLimits(min: $0[0], max: $0[1]) })
    }
}

public enum Watchdog {
    /// True when the client has been silent too long, or the clock went backwards.
    public static func expired(last: Double, now: Double, timeout: Double = FanHelper.watchdog) -> Bool { now < last || now - last > timeout }
}

/// Which SMC temperature keys count as chip temperatures, and the hottest plausible one.
public enum ChipSensors {
    /// Tp = processor, Te = efficiency cores, Tg = graphics on Apple silicon. Tf only when none of those exist.
    public static func isCandidate(_ k: String) -> Bool { k.count == 4 && ["Tp", "Te", "Tg", "Tf"].contains { k.hasPrefix($0) } }
    public static let plausible: Range<Double> = 20..<150
    /// Hottest plausible reading. Values outside `plausible` are not temperatures (several keys hold other numbers).
    public static func hottest(_ r: [(String, Double)], prefixes: [String] = ["Tp", "Te", "Tg"]) -> Double? {
        let main = r.filter { k, _ in prefixes.contains { k.hasPrefix($0) } }
        let use = main.isEmpty ? r.filter { $0.0.hasPrefix("Tf") } : main
        return use.map(\.1).filter { plausible.contains($0) }.max()
    }
}

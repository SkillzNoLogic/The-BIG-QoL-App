import Foundation
import FanHelperCore

/// One point of a fan curve: at `temp` °C the fans run at `rpm`.
struct CurvePoint: Codable, Equatable, Hashable, Sendable { var temp: Double; var rpm: Double }

enum FanCurve {
    static let defaults = [CurvePoint(temp: 50, rpm: 2300), CurvePoint(temp: 65, rpm: 3200), CurvePoint(temp: 75, rpm: 4500), CurvePoint(temp: 85, rpm: 6000), CurvePoint(temp: 90, rpm: 6800)]
    static let maxPoints = 8

    /// Sorted by temperature, one point per temperature, and never slower when hotter:
    /// a point lower than the one before it is raised to match.
    static func normalized(_ p: [CurvePoint]) -> [CurvePoint] {
        var out: [CurvePoint] = []
        for x in p.filter({ $0.temp.isFinite && $0.rpm.isFinite }).sorted(by: { ($0.temp, $0.rpm) < ($1.temp, $1.rpm) }) {
            let rpm = max(x.rpm, out.last?.rpm ?? 0)
            if out.last?.temp == x.temp { out[out.count - 1].rpm = rpm } else { out.append(CurvePoint(temp: x.temp, rpm: rpm)) }
        }
        return Array(out.prefix(maxPoints))
    }

    /// Linear between points, flat beyond the ends. nil for an empty curve.
    static func rpm(_ points: [CurvePoint], at t: Double) -> Double? {
        let p = normalized(points); guard let first = p.first, let last = p.last else { return nil }
        if t <= first.temp { return first.rpm }
        if t >= last.temp { return last.rpm }
        guard let i = p.firstIndex(where: { $0.temp >= t }), i > 0 else { return last.rpm }
        let a = p[i - 1], b = p[i]
        return a.rpm + (b.rpm - a.rpm) * (t - a.temp) / (b.temp - a.temp)
    }
}

/// Turns a noisy temperature into a calm fan target for one fan.
/// Rising temperatures count at once; falling ones only after they drop `hysteresis` °C (so fans do not hunt).
/// The output moves at most `rampUp`/`rampDown` rpm per second, and always stays inside the fan's limits.
struct CurveController: Equatable {
    var hysteresis = 3.0, rampUp = 900.0, rampDown = 300.0
    private(set) var effectiveTemp: Double?
    private(set) var output: Double?

    static func hysteresisTemp(previous: Double?, new: Double, band: Double) -> Double {
        guard let p = previous else { return new }
        return new >= p || p - new >= band ? new : p
    }
    static func step(from: Double, to: Double, dt: Double, up: Double, down: Double) -> Double {
        let d = max(0, dt)
        return to >= from ? min(to, from + up * d) : max(to, from - down * d)
    }

    /// `current` seeds the output on the first call (the fan's actual speed), so control starts smoothly.
    mutating func update(temp: Double, curve: [CurvePoint], limits: FanLimits, dt: Double, current: Double) -> Double {
        let t = Self.hysteresisTemp(previous: effectiveTemp, new: temp, band: max(0, hysteresis)); effectiveTemp = t
        let target = limits.clamp(FanCurve.rpm(curve, at: t) ?? limits.max)
        let next = limits.clamp(Self.step(from: limits.clamp(output ?? current), to: target, dt: dt, up: rampUp, down: rampDown))
        output = next; return next
    }
    mutating func reset() { effectiveTemp = nil; output = nil }
}

/// When the app must give the fans back to macOS, and when a new target is worth sending.
enum FanSafety {
    /// A reason to return to automatic, or nil. An unreadable temperature is a reason.
    static func revertReason(hottest: Double?, limit: Double) -> String? {
        guard let t = hottest else { return "No chip temperature could be read" }
        return t >= limit ? "A chip reached \(Int(t.rounded())) °C (limit \(Int(limit)) °C)" : nil
    }
    /// Send when the target moved at least `delta` rpm, or to refresh it every `refresh` seconds.
    static func shouldSend(new: Double, last: Double?, lastAt: Double, now: Double, delta: Double = 25, refresh: Double = 4) -> Bool {
        guard let last else { return true }
        return abs(new - last) >= delta || now - lastAt >= refresh
    }
}

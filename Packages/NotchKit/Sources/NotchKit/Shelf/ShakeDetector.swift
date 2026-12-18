import Foundation
import CoreGraphics

/// Notices the pointer being shaken during a drag: several quick, sharp reversals along one line.
///
/// Movement is followed along eight lines, 22.5° apart. A reversal counts when the stroke before it was
/// long enough and mostly along that line (it strayed little to either side), so circles, rectangles,
/// curves and the wobble of a steady hand never add up to a shake.
struct ShakeDetector {
    /// Reversals needed within `window` seconds.
    var turns = 3
    var window = 0.75
    /// Shortest stroke between reversals, in points.
    var travel: CGFloat = 30
    /// A stroke must go this many times further along its line than it strays across it.
    var straightness: CGFloat = 2.5
    /// Movement back smaller than this is noise, not a reversal.
    var deadband: CGFloat = 5
    /// Weight of each new sample; lower is smoother.
    var smoothing: CGFloat = 0.5

    private struct Axis {
        let dx: CGFloat, dy: CGFloat
        var direction: CGFloat = 0
        var start: CGFloat = 0, extreme: CGFloat = 0
        /// Range of the sideways position during the current stroke.
        var low: CGFloat = 0, high: CGFloat = 0
        var times: [Double] = []
        func along(_ p: CGPoint) -> CGFloat { dx * p.x + dy * p.y }
        func across(_ p: CGPoint) -> CGFloat { -dy * p.x + dx * p.y }
    }
    private var axes: [Axis] = []
    private var last: CGPoint?

    init() { reset() }

    mutating func reset() {
        axes = (0..<8).map { i in let a = Double(i) * .pi / 8; return Axis(dx: CGFloat(cos(a)), dy: CGFloat(sin(a))) }
        last = nil
    }

    /// Feed pointer positions in order. True once per shake.
    mutating func move(_ raw: CGPoint, at t: Double) -> Bool {
        guard let l = last else {
            for i in axes.indices {
                let v = axes[i].along(raw), w = axes[i].across(raw)
                axes[i].start = v; axes[i].extreme = v; axes[i].low = w; axes[i].high = w
            }
            last = raw; return false
        }
        let p = CGPoint(x: l.x + (raw.x - l.x) * smoothing, y: l.y + (raw.y - l.y) * smoothing)
        var shook = false
        for i in axes.indices {
            var a = axes[i]
            let along = a.along(p), side = a.across(p)
            a.low = min(a.low, side); a.high = max(a.high, side)
            if a.direction == 0 {
                if abs(along - a.start) >= deadband { a.direction = along > a.start ? 1 : -1; a.extreme = along }
            } else if (along - a.extreme) * a.direction > 0 {
                a.extreme = along
            } else if abs(along - a.extreme) >= deadband {
                // Turned back: judge the stroke that just ended.
                let length = abs(a.extreme - a.start)
                if length >= travel, length >= straightness * (a.high - a.low) { a.times.append(t) }
                a.start = a.extreme; a.extreme = along; a.direction = -a.direction; a.low = side; a.high = side
            }
            a.times.removeAll { t - $0 > window }
            if a.times.count >= turns { shook = true }
            axes[i] = a
        }
        if shook { reset() } else { last = p }
        return shook
    }
    /// Horizontal positions only, for callers that track one coordinate.
    mutating func move(x: CGFloat, at t: Double) -> Bool { move(CGPoint(x: x, y: 0), at: t) }
}

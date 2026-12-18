import Foundation

struct AudioParams: Equatable {
    var gain: Float = 1
    /// 0…1: how strongly quiet and loud passages are brought together.
    var evening: Float = 0
    var bassDB: Float = 0
    var voiceDB: Float = 0
    /// Centre frequencies of the bass shelf and the voice peak.
    var bassHz: Float = 110
    var voiceHz: Float = 2600
    var isNeutral: Bool { gain == 1 && evening == 0 && bassDB == 0 && voiceDB == 0 }
    /// Only boosts can push the signal past full scale.
    var needsLimiter: Bool { gain > 1 || evening > 0 || bassDB > 0 || voiceDB > 0 }
}

/// RBJ biquad, transposed direct form II, two channels.
struct Biquad {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var l1: Float = 0, l2: Float = 0, r1: Float = 0, r2: Float = 0

    mutating func setLowShelf(hz: Double, db: Double, rate: Double) {
        let a = pow(10, db / 40), w = 2 * .pi * hz / rate, c = cos(w), s = sin(w) / 2 * sqrt(2.0), k = 2 * sqrt(a) * s
        set(a * ((a + 1) - (a - 1) * c + k), 2 * a * ((a - 1) - (a + 1) * c), a * ((a + 1) - (a - 1) * c - k),
            (a + 1) + (a - 1) * c + k, -2 * ((a - 1) + (a + 1) * c), (a + 1) + (a - 1) * c - k)
    }
    mutating func setPeak(hz: Double, q: Double, db: Double, rate: Double) {
        let a = pow(10, db / 40), w = 2 * .pi * hz / rate, c = cos(w), al = sin(w) / (2 * q)
        set(1 + al * a, -2 * c, 1 - al * a, 1 + al / a, -2 * c, 1 - al / a)
    }
    private mutating func set(_ B0: Double, _ B1: Double, _ B2: Double, _ A0: Double, _ A1: Double, _ A2: Double) {
        b0 = Float(B0 / A0); b1 = Float(B1 / A0); b2 = Float(B2 / A0); a1 = Float(A1 / A0); a2 = Float(A2 / A0)
    }
    @inline(__always) mutating func process(_ l: inout Float, _ r: inout Float) {
        let x = l, y = b0 * x + l1
        l1 = b1 * x - a1 * y + l2; l2 = b2 * x - a2 * y; l = y
        let u = r, v = b0 * u + r1
        r1 = b1 * u - a1 * v + r2; r2 = b2 * u - a2 * v; r = v
    }
    mutating func clear() { l1 = 0; l2 = 0; r1 = 0; r2 = 0 }
}

/// Keeps boosted audio from clipping. Peaks above `knee` are bent smoothly towards `ceiling` instead of being cut
/// off there, gain reduction starts on the very sample that needs it (no overshoot) and recovers over `release`.
/// The output never exceeds `ceiling`. No allocation, safe on the audio thread.
struct PeakLimiter {
    static let ceiling: Float = 0.97
    static let knee: Float = 0.75
    private(set) var reduction: Float = 1
    private let release: Float
    init(rate: Double, release seconds: Double = 0.09) { release = Float(1 - exp(-1 / (seconds * rate))) }
    var isIdle: Bool { reduction >= 0.999 }

    /// Level a peak is allowed to reach: unchanged below the knee, approaching the ceiling above it.
    static func target(_ peak: Float) -> Float {
        guard peak > knee else { return peak }
        let room = ceiling - knee
        return knee + room * Float(tanh(Double((peak - knee) / room)))
    }
    @inline(__always) mutating func process(_ l: inout Float, _ r: inout Float) {
        let peak = max(abs(l), abs(r))
        let need = peak > Self.knee ? Self.target(peak) / peak : 1
        reduction = need < reduction ? need : reduction + (need - reduction) * release
        if peak * reduction > Self.ceiling { reduction = Self.ceiling / peak } // rounding can never let a sample through
        l *= reduction; r *= reduction
    }
}

/// Stereo chain: bass and voice EQ → loudness evening → volume → limiter. No allocation, safe on the audio thread.
struct DSPChain {
    static let ceiling = PeakLimiter.ceiling
    let rate: Double
    private var applied = AudioParams()
    private var bass = Biquad(), voice = Biquad()
    private var gain: Float = 0          // fades in from silence, so starting does not click
    private var level: Float = 0         // mean square
    private var evenGain: Float = 1
    private var limiter: PeakLimiter
    private let gainStep: Float, levelUp: Float, levelDown: Float, evenStep: Float

    init(rate: Double) {
        self.rate = rate
        func k(_ s: Double) -> Float { Float(1 - exp(-1 / (s * rate))) }
        gainStep = k(0.012); levelUp = k(0.02); levelDown = k(0.35); evenStep = k(0.03)
        limiter = PeakLimiter(rate: rate)
    }

    /// Target gain for a mean-square level. Quiet sound is raised, loud sound lowered, near-silence left alone.
    static func evening(_ meanSquare: Float, amount: Float) -> Float {
        guard meanSquare > 1e-9 else { return 1 }
        let db = 10 * log10(meanSquare)
        // Fade the effect out between -50 and -65 dB, so that background noise is not pumped up.
        let presence = min(max((db + 65) / 15, 0), 1)
        let change = min(max((-20 - db) * 0.65 * amount, -12), 15) * presence
        return pow(10, change / 20)
    }

    mutating func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int, _ p: AudioParams) {
        if p.bassDB != applied.bassDB || p.bassHz != applied.bassHz {
            bass.setLowShelf(hz: Double(min(max(p.bassHz, 20), 1000)), db: Double(p.bassDB), rate: rate); if p.bassDB == 0 { bass.clear() }
        }
        if p.voiceDB != applied.voiceDB || p.voiceHz != applied.voiceHz {
            voice.setPeak(hz: Double(min(max(p.voiceHz, 300), min(12_000, Float(rate) * 0.45))), q: 0.8, db: Double(p.voiceDB), rate: rate); if p.voiceDB == 0 { voice.clear() }
        }
        applied = p
        let useBass = p.bassDB != 0, useVoice = p.voiceDB != 0, useEven = p.evening > 0 || abs(evenGain - 1) > 0.001, useLimit = p.needsLimiter || !limiter.isIdle
        var want: Float = 1
        for i in 0..<n {
            var l = left[i], r = right[i]
            if !l.isFinite { l = 0 }; if !r.isFinite { r = 0 }
            if useBass { bass.process(&l, &r) }
            if useVoice { voice.process(&l, &r) }
            if useEven {
                let e = (l * l + r * r) * 0.5
                level += (e - level) * (e > level ? levelUp : levelDown)
                if i & 31 == 0 { want = Self.evening(level, amount: p.evening) } // log/pow 1500 times a second is plenty
                evenGain += (want - evenGain) * evenStep
                l *= evenGain; r *= evenGain
            }
            gain += (p.gain - gain) * gainStep
            l *= gain; r *= gain
            if useLimit { limiter.process(&l, &r) }
            left[i] = l; right[i] = r
        }
        if abs(gain - p.gain) < 1e-5 { gain = p.gain }
        if abs(evenGain - 1) < 0.001, p.evening == 0 { evenGain = 1 }
    }

    /// Highest slider position: 200%, +6 dB. The limiter keeps the boosted signal below `ceiling`.
    static let maxLevel = 2.0
    /// Slider position (0…2) to amplitude. Below 100% the curve follows hearing more closely than a straight line.
    static func gain(level v: Double) -> Float { v <= 0 ? 0 : v <= 1 ? Float(v * v) : Float(min(v, maxLevel)) }
}

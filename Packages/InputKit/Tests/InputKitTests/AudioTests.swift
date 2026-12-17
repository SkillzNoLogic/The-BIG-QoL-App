import XCTest
import CoreAudio
@testable import QoLCore
@testable import InputKit

@MainActor final class AudioTests: XCTestCase {
    func sine(_ amp: Float, hz: Double = 440, n: Int = 48_000) -> [Float] { (0..<n).map { amp * Float(sin(2 * .pi * hz * Double($0) / 48_000)) } }
    func run(_ x: [Float], _ p: AudioParams) -> [Float] {
        var d = DSPChain(rate: 48_000), l = x, r = x, i = 0
        while i < x.count { let n = min(512, x.count - i); l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in d.process(a.baseAddress! + i, b.baseAddress! + i, n, p) } }; i += n }
        return l
    }
    func rms(_ x: ArraySlice<Float>) -> Float { sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count)) }

    func testNeutralAndMute() {
        let x = sine(0.5); let y = run(x, AudioParams()); for i in 12_000..<48_000 where i % 97 == 0 { XCTAssertEqual(y[i], x[i], accuracy: 0.002) }
        XCTAssertEqual(rms(run(x, AudioParams(gain: 0))[24_000...]), 0, accuracy: 1e-5)
    }
    func testLimiterNeverExceedsCeiling() {
        for p in [AudioParams(gain: 1.5), AudioParams(gain: 1.5, evening: 1, bassDB: 12, voiceDB: 12)] {
            for hz in [60.0, 440, 2600] { XCTAssertLessThanOrEqual(run(sine(1, hz: hz), p).map(abs).max()!, DSPChain.ceiling + 0.001) }
        }
        XCTAssertEqual(rms(run(sine(0.2), AudioParams(gain: 1.5))[24_000...]), rms(sine(0.3)[24_000...]), accuracy: 0.002, "quiet sound is truly 150%")
    }
    func testEveningBringsLevelsTogether() {
        let p = AudioParams(evening: 1), q = rms(run(sine(0.03), p)[36_000...]), l = rms(run(sine(0.9), p)[36_000...])
        XCTAssertLessThan(l / q, 8); XCTAssertGreaterThan(q, rms(sine(0.03)[36_000...]) * 1.5); XCTAssertLessThan(l, rms(sine(0.9)[36_000...]))
        XCTAssertEqual(DSPChain.evening(1e-8, amount: 1), 1, accuracy: 0.01, "noise floor is not raised"); XCTAssertEqual(DSPChain.evening(0, amount: 1), 1)
    }
    func testEQ() {
        func boost(_ hz: Double, _ p: AudioParams) -> Float { 20 * log10(rms(run(sine(0.05, hz: hz), p)[24_000...]) / rms(sine(0.05, hz: hz)[24_000...])) }
        XCTAssertEqual(boost(30, AudioParams(bassDB: 9)), 9, accuracy: 1); XCTAssertEqual(boost(5000, AudioParams(bassDB: 9)), 0, accuracy: 0.5); XCTAssertEqual(boost(2600, AudioParams(voiceDB: 6)), 6, accuracy: 0.5)
    }
    func testBadSamples() { var x = sine(0.3); x[100] = .nan; x[200] = .infinity; XCTAssertTrue(run(x, AudioParams(gain: 1.2, evening: 1, bassDB: 3)).allSatisfy(\.isFinite)) }
    func testGainCurve() { XCTAssertEqual(DSPChain.gain(level: 0), 0); XCTAssertEqual(DSPChain.gain(level: 1), 1); XCTAssertEqual(DSPChain.gain(level: 1.5), 1.5); XCTAssertEqual(DSPChain.gain(level: 9), 1.5); XCTAssertEqual(DSPChain.gain(level: -1), 0) }

    func render(inputs: [(Int, Float?)], outputs: [Int], pair: (Int, Int)) -> [[Float]] {
        let n = 4096, r = TapRenderer(rate: 48_000, params: AudioParams(), pair: pair)
        let i = AudioBufferList.allocate(maximumBuffers: inputs.count), o = AudioBufferList.allocate(maximumBuffers: outputs.count)
        var keep: [UnsafeMutablePointer<Float>] = []
        func buf(_ ch: Int, _ v: Float?) -> AudioBuffer {
            guard let v else { return AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(n * ch * 4), mData: nil) }
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n * ch); for k in 0..<n * ch { p[k] = ch > 1 && k % ch == 1 ? -v : v }; keep.append(p)
            return AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(n * ch * 4), mData: p)
        }
        for (k, x) in inputs.enumerated() { i[k] = buf(x.0, x.1) }; for (k, c) in outputs.enumerated() { o[k] = buf(c, 9) }
        for _ in 0..<4 { r.render(i.unsafePointer, o.unsafeMutablePointer) }
        let out = outputs.enumerated().map { k, c in (0..<c).map { o[k].mData!.assumingMemoryBound(to: Float.self)[(n - 1) * c + $0] } }
        keep.forEach { $0.deallocate() }; free(i.unsafeMutablePointer); free(o.unsafeMutablePointer); return out
    }
    func testChannelRouting() {
        func eq(_ a: [[Float]], _ b: [[Float]], _ m: String) { XCTAssertEqual(a.count, b.count); for (x, y) in zip(a.flatMap { $0 }, b.flatMap { $0 }) { XCTAssertEqual(x, y, accuracy: 0.001, m) } }
        eq(render(inputs: [(2, 0.5)], outputs: [2], pair: (0, 1)), [[0.5, -0.5]], "stereo"); eq(render(inputs: [(1, nil), (2, 0.5)], outputs: [2], pair: (0, 1)), [[0.5, -0.5]], "headset mic stream off")
        eq(render(inputs: [(2, 0.5)], outputs: [1, 1], pair: (0, 1)), [[0.5], [-0.5]], "one buffer per channel"); eq(render(inputs: [(2, 0.5)], outputs: [4], pair: (2, 3)), [[0, 0, 0.5, -0.5]], "interface")
        eq(render(inputs: [(2, 0.5)], outputs: [1], pair: (0, 1)), [[0]], "mono sums"); eq(render(inputs: [(2, nil)], outputs: [2], pair: (0, 1)), [[0, 0]], "no data is silence, not garbage")
    }

    func testPlan() {
        var i = AudioPlan.Input(); i.apps = [AudioApp(id: "a", name: "A", processes: [9, 3], isPlaying: true), AudioApp(id: "b", name: "B", processes: [4], isPlaying: false)]
        i.defaultOutput = "spk"; i.rates = ["spk": 48_000, "hp": 44_100]
        XCTAssertEqual(AudioPlan.engines(i), [], "nothing to change, nothing running")
        i.levels = ["a": AppLevel(volume: 0.5), "b": AppLevel(muted: true)]; XCTAssertEqual(AudioPlan.engines(i), [EngineSpec(app: "a", processes: [3, 9], outputUID: "spk", sampleRate: 48_000)])
        i.lingering = ["b"]; XCTAssertEqual(AudioPlan.engines(i).map(\.app), ["a", "b"]); i.lingering = []
        i.allowed = false; XCTAssertEqual(AudioPlan.engines(i), [], "no consent: never silence an app"); i.allowed = true
        i.levels = ["a": AppLevel(outputUID: "hp")]; XCTAssertEqual(AudioPlan.engines(i).first?.outputUID, "hp"); i.rates["hp"] = nil; XCTAssertEqual(AudioPlan.engines(i), [], "its device is gone: plays normally")
        i.levels["a"]?.volume = 0.2; XCTAssertEqual(AudioPlan.engines(i).first?.outputUID, "spk"); i.levels = [:]; i.dynamic = AudioParams(); XCTAssertEqual(AudioPlan.engines(i), [])
        i.dynamic = AudioParams(evening: 0.5); XCTAssertEqual(AudioPlan.engines(i).map(\.app), ["a"]); i.defaultOutput = nil; XCTAssertEqual(AudioPlan.engines(i), [])
        XCTAssertEqual(AudioPlan.params("a", ["a": AppLevel(volume: 0.5)], AudioParams(bassDB: 3)), AudioParams(gain: 0.25, bassDB: 3))
    }
    func testLevelsStored() {
        let f = AppVolume(); f.levels = [:]; f.set("x") { $0.volume = 1.4 }; XCTAssertEqual(AppVolume().level("x").volume, 1.4); f.set("x") { $0.volume = 1.01 }; XCTAssertNil(f.levels["x"]); f.set("x") { $0.volume = 7 }; XCTAssertEqual(f.level("x").volume, 1.5); f.levels = [:]
    }
    func testOwnerPath() {
        XCTAssertEqual(ProcessNames.outermostApp("/Applications/G.app/Contents/Frameworks/H.app/Contents/MacOS/H"), "/Applications/G.app"); XCTAssertNil(ProcessNames.outermostApp("/usr/sbin/coreaudiod"))
    }
    func testDevicePolicy() {
        func p(_ r: [String], _ a: Set<String>, _ n: Set<String>, _ c: String?) -> String? { DevicePolicy.pick(priority: r, available: a, recent: n, current: c) }
        XCTAssertEqual(p(["hp", "spk"], ["hp", "spk"], ["hp"], "spk"), "hp"); XCTAssertNil(p(["hp", "spk"], ["hp", "spk"], [], "spk"), "manual choice is respected")
        XCTAssertEqual(p(["spk"], ["tv", "spk"], ["tv"], "tv"), "spk", "a new device does not take over"); XCTAssertEqual(p(["hp", "spk"], ["spk", "tv"], [], "hp"), "spk", "fallback"); XCTAssertNil(p([], ["a"], ["a"], nil)); XCTAssertEqual(p(["a"], ["a"], [], nil), "a")
        XCTAssertEqual(DevicePolicy.lock("m", available: ["m", "air"], current: "air"), "m"); XCTAssertNil(DevicePolicy.lock("m", available: ["air"], current: "air")); XCTAssertNil(DevicePolicy.lock(nil, available: ["air"], current: "air"))
        var r = RateLimit(limit: 2, window: 10); XCTAssertTrue(r.allow(0)); XCTAssertTrue(r.allow(1)); XCTAssertFalse(r.allow(2)); XCTAssertTrue(r.allow(11.5))
    }
    final class FakeMics: MicHardware {
        var mute: [String: Bool] = [:], vol: [String: [UInt32: Float]] = [:], here: [String] = []
        func inputs() -> [String] { here }; func isMuted(_ u: String) -> Bool? { mute[u] }; func setMuted(_ u: String, _ on: Bool) -> Bool { mute[u] = on; return true }
        func volumes(_ u: String) -> [UInt32: Float] { vol[u] ?? [:] }; func setVolumes(_ u: String, _ v: [UInt32: Float]) -> Bool { vol[u] = v; return true }
    }
    func testMicMuter() {
        let h = FakeMics(); h.here = ["a", "b", "c", "d"]; h.mute = ["a": false, "b": true]; h.vol = ["c": [1: 0.7, 2: 0.6]]; var m = MicMuter()
        XCTAssertEqual(m.mute(h), ["d"]); XCTAssertEqual(h.mute, ["a": true, "b": true]); XCTAssertEqual(h.vol["c"], [1: 0, 2: 0]); XCTAssertEqual(m.mute(h), ["d"]); XCTAssertEqual(m.saved["c"]?.volumes, [1: 0.7, 2: 0.6], "muting twice keeps the original")
        h.here = ["a", "b"]; m.restore(h); XCTAssertEqual(h.mute, ["a": false, "b": true], "was muted before: stays muted"); XCTAssertEqual(h.vol["c"], [1: 0, 2: 0]); h.here = ["c"]; m.restore(h); XCTAssertEqual(h.vol["c"], [1: 0.7, 2: 0.6]); XCTAssertTrue(m.saved.isEmpty)
    }
    /// Reads this Mac's real Core Audio state; changes nothing.
    func testRealHardwareIsReadable() {
        let d = AudioSystem.read(); print("devices:", d.map { "\($0.name) out=\($0.hasOutput) in=\($0.hasInput)" }); XCTAssertFalse(d.isEmpty); XCTAssertEqual(Set(d.map(\.uid)).count, d.count)
        let t = Date(); let (apps, pids) = AppAudio.read(ProcessNames()); print("audio processes:", pids.count, "apps:", apps.map { "\($0.name)\($0.isPlaying ? "*" : "")" }, "in", Date().timeIntervalSince(t)); print("consent:", AudioCapturePermission.status)
        let s = AudioSystem.shared; s.retain(); XCTAssertNotNil(s.device(s.defaultOutput)); s.release()
        for m in SystemMics().inputs() { print("mic", m, "mute:", SystemMics().isMuted(m) as Any, "volumes:", SystemMics().volumes(m)) }
    }
}

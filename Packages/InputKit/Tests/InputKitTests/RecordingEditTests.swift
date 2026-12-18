import XCTest
import AVFoundation
import ImageIO
@testable import QoLCore
@testable import InputKit

/// Recording: separate audio tracks, the editor's time maths, automatic zoom and export. Everything is synthetic; nothing is captured.
final class RecordingEditTests: XCTestCase {
    func testTimeline() {
        var t = EditTimeline(duration: 10)
        XCTAssertEqual(t.kept, [TimeSpan(0, 10)]); XCTAssertEqual(t.outputDuration, 10)
        t.start = 1; t.end = 9
        t.cut(TimeSpan(3, 4)); t.cut(TimeSpan(3.5, 5)); t.cut(TimeSpan(8.5, 20)); t.cut(TimeSpan(0, 0.5))
        XCTAssertEqual(t.cuts, [TimeSpan(0, 0.5), TimeSpan(3, 5), TimeSpan(8.5, 10)], "overlapping cuts are joined and kept inside the recording")
        XCTAssertEqual(t.kept, [TimeSpan(1, 3), TimeSpan(5, 8.5)]); XCTAssertEqual(t.outputDuration, 5.5, accuracy: 1e-9)
        XCTAssertEqual(t.sourceTime(0), 1); XCTAssertEqual(t.sourceTime(1.999), 2.999, accuracy: 1e-9); XCTAssertEqual(t.sourceTime(2), 5); XCTAssertEqual(t.sourceTime(99), 8.5)
        XCTAssertEqual(t.outputTime(6), 3); XCTAssertNil(t.outputTime(4)); XCTAssertNil(t.outputTime(0.5)); XCTAssertNil(t.outputTime(9))
        for o in stride(from: 0.0, to: 5.5, by: 0.37) { XCTAssertEqual(t.outputTime(t.sourceTime(o)) ?? -1, o, accuracy: 1e-9) }
        XCTAssertEqual(t.nextKept(4), 5); XCTAssertEqual(t.nextKept(2), 2); XCTAssertNil(t.nextKept(8.5))
        t.cut(TimeSpan(0, 10)); XCTAssertEqual(t.kept, []); XCTAssertEqual(t.outputDuration, 0); XCTAssertEqual(t.sourceTime(1), 0)
        var u = EditTimeline(duration: 5); u.start = 4; u.end = 2; XCTAssertEqual(u.kept, [], "start after end keeps nothing")
        u = EditTimeline(duration: 5); u.cut(TimeSpan(2, 2.001)); XCTAssertEqual(u.cuts, [], "a zero-length cut is ignored")
    }

    func testZoomEasing() {
        XCTAssertEqual(AutoZoom.ease(0), 0); XCTAssertEqual(AutoZoom.ease(1), 1); XCTAssertEqual(AutoZoom.ease(0.5), 0.5, accuracy: 1e-12); XCTAssertEqual(AutoZoom.ease(-3), 0); XCTAssertEqual(AutoZoom.ease(7), 1)
        let e = stride(from: 0.0, through: 1, by: 0.01).map(AutoZoom.ease); XCTAssertEqual(zip(e, e.dropFirst()).filter { $0 > $1 }.count, 0, "never goes back")
        XCTAssertLessThan(AutoZoom.ease(0.01), 0.0001, "starts slowly"); XCTAssertGreaterThan(AutoZoom.ease(0.99), 0.9999, "ends slowly")

        let o = AutoZoom.Options(scale: 2, hold: 1, ramp: 0.5)
        let clicks = [AutoZoom.Click(time: 2, x: 0.8, y: 0.3), .init(time: 3, x: 0.2, y: 0.6), .init(time: 10, x: 0.99, y: 0.01), .init(time: -1, x: 0, y: 0)]
        let segs = AutoZoom.segments(clicks.shuffled(), o)
        XCTAssertEqual(segs.map(\.clicks.count), [2, 1], "close clicks are one zoom; negative times are dropped")
        func at(_ t: Double) -> AutoZoom.State { AutoZoom.state(at: t, segs, o) }
        XCTAssertEqual(at(1.4), .none); XCTAssertEqual(at(1.5).scale, 1, accuracy: 1e-9)
        XCTAssertEqual(at(1.75).scale, 1.5, accuracy: 1e-9, "half way in")
        XCTAssertEqual(at(2), AutoZoom.State(scale: 2, x: 0.75, y: 0.3), "arrives at the click; the view stays inside the picture")
        XCTAssertEqual(at(2.4).x, 0.75, accuracy: 1e-9, "stays until it must move to the next click")
        XCTAssertEqual(at(2.75).x, 0.5, accuracy: 1e-9, "half way to the next click"); XCTAssertEqual(at(3).x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(at(4).scale, 2); XCTAssertEqual(at(4.25).scale, 1.5, accuracy: 1e-9); XCTAssertEqual(at(4.6), .none)
        XCTAssertEqual(at(10), AutoZoom.State(scale: 2, x: 0.75, y: 0.25), "corner click clamped")
        let v = AutoZoom.viewport(at(10)); XCTAssertEqual(v, CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
        XCTAssertEqual(AutoZoom.viewport(.none), CGRect(x: 0, y: 0, width: 1, height: 1))
        // Smooth: no jumps anywhere.
        var last = at(0), worst = 0.0
        for i in 1...12000 { let s = at(Double(i) / 1000); worst = max(worst, abs(s.scale - last.scale), abs(s.x - last.x), abs(s.y - last.y)); last = s }
        XCTAssertLessThan(worst, 0.01)
        XCTAssertEqual(AutoZoom.state(at: 2, segs, AutoZoom.Options(scale: 1)), .none, "no zoom at 1×")
    }

    func testGIFTiming() {
        let d = GIFExporter.delays(count: 15, duration: 1.5); XCTAssertEqual(d.count, 15); XCTAssertEqual(d.reduce(0, +), 1.5, accuracy: 1e-9)
        let odd = GIFExporter.delays(count: 7, duration: 1); XCTAssertEqual(odd.reduce(0, +), 1, accuracy: 1e-9)
        for x in odd { XCTAssertEqual((x * 100).rounded(), x * 100, accuracy: 1e-9, "whole hundredths"); XCTAssertGreaterThanOrEqual(x, 0.02) }
        XCTAssertEqual(Set(odd.map { ($0 * 100).rounded() }), [14, 15], "rounding is spread out, not piled on the last frame")
        XCTAssertTrue(GIFExporter.delays(count: 10, duration: 0.05).allSatisfy { $0 >= 0.02 }, "too short: frames keep the shortest delay browsers honour")
        XCTAssertEqual(GIFExporter.delays(count: 0, duration: 1), []); XCTAssertEqual(GIFExporter.times(duration: 2, fps: 100).count, 100, "capped at 50 fps")
        XCTAssertEqual(GIFExporter.times(duration: 1, fps: 4), [0, 0.25, 0.5, 0.75])
    }

    func testVideoSettingsAndSizes() {
        XCTAssertEqual(TimeText.precise(1.24), "0:01.2"); XCTAssertEqual(TimeText.precise(59.96), "1:00.0"); XCTAssertEqual(TimeText.precise(754.5), "12:34.5"); XCTAssertEqual(TimeText.precise(-3), "0:00.0")
        XCTAssertEqual(VideoMath.bitrate(width: 1920, height: 1080, fps: 60, hevc: false), 12_441_600)
        XCTAssertEqual(VideoMath.bitrate(width: 100, height: 100, fps: 30, hevc: true), 2_000_000); XCTAssertEqual(VideoMath.bitrate(width: 8192, height: 8192, fps: 120, hevc: false), 80_000_000)
        XCTAssertEqual(EditExport.renderSize(CGSize(width: 2880, height: 1800), .hd1080), CGSize(width: 1728, height: 1080))
        XCTAssertEqual(EditExport.renderSize(CGSize(width: 1001, height: 3001), .hd720), CGSize(width: 720, height: 2158))
        XCTAssertEqual(EditExport.renderSize(CGSize(width: 320, height: 200), .hd720), CGSize(width: 320, height: 200), "never enlarged")
        XCTAssertEqual(EditExport.renderSize(CGSize(width: 333, height: 201), .original), CGSize(width: 332, height: 200))
    }

    @MainActor func testClickLogAndTracker() throws {
        let u = ImageFile.tempFolder().appendingPathComponent("r.mp4"); try Data([1]).write(to: u)
        XCTAssertEqual(ClickLog.read(u), [])
        let c = (0..<500).map { AutoZoom.Click(time: Double($0) * 0.5, x: 0.25, y: 0.75) }
        try ClickLog.write(c, to: u); XCTAssertEqual(ClickLog.read(u), c)
        XCTAssertThrowsError(try ClickLog.write(c, to: u.appendingPathExtension("missing")))
        let r = CGRect(x: -100, y: 50, width: 200, height: 100)
        XCTAssertEqual(ClickTracker.click(at: CGPoint(x: 50, y: 125), in: r, time: 3), AutoZoom.Click(time: 3, x: 0.75, y: 0.75)); XCTAssertNil(ClickTracker.click(at: CGPoint(x: 150, y: 60), in: r, time: 1))
        let t = ClickTracker(); t.start(); t.stop(); XCTAssertEqual(t.clicks, [])
    }

    // MARK: Synthetic media

    static let w = 320, h = 200
    /// Left half black, right half white.
    static func frame(at t: Double) -> CMSampleBuffer {
        var p: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
        let px = p!; CVPixelBufferLockBaseAddress(px, [])
        let row = CVPixelBufferGetBytesPerRow(px), base = CVPixelBufferGetBaseAddress(px)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { for x in 0..<w { let v: UInt8 = x < w / 2 ? 0 : 255; let o = y * row + x * 4; base[o] = v; base[o + 1] = v; base[o + 2] = v; base[o + 3] = 255 } }
        CVPixelBufferUnlockBaseAddress(px, [])
        var f: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: px, formatDescriptionOut: &f)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 600), decodeTimeStamp: .invalid)
        var s: CMSampleBuffer?; CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: px, formatDescription: f!, sampleTiming: &timing, sampleBufferOut: &s)
        return s!
    }
    /// Interleaved float PCM at 48 kHz: a sine tone.
    static func sound(at t: Double, frames n: Int, channels ch: Int, hz: Double) -> CMSampleBuffer {
        var d = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                            mBytesPerPacket: UInt32(4 * ch), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * ch), mChannelsPerFrame: UInt32(ch), mBitsPerChannel: 32, mReserved: 0)
        var f: CMAudioFormatDescription?; CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
        var samples = [Float](repeating: 0, count: n * ch)
        for i in 0..<n { let v = Float(sin(2 * .pi * hz * (t + Double(i) / 48_000)) * 0.3); for c in 0..<ch { samples[i * ch + c] = v } }
        var b: CMBlockBuffer?, bytes = samples.count * 4
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &b)
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: b!, offsetIntoDestination: 0, dataLength: bytes) }
        bytes = 0
        var s: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: b!, formatDescription: f!, sampleCount: n, presentationTimeStamp: CMTime(value: CMTimeValue((t * 48_000).rounded()), timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &s)
        return s!
    }
    /// A recording part as the recorder writes it, starting at host time 100 s.
    static func part(_ u: URL, seconds: Double) async throws {
        let p = try PartWriter(url: u, width: w, height: h, fps: 30, hevc: false, sources: [.system, .microphone])
        p.appendAudio(sound(at: 99.9, frames: 1600, channels: 2, hz: 440), from: .system) // before the first picture: dropped
        for i in 0..<Int(seconds * 30) {
            let t = 100 + Double(i) / 30
            XCTAssertEqual(p.appendVideo(frame(at: t)), i == 0)
            p.appendAudio(sound(at: t, frames: 1600, channels: 2, hz: 440), from: .system)
            p.appendAudio(sound(at: t, frames: 1600, channels: 1, hz: 880), from: .microphone)
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertNil(p.error)
        let wrote = try await p.finish(at: CMTime(seconds: 100 + seconds, preferredTimescale: 600)); XCTAssertTrue(wrote)
    }
    static func pixel(_ i: CGImage, x: Double) -> Int {
        var b = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &b, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(i, in: CGRect(x: -Int(x * Double(i.width)), y: -i.height / 2, width: i.width, height: i.height)); return Int(b[0])
    }

    func testPartsKeepSeparateAudioTracks() async throws {
        let d = ImageFile.tempFolder(), a = d.appendingPathComponent("a.mp4"), b = d.appendingPathComponent("b.mp4"), joined = d.appendingPathComponent("j.mp4")
        try await Self.part(a, seconds: 2); try await Self.part(b, seconds: 1)
        let asset = AVURLAsset(url: a), tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.filter { $0.mediaType == .video }.count, 1); XCTAssertEqual(tracks.filter { $0.mediaType == .audio }.count, 2, "system sound and microphone are separate tracks")
        let ad = try await asset.load(.duration).seconds; XCTAssertEqual(ad, 2, accuracy: 0.05)
        var channels: [Int] = []
        for t in tracks where t.mediaType == .audio {
            let r = try await t.load(.timeRange); XCTAssertGreaterThan(r.duration.seconds, 1.9); XCTAssertLessThan(r.start.seconds, 0.05)
            let f = try await t.load(.formatDescriptions); channels.append(Int(f.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame } ?? 0))
        }
        XCTAssertEqual(channels, [2, 1])
        let empty = try PartWriter(url: d.appendingPathComponent("e.mp4"), width: 64, height: 64, fps: 30, hevc: false, sources: [])
        let wrote = try await empty.finish(at: nil); XCTAssertFalse(wrote, "a part with no picture is reported, not saved")
        try await SegmentJoiner.join([a, b], to: joined)
        let j = AVURLAsset(url: joined)
        let jd = try await j.load(.duration).seconds, jt = try await j.load(.tracks)
        XCTAssertEqual(jd, 3, accuracy: 0.1); XCTAssertEqual(jt.filter { $0.mediaType == .audio }.count, 2, "joining keeps them separate")
    }

    func testEditedExport() async throws {
        let d = ImageFile.tempFolder(), src = d.appendingPathComponent("src.mp4"), out = d.appendingPathComponent("out.mp4"), gif = d.appendingPathComponent("out.gif")
        try await Self.part(src, seconds: 3)
        let s = try await EditExport.load(src)
        XCTAssertEqual(s.size, CGSize(width: 320, height: 200)); XCTAssertEqual(s.audio.count, 2)
        var plan = EditPlan(duration: s.duration)
        plan.timeline.start = 0.5; plan.timeline.end = 2.5; plan.timeline.cut(TimeSpan(1.0, 1.5)) // output: 0.5–1.0 then 1.5–2.5
        plan.autoZoom = true; plan.zoom = AutoZoom.Options(scale: 2, hold: 1, ramp: 0.4); plan.clicks = [AutoZoom.Click(time: 2.0, x: 0.95, y: 0.5)]
        plan.blurs = [BlurRegion(rect: CGRect(x: 0.4, y: 0, width: 0.2, height: 1), span: TimeSpan(0.5, 0.75))]
        let p = ProgressBox()
        try await EditExport.mp4(s, plan, quality: .hd720, hevc: false, to: out) { p.set($0) }
        XCTAssertEqual(p.value, 1)
        let o = AVURLAsset(url: out)
        let od = try await o.load(.duration).seconds; XCTAssertEqual(od, 1.5, accuracy: 0.1, "trimmed to 0.5…2.5 with 1.0…1.5 cut out")
        let ot = try await o.load(.tracks)
        XCTAssertEqual(ot.filter { $0.mediaType == .audio }.count, 2, "both audio tracks survive the edit")
        let g = AVAssetImageGenerator(asset: o); g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        func shot(_ t: Double) async throws -> CGImage { try await g.image(at: CMTime(seconds: t, preferredTimescale: 600)).image }
        let blurred = try await shot(0.1), plain = try await shot(0.4), zoomed = try await shot(1.0)
        XCTAssertEqual(blurred.width, 320)
        XCTAssertGreaterThan(Self.pixel(blurred, x: 0.48), 40, "the blurred edge is grey")
        XCTAssertLessThan(Self.pixel(plain, x: 0.48), 20, "no blur after its time range")
        XCTAssertLessThan(Self.pixel(plain, x: 0.1), 20); XCTAssertGreaterThan(Self.pixel(plain, x: 0.9), 235)
        XCTAssertGreaterThan(Self.pixel(zoomed, x: 0.1), 235, "zoomed towards the click on the white half")
        try await EditExport.gif(s, plan, fps: 10, maxWidth: 160, to: gif) { p.set($0) }
        let gs = CGImageSourceCreateWithURL(gif as CFURL, nil)!; XCTAssertEqual(CGImageSourceGetCount(gs), 15)
        let total = (0..<15).reduce(0.0) { sum, i in
            let props = CGImageSourceCopyPropertiesAtIndex(gs, i, nil) as? [CFString: Any], g = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            return sum + ((g?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? 0)
        }
        XCTAssertEqual(total, 1.5, accuracy: 0.011)
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(gs, 0, nil)?.width, 160)
        // Cancelling stops the export with an error.
        let task = Task { try await EditExport.mp4(s, plan, quality: .original, hevc: false, to: d.appendingPathComponent("cancelled.mp4")) { _ in } }
        task.cancel()
        do { try await task.value; XCTFail("a cancelled export must not succeed") } catch {}
        let none = EditPlan(duration: s.duration).with { $0.timeline.cut(TimeSpan(0, 10)) }
        do { try await EditExport.mp4(s, none, quality: .original, hevc: false, to: d.appendingPathComponent("none.mp4")) { _ in }; XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("Nothing is left")) }
    }
}

final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock(); private var v = 0.0
    func set(_ x: Double) { lock.withLock { v = x } }
    var value: Double { lock.withLock { v } }
}
extension EditPlan { func with(_ f: (inout EditPlan) -> Void) -> EditPlan { var p = self; f(&p); return p } }

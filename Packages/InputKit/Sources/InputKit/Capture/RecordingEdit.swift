import AppKit
import AVFoundation
import CoreImage
import QoLCore

struct TimeSpan: Codable, Equatable, Sendable {
    var start: Double, end: Double
    init(_ a: Double, _ b: Double) { start = min(a, b); end = max(a, b) }
    var length: Double { end - start }
    func contains(_ t: Double) -> Bool { t >= start && t < end }
}

/// Trim and cuts, in seconds of the original recording ("source time"). The output plays the kept spans back to back.
struct EditTimeline: Equatable, Sendable {
    var duration: Double
    var start: Double = 0
    var end: Double
    var cuts: [TimeSpan] = []
    init(duration d: Double) { duration = max(0, d); end = duration }
    /// The shortest piece worth keeping; anything shorter is a rounding leftover.
    static let minimum = 0.01

    var kept: [TimeSpan] {
        let s = min(max(start, 0), duration), e = min(max(end, s), duration)
        var out: [TimeSpan] = [], cursor = s
        for c in cuts.sorted(by: { $0.start < $1.start }) where c.end > cursor && c.start < e {
            if c.start > cursor { out.append(TimeSpan(cursor, c.start)) }
            cursor = max(cursor, c.end)
        }
        if cursor < e { out.append(TimeSpan(cursor, e)) }
        return out.filter { $0.length >= Self.minimum }
    }
    var outputDuration: Double { kept.reduce(0) { $0 + $1.length } }
    /// Where a moment of the output comes from in the recording.
    func sourceTime(_ t: Double) -> Double {
        let k = kept
        guard let first = k.first else { return 0 }
        var at = max(0, t)
        for s in k { if at < s.length { return s.start + at }; at -= s.length }
        return k.last.map { $0.end } ?? first.start
    }
    /// Where a moment of the recording ends up in the output; nil when it was removed.
    func outputTime(_ t: Double) -> Double? {
        var before = 0.0
        for s in kept { if s.contains(t) { return before + t - s.start }; before += s.length }
        return nil
    }
    /// The next moment that is kept, at or after `t`. nil past the end.
    func nextKept(_ t: Double) -> Double? { kept.first { $0.end > t }.map { max($0.start, t) } }
    /// Cuts the span out; overlapping cuts are joined.
    mutating func cut(_ s: TimeSpan) {
        var c = TimeSpan(max(0, s.start), min(duration, s.end))
        guard c.length >= Self.minimum else { return }
        cuts.removeAll { o in
            guard o.end >= c.start, o.start <= c.end else { return false }
            c = TimeSpan(min(o.start, c.start), max(o.end, c.end)); return true
        }
        cuts.append(c); cuts.sort { $0.start < $1.start }
    }
}

/// Zooming in towards where the pointer clicked during a recording.
enum AutoZoom {
    /// `x` and `y` are 0…1 across the recorded picture, origin bottom left; `time` is seconds into the recording.
    struct Click: Codable, Equatable, Sendable { var time: Double; var x: Double; var y: Double }
    struct Options: Codable, Equatable, Sendable {
        var scale = 2.0
        /// How long the view stays in after a click.
        var hold = 1.5
        /// How long zooming in, out or moving takes.
        var ramp = 0.5
    }
    struct State: Equatable, Sendable { var scale: Double; var x: Double; var y: Double; static let none = State(scale: 1, x: 0.5, y: 0.5) }
    /// Clicks close enough together are one zoom that moves from click to click.
    struct Segment: Equatable, Sendable { var clicks: [Click]; var start: Double { clicks[0].time }; var end: Double { clicks[clicks.count - 1].time } }

    /// Slow at both ends, with no jump in speed.
    static func ease(_ t: Double) -> Double {
        let x = min(max(t, 0), 1)
        return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }
    static func segments(_ clicks: [Click], _ o: Options) -> [Segment] {
        var out: [Segment] = []
        for c in clicks.filter({ $0.time.isFinite && $0.time >= 0 }).sorted(by: { $0.time < $1.time }) {
            // Stay zoomed in when the next click comes before zooming out and in again would finish.
            if let l = out.last, c.time - l.end <= o.hold + 2 * o.ramp { out[out.count - 1].clicks.append(c) } else { out.append(Segment(clicks: [c])) }
        }
        return out
    }
    static func state(at t: Double, _ segs: [Segment], _ o: Options) -> State {
        let r = max(o.ramp, 0.001)
        guard o.scale > 1, let s = segs.first(where: { t >= $0.start - r && t <= $0.end + o.hold + r }) else { return .none }
        let amount = t < s.start ? ease((t - (s.start - r)) / r) : t > s.end + o.hold ? 1 - ease((t - s.end - o.hold) / r) : 1
        // Head for each click so that the view arrives as it happens.
        var x = s.clicks[0].x, y = s.clicks[0].y
        for (a, b) in zip(s.clicks, s.clicks.dropFirst()) {
            let from = max(a.time, b.time - r), k = t <= from ? 0 : ease((t - from) / max(b.time - from, 0.001))
            if k <= 0 { break }
            x = a.x + (b.x - a.x) * k; y = a.y + (b.y - a.y) * k
        }
        let scale = 1 + (o.scale - 1) * amount, half = 0.5 / scale
        return State(scale: scale, x: min(max(x, half), 1 - half), y: min(max(y, half), 1 - half))
    }
    /// The part of the picture shown, 0…1, origin bottom left.
    static func viewport(_ s: State) -> CGRect {
        let w = 1 / max(s.scale, 1)
        return CGRect(x: s.x - w / 2, y: s.y - w / 2, width: w, height: w)
    }
}

/// A rectangle blurred for part of the recording. `rect` is 0…1 across the recorded picture, origin bottom left.
struct BlurRegion: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var rect: CGRect
    var span: TimeSpan
}

/// Everything the recording editor changes.
struct EditPlan: Equatable, Sendable {
    var timeline: EditTimeline
    var clicks: [AutoZoom.Click] = []
    var autoZoom = false
    var zoom = AutoZoom.Options()
    var blurs: [BlurRegion] = []
    init(duration: Double) { timeline = EditTimeline(duration: duration) }
    /// The same effects on the whole recording, for the preview.
    var untrimmed: EditPlan { var p = self; p.timeline = EditTimeline(duration: timeline.duration); return p }
}

/// Draws one output frame with Core Image. Runs on the compositor's queue.
enum EditRender {
    static func frame(_ src: CIImage, at t: Double, plan p: EditPlan, segments: [AutoZoom.Segment], size: CGSize) -> CIImage {
        let e = src.extent
        var img = src.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        let w = e.width, h = e.height, bounds = CGRect(x: 0, y: 0, width: w, height: h)
        for b in p.blurs where b.span.contains(t) {
            let r = CGRect(x: b.rect.minX * w, y: b.rect.minY * h, width: b.rect.width * w, height: b.rect.height * h).integral.intersection(bounds)
            guard !r.isNull, r.width >= 1, r.height >= 1 else { continue }
            // Only pixels inside the rectangle are used, so nothing of what is hidden leaks out at the edges.
            let sigma = max(10, min(r.width, r.height) / 6)
            img = img.cropped(to: r).clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: r).composited(over: img)
        }
        let v = AutoZoom.viewport(p.autoZoom ? AutoZoom.state(at: t, segments, p.zoom) : .none)
        let px = CGRect(x: v.minX * w, y: v.minY * h, width: v.width * w, height: v.height * h)
        let m = CGAffineTransform(translationX: -px.minX, y: -px.minY).concatenating(CGAffineTransform(scaleX: size.width / max(px.width, 1), y: size.height / max(px.height, 1)))
        let out = CGRect(origin: .zero, size: size)
        return img.samplingLinear().transformed(by: m).cropped(to: out).composited(over: CIImage(color: .black).cropped(to: out))
    }
}

final class EditInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let plan: EditPlan, segments: [AutoZoom.Segment], track: CMPersistentTrackID
    init(_ r: CMTimeRange, plan: EditPlan, track: CMPersistentTrackID) {
        timeRange = r; self.plan = plan; self.track = track; segments = AutoZoom.segments(plan.clicks, plan.zoom)
        requiredSourceTrackIDs = [NSNumber(value: track)]
    }
}

/// Custom compositor: blur, then zoom, each frame with Core Image on its own queue.
final class EditCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "qol.edit-compositor", qos: .userInitiated)
    private let ci = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    private let lock = NSLock()
    private var generation = 0
    let sourcePixelBufferAttributes: [String: any Sendable]? = [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA], kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable]()]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA], kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable]()]
    func renderContextChanged(_ c: AVVideoCompositionRenderContext) {}
    func startRequest(_ r: AVAsynchronousVideoCompositionRequest) {
        let g = lock.withLock { generation }
        queue.async { [self] in
            if lock.withLock({ generation }) != g { r.finishCancelledRequest(); return }
            guard let ins = r.videoCompositionInstruction as? EditInstruction, let src = r.sourceFrame(byTrackID: ins.track), let out = r.renderContext.newPixelBuffer() else {
                r.finish(with: FeatureError("A frame could not be read.")); return
            }
            let t = ins.plan.timeline.sourceTime(r.compositionTime.seconds)
            let size = r.renderContext.size
            ci.render(EditRender.frame(CIImage(cvPixelBuffer: src), at: t, plan: ins.plan, segments: ins.segments, size: size), to: out,
                      bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            r.finish(withComposedVideoFrame: out)
        }
    }
    func cancelAllPendingVideoCompositionRequests() { lock.withLock { generation += 1 } }
}

enum EditExport {
    enum Quality: String, Codable, CaseIterable {
        case original, hd1080, hd720
        var title: String { switch self { case .original: "Original Size"; case .hd1080: "1080p"; case .hd720: "720p" } }
        var limit: CGFloat? { switch self { case .original: nil; case .hd1080: 1080; case .hd720: 720 } }
    }
    /// The output size: the shorter side at most the quality's limit, even numbers for the encoder.
    static func renderSize(_ s: CGSize, _ q: Quality) -> CGSize {
        guard s.width > 0, s.height > 0 else { return CGSize(width: 2, height: 2) }
        let k = q.limit.map { min(1, $0 / min(s.width, s.height)) } ?? 1
        func even(_ v: CGFloat) -> CGFloat { max(2, ((v * k) / 2).rounded(.down) * 2) }
        return CGSize(width: even(s.width), height: even(s.height))
    }
    struct Source: @unchecked Sendable { let asset: AVURLAsset; let video: AVAssetTrack; let audio: [AVAssetTrack]; let size: CGSize; let fps: Float; let duration: Double }
    static func load(_ u: URL) async throws -> Source {
        let a = AVURLAsset(url: u)
        let tracks = try await a.load(.tracks)
        guard let v = tracks.first(where: { $0.mediaType == .video }) else { throw FeatureError("This file has no video.") }
        let (size, fps) = try await v.load(.naturalSize, .nominalFrameRate)
        return Source(asset: a, video: v, audio: tracks.filter { $0.mediaType == .audio }, size: CGSize(width: abs(size.width), height: abs(size.height)), fps: fps,
                      duration: try await a.load(.duration).seconds)
    }
    static func videoComposition(_ plan: EditPlan, size: CGSize, fps: Float, duration: Double, track: CMPersistentTrackID) -> AVVideoComposition {
        let c = AVMutableVideoComposition()
        c.customVideoCompositorClass = EditCompositor.self
        c.renderSize = size
        c.frameDuration = CMTime(value: 1, timescale: CMTimeScale(min(max(fps.rounded(), 24), 60)))
        c.instructions = [EditInstruction(CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600)), plan: plan, track: track)]
        return c
    }
    /// The kept spans one after another; every audio track stays a separate track.
    static func composition(_ s: Source, _ plan: EditPlan) async throws -> (AVComposition, AVVideoComposition, Double) {
        let comp = AVMutableComposition()
        guard let v = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FeatureError("The edit could not be prepared.") }
        let audio = s.audio.compactMap { _ in comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
        var at = CMTime.zero
        var ranges: [CMTimeRange] = []
        for t in s.audio { ranges.append(try await t.load(.timeRange)) }
        let vr = try await s.video.load(.timeRange)
        for k in plan.timeline.kept {
            let r = CMTimeRange(start: CMTime(seconds: k.start, preferredTimescale: 600), end: CMTime(seconds: k.end, preferredTimescale: 600))
            let vPart = r.intersection(vr)
            if !vPart.isEmpty { try v.insertTimeRange(vPart, of: s.video, at: at + (vPart.start - r.start)) }
            for (i, t) in s.audio.enumerated() where i < audio.count {
                let a = r.intersection(ranges[i])
                if !a.isEmpty { try audio[i].insertTimeRange(a, of: t, at: at + (a.start - r.start)) }
            }
            at = at + r.duration
        }
        let d = at.seconds
        guard d > 0 else { throw FeatureError("Nothing is left after trimming and cutting.") }
        return (comp, videoComposition(plan, size: s.size, fps: s.fps, duration: d, track: v.trackID), d)
    }
    static func mp4(_ s: Source, _ plan: EditPlan, quality: Quality, hevc: Bool, to out: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let (comp, base, _) = try await composition(s, plan)
        let vc = base.mutableCopy() as! AVMutableVideoComposition
        vc.renderSize = renderSize(s.size, quality)
        guard let e = AVAssetExportSession(asset: comp, presetName: hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality) else {
            throw FeatureError("This Mac cannot export this video.")
        }
        e.videoComposition = vc
        try Task.checkCancellation()
        let watch = Task { for await st in e.states(updateInterval: 0.2) { if case .exporting(let p) = st { progress(p.fractionCompleted) } } }
        defer { watch.cancel() }
        try await e.export(to: out, as: .mp4)
        progress(1)
    }
    static func gif(_ s: Source, _ plan: EditPlan, fps: Double, maxWidth: CGFloat, to out: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let (comp, vc, d) = try await composition(s, plan)
        try await GIFExporter.export(comp, videoComposition: vc, duration: d, to: out, fps: fps, maxWidth: maxWidth, progress: progress)
    }
}

/// Where the pointer clicked during a recording, kept with the file in an extended attribute.
enum ClickLog {
    static let attribute = "com.skillznologic.bigqol.clicks"
    static func write(_ c: [AutoZoom.Click], to u: URL) throws {
        let d = try JSONEncoder().encode(c)
        let r = d.withUnsafeBytes { setxattr(u.path, attribute, $0.baseAddress, d.count, 0, 0) }
        if r != 0 { throw FeatureError("The clicks could not be stored with the recording (\(String(cString: strerror(errno))))") }
    }
    static func read(_ u: URL) -> [AutoZoom.Click] {
        let n = getxattr(u.path, attribute, nil, 0, 0, 0)
        guard n > 0 else { return [] }
        var d = Data(count: n)
        let got = d.withUnsafeMutableBytes { getxattr(u.path, attribute, $0.baseAddress, n, 0, 0) }
        guard got == n else { return [] }
        return (try? JSONDecoder().decode([AutoZoom.Click].self, from: d)) ?? []
    }
}

/// Notices clicks while recording by looking at the mouse buttons 60 times a second. Needs no permission and
/// intercepts nothing; runs only while a recording is going.
@MainActor final class ClickTracker {
    private var timer: Timer?
    private var wasDown = false
    private(set) var clicks: [AutoZoom.Click] = []
    /// The recorded part of the screen (global Cocoa coordinates), asked for only when a click happens.
    var region: () -> CGRect? = { nil }
    /// Seconds into the recording, or nil while paused.
    var clock: () -> Double? = { nil }
    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1 / 60.0, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    func stop() { timer?.invalidate(); timer = nil; wasDown = false }
    private func tick() {
        let down = NSEvent.pressedMouseButtons & 1 != 0
        defer { wasDown = down }
        guard down, !wasDown, let t = clock(), let r = region() else { return }
        if let c = Self.click(at: NSEvent.mouseLocation, in: r, time: t) { clicks.append(c) }
    }
    static func click(at p: CGPoint, in r: CGRect, time: Double) -> AutoZoom.Click? {
        guard r.width > 0, r.height > 0, r.contains(p) else { return nil }
        return AutoZoom.Click(time: time, x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height)
    }
}

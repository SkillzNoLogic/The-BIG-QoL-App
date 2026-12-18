import AVFoundation
import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import QoLCore

enum VideoMath {
    /// Pixel size for a recording: even numbers, and within what the codec can encode.
    static func size(points: CGSize, scale: CGFloat, hevc: Bool) -> (width: Int, height: Int) {
        let w = points.width * scale, h = points.height * scale, limit: CGFloat = hevc ? 8192 : 4096
        let k = min(1, limit / max(w, h, 1))
        func even(_ v: CGFloat) -> Int { max(2, Int((v * k).rounded(.down)) / 2 * 2) }
        return (even(w), even(h))
    }
    /// Bits per second for screen content: sharp text needs more than camera video.
    static func bitrate(width: Int, height: Int, fps: Int, hevc: Bool) -> Int {
        let bpp = hevc ? 0.06 : 0.1, v = Double(width * height) * Double(min(max(fps, 1), 120)) * bpp
        return Int(min(max(v, 2_000_000), 80_000_000))
    }
    static func settings(width: Int, height: Int, fps: Int, hevc: Bool) -> [String: Any] {
        [AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
         AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate(width: width, height: height, fps: fps, hevc: hevc),
                                          AVVideoExpectedSourceFrameRateKey: fps, AVVideoMaxKeyFrameIntervalKey: max(1, fps * 2)]]
    }
    static func audioSettings(channels: Int) -> [String: Any] {
        var l = AudioChannelLayout(); l.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        return [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: channels == 1 ? 96_000 : 160_000,
                AVChannelLayoutKey: Data(bytes: &l, count: MemoryLayout<AudioChannelLayout>.size)]
    }
    static func clock(_ s: Double) -> String {
        let t = Int(max(0, s)); return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Joins the parts between pauses without re-encoding.
enum SegmentJoiner {
    static func join(_ parts: [URL], to out: URL) async throws {
        let comp = AVMutableComposition()
        var at = CMTime.zero, tracks: [String: AVMutableCompositionTrack] = [:]
        for p in parts {
            let a = AVURLAsset(url: p), length = try await a.load(.duration)
            var n: [AVMediaType: Int] = [:]
            for t in try await a.load(.tracks) where t.mediaType == .video || t.mediaType == .audio {
                let i = n[t.mediaType, default: 0]; n[t.mediaType] = i + 1
                let key = "\(t.mediaType.rawValue)\(i)"
                guard let c = tracks[key] ?? comp.addMutableTrack(withMediaType: t.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                tracks[key] = c
                let r = try await t.load(.timeRange)
                try c.insertTimeRange(r.intersection(CMTimeRange(start: .zero, duration: length)), of: t, at: at + r.start)
            }
            at = at + length
        }
        guard let e = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { throw FeatureError("The parts of the recording could not be joined.") }
        try await e.export(to: out, as: .mp4)
    }
}

enum GIFExporter {
    static let maxFrames = 1500
    /// Browsers slow down frames shorter than this.
    static let shortest = 0.02
    static func times(duration: Double, fps: Double) -> [Double] {
        guard duration > 0, fps > 0 else { return [] }
        let n = min(max(1, Int(duration * min(fps, 1 / shortest))), maxFrames); return (0..<n).map { Double($0) * duration / Double(n) }
    }
    /// How long each frame stays. GIF counts in hundredths of a second, so the rounding is carried from frame to frame
    /// and the whole lasts as long as the video.
    static func delays(count n: Int, duration: Double) -> [Double] {
        guard n > 0, duration > 0 else { return [] }
        let total = max((duration * 100).rounded(), Double(n) * shortest * 100)
        var out: [Double] = [], used = 0.0
        for i in 1...n {
            let target = (total * Double(i) / Double(n)).rounded(), d = max(target - used, shortest * 100)
            out.append(d / 100); used += d
        }
        return out
    }
    static func export(_ video: URL, to out: URL, fps: Double, maxWidth: CGFloat) async throws {
        let a = AVURLAsset(url: video)
        try await export(a, videoComposition: nil, duration: try await a.load(.duration).seconds, to: out, fps: fps, maxWidth: maxWidth)
    }
    /// Frames are made by AVFoundation (through `videoComposition` when given) and written as they come; nothing runs on the main thread.
    static func export(_ a: AVAsset, videoComposition: AVVideoComposition?, duration d: Double, to out: URL, fps: Double, maxWidth: CGFloat,
                       progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let t = times(duration: d, fps: fps)
        guard !t.isEmpty else { throw FeatureError("The recording is empty.") }
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, t.count, nil) else { throw FeatureError("The GIF could not be created.") }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let g = AVAssetImageGenerator(asset: a); g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: maxWidth, height: 0)
        g.videoComposition = videoComposition
        g.requestedTimeToleranceBefore = CMTime(seconds: 0.5 / fps, preferredTimescale: 600); g.requestedTimeToleranceAfter = g.requestedTimeToleranceBefore
        let delays = delays(count: t.count, duration: d)
        var lastImage: CGImage?
        for (n, s) in t.enumerated() {
            try Task.checkCancellation()
            if let i = try? await g.image(at: CMTime(seconds: s, preferredTimescale: 600)).image { lastImage = i }
            // An unreadable frame repeats the one before it, which keeps the timing.
            if let i = lastImage { CGImageDestinationAddImage(dest, i, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delays[n], kCGImagePropertyGIFUnclampedDelayTime: delays[n]]] as CFDictionary) }
            progress?(Double(n + 1) / Double(t.count))
        }
        guard lastImage != nil, CGImageDestinationFinalize(dest) else { throw FeatureError("The GIF could not be written.") }
    }
}

struct RecordingOptions: Sendable { var fps = 60, hevc = true, systemAudio = true, microphone = false, cursor = true, clicks = false }

/// One ScreenCaptureKit recording, written with AVAssetWriter so that the system sound and the microphone stay separate tracks.
/// Pausing ends the current file; resuming starts the next one on the same stream.
@MainActor final class RecordingSession: NSObject {
    private let stream: SCStream, options: RecordingOptions, size: (width: Int, height: Int)
    private let sink = StreamSink()
    private let folder = ImageFile.tempFolder()
    private(set) var parts: [URL] = []
    private var writing = false
    private var beginning: CheckedContinuation<Void, Error>?
    private var startedPart: Date?, done: TimeInterval = 0
    var onFailure: ((Error) -> Void)?
    /// Seconds recorded so far, without the pauses: the time in the finished file.
    var elapsed: TimeInterval { done + (startedPart.map { Date().timeIntervalSince($0) } ?? 0) }
    var isPaused: Bool { startedPart == nil }
    private let proxy: Proxy

    init(filter: SCContentFilter, source: CGRect?, points: CGSize, scale: CGFloat, options o: RecordingOptions) throws {
        let c = SCStreamConfiguration(), z = VideoMath.size(points: points, scale: scale, hevc: o.hevc)
        c.width = z.width; c.height = z.height; if let source { c.sourceRect = source }
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(o.fps)); c.showsCursor = o.cursor; c.showMouseClicks = o.cursor && o.clicks; c.queueDepth = 6
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.capturesAudio = o.systemAudio; c.excludesCurrentProcessAudio = true; c.sampleRate = 48_000; c.channelCount = 2
        c.captureMicrophone = o.microphone
        options = o; size = z; proxy = Proxy()
        stream = SCStream(filter: filter, configuration: c, delegate: proxy)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
        if o.systemAudio { try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.queue) }
        if o.microphone { try stream.addStreamOutput(sink, type: .microphone, sampleHandlerQueue: sink.queue) }
        super.init(); proxy.owner = self
        sink.onFailure = { [proxy] e in proxy.main { $0.failed(e) } }
    }
    private func addPart() throws {
        let u = folder.appendingPathComponent("part\(parts.count + 1).mp4")
        let w = try PartWriter(url: u, width: size.width, height: size.height, fps: options.fps, hevc: options.hevc,
                               sources: (options.systemAudio ? [.system] : []) + (options.microphone ? [.microphone] : []))
        parts.append(u); writing = true
        sink.begin(w) { [proxy] in proxy.main { $0.began(nil) } }
    }
    func start() async throws {
        try addPart()
        try await stream.startCapture()
        try await waitForStart()
    }
    private func waitForStart() async throws {
        guard startedPart == nil else { return }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            beginning = c; let part = parts.count
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in guard let self, self.parts.count == part, self.beginning != nil else { return }; self.began(FeatureError("macOS did not start the recording.")) }
        }
    }
    func pause() async throws { try await endPart() }
    func resume() async throws { guard isPaused else { return }; try addPart(); try await waitForStart() }
    func stop() async {
        try? await endPart()
        try? await stream.stopCapture()
    }
    private func endPart() async throws {
        guard writing else { return }
        writing = false
        if let s = startedPart { done += Date().timeIntervalSince(s); startedPart = nil }
        let current = parts.last
        // ScreenCaptureKit stamps samples with the host clock, so "now" is where a still screen ends.
        let wrote = try await sink.end(at: CMClockGetTime(CMClockGetHostTimeClock()))
        if !wrote, let current { parts.removeAll { $0 == current } }
    }
    private func began(_ e: Error?) {
        if e == nil, startedPart == nil { startedPart = Date() }
        let c = beginning; beginning = nil
        if let e { c?.resume(throwing: e) } else { c?.resume() }
    }
    private func failed(_ e: Error) {
        if beginning != nil { began(e); return }
        if let s = startedPart { done += Date().timeIntervalSince(s); startedPart = nil }
        onFailure?(e)
    }
    /// Callbacks arrive on ScreenCaptureKit's threads.
    private final class Proxy: NSObject, SCStreamDelegate, @unchecked Sendable {
        weak var owner: RecordingSession?
        func main(_ f: @escaping @MainActor (RecordingSession) -> Void) { DispatchQueue.main.async { MainActor.assumeIsolated { if let o = self.owner { f(o) } } } }
        func stream(_ s: SCStream, didStopWithError e: Error) { main { $0.failed(e) } }
    }
    /// Moves or joins the parts into `folder`.
    func export(to folder: URL, prefix: String = "Recording") async throws -> URL {
        let usable = parts.filter { ((try? FileManager.default.attributesOfItem(atPath: $0.path)[.size]) as? Int ?? 0) > 0 }
        guard !usable.isEmpty else { throw FeatureError("Nothing was recorded.") }
        let out = FinderFiles.uniqueURL(in: folder, base: ImageFile.name(prefix.trimmingCharacters(in: .whitespaces).isEmpty ? "Recording" : prefix, Date()), ext: "mp4") { FileManager.default.fileExists(atPath: $0.path) }
        if usable.count == 1 { try FileManager.default.moveItem(at: usable[0], to: out); return out }
        try await SegmentJoiner.join(usable, to: out)
        _ = await Task.detached { SafeFiles.trash(usable) }.value
        return out
    }
}

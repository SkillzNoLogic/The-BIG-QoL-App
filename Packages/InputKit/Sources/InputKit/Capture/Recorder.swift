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
    static func times(duration: Double, fps: Double) -> [Double] {
        guard duration > 0, fps > 0 else { return [] }
        let n = min(max(1, Int(duration * fps)), maxFrames); return (0..<n).map { Double($0) * duration / Double(n) }
    }
    static func export(_ video: URL, to out: URL, fps: Double, maxWidth: CGFloat) async throws {
        let a = AVURLAsset(url: video), d = try await a.load(.duration).seconds, t = times(duration: d, fps: fps)
        guard !t.isEmpty else { throw FeatureError("The recording is empty.") }
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, t.count, nil) else { throw FeatureError("The GIF could not be created.") }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let g = AVAssetImageGenerator(asset: a); g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: maxWidth, height: 0)
        g.requestedTimeToleranceBefore = CMTime(seconds: 0.5 / fps, preferredTimescale: 600); g.requestedTimeToleranceAfter = g.requestedTimeToleranceBefore
        let p = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: d / Double(t.count), kCGImagePropertyGIFUnclampedDelayTime: d / Double(t.count)]] as CFDictionary
        var lastImage: CGImage?
        for s in t {
            try Task.checkCancellation()
            if let i = try? await g.image(at: CMTime(seconds: s, preferredTimescale: 600)).image { lastImage = i }
            if let i = lastImage { CGImageDestinationAddImage(dest, i, p) } // an unreadable frame repeats the one before it, which keeps the timing
        }
        guard lastImage != nil, CGImageDestinationFinalize(dest) else { throw FeatureError("The GIF could not be written.") }
    }
}

struct RecordingOptions: Sendable { var fps = 60, hevc = true, systemAudio = true, microphone = false, cursor = true }

/// One ScreenCaptureKit recording. Pausing ends the current file; resuming starts the next one on the same stream.
@MainActor final class RecordingSession: NSObject {
    private let stream: SCStream, options: RecordingOptions
    private var output: SCRecordingOutput?
    private let folder = ImageFile.tempFolder()
    private(set) var parts: [URL] = []
    private var finishing: CheckedContinuation<Void, Never>?
    private var beginning: CheckedContinuation<Void, Error>?
    private var startedPart: Date?, done: TimeInterval = 0
    private var partFinished = false
    var onFailure: ((Error) -> Void)?
    var elapsed: TimeInterval { done + (startedPart.map { Date().timeIntervalSince($0) } ?? 0) }
    var isPaused: Bool { startedPart == nil }
    private let proxy: Proxy

    init(filter: SCContentFilter, source: CGRect?, points: CGSize, scale: CGFloat, options o: RecordingOptions) {
        let c = SCStreamConfiguration(), z = VideoMath.size(points: points, scale: scale, hevc: o.hevc)
        c.width = z.width; c.height = z.height; if let source { c.sourceRect = source }
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(o.fps)); c.showsCursor = o.cursor; c.queueDepth = 6
        c.capturesAudio = o.systemAudio; c.excludesCurrentProcessAudio = true; c.captureMicrophone = o.microphone
        options = o; proxy = Proxy()
        stream = SCStream(filter: filter, configuration: c, delegate: proxy)
        super.init(); proxy.owner = self
    }
    private func addPart() throws {
        let c = SCRecordingOutputConfiguration(), u = folder.appendingPathComponent("part\(parts.count + 1).mp4")
        c.outputURL = u; c.outputFileType = .mp4; c.videoCodecType = options.hevc ? .hevc : .h264
        if #available(macOS 27, *), options.microphone, options.systemAudio { c.mixesAudioWithMicrophone = true }
        let o = SCRecordingOutput(configuration: c, delegate: proxy)
        partFinished = false
        try stream.addRecordingOutput(o); output = o; parts.append(u)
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
    func pause() async throws { try await endPart { try self.stream.removeRecordingOutput($0) } }
    func resume() async throws { guard isPaused else { return }; try addPart(); try await waitForStart() }
    func stop() async {
        if output != nil { try? await endPart { _ in self.stream.stopCapture { _ in } } } else { try? await stream.stopCapture() }
    }
    private func endPart(_ f: (SCRecordingOutput) throws -> Void) async throws {
        guard let o = output else { return }
        if let s = startedPart { done += Date().timeIntervalSince(s); startedPart = nil }
        try f(o)
        if !partFinished {
            await withCheckedContinuation { c in
                finishing = c; let part = parts.count
                // The file is usable even when the confirmation is lost.
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in guard let self, self.parts.count == part, self.finishing != nil else { return }; self.finished() }
            }
        }
        output = nil
    }
    private func finished() { partFinished = true; let c = finishing; finishing = nil; c?.resume() }
    private func began(_ e: Error?) {
        if e == nil { startedPart = Date() }
        let c = beginning; beginning = nil
        if let e { c?.resume(throwing: e) } else { c?.resume() }
    }
    private func failed(_ e: Error) {
        if beginning != nil { began(e); return }
        if let s = startedPart { done += Date().timeIntervalSince(s); startedPart = nil }
        finished(); onFailure?(e)
    }
    /// Callbacks arrive on ScreenCaptureKit's threads.
    private final class Proxy: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, @unchecked Sendable {
        weak var owner: RecordingSession?
        private func main(_ f: @escaping @MainActor (RecordingSession) -> Void) { DispatchQueue.main.async { MainActor.assumeIsolated { if let o = self.owner { f(o) } } } }
        func stream(_ s: SCStream, didStopWithError e: Error) { main { $0.failed(e) } }
        func recordingOutputDidStartRecording(_ o: SCRecordingOutput) { main { $0.began(nil) } }
        func recordingOutput(_ o: SCRecordingOutput, didFailWithError e: Error) { main { $0.failed(e) } }
        func recordingOutputDidFinishRecording(_ o: SCRecordingOutput) { main { $0.finished() } }
    }
    /// Moves or joins the parts into `folder`.
    func export(to folder: URL) async throws -> URL {
        let usable = parts.filter { ((try? FileManager.default.attributesOfItem(atPath: $0.path)[.size]) as? Int ?? 0) > 0 }
        guard !usable.isEmpty else { throw FeatureError("Nothing was recorded.") }
        let out = FinderFiles.uniqueURL(in: folder, base: ImageFile.name("Recording", Date()), ext: "mp4") { FileManager.default.fileExists(atPath: $0.path) }
        if usable.count == 1 { try FileManager.default.moveItem(at: usable[0], to: out); return out }
        try await SegmentJoiner.join(usable, to: out)
        _ = await Task.detached { SafeFiles.trash(usable) }.value
        return out
    }
}

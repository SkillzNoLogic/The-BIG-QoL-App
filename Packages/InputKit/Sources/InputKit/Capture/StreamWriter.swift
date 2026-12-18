import AVFoundation
import ScreenCaptureKit
import QoLCore

/// One file of a recording: the picture, plus the system sound and the microphone each on an audio track of its own.
/// Not thread-safe: use it from one serial queue.
final class PartWriter: @unchecked Sendable {
    enum Source: Int, CaseIterable, Sendable {
        case system, microphone
        var channels: Int { self == .system ? 2 : 1 }
    }
    let url: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private var audio: [Source: AVAssetWriterInput] = [:]
    /// Source time of the first picture; samples before it are dropped.
    private(set) var start: CMTime?
    private var last = CMTime.invalid

    init(url: URL, width: Int, height: Int, fps: Int, hevc: Bool, sources: [Source]) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: VideoMath.settings(width: width, height: height, fps: fps, hevc: hevc))
        video.expectsMediaDataInRealTime = true
        guard writer.canAdd(video) else { throw FeatureError("The video format is not supported on this Mac.") }
        writer.add(video)
        for s in sources {
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: VideoMath.audioSettings(channels: s.channels))
            i.expectsMediaDataInRealTime = true
            guard writer.canAdd(i) else { throw FeatureError("The sound format is not supported on this Mac.") }
            writer.add(i); audio[s] = i
        }
        guard writer.startWriting() else { throw writer.error ?? FeatureError("The recording file could not be created.") }
    }
    var error: Error? { writer.status == .failed ? writer.error ?? FeatureError("The recording could not be written.") : nil }

    /// The first picture starts the file. Returns true for that first one.
    @discardableResult func appendVideo(_ b: CMSampleBuffer) -> Bool {
        let t = b.presentationTimeStamp
        guard t.isValid, writer.status == .writing else { return false }
        var first = false
        if start == nil { writer.startSession(atSourceTime: t); start = t; first = true }
        guard let s = start, t >= s, video.isReadyForMoreMediaData else { return first }
        if video.append(b) { mark(t + (b.duration.isValid ? b.duration : .zero)) }
        return first
    }
    func appendAudio(_ b: CMSampleBuffer, from source: Source) {
        guard let s = start, writer.status == .writing, let i = audio[source], b.presentationTimeStamp.isValid, b.presentationTimeStamp >= s, i.isReadyForMoreMediaData else { return }
        if i.append(b) { mark(b.presentationTimeStamp + (b.duration.isValid ? b.duration : .zero)) }
    }
    private func mark(_ t: CMTime) { if !last.isValid || t > last { last = t } }

    /// Ends the file at `end` (the moment of pausing or stopping) so that a still screen keeps its length.
    /// Returns false when nothing was written; the file is then unusable.
    func finish(at end: CMTime?) async throws -> Bool {
        guard start != nil, last.isValid else { writer.cancelWriting(); return false }
        video.markAsFinished(); audio.values.forEach { $0.markAsFinished() }
        writer.endSession(atSourceTime: end.map { $0.isValid && $0 > last ? $0 : last } ?? last)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FeatureError("The recording could not be written.") }
        return true
    }
}

/// Receives ScreenCaptureKit samples on its own queue and hands them to the current part.
final class StreamSink: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "qol.screen-recorder", qos: .userInitiated)
    private var part: PartWriter?
    private var started: (@Sendable () -> Void)?
    var onFailure: (@Sendable (Error) -> Void)?

    /// `started` runs (on the sink's queue) when the first picture is in the file.
    func begin(_ p: PartWriter, started s: @escaping @Sendable () -> Void) { queue.async { self.part = p; self.started = s } }
    /// Detaches the current part and finishes it. False when it held nothing.
    func end(at t: CMTime?) async throws -> Bool {
        let p: PartWriter? = await withCheckedContinuation { c in queue.async { let p = self.part; self.part = nil; self.started = nil; c.resume(returning: p) } }
        guard let p else { return false }
        return try await p.finish(at: t)
    }
    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let p = part, b.isValid else { return }
        switch type {
        case .screen:
            guard Self.isComplete(b) else { return }
            if p.appendVideo(b) { started?(); started = nil }
        case .audio: p.appendAudio(b, from: .system)
        case .microphone: p.appendAudio(b, from: .microphone)
        @unknown default: return
        }
        if let e = p.error { part = nil; onFailure?(e) }
    }
    /// ScreenCaptureKit also sends frames that only say nothing changed.
    static func isComplete(_ b: CMSampleBuffer) -> Bool {
        guard b.imageBuffer != nil, let a = CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = a.first?[.status] as? Int, let s = SCFrameStatus(rawValue: raw) else { return false }
        return s == .complete
    }
}

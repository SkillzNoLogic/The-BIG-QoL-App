import Foundation
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import QoLCore

enum VideoCodec: String, CaseIterable, Codable, Sendable {
    case h264 = "H.264", hevc = "HEVC"
    var av: AVVideoCodecType { self == .h264 ? .h264 : .hevc }
}

struct VideoCompressOptions: Codable, Sendable, Equatable {
    enum Quality: String, CaseIterable, Codable, Sendable { case high = "High", medium = "Medium", small = "Small", target = "Target Size" }
    var quality: Quality = .medium
    var targetMB = 25.0
    var codec: VideoCodec = .h264
    /// Caps the shorter side (1080 = "1080p"); 0 keeps the resolution.
    var maxShortSide = 0
}

struct TimeRangeOption: Codable, Sendable, Equatable {
    /// Seconds. `end` 0 means to the end.
    var start = 0.0, end = 0.0
    func clamped(to duration: Double) throws -> (Double, Double) {
        let s = max(0, start), e = end > 0 ? min(end, duration) : duration
        guard e - s > 0.01 else { throw FeatureError("The range is empty: start must be before the end (clip is \(String(format: "%.1f", duration)) s)") }
        return (s, e)
    }
    var isWhole: Bool { start <= 0 && end <= 0 }
}

struct VideoEditOptions: Codable, Sendable, Equatable {
    enum Container: String, CaseIterable, Codable, Sendable { case same = "Same", mp4 = "MP4", mov = "MOV" }
    var range = TimeRangeOption()
    var mute = false
    var container: Container = .same
}

struct GIFOptions: Codable, Sendable, Equatable {
    var range = TimeRangeOption()
    var fps = 12.0
    var width = 480
    static let maxSeconds = 60.0
}

enum VideoMath {
    /// Output size for a cap on the shorter side; even numbers, as encoders require.
    static func size(_ w: Int, _ h: Int, maxShortSide cap: Int) -> (Int, Int) {
        let k = cap > 0 && min(w, h) > cap ? Double(cap) / Double(min(w, h)) : 1
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        return (even(Double(w) * k), even(Double(h) * k))
    }
    /// Bits per pixel per frame for each preset; HEVC needs about 60 % of the H.264 rate for similar quality.
    static func bitrate(_ q: VideoCompressOptions.Quality, width: Int, height: Int, fps: Double, codec: VideoCodec) -> Int {
        let bpp = switch q { case .high: 0.14; case .medium: 0.08; case .small, .target: 0.045 }
        let f = fps > 1 ? min(fps, 120) : 30
        return max(minVideoBitrate, Int(Double(width * height) * f * bpp * (codec == .hevc ? 0.6 : 1)))
    }
    static let minVideoBitrate = 100_000
    static func audioBitrate(_ q: VideoCompressOptions.Quality) -> Int { q == .high ? 160_000 : q == .medium ? 128_000 : 96_000 }
    /// Video bitrate that makes the file about `bytes` long (5 % container overhead); nil when unreachable.
    static func targetBitrate(bytes: Double, seconds: Double, audio: Int) -> Int? {
        guard seconds > 0 else { return nil }
        let v = Int(bytes * 8 * 0.95 / seconds) - audio
        return v >= minVideoBitrate ? v : nil
    }
    static func gifTimes(start: Double, end: Double, fps: Double) -> [Double] {
        let f = min(max(fps, 1), 50), n = max(1, Int(((end - start) * f).rounded(.down)))
        return (0..<n).map { start + Double($0) / f }
    }
}

enum MediaVideo {
    static func isVideo(_ u: URL) -> Bool { UTType(filenameExtension: u.pathExtension.lowercased())?.conforms(to: .movie) == true }

    static func fileType(for u: URL) -> (AVFileType, String) {
        switch u.pathExtension.lowercased() { case "mp4": (.mp4, "mp4"); case "m4v": (.m4v, "m4v"); default: (.mov, "mov") }
    }

    // MARK: Compress (reader → writer, so the bitrate and size are ours to choose)

    /// Writes to `out`. Returns a note for the user.
    static func compress(_ src: URL, to out: URL, _ o: VideoCompressOptions, cancel: Cancel, progress: @escaping @Sendable (Double) -> Void) async throws -> String {
        let asset = AVURLAsset(url: src)
        let duration = try await asset.load(.duration).seconds
        guard let vt = try await asset.loadTracks(withMediaType: .video).first else { throw FeatureError("“\(src.lastPathComponent)” has no video") }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let (natural, transform, fps) = try await vt.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let (w, h) = VideoMath.size(Int(abs(natural.width)), Int(abs(natural.height)), maxShortSide: o.maxShortSide)
        let abr = VideoMath.audioBitrate(o.quality)
        var note = ""
        let vbr: Int
        if o.quality == .target {
            guard let v = VideoMath.targetBitrate(bytes: o.targetMB * 1_000_000, seconds: duration, audio: audio.isEmpty ? 0 : abr) else {
                throw FeatureError("\(Int(o.targetMB)) MB is too small for \(Int(duration)) s of video; choose a larger size or a lower resolution")
            }
            vbr = v
        } else { vbr = VideoMath.bitrate(o.quality, width: w, height: h, fps: Double(fps), codec: o.codec) }

        let reader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: vt, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { throw FeatureError("This video cannot be decoded") }
        reader.add(vOut)
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var compression: [String: Any] = [AVVideoAverageBitRateKey: vbr, AVVideoMaxKeyFrameIntervalKey: max(1, Int((fps > 0 ? fps : 30) * 2))]
        if fps > 0 { compression[AVVideoExpectedSourceFrameRateKey] = Int(fps.rounded()) }
        if o.codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: o.codec.av, AVVideoWidthKey: w, AVVideoHeightKey: h,
                                                                         AVVideoScalingModeKey: AVVideoScalingModeResizeAspect, AVVideoCompressionPropertiesKey: compression])
        vIn.transform = transform
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { throw FeatureError("\(o.codec.rawValue) at \(w)×\(h) is not supported on this Mac") }
        writer.add(vIn)

        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput, Bool)] = [(vOut, vIn, true)]
        if !audio.isEmpty {
            let aOut = AVAssetReaderAudioMixOutput(audioTracks: audio, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                                                                                      AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
            var layout = AudioChannelLayout(); layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                                                                             AVEncoderBitRateKey: abr, AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)])
            aIn.expectsMediaDataInRealTime = false
            if reader.canAdd(aOut), writer.canAdd(aIn) { reader.add(aOut); writer.add(aIn); pairs.append((aOut, aIn, false)) } else { note = "Sound was left out: it could not be converted. " }
        }
        try await pump(reader: reader, writer: writer, pairs: pairs, duration: duration, cancel: cancel, progress: progress)
        if o.quality == .target, FileSize.of(out) > Int64(o.targetMB * 1_000_000) { note += "Came out above the target: the encoder needed more bits for this footage. " }
        return note + "\(w)×\(h) \(o.codec.rawValue)"
    }

    private final class Pump: @unchecked Sendable {
        let reader: AVAssetReader, writer: AVAssetWriter
        init(_ r: AVAssetReader, _ w: AVAssetWriter) { reader = r; writer = w }
    }
    /// One output/input pair, used only from its own serial queue.
    private final class Lane: @unchecked Sendable {
        let output: AVAssetReaderOutput, input: AVAssetWriterInput
        init(_ o: AVAssetReaderOutput, _ i: AVAssetWriterInput) { output = o; input = i }
    }

    /// Copies samples from reader outputs to writer inputs on their own queues until all are done.
    static func pump(reader: AVAssetReader, writer: AVAssetWriter, pairs: [(AVAssetReaderOutput, AVAssetWriterInput, Bool)], duration: Double,
                     cancel: Cancel, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard reader.startReading() else { throw FeatureError("Could not read the video: \(reader.error?.localizedDescription ?? "unknown error")") }
        guard writer.startWriting() else { reader.cancelReading(); throw FeatureError("Could not write the video: \(writer.error?.localizedDescription ?? "unknown error")") }
        writer.startSession(atSourceTime: .zero)
        let box = Pump(reader, writer)
        cancel.onCancel { box.reader.cancelReading() }
        let group = DispatchGroup()
        for (i, (output, input, isVideo)) in pairs.enumerated() {
            group.enter()
            let q = DispatchQueue(label: "media.pump.\(i)")
            let lane = Lane(output, input)
            let done = Once { lane.input.markAsFinished(); group.leave() }
            input.requestMediaDataWhenReady(on: q) {
                while lane.input.isReadyForMoreMediaData {
                    if cancel.isCancelled || box.reader.status != .reading { done.run(); return }
                    guard let s = lane.output.copyNextSampleBuffer() else { done.run(); return }
                    if isVideo, duration > 0 { progress(min(1, CMSampleBufferGetPresentationTimeStamp(s).seconds / duration)) }
                    if !lane.input.append(s) { done.run(); return }
                }
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in group.notify(queue: .global()) { c.resume() } }
        if cancel.isCancelled { writer.cancelWriting(); throw CancellationError() }
        if reader.status == .failed { writer.cancelWriting(); throw FeatureError("Reading failed: \(reader.error?.localizedDescription ?? "unknown error")") }
        await writer.finishWriting()
        guard writer.status == .completed else { throw FeatureError("Writing failed: \(writer.error?.localizedDescription ?? "unknown error")") }
        progress(1)
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var fired = false; private let body: () -> Void
        init(_ body: @escaping () -> Void) { self.body = body }
        func run() { let go = lock.withLock { () -> Bool in defer { fired = true }; return !fired }; if go { body() } }
    }

    // MARK: Edit (composition + export session; passthrough keeps quality when the container allows it)

    /// Returns the extension written.
    static func edit(_ src: URL, to outNoExt: URL, _ o: VideoEditOptions, cancel: Cancel, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: src)
        let duration = try await asset.load(.duration).seconds
        let (s, e) = try o.range.clamped(to: duration)
        let comp = try await composition(asset, start: s, end: e, video: true, audio: !o.mute)
        let (type, ext): (AVFileType, String) = switch o.container { case .same: fileType(for: src); case .mp4: (.mp4, "mp4"); case .mov: (.mov, "mov") }
        let out = outNoExt.appendingPathExtension(ext)
        var preset = AVAssetExportPresetPassthrough
        if await !AVAssetExportSession.compatibility(ofExportPreset: preset, with: comp, outputFileType: type) { preset = AVAssetExportPresetHighestQuality }
        try await export(comp, preset: preset, to: out, type: type, cancel: cancel, progress: progress)
        return out
    }

    static func extractAudio(_ src: URL, to out: URL, range: TimeRangeOption, cancel: Cancel, progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: src)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw FeatureError("“\(src.lastPathComponent)” has no sound") }
        let duration = try await asset.load(.duration).seconds
        let (s, e) = try range.clamped(to: duration)
        let comp = try await composition(asset, start: s, end: e, video: false, audio: true)
        try await export(comp, preset: AVAssetExportPresetAppleM4A, to: out, type: .m4a, cancel: cancel, progress: progress)
    }

    static func composition(_ asset: AVAsset, start: Double, end: Double, video: Bool, audio: Bool) async throws -> AVMutableComposition {
        let comp = AVMutableComposition()
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
        var added = 0
        for (type, on) in [(AVMediaType.video, video), (.audio, audio)] where on {
            for t in try await asset.loadTracks(withMediaType: type) {
                guard let ct = comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                let tr = try await t.load(.timeRange)
                let r = range.intersection(tr)
                guard r.duration.seconds > 0 else { comp.removeTrack(ct); continue }
                try ct.insertTimeRange(r, of: t, at: r.start - range.start)
                if type == .video { ct.preferredTransform = try await t.load(.preferredTransform) }
                added += 1
            }
        }
        guard added > 0 else { throw FeatureError(video ? "There is no video in that range" : "There is no sound in that range") }
        return comp
    }

    private final class SessionBox: @unchecked Sendable { let s: AVAssetExportSession; init(_ s: AVAssetExportSession) { self.s = s } }

    static func export(_ asset: AVAsset, preset: String, to out: URL, type: AVFileType, cancel: Cancel, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { throw FeatureError("This video cannot be exported here") }
        let box = SessionBox(session)
        let watcher = Task.detached {
            for await state in box.s.states(updateInterval: 0.2) { if case .exporting(let p) = state { progress(p.fractionCompleted) } }
        }
        defer { watcher.cancel() }
        let job = Task { try await box.s.export(to: out, as: type) }
        cancel.onCancel { job.cancel() }
        do { try await job.value } catch is CancellationError { throw CancellationError() } catch {
            if cancel.isCancelled { throw CancellationError() }
            throw FeatureError("Export failed: \(error.localizedDescription)")
        }
        progress(1)
    }

    // MARK: GIF

    static func gif(_ src: URL, to out: URL, _ o: GIFOptions, cancel: Cancel, progress: @escaping @Sendable (Double) -> Void) async throws -> Int {
        let asset = AVURLAsset(url: src)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw FeatureError("“\(src.lastPathComponent)” has no video") }
        let duration = try await asset.load(.duration).seconds
        let (s, e) = try o.range.clamped(to: duration)
        guard e - s <= GIFOptions.maxSeconds else { throw FeatureError("GIFs are limited to \(Int(GIFOptions.maxSeconds)) s; set a shorter range") }
        let times = VideoMath.gifTimes(start: s, end: e, fps: o.fps)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        let width = max(16, o.width)
        gen.maximumSize = CGSize(width: width, height: width * 4)
        let tol = CMTime(seconds: 0.5 / max(o.fps, 1), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol; gen.requestedTimeToleranceAfter = tol
        guard let dst = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, times.count, nil) else { throw FeatureError("GIF writing is not available") }
        CGImageDestinationSetProperties(dst, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let delay = 1 / min(max(o.fps, 1), 50)
        let frame = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary
        var n = 0
        for await r in gen.images(for: times.map { CMTime(seconds: $0, preferredTimescale: 600) }) {
            if cancel.isCancelled || Task.isCancelled { throw CancellationError() }
            let img = try r.image
            CGImageDestinationAddImage(dst, img, frame)
            n += 1; progress(Double(n) / Double(times.count))
        }
        guard n == times.count else { throw FeatureError("Only \(n) of \(times.count) frames could be read") }
        guard CGImageDestinationFinalize(dst) else { throw FeatureError("The GIF could not be written") }
        return n
    }
}

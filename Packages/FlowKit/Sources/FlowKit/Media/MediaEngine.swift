import Foundation
import QoLCore

enum MediaAction: String, CaseIterable, Sendable {
    case compress, edit, extractAudio, gif, convert, watermark, shrink, zip, unzip, text
    var title: String {
        switch self {
        case .compress: "Compress Video"; case .edit: "Edit Video"; case .extractAudio: "Extract Audio"; case .gif: "Make GIF"
        case .convert: "Convert Images"; case .watermark: "Watermark"; case .shrink: "Shrink"; case .zip: "Zip"; case .unzip: "Unzip"; case .text: "Extract Text"
        }
    }
    var isVideo: Bool { [.compress, .edit, .extractAudio, .gif].contains(self) }
    /// What the action accepts, for messages.
    var accepts: String {
        switch self { case .compress, .edit, .gif: "videos"; case .extractAudio: "videos"; case .convert, .watermark: "pictures"; case .shrink: "pictures or PDFs"; case .zip: "files or folders"; case .unzip: "zip archives"; case .text: "pictures or PDFs" }
    }
    func accepts(_ u: URL) -> Bool {
        switch self {
        case .compress, .edit, .extractAudio, .gif: MediaVideo.isVideo(u)
        case .convert, .watermark: MediaImage.isImage(u)
        case .shrink, .text: MediaImage.isImage(u) || MediaPDF.isPDF(u)
        case .zip: FileManager.default.fileExists(atPath: u.path)
        case .unzip: Archive.isZip(u)
        }
    }
}

struct MediaSettings: Sendable {
    var compress = VideoCompressOptions()
    var edit = VideoEditOptions()
    var gif = GIFOptions()
    var convert = ImageConvertOptions()
    var watermark = WatermarkOptions()
    var shrink = ShrinkOptions()
    var keepMetadata = false
    var zipTogether = true
}

struct MediaResult: Sendable {
    /// nil when nothing was kept (for example a "smaller" file that was not smaller).
    var output: URL?
    var note: String
}

/// Runs one job. Everything here is off the main thread and writes only new files.
enum MediaEngine {
    static func run(_ a: MediaAction, _ inputs: [URL], _ s: MediaSettings, plan: OutputPlan, cancel: Cancel,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> MediaResult {
        guard let src = inputs.first else { throw FeatureError("Nothing to do") }
        switch a {
        case .zip:
            let out = try await Archive.zip(inputs, plan: plan)
            return MediaResult(output: out, note: FileSize.of(out).fileSize)
        case .unzip:
            let out = try await Archive.unzip(src, plan: plan)
            return MediaResult(output: out, note: "Extracted")
        default: break
        }
        let scratch = try Scratch(near: plan.directory(for: src))
        defer { scratch.discard() }
        func keep(_ tmp: URL, suffix: String, ext: String, note: String = "") throws -> MediaResult {
            // A job cancelled while it was working leaves nothing behind.
            if cancel.isCancelled { throw CancellationError() }
            try Task.checkCancellation()
            let out = try plan.place(tmp, for: src, suffix: suffix, ext: ext)
            return MediaResult(output: out, note: note.isEmpty ? FileSize.of(out).fileSize : note)
        }
        func data(_ d: Data, suffix: String, ext: String) throws -> MediaResult {
            let tmp = scratch.file("out.\(ext)")
            try d.write(to: tmp, options: .withoutOverwriting)
            return try keep(tmp, suffix: suffix, ext: ext)
        }
        func ifSmaller(_ tmp: URL, suffix: String, ext: String, extra: String = "") throws -> MediaResult {
            let before = FileSize.of(src), after = FileSize.of(tmp)
            guard FileSize.worthKeeping(original: before, result: after) else {
                return MediaResult(output: nil, note: "Already compact (\(before.fileSize); result would be \(after.fileSize)); nothing saved")
            }
            let pct = Int((1 - Double(after) / Double(max(before, 1))) * 100)
            return try keep(tmp, suffix: suffix, ext: ext, note: "\(before.fileSize) → \(after.fileSize) (−\(pct) %)" + (extra.isEmpty ? "" : ", \(extra)"))
        }

        switch a {
        case .compress:
            let tmp = scratch.file("out.mp4")
            let note = try await MediaVideo.compress(src, to: tmp, s.compress, cancel: cancel, progress: progress)
            return try ifSmaller(tmp, suffix: "compressed", ext: "mp4", extra: note)
        case .edit:
            let out = try await MediaVideo.edit(src, to: scratch.file("out"), s.edit, cancel: cancel, progress: progress)
            return try keep(out, suffix: "edited", ext: out.pathExtension)
        case .extractAudio:
            let tmp = scratch.file("out.m4a")
            try await MediaVideo.extractAudio(src, to: tmp, range: s.edit.range, cancel: cancel, progress: progress)
            return try keep(tmp, suffix: "", ext: "m4a")
        case .gif:
            let tmp = scratch.file("out.gif")
            let n = try await MediaVideo.gif(src, to: tmp, s.gif, cancel: cancel, progress: progress)
            return try keep(tmp, suffix: "", ext: "gif", note: "\(n) frames, \(FileSize.of(tmp).fileSize)")
        case .convert:
            let o = s.convert
            let l = try MediaImage.load(src, resize: o.resize)
            let d = try MediaImage.encode(l.image, as: o.format, quality: o.quality, metadata: o.stripMetadata ? nil : MediaImage.keptMetadata(l.properties))
            let sameExt = src.pathExtension.lowercased() == o.format.ext || (o.format == .jpeg && src.pathExtension.lowercased() == "jpeg")
            return try data(d, suffix: sameExt || o.resize != .none ? "converted" : "", ext: o.format.ext)
        case .watermark:
            let l = try MediaImage.load(src)
            let marked = try Watermark.apply(try Watermark.mark(s.watermark), to: l.image, s.watermark)
            let f = l.format.flatMap { $0.writable ? $0 : nil } ?? .png
            return try data(try MediaImage.encode(marked, as: f, quality: 0.92, metadata: s.keepMetadata ? MediaImage.keptMetadata(l.properties) : nil), suffix: "watermarked", ext: f.ext)
        case .shrink:
            if MediaPDF.isPDF(src) {
                let tmp = scratch.file("out.pdf")
                try MediaPDF.shrink(src, to: tmp, quality: s.shrink.quality, dpi: s.shrink.pdfDPI)
                return try ifSmaller(tmp, suffix: "smaller", ext: "pdf")
            }
            let (d, f) = try Shrink.image(src, s.shrink, keepMetadata: s.keepMetadata)
            let tmp = scratch.file("out.\(f.ext)")
            try d.write(to: tmp, options: .withoutOverwriting)
            return try ifSmaller(tmp, suffix: "smaller", ext: f.ext)
        case .text:
            let t = try TextExtractor.text(of: src, cancel: cancel, progress: progress)
            return try data(Data(t.utf8), suffix: "", ext: "txt")
        case .zip, .unzip: fatalError("handled above")
        }
    }

    /// Splits a selection into jobs: zipping several items together is one job, everything else one per file.
    static func jobs(_ a: MediaAction, _ urls: [URL], zipTogether: Bool) -> (jobs: [[URL]], skipped: [URL]) {
        var seen = Set<String>()
        let unique = urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
        let ok = unique.filter(a.accepts), skipped = unique.filter { !a.accepts($0) }
        if a == .zip, zipTogether, ok.count > 1 { return ([ok], skipped) }
        return (ok.map { [$0] }, skipped)
    }
}

/// Forwards progress at most every percent, so that frame-by-frame callbacks do not flood the main thread.
final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1.0
    private let send: @Sendable (Double) -> Void
    init(_ send: @escaping @Sendable (Double) -> Void) { self.send = send }
    func callAsFunction(_ p: Double) {
        let go = lock.withLock { () -> Bool in guard p >= 1 || p - last >= 0.01 else { return false }; last = p; return true }
        if go { send(p) }
    }
}

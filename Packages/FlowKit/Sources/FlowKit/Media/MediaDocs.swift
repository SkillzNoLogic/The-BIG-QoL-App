import Foundation
import PDFKit
import Quartz
import Vision
import UniformTypeIdentifiers
import QoLCore

enum MediaPDF {
    static func isPDF(_ u: URL) -> Bool { u.pathExtension.lowercased() == "pdf" }

    /// The same kind of Quartz filter as Preview's "Reduce File Size", with our own settings:
    /// pictures are resampled to `dpi` at their placed size and re-compressed as JPEG. Text and vectors stay as they are.
    static func filter(quality: Double, dpi: Int) -> [String: Any] {
        ["Name": "BigQoL Shrink", "FilterType": 1, "Domains": ["Applications": true],
         "FilterData": ["ColorSettings": ["ImageSettings": ["Compression Quality": min(max(quality, 0.05), 1), "ImageCompression": "ImageJPEGCompress",
                                                            "ImageScaleSettings": ["ImageResolution": max(36, dpi), "ImageScaleInterpolate": true, "ImageSizeMax": 0, "ImageSizeMin": 0]]]]]
    }

    static func shrink(_ src: URL, to out: URL, quality: Double, dpi: Int) throws {
        guard let doc = PDFDocument(url: src) else { throw FeatureError("“\(src.lastPathComponent)” is not a readable PDF") }
        guard !doc.isLocked, !doc.isEncrypted else { throw FeatureError("“\(src.lastPathComponent)” is password-protected; rewriting would drop its protection") }
        guard let f = QuartzFilter(properties: filter(quality: quality, dpi: dpi)) else { throw FeatureError("The Quartz filter is not available on this Mac") }
        guard doc.write(to: out, withOptions: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): f]) else { throw FeatureError("The PDF could not be rewritten") }
    }
}

enum TextExtractor {
    /// On-device Vision text recognition.
    static func recognize(_ image: CGImage) throws -> String {
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        r.usesLanguageCorrection = true
        r.automaticallyDetectsLanguage = true
        // Vision reads transparent pixels as black, so dark text on a transparent background vanishes: read it on white first.
        let flat = MediaImage.flattened(image)
        try VNImageRequestHandler(cgImage: flat).perform([r])
        let text = (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        // Light text on a transparent background is the other way round.
        guard text.trimmed.isEmpty, flat !== image else { return text }
        try VNImageRequestHandler(cgImage: image).perform([r])
        return (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// Text layers are used as they are; pages without text (scans) are rendered and recognised.
    static func text(of url: URL, cancel: Cancel, progress: @escaping @Sendable (Double) -> Void) throws -> String {
        if MediaPDF.isPDF(url) {
            guard let doc = PDFDocument(url: url), let cg = CGPDFDocument(url as CFURL) else { throw FeatureError("“\(url.lastPathComponent)” is not a readable PDF") }
            guard !doc.isLocked else { throw FeatureError("“\(url.lastPathComponent)” is password-protected") }
            var pages: [String] = []
            for i in 0..<doc.pageCount {
                if cancel.isCancelled { throw CancellationError() }
                var t = doc.page(at: i)?.string?.trimmed ?? ""
                if t.isEmpty, let page = cg.page(at: i + 1), let img = render(page) { t = try recognize(img).trimmed }
                pages.append(t)
                progress(Double(i + 1) / Double(max(1, doc.pageCount)))
            }
            let joined = pages.enumerated().filter { !$0.element.isEmpty }.map { doc.pageCount > 1 ? "— Page \($0.offset + 1) —\n\($0.element)" : $0.element }.joined(separator: "\n\n")
            guard !joined.isEmpty else { throw FeatureError("No text found in “\(url.lastPathComponent)”") }
            return joined + "\n"
        }
        let t = try recognize(MediaImage.load(url, resize: .longest(4096)).image).trimmed
        guard !t.isEmpty else { throw FeatureError("No text found in “\(url.lastPathComponent)”") }
        return t + "\n"
    }

    /// About 200 dpi, capped at 4000 px on the long side.
    static func render(_ page: CGPDFPage) -> CGImage? {
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let k = min(200.0 / 72, 4000 / max(box.width, box.height))
        let w = Int(box.width * k), h = Int(box.height * k)
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.scaleBy(x: k, y: k); c.translateBy(x: -box.minX, y: -box.minY)
        c.drawPDFPage(page)
        return c.makeImage()
    }
}

enum Archive {
    static func isZip(_ u: URL) -> Bool { u.pathExtension.lowercased() == "zip" }

    /// One item → "Name.zip" (Finder style); several → one "Archive.zip" with all of them at the top level.
    static func zip(_ items: [URL], plan: OutputPlan) async throws -> URL {
        guard let first = items.first else { throw FeatureError("Nothing to zip") }
        let dir = plan.directory(for: first)
        let scratch = try Scratch(near: dir)
        defer { scratch.discard() }
        let tmp = scratch.file("out.zip")
        let r: ShellResult
        let name: String
        if items.count == 1 {
            name = first.lastPathComponent
            r = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, tmp.path], timeout: 6 * 3600)
        } else {
            name = "Archive"
            let stage = scratch.file("Archive")
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
            var used = Set<String>()
            for u in items {
                // Two items with the same name from different folders: keep both.
                var n = u.lastPathComponent, k = 2
                while used.contains(n.lowercased()) { n = "\(u.deletingPathExtension().lastPathComponent) \(k)" + (u.pathExtension.isEmpty ? "" : ".\(u.pathExtension)"); k += 1 }
                used.insert(n.lowercased())
                // A clone on APFS, so this costs no space; the original stays untouched.
                try FileManager.default.copyItem(at: u, to: stage.appendingPathComponent(n))
            }
            r = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", stage.path, tmp.path], timeout: 6 * 3600)
        }
        try Task.checkCancellation()
        guard r.ok else { throw FeatureError("ditto could not zip: \(r.stderr.trimmed.nilIfEmpty ?? "status \(r.status)")") }
        return try OutputPlan.place(tmp, in: dir, base: name, suffix: "", ext: "zip")
    }

    /// Entry names that would land outside the destination folder.
    static func unsafeEntries(_ names: [String]) -> [String] {
        names.filter { n in n.hasPrefix("/") || n.split(separator: "/").contains("..") }
    }

    /// Extracts next to the zip: a single top-level item keeps its name; otherwise a folder named after the archive.
    static func unzip(_ zip: URL, plan: OutputPlan) async throws -> URL {
        let list = await Shell.run("/usr/bin/zipinfo", ["-1", zip.path], timeout: 600)
        guard list.ok else { throw FeatureError("“\(zip.lastPathComponent)” is not a readable zip archive") }
        let bad = unsafeEntries(list.stdout.split(separator: "\n").map(String.init))
        guard bad.isEmpty else { throw FeatureError("“\(zip.lastPathComponent)” tries to write outside its folder (\(bad[0])); not extracted") }
        let dir = plan.directory(for: zip)
        let scratch = try Scratch(near: dir)
        defer { scratch.discard() }
        let stage = scratch.file("x")
        let r = await Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, stage.path], timeout: 6 * 3600)
        try Task.checkCancellation()
        guard r.ok else { throw FeatureError("ditto could not unzip: \(r.stderr.trimmed.nilIfEmpty ?? "status \(r.status)")") }
        let top = try FileManager.default.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil).filter { $0.lastPathComponent != "__MACOSX" && $0.lastPathComponent != ".DS_Store" }
        guard !top.isEmpty else { throw FeatureError("“\(zip.lastPathComponent)” is empty") }
        if top.count == 1 {
            let item = top[0]
            return try OutputPlan.place(item, in: dir, base: item.deletingPathExtension().lastPathComponent, suffix: "", ext: item.pathExtension)
        }
        return try OutputPlan.place(stage, in: dir, base: zip.deletingPathExtension().lastPathComponent, suffix: "", ext: "")
    }
}

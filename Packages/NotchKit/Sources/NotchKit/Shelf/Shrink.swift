import Foundation
import ImageIO
import PDFKit
import Quartz
import UniformTypeIdentifiers
import QoLCore

/// Makes smaller copies of images and PDFs. Originals are never changed; a copy is only kept when it really is smaller.
enum Shrinker {
    /// Longest side of a shrunk image, in pixels.
    static let maxPixels = 2560
    static let jpegQuality = 0.72

    enum Kind { case image, pdf }
    static func kind(of u: URL) -> Kind? {
        guard let t = UTType(filenameExtension: u.pathExtension) else { return nil }
        if t.conforms(to: .pdf) { return .pdf }
        if t.conforms(to: .image), !t.conforms(to: .svg), t != .ico { return .image }
        return nil
    }

    /// Worth keeping: at least 5 % smaller than the original.
    static func worthKeeping(_ new: Int, original: Int64) -> Bool { new > 0 && Int64(new) * 100 <= original * 95 }

    struct Encoded { var data: Data; var ext: String }

    /// Re-encodes, and scales down when larger than `maxPixels`. Images with transparency stay PNG, others become JPEG.
    static func image(_ u: URL, maxPixels: Int = maxPixels) throws -> Encoded {
        guard let src = CGImageSourceCreateWithURL(u as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw FeatureError("\(u.lastPathComponent) is not an image that can be read.") }
        guard CGImageSourceGetCount(src) == 1 else { throw FeatureError("\(u.lastPathComponent) is animated or has several pages; it was left alone.") }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard w > 0, h > 0 else { throw FeatureError("\(u.lastPathComponent) has no size.") }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: min(max(w, h), maxPixels), kCGImageSourceShouldCacheImmediately: true]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw FeatureError("\(u.lastPathComponent) could not be decoded.") }
        let alpha: Bool = switch img.alphaInfo { case .none, .noneSkipFirst, .noneSkipLast: false; default: props[kCGImagePropertyHasAlpha] as? Bool ?? true }
        let type: UTType = alpha ? .png : .jpeg
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { throw FeatureError("Could not encode \(type.preferredFilenameExtension ?? "image").") }
        CGImageDestinationAddImage(dst, img, alpha ? nil : [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw FeatureError("Could not encode \(u.lastPathComponent).") }
        return Encoded(data: out as Data, ext: alpha ? "png" : "jpg")
    }

    /// Pixels per inch that images in a shrunk PDF keep: sharp on screen and fine for most printing.
    static let pdfResolution = 150

    /// Saves again through a Quartz filter that resamples images to `pdfResolution` and stores them as JPEG.
    /// Text and vector drawings stay as they are.
    static func pdf(_ u: URL) throws -> Encoded {
        guard let doc = PDFDocument(url: u) else { throw FeatureError("\(u.lastPathComponent) is not a PDF that can be read.") }
        guard !doc.isLocked, !doc.isEncrypted else { throw FeatureError("\(u.lastPathComponent) is protected with a password; it was left alone.") }
        let settings: [String: Any] = [
            "Compression Quality": jpegQuality, "ImageCompression": "ImageJPEGCompress",
            "ImageScaleSettings": ["ImageResolution": pdfResolution, "ImageScaleInterpolate": true, "ImageSizeMax": 3000, "ImageSizeMin": 0],
        ]
        let props: [String: Any] = ["Name": "Make Smaller", "FilterType": 1, "Domains": ["Applications": true],
                                    "FilterData": ["ColorSettings": ["ImageSettings": settings]]]
        guard let filter = QuartzFilter(properties: props) else { throw FeatureError("macOS could not prepare the PDF filter.") }
        guard let d = doc.dataRepresentation(options: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter]) else { throw FeatureError("Could not save \(u.lastPathComponent) again.") }
        return Encoded(data: d, ext: "pdf")
    }

    /// Writes a smaller copy next to the original (or into `dir`) as "Name (smaller).ext". Nil when it would not be smaller.
    static func shrink(_ u: URL, into dir: URL) throws -> URL? {
        guard let k = kind(of: u) else { throw FeatureError("\(u.lastPathComponent) is not an image or PDF.") }
        let original = Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let e = k == .pdf ? try pdf(u) : try image(u)
        guard worthKeeping(e.data.count, original: original) else { return nil }
        let base = u.deletingPathExtension().lastPathComponent + " (smaller)." + e.ext
        for _ in 0..<50 {
            let out = ShelfStore.free(base, in: dir)
            do { try e.data.write(to: out, options: .withoutOverwriting); return out }
            catch CocoaError.fileWriteFileExists { continue }
        }
        throw FeatureError("No free name for \(base).")
    }
}

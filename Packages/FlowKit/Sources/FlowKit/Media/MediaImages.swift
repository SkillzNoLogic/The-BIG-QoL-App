import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
import QoLCore

enum ImageFormat: String, CaseIterable, Codable, Sendable {
    case png = "PNG", jpeg = "JPEG", heic = "HEIC", tiff = "TIFF", webp = "WebP"
    var type: UTType { switch self { case .png: .png; case .jpeg: .jpeg; case .heic: .heic; case .tiff: .tiff; case .webp: .webP } }
    var ext: String { switch self { case .png: "png"; case .jpeg: "jpg"; case .heic: "heic"; case .tiff: "tiff"; case .webp: "webp" } }
    var lossy: Bool { self == .jpeg || self == .heic || self == .webp }
    /// Whether ImageIO on this Mac can write the format. WebP is read-only on current macOS.
    var writable: Bool { MediaImage.writableTypes.contains(type.identifier) }
    static func of(_ uti: String) -> ImageFormat? { allCases.first { $0.type.identifier == uti } }
}

enum ResizeSpec: Codable, Sendable, Equatable {
    case none, longest(Int), percent(Double)
    /// Target pixel size. Never enlarges: a longest side above the original keeps the original, percent is capped at 100.
    func size(_ w: Int, _ h: Int) -> (Int, Int) {
        switch self {
        case .none: return (w, h)
        case .longest(let l):
            guard l > 0, max(w, h) > l else { return (w, h) }
            let k = Double(l) / Double(max(w, h))
            return (max(1, Int((Double(w) * k).rounded())), max(1, Int((Double(h) * k).rounded())))
        case .percent(let p):
            let k = min(max(p, 1), 100) / 100
            return (max(1, Int((Double(w) * k).rounded())), max(1, Int((Double(h) * k).rounded())))
        }
    }
}

struct LoadedImage {
    let image: CGImage
    /// Properties of the original (EXIF, GPS, …), for when metadata is kept.
    let properties: [CFString: Any]
    let format: ImageFormat?
    let typeIdentifier: String
}

enum MediaImage {
    static let writableTypes = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    static let readableTypes = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])
    static func isImage(_ u: URL) -> Bool {
        guard let t = UTType(filenameExtension: u.pathExtension.lowercased()) else { return false }
        return t.conforms(to: .image) && readableTypes.contains(t.identifier) || t == .webP
    }

    /// Decodes upright (EXIF orientation applied), optionally scaled down. Only the first frame of animations.
    static func load(_ url: URL, resize: ResizeSpec = .none) throws -> LoadedImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0, let type = CGImageSourceGetType(src) as String?,
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = p[kCGImagePropertyPixelWidth] as? Int, let ph = p[kCGImagePropertyPixelHeight] as? Int
        else { throw FeatureError("“\(url.lastPathComponent)” is not a picture this Mac can read") }
        let orientation = p[kCGImagePropertyOrientation] as? Int ?? 1
        let (w, h) = orientation >= 5 ? (ph, pw) : (pw, ph)
        let (tw, th) = resize.size(w, h)
        guard let i = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                   kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: max(tw, th)] as CFDictionary)
        else { throw FeatureError("“\(url.lastPathComponent)” could not be decoded") }
        return LoadedImage(image: i, properties: p, format: ImageFormat.of(type), typeIdentifier: type)
    }

    /// Metadata worth carrying over, with orientation reset because pixels are written upright.
    static func keptMetadata(_ p: [CFString: Any]) -> [CFString: Any] {
        var out: [CFString: Any] = [:]
        for k in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyTIFFDictionary] {
            if var d = p[k] as? [CFString: Any] {
                if k == kCGImagePropertyTIFFDictionary { d[kCGImagePropertyTIFFOrientation] = 1 }
                if k == kCGImagePropertyExifDictionary { d.removeValue(forKey: kCGImagePropertyExifPixelXDimension); d.removeValue(forKey: kCGImagePropertyExifPixelYDimension) }
                out[k] = d
            }
        }
        out[kCGImagePropertyOrientation] = 1
        return out
    }

    static func hasAlpha(_ i: CGImage) -> Bool {
        switch i.alphaInfo { case .none, .noneSkipFirst, .noneSkipLast: false; default: true }
    }
    static func flattened(_ i: CGImage) -> CGImage {
        guard hasAlpha(i), let c = CGContext(data: nil, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return i }
        c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: i.width, height: i.height))
        c.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
        return c.makeImage() ?? i
    }

    /// `metadata` nil writes pixels only (location, camera and dates are dropped).
    static func encode(_ image: CGImage, as f: ImageFormat, quality: Double, metadata: [CFString: Any]? = nil) throws -> Data {
        guard f.writable else { throw FeatureError("This Mac can read \(f.rawValue) but cannot write it") }
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, f.type.identifier as CFString, 1, nil) else { throw FeatureError("\(f.rawValue) is not available on this Mac") }
        var props = metadata ?? [:]
        if f.lossy { props[kCGImageDestinationLossyCompressionQuality] = min(max(quality, 0.05), 1) }
        if f == .tiff {
            var t = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            t[kCGImagePropertyTIFFCompression] = 5 // LZW, lossless
            props[kCGImagePropertyTIFFDictionary] = t
        }
        CGImageDestinationAddImage(dst, f == .jpeg ? flattened(image) : image, props as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw FeatureError("The picture could not be encoded as \(f.rawValue)") }
        return d as Data
    }
}

// MARK: Convert

struct ImageConvertOptions: Codable, Sendable, Equatable {
    var format: ImageFormat = .jpeg
    var resize: ResizeSpec = .none
    var quality: Double = 0.85
    var stripMetadata = true
}

// MARK: Watermark

enum WatermarkPosition: String, CaseIterable, Codable, Sendable {
    case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight
    var title: String {
        switch self { case .topLeft: "Top Left"; case .top: "Top"; case .topRight: "Top Right"; case .left: "Left"; case .center: "Center"; case .right: "Right"; case .bottomLeft: "Bottom Left"; case .bottom: "Bottom"; case .bottomRight: "Bottom Right" }
    }
}

struct WatermarkOptions: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case text, image }
    var kind: Kind = .text
    var text = ""
    var imagePath = ""
    var position: WatermarkPosition = .bottomRight
    var opacity = 0.6
    /// Width of the mark as a fraction of the picture's width.
    var scale = 0.25
    /// Distance from the edges as a fraction of the shorter side.
    var margin = 0.03
}

enum Watermark {
    /// Size of the mark: `scale` of the canvas width, aspect kept, never taller than the canvas allows.
    static func markSize(_ natural: CGSize, canvas: CGSize, scale: Double, margin: CGFloat) -> CGSize {
        guard natural.width > 0, natural.height > 0 else { return .zero }
        var w = canvas.width * CGFloat(min(max(scale, 0.01), 1)), h = w * natural.height / natural.width
        let maxW = canvas.width - 2 * margin, maxH = canvas.height - 2 * margin
        if w > maxW { h *= maxW / w; w = maxW }
        if h > maxH { w *= maxH / h; h = maxH }
        return CGSize(width: max(1, w.rounded()), height: max(1, h.rounded()))
    }
    /// Rectangle in Core Graphics coordinates (origin at the bottom left).
    static func rect(_ mark: CGSize, canvas: CGSize, position: WatermarkPosition, margin: CGFloat) -> CGRect {
        let left = margin, hMid = (canvas.width - mark.width) / 2, right = canvas.width - margin - mark.width
        let bottom = margin, vMid = (canvas.height - mark.height) / 2, top = canvas.height - margin - mark.height
        let (x, y): (CGFloat, CGFloat) = switch position {
        case .topLeft: (left, top); case .top: (hMid, top); case .topRight: (right, top)
        case .left: (left, vMid); case .center: (hMid, vMid); case .right: (right, vMid)
        case .bottomLeft: (left, bottom); case .bottom: (hMid, bottom); case .bottomRight: (right, bottom)
        }
        return CGRect(x: x.rounded(), y: y.rounded(), width: mark.width, height: mark.height)
    }

    /// White text with a soft dark shadow, rendered large so that it scales down cleanly.
    static func textImage(_ text: String) throws -> CGImage {
        let t = text.trimmed
        guard !t.isEmpty else { throw FeatureError("Type the watermark text first") }
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 160, nil)
        let attr = NSAttributedString(string: t, attributes: [kCTFontAttributeName as NSAttributedString.Key: font, kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 1, alpha: 1)])
        let line = CTLineCreateWithAttributedString(attr)
        let b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let pad: CGFloat = 24
        let w = Int(ceil(b.width + 2 * pad)), h = Int(ceil(b.height + 2 * pad))
        guard w > 0, h > 0, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw FeatureError("The text could not be drawn") }
        c.setShadow(offset: CGSize(width: 0, height: -4), blur: 12, color: CGColor(gray: 0, alpha: 0.6))
        c.textPosition = CGPoint(x: pad - b.minX, y: pad - b.minY)
        CTLineDraw(line, c)
        guard let i = c.makeImage() else { throw FeatureError("The text could not be drawn") }
        return i
    }

    static func mark(_ o: WatermarkOptions) throws -> CGImage {
        switch o.kind {
        case .text: return try textImage(o.text)
        case .image:
            guard !o.imagePath.isEmpty else { throw FeatureError("Choose a watermark picture first") }
            return try MediaImage.load(URL(fileURLWithPath: o.imagePath)).image
        }
    }

    static func apply(_ mark: CGImage, to base: CGImage, _ o: WatermarkOptions) throws -> CGImage {
        let canvas = CGSize(width: base.width, height: base.height)
        let margin = (min(canvas.width, canvas.height) * CGFloat(o.margin)).rounded()
        let size = markSize(CGSize(width: mark.width, height: mark.height), canvas: canvas, scale: o.scale, margin: margin)
        let r = rect(size, canvas: canvas, position: o.position, margin: margin)
        guard let c = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw FeatureError("The picture is too large") }
        c.interpolationQuality = .high
        c.draw(base, in: CGRect(origin: .zero, size: canvas))
        c.setAlpha(CGFloat(min(max(o.opacity, 0), 1)))
        c.draw(mark, in: r)
        guard let out = c.makeImage() else { throw FeatureError("The picture could not be created") }
        return out
    }
}

// MARK: Shrink

struct ShrinkOptions: Codable, Sendable, Equatable {
    var quality = 0.7
    /// 0 keeps the size.
    var longest = 0
    /// Resolution pictures inside PDFs are resampled to.
    var pdfDPI = 144
}

enum Shrink {
    /// Re-encodes in the same family; formats this Mac cannot write (WebP, GIF, …) become JPEG.
    static func target(for f: ImageFormat?) -> ImageFormat {
        guard let f, f.writable else { return .jpeg }
        return f
    }
    static func image(_ url: URL, _ o: ShrinkOptions, keepMetadata: Bool) throws -> (Data, ImageFormat) {
        let l = try MediaImage.load(url, resize: o.longest > 0 ? .longest(o.longest) : .none)
        let f = target(for: l.format)
        return (try MediaImage.encode(l.image, as: f, quality: o.quality, metadata: keepMetadata ? MediaImage.keptMetadata(l.properties) : nil), f)
    }
}

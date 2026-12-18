import AppKit
import CoreText
import ImageIO
import QoLCore

/// Linear history of a value. Changes that share a key one after another (a slider being dragged) are one step.
struct UndoStack<State: Equatable> {
    private(set) var current: State
    private var past: [State] = [], future: [State] = []
    private var lastKey: String?
    let limit: Int
    init(_ s: State, limit: Int = 200) { current = s; self.limit = max(1, limit) }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var depth: Int { past.count }
    mutating func apply(_ key: String? = nil, _ f: (inout State) -> Void) {
        var n = current; f(&n)
        guard n != current else { return }
        if key == nil || key != lastKey { past.append(current); if past.count > limit { past.removeFirst(past.count - limit) } }
        future = []; current = n; lastKey = key
    }
    @discardableResult mutating func undo() -> Bool {
        guard let p = past.popLast() else { return false }
        future.append(current); current = p; lastKey = nil; return true
    }
    @discardableResult mutating func redo() -> Bool {
        guard let n = future.popLast() else { return false }
        past.append(current); current = n; lastKey = nil; return true
    }
}

struct ShotBackground: Codable, Equatable {
    enum Fill: String, Codable, CaseIterable { case solid, gradient; var title: String { self == .solid ? "Solid" : "Gradient" } }
    var enabled = false
    var fill = Fill.gradient
    var color1 = CodableColor(r: 0.38, g: 0.45, b: 0.98)
    var color2 = CodableColor(r: 0.95, g: 0.42, b: 0.62)
    /// Degrees: 0 runs left to right, 90 bottom to top.
    var angle = 135.0
    /// Points around the picture.
    var padding = 48.0
    /// Points.
    var corner = 10.0
    /// Blur of the shadow in points; 0 for none.
    var shadow = 18.0
}

struct ShotWatermark: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable { case text, image; var title: String { self == .text ? "Text" : "Image" } }
    enum Place: String, Codable, CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight, center
        var title: String { switch self { case .topLeft: "Top Left"; case .topRight: "Top Right"; case .bottomLeft: "Bottom Left"; case .bottomRight: "Bottom Right"; case .center: "Centre" } }
    }
    var enabled = false
    var kind = Kind.text
    var text = ""
    var imagePath = ""
    var place = Place.bottomRight
    var opacity = 0.6
    /// Width of the watermark as a share of the picture's width.
    var size = 0.2
    var isUsable: Bool { enabled && (kind == .text ? !text.trimmingCharacters(in: .whitespaces).isEmpty : !imagePath.isEmpty) }
}

/// Everything the editor changes. Undo and redo work on whole documents.
struct ShotDocument: Equatable {
    var marks: [Annotation] = []
    /// In picture pixels; nil keeps the whole picture.
    var crop: CGRect?
    var background = ShotBackground()
    var watermark = ShotWatermark()
    /// The number the next numbered step gets.
    var nextStep: Int { (marks.lazy.filter { $0.tool == .step }.map(\.number).max() ?? 0) + 1 }
}

enum CropMath {
    static let minimum: CGFloat = 8
    /// A dragged crop snapped to whole pixels and kept inside the picture. nil when too small to mean anything.
    static func normalize(_ r: CGRect, in size: CGSize) -> CGRect? {
        let s = r.standardized
        let x0 = min(max(s.minX.rounded(), 0), size.width), x1 = min(max(s.maxX.rounded(), 0), size.width)
        let y0 = min(max(s.minY.rounded(), 0), size.height), y1 = min(max(s.maxY.rounded(), 0), size.height)
        guard x1 - x0 >= minimum, y1 - y0 >= minimum else { return nil }
        let c = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        return c == CGRect(origin: .zero, size: size) ? nil : c
    }
    /// The part of a mark's rectangle that survives a crop, in the coordinates of the cropped picture.
    static func visible(_ r: CGRect, crop: CGRect) -> CGRect? {
        let v = r.standardized.intersection(crop)
        guard !v.isNull, v.width > 0, v.height > 0 else { return nil }
        return v.offsetBy(dx: -crop.minX, dy: -crop.minY)
    }
}

enum ShotLayout {
    struct Result: Equatable { var canvas: CGSize; var image: CGRect; var corner: CGFloat; var shadow: CGFloat }
    /// Where the (cropped) picture goes on the output, in pixels. `scale` turns the style's points into pixels.
    static func layout(image s: CGSize, scale: CGFloat, background b: ShotBackground) -> Result {
        guard b.enabled else { return Result(canvas: s, image: CGRect(origin: .zero, size: s), corner: 0, shadow: 0) }
        let k = max(scale, 0.1), p = max(0, (b.padding * k).rounded())
        return Result(canvas: CGSize(width: s.width + 2 * p, height: s.height + 2 * p), image: CGRect(x: p, y: p, width: s.width, height: s.height),
                      corner: min(max(0, b.corner * k), min(s.width, s.height) / 2), shadow: p > 0 ? max(0, b.shadow * k) : 0)
    }
    /// Start and end of a linear gradient at `angle` degrees that spans the whole canvas.
    static func gradient(canvas c: CGSize, angle: Double) -> (CGPoint, CGPoint) {
        let a = angle * .pi / 180, dx = cos(a), dy = sin(a)
        let half = (abs(c.width * dx) + abs(c.height * dy)) / 2
        let m = CGPoint(x: c.width / 2, y: c.height / 2)
        return (CGPoint(x: m.x - dx * half, y: m.y - dy * half), CGPoint(x: m.x + dx * half, y: m.y + dy * half))
    }
    /// Size of a watermark whose natural size is `natural`: `fraction` of the picture's width, never taller than half of it.
    static func watermarkSize(natural n: CGSize, image: CGSize, fraction: Double) -> CGSize {
        guard n.width > 0, n.height > 0 else { return .zero }
        let w = image.width * min(max(fraction, 0.02), 1), k = min(w / n.width, image.height * 0.5 / n.height)
        return CGSize(width: n.width * k, height: n.height * k)
    }
    /// Placement inside `r` with a margin of 3% of the shorter side.
    static func watermark(_ z: CGSize, in r: CGRect, place: ShotWatermark.Place) -> CGRect {
        let m = (min(r.width, r.height) * 0.03).rounded()
        let x: CGFloat, y: CGFloat
        switch place {
        case .topLeft: x = r.minX + m; y = r.maxY - m - z.height
        case .topRight: x = r.maxX - m - z.width; y = r.maxY - m - z.height
        case .bottomLeft: x = r.minX + m; y = r.minY + m
        case .bottomRight: x = r.maxX - m - z.width; y = r.minY + m
        case .center: x = r.midX - z.width / 2; y = r.midY - z.height / 2
        }
        return CGRect(x: x, y: y, width: z.width, height: z.height)
    }
}

/// Converts between output pixels and picture pixels.
struct ShotGeometry: Equatable {
    var layout: ShotLayout.Result
    var crop: CGRect
    func toImage(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - layout.image.minX + crop.minX, y: p.y - layout.image.minY + crop.minY) }
    func toCanvas(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - crop.minX + layout.image.minX, y: p.y - crop.minY + layout.image.minY) }
}

/// Puts the marked-up picture, its crop, background and watermark together. Core Graphics only, so it runs on any thread.
struct ShotComposer {
    let renderer: AnnotationRenderer
    let scale: CGFloat
    var doc: ShotDocument
    var watermarkImage: CGImage?

    var crop: CGRect { doc.crop ?? CGRect(origin: .zero, size: renderer.size) }
    var layout: ShotLayout.Result { ShotLayout.layout(image: crop.size, scale: scale, background: doc.background) }
    var geometry: ShotGeometry { ShotGeometry(layout: layout, crop: crop) }

    static func context(_ s: CGSize) -> CGContext? {
        CGContext(data: nil, width: Int(s.width), height: Int(s.height), bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
    /// Full resolution. Call off the main thread.
    func render() -> CGImage? {
        let l = layout
        guard l.canvas.width >= 1, l.canvas.height >= 1, let c = Self.context(l.canvas) else { return nil }
        c.interpolationQuality = .high
        draw(in: c); return c.makeImage()
    }
    /// Draws in output pixels (origin bottom left). `extra` are marks still being drawn.
    func draw(in c: CGContext, extra: [Annotation] = []) {
        let l = layout, b = doc.background
        if b.enabled {
            c.saveGState()
            if b.fill == .gradient, let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [b.color1.cg, b.color2.cg] as CFArray, locations: [0, 1]) {
                let (p0, p1) = ShotLayout.gradient(canvas: l.canvas, angle: b.angle)
                c.drawLinearGradient(g, start: p0, end: p1, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            } else { c.setFillColor(b.color1.cg); c.fill(CGRect(origin: .zero, size: l.canvas)) }
            c.restoreGState()
        }
        let shape = CGPath(roundedRect: l.image, cornerWidth: l.corner, cornerHeight: l.corner, transform: nil)
        if l.shadow > 0 {
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -l.shadow * 0.3), blur: l.shadow, color: CGColor(gray: 0, alpha: 0.45))
            c.setFillColor(CGColor(gray: 0, alpha: 1)); c.addPath(shape); c.fillPath()
            c.restoreGState()
        }
        c.saveGState()
        c.addPath(shape); c.clip()
        c.translateBy(x: l.image.minX - crop.minX, y: l.image.minY - crop.minY)
        renderer.draw(doc.marks + extra, in: c)
        c.restoreGState()
        drawWatermark(in: c, image: l.image)
    }
    private func drawWatermark(in c: CGContext, image r: CGRect) {
        let w = doc.watermark
        guard w.isUsable else { return }
        c.saveGState(); defer { c.restoreGState() }
        c.setAlpha(min(max(w.opacity, 0.05), 1))
        switch w.kind {
        case .text:
            let probe = AnnotationRenderer.text(w.text, size: 100, color: CGColor(gray: 1, alpha: 1), outline: nil)
            let natural = AnnotationRenderer.measure(probe)
            let z = ShotLayout.watermarkSize(natural: natural, image: r.size, fraction: w.size)
            guard z.width > 0 else { return }
            let s = AnnotationRenderer.text(w.text, size: 100 * z.width / natural.width, color: CGColor(gray: 1, alpha: 1), outline: nil)
            let box = ShotLayout.watermark(AnnotationRenderer.measure(s), in: r, place: w.place)
            c.setShadow(offset: CGSize(width: 0, height: -1), blur: max(2, z.height * 0.08), color: CGColor(gray: 0, alpha: 0.6))
            AnnotationRenderer.drawText(s, in: box.insetBy(dx: -1, dy: 0), c)
        case .image:
            guard let i = watermarkImage else { return }
            let z = ShotLayout.watermarkSize(natural: CGSize(width: i.width, height: i.height), image: r.size, fraction: w.size)
            c.interpolationQuality = .high; c.draw(i, in: ShotLayout.watermark(z, in: r, place: w.place))
        }
    }
    /// Loads a watermark picture. Call off the main thread.
    static func loadImage(_ path: String) -> CGImage? {
        guard !path.isEmpty, let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: (path as NSString).expandingTildeInPath) as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
    }
}

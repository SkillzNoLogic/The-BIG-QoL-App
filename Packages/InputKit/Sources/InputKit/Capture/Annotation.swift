import AppKit
import CoreImage
import CoreText
import QoLCore

/// One mark on a picture. Pixel coordinates of the captured image, origin at the bottom left.
struct Annotation: Identifiable, Equatable {
    enum Tool: String, CaseIterable, Codable {
        case arrow, box, ellipse, line, pen, text, highlight, step, redact, pixelate, blur, crop
        var title: String {
            switch self {
            case .arrow: "Arrow"; case .box: "Rectangle"; case .ellipse: "Ellipse"; case .line: "Line"; case .pen: "Freehand"; case .text: "Text"
            case .highlight: "Highlighter"; case .step: "Numbered Step"; case .redact: "Redact"; case .pixelate: "Pixelate"; case .blur: "Blur"; case .crop: "Crop"
            }
        }
        var icon: String {
            switch self {
            case .arrow: "arrow.up.right"; case .box: "rectangle"; case .ellipse: "circle"; case .line: "line.diagonal"; case .pen: "scribble"; case .text: "textformat"
            case .highlight: "highlighter"; case .step: "1.circle"; case .redact: "rectangle.fill"; case .pixelate: "squareshape.split.3x3"; case .blur: "drop.halffull"; case .crop: "crop"
            }
        }
        /// Keyboard shortcut in the editor.
        var key: Character {
            switch self {
            case .arrow: "a"; case .box: "r"; case .ellipse: "o"; case .line: "l"; case .pen: "p"; case .text: "t"
            case .highlight: "h"; case .step: "n"; case .redact: "x"; case .pixelate: "m"; case .blur: "b"; case .crop: "c"
            }
        }
        /// Marks drawn from a drag between two corners.
        var usesRect: Bool { [.box, .ellipse, .highlight, .redact, .pixelate, .blur, .crop].contains(self) }
    }
    var id = UUID()
    var tool: Tool
    var start: CGPoint
    var end: CGPoint
    var color: CodableColor
    var width: CGFloat
    var text = ""
    /// Freehand points, in order.
    var points: [CGPoint] = []
    /// Numbered steps: the number shown.
    var number = 0
    var rect: CGRect { Geo.rect(start, end) }
    /// Too small to have been meant.
    var isEmpty: Bool {
        switch tool {
        case .text: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .step: number < 1
        case .pen: points.count < 2 || zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } < 4
        case .crop: true // a crop is not a mark
        default: tool.usesRect ? (rect.width < 3 || rect.height < 3) : hypot(end.x - start.x, end.y - start.y) < 4
        }
    }
    /// Diameter of a numbered step.
    var stepSize: CGFloat { max(20, width * 4.5) }
}

/// Draws marks over a picture with Core Graphics. Safe to use off the main thread; one instance per thread.
final class AnnotationRenderer {
    let base: CGImage
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var cache: [UUID: (CGRect, CGImage)] = [:]
    init(_ i: CGImage) { base = i }
    var size: CGSize { CGSize(width: base.width, height: base.height) }

    static func arrow(_ a: CGPoint, _ b: CGPoint, width w: CGFloat) -> CGPath {
        let p = CGMutablePath(), len = hypot(b.x - a.x, b.y - a.y)
        guard len > 0 else { return p }
        let u = CGPoint(x: (b.x - a.x) / len, y: (b.y - a.y) / len), n = CGPoint(x: -u.y, y: u.x), head = min(w * 4.5, len * 0.6), half = head * 0.55
        func at(_ d: CGFloat, _ s: CGFloat) -> CGPoint { CGPoint(x: a.x + u.x * d + n.x * s, y: a.y + u.y * d + n.y * s) }
        p.addLines(between: [at(0, w * 0.25), at(len - head, w * 0.5), at(len - head, half), b, at(len - head, -half), at(len - head, -w * 0.5), at(0, -w * 0.25)])
        p.closeSubpath(); return p
    }
    /// A smooth line through freehand points: curves between the midpoints of each pair.
    static func freehand(_ pts: [CGPoint]) -> CGPath {
        let p = CGMutablePath()
        guard let first = pts.first else { return p }
        p.move(to: first)
        guard pts.count > 2 else { pts.dropFirst().forEach { p.addLine(to: $0) }; return p }
        for i in 1..<pts.count - 1 {
            let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
            p.addQuadCurve(to: mid, control: pts[i])
        }
        p.addLine(to: pts[pts.count - 1]); return p
    }
    func draw(_ marks: [Annotation], in c: CGContext) {
        c.draw(base, in: CGRect(origin: .zero, size: size))
        for m in marks where m.tool != .crop {
            c.saveGState(); defer { c.restoreGState() }
            let color = m.color.cg
            c.setLineJoin(.round); c.setLineCap(.round)
            switch m.tool {
            case .arrow:
                c.setShadow(offset: CGSize(width: 0, height: -m.width * 0.3), blur: m.width, color: CGColor(gray: 0, alpha: 0.4))
                c.setFillColor(color); c.addPath(Self.arrow(m.start, m.end, width: m.width)); c.fillPath()
            case .box:
                c.setStrokeColor(color); c.setLineWidth(m.width); c.stroke(m.rect)
            case .ellipse:
                c.setStrokeColor(color); c.setLineWidth(m.width); c.strokeEllipse(in: m.rect)
            case .line:
                c.setStrokeColor(color); c.setLineWidth(m.width); c.strokeLineSegments(between: [m.start, m.end])
            case .pen:
                c.setStrokeColor(color); c.setLineWidth(m.width); c.addPath(Self.freehand(m.points)); c.strokePath()
            case .highlight:
                c.setBlendMode(.multiply); c.setFillColor(m.color.cg(alpha: 0.55)); c.fill(m.rect)
            case .redact:
                c.setFillColor(color); c.fill(m.rect)
            case .step:
                let d = m.stepSize, r = CGRect(x: m.start.x - d / 2, y: m.start.y - d / 2, width: d, height: d)
                c.setShadow(offset: CGSize(width: 0, height: -d * 0.04), blur: d * 0.12, color: CGColor(gray: 0, alpha: 0.35))
                c.setFillColor(color); c.fillEllipse(in: r)
                c.setShadow(offset: .zero, blur: 0, color: nil)
                c.setStrokeColor(CGColor(gray: 1, alpha: 1)); c.setLineWidth(max(1, d * 0.06)); c.strokeEllipse(in: r.insetBy(dx: d * 0.03, dy: d * 0.03))
                let label = Self.text("\(m.number)", size: d * 0.55, color: m.color.isBright ? CGColor(gray: 0, alpha: 1) : CGColor(gray: 1, alpha: 1), outline: nil)
                Self.drawText(label, centredAt: m.start, in: c)
            case .text:
                let s = Self.text(m.text, size: m.width * 5, color: color, outline: m.color.isBright ? CGColor(gray: 0, alpha: 1) : CGColor(gray: 1, alpha: 1))
                Self.drawText(s, topLeft: m.start, maxWidth: max(50, size.width - m.start.x), in: c)
            case .pixelate, .blur:
                if let (r, i) = obscured(m) { c.interpolationQuality = .none; c.draw(i, in: r) }
            case .crop: break
            }
        }
    }

    // MARK: Text, with Core Text so that it can be drawn on any thread

    static func text(_ s: String, size: CGFloat, color: CGColor, outline: CGColor?, weight: CTFontUIFontType = .emphasizedSystem) -> NSAttributedString {
        let font = CTFontCreateUIFontForLanguage(weight, max(1, size), nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        var a: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
        if let outline { a[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = outline; a[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -2.0 }
        return NSAttributedString(string: s, attributes: a)
    }
    static func measure(_ s: NSAttributedString, maxWidth: CGFloat = .greatestFiniteMagnitude) -> CGSize {
        let f = CTFramesetterCreateWithAttributedString(s)
        let z = CTFramesetterSuggestFrameSizeWithConstraints(f, CFRange(location: 0, length: s.length), nil, CGSize(width: maxWidth, height: .greatestFiniteMagnitude), nil)
        return CGSize(width: ceil(z.width), height: ceil(z.height))
    }
    static func drawText(_ s: NSAttributedString, topLeft p: CGPoint, maxWidth: CGFloat, in c: CGContext) {
        let z = measure(s, maxWidth: maxWidth)
        drawText(s, in: CGRect(x: p.x, y: p.y - z.height, width: max(z.width, 1) + 1, height: z.height), c)
    }
    static func drawText(_ s: NSAttributedString, centredAt p: CGPoint, in c: CGContext) {
        let line = CTLineCreateWithAttributedString(s)
        let b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        c.textMatrix = .identity; c.textPosition = CGPoint(x: p.x - b.midX, y: p.y - b.midY); CTLineDraw(line, c)
    }
    static func drawText(_ s: NSAttributedString, in r: CGRect, _ c: CGContext) {
        let f = CTFramesetterCreateWithAttributedString(s)
        let frame = CTFramesetterCreateFrame(f, CFRange(location: 0, length: s.length), CGPath(rect: r, transform: nil), nil)
        c.textMatrix = .identity; CTFrameDraw(frame, c)
    }

    private func obscured(_ m: Annotation) -> (CGRect, CGImage)? {
        let r = m.rect.intersection(CGRect(origin: .zero, size: size)).integral
        guard !r.isNull, r.width >= 1, r.height >= 1 else { return nil }
        if let (k, i) = cache[m.id], k == r { return (r, i) }
        let img = CIImage(cgImage: base)
        let block = max(12, min(r.width, r.height) / 6, m.width * 3)
        let out: CIImage
        if m.tool == .pixelate { out = img.clampedToExtent().applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: block, kCIInputCenterKey: CIVector(x: r.minX, y: r.minY)]) }
        else { out = img.cropped(to: r).clampedToExtent().applyingGaussianBlur(sigma: block * 0.8) }
        guard let i = ci.createCGImage(out, from: r) else { return nil }
        cache[m.id] = (r, i); return (r, i)
    }
    func render(_ marks: [Annotation]) -> CGImage? {
        guard let c = ShotComposer.context(size) else { return nil }
        draw(marks, in: c); return c.makeImage()
    }
}

extension CodableColor {
    var cg: CGColor { cg(alpha: 1) }
    func cg(alpha: Double) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: alpha) }
    var isBright: Bool { r * 0.3 + g * 0.59 + b * 0.11 > 0.6 }
}

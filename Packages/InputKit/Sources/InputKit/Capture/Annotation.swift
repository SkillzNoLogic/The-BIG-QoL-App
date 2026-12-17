import SwiftUI
import CoreImage
import QoLCore

/// One mark on a picture. Pixel coordinates, origin at the bottom left.
struct Annotation: Identifiable, Equatable {
    enum Tool: String, CaseIterable {
        case arrow, box, text, highlight, pixelate, blur
        var title: String { switch self { case .arrow: "Arrow"; case .box: "Box"; case .text: "Text"; case .highlight: "Highlight"; case .pixelate: "Pixelate"; case .blur: "Blur" } }
        var icon: String { switch self { case .arrow: "arrow.up.right"; case .box: "rectangle"; case .text: "textformat"; case .highlight: "highlighter"; case .pixelate: "squareshape.split.3x3"; case .blur: "drop.halffull" } }
    }
    var id = UUID()
    var tool: Tool
    var start: CGPoint
    var end: CGPoint
    var color: CodableColor
    var width: CGFloat
    var text = ""
    var rect: CGRect { Geo.rect(start, end) }
    /// Too small to have been meant.
    var isEmpty: Bool { tool == .text ? text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : hypot(end.x - start.x, end.y - start.y) < 4 }
}

final class AnnotationRenderer {
    let base: CGImage
    private let ci = CIContext()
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
    func draw(_ marks: [Annotation], in c: CGContext) {
        c.draw(base, in: CGRect(origin: .zero, size: size))
        for m in marks {
            c.saveGState(); defer { c.restoreGState() }
            let color = m.color.ns.cgColor
            switch m.tool {
            case .arrow:
                c.setShadow(offset: CGSize(width: 0, height: -m.width * 0.3), blur: m.width, color: NSColor.black.withAlphaComponent(0.4).cgColor)
                c.setFillColor(color); c.addPath(Self.arrow(m.start, m.end, width: m.width)); c.fillPath()
            case .box:
                c.setStrokeColor(color); c.setLineWidth(m.width); c.setLineJoin(.round); c.stroke(m.rect)
            case .highlight:
                c.setBlendMode(.multiply); c.setFillColor(m.color.ns.withAlphaComponent(0.55).cgColor); c.fill(m.rect)
            case .text:
                let s = NSAttributedString(string: m.text, attributes: Self.textStyle(m))
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
                s.draw(with: CGRect(x: m.start.x, y: m.start.y - s.size().height, width: size.width, height: s.size().height), options: [.usesLineFragmentOrigin])
                NSGraphicsContext.restoreGraphicsState()
            case .pixelate, .blur:
                if let (r, i) = obscured(m) { c.interpolationQuality = .none; c.draw(i, in: r) }
            }
        }
    }
    static func textStyle(_ m: Annotation) -> [NSAttributedString.Key: Any] {
        let bright = m.color.r * 0.3 + m.color.g * 0.59 + m.color.b * 0.11 > 0.6
        return [.font: NSFont.systemFont(ofSize: m.width * 5, weight: .bold), .foregroundColor: m.color.ns,
                .strokeColor: bright ? NSColor.black : NSColor.white, .strokeWidth: -2.0]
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
        guard let c = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: base.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(marks, in: c); return c.makeImage()
    }
}

@MainActor final class AnnotationModel: ObservableObject {
    @Published private(set) var marks: [Annotation] = []
    @Published var tool = Annotation.Tool.arrow
    @Published var color = CodableColor(r: 1, g: 0.23, b: 0.19)
    @Published var width = 6.0
    @Published private(set) var canRedo = false
    private var undone: [Annotation] = [] { didSet { canRedo = !undone.isEmpty } }
    let shot: Shot, renderer: AnnotationRenderer
    init(_ s: Shot) { shot = s; renderer = AnnotationRenderer(s.image) }
    func add(_ a: Annotation) { guard !a.isEmpty else { return }; marks.append(a); undone = [] }
    func undo() { if let l = marks.popLast() { undone.append(l) } }
    func redo() { if let l = undone.popLast() { marks.append(l) } }
    func make(_ a: CGPoint, _ b: CGPoint, text: String = "") -> Annotation { Annotation(tool: tool, start: a, end: b, color: color, width: width * shot.scale, text: text) }
    var result: Shot { Shot(image: marks.isEmpty ? shot.image : renderer.render(marks) ?? shot.image, scale: shot.scale, date: shot.date) }
}

struct AnnotationCanvas: NSViewRepresentable {
    @ObservedObject var model: AnnotationModel
    func makeNSView(context: Context) -> AnnotationNSView { AnnotationNSView(model) }
    func updateNSView(_ v: AnnotationNSView, context: Context) { v.needsDisplay = true }
}
final class AnnotationNSView: NSView, NSTextFieldDelegate {
    private let model: AnnotationModel
    private var draft: Annotation?
    private var field: NSTextField?, fieldAt = CGPoint.zero
    init(_ m: AnnotationModel) { model = m; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    private var fit: CGRect {
        let s = model.renderer.size, k = min(bounds.width / s.width, bounds.height / s.height)
        return CGRect(x: (bounds.width - s.width * k) / 2, y: (bounds.height - s.height * k) / 2, width: s.width * k, height: s.height * k)
    }
    private func pixel(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil), f = fit, k = model.renderer.size.width / max(f.width, 1)
        return CGPoint(x: min(max((p.x - f.minX) * k, 0), model.renderer.size.width), y: min(max((p.y - f.minY) * k, 0), model.renderer.size.height))
    }
    override func draw(_ r: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext, bounds.width > 0 else { return }
        let f = fit
        c.translateBy(x: f.minX, y: f.minY); c.scaleBy(x: f.width / model.renderer.size.width, y: f.height / model.renderer.size.height)
        c.clip(to: CGRect(origin: .zero, size: model.renderer.size))
        model.renderer.draw(model.marks + [draft].compactMap { $0 }, in: c)
    }
    override func mouseDown(with e: NSEvent) {
        commitText()
        let p = pixel(e)
        if model.tool == .text { beginText(p) } else { draft = model.make(p, p) }
    }
    override func mouseDragged(with e: NSEvent) { draft?.end = pixel(e); needsDisplay = true }
    override func mouseUp(with e: NSEvent) { if let d = draft { draft = nil; model.add(d) }; needsDisplay = true }
    private func beginText(_ p: CGPoint) {
        let k = fit.width / model.renderer.size.width, a = model.make(p, p), size = a.width * 5 * k
        let f = NSTextField(frame: CGRect(x: fit.minX + p.x * k, y: fit.minY + p.y * k - size * 1.4, width: max(160, bounds.width - fit.minX - p.x * k - 8), height: size * 1.4))
        f.font = .systemFont(ofSize: size, weight: .bold); f.textColor = model.color.ns; f.isBordered = false; f.drawsBackground = false; f.focusRingType = .none; f.delegate = self
        f.setAccessibilityLabel("Text to add")
        addSubview(f); window?.makeFirstResponder(f); field = f; fieldAt = p
    }
    func controlTextDidEndEditing(_ n: Notification) { commitText() }
    func commitText() {
        guard let f = field else { return }
        field = nil; let s = f.stringValue; f.removeFromSuperview()
        let t = model.tool; model.tool = .text; model.add(model.make(fieldAt, fieldAt, text: s)); model.tool = t
        needsDisplay = true
    }
}

struct AnnotationEditor: View {
    @ObservedObject var model: AnnotationModel
    let done: (Shot, EditorExit) -> Void
    enum EditorExit { case copy, save, pin }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("Tool", selection: $model.tool) { ForEach(Annotation.Tool.allCases, id: \.self) { Image(systemName: $0.icon).help($0.title).accessibilityLabel($0.title).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 240)
                ColorPicker("Colour", selection: $model.color.asColor, supportsOpacity: false).labelsHidden().accessibilityLabel("Colour")
                Slider(value: $model.width, in: 2...16) { Text("Thickness") }.labelsHidden().frame(width: 90)
                Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(model.marks.isEmpty).keyboardShortcut("z").accessibilityLabel("Undo")
                Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(!model.canRedo).keyboardShortcut("z", modifiers: [.command, .shift]).accessibilityLabel("Redo")
                Spacer()
                Button("Pin") { finish(.pin) }
                Button("Copy") { finish(.copy) }.keyboardShortcut("c")
                Button("Save") { finish(.save) }.keyboardShortcut("s").buttonStyle(.borderedProminent)
            }.padding(10)
            Divider()
            AnnotationCanvas(model: model).padding(12).background(Color(nsColor: .underPageBackgroundColor))
        }
    }
    private func finish(_ e: EditorExit) {
        NSApp.keyWindow?.makeFirstResponder(nil) // commits text that is still being typed
        done(model.result, e)
    }
}

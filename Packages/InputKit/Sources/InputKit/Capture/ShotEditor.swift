import SwiftUI
import UniformTypeIdentifiers
import QoLCore

enum AnnotationMath {
    /// With Shift: lines snap to 45°, rectangles and ellipses become squares and circles.
    static func constrain(_ a: CGPoint, _ b: CGPoint, tool: Annotation.Tool) -> CGPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        switch tool {
        case .arrow, .line:
            let len = hypot(dx, dy), step = CGFloat.pi / 4, angle = (atan2(dy, dx) / step).rounded() * step
            return CGPoint(x: a.x + cos(angle) * len, y: a.y + sin(angle) * len)
        case .box, .ellipse, .highlight, .redact, .pixelate, .blur, .crop:
            let s = max(abs(dx), abs(dy))
            return CGPoint(x: a.x + (dx < 0 ? -s : s), y: a.y + (dy < 0 ? -s : s))
        default: return b
        }
    }
}

@MainActor final class AnnotationModel: ObservableObject {
    @Published private(set) var history: UndoStack<ShotDocument>
    @Published var tool = Annotation.Tool.arrow
    @Published var color = CodableColor(r: 1, g: 0.23, b: 0.19)
    @Published var width = 6.0
    @Published private(set) var watermarkImage: CGImage?
    /// The finished picture as a file, for dragging and sharing. nil while it is being made.
    @Published private(set) var exportURL: URL?
    let shot: Shot, renderer: AnnotationRenderer
    /// Called when the background or watermark changes, so that the next picture starts with the same style.
    var onStyleChange: ((ShotBackground, ShotWatermark) -> Void)?
    private var exportTask: Task<Void, Never>?, watermarkTask: Task<Void, Never>?
    private lazy var temp = ImageFile.tempFolder()

    init(_ s: Shot, background: ShotBackground = .init(), watermark: ShotWatermark = .init()) {
        shot = s; renderer = AnnotationRenderer(s.image)
        history = UndoStack(ShotDocument(background: background, watermark: watermark))
        loadWatermark(); scheduleExport()
    }
    deinit { exportTask?.cancel(); watermarkTask?.cancel() }
    var doc: ShotDocument { history.current }
    var marks: [Annotation] { doc.marks }
    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }
    var outputSize: CGSize { composer().layout.canvas }

    func add(_ a: Annotation) { guard !a.isEmpty else { return }; change { $0.marks.append(a) } }
    func setCrop(_ r: CGRect?) { let n = r.flatMap { CropMath.normalize($0, in: renderer.size) }; change { $0.crop = n } }
    /// Every edit goes through here. Edits with the same key in a row (dragging a slider) are undone together.
    func change(_ key: String? = nil, _ f: (inout ShotDocument) -> Void) { let b = doc; history.apply(key, f); changed(from: b) }
    func undo() { let b = doc; history.undo(); changed(from: b) }
    func redo() { let b = doc; history.redo(); changed(from: b) }
    private func changed(from before: ShotDocument) {
        guard doc != before else { return }
        if doc.background != before.background || doc.watermark != before.watermark { onStyleChange?(doc.background, doc.watermark) }
        if doc.watermark.imagePath != before.watermark.imagePath { loadWatermark() }
        scheduleExport()
    }
    func make(_ a: CGPoint, _ b: CGPoint, text: String = "") -> Annotation {
        Annotation(tool: tool, start: a, end: b, color: color, width: width * shot.scale, text: text, points: tool == .pen ? [a] : [], number: tool == .step ? doc.nextStep : 0)
    }
    func composer(_ d: ShotDocument? = nil) -> ShotComposer { ShotComposer(renderer: renderer, scale: shot.scale, doc: d ?? doc, watermarkImage: watermarkImage) }

    /// The finished picture at full resolution, drawn off the main thread.
    func render() async -> Shot {
        let d = doc, image = shot.image, scale = shot.scale, wm = watermarkImage
        if d.marks.isEmpty, d.crop == nil, !d.background.enabled, !d.watermark.isUsable { return shot }
        let out = await Task.detached(priority: .userInitiated) {
            ShotComposer(renderer: AnnotationRenderer(image), scale: scale, doc: d, watermarkImage: wm).render()
        }.value
        return Shot(image: out ?? image, scale: scale, date: shot.date)
    }
    private func scheduleExport() {
        exportTask?.cancel(); exportURL = nil
        exportTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            let s = await self.render(), folder = self.temp
            guard !Task.isCancelled else { return }
            let u = await Task.detached(priority: .utility) { try? ImageFile.write(s, .png, to: folder) }.value
            if !Task.isCancelled { self.exportURL = u }
        }
    }
    private func loadWatermark() {
        watermarkTask?.cancel()
        let p = doc.watermark.imagePath
        guard !p.isEmpty else { watermarkImage = nil; return }
        watermarkTask = Task { [weak self] in
            let i = await Task.detached(priority: .userInitiated) { ShotComposer.loadImage(p) }.value
            guard let self, !Task.isCancelled else { return }
            self.watermarkImage = i; self.scheduleExport()
            if i == nil { Toast.show("The watermark picture could not be opened.", icon: "exclamationmark.triangle") }
        }
    }
}

struct AnnotationCanvas: NSViewRepresentable {
    @ObservedObject var model: AnnotationModel
    func makeNSView(context: Context) -> AnnotationNSView { AnnotationNSView(model) }
    func updateNSView(_ v: AnnotationNSView, context: Context) { v.needsDisplay = true }
}

final class AnnotationNSView: NSView, NSTextFieldDelegate {
    private let model: AnnotationModel
    private var draft: Annotation?
    private var cropStart: CGPoint?, cropDraft: CGRect?
    private var field: NSTextField?, fieldAt = CGPoint.zero
    init(_ m: AnnotationModel) { model = m; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: model.tool == .text ? .iBeam : .crosshair) }

    /// While cropping, the whole picture is shown without its background.
    private var composer: ShotComposer {
        var d = model.doc
        if model.tool == .crop { d.crop = nil; d.background.enabled = false; d.watermark.enabled = false }
        return model.composer(d)
    }
    private func fit(_ canvas: CGSize) -> CGRect {
        guard canvas.width > 0, canvas.height > 0 else { return .zero }
        let k = min(bounds.width / canvas.width, bounds.height / canvas.height)
        return CGRect(x: (bounds.width - canvas.width * k) / 2, y: (bounds.height - canvas.height * k) / 2, width: canvas.width * k, height: canvas.height * k)
    }
    private func pixel(_ e: NSEvent) -> CGPoint {
        let c = composer, canvas = c.layout.canvas, f = fit(canvas), p = convert(e.locationInWindow, from: nil), k = canvas.width / max(f.width, 1)
        let i = c.geometry.toImage(CGPoint(x: (p.x - f.minX) * k, y: (p.y - f.minY) * k)), s = model.renderer.size
        return CGPoint(x: min(max(i.x, 0), s.width), y: min(max(i.y, 0), s.height))
    }
    private func viewPoint(_ image: CGPoint) -> (CGPoint, CGFloat) {
        let c = composer, canvas = c.layout.canvas, f = fit(canvas), k = f.width / max(canvas.width, 1), p = c.geometry.toCanvas(image)
        return (CGPoint(x: f.minX + p.x * k, y: f.minY + p.y * k), k)
    }
    override func draw(_ r: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext, bounds.width > 0 else { return }
        let comp = composer, canvas = comp.layout.canvas, f = fit(canvas)
        c.translateBy(x: f.minX, y: f.minY); c.scaleBy(x: f.width / max(canvas.width, 1), y: f.height / max(canvas.height, 1))
        c.clip(to: CGRect(origin: .zero, size: canvas))
        comp.draw(in: c, extra: [draft].compactMap { $0 })
        if model.tool == .crop, let cr = cropDraft.flatMap({ CropMath.normalize($0, in: model.renderer.size) }) ?? (cropDraft == nil ? model.doc.crop : nil) {
            let k = canvas.width / max(f.width, 1)
            c.setFillColor(CGColor(gray: 0, alpha: 0.5)); c.addRect(CGRect(origin: .zero, size: canvas)); c.addRect(cr); c.fillPath(using: .evenOdd)
            c.setStrokeColor(CGColor(gray: 1, alpha: 1)); c.setLineWidth(1.5 * k); c.setLineDash(phase: 0, lengths: [6 * k, 4 * k]); c.stroke(cr)
            let t = AnnotationRenderer.text("\(Int(cr.width)) × \(Int(cr.height))", size: 12 * k, color: CGColor(gray: 1, alpha: 1), outline: CGColor(gray: 0, alpha: 1))
            AnnotationRenderer.drawText(t, centredAt: CGPoint(x: cr.midX, y: max(cr.minY - 12 * k, 10 * k)), in: c)
        }
    }
    override func keyDown(with e: NSEvent) {
        guard field == nil, e.modifierFlags.intersection([.command, .control, .option]).isEmpty, let ch = e.charactersIgnoringModifiers?.lowercased().first,
              let t = Annotation.Tool.allCases.first(where: { $0.key == ch }) else { return super.keyDown(with: e) }
        model.tool = t; window?.invalidateCursorRects(for: self)
    }
    override func mouseDown(with e: NSEvent) {
        commitText(); window?.makeFirstResponder(self)
        let p = pixel(e)
        switch model.tool {
        case .text: beginText(p)
        case .step: model.add(model.make(p, p))
        case .crop: cropStart = p; cropDraft = nil
        default: draft = model.make(p, p)
        }
        needsDisplay = true
    }
    override func mouseDragged(with e: NSEvent) {
        var p = pixel(e)
        if let s = cropStart {
            if e.modifierFlags.contains(.shift) { p = AnnotationMath.constrain(s, p, tool: .crop) }
            cropDraft = Geo.rect(s, p)
        } else if var d = draft {
            if d.tool == .pen {
                if let l = d.points.last, hypot(p.x - l.x, p.y - l.y) >= 1 { d.points.append(p) }
            } else if e.modifierFlags.contains(.shift) { p = AnnotationMath.constrain(d.start, p, tool: d.tool) }
            d.end = p; draft = d
        }
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        if cropStart != nil { if let r = cropDraft { model.setCrop(r) }; cropStart = nil; cropDraft = nil }
        else if let d = draft { draft = nil; model.add(d) }
        needsDisplay = true
    }
    private func beginText(_ p: CGPoint) {
        let (v, k) = viewPoint(p), a = model.make(p, p), size = max(8, a.width * 5 * k)
        let f = NSTextField(frame: CGRect(x: v.x, y: v.y - size * 1.4, width: max(160, bounds.width - v.x - 8), height: size * 1.4))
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
    @State private var busy = false
    @State private var styling = false
    private static let widthless: Set<Annotation.Tool> = [.redact, .crop, .highlight]
    @Namespace private var toolSelection
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 2) {
                    ForEach(Annotation.Tool.allCases, id: \.self) { t in
                        let on = model.tool == t
                        Button { model.tool = t } label: {
                            Image(systemName: t.icon).font(.system(size: 13, weight: .medium)).symbolRenderingMode(.hierarchical).frame(width: 28, height: 26).contentShape(.rect)
                        }
                        .buttonStyle(.pressable).foregroundStyle(on ? Color.white : Color.primary)
                        // The chosen tool's accent shape slides from tool to tool.
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.accentColor.gradient)
                                    .matchedGeometryEffect(id: "tool", in: toolSelection)
                                    .shadow(color: Color.accentColor.opacity(0.35), radius: 4, y: 1)
                            }
                        }
                        .help("\(t.title) (\(String(t.key).uppercased()))").accessibilityLabel(t.title).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .springAnimation(value: model.tool)
                .padding(4).glassSurface(Capsule()).glassGroup(spacing: 8)
                HStack(spacing: 8) {
                    ColorPicker("Colour", selection: $model.color.asColor, supportsOpacity: false).labelsHidden().accessibilityLabel("Colour").disabled(model.tool == .crop)
                    Image(systemName: "lineweight").foregroundStyle(.secondary).accessibilityHidden(true)
                    Slider(value: $model.width, in: 2...16) { Text("Thickness") }.labelsHidden().controlSize(.small).frame(width: 80).disabled(Self.widthless.contains(model.tool)).help("Thickness")
                }
                .padding(.horizontal, 8).frame(height: 26).padding(4).glassSurface(Capsule())
                HStack(spacing: 6) {
                    Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward").frame(width: 16, height: 16) }.disabled(!model.canUndo).keyboardShortcut("z").accessibilityLabel("Undo").help("Undo")
                    Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward").frame(width: 16, height: 16) }.disabled(!model.canRedo).keyboardShortcut("z", modifiers: [.command, .shift]).accessibilityLabel("Redo").help("Redo")
                }
                .glassButtonStyle().buttonBorderShape(.circle).glassGroup(spacing: 6)
                if model.tool == .crop, model.doc.crop != nil {
                    Button { model.setCrop(nil) } label: { Label("Reset Crop", systemImage: "arrow.counterclockwise") }.glassButtonStyle()
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
                Spacer(minLength: 4)
                Button { styling.toggle() } label: { Label("Style", systemImage: "paintpalette").symbolRenderingMode(.multicolor).bounceOn(styling) }.glassButtonStyle()
                    .popover(isPresented: $styling, arrowEdge: .bottom) { ShotStyleView(model: model).padding(16).frame(width: 330) }
            }
            .springAnimation(value: model.tool == .crop && model.doc.crop != nil)
            .padding(.horizontal, 12).padding(.vertical, 10)
            // The picture is shown as it is: no glass over or behind it.
            AnnotationCanvas(model: model).padding(.horizontal, 12)
            HStack(spacing: 10) {
                Group {
                    if let u = model.exportURL {
                        Image(systemName: "hand.draw").symbolRenderingMode(.hierarchical).frame(width: 30, height: 26).glassSurface(Capsule(), interactive: true)
                            .onDrag { NSItemProvider(contentsOf: u) ?? NSItemProvider() }.help("Drag the picture into another app").accessibilityLabel("Drag the picture out")
                        ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") }.glassButtonStyle()
                    } else { ProgressView().controlSize(.small).frame(width: 26); Text("Preparing…").foregroundStyle(.secondary) }
                }
                Spacer()
                let z = model.outputSize
                Text("\(Int(z.width)) × \(Int(z.height)) px").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .numericTransition().springAnimation(value: z)
                HStack(spacing: 8) {
                    Button { finish(.pin) } label: { Label("Pin", systemImage: "pin") }.glassButtonStyle()
                    Button { finish(.copy) } label: { Label("Copy", systemImage: "doc.on.doc") }.keyboardShortcut("c").glassButtonStyle()
                    Button { finish(.save) } label: { Label("Save", systemImage: "square.and.arrow.down") }.keyboardShortcut("s").glassButtonStyle(prominent: true)
                }
                .glassGroup(spacing: 8)
            }
            .padding(.horizontal, 12).padding(.vertical, 10).disabled(busy)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }
    private func finish(_ e: EditorExit) {
        NSApp.keyWindow?.makeFirstResponder(nil) // commits text that is still being typed
        busy = true
        Task { let s = await model.render(); busy = false; done(s, e) }
    }
}

/// Background and watermark. Each change can be undone.
struct ShotStyleView: View {
    @ObservedObject var model: AnnotationModel
    private func bind<V>(_ k: WritableKeyPath<ShotDocument, V>, _ key: String) -> Binding<V> {
        Binding(get: { model.doc[keyPath: k] }, set: { v in model.change(key) { $0[keyPath: k] = v } })
    }
    private func colour(_ k: WritableKeyPath<ShotDocument, CodableColor>, _ key: String) -> Binding<Color> {
        Binding(get: { model.doc[keyPath: k].color }, set: { v in model.change(key) { $0[keyPath: k] = CodableColor(NSColor(v)) } })
    }
    var body: some View {
        let b = model.doc.background, w = model.doc.watermark
        VStack(alignment: .leading, spacing: 12) {
            section {
                Toggle(isOn: bind(\.background.enabled, "bg-on")) { Label("Background", systemImage: "rectangle.inset.filled").symbolRenderingMode(.hierarchical) }.toggleStyle(.switch).font(.headline)
                Group {
                    HStack {
                        GlassTabs(selection: bind(\.background.fill, "bg-fill"), items: ShotBackground.Fill.allCases.map { ($0, $0.title, nil) }).fixedSize().accessibilityLabel("Fill")
                        Spacer(minLength: 4)
                        ColorPicker("First colour", selection: colour(\.background.color1, "bg-c1"), supportsOpacity: false).labelsHidden()
                        if b.fill == .gradient {
                            ColorPicker("Second colour", selection: colour(\.background.color2, "bg-c2"), supportsOpacity: false).labelsHidden()
                                .transition(.scale(scale: 0.8).combined(with: .opacity))
                        }
                    }
                    if b.fill == .gradient { slider("Angle", bind(\.background.angle, "bg-angle"), 0...360) { "\(Int($0))°" }.transition(.opacity) }
                    slider("Padding", bind(\.background.padding, "bg-pad"), 0...200) { "\(Int($0)) pt" }
                    slider("Corners", bind(\.background.corner, "bg-corner"), 0...40) { "\(Int($0)) pt" }
                    slider("Shadow", bind(\.background.shadow, "bg-shadow"), 0...60) { "\(Int($0)) pt" }
                }
                .disabled(!b.enabled).opacity(b.enabled ? 1 : 0.55)
            }
            section {
                Toggle(isOn: bind(\.watermark.enabled, "wm-on")) { Label("Watermark", systemImage: "signature").symbolRenderingMode(.hierarchical) }.toggleStyle(.switch).font(.headline)
                Group {
                    GlassTabs(selection: bind(\.watermark.kind, "wm-kind"), items: ShotWatermark.Kind.allCases.map { ($0, $0.title, $0 == .text ? "textformat" : "photo") })
                        .fixedSize().accessibilityLabel("Kind")
                    if w.kind == .text { TextField("Watermark text", text: bind(\.watermark.text, "wm-text")).textFieldStyle(.roundedBorder) }
                    else {
                        HStack {
                            Text(w.imagePath.isEmpty ? "No picture" : (w.imagePath as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Spacer(); Button("Choose…") { chooseImage() }.glassButtonStyle()
                        }
                    }
                    HStack {
                        Text("Position").frame(width: 64, alignment: .leading)
                        Picker("Position", selection: bind(\.watermark.place, "wm-place")) { ForEach(ShotWatermark.Place.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden()
                    }
                    slider("Size", bind(\.watermark.size, "wm-size"), 0.05...0.6) { "\(Int($0 * 100))%" }
                    slider("Opacity", bind(\.watermark.opacity, "wm-opacity"), 0.1...1) { "\(Int($0 * 100))%" }
                }
                .disabled(!w.enabled).opacity(w.enabled ? 1 : 0.55)
            }
        }
        .springAnimation(value: b.fill).springAnimation(value: w.kind)
        .springAnimation(value: b.enabled).springAnimation(value: w.enabled)
    }
    /// One group of options on a faint inset tile (the popover itself is already glass).
    private func section<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) { c() }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.045), in: .rect(cornerRadius: GlassStyle.control, style: .continuous))
    }
    private func slider(_ t: String, _ v: Binding<Double>, _ r: ClosedRange<Double>, _ f: @escaping (Double) -> String) -> some View {
        HStack { Text(t).frame(width: 64, alignment: .leading); Slider(value: v, in: r) { Text(t) }.labelsHidden(); Text(f(v.wrappedValue)).monospacedDigit().font(.caption).frame(width: 44, alignment: .trailing).numericTransition() }
    }
    private func chooseImage() {
        let p = NSOpenPanel(); p.allowedContentTypes = [.image]; p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { model.change("wm-image") { $0.watermark.imagePath = u.path } }
    }
}

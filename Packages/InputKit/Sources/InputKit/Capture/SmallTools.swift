import SwiftUI
import Vision
import QoLCore

// MARK: Text grab

enum OCR {
    struct Line: Equatable { var text: String; var box: CGRect /* 0…1, origin bottom left */ }
    /// Lines in reading order: top to bottom, then left to right for pieces on the same line.
    static func join(_ lines: [Line], keepBreaks: Bool) -> String {
        var rows: [[Line]] = []
        for l in lines.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let r = rows.last?.first, abs(r.box.midY - l.box.midY) < min(r.box.height, l.box.height) * 0.5 { rows[rows.count - 1].append(l) } else { rows.append([l]) }
        }
        return rows.map { $0.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ") }.joined(separator: keepBreaks ? "\n" : " ")
    }
    static func read(_ image: CGImage, keepBreaks: Bool) async throws -> (text: String, codes: [String]) {
        try await Task.detached(priority: .userInitiated) {
            let t = VNRecognizeTextRequest(); t.recognitionLevel = .accurate; t.usesLanguageCorrection = true; t.automaticallyDetectsLanguage = true
            let b = VNDetectBarcodesRequest()
            try VNImageRequestHandler(cgImage: image).perform([t, b])
            let lines = (t.results ?? []).compactMap { r in r.topCandidates(1).first.map { Line(text: $0.string, box: r.boundingBox) } }
            var seen = Set<String>()
            return (join(lines, keepBreaks: keepBreaks), (b.results ?? []).compactMap(\.payloadStringValue).filter { seen.insert($0).inserted })
        }.value
    }
}

final class OCRGrab: Feature {
    @Setting("ocr-grab.breaks") var keepBreaks = true
    @Setting("ocr-grab.open-links") var offerLinks = true
    private var task: Task<Void, Never>?
    init() {
        super.init(FeatureInfo(id: "ocr-grab", title: "Grab Text", summary: "Select part of the screen to copy its text, QR code or barcode.",
            icon: "text.viewfinder", category: .capture, permissions: [.screenRecording], keywords: ["ocr", "qr", "barcode", "copy text", "textsniper"],
            limitations: "Reads the picture on this Mac; nothing is uploaded."))
    }
    override func stop() { if task != nil { task?.cancel(); task = nil; Selector.cancel() } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "ocr-grab.area", title: "Grab Text", icon: "text.viewfinder", keywords: ["ocr", "qr"]) { [weak self] in self?.grab(codesOnly: false) },
         QoLCommand(id: "ocr-grab.qr", title: "Scan QR Code", icon: "qrcode.viewfinder", keywords: ["qr", "barcode", "scan"]) { [weak self] in self?.grab(codesOnly: true) }]
    }
    private func grab(codesOnly: Bool) {
        guard isRunning, task == nil else { return }
        task = Task { [weak self] in
            let c = await Selector.pick(.area, allowsSwitch: false, hint: codesOnly ? "Drag over a QR code or barcode" : "Drag over text or a code")
            if case .area(let r, let s) = c { await self?.read(r, on: s, codesOnly: codesOnly) }
            self?.task = nil
        }
    }
    /// Reads an area chosen elsewhere (the capture picker).
    func grab(_ r: CGRect, on s: NSScreen, codesOnly: Bool) {
        guard isRunning, task == nil else { return }
        task = Task { [weak self] in await self?.read(r, on: s, codesOnly: codesOnly); self?.task = nil }
    }
    private func read(_ r: CGRect, on s: NSScreen, codesOnly: Bool) async {
        do {
            let o = try await OCR.read(try await Shooter.area(r, on: s).image, keepBreaks: keepBreaks)
            guard !Task.isCancelled, isRunning else { return }
            if let c = o.codes.first {
                Clip.copy(o.codes.joined(separator: "\n"))
                if offerLinks, let u = URL(string: c), ["http", "https"].contains(u.scheme?.lowercased()),
                   confirm("Open this link?", c, button: "Open", destructive: false) { NSWorkspace.shared.open(u) } else { Toast.show("Code copied: \(c.prefix(60))", icon: "qrcode") }
            } else if codesOnly { Toast.show("No QR code or barcode found", icon: "qrcode.viewfinder") }
            else if o.text.isEmpty { Toast.show("No text found", icon: "text.viewfinder") }
            else { Clip.copy(o.text); Toast.show("Copied: \(o.text.prefix(60))", icon: "text.viewfinder") }
        } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    override var settingsView: AnyView? { AnyView(OCRGrabView(f: self)) }
}
private struct OCRGrabView: View {
    @ObservedObject var f: OCRGrab
    var body: some View {
        SettingsGroup {
            SettingsRow("Keep line breaks") { Toggle("Keep line breaks", isOn: $f.keepBreaks).toggleStyle(.switch) }
            SettingsRow("Offer to open links in QR codes") { Toggle("Offer to open links", isOn: $f.offerLinks).toggleStyle(.switch) }
        }
    }
}

// MARK: Colour picker

enum ColorFormat: String, Codable, CaseIterable {
    case hex, rgb, hsl, swiftUI, nsColor
    var title: String { switch self { case .hex: "Hex"; case .rgb: "RGB"; case .hsl: "HSL"; case .swiftUI: "SwiftUI"; case .nsColor: "NSColor" } }
    func string(_ c: CodableColor) -> String {
        func b(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        func f(_ v: Double) -> String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), min(max(v, 0), 1)) }
        switch self {
        case .hex: return String(format: "#%02X%02X%02X", b(c.r), b(c.g), b(c.b))
        case .rgb: return "rgb(\(b(c.r)), \(b(c.g)), \(b(c.b)))"
        case .hsl: let h = Self.hsl(c); return "hsl(\(h.h), \(h.s)%, \(h.l)%)"
        case .swiftUI: return "Color(red: \(f(c.r)), green: \(f(c.g)), blue: \(f(c.b)))"
        case .nsColor: return "NSColor(srgbRed: \(f(c.r)), green: \(f(c.g)), blue: \(f(c.b)), alpha: 1)"
        }
    }
    static func hsl(_ c: CodableColor) -> (h: Int, s: Int, l: Int) {
        let r = min(max(c.r, 0), 1), g = min(max(c.g, 0), 1), b = min(max(c.b, 0), 1), hi = max(r, g, b), lo = min(r, g, b), d = hi - lo, l = (hi + lo) / 2
        guard d > 0 else { return (0, 0, Int((l * 100).rounded())) }
        let s = d / (1 - abs(2 * l - 1)), h = hi == r ? (g - b) / d : hi == g ? (b - r) / d + 2 : (r - g) / d + 4
        return (Int(((h < 0 ? h + 6 : h) * 60).rounded()) % 360, Int((s * 100).rounded()), Int((l * 100).rounded()))
    }
}

final class ColorPickerTool: Feature {
    @Setting("color-picker.history") var history: [CodableColor] = []
    @Setting("color-picker.format") var format = ColorFormat.hex
    private var sampler: NSColorSampler?
    static let limit = 24
    init() {
        super.init(FeatureInfo(id: "color-picker", title: "Colour Picker", summary: "Pick any colour on screen and copy its code.",
            icon: "eyedropper", category: .capture, keywords: ["color", "hex", "rgb", "hsl", "eyedropper"], limitations: "Values are converted to sRGB."))
    }
    override func stop() { sampler = nil }
    func remember(_ c: CodableColor) { history = Array(([c] + history.filter { $0 != c }).prefix(Self.limit)) }
    func pick() {
        guard isRunning, sampler == nil, !Settings.isTesting else { return }
        let s = NSColorSampler(); sampler = s
        s.show { [weak self] n in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sampler = nil
                if let n, self.isRunning { let c = CodableColor(n); self.remember(c); self.copy(c) }
            }
        }
    }
    func copy(_ c: CodableColor) { let t = format.string(c); Clip.copy(t); Toast.show("\(t) copied", icon: "eyedropper") }
    override var commands: [QoLCommand] { [QoLCommand(id: "color-picker.pick", title: "Pick Colour", icon: "eyedropper", keywords: ["color", "hex"]) { [weak self] in self?.pick() }] }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "color-picker.history", title: "Colours", icon: "eyedropper", size: .small) { [weak self] in if let self { ColorTile(f: self) } }]
    }
    override var settingsView: AnyView? { AnyView(ColorPickerView(f: self)) }
}
struct ColorTile: View {
    @ObservedObject var f: ColorPickerTool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 6), count: 5), alignment: .leading, spacing: 6) {
                Button { f.pick() } label: { Image(systemName: "eyedropper").frame(width: 22, height: 22).background(.quaternary, in: .rect(cornerRadius: 6)) }.buttonStyle(.plain).accessibilityLabel("Pick colour")
                ForEach(f.history.prefix(14), id: \.self) { ColorSwatch(color: $0, size: 22, f: f) }
            }
            if f.history.isEmpty { Text("Picked colours appear here.").font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
private struct ColorSwatch: View {
    let color: CodableColor, size: CGFloat
    let f: ColorPickerTool
    var body: some View {
        Button { f.copy(color) } label: { RoundedRectangle(cornerRadius: 6).fill(color.color).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.2))).frame(width: size, height: size) }
            .buttonStyle(.plain).help(f.format.string(color)).accessibilityLabel("Copy \(f.format.string(color))")
    }
}
private struct ColorPickerView: View {
    @ObservedObject var f: ColorPickerTool
    var body: some View {
        SettingsGroup {
            SettingsRow("Copy as") { Picker("Copy as", selection: $f.format) { ForEach(ColorFormat.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 120) }
            Button("Pick Colour") { f.pick() }.disabled(!f.isRunning)
        }
        SettingsGroup("History") {
            if f.history.isEmpty { Text("Picked colours appear here.").foregroundStyle(.secondary) }
            ForEach(f.history.prefix(12), id: \.self) { c in
                HStack(spacing: 10) {
                    ColorSwatch(color: c, size: 24, f: f); Text(f.format.string(c)).monospaced().textSelection(.enabled); Spacer()
                    Menu("Copy") { ForEach(ColorFormat.allCases, id: \.self) { k in Button("\(k.title): \(k.string(c))") { Clip.copy(k.string(c)) } } }.frame(width: 80)
                }
            }
            if !f.history.isEmpty { Button("Clear History") { f.history = [] } }
        }
    }
}

// MARK: Pixel ruler

struct Measurement: Equatable {
    var start: CGPoint, end: CGPoint
    /// Straight to the nearest axis when Shift is held.
    static func make(_ a: CGPoint, _ b: CGPoint, straight: Bool) -> Measurement {
        guard straight else { return .init(start: a, end: b) }
        return abs(b.x - a.x) >= abs(b.y - a.y) ? .init(start: a, end: CGPoint(x: b.x, y: a.y)) : .init(start: a, end: CGPoint(x: a.x, y: b.y))
    }
    func text(scale: CGFloat) -> String {
        let w = abs(end.x - start.x), h = abs(end.y - start.y), d = hypot(w, h)
        func n(_ v: CGFloat) -> String { v == v.rounded() ? "\(Int(v))" : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), v) }
        let pt = "\(n(w)) × \(n(h))" + (w > 0 && h > 0 ? "  ↗ \(n((d * 10).rounded() / 10))" : "") + " pt"
        return scale == 1 ? pt : pt + "  ·  \(n((w * scale).rounded())) × \(n((h * scale).rounded())) px"
    }
}

final class PixelRuler: Feature {
    @Published private(set) var isActive = false
    private var panels: [FloatingPanel] = []
    private let observers = Observers()
    init() {
        super.init(FeatureInfo(id: "pixel-ruler", title: "Pixel Ruler", summary: "Drag anywhere on screen to measure a distance.",
            icon: "ruler", category: .capture, keywords: ["measure", "distance", "pixels", "design"]))
    }
    override func stop() { close() }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "pixel-ruler.toggle", title: isActive ? "Close Ruler" : "Measure on Screen", icon: "ruler") { [weak self] in guard let self else { return }; self.isActive ? self.close() : self.open() }]
    }
    func open() {
        guard isRunning, !isActive, !Settings.isTesting else { return }
        isActive = true
        for s in NSScreen.screens {
            let p = FloatingPanel(size: s.frame.size, level: .screenSaver, keyable: true) { EmptyView() }
            let v = RulerView(frame: CGRect(origin: .zero, size: s.frame.size)); v.scale = s.backingScaleFactor
            let end: () -> Void = { [weak self] in self?.close() }
            v.close = end; p.onCancel = end
            p.contentView = v; p.setFrame(s.frame, display: true); p.orderFrontRegardless(); p.makeFirstResponder(v); panels.append(p)
            if NSMouseInRect(NSEvent.mouseLocation, s.frame, false) { p.makeKey() }
        }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.close() }
    }
    private func close() { observers.removeAll(); panels.forEach { $0.orderOut(nil) }; panels = []; if isActive { isActive = false; NSCursor.arrow.set() } }
    override var settingsView: AnyView? { AnyView(PixelRulerView(f: self)) }
}
private final class RulerView: NSView {
    var scale: CGFloat = 1, close: (() -> Void)?
    private var m: Measurement?
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with e: NSEvent) { m = Measurement(start: e.locationInWindow, end: e.locationInWindow); needsDisplay = true }
    override func mouseDragged(with e: NSEvent) { if let s = m?.start { m = .make(s, e.locationInWindow, straight: e.modifierFlags.contains(.shift)); needsDisplay = true } }
    override func rightMouseDown(with e: NSEvent) { close?() }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { close?() } }
    override func draw(_ r: NSRect) {
        NSColor.black.withAlphaComponent(0.06).setFill(); bounds.fill()
        guard let m else { drawPill("Drag to measure  ·  Shift: straight  ·  Esc: close", at: CGPoint(x: bounds.midX, y: bounds.minY + 80), in: bounds); return }
        let box = Geo.rect(m.start, m.end)
        NSColor.systemRed.withAlphaComponent(0.12).setFill(); box.fill()
        let p = NSBezierPath(); p.move(to: m.start); p.line(to: m.end); p.lineWidth = 1.5; NSColor.systemRed.setStroke(); p.stroke()
        for q in [m.start, m.end] {
            let c = NSBezierPath(); c.move(to: CGPoint(x: q.x - 8, y: q.y)); c.line(to: CGPoint(x: q.x + 8, y: q.y)); c.move(to: CGPoint(x: q.x, y: q.y - 8)); c.line(to: CGPoint(x: q.x, y: q.y + 8)); c.lineWidth = 1; c.stroke()
        }
        drawPill(m.text(scale: scale), at: CGPoint(x: m.end.x, y: m.end.y + (m.end.y >= m.start.y ? 22 : -22)), in: bounds)
    }
}
private struct PixelRulerView: View {
    @ObservedObject var f: PixelRuler
    var body: some View {
        SettingsGroup(footer: "Hold Shift for a straight line. Esc closes the ruler.") { Button("Measure") { f.open() }.disabled(!f.isRunning) }
    }
}

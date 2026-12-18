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
    /// Joins a word split by a hyphen at the end of a line ("exam-" + "ple"). Only between letters, so "2020-" stays.
    static func joinHyphens(_ s: String) -> String {
        var lines: [String] = []
        for l in s.components(separatedBy: "\n") {
            if let last = lines.last, last.hasSuffix("-"), last.dropLast().last?.isLetter == true, l.first?.isLowercase == true {
                lines[lines.count - 1] = String(last.dropLast()) + l
            } else { lines.append(l) }
        }
        return lines.joined(separator: "\n")
    }
    static func read(_ image: CGImage, keepBreaks: Bool, fast: Bool = false, correction: Bool = true) async throws -> (text: String, codes: [String]) {
        try await Task.detached(priority: .userInitiated) {
            let t = VNRecognizeTextRequest(); t.recognitionLevel = fast ? .fast : .accurate; t.usesLanguageCorrection = correction; t.automaticallyDetectsLanguage = true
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
    /// Quicker, less accurate recognition.
    @Setting("ocr-grab.fast") var fast = false
    @Setting("ocr-grab.correction") var correction = true
    @Setting("ocr-grab.join-hyphens") var joinHyphens = false
    /// Adds to the text already on the clipboard instead of replacing it.
    @Setting("ocr-grab.append") var append = false
    @Setting("ocr-grab.toast") var toast = true
    @Setting("ocr-grab.sound") var sound = FeedbackSound.none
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
            let o = try await OCR.read(try await Shooter.area(r, on: s).image, keepBreaks: keepBreaks, fast: fast, correction: correction)
            guard !Task.isCancelled, isRunning else { return }
            if !o.codes.isEmpty || !o.text.isEmpty { Feedback.play(sound) }
            if let c = o.codes.first {
                Clip.copy(o.codes.joined(separator: "\n"))
                if offerLinks, let u = URL(string: c), ["http", "https"].contains(u.scheme?.lowercased()),
                   confirm("Open this link?", c, button: "Open", destructive: false) { NSWorkspace.shared.open(u) } else { Feedback.toast(toast, "Code copied: \(c.prefix(60))", icon: "qrcode") }
            } else if codesOnly { Toast.show("No QR code or barcode found", icon: "qrcode.viewfinder") }
            else if o.text.isEmpty { Toast.show("No text found", icon: "text.viewfinder") }
            else {
                let text = Self.result(o.text, joinHyphens: joinHyphens, keepBreaks: keepBreaks, appendTo: append ? Clip.text() : nil)
                Clip.copy(text); Feedback.toast(toast, (append ? "Added: " : "Copied: ") + o.text.prefix(60), icon: "text.viewfinder")
            }
        } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    /// Final clipboard text. Pure.
    static func result(_ text: String, joinHyphens: Bool, keepBreaks: Bool, appendTo old: String?) -> String {
        let t = joinHyphens && keepBreaks ? OCR.joinHyphens(text) : text
        guard let old, !old.isEmpty else { return t }
        return old + (keepBreaks ? "\n" : " ") + t
    }
    override var settingsView: AnyView? { AnyView(OCRGrabView(f: self)) }
}
private struct OCRGrabView: View {
    @ObservedObject var f: OCRGrab
    var body: some View {
        SettingsGroup("Text") {
            ToggleRow(title: "Keep line breaks", isOn: $f.keepBreaks)
            if f.keepBreaks { ToggleRow(title: "Join words split at a line end", detail: "“exam-” and “ple” become “example”.", isOn: $f.joinHyphens).listRowTransition() }
            ToggleRow(title: "Add to the clipboard", detail: "Collect text from several places: each grab is added after the text already copied.", isOn: $f.append)
        }
        .springAnimation(value: f.keepBreaks)
        SettingsGroup("Codes and feedback") {
            ToggleRow(title: "Offer to open links in QR codes", isOn: $f.offerLinks)
            ToggleRow(title: "Show what was copied", isOn: $f.toast)
            SoundRow(title: "Sound", sound: $f.sound)
        }
        SettingsGroup("Advanced", footer: "Everything is read on this Mac.") {
            ToggleRow(title: "Fast", detail: "Quicker, but makes more mistakes.", isOn: $f.fast)
            ToggleRow(title: "Correct spelling", detail: "Off suits code, serial numbers and names.", isOn: $f.correction)
        }
    }
}

// MARK: Colour picker

enum ColorFormat: String, Codable, CaseIterable {
    case hex, rgb, hsl, swiftUI, nsColor
    var title: String { switch self { case .hex: "Hex"; case .rgb: "RGB"; case .hsl: "HSL"; case .swiftUI: "SwiftUI"; case .nsColor: "NSColor" } }
    /// `uppercase` and `hash` only change hex codes.
    func string(_ c: CodableColor, uppercase: Bool = true, hash: Bool = true) -> String {
        func b(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        func f(_ v: Double) -> String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), min(max(v, 0), 1)) }
        switch self {
        case .hex: return (hash ? "#" : "") + String(format: uppercase ? "%02X%02X%02X" : "%02x%02x%02x", b(c.r), b(c.g), b(c.b))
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
    @Setting("color-picker.uppercase") var uppercase = true
    @Setting("color-picker.hash") var hash = true
    /// How many colours the history keeps.
    @Setting("color-picker.limit") var limit = ColorPickerTool.defaultLimit { didSet { if history.count > limit { history = Array(history.prefix(max(limit, 1))) } } }
    @Setting("color-picker.toast") var toast = true
    @Setting("color-picker.sound") var sound = FeedbackSound.none
    private var sampler: NSColorSampler?
    static let defaultLimit = 24
    init() {
        super.init(FeatureInfo(id: "color-picker", title: "Colour Picker", summary: "Pick any colour on screen and copy its code.",
            icon: "eyedropper", category: .capture, keywords: ["color", "hex", "rgb", "hsl", "eyedropper"], limitations: "Values are converted to sRGB."))
    }
    override func stop() { sampler = nil }
    func remember(_ c: CodableColor) { history = Array(([c] + history.filter { $0 != c }).prefix(max(limit, 1))) }
    func text(_ c: CodableColor, as k: ColorFormat? = nil) -> String { (k ?? format).string(c, uppercase: uppercase, hash: hash) }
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
    func copy(_ c: CodableColor) { let t = text(c); Clip.copy(t); Feedback.toast(toast, "\(t) copied", icon: "eyedropper"); Feedback.play(sound) }
    override var commands: [QoLCommand] { [QoLCommand(id: "color-picker.pick", title: "Pick Colour", icon: "eyedropper", keywords: ["color", "hex"]) { [weak self] in self?.pick() }] }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "color-picker.history", title: "Colours", icon: "eyedropper", size: .small) { [weak self] in if let self { ColorTile(f: self) } }]
    }
    /// Picked colours are the user's data, not an option.
    override var keysKeptOnReset: Set<String> { ["color-picker.history"] }
    override var settingsView: AnyView? { AnyView(ColorPickerView(f: self)) }
}
struct ColorTile: View {
    @ObservedObject var f: ColorPickerTool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 6), count: 5), alignment: .leading, spacing: 6) {
                Button { f.pick() } label: { Image(systemName: "eyedropper").font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 22).contentShape(.circle) }
                    .buttonStyle(.pressable).glassSurface(Circle(), interactive: true).hoverLift(1.08).help("Pick Colour").accessibilityLabel("Pick colour")
                ForEach(f.history.prefix(14), id: \.self) { ColorSwatch(color: $0, size: 22, f: f).transition(.scale.combined(with: .opacity)) }
            }
            if f.history.isEmpty { Text("Picked colours appear here.").font(.caption).foregroundStyle(.secondary) }
        }
        .springAnimation(value: f.history)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
private struct ColorSwatch: View {
    let color: CodableColor, size: CGFloat
    let f: ColorPickerTool
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
        Button { f.copy(color) } label: {
            shape.fill(color.color).overlay(shape.strokeBorder(.primary.opacity(0.18), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5).frame(width: size, height: size)
        }
        .buttonStyle(.pressable).hoverLift(1.1).help(f.text(color)).accessibilityLabel("Copy \(f.text(color))")
    }
}
private struct ColorPickerView: View {
    @ObservedObject var f: ColorPickerTool
    var body: some View {
        SettingsGroup {
            Button { f.pick() } label: { Label("Pick Colour", systemImage: "eyedropper") }.glassButtonStyle(prominent: true).disabled(!f.isRunning)
            TabsRow(title: "Copy as", selection: $f.format, items: ColorFormat.allCases.map { ($0, $0.title, nil) })
            if f.format == .hex {
                Group {
                    ToggleRow(title: "Capital letters", detail: f.text(CodableColor(r: 1, g: 0.75, b: 0)), isOn: $f.uppercase)
                    ToggleRow(title: "Start with #", isOn: $f.hash)
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: f.format)
        SettingsGroup("History") {
            if f.history.isEmpty {
                EmptyStateView("No colours yet", message: "Picked colours appear here. Click one to copy it again.", symbol: "eyedropper.halffull").listRowTransition()
            }
            ForEach(f.history.prefix(12), id: \.self) { c in
                HStack(spacing: 10) {
                    ColorSwatch(color: c, size: 24, f: f); Text(f.text(c)).monospaced().textSelection(.enabled); Spacer()
                    Menu("Copy") { ForEach(ColorFormat.allCases, id: \.self) { k in Button("\(k.title): \(f.text(c, as: k))") { Clip.copy(f.text(c, as: k)) } } }.fixedSize()
                }
                .insetRow().listRowTransition()
            }
            TabsRow(title: "Keep", detail: "Colours in the history.", selection: $f.limit, items: [6, 12, 24, 48, 96].map { ($0, "\($0)", nil) })
            if !f.history.isEmpty {
                Button(role: .destructive) { Motion.animate { f.history = [] } } label: { Label("Clear History", systemImage: "trash") }.glassButtonStyle()
            }
        }
        .springAnimation(value: f.history)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Show the copied code", isOn: $f.toast)
            SoundRow(title: "Sound", sound: $f.sound)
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
    enum Units: String, Codable, CaseIterable {
        case both, points, pixels
        var title: String { switch self { case .both: "Points and pixels"; case .points: "Points"; case .pixels: "Pixels" } }
    }
    func text(scale: CGFloat, units: Units = .both) -> String {
        let w = abs(end.x - start.x), h = abs(end.y - start.y), d = hypot(w, h)
        func n(_ v: CGFloat) -> String { v == v.rounded() ? "\(Int(v))" : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), v) }
        let pt = "\(n(w)) × \(n(h))" + (w > 0 && h > 0 ? "  ↗ \(n((d * 10).rounded() / 10))" : "") + " pt"
        let pw = (w * scale).rounded(), ph = (h * scale).rounded()
        let px = "\(n(pw)) × \(n(ph))" + (units == .pixels && w > 0 && h > 0 ? "  ↗ \(n((hypot(pw, ph) * 10).rounded() / 10))" : "") + " px"
        switch units {
        case .both: return scale == 1 ? pt : pt + "  ·  " + px
        case .points: return pt
        case .pixels: return px
        }
    }
}

final class PixelRuler: Feature {
    /// nil: the system red.
    @Setting("pixel-ruler.color") var color: CodableColor? = nil
    @Setting("pixel-ruler.units") var units = Measurement.Units.both
    /// Copies the measurement when you let go.
    @Setting("pixel-ruler.copy") var copyOnRelease = false
    @Setting("pixel-ruler.close-after") var closeAfter = false
    /// How much the screen is tinted while measuring.
    @Setting("pixel-ruler.dim") var dim = 0.06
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
            v.color = color?.ns ?? .systemRed; v.units = units; v.dim = dim
            let end: () -> Void = { [weak self] in self?.close() }
            v.close = end; p.onCancel = end
            v.measured = { [weak self] text in
                guard let self else { return }
                if self.copyOnRelease { Clip.copy(text); Toast.show("Copied \(text)", icon: "ruler") }
                if self.closeAfter { self.close() }
            }
            p.contentView = v; p.setFrame(s.frame, display: true); p.orderFrontRegardless(); p.makeFirstResponder(v); panels.append(p)
            if NSMouseInRect(NSEvent.mouseLocation, s.frame, false) { p.makeKey() }
        }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.close() }
    }
    private func close() { observers.removeAll(); panels.forEach { $0.orderOut(nil) }; panels = []; if isActive { isActive = false; NSCursor.arrow.set() } }
    override var settingsView: AnyView? { AnyView(PixelRulerView(f: self)) }
}
private final class RulerView: NSView {
    var scale: CGFloat = 1, close: (() -> Void)?, measured: ((String) -> Void)?
    var color = NSColor.systemRed, units = Measurement.Units.both, dim = 0.06
    private var m: Measurement?
    private let pill = PillHost()
    override init(frame: NSRect) { super.init(frame: frame); addSubview(pill) }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with e: NSEvent) { m = Measurement(start: e.locationInWindow, end: e.locationInWindow); needsDisplay = true }
    override func mouseDragged(with e: NSEvent) { if let s = m?.start { m = .make(s, e.locationInWindow, straight: e.modifierFlags.contains(.shift)); needsDisplay = true } }
    override func mouseUp(with e: NSEvent) { if let m, m.start != m.end { measured?(m.text(scale: scale, units: units)) } }
    override func rightMouseDown(with e: NSEvent) { close?() }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { close?() } }
    /// The hint, or the measurement beside the end of the line, on glass.
    override func viewWillDraw() {
        super.viewWillDraw()
        if let m { pill.show(m.text(scale: scale, units: units), at: CGPoint(x: m.end.x, y: m.end.y + (m.end.y >= m.start.y ? 22 : -22)), in: bounds) }
        else { pill.show("Drag to measure  ·  Shift: straight  ·  Esc: close", icon: "ruler", at: CGPoint(x: bounds.midX, y: bounds.minY + 80), in: bounds) }
    }
    override func draw(_ r: NSRect) {
        NSColor.black.withAlphaComponent(min(max(dim, 0.01), 0.6)).setFill(); bounds.fill()
        guard let m else { return }
        let box = Geo.rect(m.start, m.end)
        color.withAlphaComponent(0.12).setFill(); box.fill()
        let p = NSBezierPath(); p.move(to: m.start); p.line(to: m.end); p.lineWidth = 1.5; p.lineCapStyle = .round; color.setStroke(); p.stroke()
        for q in [m.start, m.end] {
            let c = NSBezierPath(); c.move(to: CGPoint(x: q.x - 8, y: q.y)); c.line(to: CGPoint(x: q.x + 8, y: q.y)); c.move(to: CGPoint(x: q.x, y: q.y - 8)); c.line(to: CGPoint(x: q.x, y: q.y + 8)); c.lineWidth = 1; c.stroke()
        }
    }
}
private struct PixelRulerView: View {
    @ObservedObject var f: PixelRuler
    var body: some View {
        SettingsGroup(footer: "Hold Shift for a straight line. Esc or a right click closes the ruler.") {
            Button { f.open() } label: { Label("Measure", systemImage: "ruler") }.glassButtonStyle(prominent: true).disabled(!f.isRunning)
            TabsRow(title: "Show", selection: $f.units, items: [(Measurement.Units.both, "Both", nil), (.points, "Points", nil), (.pixels, "Pixels", nil)])
        }
        SettingsGroup("After measuring") {
            ToggleRow(title: "Copy the measurement", isOn: $f.copyOnRelease)
            ToggleRow(title: "Close the ruler", isOn: $f.closeAfter)
        }
        SettingsGroup("Appearance") {
            OptionalColorRow(title: "Colour", color: $f.color, fallback: .systemRed)
            SliderRow("Tint the screen", value: $f.dim, in: 0.01...0.4) { "\(Int(($0 * 100).rounded()))%" }
        }
    }
}

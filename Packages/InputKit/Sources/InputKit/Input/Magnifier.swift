import SwiftUI
import ScreenCaptureKit
import QoLCore

enum LensMath {
    /// Part of the display image (unit coordinates, y up as `contentsRect` wants on macOS) under a lens centred on `p`.
    static func contentsRect(cursor p: CGPoint, screen s: CGRect, lens: CGSize, zoom: CGFloat) -> CGRect {
        guard s.width > 0, s.height > 0, zoom > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let w = lens.width / zoom / s.width, h = lens.height / zoom / s.height
        return CGRect(x: (p.x - s.minX) / s.width - w / 2, y: (p.y - s.minY) / s.height - h / 2, width: w, height: h)
    }
    /// Origin of the lens window: centred on the pointer, or beside it (up and to the right) so the pointer stays visible.
    static func origin(cursor p: CGPoint, lens: CGFloat, beside: Bool) -> CGPoint {
        beside ? CGPoint(x: p.x + 24, y: p.y + 24) : CGPoint(x: p.x - lens / 2, y: p.y - lens / 2)
    }
    /// Next zoom level, kept within the slider's range.
    static func zoom(_ z: Double, by step: Double) -> Double { min(max(z + step, 1.5), 10) }
}

final class Magnifier: Feature {
    @Setting("magnifier.zoom") var zoom = 2.5
    @Setting("magnifier.size") var size = 260.0 { didSet { resize() } }
    @Setting("magnifier.round") var round = true { didSet { resize() } }
    @Setting("magnifier.crosshair") var crosshair = true { didSet { resize() } }
    @Setting("magnifier.border-width") var borderWidth = 2.0 { didSet { resize() } }
    /// nil: white.
    @Setting("magnifier.border-color") var borderColor: CodableColor? = nil { didSet { resize() } }
    /// Smooth pixels instead of sharp squares.
    @Setting("magnifier.smooth") var smooth = false { didSet { resize() } }
    @Setting("magnifier.beside") var beside = false
    @Setting("magnifier.zoom-step") var zoomStep = 0.5
    /// Frames per second of the lens; fewer use less power.
    @Setting("magnifier.fps") var fps = 60
    @Published private(set) var isVisible = false
    private var panel: FloatingPanel?
    private let image = CALayer(), cross = CAShapeLayer()
    private let ticker = FrameTicker()
    private var stream: LensStream?
    private var screen: NSScreen?
    private let observers = Observers()
    private var generation = 0

    init() {
        super.init(FeatureInfo(id: "magnifier", title: "Magnifier", summary: "A live zoom lens that follows the pointer.",
            icon: "plus.magnifyingglass", category: .input, permissions: [.screenRecording], keywords: ["zoom", "lens", "loupe", "accessibility"],
            limitations: "Protected video (for example streaming services) appears black in the lens."))
    }
    override func start() throws {
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.hide() }
        observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.hide() }
    }
    override func stop() { observers.removeAll(); hide() }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "magnifier.toggle", title: isVisible ? "Hide Magnifier" : "Show Magnifier", icon: "plus.magnifyingglass", keywords: ["zoom", "lens"]) { [weak self] in self?.toggle() },
         QoLCommand(id: "magnifier.zoom-in", title: "Magnifier Zoom In", icon: "plus.magnifyingglass", keywords: ["zoom", "lens"]) { [weak self] in self?.step(1) },
         QoLCommand(id: "magnifier.zoom-out", title: "Magnifier Zoom Out", icon: "minus.magnifyingglass", keywords: ["zoom", "lens"]) { [weak self] in self?.step(-1) }]
    }
    func toggle() { isVisible ? hide() : show() }
    func step(_ d: Double) {
        zoom = LensMath.zoom(zoom, by: d * max(zoomStep, 0.1))
        if !isVisible { Toast.show(String(format: "Magnifier %.1f×", zoom), icon: "plus.magnifyingglass") }
    }
    private func show() {
        guard !Settings.isTesting, isRunning else { return }
        isVisible = true
        let p = FloatingPanel(size: CGSize(width: size, height: size), level: .screenSaver, clickThrough: true) { Color.clear }
        let v = NSView(frame: CGRect(x: 0, y: 0, width: size, height: size)); v.layer = CALayer(); v.wantsLayer = true
        image.backgroundColor = NSColor.windowBackgroundColor.cgColor
        v.layer?.addSublayer(image); v.layer?.addSublayer(cross)
        p.contentView = v; panel = p; resize(); p.orderFrontRegardless()
        ticker.start { [weak self] _ in self?.tick() }
        tick()
    }
    private func hide() {
        generation += 1; ticker.stop(); stream?.stop(); stream = nil; screen = nil
        panel?.orderOut(nil); panel = nil; image.contents = nil
        if isVisible { isVisible = false }
    }
    private func resize() {
        guard let panel else { return }
        panel.setContentSize(CGSize(width: size, height: size))
        let b = CGRect(x: 0, y: 0, width: size, height: size)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        image.frame = b; image.masksToBounds = true; image.cornerRadius = round ? size / 2 : GlassStyle.panel; image.cornerCurve = round ? .circular : .continuous
        image.borderWidth = CGFloat(borderWidth); image.borderColor = (borderColor?.ns ?? .white).withAlphaComponent(0.8).cgColor
        image.magnificationFilter = smooth ? .linear : .nearest; cross.isHidden = !crosshair
        let c = CGMutablePath(); c.move(to: CGPoint(x: b.midX - 7, y: b.midY)); c.addLine(to: CGPoint(x: b.midX + 7, y: b.midY))
        c.move(to: CGPoint(x: b.midX, y: b.midY - 7)); c.addLine(to: CGPoint(x: b.midX, y: b.midY + 7))
        cross.path = c; cross.strokeColor = NSColor.systemRed.cgColor; cross.lineWidth = 1
        CATransaction.commit()
    }
    private func tick() {
        let p = NSEvent.mouseLocation
        guard let panel, let s = Screens.screen(at: p) else { return }
        if s.displayID != screen?.displayID { screen = s; begin(s) }
        panel.setFrameOrigin(LensMath.origin(cursor: p, lens: size, beside: beside))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        image.contentsRect = LensMath.contentsRect(cursor: p, screen: s.frame, lens: CGSize(width: size, height: size), zoom: zoom)
        if let f = stream?.latest() { image.contents = f }
        CATransaction.commit()
    }
    private func begin(_ s: NSScreen) {
        generation += 1; let g = generation
        stream?.stop(); stream = nil; image.contents = nil
        let id = s.displayID, scale = s.backingScaleFactor, mine = CGWindowID(panel?.windowNumber ?? 0), rate = fps
        Task { [weak self] in
            do {
                let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let d = c.displays.first(where: { $0.displayID == id }) else { throw FeatureError("The display is no longer available.") }
                let new = LensStream()
                try await new.start(SCContentFilter(display: d, excludingWindows: c.windows.filter { $0.windowID == mine }), width: Int(CGFloat(d.width) * scale), height: Int(CGFloat(d.height) * scale), fps: rate)
                guard let self, self.generation == g else { new.stop(); return }
                self.stream = new
            } catch {
                guard let self, self.generation == g else { return }
                self.hide(); Toast.show("Magnifier: \(error.localizedDescription)", icon: "exclamationmark.triangle")
            }
        }
    }
    override var settingsView: AnyView? { AnyView(MagnifierView(f: self)) }
}

/// Keeps only the most recent frame of a display.
private final class LensStream: NSObject, SCStreamOutput, @unchecked Sendable {
    private var stream: SCStream?
    private let lock = NSLock()
    private var frame: IOSurface?
    func start(_ filter: SCContentFilter, width: Int, height: Int, fps: Int) async throws {
        let c = SCStreamConfiguration()
        c.width = width; c.height = height; c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(min(max(fps, 10), 120))); c.showsCursor = false; c.queueDepth = 4
        let s = SCStream(filter: filter, configuration: c, delegate: nil)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "qol.magnifier", qos: .userInteractive))
        try await s.startCapture(); stream = s
    }
    func stop() { let s = stream; stream = nil; s?.stopCapture { _ in } }
    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let px = b.imageBuffer, let surf = CVPixelBufferGetIOSurface(px)?.takeUnretainedValue() else { return }
        lock.withLock { frame = unsafeBitCast(surf, to: IOSurface.self) }
    }
    func latest() -> IOSurface? { lock.withLock { frame } }
}

private struct MagnifierView: View {
    @ObservedObject var f: Magnifier
    var body: some View {
        SettingsGroup(footer: "Give “Show Magnifier”, “Magnifier Zoom In” and “Magnifier Zoom Out” shortcuts to control the lens from anywhere.") {
            SettingsRow("Lens") {
                Button { f.toggle() } label: {
                    Label(f.isVisible ? "Hide" : "Show", systemImage: f.isVisible ? "eye.slash" : "plus.magnifyingglass").contentTransition(.symbolEffect(.replace))
                }
                .glassButtonStyle(prominent: !f.isVisible).disabled(!f.isRunning)
            }
            SliderRow("Zoom", value: $f.zoom, in: 1.5...10) { String(format: "%.1f×", $0) }
            SliderRow("Zoom step", value: $f.zoomStep, in: 0.1...2) { String(format: "%.1f×", $0) }
        }
        SettingsGroup("Lens") {
            SliderRow("Size", value: $f.size, in: 140...600) { "\(Int($0)) pt" }
            TabsRow(title: "Shape", selection: $f.round, items: [(true, "Round", "circle"), (false, "Square", "square")])
            TabsRow(title: "Position", selection: $f.beside, items: [(false, "On the pointer", nil), (true, "Beside it", nil)])
            ToggleRow(title: "Crosshair", isOn: $f.crosshair)
        }
        SettingsGroup("Edge and pixels") {
            SliderRow("Border", value: $f.borderWidth, in: 0...8) { $0 < 0.5 ? "None" : "\(Int($0)) pt" }
            if f.borderWidth >= 0.5 { OptionalColorRow(title: "Border colour", color: $f.borderColor, fallback: .white).listRowTransition() }
            ToggleRow(title: "Smooth pixels", detail: "Off shows every pixel as a sharp square.", isOn: $f.smooth)
        }
        .springAnimation(value: f.borderWidth >= 0.5)
        SettingsGroup("Advanced") {
            TabsRow(title: "Frames per second", detail: "Fewer use less power.", selection: $f.fps, items: [30, 60, 120].map { ($0, "\($0)", nil) })
        }
    }
}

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
}

final class Magnifier: Feature {
    @Setting("magnifier.zoom") var zoom = 2.5
    @Setting("magnifier.size") var size = 260.0 { didSet { resize() } }
    @Setting("magnifier.round") var round = true { didSet { resize() } }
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
        [QoLCommand(id: "magnifier.toggle", title: isVisible ? "Hide Magnifier" : "Show Magnifier", icon: "plus.magnifyingglass", keywords: ["zoom", "lens"]) { [weak self] in self?.toggle() }]
    }
    func toggle() { isVisible ? hide() : show() }
    private func show() {
        guard !Settings.isTesting, isRunning else { return }
        isVisible = true
        let p = FloatingPanel(size: CGSize(width: size, height: size), level: .screenSaver, clickThrough: true) { Color.clear }
        let v = NSView(frame: CGRect(x: 0, y: 0, width: size, height: size)); v.layer = CALayer(); v.wantsLayer = true
        image.magnificationFilter = .nearest; image.backgroundColor = NSColor.windowBackgroundColor.cgColor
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
        image.frame = b; image.masksToBounds = true; image.cornerRadius = round ? size / 2 : 14
        image.borderWidth = 2; image.borderColor = NSColor.white.withAlphaComponent(0.8).cgColor
        let c = CGMutablePath(); c.move(to: CGPoint(x: b.midX - 7, y: b.midY)); c.addLine(to: CGPoint(x: b.midX + 7, y: b.midY))
        c.move(to: CGPoint(x: b.midX, y: b.midY - 7)); c.addLine(to: CGPoint(x: b.midX, y: b.midY + 7))
        cross.path = c; cross.strokeColor = NSColor.systemRed.cgColor; cross.lineWidth = 1
        CATransaction.commit()
    }
    private func tick() {
        let p = NSEvent.mouseLocation
        guard let panel, let s = Screens.screen(at: p) else { return }
        if s.displayID != screen?.displayID { screen = s; begin(s) }
        panel.setFrameOrigin(CGPoint(x: p.x - size / 2, y: p.y - size / 2))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        image.contentsRect = LensMath.contentsRect(cursor: p, screen: s.frame, lens: CGSize(width: size, height: size), zoom: zoom)
        if let f = stream?.latest() { image.contents = f }
        CATransaction.commit()
    }
    private func begin(_ s: NSScreen) {
        generation += 1; let g = generation
        stream?.stop(); stream = nil; image.contents = nil
        let id = s.displayID, scale = s.backingScaleFactor, mine = CGWindowID(panel?.windowNumber ?? 0)
        Task { [weak self] in
            do {
                let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let d = c.displays.first(where: { $0.displayID == id }) else { throw FeatureError("The display is no longer available.") }
                let new = LensStream()
                try await new.start(SCContentFilter(display: d, excludingWindows: c.windows.filter { $0.windowID == mine }), width: Int(CGFloat(d.width) * scale), height: Int(CGFloat(d.height) * scale))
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
    func start(_ filter: SCContentFilter, width: Int, height: Int) async throws {
        let c = SCStreamConfiguration()
        c.width = width; c.height = height; c.minimumFrameInterval = CMTime(value: 1, timescale: 60); c.showsCursor = false; c.queueDepth = 4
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
        SettingsGroup(footer: "Give “Show Magnifier” a shortcut to switch the lens on and off from anywhere.") {
            SettingsRow("Lens") { Button(f.isVisible ? "Hide" : "Show") { f.toggle() }.disabled(!f.isRunning) }
            SliderRow("Zoom", value: $f.zoom, in: 1.5...10) { String(format: "%.1f×", $0) }
            SliderRow("Size", value: $f.size, in: 140...600) { "\(Int($0)) pt" }
            SettingsRow("Round") { Toggle("Round", isOn: $f.round).toggleStyle(.switch) }
        }
    }
}

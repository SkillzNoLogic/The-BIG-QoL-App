import AppKit
import SwiftUI
import ScreenCaptureKit
import QoLCore

/// Live copy of one window in a floating panel.
@MainActor final class WindowMirror: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    let item: WindowItem
    @Published var opacity: Double { didSet { panel?.alphaValue = opacity } }
    @Published var clickThrough = false { didSet { panel?.ignoresMouseEvents = clickThrough } }
    private var stream: SCStream?
    private var panel: FloatingPanel?
    private let layer = CALayer()
    private let onClose: (WindowMirror) -> Void
    private let frames = DispatchQueue(label: "qol.desk.mirror")
    private var closed = false

    struct Style {
        var opacity = 1.0, maxWidth: CGFloat = 480, radius: CGFloat = 10, shadow = true, clickThrough = false, controls = true
        var position = PanelPosition.topRight, display = DisplayChoice.mouse, toasts = true
    }
    let style: Style

    init(_ item: WindowItem, style: Style, onClose: @escaping (WindowMirror) -> Void) {
        self.item = item; self.opacity = style.opacity; self.style = style; self.onClose = onClose
        super.init()
        layer.contentsGravity = .resizeAspect; layer.backgroundColor = .black; layer.cornerRadius = style.radius; layer.masksToBounds = true
    }
    func start(fps: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let w = content.windows.first(where: { $0.windowID == item.id }) else { throw FeatureError("The window is no longer open") }
        guard !closed else { return }
        let c = SCStreamConfiguration()
        c.width = max(2, Int(w.frame.width * 2)); c.height = max(2, Int(w.frame.height * 2))
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps)); c.showsCursor = false
        c.pixelFormat = kCVPixelFormatType_32BGRA; c.queueDepth = 4
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: w), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: frames)
        try await s.startCapture()
        guard !closed else { try? await s.stopCapture(); return }
        stream = s
        show(SnapMath.fit(w.frame.size, in: CGSize(width: style.maxWidth, height: style.maxWidth * 0.75)))
    }
    private func show(_ size: CGSize) {
        guard size.width > 0 else { return }
        let p = FloatingPanel.clickable(size: size, level: .floating) { MirrorControls(m: self, layer: self.layer) }
        p.styleMask.insert(.resizable); p.isMovableByWindowBackground = true; p.hasShadow = style.shadow
        p.contentAspectRatio = size; p.minSize = CGSize(width: 160, height: 160 * size.height / size.width); p.alphaValue = opacity
        if let v = style.display.screen?.visibleFrame { p.setFrameOrigin(style.position.origin(for: size, in: v, margin: 20)) }
        p.orderFrontRegardless(); panel = p
        if style.clickThrough { clickThrough = true }
    }
    func close() {
        guard !closed else { return }
        closed = true
        panel?.orderOut(nil); panel = nil
        let s = stream; stream = nil
        Task { try? await s?.stopCapture() }
        onClose(self)
    }
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let info = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, raw == SCFrameStatus.complete.rawValue, let px = b.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(px)?.takeUnretainedValue() else { return }
        let boxed = UncheckedBox(surface)
        DispatchQueue.main.async { [weak self] in
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self?.layer.contents = boxed.value
            CATransaction.commit()
        }
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !closed else { return }
            Notify.toast(style.toasts, "Pinned window closed", icon: "pin.slash"); close()
        }
    }
}

final class UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

private struct LayerHost: NSViewRepresentable {
    let layer: CALayer
    final class V: NSView {
        let hosted: CALayer
        init(_ l: CALayer) { hosted = l; super.init(frame: .zero); wantsLayer = true; layer?.addSublayer(l) }
        required init?(coder: NSCoder) { nil }
        override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); hosted.frame = bounds; CATransaction.commit() }
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> V { V(layer) }
    func updateNSView(_ v: V, context: Context) {}
}

struct MirrorControls: View {
    @ObservedObject var m: WindowMirror
    let layer: CALayer
    @State private var hover = false
    var body: some View {
        LayerHost(layer: layer)
            .overlay(alignment: .top) {
                if hover, m.style.controls {
                    HStack(spacing: 8) {
                        GlassIconButton("pin.slash", "Unpin window", tint: .red) { m.close() }
                        GlassIconButton("arrow.up.forward.app", "Go to window") { Focus.window(pid: m.item.pid, id: m.item.id) }
                        HStack(spacing: 6) {
                            Image(systemName: "circle.lefthalf.filled").symbolRenderingMode(.hierarchical).foregroundStyle(.secondary).accessibilityHidden(true)
                            Slider(value: $m.opacity, in: 0.2...1).controlSize(.mini).frame(maxWidth: 110).accessibilityLabel("Opacity")
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .glassSurface(Capsule())
                        GlassIconButton("cursorarrow.rays", "Let clicks pass through") {
                            m.clickThrough = true; Toast.show("Clicks pass through. Unpin from the launcher or settings.", icon: "cursorarrow.rays")
                        }
                    }
                    .glassGroup(spacing: 8)
                    .padding(8)
                    .motionTransition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .clipShape(.rect(cornerRadius: m.style.radius, style: .continuous))
            .springAnimation(value: hover)
            .onHover { hover = $0 }
    }
}

final class WindowPinFeature: Feature {
    @Setting("window-pin.opacity") var opacity = 1.0
    @Setting("window-pin.fps") var fps = 30
    @Setting("window-pin.maxWidth") var maxWidth = 480.0
    @Setting("window-pin.position") var position = PanelPosition.topRight
    @Setting("window-pin.display") var display = DisplayChoice.mouse
    @Setting("window-pin.radius") var radius = 10.0
    @Setting("window-pin.shadow") var shadow = true
    @Setting("window-pin.clickThrough") var clickThrough = false
    @Setting("window-pin.controls") var controls = true
    @Setting("window-pin.toasts") var toasts = true
    @Published private(set) var mirrors: [WindowMirror] = []
    init() {
        super.init(FeatureInfo(
            id: "window-pin", title: "Pin Window on Top",
            summary: "Keeps a live, resizable copy of any window floating above everything, with adjustable opacity.",
            icon: "pin", category: .windows, permissions: [.accessibility, .screenRecording], keywords: ["always on top", "picture in picture", "pip", "float"],
            limitations: "macOS does not let one app keep another's window on top, so this is a picture you can watch but not click into. It freezes while the original is minimized, protected video stays black, and the screen recording indicator is shown."))
    }
    override func start() throws {}
    override func stop() { mirrors.forEach { $0.close() }; mirrors = [] }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "window-pin.toggle", title: "Pin Focused Window on Top", subtitle: "Window", icon: "pin") { [weak self] in self?.toggle() },
         QoLCommand(id: "window-pin.clear", title: "Unpin All Windows", subtitle: "Window", icon: "pin.slash") { [weak self] in self?.mirrors.forEach { $0.close() } }]
    }
    func toggle() {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { Notify.toast(toasts, "No window is focused", icon: "pin"); return }
        let pid = app.processIdentifier, name = app.localizedName ?? "", bundle = app.bundleIdentifier ?? ""
        background({ () -> WindowItem? in
            guard let w = AX.focusedWindow(pid), let id = w.id else { return nil }
            return WindowItem(id: id, pid: pid, app: name, bundleID: bundle, title: w.title)
        }) { [weak self] i in
            guard let self, isRunning else { return }
            guard let i else { Notify.toast(toasts, "This app has no window to pin", icon: "pin"); return }
            if let m = mirrors.first(where: { $0.item.id == i.id }) { m.close(); return }
            let style = WindowMirror.Style(opacity: opacity, maxWidth: maxWidth, radius: radius, shadow: shadow, clickThrough: clickThrough,
                                           controls: controls, position: position, display: display, toasts: toasts)
            let m = WindowMirror(i, style: style) { [weak self] m in self?.mirrors.removeAll { $0 === m } }
            mirrors.append(m)
            Task { do { try await m.start(fps: self.fps) } catch { m.close(); Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } }
        }
    }
    override var settingsView: AnyView? { AnyView(WindowPinSettings(f: self).deskSettings()) }
}

struct WindowPinSettings: View {
    @ObservedObject var f: WindowPinFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Pinned windows") {
                if f.mirrors.isEmpty {
                    EmptyStateView("Nothing pinned", message: "Focus a window and run “Pin Focused Window on Top”.", symbol: "pin").padding(-12).transition(.opacity)
                }
                ForEach(f.mirrors, id: \.item.id) { m in
                    HStack {
                        AppIcon(bundleID: m.item.bundleID); Text(m.item.title.isEmpty ? m.item.app : m.item.title).lineLimit(1); Spacer()
                        GlassIconButton("pin.slash", "Unpin \(m.item.title.isEmpty ? m.item.app : m.item.title)", tint: .red) { m.close() }
                    }
                    .rowTransition()
                }
            }
            .springAnimation(value: f.mirrors.map(\.item.id))
            SettingsGroup("New pins") {
                DetailSlider("Opacity", value: $f.opacity, in: 0.2...1) { "\(Int($0 * 100))%" }
                TabsRow("Frames per second", value: $f.fps, options: [5, 10, 15, 30, 60], label: { "\($0)" })
                ToggleRow("Clicks pass through", detail: "Start new pins see-through for clicks. Unpin from the launcher or here.", isOn: $f.clickThrough)
                ToggleRow("Controls on hover", isOn: $f.controls)
            }
            SettingsGroup("Appearance", footer: "Applies to windows pinned from now on.") {
                DetailSlider("Largest size", value: $f.maxWidth, in: 200...1200) { "\(Int($0)) pt" }
                ChoiceRow("Position", value: $f.position, options: PanelPosition.allCases, label: \.title)
                ChoiceRow("Display", value: $f.display, options: DisplayChoice.allCases, label: \.title)
                DetailSlider("Corner radius", value: $f.radius, in: 0...30) { "\(Int($0)) pt" }
                ToggleRow("Shadow", isOn: $f.shadow)
            }
            SettingsGroup("Feedback") { ToggleRow("Show messages", isOn: $f.toasts) }
        }
    }
}

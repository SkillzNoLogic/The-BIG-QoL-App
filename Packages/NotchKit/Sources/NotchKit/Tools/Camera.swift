import SwiftUI
import AppKit
@preconcurrency import AVFoundation
import QoLCore

@MainActor
final class CameraMirrorFeature: Feature {
    @Setting("camera-mirror.device") var deviceID = ""
    @Setting("camera-mirror.flip") var mirrored = true
    @Published private(set) var problem: String?
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "qol.notch.camera")
    private var users = 0
    private var off: DispatchWorkItem?

    init() {
        super.init(FeatureInfo(id: "camera-mirror", title: "Camera Mirror", summary: "Check how you look before a call. The camera runs only while the mirror is visible; nothing is recorded.", icon: "person.crop.square", category: .notch, permissions: [.camera], keywords: ["webcam", "mirror"],
                               limitations: "With the lid closed the built-in camera is not available; use an external or Continuity camera."))
    }
    static var cameras: [AVCaptureDevice] { AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified).devices }
    override func stop() { users = 0; off?.cancel(); off = nil; let s = session; queue.async { if s.isRunning { s.stopRunning() }; s.inputs.forEach(s.removeInput) }; problem = nil }
    func appear() {
        guard isRunning, !Settings.isTesting else { return }
        users += 1; off?.cancel(); off = nil
        if users == 1 { run() }
    }
    func disappear() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        // Switching between tile and page must not restart the camera.
        let s = session, w = DispatchWorkItem { [queue] in queue.async { if s.isRunning { s.stopRunning() } } }
        off = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }
    func run() {
        let all = Self.cameras
        guard let d = all.first(where: { $0.uniqueID == deviceID }) ?? AVCaptureDevice.default(for: .video) ?? all.first else { problem = "No camera connected"; return }
        problem = nil
        let s = session
        queue.async { [weak self] in
            do {
                let input = try AVCaptureDeviceInput(device: d)
                s.beginConfiguration()
                s.inputs.forEach(s.removeInput)
                s.sessionPreset = s.canSetSessionPreset(.high) ? .high : .medium
                let ok = s.canAddInput(input); if ok { s.addInput(input) }
                s.commitConfiguration()
                guard ok else { throw FeatureError("This camera cannot be used") }
                if !s.isRunning { s.startRunning() }
            } catch { let m = error.localizedDescription; DispatchQueue.main.async { MainActor.assumeIsolated { self?.problem = m } } }
        }
    }
    func select(_ id: String) { deviceID = id; if users > 0 { run() } }
    override var commands: [QoLCommand] { [QoLCommand(id: "camera-mirror.show", title: "Show Camera Mirror", icon: "person.crop.square") { NotchFeature.show(tab: "camera-mirror.page") }] }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "camera-mirror.tile", title: "Mirror", icon: "person.crop.square", size: .small) { MirrorTile(f: self) }, NotchWidget(id: "camera-mirror.page", title: "Mirror", icon: "person.crop.square.fill", size: .page) { MirrorView(f: self, large: true) }]
    }
    override var settingsView: AnyView? {
        AnyView(Observing(self) { f in SettingsGroup("Mirror") {
            SettingsRow("Camera") { Picker("Camera", selection: Binding(get: { f.deviceID }, set: { f.select($0) })) { Text("Automatic").tag(""); ForEach(Self.cameras, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) } }.fixedSize() }
            SettingsRow("Mirror image", detail: "Off shows what others see.") { Toggle("", isOn: bind(f, \.mirrored)).toggleStyle(.switch) }
        } })
    }
}
/// Opening Home must not switch the camera on by itself, so the tile starts with a button.
struct MirrorTile: View {
    @ObservedObject var f: CameraMirrorFeature
    @State private var on = false
    var body: some View {
        if on { MirrorView(f: f, large: false).padding(-12).onTapGesture { on = false } }
        else { Button { on = true } label: { VStack(spacing: 8) { Image(systemName: "person.crop.square").font(.system(size: 28)).foregroundStyle(Ink.secondary); Text("Mirror").notchTitle() }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect) }.buttonStyle(PressStyle()).accessibilityLabel("Turn on mirror") }
    }
}
struct MirrorView: View {
    @ObservedObject var f: CameraMirrorFeature
    let large: Bool
    var body: some View {
        ZStack {
            if let p = f.problem { EmptyHint(icon: "video.slash", title: p) } else { CameraPreview(session: f.session, mirrored: f.mirrored).clipShape(.rect(cornerRadius: large ? 18 : 0, style: .continuous)) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomTrailing) { if large { GlyphButton("arrow.left.and.right", f.mirrored ? "Show as others see you" : "Show as a mirror") { f.mirrored.toggle() }.background(.black.opacity(0.5), in: .circle).padding(8) } }
        .onAppear { f.appear() }.onDisappear { f.disappear() }.accessibilityLabel("Camera preview")
    }
}
struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession; let mirrored: Bool
    final class V: NSView {
        let preview: AVCaptureVideoPreviewLayer
        init(_ s: AVCaptureSession) { preview = AVCaptureVideoPreviewLayer(session: s); super.init(frame: .zero); wantsLayer = true; preview.videoGravity = .resizeAspectFill; layer?.addSublayer(preview) }
        required init?(coder: NSCoder) { nil }
        override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); preview.frame = bounds; CATransaction.commit() }
    }
    func makeNSView(context: Context) -> V { V(session) }
    func updateNSView(_ v: V, context: Context) {
        // Flipping the layer works before the connection exists; the connection's own mirroring would have to wait.
        v.preview.connection?.automaticallyAdjustsVideoMirroring = false
        v.preview.setAffineTransform(CGAffineTransform(scaleX: mirrored ? -1 : 1, y: 1))
    }
}

// MARK: Teleprompter

/// Scroll position that survives pausing and speed changes.
struct ScrollClock: Equatable {
    private(set) var base = 0.0
    private(set) var since: Date?
    /// Points per second.
    private(set) var speed: Double
    init(speed: Double) { self.speed = speed }
    var running: Bool { since != nil }
    func offset(_ now: Date) -> Double { max(0, base + (since.map { now.timeIntervalSince($0) * speed } ?? 0)) }
    mutating func play(_ now: Date) { if since == nil { since = now } }
    mutating func pause(_ now: Date) { base = offset(now); since = nil }
    mutating func set(speed s: Double, _ now: Date) { let r = running; pause(now); speed = s; if r { play(now) } }
    mutating func jump(_ d: Double, _ now: Date) { let r = running; pause(now); base = max(0, base + d); if r { play(now) } }
    mutating func rewind() { base = 0; since = nil }
}

@MainActor
final class TeleprompterFeature: Feature {
    @Setting("teleprompter.text") var text = ""
    @Setting("teleprompter.speed") var speed = 35.0
    @Setting("teleprompter.size") var size = 26.0
    @Setting("teleprompter.width") var width = 560.0
    @Setting("teleprompter.hidden") var hideFromSharing = true
    @Setting("teleprompter.hover") var pauseOnHover = true
    @Published private(set) var clock = ScrollClock(speed: 35)
    @Published private(set) var showing = false
    private var panel: FloatingPanel?
    private var hoverPaused = false

    init() {
        super.init(FeatureInfo(id: "teleprompter", title: "Teleprompter", summary: "Scrolls your script right below the camera.", icon: "text.alignleft", category: .notch, keywords: ["script", "presentation", "video"],
                               limitations: "It asks macOS to keep the window out of screen sharing, but newer capture methods in some apps ignore that. Check with a test call first."))
    }
    override func stop() { hide() }
    func show() {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { NotchFeature.show(tab: "teleprompter.page"); return }
        hide()
        clock = ScrollClock(speed: speed); showing = true
        guard !Settings.isTesting, let s = NSScreen.screens.first(where: \.hasNotch) ?? NSScreen.underMouse else { return }
        let p = FloatingPanel(size: CGSize(width: width, height: 210), level: .statusBar, keyable: false) { PrompterView(f: self) }
        p.sharingType = hideFromSharing ? .none : .readOnly
        p.setFrameOrigin(CGPoint(x: ScreenInfo(s).centerX - width / 2, y: s.frame.maxY - max(s.safeAreaInsets.top, s.frame.maxY - s.visibleFrame.maxY) - 210))
        p.orderFrontRegardless(); panel = p
        NotchFeature.current?.activeController?.send(.close)
    }
    func hide() { panel?.orderOut(nil); panel = nil; showing = false; clock.rewind(); hoverPaused = false }
    func toggle() { clock.running ? clock.pause(.now) : clock.play(.now) }
    func setSpeed(_ s: Double) { speed = min(200, max(5, s)); clock.set(speed: speed, .now) }
    func jump(_ d: Double) { clock.jump(d, .now) }
    func hover(_ h: Bool) {
        guard pauseOnHover else { return }
        if h, clock.running { clock.pause(.now); hoverPaused = true } else if !h, hoverPaused { clock.play(.now); hoverPaused = false }
    }
    func buttonToggle() { if hoverPaused { hoverPaused = false } else { toggle(); if clock.running, pauseOnHover { clock.pause(.now); hoverPaused = true } } }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "teleprompter.show", title: "Show or Hide Teleprompter", icon: "text.alignleft") { [weak self] in guard let self else { return }; self.showing ? self.hide() : self.show() },
         QoLCommand(id: "teleprompter.toggle", title: "Play or Pause Teleprompter", icon: "playpause") { [weak self] in if self?.showing == true { self?.toggle() } else { self?.show() } }]
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "teleprompter.page", title: "Teleprompter", icon: "text.alignleft", size: .page) { PrompterEditor(f: self) }] }
    override var settingsView: AnyView? { AnyView(PrompterSettings(f: self)) }
}
private struct PrompterSettings: View {
    @ObservedObject var f: TeleprompterFeature
    var body: some View {
        SettingsGroup("Teleprompter") {
            SliderRow("Speed", value: Binding(get: { f.speed }, set: f.setSpeed), in: 5...150) { "\(Int($0))" }
            SliderRow("Text size", value: $f.size, in: 16...60) { "\(Int($0)) pt" }
            SliderRow("Width", value: $f.width, in: 320...1000) { "\(Int($0)) pt" }
            SettingsRow("Pause while the pointer is over it") { Toggle("", isOn: $f.pauseOnHover).toggleStyle(.switch) }
            SettingsRow("Ask macOS to hide it from screen sharing") { Toggle("", isOn: $f.hideFromSharing).toggleStyle(.switch) }
        }
    }
}
struct PrompterEditor: View {
    @ObservedObject var f: TeleprompterFeature
    var body: some View {
        VStack(spacing: 10) {
            NotchTextEditor(text: $f.text, prompt: "Paste or type your script here")
            HStack(spacing: 8) {
                Text("\(f.text.split(whereSeparator: \.isWhitespace).count) words").notchCaption()
                Spacer()
                Image(systemName: "tortoise.fill").font(.system(size: 11)).foregroundStyle(Ink.tertiary)
                LevelBar(value: (f.speed - 5) / 145, height: 4, label: "Speed") { v, _ in f.setSpeed(5 + v * 145) }.frame(width: 120)
                Image(systemName: "hare.fill").font(.system(size: 11)).foregroundStyle(Ink.tertiary)
                Button(f.showing ? "Hide" : "Show under camera") { f.showing ? f.hide() : f.show() }.buttonStyle(PillButtonStyle(tint: Ink.green, prominent: true)).disabled(f.text.isEmpty).opacity(f.text.isEmpty ? 0.4 : 1)
            }
        }
    }
}
/// Plain text editing on the dark card.
struct NotchTextEditor: View {
    @Binding var text: String
    var prompt: String
    var size: CGFloat = 13
    var body: some View {
        TextEditor(text: $text).font(.system(size: size)).scrollContentBackground(.hidden).scrollIndicators(.never).padding(.horizontal, 6).padding(.vertical, 9)
            .overlay(alignment: .topLeading) { if text.isEmpty { Text(prompt).font(.system(size: size)).foregroundStyle(Ink.tertiary).padding(.horizontal, 11).padding(.vertical, 9).allowsHitTesting(false) } }
            .notchCard(12)
    }
}
struct PrompterView: View {
    @ObservedObject var f: TeleprompterFeature
    @State private var over = false
    @State private var height: CGFloat = 0
    var body: some View {
        TimelineView(.animation(paused: !f.clock.running)) { t in
            GeometryReader { g in
                Text(f.text).font(.system(size: f.size, weight: .semibold)).lineSpacing(f.size * 0.3).multilineTextAlignment(.center).foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true).frame(width: g.size.width)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    .offset(y: 46 - min(f.clock.offset(t.date), max(0, height - 40)))
            }
        }
        .padding(.horizontal, 24).clipped()
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.16), .init(color: .black, location: 0.72), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
        .background(.black, in: UnevenRoundedRectangle(bottomLeadingRadius: 24, bottomTrailingRadius: 24, style: .continuous))
        .overlay(alignment: .bottom) {
            HStack(spacing: 8) {
                GlyphButton("backward.end.fill", "Back to start") { f.jump(-1e9) }
                GlyphButton("minus", "Slower") { f.setSpeed(f.speed - 5) }
                GlyphButton(f.clock.running || (over && f.pauseOnHover) ? "playpause.fill" : "play.fill", "Play or pause", size: 32) { f.buttonToggle() }
                GlyphButton("plus", "Faster") { f.setSpeed(f.speed + 5) }
                GlyphButton("xmark", "Close") { f.hide() }
            }.padding(6).background(Color(white: 0.14), in: .capsule).padding(.bottom, 8).opacity(over || !f.clock.running ? 1 : 0)
        }
        .onHover { over = $0; f.hover($0) }.environment(\.colorScheme, .dark)
    }
}

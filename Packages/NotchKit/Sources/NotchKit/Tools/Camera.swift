import SwiftUI
import AppKit
@preconcurrency import AVFoundation
import QoLCore

@MainActor
final class CameraMirrorFeature: Feature {
    @Setting("camera-mirror.device") var deviceID = ""
    @Setting("camera-mirror.flip") var mirrored = true
    @Setting("camera-mirror.zoom") var zoom = 1.0
    @Setting("camera-mirror.shape") var shape = MirrorShape.rounded
    /// A bright frame around the picture that lights your face in a dark room.
    @Setting("camera-mirror.ringLight") var ringLight = false
    @Setting("camera-mirror.ringWarmth") var ringWarmth = 0.0
    /// Lines in thirds to help centre yourself.
    @Setting("camera-mirror.grid") var grid = false
    /// The Home widget starts the camera as soon as it is shown.
    @Setting("camera-mirror.tileAuto") var tileAuto = false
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
    override var settingsView: AnyView? { AnyView(MirrorSettings(f: self)) }
    /// Colour of the ring light: white, warmer towards 1.
    static func ring(_ warmth: Double) -> Color { let w = warmth.clamped(0...1); return Color(red: 1, green: 1 - 0.12 * w, blue: 1 - 0.35 * w) }
}

enum MirrorShape: String, Codable, CaseIterable, Identifiable {
    case rounded, square, circle
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

private struct MirrorSettings: View {
    @ObservedObject var f: CameraMirrorFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Camera") {
                SettingsRow("Camera") { Picker("Camera", selection: Binding(get: { f.deviceID }, set: { f.select($0) })) { Text("Automatic").tag(""); ForEach(CameraMirrorFeature.cameras, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) } }.fixedSize() }
                SwitchRow("Mirror image", detail: "Off shows what others see.", isOn: $f.mirrored)
                SliderRow("Zoom", value: $f.zoom, in: 1...2.5) { String(format: "%.1f×", $0) }
            }
            SettingsGroup("Appearance") {
                ChoiceRow("Shape on the Mirror tab", MirrorShape.allCases, selection: $f.shape) { $0.title }
                SwitchRow("Ring light", detail: "A bright frame around the picture on the Mirror tab lights your face.", isOn: $f.ringLight)
                if f.ringLight { SliderRow("Warmth", value: $f.ringWarmth, in: 0...1) { $0 < 0.05 ? "White" : "\(Int($0 * 100))%" } }
                SwitchRow("Thirds grid", detail: "Helps to keep your eyes on the upper line.", isOn: $f.grid)
            }
            .springAnimation(value: f.ringLight)
            SettingsGroup("Home widget", footer: "The camera light comes on whenever the camera runs.") {
                SwitchRow("Start the camera without a click", isOn: $f.tileAuto)
            }
        }
    }
}
/// Opening Home must not switch the camera on by itself, so the tile starts with a button.
struct MirrorTile: View {
    @ObservedObject var f: CameraMirrorFeature
    @State private var on = false
    var body: some View {
        Group {
            if on || f.tileAuto { MirrorView(f: f, large: false).padding(-12).onTapGesture { Motion.animate { on = false } }.transition(.opacity) }
            else { Button { Motion.animate { on = true } } label: { VStack(spacing: 8) { Image(systemName: "person.crop.square").font(.system(size: 28)).foregroundStyle(Ink.secondary); Text("Mirror").notchTitle() }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect) }.buttonStyle(PressStyle()).accessibilityLabel("Turn on mirror").transition(.opacity) }
        }
    }
}
struct MirrorView: View {
    @ObservedObject var f: CameraMirrorFeature
    let large: Bool
    var body: some View {
        let ring = large && f.ringLight && f.problem == nil, radius: CGFloat = large ? (f.shape == .square ? 6 : 18) : 0
        ZStack {
            if let p = f.problem { EmptyHint(icon: "video.slash", title: p) } else {
                let preview = CameraPreview(session: f.session, mirrored: f.mirrored, zoom: f.zoom)
                    .overlay { if f.grid { ThirdsGrid() } }
                if large && f.shape == .circle { preview.aspectRatio(1, contentMode: .fit).clipShape(.circle) }
                else { preview.clipShape(.rect(cornerRadius: radius, style: .continuous)) }
            }
        }
        .padding(ring ? 12 : 0)
        .springAnimation(value: f.shape).springAnimation(value: ring)
        .background { if ring { if f.shape == .circle { Circle().fill(CameraMirrorFeature.ring(f.ringWarmth)).aspectRatio(1, contentMode: .fit) } else { RoundedRectangle(cornerRadius: radius + 12, style: .continuous).fill(CameraMirrorFeature.ring(f.ringWarmth)) } } }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomTrailing) { if large { GlyphButton("arrow.left.and.right", f.mirrored ? "Show as others see you" : "Show as a mirror") { f.mirrored.toggle() }.padding(8) } }
        .onAppear { f.appear() }.onDisappear { f.disappear() }.accessibilityLabel("Camera preview")
    }
}
/// Lines at a third of the width and the height.
struct ThirdsGrid: View {
    var body: some View {
        Canvas { g, s in
            var p = Path()
            for i in 1...2 {
                let x = s.width * CGFloat(i) / 3, y = s.height * CGFloat(i) / 3
                p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: s.height))
                p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: s.width, y: y))
            }
            g.stroke(p, with: .color(.white.opacity(0.35)), lineWidth: 0.8)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession; let mirrored: Bool
    var zoom = 1.0
    final class V: NSView {
        let preview: AVCaptureVideoPreviewLayer
        init(_ s: AVCaptureSession) { preview = AVCaptureVideoPreviewLayer(session: s); super.init(frame: .zero); wantsLayer = true; layer?.masksToBounds = true; preview.videoGravity = .resizeAspectFill; layer?.addSublayer(preview) }
        required init?(coder: NSCoder) { nil }
        override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); preview.frame = bounds; CATransaction.commit() }
    }
    func makeNSView(context: Context) -> V { V(session) }
    func updateNSView(_ v: V, context: Context) {
        // Flipping the layer works before the connection exists; the connection's own mirroring would have to wait.
        v.preview.connection?.automaticallyAdjustsVideoMirroring = false
        let z = CGFloat(zoom.clamped(1...3))
        v.preview.setAffineTransform(CGAffineTransform(scaleX: (mirrored ? -1 : 1) * z, y: z))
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
    /// Reset to defaults keeps these. The script.
    override var keysKeptOnReset: Set<String> { ["teleprompter.text"] }
    @Setting("teleprompter.text") var text = ""
    @Setting("teleprompter.speed") var speed = 35.0
    @Setting("teleprompter.size") var size = 26.0
    @Setting("teleprompter.width") var width = 560.0
    @Setting("teleprompter.hidden") var hideFromSharing = true
    @Setting("teleprompter.hover") var pauseOnHover = true
    @Setting("teleprompter.alignment") var alignment = LyricAlignment.center
    @Setting("teleprompter.color") var color = Accent.automatic
    @Setting("teleprompter.height") var height = 210.0
    /// Flipped left to right, for prompters that reflect the screen in glass.
    @Setting("teleprompter.mirror") var mirrorText = false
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
        let h = height.clamped(120...420)
        let p = FloatingPanel(size: CGSize(width: width, height: h), level: .statusBar, keyable: false) { PrompterView(f: self) }
        p.sharingType = hideFromSharing ? .none : .readOnly
        p.setFrameOrigin(CGPoint(x: ScreenInfo(s).centerX - width / 2, y: s.frame.maxY - max(s.safeAreaInsets.top, s.frame.maxY - s.visibleFrame.maxY) - h))
        p.orderFrontRegardless(); panel = p
        NotchFeature.current?.activeController?.send(.close)
    }
    func hide() { panel?.orderOut(nil); panel = nil; showing = false; clock.rewind(); hoverPaused = false }
    /// The scroll clock keeps its own copy of the speed.
    override func settingsDidReset() { clock.set(speed: speed, .now) }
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
        SettingsGroup("Behaviour") {
            SliderRow("Speed", value: Binding(get: { f.speed }, set: f.setSpeed), in: 5...150) { "\(Int($0))" }
            SettingsRow("Pause while the pointer is over it") { Toggle("", isOn: $f.pauseOnHover).toggleStyle(.switch) }
            SettingsRow("Ask macOS to hide it from screen sharing") { Toggle("", isOn: $f.hideFromSharing).toggleStyle(.switch) }
        }
        SettingsGroup("Appearance", footer: "Size changes apply the next time it is shown.") {
            SliderRow("Text size", value: $f.size, in: 16...60) { "\(Int($0)) pt" }
            ChoiceRow("Alignment", LyricAlignment.allCases, selection: $f.alignment) { $0.title }
            AccentRow("Text colour", selection: $f.color, automatic: .white, automaticHelp: "White")
            SliderRow("Width", value: $f.width, in: 320...1000) { "\(Int($0)) pt" }
            SliderRow("Height", value: $f.height, in: 120...420) { "\(Int($0)) pt" }
            SwitchRow("Mirror the text", detail: "For prompters that reflect the screen in glass.", isOn: $f.mirrorText)
        }
    }
}
struct PrompterEditor: View {
    @ObservedObject var f: TeleprompterFeature
    var body: some View {
        VStack(spacing: 10) {
            NotchTextEditor(text: $f.text, prompt: "Paste or type your script here")
            HStack(spacing: 8) {
                let words = f.text.split(whereSeparator: \.isWhitespace).count
                Text("\(words) words").notchCaption().counting(words)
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
    var design: Font.Design = .default
    var body: some View {
        TextEditor(text: $text).font(.system(size: size, design: design)).scrollContentBackground(.hidden).scrollIndicators(.never).padding(.horizontal, 6).padding(.vertical, 9)
            .overlay(alignment: .topLeading) { if text.isEmpty { Text(prompt).font(.system(size: size, design: design)).foregroundStyle(Ink.tertiary).padding(.horizontal, 11).padding(.vertical, 9).allowsHitTesting(false) } }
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
                Text(f.text).font(.system(size: f.size, weight: .semibold)).lineSpacing(f.size * 0.3).multilineTextAlignment(f.alignment.text).foregroundStyle(f.color.color(.white))
                    .fixedSize(horizontal: false, vertical: true).frame(width: g.size.width, alignment: f.alignment.frame)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    .offset(y: 46 - min(f.clock.offset(t.date), max(0, height - 40)))
            }
        }
        .scaleEffect(x: f.mirrorText ? -1 : 1, y: 1)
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
            }.padding(6).notchGlass(Capsule()).glassGroup(spacing: 4).padding(.bottom, 8)
            .opacity(over || !f.clock.running ? 1 : 0).offset(y: over || !f.clock.running || Motion.reduced ? 0 : 8)
            .springAnimation(value: over || !f.clock.running)
        }
        .onHover { over = $0; f.hover($0) }.environment(\.colorScheme, .dark)
    }
}

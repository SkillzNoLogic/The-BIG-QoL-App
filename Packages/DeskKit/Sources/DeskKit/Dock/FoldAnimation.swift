import AppKit
import SwiftUI
import IOKit.hid
import ImageIO
import QoLCore

/// The hinge sensor of recent MacBooks: a HID feature report with the angle in degrees.
final class LidSensor: @unchecked Sendable {
    private let manager: IOHIDManager, device: IOHIDDevice
    init?() {
        manager = IOHIDManagerCreate(nil, 0)
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x05AC, kIOHIDProductIDKey: 0x8104, kIOHIDPrimaryUsagePageKey: 0x20, kIOHIDPrimaryUsageKey: 0x8A] as CFDictionary)
        guard let d = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.first, IOHIDDeviceOpen(d, 0) == kIOReturnSuccess else { return nil }
        device = d
        guard read() != nil else { return nil } // deinit closes it
    }
    deinit { IOHIDDeviceClose(device, 0) }
    func read() -> Int? {
        var b = [UInt8](repeating: 0, count: 8), n = b.count
        guard IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 1, &b, &n) == kIOReturnSuccess else { return nil }
        return Self.decode(Array(b.prefix(n)))
    }
    static func decode(_ b: [UInt8]) -> Int? {
        guard b.count >= 3, b[0] == 1 else { return nil }
        let a = Int(b[1]) | Int(b[2]) << 8
        return (0...360).contains(a) ? a : nil
    }
}

enum FoldMath {
    /// 0 = flat, 1 = folded shut. Starts once the lid is clearly on its way down.
    static func progress(angle: Int, start: Int = 70, end: Int = 15) -> Double { min(max(Double(start - angle) / Double(start - end), 0), 1) }
}

@MainActor final class FoldState: ObservableObject { @Published var progress = 0.0 }

enum FoldCurve: String, CaseIterable, Codable, Identifiable {
    case easeInOut, linear, easeOut, spring
    var id: String { rawValue }
    var title: String { switch self { case .easeInOut: "Smooth"; case .linear: "Linear"; case .easeOut: "Quick start"; case .spring: "Springy" } }
    func animation(_ d: Double) -> Animation {
        switch self {
        case .easeInOut: .easeInOut(duration: d); case .linear: .linear(duration: d); case .easeOut: .easeOut(duration: d)
        case .spring: .spring(duration: d, bounce: 0.3)
        }
    }
}

enum FoldDisplays: String, CaseIterable, Codable, Identifiable {
    case all, builtIn, pointer
    var id: String { rawValue }
    var title: String { switch self { case .all: "Every display"; case .builtIn: "Built-in display only"; case .pointer: "Display under the pointer" } }
    @MainActor var screens: [NSScreen] {
        switch self {
        case .all: NSScreen.screens
        case .builtIn: NSScreen.screens.filter { CGDisplayIsBuiltin($0.displayID) != 0 }.nilIfEmpty ?? NSScreen.screens
        case .pointer: NSScreen.underMouse.map { [$0] } ?? NSScreen.screens
        }
    }
}

extension Array { var nilIfEmpty: Self? { isEmpty ? nil : self } }

struct FoldView: View {
    @ObservedObject var s: FoldState
    let image: CGImage?
    var base = RGBA(0, 0, 0)
    var shading = 1.0
    var body: some View {
        GeometryReader { g in
            let h = g.size.height / 2
            ZStack(alignment: .top) {
                base.color
                half(g.size, top: true).frame(width: g.size.width, height: h, alignment: .top).clipped()
                    .overlay(Color.black.opacity(s.progress * 0.75 * shading))
                    .rotation3DEffect(.degrees(-88 * s.progress), axis: (x: 1, y: 0, z: 0), anchor: .bottom, perspective: 0.5)
                half(g.size, top: false).frame(width: g.size.width, height: h, alignment: .bottom).clipped()
                    .overlay(Color.black.opacity(s.progress * 0.35 * shading))
                    .overlay(alignment: .top) { LinearGradient(colors: [.black.opacity(0.6 * s.progress * shading), .clear], startPoint: .top, endPoint: .bottom).frame(height: 60) }
                    .offset(y: h)
            }
        }.ignoresSafeArea()
    }
    @ViewBuilder private func half(_ size: CGSize, top: Bool) -> some View {
        if let image { Image(decorative: image, scale: 1).resizable().frame(width: size.width, height: size.height) }
        else { LinearGradient(colors: [Color(white: 0.28), Color(white: 0.12)], startPoint: .top, endPoint: .bottom).frame(width: size.width, height: size.height) }
    }
}

final class FoldAnimationFeature: Feature {
    @Setting("fold-animation.wake") var onWake = true
    @Setting("fold-animation.lid") var followLid = false
    @Setting("fold-animation.duration") var duration = 0.7
    @Setting("fold-animation.curve") var curve = FoldCurve.easeInOut
    @Setting("fold-animation.displays") var displays = FoldDisplays.all
    @Setting("fold-animation.wallpaper") var useWallpaper = true
    @Setting("fold-animation.base") var baseColor = RGBA(0, 0, 0)
    @Setting("fold-animation.shading") var shading = 1.0
    @Setting("fold-animation.lidStart") var lidStart = 70.0
    @Setting("fold-animation.lidEnd") var lidEnd = 15.0
    @Setting("fold-animation.reduceMotion") var respectReduceMotion = true
    @Published private(set) var angle: Int?
    @Published private(set) var hasSensor = false
    private var sensor: LidSensor?
    private let queue = DispatchQueue(label: "qol.desk.lid", qos: .utility)
    private var pictures: [CGDirectDisplayID: CGImage] = [:]
    private var panels: [FloatingPanel] = [], shade = FoldState()
    private var observers = Observers(), timer: Timer?, viewers = 0, followed = false, run = 0, reading = false

    init() {
        super.init(FeatureInfo(
            id: "fold-animation", title: "Fold Animation",
            summary: "The picture folds along the middle like a laptop when displays turn off and unfolds when they wake. Also shows the lid angle.",
            icon: "laptopcomputer", category: .system, keywords: ["duo", "fold", "lid angle", "hinge", "fun"],
            limitations: "Nothing can be drawn once macOS has turned the displays off, so the fold plays with the “Fold and Turn Displays Off” command or while you lower the lid, and the unfold after waking (a locked screen hides it). It shows your wallpaper, not your windows. The lid angle needs a MacBook with the hinge sensor (most since 2019); it was found through the undocumented sensor report."))
    }
    override func start() throws {
        queue.async { [weak self] in
            let s = LidSensor()
            DispatchQueue.main.async { [weak self] in
                guard let self, isRunning else { return }
                sensor = s; hasSensor = s != nil; updateTimer()
            }
        }
        loadPictures()
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.loadPictures() }
        observers.workspace(NSWorkspace.screensDidWakeNotification) { [weak self] _ in if let self, onWake { unfold() } }
    }
    override func stop() { observers.removeAll(); timer?.invalidate(); timer = nil; sensor = nil; hasSensor = false; angle = nil; followed = false; close(); pictures = [:] }

    /// The sensor is read only while somebody looks at the number or the lid is being followed.
    func watch(_ on: Bool) { viewers = max(0, viewers + (on ? 1 : -1)); updateTimer() }
    func updateTimer() {
        let want = sensor != nil && (viewers > 0 || followLid)
        if want, timer == nil { timer = every(0.1) { [weak self] in self?.poll() } }
        else if !want { timer?.invalidate(); timer = nil; if followed { followed = false; close() } }
    }
    private func poll() {
        guard let s = sensor, !reading else { return }
        reading = true
        background(queue, { s.read() }) { [weak self] a in
            guard let self else { return }
            reading = false
            guard timer != nil else { return }
            if angle != a { angle = a }
            guard followLid, let a, let built = NSScreen.screens.first(where: { CGDisplayIsBuiltin($0.displayID) != 0 }) else { return }
            let p = FoldMath.progress(angle: a, start: Int(lidStart), end: min(Int(lidEnd), Int(lidStart) - 5))
            if p > 0, !followed, panels.isEmpty { followed = true; shade = FoldState(); show([built]) }
            if followed { if p == 0 { followed = false; close() } else { shade.progress = p } }
        }
    }

    private func show(_ screens: [NSScreen]) {
        for s in screens {
            let image = useWallpaper ? pictures[s.displayID] : nil, base = baseColor, shading = shading
            let p = FloatingPanel(size: s.frame.size, level: .screenSaver, clickThrough: true) { FoldView(s: self.shade, image: image, base: base, shading: shading) }
            p.setFrame(s.frame, display: true); p.orderFrontRegardless(); panels.append(p)
        }
    }
    /// The wallpaper, read ahead of time. Not a screenshot: that would show windows on the lock screen.
    private func loadPictures() {
        guard !Settings.isTesting else { return }
        let home = NSHomeDirectory(), guarded = ["Desktop", "Documents", "Downloads"].map { "\(home)/\($0)/" }
        let urls = NSScreen.screens.compactMap { s in NSWorkspace.shared.desktopImageURL(for: s).map { (s.displayID, $0) } }
            .filter { u in !guarded.contains { u.1.path.hasPrefix($0) } } // would make macOS ask for folder access
        background(.global(qos: .utility), { () -> [CGDirectDisplayID: CGImage] in
            var out: [CGDirectDisplayID: CGImage] = [:]
            for (id, u) in urls {
                guard let src = CGImageSourceCreateWithURL(u as CFURL, nil) else { continue }
                out[id] = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2200, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
            }
            return out
        }) { [weak self] p in if self?.isRunning == true { self?.pictures = p } }
    }
    private func close() { run += 1; panels.forEach { $0.orderOut(nil) }; panels = [] }

    private func animate(from: Double, to: Double, then: @escaping @MainActor () -> Void) {
        close(); followed = false
        guard !(respectReduceMotion && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) else { then(); return }
        shade = FoldState(); shade.progress = from
        show(displays.screens)
        let n = run, d = duration, curve = curve
        after(0.05) { [weak self] in
            guard let self, n == run else { return }
            withAnimation(curve.animation(d)) { self.shade.progress = to }
            after(d + 0.1) { [weak self] in if let self, n == run { then() } }
        }
    }
    func unfold() { animate(from: 1, to: 0) { [weak self] in self?.close() } }
    func fold(then: @escaping @MainActor () -> Void) {
        animate(from: 0, to: 1) { [weak self] in then(); after(0.4) { self?.close() } }
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "fold-animation.display-off", title: "Fold and Turn Displays Off", subtitle: "Fun", icon: "laptopcomputer") { [weak self] in self?.fold { PowerActions.displayOff() } },
         QoLCommand(id: "fold-animation.minimize", title: "Fold and Minimize All", subtitle: "Fun", icon: "rectangle.compress.vertical") { [weak self] in
             guard Permissions.shared.isGranted(.accessibility) else { Toast.show("Minimizing needs Accessibility access", icon: "hand.raised"); return }
             self?.fold { WindowTidyFeature.minimize(keepFocused: false) }
         },
         QoLCommand(id: "fold-animation.preview", title: "Play Fold Animation", subtitle: "Fun", icon: "play") { [weak self] in self?.fold { self?.unfold() } }]
    }
    override var notchWidgets: [NotchWidget] {
        guard hasSensor else { return [] }
        return [NotchWidget(id: "fold-animation.angle", title: "Lid Angle", icon: "angle", size: .small) { [unowned self] in LidAngleView(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(FoldSettings(f: self).deskSettings()) }
}

struct LidAngleView: View {
    @ObservedObject var f: FoldAnimationFeature
    var body: some View {
        VStack(spacing: 4) {
            Canvas { c, s in
                let o = CGPoint(x: s.width / 2, y: s.height - 6), r = min(s.width / 2, s.height) - 8
                var base = Path(); base.move(to: o); base.addLine(to: CGPoint(x: o.x - r, y: o.y))
                let a = Double(f.angle ?? 0) * .pi / 180
                var lid = Path(); lid.move(to: o); lid.addLine(to: CGPoint(x: o.x - r * cos(a), y: o.y - r * sin(a)))
                var arc = Path(); arc.addArc(center: o, radius: r * 0.42, startAngle: .degrees(180), endAngle: .degrees(180 - Double(f.angle ?? 0)), clockwise: true)
                c.stroke(arc, with: .color(.accentColor.opacity(0.35)), style: .init(lineWidth: 2, lineCap: .round))
                c.stroke(base, with: .color(.secondary.opacity(0.6)), style: .init(lineWidth: 5, lineCap: .round))
                c.stroke(lid, with: .color(.accentColor), style: .init(lineWidth: 5, lineCap: .round))
            }.frame(height: 60)
            Text(f.angle.map { "\($0)°" } ?? "–").font(.title3.weight(.semibold)).monospacedDigit().numericTransition()
                .springAnimation(value: f.angle, Motion.snappy)
        }
        .onAppear { f.watch(true) }.onDisappear { f.watch(false) }
        .accessibilityElement(children: .ignore).accessibilityLabel("Lid angle \(f.angle.map { "\($0) degrees" } ?? "unknown")")
    }
}

struct FoldSettings: View {
    @ObservedObject var f: FoldAnimationFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Animation") {
                SettingsRow("Unfold when displays wake") { Toggle("Unfold when displays wake", isOn: $f.onWake).toggleStyle(.switch) }
                SettingsRow("Follow the lid", detail: f.hasSensor ? "Folds the built-in display's picture as you lower the lid." : "This Mac has no readable lid sensor.") {
                    Toggle("Follow the lid", isOn: $f.followLid).toggleStyle(.switch).onChange(of: f.followLid) { f.updateTimer() }
                }.disabled(!f.hasSensor)
                DetailSlider("Duration", value: $f.duration, in: 0.3...2) { String(format: "%.1f s", $0) }
                TabsRow("Motion", value: $f.curve, options: FoldCurve.allCases, label: \.title)
                ChoiceRow("Displays", value: $f.displays, options: FoldDisplays.allCases, label: \.title)
                ToggleRow("Skip when Reduce Motion is on", isOn: $f.respectReduceMotion)
                Button("Play", systemImage: "play.fill") { f.fold { f.unfold() } }.disabled(!f.isRunning).labelStyle(.titleAndIcon).glassButtonStyle(prominent: true)
            }
            SettingsGroup("Appearance") {
                ToggleRow("Show the wallpaper", detail: "Off folds a plain grey picture.", isOn: $f.useWallpaper)
                ColorRow("Background", value: $f.baseColor, allowsAccent: false, supportsOpacity: false)
                DetailSlider("Shading", value: $f.shading, in: 0...1.3) { "\(Int($0 * 100))%" }
            }
            if f.hasSensor {
                SettingsGroup("Following the lid", footer: "The fold starts at the first angle and is complete at the second.") {
                    LidAngleView(f: f).frame(maxWidth: .infinity)
                    DetailSlider("Start folding at", value: $f.lidStart, in: 30...120) { "\(Int($0))°" }
                    DetailSlider("Fully folded at", value: $f.lidEnd, in: 0...60) { "\(Int($0))°" }
                }
                .transition(.opacity)
            } else {
                StatusStrip(f.isRunning ? "This Mac has no readable lid sensor." : "Turn this on to read the lid angle.", symbol: "laptopcomputer.trianglebadge.exclamationmark")
            }
        }
        .springAnimation(value: f.hasSensor)
    }
}

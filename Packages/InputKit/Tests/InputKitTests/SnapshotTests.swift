import XCTest
import SwiftUI
@testable import QoLCore
@testable import InputKit

/// Renders views to PNG when QOL_SNAPSHOTS names a folder. Nothing appears on screen.
/// Offscreen rendering cannot capture real Liquid Glass, so every snapshot draws QoLCore's macOS 15 fallback.
@MainActor final class SnapshotTests: XCTestCase {
    nonisolated override func setUp() { super.setUp(); GlassStyle.forceFallback = true }
    nonisolated override func tearDown() { GlassStyle.forceFallback = false; super.tearDown() }
    func shot(_ v: some View, _ name: String, _ size: CGSize?, dark: Bool, to dir: String) {
        let h = NSHostingView(rootView: AnyView(v.frame(width: size?.width ?? 620).environment(\.colorScheme, dark ? .dark : .light).background(dark ? Color(white: 0.13) : Color(white: 0.96))))
        h.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); h.frame = CGRect(origin: .zero, size: size ?? CGSize(width: 620, height: max(h.fittingSize.height, 40)))
        let w = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: true); w.appearance = h.appearance; w.contentView = h; h.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        guard let r = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return XCTFail(name) }
        h.cacheDisplay(in: h.bounds, to: r); try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name)-\(dark ? "dark" : "light").png"))
    }
    func testRender() throws {
        guard let dir = ProcessInfo.processInfo.environment["QOL_SNAPSHOTS"] else { throw XCTSkip("QOL_SNAPSHOTS not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let all = InputKit.features()
        if let g = all.compactMap({ $0 as? Gestures }).first { g.addRule(); g.addRule(); g.rules[0].action = .url("example.com"); g.rules[1].action = .shortcut(Hotkey(126, .control)) }
        if let a = all.compactMap({ $0 as? AppHotkeys }).first { a.items = [.init(hotkey: Hotkey(3, [.control, .option]), action: .app("/System/Applications/Notes.app")), .init(hotkey: nil, action: .none)] }
        if let c = all.compactMap({ $0 as? ColorPickerTool }).first { c.history = [.init(r: 1, g: 0.4, b: 0.1), .init(r: 0.1, g: 0.5, b: 0.9), .init(r: 0.95, g: 0.95, b: 0.95)] }
        for dark in [false, true] {
            for f in all { if let v = f.settingsView { shot(VStack(alignment: .leading, spacing: 16) { v }.padding(16), f.id, nil, dark: dark, to: dir) } }
            let vol = AppVolume(); vol.levels = ["com.apple.Music": AppLevel(volume: 0.6), "com.apple.Safari": AppLevel(volume: 1.3, muted: false, outputUID: "gone"), "com.apple.FaceTime": AppLevel(volume: 1, muted: true)]
            let apps = [AudioApp(id: "com.apple.Music", name: "Music", processes: [1], isPlaying: true), AudioApp(id: "com.apple.Safari", name: "Safari", processes: [2], isPlaying: true), AudioApp(id: "com.apple.FaceTime", name: "FaceTime", processes: [3], isPlaying: false)]
            shot(MixerView(f: vol, audio: .shared, system: .shared, sample: apps).padding(16), "w-mixer", CGSize(width: 620, height: 220), dark: dark, to: dir)
            let sw = AudioSwitcher(); FeatureRegistryHarness.start(sw); if let d = AudioSystem.shared.outputs.first { sw.outputPriority = [d.uid, "missing"] }
            shot(VStack(alignment: .leading, spacing: 16) { sw.settingsView! }.padding(16), "audio-switcher-on", nil, dark: dark, to: dir); shot(sw.notchWidgets[0].view().padding(10), "w-devices", CGSize(width: 310, height: 120), dark: dark, to: dir); sw.stop(); sw.outputPriority = []
            shot(ColorTile(f: all.compactMap { $0 as? ColorPickerTool }[0]).padding(10), "w-colors", CGSize(width: 150, height: 120), dark: dark, to: dir)
            let img = NSImage(size: CGSize(width: 800, height: 500), flipped: false) { r in NSGradient(starting: .systemTeal, ending: .systemIndigo)!.draw(in: r, angle: 30); NSAttributedString(string: "secret 1234-5678", attributes: [.font: NSFont.systemFont(ofSize: 50), .foregroundColor: NSColor.white]).draw(at: CGPoint(x: 80, y: 90)); return true }.cgImage(forProposedRect: nil, context: nil, hints: nil)!
            let s = Shot(image: img, scale: 2), m = AnnotationModel(s); m.add(m.make(CGPoint(x: 700, y: 900), CGPoint(x: 1100, y: 600))); m.tool = .box; m.add(m.make(CGPoint(x: 100, y: 600), CGPoint(x: 600, y: 900))); m.tool = .text; m.add(m.make(CGPoint(x: 120, y: 560), .zero, text: "Look here")); m.tool = .pixelate; m.add(m.make(CGPoint(x: 340, y: 170), CGPoint(x: 1000, y: 320))); m.tool = .highlight; m.color = .init(r: 1, g: 1, b: 0); m.add(m.make(CGPoint(x: 1150, y: 300), CGPoint(x: 1500, y: 400)))
            shot(AnnotationEditor(model: m) { _, _ in }, "annotate", CGSize(width: 800, height: 540), dark: dark, to: dir)
            let e = AnnotationModel(s); e.tool = .step; e.add(e.make(CGPoint(x: 300, y: 700), .zero)); e.add(e.make(CGPoint(x: 900, y: 400), .zero)); e.tool = .ellipse; e.add(e.make(CGPoint(x: 1200, y: 500), CGPoint(x: 1500, y: 800)))
            e.tool = .redact; e.color = .init(r: 0, g: 0, b: 0); e.add(e.make(CGPoint(x: 150, y: 170), CGPoint(x: 1050, y: 300)))
            e.change { $0.background = ShotBackground(enabled: true); $0.watermark = ShotWatermark(enabled: true, text: "The BIG QoL App") }
            shot(AnnotationEditor(model: e) { _, _ in }, "annotate-styled", CGSize(width: 900, height: 600), dark: dark, to: dir)
            shot(ShotStyleView(model: e).padding(14), "annotate-style", CGSize(width: 330, height: 470), dark: dark, to: dir)
            shot(CapturePickerBar(state: CapturePickerState(kind: .record, target: .window, available: Set(CaptureKind.allCases).subtracting([.colour]))) {}, "picker", CapturePickerBar.size, dark: dark, to: dir)
            shot(PreviewCard(item: ShotItem(s), copy: {}, save: {}, annotate: {}, pin: {}, close: {}, hover: { _ in }), "preview", CGSize(width: 250, height: 196), dark: dark, to: dir)
            let cl = CleaningMode(); FeatureRegistryHarness.start(cl); cl.begin(); shot(CleaningOverlay(f: cl), "cleaning", CGSize(width: 900, height: 560), dark: dark, to: dir); cl.stop()
            let ko = KeyOverlay(); ko.isSecure = { false }; for (k, fl) in [(0, CGEventFlags.maskCommand), (49, []), (36, []), (36, [])] { let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(k), keyDown: true)!; e.flags = fl; ko.handle(e) }; shot(KeyOverlayStrip(f: ko), "keys", CGSize(width: 600, height: 90), dark: dark, to: dir)
            shot(RecordingBar(f: ScreenRecorder()), "recbar", CGSize(width: 190, height: 44), dark: dark, to: dir)
            shot(RecordingResult(f: ScreenRecorder(), url: URL(fileURLWithPath: "/tmp/Recording.mp4")) {}, "recresult", CGSize(width: 420, height: 96), dark: dark, to: dir)
            shot(VStack(spacing: 12) { OverlayPill(text: "Drag to capture an area  ·  Esc: cancel", icon: "rectangle.dashed"); OverlayPill(text: "1280 × 720") }.frame(maxWidth: .infinity, maxHeight: .infinity), "hud", CGSize(width: 420, height: 110), dark: dark, to: dir)
            shot(MicMutedIndicator(dot: 34) {}, "mic-indicator", CGSize(width: 40, height: 40), dark: dark, to: dir)
            FeatureRegistry.shared.register(all.filter { $0.id != "x" && FeatureRegistry.shared.feature($0.id) == nil }); all.filter { ["screenshot-tool", "ocr-grab", "screen-recorder", "color-picker"].contains($0.id) }.forEach { $0.state = .running }
            shot(CaptureTile().padding(10), "w-capture", CGSize(width: 310, height: 120), dark: dark, to: dir)
        }
    }
    func testRecordingEditor() async throws {
        guard let dir = ProcessInfo.processInfo.environment["QOL_SNAPSHOTS"] else { throw XCTSkip("QOL_SNAPSHOTS not set") }
        let u = ImageFile.tempFolder().appendingPathComponent("Recording.mp4"); try await RecordingEditTests.part(u, seconds: 6)
        try ClickLog.write([.init(time: 1, x: 0.8, y: 0.5), .init(time: 1.8, x: 0.3, y: 0.4), .init(time: 4.5, x: 0.5, y: 0.5)], to: u)
        let m = RecordingEditModel(url: u, quality: .hd1080, hevc: true, gifFPS: 12, gifWidth: 800); await m.load()
        m.plan.timeline.start = 0.4; m.plan.timeline.end = 5.6; m.plan.timeline.cut(TimeSpan(2.5, 3.2)); m.selection = TimeSpan(3.8, 4.4); m.addBlur(CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.2)); m.seek(1.2)
        for dark in [false, true] { shot(RecordingEditorView(m: m), "recording-editor", CGSize(width: 980, height: 620), dark: dark, to: dir) }
        m.close()
    }
}

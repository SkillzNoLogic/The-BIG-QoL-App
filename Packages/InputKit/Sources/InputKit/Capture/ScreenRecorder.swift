import SwiftUI
import AVFoundation
import ScreenCaptureKit
import QoLCore

final class ScreenRecorder: Feature {
    enum Phase: Equatable { case idle, starting, recording, paused, finishing }
    @Setting("screen-recorder.folder") var folder = NSHomeDirectory() + "/Movies/Recordings"
    @Setting("screen-recorder.fps") var fps = 60
    @Setting("screen-recorder.hevc") var hevc = true
    @Setting("screen-recorder.audio") var systemAudio = true
    @Setting("screen-recorder.mic") var microphone = false
    @Setting("screen-recorder.cursor") var cursor = true
    @Setting("screen-recorder.gif-fps") var gifFPS = 12
    @Setting("screen-recorder.gif-width") var gifWidth = 800
    @Setting("screen-recorder.export-quality") var exportQuality = EditExport.Quality.original
    @Setting("screen-recorder.track-clicks") var trackClicks = true
    /// Seconds of countdown before recording starts.
    @Setting("screen-recorder.countdown") var countdown = 0
    @Setting("screen-recorder.show-bar") var showBar = true
    @Setting("screen-recorder.bar-spot") var barSpot = ScreenSpot.bottom
    /// Circles around clicks, drawn by macOS into the video.
    @Setting("screen-recorder.show-clicks") var showClicks = false
    /// Stops by itself after this many minutes; 0 never.
    @Setting("screen-recorder.max-minutes") var maxMinutes = 0
    @Setting("screen-recorder.prefix") var prefix = "Recording"
    enum After: String, Codable, CaseIterable {
        case panel, nothing, play, reveal, edit
        var title: String { switch self { case .panel: "Show the options"; case .nothing: "Nothing"; case .play: "Play it"; case .reveal: "Show in Finder"; case .edit: "Open the editor" } }
    }
    @Setting("screen-recorder.after") var after = After.panel
    @Setting("screen-recorder.sound") var sound = FeedbackSound.none
    @Published private(set) var phase = Phase.idle
    @Published private(set) var elapsed = 0.0
    @Published private(set) var lastFile: URL?
    @Published private(set) var exportingGIF = false
    private var session: RecordingSession?
    private var timer: Timer?
    private var bar: FloatingPanel?, result: FloatingPanel?
    private var gif: Task<Void, Never>?
    private var queue: Task<Void, Never>?
    private var tracker: ClickTracker?
    private var editors: [(window: NSWindow, model: RecordingEditModel, delegate: EditorWindowDelegate)] = []
    /// Pause, resume and stop run strictly one after another.
    private func enqueue(_ f: @escaping @MainActor () async -> Void) { let before = queue; queue = Task { await before?.value; await f() } }

    init() {
        super.init(FeatureInfo(id: "screen-recorder", title: "Screen Recorder", summary: "Record a screen, window or area to MP4, with sound and GIF export.",
            icon: "record.circle", category: .capture, maturity: .beta, permissions: [.screenRecording], keywords: ["video", "gif", "mp4", "screencast", "microphone", "trim", "zoom", "edit"],
            limitations: "Protected video appears black. The system sound and the microphone are saved as two separate audio tracks; some players play only the first. Automatic zoom uses the clicks noticed while recording (the left button, checked 60 times a second), so it works for recordings made here."))
    }
    override var requiredPermissions: [Permission] { [.screenRecording] + (microphone ? [.microphone] : []) }
    override func stop() {
        gif?.cancel(); gif = nil; result?.orderOut(nil); result = nil
        editors.forEach { $0.window.close() }; editors = []
        if phase == .recording || phase == .paused { enqueue { await self.finish() } } // the recording is saved, not lost
        else if phase != .finishing { cleanup() }
    }
    override func finishBeforeQuit() async {
        while phase != .idle { try? await Task.sleep(for: .milliseconds(100)) }
    }
    private func cleanup() { tracker?.stop(); tracker = nil; timer?.invalidate(); timer = nil; bar?.orderOut(nil); bar = nil; session = nil; phase = .idle; elapsed = 0 }

    override var commands: [QoLCommand] {
        if phase == .recording || phase == .paused {
            return [QoLCommand(id: "screen-recorder.toggle", title: "Stop Recording", icon: "stop.circle") { [weak self] in self?.stopRecording() },
                    QoLCommand(id: "screen-recorder.pause", title: phase == .paused ? "Resume Recording" : "Pause Recording", icon: phase == .paused ? "play.circle" : "pause.circle") { [weak self] in self?.togglePause() }]
        }
        return [QoLCommand(id: "screen-recorder.toggle", title: "Record Screen", icon: "record.circle", keywords: ["video"]) { [weak self] in self?.begin(.screen) },
                QoLCommand(id: "screen-recorder.area", title: "Record Area", icon: "rectangle.dashed.badge.record", keywords: ["video"]) { [weak self] in self?.begin(.area) },
                QoLCommand(id: "screen-recorder.window", title: "Record Window", icon: "macwindow.badge.plus", keywords: ["video"]) { [weak self] in self?.begin(.window) },
                QoLCommand(id: "screen-recorder.edit", title: "Edit Recording…", icon: "film", keywords: ["video", "trim", "cut", "zoom", "gif"]) { [weak self] in self?.editRecording() }]
    }
    enum Target: String, Codable, CaseIterable {
        case screen, area, window
        var title: String { switch self { case .screen: "Screen"; case .area: "Area"; case .window: "Window" } }
    }
    /// `choice` is a selection already made (by the capture picker).
    func begin(_ t: Target, choice: Selector.Choice? = nil) {
        guard isRunning, phase == .idle, !Settings.isTesting else { return }
        if microphone, !Permissions.shared.isGranted(.microphone) { Permissions.shared.request(.microphone); Toast.show("Allow the microphone, then start again", icon: "mic"); return }
        phase = .starting
        Task {
            do { try await start(t, choice: choice) }
            catch is CancellationError { cleanup() }
            catch { cleanup(); Toast.show("Recording failed: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
        }
    }
    private func start(_ t: Target, choice: Selector.Choice?) async throws {
        _ = try ShotFolder.ensure(folder) // find out now, not after an hour of recording
        var screen = NSScreen.underMouse, area: CGRect?, window: CGWindowID?
        var picked = choice
        if picked == nil, t != .screen { picked = await Selector.pick(t == .area ? .area : .window, allowsSwitch: false, hint: t == .area ? "Drag to choose what to record" : "Click a window to record") }
        switch picked {
        case .area(let r, let s): area = r; screen = s
        case .window(let id): window = id
        case .screen(let s): screen = s
        case .point: throw CancellationError()
        case nil: if t != .screen { throw CancellationError() }
        }
        guard isRunning else { throw CancellationError() }
        guard let s = screen else { throw FeatureError("No display is connected.") }
        for n in stride(from: min(max(countdown, 0), 10), to: 0, by: -1) {
            Toast.show("Recording in \(n)…", icon: "record.circle"); try await Task.sleep(for: .seconds(1))
            guard isRunning else { throw CancellationError() }
        }
        if countdown > 0 { try await Task.sleep(for: .seconds(1.2)) } // the countdown message must not be in the video
        showBar(on: s)
        let mine = CGWindowID(bar?.windowNumber ?? 0)
        let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let o = RecordingOptions(fps: fps, hevc: hevc, systemAudio: systemAudio, microphone: microphone, cursor: cursor, clicks: showClicks)
        let new: RecordingSession
        if let window {
            guard let w = c.windows.first(where: { $0.windowID == window }) else { throw FeatureError("The window has closed.") }
            let f = SCContentFilter(desktopIndependentWindow: w)
            new = try RecordingSession(filter: f, source: nil, points: f.contentRect.size, scale: CGFloat(f.pointPixelScale), options: o)
        } else {
            guard let d = c.displays.first(where: { $0.displayID == s.displayID }) else { throw FeatureError("The display is no longer available.") }
            let r = area.map { ShotMath.sourceRect($0, screen: s.frame, scale: s.backingScaleFactor) }
            new = try RecordingSession(filter: SCContentFilter(display: d, excludingWindows: c.windows.filter { $0.windowID == mine }), source: r, points: r?.size ?? s.frame.size, scale: s.backingScaleFactor, options: o)
        }
        new.onFailure = { [weak self] e in
            guard let self, self.phase == .recording || self.phase == .paused else { return }
            Toast.show("Recording stopped: \(e.localizedDescription)", icon: "exclamationmark.triangle"); self.enqueue { await self.finish() }
        }
        session = new
        try await new.start()
        guard isRunning else { await finish(); return }
        phase = .recording
        Feedback.play(sound)
        if trackClicks {
            let t = ClickTracker(), region = area ?? (window == nil ? s.frame : nil)
            t.region = { region ?? window.flatMap(Self.frame(of:)) }
            t.clock = { [weak self] in guard let s = self?.session, !s.isPaused else { return nil }; return s.elapsed }
            t.start(); tracker = t
        }
        let limit = Self.limit(minutes: maxMinutes)
        let tick = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated {
            guard let self, let s = self.session else { return }
            self.elapsed = s.elapsed
            if let limit, s.elapsed >= limit, self.phase == .recording { Toast.show("Recording stopped after \(self.maxMinutes) min", icon: "stop.circle"); self.stopRecording() }
        } }
        RunLoop.main.add(tick, forMode: .common); timer = tick
    }
    /// Seconds after which a recording stops, or nil.
    static func limit(minutes: Int) -> Double? { minutes > 0 ? Double(minutes) * 60 : nil }
    func togglePause() {
        enqueue { [self] in
            guard let s = session, phase == .recording || phase == .paused else { return }
            let pausing = phase == .recording; phase = pausing ? .paused : .recording
            do { pausing ? try await s.pause() : try await s.resume() }
            catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); await finish() }
        }
    }
    func stopRecording() { enqueue { await self.finish() } }
    private func finish() async {
        guard let s = session, phase != .finishing else { return }
        phase = .finishing; timer?.invalidate(); timer = nil
        let clicks = tracker?.clicks ?? []; tracker?.stop()
        await s.stop()
        do {
            let u = try await s.export(to: try ShotFolder.ensure(folder), prefix: prefix)
            if !clicks.isEmpty {
                do { try await Task.detached { try ClickLog.write(clicks, to: u) }.value }
                catch { Toast.show("Automatic zoom will not be available: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
            }
            lastFile = u; cleanup(); Feedback.play(sound)
            if isRunning {
                switch after {
                case .panel: showResult(u)
                case .nothing: Toast.show("Recording saved", icon: "checkmark.circle")
                case .play: NSWorkspace.shared.open(u)
                case .reveal: NSWorkspace.shared.activateFileViewerSelecting([u])
                case .edit: edit(u)
                }
            }
        } catch { cleanup(); Toast.show("Not saved: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
    }
    func exportGIF(_ u: URL) {
        guard !exportingGIF else { return }
        exportingGIF = true
        let fps = Double(gifFPS), w = CGFloat(gifWidth)
        gif = Task {
            let out = FinderFiles.uniqueURL(in: u.deletingLastPathComponent(), base: u.deletingPathExtension().lastPathComponent, ext: "gif") { FileManager.default.fileExists(atPath: $0.path) }
            do { try await GIFExporter.export(u, to: out, fps: fps, maxWidth: w); NSWorkspace.shared.activateFileViewerSelecting([out]) }
            catch is CancellationError {} catch { Toast.show("GIF failed: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
            exportingGIF = false
        }
    }
    /// Global Cocoa frame of a window, for placing clicks while it is recorded.
    private static func frame(of id: CGWindowID) -> CGRect? {
        guard let d = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first, let b = d[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b) else { return nil }
        return Screens.toCocoa(r)
    }
    func editRecording() {
        if let u = lastFile, FileManager.default.fileExists(atPath: u.path) { edit(u); return }
        let p = NSOpenPanel(); p.allowedContentTypes = [.movie]; p.directoryURL = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath); p.prompt = "Edit"
        NSApp.activate()
        if p.runModal() == .OK, let u = p.url { edit(u) }
    }
    func edit(_ u: URL) {
        guard isRunning, !Settings.isTesting else { return }
        if let open = editors.first(where: { $0.model.url == u }) { open.window.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let m = RecordingEditModel(url: u, quality: exportQuality, hevc: hevc, gifFPS: Double(gifFPS), gifWidth: CGFloat(gifWidth))
        m.onQuality = { [weak self] in self?.exportQuality = $0 }
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 980, height: 720), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Edit Recording — \(u.lastPathComponent)"; w.isReleasedWhenClosed = false; w.minSize = CGSize(width: 820, height: 560)
        w.contentView = NSHostingView(rootView: RecordingEditorView(m: m))
        let d = EditorWindowDelegate(); w.delegate = d
        d.onClose = { [weak self, weak m] in m?.close(); self?.editors.removeAll { $0.model === m } }
        editors.append((w, m, d)); w.center(); NSApp.activate(); w.makeKeyAndOrderFront(nil)
        Task { await m.load() }
    }
    private func showBar(on s: NSScreen) {
        let size = CGSize(width: 190, height: 44)
        let p = FloatingPanel(size: size, level: .statusBar) { RecordingBar(f: self) }
        p.setFrameOrigin(barSpot.origin(size, in: s.visibleFrame, side: 24, top: 24, bottom: 24)); bar = p
        // Kept out of the video either way; hidden, the recording is stopped with its command or shortcut.
        if showBar { p.orderFrontRegardless() }
    }
    private func showResult(_ u: URL) {
        result?.orderOut(nil)
        let p = FloatingPanel(size: CGSize(width: 420, height: 96), level: .statusBar) {
            RecordingResult(f: self, url: u) { [weak self] in self?.result?.orderOut(nil); self?.result = nil }
        }
        if let v = NSScreen.main?.visibleFrame { p.setFrameOrigin(CGPoint(x: v.maxX - 440, y: v.minY + 20)) }
        p.hasShadow = true; p.orderFrontRegardless(); result = p
    }
    override var settingsView: AnyView? { AnyView(ScreenRecorderView(f: self)) }
}

struct RecordingBar: View {
    @ObservedObject var f: ScreenRecorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var live: Bool { f.phase == .recording || f.phase == .paused }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: f.phase == .paused ? "pause.circle.fill" : "record.circle.fill")
                .symbolRenderingMode(.palette).foregroundStyle(.white, f.phase == .recording ? Color.red : Color.orange)
                .font(.system(size: 15)).symbolEffect(.pulse, options: .repeating, isActive: f.phase == .recording && !reduceMotion)
                .contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
            Text(f.phase == .starting ? "Starting…" : f.phase == .finishing ? "Saving…" : VideoMath.clock(f.elapsed))
                .font(.system(.body, design: .rounded).weight(.medium)).monospacedDigit().frame(minWidth: 56, alignment: .leading)
            Spacer(minLength: 0)
            Button { f.togglePause() } label: { Image(systemName: f.phase == .paused ? "play.fill" : "pause.fill").frame(width: 14, height: 14).contentTransition(.symbolEffect(.replace)) }
                .glassButtonStyle().accessibilityLabel(f.phase == .paused ? "Resume" : "Pause").disabled(!live)
            Button { f.stopRecording() } label: { Image(systemName: "stop.fill").frame(width: 14, height: 14) }
                .glassButtonStyle(prominent: true).tint(.red).accessibilityLabel("Stop recording").disabled(!live)
        }
        .buttonBorderShape(.circle).controlSize(.small)
        .glassGroup(spacing: 6)
        .padding(.leading, 12).padding(.trailing, 6).frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassSurface(Capsule())
    }
}
struct RecordingResult: View {
    @ObservedObject var f: ScreenRecorder
    let url: URL, close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .green).font(.title3).accessibilityHidden(true)
                Text("Recording saved").font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 12, height: 12) }
                    .glassButtonStyle().buttonBorderShape(.circle).controlSize(.small).accessibilityLabel("Close")
            }
            HStack(spacing: 6) {
                Button { NSWorkspace.shared.open(url); close() } label: { Label("Play", systemImage: "play.fill") }.glassButtonStyle(prominent: true)
                Button("Edit") { f.edit(url); close() }.glassButtonStyle()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]); close() }.glassButtonStyle()
                Button(f.exportingGIF ? "Exporting…" : "Export GIF") { f.exportGIF(url) }.glassButtonStyle().disabled(f.exportingGIF)
            }
            .controlSize(.small).glassGroup(spacing: 6)
        }
        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity).glassCard(radius: GlassStyle.card)
    }
}
private struct ScreenRecorderView: View {
    @ObservedObject var f: ScreenRecorder
    var body: some View {
        SettingsGroup("Record") {
            HStack {
                if f.phase == .idle {
                    Button { f.begin(.screen) } label: { Label("Screen", systemImage: "display") }
                    Button { f.begin(.area) } label: { Label("Area", systemImage: "rectangle.dashed") }
                    Button { f.begin(.window) } label: { Label("Window", systemImage: "macwindow") }
                } else {
                    Image(systemName: "record.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .red).accessibilityHidden(true)
                    Text(VideoMath.clock(f.elapsed)).monospacedDigit()
                    Button { f.stopRecording() } label: { Label("Stop", systemImage: "stop.fill") }.glassButtonStyle(prominent: true).tint(.red).disabled(f.phase != .recording && f.phase != .paused)
                }
            }.glassButtonStyle().glassGroup(spacing: 8).disabled(!f.isRunning)
            if let u = f.lastFile {
                SettingsRow("Last recording", detail: u.lastPathComponent) {
                    HStack { Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([u]) }; Button("Edit") { f.edit(u) }; Button(f.exportingGIF ? "Exporting…" : "Export GIF") { f.exportGIF(u) }.disabled(f.exportingGIF) }.glassButtonStyle()
                }
            }
        }
        SettingsGroup("Recording", footer: "Without the control bar, stop with “Stop Recording” from the menu bar, the launcher or its shortcut.") {
            SettingsRow("Countdown") { Picker("Countdown", selection: $f.countdown) { ForEach([0, 3, 5, 10], id: \.self) { Text($0 == 0 ? "None" : "\($0) s").tag($0) } }.frame(width: 90) }
            SettingsRow("Stop after") { Picker("Stop after", selection: $f.maxMinutes) { ForEach([0, 1, 5, 10, 30, 60], id: \.self) { Text($0 == 0 ? "No limit" : "\($0) min").tag($0) } }.frame(width: 110) }
            ToggleRow(title: "Show the control bar", isOn: $f.showBar)
            if f.showBar { SpotRow(title: "Control bar", spot: $f.barSpot) }
            SettingsRow("When it is saved") { Picker("When it is saved", selection: $f.after) { ForEach(ScreenRecorder.After.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 170) }
            SoundRow(title: "Sound on start and save", sound: $f.sound)
        }
        SettingsGroup("Sound") {
            SettingsRow("System sound") { Toggle("System sound", isOn: $f.systemAudio).toggleStyle(.switch) }
            SettingsRow("Microphone") { Toggle("Microphone", isOn: $f.microphone).toggleStyle(.switch) }
        }
        SettingsGroup("Video") {
            FolderRow(title: "Folder", path: $f.folder)
            SettingsRow("Frames per second") { Picker("Frames per second", selection: $f.fps) { Text("30").tag(30); Text("60").tag(60) }.pickerStyle(.segmented).frame(width: 110) }
            SettingsRow("Smaller files (HEVC)", detail: "Off uses H.264, which plays everywhere.") { Toggle("HEVC", isOn: $f.hevc).toggleStyle(.switch) }
            SettingsRow("Show the pointer") { Toggle("Show the pointer", isOn: $f.cursor).toggleStyle(.switch) }
            if f.cursor { ToggleRow(title: "Highlight clicks", detail: "macOS draws a circle around each click in the video.", isOn: $f.showClicks) }
            SettingsRow("File name", detail: "The date and time follow it.") { TextField("File name", text: $f.prefix, prompt: Text("Recording")).textFieldStyle(.roundedBorder).frame(width: 170) }
        }
        SettingsGroup("Editing", footer: "Trim, cut, blur, zoom towards clicks, and export as MP4 or GIF. Clicks are stored with the recording file.") {
            SettingsRow("Note clicks for automatic zoom") { Toggle("Note clicks", isOn: $f.trackClicks).toggleStyle(.switch) }
            SettingsRow("MP4 export size") { Picker("MP4 export size", selection: $f.exportQuality) { ForEach(EditExport.Quality.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 140) }
            Button { f.editRecording() } label: { Label("Edit a Recording…", systemImage: "film") }.glassButtonStyle().disabled(!f.isRunning)
        }
        SettingsGroup("GIF") {
            SettingsRow("Frames per second") { Picker("GIF frames per second", selection: $f.gifFPS) { ForEach([8, 12, 15, 20, 25], id: \.self) { Text("\($0)").tag($0) } }.frame(width: 80) }
            SettingsRow("Width") { Picker("GIF width", selection: $f.gifWidth) { ForEach([480, 640, 800, 1200], id: \.self) { Text("\($0) px").tag($0) } }.frame(width: 110) }
        }
    }
}

import SwiftUI
import QoLCore

final class ScreenshotTool: Feature {
    struct Area: Codable, Equatable { var display: UInt32; var rect: CGRect /* relative to the display's bottom left */ }
    @Setting("screenshot-tool.folder") var folder = ShotFolder.standard
    @Setting("screenshot-tool.format") var format = ImageFile.Format.png
    @Setting("screenshot-tool.auto-save") var autoSave = true
    @Setting("screenshot-tool.auto-copy") var autoCopy = false
    @Setting("screenshot-tool.preview") var showPreview = true
    @Setting("screenshot-tool.preview-time") var previewTime = 8.0
    @Setting("screenshot-tool.shadow") var shadow = true
    @Setting("screenshot-tool.cursor") var cursor = false
    @Setting("screenshot-tool.last") var last: Area? = nil
    @Setting("screenshot-tool.delay") var delay = 5
    @Setting("screenshot-tool.open-editor") var openEditor = false
    @Setting("screenshot-tool.background") var background = ShotBackground()
    @Setting("screenshot-tool.watermark") var watermark = ShotWatermark()
    @Setting("screenshot-tool.picker-kind") var pickerKind = CaptureKind.area
    @Setting("screenshot-tool.picker-target") var pickerTarget = ScreenRecorder.Target.area
    @Setting("screenshot-tool.loupe") var loupe = true
    @Setting("screenshot-tool.preview-spot") var previewSpot = ScreenSpot.bottomRight
    @Setting("screenshot-tool.preview-display") var previewDisplay = DisplayChoice.active
    @Setting("screenshot-tool.max-previews") var maxPreviews = 4
    @Setting("screenshot-tool.sound") var sound = FeedbackSound.none
    /// Start of every file name; the date and time follow.
    @Setting("screenshot-tool.prefix") var prefix = "Screenshot"
    /// JPEG and HEIC quality.
    @Setting("screenshot-tool.quality") var quality = 0.9
    /// Saves Retina captures at one pixel per point: smaller files, the size they look on screen.
    @Setting("screenshot-tool.one-x") var oneX = false
    private var previews: [ShotPreview] = []
    private var pins: [PinWindow] = []
    private var editors: [NSWindow] = []
    private var pending: Task<Void, Never>?

    init() {
        super.init(FeatureInfo(id: "screenshot-tool", title: "Screenshots", summary: "Capture an area, window or screen, then mark it up, crop it, add a background, and copy, save, pin, drag or share it.",
            icon: "camera.viewfinder", category: .capture, permissions: [.screenRecording], keywords: ["capture", "annotate", "pin", "cleanshot", "snip"],
            limitations: "Protected video appears black. Scrolling capture is not included. The capture picker's loupe and colour pick read a still of each display taken as the picker opens."))
    }
    override func stop() {
        pending?.cancel(); pending = nil; Selector.cancel()
        previews.forEach { $0.close() }; previews = []; pins.forEach { $0.close() }; pins = []; editors.forEach { $0.close() }; editors = []
    }
    override var commands: [QoLCommand] {
        func c(_ id: String, _ t: String, _ i: String, _ k: [String] = [], _ f: @escaping @MainActor () async throws -> Shot?) -> QoLCommand {
            QoLCommand(id: "screenshot-tool.\(id)", title: t, icon: i, keywords: ["screenshot", "capture"] + k) { [weak self] in self?.take(f) }
        }
        return [
            QoLCommand(id: "screenshot-tool.picker", title: "Capture…", subtitle: "Screenshot, record, grab text, scan a code or pick a colour", icon: "viewfinder",
                       keywords: ["screenshot", "capture", "record", "ocr", "qr", "colour", "color", "picker"]) { [weak self] in self?.openPicker() },
            c("area", "Capture Area", "rectangle.dashed") { [weak self] in try await self?.pick(.area) },
            c("window", "Capture Window", "macwindow") { [weak self] in try await self?.pick(.window) },
            c("screen", "Capture Screen", "display") { [weak self] in
                guard let s = NSScreen.underMouse else { return nil }
                return try await Shooter.area(nil, on: s, cursor: self?.cursor ?? false)
            },
            c("all", "Capture All Displays", "display.2") { try await Shooter.all() },
            c("repeat", "Capture Last Area Again", "arrow.counterclockwise.circle") { [weak self] in try await self?.again() },
            c("delayed", "Capture Screen After \(delay) Seconds", "timer", ["delay"]) { [weak self] in
                for n in stride(from: self?.delay ?? 0, to: 0, by: -1) { Toast.show("Screenshot in \(n)…", icon: "timer"); try await Task.sleep(for: .seconds(1)) }
                // The countdown message itself must not be in the picture.
                try await Task.sleep(for: .seconds(1.2))
                guard let self, let s = NSScreen.underMouse else { return nil }
                return try await Shooter.area(nil, on: s, cursor: self.cursor)
            },
        ]
    }
    private func take(_ f: @escaping @MainActor () async throws -> Shot?) {
        guard isRunning, pending == nil else { return }
        pending = Task { [weak self] in
            do { if let s = try await f(), !Task.isCancelled { self?.received(s) } }
            catch is CancellationError {}
            catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
            self?.pending = nil
        }
    }
    private func pick(_ m: Selector.Mode) async throws -> Shot? {
        guard let c = await Selector.pick(m, hint: m == .area ? "Drag to capture an area" : "Click a window") else { return nil }
        return try await shoot(c)
    }
    private func shoot(_ c: Selector.Choice) async throws -> Shot? {
        switch c {
        case .area(let r, let s):
            last = Area(display: s.displayID, rect: r.offsetBy(dx: -s.frame.minX, dy: -s.frame.minY))
            return try await Shooter.area(r, on: s)
        case .window(let id): return try await Shooter.window(id, shadow: shadow)
        case .screen(let s): return try await Shooter.area(nil, on: s, cursor: cursor)
        case .point: return nil
        }
    }
    /// One overlay for every kind of capture. Kinds whose feature is off are shown but cannot be chosen.
    func openPicker() {
        guard isRunning, pending == nil, !Selector.isActive, !Settings.isTesting else { return }
        let reg = FeatureRegistry.shared
        var available = Set(CaptureKind.allCases.filter { $0.featureID == id || reg.feature($0.featureID)?.isRunning == true })
        if reg.feature(ScreenRecorder.self)?.phase != .idle { available.remove(.record) }
        let state = CapturePickerState(kind: pickerKind, target: pickerTarget, available: available), wantsLoupe = loupe
        pending = Task { [weak self] in
            var frozen: [CGDirectDisplayID: CGImage] = [:]
            // A still of each display, taken before the overlay dims it, feeds the loupe and the colour pick.
            if wantsLoupe { for s in NSScreen.screens { if let i = try? await Shooter.area(nil, on: s).image { frozen[s.displayID] = i } } }
            let choice = Task.isCancelled ? nil : await Selector.pickCapture(state, frozen: frozen)
            guard let self else { return }
            self.pending = nil
            guard let choice, self.isRunning else { return }
            self.pickerKind = state.kind; self.pickerTarget = state.target
            self.run(state.kind, target: state.target, choice, frozen: frozen)
        }
    }
    private func run(_ k: CaptureKind, target: ScreenRecorder.Target, _ c: Selector.Choice, frozen: [CGDirectDisplayID: CGImage]) {
        let reg = FeatureRegistry.shared
        switch k {
        case .area, .window, .screen: take { [weak self] in try await self?.shoot(c) }
        case .record: reg.feature(ScreenRecorder.self)?.begin(target, choice: c)
        case .text, .qr: if case .area(let r, let s) = c { reg.feature(OCRGrab.self)?.grab(r, on: s, codesOnly: k == .qr) }
        case .colour:
            guard case .point(let p, let s) = c, let f = reg.feature(ColorPickerTool.self), f.isRunning else { return }
            if let i = frozen[s.displayID], let col = LoupeMath.color(i, at: LoupeMath.pixel(at: p, screen: s.frame, scale: CGFloat(i.width) / max(s.frame.width, 1))) { f.remember(col); f.copy(col) }
            else { f.pick() }
        }
    }
    private func again() async throws -> Shot? {
        guard let l = last else { return try await pick(.area) }
        guard let s = NSScreen.screens.first(where: { $0.displayID == l.display }) else { throw FeatureError("The display with the last area is not connected.") }
        return try await Shooter.area(l.rect.offsetBy(dx: s.frame.minX, dy: s.frame.minY), on: s)
    }
    private func received(_ shot: Shot) {
        let s = oneX ? ShotMath.atOneX(shot) : shot
        Feedback.play(sound)
        if autoCopy { copy(s) }
        if openEditor { edit(s); return }
        let item = ShotItem(s)
        if autoSave { save(s, quiet: showPreview) { item.saved = $0 } }
        guard showPreview else { return }
        let p = ShotPreview(item, seconds: previewTime, actions: .init(
            copy: { [weak self] in self?.copy(item.shot); Toast.show("Copied", icon: "doc.on.doc") },
            save: { [weak self] in self?.save(item.shot, quiet: false) { item.saved = $0 } },
            annotate: { [weak self] in self?.edit(item.shot) }, pin: { [weak self] in self?.pin(item.shot) }))
        p.onClose = { [weak self, weak p] in self?.previews.removeAll { $0 === p }; self?.layout() }
        previews.append(p)
        while previews.count > max(maxPreviews, 1) { previews[0].close() }
        layout()
    }
    private func layout() {
        guard let v = (previewDisplay.screen ?? NSScreen.main)?.visibleFrame else { return }
        var offset: CGFloat = 0
        for p in previews.reversed() {
            let o = previewSpot.origin(p.size, in: v)
            p.move(to: CGPoint(x: o.x, y: previewSpot.isTop ? o.y - offset : o.y + offset)); offset += p.size.height + 10
        }
    }
    private func copy(_ s: Shot) {
        guard let d = ImageFile.data(s, .png) else { return }
        Clip.copy(d, NSImage(cgImage: s.image, size: CGSize(width: CGFloat(s.image.width) / s.scale, height: CGFloat(s.image.height) / s.scale)))
    }
    private func save(_ s: Shot, quiet: Bool, _ done: @escaping (URL) -> Void = { _ in }) {
        let path = folder, f = format, name = prefix, q = quality
        Task {
            let r = await Task.detached { Result { try ImageFile.write(s, f, to: try ShotFolder.ensure(path), prefix: name, quality: q) } }.value
            switch r {
            case .success(let u): done(u); if !quiet { Toast.show("Saved \(u.lastPathComponent)", icon: "square.and.arrow.down") }
            case .failure(let e): Toast.show("Not saved: \(e.localizedDescription)", icon: "exclamationmark.triangle")
            }
        }
    }
    private func pin(_ s: Shot) {
        let p = PinWindow(s); p.onClose = { [weak self, weak p] in self?.pins.removeAll { $0 === p } }; pins.append(p); p.show()
    }
    private func edit(_ s: Shot) {
        let m = AnnotationModel(s, background: background, watermark: watermark)
        m.onStyleChange = { [weak self] b, w in self?.background = b; self?.watermark = w }
        let fit = Geo.fit(CGSize(width: CGFloat(s.image.width) / s.scale, height: CGFloat(s.image.height) / s.scale), in: CGSize(width: 1100, height: 720))
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: max(860, fit.width + 24), height: max(420, fit.height + 120)), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Edit Screenshot"; w.isReleasedWhenClosed = false; w.minSize = CGSize(width: 820, height: 380)
        w.contentView = NSHostingView(rootView: AnnotationEditor(model: m) { [weak self, weak w] out, exit in
            switch exit {
            case .copy: self?.copy(out); Toast.show("Copied", icon: "doc.on.doc")
            case .save: self?.save(out, quiet: false)
            case .pin: self?.pin(out)
            }
            w?.close()
        })
        editors.removeAll { !$0.isVisible }
        editors.append(w); w.center(); NSApp.activate(); w.makeKeyAndOrderFront(nil)
    }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "screenshot-tool.buttons", title: "Capture", icon: "camera.viewfinder", size: .medium) { CaptureTile() }]
    }
    /// The last area, for “Capture Last Area Again”: a record, not an option.
    override var keysKeptOnReset: Set<String> { ["screenshot-tool.last"] }
    override var settingsView: AnyView? { AnyView(ScreenshotToolView(f: self)) }
}

struct CaptureTile: View {
    private let ids = ["screenshot-tool.picker", "screenshot-tool.area", "screenshot-tool.window", "screen-recorder.toggle", "ocr-grab.area", "color-picker.pick"]
    @ObservedObject private var registry = FeatureRegistry.shared
    var body: some View {
        let c = registry.commands
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(ids.compactMap { id in c.first { $0.id == id } }) { c in
                Button(action: c.run) {
                    VStack(spacing: 3) {
                        Image(systemName: c.icon).font(.title3).symbolRenderingMode(.hierarchical).frame(height: 22)
                        Text(c.title.replacingOccurrences(of: "Capture ", with: "")).font(.caption).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 46).contentShape(.rect(cornerRadius: GlassStyle.control, style: .continuous))
                }
                .buttonStyle(.plain).glassCard(radius: GlassStyle.control, interactive: true)
            }
        }
        .glassGroup(spacing: 8)
    }
}

private struct ScreenshotToolView: View {
    @ObservedObject var f: ScreenshotTool
    var body: some View {
        SettingsGroup("Capture picker", footer: "One overlay for screenshots, recordings, text, QR codes and colours. Number keys switch between them.") {
            if let c = f.commands.first(where: { $0.id == "screenshot-tool.picker" }) {
                SettingsRow("Shortcut") { HotkeyRecorder(Binding(get: { HotkeyCenter.shared.binding(for: c) }, set: { HotkeyCenter.shared.bind(c, to: $0) })) }
            }
            SettingsRow("Pixel loupe", detail: "Shows the pixels and colour under the pointer.") { Toggle("Pixel loupe", isOn: $f.loupe).toggleStyle(.switch) }
            Button { f.openPicker() } label: { Label("Open Capture Picker", systemImage: "camera.viewfinder") }.glassButtonStyle(prominent: true).disabled(!f.isRunning)
        }
        SettingsGroup("After a capture") {
            SettingsRow("Save to folder") { Toggle("Save to folder", isOn: $f.autoSave).toggleStyle(.switch) }
            SettingsRow("Copy to clipboard") { Toggle("Copy to clipboard", isOn: $f.autoCopy).toggleStyle(.switch) }
            SettingsRow("Open the editor", detail: "Mark up, crop, add a background or watermark, then copy, save, pin, drag or share. Pictures are saved from the editor.") { Toggle("Open the editor", isOn: $f.openEditor).toggleStyle(.switch) }
            SettingsRow("Show preview", detail: "To copy, save, mark up, pin or drag the picture.") { Toggle("Show preview", isOn: $f.showPreview).toggleStyle(.switch) }.disabled(f.openEditor)
            if f.showPreview { SliderRow("Preview stays for", value: $f.previewTime, in: 3...30) { "\(Int($0)) s" } }
            if !f.autoSave, !f.autoCopy, !f.showPreview, !f.openEditor { Label("Captures go nowhere with everything turned off.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
        SettingsGroup("Preview", footer: "Older previews close when there are more than this.") {
            SpotRow(title: "Place", spot: $f.previewSpot)
            DisplayRow(title: "Display", display: $f.previewDisplay)
            SettingsRow("At most") { Picker("At most", selection: $f.maxPreviews) { ForEach([1, 2, 3, 4, 6, 8], id: \.self) { Text("\($0)").tag($0) } }.frame(width: 70) }
        }
        SettingsGroup("Files") {
            FolderRow(title: "Folder", path: $f.folder)
            SettingsRow("Name", detail: "The date and time follow it.") { TextField("Name", text: $f.prefix, prompt: Text("Screenshot")).textFieldStyle(.roundedBorder).frame(width: 170) }
            SettingsRow("Format") { Picker("Format", selection: $f.format) { ForEach(ImageFile.Format.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) } }.pickerStyle(.segmented).frame(width: 190) }
            if f.format != .png { SliderRow("Quality", value: $f.quality, in: 0.3...1) { "\(Int(($0 * 100).rounded()))%" } }
            ToggleRow(title: "Save Retina captures at 1×", detail: "Half the width and height: smaller files that look the size they did on screen.", isOn: $f.oneX)
        }
        SettingsGroup("Options") {
            SettingsRow("Window shadow") { Toggle("Window shadow", isOn: $f.shadow).toggleStyle(.switch) }
            SettingsRow("Include the pointer in screen captures") { Toggle("Include the pointer", isOn: $f.cursor).toggleStyle(.switch) }
            SettingsRow("Delayed capture") { Picker("Delay", selection: $f.delay) { ForEach([3, 5, 10], id: \.self) { Text("\($0) s").tag($0) } }.frame(width: 80) }
            SoundRow(title: "Sound after a capture", sound: $f.sound)
        }
    }
}

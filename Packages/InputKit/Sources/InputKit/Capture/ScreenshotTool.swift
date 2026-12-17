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
    private var previews: [ShotPreview] = []
    private var pins: [PinWindow] = []
    private var editors: [NSWindow] = []
    private var pending: Task<Void, Never>?

    init() {
        super.init(FeatureInfo(id: "screenshot-tool", title: "Screenshots", summary: "Capture an area, window or screen, then copy, save, mark up, pin or drag it.",
            icon: "camera.viewfinder", category: .capture, permissions: [.screenRecording], keywords: ["capture", "annotate", "pin", "cleanshot", "snip"],
            limitations: "Protected video appears black. Scrolling capture is not included."))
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
        switch await Selector.pick(m, hint: m == .area ? "Drag to capture an area" : "Click a window") {
        case .area(let r, let s):
            last = Area(display: s.displayID, rect: r.offsetBy(dx: -s.frame.minX, dy: -s.frame.minY))
            return try await Shooter.area(r, on: s)
        case .window(let id): return try await Shooter.window(id, shadow: shadow)
        case nil: return nil
        }
    }
    private func again() async throws -> Shot? {
        guard let l = last else { return try await pick(.area) }
        guard let s = NSScreen.screens.first(where: { $0.displayID == l.display }) else { throw FeatureError("The display with the last area is not connected.") }
        return try await Shooter.area(l.rect.offsetBy(dx: s.frame.minX, dy: s.frame.minY), on: s)
    }
    private func received(_ s: Shot) {
        if autoCopy { copy(s) }
        let item = ShotItem(s)
        if autoSave { save(s, quiet: showPreview) { item.saved = $0 } }
        guard showPreview else { return }
        let p = ShotPreview(item, seconds: previewTime, actions: .init(
            copy: { [weak self] in self?.copy(item.shot); Toast.show("Copied", icon: "doc.on.doc") },
            save: { [weak self] in self?.save(item.shot, quiet: false) { item.saved = $0 } },
            annotate: { [weak self] in self?.edit(item.shot) }, pin: { [weak self] in self?.pin(item.shot) }))
        p.onClose = { [weak self, weak p] in self?.previews.removeAll { $0 === p }; self?.layout() }
        previews.append(p)
        if previews.count > 4 { previews[0].close() }
        layout()
    }
    private func layout() {
        guard let v = NSScreen.main?.visibleFrame else { return }
        var y = v.minY + 20
        for p in previews.reversed() { p.move(to: CGPoint(x: v.maxX - p.size.width - 20, y: y)); y += p.size.height + 10 }
    }
    private func copy(_ s: Shot) {
        guard let d = ImageFile.data(s, .png) else { return }
        Clip.copy(d, NSImage(cgImage: s.image, size: CGSize(width: CGFloat(s.image.width) / s.scale, height: CGFloat(s.image.height) / s.scale)))
    }
    private func save(_ s: Shot, quiet: Bool, _ done: @escaping (URL) -> Void = { _ in }) {
        let path = folder, f = format
        Task {
            let r = await Task.detached { Result { try ImageFile.write(s, f, to: try ShotFolder.ensure(path)) } }.value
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
        let m = AnnotationModel(s)
        let fit = Geo.fit(CGSize(width: CGFloat(s.image.width) / s.scale, height: CGFloat(s.image.height) / s.scale), in: CGSize(width: 1100, height: 720))
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: max(720, fit.width + 24), height: max(360, fit.height + 80)), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Mark Up"; w.isReleasedWhenClosed = false; w.minSize = CGSize(width: 700, height: 320)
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
    override var settingsView: AnyView? { AnyView(ScreenshotToolView(f: self)) }
}

struct CaptureTile: View {
    private let ids = ["screenshot-tool.area", "screenshot-tool.window", "screenshot-tool.screen", "screen-recorder.toggle", "ocr-grab.area", "color-picker.pick"]
    @ObservedObject private var registry = FeatureRegistry.shared
    var body: some View {
        let c = registry.commands
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(ids.compactMap { id in c.first { $0.id == id } }) { c in
                Button(action: c.run) {
                    VStack(spacing: 3) { Image(systemName: c.icon).font(.title3).frame(height: 22); Text(c.title.replacingOccurrences(of: "Capture ", with: "")).font(.caption).lineLimit(1) }
                        .frame(maxWidth: .infinity, minHeight: 46).background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8)).contentShape(.rect)
                }.buttonStyle(.plain)
            }
        }
    }
}

private struct ScreenshotToolView: View {
    @ObservedObject var f: ScreenshotTool
    var body: some View {
        SettingsGroup("After a capture") {
            SettingsRow("Save to folder") { Toggle("Save to folder", isOn: $f.autoSave).toggleStyle(.switch) }
            SettingsRow("Copy to clipboard") { Toggle("Copy to clipboard", isOn: $f.autoCopy).toggleStyle(.switch) }
            SettingsRow("Show preview", detail: "To copy, save, mark up, pin or drag the picture.") { Toggle("Show preview", isOn: $f.showPreview).toggleStyle(.switch) }
            if f.showPreview { SliderRow("Preview stays for", value: $f.previewTime, in: 3...30) { "\(Int($0)) s" } }
            if !f.autoSave, !f.autoCopy, !f.showPreview { Label("Captures go nowhere with everything turned off.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
        SettingsGroup("Files") {
            FolderRow(title: "Folder", path: $f.folder)
            SettingsRow("Format") { Picker("Format", selection: $f.format) { ForEach(ImageFile.Format.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) } }.pickerStyle(.segmented).frame(width: 190) }
        }
        SettingsGroup("Options") {
            SettingsRow("Window shadow") { Toggle("Window shadow", isOn: $f.shadow).toggleStyle(.switch) }
            SettingsRow("Include the pointer in screen captures") { Toggle("Include the pointer", isOn: $f.cursor).toggleStyle(.switch) }
            SettingsRow("Delayed capture") { Picker("Delay", selection: $f.delay) { ForEach([3, 5, 10], id: \.self) { Text("\($0) s").tag($0) } }.frame(width: 80) }
        }
    }
}

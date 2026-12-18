import AppKit
import SwiftUI
import QoLCore

struct MediaJob: Identifiable {
    enum Status { case queued, running, done(URL?, String), failed(String), cancelled }
    let id = UUID()
    let action: MediaAction
    let name: String
    var progress = 0.0
    var status: Status = .queued
    var isActive: Bool { switch status { case .queued, .running: true; default: false } }
}

enum MediaTab: String, CaseIterable, Codable { case video = "Video", images = "Images", watermark = "Watermark", shrink = "Shrink", archive = "Zip", text = "Text"
    var symbol: String { switch self { case .video: "film"; case .images: "photo"; case .watermark: "signature"; case .shrink: "arrow.down.right.and.arrow.up.left"; case .archive: "doc.zipper"; case .text: "text.viewfinder" } }
}

@MainActor final class MediaToolsFeature: Feature {
    @Setting("media-tools.compress") var compress = VideoCompressOptions()
    @Setting("media-tools.edit") var edit = VideoEditOptions()
    @Setting("media-tools.gif") var gif = GIFOptions()
    @Setting("media-tools.convert") var convert = ImageConvertOptions()
    @Setting("media-tools.watermark") var watermark = WatermarkOptions()
    @Setting("media-tools.shrink") var shrink = ShrinkOptions()
    @Setting("media-tools.keep-metadata") var keepMetadata = false
    @Setting("media-tools.zip-together") var zipTogether = true
    /// Empty: next to the originals.
    @Setting("media-tools.folder") var folder = ""
    @Setting("media-tools.parallel") var parallel = MediaToolsFeature.defaultParallel
    @Setting("media-tools.defaultTab") var defaultTab = MediaTab.video
    @Setting("media-tools.width") var width = 600.0
    @Setting("media-tools.height") var height = 640.0
    @Setting("media-tools.notify") var notify = true
    @Setting("media-tools.reveal") var reveal = false

    @Published var inputs: [URL] = []
    @Published var tab: MediaTab = .video
    @Published private(set) var jobs: [MediaJob] = []
    private var running: [UUID: (Task<Void, Never>, Cancel)] = [:]
    private var limiter: Limiter?, videoLimiter: Limiter?
    private let panel = PanelHost(closesOnBlur: false)

    static let defaultParallel = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

    init() {
        super.init(FeatureInfo(id: "media-tools", title: "Media Tools",
            summary: "Compress and trim videos, make GIFs, convert, watermark and shrink pictures and PDFs, zip and unzip, and pull text out of scans. Everything runs on this Mac; results are saved as new files next to the originals.",
            icon: "photo.stack", category: .productivity, maturity: .beta,
            keywords: ["video", "compress", "gif", "trim", "mp4", "image", "convert", "heic", "webp", "watermark", "pdf", "zip", "unzip", "ocr", "text"],
            limitations: "WebP can be read but not written: macOS's ImageIO has no WebP encoder. Compressed video decodes to 8-bit, so HDR becomes SDR. Only the first frame of animated pictures is converted. PDF shrinking re-compresses the pictures inside (Quartz filter) and keeps the result only if it is smaller; text-only PDFs rarely shrink, and password-protected PDFs are skipped. Zipping and unzipping cannot be interrupted halfway; a cancelled result is discarded."))
        tab = defaultTab
    }
    override func settingsDidReset() { tab = defaultTab }

    override func stop() {
        for (_, (t, c)) in running { c.cancel(); t.cancel() }
        running = [:]; jobs = []; inputs = []
        limiter = nil; videoLimiter = nil
        panel.close()
    }

    var plan: OutputPlan { OutputPlan(folder: folder.isEmpty ? nil : URL(fileURLWithPath: folder, isDirectory: true)) }
    var settings: MediaSettings {
        MediaSettings(compress: compress, edit: edit, gif: gif, convert: convert, watermark: watermark, shrink: shrink, keepMetadata: keepMetadata, zipTogether: zipTogether)
    }
    var hasActiveJobs: Bool { jobs.contains(where: \.isActive) }

    func show(_ tab: MediaTab? = nil) {
        if let tab { self.tab = tab }
        panel.show(CGSize(width: width.clamped(to: 520...1200), height: height.clamped(to: 520...1200))) { MediaToolsPanel(f: self, close: { [weak self] in self?.panel.close() }) }
    }

    /// Starts one job per file (or one archive), at most `parallel` at a time.
    func run(_ action: MediaAction, _ urls: [URL]) {
        guard isRunning else { return }
        let (groups, skipped) = MediaEngine.jobs(action, urls, zipTogether: zipTogether)
        guard !groups.isEmpty else { report(urls.isEmpty ? "Select some files first" : "\(action.title) works on \(action.accepts); nothing suitable selected", error: true); return }
        if !skipped.isEmpty { report("Skipped \(skipped.count) item\(skipped.count == 1 ? "" : "s") that \(action.title) cannot handle", error: true) }
        if let f = plan.folder, !FileManager.default.isWritableFile(atPath: f.path) { report("The output folder “\(f.lastPathComponent)” is not writable", error: true); return }
        let n = max(1, parallel)
        if limiter?.limit != n { limiter = Limiter(n); videoLimiter = Limiter(min(2, n)) }
        guard let gate = action.isVideo ? videoLimiter : limiter else { return }
        let s = settings, plan = plan
        for g in groups {
            let job = MediaJob(action: action, name: g.count == 1 ? g[0].lastPathComponent : "\(g.count) items")
            jobs.insert(job, at: 0)
            let id = job.id, cancel = Cancel()
            let relay = ProgressRelay { [weak self] p in Task { @MainActor [weak self] in self?.update(id) { if $0.isActive { $0.progress = p } } } }
            let started: @Sendable () -> Void = { [weak self] in Task { @MainActor [weak self] in self?.update(id) { if case .queued = $0.status { $0.status = .running } } } }
            let task = Task { [weak self] in
                let work = Task.detached(priority: .userInitiated) { () -> Result<MediaResult, Error> in
                    do {
                        return .success(try await gate.run {
                            started()
                            return try await MediaEngine.run(action, g, s, plan: plan, cancel: cancel, progress: { relay($0) })
                        })
                    } catch { return .failure(error) }
                }
                // A detached task is not cancelled with its parent: forward it, so that queued jobs never start and
                // zip/unzip discard their result instead of saving it after "Cancelled" is shown.
                let r = await withTaskCancellationHandler { await work.value } onCancel: { cancel.cancel(); work.cancel() }
                self?.finish(id, r, cancelled: cancel.isCancelled)
            }
            running[id] = (task, cancel)
        }
    }

    private func update(_ id: UUID, _ change: (inout MediaJob) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[i])
    }

    private func finish(_ id: UUID, _ r: Result<MediaResult, Error>, cancelled: Bool) {
        running[id] = nil
        update(id) { j in
            switch r {
            case .success(let m): j.status = .done(m.output, m.note); j.progress = 1
            case .failure(let e): j.status = cancelled || e is CancellationError ? .cancelled : .failed(e.localizedDescription)
            }
        }
        guard running.isEmpty else { return }
        let outputs = jobs.compactMap { if case .done(let u, _) = $0.status { u } else { nil } }
        if reveal, !outputs.isEmpty, !Settings.isTesting { NSWorkspace.shared.activateFileViewerSelecting(outputs) }
        guard !panel.isOpen, notify else { return }
        let done = outputs.count
        let failed = jobs.compactMap { if case .failed(let m) = $0.status { m } else { nil } }
        report(failed.isEmpty ? "Media Tools: \(done) file\(done == 1 ? "" : "s") saved" : "Media Tools: \(failed.count) failed — \(failed[0])", error: !failed.isEmpty)
    }

    func cancel(_ id: UUID) {
        guard let (t, c) = running[id] else { return }
        c.cancel(); t.cancel()
        update(id) { $0.status = .cancelled }
    }
    func cancelAll() { for id in running.keys { cancel(id) } }
    func clearFinished() { jobs.removeAll { !$0.isActive } }

    private func report(_ m: String, error: Bool) { Toast.show(m, icon: error ? "exclamationmark.triangle" : "checkmark.circle") }

    func fromFinder(_ action: MediaAction) {
        Task { [weak self] in
            do { self?.run(action, try await TextBridge.finderSelection()) }
            catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
        }
    }

    func chooseFolder() { if let u = pickFiles(folders: true, multiple: false, prompt: "Save Here").first { folder = u.path } }

    override var commands: [QoLCommand] {
        let finder: [(MediaAction, String, String)] = [(.compress, "Compress Videos in Finder Selection", "film"), (.extractAudio, "Extract Audio From Finder Selection", "waveform"),
                                                      (.convert, "Convert Pictures in Finder Selection", "photo.on.rectangle"), (.watermark, "Watermark Pictures in Finder Selection", "signature"),
                                                      (.shrink, "Shrink Pictures and PDFs in Finder Selection", "arrow.down.right.and.arrow.up.left"), (.zip, "Zip Finder Selection", "doc.zipper"),
                                                      (.unzip, "Unzip Finder Selection", "archivebox"), (.text, "Extract Text From Finder Selection", "text.viewfinder")]
        return [QoLCommand(id: "media-tools.open", title: "Media Tools…", icon: "photo.stack", keywords: ["video", "image", "gif", "zip"]) { [weak self] in self?.show() }]
            + finder.map { a, title, icon in
                QoLCommand(id: "media-tools.\(Self.verb(a))", title: title, subtitle: "Saved as new files; originals stay unchanged", icon: icon, keywords: ["finder", a.accepts]) { [weak self] in self?.fromFinder(a) }
            }
    }
    static func verb(_ a: MediaAction) -> String {
        switch a { case .compress: "compress-video"; case .edit: "edit-video"; case .extractAudio: "extract-audio"; case .gif: "make-gif"; case .convert: "convert-images"
        case .watermark: "watermark"; case .shrink: "shrink"; case .zip: "zip"; case .unzip: "unzip"; case .text: "extract-text" }
    }

    override var settingsView: AnyView? { AnyView(MediaToolsSettings(f: self)) }
}

// MARK: Views

struct MediaToolsSettings: View {
    @ObservedObject var f: MediaToolsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Window", footer: "Commands in the launcher work on the files selected in Finder; the window also accepts dropped files.") {
                Button("Open Media Tools", systemImage: "photo.stack") { f.show() }.glassButtonStyle(prominent: true).disabled(!f.isRunning)
                SettingsRow("Opens on") { Picker("", selection: $f.defaultTab) { ForEach(MediaTab.allCases, id: \.self) { Text($0.rawValue) } }.frame(width: 130) }
                SliderRow("Width", value: $f.width, in: 520...1200) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.height, in: 520...1200) { "\(Int($0)) pt" }
            }
            SettingsGroup("Output", footer: "Originals are never changed. Existing files are never replaced: a number is added instead.") {
                OutputFolderRow(f: f)
                Toggle("Keep metadata (camera, date, location) in pictures", isOn: $f.keepMetadata)
                SettingsRow("Jobs at once", detail: "Videos use at most two at a time.") { CountStepper("\(f.parallel)", value: $f.parallel, in: 1...8).frame(width: 90) }
            }
            SettingsGroup("When jobs finish") {
                SettingsRow("Show a message", detail: "Only while the window is closed.") { Toggle("", isOn: $f.notify) }
                Toggle("Show the results in Finder", isOn: $f.reveal)
            }
        }
    }
}

struct OutputFolderRow: View {
    @ObservedObject var f: MediaToolsFeature
    var body: some View {
        SettingsRow("Save to", detail: f.folder.isEmpty ? "Next to the originals" : f.folder) {
            HStack { Button("Choose…", systemImage: "folder") { f.chooseFolder() }.glassButtonStyle(); if !f.folder.isEmpty { Button("Next to Originals") { f.folder = "" }.glassButtonStyle() } }.glassGroup()
        }
    }
}

struct MediaToolsPanel: View {
    @ObservedObject var f: MediaToolsFeature; let close: () -> Void
    @State private var over = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Media Tools", symbol: "photo.stack.fill", color: .pink) { CloseButton(action: close).keyboardShortcut(.cancelAction) }
            GlassTabs(items: MediaTab.allCases, selection: $f.tab, title: \.rawValue, icon: \.symbol).accessibilityLabel("Tool").frame(maxWidth: .infinity)
            inputArea
            ScrollView { options.frame(maxWidth: .infinity, alignment: .leading).padding(14).id(f.tab).transition(.opacity.combined(with: .offset(y: 6))) }.frame(height: 300).glassCard(radius: GlassStyle.card)
                .springAnimation(value: f.tab)
            MediaJobList(f: f)
        }.padding(16)
    }

    private var inputArea: some View {
        ZStack {
            if f.inputs.isEmpty { DropZone(text: "Drop files here, click to choose, or use the Finder selection", icon: "tray.and.arrow.down", over: over).onTapGesture { add(pickFiles()) } }
            else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(f.inputs.count == 1 ? f.inputs[0].lastPathComponent : "\(f.inputs.count) files: " + f.inputs.prefix(4).map(\.lastPathComponent).joined(separator: ", ") + (f.inputs.count > 4 ? "…" : ""))
                        .lineLimit(2).font(.callout)
                    HStack { Button("Add…", systemImage: "plus") { add(pickFiles()) }.glassButtonStyle(); Button("Clear", systemImage: "xmark") { f.inputs = [] }.glassButtonStyle() }.glassGroup().controlSize(.small)
                }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .glassCard(radius: GlassStyle.card, tint: over ? .accentColor : nil)
                    .transition(.opacity)
            }
        }.frame(height: 64).onFileDrop($over, add)
            .springAnimation(value: f.inputs.isEmpty)
            .overlay(alignment: .topTrailing) {
                Button("Finder Selection", systemImage: "folder") { Task { do { add(try await TextBridge.finderSelection()) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") } } }
                    .glassButtonStyle().controlSize(.small).padding(8)
            }
    }
    private func add(_ u: [URL]) { let have = Set(f.inputs); f.inputs += u.filter { !have.contains($0) } }
    private func go(_ a: MediaAction) -> some View {
        Button(a.title) { f.run(a, f.inputs) }.disabled(f.inputs.isEmpty).glassButtonStyle(prominent: true)
    }

    @ViewBuilder private var options: some View {
        switch f.tab {
        case .video: videoOptions
        case .images:
            VStack(alignment: .leading, spacing: 8) {
                SettingsRow("Format") {
                    Picker("Format", selection: $f.convert.format) { ForEach(ImageFormat.allCases.filter(\.writable), id: \.self) { Text($0.rawValue).tag($0) } }.frame(width: 120)
                }
                if !ImageFormat.webp.writable { Text("WebP pictures can be opened and converted, but this Mac cannot write WebP.").font(.caption).foregroundStyle(.secondary) }
                ResizeRow(spec: $f.convert.resize)
                if f.convert.format.lossy { SliderRow("Quality", value: $f.convert.quality, in: 0.1...1) { "\(Int($0 * 100)) %" } }
                Toggle("Remove metadata (camera, date, location)", isOn: $f.convert.stripMetadata)
                go(.convert)
            }
        case .watermark:
            VStack(alignment: .leading, spacing: 8) {
                GlassTabs(items: [WatermarkOptions.Kind.text, .image], selection: $f.watermark.kind, title: { $0 == .text ? "Text" : "Picture" }, icon: { $0 == .text ? "textformat" : "photo" }).accessibilityLabel("Kind")
                if f.watermark.kind == .text { TextField("Watermark text", text: $f.watermark.text).textFieldStyle(.roundedBorder) }
                else {
                    HStack { Button("Choose Picture…", systemImage: "photo") { if let u = pickFiles(multiple: false).first { f.watermark.imagePath = u.path } }.glassButtonStyle(); Text(f.watermark.imagePath.isEmpty ? "None" : URL(fileURLWithPath: f.watermark.imagePath).lastPathComponent).foregroundStyle(.secondary).lineLimit(1) }
                }
                SettingsRow("Position") {
                    Picker("Position", selection: $f.watermark.position) { ForEach(WatermarkPosition.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 150)
                }
                SliderRow("Opacity", value: $f.watermark.opacity, in: 0.05...1) { "\(Int($0 * 100)) %" }
                SliderRow("Size", value: $f.watermark.scale, in: 0.05...1) { "\(Int($0 * 100)) %" }
                go(.watermark)
            }.springAnimation(value: f.watermark.kind)
        case .shrink:
            VStack(alignment: .leading, spacing: 8) {
                SliderRow("Picture quality", value: $f.shrink.quality, in: 0.2...0.95) { "\(Int($0 * 100)) %" }
                SettingsRow("Longest side") { Picker("Longest side", selection: $f.shrink.longest) { Text("Keep").tag(0); ForEach([1024, 1600, 2048, 3000, 4096], id: \.self) { Text("\($0) px").tag($0) } }.frame(width: 110) }
                SettingsRow("Pictures in PDFs") { Picker("PDF resolution", selection: $f.shrink.pdfDPI) { ForEach([72, 100, 144, 200, 300], id: \.self) { Text("\($0) dpi").tag($0) } }.frame(width: 110) }
                Text("Pictures are re-encoded in their own format. In PDFs, pictures are resampled and re-compressed as JPEG with a Quartz filter; text stays sharp. A result is kept only if it is smaller.").font(.caption).foregroundStyle(.secondary)
                go(.shrink)
            }
        case .archive:
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Put several items into one Archive.zip", isOn: $f.zipTogether)
                Text("Archives are created and opened next to the originals. Existing files and folders are never replaced.").font(.caption).foregroundStyle(.secondary)
                HStack { go(.zip); go(.unzip) }.glassGroup()
            }
        case .text:
            VStack(alignment: .leading, spacing: 8) {
                Text("Recognises text in pictures and scanned PDFs with on-device Vision and saves it as a .txt next to each file. PDFs with a text layer use it directly.").font(.caption).foregroundStyle(.secondary)
                go(.text)
            }
        }
    }

    private var videoOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Compress", symbol: "film.stack")
            HStack {
                Picker("Quality", selection: $f.compress.quality) { ForEach(VideoCompressOptions.Quality.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.frame(width: 170)
                if f.compress.quality == .target { TextField("MB", value: $f.compress.targetMB, format: .number).frame(width: 60); Text("MB") }
                Picker("Codec", selection: $f.compress.codec) { ForEach(VideoCodec.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.frame(width: 130)
                Picker("Max", selection: $f.compress.maxShortSide) { Text("Original").tag(0); ForEach([2160, 1080, 720, 480], id: \.self) { Text("\($0)p").tag($0) } }.frame(width: 130)
            }
            go(.compress)
            SectionHeader("Edit, audio and GIF", symbol: "scissors").padding(.top, 10)
            HStack {
                Text("From"); TextField("s", value: $f.edit.range.start, format: .number).frame(width: 60)
                Text("to"); TextField("end", value: $f.edit.range.end, format: .number).frame(width: 60)
                Text("s (0 = end)").foregroundStyle(.secondary)
            }
            HStack {
                Toggle("Mute", isOn: $f.edit.mute)
                Picker("Save as", selection: $f.edit.container) { ForEach(VideoEditOptions.Container.allCases, id: \.self) { Text($0 == .same ? "Same format" : $0.rawValue).tag($0) } }.frame(width: 170)
            }
            HStack {
                ValueStepper("GIF \(Int(f.gif.fps)) fps", value: $f.gif.fps, in: 2...30)
                ValueStepper("width \(f.gif.width) px", value: $f.gif.width, in: 120...1280, step: 40)
            }
            HStack { go(.edit); go(.extractAudio); Button("Make GIF") { f.gif.range = f.edit.range; f.run(.gif, f.inputs) }.disabled(f.inputs.isEmpty).glassButtonStyle(prominent: true) }.glassGroup()
        }
    }
}

struct ResizeRow: View {
    @Binding var spec: ResizeSpec
    private var mode: Binding<Int> {
        Binding(get: { switch spec { case .none: 0; case .longest: 1; case .percent: 2 } },
                set: { spec = $0 == 1 ? .longest(2048) : $0 == 2 ? .percent(50) : .none })
    }
    var body: some View {
        HStack {
            Text("Resize")
            GlassTabs(items: [0, 1, 2], selection: mode, title: { ["Keep size", "Longest side", "Percent"][$0] }).accessibilityLabel("Resize")
            switch spec {
            case .longest(let l): TextField("px", value: Binding(get: { l }, set: { spec = .longest(max(1, $0)) }), format: .number).frame(width: 70); Text("px")
            case .percent(let p): TextField("%", value: Binding(get: { p }, set: { spec = .percent(min(max(1, $0), 100)) }), format: .number).frame(width: 60); Text("%")
            case .none: EmptyView()
            }
        }
        .springAnimation(value: mode.wrappedValue)
    }
}

struct MediaJobList: View {
    @ObservedObject var f: MediaToolsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Jobs", systemImage: "square.stack.3d.up.fill").symbolRenderingMode(.hierarchical).font(.subheadline.bold()); Spacer()
                OutputFolderRow(f: f).controlSize(.small).font(.caption)
            }
            if f.jobs.isEmpty { EmptyStateView("No jobs yet", message: "Results appear here.", symbol: "square.stack.3d.up").frame(maxHeight: .infinity).transition(.opacity) }
            else {
                ScrollView {
                    VStack(spacing: 6) { ForEach(f.jobs) { j in row(j).transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity.combined(with: .scale(scale: 0.96)))) } }.glassGroup(spacing: 6)
                        // New jobs slide in from the top; progress and status changes animate.
                        .springAnimation(value: f.jobs.map(\.id))
                        .springAnimation(value: f.jobs.map(\.status.phase))
                }
                HStack { Spacer(); if f.hasActiveJobs { Button("Cancel All") { f.cancelAll() }.glassButtonStyle().transition(.opacity) }; Button("Clear Finished") { f.clearFinished() }.glassButtonStyle() }.glassGroup().controlSize(.small)
            }
        }.frame(maxHeight: .infinity).springAnimation(value: f.jobs.isEmpty).springAnimation(value: f.hasActiveJobs)
    }
    @ViewBuilder private func row(_ j: MediaJob) -> some View {
        HStack(spacing: 10) {
            // The tile turns green and bounces once when the job is done.
            IconTile(j.status.isDone ? "checkmark" : j.action.symbol, color: j.status.tint, size: 28)
                .symbolEffect(.bounce, value: j.status.isDone)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text("\(j.action.title): \(j.name)").lineLimit(1).font(.callout)
                switch j.status {
                case .queued: Text("Waiting…").font(.caption).foregroundStyle(.secondary)
                case .running:
                    HStack(spacing: 8) {
                        ProgressView(value: j.progress).controlSize(.small).springAnimation(value: j.progress, .easeOut(duration: 0.3))
                        Text(j.progress, format: .percent.precision(.fractionLength(0))).font(.caption2).monospacedDigit().foregroundStyle(.secondary).numericTransition().springAnimation(value: j.progress)
                    }
                case .done(let u, let note): Text(u.map { "\($0.lastPathComponent) — \(note)" } ?? note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                case .failed(let m): ErrorLine(m)
                case .cancelled: Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if j.isActive { Button { f.cancel(j.id) } label: { Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical).imageScale(.large) }.buttonStyle(.plain).foregroundStyle(.secondary).help("Cancel").accessibilityLabel("Cancel") }
            if case .done(let u?, _) = j.status { Button { NSWorkspace.shared.activateFileViewerSelecting([u]) } label: { Image(systemName: "magnifyingglass.circle.fill").symbolRenderingMode(.hierarchical).imageScale(.large) }.buttonStyle(.plain).foregroundStyle(Color.accentColor).help("Show in Finder").accessibilityLabel("Show in Finder") }
        }.padding(.horizontal, 10).padding(.vertical, 8).glassCard(radius: GlassStyle.control)
    }
}

extension MediaAction {
    var symbol: String {
        switch self {
        case .compress: "film.stack"; case .edit: "scissors"; case .extractAudio: "waveform"; case .gif: "photo.on.rectangle.angled"
        case .convert: "photo"; case .watermark: "signature"; case .shrink: "arrow.down.right.and.arrow.up.left"; case .zip: "doc.zipper"; case .unzip: "archivebox"; case .text: "text.viewfinder"
        }
    }
}
extension MediaJob.Status {
    var isDone: Bool { if case .done = self { true } else { false } }
    /// Which state the job is in, for animating changes between states.
    var phase: Int { switch self { case .queued: 0; case .running: 1; case .done: 2; case .failed: 3; case .cancelled: 4 } }
    var tint: Color { switch self { case .queued: .gray; case .running: .blue; case .done: .green; case .failed: .orange; case .cancelled: .gray } }
}

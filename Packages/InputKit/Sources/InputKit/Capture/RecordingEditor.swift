import SwiftUI
import AVKit
import QoLCore

@MainActor final class RecordingEditModel: ObservableObject {
    enum Format: String, CaseIterable { case mp4, gif; var title: String { self == .mp4 ? "MP4" : "GIF" } }
    let url: URL
    @Published var plan = EditPlan(duration: 0) { didSet { if plan != oldValue { planChanged(from: oldValue) } } }
    @Published private(set) var source: EditExport.Source?
    @Published private(set) var failure: String?
    @Published private(set) var time = 0.0
    @Published private(set) var isPlaying = false
    @Published var selection: TimeSpan?
    /// While drawing blur rectangles the preview shows the whole picture, without zoom.
    @Published var drawingBlur = false { didSet { if drawingBlur != oldValue { updatePreview() } } }
    @Published var format = Format.mp4
    @Published var quality: EditExport.Quality { didSet { onQuality?(quality) } }
    @Published private(set) var progress: Double?
    let player = AVPlayer()
    let hevc: Bool, gifFPS: Double, gifWidth: CGFloat
    var onQuality: ((EditExport.Quality) -> Void)?
    private var observer: Any?
    private var exportTask: Task<Void, Never>?, previewTask: Task<Void, Never>?

    init(url: URL, quality: EditExport.Quality, hevc: Bool, gifFPS: Double, gifWidth: CGFloat) {
        self.url = url; self.quality = quality; self.hevc = hevc; self.gifFPS = gifFPS; self.gifWidth = gifWidth
    }
    var duration: Double { plan.timeline.duration }

    func load() async {
        do {
            let s = try await EditExport.load(url), u = url
            guard s.duration > 0 else { throw FeatureError("The recording is empty.") }
            let clicks = await Task.detached(priority: .userInitiated) { ClickLog.read(u) }.value
            var p = EditPlan(duration: s.duration); p.clicks = clicks; p.autoZoom = !clicks.isEmpty
            source = s; plan = p
            player.replaceCurrentItem(with: AVPlayerItem(asset: s.asset)); player.actionAtItemEnd = .pause
            updatePreview()
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                MainActor.assumeIsolated { self?.tick(t.seconds) }
            }
        } catch { failure = error.localizedDescription }
    }
    func close() {
        player.pause(); if let observer { player.removeTimeObserver(observer) }; observer = nil
        exportTask?.cancel(); previewTask?.cancel(); player.replaceCurrentItem(with: nil)
    }
    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        time = t; isPlaying = player.rate != 0
        // Playback skips what is trimmed or cut, so the preview plays like the export.
        guard isPlaying, !plan.timeline.kept.contains(where: { $0.contains(t) }) else { return }
        if let n = plan.timeline.nextKept(t), n > t { seek(n) } else { player.pause(); isPlaying = false }
    }
    func togglePlay() {
        if player.rate != 0 { player.pause(); isPlaying = false; return }
        if plan.timeline.kept.first(where: { $0.contains(time) }) == nil, let s = plan.timeline.nextKept(time) ?? plan.timeline.kept.first?.start { seek(s) }
        player.play(); isPlaying = true
    }
    func seek(_ t: Double) {
        let c = min(max(t, 0), duration); time = c
        player.seek(to: CMTime(seconds: c, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Edits

    func setStart() { plan.timeline.start = min(time, plan.timeline.end - EditTimeline.minimum * 10) }
    func setEnd() { plan.timeline.end = max(time, plan.timeline.start + EditTimeline.minimum * 10) }
    func cutSelection() { if let s = selection { plan.timeline.cut(s); selection = nil } }
    func removeCut(_ c: TimeSpan) { plan.timeline.cuts.removeAll { $0 == c } }
    func resetTrim() { plan.timeline.start = 0; plan.timeline.end = duration }
    /// A new blur covers the selected time, or the next three seconds.
    func addBlur(_ unit: CGRect) {
        let r = unit.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !r.isNull, r.width > 0.005, r.height > 0.005 else { return }
        plan.blurs.append(BlurRegion(rect: r, span: selection ?? TimeSpan(time, min(duration, time + 3))))
    }
    func removeBlur(_ id: UUID) { plan.blurs.removeAll { $0.id == id } }

    private func planChanged(from old: EditPlan) {
        // Trimming and cutting do not change how frames look; the preview keeps the whole recording.
        if plan.untrimmed != old.untrimmed { updatePreview() }
    }
    private func updatePreview() {
        previewTask?.cancel()
        guard let s = source else { return }
        var p = plan.untrimmed
        if drawingBlur { p.autoZoom = false }
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, let item = self.player.currentItem else { return }
            item.videoComposition = EditExport.videoComposition(p, size: EditExport.renderSize(s.size, .hd1080), fps: s.fps, duration: s.duration, track: s.video.trackID)
            if self.player.rate == 0 { self.seek(self.time) } // redraws the paused frame
        }
    }

    // MARK: Export

    var isExporting: Bool { exportTask != nil }
    func export() {
        guard let s = source, exportTask == nil else { return }
        guard plan.timeline.outputDuration > 0 else { Toast.show("Nothing is left after trimming and cutting.", icon: "exclamationmark.triangle"); return }
        player.pause()
        let fmt = format, out = FinderFiles.uniqueURL(in: url.deletingLastPathComponent(), base: url.deletingPathExtension().lastPathComponent + " Edited", ext: fmt.rawValue) { FileManager.default.fileExists(atPath: $0.path) }
        let p = plan, q = quality, hevc = hevc, fps = gifFPS, w = gifWidth
        progress = 0
        let report: @Sendable (Double) -> Void = { [weak self] v in DispatchQueue.main.async { MainActor.assumeIsolated { if self?.exportTask != nil { self?.progress = v } } } }
        exportTask = Task { [weak self] in
            do {
                switch fmt {
                case .mp4: try await EditExport.mp4(s, p, quality: q, hevc: hevc, to: out, progress: report)
                case .gif: try await EditExport.gif(s, p, fps: fps, maxWidth: w, to: out, progress: report)
                }
                try Task.checkCancellation()
                NSWorkspace.shared.activateFileViewerSelecting([out])
            } catch {
                // An unfinished file is of no use; it goes to the Trash.
                if FileManager.default.fileExists(atPath: out.path) { _ = await Task.detached { SafeFiles.trash([out]) }.value }
                if !Task.isCancelled, !(error is CancellationError) { Toast.show("Export failed: \(error.localizedDescription)", icon: "exclamationmark.triangle") }
            }
            self?.exportTask = nil; self?.progress = nil
        }
    }
    func cancelExport() { exportTask?.cancel() }
}

enum TimeText {
    static func precise(_ s: Double) -> String {
        let tenths = Int((max(0, s) * 10).rounded()), m = tenths / 600, r = tenths % 600
        return "\(m):" + (r < 100 ? "0" : "") + "\(r / 10).\(r % 10)"
    }
}

struct RecordingEditorView: View {
    @ObservedObject var m: RecordingEditModel
    var body: some View {
        if let f = m.failure {
            EmptyStateView("The recording cannot be edited", message: f, symbol: "exclamationmark.triangle").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if m.source == nil {
            ProgressView("Opening…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                // The video is shown as it is: no glass over or behind it.
                ZStack { PlayerSurface(player: m.player); BlurOverlay(m: m) }.background(Color.black).frame(minHeight: 260)
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Button { m.togglePlay() } label: { Image(systemName: m.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 15)).frame(width: 22, height: 22).contentTransition(.symbolEffect(.replace)) }
                            .glassButtonStyle(prominent: true).buttonBorderShape(.circle).controlSize(.large)
                            .keyboardShortcut(.space, modifiers: []).accessibilityLabel(m.isPlaying ? "Pause" : "Play")
                        Text("\(TimeText.precise(m.time)) / \(TimeText.precise(m.duration))").monospacedDigit().numericTransition().foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 8) {
                            Button { m.setStart() } label: { Label("Start Here", systemImage: "arrow.right.to.line") }.help("Trim everything before the playhead")
                            Button { m.setEnd() } label: { Label("End Here", systemImage: "arrow.left.to.line") }.help("Trim everything after the playhead")
                            Button { m.cutSelection() } label: { Label("Cut Selection", systemImage: "scissors") }.disabled(m.selection == nil).help("Drag across the timeline to select, then cut it out")
                        }
                        .glassButtonStyle().glassGroup(spacing: 8)
                        Toggle(isOn: $m.drawingBlur) { Label("Blur", systemImage: "drop.halffull").pulsing(m.drawingBlur) }.toggleStyle(.button).tint(.orange)
                            .glassButtonStyle(prominent: m.drawingBlur)
                            .help("Drag over the video to blur that area for the selected time, or the next 3 seconds")
                    }
                    EditTimelineBar(m: m).frame(height: 54)
                    HStack(spacing: 6) {
                        Text("Kept \(TimeText.precise(m.plan.timeline.outputDuration))").font(.caption).monospacedDigit().numericTransition().foregroundStyle(.secondary)
                        if m.plan.timeline.start > 0 || m.plan.timeline.end < m.duration {
                            chip("Trim \(TimeText.precise(m.plan.timeline.start))–\(TimeText.precise(m.plan.timeline.end))") { m.resetTrim() }.transition(.scale(scale: 0.85).combined(with: .opacity))
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(m.plan.timeline.cuts, id: \.start) { c in chip("Cut \(TimeText.precise(c.start))–\(TimeText.precise(c.end))") { m.removeCut(c) }.transition(.scale(scale: 0.85).combined(with: .opacity)) }
                                ForEach(m.plan.blurs) { b in chip("Blur \(TimeText.precise(b.span.start))–\(TimeText.precise(b.span.end))") { m.removeBlur(b.id) }.transition(.scale(scale: 0.85).combined(with: .opacity)) }
                            }
                        }
                    }
                    .springAnimation(value: m.plan.timeline.cuts.count + m.plan.blurs.count)
                    .springAnimation(value: m.plan.timeline.start > 0 || m.plan.timeline.end < m.duration)
                    HStack(spacing: 10) {
                        Toggle("Automatic zoom", isOn: $m.plan.autoZoom).toggleStyle(.switch).disabled(m.plan.clicks.isEmpty)
                            .help(m.plan.clicks.isEmpty ? "No clicks were noted while this was recorded" : "Zooms in towards each click made while recording")
                        Text(m.plan.clicks.isEmpty ? "No clicks recorded" : "\(m.plan.clicks.count) clicks").font(.caption).monospacedDigit().numericTransition().foregroundStyle(.secondary)
                        Slider(value: $m.plan.zoom.scale, in: 1.25...3) { Text("Zoom") }.labelsHidden().frame(width: 110).disabled(!m.plan.autoZoom)
                        Text(String(format: "%.1f×", m.plan.zoom.scale)).monospacedDigit().numericTransition().font(.caption).frame(width: 34)
                        Spacer()
                        if let p = m.progress {
                            ProgressView(value: p).frame(width: 140)
                            Text("\(Int(p * 100))%").monospacedDigit().numericTransition().font(.caption).frame(width: 36)
                            Button("Cancel") { m.cancelExport() }.glassButtonStyle()
                        } else {
                            GlassTabs(selection: $m.format, items: RecordingEditModel.Format.allCases.map { ($0, $0.title, nil) }).fixedSize().accessibilityLabel("Format")
                            if m.format == .mp4 {
                                Picker("Quality", selection: $m.quality) { ForEach(EditExport.Quality.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().frame(width: 120)
                            } else { Text("\(Int(m.gifFPS)) fps, \(Int(m.gifWidth)) px").font(.caption).foregroundStyle(.secondary) }
                            Button { m.export() } label: { Label("Export…", systemImage: "square.and.arrow.up") }.glassButtonStyle(prominent: true).keyboardShortcut("e")
                        }
                    }
                }
                .padding(14)
                .springAnimation(value: m.progress == nil)
                .springAnimation(value: m.format)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        }
    }
    private func chipColor(_ t: String) -> Color { t.hasPrefix("Blur") ? .orange : t.hasPrefix("Cut") ? .pink : .accentColor }
    private func chip(_ t: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(t).font(.caption).monospacedDigit()
            Button { Motion.animate(remove) } label: { Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical) }.buttonStyle(.pressable).foregroundStyle(.secondary).accessibilityLabel("Remove \(t)")
        }
        .padding(.leading, 9).padding(.trailing, 5).padding(.vertical, 4)
        // A tinted tag rather than glass: most chips sit in a scroll view, where glass would be clipped.
        .background(chipColor(t).opacity(0.16), in: .capsule)
        .overlay(Capsule().strokeBorder(chipColor(t).opacity(0.3), lineWidth: 0.5))
    }
}

private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView { let v = AVPlayerView(); v.player = player; v.controlsStyle = .none; v.videoGravity = .resizeAspect; return v }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

/// Shows and draws blur rectangles while Blur is on.
private struct BlurOverlay: View {
    @ObservedObject var m: RecordingEditModel
    @State private var drag: CGRect?
    var body: some View {
        GeometryReader { g in
            let video = AVMakeRect(aspectRatio: m.source?.size ?? CGSize(width: 16, height: 9), insideRect: CGRect(origin: .zero, size: g.size))
            if m.drawingBlur {
                ZStack(alignment: .topLeading) {
                    Color.white.opacity(0.001)
                    ForEach(m.plan.blurs.filter { $0.span.contains(m.time) }) { b in
                        let r = Self.view(b.rect, in: video)
                        Rectangle().strokeBorder(Color.orange, lineWidth: 2).background(Color.orange.opacity(0.15)).frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                        Button { m.removeBlur(b.id) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.white, .orange) }.buttonStyle(.pressable)
                            .offset(x: r.maxX - 9, y: r.minY - 9).accessibilityLabel("Remove blur")
                    }
                    if let d = drag { Rectangle().strokeBorder(Color.orange, style: StrokeStyle(lineWidth: 2, dash: [5, 3])).frame(width: d.width, height: d.height).offset(x: d.minX, y: d.minY) }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 3).onChanged { v in drag = Geo.rect(v.startLocation, v.location).intersection(video) }
                    .onEnded { _ in if let d = drag, !d.isNull { m.addBlur(Self.unit(d, in: video)) }; drag = nil })
            }
        }
    }
    /// Top-left view coordinates to 0…1 with the origin at the bottom left, and back.
    static func unit(_ r: CGRect, in v: CGRect) -> CGRect {
        CGRect(x: (r.minX - v.minX) / v.width, y: 1 - (r.maxY - v.minY) / v.height, width: r.width / v.width, height: r.height / v.height)
    }
    static func view(_ u: CGRect, in v: CGRect) -> CGRect {
        CGRect(x: v.minX + u.minX * v.width, y: v.minY + (1 - u.maxY) * v.height, width: u.width * v.width, height: u.height * v.height)
    }
}

/// Kept time in colour, removed time grey; drag the handles to trim, drag elsewhere to select, click to move the playhead.
private struct EditTimelineBar: View {
    @ObservedObject var m: RecordingEditModel
    private enum Drag { case start, end, select(Double) }
    @State private var drag: Drag?
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height, d = max(m.duration, 0.001)
            let x = { (t: Double) in CGFloat(t / d) * w }
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: GlassStyle.control, style: .continuous).fill(Color.secondary.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: GlassStyle.control, style: .continuous).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                ForEach(Array(m.plan.timeline.kept.enumerated()), id: \.offset) { _, k in
                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.accentColor.opacity(0.45).gradient).frame(width: max(1, x(k.end) - x(k.start)), height: h - 14).offset(x: x(k.start), y: 7)
                }
                if let s = m.selection { Rectangle().fill(Color.yellow.opacity(0.35)).frame(width: max(1, x(s.end) - x(s.start)), height: h).offset(x: x(s.start)) }
                ForEach(m.plan.blurs) { b in Capsule().fill(Color.orange).frame(width: max(3, x(b.span.end) - x(b.span.start)), height: 4).offset(x: x(b.span.start), y: h - 5) }
                ForEach(Array(m.plan.clicks.enumerated()), id: \.offset) { _, c in Rectangle().fill(Color.primary.opacity(0.6)).frame(width: 1, height: 6).offset(x: x(c.time), y: 0) }
                ForEach([m.plan.timeline.start, m.plan.timeline.end], id: \.self) { t in
                    Capsule().fill(Color.accentColor).frame(width: 6, height: h).offset(x: x(t) - 3)
                }
                Capsule().fill(Color.red).frame(width: 2, height: h).shadow(color: .red.opacity(0.4), radius: 2).offset(x: x(m.time) - 1)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let t = min(max(Double(v.location.x / max(w, 1)) * d, 0), d)
                if drag == nil {
                    let s0 = Double(v.startLocation.x / max(w, 1)) * d
                    if abs(x(m.plan.timeline.start) - v.startLocation.x) < 8 { drag = .start }
                    else if abs(x(m.plan.timeline.end) - v.startLocation.x) < 8 { drag = .end }
                    else { drag = .select(s0) }
                }
                switch drag {
                case .start: m.plan.timeline.start = min(t, m.plan.timeline.end - 0.1); m.seek(m.plan.timeline.start)
                case .end: m.plan.timeline.end = max(t, m.plan.timeline.start + 0.1); m.seek(m.plan.timeline.end)
                case .select(let s0): if abs(v.translation.width) >= 3 { m.selection = TimeSpan(s0, t) }
                case nil: break
                }
            }.onEnded { v in
                if case .select = drag, abs(v.translation.width) < 3 { m.selection = nil; m.seek(Double(v.location.x / max(w, 1)) * d) }
                drag = nil
            })
            .accessibilityElement().accessibilityLabel("Timeline").accessibilityValue("Playhead at \(TimeText.precise(m.time))")
            .accessibilityAdjustableAction { dir in m.seek(m.time + (dir == .increment ? 1 : -1)) }
        }
    }
}

/// Closes the editor's player and export with its window.
final class EditorWindowDelegate: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?
    func windowWillClose(_ n: Notification) { let c = onClose; onClose = nil; c?() }
}

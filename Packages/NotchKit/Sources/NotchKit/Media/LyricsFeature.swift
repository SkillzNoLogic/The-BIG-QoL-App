import SwiftUI
import Combine
import QoLCore

@MainActor
final class LyricsFeature: Feature {
    enum Status: Equatable { case idle, loading, synced, plain(String), missing, instrumental, failed(String) }
    @Published private(set) var status = Status.idle
    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var current: Int?
    @Setting("lyrics.offset") var offset = 0.0
    @Setting("lyrics.inNotch") var inNotch = true
    @Setting("lyrics.notchColor") var notchColor = Accent.automatic
    @Setting("lyrics.notchSize") var notchSize = 12.5
    @Setting("lyrics.pageSize") var pageSize = 17.0
    @Setting("lyrics.alignment") var alignment = LyricAlignment.leading
    /// Clicking a line on the Lyrics tab jumps there in the song.
    @Setting("lyrics.tapSeeks") var tapSeeks = true
    /// Shows untimed lyrics when a song has no timed ones.
    @Setting("lyrics.plain") var showPlain = true
    private var bag = Set<AnyCancellable>()
    private var task: Task<Void, Never>?
    private var timer: Timer?
    private var key = ""
    private var cache: [String: LRCLibTrack?] = [:]

    init() {
        super.init(FeatureInfo(id: "lyrics", title: "Lyrics", summary: "Shows the line being sung under the notch. Sends title, artist, album and length to lrclib.net.",
                               icon: "quote.bubble", category: .notch, keywords: ["karaoke", "song text", "music"],
                               limitations: "Needs Now Playing. Not every song has timed lyrics, and video titles in browsers often do not match a song."))
    }
    private var player: NowPlayingFeature? { FeatureRegistry.shared.feature(NowPlayingFeature.self) }

    override func start() throws {
        guard let p = player else { throw FeatureError("Now Playing is not available.") }
        p.$media.receive(on: DispatchQueue.main).sink { [weak self] m in self?.changed(m) }.store(in: &bag)
        p.detail = { [weak self] in self?.notchRow() }
    }
    override func stop() {
        bag = []; task?.cancel(); task = nil; timer?.invalidate(); timer = nil
        player?.detail = nil
        key = ""; lines = []; current = nil; status = .idle
    }

    private func changed(_ m: MediaInfo) {
        if m.trackKey != key {
            key = m.trackKey; lines = []; current = nil; task?.cancel()
            if m.title.isEmpty { status = .idle } else { load(m) }
        }
        tick()
    }

    private func load(_ m: MediaInfo) {
        let k = m.trackKey
        if let hit = cache[k] { apply(hit); return }
        status = .loading
        task = Task { [weak self] in
            do {
                // Skipping through songs must not send one request each.
                try await Task.sleep(for: .milliseconds(600))
                let t = try await Self.fetch(m)
                guard let self, !Task.isCancelled, self.key == k else { return }
                if self.cache.count > 100 { self.cache = [:] }
                self.cache[k] = .some(t); self.apply(t)
            } catch {
                guard let self, !Task.isCancelled, self.key == k else { return }
                self.status = .failed(error.localizedDescription)
            }
        }
    }
    func retry() { if let m = player?.media, !m.title.isEmpty { load(m) } }

    static func url(_ path: String, _ q: [(String, String)]) -> URL? {
        var c = URLComponents(string: "https://lrclib.net/api/\(path)")
        c?.queryItems = q.map { URLQueryItem(name: $0, value: $1) }
        // "+" would be read as a space by the server.
        let q = c?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        c?.percentEncodedQuery = q
        return c?.url
    }
    static func fetch(_ m: MediaInfo) async throws -> LRCLibTrack? {
        let title = LRCLibTrack.clean(m.title)
        var exact: LRCLibTrack?
        if !m.artist.isEmpty, m.duration > 0,
           let u = url("get", [("track_name", title), ("artist_name", m.artist), ("album_name", m.album), ("duration", String(Int(m.duration.rounded())))]) {
            exact = try? await HTTP.json(u)
        }
        if exact?.syncedLyrics != nil || exact?.instrumental == true { return exact }
        guard let u = url("search", m.artist.isEmpty ? [("q", title)] : [("track_name", title), ("artist_name", m.artist)]) else { return exact }
        let found: [LRCLibTrack] = try await HTTP.json(u)
        return LRCLibTrack.best(found, duration: m.duration) ?? exact
    }
    func apply(_ t: LRCLibTrack?) {
        guard let t else { status = .missing; return }
        let parsed = LRC.parse(t.syncedLyrics ?? "")
        if !parsed.isEmpty { lines = parsed; status = .synced; tick() }
        else if t.instrumental == true { status = .instrumental }
        else if let p = t.plainLyrics, !p.isEmpty { status = .plain(p) } else { status = .missing }
    }

    /// Sleeps until exactly the next line instead of polling.
    private func tick() {
        timer?.invalidate(); timer = nil
        guard !lines.isEmpty, let m = player?.media else { return }
        let pos = m.position() + offset, i = LRC.index(lines, at: pos)
        if i != current { withAnimation(Motion.content) { current = i }; player?.refreshActivity() }
        guard m.playing else { return }
        let next = (i ?? -1) + 1
        guard next < lines.count else { return }
        timer = Timer.scheduledTimer(withTimeInterval: max(0.03, lines[next].time - pos) / (m.rate > 0 ? m.rate : 1), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }
    func nudge(_ d: Double) { offset = ((offset + d) * 10).rounded() / 10; tick() }
    func jump(to l: LyricLine) { player?.perform(.seek(max(0, l.time - offset))) }

    private func notchRow() -> (CGSize, AnyView)? {
        guard inNotch, let i = current, lines.indices.contains(i), !lines[i].text.isEmpty else { return nil }
        let text = lines[i].text, tint = notchColor.color(player?.accent ?? .white), size = notchSize.clamped(9...18)
        let w = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width + 8
        return (CGSize(width: min(max(200, w), 420), height: (size * 2.08).rounded()), AnyView(
            Text(text).font(.system(size: size, weight: .semibold)).foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.75)
                .padding(.bottom, 6).id(i).transition(.push(from: .bottom).combined(with: .opacity))))
    }

    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "lyrics.page", title: "Lyrics", icon: "quote.bubble.fill", size: .page) { LyricsPage(f: self) }] }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "lyrics.show", title: "Show Lyrics", icon: "quote.bubble") { NotchFeature.show(tab: "lyrics.page") }]
    }
    override var settingsView: AnyView? { AnyView(LyricsSettings(f: self)) }
}

private struct LyricsSettings: View {
    @ObservedObject var f: LyricsFeature
    @ObservedObject private var reg = FeatureRegistry.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if NowPlayingFeature.shared == nil { StatusStrip("Turn on Now Playing to use lyrics.", symbol: "exclamationmark.triangle", color: .orange) }
            SettingsGroup("Under the notch") {
                SwitchRow("Show the current line under the notch", isOn: $f.inNotch)
                if f.inNotch {
                    AccentRow("Colour", selection: $f.notchColor, automatic: NowPlayingFeature.shared?.accent ?? .white, automaticHelp: "Same as Now Playing")
                    SliderRow("Text size", value: $f.notchSize, in: 10...16) { String(format: "%.1f pt", $0) }
                }
            }
            SettingsGroup("Lyrics tab") {
                SliderRow("Text size", value: $f.pageSize, in: 12...28) { "\(Int($0)) pt" }
                ChoiceRow("Alignment", LyricAlignment.allCases, selection: $f.alignment) { $0.title }
                SwitchRow("Click a line to jump there", isOn: $f.tapSeeks)
                SwitchRow("Show lyrics without timing", detail: "Some songs only have plain text. Off shows nothing for them.", isOn: $f.showPlain)
            }
            SettingsGroup("Timing", footer: "Positive values show lines earlier. Lyrics come from lrclib.net, a free community library.") {
                SliderRow("Timing", value: $f.offset, in: -5...5) { String(format: "%+.1f s", $0) }
            }
        }
    }
}

enum LyricAlignment: String, Codable, CaseIterable, Identifiable {
    case leading, center
    var id: String { rawValue }
    var title: String { self == .leading ? "Left" : "Centre" }
    var horizontal: HorizontalAlignment { self == .leading ? .leading : .center }
    var text: TextAlignment { self == .leading ? .leading : .center }
    var frame: Alignment { self == .leading ? .leading : .center }
}

struct LyricsPage: View {
    @ObservedObject var f: LyricsFeature
    var body: some View {
        switch f.status {
        case .idle: EmptyHint(icon: "quote.bubble", title: "Nothing playing", detail: "Lyrics appear when a song starts.")
        case .loading: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .missing: EmptyHint(icon: "text.badge.xmark", title: "No lyrics found", detail: "lrclib.net does not have this track.")
        case .instrumental: EmptyHint(icon: "pianokeys", title: "Instrumental")
        case .failed(let e):
            VStack(spacing: 8) { EmptyHint(icon: "wifi.exclamationmark", title: "Could not load lyrics", detail: e).fixedSize(horizontal: false, vertical: true); Button("Try again", action: f.retry).buttonStyle(PillButtonStyle()) }.frame(maxHeight: .infinity)
        case .plain where !f.showPlain: EmptyHint(icon: "text.badge.xmark", title: "No timed lyrics", detail: "Turn on “Show lyrics without timing” to read the plain text.")
        case .plain(let t): ScrollView { Text(t).font(.system(size: (f.pageSize * 0.82).rounded(), weight: .medium)).foregroundStyle(Ink.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity) }.scrollIndicators(.never)
        case .synced: synced
        }
    }
    private var synced: some View {
        ScrollViewReader { p in
            ScrollView {
                LazyVStack(alignment: f.alignment.horizontal, spacing: (f.pageSize * 0.53).rounded()) {
                    ForEach(Array(f.lines.enumerated()), id: \.offset) { i, l in
                        Button { f.jump(to: l) } label: {
                            Text(l.text.isEmpty ? "♪" : l.text).font(.system(size: f.pageSize, weight: .bold)).multilineTextAlignment(f.alignment.text)
                                .foregroundStyle(i == f.current ? Ink.primary : i < (f.current ?? -1) ? Color.white.opacity(0.25) : Color.white.opacity(0.42))
                                // The sung line comes forward as the list slides up; the others recede.
                                .scaleEffect(i == f.current || Motion.reduced ? 1 : 0.94, anchor: f.alignment == .center ? .center : .leading)
                                .blur(radius: i == f.current || Motion.reduced ? 0 : 0.5)
                                .frame(maxWidth: .infinity, alignment: f.alignment.frame).contentShape(.rect)
                        }.buttonStyle(.plain).allowsHitTesting(f.tapSeeks).id(i)
                    }
                }.padding(.vertical, 90).padding(.trailing, 60).padding(.leading, f.alignment == .center ? 60 : 0)
            }
            .scrollIndicators(.never)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.22), .init(color: .black, location: 0.75), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            .onAppear { p.scrollTo(f.current ?? 0, anchor: .center) }
            .onChange(of: f.current) { _, i in withAnimation(Motion.reduced ? nil : .spring(response: 0.5, dampingFraction: 0.9)) { p.scrollTo(i ?? 0, anchor: .center) } }
            .overlay(alignment: .trailing) {
                VStack(spacing: 4) {
                    GlyphButton("plus", "Show lines earlier", size: 22) { f.nudge(0.2) }
                    Text(String(format: "%+.1f", f.offset)).font(.system(size: 10, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(Ink.secondary).counting(f.offset)
                    GlyphButton("minus", "Show lines later", size: 22) { f.nudge(-0.2) }
                }
            }
        }
    }
}

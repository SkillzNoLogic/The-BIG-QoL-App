import SwiftUI
import AppKit
import QoLCore

/// Finds Now Playing and Lyrics each time the registry changes, so turning them on or off updates an open window.
struct FloatingPlayerRoot: View {
    @ObservedObject var f: FloatingPlayerFeature
    @ObservedObject private var reg = FeatureRegistry.shared
    var body: some View { FloatingPlayerView(f: f, music: f.music, lyrics: f.lyrics) }
}

struct FloatingPlayerView: View {
    @ObservedObject var f: FloatingPlayerFeature
    let music: NowPlayingFeature?
    let lyrics: LyricsFeature?

    var body: some View {
        ZStack {
            PlayerBackground(translucent: f.translucent)
            WindowDragArea()
            Group {
                if let music { Content(f: f, m: music, lyrics: lyrics) }
                else {
                    VStack(spacing: 6) {
                        EmptyHint(icon: "music.note", title: "Now Playing is off", detail: "Turn on Now Playing to use the floating player.")
                        WindowButtons(f: f)
                    }.padding(12)
                }
            }
        }
        .clipShape(.rect(cornerRadius: f.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: f.cornerRadius, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .environment(\.colorScheme, .dark).foregroundStyle(Ink.primary)
    }

    private struct Content: View {
        @ObservedObject var f: FloatingPlayerFeature
        @ObservedObject var m: NowPlayingFeature
        let lyrics: LyricsFeature?
        var body: some View {
            if f.mode == .compact { compact } else { expanded }
        }

        private var compact: some View {
            GeometryReader { g in
                HStack(spacing: 12) {
                    Button(action: m.artworkClicked) { ArtworkView(image: m.artwork, size: min(g.size.height - 24, 120), shape: m.artShape) }
                        .buttonStyle(PressStyle()).accessibilityLabel(m.artClick.title).disabled(m.media.title.isEmpty)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .top, spacing: 6) {
                            TrackTitle(m: m, size: 13)
                            Spacer(minLength: 0)
                            WindowButtons(f: f)
                        }
                        if let lyrics, f.compactLyric, g.size.height >= 118 { CompactLyric(l: lyrics, tint: m.accent) }
                        Spacer(minLength: 0)
                        if !m.media.title.isEmpty {
                            HStack(spacing: 10) {
                                TransportButtons(f: m, size: 22)
                                Scrubber(f: m).padding(.top, 10)
                            }
                        }
                    }
                }.padding(12)
            }
        }

        private var expanded: some View {
            VStack(spacing: 10) {
                HStack {
                    VisualiserBars(playing: m.media.playing && m.visualiser, color: m.accent).frame(width: 18, height: 12).padding(.leading, 4)
                    Spacer()
                    WindowButtons(f: f)
                }
                if m.media.title.isEmpty {
                    EmptyHint(icon: "music.note", title: "Nothing playing", detail: m.sourceNote ?? "Start something in any player or browser and it appears here.").frame(maxHeight: 220)
                } else {
                    HStack(spacing: 14) {
                        Button(action: m.artworkClicked) { ArtworkView(image: m.artwork, size: 108, shape: m.artShape).shadow(color: m.accent.opacity(0.3), radius: 16) }
                            .buttonStyle(PressStyle()).accessibilityLabel(m.artClick.title)
                        VStack(alignment: .leading, spacing: 8) {
                            TrackTitle(m: m, size: 15, lines: 2)
                            if f.artistLinks { ArtistButtons(f: f, artist: m.media.artist) }
                        }
                        Spacer(minLength: 0)
                    }
                    Scrubber(f: m)
                    HStack {
                        GlyphButton("shuffle", "Shuffle", size: 24, tint: m.media.shuffled == true ? m.accent : Ink.secondary, filled: false) { m.perform(.shuffle(m.media.shuffled != true)) }
                            .opacity(m.canShuffle ? 1 : 0).disabled(!m.canShuffle)
                        Spacer(); TransportButtons(f: m, size: 30); Spacer()
                        Color.clear.frame(width: 24, height: 24)
                    }
                    if f.showVolume {
                        HStack(spacing: 8) {
                            Image(systemName: "speaker.fill").font(.system(size: 10)).foregroundStyle(Ink.tertiary)
                            LevelBar(value: m.volume, height: 4, label: m.volumeLabel) { v, _ in m.setVolumeLive(v) }
                            Image(systemName: "speaker.wave.3.fill").font(.system(size: 10)).foregroundStyle(Ink.tertiary)
                        }.help(m.volumeLabel)
                    }
                }
                PanePicker(f: f, tint: m.accent)
                Group {
                    switch f.pane {
                    case .lyrics:
                        if let lyrics { LyricsPage(f: lyrics) }
                        else { EmptyHint(icon: "quote.bubble", title: "Lyrics are off", detail: "Turn on Lyrics to see synced lyrics here. They come from lrclib.net.") }
                    case .upNext: UpNextList(f: f)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 12)
        }
    }
}

private struct TrackTitle: View {
    @ObservedObject var m: NowPlayingFeature
    var size: CGFloat
    var lines = 1
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(m.media.title.isEmpty ? "Nothing playing" : m.media.title).font(.system(size: size, weight: .bold)).lineLimit(lines)
                .foregroundStyle(m.media.title.isEmpty ? Ink.secondary : Ink.primary)
            if !m.media.artist.isEmpty || !m.media.album.isEmpty {
                Text([m.media.artist, m.media.album].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: size - 2)).foregroundStyle(Ink.secondary).lineLimit(1)
            }
        }
    }
}

/// The line being sung, and the next one dimmed.
private struct CompactLyric: View {
    @ObservedObject var l: LyricsFeature
    var tint: Color
    var body: some View {
        if l.status == .synced {
            let t = LyricFocus.make(l.lines, index: l.current).text(l.lines)
            VStack(alignment: .leading, spacing: 0) {
                Text(t.current.isEmpty ? "♪" : t.current).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint).lineLimit(1)
                    .id(l.current ?? -1).transition(.push(from: .bottom).combined(with: .opacity))
                if !t.next.isEmpty { Text(t.next).font(.system(size: 11)).foregroundStyle(Ink.tertiary).lineLimit(1) }
            }.clipped()
        }
    }
}

private struct WindowButtons: View {
    @ObservedObject var f: FloatingPlayerFeature
    var body: some View {
        HStack(spacing: 4) {
            GlyphButton(f.mode == .compact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                        f.mode == .compact ? "Expand" : "Make compact", size: 20, tint: Ink.secondary, filled: false) {
                f.setMode(f.mode == .compact ? .expanded : .compact)
            }
            GlyphButton("xmark", "Close floating player", size: 20, tint: Ink.secondary, filled: false) { f.close() }
        }
    }
}

private struct ArtistButtons: View {
    let f: FloatingPlayerFeature
    let artist: String
    var body: some View {
        if !artist.isEmpty {
            HStack(spacing: 5) {
                ForEach(ArtistLinks.Service.allCases, id: \.self) { s in
                    Button { f.openArtist(s) } label: { Text(s.rawValue) }
                        .buttonStyle(PillButtonStyle()).help("Search for \(artist) in \(s.rawValue)")
                }
            }
        }
    }
}

private struct PanePicker: View {
    @ObservedObject var f: FloatingPlayerFeature
    var tint: Color
    var body: some View {
        HStack(spacing: 6) {
            item(.lyrics, "Lyrics", "quote.bubble")
            item(.upNext, "Up Next", "list.bullet")
            Spacer()
        }
    }
    private func item(_ p: FloatingPlayerFeature.Pane, _ title: String, _ icon: String) -> some View {
        Button { f.setPane(p) } label: { Label(title, systemImage: icon) }
            .buttonStyle(PillButtonStyle(tint: f.pane == p ? tint : .white, prominent: f.pane == p))
            .accessibilityAddTraits(f.pane == p ? .isSelected : [])
    }
}

struct UpNextList: View {
    @ObservedObject var f: FloatingPlayerFeature
    var body: some View {
        content.onAppear { f.refreshQueueIfShown() }
    }
    @ViewBuilder private var content: some View {
        switch f.queue {
        case .idle, .loading: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsConsent:
            VStack(spacing: 10) {
                EmptyHint(icon: "list.bullet", title: "See what plays next",
                          detail: "This app asks Music for the tracks after the current one. macOS will ask once whether it may control Music. It only reads the playlist and never changes playback.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Show Up Next", action: f.allowUpNext).buttonStyle(PillButtonStyle(tint: Ink.green, prominent: true))
            }.frame(maxHeight: .infinity)
        case .noList: EmptyHint(icon: "dot.radiowaves.left.and.right", title: "No list to show", detail: "Music has no playlist for what is playing now, for example a radio station.")
        case .unavailable(let why): EmptyHint(icon: "list.bullet", title: "Up Next is not available", detail: why)
        case .failed(let e):
            VStack(spacing: 8) {
                EmptyHint(icon: "exclamationmark.triangle", title: "Could not read the queue", detail: e).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Try again") { f.loadQueue(force: true) }.buttonStyle(PillButtonStyle())
                    if e.contains("Automation") { Button("Open Settings", action: f.openAutomationSettings).buttonStyle(PillButtonStyle()) }
                }
            }.frame(maxHeight: .infinity)
        case .loaded(let q): list(q)
        }
    }
    private func list(_ q: UpNextQueue) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(q.source.isEmpty ? "From Music" : "From \(q.source)").notchCaption().lineLimit(1)
                if q.shuffled { Image(systemName: "shuffle").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.orange).help("Shuffle is on: Music plays these in another order.") }
                Spacer()
                GlyphButton("arrow.clockwise", "Refresh Up Next", size: 20, tint: Ink.secondary, filled: false) { f.loadQueue(force: true) }
            }
            if q.shuffled { Text("Shuffle is on, so Music plays these in another order.").font(.system(size: 10.5)).foregroundStyle(Ink.tertiary) }
            if q.tracks.isEmpty { EmptyHint(icon: "flag.checkered", title: "Nothing after this track") }
            else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(q.tracks) { t in
                            HStack(spacing: 10) {
                                Text("\(t.id + 1)").font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(Ink.tertiary).frame(width: 20, alignment: .trailing)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(t.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                    Text([t.artist, t.album].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(Ink.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if t.duration > 0 { Text(t.duration.clock).font(.system(size: 11, design: .rounded)).monospacedDigit().foregroundStyle(Ink.tertiary) }
                            }.padding(.vertical, 5).padding(.horizontal, 6)
                        }
                    }
                }.scrollIndicators(.never)
            }
        }
    }
}

private struct PlayerBackground: View {
    var translucent: Bool
    var body: some View {
        if translucent { ZStack { VisualEffect(); Color.black.opacity(0.35) } }
        else { Color(white: 0.09) }
    }
}

/// Blurs what is behind the window.
private struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Empty parts of the window move it; controls on top keep their clicks.
private struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with e: NSEvent) { window?.performDrag(with: e) }
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ v: DragView, context: Context) {}
}

/// In the notch's Now Playing widget, while the floating player is on.
struct PopOutButton: View {
    @ObservedObject private var reg = FeatureRegistry.shared
    var size: CGFloat = 22
    var body: some View {
        if let f = FloatingPlayerFeature.shared {
            GlyphButton("pip.exit", "Pop out player", size: size, tint: Ink.secondary, filled: false) { f.open() }
        }
    }
}

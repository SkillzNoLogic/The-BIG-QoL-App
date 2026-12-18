import SwiftUI
import QoLCore
import AppKit

struct ArtworkView: View {
    let image: NSImage?
    var size: CGFloat
    var shape = ArtShape.rounded
    var body: some View {
        // A new cover cross-fades over the old one instead of popping in.
        let key = image.map(ObjectIdentifier.init)
        ZStack {
            Group {
                if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                else {
                    ZStack {
                        LinearGradient(colors: [Color(white: 0.28), Color(white: 0.16)], startPoint: .top, endPoint: .bottom)
                        Image(systemName: "music.note").font(.system(size: size * 0.42, weight: .medium)).foregroundStyle(Ink.secondary)
                    }
                }
            }
            .frame(width: size, height: size)
            .id(key)
            .transition(.opacity.combined(with: .scale(scale: 1.04)))
        }
        .frame(width: size, height: size).clipShape(.rect(cornerRadius: size * shape.radius, style: .continuous))
        .springAnimation(value: key, Motion.gentle)
        .springAnimation(value: shape, Motion.snappy)
        .accessibilityHidden(true)
    }
}

/// Decorative bars. Core Animation moves them in the window server, so the app itself stays idle.
struct VisualiserBars: NSViewRepresentable {
    var playing: Bool
    var color: Color
    var count = 4

    func makeNSView(context: Context) -> BarsView { BarsView(count: count) }
    func updateNSView(_ v: BarsView, context: Context) { v.set(playing: playing && !Motion.reduced, color: NSColor(color)) }

    final class BarsView: NSView {
        private let bars: [CALayer]
        private var playing = false
        init(count: Int) {
            bars = (0..<count).map { _ in CALayer() }
            super.init(frame: .zero)
            wantsLayer = true
            bars.forEach { layer?.addSublayer($0) }
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            let n = CGFloat(bars.count), w = bounds.width / (n * 1.7 - 0.7)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for (i, b) in bars.enumerated() {
                b.bounds = CGRect(x: 0, y: 0, width: w, height: bounds.height); b.cornerRadius = w / 2
                b.position = CGPoint(x: (CGFloat(i) * 1.7 + 0.5) * w, y: bounds.midY)
                b.transform = CATransform3DMakeScale(1, Self.rest[i % Self.rest.count], 1)
            }
            CATransaction.commit()
        }
        private static let rest: [CGFloat] = [0.35, 0.7, 0.5, 0.3]
        func set(playing p: Bool, color: NSColor) {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            bars.forEach { $0.backgroundColor = color.cgColor }
            CATransaction.commit()
            guard p != playing else { return }
            playing = p; animate()
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); animate() }
        private func animate() {
            for (i, b) in bars.enumerated() {
                b.removeAnimation(forKey: "dance")
                guard playing, window != nil else { continue }
                let a = CAKeyframeAnimation(keyPath: "transform.scale.y")
                a.values = [[0.3, 0.9, 0.45, 1, 0.3], [0.8, 0.35, 1, 0.5, 0.8], [0.5, 1, 0.3, 0.75, 0.5], [0.95, 0.5, 0.8, 0.28, 0.95]][i % 4]
                a.duration = [0.9, 1.1, 0.8, 1.25][i % 4]; a.repeatCount = .infinity; a.calculationMode = .cubic
                a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
                b.add(a, forKey: "dance")
            }
        }
    }
}

struct TransportButtons: View {
    @ObservedObject var f: NowPlayingFeature
    var size: CGFloat = 30
    var body: some View {
        HStack(spacing: size * 0.35) {
            GlyphButton("backward.fill", "Previous track", size: size, filled: false) { f.perform(.previous) }
            GlyphButton(f.media.playing ? "pause.fill" : "play.fill", f.media.playing ? "Pause" : "Play", size: size * 1.25) { f.perform(.playPause) }
            GlyphButton("forward.fill", "Next track", size: size, filled: false) { f.perform(.next) }
        }
    }
}

struct Scrubber: View {
    @ObservedObject var f: NowPlayingFeature
    @State private var drag: Double?
    var body: some View {
        TimelineView(.periodic(from: .now, by: f.media.playing ? 0.5 : 3600)) { t in
            let m = f.media, pos = drag.map { $0 * m.duration } ?? m.position(at: t.date)
            VStack(spacing: 2) {
                LevelBar(value: m.duration > 0 ? pos / m.duration : 0, color: f.accent, label: "Position", onChange: m.duration > 0 ? { v, done in
                    if done { f.perform(.seek(v * m.duration)); drag = nil } else { drag = v }
                } : nil)
                HStack {
                    Text(pos.clock); Spacer(); if m.duration > 0 { Text(f.showRemaining ? "-" + (m.duration - pos).clock : m.duration.clock) }
                }.font(.system(size: 10, weight: .medium, design: .rounded)).monospacedDigit().foregroundStyle(Ink.tertiary)
            }
        }
    }
}

struct NowPlayingTile: View {
    @ObservedObject var f: NowPlayingFeature
    var body: some View {
        if f.media.title.isEmpty { EmptyHint(icon: "music.note", title: "Nothing playing") }
        else {
            HStack(spacing: 14) {
                Button(action: f.artworkClicked) { ArtworkView(image: f.artwork, size: 92, shape: f.artShape) }.buttonStyle(PressStyle()).accessibilityLabel(f.artClick.title)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .top, spacing: 4) { Text(f.media.title).notchTitle().lineLimit(1).contentTransition(.opacity); Spacer(minLength: 0); PopOutButton(size: 18) }
                    Text(f.media.artist).notchCaption().lineLimit(1).contentTransition(.opacity)
                    Spacer(minLength: 0)
                    TransportButtons(f: f, size: 26).frame(maxWidth: .infinity)
                }
                .springAnimation(value: f.media.title, Motion.gentle)
            }
        }
    }
}

struct NowPlayingPage: View {
    @ObservedObject var f: NowPlayingFeature
    var body: some View {
        if f.media.title.isEmpty {
            EmptyHint(icon: "music.note", title: "Nothing playing", detail: f.sourceNote ?? "Start something in any player or browser and it appears here.")
        } else {
            HStack(spacing: 22) {
                Button(action: f.artworkClicked) {
                    ArtworkView(image: f.artwork, size: 196, shape: f.artShape).shadow(color: f.accent.opacity(0.28), radius: 22)
                    .scaleEffect(f.media.playing || Motion.reduced ? 1 : 0.94).springAnimation(value: f.media.playing)
                }.buttonStyle(PressStyle()).accessibilityLabel(f.artClick.title)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.media.title).font(.system(size: 18, weight: .bold)).lineLimit(2).contentTransition(.opacity)
                            Text([f.media.artist, f.showAlbum ? f.media.album : ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 12.5)).foregroundStyle(Ink.secondary).lineLimit(1).contentTransition(.opacity)
                        }
                        .springAnimation(value: f.media.title, Motion.gentle)
                        Spacer()
                        PopOutButton()
                        VisualiserBars(playing: f.media.playing && f.visualiser, color: f.accent, count: 4).frame(width: 22, height: 18)
                    }
                    Spacer(minLength: 8)
                    Scrubber(f: f)
                    Spacer(minLength: 8)
                    HStack {
                        GlyphButton("shuffle", "Shuffle", size: 26, tint: f.media.shuffled == true ? f.accent : Ink.secondary, filled: false) { f.perform(.shuffle(f.media.shuffled != true)) }
                            .opacity(f.canShuffle && f.showShuffle ? 1 : 0).disabled(!f.canShuffle || !f.showShuffle)
                        Spacer(); TransportButtons(f: f, size: 34); Spacer()
                        Color.clear.frame(width: 26, height: 26)
                    }
                    if f.showVolume {
                        Spacer(minLength: 8)
                        HStack(spacing: 8) {
                            Image(systemName: "speaker.fill").font(.system(size: 10)).foregroundStyle(Ink.tertiary)
                            LevelBar(value: f.volume, height: 4, label: f.volumeLabel) { v, _ in f.setVolumeLive(v) }
                            Image(systemName: "speaker.wave.3.fill").font(.system(size: 10)).foregroundStyle(Ink.tertiary)
                        }.help(f.volumeLabel)
                    }
                }.padding(.vertical, 8)
            }
        }
    }
}

extension NowPlayingFeature {
    /// While dragging, at most ten changes a second reach the player.
    func setVolumeLive(_ v: Double) {
        if appVolume == nil { SystemAudio.setVolume(v); objectWillChange.send(); return }
        volumeThrottle.call { [weak self] in self?.perform(.volume(v)) }
    }
}

@MainActor final class Throttle {
    private let interval: Double
    private var last = Date.distantPast
    private var pending: DispatchWorkItem?
    init(_ i: Double) { interval = i }
    /// Runs now or at the end of the interval; the latest call wins.
    func call(_ f: @escaping @MainActor () -> Void) {
        pending?.cancel()
        let wait = interval - Date().timeIntervalSince(last)
        if wait <= 0 { last = Date(); f(); return }
        let w = DispatchWorkItem { [weak self] in self?.last = Date(); f() }
        pending = w; DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: w)
    }
}

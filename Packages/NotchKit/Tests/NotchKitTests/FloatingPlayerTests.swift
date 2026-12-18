import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

@MainActor final class FloatingPlayerTests: XCTestCase {
    private let lines = [LyricLine(time: 5, text: "One"), LyricLine(time: 10, text: ""), LyricLine(time: 12, text: "  "), LyricLine(time: 15, text: "Two"), LyricLine(time: 20, text: "Three")]

    func testLyricFocusAtTime() {
        XCTAssertEqual(LyricFocus.at(lines, time: 0), LyricFocus(current: nil, next: 0), "before the first line the first one is next")
        XCTAssertEqual(LyricFocus.at(lines, time: 5), LyricFocus(current: 0, next: 3), "gaps are skipped for the next line")
        XCTAssertEqual(LyricFocus.at(lines, time: 11), LyricFocus(current: 1, next: 3))
        XCTAssertEqual(LyricFocus.at(lines, time: 17), LyricFocus(current: 3, next: 4))
        XCTAssertEqual(LyricFocus.at(lines, time: 999), LyricFocus(current: 4, next: nil))
        XCTAssertEqual(LyricFocus.at(lines, time: 4, offset: 1.5).current, 0, "a positive offset shows lines earlier")
        XCTAssertEqual(LyricFocus.at(lines, time: 6, offset: -2).current, nil)
        XCTAssertEqual(LyricFocus.at([], time: 3), LyricFocus())
        XCTAssertEqual(LyricFocus.make(lines, index: 42), LyricFocus(current: nil, next: 0), "a stale index is ignored")
        let t = LyricFocus.at(lines, time: 11).text(lines)
        XCTAssertEqual(t.current, "♪"); XCTAssertEqual(t.next, "Two")
        XCTAssertEqual(LyricFocus.at(lines, time: 0).text(lines).current, "")
    }

    static func sample(_ tracks: [[String]], playlist: String = "Road Trip", shuffle: String = "false") -> String {
        let fs = String(UpNext.fieldSeparator), rs = String(UpNext.recordSeparator)
        return (["playlist", playlist, shuffle].joined(separator: fs) + rs) + tracks.map { $0.joined(separator: fs) + rs }.joined() + "\n"
    }

    func testQueueParsing() throws {
        let out = Self.sample([["Harbour Lights", "The Quiet Hours", "Low Tide", "214"], ["Second", "", "", "187,0"], ["broken", "row"], ["Third", "A", "B", "x"]], shuffle: "true")
        guard case .queue(let q)? = UpNext.parse(out) else { return XCTFail("not parsed") }
        XCTAssertEqual(q.source, "Road Trip"); XCTAssertTrue(q.shuffled)
        XCTAssertEqual(q.tracks.map(\.title), ["Harbour Lights", "Second", "Third"], "short records are skipped")
        XCTAssertEqual(q.tracks.map(\.duration), [214, 187, 0])
        XCTAssertEqual(q.tracks[0].artist, "The Quiet Hours"); XCTAssertEqual(q.tracks[0].album, "Low Tide")
        XCTAssertEqual(q.tracks.map(\.id), [0, 1, 3], "ids are positions, unique")
        guard case .queue(let empty)? = UpNext.parse(Self.sample([])) else { return XCTFail() }
        XCTAssertEqual(empty.tracks, []); XCTAssertFalse(empty.shuffled)
        guard case .queue(let many)? = UpNext.parse(Self.sample((0..<40).map { ["t\($0)", "a", "b", "1"] })) else { return XCTFail() }
        XCTAssertEqual(many.tracks.count, UpNext.limit)
        XCTAssertEqual(UpNext.parse("none\n"), .noList)
        for s in ["not running\n", "stopped", ""] { XCTAssertEqual(UpNext.parse(s), .notRunning, s) }
        XCTAssertNil(UpNext.parse("execution error: something"))
        XCTAssertTrue(UpNext.musicScript.contains("is running then"), "must never launch Music")
        for verb in ["playpause", "next track", "previous track", "set player", "activate", "launch"] { XCTAssertFalse(UpNext.musicScript.contains(verb), "reads only: \(verb)") }
    }

    func testQueueErrorsAndPlayers() {
        XCTAssertTrue(UpNext.explain("29:120: execution error: Not authorised to send Apple events to Music. (-1743)", app: "Music").contains("Automation"))
        XCTAssertTrue(UpNext.explain("(-1712)", app: "Music").contains("in time"))
        XCTAssertEqual(UpNext.explain("", app: "Music"), "Music did not share its queue.")
        XCTAssertNil(UpNext.unsupported("com.apple.Music"))
        XCTAssertTrue(UpNext.unsupported("com.spotify.client")!.contains("Spotify"))
        XCTAssertNotNil(UpNext.unsupported("com.google.Chrome")); XCTAssertNotNil(UpNext.unsupported(""))
    }

    func testArtistLinks() throws {
        let a = try XCTUnwrap(ArtistLinks.urls("AC/DC & Friends", .appleMusic))
        XCTAssertEqual(a.app.absoluteString, "music://music.apple.com/search?term=AC%2FDC%20%26%20Friends")
        XCTAssertEqual(a.web.host, "music.apple.com")
        let s = try XCTUnwrap(ArtistLinks.urls(" Sigur Rós ", .spotify))
        XCTAssertEqual(s.app.absoluteString, "spotify:search:Sigur%20R%C3%B3s")
        XCTAssertEqual(s.web.absoluteString, "https://open.spotify.com/search/Sigur%20R%C3%B3s")
        XCTAssertNil(ArtistLinks.urls("  ", .spotify))
    }

    func testPlacementPerDisplay() throws {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 949), side = CGRect(x: 1512, y: -400, width: 2560, height: 1410)
        var p = PlayerPlacement()
        let first = p.frame(.compact, display: "A", visible: laptop)
        XCTAssertEqual(first.size, PlayerPlacement.defaultSize(.compact))
        XCTAssertEqual(first.maxX, laptop.maxX - PlayerPlacement.margin); XCTAssertEqual(first.maxY, laptop.maxY - PlayerPlacement.margin)

        p.remember(CGRect(x: 200, y: 600, width: 360, height: 120), .compact, display: "A", visible: laptop)
        XCTAssertEqual(p.frame(.compact, display: "A", visible: laptop), CGRect(x: 200, y: 600, width: 360, height: 120))
        p.remember(CGRect(x: 1600, y: 0, width: 400, height: 600), .expanded, display: "B", visible: side)
        XCTAssertEqual(p.frame(.expanded, display: "B", visible: side), CGRect(x: 1600, y: 0, width: 400, height: 600), "negative display origins work")
        XCTAssertEqual(p.frame(.compact, display: "A", visible: laptop).origin, CGPoint(x: 200, y: 600), "each display keeps its own place")
        // The top edge is what is remembered, so the expanded size opens below the same top.
        XCTAssertEqual(p.frame(.expanded, display: "A", visible: laptop).maxY, 720)

        // A smaller display later: pulled back on screen and shrunk to fit.
        let small = CGRect(x: 0, y: 0, width: 300, height: 500)
        let f = p.frame(.expanded, display: "B", visible: small)
        XCTAssertTrue(small.contains(f), "\(f)")

        let data = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(PlayerPlacement.self, from: data), p)
    }

    func testClampAndResize() {
        let v = CGRect(x: 0, y: 25, width: 1000, height: 700)
        XCTAssertEqual(PlayerPlacement.clamp(CGRect(x: -50, y: 900, width: 300, height: 100), to: v), CGRect(x: 0, y: 625, width: 300, height: 100))
        XCTAssertEqual(PlayerPlacement.clamp(CGRect(x: 900, y: 0, width: 300, height: 100), to: v), CGRect(x: 700, y: 25, width: 300, height: 100))
        XCTAssertEqual(PlayerPlacement.clamp(CGRect(x: 10, y: 10, width: 3000, height: 3000), to: v), v)
        XCTAssertEqual(PlayerPlacement.clamp(CGRect(x: 5, y: 5, width: 10, height: 10), to: .zero), CGRect(x: 5, y: 5, width: 10, height: 10), "no screen: unchanged")
        let r = PlayerPlacement.resized(CGRect(x: 100, y: 500, width: 340, height: 118), to: CGSize(width: 360, height: 580), visible: v)
        XCTAssertEqual(r.maxY, 618); XCTAssertEqual(r.minX, 100)
        let low = PlayerPlacement.resized(CGRect(x: 100, y: 30, width: 340, height: 118), to: CGSize(width: 360, height: 580), visible: v)
        XCTAssertEqual(low.minY, 25, "kept on screen when there is no room below")
        var p = PlayerPlacement(); p.setSize(CGSize(width: 10, height: 9999), .compact)
        XCTAssertEqual(p.compact, CGSize(width: PlayerPlacement.minSize(.compact).width, height: PlayerPlacement.maxSize(.compact).height))
    }

    func testNothingRunsWhileClosed() throws {
        let f = FloatingPlayerFeature()
        XCTAssertTrue(f.commands.allSatisfy { $0.id.hasPrefix("floating-player.") })
        XCTAssertFalse(f.info.enabledByDefault)
        try f.start()
        XCTAssertFalse(f.isOpen); XCTAssertEqual(f.queue, .idle)
        f.open(); XCTAssertTrue(f.isOpen)
        f.close(); XCTAssertFalse(f.isOpen); XCTAssertEqual(f.queue, .idle)
        f.open(); f.stop(); XCTAssertFalse(f.isOpen, "stop closes the window")
    }

    func testRender() throws {
        guard Render.folder != nil else { throw XCTSkip("set NOTCH_RENDER") }
        Fake.clear()
        let music = NowPlayingFeature(), lyrics = LyricsFeature(), f = FloatingPlayerFeature()
        try RenderShellTests.playing(music)
        lyrics.apply(LRCLibTrack(syncedLyrics: (0..<20).map { String(format: "[00:%02d.00]", $0 * 4 + 2) + ["Lanterns on the water", "Drifting out of sight", "We count the quiet hours", "Till the morning light"][$0 % 4] }.joined(separator: "\n")))
        let queue = Self.sample([["Harbour Lights", "The Quiet Hours", "Low Tide", "201"], ["Salt and Cedar", "The Quiet Hours", "Low Tide", "243"], ["Northbound", "Mira Vale", "Paper Maps", "188"], ["Slow Signal", "The Quiet Hours", "Low Tide", "276"]])
        guard case .queue(let q)? = UpNext.parse(queue) else { return XCTFail() }
        let backdrop = LinearGradient(colors: [Color(red: 0.35, green: 0.5, blue: 0.75), Color(red: 0.85, green: 0.62, blue: 0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
        func shot(_ name: String, _ size: CGSize, _ lyr: LyricsFeature?) throws {
            try Render.png(ZStack { backdrop; FloatingPlayerView(f: f, music: music, lyrics: lyr).frame(width: size.width, height: size.height) }.frame(width: size.width + 40, height: size.height + 40),
                           CGSize(width: size.width + 40, height: size.height + 40), "floating-player-\(name)")
        }
        f.translucent = false
        f.setMode(.compact); try shot("compact", PlayerPlacement.defaultSize(.compact), lyrics)
        try shot("compact-tall", CGSize(width: 380, height: 150), lyrics)
        f.setMode(.expanded); f.setPane(.lyrics); try shot("expanded-lyrics", PlayerPlacement.defaultSize(.expanded), lyrics)
        try shot("expanded-lyrics-off", PlayerPlacement.defaultSize(.expanded), nil)
        f.setPane(.upNext); f.inject(.loaded(q)); try shot("expanded-up-next", PlayerPlacement.defaultSize(.expanded), lyrics)
        f.inject(.needsConsent); try shot("expanded-consent", PlayerPlacement.defaultSize(.expanded), lyrics)
        f.inject(.unavailable(UpNext.unsupported("com.spotify.client")!)); try shot("expanded-spotify", PlayerPlacement.defaultSize(.expanded), lyrics)
        f.mode = .compact; f.pane = .lyrics
        Fake.clear()
    }
}

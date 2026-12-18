import XCTest
import PDFKit
import QoLCore
@testable import NotchKit

/// Basket, pinned and watched folders, zip/unzip and shrinking. Everything happens in a temporary folder.
@MainActor final class ShelfExtrasTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws { dir = FileManager.default.temporaryDirectory.appendingPathComponent("notchkit-extras-\(UUID())").resolvingSymlinksInPath(); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    @discardableResult
    func file(_ n: String, _ s: String = "x") throws -> URL { let u = dir.appendingPathComponent(n); try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try s.write(to: u, atomically: true, encoding: .utf8); return u }
    func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }
    func names(_ d: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).sorted() }

    // MARK: Shake detection

    struct Rng { var s: UInt64; mutating func next() -> CGFloat { s = s &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(s >> 33) / CGFloat(1 << 31) * 2 - 1 } }
    /// Samples at 120 Hz along a path given as a function of time.
    func shook(_ seconds: Double, _ path: (Double) -> CGPoint) -> Bool {
        var d = ShakeDetector()
        return stride(from: 0.0, through: seconds, by: 1 / 120).contains { d.move(path($0), at: 1000 + $0) }
    }
    /// Back and forth along `dir` with `amp` points either side, `hz` full swings a second.
    func swing(_ t: Double, amp: CGFloat, hz: Double, dir: CGVector, start: CGPoint = CGPoint(x: 500, y: 400)) -> CGPoint {
        // Triangle wave: straight strokes with sharp ends, like a hand shaking a file.
        let phase = (t * hz).truncatingRemainder(dividingBy: 1), tri = CGFloat(phase < 0.5 ? phase * 4 - 1 : 3 - phase * 4)
        return CGPoint(x: start.x + dir.dx * amp * tri, y: start.y + dir.dy * amp * tri)
    }

    func testShakeIsDetectedInAnyDirection() {
        XCTAssertTrue(shook(1) { self.swing($0, amp: 50, hz: 4, dir: CGVector(dx: 1, dy: 0)) }, "left-right")
        XCTAssertTrue(shook(1) { self.swing($0, amp: 50, hz: 4, dir: CGVector(dx: 0, dy: 1)) }, "up-down")
        XCTAssertTrue(shook(1) { self.swing($0, amp: 50, hz: 4, dir: CGVector(dx: 0.7, dy: -0.7)) }, "diagonal")
        // A real hand wobbles across the shake and samples are uneven.
        var r = Rng(s: 7)
        XCTAssertTrue(shook(1.2) { t in let p = self.swing(t, amp: 45, hz: 3.5, dir: CGVector(dx: 0.95, dy: 0.3)); return CGPoint(x: p.x + r.next() * 3, y: p.y + r.next() * 6) }, "noisy shake")
        // Also while moving across the screen.
        XCTAssertTrue(shook(1) { t in let p = self.swing(t, amp: 50, hz: 4, dir: CGVector(dx: 1, dy: 0)); return CGPoint(x: p.x + t * 200, y: p.y - t * 150) }, "shake while travelling")
        // Fires once, then starts over.
        var d = ShakeDetector(), hits = 0
        for t in stride(from: 0.0, through: 0.4, by: 1 / 120) where d.move(swing(t, amp: 50, hz: 4, dir: CGVector(dx: 1, dy: 0)), at: t) { hits += 1 }
        XCTAssertEqual(hits, 1)
    }

    func testNormalDragsAreNotShakes() {
        XCTAssertFalse(shook(2) { CGPoint(x: 100 + $0 * 600, y: 300 + $0 * 200) }, "straight drag")
        XCTAssertFalse(shook(2) { t in CGPoint(x: 500 + 60 * cos(t * 2 * .pi * 2.5), y: 400 + 60 * sin(t * 2 * .pi * 2.5)) }, "fast circles")
        XCTAssertFalse(shook(3) { t in CGPoint(x: 500 + 150 * cos(t * 2 * .pi * 0.6), y: 400 + 90 * sin(t * 2 * .pi * 0.6)) }, "slow ellipse")
        XCTAssertFalse(shook(3) { self.swing($0, amp: 80, hz: 0.6, dir: CGVector(dx: 1, dy: 0)) }, "slow back and forth")
        XCTAssertFalse(shook(2) { self.swing($0, amp: 2, hz: 8, dir: CGVector(dx: 1, dy: 0)) }, "tremble")
        // Overshoot and correct once: two reversals.
        XCTAssertFalse(shook(1) { t in CGPoint(x: t < 0.3 ? 100 + t * 1000 : t < 0.5 ? 400 - (t - 0.3) * 500 : 300 + (t - 0.5) * 300, y: 500) }, "one correction")
        // A quick rectangle: every turn is a right angle, never a reversal.
        XCTAssertFalse(shook(2) { t in
            let s = CGFloat((t * 8).truncatingRemainder(dividingBy: 4)), f = s - s.rounded(.down)
            switch Int(s) { case 0: return CGPoint(x: f * 100, y: 0); case 1: return CGPoint(x: 100, y: f * 100); case 2: return CGPoint(x: 100 - f * 100, y: 100); default: return CGPoint(x: 0, y: 100 - f * 100) }
        }, "fast rectangle")
        var r = Rng(s: 3)
        XCTAssertFalse(shook(3) { t in CGPoint(x: 200 + t * 300 + r.next() * 4, y: 300 + r.next() * 4) }, "jittery straight drag")
    }

    // MARK: Watched folders

    typealias E = FolderScan.Entry
    func testWatchedFolderIgnoresPartialDownloadsAndWaitsForFilesToSettle() {
        var s = FolderScan()
        s.prime(["old.pdf": E(size: 10, modified: 1)])
        XCTAssertEqual(s.scan(["old.pdf": E(size: 10, modified: 1)]), [], "what was there before is not new")
        let downloading: [String: E] = ["old.pdf": E(size: 10, modified: 1), "Unconfirmed 1.crdownload": E(size: 100, modified: 2), "movie.mp4.download": E(size: 0, modified: 2),
                                        "paper.pdf": E(size: 0, modified: 2), "paper.pdf.part": E(size: 500, modified: 2), ".com.google.Chrome.x": E(size: 1, modified: 2), "~$report.docx": E(size: 1, modified: 2),
                                        "shot.png": E(size: 300, modified: 3)]
        XCTAssertEqual(s.scan(downloading), [], "nothing has settled yet")
        var again = downloading; again["Unconfirmed 1.crdownload"]?.size = 900; again["paper.pdf.part"]?.size = 900
        XCTAssertEqual(s.scan(again), ["shot.png"], "the screenshot stopped changing; the downloads are ignored")
        // Downloads finish: renamed to their real names.
        var done: [String: E] = ["old.pdf": E(size: 10, modified: 1), "shot.png": E(size: 300, modified: 3), "setup.dmg": E(size: 900, modified: 4), "paper.pdf": E(size: 900, modified: 4), "movie.mp4": E(size: 50, modified: 4)]
        XCTAssertEqual(s.scan(done), [])
        done["movie.mp4"] = E(size: 80, modified: 5)
        XCTAssertEqual(s.scan(done), ["paper.pdf", "setup.dmg"], "still growing: not yet")
        XCTAssertEqual(s.scan(done), ["movie.mp4"])
        XCTAssertEqual(s.scan(done), [], "reported once")
        XCTAssertFalse(s.hasPending)
        // A file that comes and goes before it settles is never reported; one that is removed and comes back is new again.
        XCTAssertEqual(s.scan(done.merging(["blip.txt": E(size: 1, modified: 6)]) { a, _ in a }), [])
        done["shot.png"] = nil
        XCTAssertEqual(s.scan(done), []); XCTAssertFalse(s.hasPending)
        done["shot.png"] = E(size: 300, modified: 7); _ = s.scan(done)
        XCTAssertEqual(s.scan(done), ["shot.png"])
        for n in ["a.crdownload", "a.DOWNLOAD", "b.part", "c.opdownload", "d.tmp", ".DS_Store", ".Screenshot 2026.png"] { XCTAssertTrue(FolderScan.isPartial(n), n) }
        for n in ["report.pdf", "part.txt", "download.zip", "Screenshot 2026.png"] { XCTAssertFalse(FolderScan.isPartial(n), n) }
    }

    func testDebounce() {
        var d = Debounce(delay: 0.5, maxWait: 2)
        XCTAssertNil(d.deadline); XCTAssertFalse(d.due(at: 100))
        d.event(at: 0); d.event(at: 0.3); d.event(at: 0.6)
        XCTAssertEqual(d.deadline, 1.1); XCTAssertFalse(d.due(at: 1.0)); XCTAssertTrue(d.due(at: 1.1))
        d.fired(); XCTAssertNil(d.deadline)
        // A folder that never stops changing is still looked at.
        for t in stride(from: 10.0, through: 20, by: 0.2) { d.event(at: t) }
        XCTAssertEqual(d.deadline, 12)
    }

    /// The real watcher on a temporary folder.
    func testFolderWatcherReportsFinishedFilesInOneBatch() throws {
        let watched = dir.appendingPathComponent("Downloads"); try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try "old".write(to: watched.appendingPathComponent("before.txt"), atomically: true, encoding: .utf8)
        final class Box: @unchecked Sendable { let q = DispatchQueue(label: "box"); var batches: [[String]] = []; var all: [String] { q.sync { batches.flatMap { $0 } } } }
        let box = Box()
        let w = FolderWatcher(url: watched, delay: 0.15, maxWait: 1, settle: 0.25) { u in box.q.sync { box.batches.append(u.map(\.lastPathComponent).sorted()) } }
        w.start(); defer { w.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        for n in ["a.txt", "b.txt", "c.txt", "big.iso.crdownload", ".hidden"] { try "new".write(to: watched.appendingPathComponent(n), atomically: false, encoding: .utf8) }
        let end = Date().addingTimeInterval(5)
        while box.all.count < 3, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(box.q.sync { box.batches }, [["a.txt", "b.txt", "c.txt"]])
        // The download finishes.
        try FileManager.default.moveItem(at: watched.appendingPathComponent("big.iso.crdownload"), to: watched.appendingPathComponent("big.iso"))
        let end2 = Date().addingTimeInterval(5)
        while box.all.count < 4, Date() < end2 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(box.all.last, "big.iso")
        XCTAssertFalse(box.all.contains("before.txt"))
    }

    // MARK: Names

    func testUniqueNamesNeverOverwrite() throws {
        try file("a.txt", "original"); try file("a 2.txt"); try file("x.tar.gz"); try file("noext")
        XCTAssertEqual(ShelfStore.free("a.txt", in: dir).lastPathComponent, "a 3.txt")
        XCTAssertEqual(ShelfStore.free("b.txt", in: dir).lastPathComponent, "b.txt")
        XCTAssertEqual(ShelfStore.free("x.tar.gz", in: dir).lastPathComponent, "x 2.tar.gz")
        XCTAssertEqual(ShelfStore.free("noext", in: dir).lastPathComponent, "noext 2")
        XCTAssertEqual(ShelfStore.free("a/b:c.txt", in: dir).lastPathComponent, "a-b-c.txt")
        XCTAssertEqual(ShelfStore.free("", in: dir).lastPathComponent, "Untitled")
        let c1 = try ShelfStore.claim("a.txt", in: dir), c2 = try ShelfStore.claim("a.txt", in: dir), d1 = try ShelfStore.claim("a.txt", in: dir, directory: true)
        XCTAssertEqual([c1, c2, d1].map(\.lastPathComponent), ["a 3.txt", "a 4.txt", "a 5.txt"])
        let copied = try ShelfStore.copy(dir.appendingPathComponent("a.txt"), into: dir)
        XCTAssertEqual(copied.lastPathComponent, "a 6.txt")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: copied, encoding: .utf8), "original")
    }

    // MARK: Zip and unzip

    func testUnzipPlan() throws {
        XCTAssertEqual(try ShelfStore.unzipPlan(entries: ["Proj/", "Proj/a.txt", "Proj/sub/b.txt"]), .beside("Proj", folder: true))
        XCTAssertEqual(try ShelfStore.unzipPlan(entries: ["Proj/a.txt", "__MACOSX/Proj/._a.txt"]), .beside("Proj", folder: true))
        XCTAssertEqual(try ShelfStore.unzipPlan(entries: ["a.txt"]), .beside("a.txt", folder: false))
        XCTAssertEqual(try ShelfStore.unzipPlan(entries: ["a.txt", "b.txt"]), .newFolder)
        XCTAssertEqual(try ShelfStore.unzipPlan(entries: []), .newFolder)
        XCTAssertThrowsError(try ShelfStore.unzipPlan(entries: ["ok.txt", "../../evil"]))
        XCTAssertThrowsError(try ShelfStore.unzipPlan(entries: ["/etc/evil"]))
    }

    func testZipAndUnzipInPlace() async throws {
        let s = ShelfStore(folder: dir.appendingPathComponent("shelf")), work = dir.appendingPathComponent("work")
        try file("work/Proj/a.txt", "A"); try file("work/Proj/sub/b.txt", "B"); try file("work/note.txt", "N")
        let proj = work.appendingPathComponent("Proj")
        let z1 = try await s.zip([proj]), z2 = try await s.zip([proj])
        XCTAssertEqual([z1, z2].map(\.lastPathComponent), ["Proj.zip", "Proj 2.zip"])
        XCTAssertEqual(z1.deletingLastPathComponent().path, work.path, "next to the original")
        XCTAssertFalse(s.items.last?.owned ?? true, "an archive among the user's files is the user's")
        // Expanding where "Proj" exists: a new folder, nothing touched.
        try "changed".write(to: proj.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let x1 = try await s.unzip(z1)
        XCTAssertEqual(x1.lastPathComponent, "Proj 2")
        XCTAssertEqual(try String(contentsOf: x1.appendingPathComponent("Proj/sub/b.txt"), encoding: .utf8), "B")
        XCTAssertEqual(try String(contentsOf: proj.appendingPathComponent("a.txt"), encoding: .utf8), "changed", "never overwritten")
        // Elsewhere the single folder comes out right next to the archive.
        let other = dir.appendingPathComponent("other"); try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let moved = other.appendingPathComponent("Proj.zip"); try FileManager.default.copyItem(at: z1, to: moved)
        let x2 = try await s.unzip(moved)
        XCTAssertEqual(x2.path, other.appendingPathComponent("Proj").path)
        XCTAssertEqual(try String(contentsOf: x2.appendingPathComponent("a.txt"), encoding: .utf8), "A")
        XCTAssertEqual(names(other), ["Proj", "Proj.zip"])
        // Several files: one archive next to the first.
        let z3 = try await s.zip([work.appendingPathComponent("note.txt"), proj.appendingPathComponent("a.txt")])
        XCTAssertEqual(z3.path, work.appendingPathComponent("Archive.zip").path)
        let x3 = try await s.unzip(z3)
        XCTAssertEqual(names(x3), ["a.txt", "note.txt"])
        XCTAssertEqual(s.items.count, 6)
    }

    // MARK: Shrinking

    func image(_ w: Int, _ h: Int, alpha: Bool, noise: Bool) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        let p = ctx.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var r = Rng(s: 42)
        for i in 0..<(w * h) {
            let x = i % w, y = i / w
            let n = noise ? Int((r.next() + 1) * 40) : 0
            p[i * 4] = UInt8((x * 255 / w + n) & 255); p[i * 4 + 1] = UInt8((y * 255 / h + n) & 255); p[i * 4 + 2] = UInt8(128 + n / 2); p[i * 4 + 3] = alpha ? UInt8(x * 255 / w) : 255
        }
        return ctx.makeImage()!
    }
    func write(_ img: CGImage, _ name: String, _ type: CFString, quality: Double? = nil) -> URL {
        let u = dir.appendingPathComponent(name), d = CGImageDestinationCreateWithURL(u as CFURL, type, 1, nil)!
        CGImageDestinationAddImage(d, img, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }); CGImageDestinationFinalize(d)
        return u
    }
    func size(_ u: URL) -> Int64 { Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }

    func testShrinkKeepsOnlySmallerCopies() throws {
        XCTAssertTrue(Shrinker.worthKeeping(95, original: 100)); XCTAssertFalse(Shrinker.worthKeeping(96, original: 100))
        XCTAssertFalse(Shrinker.worthKeeping(0, original: 100)); XCTAssertFalse(Shrinker.worthKeeping(150, original: 100))

        let photo = write(image(1600, 1200, alpha: false, noise: true), "Photo.png", "public.png" as CFString)
        let before = try Data(contentsOf: photo)
        let small = try XCTUnwrap(try Shrinker.shrink(photo, into: dir))
        XCTAssertEqual(small.lastPathComponent, "Photo (smaller).jpg")
        XCTAssertLessThan(size(small), size(photo))
        XCTAssertEqual(try Data(contentsOf: photo), before, "original untouched")
        XCTAssertEqual(try Shrinker.shrink(photo, into: dir)?.lastPathComponent, "Photo (smaller) 2.jpg", "never overwrites")

        // Huge images are scaled down to the limit.
        let huge = write(image(3200, 400, alpha: false, noise: false), "Wide.png", "public.png" as CFString)
        let enc = try Shrinker.image(huge)
        let src = CGImageSourceCreateWithData(enc.data as CFData, nil)!, props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, Shrinker.maxPixels)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 320)

        // Already tiny: nothing is written.
        let tiny = write(image(40, 30, alpha: false, noise: false), "Tiny.jpg", "public.jpeg" as CFString, quality: 0.2)
        let alpha = write(image(64, 64, alpha: true, noise: false), "Logo.png", "public.png" as CFString)
        let listed = names(dir)
        XCTAssertNil(try Shrinker.shrink(tiny, into: dir))
        XCTAssertEqual(try Shrinker.image(alpha).ext, "png", "transparency is kept")
        XCTAssertNil(try Shrinker.shrink(alpha, into: dir))
        XCTAssertEqual(names(dir), listed, "nothing written when it would not be smaller")
        XCTAssertThrowsError(try Shrinker.shrink(try file("notes.txt"), into: dir))
    }

    func testShrinkPDF() throws {
        // A page with a big photo on it: images are compressed again at screen resolution.
        let u = dir.appendingPathComponent("Scan.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 225)
        let ctx = CGContext(u as CFURL, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil); ctx.draw(image(1600, 1200, alpha: false, noise: true), in: box)
        ctx.setFillColor(.black); ctx.fill(CGRect(x: 10, y: 10, width: 50, height: 5)); ctx.endPDFPage(); ctx.closePDF()
        let before = size(u)
        let small = try XCTUnwrap(try Shrinker.shrink(u, into: dir))
        XCTAssertEqual(small.lastPathComponent, "Scan (smaller).pdf")
        XCTAssertLessThan(size(small), before)
        XCTAssertEqual(size(u), before)
        XCTAssertEqual(PDFDocument(url: small)?.pageCount, 1)
        // A page of vectors only cannot get smaller this way; whatever comes out is kept only when it is.
        let v = dir.appendingPathComponent("Lines.pdf"); var b2 = CGRect(x: 0, y: 0, width: 200, height: 200)
        let c2 = CGContext(v as CFURL, mediaBox: &b2, nil)!; c2.beginPDFPage(nil); c2.stroke(CGRect(x: 20, y: 20, width: 100, height: 100)); c2.endPDFPage(); c2.closePDF()
        if let out = try Shrinker.shrink(v, into: dir) { XCTAssertTrue(Shrinker.worthKeeping(Int(size(out)), original: size(v))) }
        XCTAssertThrowsError(try Shrinker.shrink(try file("fake.pdf", "not a pdf"), into: dir))
    }

    // MARK: Basket and folders

    func testBasketSharesTheShelfStore() throws {
        let s = ShelfStore(folder: dir.appendingPathComponent("shelf")), a = try file("a.txt"), b = try file("b.txt")
        XCTAssertEqual(s.add([a], to: .basket), 1); XCTAssertEqual(s.add([b]), 1)
        XCTAssertEqual(s.basket.map(\.name), ["a.txt"]); XCTAssertEqual(s.items.map(\.name), ["b.txt"])
        // Dropping a basket file on the notch moves it; it is never listed twice.
        XCTAssertEqual(s.add([a]), 1); XCTAssertTrue(s.basket.isEmpty); XCTAssertEqual(s.items.map(\.name), ["b.txt", "a.txt"]); XCTAssertEqual(s.all.count, 2)
        XCTAssertEqual(s.add([a]), 0)
        let pb = NSPasteboard.withUniqueName(); defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("dropped text", forType: .string); XCTAssertTrue(s.accept(pb, into: .basket))
        XCTAssertEqual(s.basket.map(\.name), ["dropped text.txt"]); XCTAssertTrue(s.basket[0].owned)
        let again = ShelfStore(folder: dir.appendingPathComponent("shelf"))
        XCTAssertEqual(again.basket.map(\.name), ["dropped text.txt"]); XCTAssertEqual(again.items.count, 2)

        // Dragging out of the basket empties it; the shelf keeps its files unless asked not to.
        let f = FileShelfFeature(store: s); f.removeAfterDrag = false
        f.dragged(Set(s.items.map(\.id)), from: .shelf); XCTAssertEqual(s.items.count, 2)
        // A drag that ended on the shelf moved the item there: it stays.
        let t = s.basket[0]; s.move([t.id], to: .shelf); f.dragged([t.id], from: .basket); XCTAssertEqual(s.items.count, 3)
        // (Owned files would go to the Trash here; tests keep away from the real Trash, so use one of the user's files.)
        let bi = try XCTUnwrap(s.items.first { $0.name == "b.txt" }); s.move([bi.id], to: .basket)
        f.dragged([bi.id], from: .basket); XCTAssertFalse(s.basket.contains { $0.id == bi.id })
        XCTAssertTrue(exists(a) && exists(b), "the user's files are never touched")
    }

    func testOldShelfListsLoad() throws {
        let folder = dir.appendingPathComponent("old"); try FileManager.default.createDirectory(at: folder.appendingPathComponent("Files"), withIntermediateDirectories: true)
        let a = try file("a.txt"), bm = try a.bookmarkData().base64EncodedString()
        try #"[{"id":"\#(UUID().uuidString)","bookmark":"\#(bm)","name":"a.txt","owned":false,"added":0}]"#.write(to: folder.appendingPathComponent("shelf.json"), atomically: true, encoding: .utf8)
        let s = ShelfStore(folder: folder)
        XCTAssertEqual(s.items.map(\.name), ["a.txt"]); XCTAssertEqual(s.items.first?.place, .shelf)
    }

    func testPinnedAndWatchedFoldersPersist() throws {
        let work = dir.appendingPathComponent("Work"), other = dir.appendingPathComponent("Other")
        for d in [work, other] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let f = FileShelfFeature(store: ShelfStore(folder: dir.appendingPathComponent("shelf")))
        defer { f.pinned = []; f.watched = [] }
        f.pinned = []; f.watched = []
        f.pin(work); f.pin(work.appendingPathComponent(".")); f.pin(other)
        XCTAssertEqual(f.pinned.map(\.name), ["Work", "Other"], "no duplicates")
        f.watch(other); f.watch(other, into: .basket); f.setDestination(.basket, for: f.watched[0].id)

        let g = FileShelfFeature(store: ShelfStore(folder: dir.appendingPathComponent("shelf")))
        XCTAssertEqual(g.pinned, f.pinned)
        XCTAssertEqual(g.watched.map(\.path), [other.path]); XCTAssertEqual(g.watched.first?.into, .basket)
        // Bookmarks follow a renamed folder.
        let renamed = dir.appendingPathComponent("Work renamed"); try FileManager.default.moveItem(at: work, to: renamed)
        XCTAssertEqual(g.pinned[0].url?.standardizedFileURL.path, renamed.path)
        g.unpin(g.pinned[0].id); g.unwatch(g.watched[0].id)
        let h = FileShelfFeature(store: ShelfStore(folder: dir.appendingPathComponent("shelf")))
        XCTAssertEqual(h.pinned.map(\.name), ["Other"]); XCTAssertTrue(h.watched.isEmpty)
    }

    func testCopyToPinnedFolderNeverOverwrites() throws {
        let target = dir.appendingPathComponent("Target"); try file("Target/a.txt", "theirs"); let mine = try file("src/a.txt", "mine")
        let f = FileShelfFeature(store: ShelfStore(folder: dir.appendingPathComponent("shelf")))
        f.copy([mine], to: ShelfFolder(url: target))
        let end = Date().addingTimeInterval(5)
        while names(target).count < 2, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(names(target), ["a 2.txt", "a.txt"])
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("a.txt"), encoding: .utf8), "theirs")
        XCTAssertTrue(exists(mine))
    }
}

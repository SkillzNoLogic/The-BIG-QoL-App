import XCTest
import AVFoundation
import CoreImage
@testable import QoLCore
@testable import InputKit

@MainActor final class CaptureTests: XCTestCase {
    final class FakePrefs: PrefStore { var d: [String: Any] = [:]; func get(_ k: String) -> Any? { d[k] }; func set(_ k: String, _ v: Any?) { d[k] = v } }
    func image(_ w: Int, _ h: Int, _ f: (CGContext) -> Void) -> CGImage {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: w, height: h)); f(c); return c.makeImage()!
    }
    func pixel(_ i: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) { // origin bottom left
        var b = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &b, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(i, in: CGRect(x: -x, y: -y, width: i.width, height: i.height)); return (Int(b[0]), Int(b[1]), Int(b[2]))
    }
    func testScreenshotPrefsRestoreExactly() {
        let s = FakePrefs(); s.d = ["location": "/old", "type": "jpg", "style": "display"]; let before = s.d as NSDictionary
        let f = InstantScreenshots(); f.store = s; f.folder = "/new"; FeatureRegistryHarness.start(f)
        XCTAssertEqual(s.d["show-thumbnail"] as? Bool, false); XCTAssertEqual(s.d["location"] as? String, "/new"); XCTAssertNil(s.d["name"])
        f.name = "Sh/ot"; XCTAssertEqual(s.d["name"] as? String, "Sh-ot"); f.folder = "/newer"; f.name = ""; XCTAssertNil(s.d["name"])
        // Crash and relaunch: a new instance starts over our own values but still knows the originals.
        let g = InstantScreenshots(); g.store = s; FeatureRegistryHarness.start(g); XCTAssertEqual(s.d["location"] as? String, "/newer")
        g.stop(); XCTAssertEqual(s.d as NSDictionary, before); g.stop(); XCTAssertEqual(s.d as NSDictionary, before)
        f.folder = ShotFolder.standard
    }
    func testStitchAndSource() {
        let r = ShotMath.stitch([(CGRect(x: 0, y: 0, width: 100, height: 100), 1), (CGRect(x: -200, y: -50, width: 200, height: 100), 2)])
        XCTAssertEqual(r.size, CGSize(width: 600, height: 300)); XCTAssertEqual(r.rects, [CGRect(x: 400, y: 100, width: 200, height: 200), CGRect(x: 0, y: 0, width: 400, height: 200)]); XCTAssertEqual(ShotMath.stitch([]).size, .zero)
        let s = CGRect(x: -1000, y: 200, width: 1000, height: 800)
        XCTAssertEqual(ShotMath.sourceRect(CGRect(x: -990, y: 900, width: 50, height: 90), screen: s, scale: 2), CGRect(x: 10, y: 10, width: 50, height: 90)); XCTAssertEqual(ShotMath.sourceRect(CGRect(x: 500, y: 0, width: 5, height: 5), screen: s, scale: 1), .zero)
    }
    func testVideoSize() {
        XCTAssertTrue(VideoMath.size(points: CGSize(width: 333, height: 201), scale: 1, hevc: true) == (332, 200)); XCTAssertTrue(VideoMath.size(points: CGSize(width: 2560, height: 1440), scale: 2, hevc: false) == (4096, 2304)); XCTAssertTrue(VideoMath.size(points: .zero, scale: 2, hevc: true) == (2, 2)); XCTAssertEqual(VideoMath.clock(3725), "1:02:05"); XCTAssertEqual(VideoMath.clock(65), "1:05")
    }
    func testFileNamesAndFormats() throws {
        let d = Date(timeIntervalSince1970: 0); XCTAssertEqual(ImageFile.name("", d, timeZone: TimeZone(identifier: "UTC")!), "Screenshot 1970-01-01 at 00.00.00"); XCTAssertEqual(ImageFile.name("a/b:c", d, timeZone: TimeZone(identifier: "UTC")!), "a-b-c 1970-01-01 at 00.00.00")
        let dir = ImageFile.tempFolder(), s = Shot(image: image(40, 20) { _ in }, scale: 2)
        for f in ImageFile.Format.allCases { let a = try ImageFile.write(s, f, to: dir), b = try ImageFile.write(s, f, to: dir); XCTAssertNotEqual(a, b); XCTAssertEqual(NSImage(contentsOf: a)?.size, CGSize(width: 20, height: 10), "Retina size: \(f)") }
    }
    func testWindowPick() {
        let l = WindowPick.parse([["kCGWindowNumber": UInt32(1), "kCGWindowBounds": ["X": 0, "Y": 0, "Width": 500, "Height": 30], "kCGWindowLayer": 25], ["junk": 1], ["kCGWindowNumber": UInt32(2), "kCGWindowBounds": ["X": -50, "Y": 0, "Width": 300, "Height": 300], "kCGWindowLayer": 0], ["kCGWindowNumber": UInt32(3), "kCGWindowBounds": ["X": 0, "Y": 0, "Width": 900, "Height": 900], "kCGWindowLayer": 0]])
        XCTAssertEqual(l.count, 3); XCTAssertEqual(WindowPick.top(at: CGPoint(x: 10, y: 10), l)?.id, 2); XCTAssertEqual(WindowPick.top(at: CGPoint(x: 10, y: 10), l, excluding: [2])?.id, 3); XCTAssertNil(WindowPick.top(at: CGPoint(x: -500, y: 10), l))
    }
    func testAnnotations() async throws {
        let base = image(400, 300) { c in c.setFillColor(CGColor(gray: 0, alpha: 1)); for x in stride(from: 0, to: 400, by: 4) { c.fill(CGRect(x: x, y: 0, width: 2, height: 100)) } }
        let m = AnnotationModel(Shot(image: base, scale: 1)); m.color = CodableColor(r: 1, g: 0, b: 0)
        m.tool = .box; m.add(m.make(CGPoint(x: 300, y: 280), CGPoint(x: 200, y: 200))); m.tool = .pixelate; m.add(m.make(CGPoint(x: 100, y: 10), CGPoint(x: 200, y: 90))); m.tool = .highlight; m.color = CodableColor(r: 1, g: 1, b: 0); m.add(m.make(CGPoint(x: 10, y: 200), CGPoint(x: 60, y: 240)))
        m.tool = .text; m.add(m.make(CGPoint(x: 5, y: 190), CGPoint(x: 5, y: 190), text: " ")); m.tool = .arrow; m.add(m.make(.zero, CGPoint(x: 1, y: 1))); XCTAssertEqual(m.marks.count, 3, "empty marks are dropped")
        let r = await m.render().image; XCTAssertEqual(r.width, 400)
        XCTAssertGreaterThan(pixel(r, 250, 200).0, 240); XCTAssertLessThan(pixel(r, 250, 200).1, 60); XCTAssertEqual(pixel(r, 250, 240).1, 255, "box is hollow"); XCTAssertLessThan(pixel(r, 30, 220).2, 200)
        let row = (120..<180).map { pixel(r, $0, 50).0 }, raw = (120..<180).map { pixel(base, $0, 50).0 }; XCTAssertGreaterThan(raw.max()! - raw.min()!, 200); XCTAssertLessThan(zip(row, row.dropFirst()).filter { abs($0 - $1) > 20 }.count, 8, "stripes are unreadable"); XCTAssertEqual(pixel(r, 50, 50).0, pixel(base, 50, 50).0)
        m.undo(); XCTAssertTrue(m.canRedo); m.redo(); XCTAssertEqual(m.marks.count, 3); m.undo(); m.tool = .box; m.add(m.make(.zero, CGPoint(x: 50, y: 50))); XCTAssertFalse(m.canRedo)
    }
    func testOCRReadsTextAndCodes() async throws {
        let i = image(900, 500) { c in
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            for (s, y) in [("Invoice number 4821", 400.0), ("Total amount due", 330.0)] { NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black]).draw(at: CGPoint(x: 30, y: y)) }
            NSGraphicsContext.restoreGraphicsState()
            let q = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("https://example.com/x".utf8)])!.outputImage!.transformed(by: .init(scaleX: 7, y: 7)); c.draw(CIContext().createCGImage(q, from: q.extent)!, in: CGRect(x: 600, y: 40, width: 220, height: 220))
        }
        let onCI = ProcessInfo.processInfo.environment["CI"] != nil
        let r: (text: String, codes: [String])
        do { r = try await OCR.read(i, keepBreaks: true) } catch { if onCI { throw XCTSkip("Vision: \(error.localizedDescription)") }; throw error }
        // Hosted CI virtual machines cannot run the text recognition model and return nothing.
        if r.text.isEmpty, onCI { throw XCTSkip("Vision returned nothing on this CI machine") }
        XCTAssertEqual(r.text, "Invoice number 4821\nTotal amount due"); XCTAssertEqual(r.codes, ["https://example.com/x"])
        func l(_ t: String, _ x: Double, _ y: Double) -> OCR.Line { .init(text: t, box: CGRect(x: x, y: y, width: 0.2, height: 0.05)) }
        XCTAssertEqual(OCR.join([l("c", 0, 0.5), l("b", 0.5, 0.805), l("a", 0, 0.8)], keepBreaks: true), "a b\nc"); XCTAssertEqual(OCR.join([], keepBreaks: true), "")
    }
    func testColors() {
        let c = CodableColor(r: 1, g: 0.5, b: 0); XCTAssertEqual(ColorFormat.hex.string(c), "#FF8000"); XCTAssertEqual(ColorFormat.rgb.string(c), "rgb(255, 128, 0)"); XCTAssertEqual(ColorFormat.hsl.string(c), "hsl(30, 100%, 50%)"); XCTAssertEqual(ColorFormat.swiftUI.string(c), "Color(red: 1.000, green: 0.500, blue: 0.000)")
        XCTAssertEqual(ColorFormat.hsl.string(CodableColor(r: 0.5, g: 0.5, b: 0.5)), "hsl(0, 0%, 50%)"); XCTAssertEqual(ColorFormat.hsl.string(CodableColor(r: 1, g: 0, b: 0.001)), "hsl(0, 100%, 50%)"); XCTAssertEqual(ColorFormat.hex.string(CodableColor(r: 1.2, g: -0.1, b: 0)), "#FF0000")
        let f = ColorPickerTool(); f.history = []; for i in 0..<40 { f.remember(CodableColor(r: Double(i) / 40, g: 0, b: 0)) }; XCTAssertEqual(f.history.count, ColorPickerTool.defaultLimit); f.remember(f.history[5]); XCTAssertEqual(Set(f.history).count, f.history.count); f.history = []
    }
    func testMeasurement() {
        let m = Measurement.make(.zero, CGPoint(x: 30, y: 40), straight: false); XCTAssertEqual(m.text(scale: 1), "30 × 40  ↗ 50 pt"); XCTAssertEqual(m.text(scale: 2), "30 × 40  ↗ 50 pt  ·  60 × 80 px"); XCTAssertEqual(Measurement.make(.zero, CGPoint(x: 30, y: 4), straight: true).end, CGPoint(x: 30, y: 0))
    }

    func movie(_ u: URL, seconds: Double, gray: CGFloat) async throws {
        let w = try AVAssetWriter(outputURL: u, fileType: .mp4), i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 200])
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 200])
        w.add(i); XCTAssertTrue(w.startWriting()); w.startSession(atSourceTime: .zero)
        for n in 0..<Int(seconds * 30) {
            while !i.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var p: CVPixelBuffer?; CVPixelBufferCreate(nil, 320, 200, kCVPixelFormatType_32BGRA, nil, &p); CVPixelBufferLockBaseAddress(p!, []); memset(CVPixelBufferGetBaseAddress(p!), Int32(gray * 255), CVPixelBufferGetDataSize(p!)); CVPixelBufferUnlockBaseAddress(p!, [])
            XCTAssertTrue(a.append(p!, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30)))
        }
        i.markAsFinished(); w.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600)); await w.finishWriting()
    }
    func testJoinPartsAndGIF() async throws {
        let d = ImageFile.tempFolder(), a = d.appendingPathComponent("a.mp4"), b = d.appendingPathComponent("b.mp4"), out = d.appendingPathComponent("o.mp4"), gif = d.appendingPathComponent("o.gif")
        try await movie(a, seconds: 1, gray: 0.1); try await movie(b, seconds: 0.5, gray: 0.9); try await SegmentJoiner.join([a, b], to: out)
        let v = AVURLAsset(url: out); let len = try await v.load(.duration).seconds; XCTAssertEqual(len, 1.5, accuracy: 0.05)
        try await GIFExporter.export(out, to: gif, fps: 10, maxWidth: 160)
        let s = CGImageSourceCreateWithURL(gif as CFURL, nil)!; XCTAssertEqual(CGImageSourceGetCount(s), 15); let first = CGImageSourceCreateImageAtIndex(s, 0, nil)!, last = CGImageSourceCreateImageAtIndex(s, 14, nil)!; XCTAssertEqual(first.width, 160); XCTAssertLessThan(pixel(first, 50, 50).0, 80); XCTAssertGreaterThan(pixel(last, 50, 50).0, 180)
        XCTAssertEqual(GIFExporter.times(duration: 0, fps: 10), []); XCTAssertEqual(GIFExporter.times(duration: 1e6, fps: 25).count, GIFExporter.maxFrames)
    }
}

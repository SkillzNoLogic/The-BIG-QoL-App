import XCTest
import AVFoundation
import CoreText
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import QoLCore
@testable import FlowKit

/// Fixtures are made here, in a temporary folder: pictures drawn in code, a short synthetic video, PDFs from Core Graphics.
enum MediaFixtures {
    static func picture(_ w: Int = 400, _ h: Int = 300, alpha: Bool = false, noise: Bool = false) -> CGImage {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        if !alpha { c.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.8, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: w, height: h)) }
        c.setFillColor(CGColor(srgbRed: 0.9, green: 0.3, blue: 0.1, alpha: 1)); c.fillEllipse(in: CGRect(x: w / 4, y: h / 4, width: w / 2, height: h / 2))
        if noise, let p = c.data?.assumingMemoryBound(to: UInt8.self) {
            var g = SystemRandomNumberGenerator()
            for i in 0..<(c.bytesPerRow * h) where i % 4 != 3 { p[i] = UInt8.random(in: 0...255, using: &g) }
        }
        return c.makeImage()!
    }
    static func write(_ i: CGImage, _ url: URL, type: UTType, quality: Double = 0.9, properties: [CFString: Any] = [:]) {
        let d = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        var p = properties; p[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(d, i, p as CFDictionary); precondition(CGImageDestinationFinalize(d))
    }
    static func textPicture(_ text: String) -> CGImage {
        let c = CGContext(data: nil, width: 1200, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 1200, height: 300))
        draw(text, in: c, at: CGPoint(x: 60, y: 110), size: 110)
        return c.makeImage()!
    }
    static func draw(_ text: String, in c: CGContext, at p: CGPoint, size: CGFloat) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font, kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0, alpha: 1)]))
        c.textPosition = p; CTLineDraw(line, c)
    }
    static func pdf(_ url: URL, text: String? = nil, image: CGImage? = nil) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let c = CGContext(url as CFURL, mediaBox: &box, nil)!
        c.beginPDFPage(nil)
        if let image { c.draw(image, in: CGRect(x: 36, y: 36, width: 540, height: 720)) }
        if let text { draw(text, in: c, at: CGPoint(x: 72, y: 700), size: 28) }
        c.endPDFPage(); c.closePDF()
    }

    /// 2 s, 10 fps, 320×240 H.264 of noise (so that it compresses), with a 440 Hz AAC tone.
    static func video(_ url: URL, seconds: Int = 2, fps: Int = 10, size: (Int, Int) = (320, 240)) throws {
        let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.0, AVVideoHeightKey: size.1,
                                                                         AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000]])
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                                                                                                 kCVPixelBufferWidthKey as String: size.0, kCVPixelBufferHeightKey as String: size.1])
        let rate = 44_100.0
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000])
        aIn.expectsMediaDataInRealTime = false
        w.add(vIn); w.add(aIn)
        guard w.startWriting() else { throw w.error! }
        w.startSession(atSourceTime: .zero)
        // Each input is fed on its own queue when it asks for data, as AVAssetWriter expects for interleaving.
        final class Feed: @unchecked Sendable {
            let vIn: AVAssetWriterInput, aIn: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor
            let frames: Int, fps: Int, size: (Int, Int), rate: Double
            var f = 0, a = 0, failed = false
            init(_ v: AVAssetWriterInput, _ a: AVAssetWriterInput, _ ad: AVAssetWriterInputPixelBufferAdaptor, frames: Int, fps: Int, size: (Int, Int), rate: Double) {
                vIn = v; aIn = a; adaptor = ad; self.frames = frames; self.fps = fps; self.size = size; self.rate = rate
            }
            func video() -> Bool {
                guard f < frames, let pool = adaptor.pixelBufferPool else { return false }
                var pb: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
                guard let b = pb else { failed = true; return false }
                CVPixelBufferLockBaseAddress(b, [])
                let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self), n = CVPixelBufferGetBytesPerRow(b) * size.1
                var g = SystemRandomNumberGenerator()
                for i in 0..<n { p[i] = i % 4 == 3 ? 255 : UInt8.random(in: 0...255, using: &g) }
                CVPixelBufferUnlockBaseAddress(b, [])
                if !adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: CMTimeScale(fps))) { failed = true; return false }
                f += 1; return true
            }
            func audio() -> Bool {
                let total = Int(rate) * frames / fps, chunk = 1024
                guard a < total else { return false }
                let n = min(chunk, total - a)
                if !aIn.append(MediaFixtures.tone(frames: n, start: a, rate: rate)) { failed = true; return false }
                a += n; return true
            }
        }
        let feed = Feed(vIn, aIn, adaptor, frames: seconds * fps, fps: fps, size: size, rate: rate)
        let group = DispatchGroup()
        for (input, isVideo) in [(vIn, true), (aIn, false)] {
            group.enter()
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "fixture.\(isVideo)")) {
                while input.isReadyForMoreMediaData {
                    if !(isVideo ? feed.video() : feed.audio()) { input.markAsFinished(); group.leave(); return }
                }
            }
        }
        guard group.wait(timeout: .now() + 30) == .success, !feed.failed else { w.cancelWriting(); throw w.error ?? FeatureError("fixture writer stalled") }
        let s = DispatchSemaphore(value: 0); w.finishWriting { s.signal() }; s.wait()
        guard w.status == .completed else { throw w.error ?? FeatureError("writer failed") }
    }
    static func tone(frames: Int, start: Int, rate: Double) -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
        let samples = (0..<frames).map { Int16(sin(Double(start + $0) * 2 * .pi * 440 / rate) * 8000) }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: frames * 2, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: frames * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: frames * 2) }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: fmt!, sampleCount: frames,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(rate)), packetDescriptions: nil, sampleBufferOut: &sb)
        return sb!
    }
}

private func mediaRun(_ a: MediaAction, _ u: [URL], _ s: MediaSettings = MediaSettings(), plan: OutputPlan = OutputPlan()) async throws -> MediaResult {
    try await MediaEngine.run(a, u, s, plan: plan, cancel: Cancel(), progress: { _ in })
}
private func pixelSize(_ u: URL) -> (Int, Int, String)? {
    guard let s = CGImageSourceCreateWithURL(u as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return nil }
    return (p[kCGImagePropertyPixelWidth] as? Int ?? 0, p[kCGImagePropertyPixelHeight] as? Int ?? 0, CGImageSourceGetType(s) as String? ?? "")
}
private func listing(_ d: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }

final class MediaNamingTests: XCTestCase {
    private var dir: URL!
    override func setUp() { dir = tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testNames() {
        XCTAssertEqual(OutputPlan.name("clip", suffix: "compressed", ext: "mp4", number: 1), "clip (compressed).mp4")
        XCTAssertEqual(OutputPlan.name("clip", suffix: "compressed", ext: "mp4", number: 3), "clip (compressed) 3.mp4")
        XCTAssertEqual(OutputPlan.name("Folder", suffix: "", ext: "zip", number: 2), "Folder 2.zip")
        XCTAssertEqual(OutputPlan.name("Folder", suffix: "", ext: "", number: 2), "Folder 2")
        let src = dir.appendingPathComponent("a.png"), other = tempDir(); defer { try? FileManager.default.removeItem(at: other) }
        XCTAssertEqual(OutputPlan().directory(for: src), dir); XCTAssertEqual(OutputPlan(folder: other).directory(for: src), other)
    }

    func testPlaceNeverOverwrites() throws {
        let src = dir.appendingPathComponent("photo.jpg"); try Data("original".utf8).write(to: src)
        let taken = dir.appendingPathComponent("photo (small).jpg"); try Data("existing".utf8).write(to: taken)
        var outs: [String] = []
        for i in 0..<3 {
            let t = dir.appendingPathComponent(".tmp\(i)"); try Data("new \(i)".utf8).write(to: t)
            outs.append(try OutputPlan().place(t, for: src, suffix: "small", ext: "jpg").lastPathComponent)
        }
        XCTAssertEqual(outs, ["photo (small) 2.jpg", "photo (small) 3.jpg", "photo (small) 4.jpg"])
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "existing"); XCTAssertEqual(try String(contentsOf: src, encoding: .utf8), "original")
        // Folders too.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Box"), withIntermediateDirectories: true)
        let f = dir.appendingPathComponent(".stage"); try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        XCTAssertEqual(try OutputPlan.place(f, in: dir, base: "Box", suffix: "", ext: "").lastPathComponent, "Box 2")
        XCTAssertEqual(OutputPlan().preview(for: src, suffix: "small", ext: "jpg").lastPathComponent, "photo (small) 5.jpg")
    }

    func testJobsAndLimiter() async throws {
        let v = dir.appendingPathComponent("a.mov"), p = dir.appendingPathComponent("b.png"), z = dir.appendingPathComponent("c.zip"), d = dir.appendingPathComponent("d.pdf")
        for u in [v, p, z, d] { try Data().write(to: u) }
        XCTAssertEqual(MediaEngine.jobs(.compress, [v, p, v], zipTogether: true).jobs, [[v]]); XCTAssertEqual(MediaEngine.jobs(.compress, [v, p], zipTogether: true).skipped, [p])
        XCTAssertEqual(MediaEngine.jobs(.shrink, [v, p, d], zipTogether: true).jobs, [[p], [d]]); XCTAssertEqual(MediaEngine.jobs(.unzip, [z, p], zipTogether: true).jobs, [[z]])
        XCTAssertEqual(MediaEngine.jobs(.zip, [p, d], zipTogether: true).jobs, [[p, d]]); XCTAssertEqual(MediaEngine.jobs(.zip, [p, d], zipTogether: false).jobs, [[p], [d]])
        final class Counter: @unchecked Sendable { let l = NSLock(); var now = 0, peak = 0
            func enter() { l.withLock { now += 1; peak = max(peak, now) } }; func leave() { l.withLock { now -= 1 } } }
        let lim = Limiter(2), c = Counter()
        try await withThrowingTaskGroup(of: Void.self) { g in
            for _ in 0..<8 { g.addTask { try await lim.run { c.enter(); try await Task.sleep(for: .milliseconds(30)); c.leave() } } }
            try await g.waitForAll()
        }
        XCTAssertEqual(c.peak, 2); XCTAssertEqual(c.now, 0)
    }

    func testShrinkRule() {
        XCTAssertTrue(FileSize.worthKeeping(original: 1000, result: 950)); XCTAssertFalse(FileSize.worthKeeping(original: 1000, result: 999)); XCTAssertFalse(FileSize.worthKeeping(original: 1000, result: 1000))
        XCTAssertFalse(FileSize.worthKeeping(original: 1000, result: 2000)); XCTAssertFalse(FileSize.worthKeeping(original: 1000, result: 0))
    }
}

final class MediaImageTests: XCTestCase {
    private var dir: URL!
    override func setUp() { dir = tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testResizeMaths() {
        XCTAssertTrue(ResizeSpec.none.size(400, 300) == (400, 300))
        XCTAssertTrue(ResizeSpec.longest(100).size(400, 300) == (100, 75)); XCTAssertTrue(ResizeSpec.longest(100).size(300, 400) == (75, 100))
        XCTAssertTrue(ResizeSpec.longest(1000).size(400, 300) == (400, 300), "never enlarges"); XCTAssertTrue(ResizeSpec.longest(10).size(10_000, 1) == (10, 1))
        XCTAssertTrue(ResizeSpec.percent(50).size(400, 300) == (200, 150)); XCTAssertTrue(ResizeSpec.percent(250).size(400, 300) == (400, 300)); XCTAssertTrue(ResizeSpec.percent(0).size(400, 300) == (4, 3))
        XCTAssertTrue(VideoMath.size(1920, 1080, maxShortSide: 720) == (1280, 720)); XCTAssertTrue(VideoMath.size(1080, 1920, maxShortSide: 720) == (720, 1280))
        XCTAssertTrue(VideoMath.size(641, 361, maxShortSide: 0) == (642, 362)); XCTAssertTrue(VideoMath.size(320, 240, maxShortSide: 1080) == (320, 240))
    }

    func testWebPSupportIsChecked() throws {
        XCTAssertEqual(ImageFormat.webp.writable, MediaImage.writableTypes.contains(UTType.webP.identifier))
        XCTAssertTrue(MediaImage.readableTypes.contains(UTType.webP.identifier), "ImageIO reads WebP")
        if !ImageFormat.webp.writable { XCTAssertThrowsError(try MediaImage.encode(MediaFixtures.picture(), as: .webp, quality: 0.8)); print("NOTE WebP writing is not available on this macOS") }
        for f in [ImageFormat.png, .jpeg, .heic, .tiff] { XCTAssertTrue(f.writable, f.rawValue) }
    }

    func testConvertFormatsAndSizes() async throws {
        let src = dir.appendingPathComponent("pic.png"); MediaFixtures.write(MediaFixtures.picture(), src, type: .png)
        for f in ImageFormat.allCases where f.writable {
            var s = MediaSettings(); s.convert = ImageConvertOptions(format: f, resize: .longest(100), quality: 0.8)
            let out = try await mediaRun(.convert, [src], s).output!
            XCTAssertEqual(out.pathExtension, f.ext); let (w, h, t) = pixelSize(out)!
            XCTAssertEqual(w, 100, f.rawValue); XCTAssertEqual(h, 75, f.rawValue); XCTAssertEqual(t, f.type.identifier)
        }
        var s = MediaSettings(); s.convert = ImageConvertOptions(format: .jpeg, resize: .percent(50))
        let half = try await mediaRun(.convert, [src], s).output!
        XCTAssertTrue(pixelSize(half)! == (200, 150, UTType.jpeg.identifier))
        s.convert = ImageConvertOptions(format: .heic, resize: .none)
        let heic = try await mediaRun(.convert, [src], s).output
        XCTAssertEqual(heic?.lastPathComponent, "pic.heic", "different extension needs no suffix")
        XCTAssertTrue(pixelSize(src)! == (400, 300, UTType.png.identifier), "original untouched")
    }

    func testOrientationAlphaAndMetadata() async throws {
        let src = dir.appendingPathComponent("cam.jpg")
        MediaFixtures.write(MediaFixtures.picture(), src, type: .jpeg, properties: [kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 47.37, kCGImagePropertyGPSLatitudeRef: "N"]])
        XCTAssertTrue(try MediaImage.load(src).image.width == 300, "turned upright")
        func gps(_ u: URL) -> Bool { let s = CGImageSourceCreateWithURL(u as CFURL, nil)!; return (CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as! [CFString: Any])[kCGImagePropertyGPSDictionary] != nil }
        XCTAssertTrue(gps(src))
        var s = MediaSettings(); s.convert = ImageConvertOptions(format: .jpeg, stripMetadata: true)
        let stripped = try await mediaRun(.convert, [src], s).output!; XCTAssertFalse(gps(stripped)); XCTAssertTrue(pixelSize(stripped)! == (300, 400, UTType.jpeg.identifier))
        s.convert.stripMetadata = false
        let kept = try await mediaRun(.convert, [src], s).output!; XCTAssertTrue(gps(kept))
        let o = (CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(kept as CFURL, nil)!, 0, nil) as! [CFString: Any])[kCGImagePropertyOrientation] as? Int
        XCTAssertEqual(o ?? 1, 1, "pixels are upright, so orientation must not rotate them again")
        // Transparent → JPEG is flattened on white rather than black.
        let clear = dir.appendingPathComponent("clear.png"); MediaFixtures.write(MediaFixtures.picture(alpha: true), clear, type: .png)
        s.convert = ImageConvertOptions(format: .jpeg)
        let j = try await mediaRun(.convert, [clear], s).output!
        let c = NSBitmapImageRep(data: try Data(contentsOf: j))!.colorAt(x: 2, y: 2)!.usingColorSpace(.sRGB)!
        XCTAssertGreaterThan(c.redComponent + c.greenComponent + c.blueComponent, 2.8)
    }

    func testWatermarkPlacement() {
        let canvas = CGSize(width: 400, height: 300), m = CGSize(width: 100, height: 50)
        let expect: [WatermarkPosition: CGPoint] = [.topLeft: .init(x: 10, y: 240), .top: .init(x: 150, y: 240), .topRight: .init(x: 290, y: 240),
                                                     .left: .init(x: 10, y: 125), .center: .init(x: 150, y: 125), .right: .init(x: 290, y: 125),
                                                     .bottomLeft: .init(x: 10, y: 10), .bottom: .init(x: 150, y: 10), .bottomRight: .init(x: 290, y: 10)]
        for p in WatermarkPosition.allCases { XCTAssertEqual(Watermark.rect(m, canvas: canvas, position: p, margin: 10).origin, expect[p], p.rawValue) }
        XCTAssertEqual(Watermark.markSize(CGSize(width: 200, height: 100), canvas: canvas, scale: 0.25, margin: 10), CGSize(width: 100, height: 50))
        XCTAssertEqual(Watermark.markSize(CGSize(width: 100, height: 400), canvas: canvas, scale: 0.5, margin: 10), CGSize(width: 70, height: 280), "kept inside the canvas")
        XCTAssertEqual(Watermark.markSize(CGSize(width: 1000, height: 10), canvas: canvas, scale: 1, margin: 10), CGSize(width: 380, height: 4))
    }

    func testWatermarkRendering() async throws {
        let base = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        base.setFillColor(CGColor(gray: 1, alpha: 1)); base.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let red = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        red.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); red.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        let o = WatermarkOptions(kind: .image, position: .topLeft, opacity: 0.5, scale: 0.25, margin: 0.03)
        let out = NSBitmapImageRep(cgImage: try Watermark.apply(red.makeImage()!, to: base.makeImage()!, o))
        func rgb(_ x: Int, _ y: Int) -> (CGFloat, CGFloat) { let c = out.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!; return (c.redComponent, c.greenComponent) }
        // Margin 9 px; mark 100×50 in the top-left corner (bitmap rows start at the top).
        XCTAssertEqual(rgb(30, 30).0, 1, accuracy: 0.02); XCTAssertEqual(rgb(30, 30).1, 0.5, accuracy: 0.12, "about half opacity (gamma-encoded blend)")
        XCTAssertEqual(rgb(4, 4).1, 1, accuracy: 0.02, "margin stays clear"); XCTAssertEqual(rgb(380, 280).1, 1, accuracy: 0.02); XCTAssertEqual(rgb(120, 30).1, 1, accuracy: 0.02)

        let src = dir.appendingPathComponent("w.jpg"); MediaFixtures.write(MediaFixtures.picture(), src, type: .jpeg)
        var s = MediaSettings(); s.watermark = WatermarkOptions(kind: .text, text: "© Test", position: .bottomRight)
        let r = try await mediaRun(.watermark, [src], s).output!
        XCTAssertEqual(r.lastPathComponent, "w (watermarked).jpg"); XCTAssertTrue(pixelSize(r)! == (400, 300, UTType.jpeg.identifier))
        s.watermark.text = "  "
        do { _ = try await mediaRun(.watermark, [src], s); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("text")) }
    }

    func testShrinkKeepsOnlySmaller() async throws {
        let big = dir.appendingPathComponent("big.jpg"); MediaFixtures.write(MediaFixtures.picture(800, 600, noise: true), big, type: .jpeg, quality: 1)
        var s = MediaSettings(); s.shrink = ShrinkOptions(quality: 0.5)
        let r = try await mediaRun(.shrink, [big], s)
        let out = try XCTUnwrap(r.output); XCTAssertEqual(out.lastPathComponent, "big (smaller).jpg"); XCTAssertLessThan(FileSize.of(out), FileSize.of(big)); XCTAssertTrue(r.note.contains("→"))

        let small = dir.appendingPathComponent("small.jpg"); MediaFixtures.write(MediaFixtures.picture(800, 600, noise: true), small, type: .jpeg, quality: 0.1)
        let before = listing(dir)
        s.shrink = ShrinkOptions(quality: 0.95)
        let r2 = try await mediaRun(.shrink, [small], s)
        XCTAssertNil(r2.output); XCTAssertTrue(r2.note.contains("nothing saved"), r2.note); XCTAssertEqual(listing(dir), before, "no file left behind")

        s.shrink = ShrinkOptions(quality: 0.95, longest: 200)
        let r3 = try await mediaRun(.shrink, [small], s); XCTAssertTrue(pixelSize(try XCTUnwrap(r3.output))! == (200, 150, UTType.jpeg.identifier))
    }

    func testShrinkPDF() async throws {
        let pdf = dir.appendingPathComponent("scan.pdf"); MediaFixtures.pdf(pdf, text: "Scanned page", image: MediaFixtures.picture(1600, 2000, noise: true))
        var s = MediaSettings(); s.shrink = ShrinkOptions(quality: 0.6, pdfDPI: 100)
        let r = try await mediaRun(.shrink, [pdf], s)
        let out = try XCTUnwrap(r.output, r.note)
        XCTAssertEqual(out.lastPathComponent, "scan (smaller).pdf"); XCTAssertLessThan(Double(FileSize.of(out)), Double(FileSize.of(pdf)) * 0.5, r.note)
        let d = try XCTUnwrap(PDFDocument(url: out)); XCTAssertEqual(d.pageCount, 1); XCTAssertTrue(d.page(at: 0)?.string?.contains("Scanned page") == true, "text survives")
        s.shrink.pdfDPI = 200
        let finer = try await mediaRun(.shrink, [pdf], s).output!
        XCTAssertGreaterThan(FileSize.of(finer), FileSize.of(out), "higher resolution keeps more")
        // A small vector-only PDF does not get smaller: nothing is kept and no file is left behind.
        let text = dir.appendingPathComponent("text.pdf"); MediaFixtures.pdf(text, text: "Only text")
        let before = listing(dir), t = try await mediaRun(.shrink, [text])
        if let o = t.output { XCTAssertLessThan(FileSize.of(o), FileSize.of(text)) } else { XCTAssertEqual(listing(dir), before); print("NOTE text PDF: \(t.note)") }
    }

    func testExtractText() async throws {
        let pdf = dir.appendingPathComponent("doc.pdf"); MediaFixtures.pdf(pdf, text: "Quarterly report 2026")
        let r = try await mediaRun(.text, [pdf]); XCTAssertEqual(r.output?.lastPathComponent, "doc.txt")
        XCTAssertTrue(try String(contentsOf: r.output!, encoding: .utf8).contains("Quarterly report 2026"))
        let img = dir.appendingPathComponent("sign.png"); MediaFixtures.write(MediaFixtures.textPicture("HELLO WORLD 42"), img, type: .png)
        let o: MediaResult
        do { o = try await mediaRun(.text, [img]) } catch { throw XCTSkip("Vision: \(error.localizedDescription)") }
        let s = try String(contentsOf: o.output!, encoding: .utf8).uppercased(); XCTAssertTrue(s.contains("HELLO"), s); XCTAssertTrue(s.contains("42"), s)
        let blank = dir.appendingPathComponent("blank.png"); MediaFixtures.write(MediaFixtures.picture(alpha: false), blank, type: .png)
        do { _ = try await mediaRun(.text, [blank]); XCTFail("no text should be an error, not an empty file") } catch { XCTAssertFalse(listing(dir).contains("blank.txt")) }
    }

    /// Regression: dark text on a transparent background (logos, exported text, window shots) read as black on black and gave "No text found".
    func testExtractTextTransparentBackground() async throws {
        let c = CGContext(data: nil, width: 1200, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        MediaFixtures.draw("HELLO WORLD 42", in: c, at: CGPoint(x: 60, y: 110), size: 110)
        let img = dir.appendingPathComponent("clear.png"); MediaFixtures.write(c.makeImage()!, img, type: .png)
        let r = try await mediaRun(.text, [img])
        XCTAssertEqual(r.output?.lastPathComponent, "clear.txt")
        XCTAssertTrue(try String(contentsOf: r.output!, encoding: .utf8).uppercased().contains("HELLO"))
    }

    /// Regression: a job cancelled while it worked still saved its result (the cancel flag was not checked before saving).
    func testCancelledJobSavesNothing() async throws {
        let src = dir.appendingPathComponent("p.png"); MediaFixtures.write(MediaFixtures.picture(), src, type: .png)
        let before = listing(dir), c = Cancel(); c.cancel()
        do { _ = try await MediaEngine.run(.convert, [src], MediaSettings(), plan: OutputPlan(), cancel: c, progress: { _ in }); XCTFail("should be cancelled") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(listing(dir), before)
    }
}

final class MediaArchiveTests: XCTestCase {
    private var dir: URL!
    override func setUp() { dir = tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testZipRoundTrip() async throws {
        let fm = FileManager.default, folder = dir.appendingPathComponent("Project")
        try fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: folder.appendingPathComponent("a.txt")); try Data(repeating: 7, count: 10_000).write(to: folder.appendingPathComponent("sub/b.bin"))
        let z = try await mediaRun(.zip, [folder]).output!
        XCTAssertEqual(z.lastPathComponent, "Project.zip")
        let z2 = try await mediaRun(.zip, [folder]).output
        XCTAssertEqual(z2?.lastPathComponent, "Project 2.zip")
        let x = try await mediaRun(.unzip, [z]).output!
        XCTAssertEqual(x.lastPathComponent, "Project 2", "existing folder is not replaced")
        XCTAssertEqual(try String(contentsOf: x.appendingPathComponent("a.txt"), encoding: .utf8), "alpha"); XCTAssertEqual(try Data(contentsOf: x.appendingPathComponent("sub/b.bin")).count, 10_000)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("a.txt"), encoding: .utf8), "alpha")

        let other = dir.appendingPathComponent("other"); try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let f1 = dir.appendingPathComponent("one.txt"), f2 = other.appendingPathComponent("one.txt")
        try Data("1".utf8).write(to: f1); try Data("2".utf8).write(to: f2)
        var s = MediaSettings(); s.zipTogether = true
        let all = try await mediaRun(.zip, [f1, f2, folder], s).output!
        XCTAssertEqual(all.lastPathComponent, "Archive.zip")
        let out = try await mediaRun(.unzip, [all]).output!
        XCTAssertEqual(out.lastPathComponent, "Archive"); XCTAssertEqual(listing(out), ["Project", "one 2.txt", "one.txt"])
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("one 2.txt"), encoding: .utf8), "2")
        XCTAssertTrue(listing(dir).allSatisfy { !$0.contains("bigqol-media") }, "no scratch left behind")
    }

    func testUnsafeEntriesRejected() async throws {
        XCTAssertEqual(Archive.unsafeEntries(["a/b.txt", "../evil", "/etc/x", "ok/../../x", "a..b"]), ["../evil", "/etc/x", "ok/../../x"])
        let bad = dir.appendingPathComponent("bad.zip"); try Data("not a zip".utf8).write(to: bad)
        do { _ = try await mediaRun(.unzip, [bad]); XCTFail() } catch { XCTAssertEqual(listing(dir), ["bad.zip"]) }
    }
}

final class MediaVideoTests: XCTestCase {
    private static var dir: URL!
    private static var clip: URL!
    override class func setUp() {
        dir = tempDir(); clip = dir.appendingPathComponent("clip.mp4")
        do { try MediaFixtures.video(clip) } catch { print("NOTE video fixture: \(error)"); clip = nil }
    }
    override class func tearDown() { try? FileManager.default.removeItem(at: dir) }
    private func fixture() throws -> URL { try XCTUnwrap(Self.clip, "synthetic video could not be written") }
    private func info(_ u: URL) async throws -> (duration: Double, video: [AVAssetTrack], audio: [AVAssetTrack]) {
        let a = AVURLAsset(url: u)
        return (try await a.load(.duration).seconds, try await a.loadTracks(withMediaType: .video), try await a.loadTracks(withMediaType: .audio))
    }

    func testMaths() {
        XCTAssertEqual(VideoMath.bitrate(.medium, width: 1920, height: 1080, fps: 30, codec: .h264), 4_976_640)
        XCTAssertEqual(VideoMath.bitrate(.medium, width: 1920, height: 1080, fps: 30, codec: .hevc), 2_985_984)
        XCTAssertGreaterThan(VideoMath.bitrate(.high, width: 1280, height: 720, fps: 30, codec: .h264), VideoMath.bitrate(.small, width: 1280, height: 720, fps: 30, codec: .h264))
        XCTAssertEqual(VideoMath.bitrate(.small, width: 16, height: 16, fps: 1, codec: .hevc), VideoMath.minVideoBitrate)
        XCTAssertEqual(VideoMath.targetBitrate(bytes: 10_000_000, seconds: 60, audio: 128_000), 1_138_666)
        XCTAssertNil(VideoMath.targetBitrate(bytes: 100_000, seconds: 600, audio: 96_000))
        XCTAssertEqual(VideoMath.gifTimes(start: 0.5, end: 1.5, fps: 10).count, 10); XCTAssertEqual(VideoMath.gifTimes(start: 0, end: 2, fps: 12).count, 24)
        XCTAssertThrowsError(try TimeRangeOption(start: 3, end: 2).clamped(to: 10)); XCTAssertTrue(try TimeRangeOption(start: 1, end: 0).clamped(to: 5) == (1, 5)); XCTAssertTrue(try TimeRangeOption(start: 0, end: 99).clamped(to: 5) == (0, 5))
    }

    func testFixture() async throws {
        let i = try await info(try fixture())
        XCTAssertEqual(i.duration, 2, accuracy: 0.1); XCTAssertEqual(i.video.count, 1); XCTAssertEqual(i.audio.count, 1)
    }

    func testCompress() async throws {
        let src = try fixture()
        var s = MediaSettings(); s.compress = VideoCompressOptions(quality: .small, codec: .hevc, maxShortSide: 120)
        let steps = ProgressBox()
        let r = try await MediaEngine.run(.compress, [src], s, plan: OutputPlan(), cancel: Cancel(), progress: { steps.add($0) })
        let out = try XCTUnwrap(r.output, r.note)
        XCTAssertEqual(out.lastPathComponent, "clip (compressed).mp4"); XCTAssertLessThan(FileSize.of(out), FileSize.of(src))
        let i = try await info(out); XCTAssertEqual(i.duration, 2, accuracy: 0.2); XCTAssertEqual(i.audio.count, 1)
        let (size, fmts) = try await i.video[0].load(.naturalSize, .formatDescriptions)
        XCTAssertEqual(size, CGSize(width: 160, height: 120)); XCTAssertEqual(CMFormatDescriptionGetMediaSubType(fmts[0]), kCMVideoCodecType_HEVC)
        XCTAssertEqual(steps.last, 1); XCTAssertGreaterThan(steps.count, 2)
    }

    func testCompressCancel() async throws {
        let src = try fixture(), c = Cancel(); c.cancel()
        let before = listing(Self.dir)
        do { _ = try await MediaEngine.run(.compress, [src], MediaSettings(), plan: OutputPlan(), cancel: c, progress: { _ in }); XCTFail() } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(listing(Self.dir), before)
    }

    func testTrimMuteConvert() async throws {
        let src = try fixture()
        var s = MediaSettings(); s.edit = VideoEditOptions(range: TimeRangeOption(start: 0.5, end: 1.5), mute: true, container: .mov)
        let out = try await mediaRun(.edit, [src], s).output!
        XCTAssertEqual(out.pathExtension, "mov"); let i = try await info(out)
        XCTAssertEqual(i.duration, 1, accuracy: 0.15); XCTAssertEqual(i.video.count, 1); XCTAssertTrue(i.audio.isEmpty, "muted")
        s.edit = VideoEditOptions(range: TimeRangeOption(start: 1, end: 0))
        let tail = try await mediaRun(.edit, [src], s).output!
        XCTAssertEqual(tail.pathExtension, "mp4"); let j = try await info(tail); XCTAssertEqual(j.duration, 1, accuracy: 0.15); XCTAssertEqual(j.audio.count, 1)
    }

    func testExtractAudio() async throws {
        let out = try await mediaRun(.extractAudio, [try fixture()]).output!
        XCTAssertEqual(out.pathExtension, "m4a"); let i = try await info(out)
        XCTAssertTrue(i.video.isEmpty); XCTAssertEqual(i.audio.count, 1); XCTAssertEqual(i.duration, 2, accuracy: 0.15)
    }

    func testGIFFrameCount() async throws {
        var s = MediaSettings(); s.gif = GIFOptions(range: TimeRangeOption(start: 0.5, end: 1.5), fps: 10, width: 80)
        let r = try await mediaRun(.gif, [try fixture()], s)
        let out = try XCTUnwrap(r.output); XCTAssertEqual(out.pathExtension, "gif")
        let src = CGImageSourceCreateWithURL(out as CFURL, nil)!
        XCTAssertEqual(CGImageSourceGetCount(src), 10); XCTAssertEqual(CGImageSourceGetType(src) as String?, UTType.gif.identifier)
        XCTAssertEqual(pixelSize(out)?.0, 80)
        let p = CGImageSourceCopyPropertiesAtIndex(src, 3, nil) as! [CFString: Any], g = p[kCGImagePropertyGIFDictionary] as! [CFString: Any]
        XCTAssertEqual(g[kCGImagePropertyGIFDelayTime] as! Double, 0.1, accuracy: 0.001)
        s.gif.range = TimeRangeOption(start: 0, end: 0); s.gif.fps = 5
        let all = try await mediaRun(.gif, [try fixture()], s).output!
        XCTAssertEqual(CGImageSourceGetCount(CGImageSourceCreateWithURL(all as CFURL, nil)!), 10)
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let l = NSLock(); private var v: [Double] = []
    func add(_ x: Double) { l.withLock { v.append(x) } }
    var last: Double? { l.withLock { v.last } }
    var count: Int { l.withLock { v.count } }
}

@MainActor final class MediaFeatureTests: XCTestCase {
    func testFeatureEndToEnd() async throws {
        let dir = tempDir(), out = tempDir(); defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: out) }
        let f = MediaToolsFeature()
        XCTAssertFalse(f.info.enabledByDefault); XCTAssertTrue(f.commands.allSatisfy { $0.id.hasPrefix("media-tools.") })
        let src = dir.appendingPathComponent("p.png"); MediaFixtures.write(MediaFixtures.picture(), src, type: .png)
        f.run(.convert, [src]); XCTAssertTrue(f.jobs.isEmpty, "does nothing while off")
        let reg = FeatureRegistry(); reg.register([f]); reg.activate(f); XCTAssertTrue(f.isRunning)
        f.folder = out.path; f.convert = ImageConvertOptions(format: .jpeg, resize: .longest(50))
        f.run(.convert, [src, src, dir.appendingPathComponent("missing.txt")])
        XCTAssertEqual(f.jobs.count, 1)
        let end = Date().addingTimeInterval(20)
        while f.hasActiveJobs, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        guard case .done(let u?, _) = f.jobs[0].status else { return XCTFail("\(f.jobs[0].status)") }
        XCTAssertEqual(u.deletingLastPathComponent().resolvingSymlinksInPath(), out.resolvingSymlinksInPath()); XCTAssertEqual(listing(dir), ["p.png"])
        reg.deactivate(f); XCTAssertTrue(f.jobs.isEmpty); f.folder = ""; f.convert = ImageConvertOptions()
    }
}

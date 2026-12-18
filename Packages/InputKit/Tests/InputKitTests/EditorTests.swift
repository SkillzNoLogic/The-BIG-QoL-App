import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import QoLCore
@testable import InputKit

/// Screenshot editor and capture picker: pure logic and an off-screen render.
@MainActor final class EditorTests: XCTestCase {
    func image(_ w: Int, _ h: Int, _ f: (CGContext) -> Void = { _ in }) -> CGImage {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: w, height: h)); f(c); return c.makeImage()!
    }
    /// Origin bottom left.
    func pixel(_ i: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
        var b = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &b, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(i, in: CGRect(x: -x, y: -y, width: i.width, height: i.height)); return (Int(b[0]), Int(b[1]), Int(b[2]), Int(b[3]))
    }

    func testUndoStack() {
        var u = UndoStack(0, limit: 3)
        XCTAssertFalse(u.canUndo); XCTAssertFalse(u.undo())
        u.apply { $0 = 1 }; u.apply { $0 = 2 }; u.apply { $0 = 2 } // no change, no step
        XCTAssertEqual(u.depth, 2); XCTAssertTrue(u.undo()); XCTAssertEqual(u.current, 1); XCTAssertTrue(u.canRedo)
        XCTAssertTrue(u.redo()); XCTAssertEqual(u.current, 2); XCTAssertFalse(u.redo())
        u.undo(); u.apply { $0 = 5 }; XCTAssertFalse(u.canRedo, "a new change drops what was undone")
        // A slider being dragged is one step.
        u.apply("pad") { $0 = 6 }; u.apply("pad") { $0 = 7 }; u.apply("pad") { $0 = 8 }
        u.undo(); XCTAssertEqual(u.current, 5)
        u.redo(); u.apply("pad") { $0 = 9 }; u.undo(); XCTAssertEqual(u.current, 8, "after undo/redo the same key starts a new step")
        for i in 10..<20 { u.apply { $0 = i } }
        XCTAssertEqual(u.depth, 3, "history is limited")
    }

    func testModelUndoCropStepsAndStyle() {
        let m = AnnotationModel(Shot(image: image(400, 300), scale: 2))
        var styled: ShotBackground?
        m.onStyleChange = { b, _ in styled = b }
        m.tool = .step
        for x in [50, 100, 150] { m.add(m.make(CGPoint(x: x, y: 50), CGPoint(x: x, y: 50))) }
        XCTAssertEqual(m.marks.map(\.number), [1, 2, 3])
        m.undo(); XCTAssertEqual(m.doc.nextStep, 3, "undoing a step frees its number")
        m.tool = .pen
        var pen = m.make(CGPoint(x: 10, y: 10), .zero); pen.points += [CGPoint(x: 11, y: 10)]; m.add(pen)
        XCTAssertEqual(m.marks.count, 2, "a dot of a freehand line is dropped")
        pen.points += [CGPoint(x: 40, y: 30), CGPoint(x: 80, y: 20)]; m.add(pen); XCTAssertEqual(m.marks.count, 3)
        XCTAssertEqual(m.marks[2].width, 12, "thickness is in points, marks in pixels")
        m.setCrop(CGRect(x: 380, y: 290, width: -200, height: -100.4)); XCTAssertEqual(m.doc.crop, CGRect(x: 180, y: 190, width: 200, height: 100))
        m.setCrop(CGRect(x: 0, y: 0, width: 3, height: 900)); XCTAssertNil(m.doc.crop, "too thin a crop means no crop")
        m.undo(); XCTAssertNotNil(m.doc.crop); m.undo(); XCTAssertNil(m.doc.crop)
        XCTAssertEqual(m.outputSize, CGSize(width: 400, height: 300))
        for p in [10.0, 20, 30] { m.change("bg-pad") { $0.background.enabled = true; $0.background.padding = p } }
        XCTAssertEqual(styled?.padding, 30); XCTAssertEqual(m.outputSize, CGSize(width: 520, height: 420))
        m.undo(); XCTAssertFalse(m.doc.background.enabled, "one slider drag is one undo"); XCTAssertEqual(styled?.enabled, false)
        m.redo(); XCTAssertEqual(m.doc.background.padding, 30)
    }

    func testMarksAndConstraints() {
        func a(_ t: Annotation.Tool, _ e: CGPoint, n: Int = 0) -> Annotation { Annotation(tool: t, start: .zero, end: e, color: .init(r: 1, g: 0, b: 0), width: 4, number: n) }
        XCTAssertTrue(a(.ellipse, CGPoint(x: 50, y: 2)).isEmpty); XCTAssertFalse(a(.ellipse, CGPoint(x: 50, y: 20)).isEmpty)
        XCTAssertTrue(a(.step, .zero).isEmpty); XCTAssertFalse(a(.step, .zero, n: 1).isEmpty); XCTAssertTrue(a(.crop, CGPoint(x: 90, y: 90)).isEmpty)
        XCTAssertEqual(Set(Annotation.Tool.allCases.map(\.key)).count, Annotation.Tool.allCases.count, "tool keys are unique")
        let l = AnnotationMath.constrain(.zero, CGPoint(x: 100, y: 10), tool: .line); XCTAssertEqual(l.x, 100.5, accuracy: 0.1); XCTAssertEqual(l.y, 0, accuracy: 1e-6)
        let d = AnnotationMath.constrain(.zero, CGPoint(x: 100, y: 90), tool: .arrow); XCTAssertEqual(d.x, d.y, accuracy: 1e-6)
        XCTAssertEqual(AnnotationMath.constrain(CGPoint(x: 10, y: 10), CGPoint(x: -20, y: 30), tool: .box), CGPoint(x: -20, y: 40))
        XCTAssertEqual(AnnotationMath.constrain(.zero, CGPoint(x: 7, y: 3), tool: .pen), CGPoint(x: 7, y: 3))
    }

    func testCropAndRedactGeometry() {
        let s = CGSize(width: 100, height: 80)
        XCTAssertEqual(CropMath.normalize(CGRect(x: -10, y: 70.6, width: 50.2, height: -40), in: s), CGRect(x: 0, y: 31, width: 40, height: 40))
        XCTAssertNil(CropMath.normalize(CGRect(x: 200, y: 0, width: 50, height: 50), in: s), "outside the picture")
        XCTAssertNil(CropMath.normalize(CGRect(x: -5, y: -5, width: 200, height: 200), in: s), "the whole picture is no crop")
        XCTAssertNil(CropMath.normalize(CGRect(x: 0, y: 0, width: 7, height: 50), in: s))
        let crop = CGRect(x: 20, y: 10, width: 50, height: 40)
        XCTAssertEqual(CropMath.visible(CGRect(x: 60, y: 0, width: 30, height: 20), crop: crop), CGRect(x: 40, y: 0, width: 10, height: 10))
        XCTAssertNil(CropMath.visible(CGRect(x: 0, y: 0, width: 10, height: 10), crop: crop))
        let g = ShotGeometry(layout: ShotLayout.layout(image: crop.size, scale: 2, background: ShotBackground(enabled: true, padding: 10)), crop: crop)
        XCTAssertEqual(g.toCanvas(CGPoint(x: 20, y: 10)), CGPoint(x: 20, y: 20)); XCTAssertEqual(g.toImage(g.toCanvas(CGPoint(x: 33, y: 44))), CGPoint(x: 33, y: 44))
    }

    func testBackgroundLayout() {
        let s = CGSize(width: 300, height: 200)
        let off = ShotLayout.layout(image: s, scale: 2, background: ShotBackground(enabled: false, padding: 50))
        XCTAssertEqual(off, .init(canvas: s, image: CGRect(origin: .zero, size: s), corner: 0, shadow: 0))
        let on = ShotLayout.layout(image: s, scale: 2, background: ShotBackground(enabled: true, padding: 24.3, corner: 10, shadow: 18))
        XCTAssertEqual(on.canvas, CGSize(width: 398, height: 298)); XCTAssertEqual(on.image, CGRect(x: 49, y: 49, width: 300, height: 200)); XCTAssertEqual(on.corner, 20); XCTAssertEqual(on.shadow, 36)
        XCTAssertEqual(ShotLayout.layout(image: CGSize(width: 30, height: 10), scale: 1, background: ShotBackground(enabled: true, padding: 5, corner: 40)).corner, 5, "corners at most half the short side")
        XCTAssertEqual(ShotLayout.layout(image: s, scale: 1, background: ShotBackground(enabled: true, padding: 0, shadow: 20)).shadow, 0, "no room, no shadow")
        let (a, b) = ShotLayout.gradient(canvas: CGSize(width: 200, height: 100), angle: 0); XCTAssertEqual(a.x, 0, accuracy: 1e-9); XCTAssertEqual(b.x, 200, accuracy: 1e-9); XCTAssertEqual(a.y, 50, accuracy: 1e-9)
        let (c, d) = ShotLayout.gradient(canvas: CGSize(width: 200, height: 100), angle: 90); XCTAssertEqual(c.y, 0, accuracy: 1e-9); XCTAssertEqual(d.y, 100, accuracy: 1e-9); XCTAssertEqual(c.x, 100, accuracy: 1e-9)
        let (e, f) = ShotLayout.gradient(canvas: CGSize(width: 100, height: 100), angle: 45); XCTAssertEqual(e.x, 0, accuracy: 1e-9); XCTAssertEqual(f.y, 100, accuracy: 1e-9)
    }

    func testWatermarkLayout() {
        let z = ShotLayout.watermarkSize(natural: CGSize(width: 200, height: 50), image: CGSize(width: 1000, height: 600), fraction: 0.2)
        XCTAssertEqual(z, CGSize(width: 200, height: 50))
        XCTAssertEqual(ShotLayout.watermarkSize(natural: CGSize(width: 10, height: 100), image: CGSize(width: 1000, height: 600), fraction: 0.5), CGSize(width: 30, height: 300), "never taller than half the picture")
        XCTAssertEqual(ShotLayout.watermarkSize(natural: .zero, image: CGSize(width: 10, height: 10), fraction: 0.5), .zero)
        let r = CGRect(x: 10, y: 20, width: 1000, height: 600), w = CGSize(width: 100, height: 40)
        XCTAssertEqual(ShotLayout.watermark(w, in: r, place: .bottomRight), CGRect(x: 892, y: 38, width: 100, height: 40))
        XCTAssertEqual(ShotLayout.watermark(w, in: r, place: .topLeft), CGRect(x: 28, y: 562, width: 100, height: 40))
        XCTAssertEqual(ShotLayout.watermark(w, in: r, place: .center).midX, r.midX)
        XCTAssertFalse(ShotWatermark(enabled: true, kind: .text, text: "  ").isUsable); XCTAssertFalse(ShotWatermark(enabled: false, text: "x").isUsable); XCTAssertTrue(ShotWatermark(enabled: true, text: "x").isUsable)
    }

    /// Draws every kind of mark, a crop, a background and a watermark at full resolution, off the main thread, to a PNG.
    func testRenderToPNG() async throws {
        let base = image(400, 300) { c in c.setFillColor(CGColor(srgbRed: 0, green: 0.6, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 400, height: 150)) }
        let m = AnnotationModel(Shot(image: base, scale: 1)); m.color = CodableColor(r: 0, g: 0, b: 1); m.width = 4
        for (t, a, b) in [(Annotation.Tool.redact, CGPoint(x: 120, y: 120), CGPoint(x: 180, y: 180)), (.ellipse, CGPoint(x: 200, y: 160), CGPoint(x: 290, y: 240)),
                          (.line, CGPoint(x: 60, y: 200), CGPoint(x: 110, y: 270)), (.arrow, CGPoint(x: 300, y: 40), CGPoint(x: 360, y: 120)), (.box, CGPoint(x: 70, y: 60), CGPoint(x: 110, y: 100))] {
            m.tool = t; m.add(m.make(a, b))
        }
        m.tool = .pen; var p = m.make(CGPoint(x: 250, y: 60), .zero); p.points += [CGPoint(x: 260, y: 80), CGPoint(x: 280, y: 70), CGPoint(x: 290, y: 90)]; m.add(p)
        m.tool = .step; m.add(m.make(CGPoint(x: 330, y: 250), .zero)); m.tool = .text; m.add(m.make(CGPoint(x: 210, y: 140), .zero, text: "Hi"))
        m.tool = .highlight; m.color = CodableColor(r: 1, g: 1, b: 0); m.add(m.make(CGPoint(x: 20, y: 160), CGPoint(x: 60, y: 200)))
        m.setCrop(CGRect(x: 50, y: 30, width: 320, height: 250))
        m.change { $0.background = ShotBackground(enabled: true, fill: .solid, color1: CodableColor(r: 1, g: 0, b: 0), padding: 20, corner: 0, shadow: 0)
                   $0.watermark = ShotWatermark(enabled: true, kind: .text, text: "QoL", place: .bottomLeft, opacity: 1, size: 0.2) }
        let r = await m.render().image
        XCTAssertEqual(r.width, 360); XCTAssertEqual(r.height, 290)
        func at(_ x: CGFloat, _ y: CGFloat) -> (Int, Int, Int, Int) { let c = m.composer().geometry.toCanvas(CGPoint(x: x, y: y)); return pixel(r, Int(c.x), Int(c.y)) }
        XCTAssertEqual(pixel(r, 5, 5).0, 255); XCTAssertEqual(pixel(r, 5, 5).1, 0, "solid background")
        XCTAssertTrue(at(150, 150) == (0, 0, 255, 255), "redact is a solid box in the mark colour: \(at(150, 150))")
        XCTAssertGreaterThan(at(245, 160).2, 200, "ellipse edge"); XCTAssertEqual(at(245, 200).0, 255, "ellipse is hollow")
        XCTAssertGreaterThan(at(323, 250).2, 200, "numbered step"); XCTAssertLessThan(at(323, 250).0, 80); XCTAssertEqual(at(200, 50).1, 153, "untouched area keeps its colour")
        XCTAssertLessThan(at(55, 180).2, 130, "highlighter tints yellow"); XCTAssertGreaterThan(at(55, 180).0, 240)
        let brightest = (28..<92).flatMap { x in (28..<52).map { y in let p = pixel(r, x, y); return p.0 + p.1 + p.2 } }.max() ?? 0
        XCTAssertGreaterThan(brightest, 650, "white watermark text at the bottom left over green")
        let out = ImageFile.tempFolder().appendingPathComponent("annotated.png")
        let d = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!; CGImageDestinationAddImage(d, r, nil); XCTAssertTrue(CGImageDestinationFinalize(d))
        let back = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(out as CFURL, nil)!, 0, nil)!
        XCTAssertEqual(back.width, 360); XCTAssertTrue(pixel(back, 5, 5) == (255, 0, 0, 255))
        // Rounded corners and a gradient leave the corners clear and fill the padding.
        m.change { $0.crop = nil; $0.watermark.enabled = false; $0.background = ShotBackground(enabled: true, fill: .gradient, color1: CodableColor(r: 0, g: 0, b: 0), color2: CodableColor(r: 1, g: 1, b: 1), angle: 0, padding: 10, corner: 30, shadow: 0) }
        let g = await m.render().image
        XCTAssertLessThan(pixel(g, 2, 150).0, 20); XCTAssertGreaterThan(pixel(g, 417, 150).0, 235)
        XCTAssertLessThan(pixel(g, 12, 12).1, 30, "the rounded corner shows the background, not the picture")
        let noEdits = AnnotationModel(Shot(image: base, scale: 1)); let same = await noEdits.render().image; XCTAssertTrue(same === base, "nothing to draw, nothing drawn")
    }

    func testLoupeMath() {
        let f = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        XCTAssertTrue(LoupeMath.pixel(at: CGPoint(x: -1440, y: 900), screen: f, scale: 2) == (0, 0)); XCTAssertTrue(LoupeMath.pixel(at: CGPoint(x: -0.2, y: 0.2), screen: f, scale: 2) == (2879, 1799))
        let w = LoupeMath.window(around: (0, 5), count: 13); XCTAssertEqual(w, CGRect(x: -6, y: -1, width: 13, height: 13))
        let inside = w.intersection(CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertEqual(LoupeMath.destination(of: inside, window: w, in: CGRect(x: 0, y: 0, width: 130, height: 130)), CGRect(x: 60, y: 0, width: 70, height: 120))
        let i = image(4, 2) { c in c.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 3, y: 1, width: 1, height: 1)) }
        XCTAssertEqual(LoupeMath.color(i, at: (3, 0)).map { ColorFormat.hex.string($0) }, "#FF0000", "top right in top-left coordinates")
        XCTAssertEqual(LoupeMath.color(i, at: (3, 1)).map { ColorFormat.hex.string($0) }, "#FFFFFF"); XCTAssertNil(LoupeMath.color(i, at: (4, 0)))
    }

    func testCapturePicker() {
        XCTAssertEqual(CaptureKind.allCases.map(\.key), Array("1234567"))
        XCTAssertTrue(CaptureKind.colour.mode(.area) == .point); XCTAssertTrue(CaptureKind.record.mode(.window) == .window); XCTAssertTrue(CaptureKind.record.mode(.screen) == .screen); XCTAssertTrue(CaptureKind.qr.mode(.window) == .area)
        let s = CapturePickerState(kind: .record, target: .area, available: [.area, .window, .text])
        XCTAssertEqual(s.kind, .area, "an unavailable kind falls back to the first available")
        var changes = 0; s.changed = { changes += 1 }
        XCTAssertTrue(s.select(key: "2")); XCTAssertEqual(s.kind, .window); XCTAssertFalse(s.select(key: "4"), "recorder is off"); XCTAssertFalse(s.select(key: "a"))
        XCTAssertTrue(s.select(key: "5")); XCTAssertEqual(s.hint, "Drag over text"); XCTAssertEqual(changes, 2)
        let r = CapturePickerState(kind: .record, target: .area, available: Set(CaptureKind.allCases)); XCTAssertTrue(r.select(key: "w")); XCTAssertEqual(r.target, .window); XCTAssertTrue(r.mode == .window)
        for k in CaptureKind.allCases { XCTAssertNotNil(NSImage(systemSymbolName: k.icon, accessibilityDescription: nil), k.icon); XCTAssertNotNil(InputKit.features().first { $0.id == k.featureID }, k.featureID) }
    }
}

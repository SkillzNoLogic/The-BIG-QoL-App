import XCTest
import CoreGraphics
import QoLCore
@testable import DeskKit

final class DDCTests: XCTestCase {
    /// Recorded from a Dell S2722QC: brightness 71 of 100.
    let dell: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x47, 0x87, 0x6E]
    /// Recorded from an Apple Thunderbolt Display.
    let apple: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xA5, 0x00]

    func testEncoding() {
        XCTAssertEqual(DDCPacket.get(0x10), [0x82, 0x01, 0x10, 0xAC])
        let s = DDCPacket.set(0x10, 0x1234)
        XCTAssertEqual(Array(s.dropLast()), [0x84, 0x03, 0x10, 0x12, 0x34])
        XCTAssertEqual(s.reduce(0x6E ^ 0x51, ^), 0, "sum over everything including the checksum is zero")
    }
    func testDecoding() throws {
        XCTAssertEqual(try DDCPacket.decode(dell, expecting: 0x10), .init(code: 0x10, current: 71, maximum: 100))
        func err(_ b: [UInt8], _ code: UInt8 = 0x10) -> DDCError? { do { _ = try DDCPacket.decode(b, expecting: code); return nil } catch { return error as? DDCError } }
        XCTAssertEqual(err(dell, 0x12), .malformed, "late answer to another question")
        var bad = dell; bad[9] = 0x46; XCTAssertEqual(err(bad), .checksum)
        XCTAssertEqual(err([]), .noReply); XCTAssertEqual(err([UInt8](repeating: 0, count: 12)), .noReply); XCTAssertEqual(err([UInt8](repeating: 0xFF, count: 12)), .noReply)
        XCTAssertEqual(err([0x6E, 0x80, 0xBE, 0, 0, 0, 0, 0, 0, 0, 0, 0]), .noReply); XCTAssertEqual(err(Array(dell.prefix(9))), .malformed); XCTAssertEqual(err([1, 2, 3, 4]), .malformed)
        var unsupported = dell; unsupported[3] = 1; unsupported[10] ^= 1; XCTAssertEqual(err(unsupported), .unsupported)
    }
    func testThunderboltDisplayReplyIsNotTakenForAValue() {
        XCTAssertThrowsError(try DDCPacket.decode(apple, expecting: 0x10)) { XCTAssertEqual($0 as? DDCError, .unsupported) }
    }
    func testEDID() {
        let head: [UInt8] = [0, 255, 255, 255, 255, 255, 255, 0, 0x10, 0xAC, 0xE0, 0xA1, 0x42, 0x41, 0x4F, 0x30]
        XCTAssertEqual(EDIDInfo(head + [UInt8](repeating: 0, count: 112)), EDIDInfo(vendor: 4268, product: 41440, serial: 810500418))
        XCTAssertNil(EDIDInfo([1, 2, 3])); XCTAssertNil(EDIDInfo([UInt8](repeating: 0, count: 128)))
    }
    func testMatching() {
        let dell = EDIDInfo(vendor: 4268, product: 41440, serial: 1), tb = EDIDInfo(vendor: 1552, product: 37415, serial: 2)
        let d = "IOService:/AppleARMPE/arm-io/dispext", s = "IOService:/AppleARMPE/arm-io/dcpext"
        XCTAssertEqual(DDCMatch.pipe(d + "1@14000000/x"), "ext1"); XCTAssertEqual(DDCMatch.pipe(s + "0@89C00000"), "ext0"); XCTAssertNil(DDCMatch.pipe("usb"))
        // Order must not matter, and two identical monitors are told apart by the port.
        XCTAssertEqual(DDCMatch.match([.init(id: 2, edid: dell, location: d + "1@"), .init(id: 3, edid: tb, location: d + "0@")], [.init(edid: tb, path: s + "0@"), .init(edid: dell, path: s + "1@")]), [2: 1, 3: 0])
        XCTAssertEqual(DDCMatch.match([.init(id: 2, edid: dell, location: d + "1@"), .init(id: 3, edid: dell, location: d + "0@")], [.init(edid: dell, path: s + "0@"), .init(edid: dell, path: s + "1@")]), [2: 1, 3: 0])
        XCTAssertEqual(DDCMatch.match([.init(id: 2, edid: dell, location: "")], [.init(edid: tb, path: s + "0@")]), [:], "never drive the wrong monitor")
        XCTAssertEqual(DDCMatch.match([.init(id: 2, edid: dell, location: "")], [.init(edid: nil, path: "x")]), [:])
        XCTAssertEqual(DDCMatch.match([], []), [:])
    }

    final class Fake: DDCTransport {
        var replies: [[UInt8]?] = [], written: [[UInt8]] = [], failWrites = 0, onWrite: (() -> Void)?
        func write(_ b: [UInt8]) -> Bool { onWrite?(); if failWrites > 0 { failWrites -= 1; return false }; written.append(b); return true }
        func read(_ n: Int) -> [UInt8]? { replies.isEmpty ? nil : replies.removeFirst() }
    }
    func get(_ f: Fake) -> Result<DDCPacket.Reply, DDCError>? {
        let c = DDCChannel(f, pause: { _ in }); var r: Result<DDCPacket.Reply, DDCError>?
        c.get(.brightness) { r = $0 }; c.waitUntilIdle(); return r
    }
    func testRetries() {
        let f = Fake(); var corrupt = dell; corrupt[10] = 0
        f.failWrites = 1; f.replies = [nil, corrupt, dell]
        XCTAssertEqual(get(f), .success(.init(code: 0x10, current: 71, maximum: 100))); XCTAssertEqual(f.written.count, 3)
        XCTAssertEqual(get(Fake()), .failure(.transport))
    }
    func testOnlyNewestValueIsSent() {
        let f = Fake(), started = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        var first = true
        f.onWrite = { if first { first = false; started.signal(); go.wait() } }
        let c = DDCChannel(f, pause: { _ in })
        c.set(.brightness, 1); started.wait()
        for v in 2...50 { c.set(.brightness, UInt16(v)) }
        c.set(.contrast, 9); go.signal(); c.waitUntilIdle()
        XCTAssertEqual(f.written.count, 3)
        XCTAssertTrue(f.written.contains(DDCPacket.set(0x10, 50))); XCTAssertTrue(f.written.contains(DDCPacket.set(0x12, 9)))
        c.set(.brightness, 7); c.waitUntilIdle(); XCTAssertEqual(f.written.last, DDCPacket.set(0x10, 7), "works again after going idle")
        var failed = false; f.failWrites = 99; c.set(.brightness, 8) { failed = true }; c.waitUntilIdle(); XCTAssertTrue(failed)
    }
}

final class DisplayLogicTests: XCTestCase {
    func testBrightnessSteps() {
        func s(_ b: Double, _ d: Double, _ up: Bool, dim: Bool = true) -> [Double] { let r = BrightnessScale.step(brightness: b, dim: d, up: up, allowDim: dim); return [r.brightness, r.dim] }
        XCTAssertEqual(s(0.5, 0, true), [0.5625, 0]); XCTAssertEqual(s(1, 0, true), [1, 0]); XCTAssertEqual(s(0.03, 0, false), [0, 0])
        XCTAssertEqual(s(0, 0, false), [0, 0.0625]); XCTAssertEqual(s(0, 0.0625, true), [0, 0]); XCTAssertEqual(s(0, 0, false, dim: false), [0, 0])
        XCTAssertEqual(s(0, 0.85, false), [0, 0.85])
    }
    func testBrightnessKeys() {
        XCTAssertTrue(BrightnessKey.decodeMedia(subtype: 8, data1: 0x0002_0A00)! == (true, true)); XCTAssertTrue(BrightnessKey.decodeMedia(subtype: 8, data1: 0x0003_0B00)! == (false, false))
        XCTAssertNil(BrightnessKey.decodeMedia(subtype: 8, data1: 0x0000_0A00), "volume key"); XCTAssertNil(BrightnessKey.decodeMedia(subtype: 7, data1: 0x0002_0A00))
        XCTAssertEqual(BrightnessKey.decodeKey(144), true); XCTAssertEqual(BrightnessKey.decodeKey(145), false); XCTAssertNil(BrightnessKey.decodeKey(0))
    }
    func mode(_ w: Int, _ h: Int, _ k: Int = 1, _ hz: Double = 60, id: Int32 = 0) -> ModeInfo { ModeInfo(id: id, width: w, height: h, pixelWidth: w * k, pixelHeight: h * k, hz: hz) }
    func testModeGroups() {
        let g = ModeCatalog.groups([mode(1920, 1080), mode(1920, 1080, 2), mode(1920, 1080, 2, 30), mode(1920, 1080, 2, id: 5), mode(3840, 2160), mode(320, 200)])
        XCTAssertEqual(g.map(\.id), ["3840x2160", "1920x1080h", "1920x1080"])
        XCTAssertEqual(g[1].modes.map(\.hz), [60, 30]); XCTAssertEqual(g[1].best(near: 29)?.hz, 30)
        XCTAssertEqual(ModeCatalog.groups([mode(1920, 1080), mode(1920, 1080, 2)], hiDPIOnly: true).count, 1); XCTAssertEqual(ModeCatalog.groups([]), [])
    }
    func testTrial() {
        var t = TrialCountdown(seconds: 2)
        XCTAssertFalse(t.tick()); XCTAssertTrue(t.tick()); XCTAssertEqual(t.state, .reverted); XCTAssertFalse(t.tick()); t.keep(); XCTAssertEqual(t.state, .reverted)
        var k = TrialCountdown(); k.keep(); XCTAssertFalse(k.tick()); XCTAssertEqual(k.state, .kept)
    }
    func testMakeMain() {
        let r = ArrangeMath.makeMain(2, bounds: [1: CGRect(x: 0, y: 0, width: 10, height: 10), 2: CGRect(x: -20, y: 5, width: 20, height: 20)])
        XCTAssertEqual(r, [1: CGPoint(x: 20, y: -5), 2: .zero]); XCTAssertEqual(ArrangeMath.makeMain(9, bounds: [:]), [:])
    }
    func testDisconnectRule() {
        XCTAssertNil(DisconnectRule.refusal(1, active: [1, 2])); XCTAssertNotNil(DisconnectRule.refusal(1, active: [1])); XCTAssertNotNil(DisconnectRule.refusal(3, active: [1, 2]))
        XCTAssertNotNil(DisconnectRule.refusal(1, active: [1, 2], builtinWithLidClosed: 2))
    }
    func testAppBrightness() {
        var l = AppBrightnessLogic(); let r = [BrightnessRule(bundleID: "v", level: 1), BrightnessRule(bundleID: "n", level: 0.2)]
        XCTAssertEqual(l.activated("x", rules: r, current: ["d": 0.5]), .none)
        XCTAssertEqual(l.activated("v", rules: r, current: ["d": 0.5]), .set(1)); XCTAssertEqual(l.activated("n", rules: r, current: ["d": 1]), .set(0.2))
        XCTAssertEqual(l.activated("x", rules: r, current: ["d": 0.2]), .restore(["d": 0.5]), "back to the brightness before the first rule"); XCTAssertEqual(l.leave(), .none)
    }
    func testColour() {
        let n = ColorTemperature.rgb(6500); XCTAssertEqual(n.g, 1, accuracy: 1e-9); XCTAssertEqual(n.b, 1, accuracy: 1e-9)
        var last = RGB()
        for k in stride(from: 6400.0, through: 1000, by: -100) { let c = ColorTemperature.rgb(k); XCTAssertLessThanOrEqual(c.g, last.g); XCTAssertLessThanOrEqual(c.b, last.b); XCTAssertTrue((0...1).contains(c.b)); last = c }
        XCTAssertEqual(GammaCoordinator.scaled([0, 0.5, 1], 0.5), [0, 0.25, 0.5])
        XCTAssertEqual(NightTintFeature.multiplier(.red, kelvin: 0, red: 1), RGB(r: 1, g: 0, b: 0))
        XCTAssertEqual(XDRBrightnessFeature.effective(boost: 2, headroom: 1.4), 1.4); XCTAssertEqual(XDRBrightnessFeature.effective(boost: 2, headroom: 0), 1)
    }
    func testSchedule() {
        XCTAssertTrue(TintSchedule.isActive(now: 23 * 60, from: 1200, to: 420)); XCTAssertTrue(TintSchedule.isActive(now: 60, from: 1200, to: 420)); XCTAssertFalse(TintSchedule.isActive(now: 420, from: 1200, to: 420))
        XCTAssertTrue(TintSchedule.isActive(now: 600, from: 540, to: 660)); XCTAssertFalse(TintSchedule.isActive(now: 660, from: 540, to: 660)); XCTAssertTrue(TintSchedule.isActive(now: 0, from: 5, to: 5))
    }
    func testClarityAdvice() {
        XCTAssertEqual(TextClarityLogic.ppi(pixels: CGSize(width: 2560, height: 1440), millimeters: CGSize(width: 597, height: 336))!, 108.9, accuracy: 0.1)
        XCTAssertNil(TextClarityLogic.ppi(pixels: .zero, millimeters: .zero))
        let px = CGSize(width: 2560, height: 1440)
        XCTAssertTrue(TextClarityLogic.advice(scale: 1, ppi: 109, pixels: px, native: px).contains("1×"))
        XCTAssertTrue(TextClarityLogic.advice(scale: 2, ppi: 163, pixels: CGSize(width: 5120, height: 2880), native: CGSize(width: 3840, height: 2160)).contains("scaled down"))
    }
}

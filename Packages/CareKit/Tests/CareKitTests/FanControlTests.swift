import XCTest
import QoLCore
import FanHelperCore
@testable import CareKit

final class FanControlTests: XCTestCase {
    let l = FanLimits(min: 2317, max: 6800)
    func p(_ x: [(Double, Double)]) -> [CurvePoint] { x.map { CurvePoint(temp: $0.0, rpm: $0.1) } }

    // MARK: Curve

    func testCurveInterpolation() {
        let c = p([(50, 2000), (70, 4000), (90, 6000)])
        XCTAssertEqual(FanCurve.rpm(c, at: 20), 2000); XCTAssertEqual(FanCurve.rpm(c, at: 50), 2000); XCTAssertEqual(FanCurve.rpm(c, at: 60), 3000)
        XCTAssertEqual(FanCurve.rpm(c, at: 70), 4000); XCTAssertEqual(FanCurve.rpm(c, at: 85), 5500); XCTAssertEqual(FanCurve.rpm(c, at: 120), 6000)
        XCTAssertNil(FanCurve.rpm([], at: 50)); XCTAssertEqual(FanCurve.rpm(p([(60, 3000)]), at: 10), 3000)
        XCTAssertEqual(FanCurve.rpm(p([(90, 6000), (50, 2000)]), at: 70), 4000, "order does not matter")
    }
    func testCurveNormalisationNeverSlowsWhenHotter() {
        let n = FanCurve.normalized(p([(80, 3000), (50, 2500), (60, 5000), (60, 4000), (.nan, 1), (70, .infinity)]))
        XCTAssertEqual(n, p([(50, 2500), (60, 5000), (80, 5000)]))
        for t in stride(from: 30.0, through: 100, by: 0.5) { XCTAssertLessThanOrEqual(FanCurve.rpm(n, at: t)!, FanCurve.rpm(n, at: t + 0.5)!) }
        XCTAssertEqual(FanCurve.normalized((0..<20).map { CurvePoint(temp: Double($0), rpm: 1) }).count, FanCurve.maxPoints)
        XCTAssertEqual(FanCurve.normalized(FanCurve.defaults), FanCurve.defaults, "defaults are already valid")
    }

    // MARK: Hysteresis and rate limiting

    func testHysteresis() {
        XCTAssertEqual(CurveController.hysteresisTemp(previous: nil, new: 60, band: 3), 60)
        XCTAssertEqual(CurveController.hysteresisTemp(previous: 60, new: 61, band: 3), 61, "rises count at once")
        XCTAssertEqual(CurveController.hysteresisTemp(previous: 60, new: 58, band: 3), 60, "small drops are ignored")
        XCTAssertEqual(CurveController.hysteresisTemp(previous: 60, new: 57, band: 3), 57)
        XCTAssertEqual(CurveController.hysteresisTemp(previous: 60, new: 59.9, band: 0), 59.9)
    }
    func testRateLimit() {
        XCTAssertEqual(CurveController.step(from: 3000, to: 6000, dt: 1, up: 900, down: 300), 3900)
        XCTAssertEqual(CurveController.step(from: 3000, to: 3500, dt: 1, up: 900, down: 300), 3500, "never overshoots")
        XCTAssertEqual(CurveController.step(from: 5000, to: 2000, dt: 2, up: 900, down: 300), 4400)
        XCTAssertEqual(CurveController.step(from: 5000, to: 2000, dt: -5, up: 900, down: 300), 5000, "negative time does nothing")
        XCTAssertEqual(CurveController.step(from: 5000, to: 5000, dt: 1, up: 900, down: 300), 5000)
    }
    func testControllerClampsSeedsAndRamps() {
        var c = CurveController(); c.hysteresis = 3; c.rampUp = 1000; c.rampDown = 200
        let curve = p([(50, 1000), (90, 9000)])
        XCTAssertEqual(c.update(temp: 40, curve: curve, limits: l, dt: 1, current: 0), 2317, "below the fan's minimum is clamped, the stopped fan seeds at the minimum")
        XCTAssertEqual(c.update(temp: 95, curve: curve, limits: l, dt: 1, current: 0), 3317, "ramps up by 1000/s")
        for _ in 0..<10 { _ = c.update(temp: 95, curve: curve, limits: l, dt: 1, current: 0) }
        XCTAssertEqual(c.output, 6800, "never above the maximum")
        XCTAssertEqual(c.update(temp: 93, curve: curve, limits: l, dt: 1, current: 0), 6800, "within hysteresis: holds")
        XCTAssertEqual(c.update(temp: 50, curve: curve, limits: l, dt: 1, current: 0), 6600, "slows by at most 200/s")
        XCTAssertEqual(c.update(temp: 50, curve: [], limits: l, dt: 1, current: 0), 6800, "an empty curve means full speed")
        c.reset(); XCTAssertNil(c.output); XCTAssertEqual(c.update(temp: 70, curve: curve, limits: l, dt: 1, current: 4000), 5000)
    }
    func testClamp() {
        XCTAssertEqual(l.clamp(100), 2317); XCTAssertEqual(l.clamp(9000), 6800); XCTAssertEqual(l.clamp(3000), 3000); XCTAssertEqual(l.clamp(.nan), 2317)
        XCTAssertTrue(l.isSane); for b in [FanLimits(min: 0, max: 6000), FanLimits(min: 3000, max: 2000), FanLimits(min: 1, max: 90_000), FanLimits(min: .nan, max: 1)] { XCTAssertFalse(b.isSane) }
    }

    // MARK: Protocol

    func testCommandParsing() {
        let ok: [(String, FanCommand)] = [("PING", .ping), ("INFO", .info), ("BYE", .bye), ("AUTO ALL", .autoAll), ("AUTO 1", .auto(fan: 1)), ("SET 0 2400", .set(fan: 0, rpm: 2400)), ("SET 9 0", .set(fan: 9, rpm: 0))]
        for (s, c) in ok { XCTAssertEqual(FanCommand.parse(s), c, s); XCTAssertEqual(FanCommand.parse(c.line), c) }
        for s in ["", "ping", " PING", "PING ", "PING\r", "SET  0 2400", "SET 0 2400 1", "SET 0", "SET -1 2400", "SET 0 -2400", "SET +0 2400", "SET 0 02400", "SET 10 2400",
                  "SET 0 123456", "SET 0 24.5", "SET 0 0x10", "SET 0\t2400", "AUTO all", "AUTO", "AUTO 1 2", "AUTO ALL ALL", "SET ٣ 2400", "SET 0 ２４００", "INFO\0", String(repeating: "A", count: 100), "RM /"] {
            XCTAssertNil(FanCommand.parse(s), s.debugDescription)
        }
    }
    func testInfoRoundTrip() {
        let i = FanHelperInfo(version: 1, watchdog: 6, hardLimit: 100, fans: [l, FanLimits(min: 1200, max: 5000)])
        XCTAssertEqual(i.line, "OK v=1 wd=6 limit=100 fans=2317:6800,1200:5000"); XCTAssertEqual(FanHelperInfo.parse(i.line), i)
        XCTAssertEqual(FanHelperInfo.parse("OK v=1 wd=6 limit=100 fans=")?.fans, [])
        for s in ["ERR x", "OK v=1", "OK v=x wd=6 limit=100 fans=", "OK v=1 wd=6 limit=100 fans=1:2:3"] { XCTAssertNil(FanHelperInfo.parse(s), s) }
    }
    func testWritableKeysAreOnlyModeTargetAndUnlock() {
        for k in ["F0Md", "F1Tg", "F9Md", "Ftst"] { XCTAssertTrue(FanHelper.isWritableKey(k), k) }
        for k in ["F0Mn", "F0Mx", "F0Ac", "FNum", "FAMd", "F0md", "Tp01", "#KEY", "F0Tgx", "MSDW", "", "Ft", "ftst"] { XCTAssertFalse(FanHelper.isWritableKey(k), k) }
    }

    // MARK: Helper session, watchdog and safety

    func testSessionValidation() {
        var s = FanSession(limits: [l, FanLimits(min: 0, max: 0)], now: 0)
        XCTAssertEqual(s.handle("SET 0 2400", now: 1), .init(reply: "OK", actions: [.setTarget(fan: 0, rpm: 2400)])); XCTAssertEqual(s.manual, [0])
        XCTAssertEqual(s.handle("SET 0 2316", now: 1).reply, "ERR range 2317 6800"); XCTAssertEqual(s.handle("SET 0 6801", now: 1).reply, "ERR range 2317 6800")
        XCTAssertEqual(s.handle("SET 0 6800", now: 1).actions, [.setTarget(fan: 0, rpm: 6800)])
        XCTAssertEqual(s.handle("SET 1 2400", now: 1).reply, "ERR limits", "a fan with unreadable limits is never set")
        XCTAssertEqual(s.handle("SET 2 2400", now: 1).reply, "ERR fan"); XCTAssertEqual(s.handle("AUTO 5", now: 1).reply, "ERR fan")
        XCTAssertEqual(s.handle("AUTO 0", now: 1), .init(reply: "OK", actions: [.auto(fan: 0)])); XCTAssertTrue(s.manual.isEmpty)
        XCTAssertEqual(s.handle("AUTO ALL", now: 1).actions, [.auto(fan: 0), .auto(fan: 1)])
        XCTAssertEqual(s.handle("INFO", now: 1).reply, "OK v=\(FanHelper.version) wd=6 limit=100 fans=2317:6800,0:0")
        let bye = s.handle("BYE", now: 1); XCTAssertTrue(bye.close); XCTAssertEqual(bye.actions.count, 2)
        XCTAssertEqual(s.handle("garbage", now: 50).reply, "ERR syntax"); XCTAssertEqual(s.lastHeard, 1, "invalid lines are not heartbeats")
    }
    func testWatchdog() {
        XCTAssertFalse(Watchdog.expired(last: 10, now: 16, timeout: 6)); XCTAssertTrue(Watchdog.expired(last: 10, now: 16.1, timeout: 6)); XCTAssertTrue(Watchdog.expired(last: 10, now: 9, timeout: 6), "clock went backwards")
        var s = FanSession(limits: [l], now: 0)
        XCTAssertTrue(s.tick(now: 100, hottest: 50).actions.isEmpty, "nothing manual: nothing to do")
        _ = s.handle("SET 0 3000", now: 100)
        for t in stride(from: 101.0, through: 130, by: 1) { _ = s.handle("PING", now: t); XCTAssertTrue(s.tick(now: t + 0.5, hottest: 60).actions.isEmpty) }
        let r = s.tick(now: 137, hottest: 60); XCTAssertEqual(r.actions, [.auto(fan: 0)]); XCTAssertEqual(r.reason?.hasPrefix("watchdog"), true); XCTAssertTrue(s.manual.isEmpty)
        XCTAssertTrue(s.tick(now: 200, hottest: 60).actions.isEmpty, "reverts once")
    }
    func testHelperOverheatAndUnreadableSensors() {
        var s = FanSession(limits: [l], now: 0)
        _ = s.handle("SET 0 3000", now: 0); XCTAssertEqual(s.tick(now: 1, hottest: nil).actions, [.auto(fan: 0)], "no temperature: revert")
        _ = s.handle("SET 0 3000", now: 1); XCTAssertEqual(s.tick(now: 2, hottest: 99.9).actions, []); XCTAssertEqual(s.tick(now: 2, hottest: 100).actions, [.auto(fan: 0)])
        XCTAssertEqual(s.handle("SET 0 6800", now: 3).reply, "ERR overheat"); _ = s.tick(now: 4, hottest: 92); XCTAssertEqual(s.handle("SET 0 6800", now: 4).reply, "ERR overheat", "needs to cool below 90")
        _ = s.tick(now: 5, hottest: 89); XCTAssertEqual(s.handle("SET 0 6800", now: 5).reply, "OK")
        XCTAssertEqual(s.end(), [.auto(fan: 0)]); XCTAssertTrue(s.manual.isEmpty)
    }
    func testChipSensors() {
        // Patterns read from an M2 Pro: several T* keys hold numbers that are not temperatures.
        let r: [(String, Double)] = [("Tp01", 6.7), ("Tp1C", 64.1), ("Te05", 51.6), ("Tg0X", 52), ("Tf06", 109.3), ("Tf04", 50.2), ("Tp00", 0)]
        XCTAssertEqual(ChipSensors.hottest(r), 64.1); XCTAssertEqual(ChipSensors.hottest(r, prefixes: ["Tg"]), 52)
        XCTAssertEqual(ChipSensors.hottest([("Tf04", 50.2), ("Tf01", 8)]), 50.2, "Tf only when nothing else exists")
        XCTAssertEqual(ChipSensors.hottest([("Tp01", 130)]), 130, "a real overheat is not filtered away"); XCTAssertNil(ChipSensors.hottest([("Tp01", 5), ("Tp02", 400)]))
        XCTAssertTrue(ChipSensors.isCandidate("Tp1C")); XCTAssertFalse(ChipSensors.isCandidate("TB0T")); XCTAssertFalse(ChipSensors.isCandidate("Tp1"))
    }
    func testAppSafetyAndSending() {
        XCTAssertNotNil(FanSafety.revertReason(hottest: nil, limit: 95)); XCTAssertNil(FanSafety.revertReason(hottest: 94.9, limit: 95)); XCTAssertNotNil(FanSafety.revertReason(hottest: 95, limit: 95))
        XCTAssertTrue(FanSafety.shouldSend(new: 3000, last: nil, lastAt: 0, now: 0)); XCTAssertFalse(FanSafety.shouldSend(new: 3010, last: 3000, lastAt: 10, now: 11))
        XCTAssertTrue(FanSafety.shouldSend(new: 3025, last: 3000, lastAt: 10, now: 11)); XCTAssertTrue(FanSafety.shouldSend(new: 3000, last: 3000, lastAt: 10, now: 14))
        XCTAssertLessThan(4, FanHelper.watchdog, "the refresh interval stays inside the watchdog")
    }
    @MainActor func testInstallIsArgumentArraysAndWarningIsHonest() {
        let c = FanMonitor.installCommands(source: "/A B.app/Contents/MacOS/qol-fan-helper", uid: 501)
        XCTAssertEqual(c[1], ["/usr/bin/install", "-o", "root", "-g", "wheel", "-m", "0755", "/A B.app/Contents/MacOS/qol-fan-helper", FanHelper.binaryPath]); XCTAssertEqual(c[2], [FanHelper.binaryPath, "--install", "501"])
        let w = FanMonitor.warning(limit: 90); for s in ["administrator", "90 °C", "100 °C", "sleeps", "crashes", "own risk"] { XCTAssertTrue(w.contains(s), s) }
        XCTAssertTrue(FanHelper.binaryPath.hasPrefix("/Library/PrivilegedHelperTools/")); XCTAssertTrue(FanHelper.plistPath.hasPrefix("/Library/LaunchDaemons/"))
        let f = FanMonitor(); XCTAssertEqual(f.mode, .automatic); f.setMode(.manual); XCTAssertEqual(f.mode, .automatic, "not running: cannot leave automatic")
    }

    // MARK: Client against a local stand-in server that runs the real FanSession (no SMC, no root)

    func testClientTalksProtocolAndHangUpRevertsEverything() async throws {
        let path = "/tmp/qolfan-\(UUID().uuidString.prefix(8)).sock"; defer { unlink(path) }
        let server = try LineServer(path: path, limits: [l, l]); defer { server.close() }
        let c = FanHelperClient(path: path)
        let info = await c.send(.info); XCTAssertEqual(FanHelperInfo.parse(try info.reply.get())?.fans, [l, l])
        let ok = await c.send(.set(fan: 1, rpm: 3000)), bad = await c.send(.set(fan: 1, rpm: 9000))
        XCTAssertEqual(try ok.reply.get(), "OK"); XCTAssertEqual(try bad.reply.get(), "ERR range 2317 6800")
        server.event("EVENT auto test"); let r = await c.send(.ping); XCTAssertEqual(r.events, ["auto test"]); XCTAssertEqual(try r.reply.get(), "OK")
        c.hangUp()
        let end = await server.waitForEnd(); XCTAssertEqual(end, [.auto(fan: 0), .auto(fan: 1)]); XCTAssertEqual(server.applied, [.setTarget(fan: 1, rpm: 3000)])
        let none = await FanHelperClient(path: path + "x").send(.ping); if case .success = none.reply { XCTFail("no server, no success") }
    }
}

/// A one-client Unix socket server that feeds lines to FanSession, like the helper does, but applies nothing.
final class LineServer: @unchecked Sendable {
    private let fd: Int32, lock = NSLock()
    private var client: Int32 = -1, ended: [FanAction]?, actions: [FanAction] = []
    var applied: [FanAction] { lock.withLock { actions } }
    init(path: String, limits: [FanLimits]) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX); a.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &a.sun_path) { p in for (i, b) in path.utf8.enumerated() { p[i] = b } }
        guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0, listen(fd, 1) == 0 else { throw XCTSkip("cannot bind \(path)") }
        Thread.detachNewThread { [self] in
            let c = accept(fd, nil, nil); lock.withLock { client = c }
            var s = FanSession(limits: limits, now: 0), buf = [UInt8](), b = [UInt8](repeating: 0, count: 256)
            while true {
                let n = read(c, &b, b.count); if n <= 0 { break }; buf += b.prefix(n)
                while let nl = buf.firstIndex(of: 10) {
                    let r = s.handle(String(decoding: buf[..<nl], as: UTF8.self), now: 1); buf.removeSubrange(...nl)
                    lock.withLock { actions += r.actions.filter { if case .setTarget = $0 { true } else { false } } }
                    _ = (r.reply + "\n").withCString { write(c, $0, strlen($0)) }
                }
            }
            let e = s.end(); lock.withLock { ended = e }
        }
    }
    func event(_ s: String) { let c = lock.withLock { client }; _ = (s + "\n").withCString { write(c, $0, strlen($0)) } }
    func waitForEnd() async -> [FanAction]? {
        for _ in 0..<100 { if let e = lock.withLock({ ended }) { return e }; try? await Task.sleep(for: .milliseconds(20)) }
        return nil
    }
    func close() { Darwin.close(fd); lock.withLock { if client >= 0 { Darwin.close(client) } } }
}

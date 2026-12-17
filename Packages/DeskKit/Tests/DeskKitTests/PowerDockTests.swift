import XCTest
import CoreGraphics
import QoLCore
@testable import DeskKit

final class AwakeTests: XCTestCase {
    func testVerdicts() {
        let t = Date(), ac = PowerInfo(onBattery: false, level: 5), low = PowerInfo(onBattery: true, level: 10), mid = PowerInfo(onBattery: true, level: 50)
        func v(_ e: AwakeSession.End, at: TimeInterval = 10, power: PowerInfo, running: Bool = true, download: Date? = nil, acOnly: Bool = false) -> AwakeLogic.Verdict {
            AwakeLogic.verdict(AwakeSession(end: e, started: t), .init(now: t + at, power: power, appRunning: running, lastDownload: download), acOnly: acOnly, minBattery: 15)
        }
        XCTAssertEqual(v(.never, power: ac), .keep); XCTAssertEqual(v(.never, power: low), .end("Battery at 10%")); XCTAssertEqual(v(.never, power: mid, acOnly: true), .pause("On battery"))
        XCTAssertEqual(v(.at(t + 5), power: ac), .end("Time is up")); XCTAssertEqual(v(.at(t + 50), power: ac), .keep)
        XCTAssertEqual(v(.appQuits(1, "X"), power: ac, running: false), .end("X quit"))
        XCTAssertEqual(v(.downloadsFinish, power: ac), .keep, "grace period at the start"); XCTAssertEqual(v(.downloadsFinish, at: 100, power: ac), .end("Downloads finished"))
        XCTAssertEqual(v(.downloadsFinish, at: 500, power: ac, download: t + 450), .keep)
        XCTAssertEqual(v(.never, power: PowerInfo()), .keep, "desktop Mac without a battery")
    }
    func testDownloads() throws {
        let now = Date()
        XCTAssertTrue(AwakeLogic.isDownloading([("a.zip.crdownload", now)], now: now)); XCTAssertFalse(AwakeLogic.isDownloading([("a.part", now - 600)], now: now), "abandoned"); XCTAssertFalse(AwakeLogic.isDownloading([("a.zip", now)], now: now))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID())"), pkg = dir.appendingPathComponent("movie.download")
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        try Data([1]).write(to: pkg.appendingPathComponent("movie.mp4")); try Data([1]).write(to: dir.appendingPathComponent("done.zip"))
        try FileManager.default.setAttributes([.modificationDate: now - 9999], ofItemAtPath: pkg.path)
        let d = AwakeLogic.downloads(in: dir)
        XCTAssertEqual(d.map(\.name), ["movie.download"]); XCTAssertTrue(AwakeLogic.isDownloading(d, now: Date()), "the file inside is fresh")
        XCTAssertTrue(AwakeLogic.downloads(in: dir.appendingPathComponent("missing")).isEmpty)
    }
    func testSleepDisabledParsing() {
        XCTAssertTrue(LidWatchdog.isSleepDisabled("System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n sleep 1")); XCTAssertFalse(LidWatchdog.isSleepDisabled(" SleepDisabled 0\n")); XCTAssertFalse(LidWatchdog.isSleepDisabled(""))
    }
    /// Runs the real watchdog against a stand-in for pmset, as a normal user.
    func testWatchdogRestores() throws {
        for killApp in [false, true] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID())"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
            let log = dir.appendingPathComponent("log"), fake = dir.appendingPathComponent("pmset"), flag = dir.appendingPathComponent("a 'flag'")
            try Data("#!/bin/sh\necho \"$@\" >> '\(log.path)'\n".utf8).write(to: fake); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path); try Data("on".utf8).write(to: flag)
            let app = Process(); app.executableURL = URL(fileURLWithPath: "/bin/sleep"); app.arguments = ["30"]; try app.run(); defer { if app.isRunning { app.terminate() } }
            let cmd = LidWatchdog.command(flag: flag, pid: app.processIdentifier, pmset: fake.path), r = Shell.runSync(cmd[0], Array(cmd.dropFirst()), timeout: 5)
            XCTAssertTrue(r.ok, r.stderr)
            func lines() -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
            Thread.sleep(forTimeInterval: 1.5); XCTAssertEqual(lines(), ["-a disablesleep 1"], "stays on while the app runs")
            if killApp { app.terminate(); app.waitUntilExit() } else { try Data("off".utf8).write(to: flag) }
            let end = Date() + 5; while lines().count < 2, Date() < end { Thread.sleep(forTimeInterval: 0.1) }
            XCTAssertEqual(lines(), ["-a disablesleep 1", "-a disablesleep 0"], killApp ? "app died" : "switched off")
        }
        XCTAssertFalse(Shell.runSync("/bin/sh", ["-c", LidWatchdog.script(pmset: "/usr/bin/true"), "x", "/dev/null", "999999"]).ok, "no such process: never start")
    }
    func testPowerParsing() {
        XCTAssertEqual(PowerInfo.parse(["Type": "InternalBattery", "Current Capacity": 40, "Max Capacity": 80, "Power Source State": "Battery Power"]), PowerInfo(onBattery: true, level: 50)); XCTAssertNil(PowerInfo.parse(["Type": "UPS"]))
    }
    func testWakeFlow() {
        var f = WakeFlow()
        XCTAssertEqual(f.willSleep(players: ["discord"], ignored: ["discord"]), .none); XCTAssertFalse(f.didWake(at: 0))
        XCTAssertEqual(f.willSleep(players: ["safari"], ignored: []), .pause); XCTAssertTrue(f.didWake(at: 10))
        XCTAssertEqual(f.poll(deviceReady: false, audioFlowing: false, at: 10.5), .none); XCTAssertEqual(f.poll(deviceReady: true, audioFlowing: false, at: 11), .nudge); XCTAssertEqual(f.poll(deviceReady: true, audioFlowing: false, at: 11.5), .none)
        XCTAssertEqual(f.poll(deviceReady: true, audioFlowing: true, at: 12), .resume); XCTAssertEqual(f.poll(deviceReady: true, audioFlowing: true, at: 12), .none)
        _ = f.willSleep(players: ["safari"], ignored: []); _ = f.didWake(at: 0)
        XCTAssertEqual(f.willSleep(players: [], ignored: []), .none); XCTAssertTrue(f.didWake(at: 5), "still owed a resume after a double sleep")
        XCTAssertEqual(f.poll(deviceReady: false, audioFlowing: false, at: 18), .resume, "gives up waiting"); XCTAssertFalse(f.didWake(at: 20))
    }
    func testPowerEdges() {
        var e = PowerEdges(); XCTAssertEqual(e.update(lidClosed: true, onBattery: false), []); XCTAssertEqual(e.update(lidClosed: false, onBattery: true), [.lidOpened, .unplugged]); XCTAssertEqual(e.update(lidClosed: nil, onBattery: true), []); XCTAssertEqual(e.update(lidClosed: true, onBattery: false), [.pluggedIn])
    }
}

final class DockTests: XCTestCase {
    final class FakeStore: PrefStore { var d: [PrefKey: Any] = [:]; func read(_ k: PrefKey) -> Any? { d[k] }; func write(_ k: PrefKey, _ v: Any?) { d[k] = v } }
    func testRecorderRestoresAcrossLaunches() {
        let s = FakeStore(), a = PrefKey("x", "a"), b = PrefKey("x", "b", host: .current), key = "test.\(UUID())"
        s.d[a] = 1000
        let p = PrefRecorder(key, store: s)
        XCTAssertTrue(p.set(a, 0)); XCTAssertTrue(p.set(a, 1)); XCTAssertFalse(p.set(a, 1)); XCTAssertTrue(p.set(b, true)); XCTAssertFalse(p.set(PrefKey("x", "c"), nil))
        let later = PrefRecorder(key, store: s)
        XCTAssertTrue(later.hasChanges); XCTAssertTrue(later.restoreAll())
        XCTAssertEqual(s.d[a] as? Int, 1000, "the value before the first change"); XCTAssertNil(s.d[b]); XCTAssertFalse(PrefRecorder(key, store: s).hasChanges); XCTAssertFalse(later.restoreAll())
    }
    func testDockOptions() {
        let s = FakeStore(), p = PrefRecorder("test.\(UUID())", store: s), delay = PrefKey("com.apple.dock", "autohide-delay"); s.d[delay] = 1000.0
        XCTAssertFalse(DockOptions().apply(p), "no change, no Dock restart")
        var o = DockOptions(); o.delay = 0; o.showRecents = false
        XCTAssertTrue(o.apply(p)); XCTAssertEqual(s.d[delay] as? Double, 0); XCTAssertFalse(o.apply(p))
        o.delay = nil; XCTAssertTrue(o.apply(p)); XCTAssertEqual(s.d[delay] as? Double, 1000); XCTAssertEqual(s.d.count, 2)
    }
    func testSpacers() {
        let app: [String: Any] = ["tile-type": "file-tile"], a = DockSpacers.adding(to: DockSpacers.adding(to: [app]))
        XCTAssertEqual(a.filter(DockSpacers.isSpacer).count, 2); XCTAssertEqual(DockSpacers.removingAll(from: a).count, 1); XCTAssertFalse(DockSpacers.isSpacer("junk"))
    }
    func testMenuBarOrder() {
        let l = CGRect(x: 100, y: 1060, width: 12, height: 22), r = CGRect(x: 130, y: 1060, width: 22, height: 22)
        XCTAssertTrue(MenuBarLogic.canCollapse(divider: l, arrow: r)); XCTAssertFalse(MenuBarLogic.canCollapse(divider: r, arrow: l)); XCTAssertFalse(MenuBarLogic.canCollapse(divider: nil, arrow: r))
        XCTAssertTrue(MenuBarLogic.didCollapse(divider: CGRect(x: -8000, y: 0, width: 10000, height: 22), screenWidth: 2560)); XCTAssertFalse(MenuBarLogic.didCollapse(divider: l, screenWidth: 2560))
    }
    func testPlacement() {
        let s = CGRect(x: 0, y: 0, width: 1920, height: 1080), v = CGRect(x: 0, y: 70, width: 1920, height: 980), b = CGSize(width: 200, height: 34)
        XCTAssertEqual(BarPlacement.besideDock(bar: b, dock: CGRect(x: 600, y: 5, width: 700, height: 60), screen: s, visible: v), CGPoint(x: 1312, y: 18))
        XCTAssertEqual(BarPlacement.besideDock(bar: b, dock: CGRect(x: 10, y: 5, width: 1900, height: 60), screen: s, visible: v), CGPoint(x: 1708, y: 82), "no room")
        XCTAssertEqual(BarPlacement.besideDock(bar: b, dock: nil, screen: s, visible: v), CGPoint(x: 1708, y: 82))
        XCTAssertEqual(BarPlacement.edge(.cursor, bar: b, visible: v, cursor: CGPoint(x: 0, y: 0)), CGPoint(x: 2, y: 72))
    }
    func testCPU() {
        XCTAssertEqual(CPULoad.percent(.init(busy: 10, total: 100), .init(busy: 35, total: 200)), 25); XCTAssertNil(CPULoad.percent(.init(busy: 1, total: 5), .init(busy: 1, total: 5))); XCTAssertNotNil(CPULoad.read())
    }
    func testLid() {
        XCTAssertEqual(LidSensor.decode([1, 0x68, 0]), 104); XCTAssertEqual(LidSensor.decode([1, 0x04, 0x01]), 260); XCTAssertNil(LidSensor.decode([1, 0xFF, 0xFF])); XCTAssertNil(LidSensor.decode([2, 1, 0])); XCTAssertNil(LidSensor.decode([]))
        XCTAssertEqual(FoldMath.progress(angle: 110), 0); XCTAssertEqual(FoldMath.progress(angle: 0), 1); XCTAssertEqual(FoldMath.progress(angle: 42), 0.509, accuracy: 0.01)
    }
}

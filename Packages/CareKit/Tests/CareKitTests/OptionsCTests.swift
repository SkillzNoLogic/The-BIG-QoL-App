import XCTest
import QoLCore
import FanHelperCore
@testable import CareKit

@MainActor final class OptionsCTests: XCTestCase {
    func item(_ n: String, _ k: StartupItem.Kind, apple: Bool = false, mem: Int64 = 0) -> StartupItem { var i = StartupItem(label: n, kind: k, plist: "/x/\(n).plist"); i.program = "/bin/\(n)"; i.isApple = apple; i.memory = mem; return i }
    func testStartupFiltersAndSequence() {
        let l = [item("a", .userAgent), item("b", .daemon, apple: true), item("c", .globalAgent, mem: 500_000_000)]
        XCTAssertEqual(StartupFilter.visible(l, showApple: true, kinds: StartupItem.Kind.allCases).count, 3)
        XCTAssertEqual(StartupFilter.visible(l, showApple: false, kinds: StartupItem.Kind.allCases).map(\.label), ["a", "c"])
        XCTAssertEqual(StartupFilter.visible(l, showApple: true, kinds: [.userAgent]).map(\.label), ["a"])
        XCTAssertEqual(StartupFilter.sorted(l, by: "Impact").first?.label, "c"); XCTAssertEqual(StartupFilter.sorted(l, by: "Name").map(\.label), ["a", "b", "c"])
        XCTAssertTrue(LaunchSequence.allowed(onBattery: true, skipOnBattery: false)); XCTAssertFalse(LaunchSequence.allowed(onBattery: true, skipOnBattery: true))
        XCTAssertTrue(LaunchSequence.allowed(onBattery: nil, skipOnBattery: true), "a desktop Mac has no battery")
        XCTAssertFalse(LaunchSequence.shouldRun(login: 1000, last: 0, now: 1000 + 700)); XCTAssertTrue(LaunchSequence.shouldRun(login: 1000, last: 0, now: 1000 + 700, window: 1200))
    }
    func testGatekeeperOptions() {
        let off = Date(timeIntervalSince1970: 0), now = off.addingTimeInterval(3600)
        XCTAssertTrue(Gatekeeper.reminderDue(offSince: off, minutes: 15, last: now.addingTimeInterval(-15 * 60), now: now))
        XCTAssertFalse(Gatekeeper.reminderDue(offSince: off, minutes: 15, last: now.addingTimeInterval(-15 * 60), now: now, repeatMinutes: 30))
        XCTAssertFalse(Gatekeeper.reminderDue(offSince: off, minutes: 15, last: now.addingTimeInterval(-5 * 60), now: now, repeatMinutes: 2), "never more often than every 10 minutes")
        XCTAssertTrue(Gatekeeper.unexpectedChange(from: .off, to: .on, acting: false)); XCTAssertFalse(Gatekeeper.unexpectedChange(from: .off, to: .on, acting: true)); XCTAssertFalse(Gatekeeper.unexpectedChange(from: .unknown, to: .on, acting: false))
        XCTAssertEqual(Gatekeeper.codesignArgs("/A.app", deep: true), ["--verify", "--deep", "--verbose=2", "/A.app"]); XCTAssertEqual(Gatekeeper.codesignArgs("/A.app", deep: false), ["--verify", "--verbose=2", "/A.app"])
    }
    func testDiagnosisLimits() {
        var i = Diagnosis.Input(apps: [AppUsage(name: "X", path: nil, pids: [1], cpu: 60, memory: 0)], free: 15, total: 100, uptime: 5 * 86_400)
        let d = Diagnosis.make(i); XCTAssertEqual(d.first { $0.title == "Processor" }?.level, .good); XCTAssertEqual(d.first { $0.title == "Disk space" }?.level, .good)
        let strict = Diagnosis.make(i, limits: .init(busyCPU: 50, uptimeDays: 3, lowDiskPercent: 20))
        XCTAssertEqual(strict.first { $0.title == "Processor" }?.level, .notice); XCTAssertEqual(strict.first { $0.title == "Disk space" }?.level, .notice); XCTAssertEqual(strict.first { $0.title == "Last restart" }?.level, .notice)
        i.free = 8; XCTAssertEqual(Diagnosis.make(i, limits: .init(lowDiskPercent: 20)).first { $0.title == "Disk space" }?.level, .problem)
        XCTAssertTrue(Diagnosis.shown(Diagnosis.make(Diagnosis.Input()), problemsOnly: true).isEmpty); XCTAssertEqual(Diagnosis.shown(strict, problemsOnly: true).count, 3)
    }
    func testTweakFilter() {
        let t = TweakCatalog.finder[0]
        XCTAssertTrue(TweakFilter.all.shows(t, originals: [:])); XCTAssertFalse(TweakFilter.changed.shows(t, originals: [:]))
        XCTAssertTrue(TweakFilter.changed.shows(t, originals: [t.id: .init(value: nil)]))
    }
    func testStatsTextOptions() {
        var s = StatsSample(); s.cpu = 0.256; s.cpuTemp = 50; s.down = 1_500_000; s.fans = [.init(id: 0, rpm: 2400, min: 1000, max: 6000, manual: false)]
        XCTAssertEqual(SystemStats.text(s, [.cpu, .temperature, .fans]), "CPU 26%  50°  FAN 2400", "defaults are unchanged")
        XCTAssertEqual(SystemStats.text(s, [.cpu, .temperature, .fans], compact: true, unit: .fahrenheit), "C26% 122°F F2400")
        XCTAssertEqual(SystemStats.text(s, [.network], bits: true), "↓12.0M ↑0K"); XCTAssertEqual(SystemStats.rateUnit(bits: true), "bit/s")
        XCTAssertEqual(SystemStats.capacity(5), 10); XCTAssertEqual(SystemStats.capacity(9999), 600); XCTAssertEqual(SystemStats.capacity(90), 90)
        XCTAssertEqual(AlertMonitor.valueText(.temperature, 100, unit: .fahrenheit), "212 °F")
        XCTAssertTrue(AlertMonitor.message(StatsAlert(kind: .temperature, on: true, threshold: 95, duration: 0), value: 100, unit: .fahrenheit).body.contains("°F"))
    }
    func testHistoryLengthTrims() {
        let f = SystemStats(); for _ in 0..<100 { f.add(StatsSample()) }; XCTAssertEqual(f.history.count, 90)
        f.setHistoryLength(30); XCTAssertEqual(f.history.count, 30); f.add(StatsSample()); XCTAssertEqual(f.history.count, 30)
        f.resetSettings(); f.add(StatsSample()); XCTAssertEqual(f.capacity, 90)
    }
    func testFanOptions() {
        XCTAssertEqual(FanMonitor.startMode(stored: .curve, helperInstalled: true, resumeCurve: true), .curve)
        XCTAssertEqual(FanMonitor.startMode(stored: .curve, helperInstalled: true, resumeCurve: false), .automatic)
        XCTAssertEqual(FanMonitor.startMode(stored: .manual, helperInstalled: true, resumeCurve: true), .automatic, "a fixed speed is never resumed")
        XCTAssertEqual(FanMonitor.interval(control: true, reading: 10), 1); XCTAssertEqual(FanMonitor.interval(control: false, reading: 10), 10); XCTAssertEqual(FanMonitor.interval(control: false, reading: 0), 1)
        XCTAssertEqual(FanMonitor.snap(2337, step: 50), 2350); XCTAssertEqual(FanMonitor.snap(2337, step: 250), 2250); XCTAssertEqual(FanMonitor.snap(2337, step: 0), 2337)
        var slow = CurveController(); slow.rampUp = 100; var fast = CurveController(); fast.rampUp = 2000
        let l = FanLimits(min: 1000, max: 6000), c = [CurvePoint(temp: 50, rpm: 1000), CurvePoint(temp: 80, rpm: 6000)]
        XCTAssertEqual(slow.update(temp: 80, curve: c, limits: l, dt: 1, current: 1000), 1100); XCTAssertEqual(fast.update(temp: 80, curve: c, limits: l, dt: 1, current: 1000), 3000)
    }
}

import XCTest
import QoLCore
@testable import CareKit

/// Install offer for disk images. Nothing here mounts, ejects or touches /Applications.
final class InstallOfferTests: TempCase {
    func testMarkerIsFoundInTheImageFolderOrAnyParent() throws {
        try file("a/b/" + InstallOffer.marker, Data())
        XCTAssertEqual(InstallOffer.markerFolder(for: root.path + "/a/b/x.dmg"), root.path + "/a/b")
        XCTAssertEqual(InstallOffer.markerFolder(for: root.path + "/a/b/c/d/x.dmg"), root.path + "/a/b", "covers folders inside")
        XCTAssertNil(InstallOffer.markerFolder(for: root.path + "/a/x.dmg"), "does not look down or sideways")
        try dir("e/" + InstallOffer.marker); XCTAssertNil(InstallOffer.markerFolder(for: root.path + "/e/x.dmg"), "a folder with the name is not the marker")
        func at(_ m: String) -> (String) -> Bool { { $0 == m } }
        XCTAssertEqual(InstallOffer.markerFolder(for: "/Users/me/Downloads/x/y.dmg", isFile: at("/Users/me/.bigqol-no-install")), "/Users/me")
        XCTAssertEqual(InstallOffer.markerFolder(for: "/Users/me/y.dmg", isFile: at("/.bigqol-no-install")), "/")
        XCTAssertNil(InstallOffer.markerFolder(for: "/Users/me/y.dmg", isFile: { _ in false }))
        XCTAssertEqual(InstallOffer.markerFolder(for: "/Users/me/Downloads/../Desktop/y.dmg", isFile: at("/Users/me/Desktop/.bigqol-no-install")), "/Users/me/Desktop")
    }
    func testTemporaryFolders() {
        let r = ["/tmp", "/private/tmp", "/private/var/folders"]
        for p in ["/tmp/a.dmg", "/private/tmp/x/a.dmg", "/private/var/folders/ab/cd/T/a.dmg"] { XCTAssertTrue(InstallOffer.isTemporary(p, roots: r), p) }
        for p in ["/Users/me/Downloads/a.dmg", "/tmpfoo/a.dmg", "/tmp/../Users/a.dmg", "/Volumes/USB/tmp/a.dmg"] { XCTAssertFalse(InstallOffer.isTemporary(p, roots: r), p) }
        XCTAssertTrue(InstallOffer.isTemporary(NSTemporaryDirectory() + "x.dmg"), "the real temporary folder is covered")
        XCTAssertFalse(InstallOffer.isTemporary(NSHomeDirectory() + "/Downloads/x.dmg"))
    }
    func testHiddenMounts() {
        XCTAssertFalse(InstallOffer.isHidden(mount: "/Volumes/Foo", browsable: true)); XCTAssertFalse(InstallOffer.isHidden(mount: "/Volumes/Foo 1.2", browsable: nil))
        XCTAssertTrue(InstallOffer.isHidden(mount: "/Volumes/Foo", browsable: false), "-nobrowse")
        XCTAssertTrue(InstallOffer.isHidden(mount: "/private/tmp/mnt", browsable: true), "outside /Volumes"); XCTAssertTrue(InstallOffer.isHidden(mount: "/Volumes/.tmp-xyz", browsable: nil))
    }
    func testShouldOfferCombinesEveryRule() {
        let none: (String) -> Bool = { _ in false }, roots = ["/private/var/folders"]
        func img(_ p: String, _ m: [String] = ["/Volumes/Foo"]) -> DiskImage { DiskImage(path: p, device: "/dev/disk9", mounts: m) }
        XCTAssertTrue(InstallOffer.shouldOffer(img("/Users/me/Downloads/Foo.dmg"), browsable: ["/Volumes/Foo": true], roots: roots, isFile: none))
        XCTAssertFalse(InstallOffer.shouldOffer(img("/Users/me/Downloads/Foo.dmg"), browsable: ["/Volumes/Foo": false], roots: roots, isFile: none))
        XCTAssertFalse(InstallOffer.shouldOffer(img("/private/var/folders/x/T/Foo.dmg"), browsable: [:], roots: roots, isFile: none))
        XCTAssertFalse(InstallOffer.shouldOffer(img("/Users/me/Downloads/Foo.dmg", ["/Volumes/Foo", "/Users/me/.mnt/x"]), browsable: [:], roots: roots, isFile: none), "any hidden mount")
        XCTAssertFalse(InstallOffer.shouldOffer(img("/Users/me/Downloads/Foo.dmg", []), browsable: [:], roots: roots, isFile: none))
        XCTAssertFalse(InstallOffer.shouldOffer(img("/Users/me/Downloads/Foo.dmg"), browsable: [:], roots: roots, isFile: { $0 == "/Users/me/.bigqol-no-install" }))
    }
    func testSingleAppAndTrashTick() {
        let a = AppIdentity(name: "A", bundleID: "c.a", path: "/Volumes/A/A.app", version: "1"), a2 = AppIdentity(name: "A copy", bundleID: "C.A", path: "/Volumes/A/x/A.app", version: "1"), b = AppIdentity(name: "B", bundleID: "c.b", path: "/Volumes/A/B.app")
        XCTAssertEqual(InstallOffer.single([a]), a); XCTAssertEqual(InstallOffer.single([a, a2]), a); XCTAssertNil(InstallOffer.single([a, b])); XCTAssertNil(InstallOffer.single([]))
        let d = URL(fileURLWithPath: "/Users/me/Downloads")
        XCTAssertTrue(InstallOffer.trashTicked("/Users/me/Downloads/A.dmg", downloads: d, preferred: true)); XCTAssertTrue(InstallOffer.trashTicked("/Users/me/Downloads/sub/A.dmg", downloads: d, preferred: true))
        XCTAssertFalse(InstallOffer.trashTicked("/Users/me/Downloads/A.dmg", downloads: d, preferred: false))
        for p in ["/Users/me/Desktop/A.dmg", "/Users/me/Downloads2/A.dmg", "/Volumes/USB/A.dmg", "/Users/me/Downloads/../A.dmg"] { XCTAssertFalse(InstallOffer.trashTicked(p, downloads: d, preferred: true), p) }
    }
    func testInstallCopiesThenReplacesKeepingOldInTrash() throws {
        _ = try app("img/Foo.app", id: "com.t.foo", version: "2"); try file("img/Foo.app/Contents/MacOS/Main", Data("new".utf8))
        let apps = root.appendingPathComponent("Apps"); try dir("Apps"); let trash = fakeTrash
        let r = AppInstaller.install(root.appendingPathComponent("img/Foo.app"), into: apps, trash: trash)
        XCTAssertEqual(try r.get().path, apps.path + "/Foo.app"); XCTAssertEqual(AppInventory.basics(apps.appendingPathComponent("Foo.app"))?.version, "2")
        XCTAssertTrue(exists("img/Foo.app"), "the source is left alone")
        // Replace an older copy: the old one goes to the (pretend) Trash, never deleted.
        try FileManager.default.removeItem(at: apps.appendingPathComponent("Foo.app")); _ = try app("Apps/Foo.app", id: "com.t.foo", version: "1")
        XCTAssertNoThrow(try AppInstaller.install(root.appendingPathComponent("img/Foo.app"), into: apps, trash: trash).get())
        XCTAssertEqual(AppInventory.basics(apps.appendingPathComponent("Foo.app"))?.version, "2")
        let binned = try FileManager.default.contentsOfDirectory(atPath: root.path + "/_trash"); XCTAssertEqual(binned.count, 1)
        let old = try PropertyListSerialization.propertyList(from: Data(contentsOf: root.appendingPathComponent("_trash/\(binned[0])/Contents/Info.plist")), format: nil) as? [String: Any]
        XCTAssertEqual(old?["CFBundleShortVersionString"] as? String, "1", "the replaced copy is the one in the Trash")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: apps.path), ["Foo.app"], "no staging copy is left behind")
        XCTAssertEqual(try String(contentsOf: apps.appendingPathComponent("Foo.app/Contents/MacOS/Main"), encoding: .utf8), "new")
    }
    func testFailedInstallChangesNothing() throws {
        _ = try app("Apps/Foo.app", id: "com.t.foo", version: "1"); let apps = root.appendingPathComponent("Apps")
        guard case .failure(let e) = AppInstaller.install(root.appendingPathComponent("missing/Foo.app"), into: apps, trash: fakeTrash) else { return XCTFail("should fail") }
        XCTAssertTrue(e.message.contains("Foo.app")); XCTAssertEqual(AppInventory.basics(apps.appendingPathComponent("Foo.app"))?.version, "1"); XCTAssertFalse(exists("_trash"))
        // The old copy cannot be trashed: the new copy is not put in place and its staging copy is removed.
        _ = try app("img/Foo.app", id: "com.t.foo", version: "2")
        let refusing: Trasher = { urls in var o = SafeFiles.Outcome(); if urls.first?.lastPathComponent == "Foo.app" { o.failed = urls.map { ($0, "locked") }; return o }; for u in urls { try? FileManager.default.removeItem(at: u); o.removed.append(u) }; return o }
        guard case .failure(let f) = AppInstaller.install(root.appendingPathComponent("img/Foo.app"), into: apps, trash: refusing) else { return XCTFail("should fail") }
        XCTAssertTrue(f.message.contains("nothing was changed")); XCTAssertEqual(AppInventory.basics(apps.appendingPathComponent("Foo.app"))?.version, "1"); XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: apps.path), ["Foo.app"])
    }
}

@MainActor final class StatsAlertTests: XCTestCase {
    func rule(_ k: StatsAlert.Kind, _ t: Double, _ d: TimeInterval, on: Bool = true) -> StatsAlert { StatsAlert(kind: k, on: on, threshold: t, duration: d) }
    func testDurationAndCooldown() {
        var m = AlertMonitor(); let t0 = Date(), r = [rule(.cpu, 90, 300)]
        func at(_ s: TimeInterval, _ v: Double?) -> [StatsAlert.Kind] { m.check(v.map { [.cpu: $0] } ?? [:], rules: r, cooldown: 1800, now: t0 + s) }
        var fired: [TimeInterval] = []
        for s in stride(from: 0.0, through: 330, by: 30) { if !at(s, 95).isEmpty { fired.append(s) } }
        XCTAssertEqual(fired, [300], "only after holding for the whole duration"); XCTAssertEqual(m.active[.cpu], 95)
        XCTAssertTrue(at(360, 50).isEmpty); XCTAssertTrue(m.active.isEmpty, "clears as soon as the reading is normal")
        fired = []; for s in stride(from: 390.0, through: 1500, by: 30) { if !at(s, 99).isEmpty { fired.append(s) } }
        XCTAssertEqual(fired, [], "cooldown holds back a repeat"); XCTAssertNotNil(m.active[.cpu], "but the state still shows")
        fired = []; for s in stride(from: 1530.0, through: 2400, by: 30) { if !at(s, 99).isEmpty { fired.append(s) } }
        XCTAssertEqual(fired, [2100], "after the cooldown"); XCTAssertTrue(at(2430, nil).isEmpty); XCTAssertTrue(m.active.isEmpty, "a missing reading is not a breach")
    }
    func testBriefSpikeAndGapsDoNotFire() {
        var m = AlertMonitor(); let t0 = Date(), r = [rule(.temperature, 95, 120)]
        XCTAssertTrue(m.check([.temperature: 99], rules: r, cooldown: 60, now: t0).isEmpty); XCTAssertTrue(m.check([.temperature: 80], rules: r, cooldown: 60, now: t0 + 60).isEmpty)
        XCTAssertTrue(m.check([.temperature: 99], rules: r, cooldown: 60, now: t0 + 90).isEmpty); XCTAssertTrue(m.check([.temperature: 99], rules: r, cooldown: 60, now: t0 + 180).isEmpty, "the dip restarted the clock")
        XCTAssertTrue(m.check([.temperature: 99], rules: r, cooldown: 60, now: t0 + 2000).isEmpty, "a long gap (sleep) restarts it too"); XCTAssertEqual(m.check([.temperature: 99], rules: r, cooldown: 60, now: t0 + 2060).count, 0)
        XCTAssertEqual(m.check([.temperature: 99], rules: r, cooldown: 60, now: t0 + 2120), [.temperature])
    }
    func testDirectionsOffRulesAndIndependentCooldowns() {
        var m = AlertMonitor(); let n = Date(), r = [rule(.battery, 10, 0), rule(.disk, 5, 0), rule(.memory, 4, 0), rule(.cpu, 50, 0, on: false)]
        XCTAssertEqual(Set(m.check([.battery: 10, .disk: 4.9, .memory: 2, .cpu: 100], rules: r, cooldown: 600, now: n)), [.battery, .disk], "at or below for battery and disk; memory not critical; cpu off")
        XCTAssertEqual(m.check([.battery: 9, .disk: 4, .memory: 4], rules: r, cooldown: 600, now: n + 30), [.memory], "each kind has its own cooldown")
        XCTAssertTrue(m.check([.battery: 11, .disk: 6, .memory: 1], rules: r, cooldown: 600, now: n + 60).isEmpty); XCTAssertTrue(m.active.isEmpty)
        XCTAssertTrue(StatsAlert.Kind.memory.breached(4, 2)); XCTAssertFalse(StatsAlert.Kind.cpu.breached(89.9, 90)); XCTAssertTrue(StatsAlert.Kind.cpu.breached(90, 90))
    }
    func testValuesAndMessages() {
        var s = StatsSample(); s.cpu = 0.5; s.memory.total = 1; s.memory.pressure = 2; s.battery = PowerReading(percent: 40, onAC: true)
        var v = AlertMonitor.values(s, freeDisk: 12_500_000_000); XCTAssertNil(v[.cpu], "the first sample has no load yet"); XCTAssertNil(v[.temperature]); XCTAssertNil(v[.battery], "on power"); XCTAssertEqual(v[.memory], 2); XCTAssertEqual(v[.disk], 12.5)
        s.cores = [.init(performance: true, load: 0.5)]; s.cpuTemp = 70; s.battery?.onAC = false; v = AlertMonitor.values(s, freeDisk: nil); XCTAssertEqual(v[.cpu], 50); XCTAssertEqual(v[.temperature], 70); XCTAssertEqual(v[.battery], 40); XCTAssertNil(v[.disk])
        XCTAssertEqual(AlertMonitor.valueText(.disk, 8.24), "8.2 GB"); XCTAssertEqual(AlertMonitor.valueText(.disk, 25), "25 GB"); XCTAssertEqual(AlertMonitor.valueText(.memory, 4), "Critical"); XCTAssertEqual(AlertMonitor.valueText(.temperature, 94.6), "95 °C")
        XCTAssertEqual(AlertMonitor.durationText(0), "right away"); XCTAssertEqual(AlertMonitor.durationText(30), "30 s"); XCTAssertEqual(AlertMonitor.durationText(300), "5 min")
        XCTAssertEqual(AlertMonitor.message(rule(.cpu, 90, 300), value: 97).body, "Processor load has been at or above 90% for 5 min. Now 97%.")
        XCTAssertEqual(AlertMonitor.message(rule(.battery, 10, 0), value: 8).title, "Battery low")
        XCTAssertEqual(StatsAlert.merged([rule(.cpu, 70, 10)]).map(\.kind), StatsAlert.Kind.allCases); XCTAssertEqual(StatsAlert.merged([rule(.cpu, 70, 10)])[0].threshold, 70); XCTAssertFalse(StatsAlert.defaults.contains(where: \.on), "off by default")
    }
    func testFeatureRaisesAndClearsAlertState() {
        let f = SystemStats(); XCTAssertTrue(f.activeAlerts.isEmpty); f.update(.cpu) { $0.on = true; $0.duration = 0; $0.threshold = 80 }
        var s = StatsSample(); s.cores = [.init(performance: nil, load: 0.9)]; s.cpu = 0.9; let t = Date()
        f.add(s, at: t); XCTAssertEqual(f.activeAlerts[.cpu] ?? 0, 90, accuracy: 0.001); s.cpu = 0.1; f.add(s, at: t + 2); XCTAssertTrue(f.activeAlerts.isEmpty)
        s.cpu = 0.9; f.add(s, at: t + 4); f.update(.cpu) { $0.on = false }; f.add(s, at: t + 6); XCTAssertTrue(f.activeAlerts.isEmpty, "turning the alert off clears it")
        XCTAssertTrue(f.notchWidgets.contains { $0.id == "system-stats.alerts" })
    }
}

@MainActor final class ReadoutTests: XCTestCase {
    func testBatteryAndFanText() {
        XCTAssertEqual(SystemStats.clock(125), "2:05"); XCTAssertEqual(SystemStats.clock(7), "0:07")
        XCTAssertEqual(SystemStats.batteryText(PowerReading(percent: 60, toEmpty: 125)), "BAT 2:05"); XCTAssertEqual(SystemStats.batteryText(PowerReading(percent: 60)), "BAT 60%", "still estimating: the level, not a guess")
        XCTAssertEqual(SystemStats.batteryText(PowerReading(percent: 60, charging: true, onAC: true, toFull: 45)), "CHG 0:45"); XCTAssertEqual(SystemStats.batteryText(PowerReading(percent: 60, charging: true, onAC: true)), "CHG 60%")
        XCTAssertEqual(SystemStats.batteryText(PowerReading(percent: 100, onAC: true)), "AC 100%")
        var s = StatsSample(); s.cpu = 0.256; s.battery = PowerReading(percent: 50, toEmpty: 61); s.fans = [SMC.Fan(id: 0, rpm: 1200.4, min: 1000, max: 5000, manual: false), SMC.Fan(id: 1, rpm: 2399.6, min: 1000, max: 5000, manual: false)]
        XCTAssertEqual(SystemStats.text(s, [.cpu, .battery, .fans]), "CPU 26%  BAT 1:01  FAN 2400")
        s.battery = nil; s.fans = []; XCTAssertEqual(SystemStats.text(s, [.battery, .fans, .cpu]), "CPU 26%", "missing readings are left out")
    }
    func testLevels() {
        var s = StatsSample(); s.cpu = 0.5; s.memory.total = 100; s.memory.app = 25; s.cpuTemp = 140; s.battery = PowerReading(percent: 30); s.fans = [SMC.Fan(id: 0, rpm: 3000, min: 1000, max: 5000, manual: false)]
        let l = SystemStats.levels(s, [.cpu, .gpu, .memory, .temperature, .battery, .fans, .network, .power])
        XCTAssertEqual(l.map(\.label), ["C", "M", "T", "B", "F"], "no graphics reading, network and power have no scale"); XCTAssertEqual(l.map(\.value), [0.5, 0.25, 1, 0.3, 0.5])
        s.cpuTemp = 10; XCTAssertEqual(SystemStats.levels(s, [.temperature]).first?.value, 0, "clamped")
        XCTAssertEqual(SystemStats.textOnly([.cpu, .network, .power, .fans]), [.network, .power])
        XCTAssertNotNil(SystemStats.barImage(l)); XCTAssertNil(SystemStats.barImage([])); XCTAssertEqual(SystemStats.barImage(l)?.isTemplate, true)
    }
    func testPowerParsing() {
        let base: [String: Any] = ["Type": "InternalBattery", "Is Present": true, "Current Capacity": 80, "Max Capacity": 100, "Power Source State": "Battery Power", "Is Charging": false, "Time to Empty": 200, "Time to Full Charge": 0]
        XCTAssertEqual(PowerReading.parse(base), PowerReading(percent: 80, toEmpty: 200))
        var d = base; d["Time to Empty"] = -1; XCTAssertEqual(PowerReading.parse(d)?.toEmpty, nil, "-1 means still estimating")
        d = base; d["Power Source State"] = "AC Power"; d["Is Charging"] = true; d["Time to Full Charge"] = 30; XCTAssertEqual(PowerReading.parse(d), PowerReading(percent: 80, charging: true, onAC: true, toFull: 30))
        d = base; d["Type"] = "UPS"; XCTAssertNil(PowerReading.parse(d)); d = base; d["Max Capacity"] = 0; XCTAssertNil(PowerReading.parse(d)); d = base; d["Is Present"] = false; XCTAssertNil(PowerReading.parse(d))
    }
}

import XCTest
import AppKit
import QoLCore
@testable import DeskKit

final class BrightnessStepTests: XCTestCase {
    func testStepSizes() {
        XCTAssertEqual(BrightnessStep.full.size, 1 / 16); XCTAssertEqual(BrightnessStep.half.size, 1 / 32); XCTAssertEqual(BrightnessStep.quarter.size, 1 / 64)
        for s in BrightnessStep.allCases { XCTAssertEqual(s.size(fine: true), 1 / 64, "⇧⌥ is always a quarter step") }
        XCTAssertEqual(BrightnessStep.half.size(fine: false), 1 / 32)
    }
    func testWalkingTheScale() {
        // Presses from full to 0 and on into extra dimming, for each step size.
        for (s, presses) in [(BrightnessStep.full, 16), (.half, 32), (.quarter, 64)] {
            var b = 1.0, d = 0.0, n = 0
            while b > 0 { (b, d) = BrightnessScale.step(brightness: b, dim: d, up: false, size: s.size, allowDim: true); n += 1 }
            XCTAssertEqual(n, presses, "\(s)"); XCTAssertEqual(d, 0)
            (b, d) = BrightnessScale.step(brightness: b, dim: d, up: false, size: s.size, allowDim: true)
            XCTAssertEqual(b, 0); XCTAssertEqual(d, s.size, accuracy: 1e-9, "dims after 0%")
            (b, d) = BrightnessScale.step(brightness: b, dim: d, up: true, size: s.size, allowDim: true)
            XCTAssertEqual([b, d], [0, 0], "undims before the backlight comes up")
        }
        // An odd level snaps onto the half-step grid.
        let r = BrightnessScale.step(brightness: 0.51, dim: 0, up: true, size: BrightnessStep.half.size, allowDim: true)
        XCTAssertEqual(r.brightness, 17.0 / 32, accuracy: 1e-9)
        XCTAssertEqual(BrightnessScale.step(brightness: 0, dim: 0, up: false, size: 1 / 32, allowDim: false).dim, 0, "dimming off")
        XCTAssertEqual(BrightnessScale.step(brightness: 0, dim: 0.85, up: false, size: 1 / 64, allowDim: true).dim, BrightnessScale.maxDim, "capped")
    }
    func testRemainingLight() {
        XCTAssertEqual(BrightnessScale.remaining(softwareBrightness: nil, dim: 0), 1)
        XCTAssertEqual(BrightnessScale.remaining(softwareBrightness: nil, dim: 0.5), 0.5)
        XCTAssertEqual(BrightnessScale.remaining(softwareBrightness: 0, dim: 0), 0.12, accuracy: 1e-9, "software brightness never goes fully black")
        XCTAssertEqual(BrightnessScale.remaining(softwareBrightness: 1, dim: 2), 1 - BrightnessScale.maxDim, accuracy: 1e-9, "dim is capped")
        XCTAssertGreaterThan(BrightnessScale.remaining(softwareBrightness: 0, dim: BrightnessScale.maxDim), 0)
    }
}

final class DisplayNameTests: XCTestCase {
    let dellA = DisplayIdentity(vendor: 4268, model: 41440, serial: 810500418, uuid: "A")
    let dellB = DisplayIdentity(vendor: 4268, model: 41440, serial: 810500419, uuid: "B")
    let plainA = DisplayIdentity(vendor: 1552, model: 37415, serial: 0, uuid: "UA")
    let plainB = DisplayIdentity(vendor: 1552, model: 37415, serial: 0, uuid: "UB")

    func testKeys() {
        XCTAssertEqual(dellA.keys, ["4268-41440-s810500418"])
        XCTAssertEqual(plainA.keys, ["1552-37415-uUA", "1552-37415"])
        XCTAssertTrue(plainA.isTwin(of: plainB)); XCTAssertFalse(plainA.isTwin(of: plainA)); XCTAssertFalse(plainA.isTwin(of: dellA))
    }
    func testIdenticalMonitorsWithSerialsStayApart() {
        var n: [String: String] = [:]
        DisplayNames.set("Left", for: dellA, connected: [dellA, dellB], in: &n)
        DisplayNames.set("Right", for: dellB, connected: [dellA, dellB], in: &n)
        XCTAssertEqual(DisplayNames.lookup(dellA, in: n), "Left"); XCTAssertEqual(DisplayNames.lookup(dellB, in: n), "Right")
        // The UUID does not matter: the name follows the monitor to another port.
        var moved = dellA; moved.uuid = "elsewhere"; XCTAssertEqual(DisplayNames.lookup(moved, in: n), "Left")
        DisplayNames.set("  ", for: dellA, connected: [dellA, dellB], in: &n)
        XCTAssertNil(DisplayNames.lookup(dellA, in: n)); XCTAssertEqual(n.count, 1)
    }
    func testWithoutSerial() {
        var n: [String: String] = [:]
        // Alone: the name covers the model, so it survives a change of port.
        DisplayNames.set("Studio", for: plainA, connected: [plainA], in: &n)
        XCTAssertEqual(n, ["1552-37415": "Studio"])
        var moved = plainA; moved.uuid = "other"; XCTAssertEqual(DisplayNames.lookup(moved, in: n), "Studio")
        // A twin arrives and is named: tied to its UUID, the first keeps the model name.
        DisplayNames.set("Second", for: plainB, connected: [plainA, plainB], in: &n)
        XCTAssertEqual(DisplayNames.lookup(plainA, in: n), "Studio"); XCTAssertEqual(DisplayNames.lookup(plainB, in: n), "Second")
        // Clearing one twin masks the model name for it only.
        DisplayNames.set(nil, for: plainB, connected: [plainA, plainB], in: &n)
        XCTAssertNil(DisplayNames.lookup(plainB, in: n)); XCTAssertEqual(DisplayNames.lookup(plainA, in: n), "Studio")
        // Renaming when alone again drops the per-port entry.
        DisplayNames.set("Desk", for: plainB, connected: [plainB], in: &n)
        XCTAssertEqual(n, ["1552-37415": "Desk"])
        DisplayNames.set("", for: plainB, connected: [plainB], in: &n); XCTAssertEqual(n, [:])
    }
    func testResolveAndClean() {
        let n = ["4268-41440-s810500418": "Left"]
        XCTAssertEqual(DisplayNames.resolve(dellA, builtin: false, fallback: "DELL S2722QC", in: n), "Left")
        XCTAssertEqual(DisplayNames.resolve(dellB, builtin: false, fallback: "DELL S2722QC", in: n), "DELL S2722QC")
        XCTAssertEqual(DisplayNames.resolve(dellA, builtin: true, fallback: "Built-in", in: n), "Built-in", "only external monitors are renamed")
        XCTAssertEqual(DisplayNames.clean("  a\nb  "), "a b"); XCTAssertEqual(DisplayNames.clean(String(repeating: "x", count: 99)).count, DisplayNames.maxLength)
    }
}

final class AwakeTriggerTests: XCTestCase {
    let bat = PowerInfo(onBattery: true, level: 60), ac = PowerInfo(onBattery: false, level: 60)

    func testReasons() {
        let t = AwakeTriggers(apps: ["com.a", "com.b"], onAC: true, externalDisplay: true)
        XCTAssertTrue(AwakeTriggers().isEmpty); XCTAssertFalse(t.isEmpty)
        XCTAssertEqual(t.reason(.init(running: ["com.b"], power: bat), name: { $0.uppercased() }), "While COM.B is open")
        XCTAssertEqual(t.reason(.init(running: [], power: ac)), "While on the power adapter")
        XCTAssertEqual(t.reason(.init(running: [], power: PowerInfo())), "While on the power adapter", "no battery = AC")
        XCTAssertEqual(t.reason(.init(running: [], power: bat, externalDisplay: true)), "While an external display is connected")
        XCTAssertNil(t.reason(.init(running: ["com.c"], power: bat)))
        XCTAssertNil(AwakeTriggers(apps: ["com.a"]).reason(.init(running: [], power: ac, externalDisplay: true)), "only chosen rules count")
    }
    func testDecisions() {
        let auto = AwakeSession(end: .condition("While on the power adapter")), manual = AwakeSession(end: .never)
        func d(_ r: String?, _ s: AwakeSession?, _ sup: Bool = false) -> AwakeTriggers.Action { AwakeTriggers.decide(reason: r, session: s, suppressed: sup).action }
        XCTAssertEqual(d("X", nil), .start("X")); XCTAssertEqual(d(nil, nil), .none)
        XCTAssertEqual(d(nil, auto), .stop); XCTAssertEqual(d(nil, manual), .none, "never ends a session started by hand")
        XCTAssertEqual(d("X", manual), .none); XCTAssertEqual(d("While on the power adapter", auto), .none); XCTAssertEqual(d("Y", auto), .retitle("Y"))
        XCTAssertEqual(d("X", nil, true), .none, "stopped by hand: waits")
        XCTAssertTrue(AwakeTriggers.decide(reason: "X", session: nil, suppressed: true).suppressed)
        XCTAssertFalse(AwakeTriggers.decide(reason: nil, session: nil, suppressed: true).suppressed, "released once the rule lets go")
        XCTAssertTrue(auto.isAutomatic); XCTAssertFalse(manual.isAutomatic); XCTAssertEqual(auto.title, "While on the power adapter")
    }
    func testAutomaticSessionObeysBatteryLimits() {
        let s = AwakeSession(end: .condition("X"))
        XCTAssertEqual(AwakeLogic.verdict(s, .init(power: PowerInfo(onBattery: true, level: 10)), acOnly: false, minBattery: 15), .end("Battery at 10%"))
        XCTAssertEqual(AwakeLogic.verdict(s, .init(power: bat), acOnly: true, minBattery: 15), .pause("On battery"))
        XCTAssertEqual(AwakeLogic.verdict(s, .init(power: ac), acOnly: true, minBattery: 15), .keep)
    }
    /// Uses the real feature with isolated settings; touches no power state (assertions are skipped under test).
    @MainActor func testFeatureFlow() throws {
        let f = StayAwakeFeature(); try f.start(); defer { f.stop() }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        f.whileApps = [try XCTUnwrap(running.first)]; f.updateTriggers()
        XCTAssertEqual(f.session?.isAutomatic, true, "the app is running")
        f.end(nil, byUser: true); XCTAssertNil(f.session, "stopped by hand while the rule applies: stays off")
        f.begin(.at(Date() + 60)); XCTAssertFalse(f.session?.isAutomatic ?? true)
        f.end(nil); XCTAssertNil(f.session, "still waiting for the rule to let go")
        f.updateTriggers(); XCTAssertEqual(f.session?.isAutomatic, true, "changing the rules starts afresh")
        f.begin(.never); f.whileApps = ["com.example.not-running"]; f.updateTriggers()
        XCTAssertEqual(f.session?.end, .never, "a session started by hand is never ended by a rule")
        f.end(nil, byUser: true); f.whileApps = []; f.updateTriggers(); XCTAssertNil(f.session)
    }
}

final class LidLogicTests: XCTestCase {
    func testBookkeeping() {
        XCTAssertTrue(LidLogic.mayStart(sleepDisabled: false, ours: false)); XCTAssertTrue(LidLogic.mayStart(sleepDisabled: true, ours: true))
        XCTAssertFalse(LidLogic.mayStart(sleepDisabled: true, ours: false), "someone else turned sleep off: leave it alone")
        // At launch or after stopping: sleep back on clears our record.
        XCTAssertTrue(LidLogic.check(sleepDisabled: false, ours: true, active: false) == (false, false))
        // Still off after we stopped: ours to repair.
        XCTAssertTrue(LidLogic.check(sleepDisabled: true, ours: true, active: false) == (true, true))
        XCTAssertTrue(LidLogic.check(sleepDisabled: true, ours: true, active: true) == (false, true), "running now: not a leftover")
        XCTAssertTrue(LidLogic.check(sleepDisabled: true, ours: false, active: false) == (false, false), "not ours: never offer to change it")
    }
    func testStopReasons() {
        let t = Date(), bat = PowerInfo(onBattery: true, level: 50)
        func r(_ p: PowerInfo = PowerInfo(onBattery: true, level: 50), _ h: ProcessInfo.ThermalState = .nominal, closed: Bool? = true, until: Date? = nil) -> String? {
            LidLogic.stopReason(power: p, minBattery: 30, thermal: h, lidClosed: closed, now: t, until: until)
        }
        XCTAssertNil(r()); XCTAssertNil(r(bat, .fair)); XCTAssertEqual(r(PowerInfo(onBattery: true, level: 30)), "battery at 30%")
        XCTAssertNil(r(PowerInfo(onBattery: false, level: 5)), "charging: battery level does not matter")
        XCTAssertEqual(r(bat, .serious), "the Mac is hot"); XCTAssertNil(r(bat, .serious, closed: false), "open lid cools: only critical stops")
        XCTAssertEqual(r(bat, .critical, closed: false), "the Mac is hot")
        XCTAssertEqual(r(until: t - 1), "time is up"); XCTAssertNil(r(until: t + 60))
        XCTAssertTrue(LidLogic.warning(onBattery: true, minBattery: 30).contains("30%")); XCTAssertFalse(LidLogic.warning(onBattery: false, minBattery: 30).contains("battery: "))
        XCTAssertTrue(LidLogic.warning(onBattery: false, minBattery: 30).contains("bag"))
    }
}

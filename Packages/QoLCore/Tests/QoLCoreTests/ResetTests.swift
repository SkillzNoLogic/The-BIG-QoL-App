import XCTest
import Combine
@testable import QoLCore

final class ResetTests: XCTestCase {
    final class Thing: ObservableObject {
        @Setting("reset-test.speed") var speed = 1.0
        @Setting("reset-test-other.speed") var other = 5.0
    }
    func testResetRestoresDefaultsOnlyForPrefix() {
        let t = Thing()
        t.speed = 3; t.other = 9
        XCTAssertEqual(Settings.customisedKeys(prefix: "reset-test."), ["reset-test.speed"])
        Settings.reset(prefix: "reset-test.")
        XCTAssertEqual(t.speed, 1.0, "cached value must fall back to the default")
        XCTAssertEqual(t.other, 9.0, "a key with a longer id is not touched")
        XCTAssertTrue(Settings.customisedKeys(prefix: "reset-test.").isEmpty)
        t.speed = 2
        XCTAssertEqual(Thing().speed, 2.0)
        Settings.reset(prefix: "reset-test-other.")
    }
    func testKeptKeysSurvive() {
        Settings.save(true, "reset-test.internal"); Settings.save(4, "reset-test.option")
        Settings.reset(prefix: "reset-test.", keeping: ["reset-test.internal"])
        XCTAssertEqual(Settings.load("reset-test.internal", as: Bool.self), true)
        XCTAssertNil(Settings.load("reset-test.option", as: Int.self))
        XCTAssertTrue(Settings.customisedKeys(prefix: "reset-test.", ignoring: ["reset-test.internal"]).isEmpty)
        Settings.reset(prefix: "reset-test.")
    }
}

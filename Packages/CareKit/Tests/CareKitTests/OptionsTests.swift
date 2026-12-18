import XCTest
@testable import CareKit

final class OptionsTests: XCTestCase {
    func testPathRules() {
        let h = "/Users/me"
        XCTAssertTrue(PathRules.matches("/Users/me/Projects/a/b.txt", ["~/Projects"], home: h))
        XCTAssertFalse(PathRules.matches("/Users/me/ProjectsOld/b.txt", ["~/Projects/"], home: h), "a prefix must end at a folder boundary")
        XCTAssertTrue(PathRules.matches("/Users/me/x/node_modules/y", ["node_modules"], home: h))
        XCTAssertTrue(PathRules.matches("/Users/me/a/Photo.PSD", ["*.psd"], home: h), "globs ignore case")
        XCTAssertFalse(PathRules.matches("/Users/me/a/photo.png", ["*.psd", "  ", ""], home: h))
        XCTAssertFalse(PathRules.matches("/Users/me/a", [], home: h))
        XCTAssertEqual(PathRules.normalized("  /a/b/// "), "/a/b"); XCTAssertNil(PathRules.normalized("   "))
    }
    func testScheduleAndUnits() {
        let now = Date()
        XCTAssertFalse(CareSchedule.off.due(last: .distantPast, now: now))
        XCTAssertTrue(CareSchedule.daily.due(last: now.addingTimeInterval(-86_401), now: now))
        XCTAssertFalse(CareSchedule.weekly.due(last: now.addingTimeInterval(-86_401), now: now))
        XCTAssertEqual(TempUnit.fahrenheit.text(100), "212 °F"); XCTAssertEqual(TempUnit.celsius.text(36.6, space: false), "37°C")
    }
}

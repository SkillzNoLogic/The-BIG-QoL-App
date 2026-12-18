import XCTest
import QoLCore
@testable import CareKit

/// Regression tests for defects found in the pre-release bug hunt (System area).
@MainActor final class BugHuntSystemTests: XCTestCase {
    /// The cask list comes from the network: an empty or comma-only version used to crash the app (index out of range).
    func testCaskIndexSurvivesEmptyVersions() {
        let json = #"[{"token":"e","version":"","artifacts":[{"app":["E.app"]}]},{"token":"c","version":",","artifacts":[{"app":["C.app"]}]},{"token":"ok","version":"1.2,34","artifacts":[{"app":["Ok.app"]}]}]"#
        let c = CaskIndex.parse(Data(json.utf8))
        XCTAssertNil(c["e.app"]); XCTAssertNil(c["c.app"])
        XCTAssertEqual(c["ok.app"]?.version, "1.2")
    }
}

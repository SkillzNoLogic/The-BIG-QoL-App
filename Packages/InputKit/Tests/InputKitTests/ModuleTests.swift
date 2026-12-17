import XCTest
import QoLCore
@testable import InputKit

@MainActor final class ModuleTests: XCTestCase {
    func testFeatureMetadata() {
        let f = InputKit.features()
        XCTAssertEqual(Set(f.map(\.id)).count, f.count, "feature ids must be unique")
        let c = f.flatMap(\.commands).map(\.id)
        XCTAssertEqual(Set(c).count, c.count, "command ids must be unique")
    }
}

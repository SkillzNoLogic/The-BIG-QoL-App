import XCTest
@testable import QoLCore
@testable import InputKit

@MainActor final class ModuleTests: XCTestCase {
    func testFeatureMetadata() {
        let f = InputKit.features()
        XCTAssertEqual(f.count, 32)
        XCTAssertEqual(Set(f.map(\.id)).count, f.count, "feature ids must be unique")
        let c = f.flatMap(\.commands)
        XCTAssertEqual(Set(c.map(\.id)).count, c.count, "command ids must be unique")
        for x in f {
            XCTAssertFalse(x.info.enabledByDefault, x.id); XCTAssertNotNil(x.settingsView, x.id)
            XCTAssertNotNil(NSImage(systemSymbolName: x.info.icon, accessibilityDescription: nil), "\(x.id) icon \(x.info.icon)")
            for k in x.commands { XCTAssertTrue(k.id.hasPrefix(x.id + "."), k.id); XCTAssertNil(k.defaultHotkey); XCTAssertNotNil(NSImage(systemSymbolName: k.icon, accessibilityDescription: nil), "\(k.id) icon \(k.icon)") }
            for w in x.notchWidgets { XCTAssertNotNil(NSImage(systemSymbolName: w.icon, accessibilityDescription: nil), w.id) }
        }
        for a in FinderAction.allCases { XCTAssertNotNil(NSImage(systemSymbolName: a.icon, accessibilityDescription: nil), a.icon) }
        for a in Annotation.Tool.allCases { XCTAssertNotNil(NSImage(systemSymbolName: a.icon, accessibilityDescription: nil), a.icon) }
        for a in TouchGesture.Kind.allCases { XCTAssertNotNil(NSImage(systemSymbolName: a.icon, accessibilityDescription: nil), a.icon) }
    }
    /// Every feature can be switched on and off repeatedly, and is released afterwards.
    func testStartStopSymmetry() {
        var weak: [() -> Feature?] = []
        autoreleasepool {
            for f in InputKit.features() {
                for _ in 0..<2 { FeatureRegistryHarness.start(f); f.stop(); f.state = .off }
                f.stop(); weak.append { [weak f] in f }
            }
        }
        for w in weak { XCTAssertNil(w(), "\(w()?.id ?? "") is leaked") }
        XCTAssertFalse(TouchHub.shared.isActive)
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)!
        XCTAssertTrue(EventHub.shared.dispatch(.keyDown, e))
    }
}

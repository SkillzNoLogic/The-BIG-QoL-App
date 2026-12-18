import XCTest
import QoLCore
@testable import CareKit

@MainActor final class ResetKeepTests: XCTestCase {
    func testKeptKeysBelongToTheirFeature() {
        for f in CareKit.features() { for k in f.keysKeptOnReset { XCTAssertTrue(k.hasPrefix(f.id + "."), k) } }
        let all = Dictionary(uniqueKeysWithValues: CareKit.features().map { ($0.id, $0.keysKeptOnReset) })
        for k in ["finder-tweaks.originals", "system-tweaks.originals", "smooth-macos.originals", "trash-reminder.originals"] { XCTAssertTrue(all[String(k.split(separator: ".")[0])]?.contains(k) == true, k) }
    }
    func testResetKeepsStateButResetsOptions() {
        let s = StartupManager()
        s.delayed = [DelayedApp(path: "/Applications/Example.app", delay: 20)]; s.sort = "Name"; s.showApple = false; s.loginWindow = 3
        XCTAssertTrue(s.hasCustomSettings)
        s.resetSettings()
        XCTAssertEqual(s.delayed.map(\.path), ["/Applications/Example.app"], "the ordered list is the user's data")
        XCTAssertEqual(s.sort, "Name", "a remembered list sort is state")
        XCTAssertTrue(s.showApple); XCTAssertEqual(s.loginWindow, 10, "options go back to their defaults")
        XCTAssertFalse(s.hasCustomSettings)

        let t = FinderTweaks()
        Settings.save(["hidden": TweakEngine.Original(value: .bool(false))], "finder-tweaks.originals"); t.compact = true
        t.resetSettings()
        XCTAssertNotNil(Settings.load("finder-tweaks.originals", as: [String: TweakEngine.Original].self), "values to restore survive a reset")
        XCTAssertFalse(t.compact)
        Settings.reset(prefix: "finder-tweaks."); Settings.reset(prefix: "startup-manager.")
    }
}

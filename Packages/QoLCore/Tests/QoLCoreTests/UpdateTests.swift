import XCTest
@testable import QoLCore

final class UpdateTests: XCTestCase {
    func v(_ s: String) -> AppVersion { AppVersion(s)! }
    func testOrdering() {
        XCTAssertLessThan(v("1.0.0-beta.6"), v("1.0.0-beta.7"))
        XCTAssertLessThan(v("1.0.0-beta.9"), v("1.0.0-beta.10"))
        XCTAssertLessThan(v("1.0.0-beta.10"), v("1.0.0-rc.1"))
        XCTAssertLessThan(v("1.0.0-rc.1"), v("1.0.0"))
        XCTAssertLessThan(v("1.0.0"), v("1.0.1-beta.1"))
        XCTAssertLessThan(v("1.2"), v("1.10.0"))
        XCTAssertEqual(v("v1.0.0-beta.6"), v("1.0.0-beta.6"))
        XCTAssertNil(AppVersion("latest")); XCTAssertNil(AppVersion(""))
    }
    func release(_ tag: String, pre: Bool = true, draft: Bool = false, sha: Bool = true) -> ReleaseInfo {
        var assets = [ReleaseInfo.Asset(name: "App-\(tag).zip", browser_download_url: URL(string: "https://x/\(tag).zip")!, size: 10)]
        if sha { assets.append(.init(name: "App-\(tag).zip.sha256", browser_download_url: URL(string: "https://x/\(tag).sha")!, size: 1)) }
        return ReleaseInfo(tag_name: tag, name: tag, body: nil, html_url: URL(string: "https://x")!, draft: draft, prerelease: pre, assets: assets)
    }
    func testPicksNewestInstallable() {
        let list = [release("v1.0.0-beta.6"), release("v1.0.0-beta.8", sha: false), release("v1.0.0-beta.7"), release("v1.0.0-beta.9", draft: true)]
        XCTAssertEqual(UpdatePicker.newest(list, current: v("1.0.0-beta.6"), includeBetas: true)?.tag_name, "v1.0.0-beta.7", "no checksum or draft: never offered")
        XCTAssertNil(UpdatePicker.newest(list, current: v("1.0.0-beta.7"), includeBetas: true))
        XCTAssertNil(UpdatePicker.newest(list, current: v("1.0.0-beta.6"), includeBetas: false), "betas excluded")
        XCTAssertNil(UpdatePicker.newest(list, current: v("1.0.0-beta.6"), includeBetas: true, skipped: "v1.0.0-beta.7"))
        XCTAssertEqual(UpdatePicker.newest(list + [release("v1.0.0", pre: false)], current: v("1.0.0-beta.6"), includeBetas: false)?.tag_name, "v1.0.0")
    }
    func testChecksum() {
        let h = String(repeating: "a", count: 64)
        XCTAssertEqual(UpdatePicker.parseChecksum("\(h)  App.zip\n"), h)
        XCTAssertEqual(UpdatePicker.parseChecksum(h.uppercased()), h)
        XCTAssertNil(UpdatePicker.parseChecksum("nope"))
    }
}

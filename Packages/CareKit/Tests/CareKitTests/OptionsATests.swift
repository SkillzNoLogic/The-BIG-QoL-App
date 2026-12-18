import XCTest
import QoLCore
@testable import CareKit

final class OptionsATests: TempCase {
    func cleaner(_ change: (inout CleanerScanner) -> Void = { _ in }) -> [CareItem] {
        var s = CleanerScanner(home: root, temp: root.appendingPathComponent("tmp")); change(&s); return s.scan(Set(CleanerRules.categories)).items
    }
    func testCleanerScopeAgeSizeTickingAndSort() throws {
        try file("Library/Caches/com.v.small/x", Data(repeating: 1, count: 5_000), age: 9 * day)
        try file("Library/Caches/com.v.big/x", Data(repeating: 1, count: 3_000_000), age: 9 * day)
        try file("Library/Caches/com.v.keep/x", age: 9 * day)
        try file("Library/Logs/Old/a.log", Data(repeating: 1, count: 2_000_000), age: 40 * day)
        XCTAssertEqual(cleaner().count, 4, "defaults list everything as before")
        XCTAssertEqual(cleaner().map(\.group).first, CleanerRules.userCaches, "category order by default")
        XCTAssertFalse(rel(cleaner { $0.excluded = [root.path + "/Library/Caches/com.v.keep", "com.v.SMALL"] }).contains("Library/Caches/com.v.keep"))
        XCTAssertEqual(cleaner { $0.excluded = [root.path + "/Library/Caches/com.v.keep", "com.v.SMALL"] }.count, 2)
        XCTAssertEqual(rel(cleaner { $0.minBytes = 1_000_000 }), ["Library/Caches/com.v.big", "Library/Logs/Old"])
        XCTAssertEqual(rel(cleaner { $0.extraAge = 30 * day }), ["Library/Logs/Old"])
        XCTAssertTrue(cleaner { $0.preselect = false }.allSatisfy { !$0.preselected })
        XCTAssertTrue(cleaner().contains(where: \.preselected))
        let bySize = cleaner { $0.bySize = true }; XCTAssertEqual(bySize.map(\.size), bySize.map(\.size).sorted(by: >)); XCTAssertEqual(bySize[0].url.lastPathComponent, "com.v.big")
        XCTAssertFalse(CleanerRules.quiet.contains(CleanerRules.mail)); XCTAssertFalse(CleanerRules.quiet.contains(CleanerRules.ios))
    }
    func testLeftoverScope() throws {
        let a = AppIdentity(name: "Foo", bundleID: "com.acme.foo", path: "/Applications/Foo.app")
        try file("home/Library/Preferences/com.acme.foo.plist"); try file("home/Library/Caches/com.acme.foo.beta/x"); try file("sys/Preferences/com.acme.foo.plist")
        var s = LeftoverScanner(home: root.appendingPathComponent("home"), system: root.appendingPathComponent("sys"))
        XCTAssertEqual(s.leftovers(LeftoverMatcher(a, others: [])).items.count, 3)
        s.includeSystem = false; XCTAssertEqual(s.leftovers(LeftoverMatcher(a, others: [])).items.count, 2)
        s.includeMaybe = false; let r = s.leftovers(LeftoverMatcher(a, others: [])).items; XCTAssertEqual(rel(r), ["home/Library/Preferences/com.acme.foo.plist"]); XCTAssertTrue(r[0].preselected)
        s.preselectSure = false; XCTAssertFalse(s.leftovers(LeftoverMatcher(a, others: [])).items[0].preselected)
    }
    func testProtectedAppsAreRefused() {
        let a = AppIdentity(name: "Foo", bundleID: "com.acme.Foo", path: "/Applications/Foo.app")
        XCTAssertNil(AppUninstaller.refusal(a)); XCTAssertNotNil(AppUninstaller.refusal(a, protected: ["com.acme.foo"])); XCTAssertNil(AppUninstaller.refusal(a, protected: ["com.acme.bar"]))
    }
    @MainActor func testDmgIgnoredAndDefaults() {
        XCTAssertTrue(DmgCleaner.isIgnored("com.Vendor.App", ["com.vendor.app"])); XCTAssertFalse(DmgCleaner.isIgnored("com.vendor.app", []))
        let f = DmgCleaner(); XCTAssertEqual(f.folders, DmgCleaner.defaultFolders); XCTAssertTrue(f.trashImages); XCTAssertTrue(f.notify)
        XCTAssertTrue(DmgCleaner.defaultFolders.contains { $0.hasSuffix("/Downloads") })
    }
    func testLargeFilesOptions() throws {
        let big = Data(repeating: 1, count: 2_000_000)
        try file("v/a.mov", big, age: 100 * day); try file("d/b.pdf", big, age: 100 * day); try file("skip/c.zip", big, age: 100 * day); try file(".hid/e.mov", big, age: 100 * day); try file("d/.f.pdf", big, age: 100 * day)
        func run(_ k: Set<String>? = nil, x: [String] = [], h: Bool = false, g: UserFiles.Grouping = .kind, l: Int = 500) -> [CareItem] { UserFiles.largeFiles([root], minBytes: 1_000_000, olderThan: 0, limit: l, kinds: k, excluded: x, hidden: h, grouping: g, home: root) }
        XCTAssertEqual(rel(run()), ["v/a.mov", "d/b.pdf", "skip/c.zip"])
        XCTAssertEqual(rel(run(["Videos"])), ["v/a.mov"])
        XCTAssertEqual(rel(run(x: ["~/skip", "*.PDF"])), ["v/a.mov"])
        XCTAssertEqual(rel(run(h: true)).count, 5)
        XCTAssertEqual(Set(run(g: .folder).map(\.group)).count, 3)
        XCTAssertEqual(run(l: 1).count, 1)
        // A file changed long ago but opened just now: old by “changed”, new by “used”.
        let u = try file("o/n.mov", big, age: 100 * day); var t = [timespec(tv_sec: Int(Date().timeIntervalSince1970), tv_nsec: 0), timespec(tv_sec: Int(Date().timeIntervalSince1970) - 100 * 86_400, tv_nsec: 0)]; XCTAssertEqual(utimensat(AT_FDCWD, u.path, &t, 0), 0)
        XCTAssertFalse(rel(UserFiles.largeFiles([root], minBytes: 1, olderThan: 50 * day, home: root)).contains("o/n.mov"))
        XCTAssertTrue(rel(UserFiles.largeFiles([root], minBytes: 1, olderThan: 50 * day, basis: .modified, home: root)).contains("o/n.mov"))
    }
    func testDuplicateOptions() throws {
        let d = Data(repeating: 7, count: 300_000)
        try file("old.jpg", d, age: 50 * day); try file("deep/folder/new.jpg", d, age: 1 * day); try file("x/mid.jpg", d, age: 10 * day)
        try file("p1.pdf", Data(repeating: 3, count: 300_000)); try file("p2.pdf", Data(repeating: 3, count: 300_000))
        XCTAssertEqual(Duplicates.find([root], minBytes: 1000, home: root).count, 2)
        XCTAssertEqual(Duplicates.find([root], minBytes: 1000, kinds: ["Images"], home: root).count, 1)
        XCTAssertEqual(Duplicates.find([root], minBytes: 1000, maxBytes: 100_000, home: root).count, 0)
        XCTAssertEqual(Duplicates.find([root], minBytes: 1000, excluded: ["p2.pdf"], home: root).count, 1)
        let g = Duplicates.find([root], minBytes: 1000, kinds: ["Images"], home: root)
        XCTAssertEqual(Duplicates.items(g).first?.url.lastPathComponent, "old.jpg")
        XCTAssertEqual(Duplicates.items(g, keep: .newest).first?.url.lastPathComponent, "new.jpg")
        XCTAssertEqual(Duplicates.items(g, keep: .shortestPath).first?.url.lastPathComponent, "old.jpg")
        XCTAssertTrue(Duplicates.items(g).allSatisfy { !$0.preselected })
        let t = Duplicates.items(g, keep: .newest, autoTick: true); XCTAssertFalse(t[0].preselected); XCTAssertEqual(t.filter(\.preselected).count, 2)
        let m = Dictionary(grouping: t, by: \.group).mapValues { $0.map(\.id) }; XCTAssertTrue(Duplicates.recheck(t, groups: m).ok.isEmpty, "everything ticked by hand still keeps one")
    }
}

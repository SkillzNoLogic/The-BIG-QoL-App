import XCTest
import QoLCore
@testable import CareKit

final class CleanerTests: TempCase {
    func scan(_ running: RunningApps = RunningApps(), _ c: [String] = CleanerRules.categories) -> (items: [CareItem], notes: [String]) { CleanerScanner(home: root, temp: root.appendingPathComponent("tmp"), running: running).scan(Set(c)) }
    func testCachesRespectDenyListRunningAppsAndAge() throws {
        for n in ["com.vendor.idle", "com.vendor.busy", "com.vendor.busy.helper", "com.apple.Safari", "CloudKit", "com.agilebits.onepassword", "Something", "com.vendor.fresh", "com.spotify.client", "com.skillznologic.bigqol"] { try file("Library/Caches/\(n)/x", age: n.hasSuffix("fresh") ? 0 : 9 * day) }
        let r = scan(RunningApps(ids: ["com.vendor.busy"])).items
        XCTAssertEqual(rel(r), ["Library/Caches/com.vendor.idle", "Library/Caches/Something", "Library/Caches/com.spotify.client"])
        XCTAssertEqual(rel(r.filter(\.preselected)), ["Library/Caches/com.vendor.idle"], "unknown folders and offline music are never ticked")
    }
    func testRecentFileDeepInsideKeepsWholeCache() throws { try file("Library/Caches/com.v.app/old", age: 9 * day); try file("Library/Caches/com.v.app/a/b/new"); XCTAssertTrue(scan().items.isEmpty) }
    func testBrowserAndXcodeSkippedWhileRunning() throws {
        try file("Library/Caches/Google/Chrome/Default/Cache/a", age: day); try file("Library/Developer/Xcode/DerivedData/App-abc/b", age: 3 * day)
        XCTAssertEqual(rel(scan().items), ["Library/Caches/Google/Chrome", "Library/Developer/Xcode/DerivedData/App-abc"])
        let r = scan(RunningApps(ids: ["com.google.Chrome", "com.apple.dt.Xcode"])); XCTAssertTrue(r.items.isEmpty); XCTAssertEqual(r.notes.count, 2)
    }
    func testIrreplaceableThingsAreNeverTicked() throws {
        try file("Library/Developer/Xcode/Archives/2025/a.xcarchive/x", age: 90 * day); try file("Library/Application Support/MobileSync/Backup/123/Manifest.db", age: 90 * day); try file("Downloads/a.dmg", age: 90 * day); try file("Downloads/new.dmg"); try file("Downloads/thesis.pdf", age: 900 * day); try file("tmp/x/y", age: 30 * day)
        let r = scan().items; XCTAssertEqual(r.count, 4); XCTAssertTrue(r.allSatisfy { !$0.preselected }); XCTAssertFalse(rel(r).contains("Downloads/thesis.pdf"))
    }
    func testSymlinksAreNotFollowed() throws {
        try file("Precious/a", age: 99 * day); try dir("Library/Caches"); try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Library/Caches/com.v.link"), withDestinationURL: root.appendingPathComponent("Precious"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".npm"), withDestinationURL: root.appendingPathComponent("Precious")); try file("Precious/_cacache/x", age: 99 * day)
        XCTAssertTrue(scan().items.isEmpty)
    }
    func testLogsAndCrashReportsAreSeparate() throws { try file("Library/Logs/DiagnosticReports/a.ips", age: 30 * day); try file("Library/Logs/Foo/a.log", age: 30 * day); try file("Library/Logs/com.apple.x/a.log", age: 30 * day); try file("Library/Logs/New/a.log"); let r = scan().items; XCTAssertEqual(Set(r.map { $0.group + ":" + $0.url.lastPathComponent }), ["Crash reports:a.ips", "Logs:Foo"]) }
    func testRecheckDropsWhatChanged() throws {
        let a = try file("Library/Caches/com.v.a/x", age: 9 * day), _ = try file("Library/Caches/com.v.b/x", age: 9 * day), _ = try file("Library/Caches/com.v.c/x", age: 9 * day); let i = scan().items; XCTAssertEqual(i.count, 3); _ = a
        try file("Library/Caches/com.v.b/new"); let r = CleanerScanner.recheck(i, running: RunningApps(ids: ["com.v.c"])); XCTAssertEqual(rel(r.ok), ["Library/Caches/com.v.a"]); XCTAssertEqual(r.dropped.count, 2)
    }
    func testEveryRuleStaysInsideHomeAndHasAReason() { for r in CleanerRules.fixed { XCTAssertFalse(r.path.hasPrefix("/") || r.path.contains("..")); XCTAssertFalse(r.why.isEmpty); XCTAssertTrue(CleanerRules.categories.contains(r.category)); if r.regenerable { XCTAssertNil(r.warning, r.path) } } }
    @MainActor func testReviewTrashesOnlyTickedAfterConfirmation() async throws {
        try file("Library/Caches/com.v.a/x", age: 9 * day); try file("Library/Caches/Odd/x", age: 9 * day); var answer = false, asked = ""
        let m = ReviewModel(trasher: fakeTrash, ask: { _, t, _ in asked = t; return answer }); m.show(scan().items)
        await m.trashNow("?"); XCTAssertTrue(exists("Library/Caches/com.v.a")); XCTAssertTrue(asked.contains("com.v.a")); XCTAssertFalse(asked.contains("Odd"))
        answer = true; await m.trashNow("?"); XCTAssertFalse(exists("Library/Caches/com.v.a")); XCTAssertTrue(exists("Library/Caches/Odd")); XCTAssertEqual(m.items.count, 1); XCTAssertTrue(m.report!.contains("Moved 1 item"))
    }
    @MainActor func testReviewHidesProtectedAndNested() { let m = ReviewModel(trasher: fakeTrash, ask: { _, _, _ in true }); let h = NSHomeDirectory(); m.show([h, h + "/Documents", "/System/x/y", root.path + "/a", root.path + "/a/b", root.path + "/a"].map { CareItem(url: URL(fileURLWithPath: $0), group: "g", why: "") }); XCTAssertEqual(m.items.map(\.id), [root.path + "/a"]) }
    @MainActor func testPrepareErrorStopsEverything() async throws { let u = try file("a/b/c"); let m = ReviewModel(trasher: fakeTrash, ask: { _, _, _ in true }); m.show([CareItem(url: u, group: "g", why: "", preselected: true)]); m.prepare = { _ in "still running" }; await m.trashNow("?"); XCTAssertTrue(exists("a/b/c")); XCTAssertEqual(m.problems, ["still running"]) }
}

private final class Calls: @unchecked Sendable { var all: [[URL]] = [] }

final class LeftoverTests: TempCase {
    func id(_ name: String, _ b: String, exe: String? = nil, team: String? = nil, groups: [String] = [], helpers: [String] = []) -> AppIdentity { AppIdentity(name: name, bundleID: b, path: "/Applications/\(name).app", executable: exe, teamID: team, groups: groups, helpers: helpers) }
    func sure(_ m: LeftoverMatch?) -> Bool { if case .sure = m { return true }; return false }
    func maybe(_ m: LeftoverMatch?) -> Bool { if case .maybe = m { return true }; return false }
    func testIDs() {
        let m = LeftoverMatcher(id("Foo", "com.acme.foo", helpers: ["com.acme.foo.widget"]), others: [id("Foo Pro", "com.acme.foo.pro"), id("Foobar", "com.acme.foobar")])
        for n in ["com.acme.foo", "com.acme.foo.plist", "COM.ACME.FOO.savedState", "com.acme.foo.binarycookies", "com.acme.foo.6F9619FF-8B86-D011-B42D-00C04FC964FF.plist", "com.acme.foo.widget", "com.acme.foo.ShipIt"] { XCTAssertTrue(sure(m.matchID(n)), n) }
        for n in ["com.acme.foobar", "com.acme.foobar.plist", "com.acme.foo.pro", "com.acme.foo.pro.plist", "com.acme", "com.acme.fo", "xcom.acme.foo"] { XCTAssertNil(m.matchID(n), n) }
        XCTAssertTrue(maybe(m.matchID("com.acme.foo.beta.plist")))
        XCTAssertNil(LeftoverMatcher(id("X", "app"), others: []).matchID("app"), "one-part ids prove nothing")
    }
    func testNames() {
        XCTAssertNil(LeftoverMatcher(id("Code", "com.microsoft.VSCode", exe: "Electron"), others: []).matchName("Code")); XCTAssertNil(LeftoverMatcher(id("Code", "com.microsoft.VSCode"), others: []).matchName("CodeRunner")); XCTAssertNil(LeftoverMatcher(id("CodeRunner", "com.krill.CodeRunner"), others: []).matchName("Code"))
        let m = LeftoverMatcher(id("Obsidian", "md.obsidian"), others: []); XCTAssertTrue(sure(m.matchName("obsidian"))); XCTAssertNil(m.matchName("Obsidian Backup")); XCTAssertNil(LeftoverMatcher(id("Arc", "a.b.c"), others: []).matchName("Arc"), "too short"); XCTAssertNil(LeftoverMatcher(id("Google", "com.g.x"), others: []).matchName("Google"))
        XCTAssertNil(LeftoverMatcher(id("Steamer", "com.a.b"), others: [id("Other", "com.c.d", exe: "Steamer")]).matchName("Steamer"), "another app uses the same name")
    }
    func testGroups() {
        let w = id("Word", "com.ms.Word", team: "T1", groups: ["T1.Office", "T1.com.ms.Word"])
        let m = LeftoverMatcher(w, others: [id("Excel", "com.ms.Excel", team: "T1", groups: ["T1.Office"])]); XCTAssertTrue(maybe(m.matchGroup("T1.Office"))); XCTAssertTrue(sure(m.matchGroup("T1.com.ms.Word"))); XCTAssertNil(m.matchGroup("T1.Other")); XCTAssertTrue(sure(LeftoverMatcher(w, others: []).matchGroup("T1.Office")))
    }
    func testScanOnDiskAndSecondCopy() throws {
        let a = try app("Apps/Foo.app", id: "com.acme.foo"); let lib = "home/Library/"
        for p in ["Application Support/com.acme.foo/d", "Preferences/com.acme.foo.plist", "Preferences/com.acme.foobar.plist", "Caches/com.acme.foo/x", "Logs/Foo/x", "Application Support/Foo Fighters/x", "Containers/com.acme.foo/x"] { try file(lib + p) }
        try file(lib + "LaunchAgents/odd.plist", PropertyListSerialization.data(fromPropertyList: ["Label": "odd", "ProgramArguments": [a.path + "/Contents/MacOS/x"]], format: .xml, options: 0)); try file("sys/LaunchDaemons/com.acme.foo.plist")
        let s = LeftoverScanner(home: root.appendingPathComponent("home"), system: root.appendingPathComponent("sys")); let r = s.leftovers(LeftoverMatcher(a, others: [])).items
        XCTAssertEqual(rel(r), Set(["Application Support/com.acme.foo", "Preferences/com.acme.foo.plist", "Caches/com.acme.foo", "Containers/com.acme.foo", "LaunchAgents/odd.plist"].map { lib + $0 } + ["sys/LaunchDaemons/com.acme.foo.plist"]), "“Foo” is too short to match Logs/Foo")
        XCTAssertFalse(r.first { $0.url.path.contains("/sys/") }!.preselected)
        var copy = a; copy.path = "/elsewhere/Foo.app"; XCTAssertTrue(s.leftovers(LeftoverMatcher(a, others: [copy])).items.isEmpty)
    }
    func testUnreadableFolderIsNotTickedAndSizeIsUnknown() throws {
        let a = try app("Apps/Foo.app", id: "com.acme.foo"); try file("home/Library/Application Support/com.acme.foo/x"); let p = root.path + "/home/Library/Application Support/com.acme.foo"; chmod(p, 0); defer { chmod(p, 0o755) }
        let i = try XCTUnwrap(LeftoverScanner(home: root.appendingPathComponent("home"), system: root.appendingPathComponent("sys")).leftovers(LeftoverMatcher(a, others: [])).items.first); XCTAssertFalse(i.preselected); XCTAssertNotNil(i.warning); XCTAssertEqual(i.sizeText, "Unknown size")
    }
    func testOrphans() throws {
        for p in ["com.gone.app", "com.acme.tool", "com.apple.thing", "com.agent.svc", "NotAnID", "com.live.x"] { try file("home/Library/Application Support/\(p)/x") }; try file("home/Library/LaunchAgents/com.agent.daemon.plist")
        let r = LeftoverScanner(home: root.appendingPathComponent("home"), system: root.appendingPathComponent("sys")).orphans(installed: [id("A", "com.acme.foo")], running: RunningApps(ids: ["com.live.x"])).items
        XCTAssertEqual(r.map(\.url.lastPathComponent), ["com.gone.app"]); XCTAssertFalse(r[0].preselected)
    }
    func testAppleAndSelfRefused() { XCTAssertNotNil(AppUninstaller.refusal(id("Safari", "com.apple.Safari"))); XCTAssertNotNil(AppUninstaller.refusal(id("Q", "com.skillznologic.bigqol"))); XCTAssertNil(AppUninstaller.refusal(id("F", "com.f.f"))) }
    func testAppFirstKeepsDataWhenAppCannotGo() throws {
        let a = try file("X.app/x").deletingLastPathComponent(), d = try file("data/x"); let calls = Calls()
        let t = AppUninstaller.appFirst { u in calls.all.append(u); var o = SafeFiles.Outcome(); o.failed = u.map { ($0, "no.") }; return o }; let o = t([d, a]); XCTAssertEqual(calls.all, [[a]]); XCTAssertEqual(o.failed.count, 1); XCTAssertTrue(o.removed.isEmpty)
        XCTAssertEqual(AppUninstaller.appFirst(fakeTrash)([d, a]).removed.count, 2)
    }
    func testRemovalDetector() {
        let a = id("A", "com.a.a"), b = id("B", "com.b.b"); var d = RemovalDetector([a, b]); let t = Date()
        XCTAssertTrue(d.update(present: [b], now: t, grace: 15).isEmpty); XCTAssertTrue(d.isWaiting); XCTAssertTrue(d.update(present: [a, b], now: t + 5, grace: 15).isEmpty, "an update put it back"); XCTAssertFalse(d.isWaiting)
        _ = d.update(present: [b], now: t + 10, grace: 15); XCTAssertEqual(d.update(present: [b], now: t + 30, grace: 15), [a]); XCTAssertTrue(d.update(present: [b], now: t + 60, grace: 15).isEmpty)
        var moved = b; moved.path = "/Applications/Sub/B.app"; _ = d.update(present: [moved], now: t + 70, grace: 15); XCTAssertTrue(d.update(present: [moved], now: t + 99, grace: 15).isEmpty)
    }
}

final class DiskImageTests: TempCase {
    let info = """
    <?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>/Users/me/Downloads/A (1).dmg</string><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk4s1</string><key>mount-point</key><string>/Volumes/A</string></dict><dict><key>dev-entry</key><string>/dev/disk4</string></dict></array></dict><dict><key>image-path</key><string>/x/unmounted.dmg</string><key>system-entities</key><array/></dict></array></dict></plist>
    """
    func testParse() { XCTAssertEqual(DiskImages.parse(Data(info.utf8)), [DiskImage(path: "/Users/me/Downloads/A (1).dmg", device: "/dev/disk4", mounts: ["/Volumes/A"])]); XCTAssertTrue(DiskImages.parse(Data("junk".utf8)).isEmpty) }
    func testSourceNeedsSameIDAndVersionAndIsUnambiguous() {
        let a = AppIdentity(name: "A", bundleID: "c.a.a", path: "/Applications/A.app", version: "2"), i = DiskImage(path: "/d/a.dmg", device: "d", mounts: []), j = DiskImage(path: "/d/b.dmg", device: "e", mounts: []); var old = a; old.version = "1"; let o = AppIdentity(name: "O", bundleID: "o.o.o", path: "")
        XCTAssertEqual(DiskImages.source(of: a, images: [(i, [a]), (j, [o])]), .init(image: i, onlyApp: true)); XCTAssertNil(DiskImages.source(of: a, images: [(i, [old])])); XCTAssertNil(DiskImages.source(of: a, images: [(i, [a]), (j, [a])])); XCTAssertEqual(DiskImages.source(of: a, images: [(i, [a, o])])?.onlyApp, false)
    }
    func testMayTrash() throws { let d = root.appendingPathComponent("Downloads"); let u = try file("Downloads/a.dmg"), v = try file("Other/a.dmg"), w = try file("Downloads/a.txt"); XCTAssertTrue(DiskImages.mayTrash(u.path, folders: [d])); XCTAssertFalse(DiskImages.mayTrash(v.path, folders: [d])); XCTAssertFalse(DiskImages.mayTrash(w.path, folders: [d])); XCTAssertFalse(DiskImages.mayTrash(d.path + "/gone.dmg", folders: [d])); try file("DownloadsX/a.dmg"); XCTAssertFalse(DiskImages.mayTrash(root.path + "/DownloadsX/a.dmg", folders: [d])) }
    func testArrivals() { let a = AppIdentity(name: "A", bundleID: "a", path: "/A", version: "1"); var n = a; n.version = "2"; var r = AppArrivals([a]); XCTAssertTrue(r.update([a]).isEmpty); XCTAssertEqual(r.update([n]), [n]); XCTAssertTrue(r.update([]).isEmpty); XCTAssertEqual(r.update([a]), [a]) }
    func testArchiveListings() { XCTAssertEqual(DiskImages.zipApps("Foo.app/\nFoo.app/Contents/x\n__MACOSX/Foo.app/y"), ["Foo.app"]); XCTAssertTrue(DiskImages.pkgInstalls("./Applications/Foo.app/Contents", app: "Foo.app")); XCTAssertFalse(DiskImages.pkgInstalls("./Library/Foo.app2", app: "Foo.app")) }
    func testRealImageEndToEnd() throws {
        // Creates, mounts (hidden) and detaches a small image of its own.
        let a = try app("src/Foo.app", id: "com.t.foo", version: "3"); let img = root.appendingPathComponent("foo.dmg"), mnt = root.appendingPathComponent("mnt")
        let c = Shell.runSync("/usr/bin/hdiutil", ["create", "-quiet", "-srcfolder", root.appendingPathComponent("src").path, "-volname", "CareKitTest", "-format", "UDZO", img.path], timeout: 60); try XCTSkipUnless(c.ok, c.stderr)
        let m = Shell.runSync("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noautoopen", "-readonly", "-mountpoint", mnt.path, img.path], timeout: 60); try XCTSkipUnless(m.ok, m.stderr)
        let i = try XCTUnwrap(DiskImages.mounted().first { $0.path == img.path }); let r = DiskImages.source(of: a, images: [(i, DiskImages.contents(i))]); let d = Shell.runSync("/usr/bin/hdiutil", ["detach", i.device], timeout: 60)
        XCTAssertTrue(d.ok, d.stderr); XCTAssertEqual(r?.onlyApp, true); XCTAssertFalse(DiskImages.mounted().contains { $0.path == img.path })
    }
}

final class FileTests: TempCase {
    func testDuplicatesKeepOneAndIgnoreHardLinks() throws {
        let d = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }); var e = d; e[150_000] ^= 1 // differs only in the middle: the quick hash cannot tell
        try file("a", d, age: 50); try file("b", d, age: 20); try file("c", e); try file("x/d", d); try FileManager.default.linkItem(at: root.appendingPathComponent("a"), to: root.appendingPathComponent("hard")); try file("node_modules/z", d)
        let g = Duplicates.find([root], minBytes: 1000); XCTAssertEqual(g.count, 1); XCTAssertEqual(g[0].files.map { ($0.path as NSString).lastPathComponent }, ["a", "b", "d"])
        let i = Duplicates.items(g), m = Dictionary(grouping: i, by: \.group).mapValues { $0.map(\.id) }; XCTAssertTrue(i.allSatisfy { !$0.preselected })
        let all = Duplicates.recheck(i, groups: m); XCTAssertTrue(all.ok.isEmpty, "never removes the last copy"); XCTAssertEqual(Duplicates.recheck(Array(i.dropFirst()), groups: m).ok.count, 2)
        try file("a", e); XCTAssertTrue(Duplicates.recheck(Array(i.dropFirst()), groups: m).ok.isEmpty, "the kept copy changed"); try FileManager.default.removeItem(at: root.appendingPathComponent("a")); XCTAssertTrue(Duplicates.recheck(Array(i.dropFirst()), groups: m).ok.isEmpty, "the kept copy is gone")
    }
    func testCloneFreesLittle() throws { let a = try file("a", Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })); let c = root.appendingPathComponent("c"); XCTAssertEqual(clonefile(a.path, c.path, 0), 0); sync(); let p = try XCTUnwrap(Duplicates.privateSize(c.path)); XCTAssertLessThan(p, 100_000) }
    func testLargeFiles() throws { try file("big.mov", Data(count: 0) + Data(repeating: 1, count: 3_000_000), age: 100 * day); try file("small"); try file("L.photoslibrary/o.jpg", Data(repeating: 1, count: 3_000_000)); try file(".h/x", Data(repeating: 1, count: 3_000_000)); let r = UserFiles.largeFiles([root], minBytes: 1_000_000, olderThan: 0); XCTAssertEqual(r.map(\.url.lastPathComponent), ["big.mov"]); XCTAssertFalse(r[0].preselected) }
    func testDiskNode() throws { try file("a/1", Data(repeating: 1, count: 100_000)); try file("a/b/2", Data(repeating: 1, count: 200_000)); try dir("no/in"); for i in 0..<60 { try file("many/\(i)") }; XCTAssertEqual(chmod(root.path + "/no", 0), 0); defer { chmod(root.path + "/no", 0o755) }; try file("z", Data(repeating: 1, count: 50_000))
        let r = try XCTUnwrap(DiskNode.scan(root, keep: 10)); XCTAssertEqual(r.unreadable, 1); XCTAssertEqual(r.node.bytes, DiskScan.summary(root).bytes); XCTAssertEqual(r.node.children.first?.name, "many".count > 0 ? r.node.children.max { $0.bytes < $1.bytes }?.name : nil); XCTAssertEqual(r.node.children.reduce(0) { $0 + $1.bytes }, r.node.bytes); XCTAssertEqual(r.node.children.first { $0.name == "many" }?.children.count, 11); XCTAssertNotNil(r.node.children.first { $0.name == "z" }) }
    func testTreemapCoversAreaWithoutOverlap() { let v = [6.0, 6, 4, 3, 2, 2, 1, 0], b = CGRect(x: 10, y: 5, width: 600, height: 400), r = Treemap.layout(v, in: b); for (i, x) in r.enumerated() { XCTAssertEqual(x.width * x.height, v[i] / 24 * 240_000, accuracy: 0.5); if v[i] > 0 { XCTAssertTrue(b.insetBy(dx: -0.01, dy: -0.01).contains(x)) }; for y in r[(i + 1)...] { let o = x.intersection(y); XCTAssertTrue(o.isNull || o.width * o.height < 0.01) } }; XCTAssertEqual(Treemap.layout([0, -1], in: b), [.zero, .zero]); XCTAssertTrue(Treemap.layout([], in: b).isEmpty) }
    func testTidy() throws {
        try file("a.png", age: 5 * day); try file("new.png"); try file("b.pdf", age: 5 * day); try file("Images/a.png"); try file("c.zip", age: 5 * day); try file("c.zip.crdownload"); try file("noext", age: 5 * day); try dir("folder.png")
        let p = Tidy.plan(root, rules: Tidy.defaults); XCTAssertEqual(p.map { String($0.to.dropFirst(root.path.count + 1)) }, ["Images/a 2.png", "Documents/b.pdf"]); let r = Tidy.perform(p); XCTAssertEqual(r.done.count, 2); XCTAssertTrue(exists("Images/a 2.png")); XCTAssertTrue(Tidy.plan(root, rules: Tidy.defaults).isEmpty)
        try file("b.pdf"); let u = Tidy.undo(r.done); XCTAssertEqual(u.done.count, 1); XCTAssertEqual(u.errors.count, 1, "never overwrites a new file"); XCTAssertTrue(exists("a.png"))
        for bad in ["../x", "/etc", "~/x", "", ".hidden", "a/../b"] { XCTAssertNil(Tidy.safeFolder(bad), bad) }; XCTAssertEqual(Tidy.safeFolder("A/B"), "A/B")
    }
    func testJunk() throws { try file(".DS_Store"); try file("x/.DS_Store"); try dir("e/inner"); try file("k/real"); try file("g/.git/HEAD"); try file("P.app/.DS_Store"); let r = JunkFinder.scan(root, emptyFolders: true); XCTAssertEqual(rel(r), [".DS_Store", "x/.DS_Store", "x", "e/inner", "e"], "folders with hidden content or packages are not empty"); XCTAssertEqual(rel(JunkFinder.scan(root, emptyFolders: false)), [".DS_Store", "x/.DS_Store"]); try file("e/inner/new"); XCTAssertEqual(rel(JunkFinder.recheck(r.filter { $0.group == "Empty folders" }).ok), ["x"]) }
    func testModelAssets() throws { try file("com_apple_MobileAsset_UAF_FM_GenerativeModels/x"); try file("com_apple_MobileAsset_UAF_Siri_Understanding/a/x"); try file("com_apple_MobileAsset_UAF_Translation_Assets/x"); try file("com_apple_MobileAsset_Other/x"); chmod(root.path + "/com_apple_MobileAsset_UAF_FM_GenerativeModels", 0); defer { chmod(root.path + "/com_apple_MobileAsset_UAF_FM_GenerativeModels", 0o755) }; let f = ModelAssets.scan(root); XCTAssertEqual(f.count, 3); let t = ModelAssets.total(f); XCTAssertEqual(t.hidden, 1); XCTAssertGreaterThan(t.known, 0) }
    func testProfile() throws { XCTAssertNil(RestrictionProfile.make([])); XCTAssertNil(RestrictionProfile.make(["bogus"])); let d = try XCTUnwrap(RestrictionProfile.make(["allowGenmoji"])); let p = try PropertyListSerialization.propertyList(from: d, format: nil) as! [String: Any], c = (p["PayloadContent"] as! [[String: Any]])[0]; XCTAssertEqual(c["allowGenmoji"] as? Bool, false); XCTAssertNil(c["allowAssistant"]); XCTAssertEqual(p["PayloadRemovalDisallowed"] as? Bool, false) }
    func testImagesRenameZipLock() throws {
        let c = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!, u = root.appendingPathComponent("i.png"), d = CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil)!; CGImageDestinationAddImage(d, c.makeImage()!, nil); XCTAssertTrue(CGImageDestinationFinalize(d))
        let j = try FileActions.convert(u, to: .jpeg); XCTAssertEqual(j.lastPathComponent, "i.jpg"); XCTAssertTrue(exists("i.png")); let r = try FileActions.resize(u, maxPixels: 100), s = CGImageSourceCreateWithURL(r as CFURL, nil)!, p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as! [CFString: Any]; XCTAssertEqual(p[kCGImagePropertyPixelWidth] as? Int, 100); XCTAssertThrowsError(try FileActions.convert(try file("t.txt"), to: .png))
        let a = try file("r/a.txt", Data("A".utf8)), b = try file("r/b.txt", Data("B".utf8)); let m = try BatchRename.perform([a, b], ["b.txt", "a.txt"]); XCTAssertEqual(m.count, 2); XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "B"); XCTAssertNotNil(BatchRename.problem([a, b], ["x.txt", "X.txt"])); try file("r/c.txt"); XCTAssertNotNil(BatchRename.problem([a], ["c.txt"])); XCTAssertNotNil(BatchRename.problem([a], [".txt"]))
        XCTAssertEqual(RenameRule(find: "IMG", replace: "Trip", number: true, start: 9, digits: 2).apply(["IMG_1.jpg", "x/y"]), ["Trip_1 09.jpg", "x-y 10"])
        let z = try FileActions.zip([a, b]); XCTAssertEqual(Set(Shell.runSync("/usr/bin/zipinfo", ["-1", z.path]).stdout.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("__") }), ["a.txt", "b.txt"]); try FileActions.setLocked(a, true); XCTAssertTrue(FileActions.isLocked(a)); try FileActions.setLocked(a, false); XCTAssertFalse(FileActions.isLocked(a))
    }
}

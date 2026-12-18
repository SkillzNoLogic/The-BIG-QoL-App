import XCTest
import QoLCore
@testable import CareKit

final class OptionsBTests: TempCase {
    func testDiskMapFilesAndHidden() throws {
        try file("a/one"); try file("a/two"); try file("top"); try file(".git/objects/x"); try file("a/.secret")
        let all = try XCTUnwrap(DiskNode.scan(root)).node
        XCTAssertTrue(all.children.contains { $0.name == ".git" }); XCTAssertTrue(all.children.contains { $0.name == "top" })
        let r = try XCTUnwrap(DiskNode.scan(root, files: false, hidden: false)).node
        XCTAssertFalse(r.children.contains { $0.name == ".git" }, "hidden folders are not counted")
        XCTAssertEqual(Set(r.children.map(\.name)), ["a", "Files"])
        let a = try XCTUnwrap(r.children.first { $0.name == "a" })
        XCTAssertEqual(a.children.map(\.name), ["Files"]); XCTAssertNil(a.children[0].path)
        XCTAssertLessThan(r.bytes, all.bytes); XCTAssertEqual(r.bytes, r.children.reduce(0) { $0 + $1.bytes })
    }
    func testTidyOptions() throws {
        try file("d/photo.png", age: 3 * day); try file("d/keep.png", age: 3 * day); try file("d/notes.xyz", age: 3 * day); try file("d/fresh.xyz", age: 3600)
        try file("d/recent.png", age: 1200)
        let d = root.appendingPathComponent("d"), now = Date()
        let rules = [TidyRule(name: "Images", extensions: ["png"], minDays: 0, folder: "Images")]
        XCTAssertEqual(Set(Tidy.plan(d, rules: rules, now: now).map { ($0.from as NSString).lastPathComponent }), ["photo.png", "keep.png", "recent.png"])
        let sub = try XCTUnwrap(TidyOptions.subfolder(now.addingTimeInterval(-3 * day), .month))
        let o = TidyOptions(dateFolders: .month, ignore: ["keep.*"], unmatched: "Other", minMinutes: 60)
        let m = Dictionary(uniqueKeysWithValues: Tidy.plan(d, rules: rules, now: now, options: o).map { (($0.from as NSString).lastPathComponent, $0.to) })
        XCTAssertEqual(Set(m.keys), ["photo.png", "notes.xyz"], "ignored, too new and unmatched-but-fresh files stay")
        XCTAssertEqual(m["photo.png"], d.path + "/Images/\(sub)/photo.png"); XCTAssertEqual(m["notes.xyz"], d.path + "/Other/\(sub)/notes.xyz")
        XCTAssertNil(TidyOptions.subfolder(now, .none)); XCTAssertEqual(TidyOptions(minMinutes: 1).floor, 300, "never below five minutes")
        XCTAssertTrue(Tidy.plan(d, rules: [], now: now, options: TidyOptions(unmatched: "../out")).isEmpty, "an unsafe catch-all folder is refused")
    }
    func testTrashReminder() {
        let now = Date(), old = now.addingTimeInterval(-25 * 3600)
        XCTAssertEqual(TrashReminder.reminder(size: 6_000_000_000, count: 3, gigabytes: 5, countLimit: nil, last: old, now: now, repeatHours: 24), "The Trash holds \(Int64(6_000_000_000).fileSize)")
        XCTAssertNil(TrashReminder.reminder(size: 6_000_000_000, count: 3, gigabytes: 5, countLimit: nil, last: old, now: now, repeatHours: 48), "spaced out")
        XCTAssertNil(TrashReminder.reminder(size: 1000, count: 900, gigabytes: 5, countLimit: nil, last: old, now: now, repeatHours: 24))
        XCTAssertEqual(TrashReminder.reminder(size: 1000, count: 900, gigabytes: 5, countLimit: 500, last: old, now: now, repeatHours: 24)?.hasPrefix("The Trash holds 900 items"), true)
    }
    func testJunkOptions() throws {
        try file("v/a/.DS_Store"); try file("v/b/Thumbs.db"); try file("v/c/._song.mp3"); try file("v/c/song.mp3"); try file("v/d/._gone"); try file("v/skip/.DS_Store")
        let v = root.appendingPathComponent("v")
        XCTAssertEqual(rel(JunkFinder.scan(v, emptyFolders: false)).count, 3, "defaults: .DS_Store and Windows files only")
        let o = JunkOptions(dsStore: true, windows: false, appleDouble: true, preselect: false, excluded: ["skip"])
        let r = JunkFinder.scan(v, emptyFolders: true, options: o)
        XCTAssertEqual(rel(r), ["v/a/.DS_Store", "v/a", "v/c/._song.mp3", "v/d/._gone", "v/b"], "Thumbs.db is unlisted but still junk, so b is empty; d holds a file")
        XCTAssertTrue(r.allSatisfy { !$0.preselected })
        XCTAssertTrue(r.first { $0.url.lastPathComponent == "._gone" }!.why.contains("gone"))
    }
    func testModelFolderList() {
        let f = [ModelFolder(name: "a", path: "/a", bytes: 5_000_000_000, purpose: "Zed", isSiriOrAI: true), ModelFolder(name: "b", path: "/b", bytes: nil, purpose: "Alpha", isSiriOrAI: true),
                 ModelFolder(name: "c", path: "/c", bytes: 500_000, purpose: "Small", isSiriOrAI: true), ModelFolder(name: "d", path: "/d", bytes: 9_000_000, purpose: "Dictation", isSiriOrAI: false)]
        XCTAssertEqual(ModelAssets.shown(f, minBytes: 1_000_000, others: false, byName: false).map(\.name), ["a", "b"])
        XCTAssertEqual(ModelAssets.shown(f, minBytes: 0, others: true, byName: true).map(\.name), ["b", "d", "c", "a"])
    }
    func testSwapPolicyOptions() {
        var m = MemoryStatus(); m.pressure = 4
        var p = SwapPolicy(limit: 1 << 40); p.needed = 1; p.onPressure = false
        XCTAssertFalse(p.shouldAct(m, now: Date()), "pressure alone is ignored when turned off")
        p.onPressure = true; XCTAssertTrue(p.shouldAct(m, now: Date()))
        XCTAssertTrue(SwapCleaner.ruleText(interval: 60, needed: 3, cooldown: 30, pressure: true).contains("3 minutes"))
        XCTAssertTrue(SwapCleaner.ruleText(interval: 15, needed: 2, cooldown: 1, pressure: false).contains("30 seconds, then wait"))
    }
    func testMessagingSortKeepListAndReminder() throws {
        let now = Date()
        func f(_ n: String, _ size: Int64, _ age: Double) -> MessagingFile { MessagingFile(url: root.appendingPathComponent(n), app: .whatsapp, kind: .image, size: size, date: now.addingTimeInterval(-age * day), note: "") }
        let l = [f("b.jpg", 10, 40), f("a.jpg", 30, 50), f("c.jpg", 20, 1), f("keep/d.jpg", 900, 90)]
        XCTAssertEqual(MessagingFilter.sorted(l, by: .size).map(\.url.lastPathComponent), ["d.jpg", "a.jpg", "c.jpg", "b.jpg"])
        XCTAssertEqual(MessagingFilter.sorted(l, by: .date).map(\.url.lastPathComponent), ["c.jpg", "b.jpg", "a.jpg", "d.jpg"])
        XCTAssertEqual(MessagingFilter.sorted(l, by: .name).map(\.url.lastPathComponent), ["a.jpg", "b.jpg", "c.jpg", "d.jpg"])
        XCTAssertEqual(MessagingFilter.reminder(l, filter: MessagingFilter(), days: 30, excluded: ["keep"], minTotal: 0, now: now)?.count, 2)
        XCTAssertNil(MessagingFilter.reminder(l, filter: MessagingFilter(), days: 30, excluded: ["keep"], minTotal: 41, now: now), "under the size threshold")
        XCTAssertNil(MessagingFilter.reminder(l, filter: MessagingFilter(), days: 365, excluded: [], minTotal: 0, now: now))
    }
    func testMessagingMarkedFoldersCanBeSkipped() throws {
        let u = try file("Downloads/slack-thing.zip"); let s = "0083;6add957e;Slack;"
        XCTAssertEqual(s.withCString { setxattr(u.path, "com.apple.quarantine", $0, strlen($0), 0, XATTR_NOFOLLOW) }, 0)
        XCTAssertEqual(MessagingScan.scan(home: root).files.count, 1)
        XCTAssertTrue(MessagingScan.scan(home: root, marked: false).files.isEmpty)
    }
}

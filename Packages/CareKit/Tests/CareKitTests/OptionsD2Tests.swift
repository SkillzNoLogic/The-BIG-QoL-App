import XCTest
import QoLCore
@testable import CareKit

final class OptionsD2Tests: TempCase {
    func app(_ pid: Int32, _ id: String?, _ name: String = "App", hidden: Bool = false, launched: TimeInterval? = nil) -> QuitCandidate {
        QuitCandidate(pid: pid, bundleID: id, name: name, path: nil, hidden: hidden, launched: launched.map { Date(timeIntervalSince1970: $0) })
    }
    func testQuitOptions() {
        let me: Int32 = 1, apps = [app(2, "com.apple.Music", "Music", hidden: true), app(3, "com.x.a", "A", hidden: true), app(4, "com.x.b", "B"), app(5, "com.x.c", "C", hidden: true)]
        XCTAssertEqual(QuitPlan.targets(apps, mode: .hidden, frontmost: 5, excluded: [], selfPID: me, selfBundle: nil).map(\.pid), [2, 3], "only hidden apps, never the one in use")
        XCTAssertEqual(QuitPlan.targets(apps, mode: .all, frontmost: nil, excluded: [], selfPID: me, selfBundle: nil, keepApple: true).map(\.pid), [3, 4, 5])
        XCTAssertEqual(QuitPlan.keptReason(apps[0], excluded: [], selfPID: me, selfBundle: nil, keepApple: true), "Made by Apple")
        XCTAssertNil(QuitPlan.keptReason(apps[0], excluded: [], selfPID: me, selfBundle: nil), "off by default")
        let s = [app(6, "z", "Zed", launched: 300), app(7, "y", "Alpha", launched: 100), app(8, "w", "Beta")]
        XCTAssertEqual(QuitPlan.sorted(s, by: .name).map(\.name), ["Alpha", "Beta", "Zed"])
        XCTAssertEqual(QuitPlan.sorted(s, by: .recent).map(\.name), ["Zed", "Alpha", "Beta"])
        XCTAssertEqual(app(2, "a", hidden: true), app(2, "a", hidden: false), "hiding does not make it another app")
    }
    func testGrantList() {
        let g = [Grant(service: "kTCCServiceCamera", client: "com.zoom.us", allowed: true, limited: false), Grant(service: "kTCCServiceMicrophone", client: "com.zoom.us", allowed: false, limited: false),
                 Grant(service: "kTCCServiceCamera", client: "com.apple.FaceTime", allowed: true, limited: false), Grant(service: "kTCCServiceAccessibility", client: "/usr/bin/osascript", allowed: true, limited: false)]
        let byPerm = GrantList.groups(g, includeDenied: false, hideApple: false, by: .permission) { $0 }
        XCTAssertEqual(byPerm.map(\.service), ["Accessibility", "Camera"]); XCTAssertEqual(byPerm[1].clients, ["com.apple.FaceTime", "com.zoom.us"]); XCTAssertEqual(byPerm[1].pane, "Privacy_Camera")
        XCTAssertEqual(GrantList.groups(g, includeDenied: false, hideApple: true, by: .permission) { $0 }.map(\.service), ["Camera"])
        let byApp = GrantList.groups(g, includeDenied: true, hideApple: true, by: .app) { $0 }
        XCTAssertEqual(byApp.map(\.service), ["com.zoom.us"]); XCTAssertEqual(byApp[0].clients, ["Camera", "Microphone (denied)"])
    }
    @MainActor func testUSBAndUptime() {
        XCTAssertTrue(USBNotice.shouldAnnounce("Keyboard", added: true, master: true, connect: true, disconnect: false, muted: []))
        XCTAssertFalse(USBNotice.shouldAnnounce("Keyboard", added: false, master: true, connect: true, disconnect: false, muted: []))
        XCTAssertFalse(USBNotice.shouldAnnounce("USB Receiver", added: true, master: true, connect: true, disconnect: true, muted: ["usb rec*"]))
        XCTAssertFalse(USBNotice.shouldAnnounce("Keyboard", added: true, master: false, connect: true, disconnect: true, muted: []))
        XCTAssertTrue(UptimeNudge.isQuiet(hour: 23, from: 22, to: 8)); XCTAssertTrue(UptimeNudge.isQuiet(hour: 3, from: 22, to: 8)); XCTAssertFalse(UptimeNudge.isQuiet(hour: 12, from: 22, to: 8))
        XCTAssertTrue(UptimeNudge.isQuiet(hour: 13, from: 12, to: 14)); XCTAssertFalse(UptimeNudge.isQuiet(hour: 5, from: 5, to: 5))
        let now = Date()
        XCTAssertTrue(UptimeNudge.due(uptime: 20 * day, days: 14, last: now.addingTimeInterval(-3 * day), now: now))
        XCTAssertFalse(UptimeNudge.due(uptime: 20 * day, days: 14, last: now.addingTimeInterval(-3 * day), now: now, repeatDays: 7))
    }
    func testRecentListOptions() throws {
        try file("l/com.apple.LSSharedFileList.RecentDocuments.sfl3"); try file("l/com.apple.LSSharedFileList.RecentServers.sfl3")
        try file("l/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.apple.textedit.sfl3"); try file("l/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.x.app.sfl3")
        let d = root.appendingPathComponent("l")
        XCTAssertEqual(RecentLists.items(d).count, 4); XCTAssertTrue(RecentLists.items(d).allSatisfy { !$0.preselected })
        let r = RecentLists.items(d, kinds: ["Recent documents", RecentLists.openRecent], keep: ["com.apple.TextEdit"], preselect: true)
        XCTAssertEqual(Set(r.map(\.url.lastPathComponent)), ["com.apple.LSSharedFileList.RecentDocuments.sfl3", "com.x.app.sfl3"]); XCTAssertTrue(r.allSatisfy(\.preselected))
        XCTAssertEqual(RecentLists.items(d, kinds: ["Recent servers"]).count, 1)
    }
    func testSpotlightOptions() {
        let v = SpotlightStatus.parse("/:\n\tIndexing enabled.\n/System/Volumes/Data:\n\tIndexing enabled.\n/Volumes/X:\n\tIndexing disabled.\n")
        XCTAssertEqual(SpotlightStatus.visible(v, hideSystem: true).map(\.path), ["/", "/Volumes/X"]); XCTAssertEqual(SpotlightStatus.visible(v, hideSystem: false).count, 3)
        var w = SpotlightStatus.RebuildWatch()
        XCTAssertFalse(w.done(load: 10, threshold: 30)); XCTAssertFalse(w.done(load: 90, threshold: 30)); XCTAssertFalse(w.done(load: 5, threshold: 30)); XCTAssertTrue(w.done(load: 5, threshold: 30))
    }
    func testFinderOptions() throws {
        let h = "/Users/me", u = [URL(fileURLWithPath: "/Users/me/A b.txt"), URL(fileURLWithPath: "/tmp/x")]
        XCTAssertEqual(PathStyle.full.text(u, home: h), "/Users/me/A b.txt\n/tmp/x"); XCTAssertEqual(PathStyle.tilde.text(u, home: h), "~/A b.txt\n/tmp/x")
        XCTAssertEqual(PathStyle.name.text(u, home: h), "A b.txt\nx"); XCTAssertEqual(PathStyle.quoted.text(u, home: h), "'/Users/me/A b.txt' '/tmp/x'")
        let f = try file("h.txt", Data("abc".utf8))
        XCTAssertEqual(ChecksumKind.sha256.hash(f.path), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"); XCTAssertEqual(ChecksumKind.sha256.hash(f.path), Duplicates.fullHash(f.path))
        XCTAssertEqual(ChecksumKind.sha1.hash(f.path), "a9993e364706816aba3e25717850c26c9cd0d89d"); XCTAssertEqual(ChecksumKind.md5.hash(f.path), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertNil(FileActions.validName(".hidden")); XCTAssertNil(FileActions.validName("a/b")); XCTAssertNil(FileActions.validName("  ")); XCTAssertEqual(FileActions.validName(" notes.md "), "notes.md")
        XCTAssertEqual(try FileActions.newFile(in: root, name: "notes.md").lastPathComponent, "notes.md"); XCTAssertEqual(try FileActions.newFile(in: root, name: "notes.md").lastPathComponent, "notes 2.md")
        XCTAssertEqual(try FileActions.newFile(in: root, name: "../x").lastPathComponent, "untitled.txt")
    }
}

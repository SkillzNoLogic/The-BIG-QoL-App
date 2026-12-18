import XCTest
import Darwin
import QoLCore
@testable import CareKit

@MainActor final class QuitAppsTests: XCTestCase {
    let me: Int32 = 900
    func app(_ pid: Int32, _ id: String?, _ name: String = "App", path: String? = nil) -> QuitCandidate { QuitCandidate(pid: pid, bundleID: id, name: name, path: path) }
    var apps: [QuitCandidate] { [app(1, "com.apple.finder", "Finder"), app(me, "com.bigqol", "BigQoL"), app(2, "com.a", "A"), app(3, "com.b", "B"), app(4, nil, "Odd", path: "/x/Odd.app"), app(5, "com.bigqol", "BigQoL copy")] }

    func testQuitAllKeepsFinderSelfAndExcluded() {
        let t = QuitPlan.targets(apps, mode: .all, frontmost: 2, excluded: ["com.b"], selfPID: me, selfBundle: "com.bigqol")
        XCTAssertEqual(t.map(\.pid), [2, 4])
        XCTAssertEqual(QuitPlan.targets(apps, mode: .all, frontmost: nil, excluded: ["/x/Odd.app"], selfPID: me, selfBundle: nil).map(\.pid), [2, 3, 5], "apps without a bundle id are excluded by path; without a known bundle id only the pid protects us")
    }
    func testQuitOthersKeepsFrontmost() {
        XCTAssertEqual(QuitPlan.targets(apps, mode: .allButFrontmost, frontmost: 3, excluded: [], selfPID: me, selfBundle: "com.bigqol").map(\.pid), [2, 4])
        XCTAssertEqual(QuitPlan.targets(apps, mode: .allButFrontmost, frontmost: nil, excluded: [], selfPID: me, selfBundle: "com.bigqol").map(\.pid), [2, 3, 4])
    }
    func testFrontmostSkipsThisApp() {
        XCTAssertEqual(QuitPlan.frontmost(current: 3, lastOther: 2, selfPID: me), 3)
        XCTAssertEqual(QuitPlan.frontmost(current: me, lastOther: 2, selfPID: me), 2, "the launcher brought this app forward: the app before it counts")
        XCTAssertNil(QuitPlan.frontmost(current: me, lastOther: nil, selfPID: me))
    }
    func testKeptReasons() {
        XCTAssertNotNil(QuitPlan.keptReason(apps[0], excluded: [], selfPID: me, selfBundle: nil))
        XCTAssertNotNil(QuitPlan.keptReason(apps[1], excluded: [], selfPID: me, selfBundle: nil))
        XCTAssertEqual(QuitPlan.keptReason(apps[3], excluded: ["com.b"], selfPID: me, selfBundle: nil), "On your keep-open list")
        XCTAssertNil(QuitPlan.keptReason(apps[2], excluded: ["com.b"], selfPID: me, selfBundle: nil))
    }
    func testStillRunningIgnoresReusedPIDs() {
        let asked = [app(2, "com.a"), app(3, "com.b"), app(4, "com.c")]
        XCTAssertEqual(QuitPlan.stillRunning(asked: asked, now: [app(2, "com.a"), app(3, "com.other"), app(7, "com.c")]).map(\.pid), [2])
        XCTAssertTrue(QuitPlan.list((0..<20).map { app(Int32($0), "x\($0)", "N\($0)") }).hasSuffix("…and 5 more"))
    }
    func testFeatureCommandsMarkMassQuitDestructive() {
        let f = QuitApps(), c = Dictionary(uniqueKeysWithValues: f.commands.map { ($0.id, $0.isDestructive) })
        XCTAssertEqual(c["quit-apps.quit-all"], true); XCTAssertEqual(c["quit-apps.quit-others"], true); XCTAssertEqual(c["quit-apps.open"], false)
        let r = FeatureRegistry(); r.register([f]); r.activate(f)
        XCTAssertFalse(r.run(command: "quit-apps.quit-all", fromAutomation: true), "never reachable from automation")
        XCTAssertFalse(f.apps.isEmpty, "this test runner at least is a regular app or the list is read") ; r.deactivate(f); XCTAssertTrue(f.apps.isEmpty)
    }
}

final class MessagingTests: TempCase {
    let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 1, count: 4000))
    func mark(_ u: URL, _ agent: String) {
        let s = "0083;6add957e;\(agent);"
        XCTAssertEqual(s.withCString { setxattr(u.path, "com.apple.quarantine", $0, strlen($0), 0, XATTR_NOFOLLOW) }, 0)
    }
    func fixture() throws {
        try file("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media/123@s.whatsapp.net/a/b/photo.jpg", age: 40 * day)
        try file("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media/123@s.whatsapp.net/c/voice.opus", age: 2 * day)
        try file("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media/.DS_Store")
        try file("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable/account-111/postbox/media/9876543210", jpeg, age: 60 * day)
        try file("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/appstore/account-222/postbox/media/555_partial", jpeg)
        try file("Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable/account-111/postbox/db/db_sqlite")
        try file("Downloads/Telegram Desktop/report.pdf", age: 10 * day)
        try file("Library/Application Support/Signal/attachments.noindex/ab/abcdef", Data(repeating: 9, count: 9000))
        try file("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/wxid_x/msg/file/2026-01/contract.docx", age: 100 * day)
        try file("Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0b4.0.9/abc123/Message/MessageTemp/chat1/Video/clip.mp4")
        mark(try file("Downloads/slack-thing.zip", age: 31 * day), "Slack")
        mark(try file("Downloads/sub/discord.png"), "Discord")
        mark(try file("Desktop/wa.pdf"), "WhatsApp")
        mark(try file("Downloads/browser.dmg"), "Opera")
        try file("Downloads/plain.txt")
        mark(try file("Downloads/a/b/c/too-deep.png"), "Slack")
    }
    func rel(_ f: [MessagingFile]) -> Set<String> { Set(f.map { $0.id.components(separatedBy: root.lastPathComponent + "/").last! }) }

    func testDiscoveryAgainstFixtureHome() throws {
        try fixture()
        let r = MessagingScan.scan(home: root)
        XCTAssertEqual(rel(r.files), ["Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media/123@s.whatsapp.net/a/b/photo.jpg",
                                      "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media/123@s.whatsapp.net/c/voice.opus",
                                      "Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/stable/account-111/postbox/media/9876543210",
                                      "Downloads/Telegram Desktop/report.pdf",
                                      "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/wxid_x/msg/file/2026-01/contract.docx",
                                      "Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0b4.0.9/abc123/Message/MessageTemp/chat1/Video/clip.mp4",
                                      "Downloads/slack-thing.zip", "Downloads/sub/discord.png", "Desktop/wa.pdf"])
        let by = Dictionary(uniqueKeysWithValues: r.files.map { ($0.url.lastPathComponent, $0) })
        XCTAssertEqual(by["9876543210"]?.kind, .image, "sniffed"); XCTAssertEqual(by["9876543210"]?.app, .telegram); XCTAssertEqual(by["9876543210"]?.insideApp, true)
        XCTAssertEqual(by["report.pdf"]?.app, .telegram); XCTAssertEqual(by["report.pdf"]?.insideApp, false, "counted once, from its own folder, not again by a mark")
        XCTAssertEqual(by["slack-thing.zip"]?.app, .slack); XCTAssertEqual(by["discord.png"]?.app, .discord); XCTAssertEqual(by["wa.pdf"]?.app, .whatsapp); XCTAssertEqual(by["voice.opus"]?.kind, .audio)
        XCTAssertEqual(r.folders.map(\.app), [.signal]); XCTAssertNotNil(r.folders[0].readOnly); XCTAssertEqual(r.folders[0].files, 1)
        XCTAssertFalse(r.files.contains { $0.app == .signal }, "Signal is only measured")
        let quiet = MessagingScan.scan(home: root, quiet: true)
        XCTAssertEqual(rel(quiet.files), ["Downloads/Telegram Desktop/report.pdf", "Downloads/slack-thing.zip", "Downloads/sub/discord.png", "Desktop/wa.pdf"])
        XCTAssertEqual(rel(MessagingScan.scan(home: root, apps: [.slack]).files), ["Downloads/slack-thing.zip"])
        XCTAssertTrue(MessagingScan.scan(home: root.appendingPathComponent("nowhere")).files.isEmpty)
    }
    func testExpandAndBlockedFolders() throws {
        try dir("Library/Group Containers/X.ru.keepcoder.Telegram/stable/account-1/postbox/media"); try dir("Library/Group Containers/X.ru.keepcoder.Telegram/appstore/account-2/postbox/media"); try dir("Library/Group Containers/X.ru.keepcoder.Telegram/stable/notaccount/postbox/media")
        XCTAssertEqual(MessagingScan.expand("Library/Group Containers/*.ru.keepcoder.Telegram/*/account-*/postbox/media", home: root).count, 2)
        try dir("Library/Messages/Attachments"); let m = root.appendingPathComponent("Library/Messages/Attachments")
        XCTAssertEqual(chmod(m.path, 0), 0); defer { chmod(m.path, 0o755) }
        let f = MessagingScan.scan(home: root, apps: [.messages]).folders
        XCTAssertEqual(f.count, 1); XCTAssertTrue(f[0].blocked, "explained, not silently empty")
    }
    func testQuarantineAndKinds() {
        XCTAssertEqual(MessagingScan.quarantine("0083;6add957e;WhatsApp;ABC")?.agent, "WhatsApp")
        XCTAssertEqual(MessagingScan.quarantine("0083;6add957e;WhatsApp;")?.date, Date(timeIntervalSince1970: 0x6add957e))
        XCTAssertNil(MessagingScan.quarantine("0083;6add957e;;")); XCTAssertNil(MessagingScan.quarantine("junk"))
        XCTAssertEqual(MessagingApp.forAgent("Discord PTB"), .discord); XCTAssertNil(MessagingApp.forAgent("Opera"))
        XCTAssertEqual(FileKind.of(extension: "HEIC"), .image); XCTAssertEqual(FileKind.of(extension: "xyz"), .other); XCTAssertNil(FileKind.of(extension: ""))
        XCTAssertEqual(FileKind.sniff(Data("%PDF-1.7".utf8)), .document); XCTAssertEqual(FileKind.sniff(Data([0, 0, 0, 0x18] + Array("ftypmp42".utf8))), .video); XCTAssertEqual(FileKind.sniff(Data([0, 0, 0, 0x18] + Array("ftypheic".utf8))), .image)
        XCTAssertEqual(FileKind.sniff(Data("OggS....".utf8)), .audio); XCTAssertEqual(FileKind.sniff(Data([0x50, 0x4B, 3, 4])), .archive); XCTAssertEqual(FileKind.sniff(Data()), .other)
        XCTAssertEqual(FileKind.sniff(Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBP".utf8)), .image)
    }
    func testRetentionFilter() {
        let now = Date()
        func f(_ n: String, _ a: MessagingApp, _ k: FileKind, _ days: Double, _ size: Int64 = 10) -> MessagingFile { MessagingFile(url: URL(fileURLWithPath: "/x/\(n)"), app: a, kind: k, size: size, date: now - days * day, note: "") }
        let all = [f("a", .whatsapp, .image, 40), f("b", .whatsapp, .video, 5, 99), f("c", .telegram, .image, 30), f("d", .slack, .archive, 29.9), f("e", .wechat, .document, 400)]
        var r = MessagingFilter(); r.olderThanDays = 30
        XCTAssertEqual(r.apply(all, now: now).map(\.url.lastPathComponent), ["a", "c", "e"], "exactly 30 days counts")
        r.apps = [.whatsapp, .wechat]; XCTAssertEqual(r.apply(all, now: now).map(\.url.lastPathComponent), ["a", "e"])
        r.kinds = [.document]; XCTAssertEqual(r.apply(all, now: now).map(\.url.lastPathComponent), ["e"])
        var big = MessagingFilter(); big.minBytes = 50; XCTAssertEqual(big.apply(all, now: now).map(\.url.lastPathComponent), ["b"])
        XCTAssertEqual(MessagingFilter().apply(all, now: now).count, 5)
        let t = MessagingFilter.totals(all); XCTAssertEqual(t[.whatsapp]?.count, 2); XCTAssertEqual(t[.whatsapp]?.bytes, 109); XCTAssertNil(t[.signal])
        XCTAssertTrue(MessagingSchedule.daily.due(last: now - 86_401, now: now)); XCTAssertFalse(MessagingSchedule.weekly.due(last: now - 86_401, now: now)); XCTAssertFalse(MessagingSchedule.off.due(last: .distantPast, now: now))
    }
    func testOrganisePlanNeverOverwrites() throws {
        try file("Dest/WhatsApp/photo.jpg")
        let fs = [MessagingFile(url: URL(fileURLWithPath: "/a/photo.jpg"), app: .whatsapp, kind: .image, size: 1, date: Date(), note: ""), MessagingFile(url: URL(fileURLWithPath: "/b/photo.jpg"), app: .whatsapp, kind: .image, size: 1, date: Date(), note: ""), MessagingFile(url: URL(fileURLWithPath: "/c/x.pdf"), app: .slack, kind: .document, size: 1, date: Date(), note: "")]
        let p = MessagingOrganiser.plan(fs, into: root.appendingPathComponent("Dest")).map { $0.to.components(separatedBy: "/Dest/").last! }
        XCTAssertEqual(p, ["WhatsApp/photo 2.jpg", "WhatsApp/photo 3.jpg", "Slack/x.pdf"])
        XCTAssertNotNil(MessagingOrganiser.refusal(root.appendingPathComponent("Library/Group Containers/x"), home: root))
        XCTAssertNotNil(MessagingOrganiser.refusal(root.appendingPathComponent(".Trash"), home: root))
        XCTAssertNil(MessagingOrganiser.refusal(root.appendingPathComponent("Documents/Chat files"), home: root))
    }
    @MainActor func testFeatureScanFilterAndRetentionSelection() async throws {
        try fixture()
        let f = MessagingDownloads(); f.home = root; f.filter = MessagingFilter(); f.retentionDays = 30
        let r = FeatureRegistry(); r.register([f]); r.activate(f); XCTAssertTrue(f.isRunning)
        f.scan(); for _ in 0..<200 where f.scanning { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(f.scanning); XCTAssertEqual(f.files.count, 9); XCTAssertEqual(f.review.items.count, 9); XCTAssertTrue(f.review.selected.isEmpty, "nothing preselected")
        f.selectRetention(); XCTAssertEqual(Set(f.review.selectedItems.map(\.url.lastPathComponent)), ["photo.jpg", "9876543210", "contract.docx", "slack-thing.zip"])
        var x = f.filter; x.kinds = [.image]; f.filter = x; f.applyFilter(); XCTAssertEqual(Set(f.review.items.map(\.url.lastPathComponent)), ["photo.jpg", "9876543210", "discord.png"])
        await f.review.trashNow("t"); XCTAssertTrue(exists("Downloads/sub/discord.png"), "confirm is refused under test: nothing moves")
        XCTAssertEqual(f.review.items.first { $0.url.lastPathComponent == "9876543210" }?.owner, "telegram")
        r.deactivate(f); XCTAssertTrue(f.files.isEmpty)
    }
}

final class HomebrewTests: XCTestCase {
    let infoFixture = #"""
    {"formulae":[{"name":"wget","full_name":"wget","tap":"homebrew/core","desc":"Internet file retriever","homepage":"https://www.gnu.org/software/wget/","versions":{"stable":"1.25.0","head":"HEAD","bottle":true},"installed":[{"version":"1.25.0","installed_on_request":true}],"outdated":true,"deprecated":false,"disabled":false,"pinned":false},
                 {"name":"wget2","full_name":"wget2","desc":"Successor of GNU Wget","homepage":"https://gitlab.com/gnuwget/wget2","versions":{"stable":"2.2.0"},"installed":[],"outdated":false,"deprecated":false,"disabled":false},
                 {"name":"foo","full_name":"someone/tap/foo","desc":"Tapped","homepage":"http://insecure","versions":{"stable":"1"},"installed":[],"disabled":true}],
     "casks":[{"token":"firefox","full_token":"firefox","name":["Mozilla Firefox"],"desc":"Web browser","homepage":"https://www.mozilla.org/firefox/","version":"162.0.1","installed":null,"outdated":false,"deprecated":false,"disabled":false},
              {"token":"wget","full_token":"wget","name":["Fake wget app"],"desc":"","homepage":"","version":"1","installed":"1","outdated":false}]}
    """#
    func testSearchOutputParsing() {
        XCTAssertEqual(Brew.names("==> Formulae\nwget\nwget2 ✔\nwgetpaste\n\n==> Casks\nfirefox@esr\nsomeone/tap/foo\nIf you meant \"wget\" specifically:\nError: No formulae or casks found for \"x\".\nwget\n-rf\n"), ["wget", "wget2", "wgetpaste", "firefox@esr", "someone/tap/foo"])
        XCTAssertTrue(Brew.names("Error: No formulae or casks found for \"zzz\".\n").isEmpty)
        for bad in ["-rf", "--cask", "a b", "../x", "a/b/c/d", "", "a;b", "é"] { XCTAssertFalse(Brew.isName(bad), bad) }
        for good in ["wget", "openssl@3", "c++filt", "homebrew/cask/firefox", "gtk+3", "python3.12"] { XCTAssertTrue(Brew.isName(good), good) }
        XCTAssertNil(Brew.query("  ")); XCTAssertNil(Brew.query("--help")); XCTAssertNil(Brew.query("a\nb")); XCTAssertEqual(Brew.query(" /^wge/ "), "/^wge/")
    }
    func testInfoJSONParsing() throws {
        let p = try XCTUnwrap(Brew.packages(Data(infoFixture.utf8)))
        XCTAssertEqual(p.map(\.id), ["formula/wget", "formula/wget2", "formula/someone/tap/foo", "cask/firefox", "cask/wget"])
        XCTAssertEqual(p[0].installed, "1.25.0"); XCTAssertTrue(p[0].outdated); XCTAssertEqual(p[0].version, "1.25.0"); XCTAssertNil(p[1].installed); XCTAssertTrue(p[2].disabled); XCTAssertEqual(p[2].title, "foo")
        XCTAssertEqual(p[3].title, "Mozilla Firefox"); XCTAssertNil(p[3].installed); XCTAssertEqual(p[3].version, "162.0.1"); XCTAssertEqual(p[4].installed, "1")
        XCTAssertNil(Brew.packages(Data("Error: No available formula with the name \"x\".".utf8))); XCTAssertNil(Brew.packages(Data("[]".utf8))); XCTAssertEqual(Brew.packages(Data(#"{"formulae":[],"casks":[]}"#.utf8))?.count, 0)
        XCTAssertEqual(Brew.install(p[3]), ["install", "--cask", "firefox"]); XCTAssertEqual(Brew.uninstall(p[0]), ["uninstall", "--formula", "wget"])
    }
    func testMergeOrdersAndKeepsUndescribed() throws {
        let info = try XCTUnwrap(Brew.packages(Data(infoFixture.utf8)))
        let m = Brew.merge(formulae: ["wgetpaste", "wget2", "wget", "foo", "wget"], casks: ["firefox", "wget", "awget"], info: info, query: "WGET")
        XCTAssertEqual(m.map(\.id), ["formula/wget", "cask/wget", "formula/wget2", "formula/wgetpaste", "cask/awget", "cask/firefox", "formula/someone/tap/foo"])
        XCTAssertFalse(m.first { $0.name == "wgetpaste" }!.described); XCTAssertTrue(m[0].described)
        XCTAssertEqual(m.last?.name, "someone/tap/foo", "short name from a tap matches its info")
        XCTAssertTrue(Brew.merge(formulae: [], casks: [], info: info, query: "x").isEmpty)
    }
    func testStreamingHelpers() {
        XCTAssertEqual(Brew.lines("a\nb\r###  50%\r### 100%\nrest").lines, ["a", "b", "###  50%", "### 100%"]); XCTAssertEqual(Brew.lines("a\nrest").rest, "rest"); XCTAssertEqual(Brew.lines("\n\n").lines, [])
        let e = Array("é".utf8), euro = Array("€".utf8)
        XCTAssertEqual(Brew.utf8Boundary(Array("ab".utf8)), 2); XCTAssertEqual(Brew.utf8Boundary([65] + [e[0]]), 1); XCTAssertEqual(Brew.utf8Boundary([65] + e), 3); XCTAssertEqual(Brew.utf8Boundary(Array(euro.prefix(2))), 0); XCTAssertEqual(Brew.utf8Boundary([]), 0)
    }
    func testLiveProcessStreamsAndCancels() async {
        final class Lines: @unchecked Sendable { let l = NSLock(); var v: [String] = []; func add(_ s: String) { l.lock(); v.append(s); l.unlock() } }
        let out = Lines(), p = LiveProcess()
        let s = await p.run("/bin/sh", ["-c", "printf 'one\\ntwo\\r3'; printf 'é' >&2"]) { out.add($0) }
        XCTAssertEqual(s, 0); XCTAssertEqual(out.v.sorted(), ["3é", "one", "two"].sorted())
        let q = LiveProcess(); Task { try? await Task.sleep(for: .milliseconds(200)); q.cancel() }
        let start = Date(), r = await q.run("/bin/sleep", ["30"]) { _ in }
        XCTAssertNotEqual(r, 0); XCTAssertTrue(q.wasCancelled); XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        let bad = await LiveProcess().run("/nonexistent/brew", []) { _ in }; XCTAssertNil(bad)
    }
    @MainActor func testFeatureExplainsMissingBrewAndKeepsID() {
        let f = BrewUpdates(); XCTAssertEqual(f.id, "brew-updates"); XCTAssertEqual(f.info.title, "Homebrew"); XCTAssertTrue(Brew.missing.contains("/opt/homebrew/bin/brew") && Brew.missing.contains("/usr/local/bin/brew"))
        f.query = "-rf"; if Brew.path != nil { f.search(); XCTAssertEqual(f.message, "Type a name to search for."); XCTAssertFalse(f.searching) }
    }
}

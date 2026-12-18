import XCTest
import QoLCore
@testable import CareKit

final class OptionsD1Tests: XCTestCase {
    func testBatteriesHidden() {
        let r: [BatteryReading] = [.init(name: "This Mac", percent: 50, isMac: true), .init(name: "Magic Mouse", percent: 10), .init(name: "Buds (left)", percent: 30)]
        XCTAssertEqual(BatteryParser.visible(r, hidden: ["magic mouse"]).map(\.name), ["This Mac", "Buds (left)"])
        XCTAssertEqual(BatteryParser.visible(r, hidden: []).count, 3)
    }
    func testProcessList() {
        let rows = [ProcRow(pid: 1, ppid: 0, user: "root", cpu: 50, memory: 10, path: "/sbin/launchd"), ProcRow(pid: 20, ppid: 1, user: "me", cpu: 5, memory: 900, path: "/A/Zed"), ProcRow(pid: 30, ppid: 1, user: "me", cpu: 9, memory: 100, path: "/A/alpha")]
        XCTAssertEqual(ProcessList.shown(rows, search: "", sort: "CPU", limit: 150, mineOnly: false, me: "me").map(\.pid), [1, 30, 20], "default is today's order")
        XCTAssertEqual(ProcessList.shown(rows, search: "", sort: "CPU", limit: 150, mineOnly: true, me: "me").map(\.pid), [30, 20])
        XCTAssertEqual(ProcessList.shown(rows, search: "", sort: "Memory", limit: 1, mineOnly: false, me: "me").map(\.pid), [20])
        XCTAssertEqual(ProcessList.shown(rows, search: "", sort: "Name", limit: 9, mineOnly: false, me: "me").map(\.pid), [30, 1, 20])
        XCTAssertEqual(ProcessList.shown(rows, search: "20", sort: "CPU", limit: 9, mineOnly: false, me: "me").map(\.pid), [20])
    }
    func testPorts() {
        let tcp = Ports.parse("p7\ncnode\nLme\nn127.0.0.1:3000\nn*:8080\np9\ncrapportd\nLme\nn[::1]:49000\n")
        XCTAssertEqual(Ports.filter(tcp, hideLocal: false, ignored: [], sort: .port).map(\.port), [3000, 8080, 49000])
        XCTAssertEqual(Ports.filter(tcp, hideLocal: true, ignored: [], sort: .port).map(\.port), [8080])
        XCTAssertEqual(Ports.filter(tcp, hideLocal: false, ignored: ["RapportD"], sort: .pid).map(\.port), [3000, 8080])
        XCTAssertEqual(Ports.filter(tcp, hideLocal: false, ignored: [], sort: .name).first?.command, "node")
        let udp = Ports.parse("p5\ncmDNSResponder\nL_mdns\nn*:5353\nn192.168.1.2:5000->1.1.1.1:53\n", proto: "UDP")
        XCTAssertEqual(udp.map(\.port), [5353], "connected sockets are not waiting"); XCTAssertEqual(udp[0].proto, "UDP")
        XCTAssertNotEqual(udp[0].id, PortRow(pid: 5, command: "", user: "", address: "*", port: 5353).id, "TCP and UDP on the same port are two rows")
    }
    func testNetwork() {
        XCTAssertEqual(NetInfo.pingArgs("apple.com", count: 5), ["-c", "5", "-t", "15", "apple.com"])
        XCTAssertEqual(NetInfo.pingArgs("a", count: 0)[1], "1"); XCTAssertEqual(NetInfo.pingArgs("a", count: 500)[1], "50")
        XCTAssertEqual(NetInfo.speedArgs(.parallel), ["-c"]); XCTAssertEqual(NetInfo.speedArgs(.sequential), ["-c", "-s"])
        XCTAssertEqual(NetInfo.servers([" 9.9.9.9 ", "2620:fe::fe"]), ["9.9.9.9", "2620:fe::fe"]); XCTAssertNil(NetInfo.servers(["9.9.9.9", "dns.example"])); XCTAssertNil(NetInfo.servers([]))
        let a = [NetInfo.Address(interface: "en0", ip: "192.168.1.2"), NetInfo.Address(interface: "en0", ip: "2001:db8::1")]
        XCTAssertEqual(NetInfo.shown(a, ipv6: false).count, 1); XCTAssertEqual(NetInfo.shown(a, ipv6: true).count, 2)
        let s = NetInfo.Speed(down: 800, up: 80, responsiveness: nil, latency: nil)
        XCTAssertEqual(NetInfo.speedText(s, unit: .megabits), "Down 800 Mbit/s, up 80 Mbit/s"); XCTAssertEqual(NetInfo.speedText(s, unit: .megabytes), "Down 100 MB/s, up 10 MB/s")
    }
    func testBrewOffered() {
        let i = [BrewItem(name: "wget", installed: "1", current: "2", cask: false, pinned: false), BrewItem(name: "firefox", installed: "1", current: "2", cask: true, pinned: false), BrewItem(name: "node", installed: "1", current: "2", cask: false, pinned: false)]
        XCTAssertEqual(Brew.offered(i, ignored: [], kinds: .both).count, 3)
        XCTAssertEqual(Brew.offered(i, ignored: ["WGET"], kinds: .formulae).map(\.name), ["node"])
        XCTAssertEqual(Brew.offered(i, ignored: ["cask/firefox"], kinds: .casks).map(\.name), [])
        XCTAssertEqual(Brew.outdatedArgs(greedy: false), ["outdated", "--json=v2"]); XCTAssertEqual(Brew.outdatedArgs(greedy: true).last, "--greedy")
    }
    func testAppcastBetasAndIgnored() {
        let x = #"<rss xmlns:sparkle="s"><channel><item><sparkle:version>200</sparkle:version><sparkle:shortVersionString>2.0</sparkle:shortVersionString></item><item><sparkle:version>300</sparkle:version><sparkle:shortVersionString>3.0b1</sparkle:shortVersionString><sparkle:channel>beta</sparkle:channel></item></channel></rss>"#
        XCTAssertEqual(AppcastParser.newest(Data(x.utf8), system: "27.0")?.short, "2.0")
        XCTAssertEqual(AppcastParser.newest(Data(x.utf8), system: "27.0", betas: true)?.short, "3.0b1")
        let a = AppIdentity(name: "Foo", bundleID: "com.acme.Foo", path: "/Applications/Foo.app")
        XCTAssertTrue(AppUpdates.isIgnored(a, ["com.acme.foo"])); XCTAssertTrue(AppUpdates.isIgnored(a, ["/Applications/Foo.app"])); XCTAssertFalse(AppUpdates.isIgnored(a, ["com.acme"]))
    }
    @MainActor func testDefaultsMatchTodayAndReset() {
        let b = Batteries(), p = ProcessManager(), n = NetworkTools(), h = BrewUpdates(), u = AppUpdates(), o = PortManager()
        XCTAssertEqual(b.interval, 5); XCTAssertTrue(b.bluetooth); XCTAssertEqual(b.tileCount, 4); XCTAssertEqual(b.notice, .toast)
        XCTAssertEqual(p.sort, "CPU"); XCTAssertEqual(p.limit, 150); XCTAssertFalse(p.mineOnly); XCTAssertTrue(p.showPID)
        XCTAssertEqual(n.host, "apple.com"); XCTAssertEqual(n.pingCount, 5); XCTAssertEqual(n.speedMode, .parallel); XCTAssertTrue(n.ipv6)
        XCTAssertFalse(h.greedy); XCTAssertFalse(h.skipUpdate); XCTAssertEqual(h.kinds, .both); XCTAssertEqual(h.schedule, .off); XCTAssertEqual(h.searchLimit, 40)
        XCTAssertTrue(u.useFeeds); XCTAssertTrue(u.useBrewList); XCTAssertFalse(u.betas); XCTAssertEqual(u.schedule, .off)
        XCTAssertEqual(o.sort, .port); XCTAssertFalse(o.hideLocal); XCTAssertFalse(o.udp)
        n.pingCount = 9; o.ignored = ["x"]; n.resetSettings(); o.resetSettings()
        XCTAssertEqual(n.pingCount, 5); XCTAssertTrue(o.ignored.isEmpty)
    }
}

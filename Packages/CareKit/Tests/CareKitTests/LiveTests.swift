import XCTest
import SwiftUI
import QoLCore
@testable import CareKit

/// Read-only looks at the real machine. Run with CARE_LIVE=1.
final class LiveTests: XCTestCase {
    override func setUpWithError() throws { try XCTSkipUnless(ProcessInfo.processInfo.environment["CARE_LIVE"] == "1") }
    func testSensors() async throws {
        let smc = try XCTUnwrap(SMC()); let m = TemperatureMap(keys: smc.keys()); print("LIVE fans", smc.fans(), "cpu", TemperatureMap.average(m.cpu, smc.value) as Any, "gpu", TemperatureMap.average(m.gpu, smc.value) as Any, "watts", smc.value("PSTR") as Any)
        let s = StatsSampler(); let t = Date(); _ = await s.sample(); print("LIVE first sample took", Date().timeIntervalSince(t)); try await Task.sleep(for: .seconds(2)); let u = Date(); let r = await s.sample(); print("LIVE sample took", Date().timeIntervalSince(u), r)
        XCTAssertEqual(r.cores.count, ProcessInfo.processInfo.processorCount); XCTAssertTrue((0...1).contains(r.cpu)); XCTAssertNotNil(r.gpu); XCTAssertGreaterThan(r.memory.used, 1_000_000_000)
    }
    func testBatteriesAndNetwork() { let b = BatteryParser.read(); print("LIVE batteries", b.map { "\($0.percent)% h\($0.health ?? -1) c\($0.cycles ?? -1) t\($0.temperature ?? -1)" }); XCTAssertTrue(b.contains(where: \.isMac)); print("LIVE primary", NetInfo.primaryInterface() as Any, NetInfo.parseServices(Shell.runSync("/usr/sbin/networksetup", ["-listnetworkserviceorder"]).stdout).count, "addresses", NetInfo.addresses().count) }
    /// Read-only: brew search and brew info only; nothing is installed. The messaging scan only lists.
    func testBrewSearchAndMessagingScan() async throws {
        if let b = Brew.path {
            let f = await Shell.run(b, ["search", "--formula", "wget"]), c = await Shell.run(b, ["search", "--cask", "firefox"])
            let fn = Brew.names(f.stdout), cn = Brew.names(c.stdout); XCTAssertTrue(fn.contains("wget")); XCTAssertTrue(cn.contains("firefox"))
            let fi = await Shell.run(b, ["info", "--json=v2", "--formula"] + fn), ci = await Shell.run(b, ["info", "--json=v2", "--cask"] + cn)
            let m = Brew.merge(formulae: fn, casks: cn, info: (Brew.packages(Data(fi.stdout.utf8)) ?? []) + (Brew.packages(Data(ci.stdout.utf8)) ?? []), query: "wget")
            print("LIVE brew", m.map { "\($0.id) \($0.version) inst=\($0.installed ?? "-") described=\($0.described)" }); XCTAssertEqual(m.first?.id, "formula/wget"); XCTAssertTrue(m.allSatisfy(\.described))
        }
        let r = MessagingScan.scan(home: FileManager.default.homeDirectoryForCurrentUser, quiet: true)
        print("LIVE messaging", MessagingFilter.totals(r.files).map { "\($0.key.title) \($0.value.count) \($0.value.bytes.fileSize)" }, "folders", r.folders.map { "\($0.app.title) blocked=\($0.blocked)" })
    }
    func testProcessesPortsStartup() {
        let p = Procs.list(); XCTAssertGreaterThan(p.count, 100); print("LIVE top", Procs.byApp(p).sorted { $0.memory > $1.memory }.prefix(5).map { "\($0.name) \($0.memory.fileSize)" }); print("LIVE ports", Ports.parse(Shell.runSync("/usr/sbin/lsof", Ports.args).stdout).map(\.port))
        let lc = "/bin/launchctl", u = StartupScan.parseOverrides(Shell.runSync(lc, ["print-disabled", "gui/\(getuid())"]).stdout), s = StartupScan.parseOverrides(Shell.runSync(lc, ["print-disabled", "system"]).stdout)
        for i in StartupScan.scan(StartupScan.roots(), userOverrides: u, systemOverrides: s, running: StartupScan.parseRunning(Shell.runSync(lc, ["list"]).stdout), procs: p) { print("LIVE startup", i.name, i.label, i.kind, i.enabled, i.pid as Any, i.developer, i.starts, i.impact.text) }
        print("LIVE gatekeeper", GatekeeperStatus.parse(Shell.runSync("/usr/sbin/spctl", ["--status"]).stdout), "spotlight", SpotlightStatus.parse(Shell.runSync("/usr/bin/mdutil", ["-as"]).stdout), "disk", DiskScan.freeSpace() as Any)
    }
    func testCleanerScan() {
        let t = Date(), r = CleanerScanner(running: .current()).scan(Set(CleanerRules.categories)); print("LIVE cleaner took", Date().timeIntervalSince(t)); var g: [String: (Int, Int64, Int64)] = [:]; for i in r.items { let o = g[i.group] ?? (0, 0, 0); g[i.group] = (o.0 + 1, o.1 + i.size, o.2 + (i.preselected ? i.size : 0)) }
        for (k, v) in g { print("LIVE", k, v.0, v.1.fileSize, "ticked", v.2.fileSize) }; r.notes.forEach { print("LIVE note", $0) }; for i in r.items where i.preselected { print("LIVE ticked", i.group, i.url.lastPathComponent, i.size.fileSize); XCTAssertNil(SafeFiles.refusal(for: i.url)) }
    }
    func testUninstallScan() throws {
        for n in ["Discord", "Google Chrome", "IntelliJ IDEA", "Raycast"] { guard let a = AppInventory.full(URL(fileURLWithPath: "/Applications/\(n).app")) else { continue }; let t = Date(), r = AppUninstaller.find(a, includeApp: true); print("LIVE app", n, a.bundleID, a.teamID as Any, a.groups, a.helpers.count, "took", Date().timeIntervalSince(t)); for i in r.items { print("LIVE  ", i.preselected ? "[x]" : "[ ]", (i.url.path as NSString).abbreviatingWithTildeInPath, i.size.fileSize, i.why) } }
        let f = ModelAssets.scan(), t = ModelAssets.total(f); print("LIVE models", t.known.fileSize, "hidden", t.hidden)
    }
}

/// Renders the main views to PNG. Run with CARE_SNAP=<folder>.
@MainActor final class SnapshotTests: XCTestCase {
    private func snap<V: View>(_ name: String, _ size: CGSize = CGSize(width: 680, height: 900), @ViewBuilder _ v: () -> V) throws {
        let dir = try XCTUnwrap(ProcessInfo.processInfo.environment["CARE_SNAP"])
        for dark in [false, true] {
            let h = NSHostingView(rootView: VStack(alignment: .leading, spacing: 16) { v(); Spacer(minLength: 0) }.padding(20).frame(width: size.width, height: size.height, alignment: .topLeading).background(Color(nsColor: .windowBackgroundColor)))
            let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false); w.isReleasedWhenClosed = false // never ordered in: stays invisible
            w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); w.contentView = h; h.frame = CGRect(origin: .zero, size: size); h.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let r = try XCTUnwrap(h.bitmapImageRepForCachingDisplay(in: h.bounds)); h.cacheDisplay(in: h.bounds, to: r); try XCTUnwrap(r.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }
    func testRender() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CARE_SNAP"] != nil)
        let r = FeatureRegistry(); r.register(CareKit.features()); for f in r.features where !["brew-updates"].contains(f.id) { r.activate(f) }
        func f<T: Feature>(_: T.Type) -> T { r.feature(T.self)! }
        func item(_ p: String, _ g: String, _ s: Int64, _ t: Bool, _ w: String? = nil) -> CareItem { CareItem(url: URL(fileURLWithPath: NSHomeDirectory() + "/" + p), group: g, why: "Cache of an app that is not running. The app rebuilds it.", size: s, modified: Date(), preselected: t, warning: w) }
        let list = [item("Library/Caches/com.example.alpha", "App caches", 812_000_000, true), item("Library/Caches/com.example.beta-with-a-very-long-name-that-must-truncate", "App caches", 92_000_000, true), item("Library/Developer/Xcode/Archives/2026-01-02", "Xcode and simulators", 4_200_000_000, false, "Cannot be rebuilt. Needed to read crash reports of, or re-export, apps you shipped.")]
        f(SystemCleaner.self).review.show(list, notes: ["Skipped ~/Library/Caches/Google/Chrome: com.google.Chrome is running."]); try snap("cleaner") { f(SystemCleaner.self).settingsView }
        let u = f(AppUninstaller.self); u.target = AppIdentity(name: "Example", bundleID: "com.example.app", path: "/Applications/Safari.app", version: "1.2"); u.review.show(list); try snap("uninstaller") { u.settingsView }
        u.target = nil; u.apps = [InstalledApp(app: .init(name: "Example", bundleID: "c.e.e", path: "/System/Applications/Chess.app"), size: 12_000_000, lastUsed: Date())]; try snap("uninstaller-list") { u.settingsView }
        let m = f(DiskMap.self); let d = FileManager.default.temporaryDirectory.appendingPathComponent("snap-\(UUID().uuidString)"); defer { try? FileManager.default.removeItem(at: d) }
        for (i, n) in ["Movies", "Photos", "Code", "Music", "Other"].enumerated() { let e = d.appendingPathComponent(n); try FileManager.default.createDirectory(at: e, withIntermediateDirectories: true); try Data(repeating: 1, count: 3_000_000 / (i + 1)).write(to: e.appendingPathComponent("x")) }; m.trail = [DiskNode.scan(d)!.node]; try snap("diskmap", CGSize(width: 780, height: 560)) { m.settingsView }
        let s = f(SystemStats.self); for i in 0..<70 { var q = StatsSample(); q.cpu = 0.3 + 0.25 * sin(Double(i) / 5); q.gpu = 0.2; q.cores = (0..<10).map { .init(performance: $0 > 3, load: Double($0) / 10) }; q.memory = .read(); q.down = Double(i) * 40_000; q.up = 9000; q.read = 2_000_000; q.cpuTemp = 54; q.watts = 14.9; q.fans = [.init(id: 0, rpm: 2311, min: 2317, max: 6800, manual: false)]; s.add(q) }
        try snap("stats") { s.settingsView }; try snap("stats-page", CGSize(width: 660, height: 260)) { StatsPage(f: s, large: false) }; try snap("stats-tile", CGSize(width: 190, height: 160)) { StatsTile(f: s) }
        f(Batteries.self).show([.init(name: "This Mac", percent: 88, charging: true, isMac: true, cycles: 379, health: 93, temperature: 31), .init(name: "Mouse", percent: 12)]); try snap("batteries") { f(Batteries.self).settingsView }
        let g = f(Gatekeeper.self); g.step = 1; try snap("gatekeeper") { g.settingsView }; try snap("smooth", CGSize(width: 680, height: 1300)) { f(SmoothMacOS.self).settingsView }
        for (n, x) in [("startup", f(StartupManager.self) as Feature), ("swap", f(SwapCleaner.self)), ("apple-intelligence", f(AppleIntelligence.self)), ("tidy", f(AutoTidy.self)), ("network", f(NetworkTools.self)), ("duplicates", f(DuplicateFinder.self)), ("finder", f(FinderServices.self)), ("dmg", f(DmgCleaner.self))] { try snap(n) { x.settingsView } }
        f(FinderServices.self).files = ["IMG_1.jpg", "IMG_2.jpg"].map { URL(fileURLWithPath: "/tmp/" + $0) }; f(FinderServices.self).rule = RenameRule(find: "IMG", replace: "Trip"); try snap("rename", CGSize(width: 680, height: 560)) { RenameView(f: f(FinderServices.self)) }
        r.stopAll()
    }
}

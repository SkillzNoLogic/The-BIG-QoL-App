import XCTest
import SwiftUI
import QoLCore
@testable import CareKit

/// CARE_GLASS=<folder> swift test --filter GlassRenderTests   draws the restyled views offscreen, as a CareWindow shows them.
/// Features are never started: nothing is scanned, measured or changed; every reading shown is made up for the picture.
@MainActor final class GlassRenderTests: XCTestCase {
    private var out: URL!
    private func shot<V: View>(_ name: String, _ size: CGSize, @ViewBuilder _ v: () -> V) throws {
        for dark in [false, true] {
            let page = VStack(alignment: .leading, spacing: 16) { v(); Spacer(minLength: 0) }.padding(20).careControls()
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .background { AmbientBackground() }
                .environment(\.colorScheme, dark ? .dark : .light)
            let h = NSHostingView(rootView: page)
            let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false // never ordered in
            w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); w.contentView = h; h.frame = CGRect(origin: .zero, size: size); h.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let r = try XCTUnwrap(h.bitmapImageRepForCachingDisplay(in: h.bounds)); w.appearance!.performAsCurrentDrawingAppearance { h.cacheDisplay(in: h.bounds, to: r) }
            try XCTUnwrap(r.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }
    func testRenderGlass() throws {
        guard let p = ProcessInfo.processInfo.environment["CARE_GLASS"] else { throw XCTSkip("CARE_GLASS is not set") }
        out = URL(fileURLWithPath: p); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // Offscreen snapshots cannot capture real Liquid Glass: draw the macOS 15 fallback.
        let wasFallback = GlassStyle.forceFallback; GlassStyle.forceFallback = true; defer { GlassStyle.forceFallback = wasFallback }
        func item(_ p: String, _ g: String, _ s: Int64, _ t: Bool, _ w: String? = nil) -> CareItem {
            CareItem(url: URL(fileURLWithPath: "/Users/example/" + p), group: g, why: "Cache of an app that is not running. The app rebuilds it.", size: s, modified: Date(timeIntervalSince1970: 1_790_000_000), preselected: t, warning: w)
        }
        let list = [item("Library/Caches/com.example.alpha", "App caches", 812_000_000, true), item("Library/Caches/com.example.beta-with-a-long-name.db", "App caches", 92_000_000, true),
                    item("Library/Logs/Example/run.log", "Logs", 31_000_000, true),
                    item("Library/Developer/Xcode/Archives/2026-01-02", "Xcode and simulators", 4_200_000_000, false, "Cannot be rebuilt. Needed to read crash reports of apps you shipped.")]

        let c = SystemCleaner(); c.review.show(list, notes: ["Skipped ~/Library/Caches/Google/Chrome: com.google.Chrome is running."])
        try shot("cleaner", CGSize(width: 700, height: 1000)) { CleanerView(f: c) }

        let u = AppUninstaller(); u.target = AppIdentity(name: "Example", bundleID: "com.example.app", path: "/System/Applications/Chess.app", version: "1.2")
        u.review.show([item("Applications/Example.app", "App", 120_000_000, true), item("Library/Application Support/Example", "Application Support", 40_000_000, true), item("Library/Preferences/com.example.app.plist", "Preferences", 4_000, true)])
        try shot("uninstaller", CGSize(width: 700, height: 640)) { UninstallerView(f: u) }
        u.target = nil; u.apps = [InstalledApp(app: .init(name: "Chess", bundleID: "com.apple.Chess", path: "/System/Applications/Chess.app"), size: 12_000_000, lastUsed: Date()),
                                  InstalledApp(app: .init(name: "Calculator", bundleID: "com.apple.calculator", path: "/System/Applications/Calculator.app"), size: 6_000_000, lastUsed: nil)]
        try shot("uninstaller-list", CGSize(width: 700, height: 600)) { UninstallerView(f: u) }

        let m = DiskMap(); let d = FileManager.default.temporaryDirectory.appendingPathComponent("glass-\(UUID().uuidString)"); defer { try? FileManager.default.removeItem(at: d) }
        for (i, n) in ["Movies", "Photos", "Code", "Music", "Documents", "Other"].enumerated() { let e = d.appendingPathComponent(n); try FileManager.default.createDirectory(at: e, withIntermediateDirectories: true); try Data(repeating: 1, count: 3_000_000 / (i + 1)).write(to: e.appendingPathComponent("x")) }
        m.trail = [DiskNode.scan(d)!.node]; m.height = 320
        try shot("diskmap", CGSize(width: 800, height: 620)) { DiskMapView(f: m) }

        let s = SystemStats()
        for i in 0..<70 { var q = StatsSample(); q.cpu = 0.3 + 0.25 * sin(Double(i) / 5); q.gpu = 0.2 + 0.1 * cos(Double(i) / 7); q.cores = (0..<10).map { .init(performance: $0 > 3, load: 0.15 + Double($0) / 14) }; q.memory.total = 16_000_000_000; q.memory.app = 6_000_000_000 + Int64(i) * 20_000_000; q.memory.wired = 2_000_000_000; q.memory.compressed = 1_000_000_000; q.memory.swapUsed = 400_000_000; q.down = Double(i % 20) * 60_000; q.up = 9000; q.read = 2_000_000 + Double(i % 9) * 300_000; q.cpuTemp = 54; q.watts = 9 + 5 * sin(Double(i) / 6); s.add(q) }
        try shot("stats", CGSize(width: 700, height: 560)) { SettingsGroup("Now") { StatsPage(f: s, large: true) } }
        try shot("stats-notch", CGSize(width: 660, height: 260)) { StatsPage(f: s, large: false) }
        try shot("stats-tile", CGSize(width: 220, height: 150)) { StatsTile(f: s) }
        let bars = try XCTUnwrap(SystemStats.barImage([("C", 0.42), ("M", 0.8), ("G", 0.05)])); try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(bars.tiffRepresentation))?.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent("menubar-bars.png"))

        let fan = FanMonitor()
        try shot("fan-curve", CGSize(width: 700, height: 300)) { SettingsGroup("Curve") { CurveChart(points: FanCurve.defaults, now: 63, range: 1200...6800).frame(height: 170).padding(12).glassCard(radius: GlassStyle.control + 2) } }
        try shot("fan-control", CGSize(width: 700, height: 900)) { FanControlView(f: fan) }

        let b = Batteries(); b.show([.init(name: "This Mac", percent: 88, charging: true, isMac: true, cycles: 379, health: 93, temperature: 31), .init(name: "Magic Mouse", percent: 12), .init(name: "Magic Keyboard", percent: 64)])
        try shot("batteries", CGSize(width: 700, height: 420)) { BatteryView(f: b) }

        try shot("startup", CGSize(width: 700, height: 500)) { StartupView(f: StartupManager()) }
        try shot("swap", CGSize(width: 700, height: 420)) { SwapView(f: SwapCleaner()) }
        try shot("homebrew", CGSize(width: 700, height: 520)) { BrewView(f: BrewUpdates()) }
        try shot("network", CGSize(width: 700, height: 420)) { NetworkView(f: NetworkTools()) }
        try shot("large-files", CGSize(width: 700, height: 760)) { LargeFilesView(f: LargeFiles()) }
        try shot("messaging", CGSize(width: 720, height: 760)) { MessagingView(f: MessagingDownloads()) }
        try shot("duplicates", CGSize(width: 700, height: 700)) { DuplicatesView(f: DuplicateFinder()) }
        try shot("tidy", CGSize(width: 700, height: 900)) { TidyView(f: AutoTidy()) }
        try shot("trash-reminder", CGSize(width: 700, height: 600)) { TrashReminderView(f: TrashReminder()) }
        try shot("junk", CGSize(width: 700, height: 700)) { JunkView(f: JunkFiles()) }
        try shot("dmg", CGSize(width: 700, height: 900)) { DmgView(f: DmgCleaner()) }
        try shot("apple-intelligence", CGSize(width: 700, height: 760)) { AppleIntelligenceView(f: AppleIntelligence()) }
        try shot("updates", CGSize(width: 700, height: 500)) { AppUpdatesView(f: AppUpdates()) }
        try shot("quit-apps", CGSize(width: 700, height: 600)) { QuitAppsView(f: QuitApps()) }
        try shot("smooth", CGSize(width: 700, height: 600)) { SmoothView(f: SmoothMacOS()) }
    }
}

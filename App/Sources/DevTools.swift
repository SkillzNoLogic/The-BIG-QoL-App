import AppKit
import SwiftUI
import ScreenCaptureKit
import QoLCore

/// Command line modes used by CI and for docs. They use an isolated settings suite and never start a feature.
@MainActor enum DevTools {
    static func listFeatures() {
        for c in FeatureCategory.allCases {
            let fs = FeatureRegistry.shared.features.filter { $0.info.category == c }
            guard !fs.isEmpty else { continue }
            print("\n### \(c.rawValue)\n\n| Feature | What it does | Status |\n|---|---|---|")
            for f in fs { print("| **\(f.info.title)** | \(f.info.summary.replacingOccurrences(of: "|", with: "\\|")) | \(f.info.maturity.rawValue) |") }
        }
        print("\nTotal: \(FeatureRegistry.shared.features.count)")
    }

    /// Every command with its feature, for scripting `qol://run/<id>` and for testers.
    static func listCommands() {
        for f in FeatureRegistry.shared.features {
            print("\(f.id)\t-\t\(f.info.title)")
            for c in f.commands { print("\(f.id)\t\(c.id)\t\(c.title)\(c.isDestructive ? "\t[destructive]" : "")") }
        }
    }

    /// Builds every settings page, widget and command list, and checks the metadata.
    static func selfTest() -> Int32 {
        let fs = FeatureRegistry.shared.features
        var problems: [String] = []
        var commands: [String: String] = [:], widgets: [String: String] = [:], keys: [Hotkey: String] = [:]
        for f in fs {
            if f.info.title.isEmpty || f.info.summary.isEmpty { problems.append("\(f.id): missing title or summary") }
            if NSImage(systemSymbolName: f.info.icon, accessibilityDescription: nil) == nil { problems.append("\(f.id): no symbol \(f.info.icon)") }
            for c in f.commands {
                if let o = commands.updateValue(f.id, forKey: c.id) { problems.append("command \(c.id) in \(o) and \(f.id)") }
                if NSImage(systemSymbolName: c.icon, accessibilityDescription: nil) == nil { problems.append("\(c.id): no symbol \(c.icon)") }
                if let k = c.defaultHotkey, let o = keys.updateValue(c.id, forKey: k) { problems.append("hotkey \(k.display) in \(o) and \(c.id)") }
            }
            for w in f.notchWidgets {
                if let o = widgets.updateValue(f.id, forKey: w.id) { problems.append("widget \(w.id) in \(o) and \(f.id)") }
                if NSImage(systemSymbolName: w.icon, accessibilityDescription: nil) == nil { problems.append("\(w.id): no symbol \(w.icon)") }
            }
            if let v = f.settingsView {
                let h = NSHostingView(rootView: v.frame(width: 700)); h.layoutSubtreeIfNeeded()
                if h.fittingSize.height < 1 { problems.append("\(f.id): empty settings view") }
            }
        }
        print("\(fs.count) features, \(commands.count) commands, \(widgets.count) widgets, \(problems.count) problems")
        problems.forEach { print("  ✗ \($0)") }
        return problems.isEmpty ? 0 : 1
    }

    /// Real windows (so Liquid Glass is composited by the window server), kept behind the desktop icons and captured one by one.
    static func windowSnapshot(to dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Settings.defaults.set(true, forKey: "app.onboarded")
        for id in ["window-snap", "screenshot-tool", "calendar-widget", "trash-reminder", "notch", "launcher"] { Settings.defaults.set(true, forKey: "feature.\(id).enabled") }
        let views: [(String, AnyView, CGSize)] = [
            ("window-home", AnyView(RootView()), CGSize(width: 1100, height: 760)),
            ("window-feature", AnyView(FeaturePage(feature: FeatureRegistry.shared.feature("window-snap")!) {}.background { AmbientBackground(colors: [.indigo, .blue, .purple, .teal]) }), CGSize(width: 820, height: 900)),
            ("window-list", AnyView(FeatureList(title: "", features: FeatureRegistry.shared.features.filter { $0.info.category == .windows }) { _ in }.background { AmbientBackground(colors: [.indigo, .blue, .purple, .teal]) }), CGSize(width: 820, height: 760)),
            ("window-setup", AnyView(PermissionSetupView {}), CGSize(width: 820, height: 560)),
        ] + SetupFlow.Step.allCases.filter { $0 != .permissions }.map { st in
            ("setup-\(st.rawValue)", AnyView(SetupFlow(done: {}, start: st)), CGSize(width: 900, height: 640))
        }
        for (name, view, size) in views {
            for dark in [false, true] {
                let w = NSWindow(contentRect: CGRect(x: 40, y: 40, width: size.width, height: size.height), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
                w.titlebarAppearsTransparent = true; w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) - 1)
                w.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
                w.orderBack(nil)
                try? await Task.sleep(for: .seconds(1.5))
                if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                   let sw = content.windows.first(where: { $0.windowID == CGWindowID(w.windowNumber) }) {
                    let cfg = SCStreamConfiguration(); cfg.width = Int(size.width * 2); cfg.height = Int(size.height * 2); cfg.showsCursor = false
                    if let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sw), configuration: cfg) {
                        let rep = NSBitmapImageRep(cgImage: img)
                        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
                    }
                }
                w.orderOut(nil)
            }
        }
    }

    static func snapshot(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for dark in [false, true] {
            let s = dark ? "dark" : "light"
            Settings.defaults.set(false, forKey: "app.onboarded")
            png(RootView(), CGSize(width: 980, height: 660), dark, dir.appendingPathComponent("onboarding-\(s).png"))
            Settings.defaults.set(true, forKey: "app.onboarded")
            // The walkthrough with a few permission-needing features on (isolated settings, nothing starts).
            for id in ["window-snap", "screenshot-tool", "calendar-widget", "trash-reminder"] { Settings.defaults.set(true, forKey: "feature.\(id).enabled") }
            png(PermissionSetupView {}, CGSize(width: 780, height: 540), dark, dir.appendingPathComponent("permission-setup-\(s).png"))
            let pages: [(String, AnyView)] = [
                ("home", AnyView(HomeView())), ("permissions", AnyView(PermissionsView())), ("general", AnyView(GeneralView())),
            ] + FeatureCategory.allCases.map { c in
                (c.rawValue, AnyView(FeatureList(title: "", features: FeatureRegistry.shared.features.filter { $0.info.category == c }) { _ in }))
            } + (dark ? [] : FeatureRegistry.shared.features.map { f in ("feature-\(f.id)", AnyView(FeaturePage(feature: f) {})) })
            for (n, v) in pages { png(v, CGSize(width: 780, height: 900), dark, dir.appendingPathComponent("\(n)-\(s).png")) }
        }
    }
    private static func png<V: View>(_ v: V, _ size: CGSize, _ dark: Bool, _ url: URL) {
        let w = NSWindow(contentRect: CGRect(origin: .init(x: -9000, y: -9000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let h = NSHostingView(rootView: v.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        w.contentView = h; h.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        guard let r = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return }
        h.cacheDisplay(in: h.bounds, to: r)
        try? r.representation(using: .png, properties: [:])?.write(to: url)
    }
}

import AppKit
import SwiftUI
import QoLCore

struct SavedWindow: Codable, Equatable {
    var bundleID: String, title: String
    var display: String       // display UUID
    var unit: CGRect          // position relative to the display's usable area, 0...1
}

struct SavedLayout: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var displays: [String]    // sorted UUIDs: the display set it was made with
    var windows: [SavedWindow]
    var launch = true
    var automatic = true
    var bundleIDs: [String] { var s = Set<String>(); return windows.map(\.bundleID).filter { s.insert($0).inserted } }
}

enum LayoutMatch {
    struct Candidate: Equatable { var id: CGWindowID, bundleID: String, title: String }

    /// Pairs saved windows with open ones: same title first, then a similar title, then simply the next window of that app.
    static func pair(_ saved: [SavedWindow], _ open: [Candidate]) -> [(Int, Candidate)] {
        var left = open, out: [(Int, Candidate)] = [], done = Set<Int>()
        let passes: [(SavedWindow, Candidate) -> Bool] = [
            { !$0.title.isEmpty && $0.title == $1.title },
            { similar($0.title, $1.title) },
            { _, _ in true },
        ]
        for ok in passes {
            for (i, s) in saved.enumerated() where !done.contains(i) {
                guard let n = left.firstIndex(where: { $0.bundleID == s.bundleID && ok(s, $0) }) else { continue }
                out.append((i, left.remove(at: n))); done.insert(i)
            }
        }
        return out.sorted { $0.0 < $1.0 }
    }
    /// Titles like "notes.txt — Edited": compares words.
    static func similar(_ a: String, _ b: String) -> Bool {
        let x = Set(a.lowercased().split { !$0.isLetter && !$0.isNumber }), y = Set(b.lowercased().split { !$0.isLetter && !$0.isNumber })
        guard !x.isEmpty, !y.isEmpty else { return false }
        return Double(x.intersection(y).count) / Double(min(x.count, y.count)) >= 0.5
    }
    static func unit(_ r: CGRect, in v: CGRect) -> CGRect {
        guard v.width > 0, v.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(x: (r.minX - v.minX) / v.width, y: (r.minY - v.minY) / v.height, width: r.width / v.width, height: r.height / v.height)
    }
    static func rect(_ u: CGRect, in v: CGRect) -> CGRect {
        SnapMath.clamp(CGRect(x: v.minX + u.minX * v.width, y: v.minY + u.minY * v.height, width: u.width * v.width, height: u.height * v.height), to: v).integral
    }
    static func automatic(_ layouts: [SavedLayout], displays: [String]) -> SavedLayout? { layouts.last { $0.automatic && $0.displays == displays.sorted() } }
}

enum DisplayID {
    static func uuid(_ id: CGDirectDisplayID) -> String {
        CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? "display-\(id)"
    }
}

final class WorkspacesFeature: Feature {
    @Setting("workspaces.layouts") var layouts: [SavedLayout] = []
    /// Things the user made, not options: survive "Reset to defaults".
    override var keysKeptOnReset: Set<String> { ["workspaces.layouts"] }
    @Setting("workspaces.auto") var autoRestore = true
    @Setting("workspaces.settle") var settleDelay = 3.0
    @Setting("workspaces.launchWait") var launchWait = 12.0
    @Setting("workspaces.includeHidden") var includeHidden = false
    @Setting("workspaces.ignored") var ignored: [String] = []
    @Setting("workspaces.toasts") var toasts = true
    private var observers = Observers()
    private var known: [String] = []
    private var pending: DispatchWorkItem?

    init() {
        super.init(FeatureInfo(
            id: "workspaces", title: "Window Layouts",
            summary: "Saves where your windows are under a name, opens the apps again and puts everything back, also when displays change.",
            icon: "rectangle.3.group", category: .windows, permissions: [.accessibility], keywords: ["workspace", "layout", "restore", "stay", "display"],
            limitations: "Only windows on the current Space are saved and moved. An app decides itself which documents it reopens."))
    }
    private var displaySet: [String] { NSScreen.screens.map { DisplayID.uuid($0.displayID) }.sorted() }

    override func start() throws {
        known = displaySet
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.displaysChanged() }
    }
    override func stop() { observers.removeAll(); pending?.cancel(); pending = nil }

    private func displaysChanged() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                let now = self.displaySet
                guard now != self.known, !now.isEmpty else { return }
                self.known = now
                if self.autoRestore, let l = LayoutMatch.automatic(self.layouts, displays: now) { self.restore(l, launch: false) }
            }
        }
        pending = w // displays come up one after another: wait until they settle
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, settleDelay), execute: w)
    }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "workspaces.save", title: "Save Window Layout", subtitle: "Layouts", icon: "square.and.arrow.down") { [weak self] in self?.save(name: nil) }]
            + layouts.map { l in
                QoLCommand(id: "workspaces.restore-\(l.id.uuidString.lowercased())", title: "Restore Layout: \(l.name)", subtitle: "Layouts", icon: "rectangle.3.group") { [weak self] in self?.restore(l, launch: l.launch) }
            }
    }

    func save(name: String?, replacing old: SavedLayout? = nil) {
        let screens = Screens.current(), ids = Dictionary(screens.map { ($0.id, DisplayID.uuid($0.id)) }, uniquingKeysWith: { a, _ in a })
        let hidden = includeHidden, ignored = Set(ignored)
        let apps = WindowCatalog.apps().filter { (hidden || !$0.hidden) && !ignored.contains($0.bundleID) }
        background({ WindowCatalog.load(apps).filter { !$0.minimized && !$0.otherSpace } }) { [weak self] items in
            guard let self else { return }
            let w = items.compactMap { i -> SavedWindow? in
                guard let s = SnapMath.screen(for: i.bounds, in: screens), !i.bundleID.isEmpty else { return nil }
                return SavedWindow(bundleID: i.bundleID, title: i.title, display: ids[s.id] ?? "", unit: LayoutMatch.unit(i.bounds, in: s.visible))
            }
            guard !w.isEmpty else { Notify.toast(toasts, "No windows to save", icon: "rectangle.3.group"); return }
            if let old, let n = layouts.firstIndex(where: { $0.id == old.id }) {
                layouts[n].windows = w; layouts[n].displays = ids.values.sorted()
            } else {
                layouts.append(SavedLayout(name: name?.isEmpty == false ? name! : "Layout \(layouts.count + 1)", displays: ids.values.sorted(), windows: w))
            }
            Notify.toast(toasts, "Saved \(w.count) windows", icon: "rectangle.3.group")
        }
    }

    func restore(_ l: SavedLayout, launch: Bool) {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let missing = launch ? l.bundleIDs.filter { !running.contains($0) } : []
        for id in missing {
            guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id), !Settings.isTesting else { continue }
            let c = NSWorkspace.OpenConfiguration(); c.activates = false
            NSWorkspace.shared.openApplication(at: u, configuration: c) { _, _ in }
        }
        // Apps that are still starting get their windows placed as they appear.
        let tries = missing.isEmpty ? 1 : max(1, Int(launchWait.rounded()))
        Task { [weak self] in
            var placed = Set<Int>()
            for attempt in 0..<tries {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                guard let self, isRunning else { return }
                placed = await place(l, skipping: placed)
                if placed.count == l.windows.count { break }
            }
            Notify.toast(self?.toasts ?? true, "\(l.name): \(placed.count) of \(l.windows.count) windows placed", icon: "rectangle.3.group")
        }
    }
    private func place(_ l: SavedLayout, skipping done: Set<Int>) async -> Set<Int> {
        let screens = Dictionary(Screens.current().map { (DisplayID.uuid($0.id), $0) }, uniquingKeysWith: { a, _ in a })
        let wanted = Set(l.bundleIDs), apps = WindowCatalog.apps().filter { wanted.contains($0.bundleID) }
        return await withCheckedContinuation { c in
            background({ () -> Set<Int> in
                let open = WindowCatalog.load(apps).filter { !$0.minimized && !$0.otherSpace }
                let pid = Dictionary(open.map { ($0.id, $0.pid) }, uniquingKeysWith: { a, _ in a })
                var done = done
                for (i, w) in LayoutMatch.pair(l.windows, open.map { .init(id: $0.id, bundleID: $0.bundleID, title: $0.title) }) where !done.contains(i) {
                    let s = l.windows[i]
                    guard let screen = screens[s.display], let p = pid[w.id], let ax = AX.window(p, id: w.id), !ax.isFullScreen else { continue }
                    if ax.setFrame(LayoutMatch.rect(s.unit, in: screen.visible)) != nil { done.insert(i) }
                }
                return done
            }) { c.resume(returning: $0) }
        }
    }
    override var settingsView: AnyView? { AnyView(WorkspacesSettings(f: self).deskSettings()) }
}

struct WorkspacesSettings: View {
    @ObservedObject var f: WorkspacesFeature
    @State private var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Save the current layout") {
                HStack {
                    TextField("Name", text: $name).textFieldStyle(.plain)
                        .padding(.horizontal, 11).padding(.vertical, 7).glassSurface(Capsule())
                        .onSubmit { if f.isRunning { save() } }
                    Button("Save", systemImage: "square.and.arrow.down") { save() }.labelStyle(.titleAndIcon).glassButtonStyle(prominent: true)
                }.disabled(!f.isRunning)
                ToggleRow("Include hidden apps", detail: "Also save the windows of apps hidden with ⌘H.", isOn: $f.includeHidden)
            }
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("Layouts", symbol: "rectangle.3.group") {
                    Text("\(f.layouts.count)").font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary).numericTransition()
                }
                if f.layouts.isEmpty {
                    EmptyStateView("No layouts saved yet", message: "Arrange your windows, then save them above.", symbol: "rectangle.3.group")
                        .glassCard().transition(.opacity)
                }
                ForEach($f.layouts) { $l in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TextField("Name", text: $l.name).textFieldStyle(.plain).font(.body.weight(.semibold))
                            Button("Restore", systemImage: "arrow.uturn.backward") { f.restore(l, launch: l.launch) }.disabled(!f.isRunning).glassButtonStyle(prominent: true)
                            Button("Update", systemImage: "arrow.triangle.2.circlepath") { f.save(name: nil, replacing: l) }.disabled(!f.isRunning)
                            RemoveButton("Delete layout \(l.name)") { f.layouts.removeAll { $0.id == l.id } }
                        }
                        .labelStyle(.titleAndIcon)
                        HStack(spacing: 4) {
                            ForEach(l.bundleIDs.prefix(10), id: \.self) { AppIcon(bundleID: $0) }
                            Text("\(l.windows.count) windows, \(l.displays.count) display\(l.displays.count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Toggle("Open apps", isOn: $l.launch); Toggle("Automatic", isOn: $l.automatic)
                        }.font(.caption)
                    }
                    .padding(14)
                    .glassCard()
                    .rowTransition()
                }
            }
            .springAnimation(value: f.layouts.map(\.id))
            SettingsGroup("Restoring") {
                ToggleRow("Restore when displays change", detail: "Uses the newest layout saved with the same set of displays.", isOn: $f.autoRestore)
                if f.autoRestore { DetailSlider("Wait for displays to settle", value: $f.settleDelay, in: 0.5...15) { String(format: "%.1f s", $0) }.rowTransition() }
                DetailSlider("Wait for apps to open", value: $f.launchWait, in: 1...60) { "\(Int($0)) s" }
                ToggleRow("Show messages", isOn: $f.toasts)
            }
            .springAnimation(value: f.autoRestore)
            AppListEditor("Never saved", apps: $f.ignored, footer: "Windows of these apps are left out of new layouts.")
        }
    }
    private func save() { f.save(name: name); name = "" }
}

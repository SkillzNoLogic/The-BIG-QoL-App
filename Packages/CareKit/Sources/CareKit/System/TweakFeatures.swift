import SwiftUI
import QoLCore

enum TweakCatalog {
    static let smooth: [Tweak] = [
        .init(id: "window-animations", title: "No window opening animation", detail: "New windows appear at once.", domain: "-g", key: "NSAutomaticWindowAnimationsEnabled", on: .bool(false), group: "Windows"),
        .init(id: "resize-time", title: "Fast window resizing", detail: "Save sheets and window changes animate almost instantly.", domain: "-g", key: "NSWindowResizeTime", on: .double(0.001), group: "Windows"),
        .init(id: "finder-animations", title: "No Finder animations", detail: "Skips the zoom of Finder's Get Info and other windows.", domain: "com.apple.finder", key: "DisableAllAnimations", on: .bool(true), effect: .finder, group: "Windows"),
        .init(id: "dock-delay", title: "Dock appears without delay", detail: "When the Dock hides automatically.", domain: "com.apple.dock", key: "autohide-delay", on: .double(0), effect: .dock, group: "Dock and Mission Control"),
        .init(id: "dock-speed", title: "Faster Dock slide", detail: "When the Dock hides automatically.", domain: "com.apple.dock", key: "autohide-time-modifier", on: .double(0.2), effect: .dock, group: "Dock and Mission Control"),
        .init(id: "expose-speed", title: "Faster Mission Control", detail: "Shortens its animation. Recent macOS versions may ignore this.", domain: "com.apple.dock", key: "expose-animation-duration", on: .double(0.12), effect: .dock, group: "Dock and Mission Control"),
        .init(id: "dock-scale", title: "Simple minimise effect", detail: "Scale instead of Genie.", domain: "com.apple.dock", key: "mineffect", on: .string("scale"), effect: .dock, group: "Dock and Mission Control"),
        .init(id: "dock-bounce", title: "No bouncing when apps open", detail: "The Dock icon stays still.", domain: "com.apple.dock", key: "launchanim", on: .bool(false), effect: .dock, group: "Dock and Mission Control"),
        .init(id: "key-repeat", title: "Fast key repeat", detail: "As fast as Keyboard settings allow.", domain: "-g", key: "KeyRepeat", on: .int(2), effect: .login, group: "Keyboard"),
        .init(id: "key-delay", title: "Short delay before repeating", detail: "As short as Keyboard settings allow.", domain: "-g", key: "InitialKeyRepeat", on: .int(15), effect: .login, group: "Keyboard"),
        .init(id: "press-hold", title: "Repeat letters instead of showing accents", detail: "Holding a key repeats it.", domain: "-g", key: "ApplePressAndHoldEnabled", on: .bool(false), group: "Keyboard"),
        .init(id: "reduce-motion", title: "Reduce motion", detail: "Fades instead of sliding between spaces and full screen.", domain: "com.apple.universalaccess", key: "reduceMotion", on: .bool(true), group: "Display", settingsURL: Pane.motion),
        .init(id: "reduce-transparency", title: "Reduce transparency", detail: "Solid menus and sidebars: less work for the graphics chip.", domain: "com.apple.universalaccess", key: "reduceTransparency", on: .bool(true), group: "Display", settingsURL: Pane.motion),
    ]
    static let presets: [(name: String, ids: Set<String>)] = [
        ("Snappy", ["window-animations", "resize-time", "dock-delay", "dock-speed", "expose-speed", "key-repeat", "key-delay"]),
        ("Least work for the Mac", ["window-animations", "resize-time", "finder-animations", "dock-delay", "dock-speed", "expose-speed", "dock-scale", "dock-bounce", "reduce-motion", "reduce-transparency"]),
    ]
    static let finder: [Tweak] = [
        .init(id: "hidden", title: "Show hidden files", detail: "Also ⇧⌘. in any Finder window.", domain: "com.apple.finder", key: "AppleShowAllFiles", on: .bool(true), effect: .finder, group: "Files"),
        .init(id: "extensions", title: "Show all file extensions", detail: "Makes a disguised program easier to spot.", domain: "-g", key: "AppleShowAllExtensions", on: .bool(true), effect: .finder, group: "Files"),
        .init(id: "folders-first", title: "Folders on top when sorting by name", detail: "In Finder windows.", domain: "com.apple.finder", key: "_FXSortFoldersFirst", on: .bool(true), effect: .finder, group: "Files"),
        .init(id: "ext-warning", title: "No warning when changing an extension", detail: "Renames at once.", domain: "com.apple.finder", key: "FXEnableExtensionChangeWarning", on: .bool(false), effect: .finder, group: "Files"),
        .init(id: "pathbar", title: "Show the path bar", detail: "At the bottom of Finder windows.", domain: "com.apple.finder", key: "ShowPathbar", on: .bool(true), effect: .finder, group: "Windows"),
        .init(id: "statusbar", title: "Show the status bar", detail: "Number of items and free space.", domain: "com.apple.finder", key: "ShowStatusBar", on: .bool(true), effect: .finder, group: "Windows"),
        .init(id: "posix-title", title: "Full path in the window title", detail: "Instead of the folder's name.", domain: "com.apple.finder", key: "_FXShowPosixPathInTitle", on: .bool(true), effect: .finder, group: "Windows"),
        .init(id: "list-view", title: "Open new folders as a list", detail: "Folders you have already arranged keep their view.", domain: "com.apple.finder", key: "FXPreferredViewStyle", on: .string("Nlsv"), effect: .finder, group: "Windows"),
        .init(id: "search-here", title: "Search the current folder", detail: "Instead of the whole Mac.", domain: "com.apple.finder", key: "FXDefaultSearchScope", on: .string("SCcf"), effect: .finder, group: "Windows"),
        .init(id: "quit", title: "Allow quitting Finder", detail: "Adds Quit to the Finder menu. Desktop icons disappear while it is closed.", domain: "com.apple.finder", key: "QuitMenuItem", on: .bool(true), effect: .finder, group: "Finder itself"),
        .init(id: "ds-network", title: "No .DS_Store on network disks", detail: "Finder forgets window layouts there.", domain: "com.apple.desktopservices", key: "DSDontWriteNetworkStores", on: .bool(true), effect: .login, group: "Other disks"),
        .init(id: "ds-usb", title: "No .DS_Store on USB disks", detail: "Finder forgets window layouts there.", domain: "com.apple.desktopservices", key: "DSDontWriteUSBStores", on: .bool(true), effect: .login, group: "Other disks"),
    ]
    static let system: [Tweak] = [
        .init(id: "crash-dialog", title: "No crash dialogs", detail: "An app that crashes just closes. Reports are still saved.", domain: "com.apple.CrashReporter", key: "DialogType", on: .string("none"), effect: .login, group: "Dialogs"),
        .init(id: "expand-save", title: "Open save dialogs expanded", detail: "Shows folders right away.", domain: "-g", key: "NSNavPanelExpandedStateForSaveMode", on: .bool(true), group: "Dialogs"),
        .init(id: "expand-save2", title: "Open save dialogs expanded (newer apps)", detail: "The same for apps using the second dialog type.", domain: "-g", key: "NSNavPanelExpandedStateForSaveMode2", on: .bool(true), group: "Dialogs"),
        .init(id: "expand-print", title: "Open print dialogs expanded", detail: "Shows all options right away.", domain: "-g", key: "PMPrintingExpandedStateForPrint2", on: .bool(true), group: "Dialogs"),
        .init(id: "save-local", title: "Save new documents on this Mac", detail: "Instead of suggesting iCloud.", domain: "-g", key: "NSDocumentSaveNewDocumentsToCloud", on: .bool(false), group: "Dialogs"),
        .init(id: "feedback-sound", title: "No click when changing the volume", detail: "Silences the feedback sound.", domain: "-g", key: "com.apple.sound.beep.feedback", on: .int(0), effect: .login, group: "Sound"),
        .init(id: "quotes", title: "No curly quotes while typing", detail: "Useful for writing code.", domain: "-g", key: "NSAutomaticQuoteSubstitutionEnabled", on: .bool(false), group: "Typing"),
        .init(id: "dashes", title: "No automatic dashes", detail: "Two hyphens stay two hyphens.", domain: "-g", key: "NSAutomaticDashSubstitutionEnabled", on: .bool(false), group: "Typing"),
        .init(id: "shot-shadow", title: "Screenshots of windows without shadow", detail: "For captures taken with macOS itself.", domain: "com.apple.screencapture", key: "disable-shadow", on: .bool(true), effect: .login, group: "Screenshots"),
    ]
}
private let tweakLimits = "These are preferences macOS does not document, so an update may ignore them. Your old values are recorded before the first change. They stay changed when you turn this feature off, unless you choose to restore them then; “Restore my old values” works at any time."

@MainActor final class FinderTweaks: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["finder-tweaks.originals"] }
    let engine = TweakEngine(TweakCatalog.finder, key: "finder-tweaks.originals")
    @Setting("finder-tweaks.restore-on-stop") var restoreOnStop = false
    @Setting("finder-tweaks.compact") var compact = false
    @Setting("finder-tweaks.filter") var filter = TweakFilter.all
    @Setting("finder-tweaks.ask-restart") var askRestart = false
    @Setting("finder-tweaks.command-restart") var commandRestart = true
    init() { super.init(FeatureInfo(id: "finder-tweaks", title: "Finder Tweaks", summary: "Switches for Finder that its settings do not show.", icon: "face.smiling", category: .system, risk: .caution, maturity: .beta, keywords: ["hidden files", "extensions", "path bar", "ds_store", "quit finder"], limitations: tweakLimits)) }
    override func stop() { if restoreOnStop { engine.restoreAll() } }
    /// After a switch changed: offer the restart it needs, if the user wants to be asked every time.
    func changed(_ t: Tweak) { if askRestart, t.effect == .finder || t.effect == .dock { engine.restartPending() } }
    func toggleHidden() {
        guard let t = engine.tweaks.first(where: { $0.id == "hidden" }) else { return }
        guard engine.set(t, !engine.isOn(t)) else { if let m = engine.error { Toast.show(m, icon: "exclamationmark.triangle") }; return }
        if commandRestart { engine.restartPending() } else { Toast.show("Hidden files will be \(engine.isOn(t) ? "shown" : "hidden") after Finder restarts", icon: "eye") }
    }
    override var settingsView: AnyView? { AnyView(FinderTweaksView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "finder-tweaks.hidden", title: "Show or Hide Hidden Files", subtitle: commandRestart ? "Restarts Finder" : "Applies when Finder restarts", icon: "eye") { [weak self] in self?.toggleHidden() }] }
}
struct FinderTweaksView: View {
    @ObservedObject var f: FinderTweaks
    var body: some View {
        TweakPage(feature: f, engine: f.engine, compact: f.compact, filter: f.filter) { f.changed($0) }
        TweakOptionsGroup(restoreOnStop: $f.restoreOnStop, compact: $f.compact, filter: $f.filter) {
            SettingsRow("Ask to restart Finder after each change", detail: "Otherwise a Restart button appears below the switches. Restarting always asks first.") { Toggle("Ask to restart Finder after each change", isOn: $f.askRestart).toggleStyle(.switch) }
            SettingsRow("“Show or Hide Hidden Files” restarts Finder", detail: "The command offers the restart at once. Off: the change waits until Finder restarts by itself.") { Toggle("“Show or Hide Hidden Files” restarts Finder", isOn: $f.commandRestart).toggleStyle(.switch) }
        }
    }
}
/// Options every tweak page offers.
struct TweakOptionsGroup<Extra: View>: View {
    @Binding var restoreOnStop: Bool
    @Binding var compact: Bool
    @Binding var filter: TweakFilter
    @ViewBuilder var extra: () -> Extra
    var body: some View {
        SettingsGroup("Options", footer: "Your old values are recorded before the first change, so restoring is exact.") {
            SettingsRow("Restore my old values when this is turned off", detail: "Also when the app quits. Off: changes stay until you restore them.") { Toggle("Restore my old values when this is turned off", isOn: $restoreOnStop).toggleStyle(.switch) }
            SettingsRow("Show") { GlassTabs(selection: $filter, items: TweakFilter.allCases.map { ($0, $0.rawValue, nil) }) }
            SettingsRow("Compact list", detail: "Hides the descriptions; hover a switch to read it.") { Toggle("Compact list", isOn: $compact).toggleStyle(.switch) }
            extra()
        }
    }
}
extension TweakOptionsGroup where Extra == EmptyView {
    init(restoreOnStop: Binding<Bool>, compact: Binding<Bool>, filter: Binding<TweakFilter>) { self.init(restoreOnStop: restoreOnStop, compact: compact, filter: filter) { EmptyView() } }
}
@MainActor final class SystemTweaks: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["system-tweaks.originals"] }
    let engine = TweakEngine(TweakCatalog.system, key: "system-tweaks.originals")
    @Setting("system-tweaks.restore-on-stop") var restoreOnStop = false
    @Setting("system-tweaks.compact") var compact = false
    @Setting("system-tweaks.filter") var filter = TweakFilter.all
    init() { super.init(FeatureInfo(id: "system-tweaks", title: "Hidden Settings", summary: "Small useful system switches: crash dialogs, save panels, typing and screenshots.", icon: "switch.2", category: .system, risk: .caution, maturity: .beta, keywords: ["defaults", "crash reporter", "save dialog"], limitations: tweakLimits)) }
    override func stop() { if restoreOnStop { engine.restoreAll() } }
    override var settingsView: AnyView? { AnyView(SystemTweaksView(f: self).careControls()) }
}
struct SystemTweaksView: View {
    @ObservedObject var f: SystemTweaks
    var body: some View {
        TweakPage(feature: f, engine: f.engine, compact: f.compact, filter: f.filter)
        TweakOptionsGroup(restoreOnStop: $f.restoreOnStop, compact: $f.compact, filter: $f.filter)
    }
}

// MARK: - Smoother macOS

struct Diagnosis: Identifiable, Equatable, Sendable { enum Level: Int, Sendable { case good, notice, problem }; let title: String, detail: String, level: Level; var id: String { title }
    struct Input: Sendable { var apps: [AppUsage] = [], memory = MemoryStatus(), thermal = 0, indexing = 0.0, free: Int64 = 0, total: Int64 = 0, uptime: TimeInterval = 0, cores = 8 }
    /// When something counts as a notice. Problems are the more severe end of each.
    struct Limits: Equatable, Sendable {
        /// An app above this (% of one core) is busy; above half of all cores it is a problem.
        var busyCPU = 80.0
        var uptimeDays = 14.0
        /// Free space below this share of the disk is a notice, below half of it a problem.
        var lowDiskPercent = 10.0
    }
    static func make(_ i: Input, limits l: Limits = Limits()) -> [Diagnosis] {
        var out: [Diagnosis] = []
        let busy = i.apps.filter { $0.cpu > l.busyCPU }.sorted { $0.cpu > $1.cpu }.prefix(3)
        out.append(busy.isEmpty ? .init(title: "Processor", detail: "No app keeps the processor busy.", level: .good) : .init(title: "Processor", detail: busy.map { "\($0.name) uses \(Int($0.cpu))%" }.joined(separator: ", ") + " (100% is one core).", level: busy[0].cpu > Double(i.cores) * 50 ? .problem : .notice))
        let big = i.apps.max { $0.memory < $1.memory }
        out.append(.init(title: "Memory", detail: "Pressure is \(i.memory.pressureText.lowercased()), swap \(i.memory.swapUsed.fileSize)." + (i.memory.pressure > 1 ? big.map { " \($0.name) uses the most (\($0.memory.fileSize))." } ?? "" : ""), level: i.memory.pressure >= 4 ? .problem : i.memory.pressure >= 2 ? .notice : .good))
        out.append(.init(title: "Heat", detail: ["Not hot enough to slow down.", "Slightly warm.", "Hot: macOS is slowing the processor.", "Very hot: macOS is slowing everything."][max(0, min(3, i.thermal))], level: i.thermal >= 2 ? .problem : i.thermal == 1 ? .notice : .good))
        out.append(i.indexing > 30 ? .init(title: "Spotlight", detail: "Is building its index (\(Int(i.indexing))% processor). This ends by itself.", level: .notice) : .init(title: "Spotlight", detail: "Is not busy.", level: .good))
        if i.total > 0 { let p = Double(i.free) / Double(i.total), low = l.lowDiskPercent / 100; out.append(.init(title: "Disk space", detail: "\(i.free.fileSize) free of \(i.total.fileSize)." + (p < low ? " Little space slows down swap and updates." : ""), level: p < low / 2 ? .problem : p < low ? .notice : .good)) }
        let d = Int(i.uptime / 86_400), old = Double(d) >= l.uptimeDays
        out.append(.init(title: "Last restart", detail: d == 0 ? "Less than a day ago." : "\(d) day\(d == 1 ? "" : "s") ago." + (old ? " A restart clears swap and stuck processes." : ""), level: old ? .notice : .good))
        return out
    }
    /// What the page lists.
    static func shown(_ d: [Diagnosis], problemsOnly: Bool) -> [Diagnosis] { problemsOnly ? d.filter { $0.level != .good } : d }
}
@MainActor final class SmoothMacOS: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["smooth-macos.originals"] }
    let engine = TweakEngine(TweakCatalog.smooth, key: "smooth-macos.originals")
    @Setting("smooth-macos.cpu-threshold") var cpuThreshold = 80.0
    @Setting("smooth-macos.uptime-days") var uptimeDays = 14.0
    @Setting("smooth-macos.disk-percent") var diskPercent = 10.0
    @Setting("smooth-macos.check-on-open") var checkOnOpen = false
    @Setting("smooth-macos.problems-only") var problemsOnly = false
    @Setting("smooth-macos.restart-after-preset") var restartAfterPreset = false
    @Setting("smooth-macos.restore-on-stop") var restoreOnStop = false
    @Setting("smooth-macos.compact") var compact = false
    @Setting("smooth-macos.filter") var filter = TweakFilter.all
    @Published private(set) var diagnosis: [Diagnosis] = []
    @Published private(set) var busy = false
    private lazy var window = CareWindow()
    init() { super.init(FeatureInfo(id: "smooth-macos", title: "Smoother macOS", summary: "Finds out what slows your Mac down, and shortens animations so that it feels faster.", icon: "hare", category: .system, risk: .caution, maturity: .beta, keywords: ["speed up", "animations", "faster", "lag", "slow", "reduce motion"], limitations: tweakLimits + " Shorter animations make the Mac feel faster; they do not make it compute faster. Reduce motion and transparency often have to be set in System Settings.")) }
    override func stop() { diagnosis = []; window.close(); if restoreOnStop { engine.restoreAll() } }
    override func settingsDidReset() { diagnosis = [] }
    var limits: Diagnosis.Limits { .init(busyCPU: cpuThreshold, uptimeDays: uptimeDays, lowDiskPercent: diskPercent) }
    func diagnose() {
        guard !busy else { return }; busy = true; let thermal = ProcessInfo.processInfo.thermalState.rawValue, l = limits
        Task { [weak self] in
            let d = await Task.detached(priority: .userInitiated) { () -> [Diagnosis] in
                let p = Procs.list(), s = DiskScan.freeSpace()
                let index = p.filter { ["mds", "mds_stores", "mdworker_shared", "mdworker", "mdbulkimport"].contains($0.name) }.reduce(0) { $0 + $1.cpu }
                return Diagnosis.make(.init(apps: Procs.byApp(p), memory: .read(), thermal: thermal, indexing: index, free: s?.free ?? 0, total: s?.total ?? 0, uptime: Uptime.seconds(), cores: ProcessInfo.processInfo.activeProcessorCount), limits: l)
            }.value
            self?.diagnosis = d; self?.busy = false
        }
    }
    func apply(_ ids: Set<String>) {
        let failed = engine.tweaks.filter { ids.contains($0.id) && !engine.set($0, true) }.map(\.title)
        if !failed.isEmpty { engine.error = "Not accepted by macOS: \(failed.joined(separator: ", ")). Change these in System Settings." }
        if restartAfterPreset { engine.restartPending() }
    }
    override var settingsView: AnyView? { AnyView(SmoothView(f: self).careControls()) }
    override var commands: [QoLCommand] { [QoLCommand(id: "smooth-macos.diagnose", title: "Why Is My Mac Slow?", icon: "hare") { [weak self] in guard let self else { return }; self.window.show("Smoother macOS") { SmoothView(f: self) }; self.diagnose() }] }
}
struct SmoothView: View {
    @ObservedObject var f: SmoothMacOS
    private static let symbols = ["checkmark.circle.fill", "exclamationmark.circle.fill", "exclamationmark.triangle.fill"]
    private static let colors: [Color] = [.green, .orange, .red]
    var body: some View {
        let shown = Diagnosis.shown(f.diagnosis, problemsOnly: f.problemsOnly)
        let worst = f.diagnosis.map(\.level.rawValue).max() ?? 0
        MainActionCard("Why is my Mac slow?", detail: "Checks processor, memory, heat, Spotlight and disk space. Checking changes nothing.",
                       symbol: "hare.fill", color: f.diagnosis.isEmpty ? .accentColor : Self.colors[worst], busy: f.busy) {
            if f.busy { ProgressView().controlSize(.small) }
            Button(f.diagnosis.isEmpty ? "Check Now" : "Check Again", systemImage: "stethoscope") { f.diagnose() }.primaryAction().disabled(f.busy || !f.isRunning)
        }
        .onAppear { if f.checkOnOpen, f.isRunning, f.diagnosis.isEmpty { f.diagnose() } }
        if !f.diagnosis.isEmpty {
            SettingsGroup("What slows this Mac down") {
                if shown.isEmpty { EmptyStateView("All clear", message: "Nothing slows this Mac down right now.", symbol: "checkmark.seal.fill").bounceOnAppear() }
                ForEach(shown) { d in
                    HStack(alignment: .top) {
                        Image(systemName: Self.symbols[d.level.rawValue]).foregroundStyle(Self.colors[d.level.rawValue]).accessibilityLabel(["Good", "Notice", "Problem"][d.level.rawValue]).bounceOnAppear()
                        Text(d.title).bold().frame(width: 100, alignment: .leading); Text(d.detail).fixedSize(horizontal: false, vertical: true)
                    }.streamIn()
                }
            }.streamIn()
        }
        SettingsGroup("Presets", footer: "Shorter animations make the Mac feel faster. Each preset turns on a few of the switches below.") {
            HStack { ForEach(TweakCatalog.presets, id: \.name) { p in Button(p.name, systemImage: "wand.and.stars") { f.apply(p.ids) } }; Spacer(); Button("Reduce Motion Settings") { openSettings(Pane.motion) } }
        }.disabled(!f.isRunning)
        TweakList(engine: f.engine, compact: f.compact, filter: f.filter).disabled(!f.isRunning)
        SettingsGroup("Check", footer: "Thresholds decide when a reading counts as a notice; a problem is the more severe end. Checks change nothing.") {
            SettingsRow("Check when this page opens") { Toggle("Check when this page opens", isOn: $f.checkOnOpen).toggleStyle(.switch) }
            SettingsRow("Show only what needs attention", detail: "Hides readings that are fine.") { Toggle("Show only what needs attention", isOn: $f.problemsOnly).toggleStyle(.switch) }
            SliderRow("Busy app above", value: Binding(get: { f.cpuThreshold }, set: { f.cpuThreshold = ($0 / 10).rounded() * 10 }), in: 20...400) { "\(Int($0))%" }
            SliderRow("Low disk space below", value: Binding(get: { f.diskPercent }, set: { f.diskPercent = $0.rounded() }), in: 2...30) { "\(Int($0))%" }
            SliderRow("Suggest a restart after", value: Binding(get: { f.uptimeDays }, set: { f.uptimeDays = $0.rounded() }), in: 1...60) { "\(Int($0)) d" }
        }
        TweakOptionsGroup(restoreOnStop: $f.restoreOnStop, compact: $f.compact, filter: $f.filter) {
            SettingsRow("Offer the restart right after a preset", detail: "Asks before restarting the Dock or Finder.") { Toggle("Offer the restart right after a preset", isOn: $f.restartAfterPreset).toggleStyle(.switch) }
        }
    }
}
enum Uptime { static func seconds() -> TimeInterval { var b = timeval(), n = MemoryLayout<timeval>.size; return sysctlbyname("kern.boottime", &b, &n, nil, 0) == 0 && b.tv_sec > 0 ? Date().timeIntervalSince1970 - TimeInterval(b.tv_sec) : 0 } }

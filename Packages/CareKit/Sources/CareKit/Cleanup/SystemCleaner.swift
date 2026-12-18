import SwiftUI
import QoLCore

@MainActor final class SystemCleaner: Feature {
    /// State and data, not options: "Reset to defaults" leaves these alone.
    override var keysKeptOnReset: Set<String> { ["system-cleaner.last-check"] }
    enum Preselect: String, Codable, CaseIterable, Identifiable { case rebuildable = "Things that rebuild themselves", nothing = "Nothing"; var id: String { rawValue } }
    enum Sort: String, Codable, CaseIterable, Identifiable { case category = "Category", size = "Size"; var id: String { rawValue } }
    @Setting("system-cleaner.categories") var enabled: [String] = CleanerRules.categories
    @Setting("system-cleaner.excluded") var excluded: [String] = []
    @Setting("system-cleaner.min-megabytes") var minMegabytes = 0.0
    @Setting("system-cleaner.min-days") var minDays = 0.0
    @Setting("system-cleaner.preselect") var preselect: Preselect = .rebuildable
    @Setting("system-cleaner.sort") var sort: Sort = .category
    @Setting("system-cleaner.reminder") var reminder: CareSchedule = .off
    @Setting("system-cleaner.reminder-gigabytes") var reminderGigabytes = 5.0
    @Setting("system-cleaner.reminder-style") var reminderStyle: NoticeStyle = .toast
    @Setting("system-cleaner.last-check") var lastCheck = Date.distantPast
    let review = ReviewModel()
    private let window = CareWindow(), ticker = Ticker()
    private var checking = false
    var scanner: () -> CleanerScanner = { CleanerScanner(running: .current()) }

    init() {
        super.init(FeatureInfo(id: "system-cleaner", title: "System Cleaner", summary: "Finds caches, logs and leftovers that can be removed safely, shows every one, and moves what you tick to the Trash.",
            icon: "sparkles.rectangle.stack", category: .cleanup, risk: .caution, keywords: ["clean my mac", "junk", "cache", "disk space", "free space"],
            limitations: "Space is freed only when the Trash is emptied. Apple's own caches and caches of running apps are left alone. Device backups and Mail downloads need Full Disk Access. Caches come back as you use the apps. The scheduled check leaves out Mail downloads and device backups and never removes anything."))
        review.recheck = { items in CleanerScanner.recheck(items, running: .current()) }
    }
    override func start() throws { syncReminder() }
    override func stop() { ticker.stop(); review.reset(); window.close() }
    override func settingsDidReset() { if isRunning { syncReminder() } }
    /// The scanner with the user's scope, age, size and ticking choices.
    func configured() -> CleanerScanner {
        var s = scanner()
        s.excluded = excluded; s.minBytes = Int64(max(0, minMegabytes) * 1_000_000); s.extraAge = max(0, minDays) * CleanerRules.day
        s.preselect = preselect == .rebuildable; s.bySize = sort == .size
        return s
    }
    func scan() {
        let s = configured(), c = Set(enabled)
        review.scan("Looking for files that can go…") { s.scan(c) }
    }
    func setReminder(_ r: CareSchedule) { reminder = r; if isRunning { syncReminder() } }
    private func syncReminder() {
        guard reminder != .off, !Settings.isTesting else { ticker.stop(); return }
        ticker.start(every: 3600) { [weak self] in self?.scheduledCheck() }
    }
    /// Only measures and tells you. Never ticks or removes anything.
    func scheduledCheck(now: Date = Date()) {
        guard isRunning, !checking, reminder.due(last: lastCheck, now: now) else { return }
        checking = true; lastCheck = now
        let s = configured(), c = Set(enabled).intersection(CleanerRules.quiet), limit = Int64(reminderGigabytes * 1e9), style = reminderStyle
        Task { [weak self] in
            let r = await Task.detached(priority: .background) { s.scan(c) }.value
            guard let self else { return }; self.checking = false
            let total = r.items.reduce(Int64(0)) { $0 + $1.size }
            guard self.isRunning, total >= limit else { return }
            style.post(id: "system-cleaner.reminder", title: "\(total.fileSize) of caches and logs could go", body: "Review them in System Cleaner. Nothing was removed.", icon: "sparkles.rectangle.stack")
        }
    }
    override var settingsView: AnyView? { AnyView(CleanerView(f: self).careControls()) }
    override var commands: [QoLCommand] {
        [QoLCommand(id: "system-cleaner.scan", title: "Scan for Junk Files", subtitle: "Nothing is removed without asking", icon: "sparkles.rectangle.stack", keywords: ["clean", "cache"]) { [weak self] in
            guard let self else { return }
            self.window.show("System Cleaner") { CleanerView(f: self) }; self.scan()
        },
        QoLCommand(id: "system-cleaner.empty-trash", title: "Empty Trash…", subtitle: "Through Finder, asks first", icon: "trash.slash", isDestructive: true) { TrashControl.emptyWithConfirmation() }]
    }
}

struct CleanerView: View {
    @ObservedObject var f: SystemCleaner
    @ObservedObject private var review: ReviewModel
    init(f: SystemCleaner) { self.f = f; review = f.review }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MainActionCard(review.scanned ? "Scan again for junk" : "Find caches, logs and leftovers",
                           detail: "Only things that rebuild themselves are ticked after a scan. You review everything before it moves to the Trash.",
                           symbol: "sparkles.rectangle.stack", color: .purple, busy: review.isScanning) {
                Button(review.scanned ? "Scan Again" : "Scan", systemImage: "sparkle.magnifyingglass") { f.scan() }.primaryAction().disabled(review.busy != nil || f.enabled.isEmpty || !f.isRunning)
            }
            SettingsGroup("Results") {
                ReviewList(model: review, empty: "Nothing worth removing was found.", confirmTitle: "Move these files to the Trash?", maxHeight: 420)
            }
            SettingsGroup("What to look for", footer: f.enabled.isEmpty ? "Tick at least one kind to scan." : nil) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(CleanerRules.categories, id: \.self) { c in
                        KindToggle(title: c, isOn: Binding(get: { f.enabled.contains(c) }, set: { on in f.enabled = CleanerRules.categories.filter { $0 == c ? on : f.enabled.contains($0) } }))
                    }
                }
            }
            SettingsGroup("Reminder", footer: "Measures in the background and tells you when a lot has piled up. Leaves out Mail downloads and device backups, so macOS never asks for access. Nothing is removed.") {
                SettingsRow("Check", detail: f.lastCheck == .distantPast ? nil : "Last checked \(f.lastCheck.formatted(.relative(presentation: .named))).") {
                    Picker("Check", selection: Binding(get: { f.reminder }, set: f.setReminder)) { ForEach(CareSchedule.allCases) { Text($0.title).tag($0) } }.fixedSize()
                }
                if f.reminder != .off {
                    SliderRow("Tell me above", value: $f.reminderGigabytes, in: 1...50) { "\(Int($0)) GB" }
                    SettingsRow("Show as") { Picker("Show as", selection: $f.reminderStyle) { ForEach(NoticeStyle.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
                }
            }
            SettingsGroup("Advanced rules", footer: "Apply to the next scan.") {
                SliderRow("Only items of at least", value: $f.minMegabytes, in: 0...1000) { $0 < 1 ? "any size" : "\(Int($0)) MB" }
                SliderRow("Untouched for at least", value: $f.minDays, in: 0...180) { $0 < 1 ? "rule default" : "\(Int($0)) d" }
                SettingsRow("Tick after a scan", detail: "“Nothing” lets you choose every item yourself.") { Picker("Tick after a scan", selection: $f.preselect) { ForEach(SystemCleaner.Preselect.allCases) { Text($0.rawValue).tag($0) } }.fixedSize() }
                SettingsRow("Sort results by") { GlassTabs(selection: $f.sort, items: SystemCleaner.Sort.allCases.map { ($0, $0.rawValue, nil) }) }
            }
            SettingsGroup("Never list", footer: "A path such as ~/Library/Caches/com.vendor.app keeps it and everything inside; a pattern such as *.log or Steam is matched against names.") {
                ListEditor(items: $f.excluded, placeholder: "Path or pattern", folders: true)
            }
        }.springAnimation(value: f.reminder)
    }
}

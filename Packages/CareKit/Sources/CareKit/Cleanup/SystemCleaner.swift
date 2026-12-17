import SwiftUI
import QoLCore

@MainActor final class SystemCleaner: Feature {
    @Setting("system-cleaner.categories") var enabled: [String] = CleanerRules.categories
    let review = ReviewModel()
    private let window = CareWindow()
    var scanner: () -> CleanerScanner = { CleanerScanner(running: .current()) }

    init() {
        super.init(FeatureInfo(id: "system-cleaner", title: "System Cleaner", summary: "Finds caches, logs and leftovers that can be removed safely, shows every one, and moves what you tick to the Trash.",
            icon: "sparkles.rectangle.stack", category: .cleanup, risk: .caution, keywords: ["clean my mac", "junk", "cache", "disk space", "free space"],
            limitations: "Space is freed only when the Trash is emptied. Apple's own caches and caches of running apps are left alone. Device backups and Mail downloads need Full Disk Access. Caches come back as you use the apps."))
        review.recheck = { items in CleanerScanner.recheck(items, running: .current()) }
    }
    override func stop() { review.reset(); window.close() }
    func scan() {
        let s = scanner(), c = Set(enabled)
        review.scan("Looking for files that can go…") { s.scan(c) }
    }
    override var settingsView: AnyView? { AnyView(CleanerView(f: self)) }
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
            SettingsGroup("What to look for", footer: "Only things that rebuild themselves are ticked after a scan. Everything else is listed for you to decide.") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(CleanerRules.categories, id: \.self) { c in
                        Toggle(c, isOn: Binding(get: { f.enabled.contains(c) }, set: { on in f.enabled = CleanerRules.categories.filter { $0 == c ? on : f.enabled.contains($0) } }))
                    }
                }
                HStack { Spacer(); Button(review.scanned ? "Scan Again" : "Scan") { f.scan() }.disabled(review.busy != nil || f.enabled.isEmpty || !f.isRunning) }
            }
            SettingsGroup("Results") {
                ReviewList(model: review, empty: "Nothing worth removing was found.", confirmTitle: "Move these files to the Trash?", maxHeight: 420)
            }
        }
    }
}

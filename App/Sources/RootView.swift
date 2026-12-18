import SwiftUI
import QoLCore

@MainActor final class Navigation: ObservableObject {
    static let shared = Navigation()
    enum Item: Hashable { case home, category(FeatureCategory), permissions, shortcuts, general }
    @Published var selection: Item? = .home { didSet { if oldValue != selection { feature = nil } } }
    @Published var feature: String?
    /// Shows the permission walkthrough over the main window.
    @Published var setup = false
    func open(feature id: String) {
        guard let f = FeatureRegistry.shared.feature(id) else { return }
        selection = .category(f.info.category); feature = id
    }
}

struct RootView: View {
    @ObservedObject private var nav = Navigation.shared
    @ObservedObject private var registry = FeatureRegistry.shared
    @AppStorage("app.onboarded", store: Settings.defaults) private var onboarded = false
    @State private var query = ""

    var body: some View {
        // The walkthrough replaces the window's content rather than being a sheet: an open sheet makes macOS refuse to quit,
        // which would also block restarting after an update.
        if !onboarded { OnboardingView { onboarded = true } }
        else if nav.setup { PermissionSetupView { nav.setup = false }.frame(minWidth: 780, minHeight: 540) }
        else { main }
    }

    private var main: some View {
        NavigationSplitView {
            List(selection: $nav.selection) {
                Label("Home", systemImage: "house").tag(Navigation.Item.home)
                Section("Features") {
                    ForEach(FeatureCategory.allCases) { c in
                        Label(c.rawValue, systemImage: c.icon)
                            .badge(registry.features.filter { $0.info.category == c && $0.isRunning }.count)
                            .tag(Navigation.Item.category(c))
                    }
                }
                Section("App") {
                    Label("Permissions", systemImage: "lock.shield").tag(Navigation.Item.permissions)
                    Label("Shortcuts", systemImage: "command").tag(Navigation.Item.shortcuts)
                    Label("General", systemImage: "gearshape").tag(Navigation.Item.general)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 215)
        } detail: {
            detail
        }
        .searchable(text: $query, placement: .sidebar, prompt: "Find a feature")
    }

    @ViewBuilder private var detail: some View {
        if !query.isEmpty {
            FeatureList(title: "Results", features: search(query)) { query = ""; nav.open(feature: $0) }
        } else if let id = nav.feature, let f = registry.feature(id) {
            FeaturePage(feature: f) { nav.feature = nil }.id(id)
        } else {
            switch nav.selection ?? .home {
            case .home: HomeView()
            case .category(let c): FeatureList(title: c.rawValue, features: registry.features.filter { $0.info.category == c }) { nav.feature = $0 }.id(c)
            case .permissions: PermissionsView()
            case .shortcuts: ShortcutsView()
            case .general: GeneralView()
            }
        }
    }

    private func search(_ q: String) -> [Feature] {
        let words = q.lowercased().split(separator: " ")
        return registry.features.filter { f in
            let hay = ([f.info.title, f.info.summary, f.info.category.rawValue] + f.info.keywords).joined(separator: " ").lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }
}

// MARK: Toggle with risk confirmation

struct FeatureToggle: View {
    @ObservedObject var feature: Feature
    @ObservedObject private var registry = FeatureRegistry.shared
    var body: some View {
        Toggle(feature.info.title, isOn: Binding(get: { registry.isEnabled(feature) }, set: { on in
            if on, feature.info.risk == .dangerous,
               !confirm("Turn on \(feature.info.title)?", feature.info.limitations ?? feature.info.summary, button: "Turn On") { return }
            registry.setEnabled(feature, on)
        }))
        .labelsHidden().toggleStyle(.switch)
    }
}

struct StateLabel: View {
    @ObservedObject var feature: Feature
    var body: some View {
        switch feature.state {
        case .off, .running: EmptyView()
        case .needsPermission(let p):
            Label("Needs \(p.map(\.title).formatted(.list(type: .and)))", systemImage: "lock").font(.caption).foregroundStyle(.orange)
        case .failed(let m):
            Label(m, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
        }
    }
}

struct Badges: View {
    let info: FeatureInfo
    var body: some View {
        if info.maturity != .stable { tag(info.maturity.rawValue, .secondary) }
        if info.risk == .caution { tag("Use with care", .orange) }
        if info.risk == .dangerous { tag("Lowers security", .red) }
    }
    private func tag(_ s: String, _ c: Color) -> some View {
        Text(s).font(.caption2.weight(.medium)).foregroundStyle(c)
            .padding(.horizontal, 6).padding(.vertical, 2).background(c.opacity(0.12), in: .capsule).fixedSize()
    }
}

struct FeatureList: View {
    let title: String
    let features: [Feature]
    let open: (String) -> Void
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                if features.isEmpty { ContentUnavailableView.search.padding(.top, 80) }
                ForEach(features) { f in
                    HStack(spacing: 12) {
                        Button { open(f.id) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: f.info.icon).font(.title3).frame(width: 30).foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) { Text(f.info.title).fontWeight(.medium); Badges(info: f.info) }
                                    Text(f.info.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                                    StateLabel(feature: f)
                                }
                                Spacer(minLength: 0)
                            }.contentShape(.rect)
                        }.buttonStyle(.plain)
                        FeatureToggle(feature: f)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
                }
            }.padding(20)
        }
        .navigationTitle(title)
    }
}

struct FeaturePage: View {
    @ObservedObject var feature: Feature
    @ObservedObject private var hotkeys = HotkeyCenter.shared
    let back: () -> Void
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: feature.info.icon).font(.largeTitle).foregroundStyle(.tint).frame(width: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack { Text(feature.info.title).font(.title2.bold()); Badges(info: feature.info) }
                        Text(feature.info.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        StateLabel(feature: feature)
                    }
                    Spacer()
                    FeatureToggle(feature: feature)
                }
                if case .needsPermission(let missing) = feature.state {
                    SettingsGroup("Permission needed", footer: "The feature starts on its own once access is granted.") {
                        ForEach(missing) { p in SettingsRow(p.title) { Button("Allow…") { Permissions.shared.request(p) } } }
                    }
                }
                if let l = feature.info.limitations { SettingsGroup("Good to know") { Text(l).fixedSize(horizontal: false, vertical: true) } }
                if let v = feature.settingsView { VStack(alignment: .leading, spacing: 16) { v } }
                if !feature.commands.isEmpty {
                    SettingsGroup("Shortcuts") {
                        ForEach(feature.commands) { c in CommandRow(command: c) }
                    }
                }
                if feature.settingsView != nil {
                    SettingsGroup("Defaults") {
                        SettingsRow("Reset this feature's settings", detail: feature.hasCustomSettings ? "Puts every option on this page back to how it started. Your shortcuts and whether the feature is on stay as they are." : "Everything on this page is at its default.") {
                            Button("Reset…") {
                                if confirm("Reset \(feature.info.title)?", "Every option on this page goes back to its default.", button: "Reset", destructive: false) { feature.resetSettings() }
                            }.disabled(!feature.hasCustomSettings)
                        }
                    }
                }
            }.padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
        .navigationTitle(feature.info.title)
        .toolbar { ToolbarItem(placement: .navigation) { Button("Back", systemImage: "chevron.left", action: back) } }
    }
}

struct CommandRow: View {
    let command: QoLCommand
    @ObservedObject private var hotkeys = HotkeyCenter.shared
    var body: some View {
        SettingsRow(command.title, detail: hotkeys.conflicts.contains(command.id) ? "This shortcut is used by another app" : command.subtitle.isEmpty ? nil : command.subtitle) {
            HotkeyRecorder(Binding(get: { hotkeys.binding(for: command) }, set: { hotkeys.bind(command, to: $0) }))
        }
    }
}

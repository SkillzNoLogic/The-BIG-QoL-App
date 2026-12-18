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
    @FocusState private var searchFocused: Bool
    private func onCount(_ c: FeatureCategory) -> Int { registry.features.filter { $0.info.category == c && $0.isRunning }.count }
    private var waitingForPermission: Bool { registry.features.contains { if case .needsPermission = $0.state { true } else { false } } }
    private func total(_ c: FeatureCategory) -> Int { registry.features.filter { $0.info.category == c }.count }

    var body: some View {
        // The walkthrough replaces the window's content rather than being a sheet: an open sheet makes macOS refuse to quit,
        // which would also block restarting after an update.
        Group {
            if !onboarded { SetupFlow { onboarded = true }.transition(.opacity) }
            else if nav.setup { PermissionSetupView { nav.setup = false }.frame(minWidth: 780, minHeight: 540).transition(.opacity.combined(with: .scale(scale: 0.98))) }
            else { main.transition(.opacity) }
        }
        .springAnimation(value: onboarded)
        .springAnimation(value: nav.setup)
    }

    private var main: some View {
        NavigationSplitView {
            List(selection: $nav.selection) {
                SidebarRow("Home", symbol: "house.fill", color: .accentColor).tag(Navigation.Item.home)
                Section("Areas") {
                    ForEach(FeatureCategory.allCases) { c in
                        SidebarRow(c.rawValue, symbol: c.icon, color: c.color, on: onCount(c), total: total(c))
                            .tag(Navigation.Item.category(c))
                    }
                }
                Section("App") {
                    SidebarRow("Permissions", symbol: "lock.shield.fill", color: .blue, alert: waitingForPermission).tag(Navigation.Item.permissions)
                    SidebarRow("Shortcuts", symbol: "command", color: .gray).tag(Navigation.Item.shortcuts)
                    SidebarRow("General", symbol: "gearshape.fill", color: .gray).tag(Navigation.Item.general)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { SidebarFooter(on: registry.features.filter(\.isRunning).count, total: registry.features.count) }
            .searchFocused($searchFocused)
            .onAppear { DispatchQueue.main.async { searchFocused = false } }
            .navigationSplitViewColumnWidth(min: 210, ideal: 232)
        } detail: {
            ZStack {
                detail
                    .id(pageKey)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 12)), removal: .opacity))
            }
            .springAnimation(value: pageKey)
            .scrollContentBackground(.hidden)
            .background { AmbientBackground(colors: ambient).animation(.easeInOut(duration: 0.8), value: ambientKey) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) { AppearanceButton() }
            }
        }
        .searchable(text: $query, placement: .sidebar, prompt: "Find a feature")
    }

    /// Identifies the page on screen, so switching pages animates.
    private var pageKey: String {
        if !query.isEmpty { return "search" }
        if let f = nav.feature { return "feature-\(f)" }
        return "\(nav.selection ?? .home)"
    }
    private var ambientKey: String { (nav.feature.flatMap { registry.feature($0)?.info.category.rawValue }) ?? "\(nav.selection ?? .home)" }

    /// The backdrop follows the area you are in.
    private var ambient: [Color] {
        let c: Color = {
            if let id = nav.feature, let f = registry.feature(id) { return f.info.category.color }
            if case .category(let c) = nav.selection ?? .home { return c.color }
            return .accentColor
        }()
        return [c, .indigo, c.mix(with: .purple, by: 0.5), .teal]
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
            Motion.animate { registry.setEnabled(feature, on) }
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
        Text(s).font(.caption2.weight(.semibold)).foregroundStyle(c)
            .padding(.horizontal, 7).padding(.vertical, 2).background(c.opacity(0.14), in: .capsule)
            .overlay(Capsule().strokeBorder(c.opacity(0.25), lineWidth: 0.5)).fixedSize()
    }
}

struct FeatureList: View {
    let title: String
    let features: [Feature]
    let open: (String) -> Void
    @ObservedObject private var registry = FeatureRegistry.shared
    @State private var filter = Filter.all
    enum Filter: Hashable { case all, on, off }
    private var shown: [Feature] {
        switch filter { case .all: features; case .on: features.filter(registry.isEnabled); case .off: features.filter { !registry.isEnabled($0) } }
    }
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                if features.count > 3 {
                    HStack {
                        GlassTabs(selection: $filter, items: [(.all, "All \(features.count)", nil), (.on, "On \(features.filter(registry.isEnabled).count)", "checkmark.circle"), (.off, "Off", "circle")])
                        Spacer()
                    }.padding(.bottom, 4)
                }
                if features.isEmpty { EmptyStateView("Nothing found", message: "Try another word, or browse the areas in the sidebar.", symbol: "magnifyingglass").padding(.top, 60) }
                else if shown.isEmpty { EmptyStateView(filter == .on ? "Nothing on here yet" : "Everything here is on", symbol: filter == .on ? "circle.dashed" : "checkmark.seal").padding(.top, 40) }
                ForEach(shown) { f in
                    HStack(spacing: 12) {
                        Button { open(f.id) } label: {
                            HStack(spacing: 12) {
                                IconTile(f.info.icon, color: f.info.category.color, size: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) { Text(f.info.title).fontWeight(.medium); Badges(info: f.info) }
                                    Text(f.info.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                                    StateLabel(feature: f)
                                }
                                Spacer(minLength: 0)
                            }.contentShape(.rect)
                        }.buttonStyle(.pressable)
                        FeatureToggle(feature: f)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .glassCard(radius: GlassStyle.card, interactive: true)
                    .hoverLift(1.006)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .springAnimation(value: filter)
            .padding(20).frame(maxWidth: 900).frame(maxWidth: .infinity)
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
                HStack(alignment: .center, spacing: 16) {
                    IconTile(feature.info.icon, color: feature.info.category.color, size: 60)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) { Text(feature.info.title).font(.largeTitle.bold()); Badges(info: feature.info) }
                        Text(feature.info.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        StateLabel(feature: feature)
                    }
                    Spacer()
                    FeatureToggle(feature: feature).controlSize(.large)
                }
                .padding(20)
                .glassCard(radius: GlassStyle.panel, tint: feature.info.category.color.opacity(0.35))
                if case .needsPermission(let missing) = feature.state {
                    SettingsGroup("Permission needed", footer: "The feature starts on its own once access is granted.") {
                        ForEach(missing) { p in SettingsRow(p.title) { Button("Allow…") { Permissions.shared.request(p) }.glassButtonStyle(prominent: true) } }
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
                            }.glassButtonStyle().disabled(!feature.hasCustomSettings)
                        }
                    }
                }
            }.padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
        .navigationTitle(feature.info.title)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: back) { Label(feature.info.category.rawValue, systemImage: "chevron.left") }
                    .labelStyle(.titleAndIcon).help("Back to \(feature.info.category.rawValue)").keyboardShortcut("[", modifiers: .command)
            }
        }
        .springAnimation(value: feature.isRunning)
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

/// One sidebar row. Built by hand rather than with `Label`, whose icon slot is narrower than an icon tile,
/// so tiles crowded the title.
private struct SidebarRow: View {
    let title: String, symbol: String, color: Color
    var on = 0, total = 0, alert = false
    init(_ title: String, symbol: String, color: Color, on: Int = 0, total: Int = 0, alert: Bool = false) {
        self.title = title; self.symbol = symbol; self.color = color; self.on = on; self.total = total; self.alert = alert
    }
    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol, color: color, size: 22, shadow: false)
            Text(title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if alert {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).imageScale(.small)
                    .help("A feature that is on is waiting for a permission")
            } else if on > 0 {
                Text("\(on)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .numericTransition()
                    .help("\(on) of \(total) features on")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(on > 0 ? "\(on) of \(total) on" : "")
    }
}

/// What is on at a glance, pinned under the sidebar list.
private struct SidebarFooter: View {
    let on: Int, total: Int
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(on > 0 ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
            Text(on > 0 ? "\(on) of \(total) features on" : "No features on yet")
                .font(.caption).foregroundStyle(.secondary).numericTransition()
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .overlay(alignment: .top) { Divider().opacity(0.5) }
    }
}

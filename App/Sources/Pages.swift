import SwiftUI
import QoLCore

struct HomeView: View {
    @ObservedObject private var registry = FeatureRegistry.shared
    @ObservedObject private var updater = Updater.shared
    private let favourites = ["notch", "launcher", "window-snap", "scroll-reverser", "display-control", "app-volume", "system-cleaner", "clipboard", "stay-awake"]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                hero
                let trouble = registry.features.filter { if case .off = $0.state { false } else { !$0.isRunning } }
                if !trouble.isEmpty {
                    SettingsGroup("Needs attention") {
                        ForEach(trouble) { f in
                            HStack(spacing: 12) {
                                IconTile(f.info.icon, color: f.info.category.color, size: 28)
                                VStack(alignment: .leading) { Text(f.info.title); StateLabel(feature: f) }
                                Spacer()
                                Button("Open") { Navigation.shared.open(feature: f.id) }.glassButtonStyle()
                            }
                        }
                    }
                }
                section("Popular")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], spacing: 14) {
                    ForEach(favourites.compactMap(registry.feature)) { f in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack { IconTile(f.info.icon, color: f.info.category.color, size: 40); Spacer(); FeatureToggle(feature: f) }
                            Button { Navigation.shared.open(feature: f.id) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.info.title).font(.headline)
                                    Text(f.info.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                            }.buttonStyle(.plain)
                        }
                        .padding(14).glassCard(radius: GlassStyle.card, interactive: true)
                    }
                }
                section("Browse")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                    ForEach(FeatureCategory.allCases) { c in
                        let all = registry.features.filter { $0.info.category == c }
                        Button { Navigation.shared.selection = .category(c) } label: {
                            HStack(spacing: 10) {
                                IconTile(c.icon, color: c.color, size: 30)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(c.rawValue).fontWeight(.medium).lineLimit(1)
                                    Text("\(all.filter(\.isRunning).count) of \(all.count) on").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }.padding(12).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .glassCard(radius: 16, interactive: true)
                    }
                }
            }.padding(28).frame(maxWidth: 980).frame(maxWidth: .infinity)
        }.navigationTitle("Home")
    }

    private var hero: some View {
        let on = registry.features.filter(\.isRunning).count
        return HStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 76, height: 76).shadow(color: .black.opacity(0.25), radius: 10, y: 5)
            VStack(alignment: .leading, spacing: 4) {
                Text("The BIG QoL App").font(.largeTitle.bold())
                Text("\(on) of \(registry.features.count) features on · version \(updater.currentText)").foregroundStyle(.secondary)
                if let r = updater.available {
                    Button("Update to \(r.version?.description ?? r.tag_name)") { Navigation.shared.selection = .general }.glassButtonStyle(prominent: true).padding(.top, 4)
                }
            }
            Spacer()
            Gauge(value: Double(on), in: 0...Double(max(registry.features.count, 1))) { Text("On") } currentValueLabel: { Text("\(on)").font(.title3.bold()) }
                .gaugeStyle(.accessoryCircularCapacity).tint(.accentColor).scaleEffect(1.25)
        }
        .padding(22)
        .glassCard(radius: GlassStyle.panel, tint: .accentColor.opacity(0.25))
    }
    private func section(_ t: String) -> some View { Text(t).font(.title3.bold()).padding(.leading, 4).padding(.top, 4) }
}

struct PermissionsView: View {
    @ObservedObject private var permissions = Permissions.shared
    @ObservedObject private var registry = FeatureRegistry.shared
    @State private var repairing: Permission?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SettingsGroup {
                    SettingsRow("Permission walkthrough", detail: "Goes through every permission your features need, one at a time, and checks each as you allow it.") {
                        Button("Start…") { Navigation.shared.setup = true }.glassButtonStyle(prominent: true)
                    }
                }
                if !permissions.pendingRelaunch.isEmpty {
                    SettingsGroup {
                        SettingsRow("Restart to finish", detail: "macOS applies \(permissions.pendingRelaunch.map(\.title).sorted().joined(separator: " and ")) after the app restarts.") {
                            Button("Restart Now") { permissions.relaunch() }.glassButtonStyle(prominent: true)
                        }
                    }
                }
                SettingsGroup(footer: "Nothing is asked for until you need it. If a switch is on in System Settings but this page says it isn't, it belongs to an older copy of the app: use Fix, or remove the app from that list and add it again.") {
                    ForEach(Permission.allCases.filter { p in registry.features.contains { $0.info.permissions.contains(p) } }) { p in
                        let users = registry.features.filter { $0.info.permissions.contains(p) }
                        SettingsRow("\(p.title)", detail: "Used by \(users.prefix(4).map(\.info.title).joined(separator: ", "))\(users.count > 4 ? " and \(users.count - 4) more" : "")") {
                            if permissions.isGranted(p) { Label("Allowed", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon).foregroundStyle(.green).fontWeight(.medium) }
                            else {
                                HStack {
                                    if p.managedInSettings {
                                        Button(repairing == p ? "Fixing…" : "Fix") { repairing = p; Task { _ = await permissions.repair(p); repairing = nil } }
                                            .disabled(repairing != nil).help("Clears an old entry left by a previous copy of the app, then asks again")
                                    }
                                    Button("Allow…") { permissions.request(p) }.glassButtonStyle(prominent: true)
                                }
                            }
                        }
                    }
                }
            }.padding(24)
        }
        .navigationTitle("Permissions")
        .onAppear { permissions.refresh() }
    }
}

struct ShortcutsView: View {
    @ObservedObject private var registry = FeatureRegistry.shared
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                let features = registry.features.filter { f in !f.commands.isEmpty && (f.isRunning || f.commands.contains(where: \.availableWhenOff)) }
                if features.isEmpty { ContentUnavailableView("No shortcuts yet", systemImage: "command", description: Text("Turn on a feature to give its actions a shortcut.")) }
                ForEach(features) { f in SettingsGroup(f.info.title) { ForEach(f.commands) { CommandRow(command: $0) } } }
            }.padding(24)
        }.navigationTitle("Shortcuts")
    }
}

struct GeneralView: View {
    @StateObject private var login = LoginItem()
    @ObservedObject private var registry = FeatureRegistry.shared
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                AppearanceSection()
                SettingsGroup("Startup") {
                    SettingsRow("Open at login") { Toggle("Open at login", isOn: bind(login, \.isOn)).toggleStyle(.switch) }
                    SettingsRow("Setup", detail: "Walks through starting sets, features, the look and permissions again. Nothing is turned off unless you untick it.") {
                        Button("Run Setup Again…") { Settings.defaults.set(false, forKey: "app.onboarded") }.glassButtonStyle()
                    }
                }
                SettingsGroup("Automation", footer: "Destructive actions never run from links. Example: qol://run/stay-awake.toggle") {
                    SettingsRow("URL scheme", detail: "Run any action from Shortcuts, scripts or Stream Deck") { Text("qol://run/<action>").textSelection(.enabled).monospaced() }
                }
                SettingsGroup("All features", footer: "Turning everything off puts back every system setting the features changed.") {
                    Button("Turn everything off") {
                        if confirm("Turn every feature off?", "Your settings are kept.", button: "Turn Off") { registry.features.forEach { registry.setEnabled($0, false) } }
                    }
                }
                UpdatesSection()
                SettingsGroup("About") {
                    Text("The BIG QoL App \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
                    Text("Presented by Falhoo").foregroundStyle(.secondary)
                }
            }.padding(24)
        }.navigationTitle("General")
    }
}


struct UpdatesSection: View {
    @ObservedObject private var u = Updater.shared
    var body: some View {
        SettingsGroup("Updates", footer: "Updates come from the project's GitHub releases. Each download is checked against its published checksum, and the app inside must be this app, newer, and correctly signed before it replaces this copy. The old copy goes to the Trash.") {
            SettingsRow("Version", detail: u.lastCheck.map { "Last checked \($0.formatted(.relative(presentation: .named)))" }) {
                HStack {
                    status
                    Button("Check Now") { Task { await u.check(userInitiated: true) } }.disabled(busy)
                }
            }
            if let r = u.available {
                SettingsRow("Version \(r.version?.description ?? r.tag_name) is available", detail: r.body.map { String($0.prefix(240)) }) {
                    HStack {
                        Button("Release Notes") { NSWorkspace.shared.open(r.html_url) }
                        Button("Skip") { u.skip() }.disabled(busy)
                        Button("Install and Restart") { Task { await u.install(r) } }.disabled(busy).keyboardShortcut(.defaultAction)
                    }
                }
            }
            SettingsRow("Check automatically", detail: "Shortly after opening and every six hours. Contacts api.github.com.") { Toggle("Check automatically", isOn: bind(u, \.automatic)).toggleStyle(.switch) }
            SettingsRow("Include betas") { Toggle("Include betas", isOn: bind(u, \.includeBetas)).toggleStyle(.switch) }
            SettingsRow("When an update is found", detail: "Install automatically downloads, checks and installs it, then restarts the app.") {
                Picker("When an update is found", selection: bind(u, \.mode)) { ForEach(Updater.Mode.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().frame(width: 190)
            }
        }
    }
    private var busy: Bool { switch u.phase { case .checking, .downloading, .installing: true; default: false } }
    @ViewBuilder private var status: some View {
        switch u.phase {
        case .idle: Text(u.currentText).foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.small)
        case .upToDate: Label("\(u.currentText) is the newest", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .available(let v): Label("\(v) available", systemImage: "arrow.down.circle.fill").foregroundStyle(.blue)
        case .downloading(let p): ProgressView(value: p).frame(width: 120)
        case .installing: Text("Installing…").foregroundStyle(.secondary)
        case .failed(let m): Text(m).foregroundStyle(.orange).lineLimit(2).frame(maxWidth: 260, alignment: .trailing)
        }
    }
}

struct AppearanceSection: View {
    @ObservedObject private var c = AppearanceController.shared
    var body: some View {
        SettingsGroup("Appearance", footer: "Changes fade over smoothly. Automatic follows your Mac's setting.") {
            SettingsRow("Look") {
                GlassTabs(selection: Binding(get: { c.mode }, set: { c.set($0) }),
                          items: AppearanceMode.allCases.map { ($0, $0.title, $0.symbol) })
            }
        }
    }
}

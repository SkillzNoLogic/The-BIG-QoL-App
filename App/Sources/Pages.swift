import SwiftUI
import QoLCore

struct HomeView: View {
    @ObservedObject private var registry = FeatureRegistry.shared
    private let favourites = ["notch", "launcher", "window-snap", "scroll-reverser", "display-control", "app-volume", "system-cleaner", "clipboard", "stay-awake"]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                let on = registry.features.filter(\.isRunning).count
                Text("\(on) of \(registry.features.count) features on").font(.title2.bold())
                let trouble = registry.features.filter { if case .off = $0.state { false } else { !$0.isRunning } }
                if !trouble.isEmpty {
                    SettingsGroup("Needs attention") {
                        ForEach(trouble) { f in
                            HStack { VStack(alignment: .leading) { Text(f.info.title); StateLabel(feature: f) }; Spacer(); Button("Open") { Navigation.shared.open(feature: f.id) } }
                        }
                    }
                }
                Text("Popular").font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
                    ForEach(favourites.compactMap(registry.feature)) { f in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack { Image(systemName: f.info.icon).font(.title2).foregroundStyle(.tint); Spacer(); FeatureToggle(feature: f) }
                            Button { Navigation.shared.open(feature: f.id) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.info.title).fontWeight(.medium)
                                    Text(f.info.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                            }.buttonStyle(.plain)
                        }.padding(12).background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
                    }
                }
            }.padding(24)
        }.navigationTitle("Home")
    }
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
                        Button("Start…") { Navigation.shared.setup = true }
                    }
                }
                if !permissions.pendingRelaunch.isEmpty {
                    SettingsGroup {
                        SettingsRow("Restart to finish", detail: "macOS applies \(permissions.pendingRelaunch.map(\.title).sorted().joined(separator: " and ")) after the app restarts.") {
                            Button("Restart Now") { permissions.relaunch() }
                        }
                    }
                }
                SettingsGroup(footer: "Nothing is asked for until you need it. If a switch is on in System Settings but this page says it isn't, it belongs to an older copy of the app: use Fix, or remove the app from that list and add it again.") {
                    ForEach(Permission.allCases.filter { p in registry.features.contains { $0.info.permissions.contains(p) } }) { p in
                        let users = registry.features.filter { $0.info.permissions.contains(p) }
                        SettingsRow(p.title, detail: "Used by \(users.prefix(4).map(\.info.title).joined(separator: ", "))\(users.count > 4 ? " and \(users.count - 4) more" : "")") {
                            if permissions.isGranted(p) { Label("Allowed", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon).foregroundStyle(.green) }
                            else {
                                HStack {
                                    if p.managedInSettings {
                                        Button(repairing == p ? "Fixing…" : "Fix") { repairing = p; Task { _ = await permissions.repair(p); repairing = nil } }
                                            .disabled(repairing != nil).help("Clears an old entry left by a previous copy of the app, then asks again")
                                    }
                                    Button("Allow…") { permissions.request(p) }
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
                SettingsGroup("Startup") { SettingsRow("Open at login") { Toggle("Open at login", isOn: bind(login, \.isOn)).toggleStyle(.switch) } }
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

struct OnboardingView: View {
    let done: () -> Void
    @ObservedObject private var registry = FeatureRegistry.shared
    @State private var chosen: Set<String> = []
    private let starters = ["notch", "launcher", "file-shelf", "scroll-reverser", "window-snap", "red-quits", "window-switcher", "dock-previews", "clipboard",
                            "instant-screenshots", "app-volume", "stay-awake", "display-control", "dmg-cleaner", "system-stats"]
    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Pick what you want to start with").font(.largeTitle.bold())
                Text("\(registry.features.count) features are built in. Everything else stays off until you turn it on.").foregroundStyle(.secondary)
            }.padding(.top, 36)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 10)], spacing: 10) {
                    ForEach(starters.compactMap(registry.feature)) { f in
                        let on = chosen.contains(f.id)
                        Button { if on { chosen.remove(f.id) } else { chosen.insert(f.id) } } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: f.info.icon).font(.title3).frame(width: 26).foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(f.info.title).fontWeight(.medium)
                                    Text(f.info.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                            }
                            .padding(12).contentShape(.rect)
                            .background(.quaternary.opacity(on ? 0.8 : 0.35), in: .rect(cornerRadius: 10))
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }.padding(.horizontal, 28)
            }
            HStack {
                Text("Next, a short walkthrough sets up the permissions they need.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Start") {
                    for id in starters { if let f = registry.feature(id), registry.isEnabled(f) != chosen.contains(id) { registry.setEnabled(f, chosen.contains(id)) } }
                    let needed = Permissions.shared.needed(by: registry.features.filter(registry.isEnabled))
                    done()
                    if needed.contains(where: { !Permissions.shared.isGranted($0) }) { Navigation.shared.setup = true }
                }.keyboardShortcut(.defaultAction).controlSize(.large)
            }.padding(.horizontal, 28).padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { chosen = Set(registry.features.filter(registry.isEnabled).map(\.id)).intersection(starters) }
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

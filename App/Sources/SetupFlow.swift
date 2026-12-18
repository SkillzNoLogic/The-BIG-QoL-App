import SwiftUI
import QoLCore

/// First-run setup: welcome, a starting set, fine-tuning, appearance, permissions, done. Also reachable from General.
struct SetupFlow: View {
    let done: () -> Void
    var start: Step = .welcome
    @ObservedObject private var registry = FeatureRegistry.shared
    @ObservedObject private var appearance = AppearanceController.shared
    @State private var step = Step.welcome
    @State private var forward = true
    @State private var preset = Preset.essentials
    @State private var chosen: Set<String> = []
    @State private var query = ""
    @State private var area: FeatureCategory?

    enum Step: Int, CaseIterable { case welcome, preset, features, appearance, permissions, finish
        var title: String { ["Welcome", "Start with", "Features", "Look", "Permissions", "Done"][rawValue] }
    }

    enum Preset: String, CaseIterable, Identifiable {
        case essentials, power, notch, minimal, custom
        var id: String { rawValue }
        var title: String { switch self { case .essentials: "Essentials"; case .power: "Power user"; case .notch: "Notch & media"; case .minimal: "Minimal"; case .custom: "Choose myself" } }
        var subtitle: String {
            switch self {
            case .essentials: "The notch, launcher, clipboard, window snapping and the everyday basics."
            case .power: "Essentials plus keyboard and mouse power tools, a window switcher and the cleaners."
            case .notch: "Turn the notch into a music, calendar, timer and file hub."
            case .minimal: "Just the launcher, clipboard and window snapping."
            case .custom: "Start with nothing and pick every feature yourself."
            }
        }
        var symbol: String { switch self { case .essentials: "star.fill"; case .power: "bolt.fill"; case .notch: "music.note"; case .minimal: "leaf.fill"; case .custom: "slider.horizontal.3" } }
        var color: Color { switch self { case .essentials: .blue; case .power: .orange; case .notch: .pink; case .minimal: .green; case .custom: .gray } }
        var features: [String] {
            let essentials = ["notch", "launcher", "clipboard", "window-snap", "scroll-reverser", "stay-awake", "instant-screenshots", "file-shelf", "system-stats", "red-quits"]
            switch self {
            case .essentials: return essentials
            case .power: return essentials + ["window-switcher", "hyper-key", "app-hotkeys", "mouse-buttons", "smooth-scroll", "dock-previews", "app-volume", "display-control",
                                              "snippets", "text-tools", "dmg-cleaner", "system-cleaner", "quit-guard", "radial-menu", "clean-url", "paste-plain"]
            case .notch: return ["notch", "now-playing", "lyrics", "file-shelf", "calendar-widget", "pomodoro", "notch-timers", "weather", "notch-hud", "quick-launch", "quick-toggles", "battery-live", "device-connect", "launcher"]
            case .minimal: return ["launcher", "clipboard", "window-snap"]
            case .custom: return []
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            progress.padding(.top, 22)
            ZStack {
                page
                    .id(step)
                    .transition(.asymmetric(insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                                            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            if step != .permissions { footer }
        }
        .frame(minWidth: 820, minHeight: 600)
        .background { AmbientBackground(colors: [preset.color, .indigo, .purple, .teal]) }
        .springAnimation(value: step)
        .onAppear { step = start; chosen = Set(registry.features.filter(registry.isEnabled).map(\.id)); if !chosen.isEmpty { preset = .custom } }
    }

    // MARK: Progress

    private var progress: some View {
        HStack(spacing: 8) {
            ForEach(Step.allCases, id: \.self) { s in
                Capsule().fill(s.rawValue <= step.rawValue ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary))
                    .frame(width: s == step ? 26 : 8, height: 8)
            }
        }
        .springAnimation(value: step)
        .accessibilityElement().accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count): \(step.title)")
    }

    private var footer: some View {
        HStack {
            if step != .welcome && step != .finish {
                Button { go(-1) } label: { Label("Back", systemImage: "chevron.left") }.glassButtonStyle().controlSize(.large)
            }
            Spacer()
            if step == .features { Text("\(chosen.count) selected").foregroundStyle(.secondary).numericTransition().springAnimation(value: chosen.count) }
            Button { primary() } label: {
                Text(primaryTitle).frame(minWidth: 110)
            }
            .glassButtonStyle(prominent: true).controlSize(.extraLarge).keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 32).padding(.bottom, 26).padding(.top, 10)
    }
    private var primaryTitle: String {
        switch step { case .welcome: "Get Started"; case .finish: "Open The BIG QoL App"; case .features: chosen.isEmpty ? "Skip" : "Turn On \(chosen.count)"; default: "Continue" }
    }

    private func go(_ d: Int) {
        guard let next = Step(rawValue: step.rawValue + d) else { return }
        forward = d > 0
        Motion.animate { step = next }
    }
    private func primary() {
        switch step {
        case .preset:
            if preset != .custom { chosen = Set(preset.features).intersection(Set(registry.features.map(\.id))) }
            go(1)
        case .features:
            for f in registry.features where registry.isEnabled(f) != chosen.contains(f.id) {
                if chosen.contains(f.id), f.info.risk == .dangerous { continue } // never switch on security-lowering features from setup
                registry.setEnabled(f, chosen.contains(f.id))
            }
            go(1)
        case .finish: done()
        default: go(1)
        }
    }

    // MARK: Pages

    @ViewBuilder private var page: some View {
        switch step {
        case .welcome: welcome
        case .preset: presets
        case .features: featurePicker
        case .appearance: appearancePage
        case .permissions: PermissionSetupView { go(1) }
        case .finish: finish
        }
    }

    private var welcome: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 120, height: 120)
                .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
                .symbolEffect(.bounce, value: step)
            Text("The BIG QoL App").font(.system(size: 40, weight: .bold))
            Text("\(registry.features.count) quality-of-life features for your Mac, in one place.").font(.title3).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                point("square.grid.2x2.fill", .blue, "Pick what you want", "Everything starts off. Turn on only what helps you.")
                point("lock.shield.fill", .green, "Private by default", "No accounts, no tracking. Network only for features that need it.")
                point("arrow.uturn.backward.circle.fill", .orange, "Easy to undo", "Turning a feature off puts your Mac back as it was.")
            }.padding(.top, 14).padding(.horizontal, 40)
            Spacer()
        }
    }
    private func point(_ symbol: String, _ color: Color, _ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            IconTile(symbol, color: color, size: 34)
            Text(title).font(.headline)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16).glassCard()
    }

    private var presets: some View {
        VStack(spacing: 16) {
            header("How do you want to start?", "You can change everything later.")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 14)], spacing: 14) {
                ForEach(Preset.allCases) { p in
                    let on = preset == p
                    Button { Motion.animate { preset = p } } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack { IconTile(p.symbol, color: p.color, size: 40); Spacer()
                                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title2).foregroundStyle(on ? AnyShapeStyle(p.color) : AnyShapeStyle(.tertiary))
                                    .contentTransition(.symbolEffect(.replace)) }
                            Text(p.title).font(.headline)
                            Text(p.subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if !p.features.isEmpty { Text("\(p.features.count) features").font(.caption).foregroundStyle(.tertiary) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading).padding(16)
                        .glassCard(tint: on ? p.color.opacity(0.4) : nil, interactive: true)
                        .overlay(RoundedRectangle(cornerRadius: GlassStyle.card, style: .continuous).strokeBorder(p.color.opacity(on ? 0.8 : 0), lineWidth: 2))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.pressable).hoverLift()
                }
            }.padding(.horizontal, 40)
            Spacer()
        }
    }

    private var featurePicker: some View {
        VStack(spacing: 14) {
            header("Fine-tune", "Tap to turn features on or off. Features that lower security are never turned on here.")
            HStack(spacing: 10) {
                GlassSearchField("Search \(registry.features.count) features", text: $query).frame(maxWidth: 300)
                Menu {
                    Button("All areas") { area = nil }
                    Divider()
                    ForEach(FeatureCategory.allCases) { c in Button { area = c } label: { Label(c.rawValue, systemImage: c.icon) } }
                } label: { Label(area?.rawValue ?? "All areas", systemImage: area?.icon ?? "square.grid.2x2") }
                .menuStyle(.button).glassButtonStyle().fixedSize()
                Spacer()
                Button("Select none") { Motion.animate { chosen.removeAll() } }.glassButtonStyle()
            }.padding(.horizontal, 40)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(FeatureCategory.allCases.filter { area == nil || $0 == area }) { c in
                        let list = registry.features.filter { $0.info.category == c && matches($0) }
                        if !list.isEmpty {
                            SectionHeader(c.rawValue, symbol: c.icon) { Text("\(list.filter { chosen.contains($0.id) }.count) on").font(.caption).foregroundStyle(.secondary) }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 10)], spacing: 10) {
                                ForEach(list) { f in tile(f) }
                            }
                        }
                    }
                    if registry.features.allSatisfy({ !matches($0) }) { EmptyStateView("No features match", symbol: "magnifyingglass") }
                }.padding(.horizontal, 40).padding(.bottom, 10)
            }
        }
    }
    private func matches(_ f: Feature) -> Bool {
        query.isEmpty || "\(f.info.title) \(f.info.summary) \(f.info.keywords.joined(separator: " "))".lowercased().contains(query.lowercased())
    }
    private func tile(_ f: Feature) -> some View {
        let on = chosen.contains(f.id), blocked = f.info.risk == .dangerous
        return Button { Motion.animate { if on { chosen.remove(f.id) } else if !blocked { chosen.insert(f.id) } } } label: {
            HStack(alignment: .top, spacing: 10) {
                IconTile(f.info.icon, color: f.info.category.color, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) { Text(f.info.title).fontWeight(.medium); if blocked { GlassBadge("Turn on later", color: .red) } }
                    Text(f.info.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(on ? AnyShapeStyle(f.info.category.color) : AnyShapeStyle(.tertiary))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(12).contentShape(.rect)
            .glassCard(radius: 16, tint: on ? f.info.category.color.opacity(0.35) : nil, interactive: true)
            .opacity(blocked ? 0.6 : 1)
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var appearancePage: some View {
        VStack(spacing: 18) {
            header("Choose a look", "Light, dark, or follow your Mac. You can switch any time with the button in the window's toolbar.")
            HStack(spacing: 18) {
                ForEach(AppearanceMode.allCases, id: \.self) { m in
                    let on = appearance.mode == m
                    Button { appearance.set(m) } label: {
                        VStack(spacing: 12) {
                            preview(m).frame(width: 190, height: 120)
                            Label(m.title, systemImage: m.symbol).font(.headline)
                        }
                        .padding(14)
                        .glassCard(tint: on ? Color.accentColor.opacity(0.35) : nil, interactive: true)
                        .overlay(RoundedRectangle(cornerRadius: GlassStyle.card, style: .continuous).strokeBorder(Color.accentColor.opacity(on ? 0.9 : 0), lineWidth: 2))
                    }
                    .buttonStyle(.pressable).hoverLift()
                }
            }
            Spacer()
        }
    }
    private func preview(_ m: AppearanceMode) -> some View {
        let dark: [Color] = [Color(white: 0.12), Color(white: 0.2)], light: [Color] = [Color(white: 0.97), Color(white: 0.88)]
        return ZStack {
            switch m {
            case .light: LinearGradient(colors: light, startPoint: .top, endPoint: .bottom)
            case .dark: LinearGradient(colors: dark, startPoint: .top, endPoint: .bottom)
            case .system: HStack(spacing: 0) { LinearGradient(colors: light, startPoint: .top, endPoint: .bottom); LinearGradient(colors: dark, startPoint: .top, endPoint: .bottom) }
            }
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor).frame(width: 60, height: 8)
                RoundedRectangle(cornerRadius: 4).fill(.gray.opacity(0.5)).frame(width: 110, height: 6)
                RoundedRectangle(cornerRadius: 4).fill(.gray.opacity(0.35)).frame(width: 90, height: 6)
            }.padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.2)))
    }

    private var finish: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.seal.fill").font(.system(size: 72)).foregroundStyle(.green).symbolEffect(.bounce, value: step)
            Text("You're all set").font(.system(size: 34, weight: .bold))
            Text("\(registry.features.filter(registry.isEnabled).count) features are on.").font(.title3).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                point("command", .purple, "Open the launcher", "Press ⌥Space anywhere to find apps, files and every command.")
                point("rectangle.topthird.inset.filled", .gray, "Hover the notch", "Rest the pointer at the top centre of the screen.")
                point("menubar.rectangle", .blue, "Menu bar", "The wand icon in the menu bar opens settings and quick actions.")
            }.padding(.horizontal, 40).padding(.top, 8)
            Spacer()
        }
    }

    private func header(_ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 30, weight: .bold))
            Text(subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(.top, 24).padding(.horizontal, 40)
    }
}

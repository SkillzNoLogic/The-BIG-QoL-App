import AppKit
import SwiftUI
import UniformTypeIdentifiers
import QoLCore

// MARK: - The wheel

/// An annular sector, angles clockwise from 12 o'clock.
struct RadialSector: Shape {
    var start: Double, end: Double, inner: CGFloat
    func path(in r: CGRect) -> Path {
        let c = CGPoint(x: r.midX, y: r.midY), outer = min(r.width, r.height) / 2
        // SwiftUI angles run clockwise from 3 o'clock in a y-down view.
        let a0 = Angle.degrees(start - 90), a1 = Angle.degrees(end - 90)
        var p = Path()
        p.addArc(center: c, radius: outer, startAngle: a0, endAngle: a1, clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: a1, endAngle: a0, clockwise: true)
        p.closeSubpath()
        return p
    }
}

struct RadialSliceIcon: View {
    let slice: RadialSlice
    let icons: RadialIcons
    var size: CGFloat = 24
    var body: some View {
        Group {
            if let img = appImage { Image(nsImage: img).resizable().interpolation(.high) }
            else { Image(systemName: symbol).resizable().scaledToFit().fontWeight(.medium) }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
    private var appImage: NSImage? {
        switch slice.icon {
        case .app(let id)?: return icons.app(id)
        case .symbol?: return nil
        case nil: if case .app(let id) = slice.action { return icons.app(id) }; return nil
        }
    }
    private var symbol: String {
        if case .symbol(let s)? = slice.icon, NSImage(systemSymbolName: s, accessibilityDescription: nil) != nil { return s }
        if case .command(let id) = slice.action, let c = FeatureRegistry.shared.commands.first(where: { $0.id == id }) { return c.icon }
        return slice.action.kind.symbol
    }
}

/// Draws one level of the menu. Pure drawing: input is handled by the feature through EventHub.
struct RadialWheel: View {
    let slices: [RadialSlice]
    let selected: Int?
    let title: String
    let depth: Int
    let radius: CGFloat
    let icons: RadialIcons
    var style = RadialStyle()

    var body: some View {
        let n = RadialGeometry.segments(slices.count), w = 360 / Double(n), inner = radius * style.innerFraction
        let iconSize = min(30, max(18, radius * 0.2)), ring = (radius + inner) / 2
        let tint = style.highlight.with(alpha: 1).color
        ZStack {
            // The wheel itself: one glass piece per slice and a hub, blended in one container on macOS 26.
            ZStack {
                ForEach(0..<n, id: \.self) { i in
                    let mid = RadialGeometry.centre(of: i, segments: n)
                    let sector = RadialSector(start: mid - w / 2 + 0.8, end: mid + w / 2 - 0.8, inner: inner + 3)
                    sector.fill(i == selected ? tint.opacity(0.7) : .clear)
                        .glassSurface(sector, tint: i == selected ? tint : nil)
                        .opacity(i < slices.count ? 1 : 0.45)
                }
                Circle().fill(.clear).frame(width: max(0, (inner - 3) * 2), height: max(0, (inner - 3) * 2))
                    .glassSurface(Circle())
            }
            .glassGroup(spacing: 0)
            ForEach(0..<n, id: \.self) { i in
                let mid = RadialGeometry.centre(of: i, segments: n)
                if i < slices.count {
                    let s = slices[i], rad = mid * .pi / 180
                    VStack(spacing: 2) {
                        RadialSliceIcon(slice: s, icons: icons, size: iconSize)
                        if style.labels.shows(segments: n, radius: radius) {
                            Text(s.label).font(.system(size: max(9, radius * 0.085), weight: .medium)).lineLimit(1).frame(maxWidth: radius * 0.55)
                        }
                    }
                    .foregroundStyle(i == selected ? Color.white : Color.primary)
                    .shadow(color: i == selected ? .black.opacity(0.25) : .clear, radius: 1.5, y: 0.5)
                    .scaleEffect(i == selected ? 1.08 : 1)
                    .overlay(alignment: .topTrailing) {
                        if s.submenu != nil {
                            Image(systemName: "chevron.right.circle.fill").font(.system(size: 9)).symbolRenderingMode(.hierarchical)
                                .offset(x: 6, y: -4).foregroundStyle(i == selected ? Color.white : Color.secondary)
                        }
                    }
                    .offset(x: ring * sin(rad), y: -ring * cos(rad))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(i < 9 ? "\(i + 1). " : "")\(s.label)")
                    .accessibilityAddTraits(i == selected ? [.isButton, .isSelected] : .isButton)
                }
            }
            if style.showCentre {
                VStack(spacing: 2) {
                    if depth > 1 { Image(systemName: "chevron.left.circle.fill").font(.caption).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary) }
                    Text(centreText).font(.system(size: max(9, radius * 0.08), weight: .semibold)).multilineTextAlignment(.center).lineLimit(2)
                }.frame(width: inner * 1.7).accessibilityHidden(true)
            }
        }
        .frame(width: radius * 2, height: radius * 2)
        .opacity(style.opacity)
        .shadow(color: .black.opacity(style.shadow ? 0.22 : 0), radius: 14, y: 5)
        .springAnimation(value: selected)
    }
    private var centreText: String {
        if let selected, slices.indices.contains(selected) { return slices[selected].label }
        return title
    }
}

struct RadialPanelView: View {
    @ObservedObject var f: RadialMenuFeature
    @State private var shown = false
    var body: some View {
        ZStack {
            if let n = f.nav {
                VStack(spacing: 0) {
                    RadialWheel(slices: n.slices, selected: n.selected, title: n.level.title, depth: n.depth, radius: f.radius, icons: f.icons, style: f.style)
                }
                .scaleEffect(shown ? 1 : 0.88).opacity(shown ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if f.animate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { withAnimation(Motion.snappy) { shown = true } } else { shown = true }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Radial menu")
    }
}

// MARK: - Settings

struct RadialSettings: View {
    @ObservedObject var f: RadialMenuFeature
    /// Index into `allProfiles`: 0 is the default profile.
    @State private var profileIndex = 0
    /// Indices of the submenu slices being edited, from the top.
    @State private var path: [Int] = []
    @State private var editing: UUID?
    @State private var message: String?

    @Namespace private var ns

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Open", footer: "Hold the shortcut, point and let go; or tap it, then click or use the keys (arrows, ⇥, 1–9, ⎋ goes back).") {
                SettingsRow("Keyboard shortcut") {
                    HotkeyRecorder(Binding(get: { HotkeyCenter.shared.binding(for: f.showCommand) },
                                           set: { HotkeyCenter.shared.bind(f.showCommand, to: $0); f.objectWillChange.send() }))
                }
                SettingsRow("Mouse button", detail: "The chosen button no longer reaches apps, except those listed under Apps.") {
                    Picker("Mouse", selection: Binding(get: { f.mouseTrigger }, set: { f.mouseTrigger = $0; f.applyMouseTrigger() })) {
                        ForEach(RadialMouseTrigger.allCases) { Text($0.title).tag($0) }
                    }.frame(width: 220)
                }
                if f.mouseTrigger == .modifierRightClick {
                    SettingsRow("Modifier") {
                        Picker("Modifier", selection: $f.modifier) { ForEach(ModifierChoice.allCases) { Text($0.title).tag($0) } }.frame(width: 120)
                    }
                    .rowTransition()
                }
                TabsRow("Opens", value: $f.placement, options: RadialPlacement.allCases, label: { $0 == .pointer ? "At the pointer" : "Centre" },
                        symbol: { $0 == .pointer ? "cursorarrow" : "rectangle.center.inset.filled" })
            }
            .springAnimation(value: f.mouseTrigger)
            slicesGroup
            if profileIndex > 0 { profileGroup.transition(.opacity) }
            SettingsGroup("Appearance", footer: "The centre hole cancels: letting go there runs nothing.") {
                DetailSlider("Size", value: $f.size, in: 0.6...2) { "\(Int($0 * 100))%" }
                DetailSlider("Centre hole", value: $f.innerFraction, in: 0.15...0.5) { "\(Int($0 * 100))%" }
                ColorRow("Highlight", value: $f.highlight, supportsOpacity: false)
                TabsRow("Slice names", value: $f.labels, options: RadialLabels.allCases, label: { $0 == .automatic ? "Automatic" : $0.title })
                ToggleRow("Name in the centre", isOn: $f.showCentre)
                DetailSlider("Opacity", value: $f.opacity, in: 0.4...1) { "\(Int($0 * 100))%" }
                ToggleRow("Shadow", isOn: $f.shadow)
                ToggleRow("Animate opening", isOn: $f.animate)
            }
            if f.mouseTrigger != .off { AppListEditor("Apps where the mouse button works as usual", apps: $f.mouseIgnored).transition(.opacity) }
            SettingsGroup("Advanced", footer: "Export saves every profile as a JSON file. Importing replaces all profiles.") {
                DetailSlider("Tap or hold", detail: "Shorter presses count as a tap and leave the wheel open.", value: $f.tapTime, in: 0.15...0.8) { String(format: "%.2f s", $0) }
                ToggleRow("Scroll to move round", isOn: $f.scrollSelects)
                SoundRow("Sound when a slice runs", value: $f.sound)
                HStack {
                    Button("Export…", systemImage: "square.and.arrow.up", action: export)
                    Button("Import…", systemImage: "square.and.arrow.down", action: importFile)
                    Spacer()
                    Button("Start Over", systemImage: "arrow.counterclockwise", role: .destructive) {
                        if confirm("Replace every profile with the starter wheel?", "Your slices and profiles will be lost unless you export them first.", button: "Replace") {
                            Motion.animate { f.config = .starter; profileIndex = 0; path = [] }
                        }
                    }
                }
                .labelStyle(.titleAndIcon)
                if let message {
                    let failed = message.hasPrefix("Could not")
                    StatusStrip(message, symbol: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", color: failed ? .red : .green) {
                        GlassIconButton("xmark", "Dismiss") { Motion.animate { self.message = nil } }
                    }
                }
            }
            .springAnimation(value: message)
        }
        .springAnimation(value: profileIndex)
        .springAnimation(value: f.mouseTrigger != .off)
        .onChange(of: profileIndex) { path = []; editing = nil }
    }

    // MARK: Profiles

    private var profile: Binding<RadialProfile> {
        Binding(get: {
            let all = f.config.allProfiles
            return all[min(profileIndex, all.count - 1)]
        }, set: { p in
            if profileIndex == 0 { f.config.defaultProfile = p }
            else if f.config.appProfiles.indices.contains(profileIndex - 1) { f.config.appProfiles[profileIndex - 1] = p }
        })
    }

    /// Which profile is being edited; shown in the header of the slice editor.
    private var profilePicker: some View {
        Menu {
            Picker("Profile", selection: $profileIndex) {
                ForEach(Array(f.config.allProfiles.enumerated()), id: \.offset) { i, p in Text(p.name).tag(i) }
            }.pickerStyle(.inline)
            Divider()
            Button("New Profile for an App…", systemImage: "plus") { newProfile() }
        } label: {
            Label(profile.wrappedValue.name, systemImage: profileIndex == 0 ? "circle.grid.cross" : "app.badge")
        }
        .fixedSize().accessibilityLabel("Profile")
        .help("The wheel follows the frontmost app. Apps without their own profile use Default.")
    }

    /// Name and apps of an app profile.
    private var profileGroup: some View {
        SettingsGroup("Profile “\(profile.wrappedValue.name)”", footer: "The wheel follows the frontmost app. Apps without their own profile use Default.") {
            SettingsRow("Name") { TextField("Name", text: profile.name).frame(width: 220) }
            let apps = profile.wrappedValue.apps
            if apps.isEmpty { EmptyRow("No apps: this profile is never used", symbol: "app.dashed") }
            ForEach(apps, id: \.self) { id in
                HStack {
                    AppIcon(bundleID: id); Text(AppNames.name(id)); Spacer()
                    RemoveButton("Remove \(AppNames.name(id))") { profile.wrappedValue.apps.removeAll { $0 == id } }
                }
                .rowTransition()
            }
            HStack {
                AddAppButton(title: "Add App to Profile…") { id in if !profile.wrappedValue.apps.contains(id) { profile.wrappedValue.apps.append(id) } }
                Spacer()
                Button("Delete Profile", systemImage: "trash", role: .destructive) {
                    let i = profileIndex - 1
                    guard f.config.appProfiles.indices.contains(i),
                          confirm("Delete the profile “\(f.config.appProfiles[i].name)”?", "Its apps will use the Default wheel.", button: "Delete") else { return }
                    Motion.animate { profileIndex = 0; f.config.appProfiles.remove(at: i) }
                }.labelStyle(.titleAndIcon)
            }
        }
        .springAnimation(value: profile.wrappedValue.apps)
    }

    private func newProfile() {
        guard let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier else { return }
        var p = RadialProfile(name: AppNames.name(id), apps: [id], slices: f.config.defaultProfile.slices)
        p.slices = p.slices.map { var s = $0; s.id = UUID(); return s }
        Motion.animate { f.config.appProfiles.append(p); profileIndex = f.config.appProfiles.count }
    }

    // MARK: Slices

    /// The slices of the level being edited.
    private var level: Binding<[RadialSlice]> {
        Binding(get: { Self.slices(in: profile.wrappedValue.slices, at: path) },
                set: { new in var p = profile.wrappedValue; p.slices = Self.replacing(p.slices, at: path, with: new); profile.wrappedValue = p })
    }
    static func slices(in top: [RadialSlice], at path: [Int]) -> [RadialSlice] {
        var s = top
        for i in path { guard s.indices.contains(i), let inner = s[i].submenu else { return [] }; s = inner }
        return s
    }
    static func replacing(_ top: [RadialSlice], at path: [Int], with new: [RadialSlice]) -> [RadialSlice] {
        guard let first = path.first else { return new }
        guard top.indices.contains(first), let inner = top[first].submenu else { return top }
        var out = top
        out[first].action = .submenu(replacing(inner, at: Array(path.dropFirst()), with: new))
        return out
    }

    private var slicesGroup: some View {
        let items = level.wrappedValue
        return VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Slices", symbol: "circle.circle") { profilePicker }
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 8) {
                        RadialWheel(slices: items, selected: items.firstIndex { $0.id == editing }, title: breadcrumb.last ?? "", depth: path.count + 1, radius: 90, icons: f.icons, style: f.style)
                            .padding(6)
                        HStack(spacing: 3) {
                            Text("\(items.count)").monospacedDigit().numericTransition()
                            Text("of \(RadialConfig.maxSlices) slices")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if !path.isEmpty {
                            HStack(spacing: 6) {
                                GlassIconButton("chevron.left", "Back") { Motion.animate { path.removeLast(); editing = nil } }
                                Text(breadcrumb.joined(separator: " › ")).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.head)
                            }
                            .padding(.bottom, 4)
                            .motionTransition(.move(edge: .leading).combined(with: .opacity))
                        }
                        if items.isEmpty {
                            EmptyStateView("No slices yet", message: "Add a slice to fill this wheel.", symbol: "circle.dashed", action: ("Add Slice", add))
                                .padding(-12).transition(.opacity)
                        } else {
                            ForEach(Array(items.enumerated()), id: \.element.id) { i, s in row(i, s, count: items.count).rowTransition() }
                            Button { add() } label: { Label("Add Slice", systemImage: "plus").labelStyle(.titleAndIcon) }
                                .glassButtonStyle(prominent: true).disabled(items.count >= RadialConfig.maxSlices).padding(.top, 4)
                        }
                    }
                }
                if let id = editing, let i = items.firstIndex(where: { $0.id == id }) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            RadialSliceIcon(slice: items[i], icons: f.icons, size: 18)
                            Text(items[i].label.isEmpty ? "Untitled" : items[i].label).font(.headline).lineLimit(1)
                            Spacer()
                            GlassIconButton("checkmark", "Done editing", size: .small) { Motion.animate { editing = nil } }
                        }
                        RadialSliceEditor(slice: Binding(get: { level.wrappedValue.indices.contains(i) ? level.wrappedValue[i] : items[i] },
                                                         set: { var l = level.wrappedValue; if l.indices.contains(i) { l[i] = $0; level.wrappedValue = l } }),
                                          canNest: path.count + 1 < RadialConfig.maxDepth, icons: f.icons,
                                          openSubmenu: { Motion.animate { path.append(i); editing = nil } })
                    }
                    .padding(14)
                    .glassCard(radius: GlassStyle.control + 2, tint: .accentColor.opacity(0.35))
                    .motionTransition(.move(edge: .bottom).combined(with: .opacity))
                    .id(id)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .glassCard()
            Text("Up to \(RadialConfig.maxSlices) slices per wheel; fewer than \(RadialConfig.minSegments) leave empty places. Destructive commands ask first.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
        }
        .springAnimation(value: items.map(\.id))
        .springAnimation(value: path)
        .springAnimation(value: editing)
    }

    private var breadcrumb: [String] {
        var names = [profile.wrappedValue.name], s = profile.wrappedValue.slices
        for i in path { guard s.indices.contains(i) else { break }; names.append(s[i].label); s = s[i].submenu ?? [] }
        return names
    }

    private func row(_ i: Int, _ s: RadialSlice, count: Int) -> some View {
        let on = editing == s.id
        return HStack(spacing: 6) {
            Button { Motion.animate { editing = on ? nil : s.id } } label: {
                HStack(spacing: 6) {
                    Text("\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 16).numericTransition()
                    RadialSliceIcon(slice: s, icons: f.icons, size: 16)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(s.label.isEmpty ? "Untitled" : s.label).lineLimit(1)
                        Text(s.action.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    if s.submenu != nil { Image(systemName: "chevron.right.circle.fill").foregroundStyle(.secondary).accessibilityLabel("Submenu") }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("Edit \(s.label)").accessibilityAddTraits(on ? .isSelected : [])
            HStack(spacing: 4) {
                GlassIconButton("arrow.up", "Move \(s.label) up", size: .mini) { move(i, -1) }.disabled(i == 0)
                GlassIconButton("arrow.down", "Move \(s.label) down", size: .mini) { move(i, 1) }.disabled(i == count - 1)
                RemoveButton("Remove \(s.label)", size: .mini) {
                    var l = level.wrappedValue; l.remove(at: i); level.wrappedValue = l; if on { editing = nil }
                }
            }
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .selectionGlass(on, tint: .accentColor, radius: GlassStyle.control, stroke: false, in: ns, id: "slice")
        .hoverLift(1.01)
    }

    private func move(_ i: Int, _ d: Int) {
        var l = level.wrappedValue; let j = i + d
        guard l.indices.contains(i), l.indices.contains(j) else { return }
        l.swapAt(i, j); level.wrappedValue = l
    }
    private func add() {
        var l = level.wrappedValue
        guard l.count < RadialConfig.maxSlices else { return }
        let s = RadialSlice("New Slice", icon: .symbol("star"), .url("https://www.apple.com"))
        l.append(s); level.wrappedValue = l; editing = s.id
    }

    // MARK: Import / export

    private func export() {
        let p = NSSavePanel(); p.allowedContentTypes = [.json]; p.nameFieldStringValue = "Radial Menu.json"
        NSApp.activate()
        guard p.runModal() == .OK, let u = p.url else { return }
        do {
            let data = try f.config.exportJSON()
            offMain({ () -> String? in
                do { try data.write(to: u, options: .atomic); return nil } catch { return error.localizedDescription }
            }) { err in message = err.map { "Could not export: \($0)" } ?? "Exported to \(u.lastPathComponent)." }
        } catch { message = "Could not export: \(error.localizedDescription)" }
    }
    private func importFile() {
        let p = NSOpenPanel(); p.allowedContentTypes = [.json]; p.allowsMultipleSelection = false
        NSApp.activate()
        guard p.runModal() == .OK, let u = p.url else { return }
        offMain({ () -> Result<RadialConfig.Imported, Error> in
            Result {
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= 1_000_000 else { throw FeatureError("This file is too large to be a radial menu.") }
                return try RadialConfig.importJSON(Data(contentsOf: u))
            }
        }) { r in
            switch r {
            case .success(let i):
                f.config = i.config; profileIndex = 0; path = []; editing = nil
                message = (["Imported \(i.config.allProfiles.count) profile\(i.config.allProfiles.count == 1 ? "" : "s")."] + i.warnings).joined(separator: " ")
            case .failure(let e): message = "Could not import: \(e.localizedDescription)"
            }
        }
    }
}

struct RadialSliceEditor: View {
    @Binding var slice: RadialSlice
    let canNest: Bool
    let icons: RadialIcons
    let openSubmenu: () -> Void
    @State private var shortcuts: [String]?
    @State private var loadingShortcuts = false

    private enum IconChoice: String, CaseIterable, Identifiable { case automatic, symbol, app; var id: String { rawValue } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsRow("Label") { TextField("Label", text: $slice.label).frame(width: 240) }
            SettingsRow("Action") {
                Picker("Action", selection: Binding(get: { slice.action.kind }, set: { k in if k != slice.action.kind { slice.action = k.blank } })) {
                    ForEach(RadialAction.Kind.allCases.filter { canNest || $0 != .submenu || slice.action.kind == .submenu }) { Text($0.title).tag($0) }
                }.frame(width: 240)
            }
            actionFields
            iconFields
        }
        .springAnimation(value: slice.action.kind)
        .springAnimation(value: slice.icon == nil)
    }

    @ViewBuilder private var actionFields: some View {
        switch slice.action {
        case .app(let id):
            SettingsRow("App", detail: id.isEmpty ? nil : id) {
                HStack {
                    if !id.isEmpty { AppIcon(bundleID: id); Text(AppNames.name(id)) }
                    AddAppButton(title: "Choose…") { new in
                        slice.action = .app(bundleID: new)
                        if slice.label.isEmpty || slice.label == "New Slice" { slice.label = AppNames.name(new) }
                    }
                }
            }
        case .file(let path):
            SettingsRow("File or folder", detail: path.isEmpty ? nil : (path as NSString).abbreviatingWithTildeInPath) {
                Button("Choose…") {
                    let p = NSOpenPanel(); p.canChooseFiles = true; p.canChooseDirectories = true; p.prompt = "Choose"
                    NSApp.activate()
                    if p.runModal() == .OK, let u = p.url {
                        slice.action = .file(path: u.path)
                        if slice.label.isEmpty || slice.label == "New Slice" { slice.label = FileManager.default.displayName(atPath: u.path) }
                    }
                }
            }
        case .url(let s):
            SettingsRow("Link", detail: !s.isEmpty && RadialAction.normalizedURL(s) == nil ? "This is not a link that can be opened." : nil) {
                TextField("https://…", text: Binding(get: { s }, set: { slice.action = .url($0) })).frame(width: 240)
            }
        case .command(let id):
            let all = RadialCommandGate.choices(FeatureRegistry.shared.commands.map { .init(id: $0.id, title: $0.title, isDestructive: $0.isDestructive) })
            SettingsRow("Command", detail: id.isEmpty ? "Only commands of features that are on are listed." :
                            all.contains { $0.id == id } ? (all.first { $0.id == id }!.isDestructive ? "Asks for confirmation every time it runs." : id)
                            : "\(id) is not available now. Turn on its feature.") {
                Picker("Command", selection: Binding(get: { id }, set: { new in
                    slice.action = .command(id: new)
                    if let c = all.first(where: { $0.id == new }), slice.label.isEmpty || slice.label == "New Slice" { slice.label = c.title }
                })) {
                    Text("Choose…").tag("")
                    if !id.isEmpty, !all.contains(where: { $0.id == id }) { Text(id).tag(id) }
                    ForEach(all, id: \.id) { c in Text(c.isDestructive ? "\(c.title) (asks first)" : c.title).tag(c.id) }
                }.frame(width: 240)
            }
        case .keys(let k):
            SettingsRow("Shortcut", detail: "Sent to the frontmost app.") {
                HotkeyRecorder(Binding(get: { k }, set: { if let new = $0 { slice.action = .keys(new) } }))
            }
        case .shortcut(let name):
            SettingsRow("Shortcut name") {
                HStack {
                    TextField("Name in Shortcuts", text: Binding(get: { name }, set: { slice.action = .shortcut(name: $0) })).frame(width: 180)
                    if let shortcuts {
                        Menu("Pick") { ForEach(shortcuts, id: \.self) { s in Button(s) { slice.action = .shortcut(name: s); if slice.label.isEmpty || slice.label == "New Slice" { slice.label = s } } } }
                            .fixedSize().disabled(shortcuts.isEmpty)
                    } else {
                        Button(loadingShortcuts ? "Loading…" : "List…", action: loadShortcuts).disabled(loadingShortcuts)
                    }
                }
            }
        case .submenu(let inner):
            SettingsRow("Submenu", detail: "\(inner.count) slice\(inner.count == 1 ? "" : "s")") {
                Button("Edit Submenu", systemImage: "chevron.right.circle", action: openSubmenu).labelStyle(.titleAndIcon).glassButtonStyle(prominent: true)
            }
        }
    }

    @ViewBuilder private var iconFields: some View {
        let choice: IconChoice = switch slice.icon { case nil: .automatic; case .symbol?: .symbol; case .app?: .app }
        SettingsRow("Icon") {
            HStack {
                RadialSliceIcon(slice: slice, icons: icons, size: 18).contentTransition(.opacity)
                GlassTabs(selection: Binding(get: { choice }, set: { c in
                    switch c {
                    case .automatic: slice.icon = nil
                    case .symbol: slice.icon = .symbol("star")
                    case .app: if case .app(let id) = slice.action { slice.icon = .app(bundleID: id) } else { slice.icon = .app(bundleID: "com.apple.finder") }
                    }
                }), items: [(IconChoice.automatic, "Automatic", nil), (.symbol, "Symbol", "star"), (.app, "App", "app")]).fixedSize()
                    .accessibilityElement(children: .contain).accessibilityLabel("Icon")
            }
        }
        switch slice.icon {
        case .symbol(let s)?:
            SettingsRow("Symbol name", detail: NSImage(systemSymbolName: s, accessibilityDescription: nil) == nil ? "No SF Symbol has this name." : "Names as in Apple's SF Symbols app.") {
                TextField("star.fill", text: Binding(get: { s }, set: { slice.icon = .symbol($0.trimmingCharacters(in: .whitespaces)) })).frame(width: 180)
            }
        case .app(let id)?:
            SettingsRow("Icon of", detail: id) {
                HStack { AppIcon(bundleID: id); AddAppButton(title: "Choose…") { slice.icon = .app(bundleID: $0) } }
            }
        case nil: EmptyView()
        }
    }

    private func loadShortcuts() {
        guard !Settings.isTesting else { return }
        loadingShortcuts = true
        Task { @MainActor in
            let r = await Shell.run("/usr/bin/shortcuts", ["list"], timeout: 20)
            loadingShortcuts = false
            shortcuts = r.ok ? r.stdout.split(separator: "\n").map { String($0) }.filter { !$0.isEmpty }.sorted() : []
            if !r.ok { Toast.show("Could not list shortcuts: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))", icon: "exclamationmark.triangle") }
        }
    }
}

/// File work for the editor, off the main thread (a view's own `background` modifier shadows the module helper).
private func offMain<T>(_ work: @escaping () -> T, then: @escaping @MainActor (T) -> Void) {
    background(DispatchQueue.global(qos: .userInitiated), work, then: then)
}

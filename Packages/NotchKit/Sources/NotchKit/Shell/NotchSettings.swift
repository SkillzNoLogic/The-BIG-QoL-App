import SwiftUI
import QoLCore

struct NotchSettingsView: View {
    @ObservedObject var f: NotchFeature
    @ObservedObject private var registry = FeatureRegistry.shared
    @ObservedObject private var hotkeys = HotkeyCenter.shared
    /// Display whose order is edited; nil edits the order for all displays.
    @State private var display: String?
    /// Row being dragged in the order and folder editors.
    @State private var dragging: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionHeader("Look", symbol: "paintbrush")
            SettingsGroup("Appearance", footer: "Displays with a camera housing always use the notch shape, and stay black while closed so they blend in with the housing. Automatic shows a full-height notch next to a menu bar and a thin line where there is none.") {
                ChoiceRow("Style", NotchStyle.allCases, selection: $f.style) { $0.title }
                ChoiceRow("Size when open", detail: "Compact fits three widgets in a row, Wide five.", NotchSize.allCases, selection: $f.size) { $0.title }
                ChoiceRow("Background", NotchBackground.allCases, selection: $f.background) { $0.title }
                if f.background == .tinted {
                    AccentRow("Tint", selection: $f.tint, automatic: Ink.blue, automaticHelp: "Blue")
                    SliderRow("Tint strength", value: $f.tintStrength, in: 0.05...0.8) { "\(Int($0 * 100))%" }
                }
                if f.background == .glass { SliderRow("Darkness over the glass", value: $f.glassDarkness, in: 0...0.9) { "\(Int($0 * 100))%" } }
                SwitchRow("Clock at the top right when open", isOn: $f.headerClock)
                ChoiceRow("Clock", ClockFormat.allCases, selection: $f.clockFormat) { $0.title }
            }
            .springAnimation(value: f.background)
            SettingsGroup("Details") {
                SliderRow("Corner radius", value: $f.radius, in: 10...36) { "\(Int($0)) pt" }
                SliderRow("Shadow", value: $f.shadow, in: 0...1) { $0 < 0.01 ? "Off" : "\(Int($0 * 100))%" }
                SwitchRow("Light edge", detail: "A faint outline that keeps the shape visible over dark windows.", isOn: $f.edgeHighlight)
                ChoiceRow("When idle, without a camera housing", IdleLook.allCases, selection: $f.idle, segmented: false) { $0.title }
            }

            SectionHeader("Opening", symbol: "rectangle.expand.vertical")
            SettingsGroup("Opening", footer: "Dragging a file onto the notch always opens it. Swipe up on its top row, press Esc or click elsewhere to close.") {
                SwitchRow("Show a preview when the pointer touches it", isOn: $f.peekOnHover)
                SwitchRow("Open when the pointer rests on it", isOn: $f.hoverExpands)
                if f.hoverExpands { SliderRow("Rest for", value: $f.hoverDelay, in: 0.05...1.5) { String(format: "%.2f s", $0) } }
                SwitchRow("Open with a click", isOn: $f.clickOpens)
                SwitchRow("Open with a two-finger swipe down", isOn: $f.swipeOpens)
                if let c = f.commands.first {
                    SettingsRow("Keyboard shortcut", detail: "Opens or closes the notch on the display with the pointer.") {
                        HotkeyRecorder(Binding(get: { hotkeys.binding(for: c) }, set: { hotkeys.bind(c, to: $0) }))
                    }
                }
                SettingsRow("Open on", detail: "The tab shown when the notch opens. Activities such as a call or a timer still open their own tab.") {
                    Picker("Open on", selection: $f.defaultTab) {
                        Text("Last used tab").tag("")
                        Text("Home").tag(NotchDisplay.homeTab)
                        ForEach(registry.notchWidgets.filter { $0.size == .page }) { Text($0.title).tag($0.id) }
                        if !f.defaultTab.isEmpty, f.defaultTab != NotchDisplay.homeTab, !registry.notchWidgets.contains(where: { $0.id == f.defaultTab }) {
                            Text("A tab of a feature that is off").tag(f.defaultTab)
                        }
                    }.fixedSize()
                }
            }
            .springAnimation(value: f.hoverExpands)
            SettingsGroup("Feel") {
                SliderRow("Close after leaving", value: $f.closeDelay, in: 0.05...2) { String(format: "%.2f s", $0) }
                SliderRow("Animation speed", value: $f.speed, in: 0.5...2) { $0 == 1 ? "Normal" : String(format: "%.1f×", $0) }
                SwitchRow("Trackpad feedback", isOn: $f.haptics)
            }

            SectionHeader("Widgets and tabs", symbol: "square.grid.2x2")
            arrangeFor
            let key = selectedKey, own = key == nil || f.isCustom(key)
            Group {
                list("Tabs", registry.notchWidgets.filter { $0.size == .page }, arrangement(\.tabsSet, key), empty: "No running feature has its own tab.")
                list("Widgets on Home", f.homeEntries(registry.notchWidgets.filter { $0.size != .page }), arrangement(\.homeSet, key), empty: "No running feature has a widget.")
            }.disabled(!own).opacity(own ? 1 : 0.5).springAnimation(value: own)
            folders(registry.notchWidgets.filter { $0.size != .page })
            SettingsGroup("Live activities") {
                ForEach(LiveActivity.Kind.allCases) { k in
                    SettingsRow(k.title) {
                        Toggle("", isOn: Binding(get: { !f.hiddenActivities.contains(k) }, set: { on in
                            if on { f.hiddenActivities.remove(k) } else { f.hiddenActivities.insert(k) }
                        })).toggleStyle(.switch).controlSize(.small)
                    }
                }
            }

            SectionHeader("Advanced", symbol: "gearshape.2")
            SettingsGroup("Displays") {
                ForEach(f.screenProvider()) { s in
                    SettingsRow(s.name, detail: s.notch != nil ? "Has a camera housing" : "\(Int(s.frame.width)) × \(Int(s.frame.height))") {
                        Toggle("", isOn: Binding(get: { !f.disabledDisplays.contains(s.uuid) }, set: { on in
                            if on { f.disabledDisplays.remove(s.uuid) } else { f.disabledDisplays.insert(s.uuid) }
                        })).toggleStyle(.switch)
                    }
                }
                SettingsRow("Hide while an app is full screen") { Toggle("", isOn: $f.hideInFullScreen).toggleStyle(.switch) }
                SettingsRow("Ask macOS to leave it out of screen recordings", detail: "Some recording apps ignore this.") { Toggle("", isOn: $f.hideFromCapture).toggleStyle(.switch) }
            }
        }
    }

    /// The chosen display while it is connected.
    private var selectedKey: String? { display.flatMap { d in f.screenProvider().contains { $0.stableID == d } ? d : nil } }
    /// Only displays that macOS identifies stably can have their own order.
    private var arrangeFor: some View {
        let screens = f.screenProvider().filter { $0.stableID != nil }
        return SettingsGroup("Order on each display", footer: "Changes made in the notch itself apply to the order of the display it is on. Displays that macOS does not identify stably, such as some AirPlay displays, always use the order for all displays.") {
            SettingsRow("Arrange") {
                Picker("Arrange", selection: Binding(get: { selectedKey }, set: { display = $0 })) {
                    Text("All displays").tag(String?.none)
                    ForEach(screens) { s in Text(s.name).tag(s.stableID) }
                }.fixedSize()
            }
            if let key = selectedKey {
                SettingsRow("Own order and hidden widgets on this display", detail: f.isCustom(key) ? nil : "Uses the order for all displays.") {
                    Toggle("", isOn: Binding(get: { f.isCustom(key) }, set: { f.setCustom($0, for: key) })).toggleStyle(.switch)
                }
            }
        }
    }
    private func arrangement(_ set: ReferenceWritableKeyPath<NotchFeature, ArrangementSet>, _ key: String?) -> Binding<Arrangement> {
        Binding(get: { f[keyPath: set].resolved(for: key) }, set: { v in f[keyPath: set].edit(for: key) { $0 = v } })
    }

    private func folders(_ tiles: [NotchWidget]) -> some View {
        let by = Dictionary(tiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let loose = tiles.filter { f.folders.folder(containing: $0.id) == nil }
        return SettingsGroup("Folders on Home", footer: "A folder shows as one tile and opens on click. It is shared by all displays. Drag a widget from the list above onto a folder to add it, or right-click a widget while editing the notch.") {
            ForEach(f.folders.list) { folder in
                FolderCard(folder: folder, by: by, loose: loose, f: f, dragging: $dragging)
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
            }
            if loose.count >= 2 {
                Menu("New folder") {
                    ForEach(loose) { a in
                        Menu(a.title) { ForEach(loose.filter { $0.id != a.id }) { b in Button("with \(b.title)") { Motion.animate { f.stack(b.id, onto: a.id) } } } }
                    }
                }.fixedSize()
            } else if f.folders.isEmpty {
                Text("Turn on at least two features with a widget to make a folder.").foregroundStyle(.secondary)
            }
        }
        .springAnimation(value: f.folders)
    }

    private func list(_ title: String, _ widgets: [NotchWidget], _ a: Binding<Arrangement>, empty: String) -> some View {
        let ids = widgets.map(\.id), by = Dictionary(widgets.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let sorted = a.wrappedValue.sorted(ids)
        return SettingsGroup(title, footer: widgets.count > 1 ? "Drag to change the order." : nil) {
            if widgets.isEmpty { Text(empty).foregroundStyle(.secondary) }
            ForEach(Array(sorted.enumerated()), id: \.element) { i, id in
                if let w = by[id] {
                    let shown = !a.wrappedValue.hidden.contains(id)
                    HStack {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                        IconTile(w.icon, color: shown ? .accentColor : .gray, size: 22)
                        Text(w.title).foregroundStyle(shown ? .primary : .secondary)
                        Spacer()
                        Button { Motion.animate { a.wrappedValue.move(id, before: sorted[i - 1], among: ids) } } label: { Image(systemName: "chevron.up") }
                            .disabled(i == 0).accessibilityLabel("Move \(w.title) up")
                        Button { Motion.animate { a.wrappedValue.move(id, before: i + 2 < sorted.count ? sorted[i + 2] : nil, among: ids) } } label: { Image(systemName: "chevron.down") }
                            .disabled(i == sorted.count - 1).accessibilityLabel("Move \(w.title) down")
                        Toggle("Show \(w.title)", isOn: Binding(get: { shown }, set: { on in
                            if on { a.wrappedValue.hidden.remove(id) } else { a.wrappedValue.hidden.insert(id) }
                        })).toggleStyle(.switch).controlSize(.small).labelsHidden()
                    }
                    .buttonStyle(.borderless)
                    .reorderable(id, dragging: $dragging) { from, to in
                        guard let x = sorted.firstIndex(of: from), let y = sorted.firstIndex(of: to) else { return }
                        a.wrappedValue.move(from, before: y > x ? (y + 1 < sorted.count ? sorted[y + 1] : nil) : to, among: ids)
                    }
                }
            }
        }
        .springAnimation(value: sorted)
        .springAnimation(value: a.wrappedValue.hidden)
    }
}

/// One folder in Settings: its name, its members, and a drop target for widgets dragged from the Home list.
private struct FolderCard: View {
    let folder: Folder
    let by: [String: NotchWidget]
    let loose: [NotchWidget]
    @ObservedObject var f: NotchFeature
    @Binding var dragging: String?
    @State private var targeted = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: targeted ? "folder.fill.badge.plus" : "folder.fill").frame(width: 20).foregroundStyle(targeted ? Color.accentColor : .secondary)
                    .contentTransition(.symbolEffect(.replace))
                TextField("Name", text: Binding(get: { folder.title }, set: { f.folders.rename(folder.id, $0) })).textFieldStyle(.plain)
                GlassBadge(folder.members.count == 1 ? "1 widget" : "\(folder.members.count) widgets")
                Menu("Add") { ForEach(loose) { w in Button(w.title) { Motion.animate { f.stack(w.id, onto: folder.id) } } } }.fixedSize().disabled(loose.isEmpty)
                Button("Unstack") { Motion.animate { f.dissolve(folder.id) } }.glassButtonStyle()
            }
            ForEach(folder.members, id: \.self) { id in
                HStack {
                    Image(systemName: by[id]?.icon ?? "questionmark.square.dashed").frame(width: 20).foregroundStyle(.secondary)
                    Text(by[id]?.title ?? "Widget of a feature that is off").foregroundStyle(by[id] == nil ? .secondary : .primary)
                    Spacer()
                    Button { Motion.animate { f.unstack(id) } } label: { Image(systemName: "minus.circle") }.accessibilityLabel("Take \(by[id]?.title ?? id) out")
                }
                .padding(.leading, 24)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .buttonStyle(.borderless)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: GlassStyle.control, style: .continuous).fill(Color.accentColor.opacity(targeted ? 0.14 : 0)))
        .overlay(RoundedRectangle(cornerRadius: GlassStyle.control, style: .continuous).strokeBorder(Color.accentColor.opacity(targeted ? 0.6 : 0), lineWidth: 1.5))
        .padding(-8)
        .springAnimation(value: targeted, Motion.snappy)
        .onDrop(of: [.text], isTargeted: $targeted) { _ in
            // Only widgets that are not in a folder yet, dragged from the Home list on this page.
            guard let id = dragging, loose.contains(where: { $0.id == id }) else { return false }
            dragging = nil
            Motion.animate { f.stack(id, onto: folder.id) }
            return true
        }
    }
}

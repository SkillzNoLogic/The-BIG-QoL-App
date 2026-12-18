import SwiftUI
import QoLCore

struct ClipThumb: View {
    let e: ClipEntry; let f: ClipboardFeature; var size: CGFloat = 26
    var body: some View {
        Group {
            if e.kind == .color, let c = ClipColor.parse(e.text) { RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).fill(Color(nsColor: c)).overlay(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).strokeBorder(.white.opacity(0.3), lineWidth: 0.5)) }
            else if e.kind == .image, let u = f.store?.blobURL(e) { AsyncThumb(url: u, side: size * 2).clipShape(.rect(cornerRadius: size * 0.2, style: .continuous)) }
            else if e.kind == .files, let p = e.files.first { Image(nsImage: IconCache.icon(p)).resizable() }
            else { IconTile(e.icon, color: e.kind.tint, size: size) }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}
/// Decodes off the main thread at the size needed.
struct AsyncThumb: View {
    let url: URL, side: CGFloat
    @State private var image: CGImage?
    var body: some View {
        Group { if let image { Image(decorative: image, scale: 2).resizable().scaledToFit() } else { Color.clear } }
            .task(id: url) { image = await Task.detached { [url, side] in ImageTools.thumbnail(url, max: side * 2) }.value }
    }
}

struct ClipboardPanel: View {
    @ObservedObject var f: ClipboardFeature
    @ObservedObject var m: ClipboardListModel
    @FocusState private var focused: Bool
    @Namespace private var selectionSpace
    var body: some View {
        let items = m.items
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.title3.weight(.medium)).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                TextField("Search clipboard", text: $m.query).textFieldStyle(.plain).font(.title2).focused($focused)
                Picker("Type", selection: $m.kind) { Text("All").tag(ClipEntry.Kind?.none); ForEach(ClipEntry.Kind.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) } }.labelsHidden().frame(width: 110)
            }.padding(.horizontal, 20).frame(height: 56)
            Divider().opacity(0.6).padding(.horizontal, 14)
            if items.isEmpty {
                Group {
                    if f.entries.isEmpty { EmptyStateView("Nothing copied yet", message: "Copy something and it appears here.", symbol: "doc.on.clipboard") }
                    else { EmptyStateView("Nothing found", message: "No copied item matches this search or type.", symbol: "magnifyingglass") }
                }.frame(maxHeight: .infinity).transition(.opacity)
            }
            else {
                HStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) { ForEach(Array(items.enumerated()), id: \.element.id) { i, e in row(e, i).id(e.id).rowTransition() } }.padding(10)
                                // New copies slide in, deleted ones fade out, and the highlight slides to the chosen row.
                                .springAnimation(value: items.map(\.id))
                                .springAnimation(value: m.index, Motion.snappy)
                        }.onChange(of: m.index) { if let c = m.current { proxy.scrollTo(c.id) } }
                    }.frame(width: 400)
                    if let c = m.current { ClipDetail(e: c, f: f).glassWell(radius: GlassStyle.card).padding([.vertical, .trailing], 10).frame(maxWidth: .infinity, maxHeight: .infinity) }
                }
            }
            HStack(spacing: 14) {
                KeyHint("↩", m.marked.count > 1 ? "Paste \(m.marked.count) together" : f.returnAction == .copy ? "Copy" : "Paste"); KeyHint("⌥↩", "Plain"); KeyHint("⌘↩", "Copy"); KeyHint("⇧↓", "Select"); KeyHint("⌘P", "Pin"); KeyHint("⌘⌫", "Delete"); Spacer()
                if f.stackMode { Label { Text("\(f.stack.count) in stack").numericTransition() } icon: { Image(systemName: "square.stack.3d.up.fill") }.symbolRenderingMode(.hierarchical).padding(.horizontal, 10).padding(.vertical, 4).glassSurface(Capsule(), tint: .accentColor).transition(.scale.combined(with: .opacity)) }
            }
            .glassGroup(spacing: 8)
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18).frame(height: 36)
            .background(alignment: .top) { Divider().opacity(0.6).padding(.horizontal, 14) }
            .springAnimation(value: f.stackMode ? f.stack.count : -1)
        }
        .springAnimation(value: items.isEmpty)
        .onAppear { focused = true }
    }
    private func row(_ e: ClipEntry, _ i: Int) -> some View {
        let on = i == m.index
        return HStack(spacing: 9) {
            ClipThumb(e: e, f: f)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.title).lineLimit(1)
                if f.showSource { Text([e.app, Dates.ago(e.date)].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(on ? .white.opacity(0.8) : .secondary).lineLimit(1) }
            }
            Spacer(minLength: 4)
            if m.marked.contains(e.id) { Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.hierarchical).transition(.scale.combined(with: .opacity)) }
            if e.pinned { Image(systemName: "pin.fill").font(.caption).transition(.scale.combined(with: .opacity)) }
            if e.sensitive == true { Image(systemName: "lock.fill").font(.caption).accessibilityLabel("Sensitive") }
            if i < 9 { Text("⌘\(i + 1)").font(.caption2).foregroundStyle(on ? .white.opacity(0.8) : .secondary) }
        }
        .padding(.horizontal, 8).padding(.vertical, 6).glassSelection(on, in: selectionSpace).contentShape(.rect)
        .onTapGesture { if NSEvent.modifierFlags.contains(.command) { m.toggleMark(e) } else if on { f.paste(e) } else { m.index = i } }
        .contextMenu { Button("Paste") { f.paste(e) }; Button("Paste as Plain Text") { f.paste(e, plain: true) }; Button("Copy") { f.copy(e) }; Button(e.pinned ? "Unpin" : "Pin") { f.pin(e) }; Button(e.sensitive == true ? "Unmark Sensitive" : "Mark as Sensitive") { f.toggleSensitive(e) }; Button("Delete") { f.delete([e.id]) } }
        .accessibilityElement(children: .combine).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

struct ClipDetail: View {
    let e: ClipEntry; let f: ClipboardFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if e.kind == .image, let u = f.store?.blobURL(e) { AsyncThumb(url: u, side: 340).frame(maxWidth: .infinity, maxHeight: 220) }
            if e.kind == .color, let c = ClipColor.parse(e.text) { RoundedRectangle(cornerRadius: GlassStyle.control, style: .continuous).fill(Color(nsColor: c)).frame(height: 90).shadow(color: Color(nsColor: c).opacity(0.35), radius: 8, y: 3) }
            if !e.text.isEmpty { ScrollView { Text(e.text.prefix(8000)).font(e.kind == .image ? .caption : .system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } } else { Spacer() }
            Text("\(e.kind.rawValue) · \(e.kind == .image ? "" : "\(e.text.count) characters · ")\(e.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
        }.padding(14)
    }
}

struct ClipboardWidget: View {
    @ObservedObject var f: ClipboardFeature
    var body: some View {
        if f.entries.isEmpty { EmptyStateView("Nothing copied yet", symbol: "doc.on.clipboard").frame(maxHeight: .infinity) }
        else {
            VStack(spacing: 2) {
                ForEach(f.search("").prefix(max(1, f.widgetCount))) { e in
                    Button { if f.copy(e) { Toast.show("Copied") } } label: {
                        HStack(spacing: 7) { ClipThumb(e: e, f: f, size: 16); Text(e.title).lineLimit(1).font(.caption); Spacer(minLength: 0); if e.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) } }.padding(.horizontal, 6).frame(height: 24).contentShape(.rect(cornerRadius: 8, style: .continuous))
                    }.buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }.padding(4)
        }
    }
}

struct ClipboardSettings: View {
    static let names = ["com.1password.1password": "1Password", "com.agilebits.onepassword7": "1Password 7", "com.bitwarden.desktop": "Bitwarden", "com.dashlane.Dashlane": "Dashlane", "com.lastpass.LastPass": "LastPass", "org.keepassxc.keepassxc": "KeePassXC", "in.sinew.Enpass-Desktop": "Enpass", "me.proton.pass.electron": "Proton Pass"]
    @ObservedObject var f: ClipboardFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Keep", footer: "Stored in your Library folder, readable only by your account. Nothing is sent anywhere.") {
                SliderRow("Entries", value: $f.maxItems, in: 50...2000) { "\(Int($0))" }
                SliderRow("Days", value: $f.maxDays, in: 0...365) { $0 < 1 ? "No limit" : "\(Int($0))" }
                Toggle("Save images", isOn: $f.saveImages)
                if f.saveImages { SliderRow("Largest image", value: $f.maxImageMB, in: 1...100) { "\(Int($0)) MB" } }
                Toggle("Make text in images searchable", isOn: $f.ocr).disabled(!f.saveImages)
                Toggle("Clear history when BigQoL quits or this is turned off", isOn: $f.clearOnQuit)
                SettingsRow("\(f.entries.count) entries") { Button("Clear History…", systemImage: "trash") { f.askClear() }.glassButtonStyle().disabled(f.entries.isEmpty) }
            }
            SettingsGroup("Pasting") { Toggle("Always paste as plain text", isOn: $f.plainByDefault)
                SettingsRow("Return key", detail: "⌘↩ always copies.") { GlassTabs(items: ClipReturnAction.allCases, selection: $f.returnAction, title: { $0 == .paste ? "Paste" : "Copy only" }).accessibilityLabel("Return key") }
                SettingsRow("Join several entries with", detail: "Select with ⇧↓, then press ↩.") { Picker("", selection: $f.mergeSeparator) { Text("New line").tag("\n"); Text("Blank line").tag("\n\n"); Text("Space").tag(" "); Text("Comma").tag(", "); Text("Tab").tag("\t") }.frame(width: 140) }
                SettingsRow("Paste stack", detail: "Copy several things, then paste them one after another.") { Button(f.stackMode ? "Stop" : "Start") { f.toggleStack() }.glassButtonStyle(prominent: f.stackMode).disabled(!f.isRunning) } }
            SettingsGroup("Window") {
                SliderRow("Width", value: $f.panelWidth, in: 600...1400) { "\(Int($0)) pt" }
                SliderRow("Height", value: $f.panelHeight, in: 320...1000) { "\(Int($0)) pt" }
                Toggle("Show app and time under each entry", isOn: $f.showSource)
                Toggle("Keep pinned entries at the top", isOn: $f.pinnedFirst)
                SettingsRow("Entries in the notch") { CountStepper("\(f.widgetCount)", value: $f.widgetCount, in: 1...4) }
            }
            SettingsGroup("Never save from", footer: "Anything marked as a password is skipped in every app.") {
                ForEach(f.denied, id: \.self) { id in
                    SettingsRow(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension().lastPathComponent ?? Self.names[id] ?? id) { Button { f.denied.removeAll { $0 == id } } label: { RemoveIcon() }.buttonStyle(.plain).accessibilityLabel("Remove \(id)") }
                }
                Button("Add App…", systemImage: "plus") { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier, !f.denied.contains(id) { f.denied.append(id) } }
            }
            SettingsGroup("Clear the clipboard", footer: "Empties the system clipboard, only if it still holds what was copied. History stays, except entries marked as sensitive (right-click an entry). Passwords from password managers are never saved in history.") {
                SettingsRow("After copying") { Picker("After copying", selection: $f.autoClearAfter) { ForEach(ClipboardAutoClear.delays, id: \.0) { Text($0.1).tag($0.0) } }.frame(width: 140) }
                Toggle("When the Mac goes to sleep", isOn: $f.autoClearOnSleep)
                Toggle("When the screen locks", isOn: $f.autoClearOnLock)
                SettingsRow("Applies to") { GlassTabs(items: ClipboardAutoClear.Scope.allCases, selection: $f.autoClearScope, title: { $0 == .everything ? "Everything" : "Sensitive only" }).accessibilityLabel("Applies to") }.disabled(f.autoClearAfter == 0 && !f.autoClearOnSleep && !f.autoClearOnLock)
            }
            SettingsGroup("Images", footer: "Saves the copied image as a PNG in the folder of the front Finder window, or on the Desktop. Existing files are never replaced. Also available as the command “Paste Image as File”.") {
                Toggle("Press ⌘V in Finder to save a copied image as a file", isOn: Binding(get: { f.finderPasteImage }, set: { f.finderPasteImage = $0; f.syncFinderTap(active: f.isRunning) }))
                if f.finderPasteImage, !Permissions.shared.isGranted(.accessibility) { SettingsRow("Needs Accessibility access") { Button("Allow…") { Permissions.shared.request(.accessibility) }.glassButtonStyle(prominent: true) } }
            }
            SettingsGroup("Save (advanced)", footer: "Turned-off kinds are not saved. Short text such as single characters can be skipped.") {
                ForEach(ClipEntry.Kind.allCases, id: \.self) { k in Toggle(k.rawValue, isOn: Binding(get: { !f.skipKinds.contains(k) }, set: { on in f.skipKinds.removeAll { $0 == k }; if !on { f.skipKinds.append(k) } })) }
                SettingsRow("Shortest text saved") { CountStepper("\(f.minLength) character\(f.minLength == 1 ? "" : "s")", value: $f.minLength, in: 1...50) }
            }
        }
    }
}

extension ClipEntry.Kind {
    /// Colour of the icon tile for entries without a picture of their own.
    var tint: Color { switch self { case .text: .gray; case .rich: .indigo; case .link: .blue; case .color: .orange; case .image: .teal; case .files: .blue } }
}

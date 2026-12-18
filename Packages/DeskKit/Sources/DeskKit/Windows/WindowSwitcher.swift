import AppKit
import SwiftUI
import QoLCore

final class WindowSwitcherFeature: Feature {
    @Setting("window-switcher.minimized") var showMinimized = true
    @Setting("window-switcher.otherSpaces") var showOtherSpaces = true
    @Setting("window-switcher.hidden") var showHidden = true
    @Setting("window-switcher.size") var tile = 190.0
    @Setting("window-switcher.ignored") var ignored: [String] = []
    @Setting("window-switcher.order") var order = SwitcherOrder.recent
    @Setting("window-switcher.display") var display = DisplayChoice.mouse
    @Setting("window-switcher.thumbnails") var showThumbnails = true
    @Setting("window-switcher.titles") var showTitles = true
    @Setting("window-switcher.hints") var showHints = true
    @Setting("window-switcher.search") var showSearch = true
    @Setting("window-switcher.startOnCurrent") var startOnCurrent = false
    @Setting("window-switcher.width") var maxWidth = 0.85
    @Setting("window-switcher.selection") var selectionColor = RGBA.accent
    @Setting("window-switcher.radius") var cornerRadius = 18.0
    @Setting("window-switcher.toasts") var toasts = true
    @Published var model: SwitcherModel?
    let thumbs = Thumbnails()
    private var panel: FloatingPanel?
    private var tap: UUID?
    private var loading = false
    private var releasedWhileLoading = false
    private var extraSteps = 0
    /// Modifiers of the shortcut that opened the switcher; letting go of them switches.
    private var holdFlags: CGEventFlags = []

    init() {
        super.init(FeatureInfo(
            id: "window-switcher", title: "Window Switcher",
            summary: "Switch between single windows instead of apps, with live pictures, search and quick actions.",
            icon: "rectangle.on.rectangle", category: .windows, permissions: [.accessibility, .screenRecording],
            keywords: ["alt tab", "alttab", "cmd tab", "switch"],
            limitations: "Minimized windows show their last picture or the app icon. Windows on other Spaces are found through private API; closing or minimizing one of those needs switching to it first."))
    }
    override func start() throws {}
    override func stop() { dismiss(); thumbs.clear() }

    override var commands: [QoLCommand] {
        [QoLCommand(id: "window-switcher.show", title: "Switch Window", subtitle: "Window", icon: "rectangle.on.rectangle", keywords: ["alt tab"],
                    defaultHotkey: Hotkey(48, .option)) { [weak self] in self?.open(appOnly: false) },
         QoLCommand(id: "window-switcher.app", title: "Switch Window of This App", subtitle: "Window", icon: "macwindow.on.rectangle",
                    defaultHotkey: nil) { [weak self] in self?.open(appOnly: true) }]
    }

    private func open(appOnly: Bool) {
        if model != nil { apply(.next); return }
        guard !loading else { extraSteps += 1; return }
        let front = NSWorkspace.shared.frontmostApplication
        let apps = WindowCatalog.apps(only: appOnly ? front?.bundleIdentifier : nil).filter { !ignored.contains($0.bundleID) }
        holdFlags = CGEventSource.flagsState(.combinedSessionState).intersection([.maskAlternate, .maskCommand, .maskControl])
        loading = true; releasedWhileLoading = false; extraSteps = 0
        tap = try? EventHub.shared.add([.keyDown, .flagsChanged], priority: 100) { [weak self] t, e in self?.key(t, e) ?? .pass }
        background({ WindowCatalog.load(apps) }) { [weak self] items in
            guard let self, loading else { return }
            loading = false
            let kept = items.filter { (self.showMinimized || !$0.minimized) && (self.showOtherSpaces || !$0.otherSpace) && (self.showHidden || !$0.hidden) }
            guard !kept.isEmpty else { dismiss(); Notify.toast(toasts, "No windows to switch to", icon: "macwindow"); return }
            let frontID = kept.first { $0.pid == front?.processIdentifier }?.id
            // Keep the current window first so that a quick tap still goes to the previous one.
            var shown = order.apply(kept)
            if order != .recent, let i = shown.firstIndex(where: { $0.id == frontID }) { shown.insert(shown.remove(at: i), at: 0) }
            var m = SwitcherModel(items: shown, sticky: holdFlags.isEmpty, frontID: frontID, startOnCurrent: startOnCurrent)
            for _ in 0..<extraSteps { _ = m.handle(.next) }
            model = m
            if releasedWhileLoading { commit(); return } // a quick tap: just go to the previous window
            show()
            if showThumbnails { thumbs.load(shown) }
        }
    }

    private func show() {
        guard let m = model, let s = display.screen else { return }
        let w = tile + 16
        let cols = max(1, min(m.items.count, Int((s.visibleFrame.width * maxWidth) / w)))
        model?.columns = cols
        let rows = Int(ceil(Double(m.items.count) / Double(cols)))
        let rowHeight = (showThumbnails ? tile * 0.66 : 0) + (showTitles || !showThumbnails ? 46 : 20)
        let chrome: CGFloat = 32 + (showSearch ? 30 : 0) + (showHints ? 30 : 0)
        let size = CGSize(width: max(CGFloat(cols) * w + 32, 420), height: min(CGFloat(rows) * rowHeight + chrome, s.visibleFrame.height * 0.85))
        let p = FloatingPanel.clickable(size: size, level: .popUpMenu) { SwitcherView(f: self, thumbs: self.thumbs) }
        p.center(on: s); p.orderFrontRegardless()
        panel = p
    }
    private func dismiss() {
        EventHub.shared.remove(tap); tap = nil
        panel?.orderOut(nil); panel = nil
        model = nil; loading = false
        thumbs.cancel()
    }

    // MARK: Input

    private func key(_ type: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        if type == .flagsChanged {
            if !holdFlags.isEmpty, e.flags.intersection(holdFlags) != holdFlags {
                if loading { releasedWhileLoading = true } else if model?.sticky == false { commit() }
            }
            return .pass
        }
        let back = e.flags.contains(.maskShift), code = e.getIntegerValueField(.keyboardEventKeycode)
        guard model != nil else {
            if code == 48 { extraSteps += 1; return .consume }
            return .pass
        }
        let k: SwitcherModel.Key
        switch code {
        case 48: k = back ? .previous : .next
        case 50 where !holdFlags.isEmpty: k = .previous
        case 123: k = .previous; case 124: k = .next
        case 125: k = .down; case 126: k = .up
        case 36, 76: k = .enter; case 53: k = .escape; case 51: k = .backspace
        default:
            // Ignore ⌥ when translating, otherwise held ⌥ turns "w" into "∑".
            guard let c = NSEvent(cgEvent: e)?.characters(byApplyingModifiers: []), !c.isEmpty,
                  c.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 0xF700 }) else { return .consume }
            k = .character(c)
        }
        let held = !holdFlags.isEmpty && e.flags.intersection(holdFlags) == holdFlags
        apply(k, held: held, command: e.flags.contains(.maskCommand) && !holdFlags.contains(.maskCommand))
        return .consume
    }

    func apply(_ k: SwitcherModel.Key, held: Bool = false, command: Bool = false) {
        guard var m = model else { return }
        let effect = m.handle(k, held: held, command: command)
        model = m
        perform(effect)
    }
    func perform(_ effect: SwitcherModel.Effect) {
        switch effect {
        case .none: break
        case .commit: commit()
        case .cancel: dismiss()
        case .close(let id):
            guard let i = model?.items.first(where: { $0.id == id }) else { return }
            background({ AX.window(i.pid, id: id)?.close() ?? false }) { [weak self] ok in
                guard ok else { Notify.toast(self?.toasts ?? true, "Switch to this window to close it", icon: "macwindow"); return }
                after(0.3) { // a save dialog keeps the window
                    background({ AX.window(i.pid, id: id) == nil }) { if $0 { self?.model?.remove(window: id); self?.closeIfEmpty() } }
                }
            }
        case .minimize(let id):
            guard let i = model?.items.first(where: { $0.id == id }) else { return }
            background({ () -> Bool in AX.window(i.pid, id: id)?.setMinimized(!i.minimized) ?? false }) { [weak self] ok in
                if ok { self?.model?.toggleMinimized(id) } else { Notify.toast(self?.toasts ?? true, "This window cannot be minimized from here", icon: "macwindow") }
            }
        case .quit(let pid):
            guard let a = NSRunningApplication(processIdentifier: pid), !Settings.isTesting else { return }
            a.terminate()
            after(0.6) { [weak self] in if a.isTerminated { self?.model?.remove(app: pid); self?.closeIfEmpty() } }
        }
    }
    private func closeIfEmpty() { if model?.items.isEmpty == true { dismiss() } }
    func commit() {
        let target = model?.selected
        dismiss()
        if let t = target { Focus.window(pid: t.pid, id: t.id) }
    }
    func cancel() { dismiss() }

    override var settingsView: AnyView? { AnyView(SwitcherSettings(f: self).deskSettings()) }
}

struct WindowThumb: View {
    let item: WindowItem, image: CGImage?
    var iconOnly = false
    var body: some View {
        ZStack {
            if iconOnly {
                AppIcon(bundleID: item.bundleID, size: 48)
            } else if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.6)).overlay(AppIcon(bundleID: item.bundleID, size: 48))
            }
        }
        .opacity(item.minimized || item.hidden ? 0.6 : 1)
    }
}

struct SwitcherView: View {
    @ObservedObject var f: WindowSwitcherFeature
    @ObservedObject var thumbs: Thumbnails
    @Namespace private var ns
    var body: some View {
        VStack(spacing: 10) {
            if let m = f.model {
                let query = m.filter.trimmingCharacters(in: .whitespaces)
                if f.showSearch || !query.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").symbolRenderingMode(.hierarchical).foregroundStyle(query.isEmpty ? Color.secondary : Color.accentColor)
                            .bounce(on: query.isEmpty)
                        Text(query.isEmpty ? "Type to filter" : query).foregroundStyle(query.isEmpty ? .secondary : .primary)
                        Spacer()
                        Text("\(m.visible.count) windows").font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.secondary).numericTransition()
                    }
                    .font(.callout).padding(.horizontal, 12).padding(.vertical, 7)
                    .glassSurface(Capsule())
                    .motionTransition(.move(edge: .top).combined(with: .opacity))
                }
                if m.visible.isEmpty {
                    EmptyStateView("No windows match “\(query)”", message: "Keep typing or press ⌫.", symbol: "magnifyingglass").frame(maxHeight: .infinity).transition(.opacity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(f.tile), spacing: 16), count: max(1, m.columns)), spacing: 12) {
                                ForEach(m.visible) { tile($0, selected: $0.id == m.selected?.id).motionTransition(.opacity.combined(with: .scale(scale: 0.92))) }
                            }.padding(4)
                            .glassGroup(spacing: 16)
                            .springAnimation(value: m.selectedID, Motion.snappy)
                            .springAnimation(value: m.visible.map(\.id))
                        }.scrollIndicators(.never)
                        .onChange(of: m.selectedID) { _, id in if let id { proxy.scrollTo(id) } }
                    }
                }
                if f.showHints {
                    Text(m.sticky ? "↩ switch   ⌘W close   ⌘M minimize   ⌘Q quit   ⎋ cancel" : "Let go to switch   W close   M minimize   Q quit   / filter")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassCard(radius: f.cornerRadius)
        .springAnimation(value: f.model?.filter.isEmpty)
    }
    private func tile(_ i: WindowItem, selected: Bool) -> some View {
        VStack(spacing: 6) {
            if f.showThumbnails {
                WindowThumb(item: i, image: thumbs.images[i.id]).frame(width: f.tile - 12, height: f.tile * 0.62)
            }
            HStack(spacing: 5) {
                AppIcon(bundleID: i.bundleID, size: f.showThumbnails ? 16 : 28)
                if f.showTitles || !f.showThumbnails { Text(i.title.isEmpty ? i.app : i.title).font(.caption).lineLimit(1).truncationMode(.middle) }
                if i.minimized { Image(systemName: "minus.circle.fill").font(.caption2).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary).accessibilityLabel("Minimized") }
                if i.otherSpace { Image(systemName: "square.on.square.dashed").font(.caption2).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary).accessibilityLabel("On another Space") }
            }
        }
        .padding(6)
        .selectionGlass(selected, tint: f.selectionColor.with(alpha: 1).color, radius: GlassStyle.card - 4, in: ns)
        .scaleEffect(selected ? 1.03 : 1)
        .hoverLift()
        .contentShape(.rect)
        .onTapGesture { f.model?.select(i.id); f.commit() }
        .id(i.id)
        .accessibilityElement(children: .ignore).accessibilityLabel("\(i.app), \(i.title)").accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

struct SwitcherSettings: View {
    @ObservedObject var f: WindowSwitcherFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup("Windows", footer: "The current window always stays first, so a quick tap goes back to the previous one.") {
                ChoiceRow("Order", value: $f.order, options: SwitcherOrder.allCases, label: \.title)
                ToggleRow("Minimized windows", isOn: $f.showMinimized)
                ToggleRow("Windows on other Spaces", isOn: $f.showOtherSpaces)
                ToggleRow("Windows of hidden apps", isOn: $f.showHidden)
                ToggleRow("Start on the current window", detail: "Otherwise the next window is selected when the switcher opens.", isOn: $f.startOnCurrent)
            }
            SettingsGroup("Keys", footer: "To search for something starting with W, Q or M while holding the shortcut, type / first.") {
                SettingsRow("Move") { KeyCaps(["⇥", "⇧⇥", "←", "→"]) }
                SettingsRow("Close, minimize, quit") { KeyCaps(["W", "M", "Q"]) }
                SettingsRow("Filter") { Text("Just type").foregroundStyle(.secondary) }
            }
            SettingsGroup("Appearance") {
                ToggleRow("Window pictures", detail: "Off shows app icons only and needs no screen recording.", isOn: $f.showThumbnails)
                if f.showThumbnails { DetailSlider("Picture size", value: $f.tile, in: 140...320) { "\(Int($0)) pt" }.rowTransition() }
                ToggleRow("Window titles", isOn: $f.showTitles)
                ToggleRow("Search field", detail: "Typing still filters when it is hidden.", isOn: $f.showSearch)
                ToggleRow("Key hints", isOn: $f.showHints)
                ColorRow("Selection colour", value: $f.selectionColor, supportsOpacity: false)
                DetailSlider("Corner radius", value: $f.cornerRadius, in: 0...30) { "\(Int($0)) pt" }
                DetailSlider("Widest", value: $f.maxWidth, in: 0.4...0.98) { "\(Int($0 * 100))%" }
                ChoiceRow("Show on", value: $f.display, options: DisplayChoice.allCases, label: \.title)
            }
            .springAnimation(value: f.showThumbnails)
            AppListEditor("Ignored apps", apps: $f.ignored)
            SettingsGroup("Feedback") { ToggleRow("Show messages", isOn: $f.toasts) }
        }
    }
}

/// Keys drawn as small glass caps.
struct KeyCaps: View {
    let keys: [String]
    init(_ keys: [String]) { self.keys = keys }
    var body: some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { k in
                Text(k).font(.callout.monospaced().weight(.medium)).frame(minWidth: 18).padding(.horizontal, 6).padding(.vertical, 2)
                    .glassSurface(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(keys.joined(separator: ", "))
    }
}

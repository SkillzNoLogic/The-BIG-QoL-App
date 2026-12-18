import AppKit
import SwiftUI
import QoLCore

struct DisplayModesInfo: Identifiable {
    var id: CGDirectDisplayID, uuid: String, name: String
    var groups: [ModeGroup], current: ModeInfo?
    var isMain: Bool, mirrorOf: CGDirectDisplayID, canRotate: Bool, rotation: Int
    var native: ModeInfo?
}

final class DisplayModesFeature: Feature {
    @Setting("display-modes.favourites") var favourites: [String: [String]] = [:]   // display UUID -> mode keys
    /// Things the user made, not options: survive "Reset to defaults".
    override var keysKeptOnReset: Set<String> { ["display-modes.favourites"] }
    @Setting("display-modes.hiDPIOnly") var hiDPIOnly = false
    @Setting("display-modes.trialSeconds") var trialSeconds = 15
    @Setting("display-modes.confirm") var confirmChanges = true
    @Setting("display-modes.minWidth") var minWidth = 640
    @Setting("display-modes.minHz") var minHz = 0.0
    @Setting("display-modes.smallestFirst") var smallestFirst = false
    @Published private(set) var displays: [DisplayModesInfo] = []
    @Published private(set) var trial: TrialCountdown?
    @Published private(set) var virtualFor: CGDirectDisplayID?
    private var observers = Observers()
    private var timer: Timer?
    private var panel: FloatingPanel?
    private var revert: (@MainActor () -> Void)?, confirmKeep: (@MainActor () -> Void)?
    private var virtual: VirtualDisplay?

    init() {
        super.init(FeatureInfo(
            id: "display-modes", title: "Display Modes",
            summary: "Every resolution and refresh rate your displays offer, including the sharp HiDPI ones System Settings hides. Also rotation, mirroring and the main display.",
            icon: "aspectratio", category: .displays, risk: .caution, maturity: .beta,
            keywords: ["resolution", "hidpi", "retina", "refresh rate", "hz", "rotate", "mirror", "scaling"],
            limitations: "A change goes back by itself after 15 seconds unless you keep it. “HiDPI for this display” is experimental: it draws to a virtual display with private API and mirrors it, which costs graphics memory, may turn off HDR and variable refresh rate, and ends when the app quits. Rotation uses private API and works only where System Settings offers it."))
    }
    override func start() throws {
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in after(0.5) { self?.reload() } }
        observers.on(DisplayNames.changed) { [weak self] _ in self?.reload() }
        reload()
    }
    override func stop() {
        observers.removeAll()
        if trial != nil { finish(keep: false) }
        removeVirtual(); displays = []
    }

    func reload() {
        let s = NSScreen.screens.map { ($0.displayID, $0.deskName) }, only = hiDPIOnly, virtualID = virtual?.id
        let minWidth = minWidth, minHz = minHz, smallestFirst = smallestFirst
        // A mirrored display has no NSScreen of its own, but must stay reachable to undo the mirroring.
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let online = ids.prefix(Int(n)).filter { $0 != virtualID }
        let rotatable = Dictionary(online.map { ($0, Rotation.canRotate($0)) }, uniquingKeysWith: { a, _ in a })
        background(.global(qos: .userInitiated), { () -> [DisplayModesInfo] in
            online.map { id in
                let modes = DisplayConfig.modes(id).map(\.0)
                return DisplayModesInfo(id: id, uuid: DisplayID.uuid(id), name: s.first { $0.0 == id }?.1 ?? DisplayNames.name(id, fallback: "Display \(id)"),
                                        groups: ModeCatalog.groups(modes, hiDPIOnly: only, minWidth: minWidth, minHz: minHz, smallestFirst: smallestFirst), current: DisplayConfig.current(id).map(DisplayConfig.info),
                                        isMain: CGDisplayIsMain(id) != 0, mirrorOf: CGDisplayMirrorsDisplay(id), canRotate: rotatable[id] ?? false,
                                        rotation: Int(CGDisplayRotation(id)), native: modes.filter { !$0.isHiDPI }.max { $0.pixelWidth < $1.pixelWidth })
            }
        }) { [weak self] r in if let self, isRunning { displays = r } }
    }

    // MARK: Changes with a safety net

    func apply(_ m: ModeInfo, on d: CGDirectDisplayID) {
        guard trial == nil, let old = DisplayConfig.current(d), let new = DisplayConfig.modes(d).first(where: { $0.0 == m })?.1 else { return }
        attempt("\(m.resolution) \(m.rate)") { try DisplayConfig.set(new, on: d, .forAppOnly) }
            revert: { try? DisplayConfig.set(old, on: d, .permanently) } keep: { try? DisplayConfig.set(new, on: d, .permanently) }
    }
    func rotate(_ degrees: Int, _ d: CGDirectDisplayID) {
        let old = Int(CGDisplayRotation(d))
        guard trial == nil, old != degrees else { return }
        attempt("Rotated to \(degrees)°") { if !Rotation.set(degrees, d) { throw FeatureError("This display cannot be rotated") } }
            revert: { _ = Rotation.set(old, d) } keep: {}
    }
    func mirror(_ d: CGDirectDisplayID, of master: CGDirectDisplayID?) {
        guard trial == nil else { return }
        let old = CGDisplayMirrorsDisplay(d)
        attempt(master == nil ? "Mirroring off" : "Mirroring on") { try DisplayConfig.mirror(d, of: master, .forAppOnly) }
            revert: { try? DisplayConfig.mirror(d, of: old == kCGNullDirectDisplay ? nil : old, .permanently) }
            keep: { try? DisplayConfig.mirror(d, of: master, .permanently) }
    }
    func makeMain(_ d: CGDirectDisplayID) {
        do { try DisplayConfig.makeMain(d) } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle") }
    }
    /// Virtual HiDPI: `points` is the size things should appear at.
    func startVirtual(_ info: DisplayModesInfo, width: Int, height: Int) {
        guard trial == nil, virtual == nil else { return }
        let hz = info.current?.hz ?? 60, mm = CGDisplayScreenSize(info.id)
        attempt("HiDPI \(width) × \(height)") { [weak self] in
            guard let self else { return }
            let v = try VirtualDisplay(width: width, height: height, hz: hz > 0 ? hz : 60, name: "\(info.name) HiDPI",
                                       millimeters: mm.width > 10 ? mm : CGSize(width: 600, height: 340)) { [weak self] in self?.removeVirtual() }
            virtual = v; virtualFor = info.id
            do { try DisplayConfig.mirror(info.id, of: v.id, .forAppOnly) } catch { removeVirtual(); throw error }
        } revert: { [weak self] in self?.removeVirtual() } keep: {}
    }
    func removeVirtual() {
        guard virtual != nil else { return }
        if let d = virtualFor { try? DisplayConfig.mirror(d, of: nil, .forAppOnly) }
        virtual = nil; virtualFor = nil // releasing the object removes the display
    }

    private func attempt(_ what: String, _ go: @MainActor () throws -> Void, revert: @escaping @MainActor () -> Void, keep: @escaping @MainActor () -> Void) {
        do { try go() } catch { Toast.show(error.localizedDescription, icon: "exclamationmark.triangle"); return }
        guard confirmChanges else { keep(); after(0.8) { [weak self] in if self?.isRunning == true { self?.reload() } }; return }
        self.revert = revert; confirmKeep = keep
        trial = TrialCountdown(seconds: max(5, trialSeconds))
        timer?.invalidate()
        timer = every(1) { [weak self] in
            guard let self, var t = trial else { return }
            let out = t.tick(); trial = t
            if out { finish(keep: false) }
        }
        after(0.8) { [weak self] in // the displays need a moment before a panel can be placed
            guard let self, trial != nil else { return }
            let p = FloatingPanel(size: CGSize(width: 340, height: 170), level: .modalPanel, keyable: true) { TrialView(f: self, what: what) }
            p.onCancel = { [weak self] in self?.finish(keep: false) }
            p.center(on: NSScreen.underMouse); p.makeKeyAndOrderFront(nil); panel = p
        }
    }
    func finish(keep: Bool) {
        guard trial != nil else { return }
        timer?.invalidate(); timer = nil; trial = nil
        panel?.orderOut(nil); panel = nil
        let go = keep ? confirmKeep : revert
        revert = nil; confirmKeep = nil
        go?()
        after(0.8) { [weak self] in if self?.isRunning == true { self?.reload() } }
    }

    func toggleFavourite(_ m: ModeInfo, _ uuid: String) {
        var l = favourites[uuid] ?? []
        if let i = l.firstIndex(of: m.key) { l.remove(at: i) } else { l.append(m.key) }
        favourites[uuid] = l.isEmpty ? nil : l
    }
    override var commands: [QoLCommand] {
        displays.flatMap { d in
            (favourites[d.uuid] ?? []).compactMap { key -> QoLCommand? in
                guard let m = d.groups.flatMap(\.modes).first(where: { $0.key == key }) else { return nil }
                return QoLCommand(id: "display-modes.set-\(d.uuid.lowercased())-\(key)", title: "\(d.name): \(m.resolution)\(m.isHiDPI ? " HiDPI" : "") \(m.rate)", subtitle: "Display mode", icon: "aspectratio") { [weak self] in self?.apply(m, on: d.id) }
            }
        } + [QoLCommand(id: "display-modes.revert", title: "Undo Display Change", subtitle: "Displays", icon: "arrow.uturn.backward") { [weak self] in self?.finish(keep: false) }]
    }
    override var settingsView: AnyView? { AnyView(DisplayModesSettings(f: self).deskSettings()) }
}

struct TrialView: View {
    @ObservedObject var f: DisplayModesFeature
    let what: String
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                IconTile("display", color: .blue, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Keep this setting?").font(.headline)
                    Text(what).font(.callout).foregroundStyle(.secondary)
                }
            }
            if case .waiting(let n) = f.trial?.state {
                Text("Going back in \(n) seconds").font(.callout).monospacedDigit().foregroundStyle(.secondary).contentTransition(.numericText(countsDown: true))
            }
            HStack {
                Button("Go Back") { f.finish(keep: false) }.keyboardShortcut(.cancelAction).glassButtonStyle()
                Button("Keep") { f.finish(keep: true) }.keyboardShortcut(.defaultAction).glassButtonStyle(prominent: true)
            }.controlSize(.large).glassGroup()
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassCard(radius: GlassStyle.panel)
        .springAnimation(value: f.trial)
    }
}

struct DisplayModesSettings: View {
    @ObservedObject var f: DisplayModesFeature
    @State private var expanded: Set<CGDirectDisplayID> = []
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !f.isRunning { StatusStrip("Turn this on to see your displays.", symbol: "power") }
            if f.trial != nil { StatusStrip("Confirm or undo the last change first.", symbol: "hourglass", color: .orange) }
            ForEach(f.displays) { d in DisplayModesCard(f: f, d: d, expanded: Binding(get: { expanded.contains(d.id) }, set: { if $0 { expanded.insert(d.id) } else { expanded.remove(d.id) } })).rowTransition() }
            if f.isRunning {
                SettingsGroup("Safety", footer: "Without confirmation a change sticks at once. Only turn this off if every mode works on your displays.") {
                    ToggleRow("Ask to keep each change", isOn: $f.confirmChanges)
                    if f.confirmChanges { DetailSlider("Go back after", value: .double($f.trialSeconds), in: 5...60, step: 1) { "\(Int($0)) s" }.rowTransition() }
                }
                .springAnimation(value: f.confirmChanges)
                SettingsGroup("Lists", footer: "Filters the sizes shown above.") {
                    ToggleRow("Show only HiDPI modes", isOn: $f.hiDPIOnly)
                    ToggleRow("Smallest sizes first", isOn: $f.smallestFirst)
                    DetailSlider("Hide sizes narrower than", value: .double($f.minWidth), in: 320...1920, step: 64) { "\(Int($0)) px" }
                    DetailSlider("Hide refresh rates below", value: $f.minHz, in: 0...120) { $0 < 1 ? "Off" : "\(Int($0)) Hz" }
                }
                .onChange(of: f.hiDPIOnly) { f.reload() }.onChange(of: f.smallestFirst) { f.reload() }
                .onChange(of: f.minWidth) { f.reload() }.onChange(of: f.minHz) { f.reload() }
            }
        }
        .disabled(f.trial != nil)
        .springAnimation(value: f.displays.map(\.id))
        .springAnimation(value: f.trial != nil)
    }
}

/// One display: what it shows now, favourite sizes, every size on request, and arrangement actions.
struct DisplayModesCard: View {
    @ObservedObject var f: DisplayModesFeature
    let d: DisplayModesInfo
    @Binding var expanded: Bool
    @Namespace private var ns
    private var mirrored: Bool { d.mirrorOf != kCGNullDirectDisplay }
    var body: some View {
        let fav = f.favourites[d.uuid] ?? []
        let favs = d.groups.filter { $0.modes.contains { fav.contains($0.key) } }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                IconTile(CGDisplayIsBuiltin(d.id) != 0 ? "laptopcomputer" : "display", color: .blue, size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(d.name).font(.headline).lineLimit(1)
                        if d.isMain { GlassBadge("Main", color: .accentColor, icon: "menubar.rectangle") }
                        if mirrored { GlassBadge("Mirrored", color: .purple, icon: "rectangle.on.rectangle") }
                        if f.virtualFor == d.id { GlassBadge("Virtual HiDPI", color: .orange, icon: "sparkles") }
                    }
                    Text(d.current.map { "\($0.resolution)\($0.isHiDPI ? " HiDPI" : "")  ·  \($0.rate)" } ?? "Unknown mode")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit().contentTransition(.numericText())
                }
                Spacer()
            }
            if !favs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Favourites").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(favs) { row($0, ns: "fav").rowTransition() }
                }
            }
            Button { Motion.animate { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(expanded ? "Hide sizes" : "All \(d.groups.count) sizes")
                    Spacer()
                }
                .contentShape(.rect)
            }
            .buttonStyle(.pressable).foregroundStyle(.secondary)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                VStack(spacing: 4) { ForEach(d.groups) { row($0, ns: "all") } }
                    .motionTransition(.opacity.combined(with: .move(edge: .top)))
            }
            HStack(spacing: 8) {
                Button("Make Main", systemImage: "menubar.rectangle") { f.makeMain(d.id) }.disabled(d.isMain || mirrored)
                if mirrored, f.virtualFor != d.id { Button("Stop Mirroring", systemImage: "rectangle.on.rectangle.slash") { f.mirror(d.id, of: nil) } }
                else if f.displays.count > 1, f.virtualFor != d.id {
                    Menu { ForEach(f.displays.filter { $0.id != d.id }) { o in Button("Show \(o.name) here") { f.mirror(d.id, of: o.id) } } } label: { Label("Mirror", systemImage: "rectangle.on.rectangle") }.fixedSize()
                }
                Menu { ForEach([0, 90, 180, 270], id: \.self) { a in Button("\(a)°") { f.rotate(a, d.id) }.disabled(a == d.rotation) } } label: { Label("Rotate", systemImage: "rotate.right") }
                    .fixedSize().disabled(!d.canRotate)
                    .help(d.canRotate ? "" : "macOS does not offer rotation for this display")
                if f.virtualFor == d.id { Button("Stop Virtual HiDPI", systemImage: "xmark.circle") { f.removeVirtual() } }
                else if let n = d.native, f.virtualFor == nil, !mirrored, !d.groups.contains(where: { $0.hiDPI && $0.width >= n.pixelWidth * 2 / 3 }) {
                    Menu {
                        ForEach([1.0, 0.75, 0.5], id: \.self) { k in
                            let w = Int(Double(n.pixelWidth) * k) & ~1, h = Int(Double(n.pixelHeight) * k) & ~1
                            Button(String("Like \(w) × \(h)")) { f.startVirtual(d, width: w, height: h) }
                        }
                    } label: { Label("HiDPI for This Display", systemImage: "sparkles") }.fixedSize()
                }
            }
            .labelStyle(.titleAndIcon).controlSize(.small)
        }
        .padding(16)
        .glassCard()
        .springAnimation(value: favs.map(\.id))
        .springAnimation(value: d.current?.key)
    }
    private func row(_ g: ModeGroup, ns id: String) -> some View {
        let active = d.current.map { $0.width == g.width && $0.height == g.height && $0.isHiDPI == g.hiDPI } ?? false
        let best = g.best(near: d.current?.hz ?? 60)
        return HStack {
            Image(systemName: active ? "checkmark.circle.fill" : "circle").symbolRenderingMode(.hierarchical).foregroundStyle(active ? Color.accentColor : Color.secondary.opacity(0.4))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 16).accessibilityHidden(!active)
            Text(verbatim: "\(g.width) × \(g.height)").monospacedDigit().fontWeight(active ? .semibold : .regular)
            if g.hiDPI { GlassBadge("HiDPI", color: .accentColor) }
            Spacer()
            if g.modes.count > 1 {
                Menu(active ? d.current?.rate ?? "Rate" : best?.rate ?? "Rate") { ForEach(g.modes) { m in Button(m.rate) { f.apply(m, on: d.id) } } }.fixedSize().controlSize(.small)
            } else { Text(best?.rate ?? "").font(.caption).foregroundStyle(.secondary) }
            Button("Use") { if let best { f.apply(best, on: d.id) } }.controlSize(.small).disabled(active)
            if let best {
                let on = g.modes.contains { f.favourites[d.uuid]?.contains($0.key) == true }
                GlassIconButton(on ? "star.fill" : "star", on ? "Remove from favourites" : "Add to favourites", tint: on ? .yellow : nil, size: .mini) {
                    if on { g.modes.filter { f.favourites[d.uuid]?.contains($0.key) == true }.forEach { f.toggleFavourite($0, d.uuid) } } else { f.toggleFavourite(best, d.uuid) }
                }
                .contentTransition(.symbolEffect(.replace)).bounce(on: on)
            }
        }
        .padding(.vertical, 3).padding(.horizontal, 8)
        .selectionGlass(active, tint: .accentColor, radius: GlassStyle.control, stroke: false, in: ns, id: id)
    }
}

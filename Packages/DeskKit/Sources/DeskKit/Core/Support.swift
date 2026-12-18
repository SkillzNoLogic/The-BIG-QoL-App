import AppKit
import SwiftUI
import QoLCore

/// SwiftUI also exports a `Settings`; inside this module the name always means ours.
typealias Settings = QoLCore.Settings

/// Symbols that are not in the SDK. Every lookup may fail and every caller handles nil.
enum Private {
    private static let handles: [UnsafeMutableRawPointer] = paths.compactMap { dlopen($0, RTLD_LAZY) }
    private static let paths: [String] = [
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
        "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
        "/System/Library/PrivateFrameworks/login.framework/login",
        "/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel",
        "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
        "/System/Library/Frameworks/IOKit.framework/IOKit",
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
    ]

    static func symbol<T>(_ name: String, as: T.Type) -> T? {
        for h in handles { if let p = dlsym(h, name) { return unsafeBitCast(p, to: T.self) } }
        return nil
    }
    static func loadAll() { _ = handles.count }
}

/// Collects notification observers so that `stop()` can drop them all at once.
@MainActor final class Observers {
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    func on(_ name: Notification.Name, _ center: NotificationCenter = .default, _ block: @escaping @MainActor (Notification) -> Void) {
        tokens.append((center, center.addObserver(forName: name, object: nil, queue: .main) { n in
            MainActor.assumeIsolated { block(n) }
        }))
    }
    func workspace(_ name: Notification.Name, _ block: @escaping @MainActor (Notification) -> Void) {
        on(name, NSWorkspace.shared.notificationCenter, block)
    }
    func removeAll() { tokens.forEach { $0.0.removeObserver($0.1) }; tokens = [] }
    var isEmpty: Bool { tokens.isEmpty }
}

extension Notification {
    var app: NSRunningApplication? { userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
}

@MainActor func every(_ seconds: TimeInterval, _ block: @escaping @MainActor () -> Void) -> Timer {
    let t = Timer(timeInterval: seconds, repeats: true) { _ in MainActor.assumeIsolated { block() } }
    t.tolerance = seconds / 5
    RunLoop.main.add(t, forMode: .common)
    return t
}

@MainActor func after(_ seconds: TimeInterval, _ block: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { block() } }
}

/// Runs `work` on `queue`, then `then` on the main thread.
func background<T>(_ queue: DispatchQueue, _ work: @escaping () -> T, then: (@MainActor (T) -> Void)? = nil) {
    queue.async {
        let r = work()
        guard let then else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { then(r) } }
    }
}

/// Same, on the Accessibility queue.
func background<T>(_ work: @escaping () -> T, then: (@MainActor (T) -> Void)? = nil) { background(AX.queue, work, then: then) }

extension Feature {
    /// True when the user switched the feature off, false when the app merely quits. Lets a feature leave a
    /// persistent system setting alone on quit instead of flipping it (and restarting the Dock) every launch.
    var isBeingDisabled: Bool { !FeatureRegistry.shared.isEnabled(self) }
}

// MARK: - System preferences with undo

enum PrefHost: String, Codable { case any, current }

struct PrefKey: Codable, Hashable {
    var domain: String, key: String, host: PrefHost
    init(_ domain: String, _ key: String, host: PrefHost = .any) { self.domain = domain; self.key = key; self.host = host }
}

protocol PrefStore {
    func read(_ k: PrefKey) -> Any?
    func write(_ k: PrefKey, _ value: Any?)
}

struct SystemPrefStore: PrefStore {
    private func host(_ k: PrefKey) -> CFString { k.host == .any ? kCFPreferencesAnyHost : kCFPreferencesCurrentHost }
    private func domain(_ k: PrefKey) -> CFString { k.domain == "-g" ? kCFPreferencesAnyApplication : k.domain as CFString }
    func read(_ k: PrefKey) -> Any? {
        CFPreferencesSynchronize(domain(k), kCFPreferencesCurrentUser, host(k))
        return CFPreferencesCopyValue(k.key as CFString, domain(k), kCFPreferencesCurrentUser, host(k))
    }
    func write(_ k: PrefKey, _ value: Any?) {
        guard !Settings.isTesting else { return }
        CFPreferencesSetValue(k.key as CFString, value as CFPropertyList?, domain(k), kCFPreferencesCurrentUser, host(k))
        CFPreferencesSynchronize(domain(k), kCFPreferencesCurrentUser, host(k))
    }
}

/// Changes system preferences and remembers what was there before, across launches.
final class PrefRecorder {
    private struct Original: Codable { var key: PrefKey; var plist: Data? }
    /// Where the values from before the first change are kept: internal state, kept by "Reset to defaults".
    let storageKey: String
    private let store: PrefStore
    private var originals: [Original]
    init(_ storageKey: String, store: PrefStore = SystemPrefStore()) {
        self.storageKey = storageKey; self.store = store
        originals = Settings.load(storageKey) ?? []
    }
    var hasChanges: Bool { !originals.isEmpty }
    func current(_ k: PrefKey) -> Any? { store.read(k) }

    /// Returns true when the stored value changed. nil removes the key.
    @discardableResult func set(_ k: PrefKey, _ value: Any?) -> Bool {
        let now = store.read(k)
        if same(now, value) { return false }
        if !originals.contains(where: { $0.key == k }) {
            let d = now.flatMap { try? PropertyListSerialization.data(fromPropertyList: [$0], format: .binary, options: 0) }
            originals.append(Original(key: k, plist: d))
            Settings.save(originals, storageKey)
        }
        store.write(k, value)
        return true
    }
    /// Puts one key back (used when a single option is switched off again).
    @discardableResult func restore(_ k: PrefKey) -> Bool {
        guard let i = originals.firstIndex(where: { $0.key == k }) else { return false }
        let o = originals.remove(at: i)
        let v = o.plist.flatMap { (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) as? [Any])?.first }
        let changed = !same(store.read(k), v)
        store.write(k, v)
        Settings.save(originals, storageKey)
        return changed
    }
    @discardableResult func restoreAll() -> Bool { originals.map(\.key).reduce(false) { restore($1) || $0 } }

    private func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): (a as AnyObject).isEqual(b)
        default: false
        }
    }
}

@MainActor enum DockProcess {
    static func restart() {
        guard !Settings.isTesting else { return }
        Task { _ = await Shell.run("/usr/bin/killall", ["Dock"]) }
    }
}

// MARK: - Shared views

/// SwiftUI content which reacts to the first click although its window is not active.
final class ClickHost<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
extension FloatingPanel {
    static func clickable<V: View>(size: CGSize, level: NSWindow.Level, @ViewBuilder _ view: () -> V) -> FloatingPanel {
        let p = FloatingPanel(size: size, level: level) { EmptyView() }
        let h = ClickHost(rootView: view())
        h.sizingOptions = []
        p.contentView = h
        return p
    }
}

// MARK: - Glass and motion helpers (built on QoLCore's GlassStyle and Motion)

/// Any transition that moves or scales becomes a plain fade with Reduce Motion.
private struct MotionTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let transition: AnyTransition
    func body(content: Content) -> some View { content.transition(reduce ? .opacity : transition) }
}

/// A highlight that slides from item to item with `matchedGeometryEffect`; with Reduce Motion it appears in place.
private struct SlidingSelection: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let id: String, ns: Namespace.ID?
    func body(content: Content) -> some View {
        if let ns, !reduce { content.matchedGeometryEffect(id: id, in: ns) } else { content }
    }
}

/// Tinted glass behind a selected or hovered item, with a hairline in the tint. Nothing when `on` is false.
/// Given a namespace, the highlight slides between the items that share it.
private struct SelectionGlass<S: InsettableShape>: ViewModifier {
    let on: Bool, shape: S, tint: Color, stroke: Bool, ns: Namespace.ID?, id: String
    func body(content: Content) -> some View {
        content.background {
            if on {
                shape.fill(tint.opacity(0.12))
                    .glassSurface(shape, tint: tint.opacity(0.55))
                    .overlay { if stroke { shape.strokeBorder(tint, lineWidth: 1.5) } }
                    .modifier(SlidingSelection(id: id, ns: ns))
            }
        }
    }
}

/// A symbol that bounces once when `value` changes, unless Reduce Motion is on.
private struct BounceOnChange<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let value: V
    func body(content: Content) -> some View {
        if reduce { content } else { content.symbolEffect(.bounce, value: value) }
    }
}

extension View {
    /// `transition`, or only a fade with Reduce Motion.
    func motionTransition(_ transition: AnyTransition) -> some View { modifier(MotionTransition(transition: transition)) }
    /// Insertion and removal of a row in an editable list: slides in from above, shrinks away; fades with Reduce Motion.
    func rowTransition() -> some View {
        motionTransition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .scale(scale: 0.94, anchor: .top).combined(with: .opacity)))
    }
    /// Tinted glass behind a selected item (continuous rounded rectangle by default). Pass `in:` to make it slide.
    func selectionGlass(_ on: Bool, tint: Color, radius: CGFloat = GlassStyle.control, stroke: Bool = true, in ns: Namespace.ID? = nil, id: String = "selection") -> some View {
        modifier(SelectionGlass(on: on, shape: RoundedRectangle(cornerRadius: radius, style: .continuous), tint: tint, stroke: stroke, ns: ns, id: id))
    }
    /// Bounces an SF Symbol when `value` changes (nothing with Reduce Motion).
    func bounce<V: Equatable>(on value: V) -> some View { modifier(BounceOnChange(value: value)) }
    /// Root style of every DeskKit settings page: glass buttons and hierarchical symbols, unless a control says otherwise.
    func deskSettings() -> some View { glassButtonStyle().symbolRenderingMode(.hierarchical) }
}

/// A short "nothing here" line for small lists inside a settings card, where `EmptyStateView` would be too tall.
struct EmptyRow: View {
    let text: String, symbol: String
    init(_ text: String, symbol: String = "tray") { self.text = text; self.symbol = symbol }
    var body: some View {
        Label(text, systemImage: symbol).foregroundStyle(.secondary).symbolRenderingMode(.hierarchical)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2).rowTransition()
    }
}

/// Small round glass button with an SF Symbol, for list rows (move, remove, edit) and floating controls.
struct GlassIconButton: View {
    let symbol: String, label: String
    var tint: Color? = nil
    var size: ControlSize = .small
    let action: () -> Void
    init(_ symbol: String, _ label: String, tint: Color? = nil, size: ControlSize = .small, action: @escaping () -> Void) {
        self.symbol = symbol; self.label = label; self.tint = tint; self.size = size; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).symbolRenderingMode(.hierarchical).foregroundStyle(tint ?? Color.primary)
                .fontWeight(.semibold).frame(width: 14, height: 14)
        }
        .glassButtonStyle().buttonBorderShape(.circle).controlSize(size)
        .accessibilityLabel(label).help(label)
    }
}

struct AppIcon: View {
    let bundleID: String
    var size: CGFloat = 18
    var body: some View {
        Group {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable()
            } else { Image(systemName: "app.dashed").resizable() }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

@MainActor enum AppNames {
    private static var cache: [String: String] = [:]
    static func name(_ bundleID: String) -> String {
        if let n = cache[bundleID] { return n }
        let n = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? bundleID
        cache[bundleID] = n
        return n
    }
}

/// The red minus button that takes a row out of a list.
struct RemoveButton: View {
    let label: String
    var size: ControlSize = .small
    let action: () -> Void
    init(_ label: String, size: ControlSize = .small, action: @escaping () -> Void) { self.label = label; self.size = size; self.action = action }
    var body: some View { GlassIconButton("minus", label, tint: .red, size: size, action: action) }
}

/// Editable list of apps by bundle identifier.
struct AppListEditor: View {
    let title: String, footer: String?, empty: String
    @Binding var apps: [String]
    init(_ title: String, apps: Binding<[String]>, empty: String = "No apps added", footer: String? = nil) {
        self.title = title; _apps = apps; self.empty = empty; self.footer = footer
    }
    var body: some View {
        // Built-in lists name popular apps; the ones that are not installed only add noise.
        let shown = apps.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
        SettingsGroup(title, footer: footer) {
            if shown.isEmpty {
                EmptyStateView(empty, symbol: "app.dashed", action: ("Add App…", { add(pick()) })).padding(-12).transition(.opacity)
            } else {
                ForEach(shown, id: \.self) { id in
                    HStack {
                        AppIcon(bundleID: id); Text(AppNames.name(id)); Spacer()
                        RemoveButton("Remove \(AppNames.name(id))") { apps.removeAll { $0 == id } }
                    }
                    .rowTransition()
                }
                AddAppButton { add($0) }
            }
        }
        .springAnimation(value: shown)
    }
    private func add(_ id: String?) { if let id, !apps.contains(id) { apps.append(id) } }
    private func pick() -> String? { pickApplication().flatMap { Bundle(url: $0)?.bundleIdentifier } }
}

struct AddAppButton: View {
    var title = "Add App…"
    let add: (String) -> Void
    var body: some View {
        Button { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier { add(id) } } label: { Label(title, systemImage: "plus").labelStyle(.titleAndIcon) }
            .glassButtonStyle()
    }
}

extension Binding {
    /// Lets a slider drive an integer or other numeric setting.
    static func double(_ b: Binding<Int>) -> Binding<Double> where Value == Double {
        Binding<Double>(get: { Double(b.wrappedValue) }, set: { b.wrappedValue = Int($0.rounded()) })
    }
}

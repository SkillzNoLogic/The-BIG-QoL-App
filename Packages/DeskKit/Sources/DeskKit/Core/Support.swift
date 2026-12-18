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

// MARK: - Liquid Glass helpers (DeskKit-local, built on the QoLCore glass helpers)

/// DeskKit draws glass only through the `desk…` modifiers below, which forward to the QoLCore helpers.
@MainActor enum DeskGlass {
    /// Tests only: draw the macOS 15 look, because offscreen renders cannot capture real Liquid Glass.
    static var forceFallback = false
}

extension View {
    @ViewBuilder func deskSurface<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if DeskGlass.forceFallback {
            background { ZStack { shape.fill(.ultraThinMaterial); if let tint { shape.fill(tint.opacity(0.18)) }; shape.stroke(.white.opacity(0.14), lineWidth: 0.6) } }
        } else { glassSurface(shape, tint: tint, interactive: interactive) }
    }
    func deskCard(radius: CGFloat = GlassStyle.card, tint: Color? = nil, interactive: Bool = false) -> some View {
        deskSurface(RoundedRectangle(cornerRadius: radius, style: .continuous), tint: tint, interactive: interactive)
    }
    @ViewBuilder func deskButtonStyle(prominent: Bool = false) -> some View {
        if DeskGlass.forceFallback { if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) } }
        else { glassButtonStyle(prominent: prominent) }
    }
    @ViewBuilder func deskGroup(spacing: CGFloat = 12) -> some View {
        if DeskGlass.forceFallback { self } else { glassGroup(spacing: spacing) }
    }
}

extension Animation {
    /// The one motion used for DeskKit's panels and highlights: a short, well-damped spring.
    static let desk = Animation.spring(response: 0.32, dampingFraction: 0.82)
}

/// Animates `value` changes with the DeskKit spring, or not at all with Reduce Motion on.
private struct DeskAnimation<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: V
    func body(content: Content) -> some View { content.animation(reduceMotion ? nil : .desk, value: value) }
}

/// Tinted glass behind a selected or hovered item, with a hairline in the tint. Nothing when `on` is false.
private struct SelectionGlass<S: InsettableShape>: ViewModifier {
    let on: Bool, shape: S, tint: Color, stroke: Bool
    func body(content: Content) -> some View {
        if on {
            content
                .deskSurface(shape, tint: tint.opacity(0.55))
                .overlay { if stroke { shape.strokeBorder(tint, lineWidth: 1.5) } }
        } else { content }
    }
}

extension View {
    func deskAnimation<V: Equatable>(_ value: V) -> some View { modifier(DeskAnimation(value: value)) }
    /// Tinted glass behind a selected item (continuous rounded rectangle by default).
    func selectionGlass(_ on: Bool, tint: Color, radius: CGFloat = GlassStyle.control, stroke: Bool = true) -> some View {
        modifier(SelectionGlass(on: on, shape: RoundedRectangle(cornerRadius: radius, style: .continuous), tint: tint, stroke: stroke))
    }
    /// Root style of every DeskKit settings page: glass buttons and hierarchical symbols, unless a control says otherwise.
    func deskSettings() -> some View { deskButtonStyle().symbolRenderingMode(.hierarchical) }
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
        .deskButtonStyle().buttonBorderShape(.circle).controlSize(size)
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

/// Editable list of apps by bundle identifier.
struct AppListEditor: View {
    let title: String, footer: String?, empty: String
    @Binding var apps: [String]
    init(_ title: String, apps: Binding<[String]>, empty: String = "No apps added", footer: String? = nil) {
        self.title = title; _apps = apps; self.empty = empty; self.footer = footer
    }
    var body: some View {
        SettingsGroup(title, footer: footer) {
            if apps.isEmpty { Text(empty).foregroundStyle(.secondary) }
            // Built-in lists name popular apps; the ones that are not installed only add noise.
            ForEach(apps.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }, id: \.self) { id in
                HStack {
                    AppIcon(bundleID: id); Text(AppNames.name(id)); Spacer()
                    GlassIconButton("minus", "Remove \(AppNames.name(id))", tint: .red) { apps.removeAll { $0 == id } }
                }
            }
            AddAppButton { if !apps.contains($0) { apps.append($0) } }
        }
    }
}

struct AddAppButton: View {
    var title = "Add App…"
    let add: (String) -> Void
    var body: some View {
        Button { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier { add(id) } } label: { Label(title, systemImage: "plus").labelStyle(.titleAndIcon) }
            .deskButtonStyle()
    }
}

extension Binding {
    /// Lets a slider drive an integer or other numeric setting.
    static func double(_ b: Binding<Int>) -> Binding<Double> where Value == Double {
        Binding<Double>(get: { Double(b.wrappedValue) }, set: { b.wrappedValue = Int($0.rounded()) })
    }
}

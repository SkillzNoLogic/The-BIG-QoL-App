import SwiftUI
import AppKit

/// Standard building blocks so that every feature page looks the same.
public struct SettingsGroup<Content: View>: View {
    let title: String?, footer: String?, content: Content
    public init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.footer = footer; self.content = content()
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 6) }
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 14)
                .glassCard(radius: GlassStyle.card)
            if let footer { Text(footer).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6) }
        }
    }
}

public struct SettingsRow<Control: View>: View {
    let title: String, detail: String?, control: Control
    public init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title; self.detail = detail; self.control = control()
    }
    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 16)
            control.labelsHidden()
        }
    }
}

public struct SliderRow: View {
    let title: String; @Binding var value: Double; let range: ClosedRange<Double>; let format: (Double) -> String
    public init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, format: @escaping (Double) -> String = { String(format: "%.1f", $0) }) {
        self.title = title; _value = value; self.range = range; self.format = format
    }
    public var body: some View {
        SettingsRow(title) {
            HStack { Slider(value: $value, in: range) { Text(title) }.frame(width: 180); Text(format(value)).monospacedDigit().numericTransition().frame(width: 52, alignment: .trailing) }
        }
    }
}

/// Binding to a property of a class instance outside a view's observed objects.
@MainActor public func bind<O: AnyObject, V>(_ o: O, _ k: ReferenceWritableKeyPath<O, V>) -> Binding<V> {
    Binding(get: { o[keyPath: k] }, set: { o[keyPath: k] = $0 })
}

/// Pick an installed app. Returns its bundle URL.
@MainActor public func pickApplication() -> URL? {
    let p = NSOpenPanel()
    p.allowedContentTypes = [.application]; p.directoryURL = URL(fileURLWithPath: "/Applications"); p.prompt = "Choose"
    NSApp.activate()
    return p.runModal() == .OK ? p.url : nil
}

/// Modal confirmation. Always false in tests.
@MainActor public func confirm(_ title: String, _ message: String, button: String, destructive: Bool = true) -> Bool {
    guard !Settings.isTesting else { return false }
    let a = NSAlert(); a.messageText = title; a.informativeText = message; a.alertStyle = destructive ? .critical : .informational
    let b = a.addButton(withTitle: button); b.hasDestructiveAction = destructive
    let c = a.addButton(withTitle: "Cancel")
    if destructive { b.keyEquivalent = ""; c.keyEquivalent = "\r" }
    NSApp.activate()
    return a.runModal() == .alertFirstButtonReturn
}

/// Borderless floating panel hosting SwiftUI. Non-activating by default: does not steal focus.
public final class FloatingPanel: NSPanel {
    private let keyable: Bool
    public var onCancel: (() -> Void)?
    public init<V: View>(size: CGSize, level: NSWindow.Level = .floating, keyable: Bool = false, clickThrough: Bool = false, @ViewBuilder _ view: () -> V) {
        self.keyable = keyable
        super.init(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false; backgroundColor = .clear; hasShadow = false; hidesOnDeactivate = false
        isReleasedWhenClosed = false; ignoresMouseEvents = clickThrough; animationBehavior = .none
        let h = NSHostingView(rootView: view())
        h.sizingOptions = []
        contentView = h
    }
    public override var canBecomeKey: Bool { keyable }
    public override func cancelOperation(_ sender: Any?) { onCancel?() }
    public func center(on s: NSScreen?) {
        guard let f = (s ?? NSScreen.main)?.visibleFrame else { return }
        setFrameOrigin(CGPoint(x: f.midX - frame.width / 2, y: f.midY - frame.height / 2))
    }
}

public extension NSScreen {
    static var underMouse: NSScreen? { screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? main }
    var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0 }
    var hasNotch: Bool { safeAreaInsets.top > 0 && auxiliaryTopLeftArea != nil }
}

/// Short on-screen message. If the notch is running it shows there, otherwise as a pill near the bottom.
@MainActor public enum Toast {
    /// Set by the notch. Return true when handled.
    public static var presenter: ((_ text: String, _ icon: String) -> Bool)?
    private static var panel: FloatingPanel?
    private static var work: DispatchWorkItem?
    public static func show(_ text: String, icon: String = "checkmark.circle") {
        guard !Settings.isTesting else { return }
        if presenter?(text, icon) == true { return }
        panel?.orderOut(nil); work?.cancel()
        let p = FloatingPanel(size: CGSize(width: 420, height: 60), level: .statusBar, clickThrough: true) {
            Label(text, systemImage: icon).font(.callout.weight(.medium)).lineLimit(2).padding(.horizontal, 18).padding(.vertical, 11)
                .glassSurface(Capsule()).shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if let f = NSScreen.underMouse?.visibleFrame { p.setFrameOrigin(CGPoint(x: f.midX - 210, y: f.minY + 60)) }
        p.orderFrontRegardless(); panel = p
        let w = DispatchWorkItem { panel?.orderOut(nil); panel = nil }
        work = w; DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }
}

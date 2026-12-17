import AppKit
import ApplicationServices
import QoLCore

/// Accessibility helpers. Everything here can block on a hung app, so call it on `AX.queue`, not on the main thread.
enum AX {
    static let queue = DispatchQueue(label: "qol.desk.ax", qos: .userInteractive, attributes: .concurrent)
    static let timeout: Float = 0.6
    private static let globalTimeout: Void = { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeout) }()

    static func app(_ pid: pid_t) -> AXUIElement {
        _ = globalTimeout // covers child elements, which do not inherit the app element's timeout
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, timeout)
        return e
    }
    static func value(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
    }
    static func string(_ e: AXUIElement, _ key: String) -> String? { value(e, key) as? String }
    static func bool(_ e: AXUIElement, _ key: String) -> Bool { value(e, key) as? Bool ?? false }
    static func element(_ e: AXUIElement, _ key: String) -> AXUIElement? {
        guard let v = value(e, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func elements(_ e: AXUIElement, _ key: String) -> [AXUIElement] { value(e, key) as? [AXUIElement] ?? [] }
    static func point(_ e: AXUIElement, _ key: String) -> CGPoint? {
        guard let v = value(e, key), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }
    static func size(_ e: AXUIElement, _ key: String) -> CGSize? {
        guard let v = value(e, key), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = point(e, kAXPositionAttribute), let s = size(e, kAXSizeAttribute) else { return nil }
        return CGRect(origin: p, size: s)
    }
    @discardableResult static func set(_ e: AXUIElement, _ key: String, _ v: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(e, key as CFString, v) == .success
    }
    @discardableResult static func press(_ e: AXUIElement) -> Bool { AXUIElementPerformAction(e, kAXPressAction as CFString) == .success }

    static func windows(_ pid: pid_t) -> [AXWindow] {
        elements(app(pid), kAXWindowsAttribute).map { AXWindow($0, pid: pid) }
    }
    static func focusedWindow(_ pid: pid_t) -> AXWindow? {
        let a = app(pid)
        return (element(a, kAXFocusedWindowAttribute) ?? element(a, kAXMainWindowAttribute) ?? elements(a, kAXWindowsAttribute).first)
            .map { AXWindow($0, pid: pid) }
    }
    static func window(_ pid: pid_t, id: CGWindowID) -> AXWindow? { windows(pid).first { $0.id == id } }

    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindow = Private.symbol("_AXUIElementGetWindow", as: GetWindow.self)
    static func windowID(_ e: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard let getWindow, getWindow(e, &id) == .success, id != 0 else { return nil }
        return id
    }
}

/// One window of any app. Coordinates are global with the origin at the top left of the primary display.
struct AXWindow: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    init(_ e: AXUIElement, pid: pid_t) { element = e; self.pid = pid }

    var id: CGWindowID? { AX.windowID(element) }
    var title: String { AX.string(element, kAXTitleAttribute) ?? "" }
    var subrole: String { AX.string(element, kAXSubroleAttribute) ?? "" }
    var isStandard: Bool { subrole == kAXStandardWindowSubrole }
    var isMinimized: Bool { AX.bool(element, kAXMinimizedAttribute) }
    var isFullScreen: Bool { AX.bool(element, "AXFullScreen") }
    var hasSheet: Bool { AX.elements(element, kAXChildrenAttribute).contains { AX.string($0, kAXRoleAttribute) == kAXSheetRole } }
    var frame: CGRect? { AX.frame(element) }

    @discardableResult func setMinimized(_ on: Bool) -> Bool { AX.set(element, kAXMinimizedAttribute, on as CFBoolean) }
    @discardableResult func setFullScreen(_ on: Bool) -> Bool { AX.set(element, "AXFullScreen", on as CFBoolean) }
    @discardableResult func close() -> Bool { AX.element(element, kAXCloseButtonAttribute).map(AX.press) ?? false }
    func raise() { AXUIElementPerformAction(element, kAXRaiseAction as CFString) }
    @discardableResult func setOrigin(_ p: CGPoint) -> Bool {
        var p = p
        return AXValueCreate(.cgPoint, &p).map { AX.set(element, kAXPositionAttribute, $0) } ?? false
    }
    @discardableResult func setSize(_ s: CGSize) -> Bool {
        var s = s
        return AXValueCreate(.cgSize, &s).map { AX.set(element, kAXSizeAttribute, $0) } ?? false
    }
    /// Moves and resizes. Returns the frame the app actually accepted: apps may enforce minimum sizes.
    @discardableResult func setFrame(_ r: CGRect) -> CGRect? {
        let app = AX.app(pid)
        // Apps animate AX moves while this flag is set (VoiceOver-style clients), which breaks multi-step resizing.
        let enhanced = AX.bool(app, "AXEnhancedUserInterface")
        if enhanced { AX.set(app, "AXEnhancedUserInterface", false as CFBoolean) }
        defer { if enhanced { AX.set(app, "AXEnhancedUserInterface", true as CFBoolean) } }
        // Size first so that it fits before moving to a smaller display, again afterwards because the
        // first attempt is limited by the display the window came from.
        setSize(r.size); setOrigin(r.origin); setSize(r.size)
        return frame
    }
}

@MainActor enum Focus {
    private typealias GetPSN = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SetFront = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError

    /// Brings one window to the front, switching Space when it lives on another one.
    static func window(pid: pid_t, id: CGWindowID?, unminimize: Bool = true) {
        guard !Settings.isTesting else { return }
        let app = NSRunningApplication(processIdentifier: pid)
        if app?.isHidden == true { app?.unhide() }
        if let id, let psnFor = Private.symbol("GetProcessForPID", as: GetPSN.self),
           let front = Private.symbol("_SLPSSetFrontProcessWithOptions", as: SetFront.self) {
            var psn = ProcessSerialNumber()
            if psnFor(pid, &psn) == noErr { _ = front(&psn, id, 0x200) } else { app?.activate() }
        } else { app?.activate() }
        guard let id else { return }
        background({
            guard let w = AX.window(pid, id: id) else { return }
            if unminimize, w.isMinimized { w.setMinimized(false) }
            w.raise()
            AX.set(w.element, kAXMainAttribute, true as CFBoolean)
        })
    }

    /// The frontmost app that is not us.
    static var frontPID: pid_t? {
        guard let a = NSWorkspace.shared.frontmostApplication, a.processIdentifier != getpid() else { return nil }
        return a.processIdentifier
    }
    /// Runs `body` off the main thread with the focused window of the frontmost app.
    static func withFocusedWindow(_ body: @escaping (AXWindow) -> String?) {
        guard let pid = frontPID else { Toast.show("No window is focused", icon: "macwindow"); return }
        background({ AX.focusedWindow(pid).map(body) ?? "This app has no window to work with" }) { message in
            if let message { Toast.show(message, icon: "macwindow") }
        }
    }
}

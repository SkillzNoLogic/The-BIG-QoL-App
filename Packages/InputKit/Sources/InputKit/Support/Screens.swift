import AppKit
import IOKit
import QoLCore

/// Conversions between Quartz (top-left origin, y down) and Cocoa (bottom-left origin, y up) global space.
/// Both share the primary display's origin, so displays left of or above it have negative coordinates.
enum Geo {
    static func flip(_ p: CGPoint, primaryHeight h: CGFloat) -> CGPoint { CGPoint(x: p.x, y: h - p.y) }
    static func flip(_ r: CGRect, primaryHeight h: CGFloat) -> CGRect { CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height) }
    static func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
    /// Index of the rectangle that contains `p`, treating the far edges as inside (the cursor can sit on them).
    static func index(of p: CGPoint, in rects: [CGRect]) -> Int? {
        rects.firstIndex { p.x >= $0.minX && p.x < $0.maxX && p.y >= $0.minY && p.y < $0.maxY }
            ?? rects.firstIndex { p.x >= $0.minX && p.x <= $0.maxX && p.y >= $0.minY && p.y <= $0.maxY }
    }
    static func fit(_ s: CGSize, in box: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return .zero }
        let k = min(box.width / s.width, box.height / s.height, 1)
        return CGSize(width: s.width * k, height: s.height * k)
    }
}

@MainActor enum Screens {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height }
    static func toCocoa(_ p: CGPoint) -> CGPoint { Geo.flip(p, primaryHeight: primaryHeight) }
    static func toCocoa(_ r: CGRect) -> CGRect { Geo.flip(r, primaryHeight: primaryHeight) }
    static func toQuartz(_ r: CGRect) -> CGRect { Geo.flip(r, primaryHeight: primaryHeight) }
    static func screen(at cocoa: CGPoint) -> NSScreen? {
        let all = NSScreen.screens
        return Geo.index(of: cocoa, in: all.map(\.frame)).map { all[$0] }
    }
}

/// Which app owns the window under the cursor. Cached briefly because scroll events arrive in bursts.
@MainActor enum UnderCursor {
    private static var cached: (time: TimeInterval, id: String?) = (0, nil)
    static func bundleID(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        if now - cached.time < 0.4 { return cached.id }
        let n = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        var id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if n > 0, let w = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(n)) as? [[String: Any]])?.first,
           let pid = w[kCGWindowOwnerPID as String] as? Int32, let a = NSRunningApplication(processIdentifier: pid) { id = a.bundleIdentifier }
        cached = (now, id); return id
    }
}

/// Collects notification tokens, so that stop() cannot forget one.
@MainActor final class Observers {
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    func on(_ name: Notification.Name, workspace: Bool = false, _ f: @escaping @MainActor () -> Void) {
        let c = workspace ? NSWorkspace.shared.notificationCenter : NotificationCenter.default
        tokens.append((c, c.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated(f) }))
    }
    func removeAll() { tokens.forEach { $0.0.removeObserver($0.1) }; tokens = [] }
    var isEmpty: Bool { tokens.isEmpty }
}

/// Calls back (debounced, on the main thread) when an IOKit service of a class appears or goes away.
@MainActor final class PlugWatcher {
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var pending: DispatchWorkItem?
    private let delay: TimeInterval, action: @MainActor () -> Void

    init(_ className: String, delay: TimeInterval = 1, _ action: @escaping @MainActor () -> Void) {
        self.delay = delay; self.action = action
        guard !Settings.isTesting, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let cb: IOServiceMatchingCallback = { ctx, it in
            PlugWatcher.drain(it)
            guard let ctx else { return }
            MainActor.assumeIsolated { Unmanaged<PlugWatcher>.fromOpaque(ctx).takeUnretainedValue().changed() }
        }
        for kind in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var it: io_iterator_t = 0
            if IOServiceAddMatchingNotification(port, kind, IOServiceMatching(className), cb, ctx, &it) == KERN_SUCCESS {
                Self.drain(it); iterators.append(it) // arms the notification; existing devices are not reported
            }
        }
    }
    nonisolated private static func drain(_ it: io_iterator_t) { while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) } }
    private func changed() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.action() } }
        pending = w; DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }
    /// Must be called before releasing the watcher.
    func stop() {
        pending?.cancel(); pending = nil
        iterators.forEach { IOObjectRelease($0) }; iterators = []
        if let port { IONotificationPortDestroy(port) }; port = nil
    }
}

/// A transparent click-through window covering one display, drawn with Core Animation.
@MainActor final class LayerOverlay {
    let panel: NSPanel
    let screenFrame: CGRect
    let root = CALayer()
    init(_ screen: NSScreen, level: NSWindow.Level = .screenSaver) {
        screenFrame = screen.frame
        panel = FloatingPanel(size: screen.frame.size, level: level, clickThrough: true) { EmptyViewHost() }
        let v = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        root.frame = v.bounds; root.contentsScale = screen.backingScaleFactor
        v.layer = root; v.wantsLayer = true
        panel.contentView = v
        panel.setFrame(screen.frame, display: false)
    }
    func show() { if !Settings.isTesting { panel.orderFrontRegardless() } }
    func close() { panel.orderOut(nil) }
    /// Cocoa global point → layer coordinates.
    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - screenFrame.minX, y: p.y - screenFrame.minY) }
}
import SwiftUI
private struct EmptyViewHost: View { var body: some View { Color.clear } }

/// Display-synchronised callback that stops cleanly. The proxy breaks the link's strong reference to its target.
@MainActor final class FrameTicker: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private final class Proxy: NSObject {
        weak var owner: FrameTicker?
        @objc func tick(_ l: CADisplayLink) { MainActor.assumeIsolated { owner?.tick(l) } }
    }
    private var body: ((TimeInterval) -> Void)?
    var isRunning: Bool { body != nil }
    func start(on screen: NSScreen? = nil, _ f: @escaping (TimeInterval) -> Void) {
        stop(); body = f
        guard !Settings.isTesting, let s = screen ?? NSScreen.underMouse else { return }
        let p = Proxy(); p.owner = self
        let l = s.displayLink(target: p, selector: #selector(Proxy.tick(_:)))
        l.add(to: .main, forMode: .common); link = l; last = 0
    }
    private func tick(_ l: CADisplayLink) {
        let dt = last == 0 ? l.duration : l.timestamp - last
        last = l.timestamp; body?(min(max(dt, 1.0 / 240), 0.05))
    }
    func stop() { link?.invalidate(); link = nil; body = nil }
}

import AppKit
import os
import QoLCore

/// Raw trackpad contacts through the private MultitouchSupport framework, shared by every feature that needs them.
/// Frames arrive on a private thread; only recognised gestures and edge-swipe steps reach the main thread.
@MainActor final class TouchHub {
    static let shared = TouchHub()
    typealias Token = UUID
    private var subscribers: [UUID: @MainActor (TouchGesture) -> Void] = [:]
    private var edgeSubscribers: [UUID: @MainActor (EdgeStep) -> Void] = [:]
    private var devices: [UnsafeMutableRawPointer] = []
    private var list: CFArray?
    private var watcher: PlugWatcher?
    private let observers = Observers()

    static var isAvailable: Bool { MT.api != nil }
    /// Number of fingers on any trackpad right now.
    var fingersDown: Int { TouchTable.shared.fingersDown }
    var lastTouchWasMouse: Bool { TouchTable.shared.lastTouchWasMouse }
    var deviceCount: Int { devices.count }
    var isActive: Bool { !subscribers.isEmpty || !edgeSubscribers.isEmpty }

    var config = GestureRecognizer.Config() { didSet { TouchTable.shared.setConfig(config) } }
    /// Edge swipes are only tracked while someone listens for them.
    var edgeConfig = EdgeSwipeRecognizer.Config() { didSet { if !edgeSubscribers.isEmpty { TouchTable.shared.setEdgeConfig(edgeConfig) } } }

    func add(_ f: @escaping @MainActor (TouchGesture) -> Void) -> Token {
        let was = isActive, id = UUID(); subscribers[id] = f
        if !was { begin() }
        return id
    }
    /// Single-finger slides that start at an edge of the trackpad, from the same contact stream.
    func addEdges(_ f: @escaping @MainActor (EdgeStep) -> Void) -> Token {
        let was = isActive, id = UUID(); edgeSubscribers[id] = f
        if edgeSubscribers.count == 1 { TouchTable.shared.setEdgeConfig(edgeConfig) }
        if !was { begin() }
        return id
    }
    func remove(_ t: Token?) {
        guard let t, subscribers.removeValue(forKey: t) != nil || edgeSubscribers.removeValue(forKey: t) != nil else { return }
        if edgeSubscribers.isEmpty { TouchTable.shared.setEdgeConfig(nil) }
        if !isActive { end() }
    }
    func deliver(_ g: TouchGesture) { for s in Array(subscribers.values) { s(g) } }
    func deliver(_ s: EdgeStep) { for f in Array(edgeSubscribers.values) { f(s) } }

    private func begin() {
        guard !Settings.isTesting else { return }
        TouchTable.shared.onGesture = { g in DispatchQueue.main.async { MainActor.assumeIsolated { TouchHub.shared.deliver(g) } } }
        TouchTable.shared.onEdge = { s in DispatchQueue.main.async { MainActor.assumeIsolated { TouchHub.shared.deliver(s) } } }
        connect()
        watcher = PlugWatcher("AppleMultitouchDevice") { [weak self] in self?.reconnect() }
        observers.on(NSWorkspace.didWakeNotification, workspace: true) { [weak self] in
            // The devices come back a moment after the wake notification.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.reconnect() }
        }
        observers.on(NSWorkspace.willSleepNotification, workspace: true) { [weak self] in self?.disconnect() }
    }
    private func end() {
        watcher?.stop(); watcher = nil; observers.removeAll(); disconnect()
        TouchTable.shared.onGesture = nil; TouchTable.shared.onEdge = nil
    }
    private func reconnect() { guard isActive else { return }; disconnect(); connect() }

    private func connect() {
        guard devices.isEmpty, let mt = MT.api, let l = mt.createList()?.takeRetainedValue() else { return }
        list = l
        for i in 0..<CFArrayGetCount(l) {
            guard let raw = CFArrayGetValueAtIndex(l, i) else { continue }
            let d = UnsafeMutableRawPointer(mutating: raw)
            var w: Int32 = 0, h: Int32 = 0
            _ = mt.surface(d, &w, &h)
            // Magic Mouse surfaces are taller than wide; trackpads are the other way round.
            TouchTable.shared.add(d, isMouse: h > w, aspect: w > 0 && h > 0 ? Double(h) / Double(w) : nil)
            mt.register(d, touchCallback)
            _ = mt.start(d, 0)
            devices.append(d)
        }
    }
    private func disconnect() {
        guard let mt = MT.api else { return }
        for d in devices { mt.unregister(d, touchCallback); _ = mt.stop(d); TouchTable.shared.remove(d) }
        devices = []
        // A callback may still be in flight on the framework's thread: keep the devices alive a little longer.
        if let l = list { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { _ = CFArrayGetCount(l) } }
        list = nil
    }
}

/// State touched by the framework's thread.
final class TouchTable: @unchecked Sendable {
    static let shared = TouchTable()
    private struct Device { var isMouse: Bool; var recognizer: GestureRecognizer; var edges: EdgeSwipeRecognizer }
    private var lock = os_unfair_lock_s()
    private var devices: [UnsafeMutableRawPointer: Device] = [:]
    private var config = GestureRecognizer.Config()
    /// nil while nobody listens for edge swipes: frames then cost nothing extra.
    private var edgeConfig: EdgeSwipeRecognizer.Config?
    private var _lastMouse = false
    private var _onGesture: (@Sendable (TouchGesture) -> Void)?
    private var _onEdge: (@Sendable (EdgeStep) -> Void)?

    private func locked<T>(_ f: () -> T) -> T { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return f() }
    var onGesture: (@Sendable (TouchGesture) -> Void)? { get { locked { _onGesture } } set { locked { _onGesture = newValue } } }
    var onEdge: (@Sendable (EdgeStep) -> Void)? { get { locked { _onEdge } } set { locked { _onEdge = newValue } } }
    var lastTouchWasMouse: Bool { locked { _lastMouse } }
    var fingersDown: Int { locked { devices.values.filter { !$0.isMouse }.map(\.recognizer.fingers).max() ?? 0 } }

    func add(_ d: UnsafeMutableRawPointer, isMouse: Bool, aspect: Double?) {
        locked {
            var c = config; if let aspect { c.aspect = aspect }
            var e = edgeConfig ?? EdgeSwipeRecognizer.Config(); e.aspect = c.aspect
            devices[d] = Device(isMouse: isMouse, recognizer: GestureRecognizer(config: c), edges: EdgeSwipeRecognizer(config: e))
        }
    }
    func remove(_ d: UnsafeMutableRawPointer) { locked { devices[d] = nil } }
    func setConfig(_ c: GestureRecognizer.Config) {
        locked {
            config = c
            for k in devices.keys { let a = devices[k]!.recognizer.config.aspect; devices[k]!.recognizer.config = c; devices[k]!.recognizer.config.aspect = a }
        }
    }
    func setEdgeConfig(_ c: EdgeSwipeRecognizer.Config?) {
        locked {
            edgeConfig = c
            for k in devices.keys {
                var e = c ?? EdgeSwipeRecognizer.Config(); e.aspect = devices[k]!.recognizer.config.aspect
                devices[k]!.edges = EdgeSwipeRecognizer(config: e)
            }
        }
    }
    func frame(_ d: UnsafeMutableRawPointer, _ touches: [Touch], _ t: Double) {
        let (g, f, s, fe): (TouchGesture?, (@Sendable (TouchGesture) -> Void)?, EdgeStep?, (@Sendable (EdgeStep) -> Void)?) = locked {
            guard devices[d] != nil else { return (nil, nil, nil, nil) }
            if !touches.isEmpty { _lastMouse = devices[d]!.isMouse }
            guard !devices[d]!.isMouse else { return (nil, nil, nil, nil) } // resting fingers on a mouse are not gestures
            let step = edgeConfig == nil ? nil : devices[d]!.edges.feed(touches)
            return (devices[d]!.recognizer.feed(touches, at: t), _onGesture, step, _onEdge)
        }
        if let g { f?(g) }
        if let s { fe?(s) }
    }
}

private let touchCallback: MT.Callback = { device, data, count, time, _ in
    guard let device else { return 0 }
    TouchTable.shared.frame(device, MT.parse(data, count: Int(count)), time)
    return 0
}

/// Bindings, resolved at runtime. Every symbol must exist, otherwise the whole API counts as missing.
struct MT: @unchecked Sendable {
    typealias Callback = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int32, Double, Int32) -> Int32
    let createList: @convention(c) () -> Unmanaged<CFArray>?
    let register: @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
    let unregister: @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
    let start: @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
    let stop: @convention(c) (UnsafeMutableRawPointer) -> Int32
    let surface: @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32

    static let api: MT? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW) else { return nil }
        func s<T>(_ n: String, _: T.Type) -> T? { dlsym(h, n).map { unsafeBitCast($0, to: T.self) } }
        guard let a = s("MTDeviceCreateList", (@convention(c) () -> Unmanaged<CFArray>?).self),
              let b = s("MTRegisterContactFrameCallback", (@convention(c) (UnsafeMutableRawPointer, Callback) -> Void).self),
              let c = s("MTUnregisterContactFrameCallback", (@convention(c) (UnsafeMutableRawPointer, Callback) -> Void).self),
              let d = s("MTDeviceStart", (@convention(c) (UnsafeMutableRawPointer, Int32) -> Int32).self),
              let e = s("MTDeviceStop", (@convention(c) (UnsafeMutableRawPointer) -> Int32).self),
              let f = s("MTDeviceGetSensorSurfaceDimensions", (@convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32).self)
        else { return nil }
        return MT(createList: a, register: b, unregister: c, start: d, stop: e, surface: f)
    }()

    // One contact is 96 bytes: identifier at 16, state at 20, normalised position at 32 and 36.
    static let stride = 96
    static func parse(_ p: UnsafeRawPointer?, count: Int) -> [Touch] {
        guard let p, count > 0, count <= 32 else { return [] }
        return (0..<count).compactMap { i in
            let t = p + i * stride
            let state = t.loadUnaligned(fromByteOffset: 20, as: Int32.self)
            guard state == 4 || state == 5 else { return nil } // making contact, touching; the rest hover or are leaving
            let x = t.loadUnaligned(fromByteOffset: 32, as: Float.self), y = t.loadUnaligned(fromByteOffset: 36, as: Float.self)
            guard x.isFinite, y.isFinite, (-0.5...1.5).contains(x), (-0.5...1.5).contains(y) else { return nil }
            return Touch(id: t.loadUnaligned(fromByteOffset: 16, as: Int32.self), x: Double(x), y: Double(y))
        }
    }
}

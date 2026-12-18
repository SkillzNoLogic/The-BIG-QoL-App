import AppKit
import QoLCore

struct ModeInfo: Equatable, Hashable, Identifiable {
    var id: Int32               // ioDisplayModeID
    var width: Int, height: Int // points: what things are laid out in
    var pixelWidth: Int, pixelHeight: Int
    var hz: Double
    var native = false, safe = true
    var isHiDPI: Bool { pixelWidth > width }
    var resolution: String { "\(width) × \(height)" }
    var rate: String { hz > 0 ? (hz == hz.rounded() ? "\(Int(hz)) Hz" : String(format: "%.2f Hz", hz)) : "" }
    var key: String { "\(width)x\(height)@\(Int(hz.rounded()))\(isHiDPI ? "h" : "")" }
}

/// One line in the list: a size with the refresh rates it comes in.
struct ModeGroup: Equatable, Identifiable {
    var width: Int, height: Int, hiDPI: Bool, modes: [ModeInfo]
    var id: String { "\(width)x\(height)\(hiDPI ? "h" : "")" }
    func best(near hz: Double) -> ModeInfo? { modes.min { abs($0.hz - hz) < abs($1.hz - hz) } }
}

enum ModeCatalog {
    /// Largest first, HiDPI before plain at the same size, duplicates removed, highest refresh rate first.
    /// `minHz` hides slower refresh rates (modes reporting 0 Hz are always kept); `smallestFirst` reverses the size order.
    static func groups(_ modes: [ModeInfo], hiDPIOnly: Bool = false, minWidth: Int = 640, minHz: Double = 0, smallestFirst: Bool = false) -> [ModeGroup] {
        var byKey: [String: ModeGroup] = [:]
        for m in modes where m.width >= minWidth && (!hiDPIOnly || m.isHiDPI) && (m.hz <= 0 || m.hz + 0.5 >= minHz) {
            let k = "\(m.width)x\(m.height)\(m.isHiDPI ? "h" : "")"
            var g = byKey[k] ?? ModeGroup(width: m.width, height: m.height, hiDPI: m.isHiDPI, modes: [])
            if let i = g.modes.firstIndex(where: { abs($0.hz - m.hz) < 0.01 }) {
                // Same size and rate twice (depth or scaling variants): keep the sharpest, then the one macOS calls usable.
                if (m.pixelWidth, m.safe ? 1 : 0) > (g.modes[i].pixelWidth, g.modes[i].safe ? 1 : 0) { g.modes[i] = m }
            } else { g.modes.append(m) }
            byKey[k] = g
        }
        let sorted = byKey.values.map { g in var g = g; g.modes.sort { $0.hz > $1.hz }; return g }
            .sorted { ($0.width * $0.height, $0.width, $0.hiDPI ? 1 : 0) > ($1.width * $1.height, $1.width, $1.hiDPI ? 1 : 0) }
        return smallestFirst ? sorted.reversed() : sorted
    }
}

/// Keeps or reverts a risky display change. Pure countdown.
struct TrialCountdown: Equatable {
    enum State: Equatable { case waiting(Int), reverted, kept }
    private(set) var state: State
    init(seconds: Int = 15) { state = .waiting(seconds) }
    mutating func tick() -> Bool { // true when it has just run out
        guard case .waiting(let n) = state else { return false }
        state = n <= 1 ? .reverted : .waiting(n - 1)
        return n <= 1
    }
    mutating func keep() { if case .waiting = state { state = .kept } }
    mutating func revert() { if case .waiting = state { state = .reverted } }
}

enum ArrangeMath {
    /// Moves all displays so that `main` sits at (0,0): that is what makes a display the main one.
    static func makeMain(_ main: CGDirectDisplayID, bounds: [CGDirectDisplayID: CGRect]) -> [CGDirectDisplayID: CGPoint] {
        guard let o = bounds[main]?.origin else { return [:] }
        return bounds.mapValues { CGPoint(x: $0.minX - o.x, y: $0.minY - o.y) }
    }
}

@MainActor enum DisplayConfig {
    nonisolated static func modes(_ d: CGDirectDisplayID) -> [(ModeInfo, CGDisplayMode)] {
        // This option adds the HiDPI variants which System Settings leaves out.
        let all = CGDisplayCopyAllDisplayModes(d, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? []
        return all.filter { $0.isUsableForDesktopGUI() }.map { (info($0), $0) }
    }
    nonisolated static func info(_ m: CGDisplayMode) -> ModeInfo {
        ModeInfo(id: m.ioDisplayModeID, width: m.width, height: m.height, pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight,
                 hz: m.refreshRate, native: m.ioFlags & 0x0200_0000 != 0, safe: m.ioFlags & 0x3 == 0x3)
    }
    nonisolated static func current(_ d: CGDirectDisplayID) -> CGDisplayMode? { CGDisplayCopyDisplayMode(d) }

    /// `.forAppOnly` during a trial: should the app crash, macOS itself goes back.
    static func change(_ option: CGConfigureOption, _ body: (CGDisplayConfigRef?) -> CGError) throws {
        guard !Settings.isTesting else { throw FeatureError("disabled in tests") }
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { throw FeatureError("macOS refused to change the displays") }
        let e = body(c)
        guard e == .success else { CGCancelDisplayConfiguration(c); throw FeatureError("The display refused this setting (\(e.rawValue))") }
        let r = CGCompleteDisplayConfiguration(c, option)
        guard r == .success else { throw FeatureError("The display refused this setting (\(r.rawValue))") }
    }
    static func set(_ m: CGDisplayMode, on d: CGDirectDisplayID, _ option: CGConfigureOption) throws {
        try change(option) { CGConfigureDisplayWithDisplayMode($0, d, m, nil) }
    }
    static func mirror(_ d: CGDirectDisplayID, of master: CGDirectDisplayID?, _ option: CGConfigureOption) throws {
        try change(option) { CGConfigureDisplayMirrorOfDisplay($0, d, master ?? kCGNullDirectDisplay) }
    }
    static func makeMain(_ d: CGDirectDisplayID) throws {
        let bounds = Dictionary(NSScreen.screens.map { ($0.displayID, CGDisplayBounds($0.displayID)) }, uniquingKeysWith: { a, _ in a })
        try change(.permanently) { c in
            for (id, p) in ArrangeMath.makeMain(d, bounds: bounds) {
                let e = CGConfigureDisplayOrigin(c, id, Int32(p.x), Int32(p.y))
                if e != .success { return e }
            }
            return .success
        }
    }
}

/// Rotation through the private MonitorPanel framework, the one System Settings uses.
@MainActor enum Rotation {
    private static func panelDisplay(_ d: CGDirectDisplayID) -> NSObject? {
        Private.loadAll()
        guard let cls = NSClassFromString("MPDisplayMgr") as? NSObject.Type else { return nil }
        let mgr = cls.init()
        guard mgr.responds(to: NSSelectorFromString("displays")), let list = mgr.value(forKey: "displays") as? [NSObject] else { return nil }
        return list.first { $0.responds(to: NSSelectorFromString("displayID")) && ($0.value(forKey: "displayID") as? NSNumber)?.uint32Value == d }
    }
    static func canRotate(_ d: CGDirectDisplayID) -> Bool {
        guard let p = panelDisplay(d), p.responds(to: NSSelectorFromString("setOrientation:")), p.responds(to: NSSelectorFromString("canChangeOrientation")) else { return false }
        return (p.value(forKey: "canChangeOrientation") as? NSNumber)?.boolValue ?? false
    }
    static func set(_ degrees: Int, _ d: CGDirectDisplayID) -> Bool {
        guard !Settings.isTesting, canRotate(d), let p = panelDisplay(d) else { return false }
        p.setValue(NSNumber(value: Int32(degrees)), forKey: "orientation")
        return true
    }
}

/// A display that exists only in memory. Mirroring it to a low-resolution monitor gives that monitor HiDPI rendering.
@MainActor final class VirtualDisplay {
    private let display: NSObject
    let id: CGDirectDisplayID

    private static func send<T>(_ o: AnyObject, _ sel: String, as: T.Type) -> (T, Selector)? {
        let s = NSSelectorFromString(sel)
        guard let c = object_getClass(o), let m = class_getInstanceMethod(c, s) else { return nil }
        return (unsafeBitCast(method_getImplementation(m), to: T.self), s)
    }
    /// `width` x `height` in points; rendered at twice that.
    init(width: Int, height: Int, hz: Double, name: String, millimeters: CGSize, terminated: @escaping @MainActor () -> Void) throws {
        let gone = FeatureError("Virtual displays are not available in this version of macOS")
        guard !Settings.isTesting, let dc = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type, let sc = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let mc = NSClassFromString("CGVirtualDisplayMode"), let vc = NSClassFromString("CGVirtualDisplay") else { throw gone }
        let d = dc.init(), s = sc.init()
        for k in ["setQueue:", "setName:", "setMaxPixelsWide:", "setMaxPixelsHigh:", "setSizeInMillimeters:", "setProductID:", "setVendorID:", "setSerialNum:", "setTerminationHandler:"]
        where !d.responds(to: NSSelectorFromString(k)) { throw gone }
        guard s.responds(to: NSSelectorFromString("setHiDPI:")), s.responds(to: NSSelectorFromString("setModes:")) else { throw gone }
        d.setValue(DispatchQueue.main, forKey: "queue"); d.setValue(name, forKey: "name")
        d.setValue(width * 2, forKey: "maxPixelsWide"); d.setValue(height * 2, forKey: "maxPixelsHigh")
        d.setValue(NSValue(size: millimeters), forKey: "sizeInMillimeters")
        d.setValue(0x514F, forKey: "productID"); d.setValue(0x4C51, forKey: "vendorID"); d.setValue(width &* 31 &+ height, forKey: "serialNum")
        let handler: @convention(block) (AnyObject?, AnyObject?) -> Void = { _, _ in DispatchQueue.main.async { MainActor.assumeIsolated { terminated() } } }
        d.setValue(handler, forKey: "terminationHandler")

        typealias Alloc = @convention(c) (AnyClass, Selector) -> Unmanaged<NSObject>
        typealias InitMode = @convention(c) (Unmanaged<NSObject>, Selector, UInt32, UInt32, Double) -> Unmanaged<NSObject>?
        typealias InitDisplay = @convention(c) (Unmanaged<NSObject>, Selector, NSObject) -> Unmanaged<NSObject>?
        typealias Apply = @convention(c) (NSObject, Selector, NSObject) -> Bool
        func alloc(_ c: AnyClass) -> Unmanaged<NSObject>? {
            let sel = NSSelectorFromString("alloc")
            guard let m = class_getClassMethod(c, sel) else { return nil }
            return unsafeBitCast(method_getImplementation(m), to: Alloc.self)(c, sel)
        }
        func instance<T>(_ c: AnyClass, _ sel: String, _ t: T.Type) -> (T, Selector)? {
            let s = NSSelectorFromString(sel)
            return class_getInstanceMethod(c, s).map { (unsafeBitCast(method_getImplementation($0), to: T.self), s) }
        }
        guard let (initMode, modeSel) = instance(mc, "initWithWidth:height:refreshRate:", InitMode.self),
              let (initDisplay, displaySel) = instance(vc, "initWithDescriptor:", InitDisplay.self) else { throw gone }
        let modes = [(width, height), (width * 2, height * 2)].compactMap { w, h in
            alloc(mc).flatMap { initMode($0, modeSel, UInt32(w), UInt32(h), hz)?.takeRetainedValue() }
        }
        s.setValue(1, forKey: "hiDPI"); s.setValue(modes, forKey: "modes")
        guard let v = alloc(vc).flatMap({ initDisplay($0, displaySel, d)?.takeRetainedValue() }),
              let (apply, applySel) = Self.send(v, "applySettings:", as: Apply.self), apply(v, applySel, s),
              let n = (v.value(forKey: "displayID") as? NSNumber)?.uint32Value, n != 0 else { throw FeatureError("macOS refused to create the virtual display") }
        display = v; id = n
    }
}

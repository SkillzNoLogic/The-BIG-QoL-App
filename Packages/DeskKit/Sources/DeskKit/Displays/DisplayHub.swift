import AppKit
import QoLCore

enum AppleBrightness {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias Can = @convention(c) (CGDirectDisplayID) -> Bool
    private static let getter = Private.symbol("DisplayServicesGetBrightness", as: Get.self)
    private static let setter = Private.symbol("DisplayServicesSetBrightness", as: Set.self)
    private static let can = Private.symbol("DisplayServicesCanChangeBrightness", as: Can.self)
    static func supports(_ d: CGDirectDisplayID) -> Bool { getter != nil && setter != nil && can?(d) == true }
    static func get(_ d: CGDirectDisplayID) -> Double? {
        var b: Float = -1
        return getter?(d, &b) == 0 && b >= 0 ? Double(b) : nil
    }
    static func set(_ d: CGDirectDisplayID, _ v: Double) -> Bool { setter?(d, Float(v)) == 0 }
}

/// How far one press of a brightness key goes. A full step is a sixteenth, like macOS's own.
enum BrightnessStep: String, Codable, CaseIterable {
    case full, half, quarter
    var title: String { switch self { case .full: "Full"; case .half: "Half"; case .quarter: "Quarter" } }
    var size: Double { switch self { case .full: 1 / 16; case .half: 1 / 32; case .quarter: 1 / 64 } }
    /// ⇧⌥ always gives the finest step, as on Apple keyboards.
    func size(fine: Bool) -> Double { fine ? Self.quarter.size : size }
}

/// Where extra dimming is drawn.
enum DimMethod: String, Codable, CaseIterable {
    case gamma, overlay
    var title: String { switch self { case .gamma: "Colour tables"; case .overlay: "Dark overlay" } }
}

/// Brightness below what the hardware offers: first the backlight goes down to 0, then gamma dims further.
enum BrightnessScale {
    static let maxDim = 0.85
    /// Never let an overlay turn a display fully black.
    static let maxOverlay = 0.95
    /// How much light is left: 1 = untouched. `soft` is the share software brightness leaves on displays without DDC.
    static func remaining(softwareBrightness b: Double?, dim: Double) -> Double {
        let soft = b.map { 0.12 + 0.88 * min(max($0, 0), 1) } ?? 1
        return soft * (1 - min(max(dim, 0), maxDim))
    }
    /// `floor`: the keys never take the backlight below this; extra dimming starts from there.
    static func step(brightness b: Double, dim d: Double, up: Bool, size: Double = 1 / 16, allowDim: Bool, floor: Double = 0) -> (brightness: Double, dim: Double) {
        func snap(_ v: Double) -> Double { (v / size).rounded() * size }
        let low = min(max(floor, 0), 1)
        if up {
            if d > 0.001 { return (b, max(0, snap(d - size))) }
            return (min(1, max(low, snap(b + size))), 0)
        }
        if b > low + 0.001 { return (max(low, snap(b - size)), d) }
        return (min(b, low), allowDim ? min(maxDim, snap(d + size)) : d)
    }
}

@MainActor final class DisplayModel: ObservableObject, Identifiable {
    enum Backend: String { case apple = "Built-in control", ddc = "DDC/CI", software = "Software dimming" }
    let id: CGDirectDisplayID, uuid: String, isBuiltin: Bool
    /// What macOS calls it; `name` is the user's own name if they gave one.
    let systemName: String
    @Published fileprivate(set) var name: String
    fileprivate(set) var backend: Backend
    /// Dim with a window rather than gamma: chosen by the user, or because this display ignores gamma tables.
    fileprivate(set) var dimByOverlay = false { didSet { if dimByOverlay != oldValue { applyGamma() } } }
    @Published fileprivate(set) var brightness = 1.0
    @Published fileprivate(set) var contrast: Double?
    @Published fileprivate(set) var volume: Double?
    @Published fileprivate(set) var input: UInt16?
    @Published private(set) var dim = 0.0
    fileprivate var ddc: DDCChannel?
    fileprivate var maxima: [VCP: UInt16] = [:]
    /// Changed by the user while the first read was still running: do not overwrite it with the old value.
    fileprivate var edited: Set<UInt8> = []
    private static let apple = DispatchQueue(label: "qol.desk.brightness")
    private var appleBusy = false, appleNext: Double?

    init(id: CGDirectDisplayID, uuid: String, name: String, systemName: String? = nil, builtin: Bool, backend: Backend) {
        self.id = id; self.uuid = uuid; self.name = name; self.systemName = systemName ?? name; isBuiltin = builtin; self.backend = backend
    }
    var hasDDC: Bool { ddc != nil }
    fileprivate(set) var gammaWorks = true

    func setBrightness(_ v: Double) {
        let v = min(max(v, 0), 1)
        brightness = v; edited.insert(VCP.brightness.rawValue)
        guard !Settings.isTesting else { return }
        switch backend {
        case .apple: appleNext = v; pumpApple()
        case .ddc: send(.brightness, v)
        case .software: applyGamma()
        }
    }
    private func pumpApple() {
        guard !appleBusy, let v = appleNext else { return }
        appleBusy = true; appleNext = nil
        let id = id
        background(Self.apple, { _ = AppleBrightness.set(id, v) }) { [weak self] in self?.appleBusy = false; self?.pumpApple() }
    }
    func setContrast(_ v: Double) { contrast = v; send(.contrast, v) }
    func setVolume(_ v: Double) { volume = v; send(.volume, v) }
    func setInput(_ v: UInt16) { input = v; raw(.input, v) }
    func powerOff() { raw(.power, 5) }
    func powerOn() { raw(.power, 1) }
    private func send(_ c: VCP, _ v: Double) { edited.insert(c.rawValue); raw(c, UInt16((v * Double(maxima[c] ?? 100)).rounded())) }
    private func raw(_ c: VCP, _ v: UInt16) {
        guard !Settings.isTesting else { return }
        ddc?.set(c, v) { DispatchQueue.main.async { MainActor.assumeIsolated { Toast.show("The display did not respond", icon: "display.trianglebadge.exclamationmark") } } }
    }
    /// 0 = none, above: darker than the hardware minimum.
    func setDim(_ v: Double) { dim = min(max(v, 0), BrightnessScale.maxDim); applyGamma() }
    fileprivate func applyGamma() {
        let k = BrightnessScale.remaining(softwareBrightness: backend == .software ? brightness : nil, dim: dim)
        if dimByOverlay {
            GammaCoordinator.shared.set(.dim, id, RGB()); DimOverlay.shared.set(id, alpha: 1 - k)
        } else {
            if DimOverlay.shared.displays.contains(id) { DimOverlay.shared.set(id, alpha: 0) }
            GammaCoordinator.shared.set(.dim, id, RGB() * k)
        }
    }
}

/// The connected displays and their controls. Shared by several features, alive only while one uses it.
@MainActor final class DisplayHub: ObservableObject {
    static let shared = DisplayHub()
    @Published private(set) var displays: [DisplayModel] = []
    @Published private(set) var isScanning = false
    /// Set by Display Control.
    var dimMethod = DimMethod.gamma { didSet { displays.forEach { $0.dimByOverlay = overlay(gammaWorks: $0.gammaWorks) } } }
    private func overlay(gammaWorks: Bool) -> Bool { dimMethod == .overlay || !gammaWorks }
    private var users = 0, generation = 0
    private var observers = Observers()

    func retain() {
        users += 1
        guard users == 1 else { return }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] _ in self?.scheduleScan() }
        observers.workspace(NSWorkspace.didWakeNotification) { [weak self] _ in self?.scheduleScan() }
        observers.on(DisplayNames.changed) { [weak self] _ in self?.displays.forEach { $0.name = DisplayNames.name($0.id, fallback: $0.systemName) } }
        scan()
    }
    func release() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        generation += 1; observers.removeAll(); displays = []; isScanning = false
        GammaCoordinator.shared.clear(.dim); DimOverlay.shared.clear()
    }
    private func scheduleScan() {
        generation += 1
        let g = generation
        after(1.5) { [weak self] in if let self, g == generation, users > 0 { scan() } }
    }

    private struct Probe { var id: CGDirectDisplayID, uuid: String, name: String, systemName: String, builtin: Bool, apple: Bool, gamma: Bool, level: Double?, ddc: DDCChannel? }

    func scan() {
        generation += 1
        let g = generation
        isScanning = true
        let screens = NSScreen.screens.map { ($0.displayID, $0.localizedName) }
        background({ () -> [Probe] in
            let transports = AVServiceTransport.all()
            let match = DDCMatch.match(screens.map { Self.identity($0.0) }, transports.map { .init(edid: $0.edid, path: $0.path) })
            return screens.map { id, name in
                let apple = AppleBrightness.supports(id)
                return Probe(id: id, uuid: DisplayID.uuid(id), name: DisplayNames.name(id, fallback: name), systemName: name, builtin: CGDisplayIsBuiltin(id) != 0, apple: apple,
                             gamma: CGDisplayGammaTableCapacity(id) > 1,
                             level: apple ? AppleBrightness.get(id) : nil, ddc: apple ? nil : match[id].map { DDCChannel(transports[$0]) })
            }
        }) { [weak self] found in
            guard let self, g == generation, users > 0 else { return }
            let old = Dictionary(displays.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
            displays = found.map { p in
                let m = DisplayModel(id: p.id, uuid: p.uuid, name: p.name, systemName: p.systemName, builtin: p.builtin, backend: p.apple ? .apple : .software)
                m.gammaWorks = p.gamma; m.dimByOverlay = self.overlay(gammaWorks: p.gamma)
                m.brightness = p.level ?? old[p.uuid]?.brightness ?? 1
                if let o = old[p.uuid] { m.setDim(o.dim) }
                if let c = p.ddc { self.read(c, into: m) }
                return m
            }
            isScanning = false
        }
    }
    /// Becomes a DDC display only once it has really answered.
    private func read(_ c: DDCChannel, into m: DisplayModel) {
        func fetch(_ code: VCP, _ use: @escaping @MainActor (DDCPacket.Reply) -> Void) {
            c.get(code) { [weak m] r in
                guard case .success(let v) = r else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { m?.ddc = c; use(v) } }
            }
        }
        func level(_ r: DDCPacket.Reply) -> Double { min(1, Double(r.current) / Double(max(r.maximum, 1))) }
        fetch(.brightness) { [weak m, weak self] r in
            guard let m, r.maximum > 0 else { return }
            m.maxima[.brightness] = r.maximum; m.backend = .ddc
            if !m.edited.contains(VCP.brightness.rawValue) { m.brightness = level(r) } else { m.setBrightness(m.brightness) }
            m.applyGamma(); self?.objectWillChange.send()
        }
        fetch(.contrast) { [weak m] r in guard let m, r.maximum > 0 else { return }; m.maxima[.contrast] = r.maximum; if m.contrast == nil { m.contrast = level(r) } }
        fetch(.volume) { [weak m] r in guard let m, r.maximum > 0 else { return }; m.maxima[.volume] = r.maximum; if m.volume == nil { m.volume = level(r) } }
        fetch(.input) { [weak m] r in m?.input = r.current & 0xFF }
    }

    nonisolated static func identity(_ d: CGDirectDisplayID) -> DDCMatch.Display {
        typealias Info = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
        let info = Private.symbol("CoreDisplay_DisplayCreateInfoDictionary", as: Info.self)?(d)?.takeRetainedValue() as? [String: Any]
        return .init(id: d, edid: EDIDInfo(vendor: CGDisplayVendorNumber(d), product: CGDisplayModelNumber(d), serial: CGDisplaySerialNumber(d)),
                     location: info?["IODisplayLocation"] as? String ?? "")
    }

    var underMouse: DisplayModel? { let id = NSScreen.underMouse?.displayID; return displays.first { $0.id == id } }
    /// Sets one display, or all of them to the same level when syncing.
    func setBrightness(_ v: Double, on m: DisplayModel, sync: Bool) {
        if sync { displays.forEach { $0.setBrightness(v) } } else { m.setBrightness(v) }
    }
}

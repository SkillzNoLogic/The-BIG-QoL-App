import AppKit
import Combine
import CoreAudio
import QoLCore

/// Thin typed access to Core Audio properties. Every call returns nil/false instead of trapping.
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: element)
    }
    static func get<T: BitwiseCopyable>(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress, _ zero: T) -> T? {
        var a = a, v = zero, n = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr ? v : nil
    }
    static func array<T: BitwiseCopyable>(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress, _ zero: T) -> [T] {
        var a = a, n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(o, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
        var v = [T](repeating: zero, count: Int(n) / MemoryLayout<T>.stride)
        guard !v.isEmpty, AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr else { return [] }
        return Array(v.prefix(Int(n) / MemoryLayout<T>.stride))
    }
    static func string(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress) -> String? {
        var a = a, v: Unmanaged<CFString>?, n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr else { return nil }
        return v?.takeRetainedValue() as String?
    }
    @discardableResult static func set<T: BitwiseCopyable>(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress, _ v: T) -> Bool {
        guard !Settings.isTesting else { return false }
        var a = a, v = v
        return AudioObjectSetPropertyData(o, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }
    static func isSettable(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress) -> Bool {
        var a = a, b: DarwinBoolean = false
        return AudioObjectHasProperty(o, &a) && AudioObjectIsPropertySettable(o, &a, &b) == noErr && b.boolValue
    }
    static func channels(_ d: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope), n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(d, &a, 0, nil, &n) == noErr, n >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }
        let p = UnsafeMutableRawPointer.allocate(byteCount: Int(n), alignment: 16); defer { p.deallocate() }
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &n, p) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(p.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Property listeners, delivered on the main thread. The C callback only carries a number, so a late call after
/// removal finds nothing instead of a dangling pointer.
@MainActor final class HALListeners {
    private struct Entry { let object: AudioObjectID; var address: AudioObjectPropertyAddress; let action: @MainActor () -> Void }
    private static var table: [Int: Entry] = [:]
    private static var next = 1
    private var ids: [Int] = []
    private static let callback: AudioObjectPropertyListenerProc = { _, _, _, ctx in
        let id = Int(bitPattern: ctx)
        DispatchQueue.main.async { MainActor.assumeIsolated { HALListeners.table[id]?.action() } }
        return noErr
    }
    func add(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress, _ f: @escaping @MainActor () -> Void) {
        let id = Self.next; Self.next += 1
        var a = a
        guard AudioObjectAddPropertyListener(o, &a, Self.callback, UnsafeMutableRawPointer(bitPattern: id)) == noErr else { return }
        Self.table[id] = Entry(object: o, address: a, action: f); ids.append(id)
    }
    func removeAll() {
        for id in ids {
            guard var e = Self.table.removeValue(forKey: id) else { continue }
            AudioObjectRemovePropertyListener(e.object, &e.address, Self.callback, UnsafeMutableRawPointer(bitPattern: id))
        }
        ids = []
    }
}

struct AudioDeviceInfo: Identifiable, Hashable {
    var object: AudioObjectID, uid: String, name: String, hasOutput: Bool, hasInput: Bool, transport: UInt32
    var id: String { uid }
    var isAggregate: Bool { transport == kAudioDeviceTransportTypeAggregate }
    var icon: String {
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods") { return "airpods" }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "headphones"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
        case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
        case kAudioDeviceTransportTypeBuiltIn: return hasOutput ? "laptopcomputer" : "mic"
        default: return hasOutput ? "hifispeaker" : "mic"
        }
    }
}

/// Live list of devices and defaults. Listens only while someone uses it.
@MainActor final class AudioSystem: ObservableObject {
    static let shared = AudioSystem()
    nonisolated static let aggregatePrefix = "com.skillznologic.bigqol.tap."
    @Published private(set) var devices: [AudioDeviceInfo] = []
    @Published private(set) var defaultOutput: String?
    @Published private(set) var defaultInput: String?
    let changed = PassthroughSubject<Void, Never>()
    private var users = 0
    private let listeners = HALListeners()

    var outputs: [AudioDeviceInfo] { devices.filter(\.hasOutput) }
    var inputs: [AudioDeviceInfo] { devices.filter(\.hasInput) }
    func device(_ uid: String?) -> AudioDeviceInfo? { uid.flatMap { u in devices.first { $0.uid == u } } }

    func retain() {
        users += 1
        guard users == 1 else { return }
        for s in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            listeners.add(HAL.system, HAL.address(s)) { [weak self] in self?.reload() }
        }
        reload()
    }
    func release() { users = max(0, users - 1); if users == 0 { listeners.removeAll() } }

    func reload() {
        let d = Self.read()
        let o = Self.uid(kAudioHardwarePropertyDefaultOutputDevice), i = Self.uid(kAudioHardwarePropertyDefaultInputDevice)
        // Our own private aggregates also cause notifications: only report what others can see.
        guard d != devices || o != defaultOutput || i != defaultInput else { return }
        if d != devices { devices = d }
        if o != defaultOutput { defaultOutput = o }
        if i != defaultInput { defaultInput = i }
        changed.send()
    }
    nonisolated static func read() -> [AudioDeviceInfo] {
        HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyDevices), AudioObjectID(0)).compactMap { id in
            guard let uid = HAL.string(id, HAL.address(kAudioDevicePropertyDeviceUID)), !uid.hasPrefix(aggregatePrefix) else { return nil }
            let out = HAL.channels(id, kAudioObjectPropertyScopeOutput) > 0, inp = HAL.channels(id, kAudioObjectPropertyScopeInput) > 0
            guard out || inp else { return nil }
            return AudioDeviceInfo(object: id, uid: uid, name: HAL.string(id, HAL.address(kAudioObjectPropertyName)) ?? uid, hasOutput: out, hasInput: inp,
                                   transport: HAL.get(id, HAL.address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0)
        }
    }
    private static func uid(_ s: AudioObjectPropertySelector) -> String? {
        HAL.get(HAL.system, HAL.address(s), AudioObjectID(0)).flatMap { $0 == 0 ? nil : HAL.string($0, HAL.address(kAudioDevicePropertyDeviceUID)) }
    }
    @discardableResult func select(_ d: AudioDeviceInfo, input: Bool) -> Bool {
        HAL.set(HAL.system, HAL.address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice), d.object)
    }
}

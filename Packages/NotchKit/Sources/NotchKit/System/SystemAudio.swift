import CoreAudio
import AudioToolbox
import Foundation

/// Small CoreAudio wrapper: default devices, volume, mute, "in use", and change listeners.
enum SystemAudio {
    static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ zero: T) -> T? {
        var a = a, v = zero, size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectHasProperty(id, &a), AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }
    @discardableResult
    static func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var a = a, v = value, settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(id, &a), AudioObjectIsPropertySettable(id, &a, &settable) == noErr, settable.boolValue else { return false }
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }
    static func string(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? {
        var a = address(s), size = UInt32(MemoryLayout<CFString?>.size), v: Unmanaged<CFString>?
        guard AudioObjectHasProperty(id, &a), AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v?.takeRetainedValue() as String?
    }

    static let outputDevice = address(kAudioHardwarePropertyDefaultOutputDevice)
    static let inputDevice = address(kAudioHardwarePropertyDefaultInputDevice)
    static func device(input: Bool) -> AudioObjectID? {
        guard let d = get(AudioObjectID(kAudioObjectSystemObject), input ? inputDevice : outputDevice, AudioObjectID(0)), d != 0 else { return nil }
        return d
    }
    static func scope(_ input: Bool) -> AudioObjectPropertyScope { input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput }
    static func volumeAddress(input: Bool) -> AudioObjectPropertyAddress { address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope(input)) }
    static func muteAddress(input: Bool) -> AudioObjectPropertyAddress { address(kAudioDevicePropertyMute, scope(input)) }

    static func volume(input: Bool = false) -> Double? { device(input: input).flatMap { get($0, volumeAddress(input: input), Float32(0)) }.map(Double.init) }
    static func muted(input: Bool = false) -> Bool? { device(input: input).flatMap { get($0, muteAddress(input: input), UInt32(0)) }.map { $0 != 0 } }
    @discardableResult static func setVolume(_ v: Double, input: Bool = false) -> Bool {
        device(input: input).map { set($0, volumeAddress(input: input), Float32(min(1, max(0, v)))) } ?? false
    }
    @discardableResult static func setMuted(_ m: Bool, input: Bool = false) -> Bool {
        device(input: input).map { set($0, muteAddress(input: input), UInt32(m ? 1 : 0)) } ?? false
    }

    /// Bundle ids of processes recording right now (macOS 14.4+). Reads metadata only, no audio.
    static func recordingApps() -> [String] {
        var a = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).filter { get($0, address(kAudioProcessPropertyIsRunningInput), UInt32(0)) == 1 }
            .compactMap { string($0, kAudioProcessPropertyBundleID) }.filter { !$0.isEmpty }
    }
}

/// Keeps property listeners alive and removes every one of them in `stop()`.
@MainActor
final class AudioWatcher {
    private var active: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    func watch(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ f: @escaping @MainActor () -> Void) {
        var a = a
        guard AudioObjectHasProperty(id, &a) else { return }
        let block: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { f() } }
        if AudioObjectAddPropertyListenerBlock(id, &a, .main, block) == noErr { active.append((id, a, block)) }
    }
    func stop() {
        for (id, a, b) in active { var a = a; AudioObjectRemovePropertyListenerBlock(id, &a, .main, b) }
        active = []
    }
}

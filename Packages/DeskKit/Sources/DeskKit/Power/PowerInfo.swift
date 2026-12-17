import Foundation
import IOKit
import IOKit.ps
import CoreAudio
import AppKit
import QoLCore

struct PowerInfo: Equatable {
    var onBattery = false, charging = false, level: Int? // nil: no battery
    static func current() -> PowerInfo {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return PowerInfo() }
        for s in list {
            if let d = IOPSGetPowerSourceDescription(blob, s)?.takeUnretainedValue() as? [String: Any], let p = parse(d) { return p }
        }
        return PowerInfo()
    }
    static func parse(_ d: [String: Any]) -> PowerInfo? {
        guard d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType, let now = d[kIOPSCurrentCapacityKey] as? Int else { return nil }
        let max = d[kIOPSMaxCapacityKey] as? Int ?? 100
        return PowerInfo(onBattery: d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue, charging: d[kIOPSIsChargingKey] as? Bool ?? false,
                         level: max > 0 ? now * 100 / max : nil)
    }
    /// nil on Macs without a lid.
    static var lidClosed: Bool? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        return IORegistryEntryCreateCFProperty(s, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool
    }
}

@MainActor enum PowerActions {
    static func displayOff() { run("/usr/bin/pmset", ["displaysleepnow"]) }
    static func screenSaver() { run("/usr/bin/open", ["-a", "ScreenSaverEngine"]) }
    static func lock() {
        guard !Settings.isTesting else { return }
        typealias Lock = @convention(c) () -> Int32
        if let l = Private.symbol("SACLockScreenImmediate", as: Lock.self), l() == 0 { return }
        Synth.key(12, flags: [.maskControl, .maskCommand]) // the system's own ⌃⌘Q
    }
    private static func run(_ p: String, _ a: [String]) {
        guard !Settings.isTesting else { return }
        Task { let r = await Shell.run(p, a); if !r.ok { Toast.show("That did not work: \(r.stderr.prefix(80))", icon: "exclamationmark.triangle") } }
    }
}

/// Which apps are producing sound (public Core Audio process objects, macOS 14.2+). No permission needed.
enum AudioActivity {
    struct Player: Equatable { var pid: pid_t, bundleID: String }

    static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func get<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ initial: T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var a = address(s, scope), v = initial, n = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(o, &a, 0, nil, &n, $0) } == noErr ? v : nil
    }
    static func list(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = address(s), n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(o, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(n) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(o, &a, 0, nil, &n, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(n) / MemoryLayout<AudioObjectID>.size))
    }
    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    private static let responsible: Responsible? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: Responsible.self) }

    static func players() -> [Player] {
        list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).compactMap { o in
            guard (get(o, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0, let pid = get(o, kAudioProcessPropertyPID, pid_t(0)) else { return nil }
            // Browsers play from a helper process: credit the app.
            let owner = responsible.map { $0(pid) } ?? pid
            let p = owner > 0 ? owner : pid
            return Player(pid: p, bundleID: NSRunningApplication(processIdentifier: p)?.bundleIdentifier ?? "")
        }
    }
    static func playingPIDs() -> Set<pid_t> { Set(players().map(\.pid)) }
}

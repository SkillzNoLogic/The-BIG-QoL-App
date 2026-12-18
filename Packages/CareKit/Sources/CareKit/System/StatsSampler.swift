import Foundation
import IOKit
import IOKit.ps
import Darwin

/// The internal battery as the power-source API reports it. Times are in minutes; nil while macOS is still estimating.
struct PowerReading: Equatable, Sendable {
    var percent: Int, charging = false, onAC = false, toEmpty: Int? = nil, toFull: Int? = nil
    /// One entry of `IOPSCopyPowerSourcesInfo`. nil for anything that is not a present internal battery.
    static func parse(_ d: [String: Any]) -> PowerReading? {
        guard d["Type"] as? String == "InternalBattery", (d["Is Present"] as? Bool) != false,
              let cur = (d["Current Capacity"] as? NSNumber)?.intValue, let max = (d["Max Capacity"] as? NSNumber)?.intValue, max > 0 else { return nil }
        func minutes(_ k: String) -> Int? { (d[k] as? NSNumber).map(\.intValue).flatMap { $0 > 0 && $0 < 6000 ? $0 : nil } }
        let ac = d["Power Source State"] as? String == "AC Power", charging = (d["Is Charging"] as? Bool) ?? false
        return PowerReading(percent: min(100, Swift.max(0, cur * 100 / max)), charging: charging, onAC: ac, toEmpty: ac ? nil : minutes("Time to Empty"), toFull: charging ? minutes("Time to Full Charge") : nil)
    }
    static func read() -> PowerReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list { if let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any], let r = parse(d) { return r } }
        return nil
    }
}

struct StatsSample: Equatable, Sendable {
    struct Core: Equatable, Sendable { let performance: Bool?; let load: Double }
    var cores: [Core] = [], cpu = 0.0, gpu: Double?, memory = MemoryStatus()
    var read = 0.0, write = 0.0, down = 0.0, up = 0.0 // bytes per second
    var cpuTemp: Double?, gpuTemp: Double?, batteryTemp: Double?, watts: Double?, fans: [SMC.Fan] = []
    var battery: PowerReading?
    func average(performance: Bool) -> Double? { let c = cores.filter { $0.performance == performance }; return c.isEmpty ? nil : c.reduce(0) { $0 + $1.load } / Double(c.count) }
}

/// Takes one reading per call; rates come from the difference to the one before. Use from one background task at a time.
actor StatsSampler {
    struct Ticks: Equatable, Sendable { var busy: UInt64, total: UInt64 }
    private var ticks: [Ticks] = [], io: (UInt64, UInt64)?, net: (UInt64, UInt64)?, at: TimeInterval = 0
    private let smc = SMC()
    private lazy var kinds: [Int: Bool] = Self.coreKinds()
    private lazy var map = TemperatureMap(keys: smc?.keys() ?? [])

    static func load(_ a: Ticks, _ b: Ticks) -> Double { b.total > a.total && b.busy >= a.busy ? min(1, Double(b.busy - a.busy) / Double(b.total - a.total)) : 0 }
    /// 0 after a counter went backwards (device unplugged, counters reset).
    static func rate(_ a: UInt64, _ b: UInt64, _ dt: TimeInterval) -> Double { b >= a && dt > 0 ? Double(b - a) / dt : 0 }

    func sample() -> StatsSample {
        var s = StatsSample(); let now = ProcessInfo.processInfo.systemUptime, dt = now - at, first = at == 0 || dt > 60
        let t = Self.cpuTicks()
        if t.count == ticks.count, !first { s.cores = zip(ticks, t).enumerated().map { .init(performance: kinds[$0], load: Self.load($1.0, $1.1)) }; s.cpu = s.cores.reduce(0) { $0 + $1.load } / Double(max(1, s.cores.count)) }
        ticks = t
        let d = Self.diskBytes(), n = Self.networkBytes()
        if let io, !first { s.read = Self.rate(io.0, d.0, dt); s.write = Self.rate(io.1, d.1, dt) }
        if let net, !first { s.down = Self.rate(net.0, n.0, dt); s.up = Self.rate(net.1, n.1, dt) }
        io = d; net = n; at = now
        s.gpu = Self.gpuLoad(); s.memory = .read(); s.battery = PowerReading.read()
        if let smc {
            s.cpuTemp = TemperatureMap.average(map.cpu, smc.value); s.gpuTemp = TemperatureMap.average(map.gpu, smc.value); s.batteryTemp = TemperatureMap.average(map.battery, smc.value, range: TemperatureMap.ambientRange)
            s.watts = smc.value("PSTR").flatMap { $0 > 0 && $0 < 500 ? $0 : nil }; s.fans = smc.fans()
        }
        return s
    }
    static func cpuTicks() -> [Ticks] {
        var n: natural_t = 0, info: processor_info_array_t?, c: mach_msg_type_number_t = 0
        let host = mach_host_self(); defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &n, &info, &c) == KERN_SUCCESS, let info else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(c) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        return (0..<Int(n)).map { i in
            func v(_ s: Int32) -> UInt64 { UInt64(UInt32(bitPattern: info[i * Int(CPU_STATE_MAX) + Int(s)])) }
            let b = v(CPU_STATE_USER) + v(CPU_STATE_SYSTEM) + v(CPU_STATE_NICE); return Ticks(busy: b, total: b + v(CPU_STATE_IDLE))
        }
    }
    static func services(_ match: CFDictionary?, _ f: (io_registry_entry_t) -> Void) {
        var it: io_iterator_t = 0; guard let match, IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(it) }
        while case let e = IOIteratorNext(it), e != 0 { f(e); IOObjectRelease(e) }
    }
    static func property(_ e: io_registry_entry_t, _ k: String) -> Any? { IORegistryEntryCreateCFProperty(e, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
    static func gpuLoad() -> Double? {
        var best: Double?
        services(IOServiceMatching("IOAccelerator")) { e in if let p = property(e, "PerformanceStatistics") as? [String: Any], let u = (p["Device Utilization %"] as? NSNumber)?.doubleValue { best = max(best ?? 0, min(1, u / 100)) } }
        return best
    }
    static func diskBytes() -> (UInt64, UInt64) {
        var r: UInt64 = 0, w: UInt64 = 0
        services(IOServiceMatching("IOBlockStorageDriver")) { e in if let s = property(e, "Statistics") as? [String: Any] { r &+= (s["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0; w &+= (s["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0 } }
        return (r, w)
    }
    /// 64-bit counters of the physical interfaces (`en…`). VPN tunnels run over those and would count twice.
    static func networkBytes() -> (UInt64, UInt64) {
        var mib = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], n = 0
        guard sysctl(&mib, 6, nil, &n, nil, 0) == 0, n > 0 else { return (0, 0) }
        n += 4096; var buf = [UInt8](repeating: 0, count: n)
        guard sysctl(&mib, 6, &buf, &n, nil, 0) == 0 else { return (0, 0) }
        var i: UInt64 = 0, o: UInt64 = 0, at = 0
        buf.withUnsafeBytes { p in
            while at + MemoryLayout<if_msghdr>.size <= n {
                let len = Int(p.loadUnaligned(fromByteOffset: at, as: UInt16.self)), type = Int32(p[at + 3]); guard len > 0 else { return }
                if type == RTM_IFINFO2, at + MemoryLayout<if_msghdr2>.size <= n {
                    let m = p.loadUnaligned(fromByteOffset: at, as: if_msghdr2.self); var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &name) != nil, String(cString: name).hasPrefix("en") { i &+= m.ifm_data.ifi_ibytes; o &+= m.ifm_data.ifi_obytes }
                }
                at += len
            }
        }
        return (i, o)
    }
    /// Which cores are performance cores, from the device tree. Empty where unknown.
    static func coreKinds() -> [Int: Bool] {
        var out: [Int: Bool] = [:]
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus"); guard root != 0 else { return [:] }
        defer { IOObjectRelease(root) }
        var it: io_iterator_t = 0; guard IORegistryEntryGetChildIterator(root, "IODeviceTree", &it) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(it) }
        while case let e = IOIteratorNext(it), e != 0 {
            if let id = (property(e, "logical-cpu-id") as? NSNumber)?.intValue, let t = property(e, "cluster-type") as? Data, let c = t.first { out[id] = c == UInt8(ascii: "P") }
            IOObjectRelease(e)
        }
        return out
    }
}

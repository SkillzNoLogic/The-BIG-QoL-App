import Foundation
import IOKit
import FanHelperCore

/// Read-only access to the System Management Controller: temperatures, fans, power. There is no write path.
final class SMC: @unchecked Sendable {
    // Layout of the driver's 80-byte request. Padding is spelled out because the kernel depends on it.
    private struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0, release: UInt16 = 0 }
    private struct Limits { var version: UInt16 = 0, length: UInt16 = 0, cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    private struct Info { var size: UInt32 = 0, type: UInt32 = 0, attributes: UInt8 = 0 }
    private struct Request { var key: UInt32 = 0, version = Version(), limits = Limits(), info = Info(), padding: UInt16 = 0, result: UInt8 = 0, status: UInt8 = 0, command: UInt8 = 0, index: UInt32 = 0, bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0) }
    private let connection: io_connect_t
    private let lock = NSLock()
    private var infos: [UInt32: (UInt32, UInt32)] = [:]

    init?() {
        guard MemoryLayout<Request>.stride == 80 else { return nil }
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC")); guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        var c: io_connect_t = 0; guard IOServiceOpen(s, mach_task_self_, 0, &c) == KERN_SUCCESS else { return nil }
        connection = c
    }
    deinit { IOServiceClose(connection) }

    static func code(_ s: String) -> UInt32 { s.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
    static func text(_ c: UInt32) -> String { String(decoding: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xFF) }, as: UTF8.self) }
    private func call(_ r: inout Request) -> Request? {
        var out = Request(), n = MemoryLayout<Request>.stride
        guard IOConnectCallStructMethod(connection, 2, &r, MemoryLayout<Request>.stride, &out, &n) == KERN_SUCCESS, out.result == 0 else { return nil }
        return out
    }
    static func decode(_ type: String, _ b: [UInt8]) -> Double? {
        switch (type, b.count) {
        case ("flt ", 4): let f = b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }; return f.isFinite ? Double(f) : nil
        case ("ui8 ", 1...), ("flag", 1...): return Double(b[0])
        case ("ui16", 2...): return Double(UInt16(b[0]) << 8 | UInt16(b[1]))
        case ("ui32", 4...): return Double(b.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        case ("sp78", 2...): return Double(Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))) / 256
        case ("fpe2", 2...): return Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4
        default: return nil
        }
    }
    func value(_ key: String) -> Double? {
        lock.withLock {
            let k = Self.code(key)
            if infos[k] == nil { var r = Request(); r.key = k; r.command = 9; guard let i = call(&r) else { return nil }; infos[k] = (i.info.size, i.info.type) }
            guard let (size, type) = infos[k], size <= 32 else { return nil }
            var r = Request(); r.key = k; r.info.size = size; r.command = 5; guard let o = call(&r) else { return nil }
            return Self.decode(Self.text(type), withUnsafeBytes(of: o.bytes) { Array($0.prefix(Int(size))) })
        }
    }
    /// All key names. A few thousand calls: do it once, in the background.
    func keys() -> [String] {
        guard let n = value("#KEY"), n < 20_000 else { return [] }
        return lock.withLock { (0..<Int(n)).compactMap { i in var r = Request(); r.command = 8; r.index = UInt32(i); return call(&r).map { Self.text($0.key) } } }
    }

    struct Fan: Identifiable, Equatable, Sendable { let id: Int; let rpm: Double, min: Double, max: Double; let manual: Bool
        var fraction: Double { max > min ? Swift.min(1, Swift.max(0, (rpm - min) / (max - min))) : 0 } }
    func fans() -> [Fan] {
        (0..<Int(min(10, value("FNum") ?? 0))).compactMap { i in value("F\(i)Ac").map { Fan(id: i, rpm: $0, min: value("F\(i)Mn") ?? 0, max: value("F\(i)Mx") ?? 0, manual: value("F\(i)Md") == 1) } }
    }
}

/// Groups temperature sensors. Apple does not document them; names follow the pattern seen on Apple silicon.
struct TemperatureMap: Sendable {
    let cpu: [String], gpu: [String], battery: [String], disk: [String]
    init(keys: [String]) {
        func p(_ s: String...) -> [String] { keys.filter { k in s.contains { k.hasPrefix($0) } } }
        let main = p("Tp"); cpu = main.isEmpty ? p("Tf", "Te") : main + p("Te")
        gpu = p("Tg"); battery = keys.filter { $0.count == 4 && $0.hasPrefix("TB") && $0.hasSuffix("T") }; disk = p("TH0")
    }
    /// Battery and SSD sit near room temperature, so a cold room is still plausible for them.
    static let ambientRange: Range<Double> = 5..<125
    /// Average of plausible readings. nil rather than a made-up number. The default range is the chip filter
    /// shared with Fan Control: several Tp/Tf keys hold small non-temperature numbers (0–8 on an M2 Pro).
    static func average(_ keys: [String], _ read: (String) -> Double?, range: Range<Double> = ChipSensors.plausible) -> Double? {
        let v = keys.compactMap(read).filter(range.contains); return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
    }
    /// Processor, graphics, battery and SSD averages, each with its own plausibility range.
    func groups(_ read: (String) -> Double?) -> [(String, Double)] {
        [("Processor", cpu, ChipSensors.plausible), ("Graphics", gpu, ChipSensors.plausible), ("Battery", battery, Self.ambientRange), ("SSD", disk, Self.ambientRange)]
            .compactMap { n, k, r in Self.average(k, read, range: r).map { (n, $0) } }
    }
}

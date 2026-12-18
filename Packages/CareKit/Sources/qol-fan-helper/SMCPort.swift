import Foundation
import IOKit
import FanHelperCore

/// SMC access for the root helper. The only place in the project with an SMC write, and it is limited to
/// `FanHelper.isWritableKey` (F<n>Md, F<n>Tg, Ftst) with the exact type and size the SMC reports for that key.
final class SMCPort {
    private struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0, release: UInt16 = 0 }
    private struct Limits { var version: UInt16 = 0, length: UInt16 = 0, cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    private struct Info { var size: UInt32 = 0, type: UInt32 = 0, attributes: UInt8 = 0 }
    private struct Request { var key: UInt32 = 0, version = Version(), limits = Limits(), info = Info(), padding: UInt16 = 0, result: UInt8 = 0, status: UInt8 = 0, command: UInt8 = 0, index: UInt32 = 0, bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0) }
    private enum Command: UInt8 { case read = 5, write = 6, keyAtIndex = 8, keyInfo = 9 }
    private let connection: io_connect_t

    init?() {
        guard MemoryLayout<Request>.stride == 80 else { return nil }
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC")); guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        var c: io_connect_t = 0; guard IOServiceOpen(s, mach_task_self_, 0, &c) == KERN_SUCCESS else { return nil }
        connection = c
    }
    deinit { IOServiceClose(connection) }

    private static func code(_ s: String) -> UInt32 { s.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
    private static func text(_ c: UInt32) -> String { String(decoding: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xFF) }, as: UTF8.self) }
    private func call(_ command: Command, _ r: inout Request) -> Request? {
        r.command = command.rawValue
        var out = Request(), n = MemoryLayout<Request>.stride
        guard IOConnectCallStructMethod(connection, 2, &r, MemoryLayout<Request>.stride, &out, &n) == KERN_SUCCESS, out.result == 0 else { return nil }
        return out
    }
    func info(_ key: String) -> (size: Int, type: String)? {
        var r = Request(); r.key = Self.code(key); guard let o = call(.keyInfo, &r) else { return nil }
        return (Int(o.info.size), Self.text(o.info.type))
    }
    func bytes(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard let i = info(key), i.size <= 32 else { return nil }
        var r = Request(); r.key = Self.code(key); r.info.size = UInt32(i.size); guard let o = call(.read, &r) else { return nil }
        return (i.type, withUnsafeBytes(of: o.bytes) { Array($0.prefix(i.size)) })
    }
    func value(_ key: String) -> Double? {
        guard let (t, b) = bytes(key) else { return nil }
        switch (t, b.count) {
        case ("flt ", 4): let f = b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }; return f.isFinite ? Double(f) : nil
        case ("ui8 ", 1), ("flag", 1): return Double(b[0])
        case ("ui16", 2): return Double(UInt16(b[0]) << 8 | UInt16(b[1]))
        default: return nil
        }
    }
    func keys() -> [String] {
        guard let n = bytes("#KEY").map({ $0.bytes.reduce(0) { $0 << 8 | Int($1) } }), n < 20_000 else { return [] }
        return (0..<n).compactMap { i in var r = Request(); r.index = UInt32(i); return call(.keyAtIndex, &r).map { Self.text($0.key) } }
    }

    private func write(_ key: String, _ b: [UInt8], type: String) -> Bool {
        guard FanHelper.isWritableKey(key), let i = info(key), i.type == type, i.size == b.count, b.count <= 32 else { return false }
        var r = Request(); r.key = Self.code(key); r.info.size = UInt32(b.count)
        withUnsafeMutableBytes(of: &r.bytes) { p in for (n, x) in b.enumerated() { p[n] = x } }
        return call(.write, &r) != nil
    }
    func writeByte(_ key: String, _ v: UInt8) -> Bool { write(key, [v], type: "ui8 ") }
    func writeFloat(_ key: String, _ v: Float) -> Bool { write(key, withUnsafeBytes(of: v) { Array($0) }, type: "flt ") }
}

import Foundation
import IOKit
import CoreGraphics
import QoLCore

/// Monitor controls (MCCS virtual control panel codes).
enum VCP: UInt8 {
    case brightness = 0x10, contrast = 0x12, input = 0x60, volume = 0x62, mute = 0x8D, power = 0xD6
}

enum DDCError: Error, Equatable { case malformed, checksum, noReply, unsupported, transport }

/// DDC/CI message encoding. Pure.
enum DDCPacket {
    static let address: UInt32 = 0x37, offset: UInt32 = 0x51
    struct Reply: Equatable { var code: UInt8, current: UInt16, maximum: UInt16 }

    /// 0x6E is the display's address in write form, 0x51 the host's: both count towards the checksum although the
    /// driver sends them.
    private static func finish(_ body: [UInt8]) -> [UInt8] { body + [body.reduce(0x6E ^ 0x51, ^)] }
    static func get(_ code: UInt8) -> [UInt8] { finish([0x82, 0x01, code]) }
    static func set(_ code: UInt8, _ value: UInt16) -> [UInt8] { finish([0x84, 0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]) }

    static func decode(_ b: [UInt8], expecting code: UInt8) throws -> Reply {
        guard b.count >= 3, b.contains(where: { $0 != 0 && $0 != 0xFF }) else { throw DDCError.noReply }
        guard b[0] == 0x6E else { throw DDCError.malformed }
        if b[1] == 0x80 { throw DDCError.noReply } // null message: the display is busy
        guard b[1] == 0x88, b.count >= 11, b[2] == 0x02 else { throw DDCError.malformed }
        guard b[..<10].reduce(0x50, ^) == b[10] else { throw DDCError.checksum }
        guard b[4] == code else { throw DDCError.malformed } // answer to an earlier question
        guard b[3] == 0 else { throw DDCError.unsupported }
        // Apple's Thunderbolt Display answers every question with "success, 0xFFFF of 0xFFFF".
        if b[6..<10].allSatisfy({ $0 == 0xFF }) { throw DDCError.unsupported }
        return Reply(code: b[4], current: UInt16(b[8]) << 8 | UInt16(b[9]), maximum: UInt16(b[6]) << 8 | UInt16(b[7]))
    }
}

struct EDIDInfo: Equatable {
    var vendor: UInt32, product: UInt32, serial: UInt32
    init(vendor: UInt32, product: UInt32, serial: UInt32) { self.vendor = vendor; self.product = product; self.serial = serial }
    init?(_ d: [UInt8]) {
        guard d.count >= 16, Array(d[0..<8]) == [0, 255, 255, 255, 255, 255, 255, 0] else { return nil }
        self.init(vendor: UInt32(d[8]) << 8 | UInt32(d[9]), product: UInt32(d[11]) << 8 | UInt32(d[10]),
                  serial: UInt32(d[15]) << 24 | UInt32(d[14]) << 16 | UInt32(d[13]) << 8 | UInt32(d[12]))
    }
}

/// Which I2C service drives which display.
enum DDCMatch {
    struct Display: Equatable {
        var id: CGDirectDisplayID
        var edid: EDIDInfo
        var location: String
    }
    struct Service: Equatable {
        var edid: EDIDInfo?
        var path: String
    }

    /// "…/dispext1@14000000/…" -> "ext1". The service lives under "dcpext1".
    static func pipe(_ path: String) -> String? {
        guard let r = path.range(of: #"(disp|dcp)(ext)?[0-9]+"#, options: .regularExpression) else { return nil }
        return String(path[r]).replacingOccurrences(of: "disp", with: "").replacingOccurrences(of: "dcp", with: "")
    }
    static func score(_ d: Display, _ s: Service) -> Int {
        var n = 0
        if let a = pipe(d.location), let b = pipe(s.path) { n += a == b ? 10 : -4 }
        if let e = s.edid {
            guard e.vendor == d.edid.vendor, e.product == d.edid.product else { return -100 }
            n += 8
            if e.serial == d.edid.serial { n += 4 }
        }
        return n
    }
    /// Best pairs first; every service and display is used once. Never guesses without evidence: writing to the wrong monitor is worse than none.
    static func match(_ ds: [Display], _ ss: [Service]) -> [CGDirectDisplayID: Int] {
        let all = ds.flatMap { d in ss.indices.map { (d.id, $0, score(d, ss[$0])) } }.filter { $0.2 > 0 }.sorted { $0.2 > $1.2 }
        var out: [CGDirectDisplayID: Int] = [:]
        for (d, s, _) in all where out[d] == nil && !out.values.contains(s) { out[d] = s }
        return out
    }
}

protocol DDCTransport: AnyObject {
    func write(_ bytes: [UInt8]) -> Bool
    func read(_ count: Int) -> [UInt8]?
}

/// Talks to one display over the private IOAVService API (Apple silicon).
final class AVServiceTransport: DDCTransport {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias CopyEDID = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private static let create = Private.symbol("IOAVServiceCreateWithService", as: Create.self)
    private static let copyEDID = Private.symbol("IOAVServiceCopyEDID", as: CopyEDID.self)
    private static let readI2C = Private.symbol("IOAVServiceReadI2C", as: Transfer.self)
    private static let writeI2C = Private.symbol("IOAVServiceWriteI2C", as: Transfer.self)
    static var isAvailable: Bool { create != nil && readI2C != nil && writeI2C != nil }

    let path: String, edid: EDIDInfo?
    private let service: CFTypeRef
    private init(_ s: CFTypeRef, path: String) {
        service = s; self.path = path
        var d: Unmanaged<CFData>?
        edid = Self.copyEDID.flatMap { $0(s, &d) == KERN_SUCCESS ? d?.takeRetainedValue() as Data? : nil }.flatMap { EDIDInfo([UInt8]($0)) }
    }
    /// Blocks briefly.
    static func all() -> [AVServiceTransport] {
        guard isAvailable, let create else { return [] }
        var it: io_iterator_t = 0, out: [AVServiceTransport] = []
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, nil, 0)?.takeRetainedValue() as? String
            guard loc != "Embedded" else { continue }
            var p = [CChar](repeating: 0, count: 1024)
            IORegistryEntryGetPath(s, kIOServicePlane, &p)
            if let av = create(nil, s)?.takeRetainedValue() { out.append(AVServiceTransport(av, path: String(cString: p))) }
        }
        return out
    }
    func write(_ bytes: [UInt8]) -> Bool {
        var b = bytes
        return Self.writeI2C?(service, DDCPacket.address, DDCPacket.offset, &b, UInt32(b.count)) == KERN_SUCCESS
    }
    func read(_ count: Int) -> [UInt8]? {
        var b = [UInt8](repeating: 0, count: count)
        return Self.readI2C?(service, DDCPacket.address, DDCPacket.offset, &b, UInt32(count)) == KERN_SUCCESS ? b : nil
    }
}

/// Serial, paced access to one display. While a slider is dragged only the newest value per control is sent.
final class DDCChannel: @unchecked Sendable {
    private let transport: DDCTransport
    private let queue = DispatchQueue(label: "qol.desk.ddc", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: [UInt8: UInt16] = [:]
    private var scheduled = false
    private let pause: (TimeInterval) -> Void
    let attempts: Int

    init(_ t: DDCTransport, attempts: Int = 4, pause: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        transport = t; self.attempts = attempts; self.pause = pause
    }

    func get(_ code: VCP, _ done: @escaping (Result<DDCPacket.Reply, DDCError>) -> Void) {
        queue.async { done(self.getSync(code.rawValue)) }
    }
    private func getSync(_ code: UInt8) -> Result<DDCPacket.Reply, DDCError> {
        var last = DDCError.transport
        for i in 0..<attempts {
            if i > 0 { pause(0.04 * Double(i)) }
            guard transport.write(DDCPacket.get(code)) else { last = .transport; continue }
            pause(0.05) // the standard asks for 40 ms before reading
            guard let b = transport.read(12) else { last = .transport; continue }
            do { let r = try DDCPacket.decode(b, expecting: code); pause(0.04); return .success(r) }
            catch let e as DDCError { last = e; if e == .unsupported { pause(0.04); return .failure(e) } }
            catch { last = .malformed }
        }
        return .failure(last)
    }

    func set(_ code: VCP, _ value: UInt16, failed: (() -> Void)? = nil) {
        lock.lock()
        pending[code.rawValue] = value
        let start = !scheduled
        scheduled = true
        lock.unlock()
        if start { queue.async { self.drain(failed) } }
    }
    private func drain(_ failed: (() -> Void)?) {
        while true {
            lock.lock()
            guard let (code, value) = pending.first else { scheduled = false; lock.unlock(); return }
            pending[code] = nil
            lock.unlock()
            var ok = false
            for i in 0..<attempts where !ok {
                if i > 0 { pause(0.04) }
                ok = transport.write(DDCPacket.set(code, value))
            }
            pause(0.05)
            if !ok { failed?() }
        }
    }
    /// For tests.
    func waitUntilIdle() { queue.sync {} }
}

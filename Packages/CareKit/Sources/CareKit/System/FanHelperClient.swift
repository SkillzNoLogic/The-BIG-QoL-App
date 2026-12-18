import Foundation
import FanHelperCore

/// Talks to the installed root helper over its launchd socket. All I/O on a private serial queue.
/// Closing the connection is itself a command: the helper returns every fan to automatic when it sees EOF.
final class FanHelperClient: @unchecked Sendable {
    struct Failure: Error, Equatable { let message: String }
    private let queue = DispatchQueue(label: "fan-control.helper", qos: .userInitiated)
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var pending = [UInt8]()   // queue only
    private(set) var events: [String] = []  // EVENT lines from the helper, queue only
    let path: String
    init(path: String = FanHelper.socketPath) { self.path = path }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: FanHelper.plistPath) && FileManager.default.fileExists(atPath: FanHelper.binaryPath) }

    /// One request, one reply line. EVENT lines in between are collected and returned with the reply.
    func send(_ c: FanCommand, timeout: Double = 2) async -> (reply: Result<String, Failure>, events: [String]) {
        await withCheckedContinuation { k in queue.async { k.resume(returning: self.exchange(c.line, timeout: timeout)) } }
    }

    /// Hang up now, without waiting for the queue. Safe from any thread, including during quit.
    func hangUp() {
        lock.withLock { if fd >= 0 { shutdown(fd, SHUT_RDWR) } }
        queue.async { self.lock.withLock { if self.fd >= 0 { close(self.fd); self.fd = -1 } }; self.pending = [] }
    }
    var isConnected: Bool { lock.withLock { fd >= 0 } }

    // MARK: queue only
    private func connectIfNeeded() -> Failure? {
        if lock.withLock({ fd >= 0 }) { return nil }
        let s = socket(AF_UNIX, SOCK_STREAM, 0); guard s >= 0 else { return Failure(message: "socket: \(String(cString: strerror(errno)))") }
        var one: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8); guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { close(s); return Failure(message: "socket path too long") }
        withUnsafeMutableBytes(of: &a.sun_path) { p in for (i, b) in bytes.enumerated() { p[i] = b } }
        a.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard r == 0 else { let e = errno; close(s); return Failure(message: e == ENOENT || e == ECONNREFUSED ? "The helper is not running." : "connect: \(String(cString: strerror(e)))") }
        lock.withLock { fd = s }; pending = []; return nil
    }
    private func exchange(_ line: String, timeout: Double) -> (reply: Result<String, Failure>, events: [String]) {
        events = []
        if let f = connectIfNeeded() { return (.failure(f), []) }
        let s = lock.withLock { fd }
        let out = Array((line + "\n").utf8)
        guard out.withUnsafeBytes({ write(s, $0.baseAddress, $0.count) }) == out.count else { drop(); return (.failure(Failure(message: "The helper closed the connection.")), []) }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            while let nl = pending.firstIndex(of: 10) {
                let l = String(decoding: pending[..<nl], as: UTF8.self); pending.removeSubrange(...nl)
                if l.hasPrefix("EVENT ") { events.append(String(l.dropFirst(6))) } else { return (.success(l), events) }
            }
            let left = deadline.timeIntervalSinceNow; guard left > 0 else { drop(); return (.failure(Failure(message: "The helper did not answer.")), events) }
            var p = pollfd(fd: s, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(left * 1000)) > 0 else { continue }
            var b = [UInt8](repeating: 0, count: 256); let n = read(s, &b, b.count)
            guard n > 0 else { drop(); return (.failure(Failure(message: "The helper closed the connection.")), events) }
            pending += b.prefix(n)
            if pending.count > 4096 { drop(); return (.failure(Failure(message: "The helper sent too much.")), events) }
        }
    }
    private func drop() { lock.withLock { if fd >= 0 { close(fd); fd = -1 } }; pending = [] }
}

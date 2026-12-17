import Foundation
import Network
import CryptoKit
import QoLCore

/// Small HTTP server for the receiving side. All state lives on `queue`.
final class LocalSendServer: @unchecked Sendable {
    struct Events {
        var accept: @Sendable (LocalSend.Prepare, String) async -> Bool
        var registered: @Sendable (LocalSend.Device, String) -> Void = { _, _ in }
        var progress: @Sendable (String, Int64, Int64) -> Void = { _, _, _ in }
        var received: @Sendable (URL) -> Void = { _ in }
        var failed: @Sendable (String) -> Void = { _ in }
        var ended: @Sendable (Bool) -> Void = { _ in }
    }
    let receiver = LocalSendReceiver()
    let queue = DispatchQueue(label: "flowkit.localsend")
    private let device: LocalSend.Device, directory: URL, events: Events
    private var listener: NWListener?, connections: [ObjectIdentifier: Connection] = [:]

    init(device: LocalSend.Device, directory: URL, events: Events) { self.device = device; self.directory = directory; self.events = events }

    /// Returns the port in use.
    func start(port: UInt16, loopbackOnly: Bool = false) async throws -> UInt16 {
        let p = NWParameters.tcp; p.allowLocalEndpointReuse = true
        if loopbackOnly { p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!) }
        let l = loopbackOnly ? try NWListener(using: p) : try NWListener(using: p, on: .init(rawValue: port)!)
        listener = l
        l.newConnectionHandler = { [weak self] c in
            guard let self, self.connections.count < 64 else { c.cancel(); return }
            let x = Connection(c, self); self.connections[ObjectIdentifier(x)] = x; x.start()
        }
        return try await withCheckedThrowingContinuation { k in
            let once = Once()
            l.stateUpdateHandler = { [weak self] s in
                switch s {
                case .ready: once.run { k.resume(returning: l.port?.rawValue ?? port) }
                case .failed(let e): if !once.run({ k.resume(throwing: FeatureError("Port \(port) is not available: \(e.localizedDescription)")) }) { self?.events.failed(e.localizedDescription) }
                case .waiting(let e): if once.run({ k.resume(throwing: FeatureError("Port \(port) is not available: \(e.localizedDescription)")) }) { l.cancel() }
                case .cancelled: once.run { k.resume(throwing: CancellationError()) }
                default: break
                }
            }
            l.start(queue: queue)
        }
    }
    func stop() { queue.async { self.listener?.cancel(); self.listener = nil; self.connections.values.forEach { $0.close() }; self.connections = [:]; self.receiver.reset() } }

    private final class Connection: @unchecked Sendable {
        /// Strong on purpose: delayed work may outlive stop(). The cycle ends when the connection is dropped.
        let c: NWConnection; let s: LocalSendServer
        private var buffer = Data(), head: HTTPHead?, body: BodyDecoder?, collected = Data(), sink: Sink?, responded = false
        private var timer: DispatchWorkItem?
        private struct Sink { let id: String, file: LocalSend.File, temp: URL, handle: FileHandle; var written: Int64 = 0, hash = SHA256() }
        init(_ c: NWConnection, _ s: LocalSendServer) { self.c = c; self.s = s }
        var ip: String {
            let e = c.currentPath?.remoteEndpoint ?? c.endpoint
            guard case .hostPort(let h, _) = e else { return "" }
            let t = "\(h)".split(separator: "%").first.map(String.init) ?? ""
            return t.hasPrefix("::ffff:") ? String(t.dropFirst(7)) : t
        }
        func start() {
            c.stateUpdateHandler = { [weak self] st in switch st { case .failed, .cancelled: self?.drop(); default: break } }
            c.start(queue: s.queue); arm(); read()
        }
        private func arm() { timer?.cancel(); let w = DispatchWorkItem { [weak self] in self?.close() }; timer = w; s.queue.asyncAfter(deadline: .now() + 60, execute: w) }
        func close() { c.cancel(); drop() }
        private func drop() {
            timer?.cancel(); timer = nil
            if let k = sink { sink = nil; try? k.handle.close(); unlink(k.temp.path); s.receiver.finish(k.id, ok: false); s.events.failed("“\(LocalSend.safeFileName(k.file.fileName))” was interrupted") }
            c.stateUpdateHandler = nil; s.connections[ObjectIdentifier(self)] = nil
        }
        private func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] d, _, end, err in
                guard let self, self.s.connections[ObjectIdentifier(self)] != nil else { return }
                self.arm()
                if let d, !d.isEmpty { self.consume(d) }
                if err != nil || (end && !self.responded && self.waitingForBody) { self.close(); return }
                if !end, !self.responded { self.read() }
            }
        }
        private var waitingForBody: Bool { head == nil || body?.finished == false }

        private func consume(_ d: Data) {
            if head == nil {
                buffer.append(d)
                switch HTTPHead.parse(buffer) {
                case .incomplete: return
                case .invalid: respond(400)
                case .head(let h, let i):
                    let rest = Data(buffer.dropFirst(i)); buffer = Data()
                    guard let b = BodyDecoder(h) else { respond(400); return }
                    head = h; body = b
                    guard open(h) else { return }
                    if h.headers["expect"]?.lowercased() == "100-continue" { c.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent) }
                    feed(rest)
                }
            } else { feed(d) }
        }
        private func route(_ h: HTTPHead) -> String { h.method + " " + (h.path.hasPrefix(LocalSend.base) ? String(h.path.dropFirst(LocalSend.base.count)) : h.path) }

        /// Checks an upload before its bytes arrive, so refused data is never written.
        private func open(_ h: HTTPHead) -> Bool {
            guard route(h) == "POST /upload" else { return true }
            switch s.receiver.begin(session: h.query["sessionId"], file: h.query["fileId"], token: h.query["token"], ip: ip) {
            case .failure(let e): respond(e.code); return false
            case .success(let f):
                let id = h.query["fileId"]!
                let t = s.directory.appendingPathComponent(".\(UUID().uuidString).localsend-part")
                try? FileManager.default.createDirectory(at: s.directory, withIntermediateDirectories: true)
                let fd = Darwin.open(t.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { s.receiver.finish(id, ok: false); s.events.failed("Could not write to \(s.directory.path)"); respond(500); return false }
                sink = Sink(id: id, file: f, temp: t, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
                return true
            }
        }
        private func feed(_ d: Data) {
            guard let h = head, body != nil, !responded else { return }
            let out = body!.feed(d)
            if body!.failed { abort(400); return }
            if sink != nil {
                sink!.written += Int64(out.count)
                guard sink!.written <= sink!.file.size else { abort(400); return }   // more than announced
                do { try sink!.handle.write(contentsOf: out) } catch { s.events.failed(error.localizedDescription); abort(500); return }
                sink!.hash.update(data: out); s.receiver.touch(); s.events.progress(sink!.id, sink!.written, sink!.file.size)
            } else {
                collected.append(out); if collected.count > 4_000_000 { respond(413); return }
            }
            if body!.finished { finish(h) }
        }
        private func abort(_ code: Int) { if let k = sink { sink = nil; try? k.handle.close(); unlink(k.temp.path); s.receiver.finish(k.id, ok: false) }; respond(code) }

        private func finish(_ h: HTTPHead) {
            switch route(h) {
            case "POST /upload":
                guard let k = sink else { return }; sink = nil
                try? k.handle.close()
                func bad(_ code: Int, _ m: String) { unlink(k.temp.path); s.receiver.finish(k.id, ok: false); s.events.failed(m); respond(code) }
                let name = LocalSend.safeFileName(k.file.fileName)
                guard k.written == k.file.size else { bad(400, "“\(name)” arrived incomplete"); return }
                if let want = k.file.sha256?.lowercased(), !want.isEmpty, k.hash.finalize().map({ String(format: "%02x", $0) }).joined() != want { bad(422, "“\(name)” arrived damaged"); return }
                var dest = LocalSend.freeURL(name, in: s.directory)
                do {
                    chmod(k.temp.path, 0o644)
                    // Files from another device are treated like downloads: macOS checks them before opening.
                    var t = k.temp, v = URLResourceValues(); v.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload, kLSQuarantineAgentNameKey as String: "BigQoL"]
                    try? t.setResourceValues(v)
                    try FileManager.default.moveItem(at: k.temp, to: dest); dest = dest.standardizedFileURL
                } catch { bad(500, error.localizedDescription); return }
                s.events.received(dest)
                let last = s.receiver.finish(k.id, ok: true); respond(200); if last { s.events.ended(true) }
            case "GET /info": var d = s.device; d.port = nil; d.protocol = nil; json(d)
            case "POST /register":
                guard let d = try? JSONDecoder().decode(LocalSend.Device.self, from: collected) else { respond(400); return }
                s.events.registered(d, ip); json(s.device)
            case "POST /prepare-upload":
                let from = ip
                switch s.receiver.prepare(collected, pin: h.query["pin"], ip: from) {
                case .status(let c): respond(c, message: c == 401 ? "PIN required" : nil)
                case .ask(let p):
                    timer?.cancel()   // a person may take longer than a minute
                    let ev = s.events, srv = s
                    Task { [weak self] in
                        let yes = await ev.accept(p, from)
                        srv.queue.async {
                            let alive = self.map { srv.connections[ObjectIdentifier($0)] != nil } ?? false
                            guard let r = srv.receiver.answer(p, accepted: yes && alive, ip: from) else { self?.respond(403); return }
                            self?.json(r)
                        }
                    }
                }
            case "POST /cancel": if s.receiver.cancel(h.query["sessionId"], ip: ip) { s.events.ended(false) }; respond(200)
            default: respond(404)
            }
        }
        private func json<T: Encodable>(_ v: T) { respond(200, body: (try? JSONEncoder().encode(v)) ?? Data()) }
        private func respond(_ code: Int, message: String? = nil, body: Data? = nil) {
            guard !responded else { return }; responded = true
            let b = body ?? message.map { try! JSONEncoder().encode(["message": $0]) } ?? Data()
            let text = [200: "OK", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict", 413: "Too Large", 422: "Unprocessable", 429: "Too Many Requests", 500: "Error"][code] ?? "Status"
            let head = "HTTP/1.1 \(code) \(text)\r\nContent-Type: application/json\r\nContent-Length: \(b.count)\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8) + b, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                // Give the client time to read the answer before the socket goes away.
                guard let self else { return }; self.s.queue.asyncAfter(deadline: .now() + 0.5) { self.close() }
            })
        }
    }
}

/// Runs its block the first time only.
final class Once: @unchecked Sendable { private let l = NSLock(); private var used = false
    @discardableResult func run(_ f: () -> Void) -> Bool { let go = l.withLock { defer { used = true }; return !used }; if go { f() }; return go } }

/// UDP multicast announcements.
final class LocalSendDiscovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "flowkit.localsend.udp")
    private var source: DispatchSourceRead?, fd: Int32 = -1
    var heard: @Sendable (LocalSend.Device, String) -> Void = { _, _ in }
    let port: UInt16, loopbackOnly: Bool
    init(port: UInt16 = LocalSend.port, loopbackOnly: Bool = false) { self.port = port; self.loopbackOnly = loopbackOnly }

    func start() throws {
        let s = socket(AF_INET, SOCK_DGRAM, 0); guard s >= 0 else { throw FeatureError("No network socket available") }
        var one: Int32 = 1, zero: UInt8 = 0
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, 4); setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, 4); setsockopt(s, IPPROTO_IP, IP_MULTICAST_LOOP, &zero, 1)
        var a = sockaddr_in(); a.sin_len = 16; a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
        a.sin_addr.s_addr = loopbackOnly ? inet_addr("127.0.0.1") : INADDR_ANY.bigEndian
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, 16) } }
        guard r == 0 else { let e = String(cString: strerror(errno)); Darwin.close(s); throw FeatureError("Could not listen for devices: \(e)") }
        fd = s
        if !loopbackOnly { join() }
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in self?.receive() }
        src.setCancelHandler { Darwin.close(s) }
        src.resume(); source = src
    }
    func stop() { queue.sync { fd = -1 }; source?.cancel(); source = nil }
    var boundPort: UInt16 { var a = sockaddr_in(), n = socklen_t(16); _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }; return UInt16(bigEndian: a.sin_port) }

    static func interfaces() -> [in_addr] {
        var p: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&p) == 0 else { return [] }; defer { freeifaddrs(p) }
        return sequence(first: p, next: { $0?.pointee.ifa_next }).compactMap { x in
            guard let i = x?.pointee, let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), i.ifa_flags & UInt32(IFF_UP | IFF_MULTICAST) == UInt32(IFF_UP | IFF_MULTICAST), i.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { return nil }
            return a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        }
    }
    /// Joining an interface twice fails harmlessly; new networks are picked up with every announcement.
    private func join() { for i in Self.interfaces() { var m = ip_mreq(imr_multiaddr: in_addr(s_addr: inet_addr(LocalSend.group)), imr_interface: i); setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &m, socklen_t(MemoryLayout<ip_mreq>.size)) } }

    func announce(_ d: LocalSend.Device, reply: Bool = false) {
        queue.async { [self] in
            guard fd >= 0 else { return }
            var x = d; x.announce = !reply
            guard let data = try? JSONEncoder().encode(x) else { return }
            join()
            for i in Self.interfaces() { var i = i; setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &i, 4); send(data, LocalSend.group, LocalSend.port) }
        }
    }
    private func send(_ d: Data, _ host: String, _ port: UInt16) {
        var a = sockaddr_in(); a.sin_len = 16; a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr(host)
        d.withUnsafeBytes { b in _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, b.count, 0, $0, 16) } } }
    }
    private func receive() {
        var buf = [UInt8](repeating: 0, count: 8192), a = sockaddr_in(), n = socklen_t(16)
        let c = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, MSG_DONTWAIT, $0, &n) } }
        guard c > 0, let d = try? JSONDecoder().decode(LocalSend.Device.self, from: Data(buf[0..<c])) else { return }
        heard(d, String(cString: inet_ntoa(a.sin_addr)))
    }
}
import CoreServices

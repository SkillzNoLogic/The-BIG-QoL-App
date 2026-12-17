import Foundation
import QoLCore

enum JSONRPC {
    static func result(_ id: JSONValue, _ r: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": r] }
    static func error(_ id: JSONValue, _ code: Int, _ m: String) -> JSONValue { ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(m)]] }
}

/// Protocol part of the server: one message in, at most one out.
struct MCPHandler {
    struct Command: Equatable, Sendable { let id: String, title: String, subtitle: String }
    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    let commands: @Sendable () async -> [Command]
    let run: @Sendable (String) async -> Bool

    /// Tool names allow no dots.
    static func toolName(_ id: String) -> String { String(id.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" }.prefix(64)) }

    func handle(_ line: Data) async -> JSONValue? {
        guard let m = try? JSONValue(data: line) else { return JSONRPC.error(.null, -32700, "Parse error") }
        guard m.object != nil, m["jsonrpc"]?.string == "2.0", let method = m["method"]?.string else {
            if m["result"] != nil || m["error"] != nil { return nil }   // an answer to something we never ask
            return JSONRPC.error(m["id"] ?? .null, -32600, "Invalid request")
        }
        guard let id = m["id"], !id.isNull else { return nil }   // notification
        let p = m["params"]
        switch method {
        case "initialize":
            let v = p?["protocolVersion"]?.string ?? ""
            return JSONRPC.result(id, ["protocolVersion": .string(Self.versions.contains(v) ? v : Self.versions[0]), "capabilities": ["tools": ["listChanged": false]], "serverInfo": ["name": "BigQoL", "version": "1.0"],
                                       "instructions": "Commands of the BigQoL utility on this Mac. They take no arguments; some open a window for the user."])
        case "ping": return JSONRPC.result(id, [:])
        case "tools/list":
            return JSONRPC.result(id, ["tools": .array(await commands().map { ["name": .string(Self.toolName($0.id)), "title": .string($0.title), "description": .string($0.subtitle.isEmpty ? $0.title : "\($0.title). \($0.subtitle)"), "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false], "annotations": ["destructiveHint": false]] })])
        case "tools/call":
            guard let n = p?["name"]?.string else { return JSONRPC.error(id, -32602, "Missing tool name") }
            guard let c = await commands().first(where: { Self.toolName($0.id) == n }) else { return JSONRPC.error(id, -32602, "Unknown tool: \(n)") }
            let ok = await run(c.id)
            return JSONRPC.result(id, ["content": [["type": "text", "text": .string(ok ? "\(c.title): started" : "\(c.title) is not available right now")]], "isError": .bool(!ok)])
        default: return JSONRPC.error(id, -32601, "Method not found: \(method)")
        }
    }
}

enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX); let b = Array(path.utf8)
        guard b.count < MemoryLayout.size(ofValue: a.sun_path) else { throw FeatureError("The support folder path is too long for a socket") }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: b) }; a.sun_len = UInt8(MemoryLayout<sockaddr_un>.size); return a
    }
    static func withAddress<T>(_ a: inout sockaddr_un, _ f: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T { withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } }
    static func connect(_ path: String) -> Int32? {
        guard var a = try? address(path) else { return nil }
        let s = socket(AF_UNIX, SOCK_STREAM, 0); guard s >= 0 else { return nil }
        guard withAddress(&a, { Darwin.connect(s, $0, $1) }) == 0 else { Darwin.close(s); return nil }
        var one: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, 4); return s
    }
    static func sendAll(_ fd: Int32, _ d: Data) -> Bool {
        d.withUnsafeBytes { b in var o = 0; while o < b.count { let n = Darwin.write(fd, b.baseAddress! + o, b.count - o); if n < 0 { if errno == EINTR { continue }; return false }; o += n }; return true }
    }
}

/// Newline-delimited messages. A peer which never sends a newline is cut off.
struct LineBuffer {
    private var buf = Data(); let limit: Int; private(set) var overflow = false
    init(limit: Int = 4_000_000) { self.limit = limit }
    mutating func feed(_ d: Data) -> [Data] {
        buf.append(d); var out: [Data] = []
        while let i = buf.firstIndex(of: 10) { let l = Data(buf[buf.startIndex..<i]); buf = Data(buf[(i + 1)...]); if l.contains(where: { $0 > 32 }) { out.append(l) } }
        if buf.count > limit { overflow = true; buf = Data() }
        return out
    }
}

/// Runs inside the app while the MCP feature is on. Only processes of the same user can connect.
final class MCPSocketServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "flowkit.mcp"), path: String, handler: MCPHandler
    private var listener: DispatchSourceRead?, clients: [Int32: DispatchSourceRead] = [:]
    init(path: String, handler: MCPHandler) { self.path = path; self.handler = handler }
    func start() throws {
        var a = try UnixSocket.address(path)
        if let old = UnixSocket.connect(path) { Darwin.close(old); throw FeatureError("Another copy of BigQoL already offers its commands") }
        unlink(path)
        let s = socket(AF_UNIX, SOCK_STREAM, 0); guard s >= 0 else { throw FeatureError("No socket available") }
        let old = umask(0o177); let r = UnixSocket.withAddress(&a) { Darwin.bind(s, $0, $1) }; umask(old)   // 0600 from the first moment
        guard r == 0, chmod(path, 0o600) == 0, listen(s, 8) == 0 else { let e = String(cString: strerror(errno)); Darwin.close(s); throw FeatureError("Could not open the MCP socket: \(e)") }
        _ = fcntl(s, F_SETFL, O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in self?.accept(s) }
        src.setCancelHandler { Darwin.close(s) }
        src.resume(); listener = src
    }
    func stop() { queue.sync { listener?.cancel(); listener = nil; clients.values.forEach { $0.cancel() }; clients = [:] }; unlink(path) }
    private func accept(_ s: Int32) {
        let c = Darwin.accept(s, nil, nil); guard c >= 0 else { return }
        var uid = uid_t(), gid = gid_t()
        guard getpeereid(c, &uid, &gid) == 0, uid == getuid(), clients.count < 16 else { Darwin.close(c); return }
        var one: Int32 = 1; setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, 4); _ = fcntl(c, F_SETFL, 0)
        let src = DispatchSource.makeReadSource(fileDescriptor: c, queue: queue)
        let inbox = AsyncStream.makeStream(of: Data.self); var lines = LineBuffer()
        src.setEventHandler { [weak self] in
            var b = [UInt8](repeating: 0, count: 65536); let n = Darwin.read(c, &b, b.count)
            guard n > 0 else { self?.drop(c); return }
            for l in lines.feed(Data(b[0..<n])) { inbox.continuation.yield(l) }
            if lines.overflow { self?.drop(c) }
        }
        src.setCancelHandler { inbox.continuation.finish() }
        src.resume(); clients[c] = src
        let h = handler
        // The descriptor is closed here only, once the source is cancelled. A failed write shuts the connection, which ends the source.
        Task.detached { for await l in inbox.stream { if let r = await h.handle(l), !UnixSocket.sendAll(c, r.data + Data("\n".utf8)) { shutdown(c, SHUT_RDWR) } }; Darwin.close(c) }
    }
    private func drop(_ c: Int32) { clients.removeValue(forKey: c)?.cancel() }
}

public enum MCPServer {
    static var socketPath: String { Settings.supportDirectory.appendingPathComponent("mcp.sock").path }
    /// `BigQoL --mcp`: passes messages between the AI app (stdin/stdout) and the running BigQoL. Returns when stdin closes.
    public static func runStdio() { runStdio(input: 0, output: 1, path: socketPath) }

    static func runStdio(input: Int32, output: Int32, path: String) {
        signal(SIGPIPE, SIG_IGN)
        var sock: Int32?, lines = LineBuffer()
        let lock = NSLock(), readers = DispatchGroup()
        func write(_ d: Data) { lock.withLock { _ = UnixSocket.sendAll(output, d) } }
        func connect() -> Int32? {
            guard let s = UnixSocket.connect(path) else { return nil }
            readers.enter()
            DispatchQueue.global().async { var b = [UInt8](repeating: 0, count: 65536); while true { let n = Darwin.read(s, &b, b.count); if n <= 0 { break }; write(Data(b[0..<n])) }; readers.leave() }
            return s
        }
        var b = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(input, &b, b.count); if n < 0, errno == EINTR { continue }; guard n > 0 else { break }
            for l in lines.feed(Data(b[0..<n])) {
                let m = try? JSONValue(data: l)
                if sock == nil { sock = connect() }
                if let s = sock, UnixSocket.sendAll(s, l + Data("\n".utf8)) { continue }
                // BigQoL was restarted: try once more.
                if let s = sock { Darwin.close(s); sock = connect(); if let s = sock, UnixSocket.sendAll(s, l + Data("\n".utf8)) { continue } }
                sock = nil
                if let id = m?["id"], !id.isNull { write(JSONRPC.error(id, -32000, "BigQoL is not running or its MCP feature is off. Open BigQoL and turn on “MCP”.").data + Data("\n".utf8)) }
            }
        }
        if let s = sock { shutdown(s, SHUT_WR); _ = readers.wait(timeout: .now() + 5); Darwin.close(s) }
    }
}

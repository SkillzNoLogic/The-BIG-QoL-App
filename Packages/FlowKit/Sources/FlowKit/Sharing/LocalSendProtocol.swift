import Foundation
import CryptoKit
import UniformTypeIdentifiers
import QoLCore

/// LocalSend protocol v2 messages. https://github.com/localsend/protocol
enum LocalSend {
    static let group = "224.0.0.167", port: UInt16 = 53317, version = "2.1", base = "/api/localsend/v2"

    struct Device: Codable, Equatable, Sendable {
        var alias: String, version: String? = nil, deviceModel: String? = nil, deviceType: String? = nil, fingerprint: String? = nil
        var port: Int? = nil, `protocol`: String? = nil, download: Bool? = nil, announce: Bool? = nil
    }
    struct File: Codable, Equatable, Sendable { var id: String, fileName: String, size: Int64, fileType: String? = nil, sha256: String? = nil, preview: String? = nil }
    struct Prepare: Codable, Equatable, Sendable { var info: Device; var files: [String: File] }
    struct Prepared: Codable, Equatable, Sendable { var sessionId: String; var files: [String: String] }
    struct Peer: Identifiable, Equatable, Sendable {
        var device: Device, host: String, seen = Date()
        var id: String { device.fingerprint ?? host }
        var isHTTPS: Bool { device.protocol != "http" }
        func url(_ path: String, _ q: [(String, String)] = []) -> URL? { API.url("\(isHTTPS ? "https" : "http")://\(host.contains(":") ? "[\(host)]" : host):\(device.port ?? Int(LocalSend.port))\(base)\(path)", q) }
    }

    /// The name comes from another device: only its last component is used, and it can never be hidden, empty or a path.
    static func safeFileName(_ raw: String) -> String {
        let last = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        var s = String(String.UnicodeScalarView(last.precomposedStringWithCanonicalMapping.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0) && !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value) }))
            .replacingOccurrences(of: ":", with: "-").trimmed
        while let c = s.first, c == "." || c.isWhitespace { s.removeFirst() }
        s = s.trimmed
        if s.isEmpty { return "file" }
        let ext = (s as NSString).pathExtension
        while s.utf8.count > 200 { var stem = (s as NSString).deletingPathExtension; stem.removeLast(); if stem.isEmpty { return String(s.prefix(40)) }; s = ext.isEmpty ? stem : stem + "." + ext }
        return s
    }
    static func freeURL(_ name: String, in dir: URL) -> URL {
        var u = dir.appendingPathComponent(name), n = 2
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while (try? FileManager.default.attributesOfItem(atPath: u.path)) != nil { u = dir.appendingPathComponent("\(stem) \(n)" + (ext.isEmpty ? "" : ".\(ext)")); n += 1 }
        return u
    }
    static func describe(_ u: URL, id: String) -> File? {
        guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { return nil }
        return File(id: id, fileName: u.lastPathComponent, size: Int64(v.fileSize ?? 0), fileType: UTType(filenameExtension: u.pathExtension)?.preferredMIMEType ?? "application/octet-stream")
    }
    /// Folders are sent as the files inside them.
    static func expand(_ urls: [URL], limit: Int = 2000) -> [URL] {
        urls.flatMap { u -> [URL] in
            var d: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &d) else { return [] }
            if !d.boolValue { return [u] }
            return (FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)?.compactMap { $0 as? URL } ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        }.prefix(limit).map { $0 }
    }
}

/// Head of an HTTP/1.1 request.
struct HTTPHead: Equatable {
    var method: String, path: String, query: [String: String], headers: [String: String]
    enum Parse: Equatable { case incomplete, invalid, head(HTTPHead, bodyStart: Int) }
    static func parse(_ d: Data, limit: Int = 32768) -> Parse {
        guard let r = d.range(of: Data("\r\n\r\n".utf8)) else { return d.count > limit ? .invalid : .incomplete }
        guard r.lowerBound - d.startIndex <= limit, let s = String(data: d[..<r.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = s.components(separatedBy: "\r\n")
        let p = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard p.count == 3, p[2].hasPrefix("HTTP/1."), p[1].hasPrefix("/"), let c = URLComponents(string: "http://x" + p[1]) else { return .invalid }
        var h: [String: String] = [:]
        for l in lines {
            guard let i = l.firstIndex(of: ":"), i != l.startIndex else { return .invalid }
            let k = l[..<i].lowercased(); guard !k.contains(" ") else { return .invalid }
            if k == "content-length", h[k] != nil { return .invalid }
            h[k] = String(l[l.index(after: i)...]).trimmed
        }
        return .head(HTTPHead(method: String(p[0]), path: c.path, query: Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a }), headers: h), bodyStart: r.upperBound - d.startIndex)
    }
}

/// Splits body bytes out of the stream for Content-Length and chunked requests.
struct BodyDecoder {
    enum Mode: Equatable { case length(Int64), chunked }
    private var mode: Mode, remaining: Int64 = 0, buffer = Data(), inChunk = false, trailing = false
    private(set) var finished = false
    private(set) var failed = false
    init?(_ h: HTTPHead) {
        if h.headers["transfer-encoding"]?.lowercased() == "chunked" { guard h.headers["content-length"] == nil else { return nil }; mode = .chunked }
        else if let l = h.headers["content-length"] { guard let n = Int64(l), n >= 0 else { return nil }; mode = .length(n); remaining = n; finished = n == 0 }
        else { mode = .length(0); finished = true }
    }
    mutating func feed(_ d: Data) -> Data {
        guard !finished, !failed else { return Data() }
        if case .length = mode { let t = d.prefix(Int(min(remaining, Int64(d.count)))); remaining -= Int64(t.count); finished = remaining == 0; return Data(t) }
        buffer.append(d); var out = Data()
        while !finished, !failed {
            if inChunk {
                let t = buffer.prefix(Int(min(remaining, Int64(buffer.count)))); out.append(t); buffer = Data(buffer.dropFirst(t.count)); remaining -= Int64(t.count)
                if remaining > 0 { break }
                guard buffer.count >= 2 else { break }
                guard buffer.prefix(2) == Data("\r\n".utf8) else { failed = true; break }
                buffer = Data(buffer.dropFirst(2)); inChunk = false
            } else {
                guard let r = buffer.range(of: Data("\r\n".utf8)) else { if buffer.count > 1024 { failed = true }; break }
                let line = String(decoding: buffer[..<r.lowerBound], as: UTF8.self); buffer = Data(buffer[r.upperBound...])
                if trailing { if line.isEmpty { finished = true }; continue }
                guard let n = Int64(line.split(separator: ";").first.map { String($0).trimmed } ?? "", radix: 16), n >= 0 else { failed = true; break }
                if n == 0 { trailing = true } else { remaining = n; inChunk = true }
            }
        }
        return out
    }
}

/// Who may send what. Confined to the server's queue; has no networking of its own.
final class LocalSendReceiver: @unchecked Sendable {
    struct Incoming { let file: LocalSend.File; let token: String; var done = false; var busy = false }
    struct Session { let id: String; let ip: String; let alias: String; var files: [String: Incoming]; var active: Date }
    enum Decision: Equatable { case status(Int), ask(LocalSend.Prepare) }
    private(set) var session: Session?
    private var asking = false, wrongPins: [String: Int] = [:]
    var pin = "", enabled = true
    static let idle: TimeInterval = 120

    func prepare(_ body: Data, pin given: String?, ip: String, now: Date = Date()) -> Decision {
        guard enabled else { return .status(403) }
        if let s = session, now.timeIntervalSince(s.active) > Self.idle { session = nil }
        guard let p = try? JSONDecoder().decode(LocalSend.Prepare.self, from: body), !p.files.isEmpty, p.files.count <= 5000, p.files.allSatisfy({ $0.value.size >= 0 }) else { return .status(400) }
        if !pin.isEmpty {
            if wrongPins[ip, default: 0] >= 3 { return .status(429) }
            guard let given, Self.equal(given, pin) else { if given?.isEmpty == false { wrongPins[ip, default: 0] += 1 }; return .status(401) }
            wrongPins[ip] = nil
        }
        guard session == nil, !asking else { return .status(409) }
        asking = true
        return .ask(p)
    }
    /// Answer of the person. Returns the tokens, or nil when refused.
    func answer(_ p: LocalSend.Prepare, accepted: Bool, ip: String, now: Date = Date()) -> LocalSend.Prepared? {
        asking = false
        guard accepted else { return nil }
        let f = p.files.mapValues { Incoming(file: $0, token: Self.random()) }
        let s = Session(id: Self.random(), ip: ip, alias: p.info.alias, files: f, active: now)
        session = s
        return .init(sessionId: s.id, files: f.mapValues(\.token))
    }
    func begin(session id: String?, file: String?, token: String?, ip: String, now: Date = Date()) -> Result<LocalSend.File, LSStatus> {
        guard let id, let file, let token else { return .failure(.init(400)) }
        guard let s = session else { return .failure(.init(403)) }
        guard Self.equal(s.id, id) else { return .failure(.init(409)) }
        guard s.ip == ip, let f = s.files[file], Self.equal(f.token, token), !f.done, !f.busy else { return .failure(.init(403)) }
        session?.files[file]?.busy = true; session?.active = now
        return .success(f.file)
    }
    func touch(_ now: Date = Date()) { session?.active = now }
    /// Returns true when this was the last file.
    @discardableResult func finish(_ file: String, ok: Bool) -> Bool {
        session?.files[file]?.busy = false
        if ok { session?.files[file]?.done = true }
        guard let s = session, s.files.values.allSatisfy(\.done) else { return false }
        session = nil; return true
    }
    func cancel(_ id: String?, ip: String) -> Bool { guard let s = session, s.id == id, s.ip == ip else { return false }; session = nil; return true }
    func reset() { session = nil; asking = false; wrongPins = [:] }
    static func random() -> String { (0..<24).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }
    private static func equal(_ a: String, _ b: String) -> Bool { let x = Array(a.utf8), y = Array(b.utf8); return x.count == y.count && zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0 }
}
struct LSStatus: Error, Equatable { let code: Int; init(_ c: Int) { code = c } }

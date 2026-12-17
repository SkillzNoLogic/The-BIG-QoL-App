import XCTest
import CryptoKit
import QoLCore
@testable import FlowKit

final class LocalSendTests: XCTestCase {
    private var dir: URL!, inbox: URL!
    override func setUp() { dir = tempDir(); inbox = dir.appendingPathComponent("inbox") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    private let me = LocalSend.Device(alias: "Test", version: "2.1", deviceModel: "Mac", deviceType: "desktop", fingerprint: "abc", port: 1, protocol: "http", download: false)

    func testFileNames() {
        let bad: [(String, String)] = [("../../etc/passwd", "passwd"), ("/etc/passwd", "passwd"), ("..\\..\\win.ini", "win.ini"), ("..", "file"), (".", "file"), ("", "file"), ("/", "file"), (".bashrc", "bashrc"), ("...hidden", "hidden"), ("a:b.txt", "a-b.txt"), ("a\u{0}b\n.txt", "ab.txt"), ("folder/ok.txt", "ok.txt"), ("evil\u{202E}txt.exe", "eviltxt.exe"), ("  x  ", "x"), (". .", "file"), ("名前.txt", "名前.txt")]
        for (a, b) in bad { XCTAssertEqual(LocalSend.safeFileName(a), b, a.debugDescription) }
        let long = LocalSend.safeFileName(String(repeating: "é", count: 300) + ".jpeg"); XCTAssertLessThanOrEqual(long.utf8.count, 200); XCTAssertTrue(long.hasSuffix(".jpeg")); XCTAssertLessThanOrEqual(LocalSend.safeFileName("a." + String(repeating: "b", count: 400)).utf8.count, 200)
    }
    func testHTTPHead() {
        func p(_ s: String) -> HTTPHead.Parse { HTTPHead.parse(Data(s.utf8)) }
        guard case .head(let h, let n) = p("POST /a/b?x=1%202&y= HTTP/1.1\r\nContent-Length: 5\r\nX-Y:  z \r\n\r\nhello") else { return XCTFail() }
        XCTAssertEqual(h.method, "POST"); XCTAssertEqual(h.path, "/a/b"); XCTAssertEqual(h.query, ["x": "1 2", "y": ""]); XCTAssertEqual(h.headers["x-y"], "z"); XCTAssertEqual(n, 62)
        XCTAssertEqual(p("GET / HT"), .incomplete); for b in ["GET /\r\n\r\n", "GET x HTTP/1.1\r\n\r\n", "GET / HTTP/2\r\n\r\n", "GET / HTTP/1.1\r\nbad\r\n\r\n", "GET / HTTP/1.1\r\nA B: c\r\n\r\n", "\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n"] { XCTAssertEqual(p(b), .invalid, b) }; XCTAssertEqual(p(String(repeating: "x", count: 40000)), .invalid)
    }
    func testBodies() {
        func head(_ h: [String: String]) -> HTTPHead { HTTPHead(method: "POST", path: "/", query: [:], headers: h) }
        var l = BodyDecoder(head(["content-length": "4"]))!; XCTAssertEqual(l.feed(Data("ab".utf8)), Data("ab".utf8)); XCTAssertFalse(l.finished); XCTAssertEqual(l.feed(Data("cdEXTRA".utf8)), Data("cd".utf8)); XCTAssertTrue(l.finished)
        let raw = Data("4;x=y\r\nWiki\r\n6\r\npedia \r\nB\r\nin \r\nchunks\r\n0\r\nT: v\r\n\r\n".utf8)
        for step in [1, 2, 3, 7, 100] { var c = BodyDecoder(head(["transfer-encoding": "chunked"]))!, o = Data(); for i in stride(from: 0, to: raw.count, by: step) { o += c.feed(raw[i..<min(i + step, raw.count)]) }; XCTAssertEqual(String(decoding: o, as: UTF8.self), "Wikipedia in \r\nchunks", "step \(step)"); XCTAssertTrue(c.finished); XCTAssertFalse(c.failed) }
        var b = BodyDecoder(head(["transfer-encoding": "chunked"]))!; _ = b.feed(Data("zz\r\n".utf8)); XCTAssertTrue(b.failed); b = BodyDecoder(head(["transfer-encoding": "chunked"]))!; _ = b.feed(Data("-5\r\n".utf8)); XCTAssertTrue(b.failed)
        XCTAssertNil(BodyDecoder(head(["content-length": "-1"]))); XCTAssertNil(BodyDecoder(head(["content-length": "x"]))); XCTAssertNil(BodyDecoder(head(["content-length": "1", "transfer-encoding": "chunked"]))); XCTAssertTrue(BodyDecoder(head([:]))!.finished)
    }
    func testReceiverRules() {
        let r = LocalSendReceiver(); r.pin = "1234"; let body = try! JSONEncoder().encode(LocalSend.Prepare(info: me, files: ["a": .init(id: "a", fileName: "a", size: 1)]))
        XCTAssertEqual(r.prepare(body, pin: nil, ip: "1"), .status(401)); for _ in 0..<3 { XCTAssertEqual(r.prepare(body, pin: "0", ip: "1"), .status(401)) }; XCTAssertEqual(r.prepare(body, pin: "1234", ip: "1"), .status(429), "guessing is stopped")
        guard case .ask(let p) = r.prepare(body, pin: "1234", ip: "2") else { return XCTFail() }; XCTAssertEqual(r.prepare(body, pin: "1234", ip: "3"), .status(409)); XCTAssertNil(r.answer(p, accepted: false, ip: "2"))
        guard case .ask(let q) = r.prepare(body, pin: "1234", ip: "2"), let s = r.answer(q, accepted: true, ip: "2") else { return XCTFail() }; let t = s.files["a"]!
        func b(_ i: String?, _ f: String?, _ t: String?, _ ip: String = "2") -> Int { if case .failure(let e) = r.begin(session: i, file: f, token: t, ip: ip) { return e.code }; return 200 }
        XCTAssertEqual(b(nil, "a", t), 400); XCTAssertEqual(b("x", "a", t), 409); XCTAssertEqual(b(s.sessionId, "b", t), 403); XCTAssertEqual(b(s.sessionId, "a", "bad"), 403); XCTAssertEqual(b(s.sessionId, "a", t, "9"), 403); XCTAssertEqual(b(s.sessionId, "a", t), 200); XCTAssertEqual(b(s.sessionId, "a", t), 403, "not twice at once")
        XCTAssertFalse(r.cancel(s.sessionId, ip: "9")); XCTAssertTrue(r.finish("a", ok: true)); XCTAssertNil(r.session); XCTAssertEqual(b(s.sessionId, "a", t), 403); r.enabled = false; XCTAssertEqual(r.prepare(body, pin: "1234", ip: "2"), .status(403)); r.enabled = true; XCTAssertEqual(r.prepare(Data("{}".utf8), pin: "1234", ip: "2"), .status(400))
    }

    private final class Seen: @unchecked Sendable { let l = NSLock(); var files: [URL] = [], errors: [String] = [], asked = 0, peers: [String] = [], ended: Bool?; func with(_ f: (Seen) -> Void) { l.withLock { f(self) } } }
    private func server(accept: Bool = true, _ seen: Seen) async throws -> (LocalSendServer, LocalSend.Peer) {
        let s = LocalSendServer(device: me, directory: inbox, events: .init(accept: { _, _ in seen.with { $0.asked += 1 }; return accept }, registered: { d, ip in seen.with { $0.peers.append("\(d.alias)@\(ip)") } }, received: { u in seen.with { $0.files.append(u) } }, failed: { m in seen.with { $0.errors.append(m) } }, ended: { ok in seen.with { $0.ended = ok } }))
        let port = try await s.start(port: 0, loopbackOnly: true); return (s, .init(device: .init(alias: "srv", port: Int(port), protocol: "http"), host: "127.0.0.1"))
    }
    func testLoopbackTransfer() async throws {
        let seen = Seen(), (s, peer) = try await server(seen); defer { s.stop() }
        let reply = try await LocalSendClient.register(me, at: peer); XCTAssertEqual(reply.alias, "Test"); XCTAssertEqual(seen.peers, ["Test@127.0.0.1"])
        var big = Data(count: 3_000_000); for i in stride(from: 0, to: big.count, by: 997) { big[i] = UInt8(i & 255) }; let a = dir.appendingPathComponent("big.bin"), e = dir.appendingPathComponent("empty.txt"); try big.write(to: a); try Data().write(to: e)
        var f = [LocalSend.describe(a, id: "1")!, LocalSend.describe(e, id: "2")!]; f[0].sha256 = SHA256.hash(data: big).map { String(format: "%02x", $0) }.joined(); f[1].fileName = "../../../escape.txt"
        let p = try await LocalSendClient.prepare(me, f, to: peer, pin: nil)!; XCTAssertEqual(p.files.count, 2); try await LocalSendClient.upload(a, f[0], p, to: peer) { _ in }; try await LocalSendClient.upload(e, f[1], p, to: peer) { _ in }
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent("big.bin")), big); XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: inbox.path)), ["big.bin", "escape.txt"]); XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["big.bin", "empty.txt", "inbox"]); XCTAssertEqual(seen.ended, true)
        XCTAssertNotNil(try inbox.appendingPathComponent("big.bin").resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties, "received files are quarantined")
        // The same name again must not overwrite.
        let q = try await LocalSendClient.prepare(me, [f[0]], to: peer, pin: nil)!; try await LocalSendClient.upload(a, f[0], q, to: peer) { _ in }; XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path + "/big 2.bin"))
    }
    func testRefusals() async throws {
        let seen = Seen(), (s, peer) = try await server(accept: false, seen); defer { s.stop() }; let a = dir.appendingPathComponent("a.txt"); try Data("hello".utf8).write(to: a); var f = LocalSend.describe(a, id: "1")!
        do { _ = try await LocalSendClient.prepare(me, [f], to: peer, pin: nil); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("declined")) }
        let (t, p2) = try await server(Seen()); defer { t.stop() }; t.receiver.pin = "9"; do { _ = try await LocalSendClient.prepare(me, [f], to: p2, pin: nil); XCTFail() } catch is LocalSendClient.PinNeeded {}
        let w = Seen(), (u, p3) = try await server(w); defer { u.stop() }
        f.sha256 = String(repeating: "0", count: 64); var p = try await LocalSendClient.prepare(me, [f], to: p3, pin: nil)!; do { try await LocalSendClient.upload(a, f, p, to: p3) { _ in }; XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("422")) }; await LocalSendClient.cancel(p.sessionId, at: p3); XCTAssertEqual(w.ended, false)
        f.sha256 = nil; f.size = 2; p = try await LocalSendClient.prepare(me, [f], to: p3, pin: nil)!; do { try await LocalSendClient.upload(a, f, p, to: p3) { _ in }; XCTFail("more bytes than announced") } catch {}
        var forged = p; forged.files["1"] = "bad"; do { try await LocalSendClient.upload(a, f, forged, to: p3) { _ in }; XCTFail() } catch {}
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? [], [], "nothing is left behind"); XCTAssertEqual(w.files, [])
    }
    func testDiscoveryAndTrust() throws {
        let d = LocalSendDiscovery(port: 0, loopbackOnly: true), e = expectation(description: "heard"); d.heard = { x, ip in if x.alias == "Phone", ip == "127.0.0.1", x.announce == true { e.fulfill() } }; try d.start(); defer { d.stop() }
        let s = socket(AF_INET, SOCK_DGRAM, 0); defer { close(s) }; var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = d.boundPort.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        for m in ["garbage", #"{"alias":"Phone","version":"2.1","deviceModel":null,"fingerprint":"f","port":53317,"protocol":"https","download":false,"announce":true,"new":1}"#] { let b = Array(m.utf8); _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(s, b, b.count, 0, $0, 16) } } }
        wait(for: [e], timeout: 3); let cert = Data("cert".utf8), h = SHA256.hash(data: cert).map { String(format: "%02X", $0) }.joined(); XCTAssertTrue(LocalSendTrust.matches(cert, h)); XCTAssertFalse(LocalSendTrust.matches(cert, "")); XCTAssertFalse(LocalSendTrust.matches(Data("x".utf8), h))
        XCTAssertEqual(LocalSend.Peer(device: .init(alias: "a", port: 5, protocol: "https"), host: "fe80::1").url("/info")?.absoluteString, "https://[fe80::1]:5/api/localsend/v2/info")
    }
}

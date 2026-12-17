import XCTest
import QoLCore
@testable import NotchKit

@MainActor final class ShelfAndTerminalTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws { dir = FileManager.default.temporaryDirectory.appendingPathComponent("notchkit-\(UUID())").resolvingSymlinksInPath(); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    func file(_ n: String, _ s: String = "x") throws -> URL { let u = dir.appendingPathComponent(n); try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try s.write(to: u, atomically: true, encoding: .utf8); return u }

    func testShelfFollowsMovesAndForgetsDeleted() throws {
        let s = ShelfStore(folder: dir.appendingPathComponent("shelf")), a = try file("a.txt"), b = try file("b.txt")
        XCTAssertEqual(s.add([a, b, a]), 2); try FileManager.default.moveItem(at: a, to: dir.appendingPathComponent("renamed.txt")); try FileManager.default.removeItem(at: b)
        let again = ShelfStore(folder: dir.appendingPathComponent("shelf")); XCTAssertEqual(again.items.map(\.name), ["renamed.txt"]); XCTAssertEqual(again.urls[again.items[0].id]?.lastPathComponent, "renamed.txt")
        again.remove([again.items[0].id]); XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("renamed.txt").path), "removing from the shelf never touches the user's file"); XCTAssertTrue(ShelfStore(folder: dir.appendingPathComponent("shelf")).items.isEmpty)
    }
    func testShelfTakesTextLinksAndImages() throws {
        let s = ShelfStore(folder: dir.appendingPathComponent("shelf")), pb = NSPasteboard.withUniqueName(); defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("Hello: world/x\nsecond", forType: .string); XCTAssertTrue(s.accept(pb)); XCTAssertEqual(s.items.last?.name, "Hello- world-x.txt"); XCTAssertTrue(s.items.last?.owned ?? false)
        pb.clearContents(); pb.setString("https://example.com/p", forType: .string); XCTAssertTrue(s.accept(pb)); XCTAssertEqual(s.items.last?.name, "example.com.webloc")
        pb.clearContents(); pb.setData(RenderShellTests.cover(), forType: .png); XCTAssertTrue(s.accept(pb)); XCTAssertEqual(s.items.last?.name, "Image.png")
        let f = try file("f.txt"); pb.clearContents(); pb.writeObjects([f as NSURL]); XCTAssertTrue(s.accept(pb)); XCTAssertFalse(s.items.last?.owned ?? true); pb.clearContents(); XCTAssertFalse(s.accept(pb))
    }
    func testZip() async throws {
        let s = ShelfStore(folder: dir.appendingPathComponent("shelf")), a = try file("one/-odd name.txt", "A"), b = try file("two/@b.txt", "B"), z = try await s.zip([a, b])
        XCTAssertEqual(z.lastPathComponent, "Archive.zip"); let r = await Shell.run("/usr/bin/unzip", ["-p", z.path]); XCTAssertEqual(r.stdout, "AB", r.stderr)
        XCTAssertThrowsError(try ShelfStore.zipArguments([a, dir.appendingPathComponent("x/-Odd name.txt")], to: z)); XCTAssertThrowsError(try ShelfStore.zipArguments([], to: z))
    }
    func testShake() {
        var d = ShakeDetector(), hit = false; for i in 0..<60 { let x = CGFloat(abs((i % 12) - 6) * 12); if d.move(x: x, at: Double(i) * 0.012) { hit = true } }; XCTAssertTrue(hit)
        var s = ShakeDetector(); XCTAssertFalse((0..<200).contains { s.move(x: CGFloat($0 * 5), at: Double($0) * 0.01) }, "straight drag"); var j = ShakeDetector(); XCTAssertFalse((0..<200).contains { j.move(x: CGFloat($0 % 2 * 4), at: Double($0) * 0.01) }, "tremble"); var slow = ShakeDetector(); XCTAssertFalse((0..<60).contains { slow.move(x: CGFloat(abs(($0 % 12) - 6) * 12), at: Double($0) * 0.1) })
    }

    // MARK: Terminal
    func buf(_ s: String) -> TerminalBuffer { var b = TerminalBuffer(); b.feed(Data(s.utf8)); return b }
    func testANSI() {
        var b = buf("a\r\n\u{1B}[1;31mred\u{1B}[0m ok"); XCTAssertEqual(b.text(1), "red ok"); XCTAssertEqual(b.lines[1][0].style.color, 1); XCTAssertTrue(b.lines[1][0].style.bold); XCTAssertNil(b.lines[1][4].style.color)
        XCTAssertEqual(buf("10%\r100%").text(0), "100%"); XCTAssertEqual(buf("abc\r\u{1B}[Kx").text(0), "x"); XCTAssertEqual(buf("ab\u{8}c").text(0), "ac"); XCTAssertEqual(buf("a\tb").text(0), "a       b"); XCTAssertEqual(buf("x\ny\u{1B}[2J").lines.count, 1)
        b = buf("\u{1B}[38;5;196mA\u{1B}[38;2;1;2;3mB\u{1B}[48;5;3mC"); XCTAssertEqual(b.lines[0][0].style.color, 196); XCTAssertEqual(b.lines[0][1].style.rgb, 0x010203); XCTAssertEqual(b.lines[0][2].style.rgb, 0x010203)
        XCTAssertEqual(buf("\u{1B}]0;title\u{7}x").title, "title"); XCTAssertEqual(buf("\u{1B}]0;t\u{1B}\\x").text(0), "x"); XCTAssertEqual(buf("one\ntwo\u{1B}[1A\rX").text(0), "Xne"); XCTAssertEqual(buf("\u{1B}[?25l\u{1B}[999A\u{1B}[99Cx").text(0).count, 100); XCTAssertEqual(buf("\u{1B}[").lines.count, 1)
    }
    func testSplitUTF8AndLimit() {
        var b = TerminalBuffer(); for x in Data("é🙂👨‍👩‍👧".utf8) { b.feed(Data([x])) }; XCTAssertEqual(b.text(0), "é🙂👨‍👩‍👧"); b = TerminalBuffer(); b.feed(Data([0xFF, 0xC3])); b.feed(Data([0x28])); XCTAssertTrue(b.text(0).hasSuffix("("))
        b = TerminalBuffer(); b.limit = 10; b.feed(Data((0..<50).map { "\($0)\n" }.joined().utf8)); XCTAssertEqual(b.lines.count, 10); XCTAssertEqual(b.text(8), "49")
    }
    func testPalette() { XCTAssertEqual(TerminalBuffer.rgb(16), 0); XCTAssertEqual(TerminalBuffer.rgb(231), 0xFFFFFF); XCTAssertEqual(TerminalBuffer.rgb(255), 0xEEEEEE); XCTAssertEqual(TerminalBuffer.rgb(196), 0xFF0000) }

    final class Sink: @unchecked Sendable { var b = TerminalBuffer(); var status: Int32?; let q = DispatchQueue(label: "sink"); var text: String { q.sync { (0..<b.lines.count).map(b.text).joined(separator: "\n") } } }
    func wait(_ s: String, _ t: Double = 8, until f: () -> Bool) { let e = Date().addingTimeInterval(t); while !f(), Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }; XCTAssertTrue(f(), s) }

    /// The real thing: zsh on a real pseudo terminal, in a temporary folder.
    func testRealShell() throws {
        let zdot = dir.appendingPathComponent("z"); try NotchTerminalFeature.startupFiles(in: zdot, loadRC: false)
        // Our own files only: do not run the owner's profile in a test.
        for f in [".zshenv", ".zprofile"] { try "".write(to: zdot.appendingPathComponent(f), atomically: true, encoding: .utf8) }
        let s = Sink(), p = try PTYProcess(path: "/bin/zsh", args: ["-l", "-i"], env: NotchTerminalFeature.environment(zdot), cwd: dir.path, output: { d in s.q.sync { s.b.feed(d) } }, ended: { c in s.q.sync { s.status = c } })
        wait("prompt") { s.text.contains("❯") }
        p.write(Data("echo $((6*7))-$(tput cols); [[ -t 0 ]] && echo is-a-tty\n".utf8)); wait("output: \(s.text)") { s.text.contains("42-90") && s.text.contains("\nis-a-tty") }
        p.write(Data("printf '\\033[32mgreen\\033[0m\\n'\n".utf8)); wait("colour") { s.q.sync { s.b.lines.contains { $0.count == 5 && $0[0].char == "g" && $0[0].style.color == 2 } } }
        p.write(Data("sleep 60; echo after-$?\n".utf8)); RunLoop.main.run(until: Date().addingTimeInterval(0.4)); p.write(Data([3])); p.write(Data("echo st-$?\n".utf8)); wait("Control-C interrupts: \(s.text)") { s.text.contains("st-130") || s.text.contains("after-130") }
        p.write(Data("exit 7\n".utf8)); wait("exit") { s.q.sync { s.status } == 7 }; XCTAssertEqual(kill(p.pid, 0), -1, "reaped")
    }
    func testTerminateKillsChildren() throws {
        let s = Sink(); var p: PTYProcess? = try PTYProcess(path: "/bin/sh", args: ["-c", "trap '' HUP; echo ready; while :; do sleep 0.1; done"], env: ["PATH": "/bin:/usr/bin"], cwd: dir.path, output: { d in s.q.sync { s.b.feed(d) } }, ended: { c in s.q.sync { s.status = c } })
        wait("ready") { s.text.contains("ready") }; let pid = p!.pid; p!.terminate(); p = nil; wait("killed even when it ignores the hang-up") { s.q.sync { s.status } != nil }; XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertThrowsError(try PTYProcess(path: "/nope", args: [], env: [:], cwd: "/", output: { _ in }, ended: { _ in }))
    }
}

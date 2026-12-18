import XCTest
import AppKit
@testable import QoLCore

@MainActor final class CoreTests: XCTestCase {
    final class F: Feature {
        @Setting("t.speed") var speed = 2.0
        var starts = 0, stops = 0, shouldThrow = false
        init(_ id: String = "t") { super.init(FeatureInfo(id: id, title: "T", summary: "", icon: "x", category: .system)) }
        override func start() throws { starts += 1; if shouldThrow { throw FeatureError("nope") } }
        override func stop() { stops += 1 }
        override var commands: [QoLCommand] {
            [QoLCommand(id: "t.boom", title: "Boom", icon: "x", isDestructive: true) {}, QoLCommand(id: "t.ok", title: "OK", icon: "x") {}]
        }
    }
    func testLifecycle() {
        let r = FeatureRegistry(), f = F(); r.register([f])
        XCTAssertFalse(r.run(command: "t.ok"))
        r.setEnabled(f, true); XCTAssertEqual(f.state, .running); XCTAssertTrue(r.isEnabled(f))
        r.activate(f); XCTAssertEqual(f.starts, 1, "activate is idempotent")
        XCTAssertTrue(r.run(command: "t.ok", fromAutomation: true))
        XCTAssertFalse(r.run(command: "t.boom", fromAutomation: true), "automation must not run destructive commands")
        r.setEnabled(f, false); XCTAssertEqual(f.state, .off); XCTAssertEqual(f.stops, 1)
    }
    func testFailedStartCleansUp() {
        let r = FeatureRegistry(), f = F("t2"); f.shouldThrow = true; r.register([f]); r.activate(f)
        XCTAssertEqual(f.state, .failed("nope")); XCTAssertEqual(f.stops, 1)
    }
    func testSettingPersists() { let f = F("t3"); f.speed = 5; XCTAssertEqual(F("t4").speed, 5) }
    func testProtectedPaths() {
        let h = NSHomeDirectory()
        for p in ["/", "/System/Library/x", "/Applications", h, h + "/Documents", h + "/Library", h + "/Library/Caches", h + "/.ssh/id", h + "/Library/Keychains/a",
                  h + "/Documents/../Documents", "/usr/bin/ls", h + "/Library/Caches/.."] {
            XCTAssertNotNil(SafeFiles.refusal(for: URL(fileURLWithPath: p)), p)
        }
        XCTAssertNil(SafeFiles.refusal(for: URL(fileURLWithPath: h + "/Library/Caches/com.example")))
        XCTAssertNil(SafeFiles.refusal(for: URL(fileURLWithPath: "/Applications/Foo.app")))
    }
    func testQuoting() async {
        let nasty = "a'b\"c $(touch /tmp/pwn) \\ `x`"
        let r = await Shell.run("/bin/sh", ["-c", "printf %s " + Shell.quote(nasty)])
        XCTAssertEqual(r.stdout, nasty)
        XCTAssertEqual(Shell.appleScriptQuote("a\"\\"), "\"a\\\"\\\\\"")
    }
    func testShellTimeoutAndBigOutput() async {
        let t = Date(); let r = await Shell.run("/bin/sleep", ["10"], timeout: 0.3)
        XCTAssertFalse(r.ok); XCTAssertLessThan(Date().timeIntervalSince(t), 3)
        let big = await Shell.run("/usr/bin/seq", ["1", "50000"]); XCTAssertTrue(big.stdout.hasSuffix("50000\n"))
    }
    func testShellBigInputDoesNotDeadlock() async {
        let big = String(repeating: "0123456789abcdef\n", count: 64 * 1024) // 1 MiB, far over a pipe buffer
        let r = await Shell.run("/bin/cat", input: big, timeout: 20)
        XCTAssertTrue(r.ok); XCTAssertEqual(r.stdout.count, big.count)
    }
    func testShellInputToChildThatDoesNotReadIsSafe() async {
        // Without SIGPIPE protection this kills the whole process.
        let r = await Shell.run("/usr/bin/true", input: String(repeating: "x", count: 1 << 20), timeout: 20)
        XCTAssertTrue(r.ok)
    }
    func testShellTimeoutKillsChildIgnoringTerm() async {
        let t = Date()
        let r = await Shell.run("/bin/sh", ["-c", "trap '' TERM; exec /bin/sleep 30"], timeout: 0.3)
        XCTAssertFalse(r.ok); XCTAssertLessThan(Date().timeIntervalSince(t), 10)
    }
    func testEventHub() throws {
        var seen = [String]()
        let a = try EventHub.shared.add([.keyDown], priority: 1) { _, _ in seen.append("a"); return .consume }
        let b = try EventHub.shared.add([.keyDown], priority: 9) { _, _ in seen.append("b"); return .pass }
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        XCTAssertFalse(EventHub.shared.dispatch(.keyDown, e)); XCTAssertEqual(seen, ["b", "a"])
        e.setIntegerValueField(.eventSourceUserData, value: EventHub.syntheticTag)
        XCTAssertTrue(EventHub.shared.dispatch(.keyDown, e)); XCTAssertEqual(seen.count, 2)
        EventHub.shared.remove(a); EventHub.shared.remove(b)
    }
    func testHotkeyDisplay() { XCTAssertEqual(Hotkey(49, [.command, .shift]).display, "⇧⌘Space") }
}

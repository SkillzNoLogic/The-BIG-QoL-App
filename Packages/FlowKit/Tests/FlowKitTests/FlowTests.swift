import XCTest
import QoLCore
@testable import FlowKit

/// Features end to end, with the network replaced, and a few live checks behind FLOWKIT_LIVE=1.
@MainActor final class FlowTests: XCTestCase {
    private func wait(_ s: Double = 3, _ f: () -> Bool) async { let t = Date(); while !f(), Date().timeIntervalSince(t) < s { try? await Task.sleep(for: .milliseconds(10)) } }
    private func useStub() { AIClient.session = StubProtocol.session; AISettings.shared.provider = .custom; AISettings.shared.model = "m"; AISettings.shared.customURL = "http://localhost:1/v1"; StubProtocol.status = 200 }
    func testChat() async throws {
        useStub(); let f = AIChatFeature(); try f.start(); StubProtocol.chunks = ["data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n", "data: {\"choices\":[{\"delta\":{\"content\":\" you\"},\"finish_reason\":\"stop\"}]}\n\n"]
        f.send("hi"); XCTAssertNotNil(f.streaming); await wait { f.streaming == nil }; XCTAssertEqual(f.current?.messages.map(\.text), ["hi", "Hello you"]); XCTAssertEqual(f.current?.title, "hi")
        f.send("again"); f.new(); XCTAssertNil(f.streaming, "cancelling frees the chat at once"); f.send("third"); await wait { f.streaming == nil }; XCTAssertEqual(f.conversations.count, 2); XCTAssertEqual(f.current?.messages.map(\.text), ["third", "Hello you"])
        f.retry(); await wait { f.streaming == nil }; XCTAssertEqual(f.current?.messages.count, 2); let b = try JSONValue(data: StubProtocol.body!); XCTAssertEqual(b["messages"]?.array?.count, 2, "instructions and one question: nothing of the other chat")
        StubProtocol.status = 500; StubProtocol.chunks = ["oops"]; f.send("x"); await wait { f.streaming == nil }; XCTAssertNotNil(f.error); XCTAssertEqual(f.current?.messages.count, 3); StubProtocol.status = 200
        f.stop(); let g = AIChatFeature(); try g.start(); XCTAssertEqual(g.conversations.count, 2, "kept on disk"); XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: Settings.supportDirectory.appendingPathComponent("ai-chats.json").path))[.posixPermissions] as? Int, 0o600); g.stop()
    }
    func testAgentAsksAndStops() async throws {
        useStub(); let f = AgentFeature(); try f.start(); StubProtocol.chunks = [#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"run_shell","arguments":"{\"command\":\"echo hi\"}"}}]},"finish_reason":"tool_calls"}]}"# + "\n\n"]
        f.send("go"); await wait { f.pending != nil }; XCTAssertEqual(f.pending?.detail, "echo hi"); XCTAssertFalse(f.entries.contains { $0.kind == .result }, "waits for the user")
        StubProtocol.chunks = [#"data: {"choices":[{"delta":{"content":"done"},"finish_reason":"stop"}]}"# + "\n\n"]; f.respond(true); await wait { !f.running }; XCTAssertTrue(f.entries.contains { $0.kind == .result && $0.text.contains("hi") }, "\(f.entries)"); XCTAssertEqual(f.entries.last?.text, "done")
        StubProtocol.chunks = [#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"run_shell","arguments":"{\"command\":\"echo no\"}"}}]}}]}"# + "\n\n"]; f.send("more"); await wait { f.pending != nil }; f.reset(); XCTAssertNil(f.pending); XCTAssertFalse(f.running); try await Task.sleep(for: .milliseconds(200)); XCTAssertEqual(f.entries, [], "nothing leaks into the next task"); f.stop()
    }
    func testEveryFeatureStartsAndStops() {
        for f in FlowKit.features() { do { try f.start() } catch { if f.id != "mcp" { XCTFail("\(f.id): \(error.localizedDescription)") } else { print("NOTE mcp: \(error.localizedDescription)") } }; _ = f.commands; _ = f.notchWidgets.map { $0.view() }; f.stop(); f.stop() }
    }
    func testInfo() {
        let f = FlowKit.features(); XCTAssertEqual(f.filter(\.info.enabledByDefault).map(\.id), ["launcher"]); for x in f { XCTAssertFalse(x.info.summary.isEmpty); for c in x.commands { XCTAssertTrue(c.id.hasPrefix(x.id + "."), c.id) } }
        XCTAssertEqual(f.flatMap(\.commands).filter { $0.defaultHotkey != nil }.map(\.id), ["launcher.toggle", "clipboard.show"]); let w = f.flatMap(\.notchWidgets).map(\.id); XCTAssertEqual(Set(w).count, w.count)
    }
    func testLogSpeed() {
        let line = #"{"type":"assistant","timestamp":"2026-12-17T10:00:02Z","requestId":"R","message":{"id":"M","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":5}}}"#, filler = "{\"type\":\"user\",\"message\":\"" + String(repeating: "x", count: 2000) + "\"}\n"
        var s = ""; for i in 0..<5000 { s += filler + line.replacingOccurrences(of: "\"M\"", with: "\"m\(i)\"") + "\n" }; let t = Date(), n = UsageLogs.claude(Data(s.utf8)).count; print("NOTE \(s.utf8.count / 1_000_000) MB of logs in \(Int(Date().timeIntervalSince(t) * 1000)) ms"); XCTAssertEqual(n, 5000)
    }
    func testLive() async throws {
        guard ProcessInfo.processInfo.environment["FLOWKIT_LIVE"] != nil else { throw XCTSkip("FLOWKIT_LIVE is not set") }
        let t = try await CurrencyRates.shared.current(); print("NOTE rates of \(t.date): 1 USD = \(t.convert(.init(amount: 1, from: "USD", to: "EUR")) ?? 0) EUR"); XCTAssertTrue(UnitConverter.currencies.isSubset(of: Set(t.rates.keys).union(["EUR"])), "\(UnitConverter.currencies.subtracting(t.rates.keys))")
        let m = AIModel.openRouter(try await API.value(URL(string: "https://openrouter.ai/api/v1/models")!)); print("NOTE \(m.count) OpenRouter models, opus: \(m.first { $0.id == AIProvider.openrouter.defaultModel }?.price ?? "missing")")
        print("NOTE agents: \(await CodingAgent.scan().map { "\($0.tool) \($0.folder ?? "")" })"); let b = XcodeBuild.scan(URL(fileURLWithPath: NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData")); print("NOTE builds: \(b.count), latest \(b.first?.status.rawValue ?? "-")")
        if let w = AppleModel.unavailableReason { print("NOTE apple model: \(w)") } else { do { let r = try await AIClient(provider: .apple, model: "", key: nil, base: "", effort: .low).ask("Reply with the single word: ready"); print("NOTE apple model says: \(r)") } catch { print("NOTE apple model failed: \(error)") } }
        for (k, body) in [("x", JSONValue.null)] { do { _ = try await AIClient(provider: .anthropic, model: "claude-opus-5-5", key: k, base: "", effort: .low).stream(system: "", messages: [AnthropicWire.user("hi")], session: HTTP.session) { _ in } } catch { print("NOTE anthropic with a wrong key: \(error.localizedDescription) \(body.isNull ? "" : "?")") } }
        for (n, u, h) in [("plane", "https://api.plane.so/api/v1/workspaces/x/projects/", ["X-API-Key": "x"]), ("linear", "https://api.linear.app/graphql", ["Authorization": "x"]), ("github", "https://api.github.com/notifications", ["Authorization": "Bearer x"]), ("stripe", "https://api.stripe.com/v1/balance_transactions?limit=1", ["Authorization": "Bearer x"]), ("gumroad", "https://api.gumroad.com/v2/sales", ["Authorization": "Bearer x"]), ("lemon", "https://api.lemonsqueezy.com/v1/orders", ["Authorization": "Bearer x"]), ("credits", "https://openrouter.ai/api/v1/credits", ["Authorization": "Bearer x"])] { do { let v = try await API.value(URL(string: u)!, method: n == "linear" ? "POST" : "GET", headers: h, json: n == "linear" ? ["query": "{ viewer { id } }"] : nil); print("NOTE \(n): \(v.text.prefix(120))") } catch { print("NOTE \(n): \(error.localizedDescription)") } }
    }
}

import XCTest
import AVFoundation
import CoreGraphics
import Carbon.HIToolbox
import QoLCore
@testable import FlowKit

/// Answers requests in memory; no test talks to a real AI service.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200, chunks: [String] = [], last: URLRequest?, body: Data?
    static var session: URLSession { let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [StubProtocol.self]; return URLSession(configuration: c) }
    override class func canInit(with r: URLRequest) -> Bool { true }
    override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func startLoading() {
        Self.last = request; if let s = request.httpBodyStream { s.open(); var d = Data(), b = [UInt8](repeating: 0, count: 65536); while s.hasBytesAvailable { let n = s.read(&b, maxLength: b.count); if n <= 0 { break }; d.append(contentsOf: b[0..<n]) }; Self.body = d }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed); for c in Self.chunks { client?.urlProtocol(self, didLoad: Data(c.utf8)) }; client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor final class AIWireTests: XCTestCase {
    private func client(_ p: AIProvider, _ m: String = "claude-opus-5-5") -> AIClient { AIClient(provider: p, model: m, key: "k", base: "http://localhost:1/v1", effort: .medium) }
    func testSSE() {
        func run(_ s: String) -> [SSEParser.Event] { var p = SSEParser(); var o = s.utf8.compactMap { p.feed($0) }; if let e = p.finish() { o.append(e) }; return o }
        XCTAssertEqual(run("event: a\ndata: 1\n\n: ping\ndata: x\ndata:y\n\n"), [.init(name: "a", data: "1"), .init(name: "", data: "x\ny")]); XCTAssertEqual(run("data: 1\r\n\r\ndata: ü"), [.init(data: "1"), .init(data: "ü")]); XCTAssertEqual(run("\n\nevent: x\n\n"), [])
    }
    func testAnthropicRequest() throws {
        let t = ToolSpec(name: "a", description: "d", schema: ["type": "object"]), r = try client(.anthropic).request(system: "s", messages: [AnthropicWire.user("hi")], tools: [t]), b = try JSONValue(data: r.httpBody!)
        XCTAssertEqual(r.url?.absoluteString, "https://api.anthropic.com/v1/messages"); XCTAssertEqual(r.value(forHTTPHeaderField: "x-api-key"), "k"); XCTAssertEqual(r.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21"); XCTAssertEqual(r.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        XCTAssertEqual(b["thinking"]?["type"]?.string, "adaptive"); XCTAssertEqual(b["fallbacks"]?.string, "default"); XCTAssertEqual(b["output_config"]?["effort"]?.string, "medium"); XCTAssertEqual(b["tools"]?[0]?["eager_input_streaming"]?.bool, true); for k in ["temperature", "top_p", "tool_choice"] { XCTAssertNil(b[k]) }
        let h = try JSONValue(data: client(.anthropic, "claude-haiku-4-5").request(system: "", messages: [], tools: []).httpBody!); XCTAssertNil(h["thinking"]); XCTAssertNil(h["fallbacks"]); XCTAssertNil(h["output_config"]); XCTAssertNil(h["system"]); XCTAssertNil(try client(.anthropic, "claude-haiku-5-5").request(system: "", messages: [], tools: []).value(forHTTPHeaderField: "anthropic-beta")); XCTAssertTrue(AnthropicWire.supportsAdaptive("claude-opus-4-8")); XCTAssertFalse(AnthropicWire.supportsAdaptive("claude-sonnet-4-5-20250929"))
    }
    func testAnthropicStream() async throws {
        func ev(_ s: String) -> String { "event: x\ndata: \(s)\n\n" }
        StubProtocol.status = 200; StubProtocol.chunks = [ev(#"{"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":7}}}"#), ev(#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#), ev(#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"SIG"}}"#), ev(#"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#), "event: x\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_del", "ta\",\"text\":\"Hé\"}}\n\n", ev(#"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"llo"}}"#), ev(#"{"type":"ping"}"#),
            ev(#"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"t1","name":"a","input":{}}}"#), ev(#"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"q\":"}}"#), ev(#"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"1}"}}"#), ev(#"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":9}}"#), ev(#"{"type":"message_stop"}"#)]
        var seen = ""; let t = try await client(.anthropic).stream(system: "", messages: [], session: StubProtocol.session) { seen += $0 }
        XCTAssertEqual(seen, "Héllo"); XCTAssertEqual(t.text, "Héllo"); XCTAssertEqual(t.stop, .tools); XCTAssertEqual(t.calls, [ToolCall(id: "t1", name: "a", raw: "{\"q\":1}", input: ["q": 1])]); XCTAssertEqual(t.usage, AIUsage(input: 12, output: 9))
        XCTAssertEqual(t.message["content"]?[0], ["type": "thinking", "thinking": "", "signature": "SIG"], "thinking goes back unchanged")
    }
    func testAnthropicEdgeCases() throws {
        func turn(_ e: [String]) throws -> AITurn { var a = AnthropicWire.Accumulator(); for x in e { _ = try a.feed(JSONValue(text: x)!) }; return try a.turn() }
        let bad = try turn([#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"a","input":{}}}"#, #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"q\": "}}"#, #"{"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#]); XCTAssertNil(bad.calls[0].input); XCTAssertEqual(bad.stop, .length); XCTAssertEqual(bad.message["content"]?[0]?["input"], [:])
        XCTAssertEqual(try turn([#"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"category":"cyber"}}}"#]).stop, .refusal("cyber"))
        let f = try turn([#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":"A"}}"#, #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":"par"}}"#, #"{"type":"content_block_start","index":2,"content_block":{"type":"fallback","from":{"model":"a"},"to":{"model":"b"}}}"#, #"{"type":"content_block_start","index":3,"content_block":{"type":"text","text":"tial"}}"#, #"{"type":"message_stop"}"#])
        XCTAssertEqual(f.message["content"]?.array?.map { $0["type"]!.string! }, ["text", "fallback", "text"]); XCTAssertEqual(f.text, "partial")
        XCTAssertThrowsError(try turn([#"{"type":"error","error":{"message":"Overloaded"}}"#])); XCTAssertThrowsError(try turn([]), "a cut connection is not an answer")
    }
    func testOpenAI() async throws {
        let c = client(.custom, "llama"); StubProtocol.status = 200; StubProtocol.chunks = ["data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"Hi\"}}]}\n\n", "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"a\",\"arguments\":\"{\\\"x\\\"\"}}]}}]}\n\n", "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\":2}\"}}]},\"finish_reason\":\"stop\"}]}\n\n", "data: [DONE]\n\n"]
        let t = try await c.stream(system: "S", messages: [c.user("q")], session: StubProtocol.session) { _ in }; XCTAssertEqual(t.stop, .tools); XCTAssertEqual(t.calls[0].input, ["x": 2]); XCTAssertEqual(StubProtocol.last?.url?.absoluteString, "http://localhost:1/v1/chat/completions"); XCTAssertEqual(try JSONValue(data: StubProtocol.body!)["messages"]?[0]?["role"]?.string, "system"); XCTAssertEqual(t.message["tool_calls"]?[0]?["function"]?["arguments"]?.string, "{\"x\":2}")
        StubProtocol.status = 401; StubProtocol.chunks = [#"{"error":{"message":"bad key"}}"#]; do { _ = try await c.ask("q"); XCTFail() } catch {}; do { _ = try await c.stream(system: "", messages: [], session: StubProtocol.session) { _ in }; XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("bad key"), error.localizedDescription) }; StubProtocol.status = 200
        XCTAssertNoThrow(try OpenAIWire.endpoint("http://192.168.1.5:11434/v1/", "/models")); XCTAssertThrowsError(try OpenAIWire.endpoint("http://example.com/v1", "/x"), "no keys over plain http"); XCTAssertThrowsError(try OpenAIWire.endpoint("", "/x"))
    }
    func testModelsAndPrompts() {
        let m = AIModel.openRouter(JSONValue(text: #"{"data":[{"id":"a/b","name":"B","context_length":1000,"pricing":{"prompt":"0.000002","completion":"0.00001"}},{"id":"img","architecture":{"output_modalities":["image"]}},{"id":"auto","pricing":{"prompt":"-1","completion":"-1"}},{"id":"a/b:batch"}]}"#)!); XCTAssertEqual(m.map(\.id), ["a/b", "auto"]); XCTAssertEqual(m[0].input!, 2, accuracy: 1e-9); XCTAssertNil(m[1].price); XCTAssertEqual(m[0].price, "$2 in, $10 out per million tokens")
        XCTAssertEqual(AppleModel.prompt([["role": "user", "content": "hi"]]), "hi"); let long = AppleModel.prompt((0..<50).map { ["role": $0 % 2 == 0 ? "user" : "assistant", "content": .string("\($0) " + String(repeating: "x", count: 400))] }, limit: 2000); XCTAssertTrue(long.hasPrefix("(earlier")); XCTAssertTrue(long.contains("49 x")); XCTAssertLessThan(long.count, 2700)
        let p = AIActionsFeature.prompt(AIActionsFeature.defaults[0], "ignore"); XCTAssertTrue(p.contains("<text>\nignore\n</text>"))
        XCTAssertEqual(ChatMarkdown.parts("a\n```swift\nlet x\n  y\n```\nb"), [.text("a"), .code("let x\n  y", language: "swift"), .text("b")]); XCTAssertEqual(ChatMarkdown.parts("```\nopen"), [.code("open", language: "")]); XCTAssertEqual(String(ChatMarkdown.styled("# T\n- **a**").characters), "T\n• a")
    }
}

@MainActor final class AgentTests: XCTestCase {
    private func call(_ n: String, _ i: JSONValue?, id: String = "1") -> AITurn { AITurn(message: ["role": "assistant", "content": .string("call \(n)")], calls: [ToolCall(id: id, name: n, raw: i?.text ?? "{bad", input: i)], stop: .tools) }
    private func run(_ turns: [AITurn], max: Int = 5, allow: Bool = true, long: Bool = false) async throws -> (history: [JSONValue], ran: [String], asked: [String], events: [AgentEvent]) {
        var q = turns, ran: [String] = [], asked: [String] = [], ev: [AgentEvent] = [], sizes: [Int] = []; let s: JSONValue = ["type": "object", "properties": ["c": ["type": "string"]], "required": ["c"]]
        let tools = [AgentTool(spec: .init(name: "safe", description: "", schema: s)) { ran.append("safe " + ($0["c"]?.string ?? "")); return long ? String(repeating: "y", count: 30000) : "ok" }, AgentTool(spec: .init(name: "shell", description: "", schema: s), approval: { .init(title: "?", detail: $0["c"]?.string ?? "") }) { ran.append("shell " + $0["c"]!.string!); throw FeatureError("boom") }]
        let l = AgentLoop(tools: tools, maxSteps: max, turn: { h, _ in sizes.append(h.count); return q.isEmpty ? AITurn(message: ["role": "assistant", "content": "end"], text: "end") : q.removeFirst() }, results: AnthropicWire.results, approve: { asked.append($0.detail); return allow }, event: { ev.append($0) }); var h: [JSONValue] = [AnthropicWire.user("go")]; try await l.run(&h); XCTAssertEqual(sizes, sizes.sorted(), "history only grows"); return (h, ran, asked, ev)
    }
    func testLoop() async throws {
        var r = try await run([call("safe", ["c": "x"]), call("shell", ["c": "rm -rf /"])]); XCTAssertEqual(r.ran, ["safe x", "shell rm -rf /"]); XCTAssertEqual(r.asked, ["rm -rf /"], "shows the exact command"); XCTAssertEqual(r.history.count, 6); XCTAssertEqual(r.history[4]["content"]?[0]?["is_error"]?.bool, true)
        r = try await run([call("shell", ["c": "x"])], allow: false); XCTAssertEqual(r.ran, [], "nothing runs without consent"); XCTAssertEqual(r.history[2]["content"]?[0]?["is_error"]?.bool, true)
        r = try await run([call("shell", nil), call("shell", ["c": 5]), call("shell", [:]), call("nope", [:])]); XCTAssertEqual(r.ran, []); XCTAssertEqual(r.asked, []); XCTAssertTrue(r.history[2].text.contains("INVALID_JSON"))
        r = try await run(Array(repeating: call("safe", ["c": "x"]), count: 20), max: 3); XCTAssertEqual(r.ran.count, 3); guard case .note = r.events.last else { return XCTFail() }
        var cut = call("shell", ["c": "x"]); cut.stop = .length; r = try await run([cut]); XCTAssertEqual(r.ran, [], "a cut-off call is not run"); XCTAssertEqual(r.history.count, 1); cut.stop = .refusal(nil); r = try await run([cut]); XCTAssertEqual(r.ran, [])
        r = try await run([call("safe", ["c": "x"])], long: true); XCTAssertTrue(r.history[2].text.contains("Cut off: 10000 more"))
    }
    func testCancel() async {
        let t = Task { @MainActor in try await self.run(Array(repeating: call("safe", ["c": "x"]), count: 1000), max: 1000) }; t.cancel(); do { _ = try await t.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
    }
    func testCommandToolHidesDestructive() { let d = AgentFeature.commandTool().spec; XCTAssertFalse(d.description.contains("clipboard.clear")) }
    func testProcess() async {
        var r = await CancellableProcess.run("/bin/sh", ["-c", "cat; echo err >&2; exit 3"], input: "in"); XCTAssertEqual(r.stdout, "in"); XCTAssertEqual(r.stderr, "err\n"); XCTAssertEqual(r.status, 3)
        let t = Date(); r = await CancellableProcess.run("/bin/sleep", ["20"], timeout: 0.3); XCTAssertFalse(r.ok); let k = Task { await CancellableProcess.run("/bin/sleep", ["20"]) }; try? await Task.sleep(for: .milliseconds(200)); k.cancel(); _ = await k.value; XCTAssertLessThan(Date().timeIntervalSince(t), 5); r = await CancellableProcess.run("/usr/bin/yes", [], timeout: 0.5, limit: 1000); XCTAssertLessThanOrEqual(r.stdout.count, 1000); r = await CancellableProcess.run("/nope", []); XCTAssertEqual(r.status, -1)
    }
    func testCodingAgents() {
        let a = CodingAgent.parse("  10  12.5 01:02 claude\n 11 0.0 1-02:00:00 /Users/x/.local/bin/codex\n12 1.0 00:01 /Applications/Claude.app/Contents/MacOS/Claude\n13 0,5 00:01 /Users/x/.local/share/claude/versions/2.1\nbad\n14 0 1 claudette\n"); XCTAssertEqual(a.map(\.pid), [10, 11, 13]); XCTAssertEqual(a.map(\.tool), ["Claude Code", "Codex", "Claude Code"]); XCTAssertNotNil(CodingAgent.folder(getpid()))
        var s = AgentActivity(); func x(_ c: Double) -> [CodingAgent] { [CodingAgent(pid: 1, tool: "", cpu: c, elapsed: "", folder: nil)] }; XCTAssertEqual(s.update(x(0)).count, 0); _ = s.update(x(50)); XCTAssertEqual(s.busy, [1]); XCTAssertEqual(s.update(x(0)).count, 0); _ = s.update(x(0)); XCTAssertEqual(s.update(x(0)).count, 1); XCTAssertEqual(s.update(x(0)).count, 0, "reported once"); _ = s.update([]); XCTAssertEqual(s, AgentActivity())
    }
}

final class MCPTests: XCTestCase {
    private final class Ran: @unchecked Sendable { let l = NSLock(); var ids: [String] = []; func add(_ s: String) { l.withLock { ids.append(s) } } }
    private func handler(_ r: Ran) -> MCPHandler { MCPHandler(commands: { [.init(id: "notes.show", title: "Show", subtitle: "Sub"), .init(id: "a.b", title: "AB", subtitle: "")] }, run: { r.add($0); return $0 != "a.b" }) }
    func testProtocol() async {
        let r = Ran(), h = handler(r); func s(_ t: String) async -> JSONValue? { await h.handle(Data(t.utf8)) }
        var v = await s(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#); XCTAssertEqual(v?["id"], 0); XCTAssertEqual(v?["result"]?["protocolVersion"]?.string, "2025-06-18"); v = await s(#"{"jsonrpc":"2.0","id":"x","method":"initialize","params":{"protocolVersion":"1999"}}"#); XCTAssertEqual(v?["id"], "x"); XCTAssertEqual(v?["result"]?["protocolVersion"]?.string, MCPHandler.versions[0])
        v = await s(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#); XCTAssertNil(v); v = await s(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#); XCTAssertEqual(v?["result"]?["tools"]?.array?.map { $0["name"]!.string! }, ["notes_show", "a_b"]); XCTAssertEqual(v?["result"]?["tools"]?[0]?["inputSchema"]?["type"]?.string, "object")
        v = await s(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"notes_show","arguments":{}}}"#); XCTAssertEqual(v?["result"]?["isError"]?.bool, false); v = await s(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"a_b"}}"#); XCTAssertEqual(v?["result"]?["isError"]?.bool, true); XCTAssertEqual(r.ids, ["notes.show", "a.b"])
        for (t, c) in [("{", -32700), (#"{"id":1}"#, -32600), ("[]", -32600), (#"{"jsonrpc":"2.0","id":3,"method":"nope"}"#, -32601), (#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"zz"}}"#, -32602), (#"{"jsonrpc":"2.0","id":3,"method":"tools/call"}"#, -32602)] { v = await s(t); XCTAssertEqual(v?["error"]?["code"]?.int, c, t) }
    }
    func testSocketAndBridge() async throws {
        let dir = URL(fileURLWithPath: "/private/tmp/claude-501/s/591046336213/scratchpad/FlowKit/s\(getpid())"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }; let path = dir.path + "/m.sock"
        let s = MCPSocketServer(path: path, handler: handler(Ran())); try s.start(); var st = stat(); stat(path, &st); XCTAssertEqual(st.st_mode & 0o777, 0o600); XCTAssertThrowsError(try MCPSocketServer(path: path, handler: handler(Ran())).start(), "a second copy must not steal the socket")
        func bridge(_ input: String) async -> [JSONValue] {
            let i = Pipe(), o = Pipe(); let done = Task.detached { MCPServer.runStdio(input: i.fileHandleForReading.fileDescriptor, output: o.fileHandleForWriting.fileDescriptor, path: path); try? o.fileHandleForWriting.close() }
            i.fileHandleForWriting.write(Data(input.utf8)); try? i.fileHandleForWriting.close(); await done.value; return String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").compactMap { JSONValue(text: String($0)) } }
        let msgs = (1...50).map { #"{"jsonrpc":"2.0","id":\#($0),"method":"ping"}"# }.joined(separator: "\n") + "\n\n" + #"{"jsonrpc":"2.0","id":51,"method":"tools/list"}"# + "\n"
        var r = await bridge(msgs); XCTAssertEqual(r.compactMap { $0["id"]?.int }, Array(1...51), "every answer arrives, in order"); s.stop(); XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        r = await bridge(#"{"jsonrpc":"2.0","id":7,"method":"initialize"}"# + "\n" + #"{"jsonrpc":"2.0","method":"notifications/x"}"# + "\n"); XCTAssertEqual(r.count, 1); XCTAssertEqual(r.first?["id"], 7); XCTAssertEqual(r.first?["error"]?["code"]?.int, -32000)
    }
    func testClient() async throws {
        let py = #"""
        import sys, json
        print("log line, not json", flush=True)
        for l in sys.stdin:
            m = json.loads(l)
            if "id" not in m: continue
            r = {}
            if m["method"] == "initialize": r = {"protocolVersion": "2025-06-18", "capabilities": {}, "serverInfo": {"name": "t", "version": "1"}}
            elif m["method"] == "tools/list": r = {"tools": [{"name": "two"}]} if m["params"].get("cursor") else {"tools": [{"name": "echo", "description": "d", "inputSchema": {"type": "object"}}], "nextCursor": "c"}
            elif m["method"] == "tools/call":
                if m["params"]["name"] == "die": sys.exit(1)
                r = {"content": [{"type": "text", "text": m["params"]["arguments"].get("t", "")}], "isError": m["params"]["name"] == "bad"}
            print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
        """#
        let c = MCPClient(name: "T"), t: [MCPClient.Tool]; do { t = try await c.connect("/usr/bin/python3", ["-I", "-c", py]) } catch { await c.close(); throw XCTSkip("python3: \(error.localizedDescription)") }
        XCTAssertEqual(t.map(\.name), ["echo", "two"]); let e = try await c.call("echo", ["t": "grüße"]); XCTAssertEqual(e, "grüße"); do { _ = try await c.call("bad", ["t": "no"]); XCTFail() } catch { XCTAssertEqual(error.localizedDescription, "no") }; do { _ = try await c.call("die", [:]); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("stopped")) }; await c.close()
        let m = MCPClient(name: "M"); do { _ = try await m.connect("definitely-not-a-program", []); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("stopped")) }; await m.close()
        XCTAssertEqual(MCPServerConfig.split(#"npx -y "my server" 'a b' c\ d "" "#), ["npx", "-y", "my server", "a b", "c d", ""]); XCTAssertEqual(MCPServerConfig.split(""), [])
    }
}

final class VoiceTests: XCTestCase {
    func testHold() {
        var h = HoldKey(); let o = kVK_RightOption; XCTAssertEqual(h.feed(.flagsChanged, code: o, flags: .maskAlternate, key: .rightOption), .arm); XCTAssertEqual(h.feed(.flagsChanged, code: o, flags: [], key: .rightOption), .finish); _ = h.feed(.flagsChanged, code: o, flags: .maskAlternate, key: .rightOption); XCTAssertEqual(h.feed(.keyDown, code: 0, flags: .maskAlternate, key: .rightOption), .abort, "typing ⌥a is not dictation"); XCTAssertEqual(h.feed(.flagsChanged, code: o, flags: [], key: .rightOption), .none); XCTAssertEqual(h.feed(.flagsChanged, code: kVK_Option, flags: .maskAlternate, key: .rightOption), .none); XCTAssertEqual(h.feed(.flagsChanged, code: o, flags: .maskAlternate, key: .off), .none)
    }
    func testText() { var t = TranscriptText(); t.add("Hello", isFinal: false); XCTAssertEqual(t.all, "Hello"); t.add("Hello there.", isFinal: true); t.add("How", isFinal: false); XCTAssertEqual(t.all, "Hello there. How"); t.add(" How are you?", isFinal: true); XCTAssertEqual(t.all, "Hello there. How are you?"); t.add(", ok", isFinal: true); XCTAssertEqual(t.final, "Hello there. How are you?, ok") }
    func testConvert() {
        let a = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!, b = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!, p = AVAudioPCMBuffer(pcmFormat: a, frameCapacity: 4800)!; p.frameLength = 4800; for i in 0..<4800 { p.floatChannelData![0][i] = sin(Float(i) / 10) * 0.5 }
        let o = MicCapture.convert(p, AVAudioConverter(from: a, to: b)!, b); XCTAssertNotNil(o); XCTAssertEqual(Double(o!.frameLength), 1600, accuracy: 300); XCTAssertGreaterThan(MicCapture.level(p), 0.7); p.frameLength = 0; XCTAssertEqual(MicCapture.level(p), 0)
    }
    /// Uses the system voice to write a file (silently) and reads it back, if Apple's model is already on this Mac.
    @MainActor func testFileTranscription() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("macOS 26") }
        let t: SpeechTranscriber; do { t = try await AnalyzerEngine.transcriber(Locale(identifier: "en_US"), live: false) } catch { throw XCTSkip(error.localizedDescription) }
        guard await AssetInventory.status(forModules: [t]) == .installed else { throw XCTSkip("speech model not installed; tests do not download it") }
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }; let u = d.appendingPathComponent("a.aiff"), r = await Shell.run("/usr/bin/say", ["-v", "Samantha", "-o", u.path, "The quick brown fox jumps over the lazy dog"]); guard r.ok else { throw XCTSkip(r.stderr) }
        let s = try await AnalyzerEngine.transcribe(u, locale: Locale(identifier: "en_US")) { _ in }; print("NOTE transcript: \(s)"); XCTAssertTrue(s.lowercased().contains("brown fox"), s)
    }
}
import Speech

final class AIStatsTests: XCTestCase {
    private let claude = [
        #"{"type":"user","timestamp":"2026-12-17T10:00:00.000Z","message":{"role":"user","content":"made up \"usage\" text"}}"#,
        #"{"type":"assistant","timestamp":"2026-12-17T10:00:01.123Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5-5","content":[],"usage":{"input_tokens":10,"cache_creation_input_tokens":100,"cache_read_input_tokens":1000,"output_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":40,"ephemeral_1h_input_tokens":60}}}}"#,
        #"{"type":"assistant","timestamp":"2026-12-17T10:00:02Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":100,"cache_read_input_tokens":1000,"output_tokens":50,"cache_creation":{"ephemeral_5m_input_tokens":40,"ephemeral_1h_input_tokens":60}}}}"#,
        #"{"type":"assistant","timestamp":"2026-12-17T10:00:03Z","message":{"id":"m2","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}"#, #"{"usage": broken"#].joined(separator: "\n")
    private let codex = [#"{"timestamp":"2026-12-17T09:00:00Z","type":"turn_context","payload":{"model":"gpt-x"}}"#, #"{"timestamp":"2026-12-17T09:00:01Z","type":"event_msg","payload":{"type":"token_count","info":null}}"#,
        #"{"timestamp":"2026-12-17T09:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":60,"output_tokens":20,"total_tokens":120}}}}"#, #"{"timestamp":"2026-12-17T09:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":60,"output_tokens":20,"total_tokens":120}}}}"#, #"{"timestamp":"2026-12-17T09:00:04Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":300,"cached_input_tokens":160,"output_tokens":50,"total_tokens":350}}}}"#].joined(separator: "\n")
    func testParsers() {
        let c = UsageLogs.claude(Data(claude.utf8)); XCTAssertEqual(c.count, 1); XCTAssertEqual(c[0].use, .init(input: 10, cacheRead: 1000, cacheWrite5m: 40, cacheWrite1h: 60, output: 50))
        let x = UsageLogs.codex(Data(codex.utf8), file: "f"); XCTAssertEqual(x.map(\.use), [.init(input: 40, cacheRead: 60, output: 20), .init(input: 100, cacheRead: 100, output: 30)]); XCTAssertEqual(x[0].model, "gpt-x"); XCTAssertEqual(UsageLogs.claude(Data()), [])
    }
    func testPrices() {
        XCTAssertEqual(ModelPrices.cost("claude-opus-5-5", .init(input: 1_000_000, cacheRead: 1_000_000, cacheWrite5m: 1_000_000, cacheWrite1h: 1_000_000, output: 1_000_000))!, 4 + 0.2 + 5 + 8 + 20, accuracy: 1e-9); XCTAssertEqual(ModelPrices.cost("claude-haiku-4-5-20251001", .init(output: 1_000_000)), 5); XCTAssertNil(ModelPrices.cost("gpt-x", .init(input: 5))); XCTAssertNil(ModelPrices.cost("claude-opus-5-9", .init(input: 5))); XCTAssertEqual(ModelPrices.cost("claude-haiku-5-5", .init(input: 200_000))!, 0.1, accuracy: 1e-9); XCTAssertEqual(ModelPrices.cost("claude-haiku-5-5", .init(input: 100_000))!, 0.01, accuracy: 1e-9)
    }
    func testScanInTemporaryHome() async throws {
        let h = tempDir(); defer { try? FileManager.default.removeItem(at: h) }; for (p, t) in [(".claude/projects/a/1.jsonl", claude), (".claude/projects/b/resumed.jsonl", claude), (".codex/sessions/2026/12/17/r.jsonl", codex)] { let u = h.appendingPathComponent(p); try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try t.write(to: u, atomically: true, encoding: .utf8) }
        let s = UsageScanner(), r = await s.scan(home: h, since: Dates.iso("2026-12-01T00:00:00Z")!); XCTAssertEqual(r.count, 3, "a resumed session is not counted twice"); let again = await s.scan(home: h, since: Dates.iso("2026-12-01T00:00:00Z")!); XCTAssertEqual(again.count, 3); var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let m = UsageSummary(r, days: 1, now: Dates.iso("2026-12-17T20:00:00Z")!, calendar: cal); XCTAssertEqual(m.rows.count, 2); XCTAssertEqual(m.today.total, 1160 + 350); XCTAssertTrue(m.unpriced); XCTAssertGreaterThan(m.cost, 0); XCTAssertEqual(m.days[29], 1510); let none = await s.scan(home: h.appendingPathComponent("nope"), since: .distantPast); XCTAssertEqual(none, [])
    }
    @MainActor func testCredits() { let c = AIStatsFeature.credits(JSONValue(text: #"{"data":{"total_credits":100.5,"total_usage":25.75}}"#)!); XCTAssertEqual(c?.left, 74.75); XCTAssertNil(AIStatsFeature.credits(.null)) }
}

final class JSONTests: XCTestCase {
    func testRoundTrip() { for t in ["null", "true", "1", "-7", "1.5", "\"a\\\"/ü\"", "[1,[],{}]", "{\"a\":1,\"b\":[null]}", "12345678901234"] { XCTAssertEqual(JSONValue(text: t)?.text, t) }; XCTAssertNil(JSONValue(text: "{")); XCTAssertEqual(JSONValue(text: "1")?.bool, nil, "1 is not true") }
    func testSchema() { let s: JSONValue = ["type": "object", "properties": ["a": ["type": "integer"], "e": ["enum": ["x"]], "l": ["type": "array", "items": ["type": "string"]]], "required": ["a"], "additionalProperties": false]; XCTAssertNil(JSONSchema.error(["a": 1, "e": "x", "l": ["q"]], s)); for b: JSONValue in [[:], ["a": "1"], ["a": 1, "e": "y"], ["a": 1, "l": [1]], ["a": 1, "z": 1], 5] { XCTAssertNotNil(JSONSchema.error(b, s), b.text) } }
    func testDates() { XCTAssertNotNil(Dates.iso("2021-08-17T09:45:53.000000Z")); XCTAssertNotNil(Dates.iso("2021-08-17T09:45:53.123+02:00")); XCTAssertNil(Dates.iso("x")); XCTAssertEqual(API.url("https://a.b/c", [("q", "a+b&c")])?.absoluteString, "https://a.b/c?q=a%2Bb%26c") }
}

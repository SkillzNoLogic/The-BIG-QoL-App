import AppKit
import SwiftUI
import QoLCore

struct MCPServerConfig: Codable, Identifiable, Equatable { var id = UUID(); var name: String
    /// As typed; keeping it raw lets the text field accept spaces.
    var line: String
    var enabled = true
    var command: String { Self.split(line).first ?? "" }
    var arguments: [String] { Array(Self.split(line).dropFirst()) }
    /// Splits like a shell does for plain words and quotes. No expansion happens.
    static func split(_ s: String) -> [String] {
        var out: [String] = [], cur = "", q: Character?, any = false, esc = false
        for c in s {
            if esc { cur.append(c); esc = false; any = true } else if c == "\\", q != "'" { esc = true }
            else if let k = q { if c == k { q = nil } else { cur.append(c) } } else if c == "\"" || c == "'" { q = c; any = true }
            else if c.isWhitespace { if any || !cur.isEmpty { out.append(cur) }; cur = ""; any = false } else { cur.append(c) }
        }
        if any || !cur.isEmpty { out.append(cur) }; return out
    }
}

/// Talks to one MCP server over its stdin and stdout.
actor MCPClient {
    struct Tool: Equatable, Sendable { let name: String, description: String, schema: JSONValue }
    private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private var waiting: [Int: CheckedContinuation<JSONValue, Error>] = [:], next = 1, lines = LineBuffer(limit: 20_000_000), lastError = "", closed = false
    let name: String
    init(name: String) { self.name = name }

    func connect(_ command: String, _ args: [String]) async throws -> [Tool] {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = [command] + args
        var env = ProcessInfo.processInfo.environment; env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"; process.environment = env
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        signal(SIGPIPE, SIG_IGN)
        let (stream, k) = AsyncStream.makeStream(of: Data.self)
        output.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil; k.finish() } else { k.yield(d) } }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil } else { Task { await self?.note(d) } } }
        do { try process.run() } catch { throw FeatureError("\(name) could not be started: \(error.localizedDescription)") }
        Task { [weak self] in for await d in stream { await self?.received(d) }; await self?.ended() }
        let r = try await request("initialize", ["protocolVersion": .string(MCPHandler.versions[0]), "capabilities": [:], "clientInfo": ["name": "BigQoL", "version": "1.0"]], timeout: 60)
        guard let v = r["protocolVersion"]?.string, MCPHandler.versions.contains(v) else { throw FeatureError("\(name) uses an unknown protocol version") }
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        var tools: [Tool] = [], cursor: String?
        for _ in 0..<20 {
            let t = try await request("tools/list", cursor.map { ["cursor": .string($0)] } ?? [:])
            tools += (t["tools"]?.array ?? []).compactMap { x in x["name"]?.string.map { Tool(name: $0, description: x["description"]?.string ?? "", schema: x["inputSchema"] ?? ["type": "object"]) } }
            cursor = t["nextCursor"]?.string; if cursor == nil { break }
        }
        return tools
    }
    func call(_ tool: String, _ args: JSONValue) async throws -> String {
        let r = try await request("tools/call", ["name": .string(tool), "arguments": args], timeout: 180)
        let t = (r["content"]?.array ?? []).map { c in c["text"]?.string ?? c["resource"]?["text"]?.string ?? "[\(c["type"]?.string ?? "content") left out]" }.joined(separator: "\n")
        if r["isError"]?.bool == true { throw FeatureError(t.nilIfEmpty ?? "The tool failed") }
        return t.nilIfEmpty ?? r["structuredContent"]?.text ?? "Done."
    }
    func close() { closed = true; try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() }; fail("The connection was closed") }

    private func send(_ v: JSONValue) throws { do { try input.fileHandleForWriting.write(contentsOf: v.data + Data("\n".utf8)) } catch { throw FeatureError("\(name) stopped\(lastError.isEmpty ? "" : ": \(lastError)")") } }
    private func request(_ m: String, _ p: JSONValue, timeout: TimeInterval = 30) async throws -> JSONValue {
        guard !closed else { throw FeatureError("\(name) is not connected") }
        let id = next; next += 1
        let timer = Task { try await Task.sleep(for: .seconds(timeout)); self.finish(id, .failure(FeatureError("\(self.name) did not answer in time"))) }; defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in waiting[id] = k; do { try send(["jsonrpc": "2.0", "id": .int(id), "method": .string(m), "params": p]) } catch { finish(id, .failure(error)) } }
        } onCancel: { Task { await self.finish(id, .failure(CancellationError())) } }
    }
    private func finish(_ id: Int, _ r: Result<JSONValue, Error>) { waiting.removeValue(forKey: id)?.resume(with: r) }
    private func note(_ d: Data) { lastError = String(String(decoding: d, as: UTF8.self).trimmed.suffix(300)) }
    private func fail(_ m: String) { let w = waiting; waiting = [:]; w.values.forEach { $0.resume(throwing: FeatureError(m)) } }
    private func ended() { closed = true; fail("\(name) stopped\(lastError.isEmpty ? "" : ": \(lastError)")") }
    private func received(_ d: Data) {
        for l in lines.feed(d) {
            guard let v = try? JSONValue(data: l) else { continue }   // some servers print log lines
            if let m = v["method"]?.string { if let id = v["id"] { try? send(m == "ping" ? JSONRPC.result(id, [:]) : JSONRPC.error(id, -32601, "Not supported")) }; continue }
            guard let id = v["id"]?.int else { continue }
            if let e = v["error"] { finish(id, .failure(FeatureError("\(name): \(e["message"]?.string ?? "error")"))) } else { finish(id, .success(v["result"] ?? [:])) }
        }
    }
}

@MainActor final class MCPFeature: Feature {
    /// Configured external servers: kept when the options are reset.
    override var keysKeptOnReset: Set<String> { ["mcp.servers"] }
    @Setting("mcp.servers") var servers: [MCPServerConfig] = []
    @Setting("mcp.serve") var serve = true
    @Setting("mcp.blockedFeatures") var blockedFeatures: [String] = []
    @Setting("mcp.confirm") var confirmRuns = false
    @Setting("mcp.notify") var notify = false
    @Published private(set) var status: [UUID: String] = [:]
    private var server: MCPSocketServer?, clients: [UUID: (MCPServerConfig, MCPClient, [MCPClient.Tool])] = [:]
    private let path: String
    init(socketPath: String = MCPServer.socketPath) { path = socketPath; super.init(FeatureInfo(id: "mcp", title: "MCP", summary: "Lets AI apps such as Claude run your BigQoL commands, and gives the AI Agent tools from other MCP servers.", icon: "point.3.connected.trianglepath.dotted", category: .ai, risk: .caution, maturity: .beta, keywords: ["model context protocol", "claude", "automation"],
        limitations: "Connected AI apps can run every command of the features you have turned on, except destructive ones, without asking in BigQoL. Only programs running under your account can connect. External servers are programs you choose, and run with your permissions.")) }
    override func start() throws {
        guard serve else { return }
        // The server is dropped in stop(), which ends this reference too.
        let h = MCPHandler(commands: { [self] in await MainActor.run { self.offered.map { .init(id: $0.id, title: $0.title, subtitle: $0.subtitle) } } }, run: { [self] id in await MainActor.run { self.runForClient(id) } })
        let s = MCPSocketServer(path: path, handler: h); try s.start(); server = s
    }
    /// Commands AI apps may see: not destructive, and not of a feature the user kept out.
    var offered: [QoLCommand] { FeatureRegistry.shared.commands.filter { !$0.isDestructive && Self.allowed($0.id, blocked: blockedFeatures) } }
    static func allowed(_ commandID: String, blocked: [String]) -> Bool { !blocked.contains { commandID.hasPrefix($0 + ".") } }
    func runForClient(_ id: String) -> Bool {
        guard let c = offered.first(where: { $0.id == id }) else { return false }
        if confirmRuns, !confirm("Allow an AI app to run “\(c.title)”?", "A program connected through MCP asked for this command.", button: "Run", destructive: false) { return false }
        guard FeatureRegistry.shared.run(command: id, fromAutomation: true) else { return false }
        if notify { Toast.show("An AI app ran “\(c.title)”", icon: "point.3.connected.trianglepath.dotted") }
        return true
    }
    override func stop() { server?.stop(); server = nil; let c = clients.values.map(\.1); clients = [:]; status = [:]; Task { for x in c { await x.close() } } }

    static func agentToolName(_ server: String, _ tool: String) -> String { MCPHandler.toolName("mcp_\(server)_\(tool)") }
    /// Servers are started the first time the agent needs them. Every call is shown to the user first.
    func clientTools() async -> [AgentTool] {
        for s in servers where s.enabled && clients[s.id]?.0 != s { await connect(s) }
        var seen = Set<String>()
        return servers.filter(\.enabled).compactMap { clients[$0.id] }.flatMap { s, c, tools in tools.compactMap { t in
            let n = Self.agentToolName(s.name, t.name); guard seen.insert(n).inserted else { return nil }
            return AgentTool(spec: ToolSpec(name: n, description: "\(t.description) (from \(s.name))", schema: t.schema), approval: { AgentApproval(title: "Use “\(t.name)” from \(s.name)?", detail: $0.pretty) }) { try await c.call(t.name, $0) }
        } }
    }
    func connect(_ s: MCPServerConfig) async {
        if let o = clients.removeValue(forKey: s.id) { await o.1.close() }
        guard !s.command.trimmed.isEmpty else { status[s.id] = "Enter a command"; return }
        status[s.id] = "Connecting…"; let c = MCPClient(name: s.name)
        do { let t = try await c.connect(s.command, s.arguments); guard isRunning else { await c.close(); return }; clients[s.id] = (s, c, t); status[s.id] = "\(t.count) tools" } catch { await c.close(); status[s.id] = error.localizedDescription }
    }
    var clientConfig: String { JSONValue.object(["mcpServers": ["bigqol": ["command": .string(Bundle.main.executablePath ?? "/Applications/BigQoL.app/Contents/MacOS/BigQoL"), "args": ["--mcp"]]]]).pretty }
    override var settingsView: AnyView? { AnyView(MCPSettings(f: self)) }
}
struct MCPSettings: View {
    @ObservedObject var f: MCPFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Use BigQoL from AI apps", footer: "Add this to the MCP settings of Claude, Cursor or another app. BigQoL must be open.") {
                Text(f.clientConfig).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10).glassWell()
                Button("Copy Configuration", systemImage: "doc.on.doc") { LauncherSources.copy(f.clientConfig); Toast.show("Copied") }.glassButtonStyle(prominent: true)
            }
            SettingsGroup("What AI apps may do", footer: "Turning sharing off takes effect when the feature restarts. Destructive commands are never shared.") {
                SettingsRow("Share BigQoL commands", detail: "Off keeps only the agent's external tools below.") { Toggle("", isOn: $f.serve) }
                Toggle("Ask me before each command an AI app runs", isOn: $f.confirmRuns)
                Toggle("Show a message when an AI app runs a command", isOn: $f.notify)
            }
            SettingsGroup("Tools for the AI Agent", footer: "The agent asks before each use of an external tool.") {
                if f.servers.isEmpty { Text("No servers added.").foregroundStyle(.secondary) }
                ForEach($f.servers) { $s in VStack(alignment: .leading, spacing: 5) {
                    HStack { Toggle("On", isOn: $s.enabled).labelsHidden(); TextField("Name", text: $s.name).frame(width: 120); TextField("Command, for example npx -y some-server", text: $s.line) }.textFieldStyle(.roundedBorder)
                    HStack { Text(f.status[s.id] ?? "Not connected").font(.caption).foregroundStyle(.secondary).lineLimit(2); Spacer(); Button("Test", systemImage: "bolt.horizontal") { let x = s; Task { await f.connect(x) } }.glassButtonStyle().disabled(!f.isRunning); Button { let id = s.id; f.servers.removeAll { $0.id == id } } label: { RemoveIcon() }.buttonStyle(.plain).help("Remove this server").accessibilityLabel("Remove \(s.name)") }.controlSize(.small)
                } }
                Button("Add Server", systemImage: "plus") { f.servers.append(MCPServerConfig(name: "server\(f.servers.count + 1)", line: "")) }
            }
            let features = FeatureRegistry.shared.features.filter { x in !x.commands.isEmpty && x.id != f.id }
            if !features.isEmpty {
                SettingsGroup("Commands shared from", footer: "Advanced. Turn off features whose commands AI apps should not see.") {
                    ForEach(features, id: \.id) { x in Toggle(x.info.title, isOn: Binding(get: { !f.blockedFeatures.contains(x.id) }, set: { on in f.blockedFeatures.removeAll { $0 == x.id }; if !on { f.blockedFeatures.append(x.id) } })) }
                }.disabled(!f.serve)
            }
        }
    }
}

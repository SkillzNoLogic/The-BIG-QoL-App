import Foundation
import QoLCore

/// A subprocess that stops when the surrounding task is cancelled. Output is capped.
enum CancellableProcess {
    struct Output: Sendable { let status: Int32, stdout: String, stderr: String; var ok: Bool { status == 0 } }
    static func run(_ path: String, _ args: [String], input: String? = nil, timeout: TimeInterval = 120, limit: Int = 200_000) async -> Output {
        let p = Process(), out = Pipe(), err = Pipe(), inp = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.standardOutput = out; p.standardError = err
        p.standardInput = input == nil ? FileHandle.nullDevice : inp; p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        final class Buf: @unchecked Sendable { private let l = NSLock(); private var d = Data(); func add(_ x: Data, _ m: Int) { l.withLock { if d.count < m { d.append(x.prefix(m - d.count)) } } }; var text: String { l.withLock { String(decoding: d, as: UTF8.self) } } }
        let o = Buf(), e = Buf()
        out.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil } else { o.add(d, limit) } }
        err.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil } else { e.add(d, limit) } }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { k in
                let kill = DispatchWorkItem { if p.isRunning { p.terminate(); DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL) } } } }
                p.terminationHandler = { q in
                    kill.cancel()
                    // Let the last bytes arrive. A background child may keep the pipe open, so this does not wait for its end.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { out.fileHandleForReading.readabilityHandler = nil; err.fileHandleForReading.readabilityHandler = nil; k.resume(returning: Output(status: q.terminationStatus, stdout: o.text, stderr: e.text)) }
                }
                do {
                    try p.run()
                    if Task.isCancelled { p.terminate() }
                    if let input { DispatchQueue.global().async { try? inp.fileHandleForWriting.write(contentsOf: Data(input.utf8)); try? inp.fileHandleForWriting.close() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
                } catch { p.terminationHandler = nil; out.fileHandleForReading.readabilityHandler = nil; err.fileHandleForReading.readabilityHandler = nil; k.resume(returning: Output(status: -1, stdout: "", stderr: error.localizedDescription)) }
            }
        } onCancel: { if p.isRunning { p.terminate() } }
    }
}

struct AgentApproval: Identifiable, Equatable { let id = UUID(); let title: String; /// Exactly what will run.
    let detail: String }
struct AgentTool {
    let spec: ToolSpec
    /// Text to show the user before each call; nil when the call is harmless.
    var approval: ((JSONValue) -> AgentApproval)?
    let run: @MainActor (JSONValue) async throws -> String
}
enum AgentEvent: Equatable { case text(String), tool(String, String), result(String, isError: Bool), note(String) }

/// Ask, run tools, ask again — until the model is done, the limit is reached or the user stops it.
@MainActor struct AgentLoop {
    let tools: [AgentTool], maxSteps: Int
    let turn: ([JSONValue], [ToolSpec]) async throws -> AITurn
    let results: ([(id: String, text: String, isError: Bool)]) -> [JSONValue]
    let approve: (AgentApproval) async -> Bool
    let event: (AgentEvent) -> Void
    static let resultLimit = 20_000

    /// `history` only ever grows: earlier entries, including thinking, are sent back unchanged.
    func run(_ history: inout [JSONValue]) async throws {
        let specs = tools.map(\.spec)
        for step in 1...max(1, maxSteps) {
            try Task.checkCancellation()
            let t = try await turn(history, specs)
            if let p = AIClient.problem(t.stop) {
                // Calls in a cut-off or declined turn are not trustworthy; the turn is dropped instead of run.
                event(.note(p)); if t.calls.isEmpty, !t.text.isEmpty { history.append(t.message) }; return
            }
            history.append(t.message)
            guard !t.calls.isEmpty else { return }
            var out: [(id: String, text: String, isError: Bool)] = []
            for c in t.calls {
                if Task.isCancelled { out.append((c.id, "Stopped by the user.", true)); continue }
                event(.tool(c.name, c.input.map(\.text) ?? c.raw))
                let r = await call(c); event(.result(r.0, isError: r.1)); out.append((c.id, r.0, r.1))
            }
            history += results(out)
            try Task.checkCancellation()
            if step == maxSteps { event(.note("Stopped after \(maxSteps) steps. Send another message to continue.")) }
        }
    }
    private func call(_ c: ToolCall) async -> (String, Bool) {
        guard let t = tools.first(where: { $0.spec.name == c.name }) else { return ("There is no tool named \(c.name).", true) }
        guard let i = c.input else { return (JSONValue.object(["INVALID_JSON": .string(c.raw)]).text, true) }
        if let e = JSONSchema.error(i, t.spec.schema) { return ("Invalid arguments: \(e)", true) }
        if let a = t.approval?(i) { guard await approve(a) else { return ("The user did not allow this.", true) } }
        do {
            let s = try await t.run(i)
            return (s.count > Self.resultLimit ? s.prefix(Self.resultLimit) + "\n[Cut off: \(s.count - Self.resultLimit) more characters]" : s, false)
        } catch { return (error.localizedDescription, true) }
    }
}

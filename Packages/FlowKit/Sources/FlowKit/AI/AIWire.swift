import Foundation
import QoLCore

/// Splits a server-sent-event stream into events.
struct SSEParser {
    struct Event: Equatable { var name = "", data = "" }
    private var line = Data(), name = "", data: [String] = [], lastCR = false
    /// Feed one byte at a time; returns an event when one is complete.
    mutating func feed(_ b: UInt8) -> Event? {
        if b == 10 { if lastCR { lastCR = false; return nil }; return endLine() }
        lastCR = false
        if b == 13 { lastCR = true; return endLine() }
        line.append(b); return nil
    }
    mutating func finish() -> Event? { if !line.isEmpty { _ = endLine() }; return flush() }
    private mutating func endLine() -> Event? {
        let s = String(decoding: line, as: UTF8.self); line.removeAll(keepingCapacity: true)
        if s.isEmpty { return flush() }
        if s.hasPrefix(":") { return nil }
        let i = s.firstIndex(of: ":"), k = i.map { String(s[..<$0]) } ?? s
        var v = i.map { String(s[s.index(after: $0)...]) } ?? ""; if v.hasPrefix(" ") { v.removeFirst() }
        if k == "data" { data.append(v) } else if k == "event" { name = v }
        return nil
    }
    private mutating func flush() -> Event? { defer { name = ""; data = [] }; return data.isEmpty ? nil : Event(name: name, data: data.joined(separator: "\n")) }
}

struct ToolSpec: Equatable { let name: String, description: String, schema: JSONValue }
/// `input` is nil when the model produced arguments which are not valid JSON.
struct ToolCall: Equatable { let id: String, name: String, raw: String, input: JSONValue? }
struct AIUsage: Equatable { var input = 0, output = 0 }
struct AITurn: Equatable {
    enum Stop: Equatable { case end, tools, length, refusal(String?), other(String) }
    /// Sent back unchanged on the next request.
    var message: JSONValue
    var text = "", calls: [ToolCall] = [], stop = Stop.end, usage = AIUsage()
}
enum Effort: String, Codable, CaseIterable { case low, medium, high }

/// Anthropic Messages API.
enum AnthropicWire {
    static let url = URL(string: "https://api.anthropic.com/v1/messages")!, version = "2026-10-21", fallbackBeta = "server-side-fallback-2026-07-01"
    /// Declined requests are retried by Anthropic on the model it recommends. Only these models accept the parameter.
    static func supportsFallback(_ m: String) -> Bool { ["claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"].contains(m) }
    static func supportsAdaptive(_ m: String) -> Bool { !["claude-3", "-4-5", "-4-1", "-4-0", "claude-opus-4-2", "claude-sonnet-4-2"].contains { m.contains($0) } }
    static func headers(_ key: String, model: String?) -> [String: String] {
        var h = ["x-api-key": key, "anthropic-version": version]
        if let model, supportsFallback(model) { h["anthropic-beta"] = fallbackBeta }
        return h
    }
    static func user(_ text: String, png: Data? = nil) -> JSONValue {
        guard let png else { return ["role": "user", "content": .string(text)] }
        return ["role": "user", "content": [["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": .string(png.base64EncodedString())]], ["type": "text", "text": .string(text)]]]
    }
    static func results(_ r: [(id: String, text: String, isError: Bool)]) -> [JSONValue] {
        [["role": "user", "content": .array(r.map { ["type": "tool_result", "tool_use_id": .string($0.id), "content": .string($0.text.isEmpty ? "(no output)" : $0.text), "is_error": .bool($0.isError)] })]]
    }
    static func body(model: String, system: String, messages: [JSONValue], tools: [ToolSpec], effort: Effort, maxTokens: Int = 32000) -> JSONValue {
        var b: [String: JSONValue] = ["model": .string(model), "max_tokens": .int(maxTokens), "stream": true, "messages": .array(messages), "cache_control": ["type": "ephemeral"]]
        if !system.isEmpty { b["system"] = .string(system) }
        if supportsAdaptive(model) { b["thinking"] = ["type": "adaptive"]; b["output_config"] = ["effort": .string(effort.rawValue)] }
        if supportsFallback(model) { b["fallbacks"] = "default" }
        if !tools.isEmpty { b["tools"] = .array(tools.map { ["name": .string($0.name), "description": .string($0.description), "input_schema": $0.schema, "eager_input_streaming": true] }) }
        return .object(b)
    }

    /// Rebuilds the message from stream events. Blocks are kept whole, including signatures.
    struct Accumulator {
        private var blocks: [Int: JSONValue] = [:], partial: [Int: String] = [:], usage = AIUsage(), stop: String?, refusal: String?, done = false
        /// Returns new visible text.
        mutating func feed(_ e: JSONValue) throws -> String? {
            switch e["type"]?.string {
            case "message_start": let u = e["message"]?["usage"]; usage.input = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].reduce(0) { $0 + (u?[$1]?.int ?? 0) }
            case "content_block_start": if let i = e["index"]?.int, let b = e["content_block"] { blocks[i] = b; return b["type"]?.string == "text" ? b["text"]?.string?.nilIfEmpty : nil }
            case "content_block_delta":
                guard let i = e["index"]?.int, let d = e["delta"] else { return nil }
                func add(_ k: String) { guard var b = blocks[i] else { return }; b[k] = .string((b[k]?.string ?? "") + (d[k]?.string ?? "")); blocks[i] = b }
                switch d["type"]?.string {
                case "text_delta": add("text"); return d["text"]?.string
                case "thinking_delta": add("thinking")
                case "signature_delta": add("signature")
                case "input_json_delta": partial[i, default: ""] += d["partial_json"]?.string ?? ""
                default: break
                }
            case "message_delta": stop = e["delta"]?["stop_reason"]?.string ?? stop; refusal = e["delta"]?["stop_details"]?["category"]?.string ?? refusal; usage.output = e["usage"]?["output_tokens"]?.int ?? usage.output
            case "message_stop": done = true
            case "error": throw FeatureError("Anthropic: \(e["error"]?["message"]?.string ?? "the request failed")")
            default: break
            }
            return nil
        }
        func turn() throws -> AITurn {
            guard done || stop != nil else { throw FeatureError("The connection ended before the answer was complete") }
            var list: [JSONValue] = [], calls: [ToolCall] = []
            let order = blocks.keys.sorted(), boundary = order.last { blocks[$0]?["type"]?.string == "fallback" }
            for i in order {
                guard var b = blocks[i] else { continue }
                let type = b["type"]?.string
                // After a switch to another model, the first model's unfinished thinking and calls must not be echoed.
                if let boundary, i < boundary, type != "text" { continue }
                if type == "text", b["text"]?.string?.isEmpty != false { continue }
                if type == "tool_use" {
                    let raw = partial[i] ?? "", v = raw.isEmpty ? (b["input"] ?? [:]) : JSONValue(text: raw)
                    let ok = v?.object == nil ? nil : v
                    calls.append(ToolCall(id: b["id"]?.string ?? "", name: b["name"]?.string ?? "", raw: raw, input: ok)); b["input"] = ok ?? [:]
                }
                list.append(b)
            }
            let s: AITurn.Stop = switch stop { case "tool_use": .tools; case "end_turn", "stop_sequence", nil: .end; case "max_tokens", "model_context_window_exceeded": .length; case "refusal": .refusal(refusal); case let x?: .other(x) }
            return AITurn(message: ["role": "assistant", "content": .array(list)], text: list.compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }.joined(), calls: calls, stop: s, usage: usage)
        }
    }
}

/// Chat Completions as spoken by OpenRouter, Ollama, LM Studio and others.
enum OpenAIWire {
    static func user(_ text: String, png: Data? = nil) -> JSONValue {
        guard let png else { return ["role": "user", "content": .string(text)] }
        return ["role": "user", "content": [["type": "text", "text": .string(text)], ["type": "image_url", "image_url": ["url": .string("data:image/png;base64," + png.base64EncodedString())]]]]
    }
    static func results(_ r: [(id: String, text: String, isError: Bool)]) -> [JSONValue] { r.map { ["role": "tool", "tool_call_id": .string($0.id), "content": .string(($0.isError ? "Error: " : "") + $0.text)] } }
    static func body(model: String, system: String, messages: [JSONValue], tools: [ToolSpec], maxTokens: Int? = nil, temperature: Double? = nil) -> JSONValue {
        var b: [String: JSONValue] = ["model": .string(model), "stream": true, "messages": .array((system.isEmpty ? [] : [["role": "system", "content": .string(system)]]) + messages)]
        if let maxTokens { b["max_tokens"] = .int(maxTokens) }
        if let temperature { b["temperature"] = .double(temperature) }
        if !tools.isEmpty { b["tools"] = .array(tools.map { ["type": "function", "function": ["name": .string($0.name), "description": .string($0.description), "parameters": $0.schema]] }) }
        return .object(b)
    }
    static func endpoint(_ base: String, _ path: String) throws -> URL {
        let b = base.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: b + path), let h = u.host, let s = u.scheme else { throw FeatureError("Enter the address of the AI server, for example http://localhost:11434/v1") }
        let local = h == "localhost" || h == "127.0.0.1" || h == "::1" || h.hasSuffix(".local") || h.hasPrefix("192.168.") || h.hasPrefix("10.")
        guard s == "https" || (s == "http" && local) else { throw FeatureError("Use https for servers outside your own network") }
        return u
    }
    struct Accumulator {
        private var text = "", calls: [Int: (id: String, name: String, args: String)] = [:], stop: String?, usage = AIUsage(), any = false
        mutating func feed(_ e: JSONValue) throws -> String? {
            if let m = e["error"]?["message"]?.string ?? e["error"]?.string { throw FeatureError("The AI server reported: \(m)") }
            any = true
            if let u = e["usage"], !u.isNull { usage = AIUsage(input: u["prompt_tokens"]?.int ?? 0, output: u["completion_tokens"]?.int ?? 0) }
            guard let c = e["choices"]?[0] else { return nil }
            stop = c["finish_reason"]?.string ?? stop
            for (n, t) in (c["delta"]?["tool_calls"]?.array ?? []).enumerated() {
                let i = t["index"]?.int ?? n; var x = calls[i] ?? ("", "", "")
                if let v = t["id"]?.string, !v.isEmpty { x.id = v }
                x.name += t["function"]?["name"]?.string ?? ""; x.args += t["function"]?["arguments"]?.string ?? ""; calls[i] = x
            }
            guard let d = c["delta"]?["content"]?.string, !d.isEmpty else { return nil }
            text += d; return d
        }
        func turn() throws -> AITurn {
            guard any else { throw FeatureError("The AI server sent no answer") }
            let list = calls.keys.sorted().map { i -> ToolCall in let c = calls[i]!, v = c.args.trimmed.isEmpty ? [:] : JSONValue(text: c.args); return ToolCall(id: c.id.isEmpty ? "call_\(i)" : c.id, name: c.name, raw: c.args, input: v?.object == nil ? nil : v) }
            var m: [String: JSONValue] = ["role": "assistant", "content": text.isEmpty && !list.isEmpty ? .null : .string(text)]
            if !list.isEmpty { m["tool_calls"] = .array(list.map { ["id": .string($0.id), "type": "function", "function": ["name": .string($0.name), "arguments": .string($0.input == nil ? "{}" : $0.raw.trimmed.isEmpty ? "{}" : $0.raw)]] }) }
            // Some local servers finish with "stop" although they called a tool.
            let s: AITurn.Stop = stop == "length" ? .length : stop == "content_filter" ? .refusal(nil) : !list.isEmpty ? .tools : .end
            return AITurn(message: .object(m), text: text, calls: list, stop: s, usage: usage)
        }
    }
}

import Foundation
import SwiftUI
import QoLCore
#if canImport(FoundationModels)
import FoundationModels
#endif

enum AIProvider: String, Codable, CaseIterable, Identifiable {
    case anthropic = "Anthropic", openrouter = "OpenRouter", custom = "OpenAI-compatible", apple = "Apple (on this Mac)"
    var id: String { rawValue }
    var keyName: String { switch self { case .anthropic: "ai.anthropic"; case .openrouter: "ai.openrouter"; case .custom: "ai.custom"; case .apple: "" } }
    var defaultModel: String { switch self { case .anthropic: "claude-opus-5-5"; case .openrouter: "anthropic/claude-opus-5.5"; case .custom, .apple: "" } }
}
struct AIModel: Identifiable, Equatable, Codable, Sendable {
    let id: String, name: String
    /// US dollars per million tokens.
    var input: Double? = nil, output: Double? = nil, context: Int? = nil
    var price: String? { guard let input, let output else { return nil }; return input == 0 && output == 0 ? "Free" : "$\(input.formatted(.number.precision(.significantDigits(1...3)))) in, $\(output.formatted(.number.precision(.significantDigits(1...3)))) out per million tokens" }
    static func openRouter(_ v: JSONValue) -> [AIModel] {
        (v["data"]?.array ?? []).compactMap { m in
            guard let id = m["id"]?.string, !id.hasSuffix(":batch") else { return nil }   // batch variants cannot answer a chat
            if let o = m["architecture"]?["output_modalities"]?.array, !o.contains("text") { return nil }
            func p(_ k: String) -> Double? { m["pricing"]?[k]?.double.flatMap { $0 >= 0 ? $0 * 1e6 : nil } }   // -1 means "varies"
            return AIModel(id: id, name: m["name"]?.string ?? id, input: p("prompt"), output: p("completion"), context: m["context_length"]?.int)
        }
    }
    static func list(_ v: JSONValue) -> [AIModel] { (v["data"]?.array ?? []).compactMap { m in m["id"]?.string.map { AIModel(id: $0, name: m["display_name"]?.string ?? $0, context: m["max_input_tokens"]?.int) } } }
}

/// Per-feature request settings. nil keeps the provider's or BigQoL's default.
struct AIOptions: Equatable, Sendable {
    var maxTokens: Int?
    /// Sent only where the model accepts it: current Claude models reject sampling settings.
    var temperature: Double?
    /// Stored as numbers so that "default" survives in a @Setting: maxTokens 0 and temperature below 0 mean default.
    init(maxTokens: Int = 0, temperature: Double = -1) {
        self.maxTokens = maxTokens > 0 ? maxTokens : nil
        self.temperature = temperature >= 0 ? min(temperature, 2) : nil
    }
    static let tokenChoices = [0, 1024, 4096, 8192, 16000, 32000, 64000]
    static func tokenLabel(_ n: Int) -> String { n == 0 ? "Default" : n >= 1000 ? "\(n / 1000)K" : "\(n)" }
}

/// Provider choice shared by chat, actions, agent and dictation clean-up.
@MainActor final class AISettings: ObservableObject {
    static let shared = AISettings()
    @Setting("ai.provider") var provider = AIProvider.anthropic
    @Setting("ai.models") var models: [String: String] = [:]
    @Setting("ai.customURL") var customURL = "http://localhost:11434/v1"
    @Setting("ai.effort") var effort = Effort.medium
    @Published private(set) var available: [AIModel] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    var model: String { get { models[provider.rawValue]?.nilIfEmpty ?? provider.defaultModel } set { models[provider.rawValue] = newValue.trimmed } }
    private var loadedFor: AIProvider?
    func loadModels(force: Bool = false) {
        guard !loading, force || loadedFor != provider else { return }
        loading = true; error = nil; let p = provider, base = customURL
        Task {
            defer { loading = false }
            do {
                let m: [AIModel]
                switch p {
                case .apple: m = []
                case .anthropic: guard let k = Keychain.get(p.keyName) else { throw FeatureError("Add an API key first") }; m = AIModel.list(try await API.value(URL(string: "https://api.anthropic.com/v1/models?limit=1000")!, headers: AnthropicWire.headers(k, model: nil)))
                case .openrouter: m = AIModel.openRouter(try await API.value(URL(string: "https://openrouter.ai/api/v1/models")!))
                case .custom: m = AIModel.list(try await API.value(OpenAIWire.endpoint(base, "/models"), headers: Keychain.get(p.keyName).map { ["Authorization": "Bearer \($0)"] } ?? [:]))
                }
                guard p == provider else { return }
                available = m; loadedFor = p
                if p == .custom, model.isEmpty, let f = m.first { model = f.id }
            } catch { if p == provider { available = []; self.error = error.localizedDescription } }
        }
    }
    func client() throws -> AIClient {
        let m = model, k = provider == .apple ? nil : Keychain.get(provider.keyName)
        switch provider {
        case .anthropic, .openrouter: guard k != nil else { throw FeatureError("Add your \(provider.rawValue) API key in the AI Chat settings") }
        case .custom: guard !m.isEmpty else { throw FeatureError("Choose a model in the AI Chat settings") }
        case .apple: if let w = AppleModel.unavailableReason { throw FeatureError(w) }
        }
        return AIClient(provider: provider, model: m, key: k, base: customURL, effort: effort)
    }
    func client(_ o: AIOptions) throws -> AIClient { var c = try client(); c.options = o; return c }
}

struct AIClient: Sendable {
    let provider: AIProvider, model: String, key: String?, base: String, effort: Effort
    var options = AIOptions()
    /// Temperature goes only to servers that accept it: never to Claude, whose current models answer 400.
    var sendsTemperature: Bool { provider == .custom || provider == .apple || (provider == .openrouter && !model.hasPrefix("anthropic/")) }
    /// Thinking can keep a connection quiet for minutes.
    nonisolated(unsafe) static var session: URLSession = { let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 600; c.httpAdditionalHeaders = ["User-Agent": "BigQoL/1.0"]; return URLSession(configuration: c) }()
    private var isAnthropic: Bool { provider == .anthropic }
    func user(_ t: String, png: Data? = nil) -> JSONValue { isAnthropic ? AnthropicWire.user(t, png: png) : OpenAIWire.user(t, png: png) }
    func assistant(_ t: String) -> JSONValue { ["role": "assistant", "content": .string(t)] }
    func results(_ r: [(id: String, text: String, isError: Bool)]) -> [JSONValue] { isAnthropic ? AnthropicWire.results(r) : OpenAIWire.results(r) }

    func request(system: String, messages: [JSONValue], tools: [ToolSpec]) throws -> URLRequest {
        var r: URLRequest
        if isAnthropic {
            r = URLRequest(url: AnthropicWire.url); AnthropicWire.headers(key ?? "", model: model).forEach { r.setValue($1, forHTTPHeaderField: $0) }
            r.httpBody = AnthropicWire.body(model: model, system: system, messages: messages, tools: tools, effort: effort, maxTokens: options.maxTokens ?? 32000).data
        } else {
            r = URLRequest(url: try OpenAIWire.endpoint(provider == .openrouter ? "https://openrouter.ai/api/v1" : base, "/chat/completions"))
            if let key { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            if provider == .openrouter { r.setValue("BigQoL", forHTTPHeaderField: "X-Title") }
            r.httpBody = OpenAIWire.body(model: model, system: system, messages: messages, tools: tools, maxTokens: options.maxTokens, temperature: sendsTemperature ? options.temperature : nil).data
        }
        r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.timeoutInterval = 600
        return r
    }

    /// One request. `onText` receives pieces as they arrive.
    func stream(system: String, messages: [JSONValue], tools: [ToolSpec] = [], session: URLSession = AIClient.session, onText: @escaping @MainActor (String) -> Void) async throws -> AITurn {
        if provider == .apple { return try await AppleModel.stream(system: system, messages: messages, options: options, onText: onText) }
        let (bytes, resp) = try await session.bytes(for: request(system: system, messages: messages, tools: tools))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { var d = Data(); for try await b in bytes { d.append(b); if d.count > 20000 { break } }; throw FeatureError(API.errorText(code, d, host: resp.url?.host)) }
        var p = SSEParser(), a = AnthropicWire.Accumulator(), o = OpenAIWire.Accumulator()
        func handle(_ e: SSEParser.Event) throws -> String? {
            guard e.data != "[DONE]", let v = JSONValue(text: e.data) else { return nil }
            return isAnthropic ? try a.feed(v) : try o.feed(v)
        }
        for try await b in bytes { if let e = p.feed(b), let t = try handle(e) { await onText(t) } }
        if let e = p.finish(), let t = try handle(e) { await onText(t) }
        try Task.checkCancellation()
        return isAnthropic ? try a.turn() : try o.turn()
    }

    /// Single question, plain text answer.
    func ask(_ prompt: String, system: String = "", onText: @escaping @MainActor (String) -> Void = { _ in }) async throws -> String {
        let t = try await stream(system: system, messages: [user(prompt)], onText: onText)
        if let p = Self.problem(t.stop) { throw FeatureError(p) }
        return t.text
    }
    static func problem(_ s: AITurn.Stop) -> String? {
        switch s {
        case .length: "The answer reached the length limit and is incomplete."
        case .refusal(let c): "The model declined this request\(c.map { " (\($0.replacingOccurrences(of: "_", with: " ")))" } ?? ""). Try to phrase it differently."
        case .other(let x): "The answer ended early (\(x))."
        default: nil
        }
    }
}

/// Apple's model on this Mac. No key, no network, no tools.
enum AppleModel {
    static var unavailableReason: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings to use the model on this Mac"
            case .unavailable(.modelNotReady): return "macOS is still downloading its language model"
            case .unavailable: return "This Mac does not support Apple's on-device model"
            }
        }
        #endif
        return "Apple's on-device model needs macOS 26"
    }
    /// The model's context is small, so the newest part of the conversation is kept and the rest is marked as left out.
    static func prompt(_ messages: [JSONValue], limit: Int = 9000) -> String {
        let t = messages.compactMap { m -> (String, String)? in (m["content"]?.string ?? m["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: "\n")).map { (m["role"]?.string == "assistant" ? "Assistant" : "User", $0) } }
        if t.count == 1 { return t[0].1 }
        var out: [String] = [], n = 0
        for (r, s) in t.reversed() { if n + s.count > limit, !out.isEmpty { out.insert("(earlier messages left out)", at: 0); break }; out.insert("\(r): \(s)", at: 0); n += s.count }
        return out.joined(separator: "\n\n") + "\n\nAssistant:"
    }
    static func stream(system: String, messages: [JSONValue], options: AIOptions = .init(), onText: @escaping @MainActor (String) -> Void) async throws -> AITurn {
        if messages.contains(where: { $0["content"]?.array?.contains { $0["type"]?.string != "text" } == true }) { throw FeatureError("Apple's on-device model cannot look at pictures here. Choose another provider.") }
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            let s = LanguageModelSession(instructions: system.isEmpty ? nil : system)
            var all = ""
            let g = GenerationOptions(temperature: options.temperature, maximumResponseTokens: options.maxTokens)
            do { for try await x in s.streamResponse(to: prompt(messages), options: g) { let c = x.content; if c.count > all.count, c.hasPrefix(all) { let d = String(c.dropFirst(all.count)); await onText(d) }; all = c } }
            catch let e as LanguageModelSession.GenerationError { if case .exceededContextWindowSize = e { throw FeatureError("This is too long for the model on this Mac") }; throw e }
            return AITurn(message: ["role": "assistant", "content": .string(all)], text: all)
        }
        #endif
        throw FeatureError("Apple's on-device model needs macOS 26")
    }
}

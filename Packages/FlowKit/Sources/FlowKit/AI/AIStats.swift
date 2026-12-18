import SwiftUI
import QoLCore

struct TokenUse: Equatable, Sendable { var input = 0, cacheRead = 0, cacheWrite5m = 0, cacheWrite1h = 0, output = 0
    var total: Int { input + cacheRead + cacheWrite5m + cacheWrite1h + output }
    static func + (a: Self, b: Self) -> Self { .init(input: a.input + b.input, cacheRead: a.cacheRead + b.cacheRead, cacheWrite5m: a.cacheWrite5m + b.cacheWrite5m, cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h, output: a.output + b.output) } }
struct UsageRecord: Equatable, Sendable { let key: String, tool: String, model: String, date: Date, use: TokenUse }

/// Anthropic list prices in dollars per million tokens. Models which are not listed are counted but not priced.
enum ModelPrices {
    struct Price { let input: Double, output: Double, read: Double }
    static func price(_ m: String, prompt: Int) -> Price? {
        func p(_ i: Double, _ o: Double, _ r: Double? = nil) -> Price { Price(input: i, output: o, read: r ?? i * 0.1) }
        let table: [(String, Price)] = [("claude-fable-5-2", p(8, 40, 0.2)), ("claude-fable-5-1", p(10, 50, 0.25)), ("claude-fable-5", p(10, 50)), ("claude-opus-5-5", p(4, 20, 0.2)), ("claude-opus-5", p(5, 25)), ("claude-opus-4-8", p(5, 25)), ("claude-opus-4-7", p(5, 25)), ("claude-opus-4-6", p(5, 25)),
                                        ("claude-sonnet-5-5", p(2, 10, 0.1)), ("claude-sonnet-5", p(2, 10)), ("claude-sonnet-4-6", p(3, 15)), ("claude-haiku-5-5", prompt > 100_000 ? p(0.5, 2.5) : p(0.1, 0.5)), ("claude-haiku-4-5", p(1, 5))]
        // An exact name, or the name with a date; "claude-opus-5" must not match "claude-opus-5-9".
        return table.first { m == $0.0 || (m.hasPrefix($0.0 + "-") && m.dropFirst($0.0.count + 1).count == 8 && m.dropFirst($0.0.count + 1).allSatisfy(\.isNumber)) }?.1
    }
    static func cost(_ m: String, _ u: TokenUse) -> Double? {
        let name = m.replacingOccurrences(of: "[1m]", with: "")
        guard let p = price(name, prompt: u.input + u.cacheRead + u.cacheWrite5m + u.cacheWrite1h) else { return nil }
        return (Double(u.input) * p.input + Double(u.cacheRead) * p.read + Double(u.cacheWrite5m) * p.input * 1.25 + Double(u.cacheWrite1h) * p.input * 2 + Double(u.output) * p.output) / 1e6
    }
}

/// Decodes only counters, model names and times. Message text is never decoded.
enum UsageLogs {
    private struct Claude: Decodable { struct M: Decodable { struct U: Decodable { struct C: Decodable { let ephemeral_5m_input_tokens: Int?, ephemeral_1h_input_tokens: Int? }
        let input_tokens: Int?, output_tokens: Int?, cache_read_input_tokens: Int?, cache_creation_input_tokens: Int?, cache_creation: C? }; let id: String?, model: String?, usage: U? }
        let type: String?, timestamp: String?, requestId: String?, message: M? }
    private struct Codex: Decodable { struct P: Decodable { struct I: Decodable { struct T: Decodable, Equatable { let input_tokens: Int?, cached_input_tokens: Int?, output_tokens: Int?, total_tokens: Int? }; let total_token_usage: T? }; let type: String?, model: String?, info: I? }
        let type: String?, timestamp: String?, payload: P? }

    static func lines(_ d: Data, containing marks: [String], _ f: (Data) -> Void) {
        let m = marks.map { Data($0.utf8) }; var i = d.startIndex
        while i < d.endIndex { let e = d[i...].firstIndex(of: 10) ?? d.endIndex; let l = d[i..<e]; if m.contains(where: { l.range(of: $0) != nil }) { f(Data(l)) }; i = e < d.endIndex ? d.index(after: e) : e }
    }
    /// One answer is logged several times while it streams; the last line with the same id has the final numbers.
    static func claude(_ d: Data) -> [UsageRecord] {
        var out: [String: UsageRecord] = [:]; let dec = JSONDecoder()
        lines(d, containing: ["\"usage\""]) { l in
            guard let x = try? dec.decode(Claude.self, from: l), x.type == "assistant", let m = x.message, let u = m.usage, let model = m.model, model != "<synthetic>", let t = Dates.iso(x.timestamp) else { return }
            let five = u.cache_creation?.ephemeral_5m_input_tokens, hour = u.cache_creation?.ephemeral_1h_input_tokens
            let k = "\(m.id ?? UUID().uuidString)|\(x.requestId ?? "")"
            out[k] = UsageRecord(key: k, tool: "Claude Code", model: model, date: t, use: .init(input: u.input_tokens ?? 0, cacheRead: u.cache_read_input_tokens ?? 0, cacheWrite5m: five ?? (hour == nil ? u.cache_creation_input_tokens ?? 0 : 0), cacheWrite1h: hour ?? 0, output: u.output_tokens ?? 0))
        }
        return Array(out.values)
    }
    /// Codex logs running totals; the difference to the previous total is one turn.
    static func codex(_ d: Data, file: String) -> [UsageRecord] {
        var out: [UsageRecord] = [], model = "unknown", last = (i: 0, c: 0, o: 0), n = 0; let dec = JSONDecoder()
        lines(d, containing: ["\"token_count\"", "\"turn_context\""]) { l in
            guard let x = try? dec.decode(Codex.self, from: l) else { return }
            if x.type == "turn_context" { model = x.payload?.model ?? model; return }
            guard x.payload?.type == "token_count", let t = x.payload?.info?.total_token_usage, let date = Dates.iso(x.timestamp) else { return }
            let now = (i: t.input_tokens ?? 0, c: t.cached_input_tokens ?? 0, o: t.output_tokens ?? 0)
            if now.i < last.i || now.o < last.o { last = (0, 0, 0) }   // the counter restarted
            let i = now.i - last.i, c = max(0, now.c - last.c), o = now.o - last.o; last = now
            guard i > 0 || o > 0 else { return }; n += 1
            out.append(UsageRecord(key: "\(file)#\(n)", tool: "Codex", model: model, date: date, use: .init(input: max(0, i - c), cacheRead: c, output: o)))
        }
        return out
    }
}
actor UsageScanner {
    private var cache: [String: (Date, Int, [UsageRecord])] = [:]
    func scan(home: URL, since: Date) -> [UsageRecord] {
        var seen: [String: UsageRecord] = [:], alive = Set<String>()
        for (dir, claude) in [(".claude/projects", true), (".codex/sessions", false)] {
            let en = FileManager.default.enumerator(at: home.appendingPathComponent(dir), includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
            while let u = en?.nextObject() as? URL {
                if Task.isCancelled { return [] }
                guard u.pathExtension == "jsonl", let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]), let m = v.contentModificationDate, m >= since, let s = v.fileSize else { continue }
                alive.insert(u.path); let r: [UsageRecord]
                if let c = cache[u.path], c.0 == m, c.1 == s { r = c.2 } else { r = autoreleasepool { guard let d = try? Data(contentsOf: u, options: .mappedIfSafe) else { return [] }; return (claude ? UsageLogs.claude(d) : UsageLogs.codex(d, file: u.lastPathComponent)).filter { $0.date >= since } }; cache[u.path] = (m, s, r) }
                for x in r { if let o = seen[x.key], o.use.output > x.use.output { continue }; seen[x.key] = x }   // resumed sessions repeat earlier answers
            }
        }
        // OpenCode keeps every message in one database; it is read again only when it or its write-ahead log changed.
        for db in OpenCodeStore.databases(OpenCodeStore.dataDirectory(home: home)) {
            if Task.isCancelled { return [] }
            let stamp = [db, URL(fileURLWithPath: db.path + "-wal")].compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) }
            let m = stamp.compactMap(\.contentModificationDate).max() ?? .distantPast, s = stamp.compactMap(\.fileSize).reduce(0, +)
            alive.insert(db.path); let r: [UsageRecord]
            if let c = cache[db.path], c.0 == m, c.1 == s { r = c.2 } else { r = OpenCodeStore.usage(db, since: since); cache[db.path] = (m, s, r) }
            for x in r where x.date >= since { seen[x.key] = x }
        }
        cache = cache.filter { alive.contains($0.key) }; return Array(seen.values)
    }
}
struct UsageSummary: Equatable {
    struct Row: Identifiable, Equatable { let id: String, tool: String, model: String; var use: TokenUse, cost: Double? }
    var rows: [Row] = [], today = TokenUse(), todayCost = 0.0, cost = 0.0, unpriced = false, days: [Double] = Array(repeating: 0, count: 30)
    init() {}
    init(_ r: [UsageRecord], days n: Int, now: Date = Date(), calendar: Calendar = .current) {
        let t0 = calendar.startOfDay(for: now), first = calendar.date(byAdding: .day, value: -(n - 1), to: t0)!; var by: [String: Row] = [:]
        for x in r where x.date >= first {
            let c = ModelPrices.cost(x.model, x.use), k = x.tool + "|" + x.model
            var row = by[k] ?? Row(id: k, tool: x.tool, model: x.model, use: .init(), cost: c == nil ? nil : 0); row.use = row.use + x.use; if let c { row.cost = (row.cost ?? 0) + c; cost += c } else { unpriced = true }; by[k] = row
            if x.date >= t0 { today = today + x.use; todayCost += c ?? 0 }
        }
        for x in r { if let d = calendar.dateComponents([.day], from: calendar.startOfDay(for: x.date), to: t0).day, (0..<30).contains(d) { days[29 - d] += Double(x.use.total) } }
        rows = by.values.sorted { $0.use.total == $1.use.total ? $0.id < $1.id : $0.use.total > $1.use.total }
    }
    static func tokens(_ n: Int) -> String { n.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))) }
}
@MainActor final class AIStatsFeature: Feature {
    @Published private(set) var records: [UsageRecord] = []
    @Published private(set) var summary = UsageSummary()
    @Published private(set) var credits: (left: Double, used: Double)?
    @Published private(set) var creditError: String?
    @Published private(set) var loaded = false
    @Setting("ai-stats.period") var days = 7 { didSet { summarise() } }
    @Setting("ai-stats.interval") var interval = 120.0
    @Setting("ai-stats.credits") var checkCredits = true
    @Setting("ai-stats.ignored") var ignored: [String] = [] { didSet { summarise() } }
    @Setting("ai-stats.costAlert") var costAlert = 0.0
    @Setting("ai-stats.showCost") var showCost = true
    static let tools = ["Claude Code", "Codex", "OpenCode"]
    private var alerted: String?
    private let scanner = UsageScanner(), home: URL; private var task: Task<Void, Never>?
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home; super.init(FeatureInfo(id: "ai-stats", title: "AI Usage", summary: "Counts the tokens Claude Code, Codex and OpenCode used on this Mac and shows your OpenRouter credit. Contacts openrouter.ai only if you added its key in AI Chat.", icon: "gauge.with.dots.needle.50percent", category: .ai, keywords: ["tokens", "cost", "claude code", "codex", "opencode", "credits"], limitations: "Only counters, model names and times are read from the logs, never messages. The cost is what Claude models would cost at API list prices, not what a subscription charges. Other models are counted without a price. Subscription limits are not available to apps. OpenCode is read from its database (version 1.2 and later) without changing it. Copilot CLI and Cursor are not counted: Cursor keeps no token counts on this Mac, and Copilot CLI keeps them in an undocumented form.")) }
    override func start() throws { if !Settings.isTesting { task = poll(every: interval.clamped(to: 30...3600)) { [weak self] in await self?.refresh() } } }
    private func summarise() { summary = UsageSummary(Self.counted(records, ignoring: ignored), days: days) }
    static func counted(_ r: [UsageRecord], ignoring: [String]) -> [UsageRecord] { ignoring.isEmpty ? r : r.filter { !ignoring.contains($0.tool) } }
    /// True once per day when today's estimated cost passes the limit (0 = off).
    static func shouldAlert(cost: Double, limit: Double, day: String, last: String?) -> Bool { limit > 0 && cost >= limit && day != last }
    override func stop() { task?.cancel(); task = nil; records = []; summary = UsageSummary(); credits = nil; loaded = false }
    static func credits(_ v: JSONValue) -> (left: Double, used: Double)? { guard let c = v["data"]?["total_credits"]?.double, let u = v["data"]?["total_usage"]?.double else { return nil }; return (c - u, u) }
    func refresh() async {
        let since = Calendar.current.date(byAdding: .day, value: -30, to: Calendar.current.startOfDay(for: Date()))!, r = await scanner.scan(home: home, since: since)
        guard !Task.isCancelled else { return }; records = r; summarise(); loaded = true
        let today = Dates.dayKey(Date())
        if Self.shouldAlert(cost: summary.todayCost, limit: costAlert, day: today, last: alerted) { alerted = today; Toast.show("AI use today is about \(summary.todayCost.formatted(.currency(code: "USD")))", icon: "gauge.with.dots.needle.67percent") }
        guard checkCredits, let k = Keychain.get(AIProvider.openrouter.keyName) else { credits = nil; creditError = nil; return }
        do { credits = Self.credits(try await API.value(URL(string: "https://openrouter.ai/api/v1/credits")!, headers: ["Authorization": "Bearer \(k)"])); creditError = nil } catch { if !(error is CancellationError) { creditError = error.localizedDescription } }
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "ai-stats.today", title: "AI Usage", icon: "gauge.with.dots.needle.50percent", size: .medium) { AIStatsWidget(f: self) }] }
    override var commands: [QoLCommand] { [QoLCommand(id: "ai-stats.refresh", title: "Refresh AI Usage", icon: "arrow.clockwise") { [weak self] in Task { await self?.refresh() } }] }
    override var settingsView: AnyView? { AnyView(AIStatsView(f: self)) }
}
struct AIStatsWidget: View {
    @ObservedObject var f: AIStatsFeature
    var body: some View {
        if !f.loaded { EmptyStateView("Counting…", symbol: "gauge.with.dots.needle.50percent").frame(maxHeight: .infinity) }
        else { VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) { Text(UsageSummary.tokens(f.summary.today.total)).font(.title3.weight(.semibold)).numericTransition(); Text("tokens today").font(.caption).foregroundStyle(.secondary); Spacer(); if f.showCost, f.summary.todayCost > 0 { Text("≈ \(f.summary.todayCost.formatted(.currency(code: "USD")))").font(.caption) } }
            Bars(values: f.summary.days).frame(height: 30)
            HStack { Text(f.summary.rows.first.map { "Most used: \($0.model)" } ?? "No use in \(f.days) days").lineLimit(1); Spacer(); if let c = f.credits { Text("OpenRouter \(c.left.formatted(.currency(code: "USD"))) left") } }.font(.caption2).foregroundStyle(.secondary)
        }.padding(8).springAnimation(value: f.summary.today.total) }
    }
}
struct AIStatsView: View {
    @ObservedObject var f: AIStatsFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if f.summary.cost > 0 || !f.summary.rows.isEmpty {
                HStack(spacing: 10) {
                    SummaryTile("Tokens today", value: UsageSummary.tokens(f.summary.today.total), symbol: "text.word.spacing", color: .purple)
                    if f.showCost { SummaryTile(f.days == 1 ? "Cost today" : "Cost, \(f.days) days", value: f.summary.cost.formatted(.currency(code: "USD")), symbol: "dollarsign", color: .green) }
                }
            }
            SettingsGroup("Usage", footer: "Cost at Anthropic's API list prices\(f.summary.unpriced ? "; models marked “–” have no known price" : "").") {
                GlassTabs(items: [1, 7, 30], selection: $f.days, title: { $0 == 1 ? "Today" : "\($0) Days" }).accessibilityLabel("Period").frame(maxWidth: .infinity)
                if f.summary.rows.isEmpty { Text(!f.isRunning ? "Turn on to count tokens." : f.loaded ? "No use in this period." : "Counting…").foregroundStyle(.secondary) }
                ForEach(f.summary.rows) { r in HStack { VStack(alignment: .leading) { Text(r.model); Text("\(r.tool) · \(UsageSummary.tokens(r.use.input + r.use.cacheWrite5m + r.use.cacheWrite1h)) in, \(UsageSummary.tokens(r.use.cacheRead)) cached, \(UsageSummary.tokens(r.use.output)) out").font(.caption).foregroundStyle(.secondary) }; Spacer(); if f.showCost { Text(r.cost.map { $0.formatted(.currency(code: "USD")) } ?? "–").monospacedDigit().numericTransition() } }.transition(.opacity) }
                if f.showCost, f.summary.cost > 0 { HStack { Text("Total").fontWeight(.semibold); Spacer(); Text(f.summary.cost.formatted(.currency(code: "USD"))).fontWeight(.semibold).monospacedDigit().numericTransition() }.padding(.top, 4) }
                if let c = f.credits { SettingsRow("OpenRouter credit", detail: "\(c.used.formatted(.currency(code: "USD"))) used in total") { Text(c.left.formatted(.currency(code: "USD"))) } }
                if let e = f.creditError { ErrorLine(e) }
            }.springAnimation(value: f.days)
            SettingsGroup("Cost", footer: "Estimates only; your provider's bill is what counts.") {
                Toggle("Show estimated cost", isOn: $f.showCost)
                SliderRow("Message when a day costs over", value: $f.costAlert, in: 0...200) { $0 < 1 ? "Off" : "$\(Int($0))" }
            }
            SettingsGroup("Counting", footer: "A new interval applies the next time the feature starts.") {
                ForEach(AIStatsFeature.tools, id: \.self) { t in Toggle("Count \(t)", isOn: Binding(get: { !f.ignored.contains(t) }, set: { on in f.ignored.removeAll { $0 == t }; if !on { f.ignored.append(t) } })) }
                SettingsRow("Check every") { Picker("", selection: $f.interval) { Text("1 minute").tag(60.0); Text("2 minutes").tag(120.0); Text("5 minutes").tag(300.0); Text("15 minutes").tag(900.0) }.frame(width: 120) }
                SettingsRow("Ask OpenRouter for the credit left", detail: "Contacts openrouter.ai with your key from AI Chat.") { Toggle("", isOn: $f.checkCredits) }
            }
        }
    }
}

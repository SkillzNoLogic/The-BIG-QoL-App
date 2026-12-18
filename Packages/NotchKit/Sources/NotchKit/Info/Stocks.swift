import SwiftUI
import QoLCore

struct Ticker: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case stock, crypto }
    var kind: Kind
    /// Yahoo symbol ("AAPL", "^GSPC") or CoinGecko id ("bitcoin").
    var code: String
    var name: String
    var id: String { kind.rawValue + ":" + code }
}
struct Quote: Equatable {
    var symbol: String, price: Double, previous: Double, currency: String, points: [Double], time: Date
    var change: Double { previous > 0 ? (price - previous) / previous * 100 : 0 }
    var priceText: String { price.formatted(.currency(code: currency).presentation(.narrow).precision(.fractionLength(price < 1 ? 4 : 2))) }

    static func yahoo(_ d: Data) throws -> Quote {
        struct Raw: Decodable {
            struct Chart: Decodable { var result: [Result]?; var error: Failure? }
            struct Failure: Decodable { var description: String? }
            struct Result: Decodable { var meta: Meta; var indicators: Indicators }
            struct Meta: Decodable { var currency: String?, symbol: String, regularMarketPrice: Double?, regularMarketTime: Double?, chartPreviousClose: Double?, previousClose: Double? }
            struct Indicators: Decodable { struct Q: Decodable { var close: [Double?]? }; var quote: [Q] }
            var chart: Chart
        }
        let c = try JSONDecoder().decode(Raw.self, from: d).chart
        guard let r = c.result?.first, let price = r.meta.regularMarketPrice else { throw FeatureError(c.error?.description ?? "No price for this symbol") }
        var currency = r.meta.currency ?? "USD", scale = 1.0
        // London quotes are in pence.
        if currency == "GBp" || currency == "GBX" { currency = "GBP"; scale = 0.01 }
        let pts = (r.indicators.quote.first?.close ?? []).compactMap { $0 }.map { $0 * scale }
        return Quote(symbol: r.meta.symbol, price: price * scale, previous: (r.meta.previousClose ?? r.meta.chartPreviousClose ?? price) * scale, currency: currency, points: pts, time: r.meta.regularMarketTime.map(Date.init(timeIntervalSince1970:)) ?? .distantPast)
    }
    static func coinGecko(_ d: Data, currency: String) throws -> [String: Quote] {
        struct Coin: Decodable { struct Spark: Decodable { var price: [Double] }; var id: String, symbol: String, current_price: Double?, price_change_percentage_24h: Double?, sparkline_in_7d: Spark?, last_updated: String? }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return Dictionary(try JSONDecoder().decode([Coin].self, from: d).compactMap { c in
            guard let p = c.current_price else { return nil }
            let pct = c.price_change_percentage_24h ?? 0
            // Hourly points for 7 days: draw the last day, matching the 24 h change next to it.
            return (c.id, Quote(symbol: c.symbol.uppercased(), price: p, previous: pct > -100 ? p / (1 + pct / 100) : p, currency: currency.uppercased(), points: Array((c.sparkline_in_7d?.price ?? []).suffix(24)), time: c.last_updated.flatMap(iso.date) ?? .distantPast))
        }, uniquingKeysWith: { a, _ in a })
    }
}

@MainActor
final class StocksFeature: Feature {
    /// Reset to defaults keeps these. The watch list.
    override var keysKeptOnReset: Set<String> { ["stocks.list"] }
    @Setting("stocks.list") private(set) var list = [Ticker(kind: .stock, code: "^GSPC", name: "S&P 500"), Ticker(kind: .stock, code: "AAPL", name: "Apple"), Ticker(kind: .crypto, code: "bitcoin", name: "Bitcoin")]
    @Setting("stocks.currency") var currency = "usd"
    @Setting("stocks.refresh") private(set) var refreshMinutes = 5.0
    @Setting("stocks.colors") var colors = ChangeColors.greenUp
    @Setting("stocks.sparkline") var sparkline = true
    @Setting("stocks.tileCount") var tileCount = 3
    @Setting("stocks.columns") var columns = 3
    @Published private(set) var quotes: [String: Quote] = [:]
    @Published private(set) var problems: [String: String] = [:]
    @Published private(set) var updated: Date?
    private let refresher = Refresher()
    private var task: Task<Void, Never>?

    init() {
        super.init(FeatureInfo(id: "stocks", title: "Stocks & Crypto", summary: "Prices with a small chart of the day. Contacts Yahoo Finance for stocks and CoinGecko for crypto.", icon: "chart.line.uptrend.xyaxis", category: .notch, maturity: .beta, keywords: ["shares", "bitcoin", "market", "ticker"],
                               limitations: "Prices can be 15 minutes or more behind and are not for trading. Yahoo's chart address is public but undocumented, so it may stop working."))
    }
    /// True from the beginning of `start()` until `stop()`; `isRunning` turns true only after `start()` returns.
    private var active = false
    override func start() throws { active = true; restart(runNow: true) }
    private func restart(runNow: Bool) { refresher.start(every: refreshMinutes.clamped(1...120) * 60, runNow: runNow) { [weak self] in self?.refresh() } }
    /// Every step of the slider lands here; it must not send a request each time.
    func setRefresh(_ m: Double) { refreshMinutes = m; if isRunning { restart(runNow: false) } }
    override func settingsDidReset() { quotes = [:]; problems = [:] }
    override func stop() { active = false; refresher.stop(); task?.cancel(); task = nil; quotes = [:]; problems = [:]; updated = nil }

    static func yahooURL(_ symbol: String) -> URL? {
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-.=")
        return symbol.addingPercentEncoding(withAllowedCharacters: ok).flatMap { URL(string: "https://query1.finance.yahoo.com/v8/finance/chart/\($0)?range=1d&interval=15m") }
    }
    static func coinURL(_ ids: [String], _ currency: String) -> URL? {
        var c = URLComponents(string: "https://api.coingecko.com/api/v3/coins/markets")
        c?.queryItems = [.init(name: "vs_currency", value: currency), .init(name: "ids", value: ids.joined(separator: ",")), .init(name: "sparkline", value: "true")]
        return c?.url
    }
    func refresh() {
        // Settings can change while the feature is off; only a running feature contacts the services.
        guard active, !Settings.isTesting else { return }
        task?.cancel()
        let list = list, currency = currency
        task = Task {
            var q = quotes, bad: [String: String] = [:], any = false
            for t in list where t.kind == .stock {
                guard !Task.isCancelled, let u = Self.yahooURL(t.code) else { continue }
                do { q[t.id] = try Quote.yahoo(await HTTP.data(u)); any = true } catch { bad[t.id] = error.localizedDescription }
            }
            let coins = list.filter { $0.kind == .crypto }
            if !coins.isEmpty, let u = Self.coinURL(coins.map(\.code), currency) {
                do {
                    let r = try Quote.coinGecko(await HTTP.data(u), currency: currency); any = true
                    for c in coins { if let x = r[c.code] { q[c.id] = x } else { bad[c.id] = "Unknown coin" } }
                } catch { for c in coins { bad[c.id] = error.localizedDescription } }
            }
            guard !Task.isCancelled else { return }
            quotes = q; problems = bad; if any { updated = .now }
        }
    }
    func add(_ t: Ticker) { if !list.contains(where: { $0.id == t.id }) { list.append(t); refresh() } }
    func remove(_ t: Ticker) { list.removeAll { $0.id == t.id }; quotes[t.id] = nil }
    func move(_ t: Ticker, _ d: Int) { if let i = list.firstIndex(of: t), list.indices.contains(i + d) { list.swapAt(i, i + d) } }

    static func search(_ q: String) async throws -> [Ticker] {
        struct Coins: Decodable { struct C: Decodable { var id: String, name: String, symbol: String }; var coins: [C] }
        struct Yahoo: Decodable { struct Q: Decodable { var symbol: String?, shortname: String?, longname: String?, quoteType: String? }; var quotes: [Q] }
        var a = URLComponents(string: "https://query1.finance.yahoo.com/v1/finance/search"), b = URLComponents(string: "https://api.coingecko.com/api/v3/search")
        a?.queryItems = [.init(name: "q", value: q), .init(name: "quotesCount", value: "6"), .init(name: "newsCount", value: "0")]; b?.queryItems = [.init(name: "query", value: q)]
        guard let ua = a?.url, let ub = b?.url else { return [] }
        async let y = try? HTTP.json(ua, as: Yahoo.self); async let c = try? HTTP.json(ub, as: Coins.self)
        let (yy, cc) = await (y, c)
        guard yy != nil || cc != nil else { throw FeatureError("Search is not reachable right now.") }
        return (yy?.quotes ?? []).filter { $0.quoteType != "CRYPTOCURRENCY" }.compactMap { x in x.symbol.map { Ticker(kind: .stock, code: $0, name: x.shortname ?? x.longname ?? $0) } }.prefix(5)
            + (cc?.coins ?? []).prefix(4).map { Ticker(kind: .crypto, code: $0.id, name: "\($0.name) (\($0.symbol))") }
    }
    func inject(_ q: [String: Quote]) { quotes = q; updated = .now }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "stocks.tile", title: "Stocks", icon: "chart.line.uptrend.xyaxis", size: .medium) { StocksTile(f: self) }, NotchWidget(id: "stocks.page", title: "Markets", icon: "chart.line.uptrend.xyaxis", size: .page) { StocksPage(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(StocksSettings(f: self)) }
}

/// Which way is green.
enum ChangeColors: String, Codable, CaseIterable, Identifiable {
    case greenUp, redUp
    var id: String { rawValue }
    var title: String { self == .greenUp ? "Green when up" : "Red when up" }
    func color(_ change: Double) -> Color { (change >= 0) == (self == .greenUp) ? Ink.green : Ink.red }
}

private struct StocksSettings: View {
    @ObservedObject var f: StocksFeature
    @State private var q = ""
    @State private var hits: [Ticker] = []
    @State private var note: String?
    @State private var dragging: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            list
            SettingsGroup("Appearance", footer: "Red when up is the convention in mainland China, Japan, Korea and Taiwan.") {
                ChoiceRow("Colours", ChangeColors.allCases, selection: $f.colors) { $0.title }
                SwitchRow("Small chart of the day", isOn: $f.sparkline)
                StepperRow("Symbols on the Home widget", value: $f.tileCount, in: 1...3)
                StepperRow("Columns on the Markets tab", value: $f.columns, in: 2...4)
            }
            SettingsGroup("Updates", footer: "Each refresh asks Yahoo Finance once per stock and CoinGecko once for all coins.") {
                SliderRow("Refresh every", value: Binding(get: { f.refreshMinutes }, set: f.setRefresh), in: 1...60) { "\(Int($0)) min" }
            }
        }
    }
    private var list: some View {
        SettingsGroup("Watch list", footer: "Stocks from Yahoo Finance, crypto from CoinGecko. Prices may be delayed. Drag to change the order.") {
            ForEach(f.list) { t in
                HStack {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                    IconTile(t.kind == .crypto ? "bitcoinsign" : "building.columns.fill", color: t.kind == .crypto ? .orange : .blue, size: 22)
                    Text(t.name); if t.kind == .stock { GlassBadge(t.code) }
                    if let p = f.problems[t.id] { GlassBadge(p, color: .orange, icon: "exclamationmark.triangle").lineLimit(1) }
                    Spacer()
                    Button { Motion.animate { f.move(t, -1) } } label: { Image(systemName: "chevron.up") }.disabled(f.list.first == t).accessibilityLabel("Move \(t.name) up")
                    Button { Motion.animate { f.remove(t) } } label: { Image(systemName: "minus.circle") }.accessibilityLabel("Remove \(t.name)")
                }
                .buttonStyle(.borderless)
                .reorderable(t.id, dragging: $dragging) { from, to in
                    // One step at a time, as the up button does.
                    guard let x = f.list.firstIndex(where: { $0.id == from }), let y = f.list.firstIndex(where: { $0.id == to }) else { return }
                    for _ in 0..<abs(y - x) { if let i = f.list.firstIndex(where: { $0.id == from }) { f.move(f.list[i], y > x ? 1 : -1) } }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            GlassSearchField("Search companies, funds or coins and press Return", text: $q).onSubmit {
                let t = q.trimmingCharacters(in: .whitespaces); guard !t.isEmpty else { return }
                note = "Searching…"; Task { do { hits = try await StocksFeature.search(t); note = hits.isEmpty ? "Nothing found" : nil } catch { note = error.localizedDescription } }
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary).transition(.opacity) }
            ForEach(hits) { h in
                Button { Motion.animate { f.add(h); hits = []; q = "" } } label: { Label("\(h.name)\(h.kind == .stock ? " – " + h.code : "")", systemImage: "plus.circle") }.buttonStyle(.borderless)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            SettingsRow("Currency for crypto") { Picker("Currency", selection: Binding(get: { f.currency }, set: { f.currency = $0; f.refresh() })) { ForEach(["usd", "eur", "gbp", "jpy", "cad", "aud", "chf"], id: \.self) { Text($0.uppercased()).tag($0) } }.fixedSize() }
        }
        .springAnimation(value: f.list.map(\.id))
        .springAnimation(value: hits.map(\.id))
        .springAnimation(value: note)
    }
}

struct Sparkline: View {
    var points: [Double]
    var baseline: Double?
    var color: Color
    var body: some View {
        Canvas { g, s in
            guard points.count > 1 else { return }
            let all = points + (baseline.map { [$0] } ?? []), lo = all.min() ?? 0, hi = all.max() ?? 1, span = hi - lo == 0 ? 1 : hi - lo
            func y(_ v: Double) -> CGFloat { 1.5 + (s.height - 3) * (1 - (v - lo) / span) }
            var p = Path()
            for (i, v) in points.enumerated() { let q = CGPoint(x: s.width * CGFloat(i) / CGFloat(points.count - 1), y: y(v)); if i == 0 { p.move(to: q) } else { p.addLine(to: q) } }
            if let b = baseline { var l = Path(); l.move(to: CGPoint(x: 0, y: y(b))); l.addLine(to: CGPoint(x: s.width, y: y(b))); g.stroke(l, with: .color(.white.opacity(0.2)), style: StrokeStyle(lineWidth: 1, dash: [2, 3])) }
            var a = p; a.addLine(to: CGPoint(x: s.width, y: s.height)); a.addLine(to: CGPoint(x: 0, y: s.height)); a.closeSubpath()
            g.fill(a, with: .linearGradient(Gradient(colors: [color.opacity(0.28), color.opacity(0)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: s.height)))
            g.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }.accessibilityHidden(true)
    }
}
struct ChangeText: View {
    let change: Double
    var colors = ChangeColors.greenUp
    var body: some View {
        Text((change >= 0 ? "▲ " : "▼ ") + String(format: "%.2f%%", abs(change))).font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(colors.color(change))
            .counting(change)
    }
}
struct StocksTile: View {
    @ObservedObject var f: StocksFeature
    var body: some View {
        if f.list.isEmpty { EmptyHint(icon: "chart.line.uptrend.xyaxis", title: "Add symbols in Settings") }
        else {
            VStack(spacing: 4) {
                ForEach(f.list.prefix(f.tileCount.clamped(1...3))) { t in
                    let q = f.quotes[t.id]
                    HStack(spacing: 10) {
                        Text(t.name).font(.system(size: 12, weight: .semibold)).lineLimit(1).frame(width: 84, alignment: .leading)
                        if let q {
                            if f.sparkline { Sparkline(points: q.points, baseline: q.previous, color: f.colors.color(q.change)).frame(height: 20) } else { Spacer() }
                            VStack(alignment: .trailing, spacing: 0) { Text(q.priceText).font(.system(size: 11.5, weight: .semibold, design: .rounded)).monospacedDigit().counting(q.price); ChangeText(change: q.change, colors: f.colors) }.fixedSize()
                        } else { Spacer(); Text(f.problems[t.id] != nil ? "Unavailable" : "Loading…").notchCaption() }
                    }.frame(maxHeight: .infinity)
                }
            }.help("Prices may be delayed")
        }
    }
}
struct StocksPage: View {
    @ObservedObject var f: StocksFeature
    var body: some View {
        if f.list.isEmpty { EmptyHint(icon: "chart.line.uptrend.xyaxis", title: "Nothing on the watch list", detail: "Add companies, funds or coins in Settings.") }
        else {
            VStack(spacing: 8) {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: f.columns.clamped(2...4)), spacing: 8) {
                        ForEach(f.list) { t in
                            let q = f.quotes[t.id]
                            VStack(alignment: .leading, spacing: 3) {
                                HStack { Text(t.name).font(.system(size: 12, weight: .semibold)).lineLimit(1); Spacer(minLength: 4); if let q { ChangeText(change: q.change, colors: f.colors).fixedSize() } }
                                if let q { if f.sparkline { Sparkline(points: q.points, baseline: q.previous, color: f.colors.color(q.change)) } else { Spacer(minLength: 0) }; Text(q.priceText).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit().counting(q.price) }
                                else { Text(f.problems[t.id] ?? "Loading…").notchCaption().frame(maxHeight: .infinity) }
                            }.padding(10).frame(height: 96).notchCard(13).hoverLift()
                        }
                    }.glassGroup(spacing: 4)
                }.scrollIndicators(.never)
                HStack { Text("May be delayed · Yahoo Finance, CoinGecko"); Spacer(); if let u = f.updated { Text("Updated \(u.formatted(.dateTime.hour().minute()))") }; GlyphButton("arrow.clockwise", "Refresh", size: 20) { f.refresh() } }.font(.system(size: 10)).foregroundStyle(Ink.tertiary)
            }
        }
    }
}

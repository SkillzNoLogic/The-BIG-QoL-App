import SwiftUI
import QoLCore

/// Amounts in the smallest unit of their currency.
struct Sale: Equatable, Sendable { let source: String; let amount: Int; let currency: String; let date: Date; var isOrder = true }

enum SalesAPI {
    static let zeroDecimal: Set<String> = ["BIF", "CLP", "DJF", "GNF", "JPY", "KMF", "KRW", "MGA", "PYG", "RWF", "UGX", "VND", "VUV", "XAF", "XOF", "XPF"]
    static func major(_ a: Int, _ c: String) -> Double { zeroDecimal.contains(c) ? Double(a) : ["BHD", "JOD", "KWD", "OMR", "TND"].contains(c) ? Double(a) / 1000 : Double(a) / 100 }

    /// Balance transactions: charges positive, refunds and disputes negative. Payouts are moves, not revenue.
    static func stripe(_ v: JSONValue) -> [Sale] {
        (v["data"]?.array ?? []).compactMap { t in
            guard let ty = t["type"]?.string, let a = t["amount"]?.int, let c = t["currency"]?.string, let d = t["created"]?.double else { return nil }
            let income = ["charge", "payment"].contains(ty)
            guard income || ["refund", "payment_refund", "refund_failure", "payment_failure_refund"].contains(ty) || (ty == "adjustment" && t["reporting_category"]?.string?.hasPrefix("dispute") == true) else { return nil }
            return Sale(source: "Stripe", amount: a, currency: c.uppercased(), date: Date(timeIntervalSince1970: d), isOrder: income)
        }
    }
    /// Gumroad reports `price` in US cents.
    static func gumroad(_ v: JSONValue) -> [Sale] {
        (v["sales"]?.array ?? []).compactMap { s in
            guard let a = s["price"]?.int, let d = Dates.iso(s["created_at"]?.string), s["refunded"]?.bool != true, s["chargedback"]?.bool != true, s["test"]?.bool != true else { return nil }
            return Sale(source: "Gumroad", amount: a - (s["amount_refunded_in_cents"]?.int ?? 0), currency: "USD", date: d)
        }
    }
    static func lemon(_ v: JSONValue) -> [Sale] {
        (v["data"]?.array ?? []).compactMap { o in
            guard let a = o["attributes"], ["paid", "partial_refund"].contains(a["status"]?.string ?? ""), a["test_mode"]?.bool != true, let n = a["total_usd"]?.int, let d = Dates.iso(a["created_at"]?.string) else { return nil }
            return Sale(source: "Lemon Squeezy", amount: n - (a["refunded_amount_usd"]?.int ?? 0), currency: "USD", date: d)
        }
    }

    static func fetchStripe(_ key: String, since: Date) async throws -> [Sale] {
        var out: [Sale] = [], after: String?
        for _ in 0..<30 {
            let v = try await API.value(API.url("https://api.stripe.com/v1/balance_transactions", [("limit", "100"), ("created[gte]", "\(Int(since.timeIntervalSince1970))")] + (after.map { [("starting_after", $0)] } ?? []))!, headers: ["Authorization": "Bearer \(key)"])
            out += stripe(v)
            guard v["has_more"]?.bool == true, let l = v["data"]?.array?.last?["id"]?.string else { return out }; after = l
        }
        throw FeatureError("Stripe: more than 3,000 transactions in 30 days, which is too many to add up here")
    }
    static func fetchGumroad(_ key: String, since: Date) async throws -> [Sale] {
        var out: [Sale] = [], page: String?
        // `after` is a date without time; go one day back and filter exactly.
        let day = Dates.dayKey(since.addingTimeInterval(-86400))
        for _ in 0..<100 {
            let v = try await API.value(API.url("https://api.gumroad.com/v2/sales", [("after", day)] + (page.map { [("page_key", $0)] } ?? []))!, headers: ["Authorization": "Bearer \(key)"])
            guard v["success"]?.bool == true else { throw FeatureError("Gumroad: \(v["message"]?.string ?? "request refused")") }
            out += gumroad(v); guard let n = v["next_page_key"]?.string else { return out.filter { $0.date >= since } }; page = n
        }
        throw FeatureError("Gumroad: too many sales in 30 days to add up here")
    }
    static func fetchLemon(_ key: String, since: Date) async throws -> [Sale] {
        var out: [Sale] = []
        for n in 1...30 {
            let v = try await API.value(API.url("https://api.lemonsqueezy.com/v1/orders", [("page[size]", "100"), ("page[number]", "\(n)"), ("sort", "-createdAt")])!, headers: ["Authorization": "Bearer \(key)", "Accept": "application/vnd.api+json"])
            out += lemon(v)
            let oldest = v["data"]?.array?.last?["attributes"]?["created_at"]?.string.flatMap(Dates.iso)
            if oldest.map({ $0 < since }) ?? true || (v["meta"]?["page"]?["lastPage"]?.int ?? n) <= n { return out.filter { $0.date >= since } }
        }
        throw FeatureError("Lemon Squeezy: too many orders in 30 days to add up here")
    }
}
struct SalesSummary: Equatable {
    var today: [String: Int] = [:], week: [String: Int] = [:], month: [String: Int] = [:], orders = 0, days: [Double] = []
    init() {}
    /// Currencies are never mixed. The bars show the currency with the largest total.
    init(_ s: [Sale], now: Date = Date(), calendar: Calendar = .current) {
        let t0 = calendar.startOfDay(for: now), w0 = calendar.date(byAdding: .day, value: -6, to: t0)!, m0 = calendar.date(byAdding: .day, value: -29, to: t0)!
        for x in s where x.date >= m0 {
            month[x.currency, default: 0] += x.amount
            if x.date >= w0 { week[x.currency, default: 0] += x.amount }
            if x.date >= t0 { today[x.currency, default: 0] += x.amount; if x.isOrder { orders += 1 } }
        }
        days = Array(repeating: 0, count: 30)
        guard let main = month.max(by: { SalesAPI.major($0.value, $0.key) < SalesAPI.major($1.value, $1.key) })?.key else { return }
        for x in s where x.currency == main { if let d = calendar.dateComponents([.day], from: m0, to: calendar.startOfDay(for: x.date)).day, (0..<30).contains(d) { days[d] += SalesAPI.major(x.amount, main) } }
    }
    static func text(_ d: [String: Int]) -> String { d.isEmpty ? "0" : d.sorted { $0.key < $1.key }.map { SalesAPI.major($0.value, $0.key).formatted(.currency(code: $0.key)) }.joined(separator: " + ") }
}
@MainActor final class SalesFeature: Feature {
    static let sources: [(name: String, key: String, hint: String)] = [("Stripe", "sales.stripe", "Restricted key with read access to balance transactions"), ("Gumroad", "sales.gumroad", "Access token with view_sales"), ("Lemon Squeezy", "sales.lemon", "API key")]
    @Published private(set) var summary = SalesSummary()
    @Setting("sales.interval") var interval = 900.0
    @Setting("sales.paused") var paused: [String] = []
    @Setting("sales.notifyOrders") var notifyOrders = false
    @Setting("sales.hideAmounts") var hideAmounts = false
    private var lastOrders: (day: String, count: Int)?
    @Published private(set) var errors: [String] = []
    @Published private(set) var updated: Date?
    @Published private(set) var connected = false
    private var task: Task<Void, Never>?
    init() { super.init(FeatureInfo(id: "sales", title: "Sales", summary: "Revenue of today, 7 and 30 days from Stripe, Gumroad and Lemon Squeezy. Contacts only the services you add a key for.", icon: "chart.bar", category: .integrations, keywords: ["revenue", "stripe", "gumroad", "lemon squeezy", "money"], limitations: "Amounts are before the provider's fees. Currencies are listed separately, not converted; Gumroad and Lemon Squeezy report in US dollars.")) }
    override func start() throws { if !Settings.isTesting { task = poll(every: interval.clamped(to: 300...86400)) { [weak self] in await self?.refresh() } } }
    override func stop() { task?.cancel(); task = nil; summary = SalesSummary(); updated = nil; lastOrders = nil }
    /// New orders since the last check today; 0 on the first check of a day.
    static func newOrders(_ count: Int, day: String, last: (day: String, count: Int)?) -> Int { guard let last, last.day == day else { return 0 }; return max(0, count - last.count) }
    func amount(_ s: String) -> String { hideAmounts ? "•••" : s }
    func refresh() async {
        let since = Calendar.current.date(byAdding: .day, value: -29, to: Calendar.current.startOfDay(for: Date()))!
        var all: [Sale] = [], errs: [String] = [], any = false
        for s in Self.sources where !paused.contains(s.name) {
            guard let k = Keychain.get(s.key) else { continue }; any = true
            do { all += try await (s.name == "Stripe" ? SalesAPI.fetchStripe(k, since: since) : s.name == "Gumroad" ? SalesAPI.fetchGumroad(k, since: since) : SalesAPI.fetchLemon(k, since: since)) } catch { errs.append(error.localizedDescription) }
        }
        guard !Task.isCancelled else { return }
        connected = any; summary = SalesSummary(all); errors = errs; updated = Date()
        let day = Dates.dayKey(Date()), n = Self.newOrders(summary.orders, day: day, last: lastOrders)
        if notifyOrders, n > 0 { Toast.show("\(n) new order\(n == 1 ? "" : "s") today", icon: "chart.bar") }
        lastOrders = (day, summary.orders)
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "sales.revenue", title: "Sales", icon: "chart.bar", size: .medium) { SalesWidget(f: self) }] }
    override var commands: [QoLCommand] { [QoLCommand(id: "sales.refresh", title: "Refresh Sales", icon: "arrow.clockwise") { [weak self] in Task { await self?.refresh() } }] }
    override var settingsView: AnyView? { AnyView(SalesSettings(f: self)) }
}
struct Bars: View { let values: [Double]; var color = Color.accentColor
    var body: some View { let m = max(values.max() ?? 0, 0.0001); HStack(alignment: .bottom, spacing: 2) { ForEach(Array(values.enumerated()), id: \.offset) { _, v in GeometryReader { g in VStack { Spacer(minLength: 0); UnevenRoundedRectangle(topLeadingRadius: 2.5, topTrailingRadius: 2.5, style: .continuous).fill(v > 0 ? AnyShapeStyle(color.gradient) : AnyShapeStyle(.quaternary)).frame(height: max(2, g.size.height * max(0, v) / m)) } } } }.springAnimation(value: values).accessibilityHidden(true) } }
struct SalesWidget: View {
    @ObservedObject var f: SalesFeature
    var body: some View {
        if !f.connected, f.errors.isEmpty { EmptyStateView(f.updated == nil ? "Loading…" : "No account", message: f.updated == nil ? nil : "Add a key in the Sales settings.", symbol: "chart.bar").frame(maxHeight: .infinity) }
        else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) { Text(f.amount(SalesSummary.text(f.summary.today))).font(.title3.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6).numericTransition(); Text("today, \(f.summary.orders) orders").font(.caption).foregroundStyle(.secondary) }
                Bars(values: f.summary.days).frame(height: 30)
                HStack { Text("7 days \(f.amount(SalesSummary.text(f.summary.week)))"); Spacer(); Text("30 days \(f.amount(SalesSummary.text(f.summary.month)))") }.font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                if let e = f.errors.first { ErrorLine(e) }
            }.padding(8).springAnimation(value: f.summary.today)
        }
    }
}
struct SalesSettings: View { @ObservedObject var f: SalesFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Accounts", footer: "Keys are kept in your Keychain and sent only to the service they belong to.") { ForEach(SalesFeature.sources, id: \.key) { s in KeyField(title: s.name, key: s.key, detail: s.hint) { Task { await f.refresh() } } }; ForEach(f.errors, id: \.self) { ErrorLine($0) } }
            SettingsGroup("Sources", footer: "A paused service keeps its key but is not contacted.") {
                ForEach(SalesFeature.sources, id: \.key) { s in Toggle("Include \(s.name)", isOn: Binding(get: { !f.paused.contains(s.name) }, set: { on in f.paused.removeAll { $0 == s.name }; if !on { f.paused.append(s.name) }; Task { await f.refresh() } })) }
            }
            SettingsGroup("Display and alerts") {
                Toggle("Hide amounts in the notch", isOn: $f.hideAmounts)
                Toggle("Show a message for new orders", isOn: $f.notifyOrders)
                SettingsRow("Check every", detail: "Applies the next time the feature starts.") { Picker("", selection: $f.interval) { Text("5 minutes").tag(300.0); Text("15 minutes").tag(900.0); Text("1 hour").tag(3600.0); Text("6 hours").tag(21600.0) }.frame(width: 120) }
            }
        }
    }
}

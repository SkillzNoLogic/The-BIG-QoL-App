import SwiftUI
import QoLCore

// MARK: Countdowns

struct Countdown: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var date: Date
    var yearly = false
    var hue = 0.08
    /// Next occurrence: yearly ones roll over the day after.
    func target(_ now: Date, _ cal: Calendar = .current) -> Date {
        let today = cal.startOfDay(for: now), d = cal.startOfDay(for: date)
        guard yearly, d < today else { return d }
        let c = cal.dateComponents([.month, .day], from: d)
        if cal.component(.month, from: today) == c.month, cal.component(.day, from: today) == c.day { return today }
        // 29 February falls on 1 March in other years.
        return cal.nextDate(after: today, matching: c, matchingPolicy: .nextTime).map(cal.startOfDay) ?? d
    }
    func days(_ now: Date, _ cal: Calendar = .current) -> Int { cal.dateComponents([.day], from: cal.startOfDay(for: now), to: target(now, cal)).day ?? 0 }
    /// The big figure and the words under it, in the unit chosen.
    static func figure(_ d: Int, unit: CountdownUnit) -> (number: String, label: String) {
        guard d != 0 else { return ("Today", "") }
        let n = abs(d), past = d < 0
        switch unit {
        case .days: return ("\(n)", label(d))
        case .weeks where n >= 7:
            let w = n / 7, r = n % 7
            return (r == 0 ? "\(w) w" : "\(w) w \(r) d", past ? "ago" : "to go")
        case .months where n >= 60:
            let m = Int((Double(n) / 30.44).rounded())
            return ("\(m)", m == 1 ? (past ? "month ago" : "month to go") : (past ? "months ago" : "months to go"))
        default: return ("\(n)", label(d))
        }
    }
    static func label(_ d: Int) -> String { d == 0 ? "today" : d == 1 ? "day to go" : d > 0 ? "days to go" : d == -1 ? "day ago" : "days ago" }
}

enum CountdownUnit: String, Codable, CaseIterable, Identifiable {
    case days, weeks, months
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

@MainActor
final class CountdownsFeature: Feature {
    /// Reset to defaults keeps these. The countdowns.
    override var keysKeptOnReset: Set<String> { ["countdowns.items"] }
    @Setting("countdowns.items") var items: [Countdown] = []
    @Setting("countdowns.unit") var unit = CountdownUnit.days
    @Setting("countdowns.hidePast") var hidePast = false
    /// Seconds between countdowns on the widget; 0 to change only on click.
    @Setting("countdowns.rotate") var rotate = 0.0
    @Setting("countdowns.size") var size = TextScale.regular
    init() { super.init(FeatureInfo(id: "countdowns", title: "Countdowns", summary: "Days until birthdays, trips and deadlines.", icon: "calendar.badge.clock", category: .notch, keywords: ["days until", "birthday", "deadline"])) }
    var sorted: [Countdown] { Self.order(items, now: .now, hidePast: hidePast) }
    static func order(_ items: [Countdown], now: Date, hidePast: Bool) -> [Countdown] {
        items.filter { !hidePast || $0.days(now) >= 0 }.sorted { a, b in let x = a.days(now), y = b.days(now); return (x < 0 ? 1 : 0, abs(x)) < (y < 0 ? 1 : 0, abs(y)) }
    }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "countdowns.tile", title: "Countdown", icon: "calendar.badge.clock", size: .small) { CountdownTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(CountdownSettings(f: self)) }
}
private struct CountdownSettings: View {
    @ObservedObject var f: CountdownsFeature
    var body: some View {
        countdowns
        SettingsGroup("Widget") {
            ChoiceRow("Count in", CountdownUnit.allCases, selection: $f.unit) { $0.title }
            ChoiceRow("Number size", TextScale.allCases, selection: $f.size) { $0.title }
            SliderRow("Show the next one every", value: $f.rotate, in: 0...60) { $0 < 3 ? "Only on click" : "\(Int($0)) s" }
            SwitchRow("Hide dates that have passed", isOn: $f.hidePast)
        }
    }
    private var countdowns: some View {
        SettingsGroup("Countdowns") {
            if f.items.isEmpty { EmptyStateView("Nothing to count down to yet", message: "Birthdays, trips and deadlines appear on the widget.", symbol: "calendar.badge.clock").padding(-20) }
            ForEach($f.items) { $i in
                HStack {
                    TextField("Title", text: $i.title).textFieldStyle(.roundedBorder)
                    DatePicker("Date", selection: $i.date, displayedComponents: .date).labelsHidden()
                    Toggle("Every year", isOn: $i.yearly)
                    Slider(value: $i.hue, in: 0...1) { Text("Colour") }.labelsHidden().frame(width: 60).tint(Color(hue: i.hue, saturation: 0.6, brightness: 1))
                    Button { Motion.animate { f.items.removeAll { $0.id == i.id } } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Remove \(i.title)")
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            Button("Add countdown") { f.items.append(Countdown(title: "New countdown", date: Calendar.current.date(byAdding: .day, value: 30, to: .now) ?? .now, hue: Double.random(in: 0...1))) }.glassButtonStyle()
        }
    }
}
struct CountdownTile: View {
    @ObservedObject var f: CountdownsFeature
    @State private var index = 0
    var body: some View {
        let list = f.sorted
        if list.isEmpty { EmptyHint(icon: "calendar.badge.plus", title: f.items.isEmpty ? "Add one in Settings" : "All dates have passed") }
        else if f.rotate >= 3, list.count > 1 {
            TimelineView(.periodic(from: .now, by: f.rotate)) { t in card(list, Int(t.date.timeIntervalSinceReferenceDate / f.rotate) + index) }
        } else { card(list, index) }
    }
    private func card(_ list: [Countdown], _ at: Int) -> some View {
        let c = list[at % list.count], d = c.days(.now), tint = Color(hue: c.hue, saturation: 0.55, brightness: 1), fig = Countdown.figure(d, unit: f.unit)
            let long = fig.number.count > 4
            return Button { withAnimation(Motion.content) { index += 1 } } label: {
                VStack(alignment: .leading, spacing: 0) {
                    Text(c.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint).lineLimit(2).multilineTextAlignment(.leading).contentTransition(.opacity)
                    Spacer(minLength: 0)
                    Text(fig.number).notchNumber((d == 0 || long ? 26 : 36) * f.size.factor).lineLimit(1).minimumScaleFactor(0.6).counting(fig.number)
                    HStack { if !fig.label.isEmpty { Text(fig.label).notchCaption() }; Spacer(); if list.count > 1 { Text("\(at % list.count + 1)/\(list.count)").font(.system(size: 10)).foregroundStyle(Ink.tertiary) } }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).contentShape(.rect)
            }.buttonStyle(.pressable).springAnimation(value: c.id).help(list.count > 1 ? "Show the next one" : c.title)
    }
}

// MARK: World clock

struct WorldCity: Codable, Hashable, Identifiable {
    var zone: String
    var name: String
    var id: String { zone + name }
    static func all() -> [WorldCity] {
        TimeZone.knownTimeZoneIdentifiers.filter { $0.contains("/") }.map { WorldCity(zone: $0, name: ($0.split(separator: "/").last.map(String.init) ?? $0).replacingOccurrences(of: "_", with: " ")) }.sorted { $0.name < $1.name }
    }
    static func search(_ q: String, _ all: [WorldCity]) -> [WorldCity] {
        guard !q.isEmpty else { return all }
        return all.filter { c in
            c.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil || (TimeZone(identifier: c.zone)?.localizedName(for: .generic, locale: .current)?.range(of: q, options: .caseInsensitive) != nil)
        }
    }
    /// "+3 h", "−5:30 h", "Same time", plus the day when it differs.
    static func offset(_ z: TimeZone, from home: TimeZone, at d: Date) -> String {
        let m = (z.secondsFromGMT(for: d) - home.secondsFromGMT(for: d)) / 60
        var s = m == 0 ? "Same time" : (m > 0 ? "+" : "−") + (m % 60 == 0 ? "\(abs(m) / 60) h" : String(format: "%d:%02d h", abs(m) / 60, abs(m) % 60))
        var a = Calendar(identifier: .gregorian); a.timeZone = home; var b = a; b.timeZone = z
        let x = a.dateComponents([.year, .month, .day], from: d), y = b.dateComponents([.year, .month, .day], from: d)
        if x != y { s += m > 0 ? ", tomorrow" : ", yesterday" }
        return s
    }
}

enum ClockFace: String, Codable, CaseIterable, Identifiable {
    case analog, digital
    var id: String { rawValue }
    var title: String { self == .analog ? "Hands" : "Digits" }
}

@MainActor
final class WorldClockFeature: Feature {
    /// Reset to defaults keeps these. The cities.
    override var keysKeptOnReset: Set<String> { ["world-clock.cities"] }
    @Setting("world-clock.cities") var cities = [WorldCity(zone: "America/New_York", name: "New York"), WorldCity(zone: "Europe/London", name: "London"), WorldCity(zone: "Asia/Tokyo", name: "Tokyo")]
    @Setting("world-clock.face") var face = ClockFace.analog
    @Setting("world-clock.clock") var clock = ClockFormat.system
    @Setting("world-clock.offset") var showOffset = true
    @Setting("world-clock.count") var count = 4
    /// This Mac's own time before the cities.
    @Setting("world-clock.local") var showLocal = false
    /// Cities on the widget, with this Mac's time first when asked.
    static func shown(_ cities: [WorldCity], count: Int, local: Bool, here: TimeZone = .current) -> [WorldCity] {
        let mine = WorldCity(zone: here.identifier, name: "Here")
        return Array(((local ? [mine] : []) + cities).prefix(count.clamped(1...5)))
    }
    init() { super.init(FeatureInfo(id: "world-clock", title: "World Clock", summary: "The time in other cities.", icon: "globe", category: .notch, keywords: ["time zone", "cities"])) }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "world-clock.tile", title: "World Clock", icon: "globe", size: .medium) { WorldClockTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(WorldClockSettings(f: self)) }
}
private struct WorldClockSettings: View {
    @ObservedObject var f: WorldClockFeature
    @State private var query = ""
    @State private var dragging: String?
    private let all = WorldCity.all()
    var body: some View {
        cities
        SettingsGroup("Widget") {
            ChoiceRow("Clocks", ClockFace.allCases, selection: $f.face) { $0.title }
            ChoiceRow("Times", ClockFormat.allCases, selection: $f.clock) { $0.title }
            StepperRow("Clocks on the widget", value: $f.count, in: 2...5)
            SwitchRow("This Mac's time first", isOn: $f.showLocal)
            SwitchRow("Difference to your time", isOn: $f.showOffset)
        }
    }
    private var cities: some View {
        SettingsGroup("Cities", footer: "The notch shows the first \(f.count.clamped(1...5) - (f.showLocal ? 1 : 0)). Drag to change the order.") {
            ForEach(f.cities) { c in
                HStack {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                    Text(c.name)
                    if let z = TimeZone(identifier: c.zone) { GlassBadge(WorldCity.offset(z, from: .current, at: .now)) }
                    Spacer()
                    Button { if let i = f.cities.firstIndex(of: c), i > 0 { Motion.animate { f.cities.swapAt(i, i - 1) } } } label: { Image(systemName: "chevron.up") }.disabled(f.cities.first == c).accessibilityLabel("Move \(c.name) up")
                    Button { Motion.animate { f.cities.removeAll { $0 == c } } } label: { Image(systemName: "minus.circle") }.accessibilityLabel("Remove \(c.name)")
                }
                .buttonStyle(.borderless)
                .reorderable(c.id, dragging: $dragging) { from, to in
                    guard let x = f.cities.firstIndex(where: { $0.id == from }), let y = f.cities.firstIndex(where: { $0.id == to }) else { return }
                    f.cities.move(fromOffsets: IndexSet(integer: x), toOffset: y > x ? y + 1 : y)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            GlassSearchField("Search cities or time zones", text: $query)
            if !query.isEmpty {
                ForEach(WorldCity.search(query, all).filter { !f.cities.contains($0) }.prefix(8)) { c in
                    Button { Motion.animate { f.cities.append(c); query = "" } } label: { Label("\(c.name) (\(c.zone))", systemImage: "plus.circle") }.buttonStyle(.borderless)
                        .transition(.opacity)
                }
            }
        }
        .springAnimation(value: f.cities)
        .springAnimation(value: query.isEmpty)
    }
}
struct WorldClockTile: View {
    @ObservedObject var f: WorldClockFeature
    var body: some View {
        if f.cities.isEmpty { EmptyHint(icon: "globe", title: "Add cities in Settings") }
        else {
            TimelineView(.periodic(from: Calendar.current.dateInterval(of: .minute, for: .now)?.start ?? .now, by: 10)) { t in
                HStack(spacing: 6) {
                    ForEach(WorldClockFeature.shown(f.cities, count: f.count, local: f.showLocal)) { c in
                        let z = TimeZone(identifier: c.zone) ?? .current
                        VStack(spacing: 5) {
                            if f.face == .analog { AnalogClock(date: t.date, zone: z).frame(width: 46, height: 46) }
                            else { Text(f.clock.time(t.date, zone: z)).notchNumber(17).lineLimit(1).minimumScaleFactor(0.6).frame(height: 46).counting(f.clock.time(t.date, zone: z)) }
                            Text(c.name).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                            if f.showOffset { Text(WorldCity.offset(z, from: .current, at: t.date)).font(.system(size: 9.5)).foregroundStyle(Ink.tertiary).lineLimit(1).minimumScaleFactor(0.7) }
                        }.frame(maxWidth: .infinity).accessibilityElement(children: .ignore).accessibilityLabel("\(c.name), \(f.clock.time(t.date, zone: z, weekday: true))").help(f.clock.time(t.date, zone: z, weekday: true))
                    }
                }
            }
        }
    }
    static func time(_ d: Date, _ z: TimeZone) -> String { var s = Date.FormatStyle.dateTime.weekday(.abbreviated).hour().minute(); s.timeZone = z; return d.formatted(s) }
}
/// White by day, dark by night.
struct AnalogClock: View {
    let date: Date, zone: TimeZone
    var body: some View {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        let h = cal.component(.hour, from: date), m = cal.component(.minute, from: date), day = (6..<18).contains(h), fg: Color = day ? .black : .white
        return Canvas { g, s in
            let c = CGPoint(x: s.width / 2, y: s.height / 2), r = s.width / 2
            g.fill(Path(ellipseIn: CGRect(origin: .zero, size: s)), with: .color(day ? .white.opacity(0.94) : .white.opacity(0.14)))
            func at(_ a: Double, _ l: Double) -> CGPoint { CGPoint(x: c.x + sin(a) * r * l, y: c.y - cos(a) * r * l) }
            for i in 0..<12 { let a = Double(i) / 12 * 2 * .pi; var p = Path(); p.move(to: at(a, 0.84)); p.addLine(to: at(a, 0.92)); g.stroke(p, with: .color(fg.opacity(i % 3 == 0 ? 0.7 : 0.25)), lineWidth: 1) }
            for (a, l, w) in [((Double(h % 12) + Double(m) / 60) / 12 * 2 * .pi, 0.48, 2.6), (Double(m) / 60 * 2 * .pi, 0.74, 1.8)] {
                var p = Path(); p.move(to: c); p.addLine(to: at(a, l)); g.stroke(p, with: .color(fg), style: StrokeStyle(lineWidth: w, lineCap: .round))
            }
            g.fill(Path(ellipseIn: CGRect(x: c.x - 2, y: c.y - 2, width: 4, height: 4)), with: .color(Ink.orange))
        }
    }
}

// MARK: Year progress

enum PeriodProgress {
    static func of(_ c: Calendar.Component, _ now: Date, _ cal: Calendar = .current) -> Double {
        guard let i = cal.dateInterval(of: c, for: now), i.duration > 0 else { return 0 }
        return min(1, max(0, now.timeIntervalSince(i.start) / i.duration))
    }
}
/// Which stretch of time the widget shows.
enum ProgressPeriod: String, Codable, CaseIterable, Identifiable {
    case year, month, week, day
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var component: Calendar.Component { switch self { case .year: .year; case .month: .month; case .week: .weekOfYear; case .day: .day } }
    /// Cells drawn and the one we are in (1-based): days, or hours for a day.
    func cells(_ now: Date, _ cal: Calendar = .current) -> (total: Int, current: Int) {
        switch self {
        case .year: (cal.range(of: .day, in: .year, for: now)?.count ?? 365, cal.ordinality(of: .day, in: .year, for: now) ?? 1)
        case .month: (cal.range(of: .day, in: .month, for: now)?.count ?? 30, cal.component(.day, from: now))
        case .week: (7, cal.ordinality(of: .weekday, in: .weekOfYear, for: now) ?? 1)
        case .day: (24, cal.component(.hour, from: now) + 1)
        }
    }
    func heading(_ now: Date, _ cal: Calendar = .current) -> String {
        switch self {
        case .year: now.formatted(.dateTime.year())
        case .month: now.formatted(.dateTime.month(.wide))
        case .week: "Week \(cal.component(.weekOfYear, from: now))"
        case .day: now.formatted(.dateTime.weekday(.wide))
        }
    }
    func left(_ now: Date, _ cal: Calendar = .current) -> String {
        let c = cells(now, cal), n = c.total - c.current
        return self == .day ? (n == 1 ? "1 hour left" : "\(n) hours left") : (n == 1 ? "1 day left" : "\(n) days left")
    }
}

enum ProgressStyle: String, Codable, CaseIterable, Identifiable {
    case dots, bar
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

@MainActor
final class YearProgressFeature: Feature {
    @Setting("year-progress.period") var period = ProgressPeriod.year
    @Setting("year-progress.style") var style = ProgressStyle.dots
    @Setting("year-progress.color") var color = Accent.automatic
    @Setting("year-progress.left") var showLeft = true
    @Setting("year-progress.percent") var showPercent = true
    init() { super.init(FeatureInfo(id: "year-progress", title: "Year Progress", summary: "How much of the year, month and day has passed.", icon: "circle.grid.3x3.fill", category: .notch)) }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "year-progress.tile", title: "Year Progress", icon: "circle.grid.3x3.fill", size: .medium) { YearProgressTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(YearProgressSettings(f: self)) }
}

private struct YearProgressSettings: View {
    @ObservedObject var f: YearProgressFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Content") {
                ChoiceRow("Show", ProgressPeriod.allCases, selection: $f.period) { $0.title }
                SwitchRow("Percentage", isOn: $f.showPercent)
                SwitchRow("Days left", detail: "Hours left when showing a day.", isOn: $f.showLeft)
            }
            SettingsGroup("Appearance") {
                ChoiceRow("Style", ProgressStyle.allCases, selection: $f.style) { $0.title }
                AccentRow("Colour", selection: $f.color, automatic: Ink.orange, automaticHelp: "Orange")
            }
        }
    }
}

struct YearProgressTile: View {
    @ObservedObject var f: YearProgressFeature
    var body: some View {
        TimelineView(.everyMinute) { t in
            let p = f.period, y = PeriodProgress.of(p.component, t.date), c = p.cells(t.date), tint = f.color.color(Ink.orange)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(p.heading(t.date)).notchTitle()
                    if f.showPercent { Text("\(Int(y * 100))%").font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(tint).counting(Int(y * 100)) }
                    Spacer()
                    if f.showLeft { Text(p.left(t.date)).notchCaption() }
                }
                if f.style == .bar {
                    VStack(spacing: 6) {
                        LevelBar(value: y, color: tint, height: 10, label: p.title)
                        HStack { Text(c.current == 1 ? "Started" : "\(c.current - 1) done").notchCaption(); Spacer(); Text("\(c.total) in all").notchCaption() }
                    }.frame(maxHeight: .infinity)
                } else {
                    Canvas { g, s in
                        let days = c.total, today = c.current
                        let cols = days > 60 ? 38 : days > 24 ? 16 : days > 7 ? 12 : 7
                        let rows = Int((Double(days) / Double(cols)).rounded(.up)), px = s.width / CGFloat(cols), p = min(px, s.height / CGFloat(rows)), d = p * 0.62
                        for i in 0..<days {
                            let r = CGRect(x: CGFloat(i % cols) * px + (px - d) / 2, y: CGFloat(i / cols) * p + (p - d) / 2, width: d, height: d)
                            g.fill(Path(ellipseIn: r), with: .color(i + 1 == today ? tint : i + 1 < today ? .white.opacity(0.85) : .white.opacity(0.16)))
                        }
                    }
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel("\(Int(y * 100)) percent of the \(p.rawValue) has passed, \(p.left(t.date))")
        }
    }
}

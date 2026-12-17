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
    static func label(_ d: Int) -> String { d == 0 ? "today" : d == 1 ? "day to go" : d > 0 ? "days to go" : d == -1 ? "day ago" : "days ago" }
}

@MainActor
final class CountdownsFeature: Feature {
    @Setting("countdowns.items") var items: [Countdown] = []
    init() { super.init(FeatureInfo(id: "countdowns", title: "Countdowns", summary: "Days until birthdays, trips and deadlines.", icon: "calendar.badge.clock", category: .notch, keywords: ["days until", "birthday", "deadline"])) }
    var sorted: [Countdown] { items.sorted { a, b in let x = a.days(.now), y = b.days(.now); return (x < 0 ? 1 : 0, abs(x)) < (y < 0 ? 1 : 0, abs(y)) } }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "countdowns.tile", title: "Countdown", icon: "calendar.badge.clock", size: .small) { CountdownTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(CountdownSettings(f: self)) }
}
private struct CountdownSettings: View {
    @ObservedObject var f: CountdownsFeature
    var body: some View {
        SettingsGroup("Countdowns") {
            if f.items.isEmpty { Text("Nothing to count down to yet.").foregroundStyle(.secondary) }
            ForEach($f.items) { $i in
                HStack {
                    TextField("Title", text: $i.title).textFieldStyle(.roundedBorder)
                    DatePicker("Date", selection: $i.date, displayedComponents: .date).labelsHidden()
                    Toggle("Every year", isOn: $i.yearly)
                    Slider(value: $i.hue, in: 0...1) { Text("Colour") }.labelsHidden().frame(width: 60).tint(Color(hue: i.hue, saturation: 0.6, brightness: 1))
                    Button { f.items.removeAll { $0.id == i.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Remove \(i.title)")
                }
            }
            Button("Add countdown") { f.items.append(Countdown(title: "New countdown", date: Calendar.current.date(byAdding: .day, value: 30, to: .now) ?? .now, hue: Double.random(in: 0...1))) }
        }
    }
}
struct CountdownTile: View {
    @ObservedObject var f: CountdownsFeature
    @State private var index = 0
    var body: some View {
        let list = f.sorted
        if list.isEmpty { EmptyHint(icon: "calendar.badge.plus", title: "Add one in Settings") }
        else {
            let c = list[index % list.count], d = c.days(.now), tint = Color(hue: c.hue, saturation: 0.55, brightness: 1)
            Button { withAnimation(Motion.content) { index += 1 } } label: {
                VStack(alignment: .leading, spacing: 0) {
                    Text(c.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Text(d == 0 ? "Today" : "\(abs(d))").notchNumber(d == 0 ? 26 : 36).contentTransition(.numericText())
                    HStack { if d != 0 { Text(Countdown.label(d)).notchCaption() }; Spacer(); if list.count > 1 { Text("\(index % list.count + 1)/\(list.count)").font(.system(size: 10)).foregroundStyle(Ink.tertiary) } }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).contentShape(.rect)
            }.buttonStyle(.plain).help(list.count > 1 ? "Show the next one" : c.title)
        }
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

@MainActor
final class WorldClockFeature: Feature {
    @Setting("world-clock.cities") var cities = [WorldCity(zone: "America/New_York", name: "New York"), WorldCity(zone: "Europe/London", name: "London"), WorldCity(zone: "Asia/Tokyo", name: "Tokyo")]
    init() { super.init(FeatureInfo(id: "world-clock", title: "World Clock", summary: "The time in other cities.", icon: "globe", category: .notch, keywords: ["time zone", "cities"])) }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "world-clock.tile", title: "World Clock", icon: "globe", size: .medium) { WorldClockTile(f: self) }] }
    override var settingsView: AnyView? { AnyView(WorldClockSettings(f: self)) }
}
private struct WorldClockSettings: View {
    @ObservedObject var f: WorldClockFeature
    @State private var query = ""
    private let all = WorldCity.all()
    var body: some View {
        SettingsGroup("Cities", footer: "The notch shows the first four.") {
            ForEach(f.cities) { c in
                HStack {
                    Text(c.name); Spacer()
                    Button { if let i = f.cities.firstIndex(of: c), i > 0 { f.cities.swapAt(i, i - 1) } } label: { Image(systemName: "chevron.up") }.disabled(f.cities.first == c).accessibilityLabel("Move \(c.name) up")
                    Button { f.cities.removeAll { $0 == c } } label: { Image(systemName: "minus.circle") }.accessibilityLabel("Remove \(c.name)")
                }.buttonStyle(.borderless)
            }
            TextField("Search cities or time zones", text: $query).textFieldStyle(.roundedBorder)
            if !query.isEmpty {
                ForEach(WorldCity.search(query, all).filter { !f.cities.contains($0) }.prefix(8)) { c in
                    Button { f.cities.append(c); query = "" } label: { Label("\(c.name) (\(c.zone))", systemImage: "plus.circle") }.buttonStyle(.borderless)
                }
            }
        }
    }
}
struct WorldClockTile: View {
    @ObservedObject var f: WorldClockFeature
    var body: some View {
        if f.cities.isEmpty { EmptyHint(icon: "globe", title: "Add cities in Settings") }
        else {
            TimelineView(.periodic(from: Calendar.current.dateInterval(of: .minute, for: .now)?.start ?? .now, by: 10)) { t in
                HStack(spacing: 6) {
                    ForEach(f.cities.prefix(4)) { c in
                        let z = TimeZone(identifier: c.zone) ?? .current
                        VStack(spacing: 5) {
                            ClockFace(date: t.date, zone: z).frame(width: 46, height: 46)
                            Text(c.name).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                            Text(WorldCity.offset(z, from: .current, at: t.date)).font(.system(size: 9.5)).foregroundStyle(Ink.tertiary).lineLimit(1).minimumScaleFactor(0.7)
                        }.frame(maxWidth: .infinity).accessibilityElement(children: .ignore).accessibilityLabel("\(c.name), \(Self.time(t.date, z))").help(Self.time(t.date, z))
                    }
                }
            }
        }
    }
    static func time(_ d: Date, _ z: TimeZone) -> String { var s = Date.FormatStyle.dateTime.weekday(.abbreviated).hour().minute(); s.timeZone = z; return d.formatted(s) }
}
/// White by day, dark by night.
struct ClockFace: View {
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
@MainActor
final class YearProgressFeature: Feature {
    init() { super.init(FeatureInfo(id: "year-progress", title: "Year Progress", summary: "How much of the year, month and day has passed.", icon: "circle.grid.3x3.fill", category: .notch)) }
    override var notchWidgets: [NotchWidget] { [NotchWidget(id: "year-progress.tile", title: "Year Progress", icon: "circle.grid.3x3.fill", size: .medium) { YearProgressTile() }] }
}
struct YearProgressTile: View {
    var body: some View {
        TimelineView(.everyMinute) { t in
            let y = PeriodProgress.of(.year, t.date), days = Calendar.current.range(of: .day, in: .year, for: t.date)?.count ?? 365, today = Calendar.current.component(.dayOfYear, from: t.date)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(t.date, format: .dateTime.year()).notchTitle()
                    Text("\(Int(y * 100))%").font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(Ink.orange)
                    Spacer()
                    Text("\(days - today) days left").notchCaption()
                }
                Canvas { g, s in
                    let cols = 38, rows = Int((Double(days) / Double(cols)).rounded(.up)), p = min(s.width / CGFloat(cols), s.height / CGFloat(rows)), px = s.width / CGFloat(cols), d = p * 0.62
                    for i in 0..<days {
                        let r = CGRect(x: CGFloat(i % cols) * px + (px - d) / 2, y: CGFloat(i / cols) * p + (p - d) / 2, width: d, height: d)
                        g.fill(Path(ellipseIn: r), with: .color(i + 1 == today ? Ink.orange : i + 1 < today ? .white.opacity(0.85) : .white.opacity(0.16)))
                    }
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel("\(Int(y * 100)) percent of the year has passed, \(days - today) days left")
        }
    }
}

import SwiftUI
import AppKit
import QoLCore

struct WeatherPlace: Codable, Equatable, Identifiable {
    var name: String, region: String, latitude: Double, longitude: Double
    var id: String { "\(latitude),\(longitude)" }
}
struct GeocodingReply: Decodable {
    struct Hit: Decodable { var name: String, latitude: Double, longitude: Double, country: String?, admin1: String? }
    var results: [Hit]?
    var places: [WeatherPlace] { (results ?? []).map { WeatherPlace(name: $0.name, region: [$0.admin1, $0.country].compactMap { $0 }.joined(separator: ", "), latitude: $0.latitude, longitude: $0.longitude) } }
}

/// open-meteo.com forecast, reduced to what is drawn.
struct Forecast: Equatable {
    struct Hour: Equatable { var time: Date, temperature: Double, code: Int }
    struct Day: Equatable { var date: Date, low: Double, high: Double, code: Int, rain: Int? }
    var temperature = 0.0, feels = 0.0, humidity = 0.0, wind = 0.0, code = 0, isDay = true
    var hours: [Hour] = [], days: [Day] = []
    var zone = TimeZone.current
    var windUnit = "km/h"

    static func decode(_ d: Data) throws -> Forecast {
        struct Raw: Decodable {
            struct Current: Decodable { var temperature_2m: Double, apparent_temperature: Double?, is_day: Int?, weather_code: Int?, wind_speed_10m: Double?, relative_humidity_2m: Double? }
            struct Hourly: Decodable { var time: [String], temperature_2m: [Double?], weather_code: [Int?] }
            struct Daily: Decodable { var time: [String], weather_code: [Int?], temperature_2m_max: [Double?], temperature_2m_min: [Double?], precipitation_probability_max: [Double?]? }
            var timezone: String?, current: Current, hourly: Hourly, daily: Daily, current_units: [String: String]?
        }
        let r = try JSONDecoder().decode(Raw.self, from: d)
        var f = Forecast()
        f.zone = r.timezone.flatMap(TimeZone.init(identifier:)) ?? .current
        f.temperature = r.current.temperature_2m; f.feels = r.current.apparent_temperature ?? f.temperature; f.code = r.current.weather_code ?? 0
        f.isDay = r.current.is_day != 0; f.wind = r.current.wind_speed_10m ?? 0; f.humidity = r.current.relative_humidity_2m ?? 0; f.windUnit = r.current_units?["wind_speed_10m"] ?? "km/h"
        let h = DateFormatter(); h.locale = Locale(identifier: "en_US_POSIX"); h.timeZone = f.zone; h.dateFormat = "yyyy-MM-dd'T'HH:mm"
        let y = DateFormatter(); y.locale = h.locale; y.timeZone = f.zone; y.dateFormat = "yyyy-MM-dd"
        f.hours = zip(r.hourly.time, zip(r.hourly.temperature_2m, r.hourly.weather_code)).compactMap { t, v in
            guard let d = h.date(from: t), let temp = v.0 else { return nil }; return Hour(time: d, temperature: temp, code: v.1 ?? 0) }
        f.days = r.daily.time.indices.compactMap { i in
            guard let d = y.date(from: r.daily.time[i]), r.daily.temperature_2m_max.indices.contains(i), r.daily.temperature_2m_min.indices.contains(i), let hi = r.daily.temperature_2m_max[i], let lo = r.daily.temperature_2m_min[i] else { return nil }
            let p = r.daily.precipitation_probability_max
            return Day(date: d, low: lo, high: hi, code: r.daily.weather_code.indices.contains(i) ? r.daily.weather_code[i] ?? 0 : 0, rain: p.flatMap { $0.indices.contains(i) ? $0[i].map { Int($0) } : nil })
        }
        return f
    }
    func upcoming(_ n: Int, _ now: Date) -> [Hour] { Array(hours.filter { $0.time > now.addingTimeInterval(-3600) }.prefix(n)) }

    /// WMO weather interpretation codes.
    static func describe(_ c: Int, day: Bool = true) -> (icon: String, text: String) {
        switch c {
        case 0: (day ? "sun.max.fill" : "moon.stars.fill", "Clear")
        case 1: (day ? "sun.max.fill" : "moon.fill", "Mostly clear")
        case 2: (day ? "cloud.sun.fill" : "cloud.moon.fill", "Partly cloudy")
        case 3: ("cloud.fill", "Cloudy")
        case 45, 48: ("cloud.fog.fill", "Fog")
        case 51...57: ("cloud.drizzle.fill", "Drizzle")
        case 61, 63, 80, 81: ("cloud.rain.fill", "Rain")
        case 65, 82: ("cloud.heavyrain.fill", "Heavy rain")
        case 66, 67: ("cloud.sleet.fill", "Freezing rain")
        case 71...77, 85, 86: ("cloud.snow.fill", "Snow")
        case 95...99: ("cloud.bolt.rain.fill", "Thunderstorm")
        default: ("cloud.fill", "Unknown")
        }
    }
}

/// Repeats work while the Mac is awake; runs again after sleep when the data is old.
@MainActor
final class Refresher {
    private var timer: Timer?, wake: NSObjectProtocol?
    private var last = Date.distantPast
    /// `runNow` false only changes the interval, for example while a slider is dragged; nothing is fetched right away.
    func start(every s: Double, runNow: Bool = true, _ f: @escaping @MainActor () -> Void) {
        stop()
        let run: @MainActor () -> Void = { [weak self] in self?.last = Date(); f() }
        let t = Timer.scheduledTimer(withTimeInterval: s, repeats: true) { _ in MainActor.assumeIsolated { run() } }
        t.tolerance = s * 0.1; timer = t
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Wi-Fi needs a moment after waking.
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if let self, self.timer != nil, Date().timeIntervalSince(self.last) > s * 0.5 { run() } }
            }
        }
        if runNow { run() }
    }
    func stop() { timer?.invalidate(); timer = nil; if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }; wake = nil }
}

@MainActor
final class WeatherFeature: Feature {
    /// Reset to defaults keeps these. The chosen city.
    override var keysKeptOnReset: Set<String> { ["weather.place"] }
    @Setting("weather.place") private(set) var place: WeatherPlace? = nil
    @Setting("weather.fahrenheit") var fahrenheit = Locale.current.measurementSystem == .us
    @Setting("weather.wind") private(set) var wind = WindUnit.automatic
    @Setting("weather.refresh") private(set) var refreshMinutes = 20.0
    @Setting("weather.hours") var hours = 8
    @Setting("weather.days") var days = 5
    @Setting("weather.feels") var showFeels = true
    @Setting("weather.showWind") var showWind = true
    @Setting("weather.humidity") var showHumidity = true
    @Setting("weather.tileRange") var tileRange = true
    @Setting("weather.clock") var clock = ClockFormat.system
    @Published private(set) var forecast: Forecast?
    @Published private(set) var updated: Date?
    @Published private(set) var problem: String?
    private let refresher = Refresher()
    private var task: Task<Void, Never>?

    init() { super.init(FeatureInfo(id: "weather", title: "Weather", summary: "Forecast for a city you choose. Contacts open-meteo.com; your location is not read.", icon: "cloud.sun", category: .notch, keywords: ["forecast", "temperature", "rain"])) }
    /// True from the beginning of `start()` until `stop()`; `isRunning` turns true only after `start()` returns.
    private var active = false
    override func start() throws { active = true; restart(runNow: true) }
    private func restart(runNow: Bool) { refresher.start(every: refreshMinutes.clamped(5...180) * 60, runNow: runNow) { [weak self] in self?.refresh() } }
    override func settingsDidReset() { forecast = nil }
    /// Every step of the slider lands here; it must not send a request each time.
    func setRefresh(_ m: Double) { refreshMinutes = m; if isRunning { restart(runNow: false) } }
    func setFahrenheit(_ on: Bool) { fahrenheit = on; forecast = nil; refresh() }
    func setWind(_ w: WindUnit) { wind = w; forecast = nil; refresh() }
    override func stop() { active = false; refresher.stop(); task?.cancel(); task = nil; forecast = nil; updated = nil; problem = nil }

    static func url(_ p: WeatherPlace, fahrenheit: Bool, wind: WindUnit = .automatic) -> URL? {
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        c?.queryItems = [("latitude", "\(p.latitude)"), ("longitude", "\(p.longitude)"), ("current", "temperature_2m,apparent_temperature,is_day,weather_code,wind_speed_10m,relative_humidity_2m"), ("hourly", "temperature_2m,weather_code"),
                         ("daily", "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"), ("timezone", "auto"), ("forecast_days", "6")].map { URLQueryItem(name: $0, value: $1) }
            + (fahrenheit ? [URLQueryItem(name: "temperature_unit", value: "fahrenheit")] : [])
            + (wind.parameter(fahrenheit: fahrenheit).map { [URLQueryItem(name: "wind_speed_unit", value: $0)] } ?? [])
        return c?.url
    }
    func refresh() {
        // Settings can change while the feature is off; only a running feature contacts the service.
        guard active, let p = place, let u = Self.url(p, fahrenheit: fahrenheit, wind: wind), !Settings.isTesting else { return }
        task?.cancel()
        task = Task {
            do { let f = try Forecast.decode(await HTTP.data(u)); guard !Task.isCancelled else { return }; forecast = f; updated = .now; problem = nil }
            catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
    func choose(_ p: WeatherPlace) { place = p; forecast = nil; refresh() }
    static func search(_ q: String) async throws -> [WeatherPlace] {
        var c = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        c?.queryItems = [.init(name: "name", value: q), .init(name: "count", value: "6"), .init(name: "language", value: Locale.current.language.languageCode?.identifier ?? "en")]
        guard let u = c?.url else { return [] }
        return try await HTTP.json(u, as: GeocodingReply.self).places
    }
    func inject(_ f: Forecast, _ p: WeatherPlace) { forecast = f; place = p; updated = .now }
    override var notchWidgets: [NotchWidget] {
        [NotchWidget(id: "weather.tile", title: "Weather", icon: "cloud.sun.fill", size: .small) { WeatherTile(f: self) }, NotchWidget(id: "weather.page", title: "Weather", icon: "cloud.sun.fill", size: .page) { WeatherPage(f: self) }]
    }
    override var settingsView: AnyView? { AnyView(WeatherSettings(f: self)) }
}

/// Unit of the wind speed. Automatic is km/h, or mph with Fahrenheit, as before.
enum WindUnit: String, Codable, CaseIterable, Identifiable {
    case automatic, kmh, ms, mph, kn
    var id: String { rawValue }
    var title: String { switch self { case .automatic: "Automatic"; case .kmh: "km/h"; case .ms: "m/s"; case .mph: "mph"; case .kn: "Knots" } }
    /// Open-Meteo's `wind_speed_unit`, nil for its default (km/h).
    func parameter(fahrenheit: Bool) -> String? {
        switch self {
        case .automatic: fahrenheit ? "mph" : nil
        case .kmh: nil
        default: rawValue
        }
    }
}

private struct WeatherSettings: View {
    @ObservedObject var f: WeatherFeature
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup("Place", footer: "Weather data by Open-Meteo.com (CC BY 4.0)") {
                SettingsRow("City") { Text(f.place.map { "\($0.name), \($0.region)" } ?? "None").foregroundStyle(.secondary) }
                PlaceSearch(f: f, dark: false)
            }
            SettingsGroup("Units") {
                SettingsRow("Temperature") { GlassTabs(selection: Binding(get: { f.fahrenheit }, set: f.setFahrenheit), items: [(false, "Celsius", nil), (true, "Fahrenheit", nil)]).fixedSize() }
                ChoiceRow("Wind", WindUnit.allCases, selection: Binding(get: { f.wind }, set: f.setWind)) { $0.title }
                ChoiceRow("Times", ClockFormat.allCases, selection: $f.clock) { $0.title }
            }
            SettingsGroup("Content") {
                StepperRow("Hours on the Weather tab", value: $f.hours, in: 4...10)
                StepperRow("Days on the Weather tab", value: $f.days, in: 3...5)
                SwitchRow("Feels like", isOn: $f.showFeels)
                SwitchRow("Wind", isOn: $f.showWind)
                SwitchRow("Humidity", isOn: $f.showHumidity)
                SwitchRow("Today's high and low on the widget", isOn: $f.tileRange)
            }
            SettingsGroup("Updates") {
                SliderRow("Refresh every", value: Binding(get: { f.refreshMinutes }, set: f.setRefresh), in: 10...120) { "\(Int($0)) min" }
            }
        }
    }
}

struct PlaceSearch: View {
    @ObservedObject var f: WeatherFeature
    var dark = true
    @State private var q = ""
    @State private var hits: [WeatherPlace] = []
    @State private var note: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dark { NotchField("Type a city and press Return", text: $q, icon: "magnifyingglass", onSubmit: go) } else { GlassSearchField("Type a city and press Return", text: $q).onSubmit(go) }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary).transition(.opacity) }
            ForEach(hits) { h in
                Button { Motion.animate { f.choose(h); hits = []; q = "" } } label: { HStack { Text(h.name).fontWeight(.semibold); Text(h.region).foregroundStyle(.secondary).lineLimit(1); Spacer() }.font(.system(size: 12)).contentShape(.rect) }
                    .buttonStyle(.pressable).hoverLift()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .springAnimation(value: hits.map(\.id))
        .springAnimation(value: note)
    }
    private func go() {
        let t = q.trimmingCharacters(in: .whitespaces); guard !t.isEmpty else { return }
        note = "Searching…"
        Task { do { hits = try await WeatherFeature.search(t); note = hits.isEmpty ? "No city found" : nil } catch { note = error.localizedDescription } }
    }
}

struct WeatherIcon: View {
    let code: Int; var day = true; var size: CGFloat
    var body: some View {
        let d = Forecast.describe(code, day: day), plain = d.icon.hasPrefix("sun") || d.icon.hasPrefix("moon")
        Image(systemName: d.icon).symbolRenderingMode(plain ? .monochrome : .multicolor).foregroundStyle(d.icon.hasPrefix("sun") ? Ink.yellow : Color(red: 0.8, green: 0.84, blue: 1)).font(.system(size: size))
            .contentTransition(.symbolEffect(.replace)).springAnimation(value: d.icon).accessibilityLabel(d.text)
    }
}
struct WeatherTile: View {
    @ObservedObject var f: WeatherFeature
    var body: some View {
        if let w = f.forecast, let p = f.place {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) { Text("\(Int(w.temperature.rounded()))°").notchNumber(34).springAnimation(value: Int(w.temperature.rounded())); Spacer(); WeatherIcon(code: w.code, day: w.isDay, size: 22).padding(.top, 5) }
                Spacer(minLength: 0)
                Text(Forecast.describe(w.code, day: w.isDay).text).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                HStack(spacing: 4) { Text(p.name).lineLimit(1); if f.tileRange, let d = w.days.first { Text("\(Int(d.high.rounded()))° / \(Int(d.low.rounded()))°").monospacedDigit().fixedSize() } }.notchCaption()
            }
        } else if f.place == nil { EmptyHint(icon: "location.magnifyingglass", title: "Choose a city") }
        else if let p = f.problem { EmptyHint(icon: "wifi.exclamationmark", title: "No forecast").help(p) } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}
/// A day's temperature range. Grows out from its low end when the page appears.
private struct RangeBar: View {
    var start: Double, length: Double
    @State private var shown = false
    var body: some View {
        GeometryReader { g in
            Capsule().fill(.white.opacity(0.12)).overlay(alignment: .leading) {
                Capsule().fill(LinearGradient(colors: [Ink.blue, Ink.yellow, Ink.orange], startPoint: .leading, endPoint: .trailing))
                    .frame(width: g.size.width * (shown ? length : 0.02)).offset(x: g.size.width * start)
            }
        }
        .springAnimation(value: shown).springAnimation(value: length)
        .onAppear { shown = true }
    }
}

struct WeatherPage: View {
    @ObservedObject var f: WeatherFeature
    var body: some View {
        if let w = f.forecast, let p = f.place {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(p.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 10) { Text("\(Int(w.temperature.rounded()))°").notchNumber(54).springAnimation(value: Int(w.temperature.rounded())); WeatherIcon(code: w.code, day: w.isDay, size: 34) }
                    Text(Forecast.describe(w.code, day: w.isDay).text).font(.system(size: 13, weight: .medium))
                    Spacer()
                    VStack(alignment: .leading, spacing: 3) {
                        if f.showFeels { Label("Feels like \(Int(w.feels.rounded()))°", systemImage: "thermometer.medium") }
                        if f.showWind { Label("\(Int(w.wind.rounded())) \(w.windUnit)", systemImage: "wind") }
                        if f.showHumidity { Label("\(Int(w.humidity))% humidity", systemImage: "humidity") }
                    }.notchCaption()
                    Spacer()
                    if let problem = f.problem { Text("Not updated: \(problem)").font(.system(size: 9.5)).foregroundStyle(Ink.orange).lineLimit(1) } else if let u = f.updated { Text("Open-Meteo · \(f.clock.time(u))").font(.system(size: 9.5)).foregroundStyle(Ink.tertiary) }
                }.frame(width: 168, alignment: .leading)
                VStack(spacing: 12) {
                    HStack(spacing: 0) {
                        ForEach(w.upcoming(f.hours.clamped(4...10), .now), id: \.time) { h in
                            VStack(spacing: 6) { Text(f.clock == .system ? h.time.formatted(hour(w.zone)) : f.clock.hour(h.time, zone: w.zone)).font(.system(size: 10)).foregroundStyle(Ink.secondary); WeatherIcon(code: h.code, day: day(h.time, w.zone), size: 15).frame(height: 18); Text("\(Int(h.temperature.rounded()))°").font(.system(size: 12, weight: .semibold, design: .rounded)) }.frame(maxWidth: .infinity)
                        }
                    }.padding(.vertical, 8).notchCard(14)
                    let lo = w.days.map(\.low).min() ?? 0, hi = w.days.map(\.high).max() ?? 1
                    VStack(spacing: 7) {
                        ForEach(w.days.prefix(f.days.clamped(3...5)), id: \.date) { d in
                            HStack(spacing: 8) {
                                Text(d.date.formatted(weekday(w.zone))).font(.system(size: 11.5, weight: .medium)).frame(width: 34, alignment: .leading)
                                WeatherIcon(code: d.code, size: 12).frame(width: 20)
                                Text(d.rain.map { $0 >= 10 ? "\($0)%" : "" } ?? "").font(.system(size: 10)).foregroundStyle(Ink.blue).frame(width: 30, alignment: .leading)
                                Text("\(Int(d.low.rounded()))°").foregroundStyle(Ink.secondary).frame(width: 28, alignment: .trailing)
                                let span = max(1, hi - lo)
                                RangeBar(start: (d.low - lo) / span, length: max(0.05, (d.high - d.low) / span)).frame(height: 4)
                                Text("\(Int(d.high.rounded()))°").frame(width: 28, alignment: .trailing)
                            }.font(.system(size: 11.5, weight: .medium, design: .rounded)).monospacedDigit()
                        }
                    }
                }
            }
        } else {
            VStack { if f.place == nil { EmptyHint(icon: "location.magnifyingglass", title: "Which city?").frame(height: 90); PlaceSearch(f: f).frame(width: 360); Spacer() } else if let p = f.problem { EmptyHint(icon: "wifi.exclamationmark", title: "No forecast", detail: p); Button("Try again") { f.refresh() }.buttonStyle(PillButtonStyle()) } else { ProgressView().controlSize(.small) } }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    // `Text(date, format:)` would replace the style's time zone with the Mac's, hence `formatted`.
    private func day(_ d: Date, _ z: TimeZone) -> Bool { var c = Calendar(identifier: .gregorian); c.timeZone = z; return (7..<19).contains(c.component(.hour, from: d)) }
    private func hour(_ z: TimeZone) -> Date.FormatStyle { var s = Date.FormatStyle.dateTime.hour(); s.timeZone = z; return s }
    private func weekday(_ z: TimeZone) -> Date.FormatStyle { var s = Date.FormatStyle.dateTime.weekday(.abbreviated); s.timeZone = z; return s }
}

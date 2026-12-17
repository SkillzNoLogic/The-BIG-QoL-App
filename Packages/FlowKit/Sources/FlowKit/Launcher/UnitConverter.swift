import Foundation

struct ConversionRequest: Equatable { let amount: Double; let from: String; let to: String }

enum UnitConverter {
    struct Unit { let symbol: String, dimension: String, factor: Double, offset: Double }
    private static let table: [String: Unit] = {
        var t: [String: Unit] = [:]
        func add(_ dim: String, _ sym: String, _ f: Double, _ names: String, offset: Double = 0) {
            let u = Unit(symbol: sym, dimension: dim, factor: f, offset: offset)
            t[sym.lowercased()] = t[sym.lowercased()] ?? u
            names.split(separator: ",").forEach { t[String($0)] = u }
        }
        add("length", "m", 1, "meter,meters,metre,metres"); add("length", "km", 1000, "kilometer,kilometers,kilometre,kilometres,kms")
        add("length", "cm", 0.01, "centimeter,centimeters,centimetre,centimetres"); add("length", "mm", 0.001, "millimeter,millimeters,millimetre,millimetres")
        add("length", "µm", 1e-6, "um,micron,microns,micrometer"); add("length", "nm", 1e-9, "nanometer,nanometers")
        add("length", "in", 0.0254, "inch,inches,\",″"); add("length", "ft", 0.3048, "foot,feet,',′"); add("length", "yd", 0.9144, "yard,yards")
        add("length", "mi", 1609.344, "mile,miles"); add("length", "nmi", 1852, "nautical mile,nautical miles"); add("length", "ly", 9.4607304725808e15, "light year,light years,lightyear,lightyears")
        add("mass", "kg", 1, "kilo,kilos,kilogram,kilograms,kgs"); add("mass", "g", 0.001, "gram,grams,gr"); add("mass", "mg", 1e-6, "milligram,milligrams")
        add("mass", "t", 1000, "tonne,tonnes,metric ton,metric tons"); add("mass", "lb", 0.45359237, "lbs,pound,pounds"); add("mass", "oz", 0.028349523125, "ounce,ounces")
        add("mass", "st", 6.35029318, "stone,stones"); add("mass", "short ton", 907.18474, "ton,tons,us ton,us tons")
        add("temperature", "°C", 1, "c,celsius,centigrade,degc", offset: 273.15); add("temperature", "°F", 5.0 / 9, "f,fahrenheit,degf", offset: 459.67 * 5 / 9); add("temperature", "K", 1, "kelvin")
        add("volume", "L", 1, "liter,liters,litre,litres"); add("volume", "ml", 0.001, "milliliter,milliliters,millilitre,millilitres"); add("volume", "cl", 0.01, "centiliter,centilitre"); add("volume", "dl", 0.1, "deciliter,decilitre")
        add("volume", "m³", 1000, "m3,cubic meter,cubic meters,cubic metre"); add("volume", "gal", 3.785411784, "gallon,gallons,us gallon,us gallons"); add("volume", "uk gal", 4.54609, "uk gallon,uk gallons,imperial gallon,imperial gallons")
        add("volume", "pt", 0.473176473, "pint,pints"); add("volume", "uk pt", 0.56826125, "uk pint,uk pints"); add("volume", "qt", 0.946352946, "quart,quarts"); add("volume", "cup", 0.2365882365, "cups")
        add("volume", "fl oz", 0.0295735295625, "floz,fluid ounce,fluid ounces"); add("volume", "tbsp", 0.01478676478125, "tablespoon,tablespoons"); add("volume", "tsp", 0.00492892159375, "teaspoon,teaspoons")
        add("area", "m²", 1, "m2,sqm,sq m,square meter,square meters,square metre,square metres"); add("area", "km²", 1e6, "km2,sq km,square kilometer,square kilometers"); add("area", "ha", 1e4, "hectare,hectares")
        add("area", "acre", 4046.8564224, "acres"); add("area", "ft²", 0.09290304, "ft2,sqft,sq ft,square foot,square feet"); add("area", "mi²", 2589988.110336, "mi2,sq mi,square mile,square miles"); add("area", "cm²", 1e-4, "cm2,sq cm")
        add("speed", "m/s", 1, "mps"); add("speed", "km/h", 1 / 3.6, "kmh,kph,kmph"); add("speed", "mph", 0.44704, "mi/h,miles per hour"); add("speed", "kn", 1852.0 / 3600, "knot,knots,kt")
        add("time", "s", 1, "sec,secs,second,seconds"); add("time", "ms", 0.001, "millisecond,milliseconds"); add("time", "min", 60, "mins,minute,minutes"); add("time", "h", 3600, "hr,hrs,hour,hours")
        add("time", "days", 86400, "d,day"); add("time", "weeks", 604800, "wk,week"); add("time", "months", 2629746, "month"); add("time", "years", 31556952, "yr,year,yrs")
        for (i, p) in ["k", "m", "g", "t", "p"].enumerated() {
            let full = ["kilo", "mega", "giga", "tera", "peta"][i], bin = ["kibi", "mebi", "gibi", "tebi", "pebi"][i], P = p.uppercased()
            add("data", P + "B", pow(1000, Double(i + 1)), "\(full)byte,\(full)bytes"); add("data", P + "iB", pow(1024, Double(i + 1)), "\(bin)byte,\(bin)bytes")
            add("data", P + "bit", pow(1000, Double(i + 1)) / 8, "\(full)bit,\(full)bits")
        }
        add("data", "bytes", 1, "b,byte"); add("data", "bits", 0.125, "bit")
        add("energy", "J", 1, "joule,joules"); add("energy", "kJ", 1000, "kilojoule,kilojoules"); add("energy", "kcal", 4184, "cal,cals,calorie,calories,kilocalories"); add("energy", "kWh", 3.6e6, "kilowatt hour,kilowatt hours"); add("energy", "Wh", 3600, "watt hour,watt hours")
        add("power", "W", 1, "watt,watts"); add("power", "kW", 1000, "kilowatt,kilowatts"); add("power", "hp", 745.6998715822702, "horsepower"); add("power", "PS", 735.49875, "metric horsepower")
        add("pressure", "Pa", 1, "pascal"); add("pressure", "hPa", 100, "mbar"); add("pressure", "kPa", 1000, "kilopascal"); add("pressure", "bar", 1e5, ""); add("pressure", "psi", 6894.757293168, ""); add("pressure", "atm", 101325, "atmosphere")
        add("angle", "rad", 1, "radian,radians"); add("angle", "°", .pi / 180, "deg,degree,degrees")
        return t
    }()
    static let currencies: Set<String> = ["AUD", "BRL", "CAD", "CHF", "CNY", "CZK", "DKK", "EUR", "GBP", "HKD", "HUF", "IDR", "ILS", "INR", "ISK", "JPY", "KRW", "MXN", "MYR",
                                          "NOK", "NZD", "PHP", "PLN", "RON", "SEK", "SGD", "THB", "TRY", "USD", "ZAR"]
    private static let money: [String: String] = ["$": "USD", "€": "EUR", "£": "GBP", "¥": "JPY", "₹": "INR", "₩": "KRW", "₺": "TRY", "zł": "PLN", "dollar": "USD", "dollars": "USD", "euro": "EUR",
        "euros": "EUR", "pound sterling": "GBP", "yen": "JPY", "rupee": "INR", "rupees": "INR", "yuan": "CNY", "franc": "CHF", "francs": "CHF", "a$": "AUD", "c$": "CAD", "pounds": "GBP", "pound": "GBP", "quid": "GBP"]

    static func unit(_ s: String) -> Unit? { table[s.lowercased().trimmingCharacters(in: .whitespaces)] }
    static func currency(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        return currencies.contains(t.uppercased()) ? t.uppercased() : money[t.lowercased()]
    }

    /// Splits "5 ft in cm", "$20 to eur", "3*4 kg as lb", "5 ft 3 in to cm".
    static func parse(_ s: String) -> [(left: String, to: String)] {
        let t = s.trimmed
        guard t.count < 120, t.contains(where: \.isNumber), let re = try? NSRegularExpression(pattern: "\\s(?:in|to|as|into)(?=\\s)|\\s*(?:->|→)\\s*", options: .caseInsensitive) else { return [] }
        return re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed().compactMap { m in
            guard let r = Range(m.range, in: t) else { return nil }
            let l = String(t[..<r.lowerBound]).trimmed, q = String(t[r.upperBound...]).trimmed
            return l.isEmpty || q.isEmpty ? nil : (l, q)
        }
    }

    /// Separates a trailing unit (which may contain spaces) from the amount in front.
    private static func split(_ l: String, _ known: (String) -> Bool) -> (Double, String)? {
        let c = Array(l)
        for i in c.indices.dropFirst() where c[i - 1].isNumber || c[i - 1] == " " || c[i - 1] == ")" {
            let u = String(c[i...]).trimmed
            guard !u.isEmpty, known(u), let n = number(String(c[..<i])) else { continue }
            return (n, u)
        }
        return nil
    }
    private static func number(_ s: String) -> Double? {
        let t = s.trimmed
        return Calculator.evaluate(t) ?? Calculator.evaluate("(\(t))")
    }

    static func convert(_ s: String) -> (value: Double, unit: Unit, from: String)? {
        for (l, to) in parse(s) {
            guard let target = unit(to) else { continue }
            if let (n, u) = split(l, { unit($0) != nil }), let f = unit(u), f.dimension == target.dimension {
                let v = (n * f.factor + f.offset - target.offset) / target.factor
                return (Double(String(format: "%.12g", v)) ?? v, target, "\(Calculator.format(n)) \(f.symbol)")
            }
            // Feet and inches, pounds and ounces, hours and minutes
            if let m = l.firstMatch(of: /^([\d.]+)\s*([a-zA-Z'′]+)\s*([\d.]+)\s*([a-zA-Z"″]+)$/), let a = Double(m.1), let b = Double(m.3),
               let ua = unit(String(m.2)), let ub = unit(String(m.4)), ua.dimension == target.dimension, ub.dimension == target.dimension, ua.factor > ub.factor, ua.offset == 0 {
                let v = (a * ua.factor + b * ub.factor) / target.factor
                return (Double(String(format: "%.12g", v)) ?? v, target, "\(Calculator.format(a)) \(ua.symbol) \(Calculator.format(b)) \(ub.symbol)")
            }
        }
        return nil
    }

    static func currencyRequest(_ s: String) -> ConversionRequest? {
        for (l, to) in parse(s) {
            guard let target = currency(to) else { continue }
            if let (n, u) = split(l, { currency($0) != nil }), let f = currency(u) { return ConversionRequest(amount: n, from: f, to: target) }
            for k in 1...3 where l.count > k {
                if let f = currency(String(l.prefix(k))), let n = number(String(l.dropFirst(k))) { return ConversionRequest(amount: n, from: f, to: target) }
            }
        }
        return nil
    }
}

/// Reference rates of the European Central Bank through frankfurter.dev (no key). Fetched only when a conversion is typed.
actor CurrencyRates {
    static let shared = CurrencyRates()
    struct Table: Codable, Equatable, Sendable { var base: String; var date: String; var rates: [String: Double]; var fetched: Date?
        func convert(_ r: ConversionRequest) -> Double? {
            func rate(_ c: String) -> Double? { c == base ? 1 : rates[c] }
            guard let a = rate(r.from), let b = rate(r.to), a > 0 else { return nil }
            return r.amount / a * b
        }
    }
    private var table: Table?
    private var lastFailure: Date?
    private let file = Settings.supportDirectory.appendingPathComponent("rates.json")

    func current() async throws -> Table {
        if table == nil, let d = try? Data(contentsOf: file) { table = try? JSONDecoder().decode(Table.self, from: d) }
        if let t = table, let f = t.fetched, Date().timeIntervalSince(f) < 12 * 3600 { return t }
        if let l = lastFailure, Date().timeIntervalSince(l) < 60 {
            if let table { return table }
            throw FeatureError("Exchange rates are not available right now")
        }
        do {
            var t = try await HTTP.json(URL(string: "https://api.frankfurter.dev/v1/latest?base=EUR")!, as: Table.self)
            t.fetched = Date(); table = t
            if let d = try? JSONEncoder().encode(t) { try? PrivateFile.write(d, to: file) }
            return t
        } catch {
            lastFailure = Date()
            if let table { return table }   // older rates, shown with their date
            throw error
        }
    }
}
import QoLCore

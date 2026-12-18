import Foundation

/// Arithmetic parser. Written by hand: NSExpression would execute arbitrary function calls from typed text.
struct Calculator {
    struct Failure: Error, Equatable { let message: String }
    private enum Token: Equatable { case num(Double), op(Character), name(String), open, close, comma }
    private struct Value { var v: Double; var percent = false; var plain: Double { percent ? v / 100 : v } }

    /// nil unless `s` is a complete expression which needs calculating (a lone number does not).
    static func evaluate(_ s: String) -> Double? {
        guard s.count <= 300, s.contains(where: \.isNumber) || s.contains("(") || s.contains("π") else { return nil }
        guard let t = try? tokenize(rewrite(s)), t.count > 1 else { return nil }
        if t.count == 2, case .op("-") = t[0], case .num = t[1] { return nil }
        var p = Calculator(tokens: t)
        guard let r = try? p.sum(0).plain, p.i == t.count, r.isFinite else { return nil }
        // 0.1 + 0.2 → 0.3
        return Double(String(format: "%.14g", r)) ?? r
    }

    /// `decimals` caps the digits after the point; `grouping` adds thousands separators.
    static func format(_ d: Double, decimals: Int = 10, grouping: Bool = true) -> String {
        if d != 0, abs(d) >= 1e15 || abs(d) < 1e-9 { return String(format: "%.8g", d) }
        let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = min(max(decimals, 0), 10); f.maximumSignificantDigits = 15
        f.usesSignificantDigits = false; f.usesGroupingSeparator = grouping
        return f.string(from: NSNumber(value: d)) ?? "\(d)"
    }
    /// Without grouping, for pasting into code and spreadsheets.
    static func raw(_ d: Double) -> String {
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        return String(format: "%.12g", d)
    }

    /// "20% off 50", "30 is what % of 120", "what is …"
    private static func rewrite(_ s: String) -> String {
        var t = s.lowercased().trimmingCharacters(in: .whitespaces)
        for p in ["what is ", "what's ", "calc ", "="] where t.hasPrefix(p) { t = String(t.dropFirst(p.count)) }
        while let c = t.last, "=? ".contains(c) { t.removeLast() }
        func sub(_ re: String, _ with: String) { t = t.replacingOccurrences(of: re, with: with, options: .regularExpression) }
        sub("^(.+?)\\s+(?:is|as)\\s+(?:what\\s+)?(?:a\\s+)?(?:%|percent(?:age)?)\\s+of\\s+(.+)$", "($1)/($2)*100")
        sub("^(.+?)\\s*(?:%|percent)\\s+off\\s+(.+)$", "($2)*(1-($1)/100)")
        sub("\\bpercent\\b", "%"); sub("\\bof\\b", "*"); sub("\\bplus\\b", "+"); sub("\\bminus\\b", "-")
        sub("\\btimes\\b", "*"); sub("\\bdivided by\\b", "/"); sub("\\bmod\\b", "~"); sub("(?<=[0-9)])\\s*x\\s*(?=[0-9(])", "*")
        return t
    }

    private static func tokenize(_ s: String) throws -> [Token] {
        var out: [Token] = [], c = Array(s), i = 0, calls: [Bool] = []
        c.append(" ")
        while i < c.count {
            let ch = c[i]
            if ch.isWhitespace { i += 1; continue }
            if ch.isASCII, ch.isNumber || (ch == "." && c[i + 1].isNumber) {
                if ch == "0", "xb".contains(c[i + 1]) {
                    let radix = c[i + 1] == "x" ? 16 : 2
                    var j = i + 2
                    while c[j].isHexDigit { j += 1 }
                    guard let v = Int(String(c[(i + 2)..<j]), radix: radix) else { throw Failure(message: "number") }
                    out.append(.num(Double(v))); i = j; continue
                }
                var j = i, txt = "", dot = false
                while true {
                    if c[j].isASCII, c[j].isNumber { txt.append(c[j]); j += 1 }
                    else if c[j] == ".", !dot { dot = true; txt.append("."); j += 1 }
                    // "1,250" is a thousands separator, but inside max(1,250) it separates arguments.
                    else if c[j] == ",", !dot, calls.last != true, j + 3 < c.count, c[(j + 1)...(j + 3)].allSatisfy({ $0.isASCII && $0.isNumber }), j + 4 >= c.count || !c[j + 4].isNumber { j += 1 }
                    else { break }
                }
                if c[j] == "e", j + 1 < c.count, c[j + 1].isNumber || ("+-".contains(c[j + 1]) && j + 2 < c.count && c[j + 2].isNumber) {
                    txt.append("e"); txt.append(c[j + 1]); j += 2
                    while c[j].isNumber { txt.append(c[j]); j += 1 }
                }
                guard let v = Double(txt) else { throw Failure(message: "number") }
                out.append(.num(v)); i = j; continue
            }
            if ch.isLetter || ch == "√" {
                var j = i + 1
                if ch != "√" && ch != "π" { while c[j].isLetter || (c[j].isNumber && c[j].isASCII) { j += 1 } }
                out.append(.name(String(c[i..<j]))); i = j; continue
            }
            switch ch {
            case "(", "[": if case .name(let n)? = out.last { calls.append(fn[n] != nil || multi[n] != nil) } else { calls.append(false) }; out.append(.open)
            case ")", "]": _ = calls.popLast(); out.append(.close)
            case ",", ";": out.append(.comma)
            case "×", "·": out.append(.op("*"))
            case "÷": out.append(.op("/"))
            case "−", "–": out.append(.op("-"))
            case "*": if c[i + 1] == "*" { out.append(.op("^")); i += 1 } else { out.append(.op("*")) }
            case "+", "-", "/", "^", "%", "!", "~": out.append(.op(ch))
            default: throw Failure(message: "character")
            }
            i += 1
        }
        return out
    }

    private static let fn: [String: (Double) -> Double] = [
        "sqrt": sqrt, "√": sqrt, "cbrt": cbrt, "sin": sin, "cos": cos, "tan": tan, "asin": asin, "acos": acos, "atan": atan, "sinh": sinh, "cosh": cosh,
        "tanh": tanh, "ln": { log($0) }, "log": { log10($0) }, "log10": { log10($0) }, "log2": { log2($0) }, "exp": { exp($0) }, "abs": { abs($0) },
        "round": { $0.rounded() }, "floor": { $0.rounded(.down) }, "ceil": { $0.rounded(.up) }, "deg": { $0 * 180 / .pi }, "rad": { $0 * .pi / 180 },
    ]
    private static let multi: [String: ([Double]) -> Double?] = [
        "min": { $0.min() }, "max": { $0.max() }, "sum": { $0.reduce(0, +) }, "avg": { $0.isEmpty ? nil : $0.reduce(0, +) / Double($0.count) },
        "pow": { $0.count == 2 ? pow($0[0], $0[1]) : nil },
    ]
    private static let constants: [String: Double] = ["pi": .pi, "π": .pi, "e": M_E, "tau": 2 * .pi, "phi": (1 + 5.0.squareRoot()) / 2]

    private let tokens: [Token]
    private var i = 0
    private init(tokens: [Token]) { self.tokens = tokens }
    private var peek: Token? { i < tokens.count ? tokens[i] : nil }

    private mutating func sum(_ depth: Int) throws -> Value {
        guard depth < 60 else { throw Failure(message: "too deep") }
        var l = try product(depth)
        while case .op(let o)? = peek, o == "+" || o == "-" {
            i += 1
            let r = try product(depth)
            // "200 + 10%" means 10 % of 200.
            let amount = r.percent && !l.percent ? l.v * r.v / 100 : r.plain
            if l.percent && r.percent { l.v += o == "+" ? r.v : -r.v } else { l = Value(v: l.plain + (o == "+" ? amount : -amount)) }
        }
        return l
    }
    private mutating func product(_ depth: Int) throws -> Value {
        var l = try unary(depth)
        while let t = peek {
            switch t {
            case .op("*"): i += 1; l = Value(v: l.plain * (try unary(depth)).plain)
            case .op("/"): i += 1; let r = try unary(depth).plain; guard r != 0 else { throw Failure(message: "division by zero") }; l = Value(v: l.plain / r)
            case .op("~"): i += 1; let r = try unary(depth).plain; guard r != 0 else { throw Failure(message: "division by zero") }; l = Value(v: l.plain.truncatingRemainder(dividingBy: r))
            case .open, .name: l = Value(v: l.plain * (try power(depth)).plain)   // 2(3+4), 2pi
            default: return l
            }
        }
        return l
    }
    private mutating func unary(_ depth: Int) throws -> Value {
        guard depth < 60 else { throw Failure(message: "too deep") }
        if case .op(let o)? = peek, o == "-" || o == "+" { i += 1; var v = try unary(depth + 1); if o == "-" { v.v = -v.v }; return v }
        return try power(depth)
    }
    private mutating func power(_ depth: Int) throws -> Value {
        let b = try postfix(depth)
        guard case .op("^")? = peek else { return b }
        i += 1
        return Value(v: pow(b.plain, try unary(depth + 1).plain))
    }
    private mutating func postfix(_ depth: Int) throws -> Value {
        var v = try atom(depth)
        while case .op(let o)? = peek, o == "%" || o == "!" {
            if o == "!" {
                guard v.plain >= 0, v.plain <= 170, v.plain == v.plain.rounded() else { throw Failure(message: "factorial") }
                v = Value(v: v.plain < 2 ? 1 : (2...Int(v.plain)).reduce(1.0) { $0 * Double($1) })
            } else {
                // "10 % 3" is a remainder, "10%" a percentage.
                if i + 1 < tokens.count { if case .num = tokens[i + 1] { i += 1; let r = try power(depth).plain; guard r != 0 else { throw Failure(message: "division by zero") }; v = Value(v: v.plain.truncatingRemainder(dividingBy: r)); continue } }
                v = Value(v: v.plain, percent: true)
            }
            i += 1
        }
        return v
    }
    private mutating func atom(_ depth: Int) throws -> Value {
        guard let t = peek else { throw Failure(message: "incomplete") }
        i += 1
        switch t {
        case .num(let d): return Value(v: d)
        case .open:
            let v = try sum(depth + 1)
            if peek == .close { i += 1 } else if peek != nil { throw Failure(message: "bracket") }   // a missing last bracket is fine while typing
            return v
        case .name(let n):
            if let c = Self.constants[n] { return Value(v: c) }
            if let f = Self.fn[n] {
                let x = peek == .open ? try atom(depth + 1) : try power(depth + 1)
                return Value(v: f(x.plain))
            }
            if let f = Self.multi[n], peek == .open {
                i += 1; var a = [try sum(depth + 1).plain]
                while peek == .comma { i += 1; a.append(try sum(depth + 1).plain) }
                if peek == .close { i += 1 } else if peek != nil { throw Failure(message: "bracket") }
                guard let r = f(a) else { throw Failure(message: "arguments") }
                return Value(v: r)
            }
            throw Failure(message: "unknown name")
        default: throw Failure(message: "unexpected")
        }
    }
}

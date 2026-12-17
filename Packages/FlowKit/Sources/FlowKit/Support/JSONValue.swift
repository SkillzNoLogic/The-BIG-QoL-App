import Foundation

/// Loss-free JSON tree. Used where a payload must be echoed back unchanged (LLM content blocks, JSON-RPC ids).
enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), int(Int), double(Double), string(String), array([JSONValue]), object([String: JSONValue])

    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    init(data: Data) throws { self = try JSONDecoder().decode(JSONValue.self, from: data) }
    init?(text: String) { guard let v = try? JSONValue(data: Data(text.utf8)) else { return nil }; self = v }

    /// Keys are sorted so that equal requests are byte-identical (prompt caches depend on it).
    var data: Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(self)) ?? Data("null".utf8)
    }
    var text: String { String(decoding: data, as: UTF8.self) }
    var pretty: String {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return (try? e.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    subscript(_ k: String) -> JSONValue? {
        get { if case .object(let o) = self { return o[k] }; return nil }
        set { if case .object(var o) = self { o[k] = newValue; self = .object(o) } }
    }
    subscript(_ i: Int) -> JSONValue? { if case .array(let a) = self, a.indices.contains(i) { return a[i] }; return nil }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var bool: Bool? { if case .bool(let s) = self { return s }; return nil }
    var int: Int? {
        switch self { case .int(let i): i; case .double(let d): Int(exactly: d.rounded()); default: nil }
    }
    var double: Double? { switch self { case .int(let i): Double(i); case .double(let d): d; case .string(let s): Double(s); default: nil } }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    var isNull: Bool { self == .null }
}
extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral, ExpressibleByFloatLiteral {
    init(stringLiteral v: String) { self = .string(v) }
    init(integerLiteral v: Int) { self = .int(v) }
    init(booleanLiteral v: Bool) { self = .bool(v) }
    init(floatLiteral v: Double) { self = .double(v) }
    init(arrayLiteral v: JSONValue...) { self = .array(v) }
    init(dictionaryLiteral v: (String, JSONValue)...) { self = .object(Dictionary(v, uniquingKeysWith: { $1 })) }
    init(nilLiteral: ()) { self = .null }
}

/// Minimal check of a value against the JSON Schema subset tools use (type, required, enum, properties, items).
enum JSONSchema {
    static func error(_ v: JSONValue, _ schema: JSONValue, path: String = "input") -> String? {
        if let allowed = schema["enum"]?.array, !allowed.contains(v) { return "\(path) has a value that is not allowed" }
        let types = schema["type"]?.array?.compactMap(\.string) ?? schema["type"]?.string.map { [$0] } ?? []
        if !types.isEmpty, !types.contains(where: { matches(v, $0) }) { return "\(path) must be \(types.joined(separator: " or "))" }
        if let o = v.object {
            for r in schema["required"]?.array?.compactMap(\.string) ?? [] where o[r] == nil { return "\(path).\(r) is missing" }
            for (k, s) in schema["properties"]?.object ?? [:] {
                if let c = o[k], let e = error(c, s, path: "\(path).\(k)") { return e }
            }
            if schema["additionalProperties"]?.bool == false {
                let known = schema["properties"]?.object ?? [:]
                if let k = o.keys.sorted().first(where: { known[$0] == nil }) { return "\(path).\(k) is not a known argument" }
            }
        }
        if let a = v.array, let s = schema["items"] {
            for (i, c) in a.enumerated() { if let e = error(c, s, path: "\(path)[\(i)]") { return e } }
        }
        return nil
    }
    private static func matches(_ v: JSONValue, _ t: String) -> Bool {
        switch (t, v) {
        case ("object", .object), ("array", .array), ("string", .string), ("boolean", .bool), ("null", .null), ("integer", .int), ("number", .int), ("number", .double): true
        default: false
        }
    }
}

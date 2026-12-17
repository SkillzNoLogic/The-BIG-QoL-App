import Foundation

public enum HTTP {
    public static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.httpAdditionalHeaders = ["User-Agent": "BigQoL/1.0"]
        return URLSession(configuration: c)
    }()
    public static func data(_ url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) async throws -> Data {
        var r = URLRequest(url: url); r.httpMethod = method; r.httpBody = body
        headers.forEach { r.setValue($1, forHTTPHeaderField: $0) }
        let (d, resp) = try await session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw FeatureError("\(url.host ?? "Server") returned HTTP \(code)")
        }
        return d
    }
    public static func json<T: Decodable>(_ url: URL, as: T.Type = T.self, headers: [String: String] = [:]) async throws -> T {
        try JSONDecoder().decode(T.self, from: await data(url, headers: headers))
    }
}

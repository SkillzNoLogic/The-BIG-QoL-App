import Foundation
import SwiftUI
import Security
import Combine

/// Namespaced storage. Views may use `@AppStorage("feature.key", store: Settings.defaults)`.
public enum Settings {
    /// Isolated suite under tests / self-test so that the user's settings are never touched.
    nonisolated(unsafe) public static let defaults: UserDefaults = {
        let p = ProcessInfo.processInfo
        let isolated = p.arguments.contains { $0 == "--selftest" || $0 == "--snapshot" || $0 == "--window-snapshot" } || isTesting
        guard isolated else { return .standard }
        let name = "com.skillznologic.bigqol.isolated"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }()
    public static let isTesting = NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.processName.contains("swiftpm-testing-helper")

    /// Bumped by `reset(prefix:)` so that every `@Setting` re-reads its value on next access.
    nonisolated(unsafe) public static var generation = 0

    /// Removes every stored value whose key starts with `prefix` (for example "scroll-reverser."), so they fall back to their defaults.
    /// `keeping` lists keys that hold internal state rather than options (for example "I turned sleep off"); they survive.
    public static func reset(prefix: String, keeping: Set<String> = []) {
        guard !prefix.isEmpty else { return }
        for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(prefix) && !keeping.contains(k) { defaults.removeObject(forKey: k) }
        generation += 1
    }
    /// Keys a feature has changed from their defaults.
    public static func customisedKeys(prefix: String, ignoring: Set<String> = []) -> [String] {
        defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) && !ignoring.contains($0) }.sorted()
    }

    public static func load<T: Decodable>(_ key: String, as: T.Type = T.self) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    public static func save<T: Encodable>(_ value: T, _ key: String) {
        if let d = try? JSONEncoder().encode(value) { defaults.set(d, forKey: key) }
    }

    /// ~/Library/Application Support/BigQoL (a temp folder while isolated)
    public static let supportDirectory: URL = {
        let base = defaults === UserDefaults.standard
            ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            : FileManager.default.temporaryDirectory.appendingPathComponent("BigQoL-isolated-\(getpid())")
        let u = base.appendingPathComponent("BigQoL", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
}

/// `@Setting("scroll.speed") var speed = 1.0` inside plain classes (Feature subclasses). Codable values.
/// Publishes `objectWillChange` of the enclosing ObservableObject.
@propertyWrapper
public struct Setting<Value: Codable> {
    private let key: String
    private let initial: Value
    private var cached: Value
    private var loaded: Int
    public init(wrappedValue: Value, _ key: String) {
        self.key = key
        initial = wrappedValue
        cached = Settings.load(key) ?? wrappedValue
        loaded = Settings.generation
    }
    @available(*, unavailable) public var wrappedValue: Value { get { fatalError() } set { fatalError() } }

    public static subscript<O: ObservableObject>(
        _enclosingInstance o: O,
        wrapped wrappedKeyPath: ReferenceWritableKeyPath<O, Value>,
        storage storageKeyPath: ReferenceWritableKeyPath<O, Self>
    ) -> Value where O.ObjectWillChangePublisher == ObservableObjectPublisher {
        get {
            if o[keyPath: storageKeyPath].loaded != Settings.generation {
                let k = o[keyPath: storageKeyPath].key
                o[keyPath: storageKeyPath].cached = Settings.load(k) ?? o[keyPath: storageKeyPath].initial
                o[keyPath: storageKeyPath].loaded = Settings.generation
            }
            return o[keyPath: storageKeyPath].cached
        }
        set {
            o.objectWillChange.send()
            o[keyPath: storageKeyPath].cached = newValue
            Settings.save(newValue, o[keyPath: storageKeyPath].key)
        }
    }
}

/// API keys and tokens go here, never in UserDefaults.
public enum Keychain {
    private static let service = "com.skillznologic.bigqol"
    private static func query(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key]
    }
    public static func get(_ key: String) -> String? {
        var q = query(key); q[kSecReturnData] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    @discardableResult
    public static func set(_ value: String?, _ key: String) -> Bool {
        SecItemDelete(query(key) as CFDictionary)
        guard let value, !value.isEmpty else { return true }
        var q = query(key); q[kSecValueData] = Data(value.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

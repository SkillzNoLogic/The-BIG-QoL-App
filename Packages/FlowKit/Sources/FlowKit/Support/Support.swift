import AppKit
import SwiftUI
import QoLCore

/// Files only the user can read.
enum PrivateFile {
    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw FeatureError("Could not write \(url.lastPathComponent)")
        }
        if rename(tmp.path, url.path) != 0 {
            let e = String(cString: strerror(errno)); unlink(tmp.path)
            throw FeatureError("Could not write \(url.lastPathComponent): \(e)")
        }
    }
}

/// A Codable value kept in the support folder (0600). Writes are coalesced and happen off the main thread.
@MainActor final class JSONStore<T: Codable> {
    let url: URL
    private let queue = DispatchQueue(label: "flowkit.store", qos: .utility)
    private var pending: DispatchWorkItem?
    private(set) var lastError: String?
    init(_ name: String, directory: URL = Settings.supportDirectory) { url = directory.appendingPathComponent(name) }

    func load() -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        do { return try JSONDecoder().decode(T.self, from: d) } catch {
            // Keep the unreadable file instead of overwriting the user's data on the next save.
            let backup = url.appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: backup)
            lastError = "\(url.lastPathComponent) was damaged; a copy is at \(backup.lastPathComponent)"
            Log.error(lastError!); return nil
        }
    }
    func save(_ value: T, delay: TimeInterval = 0.5) {
        pending?.cancel()
        guard let d = try? JSONEncoder().encode(value) else { return }
        let url = url
        let w = DispatchWorkItem { do { try PrivateFile.write(d, to: url) } catch { Log.error(error.localizedDescription) } }
        pending = w
        queue.asyncAfter(deadline: .now() + delay, execute: w)
    }
    /// Writes straight away. Use on stop().
    func flush(_ value: T) {
        pending?.cancel(); pending = nil
        guard let d = try? JSONEncoder().encode(value) else { return }
        let url = url
        queue.sync { do { try PrivateFile.write(d, to: url) } catch { Log.error(error.localizedDescription) } }
    }
}

/// HTTP with the server's own error text, which is what the user needs to fix a key or an address.
enum API {
    static func send(_ url: URL, method: String = "GET", headers: [String: String] = [:], json: JSONValue? = nil) async throws -> Data {
        var r = URLRequest(url: url); r.httpMethod = method
        headers.forEach { r.setValue($1, forHTTPHeaderField: $0) }
        if let json { r.httpBody = json.data; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (d, resp) = try await HTTP.session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw FeatureError(errorText(code, d, host: url.host)) }
        return d
    }
    static func value(_ url: URL, method: String = "GET", headers: [String: String] = [:], json: JSONValue? = nil) async throws -> JSONValue {
        let d = try await send(url, method: method, headers: headers, json: json)
        do { return try JSONValue(data: d) } catch { throw FeatureError("\(url.host ?? "The server") sent an answer that is not JSON") }
    }
    static func errorText(_ code: Int, _ body: Data, host: String?) -> String {
        let v = try? JSONValue(data: body)
        let e = v?["error"]
        let m = e?["message"]?.string ?? e?.string ?? v?["message"]?.string ?? v?["detail"]?.string ?? v?["errors"]?[0]?["detail"]?.string ?? v?["errors"]?[0]?["message"]?.string
        let hint = switch code { case 401: "The key was not accepted."; case 403: "The key lacks permission."; case 429: "Too many requests; try again later."; default: "HTTP \(code)" }
        return "\(host ?? "Server"): \(m.map { String($0.prefix(300)) + " (\(code))" } ?? hint)"
    }
    static func url(_ base: String, _ query: [(String, String)] = []) -> URL? {
        guard var c = URLComponents(string: base) else { return nil }
        if !query.isEmpty { c.queryItems = (c.queryItems ?? []) + query.map { URLQueryItem(name: $0, value: $1) } }
        // "+" is legal in a query but servers read it as a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url
    }
}

enum Dates {
    static func iso(_ s: String?) -> Date? {
        guard let s else { return nil }
        if let d = try? Date(s, strategy: .iso8601) { return d }
        if let d = try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return d }
        // Microseconds ("…53.000000Z") are more than the parser accepts.
        guard let dot = s.firstIndex(of: "."), let end = s[dot...].firstIndex(where: { "Z+-".contains($0) }) else { return nil }
        return try? Date(String(s[..<dot]) + s[end...], strategy: .iso8601)
    }
    static func dayKey(_ d: Date, _ cal: Calendar = .current) -> String {
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
    static func day(_ key: String, _ cal: Calendar = .current) -> Date? {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return cal.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }
    static func ago(_ d: Date) -> String { d.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)) }
    static func duration(_ s: TimeInterval) -> String {
        let m = Int(s) / 60
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : m > 0 ? "\(m)m" : "\(Int(s))s"
    }
}

/// A keyable floating window with the standard look, made on demand and released when closed.
@MainActor final class PanelHost {
    private var panel: FloatingPanel?
    private var observer: NSObjectProtocol?
    var closesOnBlur: Bool
    var onClose: (() -> Void)?
    init(closesOnBlur: Bool = true) { self.closesOnBlur = closesOnBlur }
    var isOpen: Bool { panel != nil }
    var window: NSWindow? { panel }

    func show<V: View>(_ size: CGSize, at origin: CGPoint? = nil, key: Bool = true, @ViewBuilder _ view: () -> V) {
        close()
        guard !Settings.isTesting else { return }
        let content = view()
        let p = FloatingPanel(size: size, keyable: key) { PanelChrome { content } }
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        if let origin { p.setFrameOrigin(origin) } else { p.center(on: .underMouse) }
        p.onCancel = { [weak self] in self?.close() }
        panel = p
        if key { p.makeKeyAndOrderFront(nil) } else { p.orderFrontRegardless() }
        if closesOnBlur && key {
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: p, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            }
        }
    }
    func close() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let p = panel else { return }
        panel = nil; p.orderOut(nil)
        // The close button may still be handling its click.
        DispatchQueue.main.async { p.contentView = nil }
        onClose?()
    }
}

struct PanelChrome<C: View>: View {
    @ViewBuilder let content: C
    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.regularMaterial)
            .clipShape(.rect(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator))
    }
}

/// One-line question in a standard dialog.
@MainActor func askText(_ title: String, _ message: String = "", value: String = "", secure: Bool = false, button: String = "OK") -> String? {
    guard !Settings.isTesting else { return nil }
    let a = NSAlert(); a.messageText = title; a.informativeText = message
    let f = secure ? NSSecureTextField(frame: CGRect(x: 0, y: 0, width: 280, height: 24)) : NSTextField(frame: CGRect(x: 0, y: 0, width: 280, height: 24))
    f.stringValue = value; a.accessoryView = f
    a.addButton(withTitle: button); a.addButton(withTitle: "Cancel")
    a.window.initialFirstResponder = f
    NSApp.activate()
    return a.runModal() == .alertFirstButtonReturn ? f.stringValue : nil
}

@MainActor func pickFiles(folders: Bool = false, multiple: Bool = true, prompt: String = "Choose") -> [URL] {
    guard !Settings.isTesting else { return [] }
    let p = NSOpenPanel()
    p.canChooseFiles = !folders; p.canChooseDirectories = folders; p.allowsMultipleSelection = multiple; p.prompt = prompt
    NSApp.activate()
    return p.runModal() == .OK ? p.urls : []
}

/// Field for a secret that lives in the Keychain. Shows only whether a value is stored.
struct KeyField: View {
    let title: String, key: String
    var detail: String?
    var prompt = "Paste key"
    var changed: () -> Void = {}
    @State private var text = ""
    @State private var stored = false
    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 6) {
                SecureField(title, text: $text, prompt: Text(stored ? "Saved in Keychain" : prompt)).textFieldStyle(.roundedBorder).frame(width: 190).onSubmit(save)
                if !text.isEmpty { Button("Save", action: save) }
                else if stored { Button("Remove") { Keychain.set(nil, key); stored = false; changed() } }
            }
        }.onAppear { stored = Keychain.get(key) != nil }
    }
    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if Keychain.set(t, key) { stored = true; text = ""; changed() } else { Toast.show("The Keychain refused to store the key", icon: "exclamationmark.triangle") }
    }
}

struct EmptyState: View {
    let text: String, icon: String
    init(_ text: String, _ icon: String) { self.text = text; self.icon = icon }
    var body: some View {
        VStack(spacing: 6) { Image(systemName: icon).font(.title2); Text(text).font(.callout).multilineTextAlignment(.center) }
            .foregroundStyle(.secondary).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
struct ErrorLine: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Label(text, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled) }
}

extension View {
    /// Every feature page is a stack of groups.
    var erased: AnyView { AnyView(self) }
}
extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Runs `body` every `interval` until cancelled. Cheap replacement for a Timer with async work.
@MainActor func poll(every interval: TimeInterval, _ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    Task { @MainActor in
        while !Task.isCancelled { await body(); try? await Task.sleep(for: .seconds(interval)) }
    }
}

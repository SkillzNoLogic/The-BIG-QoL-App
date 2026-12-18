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

/// The look of every FlowKit window: a Liquid Glass panel (frosted material before macOS 26) that springs in when it opens.
struct PanelChrome<C: View>: View {
    @ViewBuilder let content: C
    var body: some View {
        // GlassPanel's glass without its SwiftUI shadow: the window is exactly the panel's size, so the window server draws the shadow.
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(.rect(cornerRadius: GlassStyle.panel, style: .continuous))
            .glassCard(radius: GlassStyle.panel)
            .springIn()
    }
}

// MARK: Glass building blocks shared by FlowKit's windows

enum Motion {
    /// The spring every FlowKit transition uses, or none when Reduce Motion is on.
    @MainActor static var spring: Animation? { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82) }
    /// Changes `body` with the FlowKit spring.
    @MainActor static func animate(_ body: () -> Void) { withAnimation(spring, body) }
}

extension View {
    /// Scales up softly from 97 % when shown; fades only when Reduce Motion is on.
    func springIn(trigger: Int = 0) -> some View { modifier(SpringIn(trigger: trigger)) }
    /// The selection highlight of a list row: tinted glass on macOS 26, an accent fill before. Text on it is white.
    func glassSelection(_ on: Bool, tint: Color = .accentColor, radius: CGFloat = GlassStyle.control, in ns: Namespace.ID? = nil) -> some View {
        modifier(GlassSelection(on: on, tint: tint, radius: radius, ns: ns))
    }
    /// A search or input field set in a glass capsule-like control.
    func glassField(radius: CGFloat = GlassStyle.control, height: CGFloat? = nil) -> some View {
        padding(.horizontal, 12).frame(minHeight: height ?? 34).glassCard(radius: radius)
    }
    /// A quiet inset well for text and previews inside a glass window.
    func glassWell(radius: CGFloat = GlassStyle.control) -> some View {
        background(.quaternary.opacity(0.45), in: .rect(cornerRadius: radius, style: .continuous))
    }
}

private struct SpringIn: ViewModifier {
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(shown || reduceMotion ? 1 : 0.97)
            .opacity(shown ? 1 : 0)
            .onAppear { pop() }
            .onChange(of: trigger) { shown = false; DispatchQueue.main.async { pop() } }
    }
    private func pop() {
        // Offscreen pictures and tests show the finished state.
        guard !Settings.isTesting else { shown = true; return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.78)) { shown = true }
    }
}

private struct GlassSelection: ViewModifier {
    let on: Bool, tint: Color, radius: CGFloat, ns: Namespace.ID?
    func body(content: Content) -> some View {
        content
            .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background { if on { highlight } }
    }
    @ViewBuilder private var highlight: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let base = Group {
            if #available(macOS 26, *) { Color.clear.glassSurface(shape, tint: tint) }
            else { shape.fill(tint.gradient) }
        }
        if let ns { base.matchedGeometryEffect(id: "selection", in: ns) } else { base }
    }
}

/// A row of capsule tabs on glass; the chosen tab is a tinted glass pill that slides between tabs.
struct GlassTabs<T: Hashable>: View {
    let items: [T]
    @Binding var selection: T
    let title: (T) -> String
    var icon: ((T) -> String)? = nil
    var tint: Color = .accentColor
    /// Share the full width equally instead of hugging the titles.
    var fill = false
    @Namespace private var ns
    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { t in
                let on = t == selection
                Button { Motion.animate { selection = t } } label: {
                    Group {
                        if let icon { Label(title(t), systemImage: icon(t)).symbolRenderingMode(.hierarchical) } else { Text(title(t)) }
                    }
                    .font(.callout.weight(on ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.75)
                    .padding(.horizontal, fill ? 6 : 12).padding(.vertical, 6).frame(maxWidth: fill ? .infinity : nil)
                    .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .background { if on { pill.matchedGeometryEffect(id: "tab", in: ns) } }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? [.isSelected] : [])
            }
        }
        .padding(3)
        .glassSurface(Capsule())
    }
    @ViewBuilder private var pill: some View {
        if #available(macOS 26, *) { Color.clear.glassSurface(Capsule(), tint: tint) } else { Capsule().fill(tint.gradient) }
    }
}

/// A key cap and what it does, for the hint strips at the foot of FlowKit windows.
struct KeyHint: View {
    let key: String, label: String
    init(_ key: String, _ label: String) { self.key = key; self.label = label }
    var body: some View {
        HStack(spacing: 5) {
            Text(label).lineLimit(1)
            Text(key).font(.caption2.weight(.semibold)).monospaced().padding(.horizontal, 6).padding(.vertical, 2)
                .glassSurface(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .accessibilityElement(children: .combine)
    }
}

/// A window title with its icon tile and room for buttons on the right.
struct PanelHeader<Trailing: View>: View {
    let title: String, symbol: String, color: Color
    var subtitle: String? = nil
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol, color: color, size: 26)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.headline)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) { trailing }.glassGroup(spacing: 6)
        }
    }
}
extension PanelHeader where Trailing == EmptyView {
    init(title: String, symbol: String, color: Color, subtitle: String? = nil) { self.init(title: title, symbol: symbol, color: color, subtitle: subtitle) { EmptyView() } }
}

/// The red minus used to remove an entry from a list.
struct RemoveIcon: View {
    var body: some View { Image(systemName: "minus.circle.fill").symbolRenderingMode(.hierarchical).foregroundStyle(.red).imageScale(.large) }
}

/// The round close button of a FlowKit window.
struct CloseButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).frame(width: 14, height: 14) }
            .glassButtonStyle().buttonBorderShape(.circle).help("Close").accessibilityLabel("Close")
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
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 30, weight: .regular)).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
            Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
struct ErrorLine: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Label(text, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.caption).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled) }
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

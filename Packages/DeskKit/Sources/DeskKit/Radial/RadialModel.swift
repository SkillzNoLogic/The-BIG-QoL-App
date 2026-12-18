import AppKit
import Carbon.HIToolbox
import QoLCore

// Pure model of the radial menu: what a slice does, profiles, geometry and navigation. No AppKit state here.

/// What a slice does when chosen.
enum RadialAction: Equatable, Hashable {
    case app(bundleID: String)
    /// A file or a folder.
    case file(path: String)
    case url(String)
    /// A registered BigQoL command, by id.
    case command(id: String)
    /// A keyboard shortcut sent to the frontmost app.
    case keys(Hotkey)
    /// A Shortcuts.app shortcut, by name.
    case shortcut(name: String)
    case submenu([RadialSlice])

    enum Kind: String, CaseIterable, Identifiable, Codable {
        case app, file, url, command, keys, shortcut, submenu
        var id: String { rawValue }
        var title: String {
            switch self {
            case .app: "Open App"; case .file: "Open File or Folder"; case .url: "Open Link"; case .command: "Run BigQoL Command"
            case .keys: "Send Keyboard Shortcut"; case .shortcut: "Run Shortcut"; case .submenu: "Submenu"
            }
        }
        var symbol: String {
            switch self {
            case .app: "app"; case .file: "doc"; case .url: "link"; case .command: "command"
            case .keys: "keyboard"; case .shortcut: "square.2.layers.3d"; case .submenu: "circle.grid.cross"
            }
        }
        /// An empty action of this kind, for the editor.
        var blank: RadialAction {
            switch self {
            case .app: .app(bundleID: ""); case .file: .file(path: ""); case .url: .url(""); case .command: .command(id: "")
            case .keys: .keys(Hotkey(kVK_ANSI_C, .command)); case .shortcut: .shortcut(name: ""); case .submenu: .submenu([])
            }
        }
    }

    var kind: Kind {
        switch self {
        case .app: .app; case .file: .file; case .url: .url; case .command: .command
        case .keys: .keys; case .shortcut: .shortcut; case .submenu: .submenu
        }
    }

    /// One line saying exactly what the slice will do. Shown in the wheel's centre and in the editor.
    var summary: String {
        switch self {
        case .app(let id): id.isEmpty ? "No app chosen" : "Opens \(id)"
        case .file(let p): p.isEmpty ? "No file chosen" : "Opens \((p as NSString).abbreviatingWithTildeInPath)"
        case .url(let s): s.isEmpty ? "No link entered" : "Opens \(s)"
        case .command(let id): id.isEmpty ? "No command chosen" : "Runs \(id)"
        case .keys(let k): "Sends \(k.display)"
        case .shortcut(let n): n.isEmpty ? "No shortcut chosen" : "Runs the shortcut “\(n)”"
        case .submenu(let s): "Opens a submenu of \(s.count)"
        }
    }

    /// Accepts "example.com" as https. Refuses script and inline-data schemes, and file URLs (use a file slice).
    static func normalizedURL(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        let withScheme = t.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil ? "https://" + t : t
        guard let u = URL(string: withScheme), let scheme = u.scheme?.lowercased(),
              !["javascript", "data", "file", "vbscript"].contains(scheme) else { return nil }
        if scheme == "http" || scheme == "https" { guard let h = u.host, !h.isEmpty else { return nil } }
        return u
    }
}

/// How a slice is drawn when the action's own icon is not wanted.
enum RadialIcon: Equatable, Hashable {
    case symbol(String)
    case app(bundleID: String)
}

struct RadialSlice: Identifiable, Equatable, Hashable {
    var id = UUID()
    var label: String
    var icon: RadialIcon?
    var action: RadialAction

    init(id: UUID = UUID(), _ label: String, icon: RadialIcon? = nil, _ action: RadialAction) {
        self.id = id; self.label = label; self.icon = icon; self.action = action
    }
    var submenu: [RadialSlice]? { if case .submenu(let s) = action { s } else { nil } }
}

struct RadialProfile: Identifiable, Equatable, Codable {
    var id = UUID()
    var name: String
    /// Bundle identifiers this profile is used for. Ignored for the default profile.
    var apps: [String] = []
    var slices: [RadialSlice]
}

struct RadialConfig: Equatable, Codable {
    static let currentVersion = 1
    static let minSegments = 4, maxSlices = 12, maxDepth = 4

    var version = currentVersion
    var defaultProfile: RadialProfile
    var appProfiles: [RadialProfile] = []

    /// The profile for the frontmost app: the first app profile naming it that has any slices, else the default.
    func profile(for bundleID: String?) -> RadialProfile {
        guard let bundleID, !bundleID.isEmpty else { return defaultProfile }
        return appProfiles.first { $0.apps.contains(bundleID) && !$0.slices.isEmpty } ?? defaultProfile
    }

    var allProfiles: [RadialProfile] { [defaultProfile] + appProfiles }

    /// A first wheel that only uses things every Mac has.
    static var starter: RadialConfig {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return RadialConfig(defaultProfile: RadialProfile(name: "Default", slices: [
            RadialSlice("Copy", icon: .symbol("doc.on.doc"), .keys(Hotkey(kVK_ANSI_C, .command))),
            RadialSlice("Paste", icon: .symbol("doc.on.clipboard"), .keys(Hotkey(kVK_ANSI_V, .command))),
            RadialSlice("Undo", icon: .symbol("arrow.uturn.backward"), .keys(Hotkey(kVK_ANSI_Z, .command))),
            RadialSlice("Screenshot", icon: .symbol("camera.viewfinder"), .keys(Hotkey(kVK_ANSI_5, [.command, .shift]))),
            RadialSlice("Downloads", icon: .symbol("arrow.down.circle"), .file(path: home.appendingPathComponent("Downloads").path)),
            RadialSlice("Finder", .app(bundleID: "com.apple.finder")),
            RadialSlice("Apps", icon: .symbol("square.grid.2x2"), .submenu([
                RadialSlice("Safari", .app(bundleID: "com.apple.Safari")),
                RadialSlice("Mail", .app(bundleID: "com.apple.mail")),
                RadialSlice("Calendar", .app(bundleID: "com.apple.iCal")),
                RadialSlice("Notes", .app(bundleID: "com.apple.Notes")),
                RadialSlice("System Settings", .app(bundleID: "com.apple.systempreferences")),
            ])),
            RadialSlice("New Tab", icon: .symbol("plus.square.on.square"), .keys(Hotkey(kVK_ANSI_T, .command))),
        ]))
    }

    // MARK: Import and export

    func exportJSON() throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    struct Imported { var config: RadialConfig; var warnings: [String] }

    /// Decodes and makes the result safe to use: at most 12 slices a level, at most 4 levels, fresh ids where missing.
    static func importJSON(_ data: Data) throws -> Imported {
        guard data.count <= 1_000_000 else { throw FeatureError("This file is too large to be a radial menu.") }
        let c: RadialConfig
        do { c = try JSONDecoder().decode(RadialConfig.self, from: data) } catch {
            throw FeatureError("This is not a radial menu file (\(Self.describe(error))).")
        }
        guard c.version <= currentVersion else { throw FeatureError("This file was made by a newer version of BigQoL.") }
        var warnings: [String] = []
        var out = c
        out.version = currentVersion
        out.defaultProfile.slices = sanitize(c.defaultProfile.slices, depth: 1, where: c.defaultProfile.name, &warnings)
        out.appProfiles = c.appProfiles.map { p in
            var p = p; p.slices = sanitize(p.slices, depth: 1, where: p.name, &warnings)
            p.apps = Array(NSOrderedSet(array: p.apps.filter { !$0.isEmpty })) as? [String] ?? []
            return p
        }
        return Imported(config: out, warnings: warnings)
    }

    static func sanitize(_ s: [RadialSlice], depth: Int, where name: String, _ warnings: inout [String]) -> [RadialSlice] {
        var s = s
        if s.count > maxSlices { warnings.append("“\(name)” had \(s.count) slices; only the first \(maxSlices) were kept."); s = Array(s.prefix(maxSlices)) }
        var seen = Set<UUID>()
        return s.map { x in
            var x = x
            if !seen.insert(x.id).inserted { x.id = UUID() }
            if case .submenu(let inner) = x.action {
                if depth >= maxDepth { warnings.append("Submenus deeper than \(maxDepth) levels were removed from “\(name)”."); x.action = .submenu([]) }
                else { x.action = .submenu(sanitize(inner, depth: depth + 1, where: x.label, &warnings)) }
            }
            return x
        }
    }

    private static func describe(_ e: Error) -> String {
        switch e as? DecodingError {
        case .keyNotFound(let k, let c)?: "missing “\(k.stringValue)” at \(path(c))"
        case .typeMismatch(_, let c)?, .valueNotFound(_, let c)?, .dataCorrupted(let c)?: "\(c.debugDescription) at \(path(c))"
        default: e.localizedDescription
        }
    }
    private static func path(_ c: DecodingError.Context) -> String {
        let p = c.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        return p.isEmpty ? "the top" : p
    }
}

// MARK: - JSON shape
// Hand-written files may leave out ids, versions, app lists and app profiles.

extension RadialConfig {
    private enum K: String, CodingKey { case version, defaultProfile, appProfiles }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        defaultProfile = try c.decode(RadialProfile.self, forKey: .defaultProfile)
        appProfiles = try c.decodeIfPresent([RadialProfile].self, forKey: .appProfiles) ?? []
    }
}

extension RadialProfile {
    private enum K: String, CodingKey { case id, name, apps, slices }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
        slices = try c.decode([RadialSlice].self, forKey: .slices)
    }
}
// Readable by hand: {"label": "Safari", "action": {"type": "app", "bundleID": "com.apple.Safari"}, "icon": {"symbol": "safari"}}

extension RadialSlice: Codable {
    private enum K: String, CodingKey { case id, label, icon, action }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        icon = try c.decodeIfPresent(RadialIcon.self, forKey: .icon)
        action = try c.decode(RadialAction.self, forKey: .action)
    }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: K.self)
        try c.encode(id, forKey: .id); try c.encode(label, forKey: .label)
        try c.encodeIfPresent(icon, forKey: .icon); try c.encode(action, forKey: .action)
    }
}

extension RadialIcon: Codable {
    private enum K: String, CodingKey { case symbol, app }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        if let s = try c.decodeIfPresent(String.self, forKey: .symbol) { self = .symbol(s) }
        else { self = .app(bundleID: try c.decode(String.self, forKey: .app)) }
    }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: K.self)
        switch self {
        case .symbol(let s): try c.encode(s, forKey: .symbol)
        case .app(let id): try c.encode(id, forKey: .app)
        }
    }
}

extension RadialAction: Codable {
    private enum K: String, CodingKey { case type, bundleID, path, url, id, keyCode, modifiers, name, slices }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .app: self = .app(bundleID: try c.decode(String.self, forKey: .bundleID))
        case .file: self = .file(path: try c.decode(String.self, forKey: .path))
        case .url: self = .url(try c.decode(String.self, forKey: .url))
        case .command: self = .command(id: try c.decode(String.self, forKey: .id))
        case .keys:
            var k = Hotkey(0, [])
            k.keyCode = try c.decode(UInt32.self, forKey: .keyCode); k.modifiers = try c.decode(UInt32.self, forKey: .modifiers)
            self = .keys(k)
        case .shortcut: self = .shortcut(name: try c.decode(String.self, forKey: .name))
        case .submenu: self = .submenu(try c.decodeIfPresent([RadialSlice].self, forKey: .slices) ?? [])
        }
    }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: K.self)
        try c.encode(kind, forKey: .type)
        switch self {
        case .app(let id): try c.encode(id, forKey: .bundleID)
        case .file(let p): try c.encode(p, forKey: .path)
        case .url(let s): try c.encode(s, forKey: .url)
        case .command(let id): try c.encode(id, forKey: .id)
        case .keys(let k): try c.encode(k.keyCode, forKey: .keyCode); try c.encode(k.modifiers, forKey: .modifiers)
        case .shortcut(let n): try c.encode(n, forKey: .name)
        case .submenu(let s): try c.encode(s, forKey: .slices)
        }
    }
}

// MARK: - Geometry

/// Angles are degrees clockwise from 12 o'clock. Vectors are y-up (Cocoa), from the wheel's centre to the pointer.
enum RadialGeometry {
    /// Segments drawn for `count` slices: never fewer than 4, never more than 12.
    static func segments(_ count: Int) -> Int { min(RadialConfig.maxSlices, max(RadialConfig.minSegments, count)) }

    static func angle(dx: Double, dy: Double) -> Double {
        let a = atan2(dx, dy) * 180 / .pi // 0 at the top, 90 to the right
        return a < 0 ? a + 360 : a
    }
    /// Centre of segment `i`; segment 0 is centred at the top.
    static func centre(of i: Int, segments n: Int) -> Double { Double(i) * 360 / Double(n) }

    static func segment(atAngle a: Double, segments n: Int) -> Int {
        let w = 360 / Double(n)
        let shifted = (a + w / 2).truncatingRemainder(dividingBy: 360)
        return min(n - 1, Int((shifted < 0 ? shifted + 360 : shifted) / w))
    }

    /// The slice under the pointer, or nil inside the dead centre, beyond `outer`, or over an empty segment.
    static func slice(dx: Double, dy: Double, count: Int, deadZone: Double, outer: Double? = nil) -> Int? {
        guard count > 0 else { return nil }
        let r = (dx * dx + dy * dy).squareRoot()
        guard r >= deadZone, r <= (outer ?? .infinity) else { return nil }
        let i = segment(atAngle: angle(dx: dx, dy: dy), segments: segments(count))
        return i < count ? i : nil
    }

    /// The non-empty slice whose centre is closest to `a` (for arrow keys).
    static func nearest(toAngle a: Double, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let n = segments(count)
        return (0..<count).min { distance(centre(of: $0, segments: n), a) < distance(centre(of: $1, segments: n), a) }
    }
    static func distance(_ a: Double, _ b: Double) -> Double { let d = abs(a - b).truncatingRemainder(dividingBy: 360); return min(d, 360 - d) }
}

// MARK: - Navigation

/// The open wheel: a stack of levels (submenus), the highlighted slice and what each key does.
struct RadialNavigator: Equatable {
    struct Level: Equatable { var title: String; var slices: [RadialSlice] }
    enum Key: Equatable { case up, down, left, right, next, previous, number(Int), enter, escape, back }
    enum Effect: Equatable { case nothing, run(RadialSlice), pushed, popped, close }

    private(set) var stack: [Level]
    var selected: Int?

    init(title: String, slices: [RadialSlice]) { stack = [Level(title: title, slices: Array(slices.prefix(RadialConfig.maxSlices)))] }

    var level: Level { stack[stack.count - 1] }
    var slices: [RadialSlice] { level.slices }
    var depth: Int { stack.count }
    var selectedSlice: RadialSlice? { selected.flatMap { slices.indices.contains($0) ? slices[$0] : nil } }
    var path: [String] { stack.map(\.title) }

    mutating func hover(_ i: Int?) { selected = i.flatMap { slices.indices.contains($0) ? $0 : nil } }

    /// Choosing a slice: a submenu opens in place, anything else is returned to be run.
    mutating func activate(_ i: Int) -> Effect {
        guard slices.indices.contains(i) else { return .nothing }
        let s = slices[i]
        if let inner = s.submenu {
            guard stack.count < RadialConfig.maxDepth + 1 else { return .nothing }
            stack.append(Level(title: s.label, slices: Array(inner.prefix(RadialConfig.maxSlices)))); selected = nil
            return .pushed
        }
        return .run(s)
    }
    /// Back one level; closes at the top.
    mutating func back() -> Effect {
        guard stack.count > 1 else { return .close }
        let came = stack.removeLast().title
        selected = slices.firstIndex { $0.label == came && $0.submenu != nil }
        return .popped
    }

    mutating func handle(_ k: Key) -> Effect {
        let n = slices.count
        switch k {
        case .escape, .back: return back()
        case .enter: return selected.map { activate($0) } ?? .nothing
        case .number(let x):
            // 1…9 are the first nine slices, 0 is the tenth, then - and = (passed as 11 and 12).
            let i = x == 0 ? 9 : x - 1
            return i < n ? activate(i) : .nothing
        case .next, .previous:
            guard n > 0 else { return .nothing }
            let d = k == .next ? 1 : -1
            selected = selected.map { (($0 + d) % n + n) % n } ?? (d > 0 ? 0 : n - 1)
            return .nothing
        case .up, .right, .down, .left:
            let a: Double = k == .up ? 0 : k == .right ? 90 : k == .down ? 180 : 270
            selected = RadialGeometry.nearest(toAngle: a, count: n)
            return .nothing
        }
    }
}

// MARK: - Command guard

/// Whether a command slice may run. Destructive commands always ask first; the menu never runs itself.
enum RadialCommandGate {
    struct Ref: Equatable { var id: String, title: String, isDestructive: Bool }
    enum Decision: Equatable { case run, confirm(title: String), unavailable, refused }

    static let ownPrefix = "radial-menu."

    static func decide(_ id: String, among available: [Ref]) -> Decision {
        guard !id.isEmpty, !id.hasPrefix(ownPrefix) else { return .refused }
        guard let c = available.first(where: { $0.id == id }) else { return .unavailable }
        return c.isDestructive ? .confirm(title: c.title) : .run
    }
    /// What the editor offers: safe commands first, destructive ones last (they ask when run), never the menu's own.
    static func choices(_ all: [Ref]) -> [Ref] {
        var seen = Set<String>()
        return all.filter { !$0.id.hasPrefix(ownPrefix) && seen.insert($0.id).inserted }
            .sorted { ($0.isDestructive ? 1 : 0, $0.title.lowercased()) < ($1.isDestructive ? 1 : 0, $1.title.lowercased()) }
    }
}

// MARK: - Triggers

enum RadialMouseTrigger: String, CaseIterable, Codable, Identifiable {
    case off, middle, button4, button5, modifierRightClick
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "None"; case .middle: "Middle button"; case .button4: "Button 4 (back)"; case .button5: "Button 5 (forward)"
        case .modifierRightClick: "Modifier + right-click"
        }
    }
    /// CGEvent button number for the "other" buttons.
    var buttonNumber: Int64? {
        switch self { case .middle: 2; case .button4: 3; case .button5: 4; default: nil }
    }
    var downType: CGEventType? {
        switch self { case .off: nil; case .modifierRightClick: .rightMouseDown; default: .otherMouseDown }
    }
    var upType: CGEventType? {
        switch self { case .off: nil; case .modifierRightClick: .rightMouseUp; default: .otherMouseUp }
    }
    /// Does this press open the menu?
    func matchesDown(_ type: CGEventType, button: Int64, flags: CGEventFlags, modifier: ModifierChoice) -> Bool {
        guard type == downType else { return false }
        if self == .modifierRightClick { return modifier.matches(flags) }
        return button == buttonNumber
    }
}

/// Hold-versus-tap: a short press leaves the menu open to click; a long one runs what it is let go over.
enum RadialHold {
    static let tapTime: TimeInterval = 0.3
    enum Outcome: Equatable { case stayOpen, activate(Int), close }
    static func release(heldFor t: TimeInterval, selected: Int?, moved: Bool, tapTime: TimeInterval = RadialHold.tapTime) -> Outcome {
        if let selected, moved || t >= tapTime { return .activate(selected) }
        if t < tapTime || !moved { return .stayOpen }
        return .close
    }
}

extension Hotkey {
    /// Carbon modifier mask to event flags, for sending the shortcut.
    var eventFlags: CGEventFlags {
        var f: CGEventFlags = []
        if modifiers & UInt32(cmdKey) != 0 { f.insert(.maskCommand) }
        if modifiers & UInt32(optionKey) != 0 { f.insert(.maskAlternate) }
        if modifiers & UInt32(controlKey) != 0 { f.insert(.maskControl) }
        if modifiers & UInt32(shiftKey) != 0 { f.insert(.maskShift) }
        return f
    }
}

/// When slice names are drawn on the wheel.
enum RadialLabels: String, CaseIterable, Codable, Identifiable {
    case automatic, always, never
    var id: String { rawValue }
    var title: String { switch self { case .automatic: "When there is room"; case .always: "Always"; case .never: "Never" } }
    func shows(segments n: Int, radius: CGFloat) -> Bool {
        switch self { case .automatic: n <= 8 || radius >= 130; case .always: true; case .never: false }
    }
}

/// Where the wheel opens.
enum RadialPlacement: String, CaseIterable, Codable, Identifiable {
    case pointer, screenCentre
    var id: String { rawValue }
    var title: String { self == .pointer ? "At the pointer" : "Centre of the display" }
}

/// Look of the open wheel.
struct RadialStyle: Equatable {
    var highlight = RGBA.accent, labels = RadialLabels.automatic, innerFraction: CGFloat = 0.3, shadow = true, opacity = 1.0, showCentre = true
}

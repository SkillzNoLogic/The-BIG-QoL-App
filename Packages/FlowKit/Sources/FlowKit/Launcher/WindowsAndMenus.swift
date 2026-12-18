import AppKit
import ApplicationServices
import QoLCore

/// Open windows from the window server (every Space, no permission needed for the list) joined with Accessibility
/// (titles, raising a particular window). Either half may be missing; the result degrades instead of failing.
enum WindowList {
    struct CGWin: Equatable, Sendable { let id: CGWindowID; let pid: pid_t; let owner: String; let title: String?; let frame: CGRect }
    struct AXWin: Equatable, Sendable { let pid: pid_t; let index: Int; let title: String; let frame: CGRect? }
    struct Entry: Equatable, Sendable {
        let pid: pid_t; let app: String; let title: String
        /// Index into the app's Accessibility windows; nil when only the window server knows it (another Space, or no access).
        let axIndex: Int?
        let count: Int
    }

    /// Accessibility windows first, then window-server windows not matched by title or frame. Windows without a title
    /// (no Screen Recording, no Accessibility) are folded into one entry per app.
    static func merge(cg: [CGWin], ax: [AXWin], appNames: [pid_t: String] = [:]) -> [Entry] {
        var out: [Entry] = [], used = Set<CGWindowID>()
        let byPid = Dictionary(grouping: cg, by: \.pid)
        for w in ax {
            let mine = byPid[w.pid] ?? []
            let match = mine.first { !used.contains($0.id) && $0.title == w.title } ?? mine.first { !used.contains($0.id) && w.frame.map(near($0.frame)) == true }
            if let m = match { used.insert(m.id) }
            out.append(Entry(pid: w.pid, app: appNames[w.pid] ?? match?.owner ?? "", title: w.title, axIndex: w.index, count: 1))
        }
        let axPids = Set(ax.map(\.pid))
        var untitled: [pid_t: (String, Int)] = [:], order: [pid_t] = []
        for w in cg where !used.contains(w.id) {
            if let t = w.title?.nilIfEmpty { out.append(Entry(pid: w.pid, app: appNames[w.pid] ?? w.owner, title: t, axIndex: nil, count: 1)) }
            else if !axPids.contains(w.pid) {
                if untitled[w.pid] == nil { order.append(w.pid) }
                untitled[w.pid, default: (appNames[w.pid] ?? w.owner, 0)].1 += 1
            }
        }
        for p in order { let u = untitled[p]!; out.append(Entry(pid: p, app: u.0, title: u.0, axIndex: nil, count: u.1)) }
        return out
    }
    private static func near(_ a: CGRect) -> (CGRect) -> Bool { { b in abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2 } }

    /// Normal app windows of the given processes. Titles are only present with Screen Recording access.
    static func windowServer(pids: Set<pid_t>) -> [CGWin] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard (d[kCGWindowLayer as String] as? Int) == 0, let pid = d[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let id = d[kCGWindowNumber as String] as? CGWindowID, (d[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let b = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width >= 120, r.height >= 80 else { return nil }
            // Windows that are neither on screen nor minimised are usually hidden helpers; ones with a title are kept (other Spaces).
            let title = d[kCGWindowName as String] as? String
            guard (d[kCGWindowIsOnscreen as String] as? Bool) == true || title?.isEmpty == false else { return nil }
            return CGWin(id: id, pid: pid, owner: d[kCGWindowOwnerName as String] as? String ?? "", title: title, frame: r)
        }
    }
}

/// An Accessibility element that is only touched off the main thread or for a single action.
struct AXRef: @unchecked Sendable { let element: AXUIElement }

enum AXRead {
    static func value(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success ? v : nil
    }
    static func windows(pid: pid_t, timeout: Float = 0.15) -> [(WindowList.AXWin, AXRef)] {
        let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, timeout)
        guard let ws = value(app, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return ws.enumerated().compactMap { i, w in
            AXUIElementSetMessagingTimeout(w, timeout)
            guard let t = value(w, kAXTitleAttribute) as? String, !t.isEmpty else { return nil }
            var frame: CGRect?
            if let p = value(w, kAXPositionAttribute), let s = value(w, kAXSizeAttribute), CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() {
                var pt = CGPoint.zero, sz = CGSize.zero
                if AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) { frame = CGRect(origin: pt, size: sz) }
            }
            return (WindowList.AXWin(pid: pid, index: i, title: t, frame: frame), AXRef(element: w))
        }
    }
}

// MARK: menu commands

struct MenuNode: Sendable {
    var title: String
    var enabled = true
    var shortcut = ""
    var children: [MenuNode] = []
    /// Position under the menu bar, used to find the element again.
    var ref: AXRef?
}

struct MenuCommand: Equatable, Sendable {
    let path: [String]
    let shortcut: String
    var title: String { path.last ?? "" }
    var location: String { path.dropLast().joined(separator: " › ") }
}

enum MenuCommands {
    /// Leaves of enabled menus, with the menus they are in. Separators, disabled items and containers are left out;
    /// the first item with a given path wins.
    static func flatten(_ roots: [MenuNode], maxDepth: Int = 6) -> [(MenuCommand, AXRef?)] {
        var out: [(MenuCommand, AXRef?)] = [], seen = Set<[String]>()
        func walk(_ n: MenuNode, _ path: [String], _ depth: Int) {
            let t = n.title.trimmed
            guard !t.isEmpty, n.enabled, depth <= maxDepth else { return }
            let p = path + [t]
            if n.children.isEmpty { if seen.insert(p).inserted { out.append((MenuCommand(path: p, shortcut: n.shortcut), n.ref)) } }
            else { siblings(n.children).forEach { walk($0, p, depth + 1) } }
        }
        for r in roots { let t = r.title.trimmed; if !t.isEmpty, r.enabled { siblings(r.children).forEach { walk($0, [t], 1) } } }
        return out
    }

    /// Hidden Option-key alternates ("Empty Bin" after "Empty Bin…") skip the confirmation of the visible item, so they are left out.
    /// "Services" is an app-independent submenu.
    static func siblings(_ items: [MenuNode]) -> [MenuNode] {
        func base(_ t: String) -> String { FuzzyMatcher.fold(t.trimmed.replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")) }
        var out: [MenuNode] = []
        for n in items where n.title.trimmed != "Services" {
            if let prev = out.last, !base(prev.title).isEmpty, base(prev.title) == base(n.title) { continue }
            out.append(n)
        }
        return out
    }

    /// The item's own name counts most; words of the menus it is in count a little less.
    static func score(_ c: MenuCommand, _ q: [Character]) -> Double? {
        let own = FuzzyMatcher.score(prepared: q, .init(c.title.replacingOccurrences(of: "…", with: "")))
        let full = FuzzyMatcher.score(prepared: q, .init(c.path.joined(separator: " "))).map { $0 * 0.8 }
        guard let best = [own, full].compactMap({ $0 }).max() else { return nil }
        return best - Double(c.path.count) * 2
    }
    static func rank(_ cs: [MenuCommand], query: String) -> [MenuCommand] {
        let q = Array(FuzzyMatcher.fold(query.trimmed))
        let scored: [(cmd: MenuCommand, score: Double)] = cs.compactMap { c in score(c, q).map { (cmd: c, score: $0) } }
        return scored.sorted { a, b in a.score == b.score ? a.cmd.title.count < b.cmd.title.count : a.score > b.score }.map(\.cmd)
    }

    /// AXMenuItemCmdModifiers: bit 0 Shift, 1 Option, 2 Control, 3 means "no Command".
    static func shortcut(char: String?, glyph: Int?, modifiers: Int?) -> String {
        let glyphs: [Int: String] = [0x02: "⇥", 0x04: "⌅", 0x0B: "↩", 0x17: "⌫", 0x1B: "⎋", 0x64: "←", 0x65: "→", 0x68: "↑", 0x6A: "↓", 0x0A: "⌦", 0x6F: "F1", 0x70: "F2", 0x71: "F3", 0x72: "F4", 0x73: "F5", 0x74: "F6", 0x75: "F7", 0x76: "F8", 0x77: "F9", 0x78: "F10", 0x79: "F11", 0x7A: "F12", 0x09: "Space"]
        let key = char?.trimmed.nilIfEmpty?.uppercased() ?? glyph.flatMap { glyphs[$0] } ?? ""
        guard !key.isEmpty else { return "" }
        let m = modifiers ?? 0
        var out = ""
        if m & 4 != 0 { out += "⌃" }
        if m & 2 != 0 { out += "⌥" }
        if m & 1 != 0 { out += "⇧" }
        if m & 8 == 0 { out += "⌘" }
        return out + key
    }
}

/// Walks the menu bar of an app through Accessibility. Off the main thread; results are kept for a few seconds per app.
actor MenuReader {
    static let shared = MenuReader()
    private var cache: [pid_t: (Date, [(MenuCommand, AXRef?)])] = [:]
    static let lifetime: TimeInterval = 10

    func commands(pid: pid_t, now: Date = Date()) -> [(MenuCommand, AXRef?)] {
        if let c = cache[pid], now.timeIntervalSince(c.0) < Self.lifetime { return c.1 }
        guard AXIsProcessTrusted() else { return [] }
        let r = MenuCommands.flatten(Self.read(pid))
        cache = cache.filter { now.timeIntervalSince($0.value.0) < Self.lifetime }
        cache[pid] = (now, r); return r
    }

    /// The Apple menu and Services are skipped: they are the same everywhere, or slow and huge.
    static func read(_ pid: pid_t, budget: Int = 2500) -> [MenuNode] {
        let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = AXRead.value(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
        var left = budget
        func children(_ e: AXUIElement) -> [AXUIElement] { AXRead.value(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        func item(_ e: AXUIElement, _ depth: Int) -> MenuNode? {
            left -= 1; guard left > 0 else { return nil }
            AXUIElementSetMessagingTimeout(e, 0.25)
            let names = [kAXTitleAttribute, kAXEnabledAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdVirtualKeyAttribute, kAXMenuItemCmdGlyphAttribute, kAXMenuItemCmdModifiersAttribute, kAXChildrenAttribute] as CFArray
            var vals: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(), &vals) == .success, let v = vals as? [Any], v.count == 7 else { return nil }
            let title = v[0] as? String ?? ""
            var n = MenuNode(title: title, enabled: v[1] as? Bool ?? true, shortcut: MenuCommands.shortcut(char: v[2] as? String, glyph: v[4] as? Int, modifiers: v[5] as? Int), ref: AXRef(element: e))
            if depth < 6, title != "Services", let sub = (v[6] as? [AXUIElement])?.first { n.children = children(sub).compactMap { item($0, depth + 1) } }
            return n
        }
        return children(bar as! AXUIElement).dropFirst().compactMap { top in
            AXUIElementSetMessagingTimeout(top, 0.25)
            guard let t = AXRead.value(top, kAXTitleAttribute) as? String, let menu = children(top).first else { return nil }
            return MenuNode(title: t, children: children(menu).compactMap { item($0, 1) })
        }
    }
}

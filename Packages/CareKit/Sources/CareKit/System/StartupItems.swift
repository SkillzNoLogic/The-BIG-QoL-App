import AppKit
import QoLCore

/// Something that starts by itself.
struct StartupItem: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable { case userAgent = "Your agents", globalAgent = "Agents for all users", daemon = "System daemons" }
    let label: String, kind: Kind, plist: String
    var program: String?
    var runAtLoad = false, keepAlive = false, scheduled = false
    var enabled = true, pid: Int32?
    /// What a launcher such as `open` or `sh` was told to start.
    var target: String?
    var developer = "", isApple = false, programMissing = false
    var memory: Int64 = 0, cpu = 0.0
    var id: String { plist }
    static let launchers: Set<String> = ["open", "sh", "bash", "zsh", "env", "osascript", "python", "python3", "node", "ruby", "perl"]
    var usesLauncher: Bool { program.map { Self.launchers.contains(($0 as NSString).lastPathComponent) } ?? false }
    var name: String { usesLauncher ? target.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? label : program.map { p in p.range(of: ".app/").map { ((String(p[..<$0.lowerBound]) as NSString).lastPathComponent) } ?? (p as NSString).lastPathComponent } ?? label }
    /// launchd's name for where the job lives.
    func domain(_ uid: uid_t) -> String { kind == .daemon ? "system" : "gui/\(uid)" }
    /// Plain estimate from how it starts and what it uses now.
    enum Impact: Int, Comparable, Sendable { case none, low, medium, high
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
        var text: String { ["None", "Low", "Medium", "High"][rawValue] } }
    var impact: Impact {
        guard enabled, !programMissing else { return .none }
        if memory > 300_000_000 || cpu > 10 { return .high }
        if memory > 80_000_000 || cpu > 2 { return .medium }
        return .low
    }
    var starts: String { programMissing ? "Its program is missing" : keepAlive ? "Always running" : runAtLoad ? "At login" : scheduled ? "On a schedule" : "When needed" }
}

enum StartupScan {
    static func parse(_ data: Data, path: String, kind: StartupItem.Kind) -> (StartupItem, disabledInFile: Bool)? {
        guard let p = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any], let label = p["Label"] as? String, !label.isEmpty else { return nil }
        var i = StartupItem(label: label, kind: kind, plist: path)
        i.program = p["Program"] as? String ?? (p["ProgramArguments"] as? [String])?.first
        if i.program == nil, let b = p["BundleProgram"] as? String { i.program = b }
        i.target = (p["ProgramArguments"] as? [String])?.dropFirst().first { $0.hasPrefix("/") }
        i.runAtLoad = p["RunAtLoad"] as? Bool ?? false
        i.keepAlive = (p["KeepAlive"] as? Bool) ?? (p["KeepAlive"] as? [String: Any] != nil)
        i.scheduled = p["StartInterval"] != nil || p["StartCalendarInterval"] != nil || p["WatchPaths"] != nil
        return (i, p["Disabled"] as? Bool ?? false)
    }
    /// `launchctl print-disabled`: label → enabled.
    static func parseOverrides(_ s: String) -> [String: Bool] {
        s.split(separator: "\n").reduce(into: [:]) { m, l in
            let c = l.components(separatedBy: "\" => "); guard c.count == 2, let q = c[0].firstIndex(of: "\"") else { return }
            let v = c[1].trimmingCharacters(in: .whitespaces); m[String(c[0][c[0].index(after: q)...])] = v == "enabled" || v == "false"
        }
    }
    /// `launchctl list`: label → pid of running jobs.
    static func parseRunning(_ s: String) -> [String: Int32] {
        s.split(separator: "\n").reduce(into: [:]) { m, l in let c = l.split(separator: "\t"); if c.count == 3, let p = Int32(c[0]) { m[String(c[2])] = p } }
    }
    static func roots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [(URL, StartupItem.Kind)] {
        [(home.appendingPathComponent("Library/LaunchAgents"), .userAgent), (URL(fileURLWithPath: "/Library/LaunchAgents"), .globalAgent), (URL(fileURLWithPath: "/Library/LaunchDaemons"), .daemon)]
    }
    static func scan(_ roots: [(URL, StartupItem.Kind)], userOverrides: [String: Bool], systemOverrides: [String: Bool], running: [String: Int32], procs: [ProcRow], sign: (URL) -> Signature = { Signature.read($0) }) -> [StartupItem] {
        roots.flatMap { dir, kind in
            DiskScan.children(dir).filter { $0.pathExtension == "plist" }.compactMap { u -> StartupItem? in
                guard let d = try? Data(contentsOf: u), let parsed = parse(d, path: u.path, kind: kind) else { return nil }
                var i = parsed.0
                i.enabled = (kind == .daemon ? systemOverrides : userOverrides)[i.label] ?? !parsed.disabledInFile
                i.pid = running[i.label]
                if let p = i.program, p.hasPrefix("/") {
                    if FileManager.default.fileExists(atPath: p) { let s = sign(URL(fileURLWithPath: p)); i.developer = i.usesLauncher ? "Started through \((p as NSString).lastPathComponent)" : s.developer; i.isApple = s.isApple && !i.usesLauncher } else { i.programMissing = true }
                    if i.pid == nil, kind == .daemon { i.pid = procs.first { $0.path == p }?.pid }
                }
                if i.label.hasPrefix("com.apple.") { i.isApple = true }
                if let pid = i.pid, let r = procs.first(where: { $0.pid == pid }) { i.memory = r.memory; i.cpu = r.cpu }
                return i
            }
        }
    }
    /// Commands to turn an item on or off. The override survives restarts and leaves the file as it is.
    static func commands(_ i: StartupItem, enable: Bool, uid: uid_t) -> [[String]] {
        let d = i.domain(uid), t = "\(d)/\(i.label)"
        return enable ? [["/bin/launchctl", "enable", t], ["/bin/launchctl", "bootstrap", d, i.plist]] : [["/bin/launchctl", "disable", t], ["/bin/launchctl", "bootout", t]]
    }

    struct BackgroundItem: Identifiable, Equatable, Sendable { let id: String; var name = "", developer = "", type = "", identifier = "", url = "", enabled = false, allowed = false }
    /// `sfltool dumpbtm`: the list behind Login Items & Extensions.
    static func parseBTM(_ s: String, uid: uid_t) -> [BackgroundItem] {
        var out: [BackgroundItem] = [], cur: BackgroundItem?, mine = true, n = 0
        func flush() { if let c = cur, !c.name.isEmpty || !c.identifier.isEmpty { out.append(c) }; cur = nil }
        for raw in s.split(separator: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("Records for UID") { flush(); let u = l.split(separator: " "); mine = u.count > 3 && (u[3] == "\(uid)" || u[3] == "0"); continue }
            if l.hasPrefix("#"), l.hasSuffix(":"), Int(l.dropFirst().dropLast()) != nil { flush(); if mine { n += 1; cur = BackgroundItem(id: "\(n)") }; continue }
            guard cur != nil, let c = l.range(of: ": ") else { continue }
            let v = String(l[c.upperBound...]).trimmingCharacters(in: .whitespaces); if v == "(null)" { continue }
            switch String(l[..<c.lowerBound]) {
            case "Name": cur?.name = v
            case "Developer Name": cur?.developer = v
            case "Type": cur?.type = v.components(separatedBy: " (0x")[0]
            case "Identifier": cur?.identifier = v
            case "URL": cur?.url = v
            case "Disposition": let d = v.components(separatedBy: "]")[0].replacingOccurrences(of: "[", with: "").components(separatedBy: ", "); cur?.enabled = d.contains("enabled"); cur?.allowed = d.contains("allowed")
            default: break
            }
        }
        flush(); return out
    }
}

/// Our own ordered start list.
struct DelayedApp: Codable, Hashable, Identifiable, Sendable { var id = UUID(); var path: String; var delay = 5.0; var hidden = true; var name: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension } }
enum LaunchSequence {
    /// When each app opens, in seconds from the start: delays add up in list order.
    static func times(_ a: [DelayedApp]) -> [Double] { var t = 0.0; return a.map { t += max(0, $0.delay); return t } }
    /// Run once per login, and only shortly after it: not when this app is merely reopened later.
    static func shouldRun(login: TimeInterval?, last: TimeInterval, now: TimeInterval, window: TimeInterval = 600) -> Bool {
        guard let login else { return false }
        return abs(login - last) > 1 && now - login >= 0 && now - login < window
    }
    /// The Dock starts with the session. (`loginwindow` may have been waiting at the login screen for hours.)
    /// Whether the list may run now, given the power source.
    static func allowed(onBattery: Bool?, skipOnBattery: Bool) -> Bool { !(skipOnBattery && onBattery == true) }
    static func loginTime() -> TimeInterval? {
        NSRunningApplicationLookup.pid("com.apple.dock").flatMap(Procs.startTime)
    }
}
enum StartupFilter {
    /// What the list shows. Sorting is done by the caller.
    static func visible(_ items: [StartupItem], showApple: Bool, kinds: [StartupItem.Kind]) -> [StartupItem] {
        items.filter { (showApple || !$0.isApple) && kinds.contains($0.kind) }
    }
    static func sorted(_ items: [StartupItem], by sort: String) -> [StartupItem] {
        items.sorted {
            switch sort {
            case "Name": $0.name.localizedStandardCompare($1.name) == .orderedAscending
            case "Developer": ($0.developer, $0.name) < ($1.developer, $1.name)
            case "Kind": ($0.kind.rawValue, $0.name) < ($1.kind.rawValue, $1.name)
            default: ($0.impact, $0.memory, $1.name) > ($1.impact, $1.memory, $0.name)
            }
        }
    }
}
enum NSRunningApplicationLookup { static func pid(_ id: String) -> Int32? { NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.processIdentifier } }

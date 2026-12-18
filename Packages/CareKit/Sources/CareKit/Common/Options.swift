import SwiftUI
import Darwin
import QoLCore

/// Keep-lists and exclude lists the user types. Shared by every feature that walks files.
/// `/abs/path` or `~/path` matches that item and everything inside it; anything else is a shell glob
/// (`*.psd`, `node_modules`, `Backup*`) matched case-insensitively against each name along the path.
enum PathRules {
    static func expand(_ p: String, home: String = NSHomeDirectory()) -> String {
        let t = p.trimmingCharacters(in: .whitespaces)
        if t == "~" { return home }
        if t.hasPrefix("~/") { return home + String(t.dropFirst(1)) }
        return t
    }
    /// Cleans what was typed: trims, drops empty entries and trailing slashes. nil when nothing is left.
    static func normalized(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.count > 1, t.hasSuffix("/") { t.removeLast() }
        return t.isEmpty ? nil : t
    }
    static func matches(_ path: String, _ patterns: [String], home: String = NSHomeDirectory()) -> Bool {
        guard !patterns.isEmpty else { return false }
        let names = path.split(separator: "/").map(String.init)
        for raw in patterns {
            guard let n = normalized(raw) else { continue }
            if n.hasPrefix("/") || n.hasPrefix("~") {
                let base = expand(n, home: home)
                if path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/") { return true }
            } else if names.contains(where: { fnmatch(n, $0, FNM_CASEFOLD) == 0 }) { return true }
        }
        return false
    }
}

/// How a feature tells you about something it noticed on its own.
enum NoticeStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case toast = "On-screen message", notification = "macOS notification"
    var id: String { rawValue }
    @MainActor func post(id: String, title: String, body: String = "", icon: String) {
        switch self {
        case .toast: Toast.show(body.isEmpty ? title : "\(title). \(body)", icon: icon)
        case .notification: Notify.requestPermission(); Notify.post(id: id, title: title, body: body, icon: icon)
        }
    }
}

/// A repeating background check the user can turn on.
enum CareSchedule: String, Codable, CaseIterable, Identifiable, Sendable {
    case off, daily, weekly, monthly
    var id: String { rawValue }
    var title: String { switch self { case .off: "Never"; case .daily: "Every day"; case .weekly: "Every week"; case .monthly: "Every month" } }
    var interval: TimeInterval? { switch self { case .off: nil; case .daily: 86_400; case .weekly: 7 * 86_400; case .monthly: 30 * 86_400 } }
    func due(last: Date, now: Date) -> Bool { interval.map { now.timeIntervalSince(last) >= $0 } ?? false }
}

enum TempUnit: String, Codable, CaseIterable, Identifiable, Sendable {
    case celsius = "°C", fahrenheit = "°F"
    var id: String { rawValue }
    func value(_ c: Double) -> Double { self == .celsius ? c : c * 9 / 5 + 32 }
    func text(_ c: Double, space: Bool = true) -> String { "\(Int(value(c).rounded()))\(space ? " " : "")\(rawValue)" }
}

/// Edits a list of strings: paths, patterns, names or ids.
struct ListEditor: View {
    @Binding var items: [String]
    var placeholder = "Add…"
    /// Shows a Choose Folder… button that adds a path.
    var folders = false
    /// Shows a Choose App… button that adds the app's bundle id.
    var apps = false
    var label: (String) -> String = { ($0 as NSString).abbreviatingWithTildeInPath }
    @State private var draft = ""
    var body: some View {
        ForEach(items, id: \.self) { p in
            HStack {
                Text(label(p)).lineLimit(1).truncationMode(.middle).help(p); Spacer()
                Button { items.removeAll { $0 == p } } label: { Image(systemName: "minus.circle.fill").symbolRenderingMode(.hierarchical) }.buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("Remove \(p)")
            }
        }
        HStack {
            TextField(placeholder, text: $draft).textFieldStyle(.roundedBorder).onSubmit(add)
            Button("Add", action: add).disabled(PathRules.normalized(draft) == nil)
            if folders { Button("Choose Folder…") { if let u = pickFolder() { append(u.path) } } }
            if apps { Button("Choose App…") { if let u = pickApplication(), let id = Bundle(url: u)?.bundleIdentifier { append(id) } } }
        }
    }
    private func add() { if let n = PathRules.normalized(draft) { append(n) }; draft = "" }
    private func append(_ s: String) { if !items.contains(s) { items.append(s) } }
}

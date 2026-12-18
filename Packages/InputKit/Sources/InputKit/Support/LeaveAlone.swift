import SwiftUI
import QoLCore

/// Which app decides whether a mouse enhancement stands aside. Pure.
enum AppMatch {
    enum Scope: String, Codable, CaseIterable {
        /// The app under the pointer receives wheel and click events; the frontmost app usually owns the keyboard.
        case either, pointer, frontmost
        var title: String {
            switch self { case .either: "Frontmost app or app under the pointer"; case .pointer: "App under the pointer"; case .frontmost: "Frontmost app" }
        }
    }
    static func excluded(_ list: Set<String>, scope: Scope, frontmost: String?, underPointer: String?) -> Bool {
        guard !list.isEmpty else { return false }
        let front = frontmost.map(list.contains) ?? false, pointer = underPointer.map(list.contains) ?? false
        switch scope {
        case .either: return front || pointer
        case .pointer: return pointer
        case .frontmost: return front
        }
    }
}

/// One list of apps that every mouse enhancement of this module leaves alone: smooth scrolling, linear and sideways
/// scrolling, the scroll reverser, mouse buttons, mouse gestures, middle click and the click filter.
/// Stored on its own because it belongs to no single feature; costs nothing while the list is empty.
@MainActor final class LeaveAlone: ObservableObject {
    static let shared = LeaveAlone()
    static let appsKey = "mouse-leave-alone.apps", scopeKey = "mouse-leave-alone.scope"
    @Setting("mouse-leave-alone.apps") var apps: [String] = [] { didSet { set = Set(apps) } }
    @Setting("mouse-leave-alone.scope") var scope: AppMatch.Scope = .either
    private(set) var set: Set<String> = []
    /// Replaced in tests. Reading the app under the pointer is cached by `UnderCursor`.
    var probe: (_ needPointer: Bool) -> (front: String?, pointer: String?) = { needPointer in
        (NSWorkspace.shared.frontmostApplication?.bundleIdentifier, needPointer ? UnderCursor.bundleID() : nil)
    }

    init() {
        // The per-feature lists that came before this one are merged once.
        if Settings.load(Self.appsKey, as: [String].self) == nil {
            var merged: [String] = []
            for k in ["smooth-scroll.excluded", "mouse-gestures.excluded"] {
                for id in Settings.load(k, as: [String].self) ?? [] where !merged.contains(id) { merged.append(id) }
            }
            if !merged.isEmpty { apps = merged }
        }
        set = Set(apps)
    }

    /// True when the current app is on the list. Fast when the list is empty.
    func applies() -> Bool {
        guard !set.isEmpty else { return false }
        let p = probe(scope != .frontmost)
        return AppMatch.excluded(set, scope: scope, frontmost: p.front, underPointer: p.pointer)
    }
}

/// Shown on the settings page of every feature that honours the shared list.
struct LeaveAloneSection: View {
    @ObservedObject var list: LeaveAlone = .shared
    var body: some View {
        SettingsGroup("Apps to leave alone", footer: "Shared by Smooth Scrolling, Scroll Reverser (with linear and sideways scrolling), Mouse Buttons, Mouse Gestures, Middle Click and Click Filter.") {
            AppListEditor(title: "Off in these apps", bundleIDs: $list.apps)
            if !list.apps.isEmpty {
                SettingsRow("Decided by") {
                    Picker("Decided by", selection: $list.scope) { ForEach(AppMatch.Scope.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 260)
                }
                .listRowTransition()
            }
        }
        .springAnimation(value: list.apps.isEmpty)
    }
}

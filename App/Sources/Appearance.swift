import AppKit
import SwiftUI
import QoLCore

/// Light, dark or automatic, for every window and panel of the app, with a soft cross-fade instead of a hard switch.
enum AppearanceMode: String, CaseIterable, Codable {
    case system, light, dark
    var title: String { switch self { case .system: "Automatic"; case .light: "Light"; case .dark: "Dark" } }
    var symbol: String { switch self { case .system: "circle.lefthalf.filled"; case .light: "sun.max.fill"; case .dark: "moon.fill" } }
    var appearance: NSAppearance? {
        switch self { case .system: nil; case .light: NSAppearance(named: .aqua); case .dark: NSAppearance(named: .darkAqua) }
    }
}

@MainActor final class AppearanceController: ObservableObject {
    static let shared = AppearanceController()
    @Setting("app.appearance") var mode = AppearanceMode.system
    @Published private(set) var revision = 0

    func apply() { NSApp.appearance = mode.appearance }

    /// Cross-fades every visible window of the app into the new appearance.
    func set(_ new: AppearanceMode) {
        guard new != mode else { return }
        let fade = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if fade {
            for w in NSApp.windows where w.isVisible {
                guard let layer = (w.contentView?.superview ?? w.contentView)?.layer else { continue }
                let t = CATransition()
                t.type = .fade
                t.duration = 0.45
                t.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(t, forKey: "appearance")
            }
        }
        mode = new
        apply()
        revision += 1
    }

    /// Flips between light and dark from whatever is showing now.
    func toggle() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        set(dark ? .light : .dark)
    }
}

/// The toolbar control: one click flips light and dark, the menu offers Automatic.
struct AppearanceButton: View {
    @ObservedObject private var c = AppearanceController.shared
    var body: some View {
        Menu {
            Picker("Appearance", selection: Binding(get: { c.mode }, set: { c.set($0) })) {
                ForEach(AppearanceMode.allCases, id: \.self) { m in Label(m.title, systemImage: m.symbol).tag(m) }
            }.pickerStyle(.inline)
        } label: {
            Image(systemName: c.mode.symbol).contentTransition(.symbolEffect(.replace))
        } primaryAction: { c.toggle() }
        .help("Switch between light and dark. Click and hold for Automatic.")
    }
}

import SwiftUI
import QoLCore

enum Corner: String, Codable, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    var title: String {
        switch self { case .topLeft: "Top left"; case .topRight: "Top right"; case .bottomLeft: "Bottom left"; case .bottomRight: "Bottom right" }
    }
}
struct CornerHit: Equatable { var display: Int; var corner: Corner }

/// Reports a corner once when the pointer enters it, and again only after it has clearly left. Quartz coordinates.
struct CornerDetector {
    var size: CGFloat = 4
    var rearm: CGFloat = 40
    private var active: CornerHit?

    static func distance(_ p: CGPoint, _ c: Corner, _ r: CGRect) -> CGFloat {
        let x = c == .topLeft || c == .bottomLeft ? r.minX : r.maxX, y = c == .topLeft || c == .topRight ? r.minY : r.maxY
        return max(abs(p.x - x), abs(p.y - y))
    }
    func hit(_ p: CGPoint, _ displays: [CGRect]) -> CornerHit? {
        guard let i = Geo.index(of: p, in: displays) else { return nil }
        return Corner.allCases.first { Self.distance(p, $0, displays[i]) < size }.map { CornerHit(display: i, corner: $0) }
    }
    mutating func update(_ p: CGPoint, displays: [CGRect]) -> CornerHit? {
        if let a = active {
            if displays.indices.contains(a.display), Self.distance(p, a.corner, displays[a.display]) < rearm { return nil }
            active = nil
        }
        active = hit(p, displays)
        return active
    }
}

final class HotCorners: Feature {
    enum Modifier: String, Codable, CaseIterable {
        case none, control, option, shift, command
        var title: String { switch self { case .none: "No key"; case .control: "⌃"; case .option: "⌥"; case .shift: "⇧"; case .command: "⌘" } }
        var flag: CGEventFlags? {
            switch self { case .none: nil; case .control: .maskControl; case .option: .maskAlternate; case .shift: .maskShift; case .command: .maskCommand }
        }
    }
    struct Rule: Codable, Equatable { var action = UserAction.none; var modifier = Modifier.none }
    @Setting("hot-corners.rules") var rules: [String: Rule] = [:]
    @Setting("hot-corners.dwell") var dwell = 0.15
    @Setting("hot-corners.main-only") var mainOnly = false
    private var token: UUID?
    private var detector = CornerDetector()
    private var displays: [CGRect] = []
    private var pending: DispatchWorkItem?
    private let observers = Observers()

    init() {
        super.init(FeatureInfo(id: "hot-corners", title: "Hot Corners", summary: "Run an action when the pointer rests in a screen corner.",
            icon: "rectangle.inset.topright.filled", category: .input, permissions: [.accessibility], keywords: ["corner", "edge"],
            limitations: "Works next to the corners in System Settings: if both use the same corner, both run."))
    }
    override func start() throws {
        loadDisplays()
        token = try EventHub.shared.add([.mouseMoved], priority: 0) { [weak self] _, e in self?.moved(e.location); return .pass }
        observers.on(NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.loadDisplays() }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; pending?.cancel(); pending = nil; observers.removeAll() }
    private func loadDisplays() {
        detector = CornerDetector(); displays = NSScreen.screens.map { Screens.toQuartz($0.frame) }
    }
    func moved(_ p: CGPoint) {
        let use = mainOnly ? Array(displays.prefix(1)) : displays
        if let h = detector.update(p, displays: use) {
            guard let r = rules[h.corner.rawValue], r.action != .none else { return }
            pending?.cancel()
            let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.fire(h, r, use) } }
            pending = w; DispatchQueue.main.asyncAfter(deadline: .now() + dwell, execute: w)
        } else if pending != nil, detector.hit(p, use) == nil { pending?.cancel(); pending = nil }
    }
    private func fire(_ h: CornerHit, _ r: Rule, _ use: [CGRect]) {
        pending = nil
        guard CornerDetector().hit(Post.cursor, use) == h else { return }
        if let f = r.modifier.flag, !CGEventSource.flagsState(.combinedSessionState).contains(f) { return }
        // Dragging something into a corner is not a request.
        guard !CGEventSource.buttonState(.combinedSessionState, button: .left) else { return }
        r.action.perform()
    }
    func rule(_ c: Corner) -> Binding<Rule> { Binding(get: { self.rules[c.rawValue] ?? Rule() }, set: { self.rules[c.rawValue] = $0 }) }
    override var settingsView: AnyView? { AnyView(HotCornersView(f: self)) }
}

private struct HotCornersView: View {
    @ObservedObject var f: HotCorners
    var body: some View {
        SettingsGroup("Corners") {
            ForEach(Corner.allCases, id: \.self) { c in
                SettingsRow(c.title) {
                    HStack {
                        Picker("Key to hold", selection: f.rule(c).modifier) { ForEach(HotCorners.Modifier.allCases, id: \.self) { Text($0.title).tag($0) } }.frame(width: 84)
                        ActionPicker(action: f.rule(c).action)
                    }
                }
            }
        }
        SettingsGroup {
            SliderRow("Wait before running", value: $f.dwell, in: 0...1) { String(format: "%.2f s", $0) }
            SettingsRow("Only on the main display") { Toggle("Only on the main display", isOn: $f.mainOnly).toggleStyle(.switch) }
        }
    }
}

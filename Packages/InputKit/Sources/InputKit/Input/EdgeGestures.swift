import SwiftUI
import QoLCore

enum TrackpadEdge: String, Codable, CaseIterable, Sendable {
    case top, bottom, left, right
    var title: String {
        switch self { case .top: "Top edge"; case .bottom: "Bottom edge"; case .left: "Left edge"; case .right: "Right edge" }
    }
    var isHorizontal: Bool { self == .top || self == .bottom }
    /// What a positive step means along this edge.
    var increaseTitle: String { isHorizontal ? "Slide right" : "Slide up" }
    var decreaseTitle: String { isHorizontal ? "Slide left" : "Slide down" }
}

/// `count` steps along `edge`: positive to the right (top and bottom edges) or upwards (left and right edges).
struct EdgeStep: Equatable, Sendable { var edge: TrackpadEdge; var count: Int }

/// Pure: one finger that lands in a strip along an edge of the trackpad and slides along it produces a step
/// for every `step` of travel. Lifting it, adding a finger or leaving the strip ends the slide.
struct EdgeSwipeRecognizer: Sendable {
    struct Config: Equatable, Sendable {
        var zone = 0.08      // width of the strip, as a fraction of the trackpad width
        var leave = 0.14     // the slide ends once the finger is this far from the edge
        var step = 0.05      // travel per step, as a fraction of the trackpad width
        var aspect = 0.62    // height / width: makes vertical and horizontal distances comparable
        var edges: Set<TrackpadEdge> = Set(TrackpadEdge.allCases)
    }
    var config: Config
    private enum State: Equatable { case idle, ignoring, sliding(TrackpadEdge, id: Int32, anchor: Double) }
    private var state = State.idle

    init(config: Config = Config()) { self.config = config }

    /// Distance from each edge in trackpad-width units (x and y are 0…1, y up).
    static func distances(x: Double, y: Double, aspect: Double) -> [TrackpadEdge: Double] {
        [.left: x, .right: 1 - x, .bottom: y * aspect, .top: (1 - y) * aspect]
    }
    /// The edge strip a point lies in. Corners, where two strips meet, belong to neither: the direction is unclear there.
    static func edge(x: Double, y: Double, zone: Double, aspect: Double) -> TrackpadEdge? {
        let near = distances(x: x, y: y, aspect: aspect).filter { $0.value < zone }
        return near.count == 1 ? near.first!.key : nil
    }
    static func along(_ e: TrackpadEdge, _ t: Touch, aspect: Double) -> Double { e.isHorizontal ? t.x : t.y * aspect }

    mutating func feed(_ touches: [Touch]) -> EdgeStep? {
        guard !touches.isEmpty else { state = .idle; return nil }
        switch state {
        case .ignoring: return nil
        case .idle:
            // Only a touch that begins with a single finger in a strip counts; anything else is ignored until all fingers lift.
            guard touches.count == 1, let t = touches.first, let e = Self.edge(x: t.x, y: t.y, zone: config.zone, aspect: config.aspect),
                  config.edges.contains(e) else { state = .ignoring; return nil }
            state = .sliding(e, id: t.id, anchor: Self.along(e, t, aspect: config.aspect))
            return nil
        case .sliding(let e, let id, let anchor):
            guard touches.count == 1, let t = touches.first, t.id == id,
                  let d = Self.distances(x: t.x, y: t.y, aspect: config.aspect)[e], d <= config.leave else { state = .ignoring; return nil }
            let travel = Self.along(e, t, aspect: config.aspect) - anchor
            // Towards zero: a partial step waits. The tiny bias keeps an exact step from rounding down to none.
            let n = config.step > 0 ? Int((travel / config.step) * (1 + 1e-9)) : 0
            guard n != 0 else { return nil }
            state = .sliding(e, id: id, anchor: anchor + Double(n) * config.step)
            return EdgeStep(edge: e, count: n)
        }
    }
}

enum EdgeAction: Codable, Hashable {
    case none, volume, brightness
    case custom(increase: UserAction, decrease: UserAction)

    enum Kind: String, CaseIterable { case none, volume, brightness, custom
        var title: String { switch self { case .none: "Nothing"; case .volume: "Volume"; case .brightness: "Brightness"; case .custom: "Actions" } }
    }
    var kind: Kind {
        switch self { case .none: .none; case .volume: .volume; case .brightness: .brightness; case .custom: .custom }
    }
    var needsAccessibility: Bool {
        switch self {
        case .none: false
        case .volume, .brightness: true
        case .custom(let a, let b): a.needsAccessibility || b.needsAccessibility
        }
    }
}

struct EdgeActions: Codable, Equatable {
    var top = EdgeAction.brightness, bottom = EdgeAction.none, left = EdgeAction.none, right = EdgeAction.volume
    subscript(_ e: TrackpadEdge) -> EdgeAction {
        get { switch e { case .top: top; case .bottom: bottom; case .left: left; case .right: right } }
        set { switch e { case .top: top = newValue; case .bottom: bottom = newValue; case .left: left = newValue; case .right: right = newValue } }
    }
}

final class EdgeGestures: Feature {
    @Setting("edge-gestures.actions") var actions = EdgeActions() { didSet { apply() } }
    @Setting("edge-gestures.zone") var zone = 0.08 { didSet { apply() } }
    @Setting("edge-gestures.step") var step = 0.05 { didSet { apply() } }
    /// Quarter steps for volume and brightness.
    @Setting("edge-gestures.fine") var fine = false
    /// Slide the other way to increase.
    @Setting("edge-gestures.reverse") var reverse = false
    /// At most this many steps act per delivery, so a flick cannot jump from silent to full.
    @Setting("edge-gestures.max-steps") var maxSteps = 4
    @Setting("edge-gestures.haptic") var haptic = false
    @Setting("edge-gestures.apps") var apps = AppFilter()
    private var token: TouchHub.Token?
    static let maxStepsPerFrame = 4

    init() {
        super.init(FeatureInfo(id: "edge-gestures", title: "Trackpad Edge Gestures", summary: "Slide one finger along an edge of the trackpad to change volume, brightness or run commands.",
            icon: "rectangle.dashed", category: .input, maturity: .experimental, keywords: ["trackpad", "edge", "slide", "volume", "brightness", "swipe"],
            limitations: "Uses a private Apple framework. macOS still sees the finger, so the pointer moves while you slide. Volume and brightness press the keyboard's own keys: brightness reaches the built-in display and Apple displays only."))
    }
    override var requiredPermissions: [Permission] { TrackpadEdge.allCases.contains { actions[$0].needsAccessibility } ? [.accessibility] : [] }
    override func start() throws {
        guard TouchHub.isAvailable else { throw FeatureError("This version of macOS does not offer trackpad contact data.") }
        apply()
        token = TouchHub.shared.addEdges { [weak self] s in self?.handle(s) }
    }
    override func stop() { TouchHub.shared.remove(token); token = nil }
    private func apply() {
        var c = TouchHub.shared.edgeConfig
        c.zone = zone; c.leave = max(zone * 1.75, zone + 0.04); c.step = step
        c.edges = Set(TrackpadEdge.allCases.filter { actions[$0] != .none })
        TouchHub.shared.edgeConfig = c
    }
    func handle(_ s: EdgeStep) {
        let n = min(abs(s.count), max(maxSteps, 1)), up = (s.count > 0) != reverse
        guard n > 0, actions[s.edge] != .none, apps.allowsFrontmost() else { return }
        Feedback.haptic(haptic)
        for _ in 0..<n {
            switch actions[s.edge] {
            case .none: return
            case .volume: MediaKey.post(up ? MediaKey.soundUp : MediaKey.soundDown, fine: fine)
            case .brightness: MediaKey.post(up ? MediaKey.brightnessUp : MediaKey.brightnessDown, fine: fine)
            case .custom(let inc, let dec): (up ? inc : dec).perform()
            }
        }
    }
    override var settingsView: AnyView? { AnyView(EdgeGesturesView(f: self)) }
}

private struct EdgeGesturesView: View {
    @ObservedObject var f: EdgeGestures
    var body: some View {
        SettingsGroup("Edges", footer: "Put one finger down at the very edge and slide it along. Corners do nothing.") {
            ForEach(TrackpadEdge.allCases, id: \.self) { e in
                SettingsRow(e.title) {
                    Picker(e.title, selection: Binding(get: { f.actions[e].kind }, set: { k in
                        switch k {
                        case .none: f.actions[e] = .none
                        case .volume: f.actions[e] = .volume
                        case .brightness: f.actions[e] = .brightness
                        case .custom: if f.actions[e].kind != .custom { f.actions[e] = .custom(increase: .none, decrease: .none) }
                        }
                    })) { ForEach(EdgeAction.Kind.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().frame(width: 130)
                }
                if case .custom(let inc, let dec) = f.actions[e] {
                    VStack(spacing: 8) {
                        SettingsRow(e.increaseTitle) { ActionPicker(action: Binding(get: { inc }, set: { f.actions[e] = .custom(increase: $0, decrease: dec) })) }
                        SettingsRow(e.decreaseTitle) { ActionPicker(action: Binding(get: { dec }, set: { f.actions[e] = .custom(increase: inc, decrease: $0) })) }
                    }
                    .insetRow().listRowTransition()
                }
            }
        }
        .springAnimation(value: TrackpadEdge.allCases.map { f.actions[$0].kind })
        SettingsGroup("Behaviour") {
            ToggleRow(title: "Reverse direction", detail: "Slide left or down to increase.", isOn: $f.reverse)
            ToggleRow(title: "Fine volume and brightness", detail: "Quarter steps, as with ⌥⇧.", isOn: $f.fine)
            ToggleRow(title: "Haptic tap on every step", detail: "Force Touch trackpads only.", isOn: $f.haptic)
        }
        AppFilterSection(footer: "The frontmost app counts.", filter: $f.apps)
        SettingsGroup("Advanced", footer: "The most steps limits how far one quick flick can go.") {
            SliderRow("Edge width", value: $f.zone, in: 0.04...0.15) { "\(Int(($0 * 100).rounded()))%" }
            SliderRow("Slide per step", value: $f.step, in: 0.02...0.12) { "\(Int(($0 * 100).rounded()))%" }
            TabsRow(title: "Most steps per flick", selection: $f.maxSteps, items: [1, 2, 4, 8, 16].map { ($0, "\($0)", nil) })
        }
    }
}

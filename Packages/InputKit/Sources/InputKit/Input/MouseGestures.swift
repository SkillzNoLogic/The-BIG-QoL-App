import SwiftUI
import QoLCore

enum StrokeDirection: String, Codable, CaseIterable {
    case L, R, U, D
    var arrow: String { switch self { case .L: "←"; case .R: "→"; case .U: "↑"; case .D: "↓" } }
}

/// Reduces a mouse path (Quartz coordinates, y down) to a direction sequence such as "UR".
struct StrokeParser {
    var minSegment: CGFloat = 30
    private var anchor: CGPoint
    private(set) var directions: [StrokeDirection] = []
    init(start: CGPoint, minSegment: CGFloat = 30) { anchor = start; self.minSegment = minSegment }
    var text: String { directions.map(\.rawValue).joined() }

    mutating func add(_ p: CGPoint) {
        let dx = p.x - anchor.x, dy = p.y - anchor.y
        if let last = directions.last {
            // Keep the anchor at the furthest point along the current direction, so that a turn is measured from the corner.
            let ahead: CGFloat = switch last { case .L: -dx; case .R: dx; case .U: -dy; case .D: dy }
            let side = last == .L || last == .R ? abs(dy) : abs(dx)
            if ahead > 0, ahead >= side { anchor = p; return }
        }
        guard max(abs(dx), abs(dy)) >= minSegment else { return }
        let d: StrokeDirection = abs(dx) > abs(dy) ? (dx < 0 ? .L : .R) : (dy < 0 ? .U : .D)
        if directions.last != d { directions.append(d) }
        anchor = p
    }
}

final class MouseGestures: Feature {
    struct Rule: Codable, Identifiable, Equatable { var id = UUID(); var strokes: String; var action: UserAction }
    @Setting("mouse-gestures.button") var button = 1   // 1 right, 2 middle
    @Setting("mouse-gestures.rules") var rules: [Rule] = [Rule(strokes: "L", action: .back), Rule(strokes: "R", action: .forward)]
    @Setting("mouse-gestures.trail") var showTrail = true
    /// nil: the system accent colour.
    @Setting("mouse-gestures.trail-color") var trailColor: CodableColor? = nil
    @Setting("mouse-gestures.trail-width") var trailWidth = 4.0
    @Setting("mouse-gestures.label") var showLabel = true
    /// Shortest movement, in points, that counts as a direction.
    @Setting("mouse-gestures.min-segment") var minSegment = 30.0
    /// Holding the button still this long hands it to the app (press-and-hold, right-drag).
    @Setting("mouse-gestures.hold-delay") var holdDelay = 0.4
    @Setting("mouse-gestures.unknown-sound") var unknownSound = FeedbackSound.none
    @Setting("mouse-gestures.toast") var toast = false

    private enum Mode { case idle, waiting, drawing, passing }
    private var mode = Mode.idle
    private var origin = CGPoint.zero, flags: CGEventFlags = [], clicks: Int64 = 1, heldButton = 1
    private var parser = StrokeParser(start: .zero)
    private var token: UUID?
    private var hold: DispatchWorkItem?
    private var trail: StrokeTrail?
    private static let slop: CGFloat = 8

    init() {
        super.init(FeatureInfo(id: "mouse-gestures", title: "Mouse Gestures", summary: "Hold the right button and draw a direction to run an action.",
            icon: "scribble.variable", category: .input, permissions: [.accessibility], keywords: ["right click", "draw", "stroke"],
            limitations: "The context menu opens when you release the button (or after 0.4 s without movement), because the app waits to see whether you draw."))
    }
    override func start() throws {
        token = try EventHub.shared.add([.rightMouseDown, .rightMouseDragged, .rightMouseUp, .otherMouseDown, .otherMouseDragged, .otherMouseUp], priority: 30) {
            [weak self] t, e in self?.handle(t, e) ?? .pass
        }
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil
        // Never leave an app believing the button is still held.
        if mode == .passing { Post.mouse(up, mouseButton, at: Post.cursor) }
        reset()
    }
    private func reset() { mode = .idle; hold?.cancel(); hold = nil; trail?.close(); trail = nil }
    private var mouseButton: CGMouseButton { heldButton == 1 ? .right : .center }
    private var down: CGEventType { heldButton == 1 ? .rightMouseDown : .otherMouseDown }
    private var up: CGEventType { heldButton == 1 ? .rightMouseUp : .otherMouseUp }

    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let n = Int(e.getIntegerValueField(.mouseEventButtonNumber)), p = e.location
        guard n == (mode == .idle ? button : heldButton) else { return .pass }
        switch t {
        case .rightMouseDown, .otherMouseDown:
            reset()
            guard e.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty else { return .pass }
            if LeaveAlone.shared.applies() { return .pass }
            heldButton = button; mode = .waiting; origin = p; flags = e.flags
            clicks = max(1, e.getIntegerValueField(.mouseEventClickState)); parser = StrokeParser(start: p, minSegment: CGFloat(max(minSegment, 5)))
            let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.heldStill() } }
            hold = w; DispatchQueue.main.asyncAfter(deadline: .now() + max(holdDelay, 0.1), execute: w)
            return .consume
        case .rightMouseDragged, .otherMouseDragged:
            if mode == .waiting, hypot(p.x - origin.x, p.y - origin.y) > Self.slop {
                mode = .drawing; hold?.cancel()
                if showTrail, !Settings.isTesting { trail = StrokeTrail(at: origin, color: trailColor?.ns ?? .controlAccentColor, width: CGFloat(trailWidth)) }
            }
            guard mode == .drawing else { return mode == .waiting ? .consume : .pass }
            parser.add(p)
            trail?.add(p, label: showLabel ? label : "")
            return .consume
        case .rightMouseUp, .otherMouseUp:
            let m = mode; let strokes = parser.text
            reset()
            switch m {
            case .idle, .passing: return .pass
            case .waiting: Post.click(mouseButton, at: origin, flags: flags, clicks: clicks); return .consume
            case .drawing:
                // Too short to be a direction: the user just moved a little while clicking.
                if strokes.isEmpty { Post.click(mouseButton, at: origin, flags: flags, clicks: clicks) }
                else if let r = rules.first(where: { $0.strokes == strokes }), r.action != .none {
                    Feedback.toast(toast, r.action.title, icon: "scribble.variable")
                    r.action.perform()
                } else { Feedback.later(sound: unknownSound) }
                return .consume
            }
        default: return .pass
        }
    }
    /// Held without moving: hand the button over to the app, so that press-and-hold and right-drag still work.
    func heldStill() {
        guard mode == .waiting else { return }
        mode = .passing
        Post.mouse(down, mouseButton, at: origin, flags: flags, clicks: clicks)
    }
    private var label: String {
        let arrows = parser.directions.map(\.arrow).joined()
        guard let r = rules.first(where: { $0.strokes == parser.text }) else { return arrows }
        return arrows + "  " + r.action.title
    }
    override var settingsView: AnyView? { AnyView(MouseGesturesView(f: self)) }
}

@MainActor private final class StrokeTrail {
    private let overlay: LayerOverlay?
    private let line = CAShapeLayer(), text = CATextLayer()
    private let path = CGMutablePath()
    init(at quartz: CGPoint, color: NSColor, width: CGFloat) {
        let p = Screens.toCocoa(quartz)
        overlay = (Screens.screen(at: p) ?? NSScreen.main).map { LayerOverlay($0) }
        guard let overlay else { return }
        line.strokeColor = color.cgColor; line.fillColor = nil; line.lineWidth = width; line.lineCap = .round; line.lineJoin = .round
        text.fontSize = 20; text.alignmentMode = .center; text.foregroundColor = .white; text.contentsScale = 2
        text.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor; text.cornerRadius = 8
        overlay.root.addSublayer(line); overlay.root.addSublayer(text)
        path.move(to: overlay.local(p)); overlay.show()
    }
    func add(_ quartz: CGPoint, label: String) {
        guard let overlay else { return }
        path.addLine(to: overlay.local(Screens.toCocoa(quartz)))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        line.path = path
        text.isHidden = label.isEmpty; text.string = label
        let w = min(CGFloat(label.count) * 12 + 32, overlay.root.bounds.width)
        text.frame = CGRect(x: overlay.root.bounds.midX - w / 2, y: 90, width: w, height: 28)
        CATransaction.commit()
    }
    func close() { overlay?.close() }
}

private struct MouseGesturesView: View {
    @ObservedObject var f: MouseGestures
    var body: some View {
        SettingsGroup("Drawing", footer: "Holding the button still hands it to the app, so press-and-hold and right-dragging keep working.") {
            SettingsRow("Button to hold") { Picker("Button", selection: $f.button) { Text("Right").tag(1); Text("Middle").tag(2) }.pickerStyle(.segmented).frame(width: 150) }
            SliderRow("Shortest stroke", value: $f.minSegment, in: 10...120) { "\(Int($0)) pt" }
            SliderRow("Hand over after holding still", value: $f.holdDelay, in: 0.2...1.5) { String(format: "%.2f s", $0) }
        }
        SettingsGroup("Appearance") {
            SettingsRow("Show the trail") { Toggle("Show the trail", isOn: $f.showTrail).toggleStyle(.switch) }
            if f.showTrail {
                OptionalColorRow(title: "Trail colour", color: $f.trailColor, fallback: .controlAccentColor)
                SliderRow("Trail width", value: $f.trailWidth, in: 1...12) { "\(Int($0)) pt" }
                ToggleRow(title: "Show the directions and action", isOn: $f.showLabel)
            }
        }
        SettingsGroup("Feedback") {
            ToggleRow(title: "Show what ran", isOn: $f.toast)
            SoundRow(title: "Sound for an unknown gesture", sound: $f.unknownSound)
        }
        SettingsGroup("Gestures", footer: "Click the arrows to build a sequence, for example ↑→.") {
            if f.rules.isEmpty { Text("No gestures yet.").foregroundStyle(.secondary) }
            ForEach($f.rules) { $r in
                HStack(spacing: 4) {
                    Text(r.strokes.isEmpty ? "Choose" : r.strokes.compactMap { StrokeDirection(rawValue: String($0))?.arrow }.joined())
                        .frame(width: 74, alignment: .leading).font(.title3).foregroundStyle(r.strokes.isEmpty ? .secondary : .primary).lineLimit(1)
                    ForEach(StrokeDirection.allCases, id: \.self) { d in
                        Button(d.arrow) { r.strokes += d.rawValue }.disabled(r.strokes.last.map(String.init) == d.rawValue || r.strokes.count >= 5)
                            .accessibilityLabel("Add \(d.rawValue)")
                    }
                    Button { r.strokes = "" } label: { Image(systemName: "delete.left") }.accessibilityLabel("Clear sequence")
                    Spacer(minLength: 4)
                    ActionPicker(action: $r.action)
                    RemoveButton("Remove gesture") { f.rules.removeAll { $0.id == r.id } }
                }
            }
            Button("Add Gesture") { f.rules.append(.init(strokes: "", action: .none)) }
        }
        LeaveAloneSection()
    }
}

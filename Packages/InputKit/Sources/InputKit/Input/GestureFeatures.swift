import SwiftUI
import QoLCore

final class Gestures: Feature {
    struct Rule: Codable, Identifiable, Equatable { var id = UUID(); var gesture: TouchGesture; var action: UserAction }
    @Setting("gestures.rules") var rules: [Rule] = []
    @Setting("gestures.distance") var distance = 0.12 { didSet { apply() } }
    @Setting("gestures.tap-time") var tapTime = 0.35 { didSet { apply() } }
    private var token: TouchHub.Token?

    init() {
        super.init(FeatureInfo(id: "gestures", title: "Trackpad Gestures", summary: "Run commands with 3, 4 or 5 finger taps, swipes and pinches.",
            icon: "hand.draw", category: .input, maturity: .experimental, keywords: ["trackpad", "swipe", "tap", "pinch", "bettertouchtool"],
            limitations: "Uses a private Apple framework. macOS still sees the same fingers: turn off a system gesture (System Settings › Trackpad › More Gestures) if you use it here."))
    }
    override var requiredPermissions: [Permission] { rules.contains { $0.action.needsAccessibility } ? [.accessibility] : [] }
    override func start() throws {
        guard TouchHub.isAvailable else { throw FeatureError("This version of macOS does not offer trackpad contact data.") }
        apply()
        token = TouchHub.shared.add { [weak self] g in self?.handle(g) }
    }
    override func stop() { TouchHub.shared.remove(token); token = nil }
    private func apply() {
        var c = TouchHub.shared.config; c.swipeDistance = distance; c.tapMaxDuration = tapTime; TouchHub.shared.config = c
    }
    func handle(_ g: TouchGesture) { rules.filter { $0.gesture == g }.forEach { $0.action.perform() } }
    /// The next gesture that has no rule yet.
    func addRule() {
        let used = Set(rules.map(\.gesture))
        let all = GestureRecognizer.range.flatMap { n in TouchGesture.Kind.allCases.map { TouchGesture(fingers: n, kind: $0) } }
        rules.append(Rule(gesture: all.first { !used.contains($0) } ?? all[0], action: .none))
    }
    override var settingsView: AnyView? { AnyView(GesturesView(f: self)) }
}

private struct GesturesView: View {
    @ObservedObject var f: Gestures
    var body: some View {
        SettingsGroup("Gestures") {
            if f.rules.isEmpty { Text("No gestures yet. Add one and choose what it does.").foregroundStyle(.secondary) }
            ForEach($f.rules) { $r in
                HStack(spacing: 6) {
                    Image(systemName: r.gesture.kind.icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                    Picker("Fingers", selection: $r.gesture.fingers) { ForEach(GestureRecognizer.range, id: \.self) { Text("\($0) fingers").tag($0) } }
                        .labelsHidden().frame(width: 92)
                    Picker("Gesture", selection: $r.gesture.kind) { ForEach(TouchGesture.Kind.allCases, id: \.self) { Text($0.title).tag($0) } }
                        .labelsHidden().frame(width: 112)
                    Spacer(minLength: 4)
                    ActionPicker(action: $r.action)
                    RemoveButton("Remove gesture") { f.rules.removeAll { $0.id == r.id } }
                }
            }
            Button("Add Gesture") { f.addRule() }
        }
        SettingsGroup("Sensitivity") {
            SliderRow("Swipe distance", value: $f.distance, in: 0.05...0.3) { "\(Int($0 * 100))%" }
            SliderRow("Longest tap", value: $f.tapTime, in: 0.15...0.6) { String(format: "%.2f s", $0) }
        }
    }
}

struct RemoveButton: View {
    let label: String, action: () -> Void
    init(_ label: String, _ action: @escaping () -> Void) { self.label = label; self.action = action }
    var body: some View {
        Button(action: action) { Image(systemName: "minus.circle") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(label)
    }
}

final class MiddleClick: Feature {
    @Setting("middle-click.tap") var onTap = true
    @Setting("middle-click.click") var onClick = true
    @Setting("middle-click.fingers") var fingers = 3
    private var touch: TouchHub.Token?
    private var token: UUID?
    private var converting = false
    /// Injected in tests.
    var fingersDown: () -> Int = { TouchHub.shared.fingersDown }

    init() {
        super.init(FeatureInfo(id: "middle-click", title: "Middle Click", summary: "Tap or click with three fingers for a middle click.",
            icon: "computermouse", category: .input, maturity: .experimental, permissions: [.accessibility], keywords: ["three finger", "trackpad", "open in new tab"],
            limitations: "Uses a private Apple framework. Turn off three-finger drag and “Look up with three-finger tap” in System Settings if they get in the way."))
    }
    override func start() throws {
        guard TouchHub.isAvailable else { throw FeatureError("This version of macOS does not offer trackpad contact data.") }
        token = try EventHub.shared.add([.leftMouseDown, .leftMouseDragged, .leftMouseUp], priority: 50) { [weak self] t, e in self?.handle(t, e); return .pass }
        touch = TouchHub.shared.add { [weak self] g in
            guard let self, self.onTap, g == TouchGesture(fingers: self.fingers, kind: .tap), !LeaveAlone.shared.applies() else { return }
            Post.click(.center, at: Post.cursor)
        }
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil; TouchHub.shared.remove(touch); touch = nil
        if converting { converting = false; Post.mouse(.otherMouseUp, .center, at: Post.cursor) }
    }
    /// Rewrites a physical click made with three fingers, including its drag and release.
    func handle(_ t: CGEventType, _ e: CGEvent) {
        if t == .leftMouseDown { converting = onClick && fingersDown() == fingers && !LeaveAlone.shared.applies() }
        guard converting else { return }
        e.type = t == .leftMouseDown ? .otherMouseDown : t == .leftMouseUp ? .otherMouseUp : .otherMouseDragged
        e.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        if t == .leftMouseUp { converting = false }
    }
    override var settingsView: AnyView? { AnyView(MiddleClickView(f: self)) }
}

private struct MiddleClickView: View {
    @ObservedObject var f: MiddleClick
    var body: some View {
        SettingsGroup {
            SettingsRow("Fingers") { Picker("Fingers", selection: $f.fingers) { ForEach(3...5, id: \.self) { Text("\($0)").tag($0) } }.pickerStyle(.segmented).frame(width: 140) }
            SettingsRow("Tap") { Toggle("Tap", isOn: $f.onTap).toggleStyle(.switch) }
            SettingsRow("Press") { Toggle("Press", isOn: $f.onClick).toggleStyle(.switch) }
        }
        LeaveAloneSection()
    }
}

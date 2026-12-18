import SwiftUI
import QoLCore

final class Gestures: Feature {
    struct Rule: Codable, Identifiable, Equatable { var id = UUID(); var gesture: TouchGesture; var action: UserAction }
    @Setting("gestures.rules") var rules: [Rule] = []
    @Setting("gestures.distance") var distance = 0.12 { didSet { apply() } }
    @Setting("gestures.tap-time") var tapTime = 0.35 { didSet { apply() } }
    /// Relative change of the finger spread that makes a pinch.
    @Setting("gestures.pinch") var pinch = 0.35 { didSet { apply() } }
    /// How far fingers may move during a tap, as a fraction of the trackpad width.
    @Setting("gestures.tap-movement") var tapMovement = 0.035 { didSet { apply() } }
    @Setting("gestures.apps") var apps = AppFilter()
    @Setting("gestures.haptic") var haptic = false
    @Setting("gestures.sound") var sound = FeedbackSound.none
    @Setting("gestures.toast") var toast = false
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
    /// The recogniser settings are shared with Middle Click, so they go back to their defaults at once.
    override func settingsDidReset() { apply() }
    private func apply() {
        var c = TouchHub.shared.config
        c.swipeDistance = distance; c.tapMaxDuration = tapTime; c.pinchRatio = pinch; c.tapMaxMovement = tapMovement
        TouchHub.shared.config = c
    }
    func handle(_ g: TouchGesture) {
        let matched = rules.filter { $0.gesture == g && $0.action != .none }
        guard !matched.isEmpty, apps.allowsFrontmost() else { return }
        Feedback.haptic(haptic); Feedback.play(sound)
        Feedback.toast(toast, matched.map(\.action.title).joined(separator: ", "), icon: g.kind.icon)
        matched.forEach { $0.action.perform() }
    }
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
        SettingsGroup("Gestures", footer: f.rules.isEmpty ? nil : "Each gesture runs its action in the apps allowed below.") {
            if f.rules.isEmpty {
                EmptyStateView("No gestures yet", message: "Add a tap, swipe or pinch and choose what it does.", symbol: "hand.draw", action: ("Add Gesture", { Motion.animate { f.addRule() } }))
                    .listRowTransition()
            }
            ForEach($f.rules) { $r in
                HStack(spacing: 6) {
                    Image(systemName: r.gesture.kind.icon).symbolRenderingMode(.hierarchical).frame(width: 20).foregroundStyle(.tint)
                        .contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
                    Picker("Fingers", selection: $r.gesture.fingers) { ForEach(GestureRecognizer.range, id: \.self) { Text("\($0) fingers").tag($0) } }
                        .labelsHidden().frame(width: 92)
                    Picker("Gesture", selection: $r.gesture.kind) { ForEach(TouchGesture.Kind.allCases, id: \.self) { Text($0.title).tag($0) } }
                        .labelsHidden().frame(width: 112)
                    Spacer(minLength: 4)
                    ActionPicker(action: $r.action)
                    RemoveButton("Remove gesture") { f.rules.removeAll { $0.id == r.id } }
                }
                .insetRow().listRowTransition()
            }
            if !f.rules.isEmpty {
                Button { Motion.animate { f.addRule() } } label: { Label("Add Gesture", systemImage: "plus") }.glassButtonStyle()
            }
        }
        .springAnimation(value: f.rules.map(\.id))
        SettingsGroup("Feedback") {
            ToggleRow(title: "Show what ran", isOn: $f.toast)
            ToggleRow(title: "Haptic tap", detail: "Force Touch trackpads only.", isOn: $f.haptic)
            SoundRow(title: "Sound", sound: $f.sound)
        }
        AppFilterSection(footer: "The frontmost app counts.", filter: $f.apps)
        SettingsGroup("Advanced", footer: "Distances are a share of the trackpad's width. Lower values react sooner but are easier to set off by accident.") {
            SliderRow("Swipe distance", value: $f.distance, in: 0.05...0.3) { "\(Int($0 * 100))%" }
            SliderRow("Pinch amount", value: $f.pinch, in: 0.15...0.6) { "\(Int(($0 * 100).rounded()))%" }
            SliderRow("Longest tap", value: $f.tapTime, in: 0.15...0.6) { String(format: "%.2f s", $0) }
            SliderRow("Tap wobble allowed", value: $f.tapMovement, in: 0.01...0.08) { String(format: "%.1f%%", $0 * 100) }
        }
    }
}

final class MiddleClick: Feature {
    /// What a three-finger click or tap becomes.
    enum Output: String, Codable, CaseIterable {
        case middle, commandClick, right
        var title: String { switch self { case .middle: "Middle click"; case .commandClick: "⌘-click"; case .right: "Right click" } }
    }
    @Setting("middle-click.output") var output = Output.middle
    @Setting("middle-click.haptic") var haptic = false
    @Setting("middle-click.sound") var sound = FeedbackSound.none
    @Setting("middle-click.tap") var onTap = true
    @Setting("middle-click.click") var onClick = true
    @Setting("middle-click.fingers") var fingers = 3
    private var touch: TouchHub.Token?
    private var token: UUID?
    /// The output chosen when the converted press went down.
    private var converting: Output?
    /// Injected in tests.
    var fingersDown: () -> Int = { TouchHub.shared.fingersDown }
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// When the trackpad was last pressed with the chosen number of fingers. The fingers of a quick physical click
    /// also look like a tap to the recogniser; without this one click would make two.
    private var pressedAt = -Double.infinity

    init() {
        super.init(FeatureInfo(id: "middle-click", title: "Middle Click", summary: "Tap or click with three fingers for a middle click.",
            icon: "computermouse", category: .input, maturity: .experimental, permissions: [.accessibility], keywords: ["three finger", "trackpad", "open in new tab"],
            limitations: "Uses a private Apple framework. Turn off three-finger drag and “Look up with three-finger tap” in System Settings if they get in the way."))
    }
    override func start() throws {
        guard TouchHub.isAvailable else { throw FeatureError("This version of macOS does not offer trackpad contact data.") }
        token = try EventHub.shared.add([.leftMouseDown, .leftMouseDragged, .leftMouseUp], priority: 50) { [weak self] t, e in self?.handle(t, e); return .pass }
        touch = TouchHub.shared.add { [weak self] g in
            self?.gesture(g)
        }
    }
    override func stop() {
        EventHub.shared.remove(token); token = nil; TouchHub.shared.remove(touch); touch = nil
        switch converting {
        case .middle: Post.mouse(.otherMouseUp, .center, at: Post.cursor)
        case .right: Post.mouse(.rightMouseUp, .right, at: Post.cursor)
        case .commandClick: Post.mouse(.leftMouseUp, .left, at: Post.cursor)
        case nil: break
        }
        converting = nil
    }
    /// A tap from the trackpad. Ignored when it was really the fingers of a physical click, which `handle` already converted or passed on.
    func gesture(_ g: TouchGesture) {
        guard onTap, g == TouchGesture(fingers: fingers, kind: .tap), now() - pressedAt > TouchHub.shared.config.tapMaxDuration + 0.25,
              !LeaveAlone.shared.applies() else { return }
        tapped()
    }
    func tapped() {
        switch output {
        case .middle: Post.click(.center, at: Post.cursor)
        case .right: Post.click(.right, at: Post.cursor)
        case .commandClick: Post.click(.left, at: Post.cursor, flags: .maskCommand)
        }
        Feedback.haptic(haptic); Feedback.play(sound)
    }
    /// Rewrites a physical click made with three fingers, including its drag and release.
    func handle(_ t: CGEventType, _ e: CGEvent) {
        if t == .leftMouseDown {
            let n = fingersDown()
            if n == fingers { pressedAt = now() }
            converting = onClick && n == fingers && !LeaveAlone.shared.applies() ? output : nil
            if converting != nil, haptic || sound != .none { Feedback.later(sound: sound, haptic: haptic) }
        }
        guard let out = converting else { return }
        switch out {
        case .middle:
            e.type = t == .leftMouseDown ? .otherMouseDown : t == .leftMouseUp ? .otherMouseUp : .otherMouseDragged
            e.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        case .right:
            e.type = t == .leftMouseDown ? .rightMouseDown : t == .leftMouseUp ? .rightMouseUp : .rightMouseDragged
            e.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        case .commandClick:
            e.flags.insert(.maskCommand)
        }
        if t == .leftMouseUp { converting = nil }
    }
    override var settingsView: AnyView? { AnyView(MiddleClickView(f: self)) }
}

private struct MiddleClickView: View {
    @ObservedObject var f: MiddleClick
    var body: some View {
        SettingsGroup(footer: "⌘-click opens links in a new background tab in most browsers.") {
            TabsRow(title: "Becomes", selection: $f.output, items: MiddleClick.Output.allCases.map { ($0, $0.title, nil) })
            TabsRow(title: "Fingers", selection: $f.fingers, items: (3...5).map { ($0, "\($0)", nil) })
        }
        SettingsGroup("Works with") {
            ToggleRow(title: "Tap", detail: "A light tap with the fingers.", isOn: $f.onTap)
            ToggleRow(title: "Press", detail: "A full click with the fingers on the trackpad.", isOn: $f.onClick)
            if !f.onTap, !f.onClick { StatusStrip("With both off, nothing happens.", symbol: "exclamationmark.triangle.fill", color: .orange) }
        }
        .springAnimation(value: f.onTap || f.onClick)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Haptic tap", detail: "Force Touch trackpads only.", isOn: $f.haptic)
            SoundRow(title: "Sound", sound: $f.sound)
        }
        LeaveAloneSection()
    }
}

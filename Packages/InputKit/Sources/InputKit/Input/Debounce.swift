import SwiftUI
import Carbon.HIToolbox
import QoLCore

/// Seconds since startup for an input event, taken from the event itself so that a busy main thread
/// (events queued and handled back to back) cannot make two real clicks look closer together than they were.
enum EventClock {
    private static let timebase: (numer: UInt32, denom: UInt32) = {
        var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return (t.numer, t.denom)
    }()
    static func seconds(_ e: CGEvent) -> Double {
        seconds(timestamp: e.timestamp, machNow: mach_absolute_time(), numer: timebase.numer, denom: timebase.denom,
                uptime: ProcessInfo.processInfo.systemUptime)
    }
    /// Event timestamps are host ticks on some Macs and nanoseconds on others. Ticks are never later than now and
    /// recent; nanoseconds on a Mac whose ticks are not nanoseconds are far larger than the tick count. Pure.
    static func seconds(timestamp ts: UInt64, machNow: UInt64, numer: UInt32, denom: UInt32, uptime: Double) -> Double {
        guard ts != 0 else { return uptime }
        let scale = Double(numer) / Double(max(denom, 1))
        if numer != denom, ts <= machNow, Double(machNow - ts) * scale < 60e9 { return Double(ts) * scale / 1e9 }
        return Double(ts) / 1e9
    }
}

/// Drops presses that follow too closely on the same key or button, and the release that belongs to each dropped press.
/// Nothing is ever delayed: a press either passes at once or is dropped. Pure.
struct BounceFilter {
    /// Clicks are measured from the previous release of the button, keys from the previous press of the key.
    enum Reference: String, Codable, CaseIterable { case release, press }
    var reference: Reference
    private var lastPress: [Int: Double] = [:], lastRelease: [Int: Double] = [:]
    private var down = Set<Int>()
    /// Dropped presses whose release (and drags or repeats in between) must be dropped too.
    private var swallowing = Set<Int>()
    private(set) var dropped = 0

    init(reference: Reference) { self.reference = reference }

    /// True: drop this press. `window` in seconds; 0 turns the filter off for this key.
    /// `allowed` is only asked when the press would be dropped.
    mutating func press(_ k: Int, at t: Double, window: Double, allowed: @autoclosure () -> Bool = true) -> Bool {
        let ref = reference == .release ? lastRelease[k] : lastPress[k]
        if window > 0, let r = ref, t >= r, t - r < window, allowed() {
            dropped += 1
            // Only when the key was up does a release of its own follow. A press without a release in between
            // keeps the earlier press's release: swallowing it would leave the key stuck down for the app.
            if !down.contains(k) { swallowing.insert(k) }
            return true
        }
        lastPress[k] = t; down.insert(k); swallowing.remove(k)
        return false
    }
    /// True: drop this release, because its press was dropped.
    mutating func release(_ k: Int, at t: Double) -> Bool {
        lastRelease[k] = t
        if swallowing.remove(k) != nil { return true }
        down.remove(k)
        return false
    }
    /// Drags of a button, or autorepeat of a key, whose press was dropped.
    func isSwallowing(_ k: Int) -> Bool { swallowing.contains(k) }
    mutating func reset() { self = BounceFilter(reference: reference) }
}

// MARK: Click Filter

final class ClickFilter: Feature {
    static let buttonNames = ["Left", "Right", "Middle", "Back (button 4)", "Forward (button 5)"]
    /// Milliseconds per Quartz button number 0…4; 0 means off for that button.
    @Setting("click-filter.windows") var windows: [Int] = [40, 40, 40, 40, 40]
    /// Measure from the previous release (catches chatter on press) or the previous press.
    @Setting("click-filter.reference") var reference = BounceFilter.Reference.release { didSet { filter = BounceFilter(reference: reference) } }
    @Setting("click-filter.notify") var notify = false
    @Setting("click-filter.sound") var sound = FeedbackSound.none
    @Published private(set) var dropped = 0
    private lazy var filter = BounceFilter(reference: reference)
    private var token: UUID?
    /// Replaced in tests.
    var clock: (CGEvent) -> Double = EventClock.seconds
    var leaveAlone: () -> Bool = { LeaveAlone.shared.applies() }

    init() {
        super.init(FeatureInfo(id: "click-filter", title: "Click Filter", summary: "Ignores the extra clicks of a worn mouse button, without delaying real ones.",
            icon: "cursorarrow.click.badge.clock", category: .input, permissions: [.accessibility], keywords: ["double click", "chatter", "bounce", "worn", "debounce", "mouse"],
            limitations: "A press that arrives sooner after the release of the same button than the time you set is dropped with its release. Real double-clicks are far slower and pass. A worn switch that briefly lets go while you hold or drag cannot be repaired without delaying every release, so that is not attempted. Mice whose driver turns buttons into keys are not affected."))
    }
    override func start() throws {
        filter = BounceFilter(reference: reference)
        token = try EventHub.shared.add([.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                         .otherMouseDown, .otherMouseUp, .otherMouseDragged], priority: 1000) { [weak self] t, e in self?.handle(t, e) ?? .pass }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; filter.reset() }

    func window(for button: Int) -> Double { button >= 0 && button < windows.count ? Double(max(windows[button], 0)) / 1000 : 0 }

    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let b: Int
        switch t {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: b = 0
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: b = 1
        default: b = Int(e.getIntegerValueField(.mouseEventButtonNumber))
        }
        switch t {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard filter.press(b, at: clock(e), window: window(for: b), allowed: !self.leaveAlone()) else { return .pass }
            dropped = filter.dropped
            if notify || sound != .none { Feedback.later(sound: sound, toast: notify ? "Ignored an extra \(Self.buttonNames[min(b, 4)].lowercased()) click" : nil, icon: "cursorarrow.click.badge.clock") }
            return .consume
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return filter.release(b, at: clock(e)) ? .consume : .pass
        default:
            return filter.isSwallowing(b) ? .consume : .pass
        }
    }
    override var settingsView: AnyView? { AnyView(ClickFilterView(f: self)) }
}

private struct ClickFilterView: View {
    @ObservedObject var f: ClickFilter
    private func on(_ i: Int) -> Bool { f.windows.indices.contains(i) && f.windows[i] > 0 }
    var body: some View {
        if f.isRunning { SummaryTile("Extra clicks ignored since this was turned on", value: "\(f.dropped)", symbol: "cursorarrow.click.badge.clock", color: .teal) }
        SettingsGroup("Buttons", footer: "A press that comes this soon after the button was released is ignored. Around 40 ms catches most worn switches; a real double-click takes well over 80 ms.") {
            ForEach(ClickFilter.buttonNames.indices, id: \.self) { i in
                SettingsRow(ClickFilter.buttonNames[i]) {
                    HStack {
                        if on(i) {
                            HStack {
                                Slider(value: Binding(get: { Double(f.windows[i]) }, set: { f.windows[i] = Int($0.rounded()) }), in: 10...120, step: 5)
                                    .frame(width: 140).accessibilityLabel("\(ClickFilter.buttonNames[i]) button time")
                                Text("\(f.windows[i]) ms").monospacedDigit().numericTransition().frame(width: 52, alignment: .trailing)
                            }
                            .transition(.opacity.combined(with: .move(edge: .trailing)))
                        }
                        Toggle(ClickFilter.buttonNames[i], isOn: Binding(get: { on(i) }, set: { v in
                            while f.windows.count <= i { f.windows.append(0) }
                            f.windows[i] = v ? 40 : 0
                        })).toggleStyle(.switch).labelsHidden()
                    }
                }
            }
        }
        .springAnimation(value: f.windows)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Tell me when a click is ignored", isOn: $f.notify)
            SoundRow(title: "Sound", sound: $f.sound)
        }
        LeaveAloneSection()
        SettingsGroup("Advanced", footer: "From the release suits switches that chatter when pressed. From the press also catches a release that bounces, but a very fast double-click may be taken for chatter.") {
            TabsRow(title: "Measure the time from", selection: $f.reference, items: [(BounceFilter.Reference.release, "Release", nil), (.press, "Press", nil)])
        }
    }
}

// MARK: Key Debounce

final class KeyDebounce: Feature {
    /// Modifier keys arrive as flag changes and are never filtered; their key codes are listed so that they are never added either.
    static let modifierKeys: Set<Int> = [kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
                                         kVK_Control, kVK_RightControl, kVK_CapsLock, kVK_Function]
    @Setting("key-debounce.window") var windowMs = 40.0
    /// Key codes that are never filtered.
    @Setting("key-debounce.exceptions") var exceptions: [Int] = []
    /// Whether the list holds the keys that are never filtered, or the only keys that are.
    enum Mode: String, Codable, CaseIterable { case allExcept, onlyListed }
    @Setting("key-debounce.mode") var mode = Mode.allExcept
    @Setting("key-debounce.apps") var apps = AppFilter()
    @Setting("key-debounce.notify") var notify = false
    @Setting("key-debounce.sound") var sound = FeedbackSound.none
    @Published var learning = false
    @Published private(set) var dropped = 0
    private var filter = BounceFilter(reference: .press)
    private var token: UUID?
    var clock: (CGEvent) -> Double = EventClock.seconds

    init() {
        super.init(FeatureInfo(id: "key-debounce", title: "Key Debounce", summary: "Ignores a key that types twice when pressed once.",
            icon: "keyboard.badge.ellipsis", category: .input, permissions: [.accessibility], keywords: ["chatter", "double typing", "butterfly", "bounce", "keyboard"],
            limitations: "A second press of the same key within the time you set is ignored, with its release. Holding a key still repeats as usual; modifier keys are never touched. Keys handled by a vendor driver or by Secure Input (password fields) bypass it."))
    }
    override func start() throws {
        filter.reset()
        token = try EventHub.shared.add([.keyDown, .keyUp], priority: 1000) { [weak self] t, e in self?.handle(t, e) ?? .pass }
    }
    override func stop() { EventHub.shared.remove(token); token = nil; filter.reset(); learning = false }

    func handle(_ t: CGEventType, _ e: CGEvent) -> EventHub.Verdict {
        let k = Int(e.getIntegerValueField(.keyboardEventKeycode))
        guard !Self.modifierKeys.contains(k) else { return .pass }
        if t == .keyDown {
            if e.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                // A held key repeats. Only the repeat of a press that was dropped goes too, so the app never sees it.
                return filter.isSwallowing(k) ? .consume : .pass
            }
            if learning {
                learning = false
                if !exceptions.contains(k) { exceptions.append(k) }
                return .consume
            }
            guard filter.press(k, at: clock(e), window: windowMs / 1000, allowed: self.filters(k) && self.apps.allowsFrontmost()) else { return .pass }
            dropped = filter.dropped
            if notify || sound != .none { Feedback.later(sound: sound, toast: notify ? "Ignored a repeated \(Hotkey.name(k))" : nil, icon: "keyboard.badge.ellipsis") }
            return .consume
        }
        return filter.release(k, at: clock(e)) ? .consume : .pass
    }
    /// Whether this key is filtered at all, by the list.
    func filters(_ k: Int) -> Bool { mode == .allExcept ? !exceptions.contains(k) : exceptions.contains(k) }
    override var settingsView: AnyView? { AnyView(KeyDebounceView(f: self)) }
}

private struct KeyDebounceView: View {
    @ObservedObject var f: KeyDebounce
    var body: some View {
        SettingsGroup(footer: "A press of the same key this soon after the previous one is ignored. Fast double letters take around 80 ms or more.") {
            SliderRow("Ignore repeats within", value: $f.windowMs, in: 10...120) { "\(Int($0.rounded())) ms" }
        }
        if f.isRunning { SummaryTile("Presses ignored since this was turned on", value: "\(f.dropped)", symbol: "keyboard.badge.ellipsis", color: .teal) }
        SettingsGroup("Keys", footer: f.mode == .onlyListed ? "Only the keys listed are filtered, for example the one key that chatters." : "Every key is filtered except those listed.") {
            TabsRow(title: "Filter", selection: $f.mode, items: [(KeyDebounce.Mode.allExcept, "Every key except these", nil), (.onlyListed, "Only these", nil)])
            if f.exceptions.isEmpty {
                Label(f.mode == .onlyListed ? "No keys: nothing is filtered." : "No keys listed", systemImage: f.mode == .onlyListed ? "exclamationmark.triangle.fill" : "keyboard")
                    .font(.caption).foregroundStyle(f.mode == .onlyListed ? .orange : .secondary).listRowTransition()
            }
            ForEach(f.exceptions, id: \.self) { k in
                HStack { Text(Hotkey.name(k)).font(.body.monospaced()); Spacer(); RemoveButton("Remove \(Hotkey.name(k))") { f.exceptions.removeAll { $0 == k } } }
                    .insetRow().listRowTransition()
            }
            HStack {
                Button { f.learning.toggle() } label: {
                    Label(f.learning ? "Press a key… (click to cancel)" : "Add Key", systemImage: f.learning ? "keyboard.badge.ellipsis" : "plus").pulsing(f.learning)
                }
                .glassButtonStyle(prominent: f.learning).disabled(!f.isRunning)
                if !f.isRunning { Text("Turn the feature on to add a key.").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .springAnimation(value: f.exceptions).springAnimation(value: f.learning)
        SettingsGroup("Feedback") {
            ToggleRow(title: "Tell me when a press is ignored", isOn: $f.notify)
            SoundRow(title: "Sound", sound: $f.sound)
        }
        AppFilterSection(footer: "For example, leave games alone, where quick repeats are deliberate. The frontmost app counts.", filter: $f.apps)
    }
}
